import Foundation
import NemsProtocol

/// `nems.json` (format version 1): everything about some projects and templates.
struct TasksBundle: Codable {
    static let formatName = "nems-tasks"
    static let currentVersion = 1

    var format = TasksBundle.formatName
    var version = TasksBundle.currentVersion
    var exportedAt: String = ""
    var appVersion: String?
    var projects: [Project] = []
    var templates: [Template] = []

    enum CodingKeys: String, CodingKey {
        case format, version, projects, templates
        case exportedAt = "exported_at"
        case appVersion = "app_version"
    }

    struct Project: Codable {
        var id: String
        var key: String
        var name: String
        var workspaceID: String?
        var nextNumber: Int?
        var createdAt: String?
        var updatedAt: String?
        var tasks: [Task]
        var epics: [Epic]? = nil

        enum CodingKeys: String, CodingKey {
            case id, key, name, tasks, epics
            case workspaceID = "workspace_id"
            case nextNumber = "next_number"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
        }
    }

    struct Task: Codable {
        var id: String
        var key: String
        var number: Int?
        var title: String
        var status: String
        var sortKey: String?
        var descriptionMD: String?
        var blockedBy: [String]?
        var blocks: [String]?
        var blockedByIDs: [String]?
        var blocksIDs: [String]?
        var attachments: [Attachment]?
        var activity: [Activity]?
        var createdBy: TaskActor?
        var createdAt: String?
        var updatedAt: String?
        var statusChangedAt: String?
        /// The epic's name, and its id when the file has the project's epics.
        var epic: String? = nil
        var epicID: String? = nil

        enum CodingKeys: String, CodingKey {
            case id, key, number, title, status, attachments, activity, blocks, epic
            case epicID = "epic_id"
            case sortKey = "sort_key"
            case descriptionMD = "description_md"
            case blockedBy = "blocked_by"
            case blockedByIDs = "blocked_by_ids"
            case blocksIDs = "blocks_ids"
            case createdBy = "created_by"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case statusChangedAt = "status_changed_at"
        }
    }

    struct Epic: Codable {
        var id: String
        var name: String
        var descriptionMD: String?
        var status: String?
        var sortKey: String?
        var createdAt: String?
        var updatedAt: String?

        enum CodingKeys: String, CodingKey {
            case id, name, status
            case descriptionMD = "description_md"
            case sortKey = "sort_key"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
        }
    }

    struct Attachment: Codable {
        var id: String
        var fileName: String
        var mime: String
        var size: Int
        var sha256: String
        var createdBy: TaskActor?
        var createdAt: String?

        enum CodingKeys: String, CodingKey {
            case id, mime, size, sha256
            case fileName = "file_name"
            case createdBy = "created_by"
            case createdAt = "created_at"
        }
    }

    struct Activity: Codable {
        var id: String?
        var at: String
        var actor: TaskActor
        var action: String
        var details: [String: String]?
    }

    struct Template: Codable {
        var id: String
        var name: String
        var description: String?
        var keyHint: String?
        var variables: [TemplateVariable]?
        var tasks: [TemplateTask]
        var links: [TemplateLink]?

        enum CodingKeys: String, CodingKey {
            case id, name, description, variables, tasks, links
            case keyHint = "key_hint"
        }

        struct TemplateTask: Codable {
            var id: String
            var title: String
            var descriptionMD: String?
            var sortKey: String?
            var attachments: [Attachment]?
            var epic: String? = nil

            enum CodingKeys: String, CodingKey {
                case id, title, attachments, epic
                case descriptionMD = "description_md"
                case sortKey = "sort_key"
            }
        }
    }
}

extension TaskStore {
    nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func iso(_ ms: Int64?) -> String? {
        ms.map { isoFormatter.string(from: date($0)) }
    }

    static func ms(iso: String?) -> Int64? {
        guard let iso else { return nil }
        if let date = isoFormatter.date(from: iso) { return ms(date) }
        let plain = ISO8601DateFormatter()
        return plain.date(from: iso).map(ms)
    }

    // MARK: - Building the bundle

