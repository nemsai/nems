import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

/// A task store in a temporary folder.
final class TempTasks {
    let folder: URL
    let store: TaskStore

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "nems-tasks-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        store = try TaskStore(dataDirectory: folder)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func count(_ sql: String) throws -> Int { try store.db.scalar(sql) }
}

let me = TaskActor.user
let claude = TaskActor(kind: .agent, name: "Claude Code", paneID: "PANE")

@Suite struct TaskStoreTests {
    @Test func createUpdateDeleteRestore() throws {
        let t = try TempTasks()
        let (project, _) = try t.store.createProject(name: "Nems", actor: me)
        #expect(project.key == "NEMS")
        let task = try t.store.createTask(project: "NEMS", title: "Scheduled tasks window", description: "A separate window.", actor: me)
        #expect(task.summary.key == "NEMS-1")
        #expect(task.summary.status == .todo)
        #expect(task.summary.isReady)

        let (updated, _) = try t.store.updateTask("nems-1", title: "Scheduled tasks", status: .inProgress, actor: claude)
        #expect(updated.summary.title == "Scheduled tasks")
        #expect(updated.summary.status == .inProgress)
        #expect(updated.activity.first?.actor == claude)

        try t.store.deleteTask("NEMS-1", actor: me)
        #expect(try t.store.listTasks(TaskQuery(projectID: project.id)).tasks.isEmpty)
        let restored = try t.store.restoreTask(task.id, actor: me)
        #expect(restored.summary.deletedAt == nil)
        #expect(try t.store.listTasks(TaskQuery(projectID: project.id)).tasks.count == 1)
    }

