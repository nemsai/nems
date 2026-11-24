import Foundation

/// What the shell integration reports about the interactive shell in a session.
///
/// Prompts are marked with the standard OSC 133 sequences (`A` prompt, `B` input,
/// `C` command running, `D;<status>` finished). Nems adds a private OSC 7502 for what
/// OSC 133 does not carry:
///
///     ESC ] 7502 ; caps ; shell=zsh ; suggest=0 ; search=0 BEL   features the user already has
///     ESC ] 7502 ; buf ; cur=<n> ; new=1 ; text=<pct> BEL       the line being edited (zsh);
///                                                               new=1 on the newest history line
///     ESC ] 7502 ; cmd ; cwd=<pct> ; text=<pct> BEL             the command about to run
///
/// `<pct>` is percent-encoded UTF-8 (at least `%`, `;`, ESC, BEL, CR and LF are escaped).
public struct ShellPromptState: Codable, Sendable, Equatable {
    /// "zsh", "bash" or "fish".
    public var shell: String
    /// The shell shows its prompt and is reading a command line.
    public var isAtPrompt: Bool
    /// Counts prompts, so a new prompt is noticed even when the state looks the same
    /// (e.g. ⌃C at the prompt).
    public var promptCount: Int
    /// The line being edited, when the shell reports it (zsh). nil when unknown.
    public var buffer: String?
    /// Cursor position in `buffer`, in Unicode scalars.
    public var cursor: Int?
    /// The line is the new one, not a history entry recalled with ↑ (zsh). nil when unknown.
    public var isOnNewestHistoryLine: Bool?
    /// The command started at the prompt that is still running, if any.
    public var runningCommand: ShellCommand?
    /// The user already has inline suggestions (zsh-autosuggestions, fish, ble.sh).
    public var hasOwnSuggestions: Bool
    /// ⌃R is bound to something other than the shell's default search (fzf, atuin, …).
    public var hasOwnHistorySearch: Bool

    public init(
        shell: String,
        isAtPrompt: Bool = false,
        promptCount: Int = 0,
        buffer: String? = nil,
        cursor: Int? = nil,
        isOnNewestHistoryLine: Bool? = nil,
        hasOwnSuggestions: Bool = false,
        hasOwnHistorySearch: Bool = false
    ) {
        self.shell = shell
        self.isAtPrompt = isAtPrompt
        self.promptCount = promptCount
        self.buffer = buffer
        self.cursor = cursor
        self.isOnNewestHistoryLine = isOnNewestHistoryLine
        self.hasOwnSuggestions = hasOwnSuggestions
        self.hasOwnHistorySearch = hasOwnHistorySearch
    }
}

/// A command line run at the shell prompt.
public struct ShellCommand: Codable, Sendable, Equatable {
    public var command: String
    public var directory: String?
    public var exitStatus: Int32?
    public var startedAt: Date

    public init(command: String, directory: String?, exitStatus: Int32?, startedAt: Date) {
        self.command = command
        self.directory = directory
        self.exitStatus = exitStatus
        self.startedAt = startedAt
    }
}

/// One shell integration sequence.
public enum ShellEvent: Sendable, Equatable {
    case promptStart
    case inputStart
    case commandStart
    case commandFinished(status: Int32?)
    case capabilities(shell: String, suggestions: Bool, historySearch: Bool)
    case buffer(String, cursor: Int, isNewest: Bool?)
    case command(String, directory: String?)

    /// Parses an OSC body (the text between `ESC ]` and the terminator).
    public static func parse(_ body: String) -> ShellEvent? {
        if body.hasPrefix("133;") {
            let fields = body.dropFirst(4).split(separator: ";", omittingEmptySubsequences: false)
            switch fields.first {
            case "A": return .promptStart
            case "B": return .inputStart
            case "C": return .commandStart
            case "D": return .commandFinished(status: fields.count > 1 ? Int32(fields[1]) : nil)
            default: return nil
            }
        }
        guard body.hasPrefix("7502;") else { return nil }
        let fields = body.dropFirst(5).split(separator: ";", omittingEmptySubsequences: false)
        guard let kind = fields.first else { return nil }
        var values: [Substring: Substring] = [:]
        for field in fields.dropFirst() {
            guard let equals = field.firstIndex(of: "=") else { continue }
            values[field[..<equals]] = field[field.index(after: equals)...]
        }
        func text(_ key: Substring) -> String? {
            values[key].flatMap { String($0).removingPercentEncoding }
        }
        switch kind {
        case "caps":
            return .capabilities(
                shell: text("shell") ?? "",
                suggestions: values["suggest"] == "1",
                historySearch: values["search"] == "1"
            )
        case "buf":
            guard let buffer = text("text") else { return nil }
            let cursor = values["cur"].flatMap { Int($0) } ?? buffer.unicodeScalars.count
            return .buffer(buffer, cursor: cursor, isNewest: values["new"].map { $0 == "1" })
        case "cmd":
            guard let command = text("text") else { return nil }
            return .command(command, directory: text("cwd").flatMap { $0.isEmpty ? nil : $0 })
        default:
            return nil
        }
    }
}

/// Finds the bodies of OSC sequences with the given prefixes in a terminal output stream.
/// Sequences may be split across chunks; everything else passes by untouched.
public struct OSCScanner: Sendable {
    private enum Phase: Sendable {
        case text
        case escape
        case osc
        case oscEscape
    }

    private let prefixes: [[UInt8]]
    private var phase = Phase.text
    private var buffer: [UInt8] = []
    private static let maximumLength = 16 * 1024

    /// `prefixes` such as `"7501;"` or `"133;"`; bodies are returned with the prefix.
    public init(prefixes: [String]) {
        self.prefixes = prefixes.map { Array($0.utf8) }
    }

    /// Returns the bodies completed in this chunk, in order.
    public mutating func scan(_ data: Data) -> [String] {
        var bodies: [String] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            while index < bytes.count {
                switch phase {
                case .text:
                    guard let next = (index..<bytes.count).first(where: { bytes[$0] == 0x1B }) else {
                        index = bytes.count
                        continue
                    }
                    phase = .escape
                    index = next + 1
                case .escape:
                    if bytes[index] == 0x5D { // ]
                        phase = .osc
                        buffer.removeAll(keepingCapacity: true)
                        index += 1
                    } else {
                        phase = .text
                    }
                case .osc:
                    let byte = bytes[index]
                    index += 1
                    if byte == 0x07 {
                        finish(into: &bodies)
                    } else if byte == 0x1B {
                        phase = .oscEscape
                    } else {
                        buffer.append(byte)
                        // Give up early on other OSCs and on runaway sequences.
                        if buffer.count > Self.maximumLength || !isPossiblePrefix(buffer) {
                            phase = .text
                        }
                    }
                case .oscEscape:
                    if bytes[index] == 0x5C { // \  (ST)
                        index += 1
                        finish(into: &bodies)
                    } else {
                        phase = .escape
                    }
                }
            }
        }
        return bodies
    }

    /// Whether `bytes` (the start of an OSC body) can still begin with one of the prefixes.
    private func isPossiblePrefix(_ bytes: [UInt8]) -> Bool {
        prefixes.contains { prefix in
            let count = min(bytes.count, prefix.count)
            return bytes.prefix(count).elementsEqual(prefix.prefix(count))
        }
    }

    private mutating func finish(into bodies: inout [String]) {
        phase = .text
        guard prefixes.contains(where: { buffer.count >= $0.count && buffer.prefix($0.count).elementsEqual($0) }) else { return }
        bodies.append(String(decoding: buffer, as: UTF8.self))
    }
}
