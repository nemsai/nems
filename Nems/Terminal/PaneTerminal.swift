import AppKit
import GhosttyTerminal
import NemsProtocol
import Observation

/// The live side of one pane: a Ghostty surface connected to a session in the server.
///
/// The terminal view is created once and moved between containers by SwiftUI, so
/// splitting, zooming or moving the pane never loses its screen or scrollback.
@Observable
final class PaneTerminal {
    enum AttachState {
        /// Waiting for the server connection or for the view to report its size.
        case waiting
        case attaching
        case attached
    }

    let id: UUID
    @ObservationIgnored let view = NemsTerminalView(frame: .zero)
    @ObservationIgnored let session: InMemoryTerminalSession
    /// What to start if the server no longer has this session (e.g. after a reboot).
    @ObservationIgnored var spec: SessionSpec

    /// The title as shown: without the spinner frame agents put in front of it, so a
    /// working agent doesn't re-render the tab bar ten times a second (as herdr does).
    var title = ""
    /// The title exactly as the program set it; agent detection reads the spinner from it.
    @ObservationIgnored var rawTitle = ""
    var foregroundProcess: String?
    var currentDirectory: String?
    var exitStatus: Int32?
    var attachState = AttachState.waiting
    var hoveredLink: String?
    /// Output from before the session was rebuilt (a reboot), shown on demand.
    var previousOutputSavedAt: Date?
    /// The last OSC 9;4 progress report as herdr's manifests expect it ("4;<state>;<percent>").
    @ObservationIgnored var progressReport = ""

    // History search (⌃R) and suggestions; see HistoryAutocomplete.swift.
    var isHistorySearchOpen = false
    var historySearchQuery = ""
    var historySearchResults: [HistoryMatch] = []
    var historySearchSelection = 0
    /// The prompt line when the search opened, for placing it under that line.
    var historySearchAnchor: HistorySearchAnchor?
    /// What the shell integration last reported.
    @ObservationIgnored var shell: ShellPromptState?
    /// The prompt line as typed, for shells that don't report it; nil when unknown.
    @ObservationIgnored var typedInput: String?
    /// Set by Tab (the shell may show a completion list it moves through with the arrows)
    /// until typing goes on; ↓ then belongs to the shell.
    @ObservationIgnored var shellOwnsArrows = false
    /// The part of the suggested command not typed yet, shown as ghost text.
    @ObservationIgnored var suggestionSuffix: String?
    @ObservationIgnored let ghost = GhostTextView(frame: .zero)
    @ObservationIgnored var fontSize: Float
    /// The last key typed in this pane.
    @ObservationIgnored var lastInputAt: Date?
    /// Width of one terminal cell in pixels, as Ghostty reports with each resize.
    @ObservationIgnored var cellWidthPixels: UInt32 = 0
    @ObservationIgnored var historyScope: ((UUID) -> HistoryScope?)?
    /// The command running at the prompt started or ended (nil).
    @ObservationIgnored var onRunningCommandChange: ((UUID, ShellCommand?) -> Void)?
    /// Typed into the shell as soon as it shows its prompt (restarting a command).
    @ObservationIgnored var commandForPrompt: String?

    // Find in pane.
    var isSearching = false
    var searchNeedle = ""
    var searchTotal: Int?
    var searchSelected: Int?

    /// Where the viewport is in the scrollback, for the scroll bar. Its own object, so
    /// output that moves it redraws only the bar.
    @ObservationIgnored let scroll = TerminalScrollState()

    @ObservationIgnored var viewport: (columns: UInt16, rows: UInt16)?
    /// When the grid size last changed. Programs redraw after a resize, and their screen
    /// is not judged until that settles.
    @ObservationIgnored var lastResizeAt: Date?
    @ObservationIgnored var startedAt = Date()
    @ObservationIgnored var onFocus: ((UUID) -> Void)?
    @ObservationIgnored var onCloseRequest: ((UUID) -> Void)?
    @ObservationIgnored var onFontSizeChange: ((UUID, Float) -> Void)?
    @ObservationIgnored var onDirectoryChange: ((UUID, String) -> Void)?

