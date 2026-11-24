import Foundation

/// States of the Program Status Protocol (OSC 7501, spec revision 0.4).
public enum AgentState: String, Codable, Sendable, CaseIterable {
    /// At rest, waiting for its next instruction.
    case idle
    case working
    /// Can't continue until the user acts ("needs you").
    case blocked
    /// Finished; the result is ready.
    case done
    /// Failed and stopped.
    case error

    /// Higher is more urgent: needs you, then failed, working, done, idle.
    public var urgency: Int {
        switch self {
        case .blocked: 5
        case .error: 4
        case .working: 3
        case .done: 2
        case .idle: 1
        }
    }

    /// A state from a newer program or Mac reads as idle rather than failing whatever
    /// holds it (an overview on the phone, a status from the server).
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .idle
    }
}

/// What a blocked program is waiting for.
public enum BlockKind: String, Codable, Sendable {
    case permission
    case question
    case auth
}

/// One OSC 7501 record. A program can hold several, addressed by `id`; the root record
/// has the empty id.
public struct ProgramStatusRecord: Equatable, Sendable {
    public var id: String
    public var state: AgentState
    public var app: String?
    public var kind: BlockKind?
    public var message: String?
    public var title: String?
    public var progress: Int?

    public init(
        id: String = "",
        state: AgentState,
        app: String? = nil,
        kind: BlockKind? = nil,
        message: String? = nil,
        title: String? = nil,
        progress: Int? = nil
    ) {
        self.id = id
        self.state = state
        self.app = app
        self.kind = kind
        self.message = message
        self.title = title
        self.progress = progress
    }
}

/// The status of the program in a session, as shown in the UI: the most urgent of its
/// records, with `app` and `title` inherited from ancestors.
public struct AgentStatus: Codable, Sendable, Equatable {
    /// Display name, e.g. "Claude Code".
    public var agent: String
    /// The program's stable identifier from `app=`, e.g. "claude-code".
    public var app: String?
    public var state: AgentState
    public var kind: BlockKind?
    public var message: String?
    public var title: String?
    public var progress: Int?
    /// When the record entered `state`.
    public var since: Date

    private enum CodingKeys: String, CodingKey { case agent, app, state, kind, message, title, progress, since }

    /// Lenient where newer builds may say more: an unknown block kind reads as none
    /// ("Needs you"), not a failure.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agent = try container.decode(String.self, forKey: .agent)
        app = try? container.decodeIfPresent(String.self, forKey: .app)
        state = try container.decode(AgentState.self, forKey: .state)
        kind = try? container.decodeIfPresent(BlockKind.self, forKey: .kind)
        message = try? container.decodeIfPresent(String.self, forKey: .message)
        title = try? container.decodeIfPresent(String.self, forKey: .title)
        progress = try? container.decodeIfPresent(Int.self, forKey: .progress)
        since = try container.decode(Date.self, forKey: .since)
    }

    public init(
        agent: String,
        app: String? = nil,
        state: AgentState,
        kind: BlockKind? = nil,
        message: String? = nil,
        title: String? = nil,
        progress: Int? = nil,
        since: Date = Date()
    ) {
        self.agent = agent
        self.app = app
        self.state = state
        self.kind = kind
        self.message = message
        self.title = title
        self.progress = progress
        self.since = since
    }
}

/// A parsed OSC 7501 sequence.
public enum ProgramStatusReport: Equatable, Sendable {
    /// `OSC 7501 ; ?`: the program asks whether the terminal supports the protocol.
    case query
    case set(ProgramStatusRecord)
    /// Removes the record and its descendants; nil removes every record.
    case clear(id: String?)
}

/// OSC 7501, the Program Status Protocol (https://www.superlogical.com/rex/docs/build/program-status).
///
/// Programs query support with `ESC ] 7501 ; ? ST` and, once answered, report with
/// `ESC ] 7501 ; state=working:app=my-tool:msg=<base64> ST`. Claude Code 2.1.295 and
/// later do this on their own.
///
/// Programs that cannot write to the terminal (hooks run without a tty) send the same
/// body as one line to the server socket in `$NEMS_SOCKET`:
///
///     printf 'nems-status %s state=done:app=codex\n' "$NEMS_SESSION_ID" | nc -U "$NEMS_SOCKET"
public enum OSC7501 {
    /// Prefix of a status line sent over the socket.
    public static let statusLinePrefix = "nems-status "

    /// The terminal's answer to a query: every standard state and kind.
    public static let queryReply = Data("\u{1b}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\u{1b}\\".utf8)

    private static let valueCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.,+/=-")
    private static let appCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.+-")

