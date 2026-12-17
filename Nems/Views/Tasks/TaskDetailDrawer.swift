import SwiftUI
import AppKit
import QuickLookUI
import UniformTypeIdentifiers
import NemsProtocol
import NemsAgents

/// A task, from the right over the board, the list or the panel: its text, links both
/// ways, attachments, and who changed what. Esc closes it.
struct TaskDetailDrawer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @State private var tasks = TasksModel.shared
    let taskID: String

    @State private var detail: TaskDetail?
    @State private var missing = false
    @State private var title = ""
    @State private var description = ""
    /// What the server has, so typing isn't overwritten by our own saves coming back.
    @State private var savedDescription = ""
    @State private var saveTask: Task<Void, Never>?
    /// Temporary files of pasted images → their attachments, once saved.
    @State private var pastedPaths: [String: String] = [:]
    @State private var comment = ""
    @State private var linking: LinkSide?
    @State private var isDropTarget = false
    @State private var editorID = UUID()
    @FocusState private var titleFocused: Bool

    enum LinkSide: String, Identifiable {
        case blockedBy, blocks
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let detail {
                header(detail)
                Divider().overlay(Theme.hairline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        titleField(detail)
                        descriptionEditor(detail)
                        links(detail)
                        attachments(detail)
                        activity(detail)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
            } else if missing {
                VStack(spacing: 10) {
                    Text("This task is gone.").foregroundStyle(Theme.textSecondary)
                    Button("Close") { close() }.buttonStyle(TaskOutlineButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.paneBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
        .shadow(color: .black.opacity(0.12), radius: 18, x: -4, y: 0)
        .onExitCommand { close() }
        // A click anywhere else in the window slides it away; the click still lands.
        .background(OutsideClickWatcher { close() })
        .task(id: tasks.revision) { await load() }
        .onDisappear { flushDescription() }
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            dropFiles(providers)
            return true
        }
        .sheet(item: $linking) { side in
            LinkTaskSheet(task: detail?.summary, side: side) { other in
                guard let detail else { return }
                Task {
                    if side == .blockedBy {
                        await tasks.link(blocker: other.id, blocked: detail.id, undo: undoManager)
                    } else {
                        await tasks.link(blocker: detail.id, blocked: other.id, undo: undoManager)
                    }
                }
            }
        }
    }

    // MARK: - Loading and saving

    private func load() async {
        do {
            guard case .task(let loaded?) = try await tasks.call(.getTask(taskID)) else { return }
            if loaded.summary.deletedAt != nil {
                missing = true
                return
            }
            let first = detail == nil
            // The description's images, decoded off the main thread before it draws them.
            await TaskImages.preload(loaded.attachments.filter(\.isImage).map { TasksModel.blobURL($0.sha256) })
            detail = loaded
            NoteMarkup.attachmentResolver = { id in
                guard let attachment = loaded.attachments.first(where: { $0.id == id }) else { return nil }
                return TasksModel.blobURL(attachment.sha256)
            }
            if first || !titleFocused { title = loaded.summary.title }
            // Someone else changed it (an agent): take theirs, unless we're mid-edit.
            if first || (loaded.description != savedDescription && saveTask == nil) {
                if !first, loaded.description != description { editorID = UUID() }
                description = loaded.description
            }
            savedDescription = loaded.description
            // Images pasted before they were linked as attachments: link them now.
            let repaired = Self.linkingTemporaryImages(in: description, to: loaded.attachments)
            if repaired != description, saveTask == nil {
                description = repaired
                editorID = UUID()
                await saveDescription(repaired)
            }
        } catch let error as TaskError where error.code == .notFound {
            missing = true
        } catch {}
    }

    /// `![](…/Nems Task Images/1A2B3C4D-image.png)` → `![](nems-attachment://<id>)` for the
    /// attachment with that file name.
    static func linkingTemporaryImages(in text: String, to attachments: [TaskAttachment]) -> String {
        guard text.contains("Nems Task Images/") || text.contains("NemsTaskImages/") else { return text }
        guard let pattern = try? NSRegularExpression(pattern: #"\(<?(/[^)\n>]*?(?:Nems Task Images|NemsTaskImages)/[0-9A-F]{8}-([^)\n>]+))>?\)"#) else { return text }
        let result = NSMutableString(string: text)
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
            let name = result.substring(with: match.range(at: 2))
            guard let attachment = attachments.first(where: { $0.fileName == name || $0.fileName.replacingOccurrences(of: " ", with: "-") == name }) else { continue }
            result.replaceCharacters(in: match.range, with: "(nems-attachment://\(attachment.id))")
        }
        return result as String
    }

    private func close() {
        flushDescription()
        tasks.openTaskID = nil
    }

    /// Saved 1 s after typing stops.
    private func descriptionChanged(_ text: String) {
        description = text
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await saveDescription(text)
        }
    }

    private func saveDescription(_ original: String) async {
        // Pasted images saved as attachments since: their links replace the temporary files.
        var text = original
        for (path, id) in pastedPaths { text = text.replacingOccurrences(of: path, with: "nems-attachment://\(id)") }
        if text != original, description == original {
            description = text
            editorID = UUID()
        }
        guard text != savedDescription else {
            saveTask = nil
            return
        }
        savedDescription = text
        await tasks.setDescription(taskID, to: text)
        saveTask = nil
    }

    private func flushDescription() {
        guard saveTask != nil else { return }
        saveTask?.cancel()
        let text = description
        Task { await saveDescription(text) }
    }

    // MARK: - Header

    private func header(_ detail: TaskDetail) -> some View {
        HStack(spacing: 8) {
            Text(detail.summary.key)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
                .textSelection(.enabled)
            TaskStatusMenu(task: detail.summary)
            TaskEpicMenu(task: tasks.summary(detail.id) ?? detail.summary)
            if detail.summary.isBlocked, let first = detail.summary.blockedBy.first {
                TaskChip(icon: "lock", text: "Blocked by \(first.key)", style: .blocked)
            }
            Spacer(minLength: 6)
            Button {
                tasks.workOnTaskID = detail.id
            } label: {
                HStack(spacing: 6) {
                    AgentBadge(agent: workAgent(detail), size: 14)
                    Text("Work on this")
                }
            }
            .buttonStyle(TaskOutlineButtonStyle())
            .help("Start \(AgentCatalog.canonicalID(workAgent(detail)).map(AgentCatalog.displayName(for:)) ?? workAgent(detail)) on this task")
            Menu {
                Button("Copy Link") { copy("nems://task/\(detail.summary.key)") }
                Button("Copy as Markdown") { copy(TasksModel.markdown(detail)) }
                Button("Duplicate") { duplicate(detail) }
                Divider()
                Button("Delete", role: .destructive) {
                    Task { await tasks.delete(detail.id, undo: undoManager) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 26, height: 26)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(TaskOutlineButtonStyle())
            .fixedSize()
            Button { close() } label: {
                Image(systemName: "xmark").frame(width: 26, height: 26)
            }
            .buttonStyle(TaskOutlineButtonStyle())
            .keyboardShortcut(.cancelAction)
            .help("Close (Esc)")
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    /// The agent "Work on this" starts: the project's workspace's default.
    private func workAgent(_ detail: TaskDetail) -> String {
        let workspace = tasks.project(detail.summary.projectID)?.workspaceID
            .flatMap(UUID.init(uuidString:))
            .flatMap { id in model.state.workspaces.first { $0.id == id } } ?? model.selectedWorkspace
        return model.workAgent(for: workspace)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func duplicate(_ detail: TaskDetail) {
        Task {
            if case .task(let copy?)? = await tasks.perform(.createTask(projectID: detail.summary.projectID, title: detail.summary.title, description: detail.description, status: nil, blocks: nil, blockedBy: detail.blockers.filter(\.status.isOpen).map(\.id), after: detail.id)) {
                tasks.openTaskID = copy.id
            }
        }
    }

    // MARK: - Title and description

    private func titleField(_ detail: TaskDetail) -> some View {
        TextField("Title", text: $title, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 20, weight: .bold))
            .foregroundStyle(Theme.textPrimary)
            .focused($titleFocused)
            .onSubmit { commitTitle(detail) }
            .onChange(of: titleFocused) { _, focused in if !focused { commitTitle(detail) } }
    }

    private func commitTitle(_ detail: TaskDetail) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            title = detail.summary.title
            return
        }
        tasks.setTitle(detail.id, to: trimmed, from: detail.summary.title, undo: undoManager)
    }

    private func descriptionEditor(_ detail: TaskDetail) -> some View {
        MarkdownNoteEditor(
            tabID: editorTab,
            baseFolder: TasksModel.blobURL("00").deletingLastPathComponent(),
            text: description,
            onChange: { descriptionChanged($0) },
            imageSaver: { data, name in pastedImage(data, name: name) }
        )
        .id(editorID)
        .frame(minHeight: 140, idealHeight: 220, maxHeight: 360)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline))
        .padding(.horizontal, -6)
        .overlay(alignment: .topLeading) {
            if description.isEmpty {
                Text("Add a description…")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
                    .allowsHitTesting(false)
            }
        }
    }

    /// One editor identity per task, so its checkbox requests reach only it.
    private var editorTab: UUID {
        UUID(uuidString: "00000000-0000-4000-8000-" + String(taskID.suffix(12)).padding(toLength: 12, withPad: "0", startingAt: 0).lowercased().map { $0.isHexDigit ? String($0) : "0" }.joined()) ?? UUID()
    }

    /// A pasted image: shown at once from a temporary file, then saved as an attachment,
    /// and its link in the text becomes `nems-attachment://<id>`.
    private func pastedImage(_ data: Data, name: String) -> String? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "NemsTaskImages", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safeName = name.replacingOccurrences(of: " ", with: "-")
        let file = folder.appending(path: "\(UUID().uuidString.prefix(8))-\(safeName)")
        guard (try? data.write(to: file)) != nil else { return nil }
        let id = taskID
        Task {
            guard let attachment = await tasks.attach(data: data, named: name, to: id) else { return }
            // Every save from now on links the attachment instead of the temporary file.
            pastedPaths[file.path] = attachment
            if description.contains(file.path) { await saveDescription(description) }
        }
        return file.path
    }

    // MARK: - Links

    private func links(_ detail: TaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            linkSection("Blocked by", detail.blockers, side: .blockedBy, detail: detail)
            linkSection("Blocks", detail.blocking, side: .blocks, detail: detail)
        }
    }

    private func linkSection(_ title: String, _ refs: [TaskRef], side: LinkSide, detail: TaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle(title)
                Spacer()
                Button {
                    linking = side
                } label: {
                    Label("Link task", systemImage: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                }
                .buttonStyle(.plain)
            }
            if refs.isEmpty {
                Text(side == .blockedBy ? "Nothing blocks this." : "Nothing waits on this.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
            ForEach(refs) { ref in
                LinkedTaskRow(ref: ref) {
                    Task {
                        if side == .blockedBy {
                            await tasks.unlink(blocker: ref.id, blocked: detail.id, undo: undoManager)
                        } else {
                            await tasks.unlink(blocker: detail.id, blocked: ref.id, undo: undoManager)
                        }
                    }
                }
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .kerning(0.4)
            .foregroundStyle(Theme.textSecondary)
    }

    // MARK: - Attachments

    private func attachments(_ detail: TaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Attachments · \(detail.attachments.count)")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 136, maximum: 160), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 10) {
                ForEach(detail.attachments) { attachment in
                    AttachmentCard(attachment: attachment) {
                        Task { await tasks.perform(.removeAttachment(id: attachment.id)) }
                    }
                }
                Button {
                    chooseFiles()
                } label: {
                    VStack(spacing: 4) {
                        Text("Drop files")
                        Text("or click to choose").font(.system(size: 10))
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 136, height: 108)
                    .background(isDropTarget ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isDropTarget ? Theme.accentBorder : Theme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await tasks.attach(urls, to: taskID) }
    }

    private func dropFiles(_ providers: [NSItemProvider]) {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in await TasksModel.shared.attach([url], to: taskID) }
            }
        }
    }

    // MARK: - Activity

    private func activity(_ detail: TaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Activity")
            HStack(spacing: 8) {
                TextField("Add a comment", text: $comment, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .lineLimit(1...6)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Theme.chromeBackground, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border))
                    .onSubmit(addComment)
                Button("Comment", action: addComment)
                    .buttonStyle(TaskOutlineButtonStyle())
                    .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ForEach(detail.activity) { entry in
                ActivityRow(entry: entry, task: detail)
            }
        }
    }

    private func addComment() {
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        comment = ""
        Task { await tasks.perform(.addComment(task: taskID, text: text)) }
    }
}

