import Foundation

// The relay's wire format: one Protocol Buffers `Envelope` per WebSocket message, as
// defined in nems-relay/proto/envelope.proto. Only these few messages are needed, so
// they're encoded by hand here instead of pulling in swift-protobuf. Field numbers must
// match the .proto file; unknown fields are skipped, as protobuf requires.
//
// The relay never sees what Mac and phone say to each other: the NemsRemote byte stream
// (handshake, then sealed records) rides in tunnel envelopes, untouched.

public enum RelayKind: UInt32, Sendable {
    case unspecified = 0
    case hello = 1, welcome = 2, ping = 3, pong = 4, presence = 5, error = 6, peers = 7
    case push = 20
    case tunnelOpen = 21, tunnelData = 22, tunnelClose = 23
    case liveActivity = 24
}

public enum RelayRole: UInt32, Sendable {
    case unspecified = 0, host = 1, device = 2

    /// The WebSocket path for this role.
    public var path: String { self == .host ? "v1/host" : "v1/device" }
}

public enum RelayErrorCode: UInt32, Sendable {
    case unspecified = 0
    case badRequest = 1, unauthenticated = 2, updateRequired = 3, notPaired = 4, peerOffline = 5
    case rateLimited = 6, frameTooLarge = 7, revoked = 8, subscriptionRequired = 9
    case serverRestart = 10, readOnly = 11, unsupported = 12, sessionReplaced = 13
}

public struct RelayEnvelope: Sendable, Equatable {
    public static let protocolVersion: UInt32 = 1

    public var version: UInt32 = RelayEnvelope.protocolVersion
    /// Set by the relay from the authenticated connection.
    public var from = ""
    public var to = ""
    public var channel: UInt32 = 0
    public var seq: UInt64 = 0
    /// Raw, so kinds this build doesn't know still round-trip.
    public var kind: UInt32 = 0
    public var payload = Data()
    public var tunnel: UInt64 = 0

    public init(kind: RelayKind, to: String = "", tunnel: UInt64 = 0, payload: Data = Data()) {
        self.kind = kind.rawValue
        self.to = to
        self.tunnel = tunnel
        self.payload = payload
    }

    public var knownKind: RelayKind? { RelayKind(rawValue: kind) }

    public func encoded() -> Data {
        var w = ProtoWriter()
        w.uint(1, UInt64(version))
        w.string(2, from)
        w.string(3, to)
        w.uint(4, UInt64(channel))
        w.uint(5, seq)
        w.uint(6, UInt64(kind))
        w.bytes(7, payload)
        w.uint(8, tunnel)
        return w.data
    }

    public init(decoding data: Data) throws {
        var r = ProtoReader(data)
        while let field = try r.next() {
            switch field.number {
            case 1: version = UInt32(truncatingIfNeeded: try field.uint())
            case 2: from = try field.string()
            case 3: to = try field.string()
            case 4: channel = UInt32(truncatingIfNeeded: try field.uint())
            case 5: seq = try field.uint()
            case 6: kind = UInt32(truncatingIfNeeded: try field.uint())
            case 7: payload = try field.bytes()
            case 8: tunnel = try field.uint()
            default: break
            }
        }
    }
}

public struct RelayHello: Sendable, Equatable {
    public var token: String
    public var clientVersion: String
    /// A host's pass from the website: this Mac is on an active Nems Pro plan. Relays
    /// that require one refuse hosts without it; devices send none.
    public var pass: String?

    public init(token: String, clientVersion: String, pass: String? = nil) {
        self.token = token
        self.clientVersion = clientVersion
        self.pass = pass
    }

    public func encoded() -> Data {
        var w = ProtoWriter()
        w.string(1, token)
        w.string(2, clientVersion)
        if let pass, !pass.isEmpty { w.string(3, pass) }
        return w.data
    }
}

/// Payload of a `push` envelope to the relay: an alert sealed for one device.
public struct RelayPush: Sendable, Equatable {
    public enum Category: UInt32, Sendable {
        case unspecified = 0, needsYou = 1, done = 2, hostRestarted = 3
    }

