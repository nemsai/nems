import Foundation
import NemsProtocol

/// One command line in a workspace's history.
nonisolated struct HistoryEntry: Codable, Equatable, Sendable {
    var command: String
    var count: Int
    var lastRun: Date
    /// Folders it ran in, with how often (the most used few).
    var directories: [String: Int]
    /// Whether the last run failed.
    var lastFailed: Bool
}

/// A history search result.
struct HistoryMatch: Identifiable, Equatable {
    var workspaceID: UUID
    var entry: HistoryEntry
    var score: Double
    var id: String { workspaceID.uuidString + "\u{0}" + entry.command }
}

/// Command history shared by all tabs of a workspace, saved per workspace in
/// `history/<workspace id>.json`. Feeds the inline suggestion and the ⌃R search.
final class HistoryStore {
    static let shared = HistoryStore()

    static let maximumEntriesPerWorkspace = 5000

    private var entries: [UUID: [String: HistoryEntry]] = [:]
    /// What the user's shells remember on their own (see `ShellHistoryImporter`).
    private var shellHistory: [String: HistoryEntry] = [:]
    /// Stands for the shell's own history in search results.
    static let shellHistoryID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    private var pendingSaves: Set<UUID> = []
    private var saveTask: Task<Void, Never>?

    private static var folder: URL {
        NemsPaths.dataDirectory.appending(path: "history", directoryHint: .isDirectory)
    }

    private static func file(for workspace: UUID) -> URL {
        folder.appending(path: "\(workspace.uuidString).json")
    }

