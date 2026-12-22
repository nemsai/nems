import AppKit
import SwiftUI
import NemsProtocol
import Observation

/// The app's view of Tasks. The server owns them (`TaskStore`), so they work with the
/// window closed and agents can use them; this asks it, keeps what views show, and
/// refreshes when it says something changed.
@MainActor
@Observable
final class TasksModel {
    static let shared = TasksModel()

    private(set) var projects: [TaskProject] = []
    /// Each project's tasks (not deleted), in sort order.
    private(set) var tasksByProject: [String: [TaskSummary]] = [:]
    /// The same tasks by id, built off the main thread, for `summary(_:)`.
    private var taskIndex: [String: [String: TaskSummary]] = [:]
    /// Each project's epics, open and closed, in order.
    private(set) var epicsByProject: [String: [TaskEpic]] = [:]
    private(set) var templates: [TaskTemplate] = []
    private(set) var settings = TasksSettings()
    /// Agents' deletes waiting for the user.
    private(set) var approvals: [TaskApproval] = []
    private(set) var isLoaded = false
    /// Bumped on every change, so open detail views reload.
    private(set) var revision = 0

    /// A failed call, shown as an alert.
    var problem: String?
    /// The task the drawer shows, over the board or the panel.
    var openTaskID: String? {
        didSet { if openTaskID != nil { openEpicID = nil } }
    }
    /// The epic the drawer shows instead (its description, progress and tasks).
    var openEpicID: String? {
        didSet { if openEpicID != nil { openTaskID = nil } }
    }
    /// The New project sheet: for which workspace, if any.
    var newProject: NewProjectRequest?
    /// The Export sheet: which project, nil for all.
    var exportRequest: ExportRequest?
    /// The file chosen to import, with what it would do.
    var importPreview: ImportRequest?
    /// The "Work on this" sheet.
    var workOnTaskID: String?
    /// "Work on all of them": several tasks for one agent, in order.
    var workOnTaskIDs: [String]?
    /// A task being dragged: panes take the drop to work on it.
    var draggingTaskID: String?

    struct NewProjectRequest: Identifiable, Equatable {
        let id = UUID()
        var workspaceID: UUID?
    }

    struct ExportRequest: Identifiable, Equatable {
        let id = UUID()
        var projectID: String?
    }

    struct ImportRequest: Identifiable, Equatable {
        let id = UUID()
        var path: String
        var preview: TaskImportPreview
    }

    @ObservationIgnored private var pendingProjects: Set<String> = []
    @ObservationIgnored private var reloadProjectsSoon = false
    @ObservationIgnored private var refreshScheduled = false

    // MARK: - Server

    /// The server connected (again): subscribe and load everything.
    func connected() {
        // Calls from before the reconnection will never be answered.
        TasksConnection.shared.failAll()
        Task {
            _ = try? await call(.subscribe)
            await reloadAll()
        }
    }

    func handle(_ event: TasksEvent) {
        switch event {
        case .changed(let projectID, _, let kinds):
            revision += 1
            if kinds.contains("template") { Task { await reloadTemplates() } }
            reloadProjectsSoon = true
            if let projectID { pendingProjects.insert(projectID) } else { pendingProjects.formUnion(projects.map(\.id)) }
            scheduleRefresh()
        case .settings(let settings):
            self.settings = settings
        case .approvals(let approvals):
            if approvals.count > self.approvals.count, NSApp.isActive == false {
                NSApp.requestUserAttention(.informationalRequest)
            }
            self.approvals = approvals
        }
    }

