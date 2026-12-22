import SwiftUI
import UniformTypeIdentifiers
import NemsProtocol

/// The Tasks panel beside a tab's panes: the workspace's project, grouped by what can
/// happen next. "Ready" means nothing is blocking it.
struct TasksPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @State private var tasks = TasksModel.shared
    let workspace: Workspace
    let tab: TerminalTab

    /// A project picked in the switcher, instead of the workspace's.
    @State private var pickedProjectID: String?
    @State private var showsDone = false
    /// The epic filter: nil all, "none", or an epic id.
    @State private var epicFilter: String?

    private var project: TaskProject? {
        tasks.project(pickedProjectID) ?? tasks.project(forWorkspace: workspace.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.hairline)
            if let project {
                TaskApprovalBanners()
                QuickAddField(projectID: project.id, epicID: epicFilter == "none" ? nil : epicFilter)
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                groups(project)
            } else {
                TaskApprovalBanners()
                emptyState
            }
        }
        .background(Theme.paneBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
        .onChange(of: workspace.id) { pickedProjectID = nil }
        .onChange(of: project?.id) { epicFilter = nil }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("Tasks")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            ProjectSwitcher(selected: project, workspace: workspace) { pickedProjectID = $0 }
            if let project, !tasks.epics(of: project.id).isEmpty {
                EpicFilterMenu(projectID: project.id, selection: $epicFilter, compact: true)
            }
            Spacer(minLength: 4)
            Button { model.openTasksBoard(projectID: project?.id) } label: {
                Label("Open board", systemImage: "rectangle.split.3x1")
            }
                .buttonStyle(TaskOutlineButtonStyle())
                .disabled(tasks.projects.isEmpty)
                .help("Open this project's board in a tab (⌥⌘T)")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    // MARK: - Groups

    private func groups(_ project: TaskProject) -> some View {
        let all = tasks.tasks(of: project.id).filter { task in
            guard let epicFilter else { return true }
            return task.epicID == (epicFilter == "none" ? nil : epicFilter)
        }
        let inProgress = all.filter { $0.status == .inProgress }
        let ready = all.filter(\.isReady)
        let blocked = all.filter { $0.isBlocked && $0.status == .todo }
        let inReview = all.filter { $0.status == .inReview }
        let done = all.filter { $0.status == .done }.sorted { $0.statusChangedAt > $1.statusChangedAt }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if all.filter({ $0.status != .canceled }).isEmpty {
                    Text("No tasks yet. Type a title above and press ↵.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 14)
                        .padding(.top, 14)
                }
                group("In progress", inProgress)
                group("Ready", ready, note: "nothing blocking")
                group("Blocked", blocked)
                group("In review", inReview)
                if !done.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.15)) { showsDone.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(showsDone ? 90 : 0))
                            Text("Done · \(done.count)")
                                .font(.system(size: 12))
                        }
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showsDone {
                        ForEach(done) { TaskPanelRow(task: $0) }
                    }
                }
            }
            .padding(.bottom, 12)
        }
        .scrollIndicators(.automatic)
    }

    @ViewBuilder
    private func group(_ title: String, _ items: [TaskSummary], note: String? = nil) -> some View {
        if !items.isEmpty {
            HStack(spacing: 6) {
                Text(title.uppercased())
                    .font(.system(size: 11, weight: .semibold))
                    .kerning(0.4)
                    .foregroundStyle(Theme.textSecondary)
                Text("\(items.count)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                if title == "Ready", items.count > 1 {
                    Button {
                        TasksModel.shared.workOnTaskIDs = items.map(\.id)
                    } label: {
                        Label("Work on all", systemImage: "play.fill")
                            .font(.system(size: 11, weight: .medium))
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accentText)
                    .help("Give all \(items.count) ready tasks to one agent, one at a time")
                } else if title == "In review" {
                    Button {
                        TasksModel.shared.setStatus(of: items, to: .done, undo: undoManager)
                    } label: {
                        Label("All done", systemImage: "checkmark")
                            .labelStyle(.titleAndIcon)
                            .imageScale(.small)
                    }
                    .buttonStyle(TaskOutlineButtonStyle(isCompact: true))
                    .help(items.count == 1 ? "Mark this task done" : "Mark all \(items.count) tasks in review done")
                } else if let note {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 4)
            ForEach(items) { TaskPanelRow(task: $0) }
        }
    }

    // MARK: - Empty

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "checklist")
                .font(.system(size: 26))
                .foregroundStyle(Theme.textSecondary)
            Text("No project for \(workspace.name)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text("A project keeps this workspace's tasks, with what blocks what. Agents in your panes can read and update them.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Create a project for this workspace") {
                tasks.newProject = TasksModel.NewProjectRequest(workspaceID: workspace.id)
            }
            .buttonStyle(TaskOutlineButtonStyle(isProminent: true))
            let unlinked = tasks.projects.filter { $0.workspaceID == nil }
            if !unlinked.isEmpty {
                Menu {
                    ForEach(unlinked) { project in
                        Button("\(project.name) (\(project.key))") { link(project) }
                    }
                } label: {
                    Text("Link an existing project")
                }
                .menuStyle(.button)
                .buttonStyle(TaskOutlineButtonStyle())
                .fixedSize()
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func link(_ project: TaskProject) {
        Task { await tasks.perform(.updateProject(id: project.id, name: nil, key: nil, workspaceID: .some(workspace.id.uuidString))) }
    }
}

