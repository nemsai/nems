import os
import Foundation

/// The output of one git command.
nonisolated struct GitResult: Sendable {
    var status: Int32
    var output: String
    var error: String
    /// The output went past the limit asked for, and the rest was dropped.
    var isTruncated = false
    var succeeded: Bool { status == 0 }
    /// What to show when it failed: git's message, else the output.
    var message: String {
        let text = error.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? output.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }
}

/// A changed file in the working tree, from `git status`.
nonisolated struct GitFileChange: Identifiable, Equatable, Sendable {
    /// Path from the repository root.
    var path: String
    /// Where a renamed file came from.
    var oldPath: String?
    /// Status in the index (staged) and in the working tree: `git status` letters.
    var index: Character
    var worktree: Character

    var id: String { path }

    enum Kind: Equatable, Sendable { case modified, added, deleted, renamed, untracked, conflicted }

    var kind: Kind {
        if index == "?" { return .untracked }
        if index == "U" || worktree == "U" || (index == "A" && worktree == "A") || (index == "D" && worktree == "D") { return .conflicted }
        if index == "R" || index == "C" { return .renamed }
        // "A" in the working tree: tracked with `git add -N`, nothing staged yet.
        if index == "A" || worktree == "A" { return .added }
        if index == "D" || worktree == "D" { return .deleted }
        return .modified
    }

    /// New to git: staged as added, or only marked as tracked (`git add -N`). Taking it
    /// out of the next commit must leave it tracked, not untracked again.
    var isNew: Bool { index == "A" || index == "R" || index == "C" || worktree == "A" }

    /// Everything in it is staged ("accepted").
    var isStaged: Bool { index != " " && index != "?" && worktree == " " }
    /// Some of it is staged.
    var hasStagedChanges: Bool { index != " " && index != "?" }

    /// A picture the Code panel shows instead of a diff. SVG isn't one: its text diff
    /// says more.
    var isImage: Bool {
        Self.imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp", "ico", "icns"]

    var fileName: String { (path as NSString).lastPathComponent }
    var folder: String {
        let folder = (path as NSString).deletingLastPathComponent
        return folder.isEmpty ? "" : folder + "/"
    }
}

/// A file's diff against HEAD, in hunks of lines.
nonisolated struct GitDiff: Equatable, Sendable {
    var hunks: [Hunk]
    var isBinary: Bool
    /// Cut short because the diff is very large.
    var isTruncated: Bool

    struct Hunk: Equatable, Sendable, Identifiable {
        var id: Int
        var header: String
        var lines: [Line]
    }

    struct Line: Equatable, Sendable, Identifiable {
        enum Kind: Equatable, Sendable { case context, added, removed, note }
        var id: Int
        var kind: Kind
        var text: String
        var oldNumber: Int?
        var newNumber: Int?
        /// Characters left out of a very long line (minified files): drawing a line of
        /// hundreds of thousands of characters would stall the app.
        var clipped = 0
    }

    /// Lines are cut at this length for display.
    static let lineLengthLimit = 2_000

    var additions: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .added }.count } }
    var deletions: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .removed }.count } }

    static let empty = GitDiff(hunks: [], isBinary: false, isTruncated: false)

    /// Parses `git diff` output (one file).
    static func parse(_ text: String, lineLimit: Int = 20_000, isOutputTruncated: Bool = false) -> GitDiff {
        var hunks: [Hunk] = []
        var isBinary = false
        var isTruncated = isOutputTruncated
        var oldLine = 0
        var newLine = 0
        var lineID = 0
        let hunkHeader = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$/
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if let match = line.wholeMatch(of: hunkHeader) {
                oldLine = Int(match.1) ?? 0
                newLine = Int(match.2) ?? 0
                hunks.append(Hunk(id: hunks.count, header: String(match.3).trimmingCharacters(in: .whitespaces), lines: []))
                continue
            }
            if hunks.isEmpty {
                if line.hasPrefix("Binary files") || line.hasPrefix("GIT binary patch") { isBinary = true }
                continue
            }
            if lineID >= lineLimit {
                isTruncated = true
                break
            }
            var entry: Line?
            if line.hasPrefix("+") {
                entry = Line(id: lineID, kind: .added, text: String(line.dropFirst()), oldNumber: nil, newNumber: newLine)
                newLine += 1
            } else if line.hasPrefix("-") {
                entry = Line(id: lineID, kind: .removed, text: String(line.dropFirst()), oldNumber: oldLine, newNumber: nil)
                oldLine += 1
            } else if line.hasPrefix(" ") {
                entry = Line(id: lineID, kind: .context, text: String(line.dropFirst()), oldNumber: oldLine, newNumber: newLine)
                oldLine += 1
                newLine += 1
            } else if line.hasPrefix("\\") {
                entry = Line(id: lineID, kind: .note, text: String(line.dropFirst(2)), oldNumber: nil, newNumber: nil)
            }
            if var entry {
                if entry.text.count > lineLengthLimit {
                    entry.clipped = entry.text.count - lineLengthLimit
                    entry.text = String(entry.text.prefix(lineLengthLimit))
                }
                hunks[hunks.count - 1].lines.append(entry)
                lineID += 1
            }
        }
        return GitDiff(hunks: hunks, isBinary: isBinary, isTruncated: isTruncated)
    }
}

