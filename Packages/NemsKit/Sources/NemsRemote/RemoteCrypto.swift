import Foundation
import CryptoKit

// End-to-end encryption between a phone and the Mac (spec 7.1). The relay (or the local
// network) only ever carries the handshake's public keys and sealed records.
//
// Handshake, one round trip on every connection:
//
//   phone → Mac   ClientHello { device id, device static key, fresh ephemeral key }
//   Mac → phone   ServerHello { Mac id, Mac static key, fresh ephemeral key }
//
// Both sides then mix four Diffie-Hellman results (ephemeral–ephemeral, static–static,
// and the two crossed ones) with HKDF over the transcript (the exact bytes of both
// hellos), giving one key per direction. Only the real Mac (its static private key) and
// the real device (its own) can derive them, and every connection gets fresh keys.
// The phone checks the Mac's static key against the one from the QR code; the Mac
// checks the device's static key against its paired devices, or, when pairing, a proof
// made with the one-time secret from the QR code (`PairingProof`).

public enum RemoteCryptoError: Error, Equatable {
    case malformedHandshake
    case unexpectedMac
    /// The two sides share no protocol version.
    case incompatibleVersion(RemoteVersionMismatch)
    /// A sealed record failed to open: tampered with, replayed or out of order.
    case authenticationFailed
}

/// The Mac turned a phone away for its version: send `reply`, then close.
public struct RemoteHandshakeRefusal: Error, Sendable {
    public var mismatch: RemoteVersionMismatch
    /// Who asked, for the Mac's log.
    public var deviceID: UUID
    /// The refusal hello (unframed).
    public var reply: Data
}

/// A long-term key pair: the Mac's, or a device's.
public struct RemoteIdentity: Sendable {
    public let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init() {
        privateKey = Curve25519.KeyAgreement.PrivateKey()
    }

    /// From `rawRepresentation`, as kept in the Keychain or a file.
    public init(rawRepresentation: Data) throws {
        privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawRepresentation)
    }

    public var rawRepresentation: Data { privateKey.rawRepresentation }
    public var publicKey: Data { privateKey.publicKey.rawRepresentation }

    /// Short, human-checkable form of a public key ("4F2A-91C0"), for the Mac's device list.
    public static func fingerprint(of publicKey: Data) -> String {
        let digest = Array(SHA256.hash(data: publicKey).prefix(4))
        let hex = digest.map { String(format: "%02X", $0) }.joined()
        return "\(hex.prefix(4))-\(hex.suffix(4))"
    }
}

/// The two keys of one connection and its transcript.
public struct RemoteSessionKeys: Sendable {
    public let sending: SymmetricKey
    public let receiving: SymmetricKey
    /// SHA-256 of both hellos: what a pairing proof signs.
    public let transcript: Data
}

public enum RemoteHandshake {
    static let salt = Data("nems-remote-v1".utf8)

    public struct ClientHello: Codable, Sendable, Equatable {
        /// The newest version the phone speaks.
        public var protocolVersion: Int
        /// The oldest it understands (nil: only `protocolVersion`).
        public var oldestProtocolVersion: Int?
        public var deviceID: UUID
        /// The Mac this is meant for (from the QR code), so a relay can route it.
        public var macID: UUID
        public var staticKey: Data
        public var ephemeralKey: Data
    }

    public struct ServerHello: Codable, Sendable, Equatable {
        public var protocolVersion: Int
        public var oldestProtocolVersion: Int?
        public var macID: UUID
        public var staticKey: Data
        public var ephemeralKey: Data
        /// The Mac shares no version with the phone and closes after this hello; there
        /// are no keys. The versions above tell the phone which side to update.
        public var isRefusal: Bool?
    }

    /// The phone's side.
    public struct Initiator: Sendable {
        public let identity: RemoteIdentity
        public let deviceID: UUID
        public let macID: UUID
        /// The Mac's static public key from the QR code; the handshake fails with any other.
        public let expectedMacKey: Data
        private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        /// The exact bytes sent, for the transcript.
        public let helloRecord: Data

        public init(identity: RemoteIdentity, deviceID: UUID, macID: UUID, expectedMacKey: Data) {
            self.identity = identity
            self.deviceID = deviceID
            self.macID = macID
            self.expectedMacKey = expectedMacKey
            let hello = ClientHello(
                protocolVersion: nemsRemoteProtocolVersion,
                oldestProtocolVersion: nemsRemoteOldestProtocolVersion,
                deviceID: deviceID,
                macID: macID,
                staticKey: identity.publicKey,
                ephemeralKey: ephemeral.publicKey.rawRepresentation
            )
            helloRecord = (try? JSONEncoder.nemsRemote.encode(hello)) ?? Data()
        }