    @Test func numbersAreNeverReused() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        let first = try t.store.createTask(project: "NEMS", title: "One", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "Two", actor: me)
        try t.store.deleteTask(first.id, actor: me)
        try t.store.deleteTask("NEMS-2", actor: me)
        let third = try t.store.createTask(project: "NEMS", title: "Three", actor: me)
        #expect(third.summary.key == "NEMS-3")
    }

    @Test func keysAreUniqueAndOldKeysKeepResolving() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", key: "NEMS", actor: me)
        #expect(throws: TaskError.self) { try t.store.createProject(name: "Other", key: "NEMS", actor: me) }
        do {
            _ = try t.store.createProject(name: "Other", key: "nems", actor: me)
            Issue.record("a taken key was accepted")
        } catch let error as TaskError {
            #expect(error.code == .keyTaken)
        }
        #expect((try? t.store.createProject(name: "Bad", key: "1AB", actor: me)) == nil)
        // A second project from the same name gets the next free key.
        #expect(try t.store.suggestKey(for: "Nems") == "NEMS2")
        #expect(TaskKey.suggest(from: "Minilytics") == "MINI")

        _ = try t.store.createTask(project: "NEMS", title: "One", actor: me)
        _ = try t.store.updateProject(id: "NEMS", key: "NM", actor: me)
        #expect(try t.store.getTask("NEMS-1").summary.key == "NM-1")
        #expect(try t.store.getTask("NM-1").summary.title == "One")
    }

    @Test func cyclesAreRefusedWithThePath() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        for title in ["A", "B", "C"] { _ = try t.store.createTask(project: "NEMS", title: title, actor: me) }
        try t.store.link(blocker: "NEMS-1", blocked: "NEMS-2", actor: me)
        try t.store.link(blocker: "NEMS-2", blocked: "NEMS-3", actor: me)
        do {
            try t.store.link(blocker: "NEMS-3", blocked: "NEMS-1", actor: me)
            Issue.record("a cycle was accepted")
        } catch let error as TaskError {
            #expect(error.code == .cycle)
            #expect(error.details == ["NEMS-1", "NEMS-2", "NEMS-3", "NEMS-1"])
            #expect(error.message.contains("NEMS-1 → NEMS-2 → NEMS-3 → NEMS-1"))
        }
        do {
            try t.store.link(blocker: "NEMS-1", blocked: "NEMS-2", actor: me)
            Issue.record("a duplicate link was accepted")
        } catch let error as TaskError {
            #expect(error.code == .duplicateLink)
            #expect(error.message == "NEMS-1 already blocks NEMS-2.")
        }
        #expect(throws: TaskError.self) { try t.store.link(blocker: "NEMS-1", blocked: "NEMS-1", actor: me) }
    }

    @Test func blockedReadyAndNextAreComputed() throws {
        let t = try TempTasks()
        let (project, _) = try t.store.createProject(name: "Nems", actor: me)
        for title in ["Core", "Window", "Docs", "Polish"] { _ = try t.store.createTask(project: "NEMS", title: title, actor: me) }
        try t.store.link(blocker: "NEMS-1", blocked: "NEMS-2", actor: me)
        try t.store.link(blocker: "NEMS-3", blocked: "NEMS-4", actor: me)

        func state(_ key: String) throws -> (blocked: Bool, ready: Bool) {
            let summary = try t.store.getTask(key).summary
            return (summary.isBlocked, summary.isReady)
        }
        #expect(try state("NEMS-2") == (true, false))
        #expect(try t.store.getTask("NEMS-2").summary.blockedBy.map(\.key) == ["NEMS-1"])
        #expect(try t.store.listTasks(TaskQuery(projectID: project.id, blocked: true)).tasks.map(\.key) == ["NEMS-2", "NEMS-4"])
        #expect(try t.store.listTasks(TaskQuery(projectID: project.id, blocked: true)).tasks.first?.blockedBy.map(\.key) == ["NEMS-1"])
        #expect(try t.store.listTasks(TaskQuery(projectID: project.id, ready: true)).tasks.map(\.key) == ["NEMS-1", "NEMS-3"])
        #expect(try t.store.nextTask(project: "NEMS")?.summary.key == "NEMS-1")

        // A done blocker frees it; a canceled one too; a deleted one too.
        _ = try t.store.updateTask("NEMS-1", status: .done, actor: me)
        #expect(try state("NEMS-2") == (false, true))
        _ = try t.store.updateTask("NEMS-3", status: .canceled, actor: me)
        #expect(try state("NEMS-4") == (false, true))
        _ = try t.store.updateTask("NEMS-3", status: .inReview, actor: me)
        #expect(try state("NEMS-4") == (true, false))
        try t.store.deleteTask("NEMS-3", actor: me)
        #expect(try state("NEMS-4") == (false, true))
        // In progress is open but never Ready.
        _ = try t.store.updateTask("NEMS-2", status: .inProgress, actor: me)
        #expect(try state("NEMS-2") == (false, false))
        #expect(try t.store.nextTask(project: "NEMS")?.summary.key == "NEMS-4")

        let counts = try t.store.getProject("NEMS").counts
        #expect(counts.open == 2)
        #expect(counts.ready == 1)
        #expect(counts.done == 1)
    }

    @Test func unblockedIsReturnedWhenTheLastBlockerIsDone() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        for title in ["A", "B", "C"] { _ = try t.store.createTask(project: "NEMS", title: title, actor: me) }
        try t.store.link(blocker: "NEMS-1", blocked: "NEMS-3", actor: me)
        try t.store.link(blocker: "NEMS-2", blocked: "NEMS-3", actor: me)
        let (_, first) = try t.store.updateTask("NEMS-1", status: .done, actor: claude)
        #expect(first.isEmpty)
        let (_, second) = try t.store.updateTask("NEMS-2", status: .done, actor: claude)
        #expect(second.map(\.key) == ["NEMS-3"])
        let activity = try t.store.getTask("NEMS-3").activity
        #expect(activity.first?.action == "unblocked")
        #expect(activity.first?.details["by_key"] == "NEMS-2")
    }

    @Test func everyWriteAddsActivityAndChanges() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        let changesBefore = try t.count("SELECT COUNT(*) FROM changes")
        _ = try t.store.createTask(project: "NEMS", title: "One", actor: me)
        let afterCreate = try t.count("SELECT COUNT(*) FROM changes")
        #expect(afterCreate > changesBefore)
        #expect(try t.count("SELECT COUNT(*) FROM activity WHERE action = 'created'") == 1)
        _ = try t.store.updateTask("NEMS-1", title: "Uno", status: .inProgress, actor: me)
        #expect(try t.count("SELECT COUNT(*) FROM changes WHERE entity = 'task' AND field = 'title'") == 1)
        #expect(try t.count("SELECT COUNT(*) FROM changes WHERE entity = 'task' AND field = 'status'") == 1)
        #expect(try t.count("SELECT COUNT(*) FROM activity WHERE action IN ('title_changed', 'status_changed')") == 2)
        _ = try t.store.addComment(task: "NEMS-1", text: "Repo created", actor: claude)
        #expect(try t.count("SELECT COUNT(*) FROM activity WHERE action = 'commented'") == 1)
        // HLCs grow.
        let hlcs = try t.store.db.query("SELECT hlc FROM changes ORDER BY seq").map { $0.text("hlc") }
        #expect(hlcs == hlcs.sorted())
        #expect(Set(hlcs).count == hlcs.count)
    }

    @Test func failedValidationWritesNothing() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "One", actor: me)
        let changes = try t.count("SELECT COUNT(*) FROM changes")
        let activity = try t.count("SELECT COUNT(*) FROM activity")
        // The link to a missing task fails after the task would have been inserted.
        #expect(throws: TaskError.self) { try t.store.createTask(project: "NEMS", title: "Two", blockedBy: ["NEMS-99"], actor: me) }
        #expect(throws: TaskError.self) { try t.store.createTask(project: "NEMS", title: "  ", actor: me) }
        #expect(throws: TaskError.self) { try t.store.updateTask("NEMS-1", title: String(repeating: "x", count: 201), actor: me) }
        #expect(try t.count("SELECT COUNT(*) FROM tasks") == 1)
        #expect(try t.count("SELECT COUNT(*) FROM changes") == changes)
        #expect(try t.count("SELECT COUNT(*) FROM activity") == activity)
        // The number wasn't used up either.
        #expect(try t.store.createTask(project: "NEMS", title: "Two", actor: me).summary.key == "NEMS-2")
    }

    @Test func sortKeysMoveBetweenNeighbours() throws {
        let t = try TempTasks()
        let (project, _) = try t.store.createProject(name: "Nems", actor: me)
        for title in ["A", "B", "C"] { _ = try t.store.createTask(project: "NEMS", title: title, actor: me) }
        // C between A and B.
        let a = try t.store.getTask("NEMS-1").id, b = try t.store.getTask("NEMS-2").id
        _ = try t.store.updateTask("NEMS-3", moveBetween: (a, b), actor: me)
        #expect(try t.store.listTasks(TaskQuery(projectID: project.id)).tasks.map(\.title) == ["A", "C", "B"])
        // To the top.
        _ = try t.store.updateTask("NEMS-2", moveBetween: (nil, a), actor: me)
        #expect(try t.store.listTasks(TaskQuery(projectID: project.id)).tasks.map(\.title) == ["B", "A", "C"])

        var keys = [SortKey.between(nil, nil)]
        for _ in 0..<200 { keys.append(SortKey.between(keys.last, nil)) }
        #expect(keys == keys.sorted())
        var low = "a0", high = "a1"
        for _ in 0..<50 {
            let middle = SortKey.between(low, high)
            #expect(low < middle && middle < high)
            high = middle
        }
        #expect(SortKey.between("a0", "a0V") > "a0")
    }

    @Test func searchFindsTitlesDescriptionsAndKeys() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "Scheduled tasks window", description: "Runs list with saved output", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "Export tasks", actor: me)
        #expect(try t.store.listTasks(TaskQuery(text: "sched")).tasks.map(\.key) == ["NEMS-1"])
        #expect(try t.store.listTasks(TaskQuery(text: "saved output")).tasks.map(\.key) == ["NEMS-1"])
        #expect(try t.store.listTasks(TaskQuery(text: "nems-2")).tasks.map(\.key) == ["NEMS-2"])
        #expect(try t.store.listTasks(TaskQuery(text: "\"weird")).tasks.isEmpty)
    }

    @Test func pagesWithACursor() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        for n in 1...5 { _ = try t.store.createTask(project: "NEMS", title: "Task \(n)", actor: me) }
        let first = try t.store.listTasks(TaskQuery(limit: 2))
        #expect(first.tasks.map(\.key) == ["NEMS-1", "NEMS-2"])
        let second = try t.store.listTasks(TaskQuery(limit: 2, cursor: first.nextCursor))
        #expect(second.tasks.map(\.key) == ["NEMS-3", "NEMS-4"])
        let third = try t.store.listTasks(TaskQuery(limit: 2, cursor: second.nextCursor))
        #expect(third.tasks.map(\.key) == ["NEMS-5"])
        #expect(third.nextCursor == nil)
    }

    @Test func eventsAreSentAfterEachWrite() throws {
        let t = try TempTasks()
        final class Box: @unchecked Sendable { var events: [TasksEvent] = [] }
        let box = Box()
        t.store.onEvent = { box.events.append($0) }
        _ = try t.store.createProject(name: "Nems", actor: me)
        let task = try t.store.createTask(project: "NEMS", title: "One", actor: me)
        #expect(box.events.count == 2)
        guard case .changed(_, let ids, let kinds) = box.events.last else { Issue.record("no change event"); return }
        #expect(ids == [task.id])
        #expect(kinds == ["task"])
        _ = try? t.store.createTask(project: "NEMS", title: "", actor: me)
        #expect(box.events.count == 2)
    }

    @Test func workspaceHasOneProject() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", workspaceID: "W1", actor: me)
        #expect(throws: TaskError.self) { try t.store.createProject(name: "Other", workspaceID: "W1", actor: me) }
        #expect(try t.store.project(forWorkspace: "W1")?.key == "NEMS")
    }
}

