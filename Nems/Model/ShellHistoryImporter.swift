import Foundation

/// Reads the history the user's shells already keep (`~/.zsh_history`, `~/.bash_history`,
/// fish's history), so suggestions work from the first keystroke instead of only after
/// Nems has seen commands run. Read at launch and never written.
enum ShellHistoryImporter {
    /// Commands with how often and (roughly) when they last ran.
    nonisolated static func load(ignoreList: [String], limit: Int = 10_000) -> [String: HistoryEntry] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var commands: [(command: String, date: Date?)] = []
        let sources: [(String, (Data) -> [(String, Date?)])] = [
            (".bash_history", parseBash),
            (".zsh_history", parseZsh),
            (".local/share/fish/fish_history", parseFish),
        ]
        for (path, parse) in sources {
            let url = home.appending(path: path)
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            let parsed = parse(data)
            // Lines without a timestamp count back from the file's last change, newest last.
            for (index, item) in parsed.enumerated() {
                let estimated = modified.addingTimeInterval(-Double(parsed.count - index) * 60)
                commands.append((item.0, item.1 ?? estimated))
            }
        }

        var entries: [String: HistoryEntry] = [:]
        for (raw, date) in commands {
            let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard HistoryFilter.shouldSave(command, exitStatus: nil, ignoreList: ignoreList) else { continue }
            let when = date ?? .distantPast
            if var entry = entries[command] {
                entry.count += 1
                entry.lastRun = max(entry.lastRun, when)
                entries[command] = entry
            } else {
                entries[command] = HistoryEntry(command: command, count: 1, lastRun: when, directories: [:], lastFailed: false)
            }
        }
        guard entries.count > limit else { return entries }
        let kept = entries.values.sorted { $0.lastRun > $1.lastRun }.prefix(limit)
        return Dictionary(kept.map { ($0.command, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// One command per line; `#<epoch>` lines (HISTTIMEFORMAT) date the next one.
    nonisolated private static func parseBash(_ data: Data) -> [(String, Date?)] {
        var result: [(String, Date?)] = []
        var date: Date?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("#"), let seconds = TimeInterval(line.dropFirst()) {
                date = Date(timeIntervalSince1970: seconds)
                continue
            }
            result.append((String(line), date))
            date = nil
        }
        return result
    }

    /// Plain lines, or EXTENDED_HISTORY's `: <epoch>:<duration>;<command>`. A line ending in
    /// a backslash continues the command. zsh "metafies" bytes ≥ 0x80: 0x83 then byte ^ 0x20.
    nonisolated private static func parseZsh(_ data: Data) -> [(String, Date?)] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(data.count)
        var iterator = data.makeIterator()
        while let byte = iterator.next() {
            if byte == 0x83, let next = iterator.next() {
                bytes.append(next ^ 0x20)
            } else {
                bytes.append(byte)
            }
        }
        var result: [(String, Date?)] = []
        var pending: String?
        var pendingDate: Date?
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            var text = String(line)
            var date: Date?
            if pending == nil, text.hasPrefix(": "), let semicolon = text.firstIndex(of: ";") {
                let header = text[text.index(text.startIndex, offsetBy: 2)..<semicolon]
                if let seconds = header.split(separator: ":").first.flatMap({ TimeInterval($0) }) {
                    date = Date(timeIntervalSince1970: seconds)
                }
                text = String(text[text.index(after: semicolon)...])
            }
            if text.hasSuffix("\\") {
                pending = (pending.map { $0 + "\n" } ?? "") + text.dropLast()
                if pendingDate == nil { pendingDate = date }
                continue
            }
            let command = pending.map { $0 + "\n" + text } ?? text
            result.append((command, pendingDate ?? date))
            pending = nil
            pendingDate = nil
        }
        return result.filter { !$0.0.isEmpty }
    }

    /// fish's YAML-like format: `- cmd: <command>` then `  when: <epoch>`.
    nonisolated private static func parseFish(_ data: Data) -> [(String, Date?)] {
        var result: [(String, Date?)] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("- cmd: ") {
                let command = String(line.dropFirst(7))
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\\\", with: "\\")
                result.append((command, nil))
            } else if line.hasPrefix("  when: "), let seconds = TimeInterval(line.dropFirst(8)), !result.isEmpty {
                result[result.count - 1].1 = Date(timeIntervalSince1970: seconds)
            }
        }
        return result
    }
}
