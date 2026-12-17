import Foundation
import Testing
@testable import NemsServer
import NemsProtocol

@Suite struct TaskEpicTests {
    @Test func epicsGroupTasksAndCountProgress() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        let epic = try t.store.createEpic(project: "NEMS", name: "Onboarding", description: "First run", actor: me)
        #expect(epic.status == .open)
        #expect(epic.counts.total == 0)

        let a = try t.store.createTask(project: "NEMS", title: "Welcome screen", actor: me)
        let b = try t.store.createTask(project: "NEMS", title: "Sign in", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "Not in it", actor: me)
        // By name (any case) within the task's project.
        let inEpic = try t.store.setEpic(task: "NEMS-1", epic: "onboarding", actor: claude)
        #expect(inEpic.summary.epicID == epic.id)
        #expect(inEpic.summary.epicName == "Onboarding")
        #expect(inEpic.activity.first?.action == "epic_changed")
        _ = try t.store.setEpic(task: b.id, epic: epic.id, actor: me)
        _ = try t.store.link(blocker: a.id, blocked: b.id, actor: me)
        _ = try t.store.updateTask(a.id, status: .done, actor: me)

        let (loaded, tasks) = try t.store.getEpic("Onboarding", project: "NEMS")
        #expect(tasks.map(\.key) == ["NEMS-1", "NEMS-2"])
        #expect(loaded.counts.total == 2)
        #expect(loaded.counts.done == 1)
        #expect(loaded.counts.ready == 1)
        #expect(loaded.progress == 0.5)
        #expect(!loaded.isComplete)
        _ = try t.store.updateTask(b.id, status: .done, actor: me)
        #expect(try t.store.getEpic(epic.id, project: nil).0.isComplete)