@Suite struct TaskAttachmentTests {
    @Test func sameFileTwiceIsOneBlobAndPurgeRemovesIt() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "One", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "Two", actor: me)
        let data = Data("hello".utf8)
        let first = try t.store.addAttachment(task: "NEMS-1", fileName: "a.txt", data: data, limit: 1000, actor: me)
        let second = try t.store.addAttachment(task: "NEMS-2", fileName: "b.txt", data: data, limit: 1000, actor: me)
        #expect(first.sha256 == second.sha256)
        #expect(try t.count("SELECT COUNT(*) FROM blobs") == 1)
        #expect(try t.store.getAttachment(first.id).text == "hello")
        #expect(try t.store.getTask("NEMS-1").summary.attachmentCount == 1)

        // Removing one reference keeps the blob.
        try t.store.removeAttachment(first.id, actor: me)
        try t.store.purge()
        let file = t.store.blobURL(first.sha256)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // Once the last one is removed and 30 days pass, it goes.
        try t.store.removeAttachment(second.id, actor: me)
        let real = Date()
        t.store.now = { real.addingTimeInterval(31 * 24 * 3600) }
        try t.store.purge()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try t.count("SELECT COUNT(*) FROM blobs") == 0)
    }

    @Test func sizeLimitRefusesLargeFiles() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "One", actor: me)
        do {
            _ = try t.store.addAttachment(task: "NEMS-1", fileName: "big.bin", data: Data(count: 2000), limit: 1000, actor: me)
            Issue.record("a large file was accepted")
        } catch let error as TaskError {
            #expect(error.code == .tooLarge)
        }
        #expect(try t.count("SELECT COUNT(*) FROM blobs") == 0)
    }
}

