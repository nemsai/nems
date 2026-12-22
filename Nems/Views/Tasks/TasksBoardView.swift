import SwiftUI
import NemsProtocol

/// A Tasks tab: one project's board or list. Blocked cards are dimmed and say what
/// blocks them; dragging a card sets its status and place in one write.
struct TasksBoardView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openSettings) private var openSettings
    @State private var tasks = TasksModel.shared
    let pane: Pane
    let workspace: Workspace
    let tab: TerminalTab

    @State private var filter = TaskFilter()
    @State private var showsFilter = false
    @State private var editingProject: TaskProject?
    @State private var confirmsDelete = false
    @AppStorage("nems.tasks.listGroupsByEpic") private var groupsByEpic = false
    @State private var namesEpic = false
    @State private var newEpicName = ""

    private var project: TaskProject? {
        tasks.project(pane.tasksBoard?.projectID) ?? tasks.project(forWorkspace: workspace.id) ?? tasks.projects.first
    }

    private var isList: Bool { pane.tasksBoard?.isList == true }

    var body: some View {
        VStack(spacing: 0) {
            if let project {
                header(project)
                Divider().overlay(Theme.hairline)
                TaskApprovalBanners()
                if isList {
                    TasksListView(tasks: filter.apply(tasks.tasks(of: project.id), hideCanceled: true),
                                  epics: tasks.epics(of: project.id), groupsByEpic: groupsByEpic && filter.epic == nil)
                } else {
                    board(project)
                }
            } else {
                empty
            }
        }
        .background(Theme.windowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
        .sheet(item: $editingProject) { ProjectSettingsSheet(project: $0) }
        .alert("New Epic", isPresented: $namesEpic) {
            TextField("Name", text: $newEpicName)
            Button("Create") {
                let name = newEpicName.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, let project else { return }
                Task {
                    if let epic = await tasks.createEpic(in: project.id, name: name) { tasks.openEpicID = epic.id }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("An epic groups tasks of \(project?.name ?? "the project"), like a feature or a release.")
        }
        // Descriptions are searched on the server (full text); key and title right here.
        .task(id: "\(filter.text)|\(project?.id ?? "")|\(tasks.revision)") {
            let text = filter.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, let project else {
                filter.descriptionMatches = []
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled,
                  case .tasks(let found, _)? = try? await tasks.call(.listTasks(TaskQuery(projectID: project.id, text: text, limit: 500))) else { return }
            filter.descriptionMatches = Set(found.map(\.id))
        }
        .confirmationDialog("Delete the project \(project?.name ?? "")?", isPresented: $confirmsDelete) {
            Button("Delete Project", role: .destructive) {
                guard let project else { return }
                Task { await tasks.perform(.deleteProject(id: project.id)) }
            }
        } message: {
            Text("Its \(project.map { $0.counts.open + $0.counts.done + $0.counts.canceled } ?? 0) tasks go with it. They are kept for 30 days, then removed.")
        }
    }

    // MARK: - Header

    private func header(_ project: TaskProject) -> some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(tasks.projects) { other in
                    Button("\(other.name)  \(other.key)") { model.setBoard(pane.id, projectID: other.id) }
                }
                Divider()
                Button("Rename \(project.name)…") { editingProject = project }
                Button("New Project…") { tasks.newProject = TasksModel.NewProjectRequest(workspaceID: nil) }
            } label: {
                HStack(spacing: 8) {
                    ProjectBadge(project: project, size: 22)
                    Text(project.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            Text("\(project.counts.open) open · \(project.counts.ready) ready · \(project.counts.blocked) blocked")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 8)
            TaskSearchField(text: $filter.text, paneID: pane.id)
            if !tasks.epics(of: project.id).isEmpty {
                EpicFilterMenu(projectID: project.id, selection: $filter.epic)
            }
            BoardListSwitch(isList: Binding(get: { isList }, set: { model.setBoardList(pane.id, $0) }))
            Button {
                showsFilter.toggle()
            } label: {
                Label(filter.isActive ? "Filter · \(filter.count)" : "Filter", systemImage: "line.3.horizontal.decrease")
            }
            .buttonStyle(TaskOutlineButtonStyle())
            .popover(isPresented: $showsFilter, arrowEdge: .bottom) { TaskFilterPopover(filter: $filter) }
            Button {
                Task {
                    if let task = await tasks.createTask(in: project.id, title: "New task", undo: undoManager) {
                        tasks.openTaskID = task.id
                    }
                }
            } label: {
                Label("New task", systemImage: "plus")
            }
            .buttonStyle(TaskOutlineButtonStyle(isProminent: true))
            .help("New task (⌥⌘N)")
            Menu {
                Button("Export…") { tasks.exportRequest = TasksModel.ExportRequest(projectID: project.id) }
                Button("Import…") { tasks.chooseImport() }
                Button("Templates…") { openSettings() }
                Button("Project Settings…") { editingProject = project }
                if isList, !tasks.epics(of: project.id).isEmpty {
                    Toggle("Group by Epic", isOn: $groupsByEpic)
                }
                Button("New Epic…") { newEpicName = ""; namesEpic = true }
                Divider()
                Button("Delete Project…", role: .destructive) { confirmsDelete = true }
            } label: {
                Image(systemName: "ellipsis").frame(width: 26, height: 26)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(TaskOutlineButtonStyle())
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
    }

    // MARK: - Board

    private func board(_ project: TaskProject) -> some View {
        let all = filter.apply(tasks.tasks(of: project.id), hideCanceled: false)
        var statuses: [TaskStatus] = [.todo, .inProgress, .inReview, .done]
        if filter.statuses.contains(.canceled) { statuses.append(.canceled) }
        if !filter.statuses.isEmpty { statuses = statuses.filter { filter.statuses.contains($0) } }
        return ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(statuses) { status in
                    BoardColumn(status: status, tasks: all.filter { $0.status == status }, projectID: project.id)
                }
            }
            .padding(12)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "checklist").font(.system(size: 28)).foregroundStyle(Theme.textSecondary)
            Text("No projects yet").font(.system(size: 14, weight: .semibold))
            Text("A project holds tasks with what blocks what. Agents in your panes can read and update them.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            Button("New Project…") { tasks.newProject = TasksModel.NewProjectRequest(workspaceID: workspace.id) }
                .buttonStyle(TaskOutlineButtonStyle(isProminent: true))
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What the board and list show: statuses, ready or blocked only, and words.
struct TaskFilter: Equatable {
    var statuses: Set<TaskStatus> = []
    var readyOnly = false
    var blockedOnly = false
    /// The header's search: words or a key.
    var text = ""
    /// Tasks whose description matches too, from the server's full-text search.
    var descriptionMatches: Set<String> = []
    /// One epic's tasks (its id), tasks in no epic ("none"), or all (nil).
    var epic: String?

    /// The Filter button's choices (the search has its own field).
    var isActive: Bool { !statuses.isEmpty || readyOnly || blockedOnly }
    var count: Int { statuses.count + (readyOnly ? 1 : 0) + (blockedOnly ? 1 : 0) }

    func apply(_ tasks: [TaskSummary], hideCanceled: Bool) -> [TaskSummary] {
        let words = text.lowercased().split(separator: " ")
        return tasks.filter { task in
            if !statuses.isEmpty, !statuses.contains(task.status) { return false }
            if statuses.isEmpty, hideCanceled, task.status == .canceled { return false }
            if readyOnly, !task.isReady { return false }
            if blockedOnly, !task.isBlocked { return false }
            if let epic, task.epicID != (epic == "none" ? nil : epic) { return false }
            if !words.isEmpty, !descriptionMatches.contains(task.id) {
                let haystack = "\(task.key) \(task.title)".lowercased()
                if !words.allSatisfy({ haystack.contains($0) }) { return false }
            }
            return true
        }
    }
}

private struct TaskFilterPopover: View {
    @Binding var filter: TaskFilter

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Status").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            ForEach(TaskStatus.allCases) { status in
                Toggle(isOn: Binding(
                    get: { filter.statuses.contains(status) },
                    set: { on in if on { filter.statuses.insert(status) } else { filter.statuses.remove(status) } }
                )) {
                    HStack(spacing: 6) {
                        TaskStatusRing(status: status, size: 11)
                        Text(status.label)
                    }
                }
            }
            Divider()
            Toggle("Only ready", isOn: $filter.readyOnly)
            Toggle("Only blocked", isOn: $filter.blockedOnly)
            HStack {
                Spacer()
                Button("Clear") {
                    filter.statuses = []
                    filter.readyOnly = false
                    filter.blockedOnly = false
                }
                .disabled(!filter.isActive)
            }
        }
        .toggleStyle(.checkbox)
        .padding(14)
        .frame(width: 230)
    }
}

/// One status column: its cards in order; drop a card on another to put it before it,
/// or on the column to put it at the end.
private struct BoardColumn: View {
    @Environment(\.undoManager) private var undoManager
    let status: TaskStatus
    let tasks: [TaskSummary]
    let projectID: String
    @State private var showsAll = false
    @State private var isTargeted = false
    @State private var adding = false
    @State private var newTitle = ""
    @FocusState private var addFocused: Bool

    /// Done shows the first few, then "+ N more".
    private var shown: [TaskSummary] {
        status == .done && !showsAll ? Array(tasks.prefix(3)) : tasks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                TaskStatusRing(status: status, size: 13)
                Text(status.label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                Text("\(tasks.count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.textSecondary)
                Spacer()
                if status == .inReview, !tasks.isEmpty {
                    Button {
                        TasksModel.shared.setStatus(of: tasks, to: .done, undo: undoManager)
                    } label: {
                        Label("All done", systemImage: "checkmark")
                            .labelStyle(.titleAndIcon)
                            .imageScale(.small)
                    }
                    .buttonStyle(TaskOutlineButtonStyle(isCompact: true))
                    .help(tasks.count == 1 ? "Mark this task done" : "Mark all \(tasks.count) tasks in review done")
                }
                Button {
                    adding = true
                    addFocused = true
                } label: {
                    Image(systemName: "plus").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .help("Add a task to \(status.label)")
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if adding {
                        TextField("Title, then ↵", text: $newTitle)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .padding(10)
                            .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accentBorder))
                            .focused($addFocused)
                            .onSubmit(add)
                            .onExitCommand { adding = false; newTitle = "" }
                    }
                    ForEach(shown) { task in
                        BoardCard(task: task)
                            .dropDestination(for: String.self) { items, _ in
                                drop(items, before: task)
                            }
                    }
                    if status == .done && tasks.count > 3 {
                        Button(showsAll ? "Show fewer" : "+ \(tasks.count - 3) more") { showsAll.toggle() }
                            .buttonStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 6)
                    }
                    Color.clear.frame(height: 40)
                }
            }
            .scrollIndicators(.never)
        }
        .padding(8)
        .frame(width: 270)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(isTargeted ? Theme.accentSoft : Theme.chip.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
        .dropDestination(for: String.self) { items, _ in
            drop(items, before: nil)
        } isTargeted: { isTargeted = $0 }
    }

    private func add() {
        let title = newTitle
        newTitle = ""
        adding = false
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        Task { _ = await TasksModel.shared.createTask(in: projectID, title: title, status: status == .todo ? nil : status, undo: undoManager) }
    }

    /// Moves the dropped card before `target`, or to the end of the column.
    private func drop(_ items: [String], before target: TaskSummary?) -> Bool {
        guard let id = items.compactMap(TaskDragPayload.taskID).first, let task = TasksModel.shared.summary(id) else { return false }
        if target?.id == id { return false }
        let others = tasks.filter { $0.id != id }
        let index = target.flatMap { t in others.firstIndex { $0.id == t.id } } ?? others.count
        let before = index > 0 ? others[index - 1].id : nil
        let after = index < others.count ? others[index].id : nil
        if task.status == status, before == nil && after == nil { return false }
        TasksModel.shared.move(task, between: before, and: after, status: task.status == status ? nil : status, undo: undoManager)
        return true
    }
}

