import Foundation

// Tasks: projects of tasks with links between them, owned by the background server
// (`TaskStore` in NemsServer) so they work with the window closed and agents can use them
// at any time. The app, `nems task` and `nems mcp` all ask the server with `TasksRequest`.

// MARK: - Values

/// ULIDs: 26 characters, sortable by time (48-bit milliseconds, then 80 random bits).
public enum ULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    public static func make(at date: Date = Date()) -> String {
        var ms = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        var time = [Character](repeating: "0", count: 10)
        for index in stride(from: 9, through: 0, by: -1) {
            time[index] = alphabet[Int(ms & 31)]
            ms >>= 5
        }
        var random = [Character](repeating: "0", count: 16)
        for index in 0..<16 { random[index] = alphabet[Int.random(in: 0..<32)] }
        return String(time + random)
    }
}


public enum TaskStatus: String, Codable, Sendable, CaseIterable, Identifiable {
    case todo
    case inProgress = "in_progress"
    case inReview = "in_review"
    case done
    case canceled

    public var id: String { rawValue }

    /// To do, In progress and In review: the task still needs work.
    public var isOpen: Bool { self == .todo || self == .inProgress || self == .inReview }

    public var label: String {
        switch self {
        case .todo: "To do"
        case .inProgress: "In progress"
        case .inReview: "In review"
        case .done: "Done"
        case .canceled: "Canceled"
        }
    }

    /// Accepts the stored value or the label, in any case ("in progress", "IN_REVIEW").
    public init?(loose text: String) {
        let normalized = text.lowercased().trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "_")
        switch normalized {
        case "todo", "to_do", "open": self = .todo
        case "in_progress", "inprogress", "doing", "started": self = .inProgress
        case "in_review", "inreview", "review": self = .inReview
        case "done", "finished", "complete", "completed": self = .done
        case "canceled", "cancelled": self = .canceled
        default: return nil
        }
    }
}

/// Who made a change. Stored as JSON with only the fields that apply.
public struct TaskActor: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case user, agent, mcp, cli, `import`, template, sync
    }

    public var kind: Kind
    /// The agent's name ("Claude Code").
    public var name: String?
    public var workspaceID: String?
    public var paneID: String?
    /// The MCP client's name, for outside clients.
    public var client: String?

    public init(kind: Kind, name: String? = nil, workspaceID: String? = nil, paneID: String? = nil, client: String? = nil) {
        self.kind = kind
        self.name = name
        self.workspaceID = workspaceID
        self.paneID = paneID
        self.client = client
    }

    public static let user = TaskActor(kind: .user)

    enum CodingKeys: String, CodingKey {
        case kind, name, client
        case workspaceID = "workspace_id"
        case paneID = "pane_id"
    }

    /// How activity names this actor: "You", "Claude Code", "nems task".
    public var displayName: String {
        switch kind {
        case .user: "You"
        case .agent: name ?? "An agent"
        case .mcp: client ?? name ?? "An MCP client"
        case .cli: name ?? "nems task"
        case .import: "Import"
        case .template: "Template"
        case .sync: "Sync"
        }
    }
}

/// A project: a named list of tasks with a short key ("NEMS").
public struct TaskProject: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var key: String
    public var name: String
    public var workspaceID: String?
    public var templateID: String?
    public var nextNumber: Int
    public var sortKey: String
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?
    public var counts: Counts

    public struct Counts: Codable, Sendable, Equatable, Hashable {
        public var open: Int
        public var ready: Int
        public var blocked: Int
        public var done: Int
        public var canceled: Int
        public init(open: Int = 0, ready: Int = 0, blocked: Int = 0, done: Int = 0, canceled: Int = 0) {
            self.open = open
            self.ready = ready
            self.blocked = blocked
            self.done = done
            self.canceled = canceled
        }
    }

    public init(id: String, key: String, name: String, workspaceID: String?, templateID: String?, nextNumber: Int, sortKey: String, createdAt: Date, updatedAt: Date, deletedAt: Date?, counts: Counts) {
        self.id = id
        self.key = key
        self.name = name
        self.workspaceID = workspaceID
        self.templateID = templateID
        self.nextNumber = nextNumber
        self.sortKey = sortKey
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.counts = counts
    }
}

