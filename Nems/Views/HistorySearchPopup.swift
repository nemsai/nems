import SwiftUI

/// Places the ⌃R search: at the top of the pane, or under the prompt line (above it when
/// the line is near the bottom), as chosen in Settings.
struct HistorySearchOverlay: View {
    let terminal: PaneTerminal
    @State private var preferences = AppPreferences.shared

    /// Search field and footer, around the list.
    private static let chromeHeight: CGFloat = 38 + 28
    private static let margin: CGFloat = 8

    var body: some View {
        if preferences.historySearchPlacement == .belowPrompt, let anchor = terminal.historySearchAnchor {
            GeometryReader { geometry in
                let size = geometry.size
                // The first layout pass can report a zero size; never hand out negative frames.
                let width = max(0, min(560, size.width - Self.margin * 2))
                let x = max(0, min(max(anchor.x - 12, Self.margin), size.width - width - Self.margin))
                let spaceBelow = size.height - anchor.lineBottom - Self.margin * 2
                let spaceAbove = anchor.lineTop - Self.margin * 2
                // Under the line unless there is clearly more room above it.
                let below = spaceBelow >= 160 || spaceBelow >= spaceAbove
                let listHeight = max(52, min(300, (below ? spaceBelow : spaceAbove) - Self.chromeHeight))
                HistorySearchPopup(terminal: terminal, maximumListHeight: listHeight)
                    .frame(width: width)
                    .padding(.leading, x)
                    .padding(below ? .top : .bottom, max(0, below ? anchor.lineBottom + 4 : size.height - anchor.lineTop + 4))
                    .frame(width: size.width, height: size.height, alignment: below ? .topLeading : .bottomLeading)
            }
        } else {
            HistorySearchPopup(terminal: terminal)
                .padding(.horizontal, 16)
                .padding(.top, 12)
        }
    }
}

/// ⌃R at the shell prompt: fuzzy search over command history, ranked by recency,
/// frequency and folder, with this workspace's commands first.
struct HistorySearchPopup: View {
    @Environment(AppModel.self) private var model
    @Bindable var terminal: PaneTerminal
    /// Tallest the list may get, so the popup fits where it is shown.
    var maximumListHeight: CGFloat = 300
    /// Measured row heights by position; the selected row wraps to show the whole command.
    @State private var rowHeights: [Int: CGFloat] = [:]

    var body: some View {
        // Results and selection live on the terminal, so re-rendering the popup while
        // typing never resets them.
        let results = terminal.historySearchResults
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                HistorySearchField(
                    text: Binding(
                        get: { terminal.historySearchQuery },
                        set: { terminal.updateHistorySearch($0) }
                    ),
                    onMove: { terminal.moveHistorySelection(by: $0) },
                    onSubmit: { run in terminal.insertSelectedHistory(run: run) },
                    onCancel: { terminal.closeHistorySearch() },
                    onFocusLost: {
                        // Clicking elsewhere closes the search.
                        if terminal.isHistorySearchOpen { terminal.isHistorySearchOpen = false }
                    }
                )
                Text(results.count == 60 ? "60+" : "\(results.count)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .overlay(alignment: .bottom) { Theme.hairline.frame(height: 1) }

            if results.isEmpty {
                Text(HistoryStore.shared.totalCount + HistoryStore.shared.shellHistoryCount == 0
                    ? "No history yet. Commands you run at the prompt show up here."
                    : "No matching commands")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        // A plain stack keyed by position: at most 60 rows, and every row
                        // redraws when the results change under it.
                        VStack(spacing: 0) {
                            ForEach(results.indices, id: \.self) { index in
                                let isSelected = index == terminal.historySearchSelection
                                row(results[index], isSelected: isSelected)
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeights[index] = $0 }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        terminal.historySearchSelection = index
                                        terminal.insertSelectedHistory(run: false)
                                    }
                            }
                        }
                        .padding(4)
                    }
                    // As tall as its rows, up to the space available.
                    .frame(height: min(results.indices.reduce(8) { $0 + (rowHeights[$1] ?? 26) }, maximumListHeight))
                    .onChange(of: terminal.historySearchSelection) { _, index in
                        proxy.scrollTo(index)
                    }
                }
            }

            Text("↑↓ choose · ↩ insert · ⌘↩ run · ⌃R next · esc close")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .overlay(alignment: .top) { Theme.hairline.frame(height: 1) }
        }
        .frame(maxWidth: 620)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
        .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
    }

    /// One line per command, except the selected one, which wraps so the whole command
    /// can be read before inserting it.
    private func row(_ match: HistoryMatch, isSelected: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(match.entry.command)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(isSelected ? nil : 1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: isSelected)
            Spacer(minLength: 8)
            Text(details(for: match))
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, isSelected ? 6 : 0)
        .frame(minHeight: 26)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    /// "api-server · 2 hr ago · 14×"
    private func details(for match: HistoryMatch) -> String {
        let workspace = match.workspaceID == HistoryStore.shellHistoryID
            ? "Shell history"
            : model.state.workspaces.first { $0.id == match.workspaceID }?.name ?? "Removed workspace"
        var parts = [workspace, match.entry.lastRun.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))]
        if match.entry.count > 1 { parts.append("\(match.entry.count)×") }
        return parts.joined(separator: " · ")
    }
}

