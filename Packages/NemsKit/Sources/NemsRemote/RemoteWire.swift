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

    static let messageKind: UInt8 = 0
    static let terminalKind: UInt8 = 1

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

    public var encoded: Data {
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
        default:
            throw RemoteWireError.malformedPacket
        }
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
                result.packets.append(try RemotePacket(decoding: plaintext))
            }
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