/// Another task, as a link or a chip names it.
public struct TaskRef: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var key: String
    public var title: String
    public var status: TaskStatus

    public init(id: String, key: String, title: String, status: TaskStatus) {
        self.id = id
        self.key = key
        self.title = title
        self.status = status
    }
}

/// A task as lists show it.
public struct TaskSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var projectID: String
    public var number: Int
    /// "NEMS-19".
    public var key: String
    public var title: String
    public var status: TaskStatus
    public var sortKey: String
    /// Open and waiting on at least one open task.
    public var isBlocked: Bool
    /// To do and not blocked.
    public var isReady: Bool
    /// Its open blockers.
    public var blockedBy: [TaskRef]
    /// How many open tasks wait on it.
    public var blocksCount: Int
    public var attachmentCount: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var statusChangedAt: Date
    public var deletedAt: Date?
    /// The pane whose agent last changed its status, if one did: the agent working on it.
    public var statusPaneID: String?
    public var statusAgent: String?
    /// The epic it belongs to, if any.
    public var epicID: String?
    public var epicName: String?

    public init(id: String, projectID: String, number: Int, key: String, title: String, status: TaskStatus, sortKey: String, isBlocked: Bool, isReady: Bool, blockedBy: [TaskRef], blocksCount: Int, attachmentCount: Int, createdAt: Date, updatedAt: Date, statusChangedAt: Date, deletedAt: Date?, statusPaneID: String? = nil, statusAgent: String? = nil, epicID: String? = nil, epicName: String? = nil) {
        self.epicID = epicID
        self.epicName = epicName
        self.statusPaneID = statusPaneID
        self.statusAgent = statusAgent
        self.id = id
        self.projectID = projectID
        self.number = number
        self.key = key
        self.title = title
        self.status = status
        self.sortKey = sortKey
        self.isBlocked = isBlocked
        self.isReady = isReady
        self.blockedBy = blockedBy
        self.blocksCount = blocksCount
        self.attachmentCount = attachmentCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.statusChangedAt = statusChangedAt
        self.deletedAt = deletedAt
    }

    public var ref: TaskRef { TaskRef(id: id, key: key, title: title, status: status) }
}

/// A task with everything the detail view shows.
public struct TaskDetail: Codable, Sendable, Equatable, Identifiable {
    public var summary: TaskSummary
    public var description: String
    public var projectKey: String
    public var projectName: String
    /// Every blocker, open or not.
    public var blockers: [TaskRef]
    public var blocking: [TaskRef]
    public var attachments: [TaskAttachment]
    /// Newest first.
    public var activity: [TaskActivity]
    public var createdBy: TaskActor

    public var id: String { summary.id }

    public init(summary: TaskSummary, description: String, projectKey: String, projectName: String, blockers: [TaskRef], blocking: [TaskRef], attachments: [TaskAttachment], activity: [TaskActivity], createdBy: TaskActor) {
        self.summary = summary
        self.description = description
        self.projectKey = projectKey
        self.projectName = projectName
        self.blockers = blockers
        self.blocking = blocking
        self.attachments = attachments
        self.activity = activity
        self.createdBy = createdBy
    }
}

public struct TaskAttachment: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var taskID: String?
    public var templateTaskID: String?
    public var sha256: String
    public var fileName: String
    public var mime: String
    public var size: Int
    public var createdBy: TaskActor
    public var createdAt: Date

    public init(id: String, taskID: String?, templateTaskID: String?, sha256: String, fileName: String, mime: String, size: Int, createdBy: TaskActor, createdAt: Date) {
        self.id = id
        self.taskID = taskID
        self.templateTaskID = templateTaskID
        self.sha256 = sha256
        self.fileName = fileName
        self.mime = mime
        self.size = size
        self.createdBy = createdBy
        self.createdAt = createdAt
    }

    public var isImage: Bool { mime.hasPrefix("image/") }
}