    init(spec: SessionSpec, fontSize: Float?) {
        id = spec.id
        self.spec = spec
        self.fontSize = fontSize ?? 13
        currentDirectory = spec.workingDirectory
        let id = spec.id
        session = InMemoryTerminalSession(
            write: { bytes in
                ServerClient.shared.sendInput(from: id, bytes)
            },
            resize: { viewport in
                ServerClient.shared.send(.resize(id: id, columns: viewport.columns, rows: viewport.rows))
                Task { @MainActor in
                    TerminalRegistry.shared.viewportChanged(id, columns: viewport.columns, rows: viewport.rows)
                }
            }
        )
        ServerClient.shared.register(session, for: id)

        view.controller = TerminalAppearance.controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session), fontSize: fontSize)
        view.delegate = self
        // Coalesce resizes during live drags (dividers, window edges): each resize makes
        // full-screen programs repaint, and a stream of them flickers.
        view.setResizeThrottle(milliseconds: 50)
        view.onImagePaste = {
            ServerClient.shared.sendInput(from: id, Data([0x16]))
        }
        ghost.isHidden = true
        view.onKeyDown = { [weak self] event in self?.handleKeyDown(event) ?? false }
        view.onCommandKey = { [weak self] in self?.commandKeyPressed() }
        // Every pane gets a live surface right away, shown or not (see TerminalParking).
        TerminalParking.shared.park(view, expected: TerminalParking.shared.expectedSize?(id))
    }

    /// Uses the terminal theme of the pane's workspace (nil: the app's). The surface is
    /// rebuilt with it and redrawn from the server's replay of recent output.
    func useTheme(named themeName: String?) {
        let controller = TerminalAppearance.controller(themeName: themeName)
        guard view.controller !== controller else { return }
        view.controller = controller
        if attachState != .waiting {
            TerminalRegistry.shared.reattach(id)
        }
    }

    /// Releases the routing entry; the server session is killed separately.
    func tearDown() {
        ServerClient.shared.unregister(id)
        view.removeFromSuperview()
    }

    func focus() {
        view.acquireProgrammaticFocus()
    }

    func perform(_ action: String) {
        view.performBindingAction(action)
    }

    /// Shows the scrollback from `row` (0 is the oldest line).
    func scroll(toRow row: Int) {
        view.scrollToRow(UInt(max(0, row)))
    }

    // MARK: - Find

    func startSearch() {
        perform("start_search")
    }

    func updateSearch(_ needle: String) {
        searchNeedle = needle
        perform("search:\(needle)")
    }

    func endSearch() {
        perform("end_search")
        isSearching = false
        focus()
    }

    /// The shell's folder right now, or the one it started in.
    var directory: String { currentDirectory ?? spec.workingDirectory }

    /// Shown in the pane header: "~/api-server" style.
    var displayDirectory: String {
        let path = directory
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// A Finder window on the pane's folder. If it was deleted, its nearest folder that
    /// still exists inside the home folder; a path that isn't on this Mac (the shell is on
    /// another machine over ssh) only beeps, rather than opening some unrelated folder.
    func openDirectoryInFinder() {
        let home = NSHomeDirectory()
        var path = (directory as NSString).standardizingPath
        func isFolder(_ path: String) -> Bool {
            var folder: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue
        }
        while !isFolder(path), path.hasPrefix(home + "/") {
            path = (path as NSString).deletingLastPathComponent
        }
        guard isFolder(path) else { return NSSound.beep() }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }
}