    /// One reload for a burst of changes (an agent's several calls).
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            refreshScheduled = false
            let projects = pendingProjects
            pendingProjects.removeAll()
            if reloadProjectsSoon {
                reloadProjectsSoon = false
                await reloadProjects()
            }
            await reloadTasks(of: Array(projects))
        }
    }

    /// Sends one operation and waits for the answer. Encoding, the wait and decoding all
    /// happen off the main thread (see `TasksConnection`).
    func call(_ operation: TasksOperation) async throws -> TasksReply {
        try await TasksConnection.shared.call(operation)
    }

    /// Runs an operation, showing what went wrong instead of throwing.
    @discardableResult
    func perform(_ operation: TasksOperation) async -> TasksReply? {
        do {
            return try await call(operation)
        } catch let error as TaskError {
            problem = error.message
        } catch {
            problem = "\(error)"
        }
        return nil
    }

    /// Everything, with the calls in flight together; the main thread only takes the results.
    func reloadAll() async {
        async let settings = try? call(.getSettings)
        async let approvals = try? call(.listApprovals)
        async let templates: Void = reloadTemplates()
        await reloadProjects()
        await reloadTasks(of: projects.map(\.id))
        if case .settings(let settings)? = await settings { self.settings = settings }
        if case .approvals(let approvals)? = await approvals { self.approvals = approvals }
        await templates
        isLoaded = true
    }

    /// Several projects' tasks at once.
    func reloadTasks(of projectIDs: [String]) async {
        await withTaskGroup(of: Void.self) { group in
            for id in projectIDs { group.addTask { await self.reloadTasks(of: id) } }
        }
    }

    func reloadProjects() async {
        guard case .projects(let projects)? = try? await call(.listProjects(includeDeleted: false)) else { return }
        if await TasksBackground.differs(self.projects, projects) { self.projects = projects }
        let ids = Set(projects.map(\.id))
        for id in tasksByProject.keys where !ids.contains(id) {
            tasksByProject[id] = nil
            taskIndex[id] = nil
        }
        for id in epicsByProject.keys where !ids.contains(id) { epicsByProject[id] = nil }
        await reloadTasks(of: projects.map(\.id).filter { tasksByProject[$0] == nil })
    }

    func reloadTasks(of projectID: String) async {
        guard projects.contains(where: { $0.id == projectID }) else {
            tasksByProject[projectID] = nil
            taskIndex[projectID] = nil
            return
        }
        async let fetchedEpics = try? call(.listEpics(projectID: projectID, includeClosed: true))
        guard case .tasks(let tasks, _)? = try? await call(.listTasks(TaskQuery(projectID: projectID, limit: 10_000))) else { return }
        // Comparing and indexing thousands of tasks happens off the main thread; it only
        // takes the result, and only when something changed (so views don't redraw).
        if await TasksBackground.differs(tasksByProject[projectID], tasks) {
            let index = await TasksBackground.index(tasks)
            tasksByProject[projectID] = tasks
            taskIndex[projectID] = index
        }
        if case .epics(let epics)? = await fetchedEpics, await TasksBackground.differs(epicsByProject[projectID], epics) {
            epicsByProject[projectID] = epics
        }
    }

    func reloadTemplates() async {
        guard case .templates(let templates)? = try? await call(.listTemplates) else { return }
        if await TasksBackground.differs(self.templates, templates) { self.templates = templates }
    }

    // MARK: - What views read

    func project(_ id: String?) -> TaskProject? {
        guard let id else { return nil }
        return projects.first { $0.id == id }
    }

    func project(forWorkspace id: UUID?) -> TaskProject? {
        guard let id else { return nil }
        return projects.first { $0.workspaceID == id.uuidString }
    }

    func tasks(of projectID: String?) -> [TaskSummary] {
        projectID.flatMap { tasksByProject[$0] } ?? []
    }

    /// A loaded task by id, in any project.
    func summary(_ id: String?) -> TaskSummary? {
        guard let id else { return nil }
        for index in taskIndex.values {
            if let task = index[id] { return task }
        }
        return nil
    }

    func project(ofTask task: TaskSummary) -> TaskProject? { project(task.projectID) }

    /// The tab toolbar's count: ready tasks of the workspace's project.
    func readyCount(workspace: UUID?) -> Int? {
        project(forWorkspace: workspace).map { $0.counts.ready }
    }

    // MARK: - Agents on tasks

    /// The pane whose agent works on `task`: one started with "Work on this", or the
    /// one whose agent last moved it, while it is in progress or in review.
    func workingPane(for task: TaskSummary) -> (paneID: UUID, agent: String, tab: String)? {
        let model = AppModel.shared
        let candidates: [UUID] = model.allPanes.filter { $0.pane.taskID == task.id }.map(\.pane.id)
            + (task.status.isOpen && task.status != .todo ? [task.statusPaneID.flatMap(UUID.init(uuidString:))].compactMap { $0 } : [])
        for paneID in candidates {
            guard let context = model.paneContext(paneID), let status = model.registry.status(for: paneID) else { continue }
            let agent = status.agent.isEmpty ? task.statusAgent ?? "Agent" : status.agent
            let tab = context.tab.customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? context.workspace.name
            return (paneID, agent, tab)
        }
        return nil
    }

    /// The task the agent in pane `id` works on, for its badge and the Agents list.
    func task(forPane id: UUID) -> TaskSummary? {
        if let taskID = AppModel.shared.paneContext(id)?.pane.taskID, let task = summary(taskID), task.status.isOpen {
            return task
        }
        let key = id.uuidString
        for tasks in tasksByProject.values {
            if let task = tasks.first(where: { $0.statusPaneID == key && ($0.status == .inProgress || $0.status == .inReview) }) { return task }
        }
        return nil
    }

    // MARK: - Changes (undoable from the window that made them)

    func createTask(in projectID: String, title: String, status: TaskStatus? = nil, after: String? = nil, undo: UndoManager?) async -> TaskDetail? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard case .task(let task?)? = await perform(.createTask(projectID: projectID, title: trimmed, description: nil, status: status, blocks: nil, blockedBy: nil, after: after)) else { return nil }
        undo?.registerUndo(withTarget: self) { model in
            Task { await model.delete(task.id, undo: undo) }
        }
        undo?.setActionName("New Task")
        return task
    }

    func setStatus(_ taskID: String, to status: TaskStatus, from old: TaskStatus?, undo: UndoManager?) {
        if let old, old != status {
            undo?.registerUndo(withTarget: self) { model in model.setStatus(taskID, to: old, from: status, undo: undo) }
            undo?.setActionName("Status Change")
        }
        Task { await perform(.updateTask(id: taskID, title: nil, description: nil, status: status, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil)) }
    }

    /// Sets several tasks to `status` as one change: a single undo puts each back
    /// where it was.
    func setStatus(of tasks: [TaskSummary], to status: TaskStatus, undo: UndoManager?) {
        let changing = tasks.filter { $0.status != status }
        guard !changing.isEmpty else { return }
        let old = changing.map { ($0.id, $0.status) }
        undo?.registerUndo(withTarget: self) { model in model.restoreStatuses(old, from: status, undo: undo) }
        undo?.setActionName(status == .done ? "Mark All Done" : "Status Change")
        Task {
            for task in changing {
                await perform(.updateTask(id: task.id, title: nil, description: nil, status: status, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil))
            }
        }
    }

    private func restoreStatuses(_ statuses: [(String, TaskStatus)], from status: TaskStatus, undo: UndoManager?) {
        undo?.registerUndo(withTarget: self) { model in
            model.setStatus(of: statuses.compactMap { model.summary($0.0) }, to: status, undo: undo)
        }
        undo?.setActionName(status == .done ? "Mark All Done" : "Status Change")
        Task {
            for (id, old) in statuses {
                await perform(.updateTask(id: id, title: nil, description: nil, status: old, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil))
            }
        }
    }

    func setTitle(_ taskID: String, to title: String, from old: String, undo: UndoManager?) {
        guard title != old, !title.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        undo?.registerUndo(withTarget: self) { model in model.setTitle(taskID, to: old, from: title, undo: undo) }
        undo?.setActionName("Rename Task")
        Task { await perform(.updateTask(id: taskID, title: title, description: nil, status: nil, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil)) }
    }

    /// Moves a card between `before` and `after` (task ids), and to `status` when it
    /// changed column: one write.
    func move(_ task: TaskSummary, between before: String?, and after: String?, status: TaskStatus?, undo: UndoManager?) {
        let oldSort = task.sortKey
        let oldStatus = task.status
        undo?.registerUndo(withTarget: self) { model in
            model.restorePlace(task.id, sortKey: oldSort, status: status == nil ? nil : oldStatus, undo: undo)
        }
        undo?.setActionName("Move Task")
        Task { await perform(.updateTask(id: task.id, title: nil, description: nil, status: status, sortKey: nil, moveBetween: [before, after], expectedUpdatedAt: nil)) }
    }

    private func restorePlace(_ taskID: String, sortKey: String, status: TaskStatus?, undo: UndoManager?) {
        if let current = summary(taskID) {
            undo?.registerUndo(withTarget: self) { model in
                model.restorePlace(taskID, sortKey: current.sortKey, status: status == nil ? nil : current.status, undo: undo)
            }
        }
        Task { await perform(.updateTask(id: taskID, title: nil, description: nil, status: status, sortKey: sortKey, moveBetween: nil, expectedUpdatedAt: nil)) }
    }

    func delete(_ taskID: String, undo: UndoManager?) async {
        guard await perform(.deleteTask(id: taskID)) != nil else { return }
        if openTaskID == taskID { openTaskID = nil }
        undo?.registerUndo(withTarget: self) { model in
            Task { await model.restore(taskID, undo: undo) }
        }
        undo?.setActionName("Delete Task")
    }

    func restore(_ taskID: String, undo: UndoManager?) async {
        guard await perform(.restoreTask(id: taskID)) != nil else { return }
        undo?.registerUndo(withTarget: self) { model in
            Task { await model.delete(taskID, undo: undo) }
        }
    }

    func link(blocker: String, blocked: String, undo: UndoManager?) async {
        guard await perform(.link(blocker: blocker, blocked: blocked)) != nil else { return }
        undo?.registerUndo(withTarget: self) { model in
            Task { await model.unlink(blocker: blocker, blocked: blocked, undo: undo) }
        }
        undo?.setActionName("Link Tasks")
    }

    func unlink(blocker: String, blocked: String, undo: UndoManager?) async {
        guard await perform(.unlink(blocker: blocker, blocked: blocked)) != nil else { return }
        undo?.registerUndo(withTarget: self) { model in
            Task { await model.link(blocker: blocker, blocked: blocked, undo: undo) }
        }
        undo?.setActionName("Unlink Tasks")
    }

    func setDescription(_ taskID: String, to text: String) async {
        await perform(.updateTask(id: taskID, title: nil, description: text, status: nil, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil))
    }

    func attach(_ urls: [URL], to taskID: String) async {
        for url in urls {
            guard let data = await TasksBackground.read(url) else {
                problem = "Couldn't read \(url.lastPathComponent)."
                continue
            }
            await perform(.addAttachment(task: taskID, templateTask: nil, fileName: url.lastPathComponent, data: data))
        }
    }

    /// Pasted image data, saved as an attachment; answers its id.
    func attach(data: Data, named name: String, to taskID: String) async -> String? {
        guard case .attachment(let attachment, _, _)? = await perform(.addAttachment(task: taskID, templateTask: nil, fileName: name, data: data)) else { return nil }
        return attachment.id
    }

    func answer(_ approval: TaskApproval, approve: Bool) {
        approvals.removeAll { $0.id == approval.id }
        Task { await perform(.answerApproval(id: approval.id, approve: approve)) }
    }

    func saveSettings(_ settings: TasksSettings) {
        self.settings = settings
        Task { await perform(.setSettings(settings)) }
    }

    /// Asks for a file and shows what importing it would do.
    func chooseImport(templatesOnly: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = !templatesOnly
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.message = templatesOnly ? "Choose a .nemstemplate file" : "Choose a Nems archive (.zip), a Markdown folder, a JSON file or a .nemstemplate"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            guard case .importPreview(let preview)? = await perform(.previewImport(path: url.path)) else { return }
            // A template alone needs no choices.
            if preview.projects.isEmpty {
                if case .imported(let report)? = await perform(.importFile(path: url.path, choices: [])) {
                    problem = nil
                    _ = report
                }
                return
            }
            importPreview = ImportRequest(path: url.path, preview: preview)
        }
    }

    // MARK: - Attachments

    /// The file of an attachment, read-only (`attachments/<2 hex>/<sha256>`).
    nonisolated static func blobURL(_ sha256: String) -> URL {
        NemsPaths.dataDirectory.appending(path: "attachments/\(sha256.prefix(2))/\(sha256)")
    }

    /// A copy with the attachment's own name, for Quick Look, opening and dragging out.
    nonisolated static func namedCopy(of attachment: TaskAttachment) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Nems Attachments/\(attachment.id)", directoryHint: .isDirectory)
        let url = folder.appending(path: attachment.fileName)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: blobURL(attachment.sha256), to: url)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Formatting

    static func markdown(_ task: TaskDetail) -> String {
        var lines = ["# \(task.summary.key) \(task.summary.title)", "", "Status: \(task.summary.status.label)"]
        if !task.blockers.isEmpty { lines.append("Blocked by: \(task.blockers.map { "\($0.key) \($0.title)" }.joined(separator: ", "))") }
        if !task.blocking.isEmpty { lines.append("Blocks: \(task.blocking.map { "\($0.key) \($0.title)" }.joined(separator: ", "))") }
        if !task.description.isEmpty { lines += ["", task.description] }
        return lines.joined(separator: "\n")
    }
}
