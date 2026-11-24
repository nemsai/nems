import Foundation

/// The parts of the screen a manifest rule can look at. Mirrors herdr's region functions.
enum Region {
    static func text(_ spec: String, screen: String, title: String, progress: String) -> String {
        switch spec {
        case "osc_title": return title
        case "osc_progress": return progress
        default: break
        }
        let lines = screen.components(separatedBy: "\n")
        switch spec {
        case "whole_recent": return screen
        case "after_last_prompt_marker": return afterLastPromptMarker(lines)
        case "before_current_prompt_marker": return beforeCurrentPromptMarker(lines)
        case "whole_recent_without_current_prompt_marker":
            return currentPromptIndex(lines) == nil ? screen : ""
        case "current_prompt_block_marker": return currentPromptBlockMarker(lines) ?? ""
        case "after_current_prompt_block_marker": return afterCurrentPromptBlockMarker(lines) ?? ""
        case "prompt_box_body": return promptBoxBody(lines) ?? ""
        case "above_prompt_box": return abovePromptBox(lines)
        case "last_non_empty_above_prompt_box":
            return lastNonEmptyLine(abovePromptBox(lines).components(separatedBy: "\n"))
        case "after_last_horizontal_rule": return afterLastHorizontalRule(lines)
        default:
            if let count = count(spec, "bottom_lines") {
                return join(lines.suffix(count))
            }
            if let count = count(spec, "bottom_non_empty_lines") {
                return bottomNonEmpty(lines, count)
            }
            if let count = count(spec, "top_non_empty_lines"), count > 0 {
                return topNonEmpty(lines, count)
            }
            return ""
        }
    }

    private static func count(_ spec: String, _ name: String) -> Int? {
        guard spec.hasPrefix(name + "("), spec.hasSuffix(")") else { return nil }
        return Int(spec.dropFirst(name.count + 1).dropLast())
    }

    private static func join<S: Sequence>(_ lines: S) -> String where S.Element == String {
        lines.joined(separator: "\n")
    }

    private static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func bottomNonEmpty(_ lines: [String], _ count: Int) -> String {
        let nonEmpty = lines.indices.filter { !isBlank(lines[$0]) }
        guard let start = nonEmpty.suffix(count).first else { return "" }
        return join(lines[start...])
    }

    private static func topNonEmpty(_ lines: [String], _ count: Int) -> String {
        let nonEmpty = lines.indices.filter { !isBlank(lines[$0]) }
        guard let end = nonEmpty.prefix(count).last else { return "" }
        return join(lines[...end]) + "\n"
    }

    static func isHorizontalRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let ruleCount = trimmed.prefix { $0 == "─" }.count
        guard ruleCount > 0 else { return false }
        let suffix = trimmed.dropFirst(ruleCount).trimmingCharacters(in: .whitespaces)
        return suffix.isEmpty || ruleCount >= 3
    }

    private static func afterLastHorizontalRule(_ lines: [String]) -> String {
        guard let index = lines.lastIndex(where: isHorizontalRule) else { return join(lines) }
        return join(lines[(index + 1)...])
    }

    private static func lastNonEmptyLine(_ lines: [String]) -> String {
        lines.last { !isBlank($0) } ?? ""
    }

    /// The second horizontal rule from the bottom is the prompt box's top border.
    private static func promptBoxTopIndex(_ lines: [String]) -> Int? {
        var borders = 0
        for index in lines.indices.reversed() where isHorizontalRule(lines[index]) {
            borders += 1
            if borders == 2 { return index }
        }
        return nil
    }

    private static func promptBoxBody(_ lines: [String]) -> String? {
        guard let top = promptBoxTopIndex(lines) else { return nil }
        let rest = lines[(top + 1)...]
        let end = rest.firstIndex(where: isHorizontalRule) ?? lines.endIndex
        return join(lines[(top + 1)..<end]) + (end < lines.endIndex ? "\n" : "")
    }

    private static func abovePromptBox(_ lines: [String]) -> String {
        guard let top = promptBoxTopIndex(lines) else { return join(lines) }
        return join(lines[..<top]) + (top > 0 ? "\n" : "")
    }

    // Codex marks its prompt with "›" and finished blocks with "•", "■", "✗", "✓".

    private static func isCodexPrompt(_ line: String) -> Bool {
        line == "›" || line.hasPrefix("› ")
    }

    private static func isCodexBlockMarker(_ line: String) -> Bool {
        ["•", "■", "✗", "✓"].contains { line.hasPrefix($0) }
    }

    private static func afterLastPromptMarker(_ lines: [String]) -> String {
        guard let index = lines.lastIndex(where: isCodexPrompt) else { return join(lines) }
        return join(lines[(index + 1)...])
    }

    private static func currentPromptIndex(_ lines: [String]) -> Int? {
        guard let index = lines.lastIndex(where: isCodexPrompt) else { return nil }
        if lines[(index + 1)...].contains(where: isCodexBlockMarker) { return nil }
        return index
    }

    private static func beforeCurrentPromptMarker(_ lines: [String]) -> String {
        guard let index = currentPromptIndex(lines) else { return join(lines) }
        return join(lines[..<index]) + (index > 0 ? "\n" : "")
    }

    private static func currentPromptBlockMarker(_ lines: [String]) -> String? {
        guard let prompt = currentPromptIndex(lines) else { return nil }
        return lines[..<prompt].last(where: isCodexBlockMarker)
    }

    private static func afterCurrentPromptBlockMarker(_ lines: [String]) -> String? {
        guard let prompt = currentPromptIndex(lines),
              let block = lines[..<prompt].lastIndex(where: isCodexBlockMarker) else { return nil }
        return join(lines[block...])
    }
}
