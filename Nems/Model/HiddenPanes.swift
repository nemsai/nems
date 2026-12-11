import Foundation
import SwiftUI
import Observation
import NemsProtocol
import NemsServer
import NemsRemote

/// What a hidden pane's dot says: the same five states in the rail, the header row and
/// on the phone.
enum HiddenPaneState: Equatable {
    /// No output since it was hidden.
    case quiet
    /// This many new lines since it was hidden.
    case output(Int)
    /// Output that looks like an error, or a command that failed.
    case error
    /// An agent in it is asking something.
    case needsYou
    /// A command or agent finished there.
    case done

    var remote: RemoteHiddenPane.Activity {
        switch self {
        case .quiet: .quiet
        case .output: .output
        case .error: .error
        case .needsYou: .needsYou
        case .done: .done
        }
    }
}

/// What happened in a hidden pane since it was hidden (or marked as seen).
struct HiddenPaneActivity: Equatable {
    var since: Date
    var newLines = 0
    var lastLine: String?
    /// The last lines, for the peek.
    var tail: [String] = []
    var lastOutputAt: Date?
    var sawError = false
    /// The exit status of a command that finished while hidden.
    var finishedStatus: Int32?
}

/// Counts the output of hidden panes. Their bytes are tapped from the server connection
/// (`ServerClient.setTapped`), gathered off the main thread, and read as text twice a
/// second, so a pane printing a lot costs one parse per half second.
@MainActor
@Observable
final class HiddenPaneMonitor {
    static let shared = HiddenPaneMonitor()

    private(set) var activity: [UUID: HiddenPaneActivity] = [:]
    /// The pane hidden last and the pane that got the focus then: ⌘⇧H brings it back
    /// while the focus is still there.
    @ObservationIgnored var lastHidden: (paneID: UUID, focusAfter: UUID)?
    @ObservationIgnored private let inbox = Inbox()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var isProcessing = false

    /// Lines kept for the peek.
    static let tailLength = 14