/// A linked task: ring, key, title, its status; × removes the link.
private struct LinkedTaskRow: View {
    let ref: TaskRef
    let onRemove: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            TaskStatusRing(status: ref.status, size: 12)
            Text(ref.key)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
            Text(ref.title)
                .font(.system(size: 13))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            Spacer()
            if isHovered {
                Button(action: onRemove) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .help("Remove this link")
            }
            Text(ref.status.label)
                .font(.system(size: 12))
                .foregroundStyle(ref.status == .inReview ? TaskColors.review : ref.status == .inProgress ? Theme.working : Theme.textSecondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { TasksModel.shared.openTaskID = ref.id }
    }
}

/// An attachment: a thumbnail for images, the type otherwise; size and who added it.
private struct AttachmentCard: View {
    let attachment: TaskAttachment
    let onRemove: () -> Void
    @State private var isHovered = false
    /// Loaded off the main thread.
    @State private var thumbnail: NSImage?
    @State private var namedURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The tile sets the size; the image fills it and is cut to it, whatever its shape.
            RoundedRectangle(cornerRadius: 5)
                .fill(Theme.chip)
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .overlay {
                    if attachment.isImage, let image = thumbnail {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Text((attachment.fileName as NSString).pathExtension.uppercased().prefix(4))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
            Text(attachment.fileName)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file)) · \(attachment.createdBy.kind == .user ? "you" : attachment.createdBy.displayName)")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
        .padding(6)
        .frame(width: 136, height: 108)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
        .overlay(alignment: .topTrailing) {
            if isHovered {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14))
                        .foregroundStyle(Theme.textSecondary, Theme.paneBackground)
                }
                .buttonStyle(.plain)
                .padding(3)
                .help("Remove the attachment")
            }
        }
        .onHover { isHovered = $0 }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { open() }
        .contextMenu {
            Button("Open") { open() }
            Button("Show in Finder") {
                if let url = TasksModel.namedCopy(of: attachment) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("nems-attachment://\(attachment.id)", forType: .string)
            }
            Divider()
            Button("Remove", role: .destructive, action: onRemove)
        }
        .draggable(namedURL ?? TasksModel.blobURL(attachment.sha256))
        .help("\(attachment.fileName) · double-click to open")
        .task(id: attachment.id) {
            let url = TasksModel.blobURL(attachment.sha256)
            if attachment.isImage {
                await TaskImages.preload([url])
                thumbnail = TaskImages.cached(url)
            }
            namedURL = await TasksBackground.namedCopy(attachment)
        }
    }

    private func open() {
        if let url = TasksModel.namedCopy(of: attachment) { NSWorkspace.shared.open(url) }
    }
}