    private init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: url),
                  let list = try? decoder.decode([HistoryEntry].self, from: data) else { continue }
            entries[id] = Dictionary(list.map { ($0.command, $0) }, uniquingKeysWith: { first, _ in first })
        }
        reloadShellHistory()
    }

    /// Reads the shells' own history files in the background (they can be large).
    func reloadShellHistory() {
        let preferences = AppPreferences.shared
        guard preferences.usesShellHistory else {
            shellHistory = [:]
            return
        }
        let ignoreList = preferences.historyIgnorePatterns
        Task { @MainActor in
            let loaded = await Task.detached(priority: .utility) {
                ShellHistoryImporter.load(ignoreList: ignoreList)
            }.value
            self.shellHistory = AppPreferences.shared.usesShellHistory ? loaded : [:]
        }
    }

    var shellHistoryCount: Int { shellHistory.count }

    // MARK: - Recording

    /// Adds a finished command, unless it looks private or matches the ignore list.
    func record(_ command: ShellCommand, workspace: UUID, ignoreList: [String]) {
        let text = command.command.trimmingCharacters(in: .newlines)
        guard HistoryFilter.shouldSave(text, exitStatus: command.exitStatus, ignoreList: ignoreList) else { return }
        var entry = entries[workspace]?[text]
            ?? HistoryEntry(command: text, count: 0, lastRun: command.startedAt, directories: [:], lastFailed: false)
        entry.count += 1
        entry.lastRun = max(entry.lastRun, command.startedAt)
        entry.lastFailed = (command.exitStatus ?? 0) != 0
        if let directory = command.directory {
            entry.directories[directory, default: 0] += 1
            if entry.directories.count > 8,
               let rarest = entry.directories.min(by: { $0.value < $1.value })?.key, rarest != directory {
                entry.directories.removeValue(forKey: rarest)
            }
        }
        entries[workspace, default: [:]][text] = entry
        trim(workspace)
        scheduleSave(workspace)
    }

    /// Forgets one workspace's history, or everything.
    func clear(workspace: UUID? = nil) {
        let ids = workspace.map { [$0] } ?? Array(entries.keys)
        for id in ids {
            entries.removeValue(forKey: id)
            pendingSaves.remove(id)
            try? FileManager.default.removeItem(at: Self.file(for: id))
        }
    }

    var totalCount: Int { entries.values.reduce(0) { $0 + $1.count } }

    func count(for workspace: UUID) -> Int { entries[workspace]?.count ?? 0 }

    private func trim(_ workspace: UUID) {
        guard let list = entries[workspace], list.count > Self.maximumEntriesPerWorkspace else { return }
        let keep = list.values.sorted { $0.lastRun > $1.lastRun }.prefix(Self.maximumEntriesPerWorkspace * 9 / 10)
        entries[workspace] = Dictionary(keep.map { ($0.command, $0) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Suggesting

    /// The best command that starts with `prefix`: this workspace first, then the others.
    func suggestion(forPrefix prefix: String, workspace: UUID, directory: String?) -> String? {
        guard !prefix.isEmpty else { return nil }
        let now = Date()
        func best(in list: [String: HistoryEntry]) -> HistoryEntry? {
            list.values
                .filter { $0.command.count > prefix.count && $0.command.hasPrefix(prefix) }
                .max { rank($0, directory: directory, now: now) < rank($1, directory: directory, now: now) }
        }
        if let local = entries[workspace].flatMap(best) { return local.command }
        let others = entries.filter { $0.key != workspace }.values.compactMap(best)
        if let other = others.max(by: { rank($0, directory: directory, now: now) < rank($1, directory: directory, now: now) }) {
            return other.command
        }
        // Last, what the shell itself remembers.
        return best(in: shellHistory)?.command
    }

    /// The workspace's commands, newest first: those run in `directory` when there are
    /// any, else all of them.
    func recentCommands(workspace: UUID, directory: String?, limit: Int) -> [HistoryEntry] {
        let all = (entries[workspace] ?? [:]).values.sorted { $0.lastRun > $1.lastRun }
        let here = directory.map { folder in all.filter { $0.directories[folder] != nil } } ?? []
        return Array((here.isEmpty ? all : here).prefix(limit))
    }

    /// Fuzzy search over every workspace, ranked by match, recency, frequency and folder;
    /// commands from `workspace` rank higher.
    func search(_ query: String, workspace: UUID?, directory: String?, limit: Int = 60) -> [HistoryMatch] {
        let now = Date()
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        var results: [(match: HistoryMatch, tier: Int)] = []
        var sources = entries
        sources[Self.shellHistoryID] = shellHistory
        for (id, list) in sources {
            for entry in list.values {
                // How well it matches decides the order first; frecency only breaks ties.
                var tier = 0
                if !needle.isEmpty {
                    guard let found = Self.matchTier(needle, in: entry.command.lowercased()) else { continue }
                    tier = found
                }
                var score = rank(entry, directory: directory, now: now)
                if id == workspace { score += 2 }
                if id == Self.shellHistoryID { score -= 1 }
                results.append((HistoryMatch(workspaceID: id, entry: entry, score: score), tier))
            }
        }
        // The same command from several workspaces shows once, where it ranks best.
        var seen: Set<String> = []
        return results
            .sorted { lhs, rhs in
                if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                if lhs.match.score != rhs.match.score { return lhs.match.score > rhs.match.score }
                return lhs.match.entry.lastRun > rhs.match.entry.lastRun
            }
            .map(\.match)
            .filter { seen.insert($0.entry.command).inserted }
            .prefix(limit)
            .map { $0 }
    }

    /// Frecency: how often and how recently it ran, more so in this folder.
    private func rank(_ entry: HistoryEntry, directory: String?, now: Date) -> Double {
        let ageInDays = max(0, now.timeIntervalSince(entry.lastRun)) / 86_400
        var score = log2(1 + Double(entry.count)) + 4 * exp(-ageInDays / 3)
        if let directory, let uses = entry.directories[directory] {
            score += 1.5 + min(Double(uses), 5) * 0.2
        }
        if entry.lastFailed { score -= 1 }
        return score
    }

    /// How `haystack` matches `needle` (both lowercased), best first; nil for no match.
    /// 0 starts with it · 1 contains it at a word start · 2 contains it · 3 contains every
    /// word of it, in any order · 4 has its letters in order, close together.
    static func matchTier(_ needle: String, in haystack: String) -> Int? {
        if haystack.hasPrefix(needle) { return 0 }
        if let range = haystack.range(of: needle) {
            var start = range.lowerBound
            // Any later occurrence at a word start counts too.
            while true {
                if start == haystack.startIndex || haystack[haystack.index(before: start)].isWordSeparator { return 1 }
                guard let next = haystack.range(of: needle, range: haystack.index(after: start)..<haystack.endIndex) else { break }
                start = next.lowerBound
            }
            return 2
        }
        let words = needle.split(whereSeparator: \.isWhitespace)
        if words.count > 1, words.allSatisfy({ haystack.contains($0) }) { return 3 }
        // Scattered letters only for short typos, and only when they sit close together.
        let letters = Array(needle.filter { !$0.isWhitespace })
        guard letters.count >= 3, let span = shortestSpan(of: letters, in: Array(haystack)),
              span <= letters.count + max(2, letters.count / 2) else { return nil }
        return 4
    }

    /// Length of the shortest stretch of `haystack` holding `letters` in order.
    private static func shortestSpan(of letters: [Character], in haystack: [Character]) -> Int? {
        var best: Int?
        for start in haystack.indices where haystack[start] == letters[0] {
            var index = start
            var matched = 0
            while index < haystack.count, matched < letters.count {
                if haystack[index] == letters[matched] { matched += 1 }
                index += 1
            }
            guard matched == letters.count else { break }
            let span = index - start
            if best.map({ span < $0 }) ?? true { best = span }
        }
        return best
    }

    // MARK: - Saving

    private func scheduleSave(_ workspace: UUID) {
        pendingSaves.insert(workspace)
        guard saveTask == nil else { return }
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        for id in pendingSaves {
            let list = (entries[id] ?? [:]).values.sorted { $0.lastRun < $1.lastRun }
            guard let data = try? encoder.encode(list) else { continue }
            try? data.write(to: Self.file(for: id), options: .atomic)
        }
        pendingSaves.removeAll()
    }
}

private extension Character {
    var isWordSeparator: Bool {
        isWhitespace || "/-_.:=|&;".contains(self)
    }
}

/// Decides which commands stay out of history.
nonisolated enum HistoryFilter {
    /// Patterns of commands that carry secrets: tokens, passwords, keys, credentials in URLs.
    private static let secretPatterns: [NSRegularExpression] = [
        // KEY=value where the name says it is secret: export GITHUB_TOKEN=…, --password=…
        #"(?i)\b[a-z0-9_-]*(password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|credentials?)[a-z0-9_-]*\s*=\s*\S+"#,
        // Flags followed by a value: --password hunter2, --token abc
        #"(?i)(^|\s)--?(password|passwd|passphrase|token|secret|api-?key|auth-?token)\s+\S+"#,
        #"(?i)\bauthorization:\s*\S+"#,
        #"(?i)\bbearer\s+[a-z0-9._~+/-]{8,}"#,
        // Known token shapes.
        #"\bAKIA[0-9A-Z]{16}\b"#,
        #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
        #"\bglpat-[A-Za-z0-9_-]{20,}"#,
        #"\bsk-[A-Za-z0-9_-]{20,}"#,
        #"\bxox[abposr]-[A-Za-z0-9-]{10,}"#,
        #"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\."#,
        #"-----BEGIN [A-Z ]*PRIVATE KEY"#,
        // user:password@host in a URL.
        #"(?i)\b[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s@]+@"#,
        // mysql -pSECRET, sshpass -p SECRET
        #"(?i)\bmysql(dump|admin)?\b.*\s-p\S+"#,
        #"(?i)\bsshpass\b.*\s-p"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func looksSecret(_ command: String) -> Bool {
        let range = NSRange(command.startIndex..., in: command)
        return secretPatterns.contains { $0.firstMatch(in: command, range: range) != nil }
    }

    /// Whether `command` matches one line of the ignore list: a glob (`*`, `?`), or a
    /// plain word or prefix ("ssh" ignores "ssh my-host").
    static func isIgnored(_ command: String, by ignoreList: [String]) -> Bool {
        for raw in ignoreList {
            let pattern = raw.trimmingCharacters(in: .whitespaces)
            guard !pattern.isEmpty, !pattern.hasPrefix("#") else { continue }
            if pattern.contains("*") || pattern.contains("?") || pattern.contains("[") {
                if fnmatch(pattern, command, 0) == 0 { return true }
            } else if command == pattern || command.hasPrefix(pattern + " ") {
                return true
            }
        }
        return false
    }

    static func shouldSave(_ command: String, exitStatus: Int32?, ignoreList: [String]) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        // A leading space keeps a command out of history in every shell; so here too.
        guard !trimmed.isEmpty, !command.hasPrefix(" "), command.count <= 2000 else { return false }
        // Typos ("command not found") are not worth suggesting.
        guard exitStatus != 127 else { return false }
        return !looksSecret(command) && !isIgnored(trimmed, by: ignoreList)
    }
}
