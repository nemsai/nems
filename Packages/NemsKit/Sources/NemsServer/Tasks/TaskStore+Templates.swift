import Foundation
import NemsProtocol

/// Project templates: tasks with their order and links, and `{{variables}}` filled in
/// when a project is made from one.
extension TaskStore {
    func loadTemplate(_ reference: String) throws -> TaskTemplate? {
        var row = try db.first("SELECT * FROM templates WHERE id = ? AND deleted_at IS NULL", [.text(reference)])
        if row == nil {
            // By name, for agents ("SaaS product").
            let named = try db.query("SELECT * FROM templates WHERE name = ? COLLATE NOCASE AND deleted_at IS NULL", [.text(reference)])
            if named.count == 1 { row = named[0] }
        }
        guard let row else { return nil }
        let id = row.text("id")
        let tasks = try db.query("SELECT * FROM template_tasks WHERE template_id = ? AND deleted_at IS NULL ORDER BY sort_key, id", [.text(id)])
        var attachments: [String: [TaskAttachment]] = [:]
        for attachment in try db.query("""
            SELECT a.* FROM attachments a JOIN template_tasks t ON t.id = a.template_task_id
            WHERE t.template_id = ? AND a.deleted_at IS NULL ORDER BY a.created_at
            """, [.text(id)]).map(Self.attachment) {
            attachments[attachment.templateTaskID ?? "", default: []].append(attachment)
        }
        let taskIDs = Set(tasks.map { $0.text("id") })
        let links = try db.query("""
            SELECT l.* FROM template_links l JOIN template_tasks t ON t.id = l.blocker_id WHERE t.template_id = ?
            """, [.text(id)]).map { TemplateLink(blocker: $0.text("blocker_id"), blocked: $0.text("blocked_id")) }
            .filter { taskIDs.contains($0.blocker) && taskIDs.contains($0.blocked) }
        let variables = (try? JSONDecoder().decode([TemplateVariable].self, from: Data(row.text("variables").utf8))) ?? []
        return TaskTemplate(
            id: id, name: row.text("name"), description: row.text("description"), keyHint: row.string("key_hint"),
            variables: variables,
            tasks: tasks.map { TemplateTask(id: $0.text("id"), title: $0.text("title"), description: $0.text("description_md"), sortKey: $0.text("sort_key"), attachments: attachments[$0.text("id")] ?? [], epic: $0.string("epic").flatMap { $0.isEmpty ? nil : $0 }) },
            links: links,
            createdAt: Self.date(row.int64("created_at") ?? 0), updatedAt: Self.date(row.int64("updated_at") ?? 0)
        )
    }

    public func listTemplates() throws -> [TaskTemplate] {
        try read {
            try db.query("SELECT id FROM templates WHERE deleted_at IS NULL ORDER BY created_at, id").compactMap { try loadTemplate($0.text("id")) }
        }
    }

    public func getTemplate(_ reference: String) throws -> TaskTemplate {
        try read {
            guard let template = try loadTemplate(reference) else {
                throw TaskError(.notFound, "No template “\(reference)”. List them with tasks_list_templates.")
            }
            return template
        }
    }

