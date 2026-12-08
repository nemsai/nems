import AppKit
import NemsProtocol
import Observation

/// A comment on one line of the diff, for the agent.
struct ReviewComment: Identifiable, Equatable {
    var id = UUID()
    var path: String
    /// The line it is on: its number in the new file, or in the old one for a removed line.
    var line: Int
    var isRemovedLine: Bool
    var lineText: String
    var text: String
}

/// The Review panel of one tab: what changed in its repository against HEAD, with
/// comments for the agent, and commit and push (spec 4.1).
@Observable
final class ReviewModel {
    let tabID: UUID

    /// The folder the tab works in; the repository is found from it.
    private(set) var directory: String?
    private(set) var root: String?
    /// Looked for a repository and found none.
    private(set) var isNotRepository = false
    private(set) var files: [GitFileChange] = [] {
        didSet {
            trackedFiles = files.filter { $0.kind != .untracked }
            untrackedFiles = files.filter { $0.kind == .untracked }
        }
    }
    /// Changes to files git already knows, then new files it doesn't track yet: the list
    /// shows them apart. Split once per change, not on every draw.
    private(set) var trackedFiles: [GitFileChange] = []
    private(set) var untrackedFiles: [GitFileChange] = []
    /// The untracked section is folded away (there can be many: build output, new folders).
    var isUntrackedCollapsed = UserDefaults.standard.bool(forKey: "review.untrackedCollapsed") {
        didSet {
            UserDefaults.standard.set(isUntrackedCollapsed, forKey: "review.untrackedCollapsed")
            if isUntrackedCollapsed, selectedFile?.kind == .untracked { selectedPath = trackedFiles.first?.path }
        }
    }
    /// A repository without a single commit whose folder is full of files git doesn't
    /// track: almost always a `git init` run by mistake (in Downloads, or the home folder).
    /// The panel says so instead of listing thousands of "new" files.
    var looksLikeStrayRepository: Bool {
        !branch.hasCommits && trackedFiles.isEmpty && untrackedFiles.count > 1000 && !showsStrayRepository
    }
    /// The user asked to see the files of such a repository anyway.
    var showsStrayRepository = false

    /// The files in the order the list shows them, for ↑↓.
    var visibleFiles: [GitFileChange] { isUntrackedCollapsed ? trackedFiles : trackedFiles + untrackedFiles }
    private(set) var lineCounts: [String: GitLineCount] = [:]
    private(set) var branch = GitBranchState()
    /// Local branches, most recent first, for switching.
    private(set) var localBranches: [String] = []
    /// Branches checked out in another worktree (branch → its folder): they can't be
    /// switched to here.
    private(set) var branchWorktrees: [String: String] = [:]
    /// Creating or switching a branch is running.
    private(set) var isChangingBranch = false
    var selectedPath: String? {
        didSet { if selectedPath != oldValue { Task { await loadDiff() } } }
    }
    /// More files picked with ⌘-click or ⇧-click, besides `selectedPath` (whose diff shows),
    /// to revert or accept together.
    private(set) var extraSelectedPaths: Set<String> = []
    /// Where a ⇧-click range starts.
    @ObservationIgnored private var selectionAnchor: String?
    /// The selected file's diff, built in the background.
    private(set) var document: DiffDocument?
    /// The first look at the repository is still running.
    private(set) var isLoading = false
    /// The selected file's diff is still being read.
    var isLoadingDiff: Bool { selectedPath != nil && document?.path != selectedPath }
    @ObservationIgnored private var snapshotSignature: Int?

    var comments: [ReviewComment] = []
    var commitMessage = ""
    private(set) var isCommitting = false
    private(set) var isPushing = false
    /// An agent is writing the commit message.
    private(set) var isWritingMessage = false
    /// The outcome of the last action, shown under the commit box.
    private(set) var notice: (text: String, isError: Bool)? {
        didSet {
            // Only that git said no, never what it said.
            if notice?.isError == true { Analytics.track("error_shown", ["area": "git"]) }
        }
    }
    /// The last message an agent wrote, to tell in analytics whether it was used as is.
    @ObservationIgnored private var writtenMessage: String?
    /// Earlier commit messages for ↑↓ in the commit box, newest first; read on first use.
    @ObservationIgnored private var pastMessages: [String]?
    /// Which of them the box shows, while browsing.
    @ObservationIgnored private var recallIndex: Int?

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// The panel the refreshing belongs to. Zooming swaps panels, and the old one may
    /// disappear after the new one started; it must not stop the new one's refreshing.
    @ObservationIgnored private var refreshOwner: UUID?

