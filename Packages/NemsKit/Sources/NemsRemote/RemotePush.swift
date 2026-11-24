import CryptoKit
import Foundation

/// What a push notification says, sealed by the Mac for one paired device. The relay
/// carries it to Apple without being able to read it; the phone's Notification Service
/// Extension opens it and shows the real text instead of the relay's generic one.
public struct PushAlert: Codable, Sendable, Equatable {
    public enum Category: String, Codable, Sendable {
        case needsYou = "needs-you"
        case done
        case macRestarted = "host-restarted"
    }

    public var category: Category
    public var title: String
    public var body: String
    /// The Mac, so tapping opens it.
    public var macID: UUID
    /// The pane, so tapping opens it; nil for alerts about the whole Mac.
    public var paneID: String?
    public var sentAt: Date

    public init(category: Category, title: String, body: String, macID: UUID, paneID: String? = nil, sentAt: Date = Date()) {
        self.category = category
        self.title = title
        self.body = body
        self.macID = macID
        self.paneID = paneID
        self.sentAt = sentAt
    }
}

/// What the lock screen's Live Activity shows for one Mac: its agents, counted. Pushed
/// through the relay and Apple as is (a Live Activity can't open a sealed push), so it
/// holds counts and agent app names only, never what panes are called or say. The phone's
/// `ActivityAttributes.ContentState` is this type: its keys are the push's content-state.
public struct RemoteActivityState: Codable, Sendable, Hashable {
    /// Waiting for an answer or an approval.
    public var needsYou: Int
    public var working: Int
    /// Finished their turn.
    public var done: Int
    /// The agent apps running ("Claude Code", "Codex"), at most a few.
    public var agents: [String]
    /// Seconds since 1970 (not a `Date`: ActivityKit decodes the pushed JSON itself).
    public var updatedAt: Double

    public init(needsYou: Int = 0, working: Int = 0, done: Int = 0, agents: [String] = [], updatedAt: Double = Date().timeIntervalSince1970) {
        self.needsYou = needsYou
        self.working = working
        self.done = done
        self.agents = agents
        self.updatedAt = updatedAt
    }

    /// The same counts and agents, whenever they were made.
    public func sameAs(_ other: RemoteActivityState) -> Bool {
        needsYou == other.needsYou && working == other.working && done == other.done && agents == other.agents
    }

    /// The most agent names it carries.
    public static let maxAgents = 4
}

/// What the Live Activity is about: the Mac. The phone's `ActivityAttributes` has these
/// keys too, for the relay to start one by push.
public struct RemoteActivityAttributes: Codable, Sendable, Hashable {
    public var macID: String
    public var macName: String

    public init(macID: String, macName: String) {
        self.macID = macID
        self.macName = macName
    }

    /// The phone's `ActivityAttributes` type, named in a push that starts one.
    public static let typeName = "NemsAgentsActivity"
}

/// Sealing for push alerts. Pushes are one-way and can't have a handshake, so the key
/// comes from the two paired identities alone (X25519 between the Mac's key and the
/// device's, then HKDF-SHA256 bound to both public keys); each alert has a fresh random
/// nonce. Only that Mac can seal for that device, and only that device can open it.
///
/// Format: one version byte, then ChaChaPoly's combined box (nonce, ciphertext, tag).
public enum PushSeal {
    public static let version: UInt8 = 1
    /// The relay refuses larger sealed alerts (APNs' 4 KB payload limit).
    public static let maxSealedBytes = 2800

    public enum Failure: Error, Equatable {
        case tooLarge
        case badFormat
    }

    public static func seal(_ alert: PushAlert, mac: RemoteIdentity, devicePublicKey: Data) throws -> Data {
        var alert = alert
        alert.title = String(alert.title.prefix(200))
        alert.body = String(alert.body.prefix(1000))
        let key = try key(own: mac, peer: devicePublicKey, macPublicKey: mac.publicKey, devicePublicKey: devicePublicKey)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let box = try ChaChaPoly.seal(try encoder.encode(alert), using: key).combined
        let sealed = Data([version]) + box
        guard sealed.count <= maxSealedBytes else { throw Failure.tooLarge }
        return sealed
    }

    public static func open(_ sealed: Data, device: RemoteIdentity, macPublicKey: Data) throws -> PushAlert {
        guard sealed.count > 1, sealed.first == version else { throw Failure.badFormat }
        let key = try key(own: device, peer: macPublicKey, macPublicKey: macPublicKey, devicePublicKey: device.publicKey)
        let plain = try ChaChaPoly.open(try ChaChaPoly.SealedBox(combined: sealed.dropFirst()), using: key)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(PushAlert.self, from: plain)
    }

    private static func key(own: RemoteIdentity, peer: Data, macPublicKey: Data, devicePublicKey: Data) throws -> SymmetricKey {
        let peerKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        let shared = try own.privateKey.sharedSecretFromKeyAgreement(with: peerKey)
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("nems-push-v1".utf8),
            sharedInfo: macPublicKey + devicePublicKey,
            outputByteCount: 32
        )
    }
}