@Suite struct TaskTemplateTests {
    func saas(_ t: TempTasks) throws -> TaskTemplate {
        let repo = TemplateTask(id: "", title: "Create the {{name}} repo and CI", sortKey: "")
        var tasks = [repo]
        tasks.append(TemplateTask(id: "", title: "Set up SaaSykit for {{domain}}", sortKey: ""))
        tasks.append(TemplateTask(id: "", title: "Launch checklist", description: "Point {{domain}} at Coolify", sortKey: ""))
        var template = TaskTemplate(id: "", name: "SaaS product", tasks: tasks)
        // Ids are given on save; save once to get them, then link.
        template = try t.store.saveTemplate(template, actor: me)
        template.links = [TemplateLink(blocker: template.tasks[0].id, blocked: template.tasks[1].id),
                          TemplateLink(blocker: template.tasks[1].id, blocked: template.tasks[2].id)]
        _ = try t.store.addAttachment(templateTask: template.tasks[2].id, fileName: "checklist.md", data: Data("- [ ] DNS".utf8), limit: 1000, actor: me)
        template.tasks[2].attachments = try t.store.getTemplate(template.id).tasks[2].attachments
        return try t.store.saveTemplate(template, actor: me)
    }

    @Test func variablesAreDetectedAndFilledIn() throws {
        let t = try TempTasks()
        let template = try saas(t)
        #expect(template.variables.map(\.name) == ["domain"])
        #expect(template.tasks.map(\.title).first == "Create the {{name}} repo and CI")
        #expect(template.links.count == 2)

        let (project, tasks) = try t.store.createProject(name: "Minilytics", templateID: template.id, variables: ["domain": "minilytics.app"], actor: claude)
        #expect(project.key == "MINI")
        #expect(tasks.map(\.title) == ["Create the Minilytics repo and CI", "Set up SaaSykit for minilytics.app", "Launch checklist"])
        #expect(try t.store.getTask("MINI-3").description == "Point minilytics.app at Coolify")
        #expect(tasks.filter(\.isReady).map(\.key) == ["MINI-1"])
        #expect(try t.store.getTask("MINI-2").blockers.map(\.key) == ["MINI-1"])
        #expect(try t.store.getTask("MINI-3").attachments.map(\.fileName) == ["checklist.md"])
        #expect(try t.store.getTask("MINI-1").activity.first?.action == "created_from_template")
        // Finishing MINI-1 makes MINI-2 ready.
        let (_, unblocked) = try t.store.updateTask("MINI-1", status: .done, actor: claude)
        #expect(unblocked.map(\.key) == ["MINI-2"])
    }

