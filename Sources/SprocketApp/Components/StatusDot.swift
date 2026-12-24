import SwiftUI
import AppKit
import SprocketKit

struct StatusDot: View {
    let status: EffectiveStatus
    var size: CGFloat = 9

    var body: some View {
        let c = Color.forStatus(status)
        ZStack {
            if status == .running {
                PulseRing(color: c)
                Circle()
                    .fill(c)
                    .frame(width: size * 0.6, height: size * 0.6)
            } else {
                Circle().fill(c)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Expanding ring behind a running dot. Core Animation runs it in the window
/// server; driving it from SwiftUI re-rendered the popover on every display
/// frame, even while the popover was closed.
private struct PulseRing: NSViewRepresentable {
    let color: Color

    func makeNSView(context: Context) -> PulseView { PulseView() }

    func updateNSView(_ nsView: PulseView, context: Context) {
        nsView.ring.backgroundColor = NSColor(color).withAlphaComponent(0.25).cgColor
    }

    final class PulseView: NSView {
        let ring = CALayer()

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = false
            ring.opacity = 0
            layer?.addSublayer(ring)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.bounds = bounds
            ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
            ring.cornerRadius = bounds.width / 2
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, ring.animation(forKey: "pulse") == nil else { return }
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.5
            scale.toValue = 2.4
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.8
            fade.toValue = 0
            let pulse = CAAnimationGroup()
            pulse.animations = [scale, fade]
            pulse.duration = 1.4
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pulse.isRemovedOnCompletion = false
            ring.add(pulse, forKey: "pulse")
        }
    }
}
