import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

final class TasksInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [ServerMessage] = []
    func receive(_ frame: Frame) {
        guard let message = try? frame.decodeMessage(ServerMessage.self) else { return }
        lock.withLock { messages.append(message) }
    }
    var all: [ServerMessage] { lock.withLock { messages } }
}

private func eventually(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(20_000)
    }
    return condition()
}

/// Tasks through a real server: the CLI's and MCP's calls, events, actors.
@Suite(.serialized) struct TasksProtocolTests {
    final class Running {
        let base: URL
        let socket: String
        let server: NemsServer
        init() throws {
            base = FileManager.default.temporaryDirectory.appending(path: "nems-tasks-proto-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            socket = NSTemporaryDirectory() + "nems-tasks-\(getpid())-\(UUID().uuidString.prefix(6)).sock"
            server = NemsServer(socketPath: socket, tasksDirectory: base)
            try server.start()
            TasksClient.socketOverride = socket
            TasksClient.paneOverride = nil
        }
        deinit {
            server.stop()
            TasksClient.socketOverride = nil
            try? FileManager.default.removeItem(at: base)
        }
        func connect(as name: String) throws -> (FrameConnection, TasksInbox) {
            let connection = FrameConnection(fd: try UnixSocket.connect(path: socket), queue: DispatchQueue(label: "test.\(name)"))
            let inbox = TasksInbox()
            connection.onFrame = { inbox.receive($0) }
            connection.start()
            connection.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: name))
            return (connection, inbox)
        }
    }

    @Test func cliRoundTripRecordsTheCLIAndNotifiesOtherClients() throws {
        let running = try Running()
        let (app, inbox) = try running.connect(as: "Nems.app")
        app.send(ClientMessage.tasks(TasksRequest(operation: .subscribe)))
        #expect(eventually { inbox.all.contains { if case .tasks = $0 { true } else { false } } })

        let cli = TasksClient.actor(kind: .cli, client: nil)
        guard case .project(let project, _) = try TasksClient.call(.createProject(name: "Nems", key: nil, workspaceID: nil, templateID: nil, variables: nil), actor: cli) else {
            Issue.record("no project"); return
        }
        #expect(project.key == "NEMS")
        guard case .task(let task?) = try TasksClient.call(.createTask(projectID: "NEMS", title: "One", description: "Body", status: nil, blocks: nil, blockedBy: nil, after: nil), actor: cli) else {
            Issue.record("no task"); return
        }
        #expect(task.createdBy.kind == .cli)
        _ = try TasksClient.call(.createTask(projectID: "NEMS", title: "Two", description: nil, status: nil, blocks: nil, blockedBy: ["NEMS-1"], after: nil), actor: cli)
        guard case .updated(_, let unblocked) = try TasksClient.call(.updateTask(id: "NEMS-1", title: nil, description: nil, status: .done, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil), actor: cli) else {
            Issue.record("no update"); return
        }
        #expect(unblocked.map(\.key) == ["NEMS-2"])
        _ = try TasksClient.call(.addComment(task: "NEMS-2", text: "Hi"), actor: cli)
        guard case .tasks(let tasks, _) = try TasksClient.call(.listTasks(TaskQuery(projectID: "NEMS", ready: true)), actor: cli) else { Issue.record("no list"); return }
        #expect(tasks.map(\.key) == ["NEMS-2"])
        // The second client heard about the changes.
        #expect(eventually { inbox.all.contains { if case .tasksEvent(.changed(_, let ids, _)) = $0 { ids.contains(task.id) } else { false } } })

        // A tool can't claim to be the user.
        guard case .task(let claimed?) = try TasksClient.call(.createTask(projectID: "NEMS", title: "Sneaky", description: nil, status: nil, blocks: nil, blockedBy: nil, after: nil), actor: TaskActor(kind: .user)) else { return }
        #expect(claimed.createdBy.kind == .cli)
        // Errors come back typed.
        #expect(throws: TaskError.self) { try TasksClient.call(.getTask("NEMS-99"), actor: cli) }
        app.close()
    }

    @Test func mcpToolsWorkAndRespectSettings() throws {
        let running = try Running()
        let (app, inbox) = try running.connect(as: "Nems.app")
        TasksMCP.clientName = "Test client"
        func call(_ name: String, _ arguments: [String: Any]) -> (text: String, error: Bool) {
            let result = TasksMCP.call(name, arguments)
            let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            return (text, result["isError"] as? Bool ?? false)
        }
        #expect(!call("tasks_create_project", ["name": "Minilytics"]).error)
        #expect(call("tasks_create", ["project": "MINI", "title": "Repo"]).text.contains("MINI-1"))
        #expect(call("tasks_create", ["project": "MINI", "title": "Landing", "blocked_by": ["MINI-1"]]).text.contains("MINI-2"))
        #expect(call("tasks_next", ["project": "MINI"]).text.contains("\"key\" : \"MINI-1\""))
        let update = call("tasks_update", ["task": "MINI-1", "status": "done"])
        #expect(update.text.contains("\"unblocked\" : [\n    \"MINI-2\"\n  ]"))
        let cycle = call("tasks_link", ["blocker": "MINI-2", "blocked": "MINI-1"])
        #expect(cycle.error)
        #expect(cycle.text.contains("\"code\" : \"cycle\""))
        let dup = call("tasks_link", ["blocker": "MINI-1", "blocked": "MINI-2"])
        #expect(dup.text.contains("MINI-1 already blocks MINI-2"))
        #expect(call("tasks_comment", ["task": "MINI-2", "text": "Started"]).text.contains("true"))
        let file = running.base.appending(path: "notes.txt")
        try Data("hello".utf8).write(to: file)
        let attached = call("tasks_attach", ["task": "MINI-2", "path": file.path])
        #expect(attached.text.contains("notes.txt"))
        let detail = call("tasks_get", ["task": "MINI-2"]).text
        #expect(detail.contains("Test client"))
        #expect(try TasksMCP.readResource("nems://task/MINI-2").hasPrefix("---\nkey: MINI-2"))
        #expect(try TasksMCP.readResource("nems://project/MINI").contains("## To do"))

        // Epics: create one, file a task into it, filter by it.
        #expect(call("tasks_create_epic", ["project": "MINI", "name": "Launch"]).text.contains("\"name\" : \"Launch\""))
        #expect(call("tasks_create", ["project": "MINI", "title": "Pricing page", "epic": "launch"]).text.contains("\"epic\" : \"Launch\""))
        #expect(call("tasks_update", ["task": "MINI-2", "epic": "Launch"]).text.contains("\"epic\" : \"Launch\""))
        let inEpic = call("tasks_list", ["project": "MINI", "epic": "Launch"]).text
        #expect(inEpic.contains("MINI-2") && inEpic.contains("MINI-3") && !inEpic.contains("MINI-1"))
        #expect(call("tasks_get_epic", ["epic": "Launch", "project": "MINI"]).text.contains("\"tasks\" : 2"))
        #expect(call("tasks_update_epic", ["epic": "Launch", "project": "MINI", "status": "done"]).text.contains("\"status\" : \"done\""))
        #expect(call("tasks_create", ["project": "MINI", "title": "x", "epic": "Nope"]).error)
        #expect(!call("tasks_list", ["project": "MINI"]).text.contains("MINI-4"))

        // Delete asks first.
        let delete = call("tasks_delete", ["task": "MINI-2"])
        #expect(delete.error)
        #expect(delete.text.contains("needs_approval"))
        #expect(!call("tasks_get", ["task": "MINI-2"]).error)

        // Only read: writes are refused. Not see: no tools.
        app.send(ClientMessage.tasks(TasksRequest(operation: .setSettings(TasksSettings(agentAccess: .readOnly)))))
        #expect(eventually { inbox.all.contains { if case .tasks(let r) = $0, case .settings? = r.reply { true } else { false } } })
        #expect(call("tasks_create", ["project": "MINI", "title": "x"]).text.contains("permission_denied"))
        #expect(!call("tasks_list", ["project": "MINI"]).error)
        #expect(!TasksMCP.isHidden())
        app.send(ClientMessage.tasks(TasksRequest(operation: .setSettings(TasksSettings(agentAccess: .hidden)))))
        #expect(eventually { TasksMCP.isHidden() })
        #expect(call("tasks_list", ["project": "MINI"]).text.contains("permission_denied"))
        app.close()
    }

    @Test func aPanesAgentIsTheActor() throws {
        let running = try Running()
        let (app, inbox) = try running.connect(as: "Nems.app")
        let pane = UUID()
        app.send(ClientMessage.create(SessionSpec(id: pane, workingDirectory: NSTemporaryDirectory(), command: "sleep 30")))
        #expect(eventually { inbox.all.contains { if case .attached = $0 { true } else { false } } })
        TasksClient.paneOverride = pane.uuidString
        defer { TasksClient.paneOverride = nil }
        _ = try TasksClient.call(.createProject(name: "Nems", key: nil, workspaceID: nil, templateID: nil, variables: nil), actor: TasksClient.actor(kind: .mcp, client: "x"))
        guard case .task(let task?) = try TasksClient.call(.createTask(projectID: "NEMS", title: "One", description: nil, status: nil, blocks: nil, blockedBy: nil, after: nil), actor: TasksClient.actor(kind: .mcp, client: "x")) else {
            Issue.record("no task"); return
        }
        #expect(task.createdBy.paneID == pane.uuidString)
        app.send(ClientMessage.kill(id: pane))
        app.close()
    }
}
