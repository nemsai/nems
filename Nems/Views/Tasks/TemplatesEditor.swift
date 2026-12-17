import SwiftUI
import AppKit
import UniformTypeIdentifiers
import NemsProtocol

/// Settings › Tasks › Templates: the list on the left, the selected template on the
/// right as an outline, where a task indented under another waits for it.
struct TemplatesEditor: View {
    @State private var tasks = TasksModel.shared
    @State private var selectedID: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                List(selection: $selectedID) {
                    ForEach(tasks.templates) { template in
                        Text(template.name).lineLimit(1).tag(template.id)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        newTemplate()
                    } label: {
                        Label("New template", systemImage: "plus")
                    }
                    Button("Import .nemstemplate…") { tasks.chooseImport(templatesOnly: true) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .padding(12)
            }
            .frame(width: 160)
            .background(Theme.sidebarTint)
            Divider()
            Group {
                if let id = selectedID, let template = tasks.templates.first(where: { $0.id == id }) {
                    TemplateDetail(template: template)
                        .id(id)
                } else {
                    VStack(spacing: 8) {
                        Text(tasks.templates.isEmpty ? "No templates yet" : "Choose a template")
                            .font(.system(size: 13, weight: .medium))
                        Text("A template is the tasks every new project of a kind needs, in their order. Creating a project from it fills in names and links.")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 280)
                        if tasks.templates.isEmpty {
                            Button("New template") { newTemplate() }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if selectedID == nil { selectedID = tasks.templates.first?.id }
            Task { await tasks.reloadTemplates() }
        }
    }

    private func newTemplate() {
        let template = TaskTemplate(id: ULID.make(), name: "New template", tasks: [TemplateTask(id: ULID.make(), title: "First task", sortKey: "")])
        Task {
            if case .template(let saved)? = await tasks.perform(.saveTemplate(template)) {
                await tasks.reloadTemplates()
                selectedID = saved.id
            }
        }
    }
}

/// One row of the outline: a template task and how far it is indented.
private struct OutlineRow: Identifiable, Equatable {
    var id: String
    var title: String
    var description: String
    var depth: Int
    var attachments: [TaskAttachment]
    /// The epic it goes in, by name ({{variables}} work): made with the project.
    var epic = ""
    /// Blockers besides the row it's indented under (kept from links made elsewhere).
    var otherBlockers: [String]
}

private struct TemplateDetail: View {
    let template: TaskTemplate
    @State private var name = ""
    @State private var summary = ""
    @State private var rows: [OutlineRow] = []
    @State private var variables: [TemplateVariable] = []
    @State private var expanded: String?
    @State private var edits = 0
    @State private var loaded = false
    @State private var confirmDelete = false
    @FocusState private var focused: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField("Name", text: $name)
                        .textFieldStyle(.plain)
                        .font(.system(size: 17, weight: .semibold))
                        .onChange(of: name) { changed() }
                    Spacer()
                    Button("Share…") { share() }
                        .buttonStyle(TaskOutlineButtonStyle())
                    Menu {
                        Button("Delete Template…", role: .destructive) { confirmDelete = true }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
                TextField("What it's for", text: $summary, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1...4)
                    .onChange(of: summary) { changed() }
                variableHint

                VStack(alignment: .leading, spacing: 0) {
                    ForEach($rows) { $row in
                        rowView($row)
                    }
                    Button {
                        addRow(after: rows.last?.id)
                    } label: {
                        Label("Add a task · Tab to indent under the one it waits for", systemImage: "plus")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))

                Text("Each task can also carry a description, checklist and attachments, copied into every new project. Click a task's arrow to edit them.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !variableNames.isEmpty {
                    variablesEditor
                }
            }
            .padding(16)
        }
        .onAppear(perform: load)
        .task(id: edits) {
            guard edits > 0 else { return }
            try? await Task.sleep(for: .milliseconds(700))
            await save()
        }
        .confirmationDialog("Delete the template “\(template.name)”?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                Task {
                    await TasksModel.shared.perform(.deleteTemplate(id: template.id))
                    await TasksModel.shared.reloadTemplates()
                }
            }
        } message: {
            Text("Projects already made from it keep their tasks.")
        }
    }

    // MARK: Rows

    @ViewBuilder private func rowView(_ row: Binding<OutlineRow>) -> some View {
        let current = row.wrappedValue
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    expanded = expanded == current.id ? nil : current.id
                } label: {
                    Image(systemName: expanded == current.id ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
                .help("Description and attachments")
                if current.depth > 0 {
                    Text("↑")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary.opacity(0.7))
                        .padding(.leading, CGFloat(current.depth - 1) * 20)
                        .help("Waits for the task it's indented under")
                }
                TaskStatusRing(status: .todo, size: 12)
                TextField("Task", text: row.title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($focused, equals: current.id)
                    .onChange(of: current.title) { changed() }
                    .onSubmit { addRow(after: current.id) }
                    .onKeyPress(.tab, phases: .down) { press in
                        indent(current.id, by: press.modifiers.contains(.shift) ? -1 : 1)
                        return .handled
                    }
                    .onKeyPress(.delete, phases: .down) { _ in
                        guard current.title.isEmpty, rows.count > 1 else { return .ignored }
                        remove(current.id)
                        return .handled
                    }
                if !current.attachments.isEmpty {
                    TaskChip(icon: "paperclip", text: "\(current.attachments.count)")
                }
                if let after = afterLabel(current) {
                    Text("after \(after)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contextMenu {
                Button("Indent") { indent(current.id, by: 1) }
                Button("Outdent") { indent(current.id, by: -1) }.disabled(current.depth == 0)
                Divider()
                Button("Delete Task", role: .destructive) { remove(current.id) }.disabled(rows.count <= 1)
            }
            if expanded == current.id {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Description (Markdown, checklists with - [ ])", text: row.description, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .lineLimit(3...10)
                        .onChange(of: current.description) { changed() }
                    HStack(spacing: 6) {
                        Image(systemName: TaskEpic.icon).font(.system(size: 11)).foregroundStyle(TaskColors.epicText)
                        TextField("Epic (optional, like Launch or {{name}} v1)", text: row.epic)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                            .onChange(of: current.epic) { changed() }
                    }
                    HStack(spacing: 6) {
                        ForEach(current.attachments) { attachment in
                            HStack(spacing: 4) {
                                Image(systemName: attachment.isImage ? "photo" : "doc")
                                Text(attachment.fileName).lineLimit(1)
                                Button {
                                    row.wrappedValue.attachments.removeAll { $0.id == attachment.id }
                                    changed()
                                } label: {
                                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                                }
                                .buttonStyle(.plain)
                                .help("Remove")
                            }
                            .font(.system(size: 11))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 5))
                        }
                        Button("Attach…") { attach(to: current.id) }
                            .controlSize(.small)
                    }
                }
                .padding(.leading, 32 + CGFloat(current.depth) * 20)
                .padding(.trailing, 12)
                .padding(.bottom, 10)
            }
            Divider().opacity(0.5)
        }
    }

    /// "repo" for "Create the repo and CI": the words that name it.
    static func shortName(_ title: String) -> String {
        let skip: Set<String> = ["the", "a", "an", "create", "set", "up", "build", "write", "design", "make", "add"]
        let trailing: Set<String> = ["and", "with", "for", "to", "of", "the", "a", "on", "in"]
        var words = title.split(separator: " ").map(String.init)
        while let first = words.first, skip.contains(first.lowercased()), words.count > 1 { words.removeFirst() }
        var picked = Array(words.prefix(2))
        while let last = picked.last, trailing.contains(last.lowercased()), picked.count > 1 { picked.removeLast() }
        guard var text = picked.first.map({ _ in picked.joined(separator: " ") }) else { return title }
        if let first = text.first, first.isUppercase, picked.first?.dropFirst().allSatisfy({ $0.isLowercase }) == true {
            text = text.prefix(1).lowercased() + text.dropFirst()
        }
        return text
    }

    private func parent(of index: Int) -> OutlineRow? {
        let depth = rows[index].depth
        guard depth > 0 else { return nil }
        return rows[..<index].last { $0.depth == depth - 1 }
    }

    private func afterLabel(_ row: OutlineRow) -> String? {
        guard let index = rows.firstIndex(where: { $0.id == row.id }) else { return nil }
        let blockers = ([parent(of: index)?.id].compactMap { $0 } + row.otherBlockers)
        let names = blockers.compactMap { id in rows.first { $0.id == id }.map { Self.shortName($0.title) } }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    private func indent(_ id: String, by delta: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let maximum = index == 0 ? 0 : rows[index - 1].depth + 1
        let depth = min(max(rows[index].depth + delta, 0), maximum)
        guard depth != rows[index].depth else { return }
        let change = depth - rows[index].depth
        rows[index].depth = depth
        // Its children move with it.
        var next = index + 1
        while next < rows.count, rows[next].depth > rows[index].depth - change {
            rows[next].depth = max(0, rows[next].depth + change)
            next += 1
        }
        rows[index].otherBlockers.removeAll { $0 == parent(of: index)?.id }
        changed()
    }

    private func addRow(after id: String?) {
        let index = id.flatMap { id in rows.firstIndex { $0.id == id } }
        let row = OutlineRow(id: ULID.make(), title: "", description: "", depth: index.map { rows[$0].depth } ?? 0, attachments: [], otherBlockers: [])
        if let index { rows.insert(row, at: index + 1) } else { rows.append(row) }
        focused = row.id
    }

    private func remove(_ id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let depth = rows[index].depth
        rows.remove(at: index)
        // Its children move up a level.
        var next = index
        while next < rows.count, rows[next].depth > depth {
            rows[next].depth -= 1
            next += 1
        }
        for i in rows.indices { rows[i].otherBlockers.removeAll { $0 == id } }
        if index > 0 { focused = rows[index - 1].id }
        changed()
    }

    // MARK: Variables

    private var variableNames: [String] {
        currentTemplate.usedVariableNames.filter { $0 != "name" }
    }

    private var variableHint: some View {
        let names = ["name"] + variableNames
        return (names.map { Text("{{\($0)}}").font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.textTertiary) }
            .enumerated()
            .reduce(Text("")) { result, item in
                result + (item.offset == 0 ? Text("") : item.offset == names.count - 1 ? Text(" and ") : Text(", ")) + item.element
            } + Text(names.count == 1 ? " is filled in when you create a project." : " are filled in when you create a project."))
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
    }

    private var variablesEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("VARIABLES")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            ForEach(variableNames, id: \.self) { name in
                HStack(spacing: 8) {
                    Text("{{\(name)}}")
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 110, alignment: .leading)
                    TextField("Label", text: variableBinding(name, \.label))
                        .textFieldStyle(.roundedBorder)
                    TextField("Default", text: variableBinding(name, \.defaultValue))
                        .textFieldStyle(.roundedBorder)
                }
                .font(.system(size: 12))
            }
        }
    }

    private func variableBinding(_ name: String, _ key: WritableKeyPath<TemplateVariable, String?>) -> Binding<String> {
        Binding(
            get: { variables.first { $0.name == name }?[keyPath: key] ?? "" },
            set: { value in
                if let index = variables.firstIndex(where: { $0.name == name }) {
                    variables[index][keyPath: key] = value.isEmpty ? nil : value
                } else {
                    var variable = TemplateVariable(name: name)
                    variable[keyPath: key] = value.isEmpty ? nil : value
                    variables.append(variable)
                }
                changed()
            }
        )
    }

    // MARK: Loading and saving

    private func load() {
        guard !loaded else { return }
        loaded = true
        name = template.name
        summary = template.description
        variables = template.variables
        var depth: [String: Int] = [:]
        var result: [OutlineRow] = []
        for task in template.tasks {
            let blockers = template.links.filter { $0.blocked == task.id }.map(\.blocker)
            // Indented under its nearest blocker above it, if it waits on one.
            let above = result.last { row in blockers.contains(row.id) }
            var row = OutlineRow(id: task.id, title: task.title, description: task.description, depth: 0, attachments: task.attachments, epic: task.epic ?? "", otherBlockers: [])
            if let above {
                row.depth = (depth[above.id] ?? 0) + 1
                // Rows between can't be deeper than the parent allows; keep it under its parent.
                if let previous = result.last, row.depth > previous.depth + 1 { row.depth = previous.depth + 1 }
            }
            depth[row.id] = row.depth
            result.append(row)
            // The parent is the nearest row above at depth - 1; every other blocker is kept.
            let index = result.count - 1
            let parentID = row.depth > 0 ? result[..<index].last { $0.depth == row.depth - 1 }?.id : nil
            result[index].otherBlockers = blockers.filter { $0 != parentID }
        }
        rows = result
    }

    private var currentTemplate: TaskTemplate {
        var links: [TemplateLink] = []
        for (index, row) in rows.enumerated() {
            if let parent = parent(of: index) { links.append(TemplateLink(blocker: parent.id, blocked: row.id)) }
            for other in row.otherBlockers where rows.contains(where: { $0.id == other }) {
                links.append(TemplateLink(blocker: other, blocked: row.id))
            }
        }
        let tasks = rows.filter { !$0.title.trimmingCharacters(in: .whitespaces).isEmpty }.map {
            TemplateTask(id: $0.id, title: $0.title, description: $0.description, sortKey: "", attachments: $0.attachments,
                         epic: $0.epic.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0.epic.trimmingCharacters(in: .whitespaces))
        }
        let ids = Set(tasks.map(\.id))
        return TaskTemplate(
            id: template.id, name: name.trimmingCharacters(in: .whitespaces).isEmpty ? template.name : name,
            description: summary, keyHint: template.keyHint, variables: variables, tasks: tasks,
            links: links.filter { ids.contains($0.blocker) && ids.contains($0.blocked) },
            createdAt: template.createdAt, updatedAt: template.updatedAt
        )
    }

    private func changed() {
        guard loaded else { return }
        edits += 1
    }

    @discardableResult
    private func save() async -> Bool {
        guard case .template(let saved)? = await TasksModel.shared.perform(.saveTemplate(currentTemplate)) else { return false }
        // Keep the rows as typed; take the variables the store detected.
        let known = Set(variables.map(\.name))
        variables += saved.variables.filter { !known.contains($0.name) }
        return true
    }

    private func attach(to rowID: String) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task {
            // The template task has to exist before a file can go on it.
            guard await save() else { return }
            for url in urls {
                guard let data = await TasksBackground.read(url) else { continue }
                if case .attachment(let attachment, _, _)? = await TasksModel.shared.perform(.addAttachment(task: nil, templateTask: rowID, fileName: url.lastPathComponent, data: data)),
                   let index = rows.firstIndex(where: { $0.id == rowID }) {
                    rows[index].attachments.append(attachment)
                }
            }
            await save()
        }
    }

    private func share() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(currentTemplate.name).nemstemplate"
        panel.allowedContentTypes = [UTType(filenameExtension: "nemstemplate") ?? .zip]
        panel.message = "Share the template as a file others can import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            await save()
            if case .exported(let path)? = await TasksModel.shared.perform(.export(TaskExportOptions(format: .archive, scope: .template(template.id), destination: url.path))) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
    }
}