    /// Before the server connection starts.
    func start() {
        let inbox = inbox
        ServerClient.shared.onTappedOutput = { id, data in inbox.add(id, data) }
        ServerClient.shared.onTappedAttach = { id in inbox.attached(id) }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { HiddenPaneMonitor.shared.drain() }
        }
    }

    /// Watches exactly these panes: new ones start counting now, the others are dropped.
    func watch(_ ids: Set<UUID>) {
        let now = Date()
        for id in ids where activity[id] == nil { activity[id] = HiddenPaneActivity(since: now) }
        for id in activity.keys where !ids.contains(id) { activity[id] = nil }
        inbox.keep(ids)
        ServerClient.shared.setTapped(ids)
    }

    /// Mark as Seen: counting starts again from now.
    func markSeen(_ id: UUID) {
        guard activity[id] != nil else { return }
        inbox.clear(id)
        activity[id] = HiddenPaneActivity(since: Date())
    }

    /// A command in the pane ended (from the shell's report). Reports that come with
    /// attaching are of commands that ended before.
    func commandFinished(_ id: UUID, status: Int32?) {
        guard var current = activity[id], let status, !inbox.justAttached(id) else { return }
        current.finishedStatus = status
        activity[id] = current
    }

    private func drain() {
        guard !isProcessing else { return }
        let batch = inbox.take()
        guard !batch.isEmpty else { return }
        isProcessing = true
        Task.detached(priority: .utility) {
            let results = batch.mapValues(Self.read)
            await MainActor.run {
                let monitor = HiddenPaneMonitor.shared
                monitor.isProcessing = false
                monitor.merge(results)
            }
        }
    }

    private func merge(_ results: [UUID: Reading]) {
        let now = Date()
        for (id, reading) in results {
            guard var current = activity[id] else { continue }
            current.newLines += reading.newLines
            if let line = reading.lines.last(where: { !$0.isEmpty }) { current.lastLine = line }
            current.tail = Array((current.tail + reading.lines.filter { !$0.isEmpty }).suffix(Self.tailLength))
            if reading.newLines > 0 || !reading.lines.isEmpty { current.lastOutputAt = now }
            if reading.sawError { current.sawError = true }
            activity[id] = current
        }
    }

    // MARK: - Reading output

    private struct Reading: Sendable {
        var newLines: Int
        var lines: [String]
        var sawError: Bool
    }

    private nonisolated static func read(_ chunk: Inbox.Chunk) -> Reading {
        let lines = ScrollbackText.lines(from: chunk.data, limit: 400)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // A last line without its newline yet is counted when it ends.
        let ended = chunk.data.last == 0x0A ? lines : Array(lines.dropLast())
        let count = ended.filter { !$0.isEmpty }.count + chunk.droppedLines
        let sawError = lines.contains { line in
            let range = NSRange(line.startIndex..., in: line)
            return errorPattern.firstMatch(in: line, range: range) != nil
        }
        return Reading(newLines: count, lines: Array(lines.suffix(tailLength)), sawError: sawError)
    }

    /// Error words, not when a count says there were none ("0 failures", "no errors").
    private nonisolated static let errorPattern = try! NSRegularExpression(
        pattern: #"(?<!\b0 )(?<!\bno )\b(errors?|failed|failures?|fatal|exception|panic(ked)?|traceback)\b|\b\w+(Error|Exception):|^\s*[✘✗×]\s"#,
        options: [.caseInsensitive]
    )

    /// Bytes from the connection's queue, waiting for the next read.
    private final class Inbox: @unchecked Sendable {
        struct Chunk: Sendable {
            var data = Data()
            /// Lines in bytes dropped to keep the chunk small.
            var droppedLines = 0
        }

        /// Only the end of a flood is read as text; the rest is only counted.
        private static let limit = 64 * 1024
        private let lock = NSLock()
        private var chunks: [UUID: Chunk] = [:]
        private var watched: Set<UUID> = []
        private var attachedAt: [UUID: Date] = [:]

        func attached(_ id: UUID) {
            lock.withLock { attachedAt[id] = Date() }
        }

        func justAttached(_ id: UUID) -> Bool {
            lock.withLock { attachedAt[id].map { Date().timeIntervalSince($0) < 1.5 } ?? false }
        }

        func add(_ id: UUID, _ data: Data) {
            lock.withLock {
                guard watched.contains(id) else { return }
                var chunk = chunks[id] ?? Chunk()
                chunk.data.append(data)
                if chunk.data.count > Self.limit {
                    let cut = chunk.data.count - Self.limit
                    chunk.droppedLines += chunk.data.prefix(cut).reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
                    chunk.data = Data(chunk.data.suffix(Self.limit))
                }
                chunks[id] = chunk
            }
        }

        func take() -> [UUID: Chunk] {
            lock.withLock {
                let taken = chunks
                chunks.removeAll()
                return taken
            }
        }

        func keep(_ ids: Set<UUID>) {
            lock.withLock {
                watched = ids
                chunks = chunks.filter { ids.contains($0.key) }
            }
        }

        func clear(_ id: UUID) {
            lock.withLock { _ = chunks.removeValue(forKey: id) }
        }
    }
}

extension AppModel {
    /// A pane can be hidden while another pane of its tab stays shown.
    func canHidePane(_ id: UUID) -> Bool {
        guard let location = location(ofPane: id) else { return false }
        let root = state.workspaces[location.workspace].tabs[location.tab].root
        guard let pane = root.pane(id), !pane.hidden else { return false }
        return root.visiblePanes.count > 1
    }