    init(tabID: UUID) {
        self.tabID = tabID
    }

    var selectedFile: GitFileChange? { files.first { $0.path == selectedPath } }
    /// Every picked file, in list order.
    var selectedFiles: [GitFileChange] {
        guard !extraSelectedPaths.isEmpty else { return selectedFile.map { [$0] } ?? [] }
        return visibleFiles.filter { $0.path == selectedPath || extraSelectedPaths.contains($0.path) }
    }
    func isSelected(_ path: String) -> Bool { path == selectedPath || extraSelectedPaths.contains(path) }

    enum SelectionChange {
        /// A plain click or ↑↓: just this file.
        case only
        /// ⌘-click: add or take out this file.
        case toggle
        /// ⇧-click: every file from the last clicked one to this one.
        case range
    }

    func select(_ path: String, _ change: SelectionChange = .only) {
        switch change {
        case .only:
            extraSelectedPaths = []
            selectedPath = path
            selectionAnchor = path
        case .toggle:
            if path == selectedPath {
                // The diff moves to another picked file; the last one stays picked.
                guard let next = visibleFiles.first(where: { extraSelectedPaths.contains($0.path) })?.path else { return }
                extraSelectedPaths.remove(next)
                selectedPath = next
            } else if extraSelectedPaths.contains(path) {
                extraSelectedPaths.remove(path)
            } else {
                if let selectedPath { extraSelectedPaths.insert(selectedPath) }
                selectedPath = path
            }
            selectionAnchor = path
        case .range:
            let paths = visibleFiles.map(\.path)
            guard let anchor = selectionAnchor ?? selectedPath,
                  let from = paths.firstIndex(of: anchor), let to = paths.firstIndex(of: path) else { return select(path) }
            var range = Set(paths[min(from, to)...max(from, to)])
            range.remove(path)
            extraSelectedPaths = range
            selectedPath = path
        }
    }
    /// How many comments each file has.
    var commentCounts: [String: Int] { comments.reduce(into: [:]) { $0[$1.path, default: 0] += 1 } }
    var stagedCount: Int { trackedFiles.filter(\.hasStagedChanges).count }
    var totalAdded: Int { lineCounts.values.reduce(0) { $0 + $1.added } }
    var totalRemoved: Int { lineCounts.values.reduce(0) { $0 + $1.removed } }

    // MARK: - Refreshing