/// The search field. A native field, because SwiftUI's lets its editor swallow ↑ and ↓
/// before they can move the selection; here they arrive as editing commands.
struct HistorySearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder = "Search command history"
    var font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var onMove: (Int) -> Void
    var onSubmit: (_ run: Bool) -> Void
    var onCancel: () -> Void
    var onFocusLost: () -> Void
    /// Tab in the field; nil keeps the field's own behavior.
    var onTab: (() -> Void)? = nil
    /// ⌘C with nothing selected in the field; nil keeps the field's own behavior.
    var onCopy: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        context.coordinator.takeFocus(field)
        context.coordinator.watchKeys(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text, field.currentEditor() == nil || !context.coordinator.isEditing {
            field.stringValue = text
        }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.stopWatchingKeys()
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: HistorySearchField
        var isEditing = false
        private var monitor: Any?
        private var hasFocused = false

        init(_ parent: HistorySearchField) {
            self.parent = parent
        }

        /// The field is put in a window after it is made; keep asking until it can focus.
        func takeFocus(_ field: NSTextField, attempt: Int = 0) {
            DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.03)) { [weak self, weak field] in
                guard let self, let field else { return }
                if let window = field.window, window.makeFirstResponder(field) {
                    self.hasFocused = true
                    // Typing continues after what was already on the prompt.
                    field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
                } else if attempt < 20 {
                    self.takeFocus(field, attempt: attempt + 1)
                }
            }
        }

        /// ⌃R (next match) and ⌘↩ (run) are not editing commands, so watch for them.
        func watchKeys(_ field: NSTextField) {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak field] event in
                guard let self, let field, field.currentEditor() != nil,
                      field.window?.firstResponder === field.currentEditor() else { return event }
                let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
                if flags == .control, event.charactersIgnoringModifiers == "r" {
                    self.parent.onMove(1)
                    return nil
                }
                if flags == .command, event.keyCode == 36 || event.keyCode == 76 {
                    self.parent.onSubmit(true)
                    return nil
                }
                if flags == .command, event.charactersIgnoringModifiers == "c", let onCopy = self.parent.onCopy,
                   field.currentEditor()?.selectedRange.length == 0 {
                    onCopy()
                    return nil
                }
                return event
            }
        }

        func stopWatchingKeys() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            isEditing = true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            isEditing = false
            if hasFocused { parent.onFocusLost() }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)):
                parent.onMove(1)
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit(false)
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
            case #selector(NSResponder.insertTab(_:)) where parent.onTab != nil:
                parent.onTab?()
            default:
                return false
            }
            return true
        }
    }
}
