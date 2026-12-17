import Foundation
import NemsProtocol

/// Epics: named groups of a project's tasks ("Onboarding"). One level, a task in at most
/// one; deleting an epic keeps its tasks.
extension TaskStore {
    static let epicSelect = """
        SELECT e.*,
          (SELECT COUNT(*) FROM tasks t WHERE t.epic_id = e.id AND t.deleted_at IS NULL AND t.status != 'canceled') AS total,
          (SELECT COUNT(*) FROM tasks t WHERE t.epic_id = e.id AND t.deleted_at IS NULL AND t.status = 'done') AS done,
          (SELECT COUNT(*) FROM tasks t WHERE t.epic_id = e.id AND t.deleted_at IS NULL AND t.status = 'in_progress') AS in_progress,
          (SELECT COUNT(*) FROM tasks t WHERE t.epic_id = e.id AND t.deleted_at IS NULL AND t.status = 'todo' AND NOT \(blockedCondition("t"))) AS ready,
          (SELECT COUNT(*) FROM tasks t WHERE t.epic_id = e.id AND t.deleted_at IS NULL AND t.status IN \(openStatuses) AND \(blockedCondition("t"))) AS blocked
        FROM epics e
        """

    static func epic(_ row: Row) -> TaskEpic {
        TaskEpic(
            id: row.text("id"), projectID: row.text("project_id"), name: row.text("name"),
            description: row.text("description_md"), status: EpicStatus(rawValue: row.text("status")) ?? .open,
            sortKey: row.text("sort_key"),
            counts: .init(total: row.int("total") ?? 0, done: row.int("done") ?? 0, inProgress: row.int("in_progress") ?? 0,
                          ready: row.int("ready") ?? 0, blocked: row.int("blocked") ?? 0),
            createdAt: date(row.int64("created_at") ?? 0), updatedAt: date(row.int64("updated_at") ?? 0),
            deletedAt: date(row.int64("deleted_at"))
        )
    }

    /// An epic by id, or by name (any case) in `project` (an id or key).
    func epicRow(_ reference: String, project: String?) throws -> Row? {
        if let row = try db.first("SELECT * FROM epics WHERE id = ? AND deleted_at IS NULL", [.text(reference)]) { return row }
        let name = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let project {
            let projectID = try requireProject(project).text("id")
            return try db.first("SELECT * FROM epics WHERE project_id = ? AND name = ? COLLATE NOCASE AND deleted_at IS NULL", [.text(projectID), .text(name)])
        }
        // Without a project: only when the name is unique.
        let rows = try db.query("SELECT * FROM epics WHERE name = ? COLLATE NOCASE AND deleted_at IS NULL LIMIT 2", [.text(name)])
        return rows.count == 1 ? rows[0] : nil
    }

    func requireEpic(_ reference: String, project: String?) throws -> Row {
        guard let row = try epicRow(reference, project: project) else {
            throw TaskError(.notFound, "No epic “\(reference)”\(project.map { " in \($0)" } ?? ""). Find it with tasks_epics, or create it with tasks_create_epic.", field: "epic")
        }
        return row
    }

    func epicDetail(_ id: String) throws -> TaskEpic {
        guard let row = try db.first("\(Self.epicSelect) WHERE e.id = ?", [.text(id)]) else { throw TaskError.notFound("The epic") }
        return Self.epic(row)
    }

