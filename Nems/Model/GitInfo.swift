import Foundation

/// Reads the current git branch straight from `.git/HEAD`, without spawning git.
enum GitInfo {
    nonisolated static func branch(at folder: String) -> String? {
        var directory = URL(fileURLWithPath: folder, isDirectory: true)
        // Walk up so a workspace opened on a subfolder of a repo still shows its branch.
        for _ in 0..<32 {
            if let head = headFile(in: directory) {
                return parse(head: head)
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        return nil
    }

    private nonisolated static func headFile(in directory: URL) -> String? {
        let dotGit = directory.appending(path: ".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue {
            return try? String(contentsOf: dotGit.appending(path: "HEAD"), encoding: .utf8)
        }
        // Worktrees and submodules: `.git` is a file containing `gitdir: <path>`.
        guard let pointer = try? String(contentsOf: dotGit, encoding: .utf8),
              let range = pointer.range(of: "gitdir:") else { return nil }
        let gitDir = pointer[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = gitDir.hasPrefix("/") ? URL(fileURLWithPath: gitDir) : directory.appending(path: gitDir)
        return try? String(contentsOf: resolved.appending(path: "HEAD"), encoding: .utf8)
    }

    private nonisolated static func parse(head: String) -> String {
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ref: refs/heads/") {
            return String(trimmed.dropFirst("ref: refs/heads/".count))
        }
        if trimmed.hasPrefix("ref: ") {
            return String(trimmed.dropFirst(5))
        }
        // Detached HEAD: show the short hash.
        return String(trimmed.prefix(7))
    }
}