    @Test func missingVariableIsRefused() throws {
        let t = try TempTasks()
        let template = try saas(t)
        do {
            _ = try t.store.createProject(name: "Minilytics", templateID: template.id, actor: me)
            Issue.record("a missing variable was accepted")
        } catch let error as TaskError {
            #expect(error.code == .invalid)
            #expect(error.message.contains("{{domain}}"))
        }
        #expect(try t.store.listProjects().isEmpty)
    }

    @Test func templateLoopsAreRefused() throws {
        let t = try TempTasks()
        var template = try t.store.saveTemplate(TaskTemplate(id: "", name: "Loop", tasks: [TemplateTask(id: "", title: "A", sortKey: ""), TemplateTask(id: "", title: "B", sortKey: "")]), actor: me)
        template.links = [TemplateLink(blocker: template.tasks[0].id, blocked: template.tasks[1].id), TemplateLink(blocker: template.tasks[1].id, blocked: template.tasks[0].id)]
        #expect(throws: TaskError.self) { try t.store.saveTemplate(template, actor: me) }
    }

    @Test func fillLeavesUnknownNames() {
        #expect(TaskTemplate.fill("{{name}} at {{ domain }} by {{who}}", with: ["name": "Mini", "domain": "mini.app"]) == "Mini at mini.app by {{who}}")
    }
}

@Suite struct TasksServiceTests {
    @Test func readOnlyRefusesWritesAndHiddenRefusesAll() throws {
        let t = try TempTasks()
        let service = TasksService(store: t.store)
        _ = service.perform(.createProject(name: "Nems", key: nil, workspaceID: nil, templateID: nil, variables: nil), actor: me)
        _ = service.perform(.setSettings(TasksSettings(agentAccess: .readOnly)), actor: me)
        #expect(throws: Never.self) { try service.perform(.listProjects(includeDeleted: false), actor: claude).get() }
        let write = service.perform(.createTask(projectID: "NEMS", title: "x", description: nil, status: nil, blocks: nil, blockedBy: nil, after: nil), actor: claude)
        #expect(write.errorCode == .permissionDenied)
        // The user still can.
        #expect(service.perform(.createTask(projectID: "NEMS", title: "x", description: nil, status: nil, blocks: nil, blockedBy: nil, after: nil), actor: me).errorCode == nil)

        _ = service.perform(.setSettings(TasksSettings(agentAccess: .hidden)), actor: me)
        #expect(service.perform(.listProjects(includeDeleted: false), actor: claude).errorCode == .permissionDenied)
        // Agents can't change the settings themselves.
        #expect(service.perform(.setSettings(TasksSettings()), actor: claude).errorCode == .permissionDenied)
    }

