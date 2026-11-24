import Foundation

/// One unit on the wire.
///
/// Layout: `UInt32` big-endian length of everything after it, one kind byte, then the body.
/// Control frames carry JSON; data frames carry a 16-byte session id followed by raw bytes
/// (terminal input from the client, terminal output from the server).
public enum Frame: Sendable, Equatable {
    case control(Data)
    case data(session: UUID, bytes: Data)
    /// A newline-terminated text line from a shell script (`nems-status …`). Frames always
    /// start with a length byte below 0x20, so printable input can only be a text line.
    case textLine(String)

    static let controlKind: UInt8 = 0
    static let dataKind: UInt8 = 1
    /// Upper bound on a single frame, to reject garbage quickly.
    public static let maximumLength = 64 * 1024 * 1024

    public static func message<M: Encodable>(_ message: M) -> Frame {
        // Encoding our own message enums cannot fail.
        .control((try? JSONEncoder.nems.encode(message)) ?? Data())
    }

    public func decodeMessage<M: Decodable>(_ type: M.Type) throws -> M? {
        guard case .control(let json) = self else { return nil }
        return try JSONDecoder.nems.decode(type, from: json)
    }

    public func encoded() -> Data {
        var body = Data()
        switch self {
        case .control(let json):
            body.append(Self.controlKind)
            body.append(json)
        case .data(let session, let bytes):
            body.append(Self.dataKind)
            withUnsafeBytes(of: session.uuid) { body.append(contentsOf: $0) }
            body.append(bytes)
        case .textLine(let line):
            return Data((line + "\n").utf8)
        }
        var length = UInt32(body.count).bigEndian
        var out = Data(bytes: &length, count: 4)
        out.append(body)
        return out
    }
}

public enum FrameError: Error {
    case tooLarge(Int)
    case malformed
}

/// Incrementally splits a byte stream into frames.
public struct FrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ bytes: Data) {
        buffer.append(bytes)
    }

    /// Returns the next complete frame, or nil when more bytes are needed.
    public mutating func next() throws -> Frame? {
        guard let first = buffer.first else { return nil }
        let start = buffer.startIndex
        if first >= 0x20 {
            guard let newline = buffer.firstIndex(of: 0x0A) else {
                if buffer.count > 4096 { throw FrameError.malformed }
                return nil
            }
            let line = String(decoding: buffer[start..<newline], as: UTF8.self)
            buffer.removeSubrange(start...newline)
            if buffer.isEmpty { buffer = Data() }
            return .textLine(line)
        }
        guard buffer.count >= 4 else { return nil }
        let length = buffer[start..<start + 4].reduce(0) { ($0 << 8) | Int($1) }
        guard length <= Frame.maximumLength else { throw FrameError.tooLarge(length) }
        guard length >= 1 else { throw FrameError.malformed }
        guard buffer.count >= 4 + length else { return nil }

        let kind = buffer[start + 4]
        let body = Data(buffer[(start + 5)..<(start + 4 + length)])
        buffer.removeSubrange(start..<(start + 4 + length))
        if buffer.isEmpty { buffer = Data() }

        switch kind {
        case Frame.controlKind:
            return .control(body)
        case Frame.dataKind:
            guard body.count >= 16 else { throw FrameError.malformed }
            let idBytes = Array(body.prefix(16))
            let uuid = UUID(uuid: (
                idBytes[0], idBytes[1], idBytes[2], idBytes[3],
                idBytes[4], idBytes[5], idBytes[6], idBytes[7],
                idBytes[8], idBytes[9], idBytes[10], idBytes[11],
                idBytes[12], idBytes[13], idBytes[14], idBytes[15]
            ))
            return .data(session: uuid, bytes: Data(body.dropFirst(16)))
        default:
            throw FrameError.malformed
        }
    }
}

extension JSONEncoder {
    static let nems: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()
}

extension JSONDecoder {
    static let nems: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()
}
