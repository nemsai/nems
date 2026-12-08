import Compression
import Foundation

/// Records on the wire: a `UInt32` big-endian length, then that many bytes. The first
/// record each way is a handshake hello (JSON, in the clear: only public keys); every
/// record after that is sealed by `RemoteSecureChannel` and holds one `RemotePacket`.
/// Works over any byte stream: a TCP connection on the local network, or the relay.
public enum RemoteRecord {
    public static let maximumLength = 16 * 1024 * 1024
    /// Before the other side proved who it is: hellos and the pairing request are tiny.
    public static let maximumUnauthenticatedLength = 64 * 1024

    public static func frame(_ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var out = Data(bytes: &length, count: 4)
        out.append(payload)
        return out
    }

    /// Splits a byte stream into records.
    public struct Decoder: Sendable {
        private var buffer = Data()
        /// A longer record is refused as soon as its length arrives.
        public var maximumLength: Int

        public init(maximumLength: Int = RemoteRecord.maximumLength) {
            self.maximumLength = maximumLength
        }

        public mutating func append(_ bytes: Data) {
            buffer.append(bytes)
        }

        /// What arrived after the records read so far: another decoder's, when the stream
        /// changes what it carries.
        public var remainder: Data { buffer }

        /// The next whole record, or nil when more bytes are needed.
        public mutating func next() throws -> Data? {
            guard buffer.count >= 4 else { return nil }
            let start = buffer.startIndex
            let length = buffer[start..<start + 4].reduce(0) { ($0 << 8) | Int($1) }
            guard length <= maximumLength else { throw RemoteWireError.recordTooLarge(length) }
            guard buffer.count >= 4 + length else { return nil }
            let record = Data(buffer[(start + 4)..<(start + 4 + length)])
            buffer.removeSubrange(start..<(start + 4 + length))
            if buffer.isEmpty { buffer = Data() }
            return record
        }
    }
}

public enum RemoteWireError: Error, Equatable {
    case recordTooLarge(Int)
    case malformedPacket
}

/// What a sealed record holds: a JSON message, or terminal bytes (output from the Mac,
/// keys from the phone), kept binary so a busy terminal costs no JSON.
public enum RemotePacket: Sendable, Equatable {
    /// A `RemoteRequestEnvelope` (phone → Mac) or a `RemoteEvent` (Mac → phone).
    case message(Data)
    case terminal(paneID: UUID, bytes: Data)
    /// A TCP stream the phone's browser opened through the Mac (`RemoteFeature.webTunnel`),
    /// by the id the phone gave it in `openStream`. Only between builds that both read it:
    /// older ones refuse the kind.
    case stream(id: UInt32, RemoteStreamFrame)

    static let messageKind: UInt8 = 0
    static let terminalKind: UInt8 = 1
    /// Terminal bytes compressed with LZFSE, for phones that say they read it: the pane,
    /// the size unpacked (`UInt32` big-endian), then the compressed bytes. An agent's
    /// redraws shrink five to twenty times, which on a slow network is the wait.
    static let compressedTerminalKind: UInt8 = 2
    /// The stream id (`UInt32` big-endian), what it is (`RemoteStreamFrame`), then its bytes.
    static let streamKind: UInt8 = 3
    /// Smaller output isn't worth compressing.
    static let compressionThreshold = 512
    /// The most a compressed packet may unpack to (a replay is at most about 4 MB).
    static let maximumUnpackedSize = 8 * 1024 * 1024

    public static func request(_ envelope: RemoteRequestEnvelope) -> RemotePacket {
        .message((try? JSONEncoder.nemsRemote.encode(envelope)) ?? Data())
    }

    public static func event(_ event: RemoteEvent) -> RemotePacket {
        .message((try? JSONEncoder.nemsRemote.encode(event)) ?? Data())
    }

    public func decodeRequest() throws -> RemoteRequestEnvelope? {
        guard case .message(let json) = self else { return nil }
        return try JSONDecoder.nemsRemote.decode(RemoteRequestEnvelope.self, from: json)
    }

    public func decodeEvent() throws -> RemoteEvent? {
        guard case .message(let json) = self else { return nil }
        return try JSONDecoder.nemsRemote.decode(RemoteEvent.self, from: json)
    }

    public var encoded: Data { encoded(compressingTerminal: false) }

