import SwiftUI
import AppKit

/// Where the window's close/minimize/zoom buttons are, in points from the window's
/// top-left corner.
struct TrafficLightsLayout: Equatable {
    /// Vertical center of the buttons.
    var centerY: CGFloat = 26
    /// Right edge of the zoom button.
    var trailingX: CGFloat = 76
}

/// Insets the window's traffic lights from the corner (like herdr and other apps with a
/// custom title area) and reports where they ended up, so the sidebar header can line up
/// with them.
struct TrafficLightsReader: NSViewRepresentable {
    @Binding var layout: TrafficLightsLayout

    /// Distance from the window's left edge to the close button.
    static let leadingInset: CGFloat = 18
    /// Height of the title area the buttons are centered in; matches the tab bar.
    static let titleAreaHeight: CGFloat = 50

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = { newLayout in
            if layout != newLayout { layout = newLayout }
        }
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        var onChange: ((TrafficLightsLayout) -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            // AppKit puts the buttons back on resize, key changes and full screen exits.
            let names: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didExitFullScreenNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification,
            ]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reposition() }
                })
            }
            DispatchQueue.main.async { [weak self] in self?.reposition() }
        }

        override func layout() {
            super.layout()
            reposition()
        }

        private func reposition() {
            guard let window, !window.styleMask.contains(.fullScreen),
                  let close = window.standardWindowButton(.closeButton),
                  let minimize = window.standardWindowButton(.miniaturizeButton),
                  let zoom = window.standardWindowButton(.zoomButton),
                  let container = close.superview?.superview else { return }

            // Grow the title bar container so the moved buttons stay inside it (and clickable).
            let height = TrafficLightsReader.titleAreaHeight
            var containerFrame = container.frame
            let top = (container.superview?.bounds.height ?? window.frame.height) - height
            if containerFrame.height != height || containerFrame.origin.y != top {
                containerFrame.size.height = height
                containerFrame.origin.y = top
                container.frame = containerFrame
            }

            let spacing = minimize.frame.minX - close.frame.minX
            let originY = ((close.superview?.frame.height ?? height) - close.frame.height) / 2
            for (index, button) in [close, minimize, zoom].enumerated() {
                let origin = NSPoint(x: TrafficLightsReader.leadingInset + CGFloat(index) * spacing, y: originY)
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }

            let closeFrame = close.convert(close.bounds, to: nil)
            let zoomFrame = zoom.convert(zoom.bounds, to: nil)
            onChange?(TrafficLightsLayout(
                centerY: window.frame.height - closeFrame.midY,
                trailingX: zoomFrame.maxX
            ))
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}
