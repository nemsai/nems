import AppKit
import GhosttyTerminal
import SwiftUI
import NemsProtocol

/// The line the ⌃R search opens under, in the terminal area's top-left coordinates.
struct HistorySearchAnchor: Equatable {
    var x: CGFloat
    var lineTop: CGFloat
    var lineBottom: CGFloat
}

/// Where the ⌃R search opens.
enum HistorySearchPlacement: String, CaseIterable, Identifiable {
    /// Centered at the top of the pane.
    case top
    /// Right under the line being typed, or above it near the bottom of the pane.
    case belowPrompt
    var id: String { rawValue }
    var label: String {
        switch self {
        case .top: "Top of the pane"
        case .belowPrompt: "Under the line you type"
        }
    }
}

/// Where a pane's commands go in history, and whether history is on for it.
struct HistoryScope {
    var workspaceID: UUID
    var isEnabled: Bool
}

/// History suggestions at the shell prompt: dimmed ghost text after the cursor (→ or
/// Tab accepts it, ⌥→ one word) and the ⌃R search. Both need the shell integration,
/// so they never show inside agents or full-screen programs.
extension PaneTerminal {
    /// The prompt line up to the cursor, when Nems knows it exactly and the cursor is at
    /// its end. zsh reports the line; for other shells Nems follows what is typed.
    var promptInput: String? {
        guard let shell, shell.isAtPrompt else { return nil }
        if let buffer = shell.buffer {
            return shell.cursor == buffer.unicodeScalars.count ? buffer : nil
        }
        return typedInput
    }

    private var scope: HistoryScope? { historyScope?(id) }

    var canSearchHistory: Bool {
        guard let shell, shell.isAtPrompt, !shell.hasOwnHistorySearch,
              AppPreferences.shared.searchesHistoryWithControlR else { return false }
        return scope?.isEnabled ?? false
    }

    // MARK: - Shell state

    func shellStateChanged(_ state: ShellPromptState?) {
        let previous = shell
        shell = state
        if previous?.runningCommand != state?.runningCommand {
            onRunningCommandChange?(id, state?.runningCommand)
        }
        if state?.isAtPrompt == true, let command = commandForPrompt {
            commandForPrompt = nil
            ServerClient.shared.write(Data((command + "\r").utf8), to: id)
        }
        if state?.isAtPrompt != true {
            typedInput = nil
            shellOwnsArrows = false
        } else if previous?.isAtPrompt != true || previous?.promptCount != state?.promptCount {
            // A fresh prompt starts with an empty line.
            typedInput = ""
            shellOwnsArrows = false
        }
        if state?.isAtPrompt != true, isHistorySearchOpen {
            isHistorySearchOpen = false
        }
        updateSuggestion()
    }

    /// Recomputes the ghost text from the current line.
    func updateSuggestion() {
        guard AppPreferences.shared.suggestsFromHistory,
              let shell, !shell.hasOwnSuggestions,
              let scope, scope.isEnabled,
              view.window?.firstResponder === view,
              let input = promptInput, !input.isEmpty, !input.contains("\n"),
              let suggestion = HistoryStore.shared.suggestion(
                forPrefix: input,
                workspace: scope.workspaceID,
                directory: currentDirectory
              ) else {
            setSuggestion(nil)
            return
        }
        setSuggestion(String(suggestion.dropFirst(input.count)))
    }

    private func setSuggestion(_ suffix: String?) {
        let suffix = suffix.flatMap { $0.isEmpty || $0.contains("\n") ? nil : $0 }
        let isUnchanged = suffix != nil && suffix == suggestionSuffix && !ghost.isHidden
        suggestionSuffix = suffix
        ghost.text = suffix ?? ""
        if suffix == nil {
            ghost.isHidden = true
        } else {
            // A new suggestion waits for the cursor to settle; one already shown just follows it.
            if !isUnchanged { ghost.isHidden = true }
            positionGhostSoon()
        }
    }

