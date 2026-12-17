import Foundation
import NemsProtocol

/// The task store as callers reach it: checks what each caller may do (Settings › Tasks),
/// holds deletes waiting for the user's approval, and runs each `TasksOperation`.
public final class TasksService: @unchecked Sendable {
    public let store: TaskStore
    private let lock = NSLock()
    private var _settings: TasksSettings
    private var approvals: [String: (approval: TaskApproval, operation: TasksOperation)] = [:]
    /// Events for clients, besides the store's own.
    public var onEvent: (@Sendable (TasksEvent) -> Void)? {
        didSet { store.onEvent = onEvent }
    }

    public init(store: TaskStore) {
        self.store = store
        _settings = store.loadSettings()
        try? store.purge()
    }

    public var settings: TasksSettings { lock.withLock { _settings } }

    public var pendingApprovals: [TaskApproval] {
        lock.withLock { approvals.values.map(\.approval).sorted { $0.createdAt < $1.createdAt } }
    }

    /// Runs one operation for `actor`. `sandboxed`: the caller runs in a sandboxed pane,
    /// so it may not have the server read or write files it names.
    public func perform(_ operation: TasksOperation, actor: TaskActor, sandboxed: Bool = false) -> Result<TasksReply, TaskError> {
        do {
            try check(operation, actor: actor, sandboxed: sandboxed)
            if let approval = try approvalNeeded(operation, actor: actor) {
                return .failure(TaskError(.needsApproval, "Deleting \(approval.what) needs the user's OK. Nems asked them; it happens once they approve (request \(approval.id)).", details: [approval.id]))
            }
            return .success(try run(operation, actor: actor))
        } catch let error as TaskError {
            return .failure(error)
        } catch {
            return .failure(TaskError(.storage, "\(error)"))
        }
    }

    // MARK: - Permissions

    static func isWrite(_ operation: TasksOperation) -> Bool {
        switch operation {
        case .subscribe, .listProjects, .getProject, .suggestKey, .listTasks, .getTask, .nextTask, .getAttachment,
             .listTemplates, .getTemplate, .getSettings, .listApprovals, .previewImport, .export, .listEpics, .getEpic:
            false
        default:
            true
        }
    }

    func check(_ operation: TasksOperation, actor: TaskActor, sandboxed: Bool) throws {
        // The user (the app), and Nems' own steps, may do anything.
        guard actor.kind != .user else { return }
        switch operation {
        case .setSettings, .answerApproval, .listApprovals:
            throw TaskError(.permissionDenied, "Only you can do this, in Nems.")
        case .export, .importFile, .previewImport:
            // They read or write files by path, as Nems: not for a sandboxed pane.
            if sandboxed { throw TaskError(.permissionDenied, "A sandboxed pane can't export or import tasks. Use Nems' ••• menu on the board.") }
        case .subscribe, .getSettings:
            return
        default:
            break
        }
        let settings = self.settings
        switch settings.agentAccess {
        case .hidden:
            throw TaskError(.permissionDenied, "Tasks are hidden from agents (Settings › Tasks › Agents can).")
        case .readOnly where Self.isWrite(operation):
            throw TaskError(.permissionDenied, "Agents may only read tasks (Settings › Tasks › Agents can). Ask the user to make this change.")
        default:
            break
        }
        if case .createProject = operation, !settings.agentsCanCreateProjects {
            throw TaskError(.permissionDenied, "Agents can't create projects (Settings › Tasks). Ask the user to create it.")
        }
    }

    /// For an agent's delete when the user wants to be asked: the request, now waiting.
    func approvalNeeded(_ operation: TasksOperation, actor: TaskActor) throws -> TaskApproval? {
        guard actor.kind != .user, settings.askBeforeDeleting else { return nil }
        let what: String
        var taskID: String?
        var projectID: String?
        switch operation {
        case .deleteTask(let id):
            let task = try store.getTask(id)
            what = "\(task.summary.key) \(task.summary.title)"
            taskID = task.id
            projectID = task.summary.projectID
        case .deleteProject(let id):
            let project = try store.getProject(id)
            let count = project.counts.open + project.counts.done + project.counts.canceled
            what = "the project \(project.name) (\(count) task\(count == 1 ? "" : "s"))"
            projectID = project.id
        case .deleteTemplate(let id):
            let template = try store.getTemplate(id)
            what = "the template \(template.name)"
        case .deleteEpic(let id):
            let (epic, tasks) = try store.getEpic(id, project: nil)
            what = "the epic \(epic.name) (its \(tasks.count) task\(tasks.count == 1 ? "" : "s") stay)"
            projectID = epic.projectID
        default:
            return nil
        }
        let approval = TaskApproval(id: ULID.make(), actor: actor, what: what, taskID: taskID, projectID: projectID, createdAt: Date())
        lock.withLock { approvals[approval.id] = (approval, operation) }
        onEvent?(.approvals(pendingApprovals))
        return approval
    }

    // MARK: - Operations

