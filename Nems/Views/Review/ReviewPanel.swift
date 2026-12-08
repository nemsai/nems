import SwiftUI
import NemsAgents
import NemsProtocol

/// The tab's Code panel (⌘⇧R): what changed in its repository since the last commit,
/// line comments for the agent, per-file accept and revert, and commit and push.
/// ↑↓ move through the files, space accepts one; ⌘⇧↩ or the zoom button fills the tab.
struct ReviewPanel: View {
    @Environment(AppModel.self) private var model
    let workspace: Workspace
    let tab: TerminalTab

    @AppStorage("review.splitDiff") private var isSplit = false
    /// The most of the panel's height the file list may take; dragged with the divider
    /// under it.
    @AppStorage("review.fileListFraction") private var fileListFraction = ReviewPanel.defaultFileListFraction
    @State private var fileListHeight: CGFloat = 0
    @State private var dragStartHeight: CGFloat?
    @State private var isDividerHovered = false
    static let defaultFileListFraction = 0.32
    @FocusState private var isFocused: Bool
    /// While typing the commit message, the panel's keys (space, ↑↓) belong to the field.
    @FocusState private var isMessageFocused: Bool
    @State private var refreshOwner = UUID()
    /// The panel stayed long enough to build its content. Switching workspaces fast shows
    /// a light placeholder instead of laying out file lists and diffs on the way.
    @State private var isReady = false
    @State private var isShowingNewBranch = false
    @State private var isShowingPushTo = false