/// "Nems ▾": the project shown, other projects, and New project.
struct ProjectSwitcher: View {
    @State private var tasks = TasksModel.shared
    let selected: TaskProject?
    let workspace: Workspace?
    let onPick: (String) -> Void
    @State private var editingProject: TaskProject?

    var body: some View {
        Menu {
            ForEach(tasks.projects) { project in
                Button {
                    onPick(project.id)
                } label: {
                    if project.id == selected?.id {
                        Label("\(project.name)  \(project.key)", systemImage: "checkmark")
                    } else {
                        Text("\(project.name)  \(project.key)")
                    }
                }
            }
            if !tasks.projects.isEmpty { Divider() }
            if let selected {
                Button("Rename \(selected.name)…") { editingProject = selected }
            }
            Button("New Project…") {
                tasks.newProject = TasksModel.NewProjectRequest(workspaceID: workspace.flatMap { tasks.project(forWorkspace: $0.id) == nil ? $0.id : nil })
            }
            if let selected, let workspace, selected.workspaceID != workspace.id.uuidString, tasks.project(forWorkspace: workspace.id) == nil {
                Button("Link \(selected.name) to \(workspace.name)") {
                    Task { await tasks.perform(.updateProject(id: selected.id, name: nil, key: nil, workspaceID: .some(workspace.id.uuidString))) }
                }
            }
            Button("Import Tasks…") { tasks.chooseImport() }
        } label: {
            HStack(spacing: 3) {
                Text(selected?.name ?? "No project")
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.textSecondary)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help("Switch or rename the project")
        .sheet(item: $editingProject) { ProjectSettingsSheet(project: $0) }
    }
}

/// "Add a task, press ↵": ↵ adds it at the end of To do; ⌘↵ adds it and opens it.
struct QuickAddField: View {
    @Environment(\.undoManager) private var undoManager
    let projectID: String
    /// New tasks go in this epic (the panel's epic filter).
    var epicID: String? = nil
    @State private var title = ""
    /// Images pasted or dropped: attached to the task, and shown in its description.
    @State private var images: [PastedImage] = []
    @State private var pasteMonitor: Any?
    @State private var isDropTarget = false
    @FocusState private var isFocused: Bool

    struct PastedImage: Identifiable {
        let id = UUID()
        let data: Data
        let name: String
        let preview: NSImage?
    }