public struct TaskActivity: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var taskID: String?
    public var projectID: String
    public var actor: TaskActor
    /// `created`, `status_changed`, `commented`… (see `TaskStore`).
    public var action: String
    public var details: [String: String]
    public var createdAt: Date

    public init(id: String, taskID: String?, projectID: String, actor: TaskActor, action: String, details: [String: String], createdAt: Date) {
        self.id = id
        self.taskID = taskID
        self.projectID = projectID
        self.actor = actor
        self.action = action
        self.details = details
        self.createdAt = createdAt
    }

    /// What happened, after the actor's name: "moved this to In review".
    public var sentence: String {
        func status(_ key: String) -> String { details[key].flatMap(TaskStatus.init(rawValue:))?.label ?? details[key] ?? "?" }
        switch action {
        case "created": return "created this"
        case "title_changed": return "renamed this to “\(details["to"] ?? "")”"
        case "description_changed": return "edited the description"
        case "status_changed": return "moved this to \(status("to"))"
        case "moved": return "moved this"
        case "linked":
            if let blocker = details["blocker_key"], details["side"] == "blocked" { return "linked it: blocked by \(blocker)" }
            if let blocked = details["blocked_key"] { return "linked it: blocks \(blocked)" }
            return "linked it"
        case "unlinked":
            if let blocker = details["blocker_key"], details["side"] == "blocked" { return "removed the link to \(blocker)" }
            if let blocked = details["blocked_key"] { return "removed the link to \(blocked)" }
            return "removed a link"
        case "unblocked": return "finished \(details["by_key"] ?? "its blocker"), so this is ready"
        case "commented": return "commented"
        case "attachment_added": return "attached \(details["name"] ?? "a file")"
        case "attachment_removed": return "removed \(details["name"] ?? "an attachment")"
        case "deleted": return "deleted this"
        case "restored": return "restored this"
        case "imported": return "imported this"
        case "created_from_template": return "created this from the template “\(details["template"] ?? "")”"
        case "renumbered": return "renumbered this from \(details["from"] ?? "")"
        case "epic_changed":
            if let to = details["to"], !to.isEmpty { return "moved this to the epic “\(to)”" }
            return "took this out of the epic “\(details["from"] ?? "")”"
        default: return action.replacingOccurrences(of: "_", with: " ")
        }
    }
}

public struct TemplateVariable: Codable, Sendable, Equatable, Hashable {
    /// Letters, digits and underscore, as written in `{{name}}`.
    public var name: String
    public var label: String?
    public var defaultValue: String?

    public init(name: String, label: String? = nil, defaultValue: String? = nil) {
        self.name = name
        self.label = label
        self.defaultValue = defaultValue
    }

    enum CodingKeys: String, CodingKey {
        case name, label
        case defaultValue = "default"
    }
}

public struct TemplateTask: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var description: String
    public var sortKey: String
    public var attachments: [TaskAttachment]
    /// The epic, by name, the task goes in; the project gets it when it doesn't have it.
    /// May use `{{variables}}`.
    public var epic: String?

    public init(id: String, title: String, description: String = "", sortKey: String, attachments: [TaskAttachment] = [], epic: String? = nil) {
        self.epic = epic
        self.id = id
        self.title = title
        self.description = description
        self.sortKey = sortKey
        self.attachments = attachments
    }
}

public struct TemplateLink: Codable, Sendable, Equatable, Hashable {
    public var blocker: String
    public var blocked: String
    public init(blocker: String, blocked: String) {
        self.blocker = blocker
        self.blocked = blocked
    }
}

