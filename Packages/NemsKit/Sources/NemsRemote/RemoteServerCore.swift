import Foundation

/// The Mac's end of a connection, without any networking. It answers the handshake,
/// then hands over every packet; deciding who the device is (`hello` from a paired
/// device, `pair` with a valid proof) is up to the caller, with `transcript` and
/// `deviceKey` from here.
public struct RemoteServerCore: Sendable {
    private let responder: RemoteHandshake.Responder
    private var decoder: RemoteRecord.Decoder
    private var channel: RemoteSecureChannel?
    /// The device's hello, once the handshake is done.
    public private(set) var clientHello: RemoteHandshake.ClientHello?

    /// Takes only small records until `deviceAdmitted`: anyone on the network can connect.
    public init(identity: RemoteIdentity, macID: UUID) {
        responder = RemoteHandshake.Responder(identity: identity, macID: macID)
        decoder = RemoteRecord.Decoder(maximumLength: RemoteRecord.maximumUnauthenticatedLength)
    }

    /// The caller knows who the device is: photos and other large requests may follow.
    public mutating func deviceAdmitted() {
        decoder.maximumLength = RemoteRecord.maximumLength
    }

    public var isConnected: Bool { channel != nil }
    /// The device's static public key; proven by the handshake.
    public var deviceKey: Data? { clientHello?.staticKey }
    /// What a pairing proof must sign.
    public var transcript: Data? { channel?.transcript }

    public struct Received: Sendable {
        public var outgoing = Data()
        public var packets: [RemotePacket] = []
        /// The phone's version is incompatible: send `outgoing` (the refusal), then close.
        public var refused: RemoteHandshakeRefusal?
    }

    public mutating func receive(_ bytes: Data) throws -> Received {
        decoder.append(bytes)
        var result = Received()
        while let record = try decoder.next() {
            if channel == nil {
                do {
                    let (hello, reply, keys) = try responder.respond(to: record)
                    clientHello = hello
                    channel = RemoteSecureChannel(keys: keys)
                    result.outgoing.append(RemoteRecord.frame(reply))
                } catch let refusal as RemoteHandshakeRefusal {
                    result.outgoing.append(RemoteRecord.frame(refusal.reply))
                    result.refused = refusal
                    return result
                }
            } else if var channel {
                let plaintext = try channel.open(record)
                self.channel = channel
                result.packets.append(try RemotePacket(decoding: plaintext))
            }
        }
        return result
    }

    /// Terminal output goes compressed: the phone said it reads that.
    public var compressesTerminal = false

    public mutating func seal(_ packet: RemotePacket) throws -> Data {
        guard var channel else { throw RemoteCryptoError.malformedHandshake }
        let record = try channel.seal(packet.encoded(compressingTerminal: compressesTerminal))
        self.channel = channel
        return RemoteRecord.frame(record)
    }

    public mutating func send(_ event: RemoteEvent) throws -> Data {
        try seal(.event(event))
    }
}