    var body: some View {
        // A long title wraps and the field grows down (up to 8 lines), so all of it shows.
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "plus")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
            TextField(images.isEmpty ? "Add a task, press ↵" : "Name the task, press ↵", text: $title, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...8)
                .focused($isFocused)
                .onSubmit { add(open: NSEvent.modifierFlags.contains(.command)) }
            ForEach(images) { image in
                thumbnail(image)
            }
            if images.isEmpty {
                Text("⌥⌘N")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minHeight: 32)
        .background(isDropTarget ? Theme.accentSoft : Theme.chromeBackground, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isFocused || isDropTarget ? Theme.accentBorder : Theme.border))
        .onReceive(NotificationCenter.default.publisher(for: .nemsFocusTaskQuickAdd)) { _ in isFocused = true }
        .onChange(of: isFocused) { _, focused in focused ? startPasteMonitor() : stopPasteMonitor() }
        .onDisappear(perform: stopPasteMonitor)
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTarget) { providers in
            drop(providers)
            return true
        }
    }

    private func thumbnail(_ image: PastedImage) -> some View {
        Button {
            images.removeAll { $0.id == image.id }
        } label: {
            Group {
                if let preview = image.preview {
                    Image(nsImage: preview).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo").font(.system(size: 10))
                }
            }
            .frame(width: 22, height: 22)
            .background(Theme.chip)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.border))
        }
        .buttonStyle(.plain)
        .help("\(image.name) · click to remove")
        // Laid out one text line tall (drawn at full size), centered on the first line,
        // so a pasted image doesn't make the field taller.
        .frame(width: 22, height: 16)
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
    }

    // MARK: Paste and drop

    /// ⌘V with an image (and no text) on the clipboard adds the image; text pastes as usual.
    private func startPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v" else { return event }
            let found = Self.images(on: .general)
            guard !found.isEmpty else { return event }
            images.append(contentsOf: found)
            return nil
        }
    }

    private func stopPasteMonitor() {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        pasteMonitor = nil
    }

    /// Image files, or image data (a screenshot) when there's no text to paste instead.
    static func images(on pasteboard: NSPasteboard) -> [PastedImage] {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let files = urls.compactMap(image(file:))
        if !files.isEmpty { return files }
        if pasteboard.string(forType: .string) != nil { return [] }
        guard let picture = NSImage(pasteboard: pasteboard), let png = pngData(picture) else { return [] }
        return [PastedImage(data: png, name: "image-\(UUID().uuidString.prefix(8)).png", preview: picture)]
    }

    private static func image(file url: URL) -> PastedImage? {
        guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
              let data = try? Data(contentsOf: url) else { return nil }
        return PastedImage(data: data, name: url.lastPathComponent, preview: NSImage(data: data))
    }

    private static func pngData(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }

    private func drop(_ providers: [NSItemProvider]) {
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, let image = Self.image(file: url) else { return }
                    Task { @MainActor in images.append(image) }
                }
            } else if provider.canLoadObject(ofClass: NSImage.self) {
                _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
                    guard let picture = object as? NSImage, let png = Self.pngData(picture) else { return }
                    let image = PastedImage(data: png, name: "image-\(UUID().uuidString.prefix(8)).png", preview: picture)
                    Task { @MainActor in images.append(image) }
                }
            }
        }
        isFocused = true
    }

    // MARK: Adding

    private func add(open: Bool) {
        // A title is one line, even when a paste brought line breaks.
        var text = title.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let pasted = images
        if text.isEmpty {
            guard !pasted.isEmpty else { return }
            text = pasted.count == 1 ? "Screenshot" : "Screenshots"
        }
        title = ""
        images = []
        Task {
            let tasks = TasksModel.shared
            guard let task = await tasks.createTask(in: projectID, title: text, undo: undoManager) else { return }
            if let epicID { await tasks.perform(.setEpic(task: task.id, epic: epicID)) }
            if !pasted.isEmpty {
                var links: [String] = []
                for image in pasted {
                    if let id = await tasks.attach(data: image.data, named: image.name, to: task.id) {
                        links.append("![](nems-attachment://\(id))")
                    }
                }
                if !links.isEmpty { await tasks.setDescription(task.id, to: links.joined(separator: "\n\n") + "\n") }
            }
            if open { tasks.openTaskID = task.id }
        }
    }
}

extension Notification.Name {
    /// Puts the cursor in the Tasks panel's quick add field.
    static let nemsFocusTaskQuickAdd = Notification.Name("nems.tasks.focusQuickAdd")
}