    @Test func deleteWaitsForApproval() throws {
        let t = try TempTasks()
        let service = TasksService(store: t.store)
        _ = service.perform(.createProject(name: "Nems", key: nil, workspaceID: nil, templateID: nil, variables: nil), actor: me)
        _ = service.perform(.createTask(projectID: "NEMS", title: "One", description: nil, status: nil, blocks: nil, blockedBy: nil, after: nil), actor: me)
        let result = service.perform(.deleteTask(id: "NEMS-1"), actor: claude)
        guard case .failure(let error) = result else { Issue.record("deleted without asking"); return }
        #expect(error.code == .needsApproval)
        #expect(try t.store.getTask("NEMS-1").summary.deletedAt == nil)
        let request = try #require(error.details?.first)
        #expect(service.pendingApprovals.map(\.id) == [request])
        _ = service.perform(.answerApproval(id: request, approve: true), actor: me)
        #expect(try t.store.getTask("NEMS-1").summary.deletedAt != nil)
        #expect(service.pendingApprovals.isEmpty)
        // The delete is the agent's, in the activity.
        #expect(try t.store.getTask("NEMS-1").activity.first?.actor == claude)
    }

    @Test func agentsCreatingProjectsCanBeTurnedOff() throws {
        let t = try TempTasks()
        let service = TasksService(store: t.store)
        _ = service.perform(.setSettings(TasksSettings(agentsCanCreateProjects: false)), actor: me)
        #expect(service.perform(.createProject(name: "Nems", key: nil, workspaceID: nil, templateID: nil, variables: nil), actor: claude).errorCode == .permissionDenied)
    }
}

