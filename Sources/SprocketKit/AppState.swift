import Foundation
import os.log
#if canImport(Network)
import Network
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(Observation)
import Observation
#endif

private let stateLog = Logger(subsystem: "nz.matt.sprocket", category: "state")

@MainActor @Observable
public final class AppState {
    public var user: GitHubUser?
    public var runs: [WorkflowRun] = []
    public var repositories: [Repository] = []
    public var rateLimit: RateLimit?
    public var actionsUsage: ActionsUsage?
    public var actionsUsageAccounts: [ActionsUsageAccount] = []
    public var repositoryRefreshFailures: [RepositoryRefreshFailure] = []
    public var lastRefresh: Date?
    public var density: Density = .comfortable {
        didSet { settings.density = density }
    }
    public var filter: FilterTab = .all
    public var freeTextFilter: String = ""
    public var orgScope: String = "All accounts" {
        didSet {
            guard oldValue != orgScope else { return }
            applyActionsUsageForCurrentScope()
            if isAuthed && shouldFetchActionsUsageForCurrentScope {
                Task { await refreshActionsUsageForCurrentScope() }
            }
        }
    }
    public var isAuthed: Bool = false
    public var welcomeStep: Int = 1
    public var clientIDDraft: String = ""
    public var mockMode: Bool = false
    public var settings: AppSettings

    /// Live device-flow state — non-nil while the user is completing the flow.
    public var pendingUserCode: String?
    public var pendingVerificationURL: URL?
    public var isSigningIn: Bool = false
    public var signInError: String?
    public var lastFetchError: String?
    public var isRefreshing: Bool = false
    public var isLoadingMore: Bool = false
    /// Repos that may still have older runs to fetch. When empty, the list is exhausted.
    public private(set) var reposWithMoreHistory: Set<String> = []
    /// How many pages of history we hold per repo; repos not listed hold one.
    private var historyPages: [String: Int] = [:]
    /// Repos whose last fetched page was short, so there is nothing older to load.
    private var exhaustedRepos: Set<String> = []
    /// How many merged runs are currently revealed to the UI. Starts at `displayChunk`,
    /// grows in `displayChunk` increments via `loadMoreRuns`.
    public private(set) var displayLimit: Int = AppState.displayChunk
    /// How many runs we reveal per "load more" tick.
    public static let displayChunk: Int = 25
    /// How many runs we fetch from each repo per API call. Small to keep the initial
    /// refresh cheap; we make up the difference by paging through repos lazily as the
    /// user scrolls.
    public static let apiPerRepoPage: Int = 5
    public static let repoDiscoveryPerPage: Int = 100
    public static let repoDiscoveryPageLimit: Int = 10
    public var hasMoreHistory: Bool {
        // Either we have buffered runs we haven't shown yet, or some repo can still page.
        runs.count > displayLimit || !reposWithMoreHistory.isEmpty
    }

    public let client: GitHubClient
    public let auth = AuthStore()
    public let monitor = RunMonitor()

    /// Hook for run state-change events emitted on every refresh. Consumers
    /// (e.g. the app's `Notifier`) can subscribe at startup.
    public var onStateChanges: (@MainActor ([RunStateChange]) -> Void)?

    /// Hook for Actions usage threshold crossings. Consumers (e.g. `Notifier`)
    /// receive a list of `PlannedNotification.usageThreshold(...)` events.
    public var onUsageAlerts: (@MainActor ([PlannedNotification]) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var longRunAlertTask: Task<Void, Never>?
    private let fastLaneSeconds: Int = 15
    private let longRunAlertIntervalSeconds: Int = 10
    private var lastFullRefreshAttempt: Date?
    private var bootstrapTask: Task<Void, Never>?
    /// The profile rarely changes, so one fetch per session is enough.
    private var hasFetchedUser = false
    private let snapshotURL: URL
    private var savedSnapshot: Snapshot?
    private var lastActionsUsageRefresh: Date?
    private var lastActionsUsageScopeKey: String?
    private var longRunAlertsFired: Set<Int64> = []
    #if canImport(Network)
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "nz.matt.sprocket.network")
    private var networkIsOnline = true
    #endif

    public var isPolling: Bool { pollTask != nil }

