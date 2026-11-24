import CryptoKit
import Foundation
import NemsRemote

extension CodePairing {
    /// The Mac's side of one connection. No networking, and no policy: the caller says
    /// whether there's a code, and counts each guess before it is checked.
    public final class Mac {
        public struct Received: Sendable {
            public var outgoing = Data()
            /// Send `outgoing`, then close.
            public var closes = false
            /// The invitation sent: accept it on this connection only, from `deviceID`
            /// with `deviceKey` only.
            public var invitation: PairingInvitation?
            /// The bytes after the exchange, for the handshake's decoder.
            public var remainder = Data()
            /// Set when a guess was checked.
            public var wasCorrect: Bool?
        }

        private enum Step {
            case request, confirmation(Keys), done
        }

        public private(set) var deviceID: UUID?
        public private(set) var deviceKey: Data?

        private var decoder = RemoteRecord.Decoder(maximumLength: CodePairing.maximumRecordLength)
        private var step = Step.request

        public init() {}

        /// `code`: the code to use, asked once at the start. `countGuess`: nil when the
        /// guess may be checked, and then it has been counted.
        public func receive(
            _ bytes: Data,
            code: () -> Swift.Result<String, Refusal>,
            countGuess: () -> Refusal?,
            invitation: () -> PairingInvitation
        ) throws -> Received {
            decoder.append(bytes)
            var received = Received()
            while let record = try decoder.next() {
                switch step {
                case .request:
                    try requested(record, code: code(), into: &received)
                case .confirmation(let keys):
                    try confirmed(record, keys: keys, countGuess: countGuess, invitation: invitation, into: &received)
                    received.remainder = decoder.remainder
                    return received
                case .done:
                    throw Failure.malformed
                }
                if received.closes { break }
            }
            return received
        }

        private func requested(_ record: Data, code: Swift.Result<String, Refusal>, into received: inout Received) throws {
            step = .done
            let request = try CodePairing.decode(Request.self, from: record)
            guard request.codePairing >= CodePairing.oldestVersion, request.oldest <= CodePairing.version else {
                try refuse(.version, into: &received)
                return
            }
            guard request.staticKey.count == 32, request.nonce.count == 32 else { throw Failure.malformed }
            let digits: String
            switch code {
            case .success(let value): digits = value
            case .failure(let refusal):
                try refuse(refusal, into: &received)
                return
            }
            let exchange = try SPAKE2(.mac, password: CodePairing.password(digits))
            let shared = try exchange.key(from: request.message)
            let answer = try CodePairing.framed(Answer(codePairing: CodePairing.version, nonce: CodePairing.newNonce(), message: exchange.message))
            deviceID = request.deviceID
            deviceKey = request.staticKey
            // The record as it arrived, not encoded again.
            step = .confirmation(Keys(shared: shared, request: RemoteRecord.frame(record), answer: answer))
            received.outgoing.append(answer)
        }

        private func refuse(_ refusal: Refusal, into received: inout Received) throws {
            received.outgoing.append(try CodePairing.framed(Answer(codePairing: CodePairing.version, error: refusal)))
            received.closes = true
        }

        private func confirmed(_ record: Data, keys: Keys, countGuess: () -> Refusal?, invitation make: () -> PairingInvitation, into received: inout Received) throws {
            step = .done
            let confirmation = try CodePairing.decode(Confirmation.self, from: record)
            // Counted first, so connections racing each other get no guesses for free.
            if let refusal = countGuess() {
                received.outgoing.append(try CodePairing.framed(Result(error: refusal)))
                received.closes = true
                return
            }
            guard HMAC<SHA256>.isValidAuthenticationCode(confirmation.confirm, authenticating: keys.phoneMessage, using: keys.phone) else {
                received.outgoing.append(try CodePairing.framed(Result(error: .wrong)))
                received.closes = true
                received.wasCorrect = false
                return
            }
            received.wasCorrect = true
            var invitation = make()
            invitation.relay = nil
            invitation.relayHostID = nil
            invitation.relayCode = nil
            let box = try ChaChaPoly.seal(JSONEncoder.nemsRemote.encode(invitation), using: keys.seal, nonce: Keys.nonce, authenticating: keys.transcript)
            let sealed = box.ciphertext + box.tag
            let confirm = Data(HMAC<SHA256>.authenticationCode(for: keys.macMessage(phoneConfirm: confirmation.confirm, sealed: sealed), using: keys.mac))
            received.outgoing.append(try CodePairing.framed(Result(sealed: sealed, confirm: confirm)))
            received.invitation = invitation
        }
    }
}

extension CodePairing.Refusal: Error {}
