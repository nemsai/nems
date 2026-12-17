import AppKit
import NemsProtocol

/// Epics: named groups of a project's tasks.
extension TasksModel {
    /// A project's epics; closed ones too unless `openOnly`.
    func epics(of projectID: String?, openOnly: Bool = false) -> [TaskEpic] {
        let all = projectID.flatMap { epicsByProject[$0] } ?? []
        return openOnly ? all.filter { $0.status == .open } : all
    }

    /// A loaded epic by id, in any project.
    func epic(_ id: String?) -> TaskEpic? {
        guard let id else { return nil }
        for epics in epicsByProject.values {
            if let epic = epics.first(where: { $0.id == id }) { return epic }
        }
        return nil
    }

    func tasks(inEpic id: String) -> [TaskSummary] {
        guard let epic = epic(id) else { return [] }
        return tasks(of: epic.projectID).filter { $0.epicID == id }
    }

    @discardableResult
    func createEpic(in projectID: String, name: String, description: String? = nil) async -> TaskEpic? {
        guard case .epic(let epic, _)? = await perform(.createEpic(projectID: projectID, name: name, description: description)) else { return nil }
        await reloadTasks(of: projectID)
        return epic
    }

    /// Puts a task in an epic, or takes it out (nil). ⌘Z puts it back.
    func setEpic(_ taskID: String, to epicID: String?, from old: String?, undo: UndoManager?) {
        guard epicID != old else { return }
        undo?.registerUndo(withTarget: self) { model in model.setEpic(taskID, to: old, from: epicID, undo: undo) }
        undo?.setActionName(epicID == nil ? "Remove from Epic" : "Move to Epic")
        Task { await perform(.setEpic(task: taskID, epic: epicID)) }
    }

    /// A new epic, then the task in it.
    func moveToNewEpic(_ task: TaskSummary, name: String, undo: UndoManager?) async {
        guard let epic = await createEpic(in: task.projectID, name: name) else { return }
        setEpic(task.id, to: epic.id, from: task.epicID, undo: undo)
    }

    func updateEpic(_ id: String, name: String? = nil, description: String? = nil, status: EpicStatus? = nil) {
        Task { await perform(.updateEpic(id: id, name: name, description: description, status: status)) }
    }

    func deleteEpic(_ id: String) {
        if openEpicID == id { openEpicID = nil }
        Task { await perform(.deleteEpic(id: id)) }
    }
}