    public init(
        settings: AppSettings = AppSettings(),
        client: GitHubClient = GitHubClient(),
        snapshotURL: URL = AppSettings.cacheDirectory.appendingPathComponent("snapshot.json")
    ) {
        self.settings = settings
        self.client = client
        self.snapshotURL = snapshotURL
        self.density = settings.density
        #if canImport(Network)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                self?.networkIsOnline = path.status == .satisfied
            }
        }
        pathMonitor.start(queue: pathQueue)
        #endif
    }

    public var menuBarState: MenuBarState {
        MenuBarState.aggregate(runs: unmutedRuns(runs), authed: isAuthed, rateLimit: rateLimit)
    }

    public var visibleRuns: [WorkflowRun] {
        let filtered: [WorkflowRun]
        switch filter {
        case .all:     filtered = unmutedRuns(runs)
        case .running: filtered = unmutedRuns(runs).filter { $0.effective.isLive }
        case .failing: filtered = unmutedRuns(runs).filter { $0.effective.isFailure }
        case .recent:  filtered = unmutedRuns(runs).sorted { $0.startedAt > $1.startedAt }
        }
        guard !freeTextFilter.isEmpty else { return sortedForPinned(filtered) }
        let q = freeTextFilter.lowercased()
        return sortedForPinned(filtered.filter {
            $0.repo.lowercased().contains(q)
            || $0.workflowName.lowercased().contains(q)
            || $0.displayTitle.lowercased().contains(q)
            || $0.branch.lowercased().contains(q)
        })
    }

    /// `visibleRuns` truncated to `displayLimit`. The popover list uses this so
    /// the user only sees the most recent N items and can grow the window by
    /// scrolling to the bottom.
    public var displayedRuns: [WorkflowRun] {
        Array(visibleRuns.prefix(displayLimit))
    }

    public func sortedForPinned(_ input: [WorkflowRun]) -> [WorkflowRun] {
        input.sorted { lhs, rhs in
            let lhsPinned = settings.isPinned(lhs)
            let rhsPinned = settings.isPinned(rhs)
            if lhsPinned != rhsPinned { return lhsPinned && !rhsPinned }
            return lhs.startedAt > rhs.startedAt
        }
    }

    public func timingStats(for run: WorkflowRun, sampleSize: Int = 10) -> WorkflowTimingStats {
        let matching = runs
            .filter {
                $0.id != run.id
                && $0.workflowBranchKey == run.workflowBranchKey
                && !$0.effective.isLive
                && $0.durationSeconds > 0
            }
            .sorted { $0.startedAt > $1.startedAt }
        let durations = Array(matching.prefix(sampleSize).map(\.durationSeconds))
        let trend = Array(matching.prefix(20).reversed().map(\.durationSeconds))
        return WorkflowTimingStats(completedDurations: durations, trendSeconds: trend)
    }

    public func estimatedWorkflowCostBreakdown(groupByWorkflow: Bool) -> [WorkflowCostBreakdown] {
        let calendar = Calendar.current
        let now = Date()
        var buckets: [String: (repo: String, workflow: String?, seconds: Int)] = [:]
        for run in runs where calendar.isDate(run.startedAt, equalTo: now, toGranularity: .month) {
            let workflow = groupByWorkflow ? run.workflowName : nil
            let key = workflow.map { "\(run.repo)|\($0)" } ?? run.repo
            let seconds = max(run.durationSeconds, run.liveElapsedSeconds(now: now))
            var bucket = buckets[key] ?? (run.repo, workflow, 0)
            bucket.seconds += seconds
            buckets[key] = bucket
        }
        return buckets.values
            .map { bucket in
                let minutes = Int(ceil(Double(bucket.seconds) / 60.0))
                return WorkflowCostBreakdown(
                    repo: bucket.repo,
                    workflowName: bucket.workflow,
                    minutes: minutes,
                    estimatedCost: Double(minutes) * 0.008
                )
            }
            .sorted { $0.minutes > $1.minutes }
    }

    public func projectedEndOfMonthMinutes(now: Date = Date(), calendar: Calendar = .current) -> Int? {
        guard let usage = actionsUsage else { return nil }
        let day = max(1, calendar.component(.day, from: now))
        guard day >= 5 else { return nil }
        guard let range = calendar.range(of: .day, in: .month, for: now) else { return nil }
        return Int((Double(usage.totalMinutesUsed) / Double(day) * Double(range.count)).rounded(.up))
    }

    public var counts: (all: Int, running: Int, failing: Int) {
        var running = 0, failing = 0
        for r in unmutedRuns(runs) {
            if r.effective.isLive { running += 1 }
            if r.effective.isFailure { failing += 1 }
        }
        return (unmutedRuns(runs).count, running, failing)
    }

    public func loadMock() {
        self.user = MockData.user
        self.runs = MockData.runs
        self.repositories = MockData.repositories.map { settings.applyPreferences(to: $0) }
        self.rateLimit = MockData.rateLimit
        self.actionsUsage = MockData.actionsUsage
        self.actionsUsageAccounts = [ActionsUsageAccount(name: MockData.user.login, isOrg: false, usage: MockData.actionsUsage)]
        self.repositoryRefreshFailures = []
        self.lastActionsUsageRefresh = Date()
        self.lastActionsUsageScopeKey = "mock"
        self.lastRefresh = Date()
        self.isAuthed = true
        self.mockMode = true
        self.longRunAlertsFired = []
    }

    /// Pull saved credentials + Client ID, set them on the client, show the last
    /// saved runs, and start polling if signed in. Runs once per launch; later
    /// calls wait for that run to finish.
    public func bootstrap() async {
        if bootstrapTask == nil {
            bootstrapTask = Task { await performBootstrap() }
        }
        await bootstrapTask?.value
    }

    private func performBootstrap() async {
        let storedID = await auth.clientID()
        stateLog.info("bootstrap — clientID=\(storedID ?? "nil")")
        await applyGitHubClientSettings()
        await client.setClientID(storedID)
        clientIDDraft = storedID ?? ""
        if let creds = await auth.loadCredentials() {
            stateLog.info("bootstrap — token loaded (\(creds.token.count) chars)")
            await client.setToken(creds.token)
            restoreSnapshot()
            isAuthed = true
            startPolling()
        } else {
            stateLog.info("bootstrap — no token in keychain")
        }
    }

    /// Show the runs from the last session until the first refresh lands. They
    /// don't go to `monitor`, so runs that finished while Sprocket was closed
    /// don't notify.
    func restoreSnapshot() {
        guard let data = try? Data(contentsOf: snapshotURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        user = snapshot.user
        repositories = snapshot.repositories.map { settings.applyPreferences(to: $0) }
        runs = snapshot.runs
        lastRefresh = snapshot.savedAt
        savedSnapshot = snapshot
    }

    /// Save only when something changed, so idle polling doesn't write to disk.
    private func saveSnapshot(runs: [WorkflowRun]) {
        guard let user else { return }
        if let saved = savedSnapshot,
           saved.user == user, saved.repositories == repositories, saved.runs == runs { return }
        let snapshot = Snapshot(user: user, repositories: repositories, runs: runs, savedAt: Date())
        do {
            try FileManager.default.createDirectory(
                at: snapshotURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .atomic)
            savedSnapshot = snapshot
        } catch {
            stateLog.info("snapshot save failed — \(error)")
        }
    }

    /// Start background polling. Refreshes immediately, then refreshes every
    /// repo each `pollingCadenceSeconds`. While any run is live, fast-lane ticks
    /// in between refresh only the repos with live runs.
    public func startPolling() {
        guard pollTask == nil else { return }
        stateLog.info("polling started — base=\(self.settings.pollingCadenceSeconds)s fast=\(self.fastLaneSeconds)s")
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.isAuthed else { return }
                if self.isFullRefreshDue() {
                    await self.refresh()
                } else {
                    await self.refreshLiveRepositories()
                }
                if Task.isCancelled { return }
                let interval = self.nextPollInterval()
                // The tolerance lets macOS batch this wakeup with others.
                try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(Double(interval) / 10))
            }
        }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        lastFullRefreshAttempt = nil
    }

    /// Lightweight clock-driven long-run alert checks, independent of polling
    /// and popover visibility. Replaces the old UI timer side effect without
    /// re-rendering the run list every second. Runs only while a run is live;
    /// each refresh restarts it when needed.
    private func startLongRunAlertEvaluation() {
        guard longRunAlertTask == nil else { return }
        longRunAlertTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.isAuthed, self.hasLiveRuns else {
                    self.longRunAlertTask = nil
                    return
                }
                self.evaluateLongRunAlerts(now: Date())
                try? await Task.sleep(for: .seconds(self.longRunAlertIntervalSeconds), tolerance: .seconds(2))
            }
        }
    }

    public func stopLongRunAlertEvaluation() {
        longRunAlertTask?.cancel()
        longRunAlertTask = nil
    }

    public var hasLiveRuns: Bool {
        runs.contains { $0.effective.isLive }
    }

    private var isSavingBattery: Bool {
        settings.batterySaver && ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private var fullRefreshIntervalSeconds: Int {
        isSavingBattery ? max(settings.pollingCadenceSeconds, 300) : settings.pollingCadenceSeconds
    }

    private func isFullRefreshDue(now: Date = Date()) -> Bool {
        guard hasLiveRuns, let last = lastFullRefreshAttempt else { return true }
        // A tick that lands just short of the cadence counts as due; otherwise
        // the full refresh would slip by a whole fast-lane interval.
        return now.timeIntervalSince(last) >= Double(fullRefreshIntervalSeconds - fastLaneSeconds / 2)
    }

    private func nextPollInterval() -> Int {
        let full = fullRefreshIntervalSeconds
        return hasLiveRuns && !isSavingBattery ? min(fastLaneSeconds, full) : full
    }

    public func setPollingCadenceSeconds(_ seconds: Int) {
        guard settings.pollingCadenceSeconds != seconds else { return }
        settings.pollingCadenceSeconds = seconds
        if isPolling {
            stopPolling()
            startPolling()
        }
    }

    public func applyGitHubClientSettings() async {
        hasFetchedUser = false
        await client.setBaseURL(settings.resolvedGitHubAPIBaseURL)
        await client.setUserAgent(settings.resolvedUserAgent)
    }

    /// Drive the GitHub OAuth device flow end-to-end. Saves the resulting
    /// credentials to the Keychain on success, then kicks off a refresh.
    public func signIn(clientID: String) async {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        signInError = nil
        isSigningIn = true
        defer { isSigningIn = false }

        await auth.setClientID(trimmed)
        await client.setClientID(trimmed)
        clientIDDraft = trimmed

        let device: GitHubClient.DeviceCode
        do {
            device = try await client.requestDeviceCode()
        } catch {
            signInError = "Couldn't start device flow: \(error)"
            return
        }

        pendingUserCode = device.userCode
        pendingVerificationURL = device.verificationURI

        // Pre-copy the user code so the user can paste it on the GitHub page.
        copyToPasteboard(device.userCode)

        let started = Date()
        var interval = max(1, device.interval)
        while Date().timeIntervalSince(started) < TimeInterval(device.expiresIn) {
            try? await Task.sleep(for: .seconds(interval))
            do {
                let resp = try await client.pollAccessToken(deviceCode: device.deviceCode)
                guard let token = resp.accessToken else {
                    signInError = "GitHub didn't return a token."
                    pendingUserCode = nil; pendingVerificationURL = nil
                    return
                }
                try? await auth.saveCredentials(AuthCredentials(token: token))
                await client.setToken(token)
                pendingUserCode = nil
                pendingVerificationURL = nil
                isAuthed = true
                startPolling()
                return
            } catch AuthError.authorizationPending {
                continue
            } catch AuthError.slowDown {
                interval += 5
                continue
            } catch AuthError.expiredToken, AuthError.accessDenied {
                signInError = "Sign-in cancelled or expired. Try again."
                pendingUserCode = nil; pendingVerificationURL = nil
                return
            } catch {
                signInError = "Sign-in failed: \(error)"
                pendingUserCode = nil; pendingVerificationURL = nil
                return
            }
        }
        signInError = "Device code expired. Try again."
        pendingUserCode = nil; pendingVerificationURL = nil
    }

    // MARK: - Run actions

    /// Re-run an entire workflow. Optimistically marks the run as queued so
    /// the popover reflects the action immediately; the next refresh will
    /// reconcile against GitHub's actual state.
    public func rerunRun(_ run: WorkflowRun) async {
        guard !mockMode else {
            optimisticallyMarkQueued(runID: run.id)
            return
        }
        do {
            try await client.rerunRun(repo: run.repo, runID: run.id)
            optimisticallyMarkQueued(runID: run.id)
            await refresh()
        } catch {
            lastFetchError = "Re-run failed: \(error)"
            stateLog.info("rerun failed for \(run.repo)#\(run.id) — \(error)")
        }
    }

    /// Re-run only the failed jobs of a workflow.
    public func rerunFailedJobs(_ run: WorkflowRun) async {
        guard !mockMode else {
            optimisticallyMarkQueued(runID: run.id)
            return
        }
        do {
            try await client.rerunFailedJobs(repo: run.repo, runID: run.id)
            optimisticallyMarkQueued(runID: run.id)
            await refresh()
        } catch {
            lastFetchError = "Re-run failed jobs failed: \(error)"
            stateLog.info("rerun-failed-jobs failed for \(run.repo)#\(run.id) — \(error)")
        }
    }

    /// Cancel an in-progress run.
    public func cancelRun(_ run: WorkflowRun) async {
        guard !mockMode else { return }
        do {
            try await client.cancelRun(repo: run.repo, runID: run.id)
            await refresh()
        } catch {
            lastFetchError = "Cancel failed: \(error)"
            stateLog.info("cancel failed for \(run.repo)#\(run.id) — \(error)")
        }
    }

    private func optimisticallyMarkQueued(runID: Int64) {
        guard let idx = runs.firstIndex(where: { $0.id == runID }) else { return }
        let original = runs[idx]
        let now = Date()
        runs[idx] = WorkflowRun(
            id: original.id,
            repo: original.repo,
            workflowName: original.workflowName,
            displayTitle: original.displayTitle,
            branch: original.branch,
            event: original.event,
            status: .queued,
            conclusion: nil,
            runNumber: original.runNumber,
            actor: original.actor,
            actorHue: original.actorHue,
            actorAvatarURL: original.actorAvatarURL,
            startedAt: now,
            updatedAt: now,
            durationSeconds: 0,
            htmlURL: original.htmlURL
        )
    }

    public func signOut() async {
        stopPolling()
        stopLongRunAlertEvaluation()
        await auth.clearCredentials()
        await client.setToken(nil)
        isAuthed = false
        clearSession()
        user = nil
        runs = []
        repositories = []
        rateLimit = nil
        actionsUsage = nil
        actionsUsageAccounts = []
        repositoryRefreshFailures = []
        lastActionsUsageRefresh = nil
        lastActionsUsageScopeKey = nil
        longRunAlertsFired = []
    }

    /// Forget what belongs to the signed-in account besides the published state.
    private func clearSession() {
        hasFetchedUser = false
        savedSnapshot = nil
        try? FileManager.default.removeItem(at: snapshotURL)
        historyPages = [:]
        exhaustedRepos = []
        reposWithMoreHistory = []
        displayLimit = Self.displayChunk
    }

    public func reconfigureOAuthApp() {
        welcomeStep = 2
        pendingUserCode = nil
        pendingVerificationURL = nil
        signInError = nil
        NotificationCenter.default.post(name: Notification.Name("nz.matt.sprocket.showWelcome"), object: nil)
    }

    public func forgetOAuthApp() async {
        await auth.setClientID(nil)
        await client.setClientID(nil)
        clientIDDraft = ""
        signInError = nil
    }

    public func resetAllData() async {
        stopPolling()
        stopLongRunAlertEvaluation()
        isAuthed = false
        await auth.clearCredentials()
        await auth.setClientID(nil)
        settings.resetAll()
        AppSettings.clearCache()
        await client.setToken(nil)
        await applyGitHubClientSettings()
        user = nil
        runs = []
        repositories = []
        rateLimit = nil
        actionsUsage = nil
        actionsUsageAccounts = []
        repositoryRefreshFailures = []
        lastRefresh = nil
        density = settings.density
        orgScope = "All accounts"
        filter = .all
        freeTextFilter = ""
        welcomeStep = 1
        clientIDDraft = ""
        pendingUserCode = nil
        pendingVerificationURL = nil
        isSigningIn = false
        signInError = nil
        lastFetchError = nil
        lastActionsUsageRefresh = nil
        lastActionsUsageScopeKey = nil
        longRunAlertsFired = []
        mockMode = false
        clearSession()
        isLoadingMore = false
        _ = await monitor.ingest([])
    }

    /// Fetch user, recent repos, and recent runs.
    public func refresh() async {
        guard isAuthed else { stateLog.info("refresh skipped — not authed"); return }
        #if canImport(Network)
        if settings.pauseOnNoNetwork && !networkIsOnline {
            stateLog.info("refresh skipped — no network")
            return
        }
        #endif
        lastFullRefreshAttempt = Date()
        lastFetchError = nil
        isRefreshing = true
        defer { isRefreshing = false }
        stateLog.info("refresh started")
        do {
            if !hasFetchedUser {
                let me = try await client.currentUser()
                user = me
                hasFetchedUser = true
                stateLog.info("refresh — user=\(me.login)")
            }
            let repoCap = settings.maxReposToScan
            let perPage = Self.apiPerRepoPage
            let repos = try await discoverRepositories(unmutedTarget: repoCap)
            repositories = repos
            stateLog.info("refresh — \(repos.count) repos")
            let candidates = Array(repos.filter({ $0.watching && !$0.muted }).prefix(repoCap))
            let liveIDs = Dictionary(grouping: runs.filter { $0.effective.isLive }, by: \.repo)
                .mapValues { Set($0.map(\.id)) }
            var fetched: [String: [WorkflowRun]] = [:]
            var failures: [RepositoryRefreshFailure] = []
            await withTaskGroup(of: RepositoryRunPageResult.self) { group in
                for repo in candidates {
                    let pages = historyPages[repo.fullName, default: 1]
                    let live = liveIDs[repo.fullName] ?? []
                    group.addTask { [client] in
                        do {
                            var runs = try await client.listRuns(repo: repo, perPage: perPage, page: 1)
                            var ids = Set(runs.map(\.id))
                            var page = 1
                            // An older run that is still live only finishes in our
                            // list if we re-fetch the page it is on.
                            while page < pages, !live.isSubset(of: ids) {
                                page += 1
                                let older = try await client.listRuns(repo: repo, perPage: perPage, page: page)
                                runs += older.filter { ids.insert($0.id).inserted }
                            }
                            return RepositoryRunPageResult(fullName: repo.fullName, runs: runs, errorMessage: nil)
                        } catch {
                            return RepositoryRunPageResult(fullName: repo.fullName, runs: [], errorMessage: String(describing: error))
                        }
                    }
                }
                for await result in group {
                    if let message = result.errorMessage {
                        failures.append(RepositoryRefreshFailure(repository: result.fullName, message: message))
                    } else {
                        fetched[result.fullName] = result.runs
                    }
                }
            }
            guard isAuthed else { return }
            repositoryRefreshFailures = failures.sorted { $0.repository < $1.repository }
            // A repo that leaves the scan loses its runs, so it starts over at page 1.
            let scanned = Set(candidates.map(\.fullName))
            historyPages = historyPages.filter { scanned.contains($0.key) }
            exhaustedRepos.formIntersection(scanned)
            let held = Dictionary(grouping: runs, by: \.repo)
            var allRuns = failures.flatMap { held[$0.repository] ?? [] }
            var newestPages = allRuns
            for (repo, page) in fetched {
                allRuns += keepingHistory(of: repo, held: held[repo] ?? [], fetched: page)
                newestPages += page.prefix(perPage)
            }
            reposWithMoreHistory = Set(fetched.filter { $0.value.count >= perPage }.keys).subtracting(exhaustedRepos)
            let sorted = allRuns.sorted { $0.startedAt > $1.startedAt }
            self.runs = sorted
            saveSnapshot(runs: newestPages.sorted { $0.startedAt > $1.startedAt })
            let events = await monitor.ingest(sorted)
            self.rateLimit = await client.rateLimit
            await refreshActionsUsageForCurrentScopeIfNeeded()
            self.lastRefresh = Date()
            stateLog.info("refresh OK — \(allRuns.count) runs, \(events.count) state changes")
            if !events.isEmpty { onStateChanges?(events) }
            evaluateLongRunAlerts(now: Date())
            startLongRunAlertEvaluation()
        } catch {
            lastFetchError = "\(error)"
            repositoryRefreshFailures = []
            stateLog.info("refresh failed — \(error)")
        }
    }

    /// Combine freshly fetched runs with the older pages already loaded for a
    /// repo, holding exactly the pages `historyPages` says we have. New runs push
    /// the oldest ones onto the next page, so the next load picks them up again.
    private func keepingHistory(of repo: String, held: [WorkflowRun], fetched: [WorkflowRun]) -> [WorkflowRun] {
        let pages = historyPages[repo, default: 1]
        guard pages > 1, fetched.count >= Self.apiPerRepoPage,
              let oldest = fetched.map(\.createdAt).min() else { return fetched }
        let ids = Set(fetched.map(\.id))
        let older = held
            .filter { $0.createdAt <= oldest && !ids.contains($0.id) }
            .sorted { $0.createdAt > $1.createdAt }
        let combined = fetched + older
        let limit = pages * Self.apiPerRepoPage
        if combined.count > limit { exhaustedRepos.remove(repo) }
        return Array(combined.prefix(limit))
    }

    /// Fast-lane refresh: re-fetch only the repos that have a live run and merge
    /// the results into the current snapshot. Failures wait for the next full
    /// refresh, which reports them.
    func refreshLiveRepositories() async {
        guard isAuthed else { return }
        #if canImport(Network)
        if settings.pauseOnNoNetwork && !networkIsOnline { return }
        #endif
        let liveRepos = Set(runs.filter { $0.effective.isLive }.map(\.repo))
        let candidates = repositories.filter { $0.watching && !$0.muted && liveRepos.contains($0.fullName) }
        guard !candidates.isEmpty else { return }
        let fullRefreshAtStart = lastFullRefreshAttempt

        var fetched: [WorkflowRun] = []
        await withTaskGroup(of: [WorkflowRun].self) { group in
            for repo in candidates {
                group.addTask { [client] in
                    (try? await client.listRuns(repo: repo, perPage: Self.apiPerRepoPage, page: 1)) ?? []
                }
            }
            for await page in group { fetched.append(contentsOf: page) }
        }
        // A full refresh that started meanwhile has newer data; don't overwrite it.
        guard isAuthed, !fetched.isEmpty, lastFullRefreshAttempt == fullRefreshAtStart else { return }

        var byID = Dictionary(runs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for run in fetched { byID[run.id] = run }
        let merged = byID.values.sorted { $0.startedAt > $1.startedAt }
        rateLimit = await client.rateLimit
        guard merged != runs else { return }
        runs = merged
        let events = await monitor.ingest(merged)
        stateLog.info("fast lane — \(candidates.count) repos, \(events.count) state changes")
        if !events.isEmpty { onStateChanges?(events) }
        startLongRunAlertEvaluation()
    }

    /// Reveal the next chunk of older runs to the UI. First grows `displayLimit`
    /// from the buffered runs we already have; only fetches the next page from
    /// the GitHub API if the buffer is exhausted. Idempotent if already loading
    /// or if there's nothing more to show.
    public func loadMoreRuns() async {
        guard isAuthed, !mockMode else { return }
        guard !isLoadingMore, hasMoreHistory else { return }

        let nextLimit = displayLimit + Self.displayChunk

        // First try to grow purely from the buffer we already have.
        if visibleRuns.count >= nextLimit || reposWithMoreHistory.isEmpty {
            displayLimit = nextLimit
            stateLog.info("loadMore — revealed from buffer, displayLimit=\(self.displayLimit)")
            return
        }

        isLoadingMore = true
        defer { isLoadingMore = false }

        let perPage = Self.apiPerRepoPage
        let candidateNames = reposWithMoreHistory
        let candidates = repositories.filter {
            $0.watching && !$0.muted && candidateNames.contains($0.fullName)
        }
        stateLog.info("loadMore — fetching older runs from \(candidates.count) repos")

        var newRuns: [WorkflowRun] = []
        var stillMore: Set<String> = []
        var failures: [RepositoryRefreshFailure] = []
        await withTaskGroup(of: RepositoryRunPageResult.self) { group in
            for repo in candidates {
                let nextPage = historyPages[repo.fullName, default: 1] + 1
                group.addTask { [client] in
                    do {
                        let page = try await client.listRuns(repo: repo, perPage: perPage, page: nextPage)
                        return RepositoryRunPageResult(fullName: repo.fullName, runs: page, errorMessage: nil)
                    } catch {
                        return RepositoryRunPageResult(fullName: repo.fullName, runs: [], errorMessage: String(describing: error))
                    }
                }
            }
            for await result in group {
                if let message = result.errorMessage {
                    failures.append(RepositoryRefreshFailure(repository: result.fullName, message: message))
                    continue
                }
                newRuns.append(contentsOf: result.runs)
                historyPages[result.fullName, default: 1] += 1
                if result.runs.count >= perPage {
                    stillMore.insert(result.fullName)
                } else {
                    exhaustedRepos.insert(result.fullName)
                }
            }
        }
        guard isAuthed else { return }
        if !failures.isEmpty {
            mergeRepositoryRefreshFailures(failures)
        }

        if !newRuns.isEmpty {
            var byID: [Int64: WorkflowRun] = Dictionary(uniqueKeysWithValues: runs.map { ($0.id, $0) })
            for run in newRuns { byID[run.id] = run }
            runs = byID.values.sorted { $0.startedAt > $1.startedAt }
        }
        reposWithMoreHistory = stillMore
        displayLimit = nextLimit
        rateLimit = await client.rateLimit
        stateLog.info("loadMore OK — +\(newRuns.count) runs, displayLimit=\(self.displayLimit), \(stillMore.count) repos still have history")
    }

    public func togglePinned(_ run: WorkflowRun) {
        settings.togglePinned(run)
    }

    private func shouldRefreshActionsUsage(for owners: [ActionsUsageOwner]) -> Bool {
        if lastActionsUsageScopeKey != actionsUsageScopeKey(owners) { return true }
        guard let lastActionsUsageRefresh else { return true }
        return Date().timeIntervalSince(lastActionsUsageRefresh) >= 60 * 60
    }

    private func discoverRepositories(unmutedTarget: Int) async throws -> [Repository] {
        var repositories: [Repository] = []
        var seen: Set<Int64> = []

        for page in 1...Self.repoDiscoveryPageLimit {
            let pageRepos = try await client.listRepos(perPage: Self.repoDiscoveryPerPage, page: page)
                .map { settings.applyPreferences(to: $0) }
            for repository in pageRepos where !seen.contains(repository.id) {
                seen.insert(repository.id)
                repositories.append(repository)
            }

            let availableToPoll = repositories.filter { $0.watching && !$0.muted }.count
            if availableToPoll >= unmutedTarget || pageRepos.count < Self.repoDiscoveryPerPage {
                break
            }
        }

        return repositories
    }

    private func mergeRepositoryRefreshFailures(_ failures: [RepositoryRefreshFailure]) {
        var keyed = Dictionary(uniqueKeysWithValues: repositoryRefreshFailures.map { ($0.repository, $0) })
        for failure in failures {
            keyed[failure.repository] = failure
        }
        repositoryRefreshFailures = keyed.values.sorted { $0.repository < $1.repository }
    }

    private var shouldFetchActionsUsageForCurrentScope: Bool {
        guard let user else { return false }
        let owners = actionsUsageOwners(for: user, repositories: repositories)
        let known = Set(actionsUsageAccounts.map(\.id))
        return owners.contains { !known.contains($0.key) }
    }

    private func refreshActionsUsageForCurrentScopeIfNeeded() async {
        guard let user else { return }
        let owners = actionsUsageOwners(for: user, repositories: repositories)
        if shouldRefreshActionsUsage(for: owners) {
            await refreshActionsUsage(for: owners)
        } else {
            applyActionsUsageForCurrentScope()
        }
    }

    private func refreshActionsUsageForCurrentScope() async {
        guard let user else { return }
        await refreshActionsUsage(for: actionsUsageOwners(for: user, repositories: repositories))
    }

    private func refreshActionsUsage(for owners: [ActionsUsageOwner]) async {
        let accounts = await fetchActionsUsageAccounts(for: owners)
        mergeActionsUsageAccounts(accounts)
        applyActionsUsageForCurrentScope()
        self.lastActionsUsageRefresh = Date()
        self.lastActionsUsageScopeKey = actionsUsageScopeKey(owners)
    }

    private func actionsUsageOwners(for user: GitHubUser, repositories: [Repository]) -> [ActionsUsageOwner] {
        if orgScope == "Personal" || orgScope == user.login {
            return [ActionsUsageOwner(name: user.login, isOrg: false)]
        }
        let orgOwners = Set(
            repositories
                .map(\.org)
                .filter { $0 != "Personal" && $0 != user.login }
        )
        if orgScope == "All organizations" {
            return orgOwners.sorted().map { ActionsUsageOwner(name: $0, isOrg: true) }
        }
        if orgScope != "All accounts" && orgScope != "Personal" {
            return [ActionsUsageOwner(name: orgScope, isOrg: true)]
        }
        return [ActionsUsageOwner(name: user.login, isOrg: false)]
            + orgOwners.sorted().map { ActionsUsageOwner(name: $0, isOrg: true) }
    }

    private func fetchActionsUsageAccounts(for owners: [ActionsUsageOwner]) async -> [ActionsUsageAccount] {
        var accounts: [ActionsUsageAccount] = []
        for owner in owners {
            do {
                if let usage = try await client.fetchActionsUsage(for: owner.name, isOrg: owner.isOrg) {
                    accounts.append(ActionsUsageAccount(name: owner.name, isOrg: owner.isOrg, usage: usage))
                }
            } catch {
                stateLog.info("actions usage failed for \(owner.key) — \(error)")
            }
        }
        return accounts
    }

    private func mergeActionsUsageAccounts(_ accounts: [ActionsUsageAccount]) {
        var keyed = Dictionary(uniqueKeysWithValues: actionsUsageAccounts.map { ($0.id, $0) })
        for account in accounts {
            keyed[account.id] = account
        }
        actionsUsageAccounts = keyed.values.sorted { $0.id < $1.id }
        evaluateUsageAlerts()
    }

    private func evaluateUsageAlerts() {
        let prefs = settings.notificationPreferences
        guard prefs.actionsUsageAlerts, !prefs.actionsUsageThresholds.isEmpty else { return }
        var tracker = settings.usageAlertTracker
        let snapshot = tracker
        let planned = tracker.evaluate(
            accounts: actionsUsageAccounts,
            thresholds: prefs.actionsUsageThresholds,
            isQuiet: prefs.isInQuietHours()
        )
        if tracker != snapshot {
            settings.usageAlertTracker = tracker
        }
        if !planned.isEmpty {
            onUsageAlerts?(planned)
        }
    }

    public func evaluateLongRunAlerts(now: Date = Date()) {
        let prefs = settings.notificationPreferences
        guard prefs.longRunAlerts, prefs.longRunAlertPercent > 0, !prefs.isInQuietHours(now: now) else { return }
        longRunAlertsFired.formIntersection(runs.filter { $0.effective.isLive }.map(\.id))
        var planned: [PlannedNotification] = []
        for run in runs where run.effective == .running && !longRunAlertsFired.contains(run.id) {
            let stats = timingStats(for: run)
            guard let average = stats.averageSeconds, average > 0 else { continue }
            let elapsed = run.runningSeconds(now: now)
            let threshold = average + (average * prefs.longRunAlertPercent / 100)
            guard elapsed >= threshold else { continue }
            if prefs.myRunsOnly,
               user?.login.caseInsensitiveCompare(run.actor) != .orderedSame {
                continue
            }
            longRunAlertsFired.insert(run.id)
            planned.append(.longRunning(run, averageSeconds: average, elapsedSeconds: elapsed))
        }
        if !planned.isEmpty {
            onUsageAlerts?(planned)
        }
    }

    private func applyActionsUsageForCurrentScope() {
        guard let user else {
            actionsUsage = nil
            return
        }
        let ownerKeys = Set(actionsUsageOwners(for: user, repositories: repositories).map(\.key))
        let usages = actionsUsageAccounts
            .filter { ownerKeys.contains($0.id) }
            .map(\.usage)
        actionsUsage = ActionsUsage.aggregate(usages)
    }

    private func actionsUsageScopeKey(_ owners: [ActionsUsageOwner]) -> String {
        owners.map(\.key).joined(separator: "|")
    }

    private func copyToPasteboard(_ string: String) {
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }

    private func unmutedRuns(_ runs: [WorkflowRun]) -> [WorkflowRun] {
        runs.filter { !settings.isRepositoryMuted($0.repo) }
    }
}

private struct ActionsUsageOwner: Sendable, Hashable {
    let name: String
    let isOrg: Bool

    var key: String {
        "\(isOrg ? "org" : "user"):\(name)"
    }
}

/// The last refresh, saved to disk so the next launch has runs to show.
private struct Snapshot: Codable {
    let user: GitHubUser
    let repositories: [Repository]
    let runs: [WorkflowRun]
    let savedAt: Date
}

private struct RepositoryRunPageResult: Sendable {
    let fullName: String
    let runs: [WorkflowRun]
    let errorMessage: String?
}
