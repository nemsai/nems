import Foundation
import NemsProtocol

/// Calls the task store from a tool (`nems task`, `nems mcp`) over the server's socket.
enum TasksClient {
    /// For tests: the socket and pane to use instead of the environment's.
    nonisolated(unsafe) static var socketOverride: String?
    nonisolated(unsafe) static var paneOverride: String?

    /// Who the tool says it is; the server decides (a pane's agent is that agent).
    static func actor(kind: TaskActor.Kind, client: String?) -> TaskActor {
        let environment = ProcessInfo.processInfo.environment
        return TaskActor(kind: kind, paneID: paneOverride ?? environment["NEMS_PANE_ID"] ?? environment["NEMS_SESSION_ID"], client: client)
    }

    static func call(_ operation: TasksOperation, actor: TaskActor, waitingUpTo seconds: TimeInterval = 120) throws -> TasksReply {
        let environment = ProcessInfo.processInfo.environment
        let socket = socketOverride ?? environment["NEMS_SOCKET_PATH"] ?? environment["NEMS_SOCKET"] ?? NemsPaths.socket.path
        let fd: Int32
        do {
            fd = try UnixSocket.connect(path: socket)
        } catch {
            throw TaskError(.storage, "Can't reach Nems (\(socket)). Is Nems running?")
        }
        let connection = BlockingFrames(fd: fd)
        defer { connection.close() }
        try connection.send(.message(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: actor.kind == .mcp ? "nems-mcp" : "nems-cli")))
        let request = TasksRequest(actor: actor, operation: operation)
        try connection.send(.message(ClientMessage.tasks(request)))
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            guard let frame = try connection.receive(until: deadline) else { break }
            guard let message = try? frame.decodeMessage(ServerMessage.self) else { continue }
            switch message {
            case .hello(let version, _) where version != nemsProtocolVersion:
                throw TaskError(.storage, "The Nems server is from another version. Restart it: Nems › Quit + Server, then open Nems.")
            case .tasks(let response) where response.requestID == request.id:
                return try response.result.get()
            case .error(let text):
                throw TaskError(.storage, "\(text). The Nems server may be from an older version: restart it with Nems › Quit + Server.")
            default:
                continue
            }
        }
        throw TaskError(.storage, "Nems didn't answer in time.")
    }
}

/// Tasks as JSON for agents and scripts: the shapes of the MCP tools.
enum TasksJSON {
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = ISO8601DateFormatter()