extension PaneTerminal:
    TerminalSurfaceTitleDelegate,
    TerminalSurfaceSearchDelegate,
    TerminalSurfaceOpenURLDelegate,
    TerminalSurfaceHoverLinkDelegate,
    TerminalSurfaceCloseDelegate,
    TerminalSurfaceFocusDelegate,
    TerminalSurfaceFontSizeDelegate,
    TerminalSurfacePwdDelegate,
    TerminalSurfaceProgressReportDelegate,
    TerminalSurfaceGridResizeDelegate,
    TerminalSurfaceScrollbarDelegate
{
    func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        scroll.update(total: Int(scrollbar.total), offset: Int(scrollbar.offset), visible: Int(scrollbar.len))
    }

    func terminalDidResize(_ size: TerminalGridMetrics) {
        cellWidthPixels = size.cellWidthPixels
    }

    func terminalDidReportProgress(state: TerminalProgressState, percent: Int?) {
        let code = switch state {
        case .remove: 0
        case .set: 1
        case .error: 2
        case .indeterminate: 3
        case .pause: 4
        }
        progressReport = "4;\(code)" + (percent.map { ";\($0)" } ?? "")
    }

    func terminalDidChangeTitle(_ title: String) {
        rawTitle = title
        let shown = Self.shownTitle(title)
        if self.title != shown { self.title = shown }
    }

    /// Strips the frame of a spinner agents animate in their title: braille dots, Claude
    /// Code's stars and half circles (status marks like ✓ stay). Port of herdr's `shown_title`.
    nonisolated static func shownTitle(_ title: String) -> String {
        func isSpinner(_ c: Character) -> Bool {
            guard c.unicodeScalars.count == 1, let v = c.unicodeScalars.first?.value else { return false }
            return (0x2800...0x28FF).contains(v) || v == 0x00B7 || v == 0x2722 || v == 0x2733 || v == 0x2736
                || v == 0x273B || v == 0x273D || (0x25D0...0x25D3).contains(v)
        }
        let lead = title.prefix { isSpinner($0) || $0.isWhitespace }
        let rest = title.dropFirst(lead.count)
        if !rest.isEmpty, lead.contains(where: isSpinner), lead.last?.isWhitespace == true {
            return String(rest)
        }
        // "name ⠋ task": a short prefix, then a braille frame as the second word.
        func isBraille(_ word: Substring) -> Bool {
            !word.isEmpty && word.unicodeScalars.allSatisfy { (0x2800...0x28FF).contains($0.value) }
        }
        let words = title.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        if words.count >= 2, !words[0].isEmpty, words[0].count <= 3, !isBraille(words[0]), isBraille(words[1]) {
            let tail = words.count > 2 ? words[2].drop { $0.isWhitespace } : ""
            return tail.isEmpty ? String(words[0]) : "\(words[0]) \(tail)"
        }
        return title
    }

    func terminalDidStartSearch(needle: String?) {
        isSearching = true
        if let needle { searchNeedle = needle }
    }

    func terminalDidEndSearch() {
        isSearching = false
        searchTotal = nil
        searchSelected = nil
    }

    func terminalDidUpdateSearchTotal(_ total: Int?) {
        if searchTotal != total { searchTotal = total }
    }

    func terminalDidUpdateSearchSelected(_ selected: Int?) {
        if searchSelected != selected { searchSelected = selected }
    }

    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        // Links open in the browser; bare paths open relative to the pane's folder.
        if let target = URL(string: url), target.scheme != nil {
            NSWorkspace.shared.open(target)
            return
        }
        let expanded = (url as NSString).expandingTildeInPath
        let base = currentDirectory ?? spec.workingDirectory
        let path = expanded.hasPrefix("/") ? expanded : (base as NSString).appendingPathComponent(expanded)
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func terminalDidUpdateHoverLink(_ url: String?) {
        if hoveredLink != url { hoveredLink = url }
    }

    func terminalDidClose(processAlive: Bool) {
        onCloseRequest?(id)
    }

    func terminalDidChangeFocus(_ focused: Bool) {
        if focused {
            onFocus?(id)
            updateSuggestion()
        } else {
            hideSuggestion()
        }
    }

    func terminalDidChangeFontSize(_ fontSize: Float) {
        guard fontSize.isFinite, fontSize > 0 else { return }
        self.fontSize = fontSize
        onFontSizeChange?(id, fontSize)
        positionGhostSoon()
    }

    func terminalDidChangeWorkingDirectory(_ path: String) {
        let resolved = URL(string: path)?.path ?? path
        guard !resolved.isEmpty, resolved != currentDirectory else { return }
        currentDirectory = resolved
        onDirectoryChange?(id, resolved)
    }
}