    /// Follows the repository while the panel shows: every couple of seconds, git status
    /// (cheap) and the selected file's diff.
    func startRefreshing(owner: UUID, directory: @escaping () -> String?) {
        refreshOwner = owner
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh(directory: directory())
                try? await Task.sleep(for: .seconds(2.5))
            }
        }
    }

    func stopRefreshing(owner: UUID) {
        guard refreshOwner == owner else { return }
        refreshOwner = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    /// Reads the repository in the background; the main thread only swaps in what
    /// changed (compared by signature, not line by line).
    func refresh(directory newDirectory: String?) async {
        if newDirectory != directory || root == nil {
            if newDirectory != directory { directory = newDirectory }
            if root == nil, !isLoading { isLoading = true }
            let found = await newDirectory.asyncFlatMap(Git.root(of:))
            if found != root {
                root = found
                snapshotSignature = nil
                pastMessages = nil
                recallIndex = nil
            }
            if isNotRepository != (found == nil) { isNotRepository = found == nil }
        }
        guard let root else {
            if isLoading { isLoading = false }
            if !files.isEmpty { files = [] }
            return
        }
        let snapshot = await Git.snapshot(in: root)
        guard !Task.isCancelled, root == self.root else { return }
        // Every write here redraws the panel, so only what changed is written: a refresh
        // that finds nothing new costs the main thread nothing.
        if isLoading { isLoading = false }
        if snapshot.signature != snapshotSignature {
            snapshotSignature = snapshot.signature
            if snapshot.files != files { files = snapshot.files }
            if snapshot.lineCounts != lineCounts { lineCounts = snapshot.lineCounts }
            if snapshot.branch != branch { branch = snapshot.branch }
            if snapshot.localBranches != localBranches { localBranches = snapshot.localBranches }
            if snapshot.branchWorktrees != branchWorktrees { branchWorktrees = snapshot.branchWorktrees }
        }
        let visible = visibleFiles
        // Picked files that were reverted, committed or went away aren't picked any more.
        if !extraSelectedPaths.isEmpty {
            let remaining = extraSelectedPaths.intersection(files.map(\.path))
            if remaining != extraSelectedPaths { extraSelectedPaths = remaining }
        }
        if let selectedPath, !files.contains(where: { $0.path == selectedPath }) {
            self.selectedPath = nil
        }
        if selectedPath == nil, let first = visible.first?.path { selectedPath = first }
        await loadDiff()
    }

    private func loadDiff() async {
        guard let root, let file = selectedFile else {
            if document != nil { document = nil }
            return
        }
        let previous = document?.path == file.path ? document?.signature : nil
        guard let loaded = await Git.document(of: file, in: root, unlessSignature: previous) else { return }
        // The selection may have moved on while git ran.
        guard selectedPath == file.path else { return }
        document = loaded
    }

    private func refreshNow() async {
        await refresh(directory: directory)
    }


    // MARK: - Per file

    func toggleStaged(_ file: GitFileChange) {
        guard let root else { return }
        // Nothing to stage yet: an untracked file is tracked first.
        if file.kind == .untracked { return track([file]) }
        Task {
            let result = file.hasStagedChanges ? await Git.unstage(file, in: root) : await Git.stage(file, in: root)
            report(result, success: nil)
            await refreshNow()
        }
    }

    func stageAll() {
        guard let root else { return }
        Task {
            report(await Git.stageTracked(in: root), success: nil)
            await refreshNow()
        }
    }

    /// Starts tracking untracked files (all of them without `files`): they move to the
    /// tracked list, not yet staged.
    func track(_ files: [GitFileChange]? = nil) {
        guard let root else { return }
        let paths = (files ?? untrackedFiles).filter { $0.kind == .untracked }.map(\.path)
        guard !paths.isEmpty else { return }
        Task {
            report(await Git.track(paths: paths, in: root), success: nil)
            await refreshNow()
        }
    }

    func unstageAll() {
        guard let root else { return }
        Task {
            report(await Git.unstageAll(keepingTracked: files.filter(\.isNew).map(\.path), in: root), success: nil)
            await refreshNow()
        }
    }

    /// After asking: the file goes back to HEAD (or to the Trash if it is new).
    func revert(_ file: GitFileChange) {
        guard let root else { return }
        let alert = NSAlert()
        switch file.kind {
        case .untracked, .added:
            alert.messageText = "Move “\(file.fileName)” to the Trash?"
            alert.informativeText = "It is a new file, so reverting removes it. You can get it back from the Trash."
        default:
            alert.messageText = "Revert “\(file.fileName)”?"
            alert.informativeText = "Its changes since the last commit are lost, staged or not."
        }
        alert.addButton(withTitle: file.kind == .untracked || file.kind == .added ? "Move to Trash" : "Revert")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        comments.removeAll { $0.path == file.path }
        Task {
            report(await Git.revert(file, in: root), success: "Reverted \(file.fileName).")
            await refreshNow()
        }
    }

    /// Accepts all of them, or unstages all once each is staged (space with several picked).
    func toggleStaged(_ files: [GitFileChange]) {
        guard let root, !files.isEmpty else { return }
        if files.count == 1 { return toggleStaged(files[0]) }
        let unstaging = files.allSatisfy(\.hasStagedChanges)
        Task {
            for file in files {
                let result: GitResult
                if file.kind == .untracked {
                    result = unstaging ? GitResult(status: 0, output: "", error: "") : await Git.track(paths: [file.path], in: root)
                } else {
                    result = unstaging ? await Git.unstage(file, in: root) : await Git.stage(file, in: root)
                }
                guard result.succeeded else {
                    report(result, success: nil)
                    break
                }
            }
            await refreshNow()
        }
    }

    /// Several at once, after asking once: each goes back to HEAD, new ones to the Trash.
    func revert(_ files: [GitFileChange]) {
        guard let root, !files.isEmpty else { return }
        if files.count == 1 { return revert(files[0]) }
        let newCount = files.filter { $0.kind == .untracked || $0.kind == .added }.count
        let alert = NSAlert()
        alert.messageText = "Revert \(files.count) files?"
        let names = files.prefix(8).map { "• \($0.path)" }.joined(separator: "\n")
        let more = files.count > 8 ? "\n…and \(files.count - 8) more" : ""
        var detail = "Their changes since the last commit are lost, staged or not."
        if newCount > 0 {
            detail += newCount == files.count
                ? " They're all new, so they go to the Trash."
                : " \(newCount) of them \(newCount == 1 ? "is" : "are") new and \(newCount == 1 ? "goes" : "go") to the Trash."
        }
        alert.informativeText = "\(detail)\n\n\(names)\(more)"
        alert.addButton(withTitle: "Revert \(files.count) Files")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let paths = Set(files.map(\.path))
        comments.removeAll { paths.contains($0.path) }
        Task {
            var failures: [String] = []
            for file in files {
                let result = await Git.revert(file, in: root)
                if !result.succeeded { failures.append("\(file.fileName): \(result.message)") }
            }
            if failures.isEmpty {
                notice = ("Reverted \(files.count) files.", false)
                Analytics.track("files_reverted", ["files": Analytics.bucket(files.count)])
            } else {
                let reverted = files.count - failures.count
                notice = ("Reverted \(reverted) of \(files.count) files. \(failures.joined(separator: " "))", true)
            }
            extraSelectedPaths = []
            await refreshNow()
        }
    }

    // MARK: - Commit and push

    var canCommit: Bool {
        !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !trackedFiles.isEmpty && !isCommitting
    }

    /// Only what's checked gets pushed: with nothing staged there's no Commit & Push.
    /// Committing everything unchecked is for the button that says so, Commit All.
    var canCommitAndPush: Bool {
        canCommit && hasRemote && stagedCount > 0
    }

    /// Has `agent` (a catalog id: "claude", "codex") write a short message for what the
    /// commit would take: the staged changes, or every tracked change when none are.
    func writeCommitMessage(with agent: String) {
        guard let root, !isWritingMessage, !trackedFiles.isEmpty else { return }
        let staged = stagedCount > 0
        isWritingMessage = true
        notice = nil
        Task {
            defer { isWritingMessage = false }
            let base = staged ? ["--cached"] : ["HEAD"]
            let options = ["--no-color", "--no-ext-diff", "--find-renames"]
            async let stat = Git.run(["diff"] + base + options + ["--stat"], in: root, outputLimit: 16_000)
            async let patch = Git.run(["diff"] + base + options + ["-U2"], in: root, outputLimit: CommitMessageWriter.diffLimit)
            let (summary, changes) = await (stat, patch)
            let diff = [summary.output, changes.output].joined(separator: "\n")
            guard !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                notice = ("There are no changes to describe.", true)
                return
            }
            do {
                let message = try await CommitMessageWriter.write(agent: agent, diff: diff)
                commitMessage = message
                writtenMessage = message
                recallIndex = nil
                Analytics.track("commit_message_generated", ["agent": agent, "ok": true])
            } catch {
                Analytics.track("commit_message_generated", ["agent": agent, "ok": false])
                notice = (error.localizedDescription, true)
            }
        }
    }

    /// Commits the staged changes. With nothing staged: every tracked change (Commit All),
    /// or nothing at all when it would be pushed.
    func commit(thenPush: Bool = false) {
        guard let root, thenPush ? canCommitAndPush : canCommit else { return }
        let message = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = stagedCount == 0
        isCommitting = true
        notice = nil
        Task {
            let result = await Git.commit(message: message, all: all, in: root)
            isCommitting = false
            if result.succeeded {
                Analytics.track("commit_made", [
                    "pushed": thenPush,
                    "all": all,
                    "message_written_by_agent": writtenMessage.map { $0 == message } ?? false,
                ])
                writtenMessage = nil
                commitMessage = ""
                pastMessages = nil
                recallIndex = nil
                let summary = result.output.split(separator: "\n").first.map(String.init) ?? "Committed."
                notice = (summary, false)
            } else {
                notice = (result.message.isEmpty ? "The commit failed." : result.message, true)
            }
            await refreshNow()
            if result.succeeded, thenPush { push() }
        }
    }

    /// ↑ (older) and ↓ (newer) through earlier commit messages, like shell history. Only
    /// while the box is empty or still shows a recalled message, so arrows keep moving
    /// the cursor in one being written. Returns whether it took the key.
    func recallMessage(older: Bool) -> Bool {
        guard let root else { return false }
        let isBrowsing = recallIndex.flatMap { index in
            pastMessages.map { index < $0.count && $0[index] == commitMessage }
        } ?? false
        guard isBrowsing || commitMessage.isEmpty else { return false }
        if !isBrowsing { recallIndex = nil }
        // Nothing is newer than the empty box.
        guard older || recallIndex != nil else { return false }
        Task {
            if pastMessages == nil { pastMessages = await Git.recentCommitMessages(in: root) }
            stepRecall(older: older)
        }
        return true
    }

    private func stepRecall(older: Bool) {
        guard let messages = pastMessages, !messages.isEmpty else { return }
        if older {
            let next = (recallIndex ?? -1) + 1
            guard next < messages.count else { return }
            recallIndex = next
            commitMessage = messages[next]
        } else if let index = recallIndex {
            // Past the newest: back to the empty box.
            recallIndex = index > 0 ? index - 1 : nil
            commitMessage = index > 0 ? messages[index - 1] : ""
        }
    }

    /// There is somewhere to push to.
    var hasRemote: Bool { branch.upstream != nil || branch.pushRemote != nil }

    var canPush: Bool {
        root != nil && !isPushing && (branch.ahead > 0 || (branch.upstream == nil && branch.pushRemote != nil))
    }

    func push() {
        guard let root, !isPushing else { return }
        isPushing = true
        notice = nil
        let state = branch
        Task {
            let result = await Git.push(state, in: root)
            isPushing = false
            if result.succeeded {
                notice = ("Pushed \(state.branch ?? "the branch")\(state.upstream.map { " to \($0)" } ?? (state.pushRemote.map { " to \($0)" } ?? "")).", false)
            } else {
                notice = (Self.explainPush(result.message), true)
            }
            await refreshNow()
        }
    }

    /// Pushes HEAD to another branch (new or existing) on `remote`.
    func push(to remote: String, branch target: String, setUpstream: Bool) {
        guard let root, !isPushing else { return }
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        isPushing = true
        notice = nil
        Task {
            if let problem = await Git.branchNameProblem(target, in: root) {
                isPushing = false
                notice = (problem, true)
                return
            }
            let result = await Git.push(to: remote, branch: target, setUpstream: setUpstream, in: root)
            isPushing = false
            if result.succeeded {
                notice = ("Pushed \(branch.branch ?? "HEAD") to \(remote)/\(target)\(setUpstream ? ", and it tracks it now" : "").", false)
            } else {
                notice = (Self.explainPush(result.message), true)
            }
            await refreshNow()
        }
    }

    /// For the push sheet: the remotes, and the branches on each.
    func pushTargets() async -> [(remote: String, branches: [String])] {
        guard let root else { return [] }
        var targets: [(remote: String, branches: [String])] = []
        for remote in await Git.remotes(in: root) {
            targets.append((remote, await Git.remoteBranches(of: remote, in: root)))
        }
        return targets
    }

    /// Checks a name for a new branch; nil when git accepts it.
    func branchNameProblem(_ name: String) async -> String? {
        guard let root else { return "No repository." }
        if localBranches.contains(name.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return "A branch with that name already exists."
        }
        return await Git.branchNameProblem(name, in: root)
    }

    /// Makes a branch from HEAD and switches to it, keeping every change. Returns the
    /// problem, if there was one, for the sheet to show.
    @discardableResult
    func createBranch(_ name: String) async -> String? {
        guard let root, !isChangingBranch else { return nil }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = await branchNameProblem(name) { return problem }
        isChangingBranch = true
        let result = await Git.createBranch(name, in: root)
        isChangingBranch = false
        await refreshNow()
        guard result.succeeded else { return result.message.isEmpty ? "Couldn't create the branch." : result.message }
        notice = ("Switched to a new branch, \(name).", false)
        return nil
    }

    func switchBranch(_ name: String) {
        guard let root, !isChangingBranch, name != branch.branch else { return }
        isChangingBranch = true
        notice = nil
        Task {
            let result = await Git.switchBranch(name, in: root)
            isChangingBranch = false
            if !result.succeeded, let folder = Self.worktreeFolder(in: result.message) ?? branchWorktrees[name] {
                notice = ("\(name) is checked out in another folder, \((folder as NSString).abbreviatingWithTildeInPath). Open that folder to work on it, or remove that worktree first.", true)
            } else {
                report(result, success: "Switched to \(name).")
            }
            await refreshNow()
        }
    }

    /// "fatal: 'x' is already used by worktree at '/path'" (or "checked out at"): the path.
    static func worktreeFolder(in message: String) -> String? {
        guard message.contains("worktree at") || message.contains("checked out at") else { return nil }
        let parts = message.components(separatedBy: "'")
        // The folder is the last quoted part.
        return parts.count >= 4 ? parts[parts.count - 2] : nil
    }

    /// Git's push errors, with the two common ones in plain words.
    static func explainPush(_ message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("terminal prompts disabled") || lower.contains("could not read username") {
            return "Git needs your credentials to push. Push once from a terminal (or set up a credential helper or SSH key), then try again."
        }
        if lower.contains("rejected") && (lower.contains("fetch first") || lower.contains("non-fast-forward")) {
            return "The remote has commits you don't have. Pull first, then push."
        }
        return message.isEmpty ? "The push failed." : message
    }

    private func report(_ result: GitResult, success: String?) {
        if result.succeeded {
            if let success { notice = (success, false) }
        } else {
            notice = (result.message, true)
        }
    }

    func dismissNotice() {
        notice = nil
    }

    // MARK: - Comments

    func addComment(_ comment: ReviewComment) {
        comments.append(comment)
    }

    func removeComment(_ id: UUID) {
        comments.removeAll { $0.id == id }
    }

    /// Every comment as one message for the agent, grouped by file.
    var commentsMessage: String {
        var lines = ["Review comments on your changes:"]
        let byFile = Dictionary(grouping: comments, by: \.path)
        for path in byFile.keys.sorted() {
            for comment in byFile[path, default: []].sorted(by: { $0.line < $1.line }) {
                lines.append("")
                lines.append("\(path):\(comment.line)\(comment.isRemovedLine ? " (removed line)" : "")")
                let code = comment.lineText.trimmingCharacters(in: .whitespaces)
                if !code.isEmpty { lines.append("> \(code)") }
                lines.append(comment.text)
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// One review per tab, kept while the app runs.
final class ReviewStore {
    static let shared = ReviewStore()
    private var models: [UUID: ReviewModel] = [:]

    func model(for tabID: UUID) -> ReviewModel {
        if let model = models[tabID] { return model }
        let model = ReviewModel(tabID: tabID)
        models[tabID] = model
        return model
    }
}

private extension Optional {
    func asyncFlatMap<T>(_ transform: (Wrapped) async -> T?) async -> T? {
        guard let self else { return nil }
        return await transform(self)
    }
}
