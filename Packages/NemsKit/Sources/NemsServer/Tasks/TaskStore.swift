import Foundation
import CryptoKit
import UniformTypeIdentifiers
import NemsProtocol

/// Tasks' only reader and writer of `tasks.db` and the attachments folder. The app,
/// `nems task` and `nems mcp` all reach it through the server (`TasksService`).
///
/// Every write: validates (failing with a `TaskError` and writing nothing), changes the
/// rows, adds an `activity` row per task and a `changes` row per field in one
/// transaction, then tells `onEvent` so open views refresh.
///
/// Thread-safe: every call runs under one lock.
public final class TaskStore: @unchecked Sendable {
    typealias Value = SQLiteDatabase.Value
    typealias Row = SQLiteDatabase.Row

    static let schemaVersion = 1
    static let openStatuses = "('todo','in_progress','in_review')"
    /// Soft-deleted rows are purged after this long.
    static let purgeAfter: TimeInterval = 30 * 24 * 3600

    let db: SQLiteDatabase
    let attachmentsDirectory: URL
    public let deviceID: String
    /// The clock, replaceable in tests.
    var now: () -> Date = Date.init
    /// Called after every committed change (outside the lock).
    public var onEvent: (@Sendable (TasksEvent) -> Void)?

    private let lock = NSRecursiveLock()
    private var lastHLC: (ms: Int64, counter: Int) = (0, 0)
    /// What the current write changed, published once it commits.
    private var pendingEvents: [TasksEvent] = []
    private var depth = 0

    /// Opens (creating if needed) the database at `path`, attachments in `attachmentsDirectory`.
    public init(path: URL, attachmentsDirectory: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: attachmentsDirectory, withIntermediateDirectories: true)
        self.attachmentsDirectory = attachmentsDirectory
        db = try SQLiteDatabase(path: path.path)
        try db.execute(script: "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        try Self.migrate(db)
        if let id = try db.first("SELECT value FROM settings WHERE key = 'device_id'")?.string("value") {
            deviceID = id
        } else {
            deviceID = ULID.make()
            try db.run("INSERT INTO settings(key, value) VALUES ('device_id', ?)", [.text(deviceID)])
        }
    }

    /// The store at its usual place in Nems' data folder.
    public convenience init(dataDirectory: URL) throws {
        try self.init(path: dataDirectory.appending(path: "tasks.db"), attachmentsDirectory: dataDirectory.appending(path: "attachments", directoryHint: .isDirectory))
    }

    // MARK: - Schema

    static func migrate(_ db: SQLiteDatabase) throws {
        try db.execute(script: "CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)")
        var version = try db.scalar("SELECT COALESCE(MAX(version), 0) FROM schema_version")
        let migrations: [String] = [migration1, migration2]
        while version < migrations.count {
            let script = migrations[version]
            let next = version + 1
            try db.transaction {
                try db.execute(script: script)
                try db.run("DELETE FROM schema_version")
                try db.run("INSERT INTO schema_version(version) VALUES (?)", [.int(Int64(next))])
            }
            version = next
        }
    }

    /// Epics: named groups of a project's tasks. A task is in at most one.
    static let migration2 = """
    CREATE TABLE epics (
      id              TEXT PRIMARY KEY,
      project_id      TEXT NOT NULL REFERENCES projects(id),
      name            TEXT NOT NULL,
      description_md  TEXT NOT NULL DEFAULT '',
      status          TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open','done','canceled')),
      sort_key        TEXT NOT NULL,
      created_by      TEXT NOT NULL,
      created_at      INTEGER NOT NULL,
      updated_at      INTEGER NOT NULL,
      deleted_at      INTEGER
    );
    CREATE INDEX epics_project ON epics(project_id, sort_key) WHERE deleted_at IS NULL;
    ALTER TABLE tasks ADD COLUMN epic_id TEXT REFERENCES epics(id);
    CREATE INDEX tasks_epic ON tasks(epic_id) WHERE deleted_at IS NULL;
    ALTER TABLE template_tasks ADD COLUMN epic TEXT;
    """

    /// Shipped: never edit. Add a migration2 instead.
    static let migration1 = """
    CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);

    CREATE TABLE projects (
      id            TEXT PRIMARY KEY,
      key           TEXT NOT NULL,
      name          TEXT NOT NULL,
      workspace_id  TEXT,
      template_id   TEXT,
      next_number   INTEGER NOT NULL DEFAULT 1,
      sort_key      TEXT NOT NULL,
      created_at    INTEGER NOT NULL,
      updated_at    INTEGER NOT NULL,
      deleted_at    INTEGER
    );
    CREATE UNIQUE INDEX projects_key ON projects(key) WHERE deleted_at IS NULL;
    CREATE UNIQUE INDEX projects_workspace ON projects(workspace_id) WHERE workspace_id IS NOT NULL AND deleted_at IS NULL;

    CREATE TABLE project_key_aliases (
      old_key    TEXT PRIMARY KEY,
      project_id TEXT NOT NULL REFERENCES projects(id)
    );

    CREATE TABLE tasks (
      id              TEXT PRIMARY KEY,
      project_id      TEXT NOT NULL REFERENCES projects(id),
      number          INTEGER NOT NULL,
      title           TEXT NOT NULL,
      description_md  TEXT NOT NULL DEFAULT '',
      status          TEXT NOT NULL CHECK (status IN ('todo','in_progress','in_review','done','canceled')),
      sort_key        TEXT NOT NULL,
      created_by      TEXT NOT NULL,
      created_at      INTEGER NOT NULL,
      updated_at      INTEGER NOT NULL,
      status_changed_at INTEGER NOT NULL,
      deleted_at      INTEGER
    );
    CREATE UNIQUE INDEX tasks_number ON tasks(project_id, number);
    CREATE INDEX tasks_board ON tasks(project_id, status, sort_key) WHERE deleted_at IS NULL;

    CREATE TABLE task_links (
      id          TEXT PRIMARY KEY,
      blocker_id  TEXT NOT NULL REFERENCES tasks(id),
      blocked_id  TEXT NOT NULL REFERENCES tasks(id),
      created_by  TEXT NOT NULL,
      created_at  INTEGER NOT NULL,
      deleted_at  INTEGER,
      CHECK (blocker_id <> blocked_id)
    );
    CREATE UNIQUE INDEX task_links_pair ON task_links(blocker_id, blocked_id) WHERE deleted_at IS NULL;
    CREATE INDEX task_links_blocked ON task_links(blocked_id) WHERE deleted_at IS NULL;
    CREATE INDEX task_links_blocker ON task_links(blocker_id) WHERE deleted_at IS NULL;

    CREATE TABLE blobs (
      sha256      TEXT PRIMARY KEY,
      size        INTEGER NOT NULL,
      created_at  INTEGER NOT NULL
    );

    CREATE TABLE templates (
      id          TEXT PRIMARY KEY,
      name        TEXT NOT NULL,
      description TEXT NOT NULL DEFAULT '',
      key_hint    TEXT,
      variables   TEXT NOT NULL DEFAULT '[]',
      created_at  INTEGER NOT NULL,
      updated_at  INTEGER NOT NULL,
      deleted_at  INTEGER
    );
    CREATE TABLE template_tasks (
      id             TEXT PRIMARY KEY,
      template_id    TEXT NOT NULL REFERENCES templates(id),
      title          TEXT NOT NULL,
      description_md TEXT NOT NULL DEFAULT '',
      sort_key       TEXT NOT NULL,
      deleted_at     INTEGER
    );
    CREATE TABLE template_links (
      blocker_id  TEXT NOT NULL REFERENCES template_tasks(id),
      blocked_id  TEXT NOT NULL REFERENCES template_tasks(id),
      PRIMARY KEY (blocker_id, blocked_id)
    );

    CREATE TABLE attachments (
      id          TEXT PRIMARY KEY,
      task_id     TEXT REFERENCES tasks(id),
      template_task_id TEXT REFERENCES template_tasks(id),
      sha256      TEXT NOT NULL REFERENCES blobs(sha256),
      file_name   TEXT NOT NULL,
      mime        TEXT NOT NULL,
      size        INTEGER NOT NULL,
      created_by  TEXT NOT NULL,
      created_at  INTEGER NOT NULL,
      deleted_at  INTEGER,
      CHECK ((task_id IS NULL) <> (template_task_id IS NULL))
    );
    CREATE INDEX attachments_task ON attachments(task_id);
    CREATE INDEX attachments_template_task ON attachments(template_task_id);

    CREATE TABLE activity (
      id          TEXT PRIMARY KEY,
      task_id     TEXT REFERENCES tasks(id),
      project_id  TEXT NOT NULL REFERENCES projects(id),
      actor       TEXT NOT NULL,
      action      TEXT NOT NULL,
      details     TEXT NOT NULL DEFAULT '{}',
      created_at  INTEGER NOT NULL
    );
    CREATE INDEX activity_task ON activity(task_id, created_at);

    CREATE TABLE changes (
      seq         INTEGER PRIMARY KEY AUTOINCREMENT,
      hlc         TEXT NOT NULL,
      device_id   TEXT NOT NULL,
      entity      TEXT NOT NULL,
      entity_id   TEXT NOT NULL,
      field       TEXT,
      value       TEXT,
      created_at  INTEGER NOT NULL
    );

    CREATE VIRTUAL TABLE tasks_fts USING fts5(title, description_md, content='tasks', content_rowid='rowid');
    CREATE TRIGGER tasks_fts_ai AFTER INSERT ON tasks BEGIN
      INSERT INTO tasks_fts(rowid, title, description_md) VALUES (new.rowid, new.title, new.description_md);
    END;
    CREATE TRIGGER tasks_fts_ad AFTER DELETE ON tasks BEGIN
      INSERT INTO tasks_fts(tasks_fts, rowid, title, description_md) VALUES ('delete', old.rowid, old.title, old.description_md);
    END;
    CREATE TRIGGER tasks_fts_au AFTER UPDATE OF title, description_md ON tasks BEGIN
      INSERT INTO tasks_fts(tasks_fts, rowid, title, description_md) VALUES ('delete', old.rowid, old.title, old.description_md);
      INSERT INTO tasks_fts(rowid, title, description_md) VALUES (new.rowid, new.title, new.description_md);
    END;
    """

