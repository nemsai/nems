import AppKit
import SwiftUI
import NemsProtocol
import NemsAgents

/// Tasks in the window: the panel beside a tab's panes, Tasks tabs, and "Work on this".
extension AppModel {
    // MARK: - Panel

    var isTasksPanelOpen: Bool { selectedTab?.sidePanel == .tasks }

    static let defaultTasksPanelWidth: Double = 360
    var tasksPanelWidth: Double { state.tasksPanelWidth ?? Self.defaultTasksPanelWidth }

    /// Opens or closes the selected tab's Tasks panel; one of Notes, Code or Tasks at a time.
    func toggleTasksPanel() {
        guard let location = selectedLocation else { return }
        let open = state.workspaces[location.workspace].tabs[location.tab].sidePanel == .tasks
        withAnimation(.snappy(duration: 0.2)) {
            state.workspaces[location.workspace].tabs[location.tab].sidePanel = open ? nil : .tasks
        }
        if !open { Analytics.track("tasks_panel_opened") }
        if open { focusSelectedPaneSoon() }
    }

    // MARK: - Tasks tabs

    /// "Tasks · Nems" for a board pane.
    func tasksBoardTitle(_ id: UUID) -> String? {
        guard paneContext(id)?.pane.tasksBoard != nil else { return nil }
        return "Tasks"
    }

    /// Opens the board of a project in a tab, or selects the one already showing it in
    /// this window. Without a project: the selected workspace's, else the first.
    func openTasksBoard(projectID: String? = nil) {
        let tasks = TasksModel.shared
        let project = projectID ?? tasks.project(forWorkspace: selectedWorkspace?.id)?.id ?? tasks.projects.first?.id
        if let existing = allPanes.first(where: { $0.pane.tasksBoard != nil && $0.pane.tasksBoard?.projectID == project }) {
            revealPane(existing.pane.id)
            return
        }
        guard let w = selectedWorkspace.flatMap({ selected in state.workspaces.firstIndex { $0.id == selected.id } }) else { return }
        var pane = Pane(workingDirectory: state.workspaces[w].path)
        pane.tasksBoard = TasksBoardPage(projectID: project)
        let tab = TerminalTab(pane: pane)
        state.workspaces[w].tabs.append(tab)
        state.workspaces[w].selectedTabID = tab.id
        state.selectedWorkspaceID = state.workspaces[w].id
        ScheduledTasks.shared.isShown = false
        Analytics.track("tasks_board_opened")
    }

    func setBoard(_ paneID: UUID, projectID: String?) {
        updatePane(paneID) { pane in pane.tasksBoard?.projectID = projectID }
    }

    func setBoardList(_ paneID: UUID, _ isList: Bool) {
        updatePane(paneID) { pane in pane.tasksBoard?.isList = isList }
    }

    /// ⌥⌘N: a new task in the current project, opened in the drawer.
    func newTaskInCurrentProject() {
        let tasks = TasksModel.shared
        let boardProject = selectedTab.flatMap { $0.root.pane($0.focusedPaneID)?.tasksBoard?.projectID }
        guard let projectID = boardProject ?? tasks.project(forWorkspace: selectedWorkspace?.id)?.id else {
            tasks.newProject = TasksModel.NewProjectRequest(workspaceID: selectedWorkspace?.id)
            return
        }
        if boardProject == nil {
            // The panel's "Add a task" field.
            if !isTasksPanelOpen { toggleTasksPanel() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                NotificationCenter.default.post(name: .nemsFocusTaskQuickAdd, object: nil)
            }
            return
        }
        Task {
            if let task = await tasks.createTask(in: projectID, title: "New task", undo: nil) {
                tasks.openTaskID = task.id
            }
        }
    }

    // MARK: - Work on this

    /// The prompt an agent gets for a task.
    static func workPrompt(for task: TaskSummary) -> String {
        "Work on task \(task.key): \(task.title). Read it with tasks_get, set it to in_progress, and update it when you finish."
    }

    /// The last "Work on" choice, picked again next time: the agent for a new tab, or
    /// the agent pane it went to.
    enum LastWorkChoice {
        private static let agentKey = "nems.tasks.lastWorkAgent"
        private static let paneKey = "nems.tasks.lastWorkPane"

        static var agent: String? { UserDefaults.standard.string(forKey: agentKey) }
        static var paneID: UUID? { UserDefaults.standard.string(forKey: paneKey).flatMap(UUID.init(uuidString:)) }

        static func save(agent: String, paneID: UUID?) {
            UserDefaults.standard.set(agent, forKey: agentKey)
            UserDefaults.standard.set(paneID?.uuidString, forKey: paneKey)
        }
    }

    /// The agent "Work on" would use now: the last pane's agent if that pane is still
    /// there, else the last agent picked, else the workspace's default.
    func workAgent(for workspace: Workspace?) -> String {
        // The app id ("claude") when the agent gives one: its display name ("Claude Code ·
        // Desktop") doesn't always match a known agent, and would show a gray initial.
        if let pane = LastWorkChoice.paneID, let status = registry.status(for: pane) {
            if let app = status.app { return app }
            let name = status.agent.components(separatedBy: " · ")[0]
            return AgentCatalog.canonicalID(name)
                ?? AgentCatalog.canonicalID(name.replacingOccurrences(of: " ", with: "-"))
                ?? name.split(separator: " ").first.flatMap { AgentCatalog.canonicalID(String($0)) }
                ?? status.agent
        }
        let command = LastWorkChoice.agent ?? defaultAgentCommand(for: workspace)
        return command.split(separator: " ").first.map(String.init) ?? command
    }