    /// With `compressingTerminal`, terminal output is sent compressed when that's smaller.
    public func encoded(compressingTerminal: Bool) -> Data {
        if compressingTerminal, case .terminal(let paneID, let bytes) = self, bytes.count >= Self.compressionThreshold,
           bytes.count <= Self.maximumUnpackedSize, let packed = Self.compress(bytes), packed.count < bytes.count {
            var out = Data([Self.compressedTerminalKind])
            withUnsafeBytes(of: paneID.uuid) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(packed)
            return out
        }
        switch self {
        case .message(let json):
            var out = Data([Self.messageKind])
            out.append(json)
            return out
        case .terminal(let paneID, let bytes):
            var out = Data([Self.terminalKind])
            withUnsafeBytes(of: paneID.uuid) { out.append(contentsOf: $0) }
            out.append(bytes)
            return out
        case .stream(let id, let frame):
            var out = Data([Self.streamKind])
            withUnsafeBytes(of: id.bigEndian) { out.append(contentsOf: $0) }
            switch frame {
            case .data(let bytes):
                out.append(RemoteStreamFrame.dataTag)
                out.append(bytes)
            case .credit(let total):
                out.append(RemoteStreamFrame.creditTag)
                withUnsafeBytes(of: UInt64(max(0, total)).bigEndian) { out.append(contentsOf: $0) }
            case .close(let reason):
                out.append(RemoteStreamFrame.closeTag)
                if let reason { out.append(Data(reason.prefix(200).utf8)) }
            }
            return out
        }
    }

    public init(decoding data: Data) throws {
        guard let kind = data.first else { throw RemoteWireError.malformedPacket }
        let body = data.dropFirst()
        switch kind {
        case Self.messageKind:
            self = .message(Data(body))
        case Self.terminalKind:
            guard body.count >= 16 else { throw RemoteWireError.malformedPacket }
            let id = Array(body.prefix(16))
            let uuid = UUID(uuid: (id[0], id[1], id[2], id[3], id[4], id[5], id[6], id[7], id[8], id[9], id[10], id[11], id[12], id[13], id[14], id[15]))
            self = .terminal(paneID: uuid, bytes: Data(body.dropFirst(16)))
        case Self.compressedTerminalKind:
            guard body.count > 20 else { throw RemoteWireError.malformedPacket }
            let id = Array(body.prefix(16))
            let uuid = UUID(uuid: (id[0], id[1], id[2], id[3], id[4], id[5], id[6], id[7], id[8], id[9], id[10], id[11], id[12], id[13], id[14], id[15]))
            let size = body.dropFirst(16).prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard size > 0, size <= Self.maximumUnpackedSize, let bytes = Self.decompress(Data(body.dropFirst(20)), size: size) else {
                throw RemoteWireError.malformedPacket
            }
            self = .terminal(paneID: uuid, bytes: bytes)
        case Self.streamKind:
            guard body.count >= 5 else { throw RemoteWireError.malformedPacket }
            let id = body.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let tag = body[body.startIndex + 4]
            let rest = body.dropFirst(5)
            switch tag {
            case RemoteStreamFrame.dataTag:
                self = .stream(id: id, .data(Data(rest)))
            case RemoteStreamFrame.creditTag:
                guard rest.count == 8 else { throw RemoteWireError.malformedPacket }
                let total = rest.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard total <= UInt64(Int.max) else { throw RemoteWireError.malformedPacket }
                self = .stream(id: id, .credit(Int(total)))
            case RemoteStreamFrame.closeTag:
                self = .stream(id: id, .close(rest.isEmpty ? nil : String(decoding: rest, as: UTF8.self)))
            default:
                throw RemoteWireError.malformedPacket
            }
        default:
            throw RemoteWireError.malformedPacket
        }
    }

    static func compress(_ data: Data) -> Data? {
        // LZFSE can grow incompressible input a little; such output goes uncompressed.
        var out = Data(count: data.count)
        let written = out.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard written > 0 else { return nil }
        out.count = written
        return out
    }

    /// Exactly `size` bytes, or nil: no more is ever unpacked than the packet says.
    static func decompress(_ data: Data, size: Int) -> Data? {
        guard !data.isEmpty else { return nil }
        // One byte more than expected, to tell "exactly" from "would have been more".
        var out = Data(count: size + 1)
        let written = out.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, size + 1,
                                          source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard written == size else { return nil }
        out.count = size
        return out
    }
}

