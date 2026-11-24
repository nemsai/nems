import SwiftUI
import AppKit

/// Makes the window see-through when the background opacity is below 100%.
struct WindowOpacityConfigurator: NSViewRepresentable {
    let isOpaque: Bool

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        let isOpaque = isOpaque
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.isOpaque = isOpaque
            window.backgroundColor = isOpaque ? .windowBackgroundColor : .clear
        }
    }
}

/// Blurs what is behind the window (Settings → Appearance → Window → Blur).
struct WindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .underWindowBackground
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