    func bundle(projects projectIDs: [String], templates templateIDs: [String], includeClosed: Bool, appVersion: String) throws -> TasksBundle {
        var bundle = TasksBundle()
        bundle.exportedAt = Self.isoFormatter.string(from: now())
        bundle.appVersion = appVersion
        for projectID in projectIDs {
            guard let row = try db.first("SELECT * FROM projects WHERE id = ?", [.text(projectID)]) else { continue }
            let key = row.text("key")
            let statusFilter = includeClosed ? "" : " AND status IN \(Self.openStatuses)"
            let taskRows = try db.query("SELECT * FROM tasks WHERE project_id = ? AND deleted_at IS NULL\(statusFilter) ORDER BY sort_key, id", [.text(projectID)])
            var tasks: [TasksBundle.Task] = []
            let epicRows = try db.query("SELECT * FROM epics WHERE project_id = ? AND deleted_at IS NULL ORDER BY sort_key, id", [.text(projectID)])
            let epicNames = Dictionary(uniqueKeysWithValues: epicRows.map { ($0.text("id"), $0.text("name")) })
            for task in taskRows {
                let id = task.text("id")
                let epicID = task.string("epic_id").flatMap { epicNames[$0] == nil ? nil : $0 }
                let blockers = try db.query("""
                    SELECT t.id, t.number, p.key FROM task_links l JOIN tasks t ON t.id = l.blocker_id JOIN projects p ON p.id = t.project_id
                    WHERE l.blocked_id = ? AND l.deleted_at IS NULL AND t.deleted_at IS NULL ORDER BY p.key, t.number
                    """, [.text(id)])
                let blocking = try db.query("""
                    SELECT t.id, t.number, p.key FROM task_links l JOIN tasks t ON t.id = l.blocked_id JOIN projects p ON p.id = t.project_id
                    WHERE l.blocker_id = ? AND l.deleted_at IS NULL AND t.deleted_at IS NULL ORDER BY p.key, t.number
                    """, [.text(id)])
                let attachments = try db.query("SELECT * FROM attachments WHERE task_id = ? AND deleted_at IS NULL ORDER BY created_at", [.text(id)]).map { row in
                    TasksBundle.Attachment(id: row.text("id"), fileName: row.text("file_name"), mime: row.text("mime"), size: row.int("size") ?? 0, sha256: row.text("sha256"),
                                           createdBy: Self.decodeActor(row.string("created_by")), createdAt: Self.iso(row.int64("created_at")))
                }
                let activity = try db.query("SELECT * FROM activity WHERE task_id = ? ORDER BY created_at, id", [.text(id)]).map(Self.activity).map {
                    TasksBundle.Activity(id: $0.id, at: Self.isoFormatter.string(from: $0.createdAt), actor: $0.actor, action: $0.action, details: $0.details)
                }
                tasks.append(TasksBundle.Task(
                    id: id, key: "\(key)-\(task.int("number") ?? 0)", number: task.int("number"), title: task.text("title"), status: task.text("status"),
                    sortKey: task.text("sort_key"), descriptionMD: task.text("description_md"),
                    blockedBy: blockers.map { "\($0.text("key"))-\($0.int("number") ?? 0)" }, blocks: blocking.map { "\($0.text("key"))-\($0.int("number") ?? 0)" },
                    blockedByIDs: blockers.map { $0.text("id") }, blocksIDs: blocking.map { $0.text("id") },
                    attachments: attachments, activity: activity, createdBy: Self.decodeActor(task.string("created_by")),
                    createdAt: Self.iso(task.int64("created_at")), updatedAt: Self.iso(task.int64("updated_at")), statusChangedAt: Self.iso(task.int64("status_changed_at")),
                    epic: epicID.flatMap { epicNames[$0] }, epicID: epicID
                ))
            }
            bundle.projects.append(TasksBundle.Project(
                id: projectID, key: key, name: row.text("name"), workspaceID: row.string("workspace_id"), nextNumber: row.int("next_number"),
                createdAt: Self.iso(row.int64("created_at")), updatedAt: Self.iso(row.int64("updated_at")), tasks: tasks,
                epics: epicRows.map { epic in
                    TasksBundle.Epic(id: epic.text("id"), name: epic.text("name"), descriptionMD: epic.text("description_md"), status: epic.text("status"),
                                     sortKey: epic.text("sort_key"), createdAt: Self.iso(epic.int64("created_at")), updatedAt: Self.iso(epic.int64("updated_at")))
                }
            ))
        }
        for templateID in templateIDs {
            guard let template = try loadTemplate(templateID) else { continue }
            bundle.templates.append(TasksBundle.Template(
                id: template.id, name: template.name, description: template.description, keyHint: template.keyHint, variables: template.variables,
                tasks: template.tasks.map { task in
                    TasksBundle.Template.TemplateTask(id: task.id, title: task.title, descriptionMD: task.description, sortKey: task.sortKey,
                                                      attachments: task.attachments.map { TasksBundle.Attachment(id: $0.id, fileName: $0.fileName, mime: $0.mime, size: $0.size, sha256: $0.sha256) },
                                                      epic: task.epic)
                },
                links: template.links
            ))
        }
        return bundle
    }

    // MARK: - Export