    func run(_ operation: TasksOperation, actor: TaskActor) throws -> TasksReply {
        let store = self.store
        switch operation {
        case .subscribe:
            return .ok
        case .listProjects(let includeDeleted):
            return .projects(try store.listProjects(includeDeleted: includeDeleted))
        case .getProject(let reference):
            let project = try store.getProject(reference)
            return .project(project, tasks: try store.listTasks(TaskQuery(projectID: project.id, limit: 10_000)).tasks)
        case .createProject(let name, let key, let workspaceID, let templateID, let variables):
            let (project, tasks) = try store.createProject(name: name, key: key, workspaceID: workspaceID, templateID: templateID, variables: variables, actor: actor)
            return .project(project, tasks: tasks)
        case .updateProject(let id, let name, let key, let workspaceID):
            let project = try store.updateProject(id: id, name: name, key: key, workspaceID: workspaceID, actor: actor)
            return .project(project, tasks: [])
        case .deleteProject(let id):
            try store.deleteProject(id: id, actor: actor)
            return .ok
        case .suggestKey(let name):
            return .key(try store.suggestKey(for: name))

        case .listTasks(let query):
            let (tasks, cursor) = try store.listTasks(query)
            return .tasks(tasks, nextCursor: cursor)
        case .getTask(let reference):
            return .task(try store.getTask(reference))
        case .nextTask(let project):
            return .task(try store.nextTask(project: project))
        case .createTask(let project, let title, let description, let status, let blocks, let blockedBy, let after):
            return .task(try store.createTask(project: project, title: title, description: description, status: status, blocks: blocks ?? [], blockedBy: blockedBy ?? [], after: after, actor: actor))
        case .updateTask(let id, let title, let description, let status, let sortKey, let moveBetween, let expectedUpdatedAt):
            let move = moveBetween.map { pair in (pair.first ?? nil, pair.count > 1 ? pair[1] : nil) }
            let (task, unblocked) = try store.updateTask(id, title: title, description: description, status: status, sortKey: sortKey, moveBetween: move, expectedUpdatedAt: expectedUpdatedAt, actor: actor)
            return .updated(task, unblocked: unblocked)
        case .deleteTask(let id):
            try store.deleteTask(id, actor: actor)
            return .ok
        case .restoreTask(let id):
            return .task(try store.restoreTask(id, actor: actor))
        case .link(let blocker, let blocked):
            try store.link(blocker: blocker, blocked: blocked, actor: actor)
            return .ok
        case .unlink(let blocker, let blocked):
            try store.unlink(blocker: blocker, blocked: blocked, actor: actor)
            return .ok
        case .addComment(let task, let text):
            return .activity(try store.addComment(task: task, text: text, actor: actor))

        case .listEpics(let project, let includeClosed):
            return .epics(try store.listEpics(project: project, includeClosed: includeClosed))
        case .getEpic(let project, let reference):
            let (epic, tasks) = try store.getEpic(reference, project: project)
            return .epic(epic, tasks: tasks)
        case .createEpic(let project, let name, let description):
            return .epic(try store.createEpic(project: project, name: name, description: description, actor: actor), tasks: [])
        case .updateEpic(let id, let name, let description, let status):
            let epic = try store.updateEpic(id, name: name, description: description, status: status, actor: actor)
            return .epic(epic, tasks: [])
        case .deleteEpic(let id):
            try store.deleteEpic(id, actor: actor)
            return .ok
        case .setEpic(let task, let epic):
            return .task(try store.setEpic(task: task, epic: epic, actor: actor))

        case .addAttachment(let task, let templateTask, let fileName, let data):
            let attachment = try store.addAttachment(task: task, templateTask: templateTask, fileName: fileName, data: data, limit: settings.attachmentLimitBytes, actor: actor)
            let file = try store.getAttachment(attachment.id)
            return .attachment(file.0, path: file.path, text: file.text)
        case .getAttachment(let id):
            let file = try store.getAttachment(id)
            return .attachment(file.0, path: file.path, text: file.text)
        case .removeAttachment(let id):
            try store.removeAttachment(id, actor: actor)
            return .ok

        case .listTemplates:
            return .templates(try store.listTemplates())
        case .getTemplate(let id):
            return .template(try store.getTemplate(id))
        case .saveTemplate(let template):
            return .template(try store.saveTemplate(template, actor: actor))
        case .deleteTemplate(let id):
            try store.deleteTemplate(id, actor: actor)
            return .ok

        case .export(let options):
            return .exported(path: try store.export(options, appVersion: Self.appVersion))
        case .previewImport(let path):
            return .importPreview(try store.previewImport(path: path))
        case .importFile(let path, let choices):
            return .imported(try store.importFile(path: path, choices: choices, actor: actor.kind == .user ? TaskActor(kind: .import) : actor))

        case .getSettings:
            return .settings(settings)
        case .setSettings(let settings):
            try store.saveSettings(settings)
            lock.withLock { _settings = settings }
            onEvent?(.settings(settings))
            return .settings(settings)
        case .listApprovals:
            return .approvals(pendingApprovals)
        case .answerApproval(let id, let approve):
            guard let pending = lock.withLock({ approvals.removeValue(forKey: id) }) else {
                throw TaskError(.notFound, "That request was already answered.")
            }
            onEvent?(.approvals(pendingApprovals))
            if approve { _ = try run(pending.operation, actor: pending.approval.actor) }
            return .approvals(pendingApprovals)
        }
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}