/// A card: ring and key, title, chips. Blocked cards are dimmed.
private struct BoardCard: View {
    let task: TaskSummary
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TaskStatusRing(status: task.status, size: 12)
                Text(task.key)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
            }
            Text(task.title)
                .font(.system(size: 13))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(3)
                .strikethrough(task.status == .canceled)
                .frame(maxWidth: .infinity, alignment: .leading)
            TaskChips(task: task)
        }
        .padding(10)
        .background(task.status == .inProgress ? TaskColors.progressSoft : task.isBlocked ? Theme.paneBackground.opacity(0.6) : Theme.paneBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isHovered ? Theme.accentBorder : TaskColors.cardBorder(task)))
        .overlay(alignment: .bottomTrailing) {
            if isHovered {
                TaskHoverAction(task: task).padding(6)
            }
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .opacity(task.isBlocked ? 0.8 : 1)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { TasksModel.shared.openTaskID = task.id }
        .taskDraggable(task)
        .contextMenu { TaskContextMenu(task: task) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// The list: one row per task, sortable; arrows move, Space opens, ⌘⌫ deletes.
private struct TasksListView: View {
    @Environment(\.undoManager) private var undoManager
    let tasks: [TaskSummary]
    var epics: [TaskEpic] = []
    /// Sections per epic, in the epics' order, then tasks in no epic.
    var groupsByEpic = false
    @State private var selection: Set<String> = []
    @FocusState private var isFocused: Bool
    @State private var lastDelete = Date.distantPast
    @State private var sortOrder = [KeyPathComparator(\TaskSummary.sortKey)]

    private var sorted: [TaskSummary] {
        let sorted = tasks.sorted(using: sortOrder)
        guard groupsByEpic else { return sorted }
        return groups(sorted).flatMap(\.tasks)
    }

    struct Group: Identifiable {
        let id: String
        let name: String
        let tasks: [TaskSummary]
    }

    private func groups(_ sorted: [TaskSummary]) -> [Group] {
        var groups = epics.compactMap { epic -> Group? in
            let inEpic = sorted.filter { $0.epicID == epic.id }
            return inEpic.isEmpty ? nil : Group(id: epic.id, name: "\(epic.name) · \(epic.progressLabel)", tasks: inEpic)
        }
        let known = Set(epics.map(\.id))
        let loose = sorted.filter { $0.epicID.map { !known.contains($0) } ?? true }
        if !loose.isEmpty { groups.append(Group(id: "none", name: "Not in an epic", tasks: loose)) }
        return groups
    }

    private func deleteSelection() {
        let doomed = selection
        // One key press can reach both the delete command and the key handler: once only.
        guard !doomed.isEmpty, Date().timeIntervalSince(lastDelete) > 0.3 else { return }
        lastDelete = Date()
        // The row after the last deleted one stays selected, to keep deleting down the list.
        let order = sorted.map(\.id)
        let next = order.lastIndex { doomed.contains($0) }.flatMap { index in order[(index + 1)...].first { !doomed.contains($0) } }
        selection = next.map { [$0] } ?? []
        Task { for id in doomed { await TasksModel.shared.delete(id, undo: undoManager) } }
    }

    var body: some View {
        Table(of: TaskSummary.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Key", value: \.number) { task in
                TaskListCell(text: task.key, color: Theme.textSecondary, monospaced: true)
            }
            .width(min: 60, ideal: 80, max: 110)
            TableColumn("Title", value: \.title) { task in
                HStack(spacing: 6) {
                    TaskStatusRing(status: task.status, size: 11)
                    Text(task.title).lineLimit(1)
                }
                .opacity(task.isBlocked ? 0.8 : 1)
            }
            .width(min: 200, ideal: 380)
            TableColumn("Status", value: \.statusOrder) { task in
                TaskListCell(text: task.isBlocked ? "Blocked" : task.isReady ? "Ready" : task.status.label,
                             color: task.isBlocked ? TaskColors.blockedText : TaskColors.color(task.status))
            }
            .width(min: 80, ideal: 100, max: 130)
            TableColumn("Epic", value: \.epicText) { task in
                TaskListCell(text: task.epicName ?? "", color: TaskColors.epicText)
            }
            .width(min: 60, ideal: 120)
            TableColumn("Blocked by", value: \.blockedByText) { task in
                TaskListCell(text: task.blockedByText, color: Theme.textSecondary, monospaced: true)
            }
            .width(min: 80, ideal: 120)
            TableColumn("Updated", value: \.updatedAt) { task in
                TaskListCell(text: task.updatedAt.taskTimeLabel, color: Theme.textSecondary)
            }
            .width(min: 60, ideal: 80, max: 110)
        } rows: {
            if groupsByEpic {
                ForEach(groups(tasks.sorted(using: sortOrder))) { group in
                    Section {
                        ForEach(group.tasks) { TableRow($0) }
                    } header: {
                        Text(group.name)
                    }
                }
            } else {
                ForEach(sorted) { TableRow($0) }
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if ids.count > 1 {
                // Several selected: hand them all to one agent.
                let chosen = tasks.filter { ids.contains($0.id) && $0.status.isOpen }
                Button("Work on \(chosen.count) Tasks…") { TasksModel.shared.workOnTaskIDs = chosen.map(\.id) }
                    .disabled(chosen.isEmpty)
                Divider()
                Button("Delete \(ids.count) Tasks", role: .destructive) {
                    let doomed = ids
                    Task { for id in doomed { await TasksModel.shared.delete(id, undo: undoManager) } }
                }
            } else if let id = ids.first, let task = tasks.first(where: { $0.id == id }) {
                TaskContextMenu(task: task)
            }
        } primaryAction: { ids in
            TasksModel.shared.openTaskID = ids.first
        }
        .onKeyPress(.space) {
            guard selection.count == 1, let id = selection.first else { return .ignored }
            TasksModel.shared.openTaskID = id
            return .handled
        }
        // Delete, ⌫ or ⌘⌫ deletes the selected tasks (⌘Z brings them back).
        .onDeleteCommand(perform: deleteSelection)
        .onKeyPress(keys: [.delete, .deleteForward], phases: .down) { _ in
            guard !selection.isEmpty else { return .ignored }
            deleteSelection()
            return .handled
        }
        .focused($isFocused)
        // Picking a row takes the keyboard from the quick add field, so keys reach the list.
        .onChange(of: selection) { _, picked in if !picked.isEmpty { isFocused = true } }
        .scrollContentBackground(.hidden)
    }
}

/// A list cell's text: its own color, but white on a selected row like the rest.
private struct TaskListCell: View {
    @Environment(\.backgroundProminence) private var prominence
    let text: String
    let color: Color
    var monospaced = false

    var body: some View {
        Text(text)
            .font(monospaced ? .system(size: 11, design: .monospaced) : .body)
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(color))
            .lineLimit(1)
    }
}

extension TaskSummary {
    /// To do, In progress, In review, Done, Canceled.
    var statusOrder: Int { TaskStatus.allCases.firstIndex(of: status) ?? 0 }
    var blockedByText: String { blockedBy.map(\.key).joined(separator: " ") }
    var epicText: String { epicName ?? "" }
}

/// Rename a project, change its key, or link it to a workspace.
struct ProjectSettingsSheet: View {
    let project: TaskProject
    @FocusState private var nameFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var key = ""
    @State private var workspaceID: String?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Project Settings").font(.system(size: 15, weight: .semibold))
            Form {
                TextField("Name", text: $name)
                    .focused($nameFocused)
                TextField("Key", text: $key)
                    .font(.system(size: 13, design: .monospaced))
                Picker("Workspace", selection: $workspaceID) {
                    Text("None").tag(String?.none)
                    ForEach(model.state.workspaces) { workspace in
                        Text(workspace.name).tag(Optional(workspace.id.uuidString))
                    }
                }
            }
            .formStyle(.columns)
            Text("Changing the key renames tasks (\(key.uppercased().isEmpty ? project.key : key.uppercased())-1…); the old keys keep working.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            if let problem {
                Text(problem).font(.system(size: 12)).foregroundStyle(Theme.alertText)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            name = project.name
            key = project.key
            workspaceID = project.workspaceID
            nameFocused = true
        }
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            problem = "The project needs a name."
            return
        }
        Task {
            do {
                _ = try await TasksModel.shared.call(.updateProject(id: project.id, name: name, key: key.uppercased(), workspaceID: .some(workspaceID)))
                dismiss()
            } catch let error as TaskError {
                problem = error.message
            } catch {
                problem = "\(error)"
            }
        }
    }
}

/// The board's search: filters the board and the list as you type. ⌘F puts the cursor
/// here when the board is the focused pane; Esc clears it.
private struct TaskSearchField: View {
    @Binding var text: String
    let paneID: UUID
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            TextField("Search tasks", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isFocused)
                .onExitCommand {
                    text = ""
                    isFocused = false
                }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Clear the search")
            }
        }
        .padding(.horizontal, 8)
        .frame(width: 200, height: 26)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isFocused ? Theme.accentBorder : Theme.border))
        .onReceive(NotificationCenter.default.publisher(for: .nemsFocusTaskSearch)) { note in
            if note.object as? UUID == paneID { isFocused = true }
        }
        .help("Search by key, title or description (⌘F)")
    }
}

extension Notification.Name {
    /// Puts the cursor in a board's search field; the object is the board's pane id.
    static let nemsFocusTaskSearch = Notification.Name("nems.tasks.focusSearch")
}