        // Filter the task list by epic, or by none.
        #expect(try t.store.listTasks(TaskQuery(projectID: "NEMS", epic: "Onboarding")).tasks.count == 2)
        #expect(try t.store.listTasks(TaskQuery(projectID: "NEMS", epic: "none")).tasks.map(\.key) == ["NEMS-3"])
    }

    @Test func namesAreUniquePerProjectAndEpicsStayInTheirProject() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        _ = try t.store.createProject(name: "Website", key: "WEB", actor: me)
        _ = try t.store.createEpic(project: "NEMS", name: "Launch", actor: me)
        #expect(throws: TaskError.self) { try t.store.createEpic(project: "NEMS", name: "launch", actor: me) }
        // The same name in another project is fine.
        let web = try t.store.createEpic(project: "WEB", name: "Launch", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "Ship", actor: me)
        do {
            _ = try t.store.setEpic(task: "NEMS-1", epic: web.id, actor: me)
            Issue.record("An epic of another project was accepted")
        } catch let error as TaskError {
            #expect(error.code == .invalid)
        }
        do {
            _ = try t.store.setEpic(task: "NEMS-1", epic: "Nope", actor: me)
            Issue.record("A missing epic was accepted")
        } catch let error as TaskError {
            #expect(error.code == .notFound)
        }
    }

    @Test func renamingClosingAndDeletingKeepTheTasks() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        let epic = try t.store.createEpic(project: "NEMS", name: "Tasks v1", actor: me)
        _ = try t.store.createTask(project: "NEMS", title: "Board", actor: me)
        _ = try t.store.setEpic(task: "NEMS-1", epic: epic.id, actor: me)

        let renamed = try t.store.updateEpic(epic.id, name: "Tasks 1.0", status: .done, actor: me)
        #expect(renamed.name == "Tasks 1.0")
        #expect(renamed.status == .done)
        #expect(try t.store.getTask("NEMS-1").summary.epicName == "Tasks 1.0")
        #expect(try t.store.listEpics(project: "NEMS", includeClosed: false).isEmpty)

        try t.store.deleteEpic(epic.id, actor: me)
        let task = try t.store.getTask("NEMS-1")
        #expect(task.summary.epicID == nil)
        #expect(task.summary.deletedAt == nil)
        #expect(try t.store.listEpics(project: "NEMS").isEmpty)
        // Taking a task out of its epic.
        let other = try t.store.createEpic(project: "NEMS", name: "Polish", actor: me)
        _ = try t.store.setEpic(task: "NEMS-1", epic: other.id, actor: me)
        #expect(try t.store.setEpic(task: "NEMS-1", epic: nil, actor: me).summary.epicID == nil)
    }

    @Test func templatesCreateTheirEpics() throws {
        let t = try TempTasks()
        var template = TaskTemplate(id: "", name: "Product", tasks: [
            TemplateTask(id: "", title: "Repo", sortKey: "", epic: "Setup"),
            TemplateTask(id: "", title: "CI", sortKey: "", epic: "setup"),
            TemplateTask(id: "", title: "Launch {{name}}", sortKey: "", epic: "{{name}} launch"),
            TemplateTask(id: "", title: "Loose end", sortKey: ""),
        ])
        template = try t.store.saveTemplate(template, actor: me)
        #expect(try t.store.getTemplate(template.id).tasks.map(\.epic) == ["Setup", "setup", "{{name}} launch", nil])
        _ = try t.store.createProject(name: "Mini", templateID: template.id, actor: me)
        let epics = try t.store.listEpics(project: "MINI")
        #expect(epics.map(\.name) == ["Setup", "Mini launch"])
        #expect(epics.first?.counts.total == 2)
        #expect(try t.store.getTask("MINI-4").summary.epicID == nil)
    }

    @Test func epicsSurviveAnArchiveRoundTrip() throws {
        let source = try TempTasks()
        _ = try source.store.createProject(name: "Nems", actor: me)
        let epic = try source.store.createEpic(project: "NEMS", name: "Onboarding", description: "Why", actor: me)
        _ = try source.store.createTask(project: "NEMS", title: "Welcome", actor: me)
        _ = try source.store.setEpic(task: "NEMS-1", epic: epic.id, actor: me)
        let out = source.folder.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let path = try source.store.export(TaskExportOptions(format: .archive, scope: .allProjects, destination: out.path), appVersion: "test")

        let target = try TempTasks()
        _ = try target.store.importFile(path: path, choices: [], actor: TaskActor(kind: .import))
        let imported = try target.store.listEpics(project: "NEMS")
        #expect(imported.map(\.id) == [epic.id])
        #expect(imported.first?.description == "Why")
        #expect(try target.store.getTask("NEMS-1").summary.epicID == epic.id)

        // The Markdown folder keeps the epic by name.
        let markdown = source.folder.appending(path: "md", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: markdown, withIntermediateDirectories: true)
        let folder = try source.store.export(TaskExportOptions(format: .markdown, scope: .allProjects, destination: markdown.path), appVersion: "test")
        let fromMarkdown = try TempTasks()
        _ = try fromMarkdown.store.importFile(path: folder, choices: [], actor: TaskActor(kind: .import))
        #expect(try fromMarkdown.store.getTask("NEMS-1").summary.epicName == "Onboarding")
    }

    @Test func agentsNeedApprovalToDeleteAnEpic() throws {
        let t = try TempTasks()
        _ = try t.store.createProject(name: "Nems", actor: me)
        let epic = try t.store.createEpic(project: "NEMS", name: "Old", actor: me)
        let service = TasksService(store: t.store)
        var settings = service.settings
        settings.askBeforeDeleting = true
        _ = service.perform(.setSettings(settings), actor: me)
        #expect(service.perform(.deleteEpic(id: epic.id), actor: claude).errorCode == .needsApproval)
        settings.agentAccess = .readOnly
        _ = service.perform(.setSettings(settings), actor: me)
        #expect(service.perform(.listEpics(projectID: "NEMS", includeClosed: true), actor: claude).errorCode == nil)
        #expect(service.perform(.createEpic(projectID: "NEMS", name: "New", description: nil), actor: claude).errorCode == .permissionDenied)
    }
}