/// One task in the panel: its bar, key, title and chips. Click opens it; drag it onto a
/// pane to work on it there.
struct TaskPanelRow: View {
    let task: TaskSummary
    @State private var isHovered = false

    /// The task open in the drawer: its card is outlined.
    private var isOpen: Bool { TasksModel.shared.openTaskID == task.id }

    var body: some View {
        // A card per task: its status color down the left edge, key over the title.
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TaskStatusRing(status: task.status, size: 11)
                Text(task.key)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
            }
            Text(task.title)
                .font(.system(size: 13))
                .foregroundStyle(task.isBlocked || task.status == .done ? Theme.textSecondary : Theme.textPrimary)
                .lineLimit(3)
                .strikethrough(task.status == .canceled)
                .frame(maxWidth: .infinity, alignment: .leading)
            TaskChips(task: task)
        }
        .padding(.leading, 13)
        .padding(.trailing, 10)
        .padding(.vertical, 9)
        .background(TaskColors.cardBackground(task, hovered: isHovered), in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(TaskColors.bar(task))
                .frame(width: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isOpen ? Theme.accentBorder : TaskColors.cardBorder(task), lineWidth: isOpen ? 1.5 : 1))
        .overlay(alignment: .bottomTrailing) {
            if isHovered {
                TaskHoverAction(task: task).padding(6)
            }
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .opacity(task.isBlocked ? 0.8 : 1)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { TasksModel.shared.openTaskID = task.id }
        .taskDraggable(task)
        .contextMenu { TaskContextMenu(task: task) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(task.key), \(task.title), \(task.isBlocked ? "blocked" : task.status.label)")
    }
}

/// Right-click on a task anywhere.
struct TaskContextMenu: View {
    let task: TaskSummary
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Button("Open") { TasksModel.shared.openTaskID = task.id }
        Button("Work on This…") { TasksModel.shared.workOnTaskID = task.id }
        let ready = TasksModel.shared.tasks(of: task.projectID).filter(\.isReady)
        if ready.count > 1 {
            Button("Work on All \(ready.count) Ready Tasks…") { TasksModel.shared.workOnTaskIDs = ready.map(\.id) }
        }
        Menu("Status") {
            ForEach(TaskStatus.allCases) { status in
                Button(status.label) { TasksModel.shared.setStatus(task.id, to: status, from: task.status, undo: undoManager) }
                    .disabled(status == task.status)
            }
        }
        let epics = TasksModel.shared.epics(of: task.projectID, openOnly: true)
        if !epics.isEmpty || task.epicID != nil {
            Menu("Epic") {
                ForEach(epics) { epic in
                    Button(epic.name) { TasksModel.shared.setEpic(task.id, to: epic.id, from: task.epicID, undo: undoManager) }
                        .disabled(epic.id == task.epicID)
                }
                if let id = task.epicID {
                    Divider()
                    Button("Open \(task.epicName ?? "Epic")") { TasksModel.shared.openEpicID = id }
                    Button("Remove from Epic") { TasksModel.shared.setEpic(task.id, to: nil, from: id, undo: undoManager) }
                }
            }
        }
        Divider()
        Button("Copy Key") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(task.key, forType: .string)
        }
        Divider()
        Button("Delete", role: .destructive) {
            Task { await TasksModel.shared.delete(task.id, undo: undoManager) }
        }
    }
}

/// "Claude Code wants to delete NEMS-19…": Allow / Don't Allow.
struct TaskApprovalBanners: View {
    @State private var tasks = TasksModel.shared

    var body: some View {
        ForEach(tasks.approvals) { approval in
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "trash")
                        .foregroundStyle(Theme.alert)
                    Text("**\(approval.actor.displayName)** wants to delete \(approval.what).")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Don't Allow") { tasks.answer(approval, approve: false) }
                        .buttonStyle(TaskOutlineButtonStyle())
                    Button("Delete") { tasks.answer(approval, approve: true) }
                        .buttonStyle(TaskOutlineButtonStyle(isProminent: true))
                }
            }
            .padding(10)
            .background(Theme.alertSoft, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.alertBorder))
            .padding(.horizontal, 10)
            .padding(.top, 10)
        }
    }
}