/// Where the branch stands against its remote.
nonisolated struct GitBranchState: Equatable, Sendable {
    var branch: String?
    var upstream: String?
    var ahead = 0
    var behind = 0
    /// The remote to push a branch without an upstream to ("origin").
    var pushRemote: String?
    /// The repository has a commit (`git init` alone makes none).
    var hasCommits = true
}

/// Runs git in a repository. Everything runs off the main thread.
nonisolated enum Git {
    /// The tree of a repository without commits, to diff against before the first one.
    static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    /// Git runs on its own threads, a few commands at a time. Waiting on a process blocks
    /// its thread; on Swift's shared threads, a burst of git (switching workspaces fast)
    /// held up every other task in the app.
    private static let queue = DispatchQueue(label: "dev.nems.git", qos: .userInitiated, attributes: .concurrent)
    private static let slots = DispatchSemaphore(value: 4)

    /// Runs `git <arguments>` in `directory`. Output past `outputLimit` bytes is dropped.
    static func run(_ arguments: [String], in directory: String, outputLimit: Int? = nil) async -> GitResult {
        await withCheckedContinuation { continuation in
            queue.async {
                slots.wait()
                let result = runNow(arguments, in: directory, outputLimit: outputLimit)
                slots.signal()
                continuation.resume(returning: result)
            }
        }
    }

    /// Work too heavy for the main thread (parsing a big diff), on git's threads.
    static func background<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    private static func runNow(_ arguments: [String], in directory: String, outputLimit: Int?) -> GitResult {
        let raw = capture(arguments, in: directory, outputLimit: outputLimit)
        return GitResult(
            status: raw.status,
            output: String(decoding: raw.output, as: UTF8.self),
            error: String(decoding: raw.error, as: UTF8.self),
            isTruncated: raw.isTruncated
        )
    }

    /// The bytes `git <arguments>` prints (a file's content, which may not be text); nil
    /// when git fails or prints more than `limit`.
    static func data(_ arguments: [String], in directory: String, limit: Int) async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async {
                slots.wait()
                let raw = capture(arguments, in: directory, outputLimit: limit)
                slots.signal()
                continuation.resume(returning: raw.status == 0 && !raw.isTruncated ? raw.output : nil)
            }
        }
    }

    private static func capture(_ arguments: [String], in directory: String, outputLimit: Int?) -> (status: Int32, output: Data, error: Data, isTruncated: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return (-1, Data(), Data("Couldn't run git: \(error.localizedDescription)".utf8), false)
        }
        // Both pipes are drained at once, so a chatty command can't fill one and stall.
        var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        var outputData = Data()
        var isTruncated = false
        let reader = output.fileHandleForReading
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            outputData.append(chunk)
            if let outputLimit, outputData.count > outputLimit {
                // Enough to show; the rest isn't read, and git is stopped.
                isTruncated = true
                outputData = outputData.prefix(outputLimit)
                process.terminate()
                break
            }
        }
        group.wait()
        process.waitUntilExit()
        return (isTruncated ? 0 : process.terminationStatus, outputData, errorData, isTruncated)
    }

    /// The app's environment with the login shell's PATH, so hooks find their tools
    /// (husky, node…); git never asks for a password in a terminal that isn't there, and
    /// reading status never takes the index lock an agent's git might need.
    private static let environment: [String: String] = {
        var environment = ProcessInfo.processInfo.environment
        if let path = loginShellPath { environment["PATH"] = path }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["LC_ALL"] = "C"
        return environment
    }()

    /// The PATH the user's terminal has (the app's own is the bare system one), read once:
    /// from an interactive login shell, since many add tools in ~/.zshrc (~/.local/bin,
    /// where Claude Code installs), plus the usual install folders in case that fails.
    static let loginShellPath: String? = {
        let home = NSHomeDirectory()
        var folders = loginPath()?.split(separator: ":").map(String.init) ?? []
        let usual = ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.bun/bin", "\(home)/.npm-global/bin", "/usr/bin", "/bin"]
        for folder in usual where !folders.contains(folder) { folders.append(folder) }
        return folders.joined(separator: ":")
    }()

    private static func loginPath() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let marker = "__NEMS_PATH__"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // Interactive, so ~/.zshrc / ~/.bashrc run too; markers pick PATH out of anything
        // those print.
        process.arguments = ["-i", "-l", "-c", "printf '\(marker)%s\(marker)' \"$PATH\""]
        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        guard (try? process.run()) != nil else { return nil }
        // Read as it comes: a job a startup script leaves running can hold the pipe open.
        let collected = OSAllocatedUnfairLock(initialState: Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            collected.withLock { $0.append(chunk) }
        }
        defer { output.fileHandleForReading.readabilityHandler = nil }
        // A slow startup script must not hold git up for long.
        let deadline = Date().addingTimeInterval(4)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning {
            process.terminate()
            return nil
        }
        usleep(50_000)
        let text = String(decoding: collected.withLock { $0 }, as: UTF8.self)
        let parts = text.components(separatedBy: marker)
        guard parts.count >= 3 else { return nil }
        let path = parts[parts.count - 2]
        return path.isEmpty ? nil : path
    }

    // MARK: - Reading

    /// The repository that contains `directory`, if any.
    static func root(of directory: String) async -> String? {
        let result = await run(["rev-parse", "--show-toplevel"], in: directory)
        guard result.succeeded else { return nil }
        let root = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return root.isEmpty ? nil : root
    }

    /// The changed files, line counts and branch, parsed off the main thread.
    static func snapshot(in root: String) async -> GitSnapshot {
        let base = await hasHead(in: root) ? "HEAD" : emptyTree
        async let status = run(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: root)
        // With -z, a rename has an empty path followed by the old and the new path.
        async let numstat = run(["diff", base, "--numstat", "--find-renames", "-z"], in: root)
        async let state = branchState(in: root)
        async let branches = localBranchList(in: root)
        let (statusResult, numstatResult, branch, (localBranches, worktrees)) = await (status, numstat, state, branches)
        return await background {
            var hasher = Hasher()
            hasher.combine(statusResult.output)
            hasher.combine(numstatResult.output)
            hasher.combine(branch.branch)
            hasher.combine(branch.upstream)
            hasher.combine(branch.ahead)
            hasher.combine(branch.behind)
            hasher.combine(branch.pushRemote)
            hasher.combine(localBranches)
            hasher.combine(worktrees)
            return GitSnapshot(
                files: statusResult.succeeded ? parseStatus(statusResult.output) : [],
                lineCounts: parseNumstat(numstatResult.output),
                branch: branch,
                localBranches: localBranches,
                branchWorktrees: worktrees,
                signature: hasher.finalize()
            )
        }
    }

    static func parseStatus(_ output: String) -> [GitFileChange] {
        var changes: [GitFileChange] = []
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        while let field = fields.next() {
            guard field.count > 3 else { continue }
            let index = field[field.startIndex]
            let worktree = field[field.index(after: field.startIndex)]
            let path = String(field.dropFirst(3))
            // A rename is followed by the path it came from.
            let oldPath = index == "R" || index == "C" ? fields.next().map(String.init) : nil
            changes.append(GitFileChange(path: path, oldPath: oldPath, index: index, worktree: worktree))
        }
        return changes.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func parseNumstat(_ output: String) -> [String: GitLineCount] {
        var counts: [String: GitLineCount] = [:]
        var fields = output.split(separator: "\0", omittingEmptySubsequences: false).makeIterator()
        while let field = fields.next() {
            let parts = field.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            var path = String(parts[2])
            if path.isEmpty {
                _ = fields.next()
                path = fields.next().map(String.init) ?? ""
            }
            guard !path.isEmpty else { continue }
            counts[path] = GitLineCount(added: Int(parts[0]) ?? 0, removed: Int(parts[1]) ?? 0)
        }
        return counts
    }

    /// The file's changes against HEAD, staged or not, ready to draw; nil when they are
    /// the same as the document with `signature` (nothing to redraw).
    static func document(of file: GitFileChange, in root: String, unlessSignature previous: Int?) async -> DiffDocument? {
        let result = await diffOutput(of: file, in: root)
        return await background {
            var hasher = Hasher()
            hasher.combine(file.path)
            hasher.combine(result.output)
            let signature = hasher.finalize()
            guard signature != previous else { return nil }
            let diff = GitDiff.parse(result.output, isOutputTruncated: result.isTruncated)
            return DiffDocument(path: file.path, diff: diff, signature: signature)
        }
    }

    /// The file's diff against HEAD, parsed, without the highlighting `document` adds
    /// (for the phone, which colors code itself).
    static func diff(of file: GitFileChange, in root: String) async -> GitDiff {
        let result = await diffOutput(of: file, in: root)
        return await background { GitDiff.parse(result.output, isOutputTruncated: result.isTruncated) }
    }

    /// An image's bytes before (at HEAD) and now (in the working tree); nil where it
    /// doesn't exist (added, deleted) or is too big to show.
    static func imageVersions(of file: GitFileChange, in root: String) async -> (before: Data?, after: Data?) {
        let limit = 64 * 1024 * 1024
        var before: Data?
        if file.kind != .untracked, file.kind != .added, await hasHead(in: root) {
            before = await data(["show", "HEAD:\(file.oldPath ?? file.path)"], in: root, limit: limit)
        }
        var after: Data?
        if file.kind != .deleted {
            let url = URL(fileURLWithPath: root).appendingPathComponent(file.path)
            after = await background {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                return size <= limit ? try? Data(contentsOf: url) : nil
            }
        }
        return (before, after)
    }

    private static func diffOutput(of file: GitFileChange, in root: String) async -> GitResult {
        if file.kind == .untracked {
            // Not known to git: compared with nothing (exits 1 when there is a difference).
            return await run(["diff", "--no-index", "--no-color", "--no-ext-diff", "--", "/dev/null", file.path], in: root, outputLimit: diffOutputLimit)
        }
        let base = await hasHead(in: root) ? "HEAD" : emptyTree
        var paths = [file.path]
        if let old = file.oldPath { paths.insert(old, at: 0) }
        return await run(["diff", base, "--no-color", "--no-ext-diff", "--find-renames", "-U3", "--"] + paths, in: root, outputLimit: diffOutputLimit)
    }

    /// More than this much diff for one file is cut (generated and minified files).
    private static let diffOutputLimit = 4 * 1024 * 1024

    static func hasHead(in root: String) async -> Bool {
        await run(["rev-parse", "--verify", "--quiet", "HEAD"], in: root).succeeded
    }

    static func branchState(in root: String) async -> GitBranchState {
        var state = GitBranchState()
        state.hasCommits = await hasHead(in: root)
        let branch = await run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: root)
        state.branch = branch.succeeded ? branch.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let upstream = await run(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], in: root)
        if upstream.succeeded {
            state.upstream = upstream.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let counts = await run(["rev-list", "--left-right", "--count", "@{upstream}...HEAD"], in: root)
            let numbers = counts.output.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
            if numbers.count == 2 {
                state.behind = numbers[0]
                state.ahead = numbers[1]
            }
        } else {
            let remotes = await run(["remote"], in: root).output.split(separator: "\n").map(String.init)
            state.pushRemote = remotes.contains("origin") ? "origin" : remotes.first
            // Without an upstream, everything on the branch is still to push.
            if state.pushRemote != nil, state.hasCommits { state.ahead = max(state.ahead, 1) }
        }
        return state
    }

    // MARK: - Changing

    /// Stages the file's changes ("accept").
    static func stage(_ file: GitFileChange, in root: String) async -> GitResult {
        var paths = [file.path]
        if let old = file.oldPath { paths.append(old) }
        return await run(["add", "-A", "--"] + paths, in: root)
    }

    /// Stages many paths at once; they go to git in a file, not on the command line,
    /// which has a length limit.
    static func stage(paths: [String], in root: String) async -> GitResult {
        await withPathList(paths) { list in await run(["add", "-A", "--pathspec-from-file=\(list)", "--pathspec-file-nul"], in: root) }
    }

    /// Starts tracking new files without staging their content (`git add -N`): they show
    /// with the other tracked changes, for accepting one by one.
    static func track(paths: [String], in root: String) async -> GitResult {
        await withPathList(paths) { list in await run(["add", "-N", "--pathspec-from-file=\(list)", "--pathspec-file-nul"], in: root) }
    }

    /// Runs `work` with a file listing `paths` (NUL-separated), removed afterwards.
    private static func withPathList(_ paths: [String], _ work: (String) async -> GitResult) async -> GitResult {
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("nems-stage-\(UUID().uuidString)")
        do {
            try Data((paths.joined(separator: "\0") + "\0").utf8).write(to: list)
        } catch {
            return GitResult(status: 1, output: "", error: "Couldn't stage the files: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: list) }
        return await work(list.path)
    }

    static func unstage(_ file: GitFileChange, in root: String) async -> GitResult {
        var paths = [file.path]
        if let old = file.oldPath { paths.append(old) }
        let result = await hasHead(in: root)
            ? await run(["reset", "-q", "HEAD", "--"] + paths, in: root)
            : await run(["rm", "--cached", "-q", "--"] + paths, in: root)
        // A new file would be untracked again: it stays tracked, just not staged.
        guard result.succeeded, file.isNew else { return result }
        return await run(["add", "-N", "--", file.path], in: root)
    }

    /// The messages of the last commits on HEAD, newest first, without repeats.
    static func recentCommitMessages(in root: String, limit: Int = 50) async -> [String] {
        let result = await run(["log", "-n", "\(limit)", "--format=%B%x00"], in: root, outputLimit: 256 * 1024)
        guard result.succeeded else { return [] }
        var seen = Set<String>()
        return result.output
            .split(separator: "\0")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Empties the index back to HEAD; the working tree keeps every change, and `newFiles`
    /// stay tracked.
    static func unstageAll(keepingTracked newFiles: [String], in root: String) async -> GitResult {
        let result = await hasHead(in: root)
            ? await run(["reset", "-q", "HEAD"], in: root)
            : await run(["rm", "--cached", "-r", "-q", "."], in: root)
        guard result.succeeded, !newFiles.isEmpty else { return result }
        return await track(paths: newFiles, in: root)
    }

    /// Stages every change to tracked files; untracked ones are left alone.
    static func stageTracked(in root: String) async -> GitResult {
        await run(["add", "-u"], in: root)
    }

    /// Puts the file back as it is in HEAD. Files that aren't in HEAD go to the Trash.
    static func revert(_ file: GitFileChange, in root: String) async -> GitResult {
        let fullPath = (root as NSString).appendingPathComponent(file.path)
        switch file.kind {
        case .untracked:
            return trash(fullPath)
        case .added:
            let result = await run(["rm", "--cached", "-q", "--force", "--", file.path], in: root)
            guard result.succeeded else { return result }
            return trash(fullPath)
        case .renamed:
            if let old = file.oldPath {
                let restored = await run(["restore", "--source=HEAD", "--staged", "--worktree", "--", old], in: root)
                guard restored.succeeded else { return restored }
            }
            let removed = await run(["rm", "--cached", "-q", "--force", "--", file.path], in: root)
            guard removed.succeeded else { return removed }
            return trash(fullPath)
        default:
            return await run(["restore", "--source=HEAD", "--staged", "--worktree", "--", file.path], in: root)
        }
    }

    private static func trash(_ path: String) -> GitResult {
        guard FileManager.default.fileExists(atPath: path) else { return GitResult(status: 0, output: "", error: "") }
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            return GitResult(status: 0, output: "", error: "")
        } catch {
            return GitResult(status: 1, output: "", error: "Couldn't move \((path as NSString).lastPathComponent) to the Trash: \(error.localizedDescription)")
        }
    }

    /// Commits what is staged; with `all`, stages every tracked change first (untracked
    /// files go in only once tracked with +).
    static func commit(message: String, all: Bool, in root: String) async -> GitResult {
        if all {
            let staged = await stageTracked(in: root)
            guard staged.succeeded else { return staged }
        } else if await run(["diff", "--cached", "--quiet"], in: root).succeeded {
            // Checked against the index now, not the last refresh: never commit what the
            // user didn't choose.
            return GitResult(status: 1, output: "", error: "Nothing is staged. Accept the files to commit, or use Commit All.")
        }
        return await run(["commit", "-m", message], in: root)
    }

    /// Commits exactly `paths` as they are in the working tree, new and deleted files
    /// included (a rename needs both its paths). Whatever else is staged stays staged.
    static func commit(message: String, paths: [String], in root: String) async -> GitResult {
        guard !paths.isEmpty else { return GitResult(status: 1, output: "", error: "Choose the files to commit.") }
        let staged = await stage(paths: paths, in: root)
        guard staged.succeeded else { return staged }
        return await withPathList(paths) { list in
            await run(["commit", "-m", message, "--pathspec-from-file=\(list)", "--pathspec-file-nul"], in: root)
        }
    }

    // MARK: - Branches

    /// The local branches, most recently committed to first.
    static func localBranches(in root: String) async -> [String] {
        await localBranchList(in: root).names
    }

    /// Local branches, most recent first, and the ones checked out in another worktree
    /// (branch → its folder): git won't switch to those here.
    static func localBranchList(in root: String) async -> (names: [String], worktrees: [String: String]) {
        let result = await run(["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)%09%(worktreepath)", "refs/heads"], in: root, outputLimit: 256 * 1024)
        guard result.succeeded else { return ([], [:]) }
        let here = (root as NSString).resolvingSymlinksInPath
        var names: [String] = []
        var worktrees: [String: String] = [:]
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = parts.first.map(String.init), !name.isEmpty else { continue }
            names.append(name)
            if parts.count > 1 {
                let path = String(parts[1])
                if !path.isEmpty, (path as NSString).resolvingSymlinksInPath != here { worktrees[name] = path }
            }
        }
        return (names, worktrees)
    }

    static func remotes(in root: String) async -> [String] {
        let result = await run(["remote"], in: root)
        guard result.succeeded else { return [] }
        let remotes = result.output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        // "origin" first: it's the one people mean.
        return remotes.filter { $0 == "origin" } + remotes.filter { $0 != "origin" }
    }

    /// The branches git knows on `remote` (as of the last fetch), without the remote's name.
    static func remoteBranches(of remote: String, in root: String) async -> [String] {
        let result = await run(["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/remotes/\(remote)"], in: root, outputLimit: 256 * 1024)
        guard result.succeeded else { return [] }
        let prefix = remote + "/"
        return result.output.split(separator: "\n").compactMap { line in
            guard line.hasPrefix(prefix) else { return nil }
            let name = String(line.dropFirst(prefix.count))
            return name == "HEAD" || name.isEmpty ? nil : name
        }
    }

    /// Git's own check of a new branch name; nil when it's fine.
    static func branchNameProblem(_ name: String, in root: String) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a branch name." }
        let isValid = await run(["check-ref-format", "--branch", trimmed], in: root).succeeded
        if trimmed.hasPrefix("-") || !isValid {
            return "“\(trimmed)” isn't a valid branch name."
        }
        return nil
    }

    /// Makes a branch at HEAD and switches to it; the working tree keeps every change.
    static func createBranch(_ name: String, in root: String) async -> GitResult {
        await run(["switch", "-c", name], in: root)
    }

    static func switchBranch(_ name: String, in root: String) async -> GitResult {
        await run(["switch", name], in: root)
    }

    /// Pushes HEAD to `branch` on `remote`, whatever the current branch is called; with
    /// `setUpstream`, the current branch tracks it from then on.
    static func push(to remote: String, branch: String, setUpstream: Bool, in root: String) async -> GitResult {
        await run(["push"] + (setUpstream ? ["-u"] : []) + [remote, "HEAD:refs/heads/\(branch)"], in: root)
    }

    /// Pushes the branch; one without an upstream gets one on `remote`.
    static func push(_ state: GitBranchState, in root: String) async -> GitResult {
        if state.upstream != nil {
            // Tracking a branch of another name ("Push to Another Branch" with tracking):
            // plain `git push` refuses that by default, so the target is named.
            if let branch = state.branch {
                let remote = await run(["config", "--get", "branch.\(branch).remote"], in: root).output.trimmingCharacters(in: .whitespacesAndNewlines)
                let merge = await run(["config", "--get", "branch.\(branch).merge"], in: root).output.trimmingCharacters(in: .whitespacesAndNewlines)
                if !remote.isEmpty, remote != ".", merge.hasPrefix("refs/heads/"), merge != "refs/heads/\(branch)" {
                    return await run(["push", remote, "HEAD:\(merge)"], in: root)
                }
            }
            return await run(["push"], in: root)
        }
        guard let remote = state.pushRemote else {
            return GitResult(status: 1, output: "", error: "This repository has no remote to push to.")
        }
        return await run(["push", "-u", remote, "HEAD"], in: root)
    }
}
