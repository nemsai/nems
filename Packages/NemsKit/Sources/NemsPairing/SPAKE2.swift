import CNemsSPAKE2
import Foundation

/// One side of one exchange: a message out, the other's in, a key. Not thread safe.
final class SPAKE2 {
    enum Side {
        case phone, mac
    }

    private let context: OpaquePointer
    let message: Data

    init(_ side: Side, password: Data) throws {
        let mine = Array(side == .phone ? CodePairing.phoneName : CodePairing.macName)
        let theirs = Array(side == .phone ? CodePairing.macName : CodePairing.phoneName)
        guard let context = nems_spake2_new(side == .phone ? 1 : 0, mine, mine.count, theirs, theirs.count) else {
            throw CodePairing.Failure.cryptography
        }
        var out = [UInt8](repeating: 0, count: Int(NEMS_SPAKE2_MESSAGE_SIZE))
        let secret = Array(password)
        guard nems_spake2_message(context, secret, secret.count, &out) == 1 else {
            nems_spake2_free(context)
            throw CodePairing.Failure.cryptography
        }
        self.context = context
        message = Data(out)
    }

    deinit {
        nems_spake2_free(context)
    }

    /// Works once; fails for anything that isn't a point on the curve.
    func key(from theirs: Data) throws -> Data {
        guard theirs.count == Int(NEMS_SPAKE2_MESSAGE_SIZE) else { throw CodePairing.Failure.malformed }
        var out = [UInt8](repeating: 0, count: Int(NEMS_SPAKE2_KEY_SIZE))
        let bytes = Array(theirs)
        guard nems_spake2_key(context, bytes, bytes.count, &out) == 1 else { throw CodePairing.Failure.malformed }
        return Data(out)
    }
}
