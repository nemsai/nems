import AppKit
import GhosttyTerminal

/// Ghostty's terminal view with the few behaviors Nems adds on top.
final class NemsTerminalView: TerminalView {
    /// Called for ⌘V when the clipboard holds an image but no text.
    var onImagePaste: (() -> Void)?
    /// Sees each key first; returning true keeps it from the terminal.
    var onKeyDown: ((NSEvent) -> Bool)?
    /// A ⌘ shortcut (paste, clear, …) was pressed in the terminal.
    var onCommandKey: (() -> Void)?
    /// Split this pane from its right-click menu. `before` puts the new pane on the left
    /// (or above) instead of the right (or below).
    var onSplit: ((_ axis: SplitAxis, _ before: Bool) -> Void)?
    /// "Restart “npm run dev”" when the pane runs a command that can be restarted.
    var restartCommandTitle: (() -> String?)?
    var onRestartCommand: (() -> Void)?

    private var pinch: CGFloat = 0

    // MARK: - Right-click menu

    /// The right click to hand to the terminal program when the menu asks for it.
    private var menuClick: NSEvent?
    /// Set while a right click is passed on, so Ghostty sends it instead of offering Copy.
    private var forwardingClick = false

    /// Right click shows Nems's menu; "Send Right Click to Terminal" passes it on to the
    /// program (vim, tmux, …) that wants it.
    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        menuClick = event
        NSMenu.popUpContextMenu(contextMenu(), with: event, for: self)
    }

    override func rightMouseUp(with event: NSEvent) {
        // The menu took the click; the release has nothing to finish.
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuClick = event
        return contextMenu()
    }

    override func selectionMenuPoint(at point: CGPoint) -> CGPoint? {
        forwardingClick ? nil : super.selectionMenuPoint(at: point)
    }

    private var hasSelection: Bool {
        !forwardingClick && super.selectionMenuPoint(at: .zero) != nil
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, symbol: String, enabled: Bool = true,
                 key: String = "", modifiers: NSEvent.ModifierFlags = .command) {
            // The key is shown only, as a reminder of the app's shortcut (Pane menu).
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = self
            item.isEnabled = enabled
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(item)
        }
        add("Copy", #selector(copy(_:)), symbol: "doc.on.doc", enabled: hasSelection)
        add("Paste", #selector(menuPaste(_:)), symbol: "doc.on.clipboard", enabled: Self.clipboardHasContent)
        menu.addItem(.separator())
        if let title = restartCommandTitle?() {
            add(title, #selector(restartCommand(_:)), symbol: "arrow.clockwise")
            menu.addItem(.separator())
        }
        add("Split Right", #selector(splitRight(_:)), symbol: "rectangle.righthalf.inset.filled", key: "d")
        add("Split Left", #selector(splitLeft(_:)), symbol: "rectangle.lefthalf.inset.filled",
            key: String(UnicodeScalar(UInt16(NSLeftArrowFunctionKey))!), modifiers: [.command, .option, .control])
        add("Split Down", #selector(splitDown(_:)), symbol: "rectangle.bottomhalf.inset.filled", key: "d", modifiers: [.command, .shift])
        add("Split Up", #selector(splitUp(_:)), symbol: "rectangle.tophalf.inset.filled",
            key: String(UnicodeScalar(UInt16(NSUpArrowFunctionKey))!), modifiers: [.command, .option, .control])
        menu.addItem(.separator())
        add("Send Right Click to Terminal", #selector(sendRightClick(_:)), symbol: "cursorarrow.click.2")
        return menu
    }

    @objc private func menuPaste(_ sender: Any?) {
        if Self.clipboardHasOnlyImage {
            onImagePaste?()
        } else {
            paste(sender)
        }
    }

    @objc private func restartCommand(_ sender: Any?) { onRestartCommand?() }
    @objc private func splitRight(_ sender: Any?) { onSplit?(.horizontal, false) }
    @objc private func splitLeft(_ sender: Any?) { onSplit?(.horizontal, true) }
    @objc private func splitDown(_ sender: Any?) { onSplit?(.vertical, false) }
    @objc private func splitUp(_ sender: Any?) { onSplit?(.vertical, true) }

    @objc private func sendRightClick(_ sender: Any?) {
        guard let event = menuClick else { return }
        forwardingClick = true
        defer { forwardingClick = false }
        super.rightMouseDown(with: event)
        super.rightMouseUp(with: event)
    }

    private static var clipboardHasContent: Bool {
        NSPasteboard.general.string(forType: .string) != nil || clipboardHasOnlyImage
    }

    /// Pinch to zoom changes the font size, like ⌘+ and ⌘−.
    override func magnify(with event: NSEvent) {
        if event.phase == .began { pinch = 0 }
        pinch += event.magnification
        while pinch > 0.12 {
            performBindingAction("increase_font_size:1")
            pinch -= 0.12
        }
        while pinch < -0.12 {
            performBindingAction("decrease_font_size:1")
            pinch += 0.12
        }
    }

    override func keyDown(with event: NSEvent) {
        if onKeyDown?(event) == true { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, window?.firstResponder === self, event.modifierFlags.contains(.command) {
            onCommandKey?()
        }
        // ⌘1…⌘9 pick a tab (the Tab menu). Ghostty binds them to its own tab switching, by
        // physical key, which unbinding "super+1"… doesn't reach; so they go to the menu
        // first, before Ghostty sees them.
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers, key.count == 1, ("1"..."9").contains(key),
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        if event.type == .keyDown,
           window?.firstResponder === self,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "v",
           Self.clipboardHasOnlyImage {
            // Agents like Claude Code and Codex read images from the clipboard themselves
            // when they receive Ctrl+V, so pass that through instead of pasting nothing.
            onImagePaste?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private static var clipboardHasOnlyImage: Bool {
        let pasteboard = NSPasteboard.general
        guard pasteboard.string(forType: .string) == nil else { return false }
        return pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
    }
}