    public var sealed: Data
    public var category: Category
    /// Alerts with the same collapse ID replace each other on the phone. At most 64 bytes.
    public var collapseID: String

    public init(sealed: Data, category: Category, collapseID: String = "") {
        self.sealed = sealed
        self.category = category
        self.collapseID = collapseID
    }

    public func encoded() -> Data {
        var w = ProtoWriter()
        w.bytes(1, sealed)
        w.uint(2, UInt64(category.rawValue))
        w.string(3, collapseID)
        return w.data
    }
}

/// Payload of a `liveActivity` envelope to the relay: the agent counts for one device's
/// lock-screen Live Activity, as JSON the relay passes to Apple untouched. Unlike an alert
/// it isn't sealed (Live Activities can't open one), so it only ever holds counts.
public struct RelayLiveActivity: Sendable, Equatable {
    /// `RemoteActivityState`, encoded.
    public var contentState: Data
    /// `RemoteActivityAttributes`, encoded: for starting one by push when none is running.
    public var attributes: Data
    /// Something needs the user: sent right away, and may start the activity.
    public var urgent: Bool

    public init(contentState: Data, attributes: Data, urgent: Bool) {
        self.contentState = contentState
        self.attributes = attributes
        self.urgent = urgent
    }

    public func encoded() -> Data {
        var w = ProtoWriter()
        w.bytes(1, contentState)
        w.bytes(2, attributes)
        if urgent { w.uint(3, 1) }
        return w.data
    }
}

public struct RelayPeer: Sendable, Equatable {
    public var id = ""
    public var role = RelayRole.unspecified
    public var isOnline = false
    public var lastSeen: Date?
    /// 1 full, 2 read-only, as the relay knows it; the Mac decides for itself.
    public var access: UInt32 = 0
    public var name = ""
    public var platform = ""
    /// The key it registered on the relay with. Says which paired device this is; only
    /// the handshake proves it.
    public var publicKey = Data()

    public init() {}

    init(decoding data: Data) throws {
        var r = ProtoReader(data)
        while let field = try r.next() {
            switch field.number {
            case 1: id = try field.string()
            case 2: role = RelayRole(rawValue: UInt32(truncatingIfNeeded: try field.uint())) ?? .unspecified
            case 3: isOnline = try field.uint() != 0
            case 4:
                let ms = Int64(bitPattern: try field.uint())
                lastSeen = ms > 0 ? Date(timeIntervalSince1970: Double(ms) / 1000) : nil
            case 5: access = UInt32(truncatingIfNeeded: try field.uint())
            case 6: name = try field.string()
            case 7: platform = try field.string()
            case 8: publicKey = try field.bytes()
            default: break
            }
        }
    }
}

public struct RelayWelcome: Sendable, Equatable {
    public var sessionID = ""
    public var selfID = ""
    public var peers: [RelayPeer] = []
    public var heartbeatInterval: TimeInterval = 20

    public init() {}

    public init(decoding data: Data) throws {
        var r = ProtoReader(data)
        while let field = try r.next() {
            switch field.number {
            case 1: sessionID = try field.string()
            case 2: selfID = try field.string()
            case 3: peers.append(try RelayPeer(decoding: try field.bytes()))
            case 4:
                let ms = try field.uint()
                if ms > 0 { heartbeatInterval = Double(ms) / 1000 }
            default: break
            }
        }
    }
}

/// The full list of paired peers, sent when a pairing is added or removed.
public struct RelayPeerList: Sendable, Equatable {
    public var peers: [RelayPeer] = []

    public init(decoding data: Data) throws {
        var r = ProtoReader(data)
        while let field = try r.next() {
            if field.number == 1 { peers.append(try RelayPeer(decoding: try field.bytes())) }
        }
    }
}

public struct RelayPresence: Sendable, Equatable {
    public var id = ""
    public var role = RelayRole.unspecified
    public var isOnline = false
    public var lastSeen: Date?

