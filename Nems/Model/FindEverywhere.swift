import AppKit
import NemsProtocol
import Observation

/// "Find everywhere" (⌘⇧F): terminal output and commands of every session, indexed by
/// the background server, plus tab notes, archived notes and tasks.
@Observable
final class FindEverywhere {
    static let shared = FindEverywhere()

    enum DateRange: String, CaseIterable, Identifiable {
        case any, today, week, month
        var id: String { rawValue }
        var label: String {
            switch self {
            case .any: "Any time"
            case .today: "Today"
            case .week: "Last 7 days"
            case .month: "Last 30 days"
            }
        }
        var since: Date? {
            switch self {
            case .any: nil
            case .today: Calendar.current.startOfDay(for: Date())
            case .week: Date().addingTimeInterval(-7 * 86_400)
            case .month: Date().addingTimeInterval(-30 * 86_400)
            }
        }
    }

    enum Kind: String, CaseIterable, Identifiable {
        // Agent sessions aren't searched for now; their output isn't listed either.
        case everything, commands, output, notes, tasks
        var id: String { rawValue }
        var label: String {
            switch self {
            case .everything: "All"
            case .commands: "Commands"
            case .output: "Output"
            case .notes: "Notes"
            case .tasks: "Tasks"
            }
        }
    }

    /// The search panel is showing (⌘⇧F).
    var isPresented = false

    func present() {
        if !isPresented { Analytics.track("find_everywhere_used") }
        isPresented = true
    }

    func dismiss() {
        isPresented = false
    }

    /// How long the last search took, for "214 results · 12 ms".
    private(set) var elapsed: TimeInterval?
    @ObservationIgnored private var searchStartedAt = Date()

    /// Sessions that ran an agent, one row each.
    var agentGroups: [SessionGroup] { groups.filter { $0.agent != nil } }
    /// Output lines of sessions without an agent.
    var outputHits: [(group: SessionGroup, hit: HistoryHit)] {
        groups.filter { $0.agent == nil }.flatMap { group in group.hits.reversed().filter { !$0.isCommand }.map { (group, $0) } }
    }

    var totalCount: Int { commands.count + outputHits.count + notes.count + epics.count + tasks.count }

    /// A matching note: the note of an open tab, or an archived one.
    struct NoteHit: Identifiable, Equatable {
        var id: UUID
        var tabTitle: String
        var workspace: String
        var line: String
        var date: Date?
        var isArchived: Bool
    }

    /// A command from the command history (what ⌃R searches): every workspace's, and the
    /// shell's own, from before Nems indexed anything too.
    struct CommandHit: Identifiable, Equatable {
        var command: String
        var workspace: String?
        var workspaceID: UUID?
        var lastRun: Date
        var count: Int
        var id: String { command }
    }

    /// Hits of one session, shown together.
    struct SessionGroup: Identifiable, Equatable {
        var id: UUID
        var workspace: String
        var tab: String
        var agent: String?
        var directory: String?
        var hits: [HistoryHit]
        var latest: Date { hits.map(\.at).max() ?? .distantPast }
    }

    var query = "" { didSet { if query != oldValue { search() } } }
    var workspaceID: UUID? { didSet { if workspaceID != oldValue { search() } } }
    var agent: String? { didSet { if agent != oldValue { search() } } }
    var dateRange = DateRange.any { didSet { if dateRange != oldValue { search() } } }
    /// Which category is listed; every category is searched for the counts.
    var kind = Kind.everything

    private(set) var groups: [SessionGroup] = []
    private(set) var notes: [NoteHit] = []
    private(set) var commands: [CommandHit] = []
    /// Tasks whose key, title or description match, from the task store.
    private(set) var tasks: [TaskSummary] = []
    /// Epics whose name or description match (they're all loaded already).
    private(set) var epics: [TaskEpic] = []
    private(set) var isSearching = false

    /// The hit opened in the replay, with lines around it.
    private(set) var selected: HistoryHit?
    private(set) var replay: [HistoryLine] = []

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var searchID = UUID()
    @ObservationIgnored private var replayID = UUID()
    @ObservationIgnored private var tasksSearchID = UUID()

    private init() {}

    // MARK: - Searching