    private var review: ReviewModel { ReviewStore.shared.model(for: tab.id) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !isReady {
                loading("Loading changes…")
            } else if review.isNotRepository {
                placeholder(
                    title: "Not a git repository",
                    detail: "Code shows what changed since the last commit. \(review.directory.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "This folder") isn't in a git repository."
                )
            } else if review.root == nil {
                loading("Reading the repository…")
            } else if review.looksLikeStrayRepository, let root = review.root {
                strayRepository(root: root)
            } else if review.files.isEmpty {
                placeholder(title: "No changes", detail: "Everything is committed. Changes an agent makes show up here as they happen.")
                footer
            } else {
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        // Its own view, given the most it may take: it works out its height
                        // from the row count instead of measuring every row (thousands of
                        // untracked files made each resize and zoom crawl).
                        ReviewFileList(review: review, maxHeight: max(90, geometry.size.height * fileListFraction)) {
                            isFocused = true
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fileListHeight = $0 }
                        fileListDivider(total: geometry.size.height)
                        if review.selectedFiles.count > 1 {
                            selectionBar(review.selectedFiles)
                        }
                        if let file = review.selectedFile {
                            fileHeader(file)
                            if let document = review.document, document.path == file.path {
                                if file.isImage, let root = review.root {
                                    ImageDiffView(file: file, root: root, signature: document.signature)
                                } else {
                                    DiffView(file: file, document: document, isSplit: isSplit, review: review)
                                        .equatable()
                                }
                            } else {
                                loading("Loading changes…")
                            }
                        } else {
                            Spacer()
                        }
                    }
                }
                footer
            }
        }
        .background(Theme.paneBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(isFocused ? Theme.accentBorder : Theme.border))
        // Keys for the file list, while the panel (not a text field in it) has focus.
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.upArrow) { isTyping ? .ignored : moveSelection(-1) }
        .onKeyPress(.downArrow) { isTyping ? .ignored : moveSelection(1) }
        .onKeyPress(.space) {
            guard !isMessageFocused, !isTyping, !review.selectedFiles.isEmpty else { return .ignored }
            review.toggleStaged(review.selectedFiles)
            return .handled
        }
        .onChange(of: isFocused) { _, focused in model.isReviewPanelFocused = focused }
        .onAppear { isFocused = true }
        .task(id: tab.id) {
            isReady = false
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            isReady = true
            review.startRefreshing(owner: refreshOwner) { [model, tab, workspace] in
                Self.directory(of: tab, in: workspace, model: model)
            }
        }
        .onDisappear { review.stopRefreshing(owner: refreshOwner) }
        .sheet(isPresented: $isShowingNewBranch) { NewBranchSheet(review: review) }
        .sheet(isPresented: $isShowingPushTo) { PushToBranchSheet(review: review) }
    }

    /// A text field in the panel has the keyboard (a comment, the commit message): its
    /// keys are for typing, not the file list.
    private var isTyping: Bool {
        guard let responder = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return responder.isEditable
    }

    /// The folder the tab works in: where its focused pane is now.
    static func directory(of tab: TerminalTab, in workspace: Workspace, model: AppModel) -> String {
        let current = model.state.workspaces.first { $0.id == workspace.id }?.tabs.first { $0.id == tab.id } ?? tab
        return model.registry.existingTerminal(current.focusedPaneID)?.currentDirectory
            ?? current.root.pane(current.focusedPaneID)?.workingDirectory
            ?? workspace.path
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("Code")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            if review.root != nil {
                branchMenu
            }
            Spacer(minLength: 4)
            if review.isLoading {
                ProgressView().controlSize(.mini)
            }
            Picker("Layout", selection: $isSplit) {
                Image(systemName: "rectangle").tag(false).help("Unified")
                Image(systemName: "rectangle.split.2x1").tag(true).help("Side by side")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            Button {
                Task { await review.refresh(directory: Self.directory(of: tab, in: workspace, model: model)) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh")
            Button {
                model.toggleReviewZoom()
            } label: {
                Image(systemName: model.isReviewPanelZoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .foregroundStyle(model.isReviewPanelZoomed ? Theme.accentText : Theme.textSecondary)
            .help(model.isReviewPanelZoomed ? "Back beside the terminal (⌘⇧↩)" : "Fill the tab (⌘⇧↩)")
            Button {
                model.toggleReviewPanel()
            } label: {
                Image(systemName: "xmark")
            }
            .help("Hide code changes (⌘⇧R)")
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 12)
        .frame(height: 34)
        // Double-click the bar's empty space to zoom. Behind the controls, not on the row:
        // a double-click gesture over the buttons made every click in the header wait out
        // the double-click interval before zoom, close or the branch menu reacted.
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.toggleReviewZoom() }
        }
        .overlay(alignment: .bottom) { Theme.hairline.frame(height: 1) }
    }

    /// The branch, and what to do with branches: make one, switch, push elsewhere.
    private var branchMenu: some View {
        Menu {
            Button("New Branch…") { isShowingNewBranch = true }
            Button("Push to Another Branch…") { isShowingPushTo = true }
                .disabled(!review.hasRemote)
            let others = review.localBranches.filter { $0 != review.branch.branch }
            if !others.isEmpty {
                Divider()
                Section("Switch To") {
                    ForEach(others.prefix(25), id: \.self) { name in
                        if let folder = review.branchWorktrees[name] {
                            // Git keeps a branch in one worktree at a time.
                            Button("\(name) — open in \((folder as NSString).lastPathComponent)") {}
                                .disabled(true)
                        } else {
                            Button(name) { review.switchBranch(name) }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                Text(review.branch.branch ?? "detached HEAD").lineLimit(1)
                if review.branch.ahead > 0, review.branch.upstream != nil { Text("↑\(review.branch.ahead)") }
                if review.branch.behind > 0 { Text("↓\(review.branch.behind)") }
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(review.isChangingBranch)
        .help(review.branch.upstream.map { "Tracking \($0). Click for branches." } ?? "No upstream branch yet. Click for branches.")
    }

    /// ↑↓: the previous or next changed file, kept in view.
    private func moveSelection(_ offset: Int) -> KeyPress.Result {
        let paths = review.visibleFiles.map(\.path)
        guard !isMessageFocused, !paths.isEmpty else { return .ignored }
        let index = review.selectedPath.flatMap { paths.firstIndex(of: $0) } ?? (offset > 0 ? -1 : paths.count)
        review.select(paths[min(max(index + offset, 0), paths.count - 1)])
        return .handled
    }

    private func loading(_ text: String) -> some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A repository with no commits and thousands of untracked files (see
    /// `ReviewModel.looksLikeStrayRepository`).
    private func strayRepository(root: String) -> some View {
        VStack(spacing: 10) {
            Text("No commits in this repository")
                .font(.system(size: 13, weight: .semibold))
            Text("\((root as NSString).abbreviatingWithTildeInPath) is a git repository with no commits, so all \(review.untrackedFiles.count.formatted()) files in it count as new. If it isn't meant to be a repository, delete its .git folder.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Button("Show .git in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root).appending(path: ".git")])
                }
                Button("Show Files Anyway") { review.showsStrayRepository = true }
            }
            .controlSize(.small)
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func placeholder(title: String, detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Files

    /// Several files picked: act on all of them at once.
    private func selectionBar(_ files: [GitFileChange]) -> some View {
        let allStaged = files.allSatisfy(\.hasStagedChanges)
        return HStack(spacing: 8) {
            Text("\(files.count) files selected")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Button("Clear") { if let path = review.selectedPath { review.select(path) } }
                .buttonStyle(.link)
                .font(.system(size: 11))
                .help("Keep only the file whose changes show")
            Spacer(minLength: 4)
            Button(allStaged ? "Unstage \(files.count)" : "Accept \(files.count)") { review.toggleStaged(files) }
                .help(allStaged ? "Take them out of the next commit" : "Stage them for the next commit (space)")
            Button("Revert \(files.count) Files") { review.revert(files) }
                .help("Back to the last commit; new files go to the Trash")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.accentSoft)
        .overlay(alignment: .bottom) { Theme.hairline.frame(height: 1) }
    }

    private func fileHeader(_ file: GitFileChange) -> some View {
        HStack(spacing: 8) {
            Text(file.path)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.head)
            if let old = file.oldPath {
                Text("from \(old)")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 4)
            Button(file.hasStagedChanges ? "Unstage" : "Accept") { review.toggleStaged(file) }
                .help(file.hasStagedChanges ? "Take it out of the next commit" : "Stage it for the next commit")
            Button("Revert") { review.revert(file) }
                .help(file.kind == .untracked || file.kind == .added ? "Move the new file to the Trash" : "Back to the last commit")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.chromeBackground)
        .overlay(alignment: .bottom) { Theme.hairline.frame(height: 1) }
    }

    // MARK: - Comments, commit and push

    /// Comments for the agent, then the commit section in its own band below.
    private var footer: some View {
        VStack(spacing: 0) {
            if !review.comments.isEmpty {
                commentsBar
                    .padding(10)
                    .overlay(alignment: .top) { Theme.hairline.frame(height: 1) }
            }
            if !review.files.isEmpty || review.canPush || review.isPushing || review.notice != nil {
                commitSection
            }
        }
    }

    private var commentsBar: some View {
        Group {
            if !review.comments.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "text.bubble.fill").foregroundStyle(Theme.accent)
                    Text(review.comments.count == 1 ? "1 comment" : "\(review.comments.count) comments")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button("Discard") { review.comments.removeAll() }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.textSecondary)
                    Button("Send to Agent") { sendComments() }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        .disabled(agentPane == nil)
                        .help(agentPane == nil ? "No agent runs in this tab" : "Type every comment into the agent as one message")
                }
                .controlSize(.small)
                .padding(8)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    /// The tab's Claude Code or Codex, which can write the commit message.
    private var messageAgent: String? {
        review.trackedFiles.isEmpty ? nil : model.commitMessageAgent(inTab: tab.id)
    }

    private func writeMessageButton(_ agent: String) -> some View {
        Button {
            review.writeCommitMessage(with: agent)
        } label: {
            Group {
                if review.isWritingMessage {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.accentText)
        .disabled(review.isWritingMessage || review.isCommitting)
        .padding(.top, 6)
        .padding(.trailing, 6)
        .help(review.isWritingMessage
              ? "\(AgentCatalog.displayName(for: agent)) is writing the commit message…"
              : "Write a short commit message for \(review.stagedCount == 0 ? "these changes" : "the staged changes") with \(AgentCatalog.displayName(for: agent))")
        .accessibilityLabel("Write commit message with \(AgentCatalog.displayName(for: agent))")
    }

    private var commitSection: some View {
        VStack(spacing: 8) {
            if !review.files.isEmpty {
                HStack(spacing: 6) {
                    Text("Commit")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if let branch = review.branch.branch {
                        Text("to \(branch)").lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text("\(review.stagedCount) of \(review.trackedFiles.count) staged")
                        .monospacedDigit()
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            }
            if !review.files.isEmpty {
                @Bindable var review = review
                TextField(review.stagedCount == 0 ? "Commit message (nothing staged)" : "Commit message (commits \(review.stagedCount) staged)", text: $review.commitMessage, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .lineLimit(1...5)
                    .focused($isMessageFocused)
                    .onKeyPress(.upArrow) { review.recallMessage(older: true) ? .handled : .ignored }
                    .onKeyPress(.downArrow) { review.recallMessage(older: false) ? .handled : .ignored }
                    .help("↑↓ in an empty box: earlier commit messages")
                    .padding(8)
                    .padding(.trailing, messageAgent == nil ? 0 : 22)
                    .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.border))
                    .overlay(alignment: .topTrailing) {
                        if let agent = messageAgent {
                            writeMessageButton(agent)
                        }
                    }
            }
            if let notice = review.notice {
                Text(notice.text)
                    .font(.system(size: 11))
                    .foregroundStyle(notice.isError ? Theme.alertText : Theme.textSecondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onTapGesture { review.dismissNotice() }
            }
            HStack(spacing: 8) {
                // Commits already made, on the left; the next commit on the right.
                if review.canPush || review.isPushing {
                    Menu {
                        Button("Push to Another Branch…") { isShowingPushTo = true }
                    } label: {
                        Label(pushTitle, systemImage: "arrow.up")
                    } primaryAction: {
                        review.push()
                    }
                    .fixedSize()
                    .disabled(!review.canPush || review.isCommitting)
                    .help("Push the commits you already made; the arrow pushes them to another branch")
                }
                Spacer(minLength: 0)
                if review.isCommitting || review.isPushing {
                    ProgressView().controlSize(.small)
                }
                if !review.files.isEmpty {
                    Button { review.commit() } label: {
                        shortcutLabel(review.stagedCount == 0 ? "Commit All" : "Commit", "⌘↩")
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!review.canCommit)
                    .help(review.stagedCount == 0 ? "Commit every tracked change; untracked files stay out (⌘↩)" : "Commit the staged changes (⌘↩)")
                    Button { review.commit(thenPush: true) } label: {
                        shortcutLabel("Commit & Push", "⌥⌘↩")
                    }
                    .keyboardShortcut(.return, modifiers: [.command, .option])
                    .disabled(!review.canCommitAndPush)
                    .help(review.stagedCount == 0 ? "Check the files to commit and push first" : "Commit the staged changes, then push (⌥⌘↩)")
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 11)
        // Its own band: a tinted background under a full border, apart from the diff.
        .background(Theme.chromeBackground)
        .overlay(alignment: .top) { Theme.border.frame(height: 1) }
    }

    private func shortcutLabel(_ title: String, _ keys: String) -> some View {
        HStack(spacing: 5) {
            Text(title)
            Text(keys).foregroundStyle(.secondary)
        }
    }

    private var pushTitle: String {
        if review.branch.upstream == nil {
            return review.branch.pushRemote.map { "Push to \($0)" } ?? "Push"
        }
        return review.branch.ahead > 0 ? "Push \(review.branch.ahead) Commit\(review.branch.ahead == 1 ? "" : "s")" : "Push"
    }

    /// The pane in this tab running an agent: the focused one if it does.
    private var agentPane: UUID? { model.agentPane(inTab: tab.id) }

    private func sendComments() {
        guard let pane = agentPane else { return }
        ServerClient.shared.send(.typeText(id: pane, text: review.commentsMessage, submit: true))
        review.comments.removeAll()
        model.revealPane(pane)
    }
}

/// The changed files: tracked changes first, then the files git doesn't track yet, each
/// under its own heading. Rows have one fixed height, so the list's height comes from
/// counting them, and only the rows on screen are ever built.
extension ReviewPanel {
    /// The line between the files and the diff: drag to give either more room,
    /// double-click for the default.
    func fileListDivider(total: CGFloat) -> some View {
        Theme.hairline
            .frame(height: 1)
            .overlay(alignment: .center) {
                Rectangle()
                    .fill(isDividerHovered || dragStartHeight != nil ? Theme.border.opacity(0.8) : .clear)
                    .frame(height: 2)
            }
            // A taller strip than the line, so it is easy to grab.
            .overlay {
                Color.clear
                    .frame(height: 9)
                    .contentShape(Rectangle())
                    .onHover { isDividerHovered = $0 }
                    .pointerStyle(.rowResize)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStartHeight ?? fileListHeight
                                dragStartHeight = start
                                guard total > 0 else { return }
                                let height = start + value.translation.height
                                fileListFraction = min(0.85, max(90 / total, height / total))
                            }
                            .onEnded { _ in dragStartHeight = nil }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy(duration: 0.2)) { fileListFraction = Self.defaultFileListFraction }
                    }
                    .accessibilityLabel("Files divider")
                    .accessibilityHint("Drag to resize the file list, double-click for the default height")
            }
            .zIndex(1)
    }
}

private struct ReviewFileList: View {
    let review: ReviewModel
    /// The most the list may take; it is shorter when its rows fit.
    let maxHeight: CGFloat
    let onSelect: () -> Void

    static let rowHeight: CGFloat = 22
    static let rowSpacing: CGFloat = 1
    static let summaryHeight: CGFloat = 26
    static let sectionHeight: CGFloat = 24

    private var showsSections: Bool { !review.untrackedFiles.isEmpty }

    /// Rows and headings, top to bottom, in points.
    private var contentHeight: CGFloat {
        var rows = review.trackedFiles.count
        var headings: CGFloat = 0
        if showsSections {
            headings = (review.trackedFiles.isEmpty ? 0 : Self.sectionHeight) + Self.sectionHeight
            if !review.isUntrackedCollapsed { rows += review.untrackedFiles.count }
        }
        return Self.summaryHeight + headings + CGFloat(rows) * (Self.rowHeight + Self.rowSpacing) + 6
    }

    var body: some View {
        let commentCounts = review.commentCounts
        VStack(spacing: 0) {
            summary
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: Self.rowSpacing, pinnedViews: showsSections ? [.sectionHeaders] : []) {
                        if !review.trackedFiles.isEmpty {
                            Section {
                                rows(review.trackedFiles, commentCounts: commentCounts)
                            } header: {
                                if showsSections { trackedHeader }
                            }
                        }
                        if showsSections {
                            Section {
                                if !review.isUntrackedCollapsed {
                                    rows(review.untrackedFiles, commentCounts: commentCounts)
                                }
                            } header: {
                                untrackedHeader
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .thinScrollIndicator()
                .onChange(of: review.selectedPath) { _, path in
                    if let path, let file = review.files.first(where: { $0.path == path }) { proxy.scrollTo(file.reviewRowID) }
                }
            }
            .frame(height: max(0, min(contentHeight, maxHeight) - Self.summaryHeight))
        }
    }

    @ViewBuilder
    private func rows(_ files: [GitFileChange], commentCounts: [String: Int]) -> some View {
        // Keyed by section too: a file tracked with + moves from Untracked to the tracked
        // list, and sharing an id with its old row there kept it drawn as untracked.
        ForEach(files, id: \.reviewRowID) { file in
            FileRow(
                file: file,
                counts: review.lineCounts[file.path],
                comments: commentCounts[file.path] ?? 0,
                isSelected: review.isSelected(file.path),
                onSelect: {
                    // ⌘-click adds or removes a file, ⇧-click picks a range.
                    let flags = NSApp.currentEvent?.modifierFlags ?? []
                    review.select(file.path, flags.contains(.command) ? .toggle : flags.contains(.shift) ? .range : .only)
                    onSelect()
                },
                onToggleStaged: { review.toggleStaged(file) },
                onTrack: { review.track([file]) },
                onRevert: { review.revert(file) }
            )
            .equatable()
            .id(file.reviewRowID)
            .contextMenu {
                // On a picked row: all picked files; on another: just that one.
                let targets = review.isSelected(file.path) ? review.selectedFiles : [file]
                if targets.count > 1 {
                    Button(targets.allSatisfy(\.hasStagedChanges) ? "Unstage \(targets.count) Files" : "Accept \(targets.count) Files") { review.toggleStaged(targets) }
                    Button("Revert \(targets.count) Files…") { review.revert(targets) }
                } else {
                    Button(file.hasStagedChanges ? "Unstage" : file.kind == .untracked ? "Track" : "Accept") { review.toggleStaged(file) }
                    Button(file.kind == .untracked || file.kind == .added ? "Move to Trash…" : "Revert…") { review.revert(file) }
                }
            }
        }
    }

    private var summary: some View {
        HStack(spacing: 6) {
            selectAllCheckbox
                .padding(.trailing, 1)
            Text(review.files.count == 1 ? "1 file changed" : "\(review.files.count) files changed")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text("+\(review.totalAdded)").foregroundStyle(Theme.done)
            Text("−\(review.totalRemoved)").foregroundStyle(Theme.alert)
            Spacer()
        }
        .font(.system(size: 11).monospacedDigit())
        // 12 points: the checkbox lines up with the rows' checkboxes below.
        .padding(.horizontal, 12)
        .frame(height: Self.summaryHeight)
    }

    /// Checked when every change is staged, mixed when some are; a click stages all,
    /// or unstages all once everything is staged.
    private var selectAllCheckbox: some View {
        // Over tracked files only: untracked ones aren't selectable (they get +).
        let allStaged = !review.trackedFiles.isEmpty && review.trackedFiles.allSatisfy(\.isStaged)
        let someStaged = review.stagedCount > 0
        return Button {
            if allStaged { review.unstageAll() } else { review.stageAll() }
        } label: {
            Image(systemName: allStaged ? "checkmark.square.fill" : someStaged ? "minus.square.fill" : "square")
                .font(.system(size: 13))
                .foregroundStyle(someStaged ? Theme.done : Theme.textSecondary)
        }
        .buttonStyle(.plain)
        .disabled(review.trackedFiles.isEmpty)
        .help(allStaged ? "Unstage every change" : "Accept all: stage every tracked change for the next commit")
    }

    private var trackedHeader: some View {
        sectionHeader(title: "Tracked", count: review.trackedFiles.count, detail: "Changes to files git already knows") {
            EmptyView()
        }
    }

    private var untrackedHeader: some View {
        sectionHeader(title: "Untracked", count: review.untrackedFiles.count, detail: "New files git doesn't track yet; + tracks one") {
            Button { review.track() } label: {
                Label("Track All", systemImage: "plus")
            }
            .buttonStyle(.plain)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Theme.accentText)
            .help("Track every untracked file: they move to Tracked, ready to accept")
        }
        .contentShape(Rectangle())
        .onTapGesture { review.isUntrackedCollapsed.toggle() }
    }

    private func sectionHeader<Trailing: View>(title: String, count: Int, detail: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 5) {
            if title == "Untracked" {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(review.isUntrackedCollapsed ? 0 : 90))
                    .frame(width: 10)
            }
            Text(title.uppercased())
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(0.4)
            Text("\(count)")
                .font(.system(size: 10).monospacedDigit())
            Spacer(minLength: 4)
            trailing()
        }
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 6)
        .frame(height: Self.sectionHeight)
        .background(Theme.paneBackground)
        .help(detail)
    }
}

/// A changed file: status, name, line counts; accept and revert. Untracked files are
/// drawn quieter, with a hollow badge: git doesn't know them yet.
private struct FileRow: View, Equatable {
    let file: GitFileChange
    let counts: GitLineCount?
    let comments: Int
    let isSelected: Bool
    let onSelect: () -> Void
    let onToggleStaged: () -> Void
    let onTrack: () -> Void
    let onRevert: () -> Void
    @State private var isHovered = false

    /// The closures do the same thing for the same file: rows are compared by what they
    /// show, so a refresh doesn't redraw rows that didn't change.
    static func == (lhs: FileRow, rhs: FileRow) -> Bool {
        lhs.file == rhs.file && lhs.counts == rhs.counts && lhs.comments == rhs.comments && lhs.isSelected == rhs.isSelected
    }

    private var isUntracked: Bool { file.kind == .untracked }

    var body: some View {
        HStack(spacing: 7) {
            if isUntracked {
                // Not selectable until git tracks it: + does that, nothing is staged yet.
                Button(action: onTrack) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 13, height: 13)
                        .background(Theme.done.opacity(isHovered ? 0.25 : 0.14), in: RoundedRectangle(cornerRadius: 3.5))
                        .foregroundStyle(Theme.done)
                }
                .buttonStyle(.plain)
                .help("Track: git starts following this file (it moves to Tracked, unselected)")
            } else {
                Button(action: onToggleStaged) {
                    Image(systemName: file.isStaged ? "checkmark.square.fill" : file.hasStagedChanges ? "minus.square.fill" : "square")
                        .foregroundStyle(file.hasStagedChanges ? Theme.done : Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help(file.hasStagedChanges ? "Accepted (staged). Click to unstage." : "Accept: stage for the next commit")
            }
            badge
            HStack(spacing: 0) {
                Text(file.fileName).foregroundStyle(isUntracked ? Theme.textTertiary : Theme.textPrimary)
                Text("  " + file.folder).foregroundStyle(Theme.textSecondary)
            }
            .font(.system(size: 12))
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 4)
            if comments > 0 {
                Label("\(comments)", systemImage: "text.bubble").labelStyle(.titleAndIcon)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.accentText)
            }
            if isHovered {
                Button(action: onRevert) {
                    Image(systemName: isUntracked ? "trash" : "arrow.uturn.backward")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .help(isUntracked ? "Move to the Trash" : "Revert")
            }
            if let counts {
                HStack(spacing: 4) {
                    if counts.added > 0 { Text("+\(counts.added)").foregroundStyle(Theme.done) }
                    if counts.removed > 0 { Text("−\(counts.removed)").foregroundStyle(Theme.alert) }
                }
                .font(.system(size: 10.5).monospacedDigit())
            }
        }
        .padding(.horizontal, 6)
        .frame(height: ReviewFileList.rowHeight)
        .background(isSelected ? Theme.selectedRow : isHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var badge: some View {
        if isUntracked {
            // Hollow: not in git yet.
            Text("U")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(Theme.done)
                .frame(width: 15, height: 15)
                .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(Theme.done, style: StrokeStyle(lineWidth: 1, dash: [2, 1.5])))
                .help(kindName)
        } else {
            Text(letter)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .frame(width: 15, height: 15)
                .background(letterColor, in: RoundedRectangle(cornerRadius: 3.5))
                .help(kindName)
        }
    }

    private var letter: String {
        switch file.kind {
        case .modified: "M"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .untracked: "U"
        case .conflicted: "!"
        }
    }

    private var kindName: String {
        switch file.kind {
        case .modified: "Modified"
        case .added: file.hasStagedChanges ? "Added: new file, staged" : "Added: new file, tracked but not staged"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .untracked: "Untracked: new, git doesn't know it yet"
        case .conflicted: "Conflict"
        }
    }

    private var letterColor: Color {
        switch file.kind {
        case .modified: Theme.working
        case .added, .untracked: Theme.done
        case .deleted: Theme.alert
        case .renamed: Theme.accent
        case .conflicted: Theme.alert
        }
    }
}

// MARK: - Branch sheets

/// Makes a branch from where the tab is and switches to it; changes come along.
private struct NewBranchSheet: View {
    let review: ReviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var problem: String?
    @State private var isWorking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Branch").font(.headline)
            Text("Starts at \(review.branch.branch ?? "the current commit") and switches to it. Your uncommitted changes come along.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Branch name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)
                .onChange(of: name) { problem = nil }
            if let problem {
                Text(problem)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.alertText)
            }
            HStack {
                Spacer()
                if isWorking { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Branch", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func create() {
        guard !isWorking else { return }
        isWorking = true
        Task {
            problem = await review.createBranch(name)
            isWorking = false
            if problem == nil { dismiss() }
        }
    }
}

/// Pushes the current commit to any branch on a remote: a new one, or one that exists.
private struct PushToBranchSheet: View {
    let review: ReviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var targets: [(remote: String, branches: [String])] = []
    @State private var isLoaded = false
    @State private var remote = ""
    @State private var branchName = ""
    @State private var setUpstream = false

    private var remoteBranches: [String] { targets.first { $0.remote == remote }?.branches ?? [] }
    private var trimmedName: String { branchName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var exists: Bool { remoteBranches.contains(trimmedName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Push to Another Branch").font(.headline)
            Text("Pushes \(review.branch.branch.map { "the commits on \($0)" } ?? "the current commit") to the branch you name. A new name makes a new branch there.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !isLoaded {
                ProgressView().controlSize(.small)
            } else if targets.isEmpty {
                Text("This repository has no remote to push to.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.alertText)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                    if targets.count > 1 {
                        GridRow {
                            Text("Remote").gridColumnAlignment(.trailing)
                            Picker("Remote", selection: $remote) {
                                ForEach(targets, id: \.remote) { Text($0.remote).tag($0.remote) }
                            }
                            .labelsHidden()
                        }
                    }
                    GridRow {
                        Text("Branch").gridColumnAlignment(.trailing)
                        HStack(spacing: 6) {
                            TextField("Branch name", text: $branchName)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit(push)
                            if !remoteBranches.isEmpty {
                                Menu {
                                    ForEach(remoteBranches.prefix(40), id: \.self) { name in
                                        Button(name) { branchName = name }
                                    }
                                } label: {
                                    Image(systemName: "list.bullet")
                                }
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help("Branches on \(remote)")
                            }
                        }
                    }
                    GridRow {
                        Color.clear.frame(width: 1, height: 1)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(trimmedName.isEmpty ? " " : exists ? "Updates \(remote)/\(trimmedName); it must not have commits you don't have." : "Creates \(remote)/\(trimmedName).")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Toggle("Track it from now on (set as upstream)", isOn: $setUpstream)
                                .font(.system(size: 12))
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Push", action: push)
                    .keyboardShortcut(.defaultAction)
                    .disabled(targets.isEmpty || trimmedName.isEmpty || remote.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .task {
            targets = await review.pushTargets()
            let upstream = review.branch.upstream
            // The remote it already pushes to, else origin.
            remote = upstream.flatMap { up in targets.first { up.hasPrefix($0.remote + "/") }?.remote }
                ?? review.branch.pushRemote
                ?? targets.first?.remote ?? ""
            setUpstream = upstream == nil
            isLoaded = true
        }
    }

    private func push() {
        guard !trimmedName.isEmpty, !remote.isEmpty else { return }
        review.push(to: remote, branch: trimmedName, setUpstream: setUpstream)
        dismiss()
    }
}

extension GitFileChange {
    /// A row's id in the review list: the path, apart for untracked files.
    var reviewRowID: String { (kind == .untracked ? "untracked:" : "tracked:") + path }
}
