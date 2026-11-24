import Foundation

/// Finds a question an agent ended its turn with ("Which option?", "Pick one:" followed by
/// choices). Agents often ask in plain text instead of an approval prompt; their screen
/// then looks finished, yet they are waiting for an answer.
public enum PendingQuestion {
    /// The question in the agent's last message above its input prompt, if any.
    public static func find(in screen: String) -> String? {
        let block = lastMessage(screen.components(separatedBy: "\n"))
        guard !block.isEmpty else { return nil }

        // Choices at the end, introduced by "…:" or "…?".
        let optionCount = block.reversed().prefix { isOption($0) }.count
        if optionCount >= 2, block.count > optionCount {
            let lead = block[block.count - optionCount - 1]
            if lead.hasSuffix(":") || lead.hasSuffix("?") { return lead }
        }
        if let last = block.last, last.hasSuffix("?") { return last }
        if let last = block.last?.lowercased(),
           asking.contains(where: { last.contains($0) }) {
            return block.last
        }
        return nil
    }

    /// The agent's last message above its input prompt, as text; nil when none shows.
    public static func lastMessageText(in screen: String) -> String? {
        let block = lastMessage(screen.components(separatedBy: "\n"))
        return block.isEmpty ? nil : block.joined(separator: "\n")
    }

    /// The question above a choice menu that's open on screen (Claude Code's questions:
    /// "Pick a fruit" over "❯ 1. Apple"): the agent is in the middle of its turn, waiting
    /// for a pick. Nil when no menu is open; "" when one is but its question isn't shown.
    public static func openMenu(in screen: String) -> String? {
        let lines = Array(screen.components(separatedBy: "\n").suffix(45))
        guard let cursor = lines.lastIndex(where: { isMenuCursor($0) }) else { return nil }
        // Up past the choices and the lines under each, to the question.
        var index = cursor - 1
        while index >= 0 {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isOption(menuText(trimmed)) || line.hasPrefix("   ") { index -= 1; continue }
            break
        }
        var question: [String] = []
        while index >= 0 {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            // A blank line, a rule or the questions' tab row ("←  ☐ Fruit  ✔ Submit  →").
            if trimmed.isEmpty || Region.isHorizontalRule(trimmed) || trimmed.hasPrefix("←") { break }
            question.append(trimmed)
            if question.count >= 6 { break }
            index -= 1
        }
        return question.reversed().joined(separator: "\n")
    }

    /// "❯ 1. Apple", "› 2. Yes": the menu's cursor on a numbered choice.
    private static func isMenuCursor(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, "❯›".contains(first) else { return false }
        return isOption(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
    }

    /// Without the cursor or scroll mark in front of a choice ("↓ 2. Pear").
    private static func menuText(_ trimmed: String) -> String {
        guard let first = trimmed.first, "❯›↑↓".contains(first) else { return trimmed }
        return trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
    }

    /// Phrases that ask for a decision even without a question mark.
    private static let asking = ["would you like", "do you want", "should i ", "which one", "pick one", "choose one", "please confirm", "your call"]

    /// The agent's last message: the lines above the input prompt, back to the previous
    /// message marker or prompt, without status and timing lines.
    private static func lastMessage(_ lines: [String]) -> [String] {
        guard let prompt = lines.lastIndex(where: { isPromptLine($0) }) else { return [] }
        var collected: [String] = []
        var index = prompt - 1
        // Skip what sits between the message and the prompt (timings, rules, blank lines).
        while index >= 0, isNoise(lines[index]) { index -= 1 }
        while index >= 0, collected.count < 24 {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if isPromptLine(lines[index]) { break }
            if let marker = markers.first(where: { line.hasPrefix($0) }) {
                let text = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { collected.append(text) }
                break
            }
            if !line.isEmpty, !isNoise(line) { collected.append(line) }
            index -= 1
        }
        return collected.reversed()
    }

    /// Where agents start a message: Codex "•", Claude Code "⏺", others "●".
    private static let markers = ["•", "⏺", "●", "◆"]

    private static func isPromptLine(_ line: String) -> Bool {
        // A menu's cursor on a choice ("❯ 1. Apple") isn't the input prompt.
        if isMenuCursor(line) { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return ["›", "❯", ">"].contains { trimmed == $0 || trimmed.hasPrefix($0 + " ") }
    }

    private static let timing = try! NSRegularExpression(pattern: #"^[\s✻✶✳✢✽·*]*\S+ for [<\d]"#)

    private static func isNoise(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || Region.isHorizontalRule(trimmed) { return true }
        let lower = trimmed.lowercased()
        if lower.contains("for shortcuts") || lower.contains("esc to") || lower.contains("tokens") { return true }
        // A working agent's status, not a message: Codex's tip under "• Working (15s • esc
        // to interrupt)", Claude Code's effort footer ("◐ medium · /effort").
        if trimmed.hasPrefix("└ Tip:") || lower.contains("to interrupt)") { return true }
        if let first = trimmed.first, "○◐◑◒◓".contains(first) { return true }
        return timing.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil
    }

    private static let option = try! NSRegularExpression(pattern: #"^(?:\d{1,2}|[a-hA-H])[.)]\s+\S"#)

    private static func isOption(_ line: String) -> Bool {
        option.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }
}
