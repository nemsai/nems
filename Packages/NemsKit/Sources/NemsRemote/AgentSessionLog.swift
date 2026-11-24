import Foundation

/// Where Claude Code, Codex and Grok keep the log of a session: for resuming one after a
/// restart (the app) and for the transcript on the phone (the server, which keeps
/// answering while the app is closed).
public enum AgentSessionLog {
    /// The log of the session `agent` ("claude", "codex", "grok") ran in `directory` between
    /// `startedAt` and `seenAt`: the newest written then, with some slack.
    #if os(macOS)
    public static func file(agent: String, directory: String?, startedAt: Date, seenAt: Date) -> URL? {
        let environment = ProcessInfo.processInfo.environment
        func folder(_ key: String) -> URL? { environment[key].flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) } }
        return file(agent: agent, directory: directory, startedAt: startedAt, seenAt: seenAt, home: FileManager.default.homeDirectoryForCurrentUser,
                    codexHome: folder("CODEX_HOME"), grokHome: folder("GROK_HOME"))
    }
    #endif

    /// The same, under another home folder (tests). `codexHome` is Codex's own folder
    /// when it isn't ~/.codex (CODEX_HOME), `grokHome` Grok's when it isn't ~/.grok
    /// (GROK_HOME).
    public static func file(agent: String, directory: String?, startedAt: Date, seenAt: Date, home: URL, codexHome: URL? = nil, grokHome: URL? = nil) -> URL? {
        switch agent {
        case "claude": claudeFile(directory: directory, startedAt: startedAt, seenAt: seenAt, home: home)
        case "codex": codexFile(directory: directory, startedAt: startedAt, seenAt: seenAt, root: (codexHome ?? home.appending(path: ".codex")).appending(path: "sessions"))
        case "grok": grokFile(directory: directory, startedAt: startedAt, seenAt: seenAt, root: (grokHome ?? home.appending(path: ".grok")).appending(path: "sessions"))
        default: nil
        }
    }

    /// Grok: ~/.grok/sessions/<folder, URL-encoded>/<id>/updates.jsonl (or under
    /// $GROK_HOME). A folder whose encoded name is too long is a slug and a hash with the
    /// real path in its `.cwd` file. A subagent's session (listed in another's
    /// `subagents/`) is left out: its parent is the pane's.
    static func grokFile(directory: String?, startedAt: Date, seenAt: Date, root: URL) -> URL? {
        guard let directory else { return nil }
        let wanted = canonicalPath(directory)
        // ASCII letters and digits and -._~ stay; the rest, "/" too, become %XX.
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var groups: [URL] = []
        for path in [directory, wanted] {
            guard let encoded = path.addingPercentEncoding(withAllowedCharacters: unreserved) else { continue }
            let folder = root.appending(path: encoded, directoryHint: .isDirectory)
            if !groups.contains(folder) { groups.append(folder) }
        }
        let all = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for folder in all where !groups.contains(folder) {
            guard let cwd = try? String(contentsOf: folder.appending(path: ".cwd"), encoding: .utf8) else { continue }
            if canonicalPath(cwd.trimmingCharacters(in: .whitespacesAndNewlines)) == wanted { groups.append(folder) }
        }
        let earliest = startedAt.addingTimeInterval(-60)
        let latest = seenAt.addingTimeInterval(15 * 60)
        var found: [(URL, Date)] = []
        var subagents = Set<String>()
        for group in groups {
            let sessions = (try? FileManager.default.contentsOfDirectory(at: group, includingPropertiesForKeys: nil)) ?? []
            for session in sessions {
                let children = (try? FileManager.default.contentsOfDirectory(atPath: session.appending(path: "subagents").path)) ?? []
                subagents.formUnion(children.map { ($0 as NSString).deletingPathExtension })
                let log = session.appending(path: "updates.jsonl")
                guard let modified = (try? log.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      modified >= earliest, modified <= latest else { continue }
                found.append((log, modified))
            }
        }
        return found.sorted { $0.1 > $1.1 }.map(\.0).first { !subagents.contains($0.deletingLastPathComponent().lastPathComponent) }
    }

    /// Claude Code: ~/.claude/projects/<folder, everything but letters and digits as ->/<id>.jsonl.
    static func claudeFile(directory: String?, startedAt: Date, seenAt: Date, home: URL) -> URL? {
        claudeFiles(directory: directory, startedAt: startedAt, seenAt: seenAt, home: home).first
    }

    /// Every Claude Code log written in `directory` while the command ran, newest first:
    /// more than one when several conversations ran there (two panes, or `/clear`).
    public static func claudeFiles(directory: String?, startedAt: Date, seenAt: Date, home: URL) -> [URL] {
        guard let directory else { return [] }
        let encoded = String(directory.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        let folder = home.appending(path: ".claude/projects/\(encoded)")
        return files(in: [folder], startedAt: startedAt, seenAt: seenAt)
    }

    /// Codex: ~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl (or under
    /// $CODEX_HOME), with the folder it ran in near the top.
    static func codexFile(directory: String?, startedAt: Date, seenAt: Date, root: URL) -> URL? {
        var folders: [URL] = []
        var day = Calendar.current.startOfDay(for: startedAt)
        while day <= seenAt, folders.count < 32 {
            let parts = Calendar.current.dateComponents([.year, .month, .day], from: day)
            folders.append(root.appending(path: String(format: "%04d/%02d/%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)))
            day = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? seenAt.addingTimeInterval(1)
        }
        return files(in: folders, startedAt: startedAt, seenAt: seenAt).first { url in
            guard let directory, let handle = try? FileHandle(forReadingFrom: url) else { return directory == nil }
            defer { try? handle.close() }
            // The session's first line can be long (Codex 0.16x writes its instructions there).
            let head = String(decoding: handle.readData(ofLength: 64 * 1024), as: UTF8.self)
            let wanted = canonicalPath(directory)
            return head.matches(of: /"cwd"\s*:\s*("(?:[^"\\]|\\.)*")/).contains { match in
                guard let cwd = (try? JSONSerialization.jsonObject(with: Data(match.output.1.utf8), options: .fragmentsAllowed)) as? String else { return false }
                return canonicalPath(cwd) == wanted
            }
        }
    }

    /// A folder as compared: a file:// URL as its path, symlinks (/tmp → /private/tmp)
    /// resolved, no trailing slash.
    static func canonicalPath(_ path: String) -> String {
        var path = path
        if path.hasPrefix("file://"), let url = URL(string: path) { path = url.path(percentEncoded: false) }
        let resolved = URL(filePath: path).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        return resolved.count > 1 && resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
    }

    /// The .jsonl files written while the command ran (with some slack), newest first.
    static func files(in folders: [URL], startedAt: Date, seenAt: Date) -> [URL] {
        let earliest = startedAt.addingTimeInterval(-60)
        let latest = seenAt.addingTimeInterval(15 * 60)
        var found: [(URL, Date)] = []
        for folder in folders {
            let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in urls where url.pathExtension == "jsonl" {
                guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      modified >= earliest, modified <= latest else { continue }
                found.append((url, modified))
            }
        }
        return found.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