    /// Parses the body after `7501;`. Returns nil for reports the spec says to discard.
    public static func parse(_ body: String) -> ProgramStatusReport? {
        let trimmedBody = body.trimmingCharacters(in: .whitespaces)
        if trimmedBody == "?" { return .query }
        guard body.utf8.count <= 4096 else { return nil }

        var pairs: [String: String] = [:]
        for rawPair in body.split(separator: ":", omittingEmptySubsequences: true) {
            let parts = rawPair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            // A malformed pair is skipped; the last value of a repeated key wins.
            guard !key.isEmpty, key.utf8.count <= 16,
                  key.allSatisfy({ $0.isASCII && $0.isLowercase }),
                  value.unicodeScalars.allSatisfy(valueCharacters.contains) else { continue }
            pairs[key] = value
        }

        guard let stateValue = pairs["state"] else { return nil }
        let id = pairs["id"] ?? ""
        guard id.isEmpty || isValidID(id) else { return nil }
        if stateValue == "clear" {
            return .clear(id: id.isEmpty ? nil : id)
        }
        guard let state = AgentState(rawValue: stateValue) else { return nil }

        var record = ProgramStatusRecord(id: id, state: state)
        if let app = pairs["app"] {
            guard app.utf8.count <= 32, !app.isEmpty, app.unicodeScalars.allSatisfy(appCharacters.contains) else { return nil }
            record.app = app
        }
        if state == .blocked, let kind = pairs["kind"] {
            record.kind = BlockKind(rawValue: kind)
        }
        if state == .working || state == .blocked, let progress = pairs["progress"].flatMap(Int.init), (0...100).contains(progress) {
            record.progress = progress
        }
        if let encoded = pairs["msg"] {
            guard encoded.utf8.count <= 2732 else { return nil }
            record.message = decodeText(encoded, limit: 2048)
        }
        if let encoded = pairs["title"] {
            guard encoded.utf8.count <= 256 else { return nil }
            record.title = decodeText(encoded, limit: 192)
        }
        return .set(record)
    }

    /// Parses `nems-status <session-id> <body>`.
    public static func parseStatusLine(_ line: String) -> (session: UUID, report: ProgramStatusReport)? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(statusLinePrefix) else { return nil }
        let parts = trimmed.dropFirst(statusLinePrefix.count).split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])), let report = parse(String(parts[1])) else {
            return nil
        }
        return (id, report)
    }

    /// How an `app` identifier is shown.
    public static func displayName(forApp app: String) -> String {
        switch app.lowercased() {
        case "claude-code", "claude", "claudecode": "Claude Code"
        case "codex": "Codex"
        case "opencode": "OpenCode"
        case "gemini", "gemini-cli": "Gemini"
        case "aider": "Aider"
        case "amp": "Amp"
        default: app
        }
    }

    /// Removes complete `OSC 7501 ; ?` queries from output, once the server has answered
    /// them, so the terminal emulator does not answer a second time.
    public static func removingQueries(from data: Data) -> Data {
        var result = data
        for query in ["\u{1b}]7501;?\u{1b}\\", "\u{1b}]7501;?\u{07}"] {
            let bytes = Data(query.utf8)
            while let range = result.range(of: bytes) {
                result.removeSubrange(range)
            }
        }
        return result
    }

    private static func isValidID(_ id: String) -> Bool {
        guard id.utf8.count <= 128 else { return false }
        let segments = id.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count <= 8 else { return false }
        return segments.allSatisfy { segment in
            (1...32).contains(segment.utf8.count) && segment.unicodeScalars.allSatisfy(appCharacters.contains)
        }
    }

    /// Standard base64 (padding optional) of UTF-8 text; control characters are dropped.
    private static func decodeText(_ encoded: String, limit: Int) -> String? {
        var padded = encoded
        while padded.count % 4 != 0 { padded += "=" }
        guard let data = Data(base64Encoded: padded), data.count <= limit,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let cleaned = String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// Finds OSC 7501 bodies in a terminal output stream. Sequences may be split across
/// chunks; other escape sequences pass by untouched.
public struct OSC7501Scanner: Sendable {
    private enum Phase: Sendable {
        case text
        case escape
        case osc
        case oscEscape
    }

    private var phase = Phase.text
    private var buffer: [UInt8] = []
    private static let prefix = Array("7501;".utf8)
    private static let maximumLength = 4096

    public init() {}

    /// Returns the bodies (text after `7501;`) completed in this chunk.
    public mutating func scan(_ data: Data) -> [String] {
        var bodies: [String] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            while index < bytes.count {
                switch phase {
                case .text:
                    // Fast path: skip straight to the next ESC.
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
                        phase = .text // reprocess this byte as text (it may be another ESC)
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
                        let checked = min(buffer.count, Self.prefix.count)
                        if !buffer.prefix(checked).elementsEqual(Self.prefix.prefix(checked)) || buffer.count > Self.maximumLength {
                            phase = .text
                        }
                    }
                case .oscEscape:
                    if bytes[index] == 0x5C { // \  (ST)
                        index += 1
                        finish(into: &bodies)
                    } else {
                        phase = .escape // the ESC starts a new sequence
                    }
                }
            }
        }
        return bodies
    }

    private mutating func finish(into bodies: inout [String]) {
        phase = .text
        guard buffer.count >= Self.prefix.count, buffer.prefix(Self.prefix.count).elementsEqual(Self.prefix) else { return }
        bodies.append(String(decoding: buffer.dropFirst(Self.prefix.count), as: UTF8.self))
    }
}