    // MARK: - Running calls

    /// Runs `body` under the lock; a write's events go out once it returns.
    func locked<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        depth += 1
        let outermost = depth == 1
        let result: T
        do {
            result = try body()
        } catch {
            depth -= 1
            if outermost { pendingEvents.removeAll() }
            lock.unlock()
            throw error
        }
        depth -= 1
        let events = outermost ? pendingEvents : []
        if outermost { pendingEvents.removeAll() }
        lock.unlock()
        for event in events { onEvent?(event) }
        return result
    }

    /// A write: in one transaction, failing as a `storage` error when SQLite does.
    func write<T>(_ body: () throws -> T) throws -> T {
        try locked {
            do {
                return try db.transaction(body)
            } catch let error as TaskError {
                throw error
            } catch {
                throw TaskError(.storage, "Tasks couldn't be saved: \(error)")
            }
        }
    }

    func read<T>(_ body: () throws -> T) throws -> T {
        try locked {
            do {
                return try body()
            } catch let error as TaskError {
                throw error
            } catch {
                throw TaskError(.storage, "Tasks couldn't be read: \(error)")
            }
        }
    }

    func publish(project: String?, tasks: [String] = [], kinds: [String]) {
        pendingEvents.append(.changed(projectID: project, taskIDs: tasks, kinds: kinds))
    }

    // MARK: - Helpers

    var nowMS: Int64 { Self.ms(now()) }
    static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    static func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    static func encodeActor(_ actor: TaskActor) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(actor)).map { String(decoding: $0, as: UTF8.self) } ?? #"{"kind":"user"}"#
    }

    static func decodeActor(_ text: String?) -> TaskActor {
        guard let text, let actor = try? JSONDecoder().decode(TaskActor.self, from: Data(text.utf8)) else { return .user }
        return actor
    }

    static func json(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) {
            return String(decoding: data, as: UTF8.self)
        }
        return "null"
    }

    /// `<ms>-<counter>-<device>`, zero-padded so it sorts as text.
    func nextHLC() -> String {
        let ms = nowMS
        if ms > lastHLC.ms {
            lastHLC = (ms, 0)
        } else {
            lastHLC.counter += 1
        }
        return String(format: "%013lld-%05d-", lastHLC.ms, lastHLC.counter) + deviceID
    }

    /// One `changes` row: `field` nil for a whole-row create or delete.
    func recordChange(_ entity: String, _ id: String, _ field: String?, _ value: Any?) throws {
        try db.run(
            "INSERT INTO changes(hlc, device_id, entity, entity_id, field, value, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
            [.text(nextHLC()), .text(deviceID), .text(entity), .text(id), .optional(field), .text(Self.json(value)), .int(nowMS)]
        )
    }

    @discardableResult
    func addActivity(task: String?, project: String, actor: TaskActor, action: String, details: [String: String] = [:], at: Int64? = nil, id: String? = nil) throws -> TaskActivity {
        let id = id ?? ULID.make(at: now())
        let createdAt = at ?? nowMS
        let detailsJSON = Self.json(details)
        try db.run(
            "INSERT INTO activity(id, task_id, project_id, actor, action, details, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
            [.text(id), .optional(task), .text(project), .text(Self.encodeActor(actor)), .text(action), .text(detailsJSON), .int(createdAt)]
        )
        try recordChange("activity", id, nil, ["task_id": task as Any, "project_id": project, "action": action, "details": details, "actor": Self.encodeActor(actor)])
        return TaskActivity(id: id, taskID: task, projectID: project, actor: actor, action: action, details: details, createdAt: Self.date(createdAt))
    }

    static func activity(_ row: Row) -> TaskActivity {
        let details = (try? JSONSerialization.jsonObject(with: Data(row.text("details").utf8))) as? [String: Any] ?? [:]
        return TaskActivity(
            id: row.text("id"), taskID: row.string("task_id"), projectID: row.text("project_id"),
            actor: decodeActor(row.string("actor")), action: row.text("action"),
            details: details.mapValues { "\($0)" }, createdAt: date(row.int64("created_at") ?? 0)
        )
    }

    // MARK: - Projects

    func projectRow(_ reference: String, includeDeleted: Bool = false) throws -> Row? {
        let deleted = includeDeleted ? "" : " AND deleted_at IS NULL"
        if let row = try db.first("SELECT * FROM projects WHERE id = ?\(deleted)", [.text(reference)]) { return row }
        let key = reference.uppercased()
        if let row = try db.first("SELECT * FROM projects WHERE key = ? AND deleted_at IS NULL", [.text(key)]) { return row }
        if let alias = try db.first("SELECT p.* FROM project_key_aliases a JOIN projects p ON p.id = a.project_id WHERE a.old_key = ?\(includeDeleted ? "" : " AND p.deleted_at IS NULL")", [.text(key)]) {
            return alias
        }
        // By name, for agents that pass "Nems" for the project.
        let named = try db.query("SELECT * FROM projects WHERE name = ? COLLATE NOCASE AND deleted_at IS NULL", [.text(reference)])
        return named.count == 1 ? named[0] : nil
    }

    func requireProject(_ reference: String) throws -> Row {
        guard let row = try projectRow(reference) else {
            throw TaskError(.notFound, "No project “\(reference)”. List them with tasks_list_projects.", field: "project")
        }
        return row
    }

    func counts(project id: String) throws -> TaskProject.Counts {
        let row = try db.first("""
            SELECT
              SUM(CASE WHEN status IN \(Self.openStatuses) THEN 1 ELSE 0 END) AS open,
              SUM(CASE WHEN status = 'todo' AND NOT \(Self.blockedCondition("t")) THEN 1 ELSE 0 END) AS ready,
              SUM(CASE WHEN status IN \(Self.openStatuses) AND \(Self.blockedCondition("t")) THEN 1 ELSE 0 END) AS blocked,
              SUM(CASE WHEN status = 'done' THEN 1 ELSE 0 END) AS done,
              SUM(CASE WHEN status = 'canceled' THEN 1 ELSE 0 END) AS canceled
            FROM tasks t WHERE t.project_id = ? AND t.deleted_at IS NULL
            """, [.text(id)])
        return TaskProject.Counts(open: row?.int("open") ?? 0, ready: row?.int("ready") ?? 0, blocked: row?.int("blocked") ?? 0, done: row?.int("done") ?? 0, canceled: row?.int("canceled") ?? 0)
    }

    func project(_ row: Row) throws -> TaskProject {
        let id = row.text("id")
        return TaskProject(
            id: id, key: row.text("key"), name: row.text("name"), workspaceID: row.string("workspace_id"),
            templateID: row.string("template_id"), nextNumber: row.int("next_number") ?? 1, sortKey: row.text("sort_key"),
            createdAt: Self.date(row.int64("created_at") ?? 0), updatedAt: Self.date(row.int64("updated_at") ?? 0),
            deletedAt: Self.date(row.int64("deleted_at")), counts: try counts(project: id)
        )
    }

    public func listProjects(includeDeleted: Bool = false) throws -> [TaskProject] {
        try read {
            try db.query("SELECT * FROM projects\(includeDeleted ? "" : " WHERE deleted_at IS NULL") ORDER BY sort_key, created_at").map(project)
        }
    }

    public func getProject(_ reference: String) throws -> TaskProject {
        try read { try project(requireProject(reference)) }
    }

    /// The project linked to a workspace, if any.
    public func project(forWorkspace workspaceID: String) throws -> TaskProject? {
        try read { try db.first("SELECT * FROM projects WHERE workspace_id = ? AND deleted_at IS NULL", [.text(workspaceID)]).map(project) }
    }

    func validateName(_ name: String, field: String = "name", limit: Int = 80) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TaskError.invalid(field, "The \(field) is empty.") }
        guard trimmed.count <= limit else { throw TaskError.invalid(field, "The \(field) is longer than \(limit) characters.") }
        return trimmed
    }

    func validateKey(_ key: String, exceptProject: String? = nil) throws -> String {
        let key = key.trimmingCharacters(in: .whitespaces).uppercased()
        guard TaskKey.isValidProjectKey(key) else {
            throw TaskError.invalid("key", "A key is 2–6 letters or digits and starts with a letter, like NEMS.")
        }
        if let other = try db.first("SELECT id, name FROM projects WHERE key = ? AND deleted_at IS NULL", [.text(key)]), other.text("id") != exceptProject {
            throw TaskError(.keyTaken, "The key \(key) is taken by the project \(other.text("name")). Choose another key.", field: "key")
        }
        return key
    }

    /// A free key from the name ("Minilytics" → MINI, then MINI2…).
    public func suggestKey(for name: String) throws -> String {
        try read { try freeKey(TaskKey.suggest(from: name)) }
    }

    func freeKey(_ base: String) throws -> String {
        func taken(_ key: String) throws -> Bool {
            try db.scalar("SELECT COUNT(*) FROM projects WHERE key = ? AND deleted_at IS NULL", [.text(key)]) > 0
        }
        if try !taken(base) { return base }
        for number in 2...999 {
            let suffix = String(number)
            let key = String(base.prefix(6 - suffix.count)) + suffix
            if try !taken(key) { return key }
        }
        return ULID.make().prefix(1) == "0" ? "P" + String(ULID.make().suffix(5)) : String(ULID.make().suffix(6))
    }

    func checkWorkspaceFree(_ workspaceID: String, exceptProject: String? = nil) throws {
        if let other = try db.first("SELECT id, name FROM projects WHERE workspace_id = ? AND deleted_at IS NULL", [.text(workspaceID)]),
           other.text("id") != exceptProject {
            throw TaskError.invalid("workspace", "This workspace already has the project \(other.text("name")). A workspace has one project.")
        }
    }

    /// Creates a project, empty or from a template; answers it with the tasks it got.
    public func createProject(name: String, key: String? = nil, workspaceID: String? = nil, templateID: String? = nil, variables: [String: String]? = nil, actor: TaskActor) throws -> (TaskProject, [TaskSummary]) {
        try write {
            let name = try validateName(name)
            let template = try templateID.map { id -> TaskTemplate in
                guard let template = try loadTemplate(id) else {
                    throw TaskError(.notFound, "No template “\(id)”. List them with tasks_list_templates.", field: "template")
                }
                return template
            }
            let key = try key.flatMap { $0.isEmpty ? nil : $0 }.map { try validateKey($0) }
                ?? freeKey(template?.keyHint.flatMap { TaskKey.isValidProjectKey($0) ? $0 : nil } ?? TaskKey.suggest(from: name))
            if let workspaceID { try checkWorkspaceFree(workspaceID) }
            // Fill-ins are checked before anything is written.
            var values = variables ?? [:]
            values["name"] = name
            if let template {
                for variable in template.variables where values[variable.name]?.isEmpty ?? true {
                    if let value = variable.defaultValue, !value.isEmpty {
                        values[variable.name] = value
                    } else {
                        throw TaskError.invalid("variables", "Fill in {{\(variable.name)}}\(variable.label.map { " (\($0))" } ?? "") to create a project from \(template.name).")
                    }
                }
                for used in template.usedVariableNames where values[used] == nil {
                    throw TaskError.invalid("variables", "Fill in {{\(used)}} to create a project from \(template.name).")
                }
            }
            let id = ULID.make(at: now())
            let at = nowMS
            let lastSort = try db.first("SELECT MAX(sort_key) AS k FROM projects")?.string("k")
            let sortKey = SortKey.between(lastSort, nil)
            try db.run(
                "INSERT INTO projects(id, key, name, workspace_id, template_id, next_number, sort_key, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 1, ?, ?, ?)",
                [.text(id), .text(key), .text(name), .optional(workspaceID), .optional(template?.id), .text(sortKey), .int(at), .int(at)]
            )
            // Another project's old key now means this one.
            try db.run("DELETE FROM project_key_aliases WHERE old_key = ?", [.text(key)])
            try recordChange("project", id, nil, ["key": key, "name": name, "workspace_id": workspaceID as Any, "template_id": template?.id as Any, "sort_key": sortKey])
            var created: [String] = []
            if let template {
                created = try instantiate(template, into: id, key: key, values: values, actor: actor)
            }
            publish(project: id, tasks: created, kinds: ["project", "task"])
            let tasks = try summaries(where: "t.project_id = ? AND t.deleted_at IS NULL", [.text(id)])
            return (try project(requireProject(id)), tasks)
        }
    }

    public func updateProject(id: String, name: String? = nil, key: String? = nil, workspaceID: String?? = nil, actor: TaskActor) throws -> TaskProject {
        try write {
            let row = try requireProject(id)
            let id = row.text("id")
            var changed = false
            if let name {
                let name = try validateName(name)
                if name != row.text("name") {
                    try db.run("UPDATE projects SET name = ? WHERE id = ?", [.text(name), .text(id)])
                    try recordChange("project", id, "name", name)
                    changed = true
                }
            }
            if let key {
                let key = try validateKey(key, exceptProject: id)
                let old = row.text("key")
                if key != old {
                    try db.run("UPDATE projects SET key = ? WHERE id = ?", [.text(key), .text(id)])
                    try db.run("DELETE FROM project_key_aliases WHERE old_key = ?", [.text(key)])
                    try db.run("INSERT OR REPLACE INTO project_key_aliases(old_key, project_id) VALUES (?, ?)", [.text(old), .text(id)])
                    try recordChange("project", id, "key", key)
                    changed = true
                }
            }
            if let workspaceID {
                if let workspaceID { try checkWorkspaceFree(workspaceID, exceptProject: id) }
                if workspaceID != row.string("workspace_id") {
                    try db.run("UPDATE projects SET workspace_id = ? WHERE id = ?", [.optional(workspaceID), .text(id)])
                    try recordChange("project", id, "workspace_id", workspaceID as Any)
                    changed = true
                }
            }
            if changed {
                try db.run("UPDATE projects SET updated_at = ? WHERE id = ?", [.int(nowMS), .text(id)])
                publish(project: id, kinds: ["project"])
            }
            return try project(requireProject(id))
        }
    }

    /// Soft: the project and its tasks get `deleted_at`, and are purged after 30 days.
    public func deleteProject(id: String, actor: TaskActor) throws {
        try write {
            let row = try requireProject(id)
            let id = row.text("id")
            let at = nowMS
            let tasks = try db.query("SELECT id FROM tasks WHERE project_id = ? AND deleted_at IS NULL", [.text(id)]).map { $0.text("id") }
            for task in tasks { try softDeleteTask(task, project: id, at: at, actor: actor) }
            try db.run("UPDATE projects SET deleted_at = ?, updated_at = ? WHERE id = ?", [.int(at), .int(at), .text(id)])
            try recordChange("project", id, "deleted_at", at)
            publish(project: id, tasks: tasks, kinds: ["project", "task"])
        }
    }

    // MARK: - Tasks: reading

    /// SQL true when task `alias` waits on an open blocker that isn't deleted.
    static func blockedCondition(_ alias: String) -> String {
        """
        EXISTS (SELECT 1 FROM task_links bl JOIN tasks bt ON bt.id = bl.blocker_id
                WHERE bl.blocked_id = \(alias).id AND bl.deleted_at IS NULL AND bt.deleted_at IS NULL AND bt.status IN \(openStatuses))
        """
    }

    static let summarySelect = """
        SELECT t.id, t.project_id, t.number, t.title, t.status, t.sort_key, t.created_at, t.updated_at,
               t.status_changed_at, t.deleted_at, p.key AS project_key, p.sort_key AS project_sort, t.epic_id,
          (SELECT e.name FROM epics e WHERE e.id = t.epic_id AND e.deleted_at IS NULL) AS epic_name,
          (t.status IN \(openStatuses) AND \(blockedCondition("t"))) AS is_blocked,
          (SELECT COUNT(*) FROM task_links ol JOIN tasks ot ON ot.id = ol.blocked_id
             WHERE ol.blocker_id = t.id AND ol.deleted_at IS NULL AND ot.deleted_at IS NULL AND ot.status IN \(openStatuses)) AS blocks_count,
          (SELECT COUNT(*) FROM attachments a WHERE a.task_id = t.id AND a.deleted_at IS NULL) AS attachment_count,
          (SELECT sa.actor FROM activity sa WHERE sa.task_id = t.id AND sa.action = 'status_changed' ORDER BY sa.created_at DESC, sa.id DESC LIMIT 1) AS status_actor
        FROM tasks t JOIN projects p ON p.id = t.project_id
        """

    func summaries(where condition: String, _ values: [Value], limit: Int? = nil) throws -> [TaskSummary] {
        var sql = "SELECT * FROM (\(Self.summarySelect) WHERE \(condition)) s ORDER BY s.project_sort, s.sort_key, s.id"
        if let limit { sql += " LIMIT \(limit)" }
        return try summaries(fromRows: db.query(sql, values))
    }

    func summaries(fromRows rows: [Row]) throws -> [TaskSummary] {
        let ids = rows.map { $0.text("id") }
        var blockers: [String: [TaskRef]] = [:]
        for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            let links = try db.query("""
                SELECT l.blocked_id, b.id, b.number, b.title, b.status, p.key FROM task_links l
                JOIN tasks b ON b.id = l.blocker_id JOIN projects p ON p.id = b.project_id
                WHERE l.deleted_at IS NULL AND b.deleted_at IS NULL AND b.status IN \(Self.openStatuses) AND l.blocked_id IN (\(marks))
                ORDER BY b.number
                """, chunk.map(Value.text))
            for link in links {
                blockers[link.text("blocked_id"), default: []].append(TaskRef(
                    id: link.text("id"), key: "\(link.text("key"))-\(link.int("number") ?? 0)",
                    title: link.text("title"), status: TaskStatus(rawValue: link.text("status")) ?? .todo
                ))
            }
        }
        return rows.map { row in
            let status = TaskStatus(rawValue: row.text("status")) ?? .todo
            let blocked = row.bool("is_blocked")
            let id = row.text("id")
            let statusActor = row.string("status_actor").map(Self.decodeActor)
            return TaskSummary(
                id: id, projectID: row.text("project_id"), number: row.int("number") ?? 0,
                key: "\(row.text("project_key"))-\(row.int("number") ?? 0)", title: row.text("title"), status: status,
                sortKey: row.text("sort_key"), isBlocked: blocked, isReady: status == .todo && !blocked,
                blockedBy: blocked ? blockers[id] ?? [] : [], blocksCount: row.int("blocks_count") ?? 0,
                attachmentCount: row.int("attachment_count") ?? 0,
                createdAt: Self.date(row.int64("created_at") ?? 0), updatedAt: Self.date(row.int64("updated_at") ?? 0),
                statusChangedAt: Self.date(row.int64("status_changed_at") ?? 0), deletedAt: Self.date(row.int64("deleted_at")),
                statusPaneID: statusActor?.paneID, statusAgent: statusActor?.kind == .agent ? statusActor?.name : nil,
                epicID: row.string("epic_name") == nil ? nil : row.string("epic_id"), epicName: row.string("epic_name")
            )
        }
    }

    /// A task's row by id or key ("NEMS-19", also through a project's old key).
    func taskRow(_ reference: String, includeDeleted: Bool = false) throws -> Row? {
        let deleted = includeDeleted ? "" : " AND deleted_at IS NULL"
        if let row = try db.first("SELECT * FROM tasks WHERE id = ?\(deleted)", [.text(reference)]) { return row }
        guard let (key, number) = TaskKey.parse(reference) else { return nil }
        let project = try db.first("SELECT id FROM projects WHERE key = ? AND deleted_at IS NULL", [.text(key)])?.string("id")
            ?? db.first("SELECT project_id FROM project_key_aliases WHERE old_key = ?", [.text(key)])?.string("project_id")
        guard let project else { return nil }
        return try db.first("SELECT * FROM tasks WHERE project_id = ? AND number = ?\(deleted)", [.text(project), .int(Int64(number))])
    }

    func requireTask(_ reference: String, includeDeleted: Bool = false, field: String = "task") throws -> Row {
        guard let row = try taskRow(reference, includeDeleted: includeDeleted) else {
            throw TaskError(.notFound, "No task “\(reference)”. Find it with tasks_list.", field: field)
        }
        return row
    }

    func summary(_ id: String) throws -> TaskSummary {
        guard let summary = try summaries(where: "t.id = ?", [.text(id)]).first else { throw TaskError.notFound("The task") }
        return summary
    }

    func key(ofTask id: String) throws -> String {
        guard let row = try db.first("SELECT p.key, t.number FROM tasks t JOIN projects p ON p.id = t.project_id WHERE t.id = ?", [.text(id)]) else { return id }
        return "\(row.text("key"))-\(row.int("number") ?? 0)"
    }

    func ref(_ id: String) throws -> TaskRef {
        guard let row = try db.first("SELECT t.id, t.number, t.title, t.status, p.key FROM tasks t JOIN projects p ON p.id = t.project_id WHERE t.id = ?", [.text(id)]) else {
            throw TaskError.notFound("The task")
        }
        return TaskRef(id: row.text("id"), key: "\(row.text("key"))-\(row.int("number") ?? 0)", title: row.text("title"), status: TaskStatus(rawValue: row.text("status")) ?? .todo)
    }

    public func listTasks(_ query: TaskQuery) throws -> (tasks: [TaskSummary], nextCursor: String?) {
        try read {
            var conditions: [String] = []
            var values: [Value] = []
            if query.includeDeleted != true { conditions.append("t.deleted_at IS NULL AND p.deleted_at IS NULL") }
            if let project = query.projectID {
                conditions.append("t.project_id = ?")
                values.append(.text(try requireProject(project).text("id")))
            }
            if let statuses = query.statuses, !statuses.isEmpty {
                conditions.append("t.status IN (\(statuses.map { _ in "?" }.joined(separator: ",")))")
                values += statuses.map { .text($0.rawValue) }
            }
            if let epic = query.epic?.trimmingCharacters(in: .whitespaces), !epic.isEmpty {
                if epic.lowercased() == "none" {
                    conditions.append("(t.epic_id IS NULL OR t.epic_id NOT IN (SELECT id FROM epics WHERE deleted_at IS NULL))")
                } else {
                    conditions.append("t.epic_id = ?")
                    values.append(.text(try requireEpic(epic, project: query.projectID).text("id")))
                }
            }
            if let since = query.changedSince {
                conditions.append("t.updated_at > ?")
                values.append(.int(Self.ms(since)))
            }
            if let text = query.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                if let row = try taskRow(text, includeDeleted: query.includeDeleted == true) {
                    conditions.append("t.id = ?")
                    values.append(.text(row.text("id")))
                } else {
                    conditions.append("(t.rowid IN (SELECT rowid FROM tasks_fts WHERE tasks_fts MATCH ?) OR t.title LIKE ?)")
                    values.append(.text(Self.ftsQuery(text)))
                    values.append(.text("%\(text)%"))
                }
            }
            var outer: [String] = []
            if let ready = query.ready { outer.append(ready ? "(s.status = 'todo' AND NOT s.is_blocked)" : "NOT (s.status = 'todo' AND NOT s.is_blocked)") }
            if let blocked = query.blocked { outer.append(blocked ? "s.is_blocked" : "NOT s.is_blocked") }
            let limit = max(1, min(query.limit, 10_000))
            let offset = query.cursor.flatMap(Int.init) ?? 0
            var sql = "SELECT * FROM (\(Self.summarySelect) WHERE \(conditions.isEmpty ? "1" : conditions.joined(separator: " AND "))) s"
            if !outer.isEmpty { sql += " WHERE " + outer.joined(separator: " AND ") }
            sql += " ORDER BY s.project_sort, s.sort_key, s.id LIMIT \(limit + 1) OFFSET \(offset)"
            var rows = try db.query(sql, values)
            let more = rows.count > limit
            if more { rows.removeLast() }
            return (try summaries(fromRows: rows), more ? String(offset + limit) : nil)
        }
    }

    /// Words as FTS5 prefix terms, each quoted so punctuation can't break the query.
    static func ftsQuery(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }
            .joined(separator: " ")
    }

    public func getTask(_ reference: String, activityLimit: Int = 50) throws -> TaskDetail {
        try read { try detail(requireTask(reference, includeDeleted: true).text("id"), activityLimit: activityLimit) }
    }

    func detail(_ id: String, activityLimit: Int = 50) throws -> TaskDetail {
        guard let row = try db.first("SELECT t.*, p.key AS project_key, p.name AS project_name FROM tasks t JOIN projects p ON p.id = t.project_id WHERE t.id = ?", [.text(id)]) else {
            throw TaskError.notFound("The task")
        }
        let summary = try summary(id)
        let refSelect = "SELECT t.id, t.number, t.title, t.status, p.key FROM task_links l"
        func refs(_ rows: [Row]) -> [TaskRef] {
            rows.map { TaskRef(id: $0.text("id"), key: "\($0.text("key"))-\($0.int("number") ?? 0)", title: $0.text("title"), status: TaskStatus(rawValue: $0.text("status")) ?? .todo) }
        }
        let blockers = refs(try db.query("\(refSelect) JOIN tasks t ON t.id = l.blocker_id JOIN projects p ON p.id = t.project_id WHERE l.blocked_id = ? AND l.deleted_at IS NULL AND t.deleted_at IS NULL ORDER BY p.key, t.number", [.text(id)]))
        let blocking = refs(try db.query("\(refSelect) JOIN tasks t ON t.id = l.blocked_id JOIN projects p ON p.id = t.project_id WHERE l.blocker_id = ? AND l.deleted_at IS NULL AND t.deleted_at IS NULL ORDER BY p.key, t.number", [.text(id)]))
        let attachments = try db.query("SELECT * FROM attachments WHERE task_id = ? AND deleted_at IS NULL ORDER BY created_at", [.text(id)]).map(Self.attachment)
        let activity = try db.query("SELECT * FROM activity WHERE task_id = ? ORDER BY created_at DESC, id DESC LIMIT ?", [.text(id), .int(Int64(activityLimit))]).map(Self.activity)
        return TaskDetail(
            summary: summary, description: row.text("description_md"), projectKey: row.text("project_key"), projectName: row.text("project_name"),
            blockers: blockers, blocking: blocking, attachments: attachments, activity: activity, createdBy: Self.decodeActor(row.string("created_by"))
        )
    }

    /// The Ready task with the lowest sort key, or nil.
    public func nextTask(project reference: String) throws -> TaskDetail? {
        try read {
            let project = try requireProject(reference).text("id")
            let ready = try summaries(where: "t.project_id = ? AND t.deleted_at IS NULL AND t.status = 'todo' AND NOT \(Self.blockedCondition("t"))", [.text(project)], limit: 1)
            return try ready.first.map { try detail($0.id) }
        }
    }

    // MARK: - Tasks: writing

    func validateTitle(_ title: String) throws -> String {
        let oneLine = title.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !oneLine.isEmpty else { throw TaskError.invalid("title", "The title is empty.") }
        guard oneLine.count <= 200 else { throw TaskError.invalid("title", "The title is longer than 200 characters. Put the details in the description.") }
        return oneLine
    }

    func validateDescription(_ text: String) throws -> String {
        guard text.utf8.count <= 1_048_576 else { throw TaskError(.tooLarge, "The description is larger than 1 MB. Attach the text as a file instead.", field: "description") }
        return text
    }

    /// The sort key after every task of the project: the end of To do.
    func endSortKey(project: String) throws -> String {
        SortKey.between(try db.first("SELECT MAX(sort_key) AS k FROM tasks WHERE project_id = ?", [.text(project)])?.string("k"), nil)
    }

    public func createTask(project reference: String, title: String, description: String? = nil, status: TaskStatus? = nil, blocks: [String] = [], blockedBy: [String] = [], after: String? = nil, actor: TaskActor) throws -> TaskDetail {
        try write {
            let project = try requireProject(reference)
            let projectID = project.text("id")
            let title = try validateTitle(title)
            let description = try validateDescription(description ?? "")
            let blockRows = try blocks.map { try requireTask($0, field: "blocks") }
            let blockedByRows = try blockedBy.map { try requireTask($0, field: "blocked_by") }
            var sortKey = try endSortKey(project: projectID)
            if let after {
                let row = try requireTask(after, field: "after")
                let next = try db.first("SELECT MIN(sort_key) AS k FROM tasks WHERE project_id = ? AND sort_key > ?", [.text(projectID), .text(row.text("sort_key"))])?.string("k")
                sortKey = SortKey.between(row.text("sort_key"), next)
            }
            let id = ULID.make(at: now())
            let number = project.int("next_number") ?? 1
            let at = nowMS
            let status = status ?? .todo
            try db.run("UPDATE projects SET next_number = ?, updated_at = ? WHERE id = ?", [.int(Int64(number + 1)), .int(at), .text(projectID)])
            try db.run("""
                INSERT INTO tasks(id, project_id, number, title, description_md, status, sort_key, created_by, created_at, updated_at, status_changed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(id), .text(projectID), .int(Int64(number)), .text(title), .text(description), .text(status.rawValue), .text(sortKey), .text(Self.encodeActor(actor)), .int(at), .int(at), .int(at)])
            try recordChange("project", projectID, "next_number", number + 1)
            try recordChange("task", id, nil, ["project_id": projectID, "number": number, "title": title, "description_md": description, "status": status.rawValue, "sort_key": sortKey, "created_by": Self.encodeActor(actor)])
            try addActivity(task: id, project: projectID, actor: actor, action: "created")
            for row in blockRows { try insertLink(blocker: id, blocked: row.text("id"), actor: actor) }
            for row in blockedByRows { try insertLink(blocker: row.text("id"), blocked: id, actor: actor) }
            publish(project: projectID, tasks: [id] + blockRows.map { $0.text("id") } + blockedByRows.map { $0.text("id") }, kinds: ["task"])
            return try detail(id)
        }
    }

    /// Open tasks `id` blocks that are blocked right now.
    func blockedDependents(of id: String) throws -> Set<String> {
        Set(try db.query("""
            SELECT t.id FROM task_links l JOIN tasks t ON t.id = l.blocked_id
            WHERE l.blocker_id = ? AND l.deleted_at IS NULL AND t.deleted_at IS NULL AND t.status = 'todo' AND \(Self.blockedCondition("t"))
            """, [.text(id)]).map { $0.text("id") })
    }

    public func updateTask(_ reference: String, title: String? = nil, description: String? = nil, status: TaskStatus? = nil, sortKey: String? = nil, moveBetween: (String?, String?)? = nil, expectedUpdatedAt: Date? = nil, actor: TaskActor) throws -> (TaskDetail, unblocked: [TaskRef]) {
        try write {
            let row = try requireTask(reference)
            let id = row.text("id")
            let project = row.text("project_id")
            if let expectedUpdatedAt, Self.ms(expectedUpdatedAt) != row.int64("updated_at") {
                throw TaskError(.conflict, "\(try key(ofTask: id)) changed since you read it. Read it again with tasks_get, then retry.")
            }
            var changedTasks: Set<String> = [id]
            var unblocked: [TaskRef] = []
            var touched = false
            if let title {
                let title = try validateTitle(title)
                if title != row.text("title") {
                    try db.run("UPDATE tasks SET title = ? WHERE id = ?", [.text(title), .text(id)])
                    try recordChange("task", id, "title", title)
                    try addActivity(task: id, project: project, actor: actor, action: "title_changed", details: ["from": row.text("title"), "to": title])
                    touched = true
                }
            }
            if let description {
                let description = try validateDescription(description)
                if description != row.text("description_md") {
                    try db.run("UPDATE tasks SET description_md = ? WHERE id = ?", [.text(description), .text(id)])
                    try recordChange("task", id, "description_md", description)
                    // One row per editing session, not per save while typing.
                    let last = try db.first("SELECT action, actor, created_at FROM activity WHERE task_id = ? ORDER BY created_at DESC, id DESC LIMIT 1", [.text(id)])
                    let sameSession = last?.text("action") == "description_changed"
                        && Self.decodeActor(last?.string("actor")) == actor
                        && nowMS - (last?.int64("created_at") ?? 0) < 10 * 60 * 1000
                    if !sameSession { try addActivity(task: id, project: project, actor: actor, action: "description_changed") }
                    touched = true
                }
            }
            let oldStatus = TaskStatus(rawValue: row.text("status")) ?? .todo
            if let status, status != oldStatus {
                let waiting = (!status.isOpen && oldStatus.isOpen) ? try blockedDependents(of: id) : []
                try db.run("UPDATE tasks SET status = ?, status_changed_at = ? WHERE id = ?", [.text(status.rawValue), .int(nowMS), .text(id)])
                try recordChange("task", id, "status", status.rawValue)
                try addActivity(task: id, project: project, actor: actor, action: "status_changed", details: ["from": oldStatus.rawValue, "to": status.rawValue])
                if !waiting.isEmpty {
                    let stillBlocked = try blockedDependents(of: id)
                    let myKey = try key(ofTask: id)
                    for other in waiting.subtracting(stillBlocked).sorted() {
                        // Blocked by nothing else now: ready.
                        let otherRow = try db.first("SELECT project_id FROM tasks WHERE id = ?", [.text(other)])
                        let blockedElsewhere = try db.scalar("SELECT \(Self.blockedCondition("t")) FROM tasks t WHERE t.id = ?", [.text(other)]) != 0
                        guard !blockedElsewhere else { continue }
                        try addActivity(task: other, project: otherRow?.text("project_id") ?? project, actor: actor, action: "unblocked", details: ["by": id, "by_key": myKey])
                        unblocked.append(try ref(other))
                        changedTasks.insert(other)
                    }
                }
                // Tasks it blocks change state too (blocked or not).
                for other in try db.query("SELECT blocked_id FROM task_links WHERE blocker_id = ? AND deleted_at IS NULL", [.text(id)]) {
                    changedTasks.insert(other.text("blocked_id"))
                }
                touched = true
            }
            var newSortKey = sortKey
            if let (before, after) = moveBetween {
                let beforeKey = try before.map { try requireTask($0, field: "move_between").text("sort_key") }
                let afterKey = try after.map { try requireTask($0, field: "move_between").text("sort_key") }
                newSortKey = SortKey.between(beforeKey, afterKey)
            }
            if let newSortKey, newSortKey != row.text("sort_key") {
                guard SortKey.isValid(newSortKey) else { throw TaskError.invalid("sort_key", "“\(newSortKey)” isn't a sort key.") }
                try db.run("UPDATE tasks SET sort_key = ? WHERE id = ?", [.text(newSortKey), .text(id)])
                try recordChange("task", id, "sort_key", newSortKey)
                if status == nil || status == oldStatus {
                    try addActivity(task: id, project: project, actor: actor, action: "moved")
                }
                touched = true
            }
            if touched {
                try db.run("UPDATE tasks SET updated_at = ? WHERE id = ?", [.int(nowMS), .text(id)])
                try recordChange("task", id, "updated_at", nowMS)
                try db.run("UPDATE projects SET updated_at = ? WHERE id = ?", [.int(nowMS), .text(project)])
                publish(project: project, tasks: Array(changedTasks), kinds: ["task"])
            }
            return (try detail(id), unblocked)
        }
    }

    func softDeleteTask(_ id: String, project: String, at: Int64, actor: TaskActor) throws {
        try db.run("UPDATE tasks SET deleted_at = ?, updated_at = ? WHERE id = ?", [.int(at), .int(at), .text(id)])
        try recordChange("task", id, "deleted_at", at)
        for link in try db.query("SELECT id FROM task_links WHERE (blocker_id = ? OR blocked_id = ?) AND deleted_at IS NULL", [.text(id), .text(id)]) {
            try db.run("UPDATE task_links SET deleted_at = ? WHERE id = ?", [.int(at), .text(link.text("id"))])
            try recordChange("link", link.text("id"), "deleted_at", at)
        }
        try addActivity(task: id, project: project, actor: actor, action: "deleted")
    }

    public func deleteTask(_ reference: String, actor: TaskActor) throws {
        try write {
            let row = try requireTask(reference)
            let id = row.text("id")
            let others = try db.query("SELECT blocker_id, blocked_id FROM task_links WHERE (blocker_id = ? OR blocked_id = ?) AND deleted_at IS NULL", [.text(id), .text(id)])
                .flatMap { [$0.text("blocker_id"), $0.text("blocked_id")] }
            try softDeleteTask(id, project: row.text("project_id"), at: nowMS, actor: actor)
            publish(project: row.text("project_id"), tasks: Array(Set([id] + others)), kinds: ["task", "link"])
        }
    }

    /// Brings a deleted task back with the links that went with it.
    public func restoreTask(_ reference: String, actor: TaskActor) throws -> TaskDetail {
        try write {
            let row = try requireTask(reference, includeDeleted: true)
            let id = row.text("id")
            guard let deletedAt = row.int64("deleted_at") else { return try detail(id) }
            let project = row.text("project_id")
            if try db.first("SELECT deleted_at FROM projects WHERE id = ?", [.text(project)])?.int64("deleted_at") != nil {
                throw TaskError.invalid("task", "Its project was deleted. Restore the project first.")
            }
            try db.run("UPDATE tasks SET deleted_at = NULL, updated_at = ? WHERE id = ?", [.int(nowMS), .text(id)])
            try recordChange("task", id, "deleted_at", nil)
            var others: [String] = []
            for link in try db.query("""
                SELECT l.id, l.blocker_id, l.blocked_id FROM task_links l
                JOIN tasks a ON a.id = l.blocker_id JOIN tasks b ON b.id = l.blocked_id
                WHERE (l.blocker_id = ? OR l.blocked_id = ?) AND l.deleted_at = ? AND a.deleted_at IS NULL AND b.deleted_at IS NULL
                """, [.text(id), .text(id), .int(deletedAt)]) {
                // Unless the same pair was linked again since.
                let again = try db.scalar("SELECT COUNT(*) FROM task_links WHERE blocker_id = ? AND blocked_id = ? AND deleted_at IS NULL", [.text(link.text("blocker_id")), .text(link.text("blocked_id"))])
                guard again == 0 else { continue }
                try db.run("UPDATE task_links SET deleted_at = NULL WHERE id = ?", [.text(link.text("id"))])
                try recordChange("link", link.text("id"), "deleted_at", nil)
                others += [link.text("blocker_id"), link.text("blocked_id")]
            }
            try addActivity(task: id, project: project, actor: actor, action: "restored")
            publish(project: project, tasks: Array(Set([id] + others)), kinds: ["task", "link"])
            return try detail(id)
        }
    }

    // MARK: - Links

    /// The path from `start` to `target` along "blocks" links, if there is one.
    func path(from start: String, to target: String) throws -> [String]? {
        var previous: [String: String] = [:]
        var queue = [start]
        var seen: Set<String> = [start]
        while !queue.isEmpty {
            let current = queue.removeFirst()
            if current == target {
                var path = [current]
                while let back = previous[path[0]] { path.insert(back, at: 0) }
                return path
            }
            for next in try db.query("""
                SELECT l.blocked_id FROM task_links l JOIN tasks t ON t.id = l.blocked_id
                WHERE l.blocker_id = ? AND l.deleted_at IS NULL AND t.deleted_at IS NULL
                """, [.text(current)]).map({ $0.text("blocked_id") }) where !seen.contains(next) {
                seen.insert(next)
                previous[next] = current
                queue.append(next)
            }
        }
        return nil
    }

    /// Validates and adds "blocker blocks blocked", with an activity row on each.
    func insertLink(blocker: String, blocked: String, actor: TaskActor) throws {
        let blockerKey = try key(ofTask: blocker)
        let blockedKey = try key(ofTask: blocked)
        guard blocker != blocked else { throw TaskError.invalid("blocked", "A task can't block itself.") }
        if try db.scalar("SELECT COUNT(*) FROM task_links WHERE blocker_id = ? AND blocked_id = ? AND deleted_at IS NULL", [.text(blocker), .text(blocked)]) > 0 {
            throw TaskError(.duplicateLink, "\(blockerKey) already blocks \(blockedKey).")
        }
        if let loop = try path(from: blocked, to: blocker) {
            let keys = try (loop + [blocked]).map { try key(ofTask: $0) }
            throw TaskError(.cycle, "Linking would create a cycle: \(keys.joined(separator: " → ")). Remove one of those links first.", details: keys)
        }
        let id = ULID.make(at: now())
        let at = nowMS
        try db.run("INSERT INTO task_links(id, blocker_id, blocked_id, created_by, created_at) VALUES (?, ?, ?, ?, ?)",
                   [.text(id), .text(blocker), .text(blocked), .text(Self.encodeActor(actor)), .int(at)])
        try recordChange("link", id, nil, ["blocker_id": blocker, "blocked_id": blocked])
        let projects = try db.query("SELECT id, project_id FROM tasks WHERE id IN (?, ?)", [.text(blocker), .text(blocked)])
        func project(of task: String) -> String { projects.first { $0.text("id") == task }?.text("project_id") ?? "" }
        let details = ["blocker": blocker, "blocked": blocked, "blocker_key": blockerKey, "blocked_key": blockedKey]
        try addActivity(task: blocker, project: project(of: blocker), actor: actor, action: "linked", details: details.merging(["side": "blocker"]) { $1 })
        try addActivity(task: blocked, project: project(of: blocked), actor: actor, action: "linked", details: details.merging(["side": "blocked"]) { $1 })
        try db.run("UPDATE tasks SET updated_at = ? WHERE id IN (?, ?)", [.int(at), .text(blocker), .text(blocked)])
    }

    public func link(blocker: String, blocked: String, actor: TaskActor) throws {
        try write {
            let a = try requireTask(blocker, field: "blocker")
            let b = try requireTask(blocked, field: "blocked")
            try insertLink(blocker: a.text("id"), blocked: b.text("id"), actor: actor)
            publish(project: b.text("project_id"), tasks: [a.text("id"), b.text("id")], kinds: ["link"])
            if a.text("project_id") != b.text("project_id") { publish(project: a.text("project_id"), tasks: [a.text("id")], kinds: ["link"]) }
        }
    }

    public func unlink(blocker: String, blocked: String, actor: TaskActor) throws {
        try write {
            let a = try requireTask(blocker, field: "blocker")
            let b = try requireTask(blocked, field: "blocked")
            let aID = a.text("id"), bID = b.text("id")
            guard let link = try db.first("SELECT id FROM task_links WHERE blocker_id = ? AND blocked_id = ? AND deleted_at IS NULL", [.text(aID), .text(bID)]) else {
                throw TaskError(.notFound, "\(try key(ofTask: aID)) doesn't block \(try key(ofTask: bID)).")
            }
            let at = nowMS
            try db.run("UPDATE task_links SET deleted_at = ? WHERE id = ?", [.int(at), .text(link.text("id"))])
            try recordChange("link", link.text("id"), "deleted_at", at)
            let details = ["blocker": aID, "blocked": bID, "blocker_key": try key(ofTask: aID), "blocked_key": try key(ofTask: bID)]
            try addActivity(task: aID, project: a.text("project_id"), actor: actor, action: "unlinked", details: details.merging(["side": "blocker"]) { $1 })
            try addActivity(task: bID, project: b.text("project_id"), actor: actor, action: "unlinked", details: details.merging(["side": "blocked"]) { $1 })
            try db.run("UPDATE tasks SET updated_at = ? WHERE id IN (?, ?)", [.int(at), .text(aID), .text(bID)])
            publish(project: b.text("project_id"), tasks: [aID, bID], kinds: ["link"])
            if a.text("project_id") != b.text("project_id") { publish(project: a.text("project_id"), tasks: [aID], kinds: ["link"]) }
        }
    }

    public func addComment(task reference: String, text: String, actor: TaskActor) throws -> TaskActivity {
        try write {
            let row = try requireTask(reference)
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw TaskError.invalid("text", "The comment is empty.") }
            guard text.utf8.count <= 20 * 1024 else { throw TaskError(.tooLarge, "A comment is at most 20 KB. Put longer text in the description or attach it.", field: "text") }
            let activity = try addActivity(task: row.text("id"), project: row.text("project_id"), actor: actor, action: "commented", details: ["text": text])
            publish(project: row.text("project_id"), tasks: [row.text("id")], kinds: ["activity"])
            return activity
        }
    }

    /// Activity of a task, newest first.
    public func activity(task reference: String, limit: Int = 50) throws -> [TaskActivity] {
        try read {
            let id = try requireTask(reference, includeDeleted: true).text("id")
            return try db.query("SELECT * FROM activity WHERE task_id = ? ORDER BY created_at DESC, id DESC LIMIT ?", [.text(id), .int(Int64(limit))]).map(Self.activity)
        }
    }

    // MARK: - Attachments

    static func attachment(_ row: Row) -> TaskAttachment {
        TaskAttachment(
            id: row.text("id"), taskID: row.string("task_id"), templateTaskID: row.string("template_task_id"),
            sha256: row.text("sha256"), fileName: row.text("file_name"), mime: row.text("mime"), size: row.int("size") ?? 0,
            createdBy: decodeActor(row.string("created_by")), createdAt: date(row.int64("created_at") ?? 0)
        )
    }

    /// `attachments/<first 2 hex>/<sha256>`.
    public func blobURL(_ sha256: String) -> URL {
        attachmentsDirectory.appending(path: String(sha256.prefix(2)), directoryHint: .isDirectory).appending(path: sha256)
    }

    static func mime(for fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension
        return UTType(filenameExtension: ext)?.preferredMIMEType ?? (ext.lowercased() == "md" ? "text/markdown" : "application/octet-stream")
    }

    /// Stores the bytes once by their hash; answers the hash.
    func storeBlob(_ data: Data) throws -> String {
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let url = blobURL(sha)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        try db.run("INSERT OR IGNORE INTO blobs(sha256, size, created_at) VALUES (?, ?, ?)", [.text(sha), .int(Int64(data.count)), .int(nowMS)])
        return sha
    }

    public func addAttachment(task: String? = nil, templateTask: String? = nil, fileName: String, data: Data, limit: Int, actor: TaskActor) throws -> TaskAttachment {
        try write {
            guard data.count <= limit else {
                throw TaskError(.tooLarge, "\(fileName) is \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)); attachments are at most \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)) (Settings › Tasks).", field: "file")
            }
            let name = (fileName as NSString).lastPathComponent.trimmingCharacters(in: .whitespaces)
            let fileName = name.isEmpty ? "file" : name
            var taskRow: Row?
            var templateTaskID: String?
            if let task {
                taskRow = try requireTask(task)
            } else if let templateTask {
                guard try db.first("SELECT id FROM template_tasks WHERE id = ? AND deleted_at IS NULL", [.text(templateTask)]) != nil else {
                    throw TaskError.notFound("The template task")
                }
                templateTaskID = templateTask
            } else {
                throw TaskError.invalid("task", "Say which task the file is for.")
            }
            let sha = try storeBlob(data)
            let id = ULID.make(at: now())
            let mime = Self.mime(for: fileName)
            try db.run("""
                INSERT INTO attachments(id, task_id, template_task_id, sha256, file_name, mime, size, created_by, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(id), .optional(taskRow?.text("id")), .optional(templateTaskID), .text(sha), .text(fileName), .text(mime), .int(Int64(data.count)), .text(Self.encodeActor(actor)), .int(nowMS)])
            try recordChange("attachment", id, nil, ["task_id": taskRow?.text("id") as Any, "template_task_id": templateTaskID as Any, "sha256": sha, "file_name": fileName, "mime": mime, "size": data.count])
            if let taskRow {
                try addActivity(task: taskRow.text("id"), project: taskRow.text("project_id"), actor: actor, action: "attachment_added", details: ["name": fileName, "attachment": id])
                try db.run("UPDATE tasks SET updated_at = ? WHERE id = ?", [.int(nowMS), .text(taskRow.text("id"))])
                publish(project: taskRow.text("project_id"), tasks: [taskRow.text("id")], kinds: ["attachment"])
            } else {
                publish(project: nil, kinds: ["template"])
            }
            return Self.attachment(try db.first("SELECT * FROM attachments WHERE id = ?", [.text(id)])!)
        }
    }

    /// The attachment and its file (read-only); `text` for small text files.
    public func getAttachment(_ id: String) throws -> (TaskAttachment, path: String, text: String?) {
        try read {
            guard let row = try db.first("SELECT * FROM attachments WHERE id = ? AND deleted_at IS NULL", [.text(id)]) else {
                throw TaskError(.notFound, "No attachment “\(id)”. tasks_get lists a task's attachments.")
            }
            let attachment = Self.attachment(row)
            let url = blobURL(attachment.sha256)
            var text: String?
            if attachment.size < 256 * 1024, let data = try? Data(contentsOf: url) {
                let looksText = attachment.mime.hasPrefix("text/") || ["application/json", "application/xml", "application/x-yaml"].contains(attachment.mime)
                    || ["md", "txt", "swift", "json", "yml", "yaml", "csv", "log", "js", "ts", "py", "rb", "go", "rs", "html", "css", "php", "sh"].contains((attachment.fileName as NSString).pathExtension.lowercased())
                if looksText, let string = String(data: data, encoding: .utf8) { text = string }
            }
            return (attachment, url.path, text)
        }
    }

    public func removeAttachment(_ id: String, actor: TaskActor) throws {
        try write {
            guard let row = try db.first("SELECT * FROM attachments WHERE id = ? AND deleted_at IS NULL", [.text(id)]) else {
                throw TaskError.notFound("The attachment")
            }
            let at = nowMS
            try db.run("UPDATE attachments SET deleted_at = ? WHERE id = ?", [.int(at), .text(id)])
            try recordChange("attachment", id, "deleted_at", at)
            if let task = row.string("task_id"), let taskRow = try db.first("SELECT project_id FROM tasks WHERE id = ?", [.text(task)]) {
                try addActivity(task: task, project: taskRow.text("project_id"), actor: actor, action: "attachment_removed", details: ["name": row.text("file_name"), "attachment": id])
                try db.run("UPDATE tasks SET updated_at = ? WHERE id = ?", [.int(at), .text(task)])
                publish(project: taskRow.text("project_id"), tasks: [task], kinds: ["attachment"])
            } else {
                publish(project: nil, kinds: ["template"])
            }
        }
    }

    // MARK: - Purge

    /// Removes rows deleted more than 30 days ago, then blob files nothing points at.
    public func purge() throws {
        try write {
            let cutoff = nowMS - Int64(Self.purgeAfter * 1000)
            let cut: [Value] = [.int(cutoff)]
            // Tasks of purged projects go with them, whenever they were deleted.
            let tasks = try db.query("""
                SELECT id FROM tasks WHERE (deleted_at IS NOT NULL AND deleted_at < ?)
                   OR project_id IN (SELECT id FROM projects WHERE deleted_at IS NOT NULL AND deleted_at < ?)
                """, [.int(cutoff), .int(cutoff)]).map { $0.text("id") }
            for task in tasks {
                try db.run("DELETE FROM activity WHERE task_id = ?", [.text(task)])
                try db.run("DELETE FROM attachments WHERE task_id = ?", [.text(task)])
                try db.run("DELETE FROM task_links WHERE blocker_id = ? OR blocked_id = ?", [.text(task), .text(task)])
                try db.run("DELETE FROM tasks WHERE id = ?", [.text(task)])
                try recordChange("task", task, nil, "purged")
            }
            for link in try db.query("SELECT id FROM task_links WHERE deleted_at IS NOT NULL AND deleted_at < ?", cut) {
                try db.run("DELETE FROM task_links WHERE id = ?", [.text(link.text("id"))])
                try recordChange("link", link.text("id"), nil, "purged")
            }
            for attachment in try db.query("SELECT id FROM attachments WHERE deleted_at IS NOT NULL AND deleted_at < ?", cut) {
                try db.run("DELETE FROM attachments WHERE id = ?", [.text(attachment.text("id"))])
                try recordChange("attachment", attachment.text("id"), nil, "purged")
            }
            // Epics deleted long enough ago, and those of purged projects.
            let epics = try db.query("""
                SELECT id FROM epics WHERE (deleted_at IS NOT NULL AND deleted_at < ?)
                   OR project_id IN (SELECT id FROM projects WHERE deleted_at IS NOT NULL AND deleted_at < ?)
                """, [.int(cutoff), .int(cutoff)])
            for epic in epics {
                let id = epic.text("id")
                try db.run("UPDATE tasks SET epic_id = NULL WHERE epic_id = ?", [.text(id)])
                try db.run("DELETE FROM epics WHERE id = ?", [.text(id)])
                try recordChange("epic", id, nil, "purged")
            }
            for project in try db.query("SELECT id FROM projects WHERE deleted_at IS NOT NULL AND deleted_at < ?", cut) {
                let id = project.text("id")
                try db.run("DELETE FROM activity WHERE project_id = ?", [.text(id)])
                try db.run("DELETE FROM project_key_aliases WHERE project_id = ?", [.text(id)])
                try db.run("DELETE FROM projects WHERE id = ?", [.text(id)])
                try recordChange("project", id, nil, "purged")
            }
            let templateTasks = try db.query("""
                SELECT id FROM template_tasks WHERE (deleted_at IS NOT NULL AND deleted_at < ?)
                   OR template_id IN (SELECT id FROM templates WHERE deleted_at IS NOT NULL AND deleted_at < ?)
                """, [.int(cutoff), .int(cutoff)]).map { $0.text("id") }
            for task in templateTasks {
                try db.run("DELETE FROM attachments WHERE template_task_id = ?", [.text(task)])
                try db.run("DELETE FROM template_links WHERE blocker_id = ? OR blocked_id = ?", [.text(task), .text(task)])
                try db.run("DELETE FROM template_tasks WHERE id = ?", [.text(task)])
            }
            for template in try db.query("SELECT id FROM templates WHERE deleted_at IS NOT NULL AND deleted_at < ?", cut) {
                try db.run("DELETE FROM templates WHERE id = ?", [.text(template.text("id"))])
                try recordChange("template", template.text("id"), nil, "purged")
            }
            for blob in try db.query("SELECT sha256 FROM blobs WHERE sha256 NOT IN (SELECT sha256 FROM attachments)") {
                let sha = blob.text("sha256")
                try db.run("DELETE FROM blobs WHERE sha256 = ?", [.text(sha)])
                try? FileManager.default.removeItem(at: blobURL(sha))
            }
        }
    }

    // MARK: - Settings

    public func loadSettings() -> TasksSettings {
        (try? read {
            try db.first("SELECT value FROM settings WHERE key = 'tasks_settings'")?.string("value")
        }).flatMap { $0 }.flatMap { try? JSONDecoder().decode(TasksSettings.self, from: Data($0.utf8)) } ?? TasksSettings()
    }

    public func saveSettings(_ settings: TasksSettings) throws {
        try write {
            let json = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
            try db.run("INSERT OR REPLACE INTO settings(key, value) VALUES ('tasks_settings', ?)", [.text(json)])
        }
    }
}
