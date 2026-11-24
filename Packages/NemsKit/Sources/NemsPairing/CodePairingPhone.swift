import CryptoKit
import Foundation
import NemsRemote

extension CodePairing {
    /// The phone's side: one code, one connection, one guess. No networking.
    public final class Phone {
        public enum Received: Sendable {
            case needsMore
            case send(Data)
            /// The Mac knows the code. `remainder` is the start of the handshake's stream.
            case paired(PairingInvitation, remainder: Data)
        }

        private enum Step {
            case answer, result(Keys, confirm: Data), done
        }

        /// The first bytes to send.
        public let start: Data
        /// Record 3 left: the guess is spent, so never send this code again by itself.
        public private(set) var hasGuessed = false

        private let exchange: SPAKE2
        private var decoder = RemoteRecord.Decoder(maximumLength: CodePairing.maximumRecordLength)
        private var step = Step.answer

        public init(code: String, deviceID: UUID, staticKey: Data) throws {
            exchange = try SPAKE2(.phone, password: CodePairing.password(code))
            start = try CodePairing.framed(Request(
                codePairing: CodePairing.version, oldest: CodePairing.oldestVersion,
                deviceID: deviceID, staticKey: staticKey, nonce: CodePairing.newNonce(), message: exchange.message
            ))
        }

        public func receive(_ bytes: Data) throws -> Received {
            decoder.append(bytes)
            guard let record = try decoder.next() else { return .needsMore }
            switch step {
            case .answer:
                return try answered(record)
            case .result(let keys, let confirm):
                return try finished(record, keys: keys, confirm: confirm)
            case .done:
                throw Failure.malformed
            }
        }

        private func answered(_ record: Data) throws -> Received {
            step = .done
            let answer = try CodePairing.decode(Answer.self, from: record)
            if let error = answer.error { throw Failure.refused(error) }
            guard answer.codePairing == CodePairing.version, let nonce = answer.nonce, nonce.count == 32,
                  let message = answer.message else { throw Failure.malformed }
            let keys = Keys(shared: try exchange.key(from: message), request: start, answer: RemoteRecord.frame(record))
            let confirm = Data(HMAC<SHA256>.authenticationCode(for: keys.phoneMessage, using: keys.phone))
            let out = try CodePairing.framed(Confirmation(confirm: confirm))
            step = .result(keys, confirm: confirm)
            hasGuessed = true
            return .send(out)
        }

        private func finished(_ record: Data, keys: Keys, confirm: Data) throws -> Received {
            step = .done
            let result = try CodePairing.decode(Result.self, from: record)
            if let error = result.error { throw Failure.refused(error) }
            guard let sealed = result.sealed, let macConfirm = result.confirm, sealed.count >= 16 else { throw Failure.malformed }
            // Before anything is opened: the cipher alone doesn't commit to its key.
            guard HMAC<SHA256>.isValidAuthenticationCode(macConfirm, authenticating: keys.macMessage(phoneConfirm: confirm, sealed: sealed), using: keys.mac) else {
                throw Failure.notTheMac
            }
            let box = try ChaChaPoly.SealedBox(nonce: Keys.nonce, ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            guard let json = try? ChaChaPoly.open(box, using: keys.seal, authenticating: keys.transcript) else { throw Failure.notTheMac }
            guard var invitation = try? JSONDecoder.nemsRemote.decode(PairingInvitation.self, from: json),
                  invitation.macPublicKey.count == 32, invitation.secret.count == 32 else { throw Failure.malformed }
            // A typed code never grants the relay.
            invitation.relay = nil
            invitation.relayHostID = nil
            invitation.relayCode = nil
            return .paired(invitation, remainder: decoder.remainder)
        }
    }
}