    static func string(_ object: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func project(_ project: TaskProject) -> [String: Any] {
        ["key": project.key, "name": project.name, "id": project.id, "workspace": project.workspaceID as Any? ?? NSNull(),
         "open": project.counts.open, "ready": project.counts.ready, "blocked": project.counts.blocked, "done": project.counts.done]
    }

    static func summary(_ task: TaskSummary) -> [String: Any] {
        var object: [String: Any] = ["key": task.key, "title": task.title, "status": task.status.rawValue, "ready": task.isReady,
                                     "blocked_by": task.blockedBy.map(\.key), "id": task.id]
        if let epic = task.epicName { object["epic"] = epic }
        return object
    }

    static func epic(_ epic: TaskEpic) -> [String: Any] {
        ["name": epic.name, "id": epic.id, "status": epic.isComplete && epic.status == .open ? "done" : epic.status.rawValue,
         "description": epic.description, "tasks": epic.counts.total, "done": epic.counts.done,
         "in_progress": epic.counts.inProgress, "ready": epic.counts.ready, "blocked": epic.counts.blocked]
    }

    static func ref(_ ref: TaskRef) -> [String: Any] {
        ["key": ref.key, "title": ref.title, "status": ref.status.rawValue]
    }

    static func attachment(_ attachment: TaskAttachment) -> [String: Any] {
        ["id": attachment.id, "file_name": attachment.fileName, "mime": attachment.mime, "size": attachment.size]
    }

    static func activity(_ entry: TaskActivity) -> [String: Any] {
        var object: [String: Any] = ["at": iso.string(from: entry.createdAt), "who": entry.actor.displayName, "action": entry.action]
        if !entry.details.isEmpty { object["details"] = entry.details }
        return object
    }

    static func detail(_ task: TaskDetail, activity limit: Int = 20) -> [String: Any] {
        [
            "key": task.summary.key, "id": task.id, "project": task.projectKey, "title": task.summary.title,
            "status": task.summary.status.rawValue, "ready": task.summary.isReady, "blocked": task.summary.isBlocked,
            "description": task.description, "epic": task.summary.epicName as Any? ?? NSNull(),
            "blocked_by": task.blockers.map(ref), "blocks": task.blocking.map(ref),
            "attachments": task.attachments.map(attachment),
            "activity": task.activity.prefix(limit).map(activity),
            "updated_at": iso.string(from: task.summary.updatedAt),
        ]
    }

    static func template(_ template: TaskTemplate) -> [String: Any] {
        ["name": template.name, "id": template.id, "description": template.description,
         "variables": template.variables.map { variable -> [String: Any] in
             var object: [String: Any] = ["name": variable.name]
             if let label = variable.label { object["label"] = label }
             if let value = variable.defaultValue { object["default"] = value }
             return object
         },
         "task_count": template.tasks.count]
    }

    static func error(_ error: TaskError) -> [String: Any] {
        var details: [String: Any] = [:]
        if let field = error.field { details["field"] = field }
        if let list = error.details { details["path"] = list }
        return ["code": error.code.rawValue, "message": error.message, "details": details]
    }

    /// Markdown with front matter, like an exported task file.
    static func markdown(_ task: TaskDetail) -> String {
        var lines = ["---", "key: \(task.summary.key)", "id: \(task.id)", "title: \(TaskStore.yamlString(task.summary.title))", "status: \(task.summary.status.rawValue)"]
        lines.append("blocked_by: [\(task.blockers.map(\.key).joined(separator: ", "))]")
        lines.append("blocks: [\(task.blocking.map(\.key).joined(separator: ", "))]")
        lines.append("attachments: [\(task.attachments.map { TaskStore.yamlString($0.fileName) }.joined(separator: ", "))]")
        lines.append("updated: \(iso.string(from: task.summary.updatedAt))")
        lines += ["---", "", task.description]
        return lines.joined(separator: "\n") + "\n"
    }
}

/// `nems task …`: the task store for scripts and agents without MCP.
enum TasksCLI {
    static let usage = """
    nems task — projects and tasks in Nems.

      nems task projects                         Projects with open, ready and blocked counts.
      nems task list [--project NEMS] [--status todo,in_progress] [--ready] [--blocked] [--query text] [--epic "Name"|none]
      nems task show NEMS-19                     A task with its description, links and activity.
      nems task next --project NEMS              The next ready task.
      nems task add --project NEMS "Title" [--description-file file.md] [--blocked-by NEMS-18] [--blocks NEMS-20] [--epic "Name"]
      nems task set NEMS-19 [--status done] [--title "…"] [--description-file file.md] [--epic "Name"|none]
      nems task link NEMS-18 blocks NEMS-19      (and `nems task unlink NEMS-18 blocks NEMS-19`)
      nems task comment NEMS-19 "Text"
      nems task attach NEMS-19 ./screenshot.png
      nems task delete NEMS-19
      nems task epics [--project NEMS] [--all]   Epics with their progress (--all: done and canceled too).
      nems task epic "Onboarding" [--project NEMS]          An epic and its tasks.
      nems task new-epic --project NEMS "Onboarding" [--description "…"]
      nems task epic-set "Onboarding" [--project NEMS] [--name "…"] [--status open|done|canceled] [--description "…"]
      nems task delete-epic "Onboarding" [--project NEMS]   Its tasks stay.
      nems task templates                        Project templates.
      nems task new-project "Name" [--key KEY] [--template "SaaS product"] [--var domain=x.app]
      nems task export [--project NEMS] --format archive|markdown|csv|json --out ./export
      nems task import ./file.zip [--yes]

    Add --json for JSON. Statuses: todo, in_progress, in_review, done, canceled.
    """

