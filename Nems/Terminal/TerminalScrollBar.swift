import AppKit
import SwiftUI

/// Where a pane's viewport is in its scrollback, as Ghostty reports it (in rows).
final class TerminalScrollState {
    private(set) var total = 0
    private(set) var offset = 0
    private(set) var visible = 0
    /// The bar drawing this pane, told about each change.
    weak var bar: TerminalScrollBarView?

    /// There is scrollback to move through. Full-screen programs (vim, less, agents'
    /// own screens) use the alternate screen, which has none.
    var canScroll: Bool { visible > 0 && total > visible }
    var maxOffset: Int { max(0, total - visible) }

    func update(total: Int, offset: Int, visible: Int) {
        guard total != self.total || offset != self.offset || visible != self.visible else { return }
        let wasAwayFromBottom = self.offset < maxOffset
        self.total = total
        self.offset = offset
        self.visible = visible
        // Output arriving while the view follows the bottom moves the offset too; only
        // scrolling (away from the bottom, or back to it) shows the bar.
        let isAwayFromBottom = offset < maxOffset
        bar?.scrollChanged(byScrolling: wasAwayFromBottom || isAwayFromBottom)
    }
}

/// An overlay scroll bar along a terminal's right edge, like macOS's own: it shows while
/// scrolling or when the pointer comes near, then fades.
struct TerminalScrollBar: NSViewRepresentable {
    let terminal: PaneTerminal

    func makeNSView(context: Context) -> TerminalScrollBarView {
        let view = TerminalScrollBarView()
        view.terminal = terminal
        return view
    }

    func updateNSView(_ view: TerminalScrollBarView, context: Context) {
        view.terminal = terminal
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalScrollBarView, context: Context) -> CGSize? {
        CGSize(width: TerminalScrollBarView.width, height: proposal.height ?? 100)
    }
}

final class TerminalScrollBarView: NSView {
    static let width: CGFloat = 14

    weak var terminal: PaneTerminal? {
        didSet {
            guard terminal !== oldValue else { return }
            terminal?.scroll.bar = self
            layoutKnob()
        }
    }

    private let track = CALayer()
    private let knob = CALayer()
    private var isHovered = false
    /// Where in the knob the drag grabbed it; nil when not dragging.
    private var grab: CGFloat?
    private var hideTask: Task<Void, Never>?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(track)
        layer?.addSublayer(knob)
        alphaValue = 0
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private var state: TerminalScrollState? { terminal?.scroll }

    // MARK: - Showing

    func scrollChanged(byScrolling: Bool) {
        layoutKnob()
        guard state?.canScroll == true else { return hide(now: true) }
        if byScrolling { show() }
    }

    private func show() {
        hideTask?.cancel()
        if alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.1
                animator().alphaValue = 1
            }
        }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard !isHovered, grab == nil else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1300))
            guard !Task.isCancelled else { return }
            self?.hide(now: false)
        }
    }

    private func hide(now: Bool) {
        hideTask?.cancel()
        guard alphaValue > 0 else { return }
        if now {
            alphaValue = 0
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                animator().alphaValue = 0
            }
        }
    }

    // MARK: - Drawing

    override func layout() {
        super.layout()
        layoutKnob()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layoutKnob()
    }

    private var knobLength: CGFloat {
        guard let state, state.canScroll else { return 0 }
        let available = bounds.height - 4
        return min(available, max(28, available * CGFloat(state.visible) / CGFloat(state.total)))
    }

    private var knobTop: CGFloat {
        guard let state, state.maxOffset > 0 else { return 2 }
        return 2 + (bounds.height - 4 - knobLength) * CGFloat(state.offset) / CGFloat(state.maxOffset)
    }

    private func layoutKnob() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let wide = isHovered || grab != nil
        let knobWidth: CGFloat = wide ? 8 : 6
        knob.frame = CGRect(x: bounds.width - knobWidth - 3, y: knobTop, width: knobWidth, height: knobLength)
        knob.cornerRadius = knobWidth / 2
        knob.backgroundColor = NSColor(white: 0.5, alpha: wide ? 0.8 : 0.6).cgColor
        // A faint edge keeps the knob visible on a gray background.
        knob.borderWidth = 0.5
        knob.borderColor = NSColor(white: 1, alpha: 0.15).cgColor
        track.frame = bounds
        track.backgroundColor = wide ? NSColor(white: 0.5, alpha: 0.12).cgColor : nil
        CATransaction.commit()
    }

    // MARK: - Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        guard state?.canScroll == true else { return }
        isHovered = true
        layoutKnob()
        show()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layoutKnob()
        scheduleHide()
    }

    /// Clicks reach the terminal underneath unless the bar is showing.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard alphaValue > 0.05, state?.canScroll == true else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let state, state.canScroll else { return }
        let y = convert(event.locationInWindow, from: nil).y
        if y >= knobTop, y <= knobTop + knobLength {
            grab = y - knobTop
            layoutKnob()
        } else {
            // A click in the track pages toward it.
            let page = max(1, state.visible - 1)
            terminal?.scroll(toRow: y < knobTop ? state.offset - page : min(state.maxOffset, state.offset + page))
        }
        show()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab, let state, state.canScroll else { return }
        let y = convert(event.locationInWindow, from: nil).y
        let travel = bounds.height - 4 - knobLength
        guard travel > 0 else { return }
        let fraction = min(1, max(0, (y - grab - 2) / travel))
        terminal?.scroll(toRow: Int((fraction * CGFloat(state.maxOffset)).rounded()))
    }

    override func mouseUp(with event: NSEvent) {
        grab = nil
        layoutKnob()
        scheduleHide()
    }

    /// The wheel still scrolls the terminal with the pointer over the bar.
    override func scrollWheel(with event: NSEvent) {
        if let view = terminal?.view { view.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }
}
