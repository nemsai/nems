import SwiftUI
import NemsProtocol

/// New project: empty or from a template, with the template's fill-ins, the workspace it
/// belongs to and its key, and what it will create.
struct NewProjectSheet: View {
    let request: TasksModel.NewProjectRequest
    @State private var tasks = TasksModel.shared
    @State private var templateID: String?
    @State private var values: [String: String] = [:]
    @State private var workspaceID: UUID?
    @State private var key = ""
    @State private var keyEdited = false
    @State private var error: String?
    @State private var isCreating = false
    @State private var didAppear = false

    private var template: TaskTemplate? { tasks.templates.first { $0.id == templateID } }
    private var name: String { values["name"] ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("New project").font(.system(size: 17, weight: .semibold))
                Text("Start empty or from a template.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
            cards
            fields
                .padding(.top, 4)
            preview
            if let error {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.alertText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { tasks.newProject = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Create Project") { create() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isCreating || !TaskKey.isValidProjectKey(key))
            }
            .padding(.top, 2)
        }
        .padding(20)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            guard !didAppear else { return }
            didAppear = true
            let taken = Set(tasks.projects.compactMap(\.workspaceID))
            if let id = request.workspaceID, !taken.contains(id.uuidString) {
                workspaceID = id
                if let workspace = AppModel.shared.state.workspaces.first(where: { $0.id == id }) { values["name"] = workspace.name }
            }
            Task { await tasks.reloadTemplates() }
        }
        .task(id: name) {
            guard !keyEdited else { return }
            try? await Task.sleep(for: .milliseconds(200))
            let base = name.trimmingCharacters(in: .whitespaces)
            guard !base.isEmpty else { key = ""; return }
            if case .key(let suggested)? = try? await tasks.call(.suggestKey(name: template?.keyHint.flatMap { $0.isEmpty ? nil : $0 } ?? base)) {
                if !keyEdited { key = suggested }
            }
        }
    }

    // MARK: Template cards

    private var cards: some View {
        let grid = LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            card(id: nil, title: "Blank", subtitle: "No tasks", detail: nil)
            ForEach(tasks.templates) { template in
                let links = template.links.count
                card(id: template.id, title: template.name, subtitle: template.description.isEmpty ? nil : template.description,
                     detail: "\(template.tasks.count) task\(template.tasks.count == 1 ? "" : "s")\(links > 0 ? " · \(links) link\(links == 1 ? "" : "s")" : "")")
            }
        }
        // Many templates scroll; a few take only the room they need.
        return Group {
            if tasks.templates.count > 5 {
                ScrollView { grid.padding(1) }.frame(height: 220)
            } else {
                grid
            }
        }
    }

    private func card(id: String?, title: String, subtitle: String?, detail: String?) -> some View {
        let selected = templateID == id
        return Button {
            templateID = id
            error = nil
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                    if let subtitle {
                        Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    if let detail {
                        Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Theme.accent : Theme.textSecondary.opacity(0.5))
            }
            // Every card the same size (room for title, description and count), so Blank
            // and the templates line up.
            .frame(maxWidth: .infinity, minHeight: 50, maxHeight: 50, alignment: .topLeading)
            .padding(10)
            .background(selected ? Theme.accentSoft : Theme.paneBackground, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Theme.accentBorder : Theme.border))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Fields

    private var variableList: [TemplateVariable] {
        var list = [TemplateVariable(name: "name", label: "Name")]
        guard let template else { return list }
        for name in template.usedVariableNames where name != "name" {
            list.append(template.variables.first { $0.name == name } ?? TemplateVariable(name: name))
        }
        for variable in template.variables where !list.contains(where: { $0.name == variable.name }) { list.append(variable) }
        return list
    }

    private var fields: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            ForEach(variableList, id: \.name) { variable in
                GridRow {
                    label(variable.name == "name" ? "Name" : variable.label ?? variable.name)
                    TextField(variable.defaultValue ?? (variable.name == "name" ? "Minilytics" : ""), text: Binding(
                        get: { values[variable.name] ?? "" },
                        set: { values[variable.name] = $0; error = nil }
                    ))
                    .textFieldStyle(.roundedBorder)
                }
            }
            GridRow {
                label("Workspace")
                Picker("Workspace", selection: $workspaceID) {
                    Text("None").tag(UUID?.none)
                    let taken = Set(tasks.projects.compactMap(\.workspaceID))
                    ForEach(AppModel.shared.state.workspaces) { workspace in
                        let hasProject = taken.contains(workspace.id.uuidString)
                        Label {
                            Text(hasProject ? "\(workspace.name) (has a project)" : workspace.name)
                        } icon: {
                            Theme.swatch(AppModel.shared.color(for: workspace))
                        }
                        .tag(UUID?.some(workspace.id))
                        .selectionDisabled(hasProject)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            GridRow {
                label("Key")
                HStack(spacing: 8) {
                    TextField("KEY", text: Binding(
                        get: { key },
                        set: { key = String($0.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(6)); keyEdited = true; error = nil }
                    ))
                    .font(.system(size: 13, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    if !key.isEmpty {
                        Text(TaskKey.isValidProjectKey(key) ? "→ tasks become \(key)-1, \(key)-2…" : "2–6 letters or digits, starting with a letter")
                            .font(.system(size: 11))
                            .foregroundStyle(TaskKey.isValidProjectKey(key) ? Theme.textSecondary : Theme.alertText)
                    }
                }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Theme.textSecondary)
            .gridColumnAlignment(.trailing)
            .frame(minWidth: 70, alignment: .trailing)
    }

    // MARK: Preview

    private var preview: some View {
        Group {
            if let template {
                let ready = template.tasks.filter { task in !template.links.contains { $0.blocked == task.id } }
                let first = ready.first.map { TaskTemplate.fill($0.title, with: filledValues) }
                (Text("Creates \(template.tasks.count) task\(template.tasks.count == 1 ? "" : "s"). ").fontWeight(.semibold)
                    + Text(template.tasks.isEmpty ? "" : "\(ready.count) \(ready.count == 1 ? "is" : "are") ready right away\(first.map { " (\($0)\(ready.count > 1 ? ", …" : ""))" } ?? "")\(ready.count < template.tasks.count ? "; the rest unlock as their blockers finish." : ".")"))
            } else {
                Text("Creates an empty project. Add tasks from the Tasks panel or the board.")
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Theme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 8))
    }

    private var filledValues: [String: String] {
        var filled: [String: String] = [:]
        for variable in variableList {
            let value = values[variable.name]?.trimmingCharacters(in: .whitespaces) ?? ""
            filled[variable.name] = value.isEmpty ? variable.defaultValue ?? "{{\(variable.name)}}" : value
        }
        return filled
    }

    private func create() {
        isCreating = true
        error = nil
        var variables: [String: String] = [:]
        for (name, value) in values where name != "name" && !value.trimmingCharacters(in: .whitespaces).isEmpty {
            variables[name] = value
        }
        let operation = TasksOperation.createProject(
            name: name, key: key.isEmpty ? nil : key, workspaceID: workspaceID?.uuidString,
            templateID: templateID, variables: variables.isEmpty ? nil : variables
        )
        Task {
            defer { isCreating = false }
            do {
                _ = try await tasks.call(operation)
                await tasks.reloadProjects()
                tasks.newProject = nil
            } catch let failure as TaskError {
                error = failure.message
            } catch {
                self.error = "\(error)"
            }
        }
    }
}
