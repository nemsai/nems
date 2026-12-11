import Foundation

/// Turns raw terminal output into the plain lines a person saw, for keeping scrollback
/// across a reboot. Escape sequences are dropped, carriage returns and erases are applied
/// line by line, and full-screen programs (the alternate screen) are left out: their
/// screens make no sense as text.
public enum ScrollbackText {
    /// `dropsPrompts`: leave out what shell integration marks as the prompt and the line
    /// being typed (OSC 133 `A` until `C`), keeping only what commands print.
    public static func lines(from data: Data, limit: Int = 5000, dropsPrompts: Bool = false) -> [String] {
        var lines: [String] = []
        var line: [Character] = []
        var cursor = 0
        var inAlternateScreen = false
        var inPrompt = false
        let scalars = Array(String(decoding: data, as: UTF8.self).unicodeScalars)
        var index = 0

        func put(_ character: Character) {
            guard !inAlternateScreen, !inPrompt else { return }
            if cursor < line.count {
                line[cursor] = character
            } else {
                line.append(contentsOf: repeatElement(" ", count: cursor - line.count))
                line.append(character)
            }
            cursor += 1
        }
        func commit() {
            guard !inAlternateScreen else { return }
            var text = String(line)
            while text.last == " " { text.removeLast() }
            lines.append(text.count > 2000 ? String(text.prefix(2000)) : text)
            line.removeAll(keepingCapacity: true)
            cursor = 0
        }

        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            switch scalar.value {
            case 0x1B:
                guard index < scalars.count else { break }
                let kind = scalars[index]
                index += 1
                switch kind {
                case "[":
                    // CSI: parameters, then one final byte.
                    var parameters = ""
                    while index < scalars.count, !(0x40...0x7E).contains(scalars[index].value) {
                        parameters.unicodeScalars.append(scalars[index])
                        index += 1
                    }
                    guard index < scalars.count else { break }
                    let final = scalars[index]
                    index += 1
                    if final == "h" || final == "l", ["?1049", "?1047", "?47"].contains(parameters) {
                        // Entering a full-screen program ends the line before it.
                        if final == "h", !line.isEmpty { commit() }
                        inAlternateScreen = final == "h"
                    } else if !inAlternateScreen {
                        applyCSI(final, parameters, line: &line, cursor: &cursor)
                    }
                case "]", "P", "_", "^":
                    // OSC, DCS, APC, PM: up to BEL or ESC \.
                    var body = ""
                    while index < scalars.count {
                        let value = scalars[index].value
                        index += 1
                        if value == 0x07 { break }
                        if value == 0x1B, index < scalars.count, scalars[index] == "\\" {
                            index += 1
                            break
                        }
                        if body.unicodeScalars.count < 8 { body.unicodeScalars.append(scalars[index - 1]) }
                    }
                    if dropsPrompts, kind == "]" {
                        if body.hasPrefix("133;A") { inPrompt = true }
                        if body.hasPrefix("133;C") || body.hasPrefix("133;D") { inPrompt = false }
                    }
                case "(", ")", "*", "+":
                    index += 1 // character set designation
                default:
                    break // two-byte sequences (ESC 7, ESC =, ...)
                }
            case 0x0A:
                commit()
            case 0x0D:
                cursor = 0
            case 0x08:
                cursor = max(0, cursor - 1)
            case 0x09:
                let next = (cursor / 8 + 1) * 8
                while cursor < next { put(" ") }
            case 0x00..<0x20, 0x7F:
                break
            default:
                put(Character(scalar))
            }
        }
        if !line.isEmpty { commit() }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.count > limit ? Array(lines.suffix(limit)) : lines
    }

    private static func applyCSI(
        _ final: Unicode.Scalar,
        _ parameters: String,
        line: inout [Character],
        cursor: inout Int
    ) {
        let numbers = parameters.split(separator: ";").map { Int($0.filter(\.isNumber)) ?? 0 }
        let first = numbers.first ?? 0
        switch final {
        case "K":
            // Erase in line: 0 to the end, 1 to the start, 2 everything.
            switch first {
            case 1: for i in 0..<min(cursor + 1, line.count) { line[i] = " " }
            case 2: line.removeAll()
            default: if cursor < line.count { line.removeSubrange(cursor...) }
            }
        case "J":
            if first == 0, cursor < line.count { line.removeSubrange(cursor...) }
            if first == 2 || first == 3 { line.removeAll() }
        case "C":
            cursor += max(1, first)
        case "D":
            cursor = max(0, cursor - max(1, first))
        case "G":
            cursor = max(0, max(1, first) - 1)
        default:
            break
        }
    }

    /// The restored lines, dimmed, then a "Restored" divider `columns` wide.
    static func restoredBanner(lines: [String], savedAt: Date, columns: Int) -> Data {
        var text = ""
        for line in lines {
            text += "\u{1b}[2m" + line + "\u{1b}[0m\r\n"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        let label = " Restored · previous output from \(formatter.string(from: savedAt)) "
        let width = max(columns - 1, label.count + 4)
        let side = (width - label.count) / 2
        let rule = String(repeating: "─", count: side) + label + String(repeating: "─", count: width - side - label.count)
        text += "\u{1b}[2m" + rule + "\u{1b}[0m\r\n\r\n"
        return Data(text.utf8)
    }
}