        /// The keys, from the Mac's answer.
        public func finish(serverHelloRecord: Data) throws -> RemoteSessionKeys {
            guard let hello = try? JSONDecoder.nemsRemote.decode(ServerHello.self, from: serverHelloRecord) else {
                throw RemoteCryptoError.malformedHandshake
            }
            guard hello.macID == macID, hello.staticKey == expectedMacKey else { throw RemoteCryptoError.unexpectedMac }
            if hello.isRefusal == true || RemoteProtocol.agreedVersion(theirs: hello.protocolVersion, theirOldest: hello.oldestProtocolVersion) == nil {
                throw RemoteCryptoError.incompatibleVersion(RemoteVersionMismatch(theirs: hello.protocolVersion, theirOldest: hello.oldestProtocolVersion))
            }
            let macStatic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.staticKey)
            let macEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.ephemeralKey)
            let ikm = try [
                ephemeral.sharedSecretFromKeyAgreement(with: macEphemeral),
                identity.privateKey.sharedSecretFromKeyAgreement(with: macStatic),
                ephemeral.sharedSecretFromKeyAgreement(with: macStatic),
                identity.privateKey.sharedSecretFromKeyAgreement(with: macEphemeral),
            ]
            let transcript = RemoteHandshake.transcript(helloRecord, serverHelloRecord)
            let (toMac, toPhone) = RemoteHandshake.derive(ikm, transcript: transcript)
            return RemoteSessionKeys(sending: toMac, receiving: toPhone, transcript: transcript)
        }
    }

    /// The Mac's side.
    public struct Responder: Sendable {
        public let identity: RemoteIdentity
        public let macID: UUID

        public init(identity: RemoteIdentity, macID: UUID) {
            self.identity = identity
            self.macID = macID
        }

        /// Reads the phone's hello; returns it (to look up the device), the record to
        /// answer with, and the keys.
        public func respond(to clientHelloRecord: Data) throws -> (hello: ClientHello, reply: Data, keys: RemoteSessionKeys) {
            guard let hello = try? JSONDecoder.nemsRemote.decode(ClientHello.self, from: clientHelloRecord) else {
                throw RemoteCryptoError.malformedHandshake
            }
            guard hello.macID == macID else { throw RemoteCryptoError.unexpectedMac }
            guard RemoteProtocol.agreedVersion(theirs: hello.protocolVersion, theirOldest: hello.oldestProtocolVersion) != nil else {
                // No keys, just the versions, so the phone can say which side to update.
                let refusal = ServerHello(
                    protocolVersion: nemsRemoteProtocolVersion,
                    oldestProtocolVersion: nemsRemoteOldestProtocolVersion,
                    macID: macID,
                    staticKey: identity.publicKey,
                    ephemeralKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                    isRefusal: true
                )
                throw RemoteHandshakeRefusal(
                    mismatch: RemoteVersionMismatch(theirs: hello.protocolVersion, theirOldest: hello.oldestProtocolVersion),
                    deviceID: hello.deviceID,
                    reply: (try? JSONEncoder.nemsRemote.encode(refusal)) ?? Data()
                )
            }
            let deviceStatic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.staticKey)
            let deviceEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.ephemeralKey)
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let reply = try JSONEncoder.nemsRemote.encode(ServerHello(
                protocolVersion: nemsRemoteProtocolVersion,
                oldestProtocolVersion: nemsRemoteOldestProtocolVersion,
                macID: macID,
                staticKey: identity.publicKey,
                ephemeralKey: ephemeral.publicKey.rawRepresentation
            ))
            // The same four results as the phone's, from this side.
            let ikm = try [
                ephemeral.sharedSecretFromKeyAgreement(with: deviceEphemeral),
                identity.privateKey.sharedSecretFromKeyAgreement(with: deviceStatic),
                identity.privateKey.sharedSecretFromKeyAgreement(with: deviceEphemeral),
                ephemeral.sharedSecretFromKeyAgreement(with: deviceStatic),
            ]
            let transcript = RemoteHandshake.transcript(clientHelloRecord, reply)
            let (toMac, toPhone) = RemoteHandshake.derive(ikm, transcript: transcript)
            return (hello, reply, RemoteSessionKeys(sending: toPhone, receiving: toMac, transcript: transcript))
        }
    }

    static func transcript(_ client: Data, _ server: Data) -> Data {
        var hash = SHA256()
        hash.update(data: client)
        hash.update(data: server)
        return Data(hash.finalize())
    }

    /// Phone-to-Mac and Mac-to-phone keys.
    static func derive(_ secrets: [SharedSecret], transcript: Data) -> (SymmetricKey, SymmetricKey) {
        var material = Data()
        for secret in secrets {
            secret.withUnsafeBytes { material.append(contentsOf: $0) }
        }
        let output = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: material),
            salt: salt,
            info: transcript,
            outputByteCount: 64
        )
        let bytes = output.withUnsafeBytes { Data($0) }
        return (SymmetricKey(data: bytes.prefix(32)), SymmetricKey(data: bytes.suffix(32)))
    }
}

/// Seals and opens the records of one connection, after the handshake. Each direction
/// counts its records; the count is the nonce, so a replayed, dropped or reordered
/// record fails to open. Not thread-safe: use from one queue or actor.
public struct RemoteSecureChannel: Sendable {
    private let keys: RemoteSessionKeys
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    public init(keys: RemoteSessionKeys) {
        self.keys = keys
    }

    public var transcript: Data { keys.transcript }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: keys.sending, nonce: Self.nonce(sent))
        sent += 1
        return box.ciphertext + box.tag
    }

    public mutating func open(_ record: Data) throws -> Data {
        guard record.count >= 16 else { throw RemoteCryptoError.authenticationFailed }
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: Self.nonce(received),
                ciphertext: record.dropLast(16),
                tag: record.suffix(16)
            )
            let plaintext = try ChaChaPoly.open(box, using: keys.receiving)
            received += 1
            return plaintext
        } catch {
            throw RemoteCryptoError.authenticationFailed
        }
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        // 12 bytes, always valid.
        return try! ChaChaPoly.Nonce(data: bytes)
    }
}