    /// The cursor moves once the terminal has drawn the shell's echo, which can be just
    /// after the shell's report arrives; so the ghost is placed a moment later, twice.
    func positionGhostSoon() {
        for delay in [16, 60, 150] {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(delay))
                self?.positionGhost()
            }
        }
    }

    func positionGhost() {
        // The ghost sits above the terminal in the same container: Ghostty's view hosts a
        // Metal layer and stops drawing when given subviews.
        guard suggestionSuffix != nil, let container = view.superview,
              container is TerminalHost.HostView, let cell = cursorCell(in: container) else {
            ghost.isHidden = true
            return
        }
        if ghost.superview !== container { container.addSubview(ghost, positioned: .above, relativeTo: view) }
        ghost.cellSize = cell.size
        ghost.fontSize = CGFloat(fontSize)
        let available = max(0, view.frame.maxX - cell.minX - 8)
        let width = min(available, ghost.idealWidth)
        ghost.frame = NSRect(x: cell.minX, y: cell.minY, width: width, height: cell.height)
        ghost.isHidden = width < cell.width
        ghost.needsDisplay = true
    }

    /// The cursor's cell in `container`'s coordinates, from what Ghostty reports to input
    /// methods (its position and height; the width comes from the grid).
    private func cursorCell(in container: NSView) -> NSRect? {
        guard let window = view.window else { return nil }
        let screenRect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        var cell = container.convert(window.convertFromScreen(screenRect), from: nil)
        cell.size.width = CGFloat(cellWidthPixels) / window.backingScaleFactor
        return cell.width > 0 && cell.height > 0 ? cell : nil
    }

    // MARK: - Keys

    /// Handles a key before the terminal gets it. True when it was used here.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        lastInputAt = Date()
        // Typing to an agent that asked something is answering it.
        if TerminalRegistry.shared.questions[id] != nil {
            TerminalRegistry.shared.setQuestion(nil, for: id, silently: true)
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let rightArrow: UInt16 = 124, tab: UInt16 = 48, rKey: UInt16 = 15

        if let suffix = suggestionSuffix, !ghost.isHidden {
            if (event.keyCode == rightArrow || event.keyCode == tab), flags.isEmpty {
                accept(suffix)
                return true
            }
            if event.keyCode == rightArrow, flags == .option {
                accept(Self.firstWord(of: suffix))
                return true
            }
        }
        if event.keyCode == rKey, flags == .control, canSearchHistory {
            openHistorySearch()
            return true
        }
        let downArrow: UInt16 = 125
        if event.keyCode == downArrow, flags.isEmpty, canOpenHistoryWithDownArrow {
            openHistorySearch()
            return true
        }
        if event.keyCode == tab {
            shellOwnsArrows = true
        }
        followTyping(event, flags: flags)
        return false
    }

    /// ↓ while typing a command opens the history menu, but only where the shell would do
    /// nothing with it: on the new line (not one recalled with ↑), a single line, and not
    /// in a completion list Tab opened.
    var canOpenHistoryWithDownArrow: Bool {
        guard AppPreferences.shared.opensHistoryWithDownArrow,
              let shell, shell.isAtPrompt, !shellOwnsArrows,
              scope?.isEnabled == true,
              let input = promptInput, !input.trimmingCharacters(in: .whitespaces).isEmpty,
              !input.contains("\n") else { return false }
        // zsh says exactly whether a history entry is on the line. Elsewhere Nems only knows
        // the line while it follows plain typing, which ↑ (or any other editing key) ends.
        return shell.isOnNewestHistoryLine ?? true
    }

    /// Keeps `typedInput` in step for shells that don't report their line, and moves the
    /// ghost along as typed characters match it, so it doesn't flicker while typing.
    private func followTyping(_ event: NSEvent, flags: NSEvent.ModifierFlags) {
        let delete: UInt16 = 51
        let typed = flags.isDisjoint(with: [.command, .control, .option]) ? event.characters ?? "" : ""
        let isPrintable = !typed.isEmpty && typed.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }

        if isPrintable {
            shellOwnsArrows = false
            if typedInput != nil { typedInput! += typed }
            if let suffix = suggestionSuffix, !ghost.isHidden, suffix.hasPrefix(typed), suffix.count > typed.count {
                // Typed what the ghost showed: it moves along at once.
                suggestionSuffix = String(suffix.dropFirst(typed.count))
                ghost.text = suggestionSuffix ?? ""
                ghost.frame.origin.x += ghost.cellSize.width * CGFloat(typed.count)
                ghost.frame.size.width = max(0, ghost.frame.width - ghost.cellSize.width * CGFloat(typed.count))
            } else {
                setSuggestion(nil)
                if shell?.buffer == nil { updateSuggestion() }
            }
        } else if event.keyCode == delete, flags.isDisjoint(with: [.command, .control, .option]) {
            shellOwnsArrows = false
            if var input = typedInput, !input.isEmpty {
                input.removeLast()
                typedInput = input
            }
            setSuggestion(nil)
            if shell?.buffer == nil { updateSuggestion() }
        } else {
            // Anything else (arrows, completion, editing keys) may change the line in ways
            // Nems can't follow without the shell's report.
            typedInput = nil
            setSuggestion(nil)
        }
    }

    /// Pastes and other ⌘ keys change the line too.
    func commandKeyPressed() {
        typedInput = nil
        setSuggestion(nil)
    }

    func hideSuggestion() {
        setSuggestion(nil)
    }

    private func accept(_ text: String) {
        guard !text.isEmpty else { return }
        ServerClient.shared.sendInput(from: id, Data(text.utf8))
        if typedInput != nil { typedInput! += text }
        if let suffix = suggestionSuffix, suffix.count > text.count, suffix.hasPrefix(text) {
            setSuggestion(String(suffix.dropFirst(text.count)))
        } else {
            setSuggestion(nil)
        }
    }

    /// Leading spaces plus the next word and the separator after it: "build --release"
    /// gives "build ".
    static func firstWord(of text: String) -> String {
        var result = ""
        var seenWord = false
        for character in text {
            let isSeparator = character == " " || character == "/"
            if seenWord, isSeparator {
                result.append(character)
                break
            }
            if !isSeparator { seenWord = true }
            result.append(character)
        }
        return result
    }

    // MARK: - ⌃R search

    func openHistorySearch() {
        setSuggestion(nil)
        historySearchQuery = promptInput ?? ""
        historySearchAnchor = promptLineAnchor()
        refreshHistorySearch()
        isHistorySearchOpen = true
    }

    func updateHistorySearch(_ query: String) {
        guard query != historySearchQuery else { return }
        historySearchQuery = query
        refreshHistorySearch()
    }

    private func refreshHistorySearch() {
        historySearchResults = historySearchMatches()
        historySearchSelection = 0
    }

    func moveHistorySelection(by offset: Int) {
        guard !historySearchResults.isEmpty else { return }
        historySearchSelection = min(max(historySearchSelection + offset, 0), historySearchResults.count - 1)
    }

    func insertSelectedHistory(run: Bool) {
        guard historySearchResults.indices.contains(historySearchSelection) else {
            closeHistorySearch()
            return
        }
        insertFromHistory(historySearchResults[historySearchSelection].entry.command, run: run)
    }

    /// The prompt line in the pane's terminal area, measured from its top-left (SwiftUI's
    /// coordinates), for showing the search right under the line being typed.
    private func promptLineAnchor() -> HistorySearchAnchor? {
        guard let container = view.superview, let cell = cursorCell(in: container) else { return nil }
        // The container is not flipped: y grows upwards from its bottom edge.
        let flipped = !container.isFlipped
        let top = flipped ? container.bounds.height - cell.maxY : cell.minY
        return HistorySearchAnchor(x: cell.minX, lineTop: top, lineBottom: top + cell.height)
    }

    func closeHistorySearch() {
        isHistorySearchOpen = false
        focus()
    }

    /// Replaces the prompt line with `command`; `run` also presses Return.
    func insertFromHistory(_ command: String, run: Bool) {
        isHistorySearchOpen = false
        // ⌃E then ⌃U clears the line in the emacs keymaps of zsh, bash and fish.
        var bytes = Data([0x05, 0x15])
        bytes.append(Data(command.utf8))
        if run { bytes.append(0x0D) }
        ServerClient.shared.sendInput(from: id, bytes)
        typedInput = run ? nil : command
        focus()
    }

    private func historySearchMatches() -> [HistoryMatch] {
        guard let scope else { return [] }
        return HistoryStore.shared.search(historySearchQuery, workspace: scope.workspaceID, directory: currentDirectory)
    }
}

