import SwiftUI
import AppKit

extension View {
    /// Runs `action` on a middle-button click (button 3) on this view. Other clicks,
    /// hovering and drags reach the view as before.
    func onMiddleClick(_ action: @escaping () -> Void) -> some View {
        overlay(MiddleClickArea(action: action))
    }
}

private struct MiddleClickArea: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.action = action
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.action = action
    }

    final class CatcherView: NSView {
        var action: (() -> Void)?

        /// Only middle-button events land here; everything else goes to the view below.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .otherMouseDown || event.type == .otherMouseUp,
                  event.buttonNumber == 2 else { return nil }
            return super.hitTest(point)
        }

        override func otherMouseDown(with event: NSEvent) {}

        override func otherMouseUp(with event: NSEvent) {
            guard event.buttonNumber == 2, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            action?()
        }
    }
}