/// The tasks a new project starts with, with their order and links.
public struct TaskTemplate: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var description: String
    public var keyHint: String?
    public var variables: [TemplateVariable]
    public var tasks: [TemplateTask]
    public var links: [TemplateLink]
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: String, name: String, description: String = "", keyHint: String? = nil, variables: [TemplateVariable] = [], tasks: [TemplateTask] = [], links: [TemplateLink] = [], createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.description = description
        self.keyHint = keyHint
        self.variables = variables
        self.tasks = tasks
        self.links = links
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Every `{{name}}` in its titles and descriptions, `name` first, in order of first use.
    public var usedVariableNames: [String] {
        var seen: [String] = ["name"]
        let texts = [description] + tasks.flatMap { [$0.title, $0.description, $0.epic ?? ""] }
        for text in texts {
            for name in TaskTemplate.variableNames(in: text) where !seen.contains(name) { seen.append(name) }
        }
        return seen
    }

    public static func variableNames(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{\s*([A-Za-z0-9_]+)\s*\}\}"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// `text` with every `{{name}}` replaced by its value; unknown names stay.
    public static func fill(_ text: String, with values: [String: String]) -> String {
        guard text.contains("{{"), let regex = try? NSRegularExpression(pattern: #"\{\{\s*([A-Za-z0-9_]+)\s*\}\}"#) else { return text }
        var result = ""
        var last = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text) else { continue }
            result += text[last..<whole.lowerBound]
            result += values[String(text[name])] ?? String(text[whole])
            last = whole.upperBound
        }
        return result + text[last...]
    }

    /// Tasks nothing in the template waits on before them.
    public var readyCount: Int {
        let blocked = Set(links.map(\.blocked))
        return tasks.filter { !blocked.contains($0.id) }.count
    }
}

/// Settings › Tasks: what agents may do. Checked in the server, for every caller but the app.
public struct TasksSettings: Codable, Sendable, Equatable {
    public enum AgentAccess: String, Codable, Sendable, CaseIterable {
        case readWrite = "read_write"
        case readOnly = "read_only"
        case hidden
    }

    public var agentAccess: AgentAccess
    public var askBeforeDeleting: Bool
    public var agentsCanCreateProjects: Bool
    /// Largest attachment, in megabytes.
    public var attachmentLimitMB: Int

    public init(agentAccess: AgentAccess = .readWrite, askBeforeDeleting: Bool = true, agentsCanCreateProjects: Bool = true, attachmentLimitMB: Int = 100) {
        self.agentAccess = agentAccess
        self.askBeforeDeleting = askBeforeDeleting
        self.agentsCanCreateProjects = agentsCanCreateProjects
        self.attachmentLimitMB = attachmentLimitMB
    }

    public var attachmentLimitBytes: Int { attachmentLimitMB * 1024 * 1024 }
}

/// An agent asked to delete something and the user hasn't answered yet.
public struct TaskApproval: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var actor: TaskActor
    /// What would go: "NEMS-19 Scheduled tasks window", or "the project Nems (24 tasks)".
    public var what: String
    public var taskID: String?
    public var projectID: String?
    public var createdAt: Date

    public init(id: String, actor: TaskActor, what: String, taskID: String?, projectID: String?, createdAt: Date) {
        self.id = id
        self.actor = actor
        self.what = what
        self.taskID = taskID
        self.projectID = projectID
        self.createdAt = createdAt
    }
}

// MARK: - Export and import

public enum TaskExportFormat: String, Codable, Sendable, CaseIterable {
    case archive, markdown, csv, json
}

public enum TaskExportScope: Codable, Sendable, Equatable {
    case project(String)
    case allProjects
    case templates
    /// One template, as a `.nemstemplate` file.
    case template(String)
}

public struct TaskExportOptions: Codable, Sendable, Equatable {
    public var format: TaskExportFormat
    public var scope: TaskExportScope
    public var includeClosed: Bool
    public var includeAttachments: Bool
    /// A folder to write into (the file gets its own name), or a file path.
    public var destination: String

    public init(format: TaskExportFormat, scope: TaskExportScope, includeClosed: Bool = true, includeAttachments: Bool = true, destination: String) {
        self.format = format
        self.scope = scope
        self.includeClosed = includeClosed
        self.includeAttachments = includeAttachments
        self.destination = destination
    }
}