    public init(decoding data: Data) throws {
        var r = ProtoReader(data)
        while let field = try r.next() {
            switch field.number {
            case 1: id = try field.string()
            case 2: role = RelayRole(rawValue: UInt32(truncatingIfNeeded: try field.uint())) ?? .unspecified
            case 3: isOnline = try field.uint() != 0
            case 4:
                let ms = Int64(bitPattern: try field.uint())
                lastSeen = ms > 0 ? Date(timeIntervalSince1970: Double(ms) / 1000) : nil
            default: break
            }
        }
    }
}

public struct RelayError: Error, Sendable, Equatable {
    public var rawCode: UInt32 = 0
    public var message = ""
    public var retryAfter: TimeInterval = 0
    public var refTo = ""
    public var refKind: UInt32 = 0

    public var code: RelayErrorCode { RelayErrorCode(rawValue: rawCode) ?? .unspecified }

    public init(decoding data: Data) throws {
        var r = ProtoReader(data)
        while let field = try r.next() {
            switch field.number {
            case 1: rawCode = UInt32(truncatingIfNeeded: try field.uint())
            case 2: message = try field.string()
            case 3: retryAfter = Double(try field.uint()) / 1000
            case 4: refTo = try field.string()
            case 7: refKind = UInt32(truncatingIfNeeded: try field.uint())
            default: break
            }
        }
    }
}

// MARK: - Protobuf primitives

public enum ProtoError: Error, Equatable {
    case truncated
    case badWireType(UInt8)
    case badString
}

struct ProtoWriter {
    private(set) var data = Data()

    mutating func varint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }

    private mutating func tag(_ number: Int, _ wireType: UInt8) {
        varint(UInt64(number) << 3 | UInt64(wireType))
    }

    /// Proto3 leaves zero values out.
    mutating func uint(_ number: Int, _ value: UInt64) {
        guard value != 0 else { return }
        tag(number, 0)
        varint(value)
    }

    mutating func bytes(_ number: Int, _ value: Data) {
        guard !value.isEmpty else { return }
        tag(number, 2)
        varint(UInt64(value.count))
        data.append(value)
    }

    mutating func string(_ number: Int, _ value: String) {
        bytes(number, Data(value.utf8))
    }
}

struct ProtoReader {
    struct Field {
        let number: Int
        let wireType: UInt8
        let varint: UInt64
        let slice: Data

        func uint() throws -> UInt64 {
            guard wireType == 0 else { throw ProtoError.badWireType(wireType) }
            return varint
        }

        func bytes() throws -> Data {
            guard wireType == 2 else { throw ProtoError.badWireType(wireType) }
            return slice
        }

        func string() throws -> String {
            guard let s = String(data: try bytes(), encoding: .utf8) else { throw ProtoError.badString }
            return s
        }
    }

    private let data: Data
    private var index: Data.Index

    init(_ data: Data) {
        self.data = data
        index = data.startIndex
    }

    private mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard index < data.endIndex, shift < 64 else { throw ProtoError.truncated }
            let byte = data[index]
            index += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return result }
            shift += 7
        }
    }

    mutating func next() throws -> Field? {
        guard index < data.endIndex else { return nil }
        let key = try readVarint()
        let number = Int(key >> 3)
        let wireType = UInt8(key & 7)
        switch wireType {
        case 0:
            return Field(number: number, wireType: 0, varint: try readVarint(), slice: Data())
        case 1, 5:
            let size = wireType == 1 ? 8 : 4
            guard data.distance(from: index, to: data.endIndex) >= size else { throw ProtoError.truncated }
            index += size
            return Field(number: number, wireType: wireType, varint: 0, slice: Data())
        case 2:
            let length = Int(try readVarint())
            guard length >= 0, data.distance(from: index, to: data.endIndex) >= length else { throw ProtoError.truncated }
            let slice = Data(data[index..<index + length])
            index += length
            return Field(number: number, wireType: 2, varint: 0, slice: slice)
        default:
            throw ProtoError.badWireType(wireType)
        }
    }
}
