import AppKit
import IOSurface
import QuartzCore
import SwiftUI

/// The simulator's screen: its IOSurface drawn in a layer, fit to the pane and turned
/// upright for the device's orientation. Clicks and drags are touches, a two-finger
/// scroll is a swipe, keys go to the simulator's keyboard, and ⌘← ⌘→ rotate it (other
/// ⌘ shortcuts stay with Nems).
final class SimulatorScreenView: NSView {
    weak var session: SimulatorSession?
    private var displayLink: CADisplayLink?
    private var isTouching = false
    /// A trackpad scroll in progress, as a finger dragged from `start` by `offset`, in
    /// fractions of the upright picture.
    private var scroll: (start: CGPoint, offset: CGSize)?
    /// Shows the surface; turned with the device.
    private let screenLayer = CALayer()

    var surface: IOSurface? {
        didSet {
            guard surface !== oldValue else { return }
            screenLayer.contents = surface
            layoutScreen()
            updateDisplayLink()
        }
    }

    var orientation: SimulatorOrientation = .portrait {
        didSet {
            guard orientation != oldValue else { return }
            layoutScreen()
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        screenLayer.contentsGravity = .resize
        screenLayer.magnificationFilter = .trilinear
        screenLayer.minificationFilter = .trilinear
        layer?.addSublayer(screenLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        layoutScreen()
    }

    /// Sizes the surface's layer to fit the view once turned, and turns it. The layer is
    /// the surface's own shape (portrait); the turn stands its picture upright.
    private func layoutScreen() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let rect = screenRect
        guard let surface, rect.width > 0 else {
            screenLayer.isHidden = true
            return
        }
        let turned = orientation.quarterTurns % 2 == 1
        let scale = rect.width / (turned ? CGFloat(surface.height) : CGFloat(surface.width))
        screenLayer.isHidden = false
        screenLayer.setAffineTransform(.identity)
        screenLayer.bounds = CGRect(x: 0, y: 0, width: CGFloat(surface.width) * scale, height: CGFloat(surface.height) * scale)
        screenLayer.position = CGPoint(x: rect.midX, y: rect.midY)
        screenLayer.setAffineTransform(CGAffineTransform(rotationAngle: Self.rotationAngle(quarterTurns: orientation.quarterTurns, flipped: layer?.contentsAreFlipped() ?? isFlipped)))
    }

    /// The angle that turns the layer counterclockwise on screen by `quarterTurns`. In a
    /// flipped (y-down) layer, positive angles turn clockwise.
    static func rotationAngle(quarterTurns: Int, flipped: Bool) -> CGFloat {
        let counterclockwise = CGFloat(quarterTurns) * .pi / 2
        return flipped ? -counterclockwise : counterclockwise
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDisplayLink()
    }

    /// Redraws every frame while there is a screen on screen: the surface changes in
    /// place, which the layer doesn't notice by itself.
    private func updateDisplayLink() {
        if surface != nil, window != nil {
            guard displayLink == nil else { return }
            let link = displayLink(target: self, selector: #selector(step))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    /// Tells Core Animation the surface's pixels changed (as WebKit and Chromium do for
    /// their IOSurfaces); without it, the layer keeps showing the first frame.
    private static let contentsChanged = Selector(("setContentsChanged"))

    @objc private func step() {
        if screenLayer.responds(to: Self.contentsChanged) {
            screenLayer.perform(Self.contentsChanged)
        } else {
            screenLayer.contents = nil
            screenLayer.contents = surface
        }
    }

    /// Where the upright picture is drawn in the view: fit and centered.
    private var screenRect: CGRect {
        guard let surface else { return .zero }
        var size = CGSize(width: surface.width, height: surface.height)
        if orientation.quarterTurns % 2 == 1 { size = CGSize(width: size.height, height: size.width) }
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (bounds.width - fitted.width) / 2, y: (bounds.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
    }

    /// A point of the view as fractions of the upright picture; nil outside it.
    private func ratio(_ point: CGPoint, clamped: Bool = false) -> CGPoint? {
        let rect = screenRect
        guard rect.width > 0 else { return nil }
        if !clamped, !rect.contains(point) { return nil }
        return CGPoint(x: min(max((point.x - rect.minX) / rect.width, 0), 1),
                       y: min(max((point.y - rect.minY) / rect.height, 0), 1))
    }

    /// A touch at a point of the upright picture, sent where it is on the surface.
    private func touch(_ phase: NemsSimulatorTouch, at point: CGPoint) {
        session?.touch(phase, at: orientation.surfacePoint(point))
    }

    private func location(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    // MARK: - Touches

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        session?.onFocus?(session?.paneID ?? UUID())
        guard let point = ratio(location(event)) else { return }
        isTouching = true
        touch(.down, at: point)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTouching, let point = ratio(location(event), clamped: true) else { return }
        touch(.move, at: point)
    }

    override func mouseUp(with event: NSEvent) {
        guard isTouching else { return }
        isTouching = false
        touch(.up, at: ratio(location(event), clamped: true) ?? .zero)
    }

    override func scrollWheel(with event: NSEvent) {
        // Only trackpad scrolls have phases; a mouse wheel's steps don't make a swipe.
        switch event.phase {
        case .began:
            guard let start = ratio(location(event)) else { return }
            scroll = (start, .zero)
            touch(.down, at: start)
        case .changed:
            guard var current = scroll, screenRect.width > 0 else { return }
            current.offset.width += event.scrollingDeltaX / screenRect.width
            current.offset.height += event.scrollingDeltaY / screenRect.height
            scroll = current
            touch(.move, at: point(of: current))
        case .ended, .cancelled:
            guard let current = scroll else { return }
            scroll = nil
            touch(.up, at: point(of: current))
        default:
            break
        }
    }

    private func point(of scroll: (start: CGPoint, offset: CGSize)) -> CGPoint {
        CGPoint(x: min(max(scroll.start.x + scroll.offset.width, 0), 1),
                y: min(max(scroll.start.y + scroll.offset.height, 0), 1))
    }

    // MARK: - Keys

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // ⌘← ⌘→ rotate, as in Simulator.
        if modifiers == .command, event.keyCode == 123 || event.keyCode == 124 {
            if !event.isARepeat { session?.rotate(left: event.keyCode == 123) }
            return
        }
        // ⌘ shortcuts that no menu took (⌘C, ⌘V…) aren't sent: the simulator would read
        // them as the Mac's.
        if event.modifierFlags.contains(.command) { return super.keyDown(with: event) }
        session?.key(event)
    }

    override func keyUp(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { return super.keyUp(with: event) }
        session?.key(event)
    }

    private var heldModifiers: NSEvent.ModifierFlags = []

    override func flagsChanged(with event: NSEvent) {
        // USB HID usages: left control, shift, option.
        let keys: [(NSEvent.ModifierFlags, UInt32)] = [(.control, 0xE0), (.shift, 0xE1), (.option, 0xE2)]
        let now = event.modifierFlags.intersection([.control, .shift, .option])
        for (flag, usage) in keys where now.contains(flag) != heldModifiers.contains(flag) {
            session?.key(usage: usage, down: now.contains(flag))
        }
        heldModifiers = now
    }

    override func resignFirstResponder() -> Bool {
        // Let go of anything held, so the simulator isn't left with shift down.
        for (flag, usage) in [(NSEvent.ModifierFlags.control, UInt32(0xE0)), (.shift, 0xE1), (.option, 0xE2)] where heldModifiers.contains(flag) {
            session?.key(usage: usage, down: false)
        }
        heldModifiers = []
        return super.resignFirstResponder()
    }
}

/// The screen view in SwiftUI.
struct SimulatorScreen: NSViewRepresentable {
    let session: SimulatorSession

    func makeNSView(context: Context) -> SimulatorScreenView {
        let view = SimulatorScreenView(frame: .zero)
        attach(view)
        return view
    }

    func updateNSView(_ view: SimulatorScreenView, context: Context) {
        if view.session !== session { attach(view) }
    }

    private func attach(_ view: SimulatorScreenView) {
        view.session = session
        session.screenView = view
        view.orientation = session.orientation
        view.surface = session.surface
    }
}