    func validateEpicName(_ name: String, project: String, except: String? = nil) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw TaskError(.invalid, "An epic needs a name.", field: "name") }
        guard name.count <= 120 else { throw TaskError(.invalid, "Epic names are at most 120 characters.", field: "name") }
        if let other = try db.first("SELECT id FROM epics WHERE project_id = ? AND name = ? COLLATE NOCASE AND deleted_at IS NULL", [.text(project), .text(name)]),
           other.text("id") != except {
            throw TaskError(.invalid, "This project already has an epic “\(name)”.", field: "name")
        }
        return name
    }

    // MARK: - Reading

    public func listEpics(project: String?, includeClosed: Bool = true) throws -> [TaskEpic] {
        try read {
            var conditions = ["e.deleted_at IS NULL", "e.project_id IN (SELECT id FROM projects WHERE deleted_at IS NULL)"]
            var values: [Value] = []
            if let project {
                conditions.append("e.project_id = ?")
                values.append(.text(try requireProject(project).text("id")))
            }
            if !includeClosed { conditions.append("e.status = 'open'") }
            return try db.query("\(Self.epicSelect) WHERE \(conditions.joined(separator: " AND ")) ORDER BY e.project_id, e.sort_key, e.id", values).map(Self.epic)
        }
    }

    public func getEpic(_ reference: String, project: String?) throws -> (TaskEpic, [TaskSummary]) {
        try read {
            let id = try requireEpic(reference, project: project).text("id")
            return (try epicDetail(id), try summaries(where: "t.epic_id = ? AND t.deleted_at IS NULL", [.text(id)]))
        }
    }

    // MARK: - Writing

    public func createEpic(project reference: String, name: String, description: String? = nil, actor: TaskActor) throws -> TaskEpic {
        try write {
            let projectID = try requireProject(reference).text("id")
            let name = try validateEpicName(name, project: projectID)
            let description = try validateDescription(description ?? "")
            let last = try db.first("SELECT MAX(sort_key) AS k FROM epics WHERE project_id = ?", [.text(projectID)])?.string("k")
            let sortKey = SortKey.between(last, nil)
            let id = ULID.make(at: now())
            let at = nowMS
            try db.run("""
                INSERT INTO epics(id, project_id, name, description_md, status, sort_key, created_by, created_at, updated_at)
                VALUES (?, ?, ?, ?, 'open', ?, ?, ?, ?)
                """, [.text(id), .text(projectID), .text(name), .text(description), .text(sortKey), .text(Self.encodeActor(actor)), .int(at), .int(at)])
            try recordChange("epic", id, nil, ["project_id": projectID, "name": name, "description_md": description, "status": "open", "sort_key": sortKey])
            try addActivity(task: nil, project: projectID, actor: actor, action: "epic_created", details: ["epic": id, "name": name])
            publish(project: projectID, kinds: ["epic"])
            return try epicDetail(id)
        }
    }

    public func updateEpic(_ reference: String, name: String? = nil, description: String? = nil, status: EpicStatus? = nil, actor: TaskActor) throws -> TaskEpic {
        try write {
            let row = try requireEpic(reference, project: nil)
            let id = row.text("id")
            let project = row.text("project_id")
            var touched = false
            if let name {
                let name = try validateEpicName(name, project: project, except: id)
                if name != row.text("name") {
                    try db.run("UPDATE epics SET name = ? WHERE id = ?", [.text(name), .text(id)])
                    try recordChange("epic", id, "name", name)
                    touched = true
                }
            }
            if let description {
                let description = try validateDescription(description)
                if description != row.text("description_md") {
                    try db.run("UPDATE epics SET description_md = ? WHERE id = ?", [.text(description), .text(id)])
                    try recordChange("epic", id, "description_md", description)
                    touched = true
                }
            }
            if let status, status.rawValue != row.text("status") {
                try db.run("UPDATE epics SET status = ? WHERE id = ?", [.text(status.rawValue), .text(id)])
                try recordChange("epic", id, "status", status.rawValue)
                try addActivity(task: nil, project: project, actor: actor, action: "epic_status_changed", details: ["epic": id, "name": row.text("name"), "to": status.rawValue])
                touched = true
            }
            if touched {
                try db.run("UPDATE epics SET updated_at = ? WHERE id = ?", [.int(nowMS), .text(id)])
                // Its tasks show the epic's name: they change too.
                let tasks = try db.query("SELECT id FROM tasks WHERE epic_id = ? AND deleted_at IS NULL", [.text(id)]).map { $0.text("id") }
                publish(project: project, tasks: tasks, kinds: ["epic", "task"])
            }
            return try epicDetail(id)
        }
    }

    /// Soft: the epic goes; its tasks stay, in no epic.
    public func deleteEpic(_ reference: String, actor: TaskActor) throws {
        try write {
            let row = try requireEpic(reference, project: nil)
            let id = row.text("id")
            let project = row.text("project_id")
            let at = nowMS
            let tasks = try db.query("SELECT id FROM tasks WHERE epic_id = ? AND deleted_at IS NULL", [.text(id)]).map { $0.text("id") }
            for task in tasks {
                try db.run("UPDATE tasks SET epic_id = NULL, updated_at = ? WHERE id = ?", [.int(at), .text(task)])
                try recordChange("task", task, "epic_id", nil)
            }
            try db.run("UPDATE epics SET deleted_at = ?, updated_at = ? WHERE id = ?", [.int(at), .int(at), .text(id)])
            try recordChange("epic", id, "deleted_at", at)
            try addActivity(task: nil, project: project, actor: actor, action: "epic_deleted", details: ["epic": id, "name": row.text("name")])
            publish(project: project, tasks: tasks, kinds: ["epic", "task"])
        }
    }

    /// Puts a task in an epic of its project (an id or name), or takes it out (nil).
    public func setEpic(task reference: String, epic: String?, actor: TaskActor) throws -> TaskDetail {
        try write {
            let row = try requireTask(reference)
            let id = row.text("id")
            let project = row.text("project_id")
            let current = try row.string("epic_id").flatMap { try db.first("SELECT id, name FROM epics WHERE id = ? AND deleted_at IS NULL", [.text($0)]) }
            var target: Row?
            if let epic = epic?.trimmingCharacters(in: .whitespacesAndNewlines), !epic.isEmpty {
                target = try requireEpic(epic, project: project)
                guard target?.text("project_id") == project else {
                    throw TaskError(.invalid, "That epic is in another project. A task's epic must be in its own project.", field: "epic")
                }
            }
            guard target?.text("id") != current?.text("id") else { return try detail(id) }
            let at = nowMS
            try db.run("UPDATE tasks SET epic_id = ?, updated_at = ? WHERE id = ?", [.optional(target?.text("id")), .int(at), .text(id)])
            try recordChange("task", id, "epic_id", target?.text("id"))
            try addActivity(task: id, project: project, actor: actor, action: "epic_changed",
                            details: ["from": current?.text("name") ?? "", "to": target?.text("name") ?? ""])
            publish(project: project, tasks: [id], kinds: ["task", "epic"])
            return try detail(id)
        }
    }
}