    /// Folds the pane (the focused one when nil) to a rail or a header row. Its process
    /// keeps running; the focus moves to a pane next to it.
    func hidePane(_ id: UUID? = nil) {
        guard let id = id ?? selectedTab?.focusedPaneID, canHidePane(id),
              let location = location(ofPane: id) else { return }
        var tab = state.workspaces[location.workspace].tabs[location.tab]
        let focus = tab.focusedPaneID == id
            ? tab.root.neighbor(of: id, toward: .left)
                ?? tab.root.neighbor(of: id, toward: .right)
                ?? tab.root.neighbor(of: id, toward: .up)
                ?? tab.root.neighbor(of: id, toward: .down)
                ?? tab.root.visiblePanes.first { $0.id != id }?.id
                ?? id
            : tab.focusedPaneID
        tab.root = tab.root.updatingPane(id) { $0.isHidden = true }
        if tab.zoomedPaneID == id { tab.zoomedPaneID = nil }
        tab.focusedPaneID = focus
        withAnimation(.snappy(duration: 0.22)) {
            state.workspaces[location.workspace].tabs[location.tab] = tab
        }
        HiddenPaneMonitor.shared.lastHidden = (id, focus)
        Analytics.track("pane_hidden")
        syncHiddenPanes()
        focusSelectedPaneSoon()
    }

    /// Brings a hidden pane back where it was, focused.
    func showPane(_ id: UUID) {
        guard let location = location(ofPane: id) else { return }
        var tab = state.workspaces[location.workspace].tabs[location.tab]
        guard tab.root.pane(id)?.hidden == true else { return }
        tab.root = tab.root.updatingPane(id) { $0.isHidden = nil }
        tab.focusedPaneID = id
        withAnimation(.snappy(duration: 0.22)) {
            state.workspaces[location.workspace].tabs[location.tab] = tab
        }
        if HiddenPaneMonitor.shared.lastHidden?.paneID == id { HiddenPaneMonitor.shared.lastHidden = nil }
        syncHiddenPanes()
        focusSelectedPaneSoon()
    }

    /// ⌘⇧H: hides the focused pane; pressed again (the focus still where hiding put it),
    /// brings that pane back. With only one pane shown, brings back the last hidden one.
    func toggleHidePane() {
        guard let tab = selectedTab else { return }
        if let last = HiddenPaneMonitor.shared.lastHidden, tab.root.pane(last.paneID)?.hidden == true,
           tab.focusedPaneID == last.focusAfter {
            showPane(last.paneID)
        } else if canHidePane(tab.focusedPaneID) {
            hidePane(tab.focusedPaneID)
        } else if let hidden = tab.root.panes.last(where: \.hidden) {
            showPane(hidden.id)
        }
    }

    func markHiddenPaneSeen(_ id: UUID) {
        HiddenPaneMonitor.shared.markSeen(id)
    }

    func hiddenPaneState(_ id: UUID) -> HiddenPaneState {
        let agent = agentStatus(forPane: id)
        if agent?.state == .blocked { return .needsYou }
        guard let activity = HiddenPaneMonitor.shared.activity[id] else { return .quiet }
        // Agents talk about errors all the time: only plain output is read for them.
        if agent == nil, activity.sawError { return .error }
        if let status = activity.finishedStatus { return status == 0 ? .done : .error }
        if agent?.state == .done { return .done }
        return activity.newLines > 0 ? .output(activity.newLines) : .quiet
    }

    /// Keeps the monitor on the hidden terminal panes, and every tab with a pane shown
    /// and focused (a tab saved with all of them hidden gets its focused one back).
    func syncHiddenPanes() {
        var hidden = Set<UUID>()
        for w in state.workspaces.indices {
            for t in state.workspaces[w].tabs.indices {
                var tab = state.workspaces[w].tabs[t]
                if tab.root.isAllHidden {
                    tab.root = tab.root.updatingPane(tab.focusedPaneID) { $0.isHidden = nil }
                    state.workspaces[w].tabs[t] = tab
                }
                if tab.root.pane(tab.focusedPaneID)?.hidden == true, let shown = tab.root.visiblePanes.first {
                    state.workspaces[w].tabs[t].focusedPaneID = shown.id
                }
                for pane in tab.root.panes where pane.hidden && pane.isTerminal { hidden.insert(pane.id) }
            }
        }
        HiddenPaneMonitor.shared.watch(hidden)
    }

    /// Hidden panes in all workspaces, for the status bar.
    var hiddenPaneCount: Int {
        state.workspaces.flatMap(\.tabs).reduce(0) { $0 + $1.root.panes.filter(\.hidden).count }
    }
}
