import Foundation
import CryptoKit

/// What the QR code in the Mac's settings holds (spec 7.1): who the Mac is, its public
/// key (so the phone can tell it from an impostor), a one-time secret that proves the
/// phone saw the code, and where to reach the Mac.
public struct PairingInvitation: Codable, Sendable, Equatable {
    public var version: Int
    public var macID: UUID
    public var macName: String
    public var macPublicKey: Data
    /// 32 random bytes, valid once and until `expiresAt`.
    public var secret: Data
    public var expiresAt: Date
    /// On the same network: the Bonjour service name, and addresses to try directly.
    public var bonjourName: String?
    public var endpoints: [Endpoint]
    /// The hosted relay, for anywhere else; nil when the Mac doesn't use one.
    public var relay: URL?
    /// The Mac's id on the relay (a host id, not `macID`), to route to it.
    public var relayHostID: String?
    /// A one-time relay pairing code: claiming it lets the phone reach this Mac through
    /// the relay. It grants routing only; the handshake and `secret` still decide trust.
    public var relayCode: String?

    public struct Endpoint: Codable, Sendable, Equatable, Hashable {
        /// A host name ("macbook.local") or an IP address.
        public var host: String
        public var port: UInt16

        public init(host: String, port: UInt16) {
            self.host = host
            self.port = port
        }
    }

    /// The Bonjour service type the Mac advertises on the local network.
    public static let bonjourType = "_nems._tcp"
    /// Where Nems listens unless it already had a port: an address typed without one
    /// means this. Unassigned at IANA (47810–47999).
    public static let defaultPort: UInt16 = 47820
    /// How long a code works.
    public static let lifetime: TimeInterval = 5 * 60
    /// The URL scheme of the QR code, so the camera app opens Nems.
    public static let urlScheme = "nems"

    public init(macID: UUID, macName: String, macPublicKey: Data, secret: Data = PairingInvitation.newSecret(), expiresAt: Date = Date().addingTimeInterval(PairingInvitation.lifetime), bonjourName: String? = nil, endpoints: [Endpoint] = [], relay: URL? = nil, relayHostID: String? = nil, relayCode: String? = nil) {
        self.version = nemsRemoteProtocolVersion
        self.macID = macID
        self.macName = macName
        self.macPublicKey = macPublicKey
        self.secret = secret
        self.expiresAt = expiresAt
        self.bonjourName = bonjourName
        self.endpoints = endpoints
        self.relay = relay
        self.relayHostID = relayHostID
        self.relayCode = relayCode
    }

    public static func newSecret() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public var isExpired: Bool { expiresAt < Date() }

    /// `nems://pair?d=<base64url JSON>`: the QR code's text.
    public var url: URL {
        let json = (try? JSONEncoder.nemsRemote.encode(self)) ?? Data()
        var components = URLComponents()
        components.scheme = Self.urlScheme
        components.host = "pair"
        components.queryItems = [URLQueryItem(name: "d", value: json.base64URLEncodedString())]
        return components.url!
    }

    /// Reads a scanned code; nil for anything that isn't a Nems invitation.
    public init?(url: URL) {
        guard url.scheme == Self.urlScheme, url.host == "pair",
              let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "d" })?.value,
              let json = Data(base64URLEncoded: value),
              let invitation = try? JSONDecoder.nemsRemote.decode(PairingInvitation.self, from: json) else { return nil }
        self = invitation
    }

    /// Six digits from the secret, shown under the QR code and on the phone, to check
    /// both see the same pairing.
    public var confirmationCode: String {
        let digest = SHA256.hash(data: secret)
        let number = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 1_000_000
        return String(format: "%03d %03d", number / 1000, number % 1000)
    }
}

/// Proves a pairing phone saw the QR code: an HMAC of this connection's transcript under
/// the invitation's secret. Bound to the transcript, so it can't be replayed elsewhere.
public enum PairingProof {
    public static func make(secret: Data, transcript: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: transcript, using: SymmetricKey(data: secret)))
    }

    public static func isValid(_ proof: Data, secret: Data, transcript: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: transcript, using: SymmetricKey(data: secret))
    }
}

extension Data {
    public func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public init?(base64URLEncoded string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}