@Suite struct TaskTransferTests {
    func filled() throws -> TempTasks {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "Core scheduler", description: "The **core**.", actor: me)
        let window = try t.store.createTask(project: "NEMS", title: "Scheduled tasks window, \"quoted\"", description: "See ![shot](nems-attachment://PLACEHOLDER)", blockedBy: ["NEMS-1"], actor: me)
        let attachment = try t.store.addAttachment(task: "NEMS-2", fileName: "shot.png", data: Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]), limit: 10_000, actor: me)
        _ = try t.store.updateTask(window.id, description: "See ![shot](nems-attachment://\(attachment.id))", actor: me)
        _ = try t.store.updateTask("NEMS-1", status: .inReview, actor: claude)
        _ = try t.store.addComment(task: "NEMS-1", text: "Ready for review", actor: claude)
        _ = try t.store.createTask(project: "NEMS", title: "Done one", status: .done, actor: me)
        return t
    }

    func rows(_ t: TempTasks, _ sql: String) throws -> [[String: String]] {
        try t.store.db.query(sql).map { row in
            var values: [String: String] = [:]
            for column in ["id", "project_id", "number", "title", "description_md", "status", "sort_key", "created_at", "updated_at", "key", "name", "blocker_id", "blocked_id", "sha256", "file_name", "task_id", "action", "actor", "details"] {
                if let value = row.string(column) { values[column] = value }
            }
            return values
        }
    }

    @Test func archiveRoundTripIsLossless() throws {
        let source = try filled()
        let out = source.folder.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let path = try source.store.export(TaskExportOptions(format: .archive, scope: .allProjects, destination: out.path), appVersion: "test")
        #expect(path.hasSuffix(".zip"))

        let target = try TempTasks()
        let preview = try target.store.previewImport(path: path)
        #expect(preview.projects.map(\.key) == ["NEMS"])
        #expect(preview.projects.first?.taskCount == 3)
        _ = try target.store.importFile(path: path, choices: [], actor: TaskActor(kind: .import))

        for sql in ["SELECT id, key, name, created_at FROM projects", "SELECT id, project_id, number, title, description_md, status, sort_key, created_at, updated_at FROM tasks ORDER BY id",
                    "SELECT blocker_id, blocked_id FROM task_links WHERE deleted_at IS NULL", "SELECT id, task_id, sha256, file_name FROM attachments ORDER BY id",
                    "SELECT id, task_id, action, actor, details, created_at FROM activity WHERE action <> 'imported' ORDER BY id"] {
            #expect(try rows(source, sql) == rows(target, sql), "\(sql)")
        }
        let attachment = try #require(try target.store.getTask("NEMS-2").attachments.first)
        #expect(FileManager.default.fileExists(atPath: target.store.blobURL(attachment.sha256).path))
        #expect(try target.count("SELECT COUNT(*) FROM activity WHERE action = 'imported'") == 3)

        // Importing again into the same store merges: nothing new.
        let report = try target.store.importFile(path: path, choices: [], actor: TaskActor(kind: .import))
        #expect(report.tasksCreated == 0)
        // As a copy: new ids and a new key.
        let copy = try target.store.importFile(path: path, choices: [TaskImportChoice(projectID: preview.projects[0].id, mode: .copy)], actor: TaskActor(kind: .import))
        #expect(copy.projects.first?.key == "NEMS2")
        #expect(try target.store.getTask("NEMS2-2").blockers.map(\.key) == ["NEMS2-1"])
    }

    @Test func markdownRoundTripKeepsTitlesStatusLinksAndAttachments() throws {
        let source = try filled()
        let out = source.folder.appending(path: "md", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let path = try source.store.export(TaskExportOptions(format: .markdown, scope: .project("NEMS"), destination: out.path), appVersion: "test")
        let file = URL(fileURLWithPath: path).appending(path: "projects/nems/NEMS-2-scheduled-tasks-window-quoted.md")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("blocked_by: [NEMS-1]"))
        #expect(text.contains("../../attachments/"))
        #expect(!text.contains("nems-attachment://"))

        let target = try TempTasks()
        _ = try target.store.importFile(path: path, choices: [], actor: TaskActor(kind: .import))
        let window = try target.store.getTask("NEMS-2")
        #expect(window.summary.title == "Scheduled tasks window, \"quoted\"")
        #expect(window.blockers.map(\.key) == ["NEMS-1"])
        #expect(try target.store.getTask("NEMS-1").summary.status == .inReview)
        #expect(try target.store.getTask("NEMS-3").summary.status == .done)
        let attachment = try #require(window.attachments.first)
        #expect(window.description == "See ![shot](nems-attachment://\(attachment.id))")
        #expect(FileManager.default.fileExists(atPath: target.store.blobURL(attachment.sha256).path))
    }

    @Test func csvHasTheColumns() throws {
        let source = try filled()
        let path = try source.store.export(TaskExportOptions(format: .csv, scope: .project("NEMS"), destination: source.folder.appending(path: "nems.csv").path), appVersion: "test")
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let lines = text.components(separatedBy: "\r\n")
        #expect(lines[0] == "key,title,status,epic,blocked_by,blocks,created_at,updated_at,description")
        #expect(lines[1].hasPrefix("NEMS-1,Core scheduler,in_review,,,NEMS-2,"))
        #expect(lines[2].hasPrefix("NEMS-2,\"Scheduled tasks window, \"\"quoted\"\"\",todo,,NEMS-1,,"))
    }

    @Test func templatesRoundTrip() throws {
        let source = try TempTasks()
        let template = try TaskTemplateTests().saas(source)
        let path = try source.store.export(TaskExportOptions(format: .archive, scope: .template(template.id), destination: source.folder.path), appVersion: "test")
        #expect(path.hasSuffix("SaaS product.nemstemplate"))
        let target = try TempTasks()
        let report = try target.store.importFile(path: path, choices: [], actor: me)
        #expect(report.templates == 1)
        let imported = try target.store.getTemplate("SaaS product")
        #expect(imported.tasks.map(\.title) == template.tasks.map(\.title))
        #expect(imported.links == template.links)
        #expect(imported.tasks[2].attachments.map(\.fileName) == ["checklist.md"])
    }

    @Test func newerVersionIsRefused() throws {
        let t = try TempTasks()
        let file = t.folder.appending(path: "future.json")
        try Data(#"{"format":"nems-tasks","version":2,"projects":[]}"#.utf8).write(to: file)
        do {
            _ = try t.store.previewImport(path: file.path)
            Issue.record("a newer file was accepted")
        } catch let error as TaskError {
            #expect(error.message.contains("newer Nems"))
        }
    }
}

extension Result where Failure == TaskError {
    var errorCode: TaskError.Code? {
        if case .failure(let error) = self { return error.code }
        return nil
    }
}
