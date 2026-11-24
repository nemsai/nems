import CNemsSPAKE2
import Foundation
import Testing

/// The vendored SPAKE2 through its C interface.
struct SPAKE2Tests {
    final class Side {
        let ctx: OpaquePointer
        var message = [UInt8](repeating: 0, count: 32)
        init(initiator: Bool, code: String, mine: String, theirs: String) {
            let m = Array(mine.utf8), t = Array(theirs.utf8), c = Array(code.utf8)
            ctx = nems_spake2_new(initiator ? 1 : 0, m, m.count, t, t.count)!
            precondition(nems_spake2_message(ctx, c, c.count, &message) == 1)
        }
        deinit { nems_spake2_free(ctx) }
        func key(_ other: [UInt8]) -> [UInt8]? {
            var out = [UInt8](repeating: 0, count: 64)
            return nems_spake2_key(ctx, other, other.count, &out) == 1 ? out : nil
        }
    }

    private func pair(_ a: String, _ b: String, macName: String = "mac") -> (Side, Side) {
        (Side(initiator: true, code: a, mine: "phone", theirs: "mac"), Side(initiator: false, code: b, mine: macName, theirs: "phone"))
    }

    @Test func sameCodeAgrees() {
        for i in 0..<5000 {
            let code = String(format: "%06d", i * 197)
            let (p, m) = pair(code, code)
            let k = p.key(m.message)
            #expect(k != nil && k == m.key(p.message))
        }
    }
    @Test func anotherCodeDisagrees() {
        for i in 0..<2000 {
            let (p, m) = pair(String(format: "%06d", i), String(format: "%06d", i + 1))
            #expect(p.key(m.message) != m.key(p.message))
        }
    }
    @Test func everyTamperedBitDisagrees() {
        for bit in 0..<256 {
            let (p, m) = pair("482913", "482913")
            var changed = m.message
            changed[bit / 8] ^= 1 << (bit % 8)
            let k = p.key(changed)
            #expect(k == nil || k != m.key(p.message))
        }
    }
    @Test func anotherNameDisagrees() {
        let (p, m) = pair("482913", "482913", macName: "other")
        #expect(p.key(m.message) != m.key(p.message))
    }
    @Test func wrongLengthAndReuseAreRefused() {
        let (p, m) = pair("482913", "482913")
        #expect(p.key(Array(m.message.prefix(31))) == nil)
        #expect(p.key(m.message) != nil)
        #expect(p.key(m.message) == nil)
    }
    @Test func messagesAreFresh() {
        let (a, _) = pair("482913", "482913"), (b, _) = pair("482913", "482913")
        #expect(a.message != b.message)
    }
}