/// The dimmed suggestion drawn over the terminal, one character per cell so it lines up
/// with the terminal's grid.
final class GhostTextView: NSView {
    var text = "" { didSet { needsDisplay = true } }
    var cellSize = CGSize(width: 8, height: 16)
    /// Ghostty can report a zero or non-finite size mid-change; AppKit returns a nil font
    /// for those, which crashes the attributes dictionary in `draw`. Keep the last good size.
    var fontSize: CGFloat = 13 {
        didSet { if !fontSize.isFinite || fontSize <= 0 { fontSize = oldValue } }
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var idealWidth: CGFloat {
        CGFloat(text.reduce(0) { $0 + Self.cells(for: $1) }) * cellSize.width
    }

    override func draw(_ dirtyRect: NSRect) {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        // Opaque, so the character under the block cursor stays readable too.
        let color = NSColor(Theme.idle)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let lineHeight = font.ascender - font.descender
        let y = (cellSize.height - lineHeight) / 2
        var x: CGFloat = 0
        for character in text {
            let cells = CGFloat(Self.cells(for: character))
            guard x + cellSize.width * cells <= bounds.width + 0.5 else { break }
            let glyph = String(character) as NSString
            let width = glyph.size(withAttributes: attributes).width
            // Centered in its cell(s), as the terminal places glyphs.
            glyph.draw(at: CGPoint(x: x + (cellSize.width * cells - width) / 2, y: y), withAttributes: attributes)
            x += cellSize.width * cells
        }
    }

    /// Wide (East Asian, emoji) characters take two cells.
    private static func cells(for character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 1 }
        let value = scalar.value
        let isWide = (0x1100...0x115F).contains(value) || (0x2E80...0xA4CF).contains(value)
            || (0xAC00...0xD7A3).contains(value) || (0xF900...0xFAFF).contains(value)
            || (0xFE30...0xFE4F).contains(value) || (0xFF00...0xFF60).contains(value)
            || (0xFFE0...0xFFE6).contains(value) || (0x1F300...0x1FAFF).contains(value)
            || (0x20000...0x3FFFD).contains(value)
        return isWide ? 2 : 1
    }
}
