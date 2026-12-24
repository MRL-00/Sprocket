import Foundation
import Testing
@testable import SprocketKit

@Suite("Actions usage", .serialized)
struct ActionsUsageTests {
    @Test("decodes GitHub billing response")
    func decodesBillingResponse() throws {
        let json = """
        {
          "total_minutes_used": 305,
          "total_paid_minutes_used": 0,
          "included_minutes": 3000,
          "minutes_used_breakdown": {
            "UBUNTU": 205,
            "MACOS": 10,
            "WINDOWS": 90
          }
        }
        """

        let usage = try JSONDecoder().decode(ActionsUsage.self, from: Data(json.utf8))

        #expect(usage.totalMinutesUsed == 305)
        #expect(usage.paidMinutesUsed == 0)
        #expect(usage.includedMinutes == 3_000)
        #expect(usage.breakdown["UBUNTU"] == 205)
        #expect(usage.breakdown["MACOS"] == 10)
        #expect(usage.breakdown["WINDOWS"] == 90)
    }

    @Test("calculates budget fraction and over-budget state")
    func budgetCalculations() {
        let under = ActionsUsage(totalMinutesUsed: 305, includedMinutes: 3_000, paidMinutesUsed: 0, breakdown: [:])
        #expect(abs(under.fraction - (305.0 / 3_000.0)) < 0.0001)
        #expect(!under.isOverBudget)

        let over = ActionsUsage(totalMinutesUsed: 3_250, includedMinutes: 3_000, paidMinutesUsed: 250, breakdown: [:])
        #expect(over.fraction > 1)
        #expect(over.isOverBudget)

        let unlimited = ActionsUsage(totalMinutesUsed: 100, includedMinutes: 0, paidMinutesUsed: 100, breakdown: [:])
        #expect(unlimited.fraction == 0)
    }

    @Test("aggregates multiple billing accounts")
    func aggregatesMultipleAccounts() throws {
        let personal = ActionsUsage(
            totalMinutesUsed: 7,
            includedMinutes: 2_000,
            paidMinutesUsed: 0,
            breakdown: ["UBUNTU": 7]
        )
        let org = ActionsUsage(
            totalMinutesUsed: 412,
            includedMinutes: 3_000,
            paidMinutesUsed: 12,
            breakdown: ["UBUNTU": 200, "MACOS": 212]
        )

        let aggregate = try #require(ActionsUsage.aggregate([personal, org]))
        #expect(aggregate.totalMinutesUsed == 419)
        #expect(aggregate.includedMinutes == 5_000)
        #expect(aggregate.paidMinutesUsed == 12)
        #expect(aggregate.breakdown["UBUNTU"] == 207)
        #expect(aggregate.breakdown["MACOS"] == 212)
        #expect(ActionsUsage.aggregate([]) == nil)
    }

    @Test("estimates hosted-runner cost from runner breakdown")
    func estimatesHostedRunnerCost() {
        let usage = ActionsUsage(
            totalMinutesUsed: 130,
            includedMinutes: 2_000,
            paidMinutesUsed: 0,
            breakdown: ["UBUNTU": 10, "WINDOWS": 10, "MACOS": 10]
        )

        #expect(abs(usage.estimatedHostedRunnerCost - 1.04) < 0.0001)
        #expect(usage.runnerCostBreakdown.map(\.runner) == ["macOS", "Windows", "Linux"])
    }

