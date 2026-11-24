import SwiftUI
import AppKit
import NemsAgents
import NemsProtocol

/// Small, quiet agent state marker. Only "needs you" uses the strong accent color.
struct AgentIndicator: View {
    let state: AgentState
    var size: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// One turn of the working spinner.
    private static let spinDuration: TimeInterval = 1.6

    var body: some View {
        Group {
            switch state {
            case .blocked:
                Circle()
                    .fill(Theme.alert)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Theme.alert.opacity(0.18)).padding(-size * 0.3))
            case .working:
                // Core Animation turns it in the render server: no SwiftUI update per
                // frame, which with a dozen working agents kept the main thread busy.
                SpinnerRing(color: NSColor(Theme.working), lineWidth: max(1.5, size * 0.2), duration: Self.spinDuration, isAnimating: !reduceMotion)
                    .frame(width: size, height: size)
            case .idle:
                // Present but at rest: a quiet hollow ring.
                Circle()
                    .strokeBorder(Theme.idle, lineWidth: max(1.5, size * 0.18))
                    .frame(width: size, height: size)
            case .error:
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: size + 1))
                    .foregroundStyle(.white, Theme.alert)
            case .done:
                if size >= 10 {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: size))
                        .foregroundStyle(.white, Theme.done)
                } else {
                    Circle().fill(Theme.done).frame(width: size, height: size)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(state.label)
    }
}

/// Three quarters of a ring, turned by a Core Animation rotation.
private struct SpinnerRing: NSViewRepresentable {
    let color: NSColor
    let lineWidth: CGFloat
    let duration: TimeInterval
    let isAnimating: Bool

    func makeNSView(context: Context) -> SpinnerRingView { SpinnerRingView() }

    func updateNSView(_ view: SpinnerRingView, context: Context) {
        view.configure(color: color, lineWidth: lineWidth, duration: duration, isAnimating: isAnimating)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SpinnerRingView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 8, height: proposal.height ?? 8)
    }
}

final class SpinnerRingView: NSView {
    private let ring = CAShapeLayer()
    private var color = NSColor.controlAccentColor
    private var duration: TimeInterval = 1.6
    private var isAnimating = true
    private static let key = "spin"

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        ring.fillColor = nil
        ring.lineCap = .round
        ring.strokeEnd = 0.75
        layer?.addSublayer(ring)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(color: NSColor, lineWidth: CGFloat, duration: TimeInterval, isAnimating: Bool) {
        self.color = color
        ring.lineWidth = lineWidth
        if self.duration != duration || self.isAnimating != isAnimating {
            self.duration = duration
            self.isAnimating = isAnimating
            ring.removeAnimation(forKey: Self.key)
        }
        applyColor()
        needsLayout = true
        startIfNeeded()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        let inset = ring.lineWidth / 2
        ring.path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    /// Animations are dropped when a layer leaves its window; a row moved in a list
    /// gets its spin back here.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        startIfNeeded()
    }

    private func applyColor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance { ring.strokeColor = color.cgColor }
        CATransaction.commit()
    }

    private func startIfNeeded() {
        guard isAnimating, window != nil, ring.animation(forKey: Self.key) == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        // Clockwise: layers on macOS have y up, so the angle goes negative.
        spin.toValue = -Double.pi * 2
        spin.duration = duration
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        ring.add(spin, forKey: Self.key)
    }
}

/// Count badge for "needs you", as on workspace rows.
struct NeedsYouBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(Theme.alert, in: Capsule())
            .accessibilityLabel("\(count) \(count == 1 ? "agent needs" : "agents need") you")
    }
}

/// The one indicator a sidebar row shows for its agents.
struct AgentSummaryIndicator: View {
    let summary: AgentSummary

    var body: some View {
        if summary.needsYou > 0 {
            NeedsYouBadge(count: summary.needsYou)
        } else if let state = summary.mostUrgent {
            AgentIndicator(state: state, size: 8)
                .help("\(summary.count(of: state)) \(state.label.lowercased())")
        }
    }
}

/// "14 min" style duration since an agent entered its state; refreshes on its own.
struct ElapsedText: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(Self.format(context.date.timeIntervalSince(since)))
        }
    }

    static func format(_ interval: TimeInterval) -> String {
        let minutes = Int(interval / 60)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        return hours < 24 ? "\(hours) h" : "\(hours / 24) d"
    }
}

/// An agent's mark: its logo when the asset catalog has one (`agent-claude`, ...), else a
/// badge in the agent's color, with its state as a small dot in the corner.
struct AgentBadge: View {
    /// Catalog id ("claude") or a display name.
    let agent: String
    var state: AgentState?
    var size: CGFloat = 22

    private var id: String { AgentCatalog.canonicalID(agent) ?? agent.lowercased() }

    var body: some View {
        mark
            .frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                if let state {
                    AgentIndicator(state: state, size: size * 0.36)
                        .padding(1.5)
                        .background(Circle().fill(Theme.paneBackground))
                        .offset(x: size * 0.16, y: size * 0.16)
                }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var mark: some View {
        if let logo = NSImage(named: "agent-\(id)") {
            Image(nsImage: logo)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: size * 0.26))
        } else {
            let style = Self.style(for: id)
            RoundedRectangle(cornerRadius: size * 0.26)
                .fill(style.color.gradient)
                .overlay {
                    Text(style.glyph)
                        .font(.system(size: size * (style.glyph.count > 1 ? 0.42 : 0.56), weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
        }
    }

    /// Brand-ish colors and a mark per agent; others get their initial.
    private static func style(for id: String) -> (color: Color, glyph: String) {
        switch id {
        case "claude": (Color(hex: "#D97757"), "✻")
        case "codex": (Color(hex: "#1F1F1F"), "◎")
        case "gemini": (Color(hex: "#4C7DF0"), "✦")
        case "copilot": (Color(hex: "#6E40C9"), "◈")
        case "cursor": (Color(hex: "#2B2B2B"), "▲")
        case "opencode": (Color(hex: "#3A3A3A"), "{}")
        case "grok": (Color(hex: "#111111"), "G")
        case "qwen": (Color(hex: "#615CED"), "Q")
        case "amp": (Color(hex: "#F34E3F"), "A")
        case "kiro": (Color(hex: "#7B3FE4"), "K")
        case "cline": (Color(hex: "#2F6FEB"), "C")
        case "droid": (Color(hex: "#E8763A"), "D")
        default:
            (Color(hex: "#6B6760"), String((AgentCatalog.displayName(for: id).first ?? "?").uppercased()))
        }
    }
}