    /// Creates the template, or replaces the one with its id. Variables used in the text
    /// but not listed are added; listed ones keep their label and default.
    public func saveTemplate(_ input: TaskTemplate, actor: TaskActor) throws -> TaskTemplate {
        try write {
            var template = input
            template.name = try validateName(template.name)
            if let hint = template.keyHint?.trimmingCharacters(in: .whitespaces).uppercased(), !hint.isEmpty {
                guard TaskKey.isValidProjectKey(hint) else { throw TaskError.invalid("key_hint", "A key is 2–6 letters or digits and starts with a letter.") }
                template.keyHint = hint
            } else {
                template.keyHint = nil
            }
            for variable in template.variables where variable.name.isEmpty || !variable.name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) {
                throw TaskError.invalid("variables", "“\(variable.name)” can't be a variable name: use letters, digits and _.")
            }
            var tasks: [TemplateTask] = []
            var seen: Set<String> = []
            var lastKey: String?
            for var task in template.tasks {
                task.title = try validateTitle(task.title)
                task.description = try validateDescription(task.description)
                if task.id.isEmpty || seen.contains(task.id) { task.id = ULID.make(at: now()) }
                seen.insert(task.id)
                // Keep the order they came in: keys are rewritten only when out of order.
                if !SortKey.isValid(task.sortKey) || (lastKey.map { task.sortKey <= $0 } ?? false) {
                    task.sortKey = SortKey.between(lastKey, nil)
                }
                lastKey = task.sortKey
                tasks.append(task)
            }
            let ids = Set(tasks.map(\.id))
            var links: [TemplateLink] = []
            for link in template.links where !links.contains(link) {
                guard ids.contains(link.blocker), ids.contains(link.blocked) else { continue }
                guard link.blocker != link.blocked else { throw TaskError.invalid("links", "A task can't wait on itself.") }
                links.append(link)
            }
            if let loop = Self.templateCycle(links) {
                let names = loop.compactMap { id in tasks.first { $0.id == id }?.title }
                throw TaskError(.cycle, "These template tasks wait on each other in a loop: \(names.joined(separator: " → ")).", details: names)
            }
            // Every variable used in the text, `name` aside, is listed.
            var variables = template.variables.filter { $0.name != "name" }
            template.tasks = tasks
            for used in template.usedVariableNames where used != "name" && !variables.contains(where: { $0.name == used }) {
                variables.append(TemplateVariable(name: used))
            }
            template.variables = variables
            template.links = links

            let at = nowMS
            let variablesJSON = String(decoding: try JSONEncoder().encode(variables), as: UTF8.self)
            let exists = try db.first("SELECT id, created_at FROM templates WHERE id = ?", [.text(template.id)])
            if template.id.isEmpty { template.id = ULID.make(at: now()) }
            if exists != nil {
                try db.run("UPDATE templates SET name = ?, description = ?, key_hint = ?, variables = ?, updated_at = ?, deleted_at = NULL WHERE id = ?",
                           [.text(template.name), .text(template.description), .optional(template.keyHint), .text(variablesJSON), .int(at), .text(template.id)])
            } else {
                try db.run("INSERT INTO templates(id, name, description, key_hint, variables, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                           [.text(template.id), .text(template.name), .text(template.description), .optional(template.keyHint), .text(variablesJSON), .int(at), .int(at)])
            }
            try recordChange("template", template.id, nil, ["name": template.name, "description": template.description, "key_hint": template.keyHint as Any, "variables": variablesJSON])
            let existing = Set(try db.query("SELECT id FROM template_tasks WHERE template_id = ? AND deleted_at IS NULL", [.text(template.id)]).map { $0.text("id") })
            for task in existing.subtracting(ids) {
                try db.run("UPDATE template_tasks SET deleted_at = ? WHERE id = ?", [.int(at), .text(task)])
                try db.run("UPDATE attachments SET deleted_at = ? WHERE template_task_id = ? AND deleted_at IS NULL", [.int(at), .text(task)])
            }
            for task in tasks {
                try db.run("""
                    INSERT INTO template_tasks(id, template_id, title, description_md, sort_key, epic) VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET template_id = excluded.template_id, title = excluded.title,
                      description_md = excluded.description_md, sort_key = excluded.sort_key, epic = excluded.epic, deleted_at = NULL
                    """, [.text(task.id), .text(template.id), .text(task.title), .text(task.description), .text(task.sortKey),
                          .optional(task.epic?.trimmingCharacters(in: .whitespaces).isEmpty == false ? task.epic : nil)])
                // Attachments the editor dropped from a task go.
                let kept = Set(task.attachments.map(\.id))
                for attachment in try db.query("SELECT id FROM attachments WHERE template_task_id = ? AND deleted_at IS NULL", [.text(task.id)]) where !kept.contains(attachment.text("id")) {
                    try db.run("UPDATE attachments SET deleted_at = ? WHERE id = ?", [.int(at), .text(attachment.text("id"))])
                }
            }
            let allIDs = existing.union(ids)
            for id in allIDs {
                try db.run("DELETE FROM template_links WHERE blocker_id = ? OR blocked_id = ?", [.text(id), .text(id)])
            }
            for link in links {
                try db.run("INSERT OR IGNORE INTO template_links(blocker_id, blocked_id) VALUES (?, ?)", [.text(link.blocker), .text(link.blocked)])
            }
            publish(project: nil, kinds: ["template"])
            return try loadTemplate(template.id) ?? template
        }
    }

    public func deleteTemplate(_ reference: String, actor: TaskActor) throws {
        try write {
            guard let template = try loadTemplate(reference) else { throw TaskError.notFound("The template") }
            let at = nowMS
            try db.run("UPDATE templates SET deleted_at = ? WHERE id = ?", [.int(at), .text(template.id)])
            try recordChange("template", template.id, "deleted_at", at)
            publish(project: nil, kinds: ["template"])
        }
    }