/// What an import would do, shown before anything is written.
public struct TaskImportPreview: Codable, Sendable, Equatable {
    public struct Project: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var key: String
        public var name: String
        public var taskCount: Int
        /// The same project (by id) is already here.
        public var existsByID: Bool
        /// Another project already uses the key.
        public var keyTaken: Bool
        public init(id: String, key: String, name: String, taskCount: Int, existsByID: Bool, keyTaken: Bool) {
            self.id = id
            self.key = key
            self.name = name
            self.taskCount = taskCount
            self.existsByID = existsByID
            self.keyTaken = keyTaken
        }
    }

    public var projects: [Project]
    public var templateNames: [String]
    public var attachmentCount: Int
    public init(projects: [Project], templateNames: [String], attachmentCount: Int) {
        self.projects = projects
        self.templateNames = templateNames
        self.attachmentCount = attachmentCount
    }
}

/// The user's answer for one project of an import.
public struct TaskImportChoice: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable { case merge, copy, skip }
    public var projectID: String
    public var mode: Mode
    /// The key to use when the project's own is taken (or for a copy).
    public var key: String?
    public init(projectID: String, mode: Mode, key: String? = nil) {
        self.projectID = projectID
        self.mode = mode
        self.key = key
    }
}

public struct TaskImportReport: Codable, Sendable, Equatable {
    public var projects: [TaskProject]
    public var tasksCreated: Int
    public var tasksUpdated: Int
    public var templates: Int
    public init(projects: [TaskProject], tasksCreated: Int, tasksUpdated: Int, templates: Int) {
        self.projects = projects
        self.tasksCreated = tasksCreated
        self.tasksUpdated = tasksUpdated
        self.templates = templates
    }
}

// MARK: - Errors

public struct TaskError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    public enum Code: String, Codable, Sendable {
        case notFound = "not_found"
        case invalid
        case keyTaken = "key_taken"
        case cycle
        case duplicateLink = "duplicate_link"
        case tooLarge = "too_large"
        case permissionDenied = "permission_denied"
        case needsApproval = "needs_approval"
        case conflict
        case storage
    }

    public var code: Code
    /// Says what to do next.
    public var message: String
    /// The input that was wrong (`invalid`).
    public var field: String?
    /// The keys around the loop (`cycle`), or the approval request (`needs_approval`).
    public var details: [String]?

    public init(_ code: Code, _ message: String, field: String? = nil, details: [String]? = nil) {
        self.code = code
        self.message = message
        self.field = field
        self.details = details
    }

    public var description: String { message }

    public static func notFound(_ what: String) -> TaskError { TaskError(.notFound, "\(what) wasn't found.") }
    public static func invalid(_ field: String, _ reason: String) -> TaskError { TaskError(.invalid, reason, field: field) }
}

// MARK: - Requests

/// One call to the task store, answered with a `TasksResponse` of the same id.
public struct TasksRequest: Codable, Sendable, Equatable {
    public var id: UUID
    /// Who asks. The server fills it from the connection: the app is the user, a pane is
    /// an agent; a tool outside Nems may only say what it is (`mcp` with its client name,
    /// or `cli`).
    public var actor: TaskActor?
    public var operation: TasksOperation

    public init(id: UUID = UUID(), actor: TaskActor? = nil, operation: TasksOperation) {
        self.id = id
        self.actor = actor
        self.operation = operation
    }
}

public struct TaskQuery: Codable, Sendable, Equatable {
    public var projectID: String?
    public var statuses: [TaskStatus]?
    public var ready: Bool?
    public var blocked: Bool?
    public var text: String?
    public var changedSince: Date?
    public var includeDeleted: Bool?
    public var limit: Int
    public var cursor: String?
    /// An epic's id or name (in `projectID`), or "none" for tasks in no epic.
    public var epic: String?