    /// The prompt for several tasks: one line (a line break would send it early), the
    /// tasks in the order to do them.
    static func workPrompt(for tasks: [TaskSummary]) -> String {
        if tasks.count == 1, let task = tasks.first { return workPrompt(for: task) }
        let list = tasks.map { "\($0.key) (\($0.title))" }.joined(separator: "; ")
        return "Work on these \(tasks.count) tasks one at a time, in this order: \(list). For each one: read it with tasks_get, set it to in_progress when you start it, and update it when you finish, before moving on to the next."
    }

    /// Tasks in the order an agent should do them: ones nothing blocks first, then by
    /// place; a task blocked by another in the list comes after it.
    static func workOrder(_ tasks: [TaskSummary]) -> [TaskSummary] {
        var remaining = tasks.sorted { ($0.isBlocked ? 1 : 0, $0.sortKey) < ($1.isBlocked ? 1 : 0, $1.sortKey) }
        var ordered: [TaskSummary] = []
        while !remaining.isEmpty {
            let pending = Set(remaining.map(\.id))
            let index = remaining.firstIndex { task in !task.blockedBy.contains { pending.contains($0.id) } } ?? 0
            ordered.append(remaining.remove(at: index))
        }
        return ordered
    }

    /// The agent to offer for a workspace: its default, else Claude Code.
    func defaultAgentCommand(for workspace: Workspace?) -> String {
        workspace.flatMap { effectiveSettings(for: $0).defaultAgent }.flatMap { $0.isEmpty ? nil : $0 } ?? "claude"
    }

    /// A pane with an agent that a task can be sent to, and what it is doing.
    struct TaskAgentPane {
        let paneID: UUID
        /// "Claude · api › server"
        let title: String
        /// "busy", "needs you", or nil when it is free.
        let note: String?
    }

    /// Every agent pane in `workspace`: a busy one still takes the task — it waits in the
    /// agent's input until the agent is done. Free agents come first.
    func agentPanes(in workspace: Workspace) -> [TaskAgentPane] {
        let panes = workspace.tabs.flatMap { tab in
            tab.root.panes.compactMap { pane -> TaskAgentPane? in
                guard pane.isTerminal, let status = registry.status(for: pane.id) else { return nil }
                let tabTitle = tab.customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? paneTitle(pane.id)
                // Two agents in one tab: the folder tells them apart.
                let folder = tab.root.panes.count > 1
                    ? registry.existingTerminal(pane.id).map { " › " + ($0.displayDirectory as NSString).lastPathComponent }
                    : nil
                let note: String? = switch status.state {
                case .working: "busy"
                case .blocked: "needs you"
                default: nil
                }
                return TaskAgentPane(paneID: pane.id, title: "\(status.agent) · \(tabTitle)\(folder ?? "")", note: note)
            }
        }
        return panes.filter { $0.note == nil } + panes.filter { $0.note != nil }
    }

    /// Starts `agent` on the task in a new tab of the task's workspace, or types the
    /// prompt into an existing agent pane.
    func work(on task: TaskSummary, agent: String, inPane existing: UUID?) {
        work(on: [task], agent: agent, inPane: existing)
    }

    /// Starts `agent` on the tasks (in order) in a new tab, or types them into an agent pane.
    func work(on list: [TaskSummary], agent: String, inPane existing: UUID?) {
        guard let task = list.first else { return }
        let tasks = TasksModel.shared
        let project = tasks.project(task.projectID)
        let workspace = project?.workspaceID.flatMap(UUID.init(uuidString:)).flatMap { id in state.workspaces.first { $0.id == id } }
            ?? selectedWorkspace
        let prompt = Self.workPrompt(for: list)
        Analytics.track("task_work_started", ["agent": AgentCatalog.canonicalID(agent) ?? "other", "where": existing == nil ? "tab" : "pane", "count": "\(list.count)"])
        if let existing {
            updatePane(existing) { $0.taskID = task.id }
            ServerClient.shared.send(.typeText(id: existing, text: prompt, submit: true))
            revealPane(existing)
            return
        }
        let command = AgentControl.command(agent: agent, prompt: prompt)
        guard let paneID = openTab(runningCommand: command, in: workspace?.path, workspace: workspace?.id, after: nil, parent: nil, select: true) else {
            tasks.problem = "There is no workspace to open a tab in."
            return
        }
        updatePane(paneID) { $0.taskID = task.id }
    }

    /// Drag a task onto a pane: "Work on this" there. A pane with an agent gets the
    /// prompt typed in; a plain shell starts the workspace's agent with it.
    func work(on taskID: String, droppedOn paneID: UUID) {
        guard let task = TasksModel.shared.summary(taskID), let context = paneContext(paneID), context.pane.isTerminal else { return }
        // Typing into a question or permission prompt could answer it.
        if registry.status(for: paneID)?.state == .blocked {
            TasksModel.shared.problem = "This agent is waiting for you. Answer it first, then drop \(task.key) again."
            revealPane(paneID)
            return
        }
        let prompt = Self.workPrompt(for: task)
        updatePane(paneID) { $0.taskID = task.id }
        if registry.status(for: paneID) != nil {
            ServerClient.shared.send(.typeText(id: paneID, text: prompt, submit: true))
        } else {
            let command = AgentControl.command(agent: defaultAgentCommand(for: context.workspace), prompt: prompt)
            ServerClient.shared.send(.typeText(id: paneID, text: command, submit: true))
        }
        revealPane(paneID)
    }
}
