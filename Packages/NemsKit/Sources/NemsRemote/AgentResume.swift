import Foundation

/// Starting a coding agent again where it stopped, after the sessions were rebuilt.
public enum AgentResume {
    /// Claude Code's command to resume `session` (its id), or a fresh Claude Code when
    /// there's none to be sure of. Never `--continue`: that takes the newest conversation
    /// in the folder, which may be another pane's. The prompt it was started with (a
    /// helper's task) isn't sent again: the conversation already has it.
    public static func claude(_ command: String, session: String?) -> String {
        let base = withoutPrompt(command)
        guard let session, !session.isEmpty else { return base }
        return base + " --resume " + session
    }

    /// The session to resume: the one the agent's hooks named, while its log is still
    /// there; else, among the logs written in its folder while it ran, the only one.
    /// Several means other conversations ran there too, and which was this pane's
    /// can't be told, unless `newestOfSeveral` (resuming a search result: whatever
    /// ran there then).
    public static func claudeSession(named file: String?, candidates: [URL], newestOfSeveral: Bool = false,
                                     exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String? {
        if let file, file.hasSuffix(".jsonl"), exists(file) {
            return URL(filePath: file).deletingPathExtension().lastPathComponent
        }
        guard candidates.count == 1 || (newestOfSeveral && !candidates.isEmpty) else { return nil }
        return candidates.first?.deletingPathExtension().lastPathComponent
    }

    /// Claude Code's options that take a value, which can be a phrase (and so look like
    /// a prompt) when last.
    static let claudeOptionsWithValues: Set<String> = [
        "--append-system-prompt", "--system-prompt", "--allowedTools", "--allowed-tools",
        "--disallowedTools", "--disallowed-tools", "--agents", "--mcp-config", "--settings",
        "--model", "--fallback-model", "--permission-mode", "--add-dir", "--session-id",
        "--output-format", "--input-format", "--agent",
    ]

    /// The command without its last argument when that's a prompt: a phrase (it has a
    /// space or a line break), not an option or an option's value.
    public static func withoutPrompt(_ command: String) -> String {
        let words = shellWords(command)
        guard words.count >= 2, let last = words.last,
              !last.text.hasPrefix("-"), last.text.contains(where: \.isWhitespace) else { return command }
        let before = words[words.count - 2]
        if claudeOptionsWithValues.contains(before.text) { return command }
        return String(command[..<before.range.upperBound])
    }

    /// The words of a shell command as the shell reads them (quotes and `$'…'` taken
    /// off), with where each is in the command. Stops at an unterminated quote.
    static func shellWords(_ command: String) -> [(text: String, range: Range<String.Index>)] {
        var words: [(String, Range<String.Index>)] = []
        var index = command.startIndex
        func next() -> Character? {
            guard index < command.endIndex else { return nil }
            defer { index = command.index(after: index) }
            return command[index]
        }
        while index < command.endIndex {
            while index < command.endIndex, command[index].isWhitespace { index = command.index(after: index) }
            guard index < command.endIndex else { break }
            let start = index
            var text = ""
            word: while index < command.endIndex, !command[index].isWhitespace {
                let character = next()!
                switch character {
                case "'":
                    while let c = next() {
                        if c == "'" { continue word }
                        text.append(c)
                    }
                    return words
                case "$" where index < command.endIndex && command[index] == "'":
                    _ = next()
                    while let c = next() {
                        if c == "'" { continue word }
                        if c == "\\", let escaped = next() {
                            switch escaped {
                            case "n": text.append("\n")
                            case "t": text.append("\t")
                            default: text.append(escaped)
                            }
                        } else {
                            text.append(c)
                        }
                    }
                    return words
                case "\"":
                    while let c = next() {
                        if c == "\"" { continue word }
                        if c == "\\", let escaped = next() { text.append(escaped) } else { text.append(c) }
                    }
                    return words
                case "\\":
                    if let escaped = next() { text.append(escaped) }
                default:
                    text.append(character)
                }
            }
            words.append((text, start..<index))
        }
        return words
    }
}