    public init(projectID: String? = nil, statuses: [TaskStatus]? = nil, ready: Bool? = nil, blocked: Bool? = nil, text: String? = nil, changedSince: Date? = nil, includeDeleted: Bool? = nil, limit: Int = 500, cursor: String? = nil, epic: String? = nil) {
        self.epic = epic
        self.projectID = projectID
        self.statuses = statuses
        self.ready = ready
        self.blocked = blocked
        self.text = text
        self.changedSince = changedSince
        self.includeDeleted = includeDeleted
        self.limit = limit
        self.cursor = cursor
    }
}

public enum TasksOperation: Codable, Sendable, Equatable {
    /// Also refreshes the caller's subscription to `tasksEvent`.
    case subscribe
    case listProjects(includeDeleted: Bool)
    /// `project` is an id or a key.
    case getProject(String)
    case createProject(name: String, key: String?, workspaceID: String?, templateID: String?, variables: [String: String]?)
    case updateProject(id: String, name: String?, key: String?, workspaceID: String??)
    case deleteProject(id: String)
    case suggestKey(name: String)

    case listTasks(TaskQuery)
    /// `task` is an id or a key ("NEMS-19").
    case getTask(String)
    case nextTask(projectID: String)
    case createTask(projectID: String, title: String, description: String?, status: TaskStatus?, blocks: [String]?, blockedBy: [String]?, after: String?)
    case updateTask(id: String, title: String?, description: String?, status: TaskStatus?, sortKey: String?, moveBetween: [String?]?, expectedUpdatedAt: Date?)
    case deleteTask(id: String)
    case restoreTask(id: String)
    case link(blocker: String, blocked: String)
    case unlink(blocker: String, blocked: String)
    case addComment(task: String, text: String)

    /// Epics: named groups of a project's tasks.
    case listEpics(projectID: String?, includeClosed: Bool)
    /// `epic` is an id, or a name in `projectID`.
    case getEpic(projectID: String?, epic: String)
    case createEpic(projectID: String, name: String, description: String?)
    case updateEpic(id: String, name: String?, description: String?, status: EpicStatus?)
    /// Its tasks stay, without an epic.
    case deleteEpic(id: String)
    /// Puts a task in an epic (an id or a name in the task's project), or takes it out (nil).
    case setEpic(task: String, epic: String?)

    /// The file's bytes are sent: the server never reads a path a caller names.
    case addAttachment(task: String?, templateTask: String?, fileName: String, data: Data)
    case getAttachment(id: String)
    case removeAttachment(id: String)

    case listTemplates
    case getTemplate(id: String)
    case saveTemplate(TaskTemplate)
    case deleteTemplate(id: String)

    case export(TaskExportOptions)
    /// What importing the file would do; nothing is written.
    case previewImport(path: String)
    case importFile(path: String, choices: [TaskImportChoice])

    case getSettings
    case setSettings(TasksSettings)
    case listApprovals
    case answerApproval(id: String, approve: Bool)
}

public enum TasksReply: Codable, Sendable, Equatable {
    case ok
    case projects([TaskProject])
    case project(TaskProject, tasks: [TaskSummary])
    case key(String)
    case tasks([TaskSummary], nextCursor: String?)
    case task(TaskDetail?)
    /// After an update: the task, and the tasks that just became ready because of it.
    case updated(TaskDetail, unblocked: [TaskRef])
    case activity(TaskActivity)
    /// `path` is read-only; `text` is the file's text when it is small and readable.
    case attachment(TaskAttachment, path: String, text: String?)
    case templates([TaskTemplate])
    case template(TaskTemplate)
    case exported(path: String)
    case importPreview(TaskImportPreview)
    case imported(TaskImportReport)
    case settings(TasksSettings)
    case approvals([TaskApproval])
    case epics([TaskEpic])
    case epic(TaskEpic, tasks: [TaskSummary])
}

public struct TasksResponse: Codable, Sendable, Equatable {
    public var requestID: UUID
    public var reply: TasksReply?
    public var error: TaskError?