    /// Writes the export and answers its path. Written to a temporary place first, then
    /// moved, so a failed export leaves nothing half-written.
    public func export(_ options: TaskExportOptions, appVersion: String) throws -> String {
        let (bundle, singleKey) = try read { () -> (TasksBundle, String?) in
            switch options.scope {
            case .project(let reference):
                let project = try requireProject(reference)
                return (try bundle(projects: [project.text("id")], templates: [], includeClosed: options.includeClosed, appVersion: appVersion), project.text("key"))
            case .allProjects:
                let ids = try db.query("SELECT id FROM projects WHERE deleted_at IS NULL ORDER BY sort_key").map { $0.text("id") }
                return (try bundle(projects: ids, templates: [], includeClosed: options.includeClosed, appVersion: appVersion), nil)
            case .templates:
                let ids = try db.query("SELECT id FROM templates WHERE deleted_at IS NULL ORDER BY created_at").map { $0.text("id") }
                return (try bundle(projects: [], templates: ids, includeClosed: true, appVersion: appVersion), nil)
            case .template(let reference):
                guard let template = try loadTemplate(reference) else { throw TaskError.notFound("The template") }
                return (try bundle(projects: [], templates: [template.id], includeClosed: true, appVersion: appVersion), nil)
            }
        }
        let day = { () -> String in
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: now())
        }()
        let fileManager = FileManager.default
        let staging = fileManager.temporaryDirectory.appending(path: "nems-export-\(ULID.make())", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        let name: String
        let produced: URL
        do {
            switch (options.format, options.scope) {
            case (_, .template):
                guard let template = bundle.templates.first else { throw TaskError.notFound("The template") }
                let content = staging.appending(path: "content", directoryHint: .isDirectory)
                try fileManager.createDirectory(at: content, withIntermediateDirectories: true)
                var single = bundle
                single.projects = []
                try Self.encode(single).write(to: content.appending(path: "template.json"))
                if options.includeAttachments { try writeAttachments(of: single, into: content) }
                name = "\(Self.fileSafe(template.name)).nemstemplate"
                produced = staging.appending(path: name)
                try Self.zip(content, to: produced)
            case (.archive, _):
                let content = staging.appending(path: "content", directoryHint: .isDirectory)
                try fileManager.createDirectory(at: content, withIntermediateDirectories: true)
                try Self.encode(bundle).write(to: content.appending(path: "nems.json"))
                try writeMarkdown(bundle, into: content)
                if options.includeAttachments { try writeAttachments(of: bundle, into: content) }
                name = "nems-\(day).zip"
                produced = staging.appending(path: name)
                try Self.zip(content, to: produced)
            case (.markdown, _):
                guard options.scope != .templates else { throw TaskError.invalid("format", "Templates export as a Nems archive or JSON.") }
                name = "nems-\(day)"
                produced = staging.appending(path: name, directoryHint: .isDirectory)
                try fileManager.createDirectory(at: produced, withIntermediateDirectories: true)
                try writeMarkdown(bundle, into: produced)
                if options.includeAttachments { try writeAttachments(of: bundle, into: produced) }
            case (.csv, _):
                guard options.scope != .templates else { throw TaskError.invalid("format", "Templates export as a Nems archive or JSON.") }
                if let singleKey, let project = bundle.projects.first {
                    name = "\(singleKey.lowercased()).csv"
                    produced = staging.appending(path: name)
                    try Data(Self.csv(project).utf8).write(to: produced)
                } else {
                    name = "nems-\(day)-csv"
                    produced = staging.appending(path: name, directoryHint: .isDirectory)
                    try fileManager.createDirectory(at: produced, withIntermediateDirectories: true)
                    for project in bundle.projects {
                        try Data(Self.csv(project).utf8).write(to: produced.appending(path: "\(project.key.lowercased()).csv"))
                    }
                }
            case (.json, _):
                name = "nems-\(day).json"
                produced = staging.appending(path: name)
                try Self.encode(bundle).write(to: produced)
            }
        } catch let error as TaskError {
            throw error
        } catch {
            throw TaskError(.storage, "The export couldn't be written: \(error.localizedDescription)")
        }

        var isDirectory: ObjCBool = false
        let destination = URL(fileURLWithPath: (options.destination as NSString).expandingTildeInPath)
        let target = fileManager.fileExists(atPath: destination.path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? destination.appending(path: name)
            : destination
        do {
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: target.path) {
                _ = try fileManager.replaceItemAt(target, withItemAt: produced)
            } else {
                try fileManager.moveItem(at: produced, to: target)
            }
        } catch {
            throw TaskError(.storage, "The export couldn't be saved to \(target.path): \(error.localizedDescription)")
        }
        return target.path
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func fileSafe(_ name: String) -> String {
        let cleaned = name.map { "/:\\?%*|\"<>".contains($0) ? "-" : $0 }
        return String(cleaned).trimmingCharacters(in: .whitespaces).isEmpty ? "template" : String(cleaned)
    }

    static func slug(_ title: String) -> String {
        let lowered = title.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        var slug = ""
        for character in lowered {
            if character.isASCII && (character.isLetter || character.isNumber) {
                slug.append(character)
            } else if !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        return String(slug.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(50)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// `attachments/<sha256>.<ext>`.
    static func attachmentFileName(_ attachment: TasksBundle.Attachment) -> String {
        let ext = (attachment.fileName as NSString).pathExtension
        return ext.isEmpty ? attachment.sha256 : "\(attachment.sha256).\(ext)"
    }

    func writeAttachments(of bundle: TasksBundle, into folder: URL) throws {
        let attachments = bundle.projects.flatMap { $0.tasks.flatMap { $0.attachments ?? [] } }
            + bundle.templates.flatMap { $0.tasks.flatMap { $0.attachments ?? [] } }
        guard !attachments.isEmpty else { return }
        let directory = folder.appending(path: "attachments", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for attachment in attachments {
            let target = directory.appending(path: Self.attachmentFileName(attachment))
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try? FileManager.default.copyItem(at: blobURL(attachment.sha256), to: target)
        }
    }

    /// `projects/<key>/<KEY>-<n>-<slug>.md`, one per task.
    func writeMarkdown(_ bundle: TasksBundle, into folder: URL) throws {
        for project in bundle.projects {
            let directory = folder.appending(path: "projects/\(project.key.lowercased())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for task in project.tasks {
                let slug = Self.slug(task.title)
                let file = directory.appending(path: "\(task.key)\(slug.isEmpty ? "" : "-\(slug)").md")
                try Data(Self.markdown(task).utf8).write(to: file)
            }
        }
    }

    static func yamlString(_ text: String) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
    }

    static func markdown(_ task: TasksBundle.Task) -> String {
        let attachments = task.attachments ?? []
        var description = task.descriptionMD ?? ""
        for attachment in attachments {
            description = description.replacingOccurrences(of: "nems-attachment://\(attachment.id)", with: "../../attachments/\(attachmentFileName(attachment))")
        }
        var lines = ["---"]
        lines.append("key: \(task.key)")
        lines.append("id: \(task.id)")
        lines.append("title: \(yamlString(task.title))")
        lines.append("status: \(task.status)")
        if let epic = task.epic { lines.append("epic: \(yamlString(epic))") }
        if let sortKey = task.sortKey { lines.append("sort_key: \(sortKey)") }
        lines.append("blocked_by: [\((task.blockedBy ?? []).joined(separator: ", "))]")
        lines.append("blocks: [\((task.blocks ?? []).joined(separator: ", "))]")
        lines.append("attachments: [\(attachments.map { yamlString("../../attachments/\(attachmentFileName($0))") }.joined(separator: ", "))]")
        if let updated = task.updatedAt { lines.append("updated: \(updated)") }
        lines.append("---")
        lines.append("")
        lines.append(description)
        return lines.joined(separator: "\n") + (description.hasSuffix("\n") ? "" : "\n")
    }

    static func csvField(_ text: String) -> String {
        if text.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) {
            return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return text
    }

    static func csv(_ project: TasksBundle.Project) -> String {
        var lines = ["key,title,status,epic,blocked_by,blocks,created_at,updated_at,description"]
        for task in project.tasks {
            lines.append([
                task.key, task.title, task.status, task.epic ?? "", (task.blockedBy ?? []).joined(separator: " "), (task.blocks ?? []).joined(separator: " "),
                task.createdAt ?? "", task.updatedAt ?? "", task.descriptionMD ?? "",
            ].map(csvField).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func zip(_ folder: URL, to file: URL) throws {
        try runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", folder.path, file.path])
    }

    static func unzip(_ file: URL, to folder: URL) throws {
        try runTool("/usr/bin/ditto", ["-x", "-k", file.path, folder.path])
    }

    static func runTool(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TaskError(.storage, "\((path as NSString).lastPathComponent) failed (\(process.terminationStatus)).")
        }
    }

    // MARK: - Reading an import

    /// A file to import, read into a bundle, with the folder its attachment files are in.
    struct ImportSource {
        var bundle: TasksBundle
        var attachmentsFolder: URL?
        /// Has activity to keep (archive, JSON).
        var lossless: Bool
        var cleanup: URL?
    }

    func readImport(path: String) throws -> ImportSource {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw TaskError(.notFound, "There's no file at \(url.path).")
        }
        if isDirectory.boolValue { return try readFolder(url, cleanup: nil) }
        switch url.pathExtension.lowercased() {
        case "json":
            return ImportSource(bundle: try decodeBundle(Data(contentsOf: url)), attachmentsFolder: nil, lossless: true, cleanup: nil)
        case "zip", "nemstemplate":
            let folder = fileManager.temporaryDirectory.appending(path: "nems-import-\(ULID.make())", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                try Self.unzip(url, to: folder)
                return try readFolder(folder, cleanup: folder)
            } catch {
                try? fileManager.removeItem(at: folder)
                throw error
            }
        default:
            throw TaskError.invalid("file", "Nems imports a Nems archive (.zip), a Markdown folder, JSON or a .nemstemplate.")
        }
    }

    func decodeBundle(_ data: Data) throws -> TasksBundle {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TaskError.invalid("file", "This isn't a Nems tasks file.")
        }
        if let version = object["version"] as? Int, version > TasksBundle.currentVersion {
            throw TaskError.invalid("file", "This file is from a newer Nems (format version \(version)). Update Nems to import it.")
        }
        do {
            return try JSONDecoder().decode(TasksBundle.self, from: data)
        } catch {
            throw TaskError.invalid("file", "This tasks file can't be read: \(error.localizedDescription)")
        }
    }

    /// An unzipped archive or template, or a Markdown folder.
    func readFolder(_ folder: URL, cleanup: URL?) throws -> ImportSource {
        let fileManager = FileManager.default
        // A zip of a folder has the folder inside.
        var root = folder
        let entries = (try? fileManager.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") && $0 != "__MACOSX" }) ?? []
        // (A Markdown export without attachments has only "projects": that's the root.)
        if entries.count == 1, !["nems.json", "template.json", "projects"].contains(entries[0]) {
            var isDirectory: ObjCBool = false
            let inner = folder.appending(path: entries[0])
            if fileManager.fileExists(atPath: inner.path, isDirectory: &isDirectory), isDirectory.boolValue { root = inner }
        }
        let attachments = root.appending(path: "attachments", directoryHint: .isDirectory)
        let attachmentsFolder = fileManager.fileExists(atPath: attachments.path) ? attachments : nil
        for name in ["nems.json", "template.json"] {
            let file = root.appending(path: name)
            if let data = fileManager.contents(atPath: file.path) {
                return ImportSource(bundle: try decodeBundle(data), attachmentsFolder: attachmentsFolder, lossless: true, cleanup: cleanup)
            }
        }
        return ImportSource(bundle: try markdownBundle(root, attachments: attachmentsFolder), attachmentsFolder: attachmentsFolder, lossless: false, cleanup: cleanup)
    }

    /// Projects from `projects/<key>/*.md` (or `.md` files right in the folder).
    func markdownBundle(_ root: URL, attachments: URL?) throws -> TasksBundle {
        let fileManager = FileManager.default
        var groups: [(key: String, files: [URL])] = []
        let projectsFolder = root.appending(path: "projects", directoryHint: .isDirectory)
        if let keys = try? fileManager.contentsOfDirectory(atPath: projectsFolder.path) {
            for key in keys.sorted() where !key.hasPrefix(".") {
                let folder = projectsFolder.appending(path: key, directoryHint: .isDirectory)
                let files = ((try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".md") }.sorted().map { folder.appending(path: $0) }
                if !files.isEmpty { groups.append((key.uppercased(), files)) }
            }
        } else {
            let files = ((try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".md") }.sorted().map { root.appending(path: $0) }
            if !files.isEmpty { groups.append((TaskKey.suggest(from: root.lastPathComponent), files)) }
        }
        guard !groups.isEmpty else { throw TaskError.invalid("file", "No task files were found. A Markdown export has projects/<key>/<KEY>-<n>.md files.") }
        var bundle = TasksBundle()
        for group in groups {
            var tasks: [TasksBundle.Task] = []
            for file in group.files {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                let (front, body) = Self.frontMatter(text)
                let key = front["key"]?.first ?? ""
                let number = TaskKey.parse(key)?.number
                var attachmentsList: [TasksBundle.Attachment] = []
                var description = body
                for path in front["attachments"] ?? [] {
                    let name = (path as NSString).lastPathComponent
                    let sha = (name as NSString).deletingPathExtension
                    let size = attachments.flatMap { try? fileManager.attributesOfItem(atPath: $0.appending(path: name).path)[.size] as? Int } ?? 0
                    let attachment = TasksBundle.Attachment(id: ULID.make(), fileName: name, mime: Self.mime(for: name), size: size, sha256: sha)
                    attachmentsList.append(attachment)
                    description = description.replacingOccurrences(of: path, with: "nems-attachment://\(attachment.id)")
                }
                tasks.append(TasksBundle.Task(
                    id: front["id"]?.first.flatMap { $0.count == 26 ? $0 : nil } ?? ULID.make(), key: key, number: number,
                    title: front["title"]?.first ?? file.deletingPathExtension().lastPathComponent, status: front["status"]?.first ?? "todo",
                    sortKey: front["sort_key"]?.first, descriptionMD: description,
                    blockedBy: front["blocked_by"], blocks: front["blocks"], attachments: attachmentsList, activity: nil,
                    updatedAt: front["updated"]?.first, epic: front["epic"]?.first
                ))
            }
            tasks.sort { ($0.number ?? .max) < ($1.number ?? .max) }
            bundle.projects.append(TasksBundle.Project(id: ULID.make(), key: group.key, name: group.key, tasks: tasks))
        }
        return bundle
    }

    /// The front matter's fields (arrays as several values) and the text after it.
    static func frontMatter(_ text: String) -> ([String: [String]], String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n"), let end = normalized.range(of: "\n---\n", range: normalized.index(normalized.startIndex, offsetBy: 3)..<normalized.endIndex) else {
            return ([:], normalized)
        }
        let header = normalized[normalized.index(normalized.startIndex, offsetBy: 4)..<end.lowerBound]
        var body = String(normalized[end.upperBound...])
        if body.hasPrefix("\n") { body.removeFirst() }
        if body.hasSuffix("\n") { body.removeLast() }
        var fields: [String: [String]] = [:]
        for line in header.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if raw.hasPrefix("[") && raw.hasSuffix("]") {
                fields[name] = raw.dropFirst().dropLast().split(separator: ",").map { unquote($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
            } else {
                fields[name] = [unquote(raw)]
            }
        }
        return (fields, body)
    }

    static func unquote(_ text: String) -> String {
        if text.hasPrefix("\""), let data = text.data(using: .utf8), let string = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String {
            return string
        }
        if text.hasPrefix("'") && text.hasSuffix("'") && text.count >= 2 { return String(text.dropFirst().dropLast()) }
        return text
    }

    // MARK: - Importing

    public func previewImport(path: String) throws -> TaskImportPreview {
        let source = try readImport(path: path)
        defer { source.cleanup.map { try? FileManager.default.removeItem(at: $0) } }
        return try read {
            TaskImportPreview(
                projects: try source.bundle.projects.map { project in
                    let existing = try db.first("SELECT id FROM projects WHERE id = ? AND deleted_at IS NULL", [.text(project.id)])
                    let keyOwner = try db.first("SELECT id FROM projects WHERE key = ? AND deleted_at IS NULL", [.text(project.key.uppercased())])
                    return TaskImportPreview.Project(
                        id: project.id, key: project.key, name: project.name, taskCount: project.tasks.count,
                        existsByID: existing != nil, keyTaken: keyOwner != nil && keyOwner?.text("id") != project.id
                    )
                },
                templateNames: source.bundle.templates.map(\.name),
                attachmentCount: source.bundle.projects.reduce(0) { $0 + $1.tasks.reduce(0) { $0 + ($1.attachments?.count ?? 0) } }
            )
        }
    }

    public func importFile(path: String, choices: [TaskImportChoice], actor: TaskActor) throws -> TaskImportReport {
        let source = try readImport(path: path)
        defer { source.cleanup.map { try? FileManager.default.removeItem(at: $0) } }
        return try write {
            var report = TaskImportReport(projects: [], tasksCreated: 0, tasksUpdated: 0, templates: 0)
            let blobs = try storeImportedBlobs(source)
            // Task ids as they are in the file → ids here (they differ for a copy).
            var idMap: [String: String] = [:]
            var keyMap: [String: String] = [:]
            var imported: [(task: TasksBundle.Task, newID: String)] = []
            for project in source.bundle.projects {
                let choice = choices.first { $0.projectID == project.id }
                let mode = choice?.mode ?? .merge
                guard mode != .skip else { continue }
                let existing = try db.first("SELECT * FROM projects WHERE id = ? AND deleted_at IS NULL", [.text(project.id)])
                let copy = mode == .copy
                let projectID: String
                if let existing, !copy {
                    projectID = existing.text("id")
                } else {
                    let idTaken = try db.first("SELECT id FROM projects WHERE id = ?", [.text(project.id)]) != nil
                    projectID = copy || idTaken ? ULID.make(at: now()) : project.id
                    var key = (choice?.key ?? project.key).uppercased()
                    if !TaskKey.isValidProjectKey(key) { key = TaskKey.suggest(from: project.name) }
                    if copy && choice?.key == nil { key = try freeKey(key) }
                    key = try validateKey(key)
                    let at = Self.ms(iso: project.createdAt) ?? nowMS
                    let sortKey = SortKey.between(try db.first("SELECT MAX(sort_key) AS k FROM projects")?.string("k"), nil)
                    let workspace = try project.workspaceID.flatMap { id in
                        try db.first("SELECT id FROM projects WHERE workspace_id = ? AND deleted_at IS NULL", [.text(id)]) == nil ? id : nil
                    }
                    try db.run("""
                        INSERT INTO projects(id, key, name, workspace_id, next_number, sort_key, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """, [.text(projectID), .text(key), .text(try validateName(project.name)), .optional(copy ? nil : workspace), .int(Int64(project.nextNumber ?? 1)),
                              .text(sortKey), .int(at), .int(Self.ms(iso: project.updatedAt) ?? at)])
                    try db.run("DELETE FROM project_key_aliases WHERE old_key = ?", [.text(key)])
                    try recordChange("project", projectID, nil, ["key": key, "name": project.name, "sort_key": sortKey])
                }
                // Epics: kept by id when merging, new ids for a copy; matched by name too.
                var epicIDs: [String: String] = [:]
                var epicByName: [String: String] = [:]
                func importedEpic(id: String?, name: String?) throws -> String? {
                    if let id, let mapped = epicIDs[id] { return mapped }
                    guard let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
                    if let mapped = epicByName[name.lowercased()] { return mapped }
                    let found = try epicRow(name, project: projectID)?.text("id") ?? createEpic(project: projectID, name: name, actor: actor).id
                    epicByName[name.lowercased()] = found
                    return found
                }
                for epic in project.epics ?? [] {
                    let name = epic.name.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { continue }
                    if !copy, let existing = try db.first("SELECT id FROM epics WHERE id = ? AND project_id = ?", [.text(epic.id), .text(projectID)]) {
                        epicIDs[epic.id] = existing.text("id")
                    } else if let byName = try epicRow(name, project: projectID) {
                        epicIDs[epic.id] = byName.text("id")
                    } else {
                        let idFree = try db.first("SELECT id FROM epics WHERE id = ?", [.text(epic.id)]) == nil
                        let id = !copy && idFree ? epic.id : ULID.make(at: now())
                        let at = Self.ms(iso: epic.createdAt) ?? nowMS
                        let status = EpicStatus(rawValue: epic.status ?? "open") ?? .open
                        let lastEpic = try db.first("SELECT MAX(sort_key) AS k FROM epics WHERE project_id = ?", [.text(projectID)])?.string("k")
                        let sortKey = epic.sortKey.flatMap { SortKey.isValid($0) ? $0 : nil } ?? SortKey.between(lastEpic, nil)
                        try db.run("""
                            INSERT INTO epics(id, project_id, name, description_md, status, sort_key, created_by, created_at, updated_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """, [.text(id), .text(projectID), .text(name), .text(epic.descriptionMD ?? ""), .text(status.rawValue), .text(sortKey),
                                  .text(Self.encodeActor(actor)), .int(at), .int(Self.ms(iso: epic.updatedAt) ?? at)])
                        try recordChange("epic", id, nil, ["project_id": projectID, "name": name, "status": status.rawValue, "sort_key": sortKey])
                        epicIDs[epic.id] = id
                    }
                    epicByName[name.lowercased()] = epicIDs[epic.id]
                }
                var usedNumbers = Set(try db.query("SELECT number FROM tasks WHERE project_id = ?", [.text(projectID)]).compactMap { $0.int("number") })
                var lastSort = try db.first("SELECT MAX(sort_key) AS k FROM tasks WHERE project_id = ?", [.text(projectID)])?.string("k")
                for task in project.tasks {
                    let status = TaskStatus(loose: task.status) ?? .todo
                    let title = try validateTitle(task.title)
                    var description = task.descriptionMD ?? ""
                    let updatedAt = Self.ms(iso: task.updatedAt) ?? nowMS
                    let existingTask = copy ? nil : try db.first("SELECT * FROM tasks WHERE id = ?", [.text(task.id)])
                    let taskID: String
                    var attachmentIDs: [String: String] = [:]
                    for attachment in task.attachments ?? [] {
                        attachmentIDs[attachment.id] = copy ? ULID.make(at: now()) : attachment.id
                    }
                    for (old, new) in attachmentIDs where old != new {
                        description = description.replacingOccurrences(of: "nems-attachment://\(old)", with: "nems-attachment://\(new)")
                    }
                    if let existingTask, existingTask.text("project_id") == projectID {
                        taskID = existingTask.text("id")
                        // Merge: the newer one wins.
                        if updatedAt > (existingTask.int64("updated_at") ?? 0) {
                            try db.run("UPDATE tasks SET title = ?, description_md = ?, status = ?, updated_at = ?, deleted_at = NULL WHERE id = ?",
                                       [.text(title), .text(description), .text(status.rawValue), .int(updatedAt), .text(taskID)])
                            try recordChange("task", taskID, "title", title)
                            try recordChange("task", taskID, "description_md", description)
                            try recordChange("task", taskID, "status", status.rawValue)
                            report.tasksUpdated += 1
                        }
                    } else {
                        taskID = existingTask == nil && !copy ? task.id : ULID.make(at: now())
                        var number = task.number ?? TaskKey.parse(task.key)?.number ?? 0
                        if number <= 0 || usedNumbers.contains(number) { number = (usedNumbers.max() ?? 0) + 1 }
                        usedNumbers.insert(number)
                        var sortKey = task.sortKey.flatMap { SortKey.isValid($0) ? $0 : nil } ?? SortKey.between(lastSort, nil)
                        if source.lossless == false, let last = lastSort, sortKey <= last { sortKey = SortKey.between(last, nil) }
                        lastSort = max(lastSort ?? sortKey, sortKey)
                        let createdAt = Self.ms(iso: task.createdAt) ?? nowMS
                        let createdBy = task.createdBy ?? actor
                        try db.run("""
                            INSERT INTO tasks(id, project_id, number, title, description_md, status, sort_key, created_by, created_at, updated_at, status_changed_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """, [.text(taskID), .text(projectID), .int(Int64(number)), .text(title), .text(description), .text(status.rawValue), .text(sortKey),
                                  .text(Self.encodeActor(createdBy)), .int(createdAt), .int(updatedAt), .int(Self.ms(iso: task.statusChangedAt) ?? updatedAt)])
                        try recordChange("task", taskID, nil, ["project_id": projectID, "number": number, "title": title, "description_md": description, "status": status.rawValue, "sort_key": sortKey])
                        report.tasksCreated += 1
                    }
                    let nextNumber = (usedNumbers.max() ?? 0) + 1
                    try db.run("UPDATE projects SET next_number = MAX(next_number, ?) WHERE id = ?", [.int(Int64(nextNumber)), .text(projectID)])
                    // Activity from the file, kept as it was.
                    for entry in task.activity ?? [] {
                        let id = copy ? ULID.make(at: now()) : (entry.id ?? ULID.make(at: now()))
                        guard try db.first("SELECT id FROM activity WHERE id = ?", [.text(id)]) == nil else { continue }
                        try addActivity(task: taskID, project: projectID, actor: entry.actor, action: entry.action, details: entry.details ?? [:],
                                        at: Self.ms(iso: entry.at) ?? nowMS, id: id)
                    }
                    for attachment in task.attachments ?? [] {
                        let newID = attachmentIDs[attachment.id] ?? attachment.id
                        guard try hasBlob(attachment.sha256, imported: blobs) else { continue }
                        guard try db.first("SELECT id FROM attachments WHERE id = ?", [.text(newID)]) == nil else { continue }
                        try db.run("""
                            INSERT INTO attachments(id, task_id, sha256, file_name, mime, size, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """, [.text(newID), .text(taskID), .text(attachment.sha256), .text(attachment.fileName), .text(attachment.mime), .int(Int64(attachment.size)),
                                  .text(Self.encodeActor(attachment.createdBy ?? actor)), .int(Self.ms(iso: attachment.createdAt) ?? nowMS)])
                        try recordChange("attachment", newID, nil, ["task_id": taskID, "sha256": attachment.sha256, "file_name": attachment.fileName])
                    }
                    if let epic = try importedEpic(id: task.epicID, name: task.epic) {
                        try db.run("UPDATE tasks SET epic_id = ? WHERE id = ?", [.text(epic), .text(taskID)])
                        try recordChange("task", taskID, "epic_id", epic)
                    }
                    try addActivity(task: taskID, project: projectID, actor: actor, action: "imported")
                    idMap[task.id] = taskID
                    keyMap[task.key.uppercased()] = taskID
                    imported.append((task, taskID))
                }
                report.projects.append(try self.project(requireProject(projectID)))
            }
            // Links once every task is in.
            for (task, newID) in imported {
                let blockerIDs = task.blockedByIDs.map { $0.compactMap { idMap[$0] } }
                    ?? (task.blockedBy ?? []).compactMap { keyMap[$0.uppercased()] }
                for blocker in blockerIDs where blocker != newID {
                    let exists = try db.scalar("SELECT COUNT(*) FROM task_links WHERE blocker_id = ? AND blocked_id = ? AND deleted_at IS NULL", [.text(blocker), .text(newID)])
                    guard exists == 0, try self.path(from: newID, to: blocker) == nil else { continue }
                    let id = ULID.make(at: now())
                    try db.run("INSERT INTO task_links(id, blocker_id, blocked_id, created_by, created_at) VALUES (?, ?, ?, ?, ?)",
                               [.text(id), .text(blocker), .text(newID), .text(Self.encodeActor(actor)), .int(nowMS)])
                    try recordChange("link", id, nil, ["blocker_id": blocker, "blocked_id": newID])
                }
            }
            for template in source.bundle.templates {
                let existing = try db.first("SELECT id FROM templates WHERE id = ?", [.text(template.id)]) != nil
                var tasks: [TemplateTask] = []
                for task in template.tasks {
                    var attachments: [TaskAttachment] = []
                    for attachment in task.attachments ?? [] where try hasBlob(attachment.sha256, imported: blobs) {
                        attachments.append(TaskAttachment(id: attachment.id, taskID: nil, templateTaskID: task.id, sha256: attachment.sha256, fileName: attachment.fileName, mime: attachment.mime, size: attachment.size, createdBy: actor, createdAt: now()))
                    }
                    tasks.append(TemplateTask(id: task.id, title: task.title, description: task.descriptionMD ?? "", sortKey: task.sortKey ?? "", attachments: attachments, epic: task.epic))
                }
                let saved = try saveTemplate(TaskTemplate(id: template.id, name: template.name, description: template.description ?? "", keyHint: template.keyHint,
                                                          variables: template.variables ?? [], tasks: tasks, links: template.links ?? []), actor: actor)
                // Attachment rows of template tasks (saveTemplate keeps only existing ones).
                for task in tasks {
                    for attachment in task.attachments {
                        guard try db.first("SELECT id FROM attachments WHERE id = ?", [.text(attachment.id)]) == nil else { continue }
                        try db.run("""
                            INSERT INTO attachments(id, template_task_id, sha256, file_name, mime, size, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """, [.text(attachment.id), .text(task.id), .text(attachment.sha256), .text(attachment.fileName), .text(attachment.mime), .int(Int64(attachment.size)), .text(Self.encodeActor(actor)), .int(nowMS)])
                    }
                }
                _ = saved
                _ = existing
                report.templates += 1
            }
            publish(project: nil, tasks: imported.map(\.newID), kinds: ["project", "task", "template"])
            return report
        }
    }

    func hasBlob(_ sha: String, imported: Set<String>) throws -> Bool {
        if imported.contains(sha) { return true }
        return try db.first("SELECT sha256 FROM blobs WHERE sha256 = ?", [.text(sha)]) != nil
    }

    /// Blob files of the import that match their name's hash, stored here.
    func storeImportedBlobs(_ source: ImportSource) throws -> Set<String> {
        guard let folder = source.attachmentsFolder,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var stored: Set<String> = []
        for name in names where !name.hasPrefix(".") {
            let file = folder.appending(path: name)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), isDirectory.boolValue {
                // attachments/<2 hex>/<sha256>, as in the attachments folder itself.
                for inner in (try? FileManager.default.contentsOfDirectory(atPath: file.path)) ?? [] {
                    if let data = FileManager.default.contents(atPath: file.appending(path: inner).path) { stored.insert(try storeBlob(data)) }
                }
                continue
            }
            guard let data = FileManager.default.contents(atPath: file.path) else { continue }
            stored.insert(try storeBlob(data))
        }
        return stored
    }
}
