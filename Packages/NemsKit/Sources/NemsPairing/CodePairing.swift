import CryptoKit
import Foundation
import NemsRemote

// Pairing with the six digits the Mac shows, for an address typed on the phone (there's
// no QR code, so nothing yet says who the Mac is). On the local network only, before the
// usual handshake, on the same connection:
//
//   1 phone → Mac  { codePairing, oldest, device id, device static key, nonce, SPAKE2 message }
//   2 Mac → phone  { codePairing, nonce, SPAKE2 message }      or { codePairing, error }
//   3 phone → Mac  { confirm: Cp }                             the phone's one guess
//   4 Mac → phone  { sealed: S, confirm: Cm }                  or { error }
//
//   SPAKE2's password is "nems-code-v1" 00 <six digits>; its names are the two below.
//   TH = SHA256(framed record 1 ‖ framed record 2)
//   Kp ‖ Km ‖ Ke = HKDF-SHA256(SPAKE2's key, salt TH, info "nems/code-pairing/v1")
//   Cp = HMAC(Kp, "phone" ‖ TH)
//   S  = ChaCha20-Poly1305(Ke, nonce 0, AAD TH, PairingInvitation)
//   Cm = HMAC(Km, "mac" ‖ TH ‖ Cp ‖ S)
//
// SPAKE2 is what makes six digits safe: a recording of the exchange can't be used to
// search for the code, and someone in the middle gets one guess per attempt, which the
// Mac counts and limits. The invitation then runs the usual handshake and `pair`.

public enum CodePairing {
    public static let version = 1
    public static let oldestVersion = 1
    public static let digits = 6
    /// Each record of the exchange.
    public static let maximumRecordLength = 4096
    /// How long the invitation inside works, by the Mac's clock: the handshake follows at once.
    public static let invitationLifetime: TimeInterval = 30

    static let phoneName = Data("nems-code-phone".utf8)
    static let macName = Data("nems-code-mac".utf8)
    static let passwordPrefix = Data("nems-code-v1".utf8)
    static let info = Data("nems/code-pairing/v1".utf8)

    /// Six ASCII digits from what was typed ("482 913"); nil for anything else.
    public static func normalized(_ typed: String) -> String? {
        let code = typed.filter { !$0.isWhitespace }
        guard code.count == digits, code.allSatisfy({ "0123456789".contains($0) }) else { return nil }
        return code
    }

    /// Why the Mac said no. Raw values are on the wire.
    public enum Refusal: String, Codable, Sendable {
        /// It has no code: none shown, used, or paused after wrong tries.
        case unavailable
        case busy
        case version
        /// The code was wrong.
        case wrong
        /// The code changed or ran out while this was under way.
        case expired
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidCode
        case malformed
        case cryptography
        /// Its confirmation doesn't check out: it doesn't know the code.
        case notTheMac
        case refused(Refusal)
    }

    // MARK: - Records

    struct Request: Codable {
        var codePairing: Int
        var oldest: Int
        var deviceID: UUID
        var staticKey: Data
        var nonce: Data
        var message: Data
    }

    struct Answer: Codable {
        var codePairing: Int
        var nonce: Data?
        var message: Data?
        var error: Refusal?
    }

    struct Confirmation: Codable {
        var confirm: Data
    }

    struct Result: Codable {
        var sealed: Data?
        var confirm: Data?
        var error: Refusal?
    }

    private struct Marker: Decodable {
        var codePairing: Int
    }

    /// Whether a connection's first record starts this exchange rather than the handshake.
    public static func isRequest(_ record: Data) -> Bool {
        (try? JSONDecoder.nemsRemote.decode(Marker.self, from: record)) != nil
    }

    static func decode<T: Decodable>(_ type: T.Type, from record: Data) throws -> T {
        guard record.count <= maximumRecordLength, let value = try? JSONDecoder.nemsRemote.decode(type, from: record) else {
            throw Failure.malformed
        }
        return value
    }

    static func framed(_ value: some Encodable) throws -> Data {
        let record = try JSONEncoder.nemsRemote.encode(value)
        guard record.count <= maximumRecordLength else { throw Failure.malformed }
        return RemoteRecord.frame(record)
    }

    static func newNonce() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    static func password(_ code: String) throws -> Data {
        guard let code = normalized(code) else { throw Failure.invalidCode }
        return passwordPrefix + Data([0]) + Data(code.utf8)
    }

    // MARK: - Keys

    struct Keys {
        let phone: SymmetricKey
        let mac: SymmetricKey
        let seal: SymmetricKey
        let transcript: Data

        /// From the framed bytes of records 1 and 2, exactly as they went over the wire.
        init(shared: Data, request: Data, answer: Data) {
            var hash = SHA256()
            hash.update(data: request)
            hash.update(data: answer)
            transcript = Data(hash.finalize())
            let output = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: shared), salt: transcript, info: CodePairing.info, outputByteCount: 96)
            let bytes = output.withUnsafeBytes { Data($0) }
            phone = SymmetricKey(data: bytes.prefix(32))
            mac = SymmetricKey(data: bytes.dropFirst(32).prefix(32))
            seal = SymmetricKey(data: bytes.suffix(32))
        }

        var phoneMessage: Data { Data("phone".utf8) + transcript }

        func macMessage(phoneConfirm: Data, sealed: Data) -> Data {
            Data("mac".utf8) + transcript + phoneConfirm + sealed
        }

        /// The key seals one message ever, so a fixed nonce is safe.
        static var nonce: ChaChaPoly.Nonce {
            get throws { try ChaChaPoly.Nonce(data: Data(count: 12)) }
        }
    }
}
