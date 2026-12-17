import SwiftUI
import NemsProtocol

extension TaskEpic {
    static let icon = "rectangle.stack"

    /// "4 of 9 done", or the status once it's closed.
    var progressLabel: String {
        if status == .canceled { return "Canceled" }
        if counts.total == 0 { return "No tasks yet" }
        return "\(counts.done) of \(counts.total) done"
    }
}

/// The epic a task is in, on its card; a click opens the epic.
struct EpicChip: View {
    let task: TaskSummary

    var body: some View {
        if let id = task.epicID, let name = task.epicName {
            Button {
                TasksModel.shared.openEpicID = id
            } label: {
                TaskChip(icon: TaskEpic.icon, text: name, style: .epic)
            }
            .buttonStyle(.plain)
            .help("In the epic \(name). Click to open it.")
        }
    }
}

/// Puts a task in an epic, takes it out, or makes a new epic for it.
struct TaskEpicMenu: View {
    let task: TaskSummary
    @Environment(\.undoManager) private var undoManager
    @State private var naming = false
    @State private var newName = ""

    var body: some View {
        let epics = TasksModel.shared.epics(of: task.projectID, openOnly: true)
        Menu {
            ForEach(epics) { epic in
                Button {
                    TasksModel.shared.setEpic(task.id, to: epic.id, from: task.epicID, undo: undoManager)
                } label: {
                    Label(epic.name, systemImage: task.epicID == epic.id ? "checkmark" : "")
                }
            }
            if !epics.isEmpty { Divider() }
            Button("New Epic…") {
                newName = ""
                naming = true
            }
            if let id = task.epicID {
                Divider()
                Button("Open \(task.epicName ?? "Epic")") { TasksModel.shared.openEpicID = id }
                Button("Remove from Epic") {
                    TasksModel.shared.setEpic(task.id, to: nil, from: id, undo: undoManager)
                }
            }
        } label: {
            if let name = task.epicName {
                TaskChip(icon: TaskEpic.icon, text: name, style: .epic)
            } else {
                TaskChip(icon: TaskEpic.icon, text: "Epic", style: .plain)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help(task.epicName.map { "In the epic \($0)" } ?? "Put this task in an epic")
        .alert("New Epic", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Create") {
                let name = newName.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return }
                Task { await TasksModel.shared.moveToNewEpic(task, name: name, undo: undoManager) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("An epic groups tasks of a project, like a feature or a release.")
        }
    }
}

/// The board's and the panel's epic filter: all tasks, tasks in no epic, or one epic's.
/// `selection` is nil, "none" or an epic id.
struct EpicFilterMenu: View {
    let projectID: String
    @Binding var selection: String?
    var compact = false

    var body: some View {
        let epics = TasksModel.shared.epics(of: projectID)
        let open = epics.filter { $0.status == .open }
        let closed = epics.filter { $0.status != .open }
        Menu {
            Button {
                selection = nil
            } label: {
                Label("All Tasks", systemImage: selection == nil ? "checkmark" : "")
            }
            Button {
                selection = "none"
            } label: {
                Label("Not in an Epic", systemImage: selection == "none" ? "checkmark" : "")
            }
            if !open.isEmpty { Divider() }
            ForEach(open) { epic in item(epic) }
            if !closed.isEmpty {
                Menu("Closed Epics") {
                    ForEach(closed) { epic in item(epic) }
                }
            }
            if let id = selection, id != "none" {
                Divider()
                Button("Open Epic") { TasksModel.shared.openEpicID = id }
            }
        } label: {
            Label(title(epics), systemImage: TaskEpic.icon)
                .lineLimit(1)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(TaskOutlineButtonStyle())
        .fixedSize()
        .help("Show one epic's tasks")
        // An epic that's gone: back to all tasks.
        .onChange(of: epics.map(\.id)) { _, ids in
            if let id = selection, id != "none", !ids.contains(id) { selection = nil }
        }
    }

    private func item(_ epic: TaskEpic) -> some View {
        Button {
            selection = epic.id
        } label: {
            Label("\(epic.name)  \(epic.progressLabel)", systemImage: selection == epic.id ? "checkmark" : "")
        }
    }

    private func title(_ epics: [TaskEpic]) -> String {
        switch selection {
        case nil: compact ? "Epics" : "All epics"
        case "none": "No epic"
        case let id?: epics.first { $0.id == id }?.name ?? "Epic"
        }
    }
}

/// A thin bar: done tasks over all of them.
struct EpicProgressBar: View {
    let epic: TaskEpic
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.chip)
                Capsule()
                    .fill(epic.status == .canceled ? Theme.idle : Theme.done)
                    .frame(width: geometry.size.width * epic.progress)
            }
        }
        .frame(height: height)
    }
}