    @Test("billing access denial returns nil")
    func billingAccessDeniedReturnsNil() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/users/mattnz/settings/billing/usage/summary")
            #expect(request.url?.query == "product=actions")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 403,
                httpVersion: nil,
                headerFields: [
                    "X-RateLimit-Remaining": "4999",
                    "X-RateLimit-Limit": "5000",
                    "X-RateLimit-Reset": "1770000000",
                ]
            )!
            return (Data(#"{"message":"Resource not accessible by personal access token"}"#.utf8), response)
        }

        let client = GitHubClient(
            config: GitHubClientConfig(baseURL: URL(string: "https://api.example.test")!),
            session: session
        )

        let usage = try await client.fetchActionsUsage(for: "mattnz", isOrg: false)
        #expect(usage == nil)
    }

    @Test("decodes current billing usage summary endpoint")
    func decodesBillingUsageSummaryEndpoint() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/users/mattnz/settings/billing/usage/summary")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "X-RateLimit-Remaining": "4999",
                    "X-RateLimit-Limit": "5000",
                    "X-RateLimit-Reset": "1770000000",
                ]
            )!
            let body = """
            {
              "timePeriod": { "year": 2026, "month": 5 },
              "user": "mattnz",
              "product": "Actions",
              "usageItems": [
                {
                  "product": "Actions",
                  "sku": "actions_linux",
                  "grossQuantity": 7.0,
                  "discountQuantity": 7.0,
                  "netQuantity": 0.0,
                  "grossAmount": 0.042,
                  "discountAmount": 0.042,
                  "netAmount": 0.0,
                  "pricePerUnit": 0.006,
                  "unitType": "minutes"
                },
                {
                  "product": "Actions",
                  "sku": "actions_macos",
                  "grossQuantity": 2.2,
                  "netQuantity": 1.2,
                  "unitType": "minutes"
                }
              ]
            }
            """
            return (Data(body.utf8), response)
        }

        let client = GitHubClient(
            config: GitHubClientConfig(baseURL: URL(string: "https://api.example.test")!),
            session: session
        )

        let usage = try #require(try await client.fetchActionsUsage(for: "mattnz", isOrg: false))
        // 7 Linux minutes (1x) + 2.2 macOS minutes (10x) = 29 weighted minutes,
        // which matches GitHub's quota accounting against `included_minutes`.
        #expect(usage.totalMinutesUsed == 29)
        #expect(usage.includedMinutes == 2_000)
        // Paid: 1.2 macOS minutes * 10 = 12 weighted paid minutes.
        #expect(usage.paidMinutesUsed == 12)
        // Breakdown is reported as raw minutes per runner, not weighted.
        #expect(usage.breakdown["UBUNTU"] == 7)
        #expect(usage.breakdown["MACOS"] == 3)
    }

    @Test("workflow run polling stores ETags and reuses cached data on 304")
    func workflowRunPollingUsesETagCache() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        var requestCount = 0
        StubURLProtocol.handler = { request in
            requestCount += 1
            #expect(request.url?.path == "/repos/acme/app/actions/runs")

            if requestCount == 1 {
                #expect(request.value(forHTTPHeaderField: "If-None-Match") == nil)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "ETag": #""runs-v1""#,
                        "X-RateLimit-Remaining": "4999",
                        "X-RateLimit-Limit": "5000",
                        "X-RateLimit-Reset": "1770000000",
                    ]
                )!
                return (Data(Self.workflowRunsBody(id: 42).utf8), response)
            }

            #expect(request.value(forHTTPHeaderField: "If-None-Match") == #""runs-v1""#)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 304,
                httpVersion: nil,
                headerFields: [
                    "X-RateLimit-Remaining": "4998",
                    "X-RateLimit-Limit": "5000",
                    "X-RateLimit-Reset": "1770000000",
                ]
            )!
            return (Data(), response)
        }

        let client = GitHubClient(
            config: GitHubClientConfig(baseURL: URL(string: "https://api.example.test")!),
            session: session
        )
        let repo = Repository(
            id: 1,
            fullName: "acme/app",
            org: "acme",
            isArchived: false,
            isFork: false,
            watching: true,
            muted: false
        )

        let first = try await client.listRuns(repo: repo)
        let second = try await client.listRuns(repo: repo)

        #expect(requestCount == 2)
        #expect(first.map(\.id) == [42])
        #expect(second.map(\.id) == [42])
    }

    @Test("repository listing supports pagination")
    func repositoryListingSupportsPagination() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/user/repos")
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            #expect(query["per_page"] == "100")
            #expect(query["page"] == "3")
            #expect(query["affiliation"] == "owner,collaborator,organization_member")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "X-RateLimit-Remaining": "4999",
                    "X-RateLimit-Limit": "5000",
                    "X-RateLimit-Reset": "1770000000",
                ]
            )!
            let body = """
            [
              {
                "id": 1,
                "full_name": "acme/app",
                "archived": false,
                "fork": false,
                "owner": { "login": "acme" }
              }
            ]
            """
            return (Data(body.utf8), response)
        }

        let client = GitHubClient(
            config: GitHubClientConfig(baseURL: URL(string: "https://api.example.test")!),
            session: session
        )

        let repos = try await client.listRepos(perPage: 500, page: 3)
        #expect(repos.map(\.fullName) == ["acme/app"])
    }

    @MainActor
    @Test("fast lane polls only repos with live runs and reports the finish")
    func fastLanePollsOnlyLiveRepositories() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        var paths: [String] = []
        StubURLProtocol.handler = { request in
            paths.append(request.url!.path)
            let runID = request.url!.path.contains("/acme/live/") ? 1 : 2
            var body = Self.workflowRunsBody(id: runID)
            body = body.replacingOccurrences(of: #""queued""#, with: #""completed""#)
            body = body.replacingOccurrences(of: #""conclusion": null"#, with: #""conclusion": "failure""#)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
        let suite = "sprocket.tests.fastlane"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.pauseOnNoNetwork = false
        let state = AppState(
            settings: settings,
            client: GitHubClient(
                config: GitHubClientConfig(baseURL: URL(string: "https://api.example.test")!),
                session: URLSession(configuration: config)
            )
        )
        func run(_ id: Int64, _ repo: String, _ status: RunStatus) -> WorkflowRun {
            WorkflowRun(
                id: id, repo: repo, workflowName: "CI", displayTitle: "", branch: "main", event: "push",
                status: status, conclusion: status == .completed ? .success : nil, runNumber: 1,
                actor: "mattnz", actorHue: 0, startedAt: Date(), updatedAt: Date(), durationSeconds: 0,
                htmlURL: URL(string: "https://example.com")!
            )
        }
        state.isAuthed = true
        state.repositories = ["acme/live", "acme/idle"].enumerated().map { index, name in
            Repository(id: Int64(index), fullName: name, org: "acme", isArchived: false, isFork: false,
                       watching: true, muted: false)
        }
        state.runs = [run(1, "acme/live", .inProgress), run(2, "acme/idle", .completed)]
        await state.monitor.ingest(state.runs)
        var events: [RunStateChange] = []
        state.onStateChanges = { events += $0 }

        await state.refreshLiveRepositories()

        #expect(paths == ["/repos/acme/live/actions/runs"])
        #expect(Set(state.runs.map(\.id)) == [1, 2])
        #expect(!state.hasLiveRuns)
        #expect(events.count == 1)
        guard case .failed(let finished) = events.first else {
            Issue.record("expected .failed, got \(events)")
            return
        }
        #expect(finished.id == 1)
    }

    @MainActor
    private func makeState(serving server: FakeHistoryServer, snapshotURL: URL) -> AppState {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.handler = server.respond
        let settings = AppSettings(defaults: UserDefaults(suiteName: "sprocket.tests.paged")!)
        settings.pauseOnNoNetwork = false
        return AppState(
            settings: settings,
            client: GitHubClient(
                config: GitHubClientConfig(baseURL: URL(string: "https://api.example.test")!),
                session: URLSession(configuration: config)
            ),
            snapshotURL: snapshotURL
        )
    }

    @MainActor
    @Test("refresh keeps loaded history without gaps and finishes older live runs")
    func refreshKeepsLoadedHistory() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        // Run 12 is live and sits on page 2 of 20 runs.
        let server = FakeHistoryServer(runs: (1...20).reversed().map { (id: $0, live: $0 == 12) })
        let state = makeState(serving: server, snapshotURL: file)
        state.isAuthed = true

        await state.refresh()
        await state.loadMoreRuns()
        #expect(state.runs.map(\.id) == Array((11...20).reversed()))

        // Two new runs arrive, run 12 finishes, and run 15 is deleted.
        server.runs = [(22, false), (21, false)] + server.runs.filter { $0.id != 15 }.map { ($0.id, false) }
        await state.refresh()
        #expect(state.runs.map(\.id) == [22, 21, 20, 19, 18, 17, 16, 14, 13, 12])
        #expect(!state.hasLiveRuns)

        // Nothing is live now, so a refresh only needs page 1.
        server.requests = []
        await state.refresh()
        #expect(server.requests.filter { $0.contains("actions/runs") } == ["/repos/acme/app/actions/runs#1"])
        #expect(!server.requests.contains("/user#1"))

        await state.loadMoreRuns()
        #expect(state.runs.map(\.id) == [22, 21, 20, 19, 18, 17, 16, 14, 13, 12, 11, 10, 9, 8, 7])
    }

    @MainActor
    @Test("the last refresh is shown on the next launch")
    func snapshotSurvivesRelaunch() async {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("snapshot.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let server = FakeHistoryServer(runs: (1...8).reversed().map { (id: $0, live: false) })
        let first = makeState(serving: server, snapshotURL: file)
        first.isAuthed = true
        await first.refresh()

        let relaunched = makeState(serving: server, snapshotURL: file)
        relaunched.restoreSnapshot()
        #expect(relaunched.runs == first.runs)
        #expect(relaunched.runs.map(\.id) == [8, 7, 6, 5, 4])
        #expect(relaunched.user?.login == "mattnz")
        #expect(relaunched.repositories.map(\.fullName) == ["acme/app"])
    }

    private static func workflowRunsBody(id: Int) -> String {
        """
        {
          "workflow_runs": [
            {
              "id": \(id),
              "name": "CI",
              "display_title": "Run tests",
              "head_branch": "main",
              "event": "push",
              "status": "queued",
              "conclusion": null,
              "run_number": 7,
              "run_started_at": "2026-05-07T01:02:03Z",
              "updated_at": "2026-05-07T01:02:03Z",
              "html_url": "https://github.com/acme/app/actions/runs/\(id)",
              "actor": {
                "login": "mattnz",
                "id": 123,
                "avatar_url": "https://avatars.example.test/u/123"
              }
            }
          ]
        }
        """
    }
}

/// Serves `/user`, one repo, and its runs (newest first), five per page.
private final class FakeHistoryServer: @unchecked Sendable {
    var runs: [(id: Int, live: Bool)]
    var requests: [String] = []

    init(runs: [(id: Int, live: Bool)]) {
        self.runs = runs
    }

    func respond(to request: URLRequest) -> (Data, HTTPURLResponse) {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let page = query.first { $0.name == "page" }?.value.flatMap(Int.init) ?? 1
        requests.append("\(url.path)#\(page)")
        var status = 200
        var body = ""
        switch url.path {
        case "/user":
            body = #"{"login": "mattnz", "name": null, "id": 1, "avatar_url": null}"#
        case "/user/repos":
            body = #"[{"id": 1, "full_name": "acme/app", "archived": false, "fork": false, "owner": {"login": "acme"}}]"#
        case "/repos/acme/app/actions/runs":
            let items = runs.dropFirst((page - 1) * 5).prefix(5).map { run in
                let time = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(run.id * 60)))
                return """
                {"id": \(run.id), "status": "\(run.live ? "in_progress" : "completed")",
                 "conclusion": \(run.live ? "null" : "\"success\""), "created_at": "\(time)",
                 "html_url": "https://example.com/\(run.id)"}
                """
            }
            body = "{\"workflow_runs\": [\(items.joined(separator: ","))]}"
        default:
            status = 404
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Data, HTTPURLResponse))?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