    func search() {
        let text = query.trimmingCharacters(in: .whitespaces)
        searchID = UUID()
        // Every category is searched, for the counts on the chips; the chips only choose
        // what is listed.
        notes = text.isEmpty || agent != nil ? [] : searchNotes(text)
        commands = text.isEmpty || agent != nil ? [] : searchCommands(text)
        searchTasks(text)
        epics = searchEpics(text)
        searchStartedAt = Date()
        guard !text.isEmpty else {
            groups = []
            isSearching = false
            return
        }
        isSearching = true
        let query = HistoryQuery(
            text: text,
            workspaceIDs: workspaceID.map { [$0] },
            agent: agent,
            since: dateRange.since,
            commandsOnly: false,
            limit: 400
        )
        ServerClient.shared.send(.searchHistory(requestID: searchID, query: query))
    }

    func received(requestID: UUID, hits: [HistoryHit]) {
        guard requestID == searchID else { return } // An older search.
        isSearching = false
        elapsed = Date().timeIntervalSince(searchStartedAt)
        groups = rank(hits)
    }

    /// Sessions ranked by their best hit: how well it matches, how recent it is, and
    /// whether it is in the workspace in front.
    private func rank(_ hits: [HistoryHit]) -> [SessionGroup] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let current = model?.selectedWorkspace?.id
        let now = Date()
        func score(_ hit: HistoryHit) -> Double {
            let text = hit.text.lowercased()
            var score = 0.0
            if text.contains(needle) { score += 3 }
            if text.hasPrefix(needle) { score += 1 }
            if hit.isCommand { score += 1 }
            if hit.workspaceID == current { score += 1.5 }
            let days = now.timeIntervalSince(hit.at) / 86_400
            score += 3 * exp(-days / 7)
            return score
        }
        var bySession: [UUID: [HistoryHit]] = [:]
        for hit in hits { bySession[hit.session, default: []].append(hit) }
        let ranked = bySession.map { session, hits -> (SessionGroup, Double) in
            let sorted = hits.sorted { $0.id < $1.id }
            let first = sorted[0]
            let live = model?.location(forPane: session)
            let group = SessionGroup(
                id: session,
                workspace: live?.workspace ?? first.workspace ?? "Closed workspace",
                tab: live?.tab ?? first.tab ?? "Closed tab",
                agent: first.agent,
                directory: first.directory,
                hits: Array(sorted.suffix(20))
            )
            return (group, hits.map(score).max() ?? 0)
        }
        return ranked.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.latest > $1.0.latest }.map(\.0)
    }

    /// Commands from the command history: the workspace's own first.
    private func searchCommands(_ text: String) -> [CommandHit] {
        guard let model else { return [] }
        let since = dateRange.since
        return HistoryStore.shared
            .search(text, workspace: workspaceID ?? model.selectedWorkspace?.id, directory: nil, limit: 80)
            .filter { workspaceID == nil || $0.workspaceID == workspaceID }
            .filter { since == nil || $0.entry.lastRun >= since! }
            .prefix(12)
            .map { match in
                let isShell = match.workspaceID == HistoryStore.shellHistoryID
                return CommandHit(
                    command: match.entry.command,
                    workspace: isShell ? "Shell history" : model.state.workspaces.first { $0.id == match.workspaceID }?.name,
                    workspaceID: isShell ? nil : match.workspaceID,
                    lastRun: match.entry.lastRun,
                    count: match.entry.count
                )
            }
    }

    /// Tasks matching the key, title or description; only the workspace's project when a
    /// workspace is chosen. Answered by the server, so they arrive a moment later.
    private func searchTasks(_ text: String) {
        let id = UUID()
        tasksSearchID = id
        guard !text.isEmpty, agent == nil else {
            tasks = []
            return
        }
        let projectID: String?
        if let workspaceID {
            guard let project = TasksModel.shared.project(forWorkspace: workspaceID) else {
                tasks = []
                return
            }
            projectID = project.id
        } else {
            projectID = nil
        }
        let since = dateRange.since
        Task { @MainActor in
            let reply = try? await TasksModel.shared.call(.listTasks(TaskQuery(projectID: projectID, text: text, changedSince: since, limit: 20)))
            guard id == self.tasksSearchID else { return }
            if case .tasks(let found, _)? = reply { self.tasks = found } else { self.tasks = [] }
        }
    }

    private func searchEpics(_ text: String) -> [TaskEpic] {
        guard !text.isEmpty, agent == nil else { return [] }
        let projectIDs: [String]
        if let workspaceID {
            guard let project = TasksModel.shared.project(forWorkspace: workspaceID) else { return [] }
            projectIDs = [project.id]
        } else {
            projectIDs = TasksModel.shared.projects.map(\.id)
        }
        let words = text.lowercased().split(separator: " ")
        let since = dateRange.since
        return projectIDs.flatMap { TasksModel.shared.epics(of: $0) }.filter { epic in
            if let since, epic.updatedAt < since { return false }
            let haystack = "\(epic.name) \(epic.description)".lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
        .prefix(10).map { $0 }
    }

    /// Opens an epic: its project's board, with the epic in the drawer.
    func open(_ epic: TaskEpic) {
        AppModel.shared.openTasksBoard(projectID: epic.projectID)
        TasksModel.shared.openEpicID = epic.id
        model?.openMainWindow?()
        NSApp.activate()
    }

    /// Opens a task: its project's board, with the task in the drawer.
    func open(_ task: TaskSummary) {
        AppModel.shared.openTasksBoard(projectID: task.projectID)
        TasksModel.shared.openTaskID = task.id
        model?.openMainWindow?()
        NSApp.activate()
    }

    /// Puts a command on the prompt of the pane in front, ready to run.
    func insert(_ command: CommandHit) {
        guard let model, let terminal = model.focusedTerminal else { return }
        terminal.insertFromHistory(command.command, run: false)
        model.openMainWindow?()
        NSApp.activate()
    }

    /// Lines of open tabs' notes and archived notes that contain every word.
    private func searchNotes(_ text: String) -> [NoteHit] {
        guard let model else { return [] }
        let words = text.lowercased().split(separator: " ").map(String.init)
        func matchingLine(_ note: String) -> String? {
            let lower = note.lowercased()
            guard words.allSatisfy({ lower.contains($0) }) else { return nil }
            return note.split(separator: "\n").first { line in words.contains { line.lowercased().contains($0) } }.map(String.init)
        }
        var hits: [NoteHit] = []
        for workspace in model.state.workspaces where workspaceID == nil || workspace.id == workspaceID {
            for tab in workspace.tabs {
                guard let line = matchingLine(NoteStore.shared.text(for: tab.id)) else { continue }
                hits.append(NoteHit(id: tab.id, tabTitle: model.title(for: tab), workspace: workspace.name, line: line, date: nil, isArchived: false))
            }
        }
        for note in NoteStore.shared.archive where workspaceID == nil || note.workspaceID == workspaceID {
            if let since = dateRange.since, note.archivedAt < since { continue }
            guard let line = matchingLine(note.text) else { continue }
            hits.append(NoteHit(id: note.id, tabTitle: note.tabTitle, workspace: note.workspaceName, line: line, date: note.archivedAt, isArchived: true))
        }
        return hits
    }

    // MARK: - Replay

    func open(_ hit: HistoryHit) {
        selected = hit
        replay = []
        replayID = UUID()
        ServerClient.shared.send(.historyContext(requestID: replayID, session: hit.session, around: hit.id, before: 300, after: 300))
    }

    func received(requestID: UUID, lines: [HistoryLine]) {
        guard requestID == replayID else { return }
        replay = lines
    }

    func closeReplay() {
        selected = nil
        replay = []
    }

    // MARK: - Acting on a result

    /// The hit's tab is still open and the hit is from its shell as it runs now: a pane
    /// keeps its id when its shell starts again (Restart Shell, after a reboot), and output
    /// from before belongs to a session that is gone.
    func isLive(_ group: SessionGroup) -> Bool {
        guard let model, model.location(forPane: group.id) != nil,
              let terminal = model.registry.existingTerminal(group.id), terminal.exitStatus == nil else { return false }
        return group.latest >= terminal.startedAt
    }

    func jump(to session: UUID) {
        model?.revealPane(session)
    }

    /// Agents that can pick up a session where it stopped.
    static func canResume(_ agent: String?) -> Bool {
        agent == "claude" || agent == "codex"
    }

    /// Starts the agent again in a new tab, resuming the session it had around that time.
    func resume(_ group: SessionGroup, at date: Date) {
        guard let agent = group.agent, let model else { return }
        let running = RunningCommand(
            command: agent,
            directory: group.directory,
            startedAt: date.addingTimeInterval(-3600),
            seenAt: date,
            agent: agent
        )
        model.openTab(runningCommand: SessionRestore.restartCommand(for: running, newestOfSeveral: true), in: group.directory, workspace: group.hits.first?.workspaceID)
    }
}
