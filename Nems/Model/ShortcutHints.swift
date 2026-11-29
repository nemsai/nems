import AppKit
import Observation

/// Holding ⌘ (or ⌥⌘) shows the tabs' shortcuts (⌘1–⌘9) and the workspaces' (⌥⌘1–⌥⌘9)
/// until it's let go. Not right away: a quick ⌘C or ⌘T doesn't flash them. Pressing a
/// number keeps them up, to hop along; any other shortcut hides them.
@MainActor @Observable
final class ShortcutHints {
    static let shared = ShortcutHints()

    private(set) var isShowing = false

    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?

    private static let delay = Duration.milliseconds(350)
    private static let hintModifiers: [NSEvent.ModifierFlags] = [.command, [.command, .option]]
    /// 1–9 on the number row (ANSI key codes).
    private static let numberKeyCodes: Set<UInt16> = [18, 19, 20, 21, 23, 22, 26, 28, 25]

    private init() {}

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            self?.handle(event)
            return event
        }
        // Switching apps with ⌘⇥ releases ⌘ elsewhere: no flagsChanged comes back here.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    private func handle(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control, .function])
        switch event.type {
        case .flagsChanged:
            guard Self.hintModifiers.contains(modifiers), AppPreferences.shared.showsShortcutHints, isMainWindow(event.window) else {
                hide()
                return
            }
            guard pending == nil, !isShowing else { return }
            pending = Task { [weak self] in
                try? await Task.sleep(for: Self.delay)
                guard !Task.isCancelled, let self else { return }
                self.pending = nil
                self.isShowing = true
            }
        case .keyDown:
            // keyCode, not characters: ⌥ changes what a number key types.
            let isNumber = Self.numberKeyCodes.contains(event.keyCode)
            if !(Self.hintModifiers.contains(modifiers) && isNumber) { hide() }
        default:
            break
        }
    }

    private func hide() {
        pending?.cancel()
        pending = nil
        if isShowing { isShowing = false }
    }

    /// Not over Settings or the notes archive, which have no tabs.
    private func isMainWindow(_ window: NSWindow?) -> Bool {
        guard let window = window ?? NSApp.keyWindow else { return false }
        return window.identifier?.rawValue.hasPrefix("main") == true || window.title == "Nems"
    }
}