    public init(requestID: UUID, reply: TasksReply?, error: TaskError?) {
        self.requestID = requestID
        self.reply = reply
        self.error = error
    }

    public var result: Result<TasksReply, TaskError> {
        if let error { return .failure(error) }
        return .success(reply ?? .ok)
    }
}

/// Sent by the server to every client that subscribed, after each change.
public enum TasksEvent: Codable, Sendable, Equatable {
    /// `kinds`: "project", "task", "link", "attachment", "template", "settings".
    case changed(projectID: String?, taskIDs: [String], kinds: [String])
    case settings(TasksSettings)
    case approvals([TaskApproval])
}

/// Task keys look like NEMS-19: a project key, a dash, a number.
public enum TaskKey {
    /// ("NEMS", 19) for "nems-19".
    public static func parse(_ text: String) -> (project: String, number: Int)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).uppercased()
        guard let dash = trimmed.lastIndex(of: "-") else { return nil }
        let project = String(trimmed[..<dash])
        guard let number = Int(trimmed[trimmed.index(after: dash)...]), number > 0, isValidProjectKey(project) else { return nil }
        return (project, number)
    }

    /// 2–6 uppercase letters or digits, starting with a letter.
    public static func isValidProjectKey(_ key: String) -> Bool {
        guard (2...6).contains(key.count), let first = key.first, first.isASCII, first.isUppercase else { return false }
        return key.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }

    /// A key from a project's name: "Minilytics" → MINI, "Client website" → CW.
    public static func suggest(from name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }.map { String($0).folding(options: .diacriticInsensitive, locale: nil) }
        let ascii = words.map { $0.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) } }.filter { !$0.isEmpty }
        var key: String
        if ascii.count >= 2 {
            key = ascii.map { String($0.prefix(1)) }.joined()
            if key.count < 2 { key = String(ascii[0].prefix(4)) }
        } else {
            key = String((ascii.first ?? "").prefix(4))
        }
        key = String(key.drop { !$0.isLetter }.prefix(6))
        if key.count < 2 { key = (key + "TASK").prefix(4).description }
        return key
    }
}


// MARK: - Epics

/// An epic's own status. Its progress comes from its tasks; when they are all done it
/// reads as done even while it is still open.
public enum EpicStatus: String, Codable, Sendable, CaseIterable, Identifiable {
    case open, done, canceled
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .open: "Open"
        case .done: "Done"
        case .canceled: "Canceled"
        }
    }
}

/// A named group of a project's tasks: "Onboarding", "Tasks v1".
public struct TaskEpic: Codable, Sendable, Equatable, Hashable, Identifiable {
    public struct Counts: Codable, Sendable, Equatable, Hashable {
        /// Tasks in it, canceled ones left out.
        public var total: Int
        public var done: Int
        public var inProgress: Int
        public var ready: Int
        public var blocked: Int

        public init(total: Int = 0, done: Int = 0, inProgress: Int = 0, ready: Int = 0, blocked: Int = 0) {
            self.total = total
            self.done = done
            self.inProgress = inProgress
            self.ready = ready
            self.blocked = blocked
        }
    }

    public var id: String
    public var projectID: String
    public var name: String
    public var description: String
    public var status: EpicStatus
    public var sortKey: String
    public var counts: Counts
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?

    public init(id: String, projectID: String, name: String, description: String = "", status: EpicStatus = .open, sortKey: String, counts: Counts = .init(), createdAt: Date, updatedAt: Date, deletedAt: Date? = nil) {
        self.id = id
        self.projectID = projectID
        self.name = name
        self.description = description
        self.status = status
        self.sortKey = sortKey
        self.counts = counts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    /// Done by hand, or every task in it done.
    public var isComplete: Bool { status == .done || (status == .open && counts.total > 0 && counts.done == counts.total) }
    /// 0…1: done tasks of all.
    public var progress: Double { counts.total == 0 ? 0 : Double(counts.done) / Double(counts.total) }
}