    /// A loop among template links, if any (as template task ids).
    static func templateCycle(_ links: [TemplateLink]) -> [String]? {
        var next: [String: [String]] = [:]
        for link in links { next[link.blocker, default: []].append(link.blocked) }
        var state: [String: Int] = [:]  // 1 visiting, 2 done
        var stack: [String] = []
        func visit(_ node: String) -> [String]? {
            state[node] = 1
            stack.append(node)
            for child in next[node] ?? [] {
                if state[child] == 1, let start = stack.firstIndex(of: child) { return Array(stack[start...]) + [child] }
                if state[child] == nil, let loop = visit(child) { return loop }
            }
            stack.removeLast()
            state[node] = 2
            return nil
        }
        for node in next.keys.sorted() where state[node] == nil {
            if let loop = visit(node) { return loop }
        }
        return nil
    }

    /// Copies a template's tasks, links and attachments into project `projectID`; answers
    /// the new tasks' ids. Inside `createProject`'s transaction.
    func instantiate(_ template: TaskTemplate, into projectID: String, key: String, values: [String: String], actor: TaskActor) throws -> [String] {
        var ids: [String: String] = [:]
        var number = 1
        let at = nowMS
        var lastKey: String?
        // Epics named by the template's tasks, made once each.
        var epics: [String: String] = [:]
        func epicID(_ name: String?) throws -> String? {
            guard let name = name.map({ TaskTemplate.fill($0, with: values).trimmingCharacters(in: .whitespaces) }), !name.isEmpty else { return nil }
            if let id = epics[name.lowercased()] { return id }
            let id = try epicRow(name, project: projectID)?.text("id") ?? createEpic(project: projectID, name: name, actor: actor).id
            epics[name.lowercased()] = id
            return id
        }
        for task in template.tasks {
            let id = ULID.make(at: now())
            ids[task.id] = id
            let title = try validateTitle(TaskTemplate.fill(task.title, with: values))
            let description = TaskTemplate.fill(task.description, with: values)
            let sortKey = SortKey.between(lastKey, nil)
            lastKey = sortKey
            try db.run("""
                INSERT INTO tasks(id, project_id, number, title, description_md, status, sort_key, created_by, created_at, updated_at, status_changed_at)
                VALUES (?, ?, ?, ?, ?, 'todo', ?, ?, ?, ?, ?)
                """, [.text(id), .text(projectID), .int(Int64(number)), .text(title), .text(description), .text(sortKey), .text(Self.encodeActor(actor)), .int(at), .int(at), .int(at)])
            try recordChange("task", id, nil, ["project_id": projectID, "number": number, "title": title, "description_md": description, "status": "todo", "sort_key": sortKey, "created_by": Self.encodeActor(actor)])
            try addActivity(task: id, project: projectID, actor: actor, action: "created_from_template", details: ["template": template.name, "template_id": template.id])
            if let epic = try epicID(task.epic) {
                try db.run("UPDATE tasks SET epic_id = ? WHERE id = ?", [.text(epic), .text(id)])
                try recordChange("task", id, "epic_id", epic)
            }
            for attachment in task.attachments {
                let attachmentID = ULID.make(at: now())
                try db.run("""
                    INSERT INTO attachments(id, task_id, sha256, file_name, mime, size, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.text(attachmentID), .text(id), .text(attachment.sha256), .text(attachment.fileName), .text(attachment.mime), .int(Int64(attachment.size)), .text(Self.encodeActor(actor)), .int(at)])
                try recordChange("attachment", attachmentID, nil, ["task_id": id, "sha256": attachment.sha256, "file_name": attachment.fileName, "mime": attachment.mime, "size": attachment.size])
            }
            number += 1
        }
        try db.run("UPDATE projects SET next_number = ? WHERE id = ?", [.int(Int64(number)), .text(projectID)])
        try recordChange("project", projectID, "next_number", number)
        for link in template.links {
            guard let blocker = ids[link.blocker], let blocked = ids[link.blocked] else { continue }
            let id = ULID.make(at: now())
            try db.run("INSERT INTO task_links(id, blocker_id, blocked_id, created_by, created_at) VALUES (?, ?, ?, ?, ?)",
                       [.text(id), .text(blocker), .text(blocked), .text(Self.encodeActor(actor)), .int(at)])
            try recordChange("link", id, nil, ["blocker_id": blocker, "blocked_id": blocked])
        }
        return template.tasks.compactMap { ids[$0.id] }
    }
}