/// One line of activity: who, what, when. Comments show their text; an agent's change
/// can be reverted.
private struct ActivityRow: View {
    let entry: TaskActivity
    let task: TaskDetail
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            icon.frame(width: 14, height: 16)
            VStack(alignment: .leading, spacing: 4) {
                (Text(entry.actor.displayName).fontWeight(.semibold) + Text(" ") + Text(entry.sentence))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if entry.action == "commented", let text = entry.details["text"] {
                    Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.chromeBackground, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            Spacer(minLength: 8)
            Text(entry.createdAt.taskTimeLabel)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .help(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
        }
        .contextMenu {
            if entry.actor.kind != .user, let revert = revertOperation {
                Button("Revert This Change") {
                    Task { await TasksModel.shared.perform(revert) }
                }
            }
        }
    }

    @ViewBuilder private var icon: some View {
        switch entry.actor.kind {
        case .agent, .mcp, .cli:
            Image(systemName: "star").font(.system(size: 11)).foregroundStyle(Theme.accent)
        default:
            Circle().fill(Theme.idle).frame(width: 9, height: 9).padding(.top, 3)
        }
    }

    /// The change that undoes this one, for an agent's status, title, or link.
    private var revertOperation: TasksOperation? {
        switch entry.action {
        case "status_changed":
            guard let from = entry.details["from"].flatMap(TaskStatus.init(rawValue:)) else { return nil }
            return .updateTask(id: task.id, title: nil, description: nil, status: from, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil)
        case "title_changed":
            guard let from = entry.details["from"] else { return nil }
            return .updateTask(id: task.id, title: from, description: nil, status: nil, sortKey: nil, moveBetween: nil, expectedUpdatedAt: nil)
        case "linked":
            guard let blocker = entry.details["blocker"], let blocked = entry.details["blocked"] else { return nil }
            return .unlink(blocker: blocker, blocked: blocked)
        case "unlinked":
            guard let blocker = entry.details["blocker"], let blocked = entry.details["blocked"] else { return nil }
            return .link(blocker: blocker, blocked: blocked)
        default:
            return nil
        }
    }
}

/// "Link task": search by key or title.
struct LinkTaskSheet: View {
    let task: TaskSummary?
    let side: TaskDetailDrawer.LinkSide
    let onPick: (TaskSummary) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [TaskSummary] = []
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(side == .blockedBy ? "\(task?.key ?? "This task") is blocked by…" : "\(task?.key ?? "This task") blocks…")
                .font(.system(size: 13, weight: .semibold))
            TextField("Search by key or title", text: $query)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if let first = results.first { pick(first) } }
            List(results, selection: $selection) { result in
                HStack(spacing: 8) {
                    TaskStatusRing(status: result.status, size: 12)
                    Text(result.key).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                    Text(result.title).lineLimit(1)
                }
                .tag(result.id)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { pick(result) }
            }
            .frame(minHeight: 220)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Link") {
                    if let id = selection, let result = results.first(where: { $0.id == id }) { pick(result) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
        }
        .padding(16)
        .frame(width: 440)
        .task(id: query) { await search() }
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        let tasks = TasksModel.shared
        if text.isEmpty {
            // The task's own project, open tasks first.
            results = tasks.tasks(of: task?.projectID).filter { $0.id != task?.id && $0.status != .canceled }
                .sorted { ($0.status.isOpen ? 0 : 1, $0.number) < ($1.status.isOpen ? 0 : 1, $1.number) }
            return
        }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, case .tasks(let found, _)? = try? await tasks.call(.listTasks(TaskQuery(text: text, limit: 50))) else { return }
        results = found.filter { $0.id != task?.id }
    }

    private func pick(_ result: TaskSummary) {
        onPick(result)
        dismiss()
    }
}

/// Calls `action` when the mouse goes down in this view's window outside this view.
/// Doesn't take the click: it still reaches what was clicked. Clicks in sheets, menus
/// and other windows don't count.
struct OutsideClickWatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> WatcherView {
        let view = WatcherView()
        view.action = action
        return view
    }

    func updateNSView(_ view: WatcherView, context: Context) {
        view.action = action
    }

    final class WatcherView: NSView {
        var action: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      window.attachedSheet == nil else { return event }
                let frame = self.convert(self.bounds, to: nil)
                if !frame.contains(event.locationInWindow) { self.action?() }
                return event
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