/// The phone's end of a connection, without any networking: feed it the bytes that
/// arrive, send the bytes it returns. It does the handshake, then `pair` (with an
/// invitation) or `hello` (paired before), and seals and opens everything after.
///
///     var core = RemoteClientCore(identity: identity, client: info, mac: .pairing(invitation))
///     send(core.start())
///     // for each chunk received:
///     let result = try core.receive(chunk)
///     send(result.outgoing); handle(result.packets)
public struct RemoteClientCore: Sendable {
    /// How the Mac is known.
    public enum Mac: Sendable {
        /// From a scanned QR code: pairs on this connection.
        case pairing(PairingInvitation)
        /// Paired before: its id and public key, as saved after pairing.
        case paired(id: UUID, publicKey: Data)

        var id: UUID {
            switch self {
            case .pairing(let invitation): invitation.macID
            case .paired(let id, _): id
            }
        }

        var publicKey: Data {
            switch self {
            case .pairing(let invitation): invitation.macPublicKey
            case .paired(_, let key): key
            }
        }
    }

    public let client: RemoteClientInfo
    public let mac: Mac
    private let initiator: RemoteHandshake.Initiator
    private var decoder = RemoteRecord.Decoder()
    private var channel: RemoteSecureChannel?
    /// The Mac holds terminal output back when this phone falls behind: say what arrived.
    private var acknowledges: Bool?
    private var terminalReceived = 0
    private var terminalAcknowledged = 0
    /// How often to say so: a fraction of the Mac's window.
    static let acknowledgeEvery = 32 * 1024

    public init(identity: RemoteIdentity, client: RemoteClientInfo, mac: Mac) {
        self.client = client
        self.mac = mac
        initiator = RemoteHandshake.Initiator(identity: identity, deviceID: client.deviceID, macID: mac.id, expectedMacKey: mac.publicKey)
    }

    /// The handshake is done; requests can be sent.
    public var isConnected: Bool { channel != nil }

    /// The first bytes to send.
    public func start() -> Data {
        RemoteRecord.frame(initiator.helloRecord)
    }

    public struct Received: Sendable {
        /// Bytes to send back (the hello or pair request, once the handshake is done).
        public var outgoing = Data()
        public var packets: [RemotePacket] = []
    }

    public mutating func receive(_ bytes: Data) throws -> Received {
        decoder.append(bytes)
        var result = Received()
        while let record = try decoder.next() {
            if channel == nil {
                let keys = try initiator.finish(serverHelloRecord: record)
                channel = RemoteSecureChannel(keys: keys)
                let first: RemoteRequest
                switch mac {
                case .pairing(let invitation):
                    first = .pair(client, proof: PairingProof.make(secret: invitation.secret, transcript: keys.transcript))
                case .paired:
                    first = .hello(client)
                }
                result.outgoing.append(try seal(.request(RemoteRequestEnvelope(request: first))))
            } else if var channel {
                let plaintext = try channel.open(record)
                self.channel = channel
                let packet = try RemotePacket(decoding: plaintext)
                result.packets.append(packet)
                switch packet {
                case .terminal:
                    terminalReceived += record.count
                case .message where acknowledges == nil:
                    // The first event is the welcome: does the Mac hold output back?
                    if case .welcome(let mac, _)? = try? packet.decodeEvent() {
                        acknowledges = client.acceptsTerminalFlow && mac.supports(.terminalFlow)
                    }
                case .message, .stream:
                    break
                }
            }
        }
        if acknowledges == true, terminalReceived - terminalAcknowledged >= Self.acknowledgeEvery {
            terminalAcknowledged = terminalReceived
            result.outgoing.append(try send(.received(bytes: terminalReceived)))
        }
        return result
    }

    /// The bytes for a packet; only after the handshake.
    public mutating func seal(_ packet: RemotePacket) throws -> Data {
        guard var channel else { throw RemoteCryptoError.malformedHandshake }
        let record = try channel.seal(packet.encoded)
        self.channel = channel
        return RemoteRecord.frame(record)
    }

    public mutating func send(_ request: RemoteRequest, id: UUID = UUID()) throws -> Data {
        try seal(.request(RemoteRequestEnvelope(id: id, request: request)))
    }
}