/// An epic, in the drawer: its name, description, progress and tasks, with a field to
/// add one and a button to hand the open ones to an agent.
struct EpicDrawer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @State private var tasks = TasksModel.shared
    let epicID: String

    @State private var name = ""
    @State private var description = ""
    @State private var newTitle = ""
    @State private var confirmsDelete = false
    @FocusState private var nameFocused: Bool
    @FocusState private var descriptionFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let epic = tasks.epic(epicID) {
                header(epic)
                Divider().overlay(Theme.hairline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        TextField("Epic name", text: $name)
                            .textFieldStyle(.plain)
                            .font(.system(size: 20, weight: .semibold))
                            .focused($nameFocused)
                            .onSubmit { saveName(epic) }
                        progress(epic)
                        descriptionField(epic)
                        taskList(epic)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                .onAppear {
                    name = epic.name
                    description = epic.description
                }
                .onChange(of: epic.name) { _, new in if !nameFocused { name = new } }
                .onChange(of: epic.description) { _, new in if !descriptionFocused { description = new } }
                .onChange(of: nameFocused) { _, focused in if !focused { saveName(epic) } }
                .onChange(of: descriptionFocused) { _, focused in if !focused { saveDescription(epic) } }
                .onDisappear { saveDescription(epic) }
                .confirmationDialog("Delete the epic \(epic.name)?", isPresented: $confirmsDelete) {
                    Button("Delete Epic", role: .destructive) { tasks.deleteEpic(epic.id) }
                } message: {
                    Text("Its \(epic.counts.total) task\(epic.counts.total == 1 ? "" : "s") stay in the project, in no epic.")
                }
            } else {
                VStack(spacing: 10) {
                    Text("This epic is gone.").foregroundStyle(Theme.textSecondary)
                    Button("Close") { tasks.openEpicID = nil }.buttonStyle(TaskOutlineButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.paneBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
        .shadow(color: .black.opacity(0.12), radius: 18, x: -4, y: 0)
        .onExitCommand { tasks.openEpicID = nil }
        .background(OutsideClickWatcher { tasks.openEpicID = nil })
    }

    // MARK: - Header

    private func header(_ epic: TaskEpic) -> some View {
        let open = tasks.tasks(inEpic: epic.id).filter { $0.status == .todo }
        return HStack(spacing: 8) {
            TaskChip(icon: TaskEpic.icon, text: "Epic", style: .epic)
            Text(tasks.project(epic.projectID)?.key ?? "")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
            statusMenu(epic)
            Spacer(minLength: 6)
            if !open.isEmpty {
                Button {
                    tasks.workOnTaskIDs = open.map(\.id)
                } label: {
                    HStack(spacing: 6) {
                        AgentBadge(agent: workAgent(epic), size: 14)
                        Text(open.count == 1 ? "Work on it" : "Work on all \(open.count)")
                    }
                }
                .buttonStyle(TaskOutlineButtonStyle())
                .help("Hand the epic's \(open.count) to-do task\(open.count == 1 ? "" : "s") to an agent, blockers first")
            }
            Menu {
                Button("Copy Name") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(epic.name, forType: .string)
                }
                Divider()
                Button("Delete Epic…", role: .destructive) { confirmsDelete = true }
            } label: {
                Image(systemName: "ellipsis").frame(width: 26, height: 26)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(TaskOutlineButtonStyle())
            .fixedSize()
            Button { tasks.openEpicID = nil } label: {
                Image(systemName: "xmark").frame(width: 26, height: 26)
            }
            .buttonStyle(TaskOutlineButtonStyle())
            .keyboardShortcut(.cancelAction)
            .help("Close (Esc)")
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private func statusMenu(_ epic: TaskEpic) -> some View {
        Menu {
            ForEach(EpicStatus.allCases, id: \.self) { status in
                Button {
                    tasks.updateEpic(epic.id, status: status)
                } label: {
                    Label(status.label, systemImage: epic.status == status ? "checkmark" : "")
                }
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(epic.status == .done || epic.isComplete ? Theme.done : epic.status == .canceled ? Theme.idle : Theme.working)
                    .frame(width: 7, height: 7)
                Text(epic.status.label).font(.system(size: 12))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help("Open, done or canceled. Its progress counts its tasks either way.")
    }

    private func workAgent(_ epic: TaskEpic) -> String {
        let workspace = tasks.project(epic.projectID)?.workspaceID
            .flatMap(UUID.init(uuidString:))
            .flatMap { id in model.state.workspaces.first { $0.id == id } } ?? model.selectedWorkspace
        return model.workAgent(for: workspace)
    }

    // MARK: - Body

    private func progress(_ epic: TaskEpic) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            EpicProgressBar(epic: epic)
            HStack(spacing: 10) {
                Text(epic.progressLabel)
                if epic.counts.inProgress > 0 { Text("\(epic.counts.inProgress) in progress") }
                if epic.counts.ready > 0 { Text("\(epic.counts.ready) ready") }
                if epic.counts.blocked > 0 { Text("\(epic.counts.blocked) blocked").foregroundStyle(TaskColors.blockedText) }
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.textSecondary)
        }
    }

    private func descriptionField(_ epic: TaskEpic) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Description").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            TextField("What this epic is for, and when it's done.", text: $description, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(2...12)
                .focused($descriptionFocused)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).strokeBorder(descriptionFocused ? Color.accentColor.opacity(0.6) : Theme.border))
        }
    }

    private func taskList(_ epic: TaskEpic) -> some View {
        let all = tasks.tasks(inEpic: epic.id)
        let open = all.filter { $0.status.isOpen }
        let closed = all.filter { !$0.status.isOpen }
        return VStack(alignment: .leading, spacing: 6) {
            Text("Tasks").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            VStack(spacing: 0) {
                ForEach(open + closed) { task in
                    EpicTaskRow(task: task)
                    Divider().overlay(Theme.hairline)
                }
                HStack(spacing: 8) {
                    Image(systemName: "plus").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    TextField("Add a task to this epic", text: $newTitle)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .onSubmit { addTask(epic) }
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.windowBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
        }
    }

    // MARK: - Saving

    private func saveName(_ epic: TaskEpic) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            name = epic.name
            return
        }
        guard trimmed != epic.name else { return }
        tasks.updateEpic(epic.id, name: trimmed)
    }

    private func saveDescription(_ epic: TaskEpic) {
        guard description != epic.description else { return }
        tasks.updateEpic(epic.id, description: description)
    }

    private func addTask(_ epic: TaskEpic) {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        newTitle = ""
        Task {
            guard let task = await tasks.createTask(in: epic.projectID, title: title, undo: undoManager) else { return }
            await tasks.perform(.setEpic(task: task.id, epic: epic.id))
        }
    }
}

/// A task in the epic drawer's list; a click opens it.
private struct EpicTaskRow: View {
    let task: TaskSummary
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            TaskStatusRing(status: task.status, size: 12)
            Text(task.key)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
            Text(task.title)
                .font(.system(size: 13))
                .lineLimit(1)
                .strikethrough(task.status == .canceled)
                .foregroundStyle(task.status.isOpen ? Theme.textPrimary : Theme.textSecondary)
            Spacer(minLength: 6)
            if task.isBlocked, let first = task.blockedBy.first {
                TaskChip(icon: "lock", text: "Blocked by \(first.key)", style: .blocked)
            } else if task.isReady {
                Text("Ready").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(hovered ? Theme.hoverRow : .clear)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture { TasksModel.shared.openTaskID = task.id }
        .contextMenu { TaskContextMenu(task: task) }
    }
}