    static func run(_ arguments: [String], json: Bool) throws {
        var arguments = arguments
        guard let command = arguments.first, !["help", "-h", "--help"].contains(command) else {
            print(usage)
            return
        }
        arguments.removeFirst()
        let actor = TasksClient.actor(kind: .cli, client: nil)
        func call(_ operation: TasksOperation) throws -> TasksReply {
            try TasksClient.call(operation, actor: actor)
        }
        func option(_ name: String) throws -> String? {
            guard let index = arguments.firstIndex(of: name) else { return nil }
            guard index + 1 < arguments.count else { throw NemsCLIMain.UsageError("\(name) takes a value") }
            let value = arguments[index + 1]
            arguments.removeSubrange(index...(index + 1))
            return value
        }
        func options(_ name: String) throws -> [String] {
            var values: [String] = []
            while let value = try option(name) { values += value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            return values
        }
        func flag(_ name: String) -> Bool {
            guard let index = arguments.firstIndex(of: name) else { return false }
            arguments.remove(at: index)
            return true
        }
        func file(_ path: String?) throws -> String? {
            guard let path else { return nil }
            if path == "-" { return String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }
            guard let data = FileManager.default.contents(atPath: NemsCLIMain.absolutePath(path)) else { throw NemsCLIMain.Failure("can't read \(path)") }
            return String(decoding: data, as: UTF8.self)
        }
        func status(_ text: String) throws -> TaskStatus {
            guard let status = TaskStatus(loose: text) else { throw NemsCLIMain.UsageError("“\(text)” isn't a status: todo, in_progress, in_review, done or canceled") }
            return status
        }
        func out(_ object: Any, _ text: @autoclosure () -> String) {
            print(json ? TasksJSON.string(object) : text())
        }

        switch command {
        case "projects":
            guard case .projects(let projects) = try call(.listProjects(includeDeleted: false)) else { return }
            out(projects.map(TasksJSON.project), projects.isEmpty ? "No projects yet. Create one with `nems task new-project \"Name\"`." : projects.map { project in
                "\(project.key.padding(toLength: 7, withPad: " ", startingAt: 0)) \(project.name) · \(project.counts.open) open · \(project.counts.ready) ready · \(project.counts.blocked) blocked · \(project.counts.done) done"
            }.joined(separator: "\n"))

        case "list":
            let project = try option("--project")
            let statuses = try options("--status").map(status)
            let query = try option("--query")
            let limit = try option("--limit").flatMap(Int.init) ?? 200
            let ready = flag("--ready") ? true : nil
            let blocked = flag("--blocked") ? true : nil
            let epic = try option("--epic")
            guard case .tasks(let tasks, let cursor) = try call(.listTasks(TaskQuery(projectID: project, statuses: statuses.isEmpty ? nil : statuses, ready: ready, blocked: blocked, text: query, limit: limit, epic: epic))) else { return }
            out(["tasks": tasks.map(TasksJSON.summary), "next_cursor": cursor as Any? ?? NSNull()], tasks.isEmpty ? "No tasks." : tasks.map(line).joined(separator: "\n"))

        case "show":
            guard let reference = arguments.first else { throw NemsCLIMain.UsageError("nems task show NEMS-19") }
            guard case .task(let task?) = try call(.getTask(reference)) else { throw NemsCLIMain.Failure("no task \(reference)") }
            out(TasksJSON.detail(task, activity: 50), describe(task))

        case "next":
            guard let project = try option("--project") ?? arguments.first else { throw NemsCLIMain.UsageError("nems task next --project NEMS") }
            guard case .task(let task) = try call(.nextTask(projectID: project)) else { return }
            if let task {
                out(TasksJSON.detail(task), describe(task))
            } else {
                out(["task": NSNull(), "reason": "Nothing is ready: every open task is in progress, in review or blocked."], "Nothing is ready in \(project): every open task is in progress, in review or blocked.")
            }

        case "add":
            guard let project = try option("--project") else { throw NemsCLIMain.UsageError("nems task add --project NEMS \"Title\"") }
            let description = try file(try option("--description-file")) ?? option("--description")
            let blockedBy = try options("--blocked-by")
            let blocks = try options("--blocks")
            let taskStatus = try option("--status").map(status)
            let epic = try option("--epic")
            // A wrong epic name fails before the task is made.
            if let epic { _ = try call(.getEpic(projectID: project, epic: epic)) }
            let title = arguments.joined(separator: " ")
            guard case .task(var task?) = try call(.createTask(projectID: project, title: title, description: description, status: taskStatus, blocks: blocks, blockedBy: blockedBy, after: nil)) else { return }
            if let epic, case .task(let inEpic?) = try call(.setEpic(task: task.id, epic: epic)) { task = inEpic }
            out(TasksJSON.detail(task), "Created \(task.summary.key) \(task.summary.title)\(task.summary.epicName.map { " in \($0)" } ?? "")\(task.summary.isBlocked ? " (blocked)" : "")")

        case "set", "update":
            guard let reference = arguments.first else { throw NemsCLIMain.UsageError("nems task set NEMS-19 --status done") }
            arguments.removeFirst()
            let newStatus = try option("--status").map(status)
            let title = try option("--title")
            let description = try file(try option("--description-file")) ?? option("--description")
            let epic = try option("--epic")
            guard newStatus != nil || title != nil || description != nil || epic != nil else { throw NemsCLIMain.UsageError("say what to change: --status, --title, --description-file or --epic") }
            if let epic {
                _ = try call(.setEpic(task: reference, epic: epic.lowercased() == "none" ? nil : epic))
                if newStatus == nil && title == nil && description == nil {
                    guard case .task(let task?) = try call(.getTask(reference)) else { return }
                    out(["task": TasksJSON.detail(task), "unblocked": [String]()], task.summary.epicName.map { "\(task.summary.key) is in \($0)." } ?? "\(task.summary.key) is in no epic.")
                    return
                }
            }
            guard case .updated(let task, let unblocked) = try call(.updateTask(id: reference, title: title, description: description, status: newStatus, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil)) else { return }
            var text = "\(task.summary.key) is \(task.summary.status.label.lowercased())."
            if !unblocked.isEmpty { text += " Unblocked: \(unblocked.map(\.key).joined(separator: ", "))." }
            out(["task": TasksJSON.detail(task), "unblocked": unblocked.map(\.key)], text)

        case "link", "unlink":
            // `link A blocks B`, or `link A B`.
            let words = arguments.filter { $0.lowercased() != "blocks" }
            guard words.count == 2 else { throw NemsCLIMain.UsageError("nems task \(command) NEMS-18 blocks NEMS-19") }
            _ = try call(command == "link" ? .link(blocker: words[0], blocked: words[1]) : .unlink(blocker: words[0], blocked: words[1]))
            out(["ok": true], command == "link" ? "\(words[0].uppercased()) blocks \(words[1].uppercased())." : "\(words[0].uppercased()) no longer blocks \(words[1].uppercased()).")

        case "comment":
            guard arguments.count >= 2 else { throw NemsCLIMain.UsageError("nems task comment NEMS-19 \"Text\"") }
            _ = try call(.addComment(task: arguments[0], text: try NemsCLIMain.text(arguments.dropFirst())))
            out(["ok": true], "Commented on \(arguments[0].uppercased()).")

        case "attach":
            guard arguments.count == 2 else { throw NemsCLIMain.UsageError("nems task attach NEMS-19 ./file.png") }
            let path = NemsCLIMain.absolutePath(arguments[1])
            guard let data = FileManager.default.contents(atPath: path) else { throw NemsCLIMain.Failure("can't read \(arguments[1])") }
            guard case .attachment(let attachment, _, _) = try call(.addAttachment(task: arguments[0], templateTask: nil, fileName: (path as NSString).lastPathComponent, data: data)) else { return }
            out(TasksJSON.attachment(attachment), "Attached \(attachment.fileName) to \(arguments[0].uppercased()).")

        case "delete":
            guard let reference = arguments.first else { throw NemsCLIMain.UsageError("nems task delete NEMS-19") }
            _ = try call(.deleteTask(id: reference))
            out(["ok": true], "Deleted \(reference.uppercased()).")

        case "templates":
            guard case .templates(let templates) = try call(.listTemplates) else { return }
            out(templates.map(TasksJSON.template), templates.isEmpty ? "No templates. Make them in Nems › Settings › Tasks." : templates.map { template in
                "\(template.name) · \(template.tasks.count) tasks\(template.variables.isEmpty ? "" : " · fill in: \(template.variables.map(\.name).joined(separator: ", "))")"
            }.joined(separator: "\n"))

        case "new-project":
            let key = try option("--key")
            let template = try option("--template")
            var variables: [String: String] = [:]
            for pair in try options("--var") {
                guard let equals = pair.firstIndex(of: "=") else { throw NemsCLIMain.UsageError("--var takes name=value") }
                variables[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
            }
            let name = arguments.joined(separator: " ")
            guard case .project(let project, let tasks) = try call(.createProject(name: name, key: key, workspaceID: nil, templateID: template, variables: variables.isEmpty ? nil : variables)) else { return }
            out(["project": TasksJSON.project(project), "tasks": tasks.map(TasksJSON.summary)],
                "Created \(project.key) · \(tasks.count) task\(tasks.count == 1 ? "" : "s"), \(tasks.filter(\.isReady).count) ready")

        case "export":
            let project = try option("--project")
            let formatName = try option("--format") ?? "archive"
            guard let format = TaskExportFormat(rawValue: formatName) else { throw NemsCLIMain.UsageError("--format is archive, markdown, csv or json") }
            let outPath = NemsCLIMain.absolutePath(try option("--out") ?? ".")
            let scope: TaskExportScope = flag("--templates") ? .templates : project.map { .project($0) } ?? .allProjects
            let includeClosed = !flag("--open-only")
            let includeAttachments = !flag("--no-attachments")
            guard case .exported(let path) = try call(.export(TaskExportOptions(format: format, scope: scope, includeClosed: includeClosed, includeAttachments: includeAttachments, destination: outPath))) else { return }
            out(["path": path], "Exported to \(path)")

        case "import":
            let yes = flag("--yes") || flag("-y")
            guard let file = arguments.first else { throw NemsCLIMain.UsageError("nems task import ./file.zip [--yes]") }
            let path = NemsCLIMain.absolutePath(file)
            guard case .importPreview(let preview) = try call(.previewImport(path: path)) else { return }
            var choices: [TaskImportChoice] = []
            var lines: [String] = []
            for project in preview.projects {
                if project.existsByID {
                    choices.append(TaskImportChoice(projectID: project.id, mode: .merge))
                    lines.append("\(project.key) \(project.name): \(project.taskCount) tasks, merged into the project already here")
                } else if project.keyTaken {
                    choices.append(TaskImportChoice(projectID: project.id, mode: .copy))
                    lines.append("\(project.key) \(project.name): \(project.taskCount) tasks, as a copy with a new key (\(project.key) is taken)")
                } else {
                    lines.append("\(project.key) \(project.name): \(project.taskCount) tasks")
                }
            }
            if !preview.templateNames.isEmpty { lines.append("Templates: \(preview.templateNames.joined(separator: ", "))") }
            if !json { print(lines.joined(separator: "\n")) }
            if !yes {
                guard isatty(STDIN_FILENO) != 0 else { throw NemsCLIMain.UsageError("add --yes to import without asking") }
                print("Import? [y/N] ", terminator: "")
                guard let answer = readLine(), answer.lowercased().hasPrefix("y") else { return }
            }
            guard case .imported(let report) = try call(.importFile(path: path, choices: choices)) else { return }
            out(["projects": report.projects.map(TasksJSON.project), "created": report.tasksCreated, "updated": report.tasksUpdated, "templates": report.templates],
                "Imported: \(report.tasksCreated) new task\(report.tasksCreated == 1 ? "" : "s"), \(report.tasksUpdated) updated, \(report.templates) template\(report.templates == 1 ? "" : "s").")

        case "epics":
            let project = try option("--project")
            let all = flag("--all")
            guard case .epics(let epics) = try call(.listEpics(projectID: project, includeClosed: all)) else { return }
            out(epics.map(TasksJSON.epic), epics.isEmpty ? "No epics\(project.map { " in \($0)" } ?? ""). Create one with `nems task new-epic --project KEY \"Name\"`." : epics.map(epicLine).joined(separator: "\n"))

        case "epic":
            guard let reference = arguments.first else { throw NemsCLIMain.UsageError("nems task epic \"Onboarding\" --project NEMS") }
            let project = try option("--project")
            guard case .epic(let epic, let tasks) = try call(.getEpic(projectID: project, epic: reference)) else { return }
            var object = TasksJSON.epic(epic)
            object["task_list"] = tasks.map(TasksJSON.summary)
            out(object, ([epicLine(epic)] + (epic.description.isEmpty ? [] : ["", epic.description]) + [""] + (tasks.isEmpty ? ["No tasks in it yet."] : tasks.map(line))).joined(separator: "\n"))

        case "new-epic":
            guard let project = try option("--project") else { throw NemsCLIMain.UsageError("nems task new-epic --project NEMS \"Onboarding\"") }
            let description = try file(try option("--description-file")) ?? option("--description")
            let name = arguments.joined(separator: " ")
            guard case .epic(let epic, _) = try call(.createEpic(projectID: project, name: name, description: description)) else { return }
            out(TasksJSON.epic(epic), "Created the epic \(epic.name). Add tasks with `nems task set KEY --epic \"\(epic.name)\"`.")

        case "epic-set":
            guard let reference = arguments.first else { throw NemsCLIMain.UsageError("nems task epic-set \"Onboarding\" --status done") }
            arguments.removeFirst()
            let project = try option("--project")
            let name = try option("--name")
            let description = try file(try option("--description-file")) ?? option("--description")
            let newStatus = try option("--status").map { text -> EpicStatus in
                guard let status = EpicStatus(rawValue: text.lowercased()) else { throw NemsCLIMain.UsageError("“\(text)” isn't an epic status: open, done or canceled") }
                return status
            }
            guard name != nil || description != nil || newStatus != nil else { throw NemsCLIMain.UsageError("say what to change: --name, --status or --description") }
            guard case .epic(let found, _) = try call(.getEpic(projectID: project, epic: reference)) else { return }
            guard case .epic(let epic, _) = try call(.updateEpic(id: found.id, name: name, description: description, status: newStatus)) else { return }
            out(TasksJSON.epic(epic), epicLine(epic))

        case "delete-epic":
            guard let reference = arguments.first else { throw NemsCLIMain.UsageError("nems task delete-epic \"Onboarding\" --project NEMS") }
            let project = try option("--project")
            guard case .epic(let epic, _) = try call(.getEpic(projectID: project, epic: reference)) else { return }
            _ = try call(.deleteEpic(id: epic.id))
            out(["ok": true], "Deleted the epic \(epic.name). Its tasks stay, in no epic.")

        default:
            throw NemsCLIMain.UsageError("unknown task command “\(command)”. Run `nems task help`.")
        }
    }

    static func epicLine(_ epic: TaskEpic) -> String {
        let state = epic.status == .open ? (epic.isComplete ? "done" : "\(epic.counts.done) of \(epic.counts.total) done") : epic.status.label.lowercased()
        return "\(epic.name) · \(state)\(epic.counts.ready > 0 && epic.status == .open ? " · \(epic.counts.ready) ready" : "")"
    }

    static func line(_ task: TaskSummary) -> String {
        var text = "\(task.key.padding(toLength: 9, withPad: " ", startingAt: 0)) \(task.status.label.padding(toLength: 11, withPad: " ", startingAt: 0)) \(task.title)"
        if let epic = task.epicName { text += "  ‹\(epic)›" }
        if task.isBlocked { text += "  [blocked by \(task.blockedBy.map(\.key).joined(separator: ", "))]" } else if task.isReady { text += "  [ready]" }
        return text
    }

    static func describe(_ task: TaskDetail) -> String {
        var lines = ["\(task.summary.key) · \(task.summary.status.label)\(task.summary.isBlocked ? " · blocked" : task.summary.isReady ? " · ready" : "")\(task.summary.epicName.map { " · epic: \($0)" } ?? "")", task.summary.title]
        if !task.description.isEmpty { lines += ["", task.description] }
        if !task.blockers.isEmpty { lines += ["", "Blocked by: " + task.blockers.map { "\($0.key) \($0.title) (\($0.status.label))" }.joined(separator: "; ")] }
        if !task.blocking.isEmpty { lines.append("Blocks: " + task.blocking.map { "\($0.key) \($0.title) (\($0.status.label))" }.joined(separator: "; ")) }
        if !task.attachments.isEmpty { lines.append("Attachments: " + task.attachments.map { "\($0.fileName) (\($0.id))" }.joined(separator: ", ")) }
        if !task.activity.isEmpty {
            lines += ["", "Activity:"]
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            for entry in task.activity.prefix(10) {
                var line = "  \(formatter.string(from: entry.createdAt))  \(entry.actor.displayName) \(entry.sentence)"
                if entry.action == "commented", let text = entry.details["text"] { line += ": \(text)" }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// The `tasks_` tools of `nems mcp`.
enum TasksMCP {
    /// The MCP client's name from `initialize`, for activity.
    nonisolated(unsafe) static var clientName: String?

    static func actor() -> TaskActor { TasksClient.actor(kind: .mcp, client: clientName) }

    /// Hidden when the user chose "Not see tasks".
    static func isHidden() -> Bool {
        guard case .settings(let settings)? = try? TasksClient.call(.getSettings, actor: actor(), waitingUpTo: 5) else { return false }
        return settings.agentAccess == .hidden
    }

    static func handles(_ name: String) -> Bool { name.hasPrefix("tasks_") }

    static func call(_ name: String, _ a: [String: Any]) -> [String: Any] {
        func text(_ text: String, error: Bool = false) -> [String: Any] {
            ["content": [["type": "text", "text": text]], "isError": error]
        }
        func string(_ key: String) -> String? {
            (a[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        }
        func required(_ key: String) throws -> String {
            guard let value = string(key) else { throw TaskError.invalid(key, "\(name) needs “\(key)”.") }
            return value
        }
        func strings(_ key: String) -> [String]? {
            if let list = a[key] as? [String] { return list }
            if let one = string(key) { return one.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            return nil
        }
        func status(_ value: String?) throws -> TaskStatus? {
            guard let value else { return nil }
            guard let status = TaskStatus(loose: value) else { throw TaskError.invalid("status", "“\(value)” isn't a status: todo, in_progress, in_review, done or canceled.") }
            return status
        }
        let actor = actor()
        func call(_ operation: TasksOperation) throws -> TasksReply { try TasksClient.call(operation, actor: actor) }
        do {
            let result: Any
            switch name {
            case "tasks_list_projects":
                guard case .projects(let projects) = try call(.listProjects(includeDeleted: false)) else { return text("[]") }
                result = projects.map(TasksJSON.project)
            case "tasks_create_project":
                var variables: [String: String] = [:]
                for (key, value) in a["variables"] as? [String: Any] ?? [:] { variables[key] = "\(value)" }
                guard case .project(let project, let tasks) = try call(.createProject(name: try required("name"), key: string("key"), workspaceID: string("workspace"), templateID: string("template"), variables: variables.isEmpty ? nil : variables)) else { return text("{}") }
                result = ["project": TasksJSON.project(project), "tasks": tasks.map { ["key": $0.key, "title": $0.title, "ready": $0.isReady] }]
            case "tasks_list":
                let statuses = try (strings("status") ?? []).map { try status($0)! }
                let limit = min(max((a["limit"] as? NSNumber)?.intValue ?? 50, 1), 200)
                guard case .tasks(let tasks, let cursor) = try call(.listTasks(TaskQuery(projectID: string("project"), statuses: statuses.isEmpty ? nil : statuses, ready: a["ready"] as? Bool, blocked: a["blocked"] as? Bool, text: string("query"), limit: limit, cursor: string("cursor"), epic: string("epic")))) else { return text("{}") }
                result = ["tasks": tasks.map { task -> [String: Any] in
                    var object: [String: Any] = ["key": task.key, "title": task.title, "status": task.status.rawValue, "blocked_by": task.blockedBy.map(\.key), "ready": task.isReady]
                    if let epic = task.epicName { object["epic"] = epic }
                    return object
                }, "next_cursor": cursor as Any? ?? NSNull()]
            case "tasks_get":
                guard case .task(let task?) = try call(.getTask(try required("task"))) else { throw TaskError.notFound("The task") }
                result = TasksJSON.detail(task)
            case "tasks_next":
                let project = try required("project")
                guard case .task(let task) = try call(.nextTask(projectID: project)) else { return text("{}") }
                if let task {
                    result = TasksJSON.detail(task)
                } else {
                    guard case .tasks(let open, _) = try call(.listTasks(TaskQuery(projectID: project, statuses: [.todo, .inProgress, .inReview], limit: 200))) else { return text("{}") }
                    let reason = open.isEmpty ? "No open tasks in \(project.uppercased())." : "Nothing is ready: \(open.filter(\.isBlocked).count) blocked, \(open.filter { $0.status == .inProgress }.count) in progress, \(open.filter { $0.status == .inReview }.count) in review."
                    result = ["task": NSNull(), "reason": reason]
                }
            case "tasks_create":
                // A wrong epic name fails before the task is made.
                if let epic = string("epic") { _ = try call(.getEpic(projectID: try required("project"), epic: epic)) }
                guard case .task(var task?) = try call(.createTask(projectID: try required("project"), title: try required("title"), description: a["description"] as? String, status: try status(string("status")), blocks: strings("blocks"), blockedBy: strings("blocked_by"), after: nil)) else { return text("{}") }
                if let epic = string("epic"), case .task(let inEpic?) = try call(.setEpic(task: task.id, epic: epic)) { task = inEpic }
                result = TasksJSON.detail(task)
            case "tasks_update":
                if let epic = string("epic") {
                    _ = try call(.setEpic(task: try required("task"), epic: epic.lowercased() == "none" ? nil : epic))
                }
                guard case .updated(let task, let unblocked) = try call(.updateTask(id: try required("task"), title: string("title"), description: a["description"] as? String, status: try status(string("status")), sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil)) else { return text("{}") }
                result = ["task": TasksJSON.detail(task), "unblocked": unblocked.map(\.key)]
            case "tasks_link":
                _ = try call(.link(blocker: try required("blocker"), blocked: try required("blocked")))
                result = ["ok": true]
            case "tasks_unlink":
                _ = try call(.unlink(blocker: try required("blocker"), blocked: try required("blocked")))
                result = ["ok": true]
            case "tasks_comment":
                _ = try call(.addComment(task: try required("task"), text: try required("text")))
                result = ["ok": true]
            case "tasks_attach":
                let path = NemsCLIMain.absolutePath(try required("path"))
                guard let data = FileManager.default.contents(atPath: path) else { throw TaskError(.notFound, "Can't read \(path).") }
                guard case .attachment(let attachment, _, _) = try call(.addAttachment(task: try required("task"), templateTask: nil, fileName: (path as NSString).lastPathComponent, data: data)) else { return text("{}") }
                result = TasksJSON.attachment(attachment)
            case "tasks_read_attachment":
                guard case .attachment(let attachment, let path, let content) = try call(.getAttachment(id: try required("attachment"))) else { return text("{}") }
                var object: [String: Any] = ["path": path, "mime": attachment.mime, "size": attachment.size, "file_name": attachment.fileName]
                if let content { object["text"] = content }
                result = object
            case "tasks_list_templates":
                guard case .templates(let templates) = try call(.listTemplates) else { return text("[]") }
                result = templates.map(TasksJSON.template)
            case "tasks_epics":
                guard case .epics(let epics) = try call(.listEpics(projectID: string("project"), includeClosed: a["include_closed"] as? Bool ?? false)) else { return text("[]") }
                result = epics.map(TasksJSON.epic)
            case "tasks_get_epic":
                guard case .epic(let epic, let tasks) = try call(.getEpic(projectID: string("project"), epic: try required("epic"))) else { return text("{}") }
                var object = TasksJSON.epic(epic)
                object["task_list"] = tasks.map(TasksJSON.summary)
                result = object
            case "tasks_create_epic":
                guard case .epic(let epic, _) = try call(.createEpic(projectID: try required("project"), name: try required("name"), description: a["description"] as? String)) else { return text("{}") }
                result = TasksJSON.epic(epic)
            case "tasks_update_epic":
                guard case .epic(let found, _) = try call(.getEpic(projectID: string("project"), epic: try required("epic"))) else { return text("{}") }
                let newStatus = try string("status").map { text -> EpicStatus in
                    guard let status = EpicStatus(rawValue: text.lowercased()) else { throw TaskError.invalid("status", "“\(text)” isn't an epic status: open, done or canceled.") }
                    return status
                }
                guard case .epic(let epic, _) = try call(.updateEpic(id: found.id, name: string("name"), description: a["description"] as? String, status: newStatus)) else { return text("{}") }
                result = TasksJSON.epic(epic)
            case "tasks_delete":
                if let epic = string("epic") {
                    guard case .epic(let found, _) = try call(.getEpic(projectID: string("project"), epic: epic)) else { return text("{}") }
                    _ = try call(.deleteEpic(id: found.id))
                } else if let task = string("task") {
                    _ = try call(.deleteTask(id: task))
                } else if let project = string("project") {
                    _ = try call(.deleteProject(id: project))
                } else {
                    throw TaskError.invalid("task", "tasks_delete needs “task”, “epic” or “project”.")
                }
                result = ["ok": true]
            default:
                return text("unknown tool \(name)", error: true)
            }
            return text(TasksJSON.string(result))
        } catch let error as TaskError {
            return text(TasksJSON.string(TasksJSON.error(error)), error: true)
        } catch {
            return text("\(error)", error: true)
        }
    }

    static var tools: [[String: Any]] {
        func property(_ type: String, _ description: String) -> [String: Any] { ["type": type, "description": description] }
        func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
            ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required]]
        }
        let task = property("string", "A task key like NEMS-19 (or its id).")
        let project = property("string", "A project key like NEMS (or its name or id).")
        let status = property("string", "todo, in_progress, in_review, done or canceled.")
        let keys = ["type": "array", "items": ["type": "string"], "description": "Task keys."] as [String: Any]
        let epic = property("string", "An epic's name (in the task's project) or id.")
        return [
            tool("tasks_list_projects", "Projects in Nems with their open, ready, blocked and done counts."),
            tool("tasks_create_project", "Create a project, empty or from a template (tasks_list_templates). Its key prefixes task keys.",
                 ["name": property("string", "The project's name; also fills {{name}}."), "key": property("string", "2–6 letters/digits, like MINI; suggested from the name if left out."),
                  "template": property("string", "A template's name or id."), "variables": ["type": "object", "description": "Values for the template's {{variables}}.", "additionalProperties": ["type": "string"]],
                  "workspace": property("string", "A Nems workspace id to link the project to.")], required: ["name"]),
            tool("tasks_list", "Tasks, filtered. Ready means To do with nothing blocking it.",
                 ["project": project, "status": ["type": "array", "items": status, "description": "Statuses to include."], "ready": property("boolean", "Only ready tasks."),
                  "blocked": property("boolean", "Only blocked tasks."), "query": property("string", "Words in the title or description, or a key."),
                  "limit": property("integer", "Default 50, at most 200."), "cursor": property("string", "next_cursor from the last page."),
                  "epic": property("string", "Only tasks in this epic (name or id), or \"none\" for tasks in no epic.")]),
            tool("tasks_get", "A task in full: description (Markdown), blocked_by, blocks, attachments and recent activity.", ["task": task], required: ["task"]),
            tool("tasks_next", "The next ready task of a project, in full, or why there is none.", ["project": project], required: ["project"]),
            tool("tasks_create", "Create a task (at the end of To do). Use this for follow-ups instead of TODOs in code.",
                 ["project": project, "title": property("string", "One line, up to 200 characters."), "description": property("string", "Markdown."),
                  "status": status, "blocks": keys, "blocked_by": keys,
                  "epic": property("string", "Put it in this epic (name or id). File follow-ups into the epic of the task you're working on.")], required: ["project", "title"]),
            tool("tasks_update", "Change a task's title, description or status. Set in_progress when you start and in_review or done when you finish. Answers the tasks that became ready.",
                 ["task": task, "title": property("string", "New title."), "description": property("string", "New description (Markdown), replacing the old one."), "status": status,
                  "epic": property("string", "Move it to this epic (name or id), or \"none\" to take it out.")], required: ["task"]),
            tool("tasks_link", "Say that one task blocks another (the blocked one waits for it).", ["blocker": task, "blocked": task], required: ["blocker", "blocked"]),
            tool("tasks_unlink", "Remove a blocks link.", ["blocker": task, "blocked": task], required: ["blocker", "blocked"]),
            tool("tasks_comment", "Add a comment (Markdown) to a task's activity, like a one-line summary of what you did.", ["task": task, "text": property("string", "The comment.")], required: ["task", "text"]),
            tool("tasks_attach", "Attach a file on this Mac to a task.", ["task": task, "path": property("string", "The file's path.")], required: ["task", "path"]),
            tool("tasks_read_attachment", "An attachment's file path, type and size; small text files also come with their text.", ["attachment": property("string", "The attachment id from tasks_get.")], required: ["attachment"]),
            tool("tasks_list_templates", "Project templates, with the variables each needs."),
            tool("tasks_epics", "A project's epics (named groups of tasks) with their progress.",
                 ["project": project, "include_closed": property("boolean", "Also done and canceled epics.")]),
            tool("tasks_get_epic", "An epic with its description and tasks.", ["epic": epic, "project": project], required: ["epic"]),
            tool("tasks_create_epic", "Create an epic: a named group of a project's tasks, like a feature or a release.",
                 ["project": project, "name": property("string", "Unique in the project."), "description": property("string", "Markdown.")], required: ["project", "name"]),
            tool("tasks_update_epic", "Rename an epic, change its description, or set its status (open, done, canceled).",
                 ["epic": epic, "project": project, "name": property("string", "New name."), "description": property("string", "New description (Markdown)."),
                  "status": property("string", "open, done or canceled.")], required: ["epic"]),
            tool("tasks_delete", "Delete a task, an epic (its tasks stay) or a project. The user may have to approve it first (error needs_approval).", ["task": task, "epic": epic, "project": project]),
        ]
    }

    // MARK: - Resources

    static func listResources() -> [[String: Any]] {
        guard case .projects(let projects)? = try? TasksClient.call(.listProjects(includeDeleted: false), actor: actor(), waitingUpTo: 10) else { return [] }
        var resources: [[String: Any]] = projects.map { ["uri": "nems://project/\($0.key)", "name": "\($0.key) · \($0.name)", "mimeType": "text/markdown"] }
        for project in projects {
            guard case .tasks(let tasks, _)? = try? TasksClient.call(.listTasks(TaskQuery(projectID: project.id, statuses: [.todo, .inProgress, .inReview], limit: 200)), actor: actor(), waitingUpTo: 10) else { continue }
            resources += tasks.map { ["uri": "nems://task/\($0.key)", "name": "\($0.key) \($0.title)", "mimeType": "text/markdown"] }
        }
        return resources
    }

    static func readResource(_ uri: String) throws -> String {
        if uri.hasPrefix("nems://task/") {
            guard case .task(let task?) = try TasksClient.call(.getTask(String(uri.dropFirst("nems://task/".count))), actor: actor()) else { throw TaskError.notFound(uri) }
            return TasksJSON.markdown(task)
        }
        if uri.hasPrefix("nems://project/") {
            let key = String(uri.dropFirst("nems://project/".count))
            guard case .project(let project, let tasks) = try TasksClient.call(.getProject(key), actor: actor()) else { throw TaskError.notFound(uri) }
            var lines = ["---", "key: \(project.key)", "name: \(TaskStore.yamlString(project.name))", "open: \(project.counts.open)", "ready: \(project.counts.ready)", "blocked: \(project.counts.blocked)", "done: \(project.counts.done)", "---", ""]
            for status in TaskStatus.allCases where status != .canceled {
                let group = tasks.filter { $0.status == status }
                guard !group.isEmpty else { continue }
                lines.append("## \(status.label)")
                lines += group.map { "- \($0.key) \($0.title)\($0.isBlocked ? " (blocked by \($0.blockedBy.map(\.key).joined(separator: ", ")))" : "")" }
                lines.append("")
            }
            return lines.joined(separator: "\n")
        }
        throw TaskError.notFound(uri)
    }
}
