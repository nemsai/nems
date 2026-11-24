import CryptoKit
import Foundation
import Network
import Testing
@testable import NemsPairing
@testable import NemsProtocol
@testable import NemsRemote
@testable import NemsServer

private func hex(_ text: String) -> Data {
    var data = Data()
    var rest = Substring(text)
    while !rest.isEmpty {
        data.append(UInt8(rest.prefix(2), radix: 16)!)
        rest = rest.dropFirst(2)
    }
    return data
}

private func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

/// Another code than `code`.
private func wrong(_ code: String) -> String { code == "000000" ? "111111" : "000000" }

/// The exchange itself, both ends in memory.
struct CodePairingTests {
    private let code = "482913"

    private func invitation() -> PairingInvitation {
        PairingInvitation(macID: UUID(), macName: "Mac", macPublicKey: RemoteIdentity().publicKey,
                          relay: URL(string: "https://relay.example.com"), relayHostID: "host", relayCode: "code")
    }

    private func phone(_ code: String) throws -> CodePairing.Phone {
        try CodePairing.Phone(code: code, deviceID: UUID(), staticKey: RemoteIdentity().publicKey)
    }

    private func feed(_ mac: CodePairing.Mac, _ data: Data, code: String = "482913", refusal: CodePairing.Refusal? = nil) throws -> CodePairing.Mac.Received {
        try mac.receive(data, code: { .success(code) }, countGuess: { refusal }, invitation: { invitation() })
    }

    /// Records 1 to 3.
    private func started(typed: String = "482913") throws -> (CodePairing.Phone, CodePairing.Mac, third: Data) {
        let phone = try phone(typed), mac = CodePairing.Mac()
        let second = try feed(mac, phone.start).outgoing
        guard case .send(let third) = try phone.receive(second) else { throw CodePairing.Failure.malformed }
        return (phone, mac, third)
    }

    /// Computed apart from this code, with Python's hmac and hashlib.
    @Test func keysMatchTheVectors() {
        let request = RemoteRecord.frame(Data(#"{"record":1}"#.utf8)), answer = RemoteRecord.frame(Data(#"{"record":2}"#.utf8))
        let keys = CodePairing.Keys(shared: Data(0..<64), request: request, answer: answer)
        #expect(keys.transcript == hex("eb7bfa20b0c4996d02ef69e003ec0430536f50d1f2491c99742144b1dac0aaa5"))
        #expect(bytes(keys.phone) == hex("dc81430546a3600400e8d678e3212109b0b1e8084747084e11038696cdd10c85"))
        #expect(bytes(keys.mac) == hex("d94b86cf01846dc3545e6bf88a20065eca599a161ad5bd3aaf600b2ac057460c"))
        #expect(bytes(keys.seal) == hex("c0cb9a0c74b68dad3dce680e94b569890f2db5b4b114608270946f06b890ecb3"))
        let phone = Data(HMAC<SHA256>.authenticationCode(for: keys.phoneMessage, using: keys.phone))
        #expect(phone == hex("b74d7ed48d36bb425a990fd50229c8824848e55756feb8e53f9a48800026c774"))
        let mac = Data(HMAC<SHA256>.authenticationCode(for: keys.macMessage(phoneConfirm: phone, sealed: Data(count: 48)), using: keys.mac))
        #expect(mac == hex("e0a07a43f812b3baf510ca671e72a2e46506f46bbf2dbf118c05831bd9d10bd7"))
    }

    @Test func theRightCodeGivesTheInvitationWithoutTheRelay() throws {
        let (phone, mac, third) = try started()
        #expect(phone.hasGuessed)
        let fourth = try feed(mac, third)
        #expect(fourth.wasCorrect == true)
        guard case .paired(let got, let rest) = try phone.receive(fourth.outgoing + Data([9, 9])) else {
            Issue.record("didn't pair")
            return
        }
        #expect(got.secret == fourth.invitation?.secret)
        #expect(got.relay == nil && got.relayHostID == nil && got.relayCode == nil)
        #expect(rest == Data([9, 9]))
    }

    @Test func worksAByteAtATime() throws {
        let phone = try phone(code), mac = CodePairing.Mac()
        var toMac = phone.start
        var paired = false
        for _ in 0..<3 where !paired {
            var toPhone = Data()
            for byte in toMac { toPhone += try feed(mac, Data([byte])).outgoing }
            toMac = Data()
            for byte in toPhone {
                switch try phone.receive(Data([byte])) {
                case .send(let data): toMac += data
                case .paired: paired = true
                case .needsMore: break
                }
            }
        }
        #expect(paired)
    }

    @Test func theWrongCodeGetsNothing() throws {
        let (phone, mac, third) = try started(typed: "482914")
        let fourth = try feed(mac, third)
        #expect(fourth.wasCorrect == false && fourth.closes && fourth.invitation == nil)
        #expect(throws: CodePairing.Failure.refused(.wrong)) { try phone.receive(fourth.outgoing) }
    }

    @Test func anImpostorWithoutTheCodeCantAnswerAsTheMac() throws {
        let phone = try phone(code), impostor = CodePairing.Mac()
        let second = try feed(impostor, phone.start, code: "000000").outgoing
        guard case .send = try phone.receive(second) else {
            Issue.record("no guess")
            return
        }
        // All it can make up: confirmations under keys from the code it guessed.
        let keys = CodePairing.Keys(shared: Data(count: 64), request: phone.start, answer: second)
        let sealed = Data(count: 64)
        let confirm = Data(HMAC<SHA256>.authenticationCode(for: keys.macMessage(phoneConfirm: Data(count: 32), sealed: sealed), using: keys.mac))
        let fake = try CodePairing.framed(CodePairing.Result(sealed: sealed, confirm: confirm))
        #expect(throws: CodePairing.Failure.notTheMac) { try phone.receive(fake) }
    }

    @Test(arguments: ["message", "nonce", "staticKey", "deviceID"]) func aChangedFirstRecordFails(_ field: String) throws {
        let phone = try phone(code), mac = CodePairing.Mac()
        var request = try CodePairing.decode(CodePairing.Request.self, from: Data(phone.start.dropFirst(4)))
        switch field {
        case "message": request.message = try CodePairing.decode(CodePairing.Request.self, from: Data(self.phone(code).start.dropFirst(4))).message
        case "nonce": request.nonce[0] ^= 1
        case "staticKey": request.staticKey[0] ^= 1
        default: request.deviceID = UUID()
        }
        let second = try feed(mac, CodePairing.framed(request)).outgoing
        guard case .send(let third) = try phone.receive(second) else {
            Issue.record("no guess")
            return
        }
        #expect(try feed(mac, third).wasCorrect == false)
    }

    @Test func aChangedSecondRecordFails() throws {
        let phone = try phone(code), mac = CodePairing.Mac()
        var answer = try CodePairing.decode(CodePairing.Answer.self, from: Data(try feed(mac, phone.start).outgoing.dropFirst(4)))
        answer.nonce?[0] ^= 1
        guard case .send(let third) = try phone.receive(CodePairing.framed(answer)) else {
            Issue.record("no guess")
            return
        }
        #expect(try feed(mac, third).wasCorrect == false)
    }

    @Test(arguments: [true, false]) func aChangedLastRecordFails(changesSeal: Bool) throws {
        let (phone, mac, third) = try started()
        var result = try CodePairing.decode(CodePairing.Result.self, from: Data(try feed(mac, third).outgoing.dropFirst(4)))
        if changesSeal { result.sealed?[0] ^= 1 } else { result.confirm?[0] ^= 1 }
        #expect(throws: CodePairing.Failure.notTheMac) { try phone.receive(CodePairing.framed(result)) }
    }

    @Test func aReplayedGuessDoesntWorkOnAnotherConnection() throws {
        let (_, _, old) = try started()
        let (_, mac, _) = try started()
        #expect(try feed(mac, old).wasCorrect == false)
    }

    @Test func anUncountedGuessIsNeverChecked() throws {
        let (phone, mac, third) = try started()
        let fourth = try feed(mac, third, refusal: .expired)
        #expect(fourth.wasCorrect == nil && fourth.invitation == nil)
        #expect(throws: CodePairing.Failure.refused(.expired)) { try phone.receive(fourth.outgoing) }
    }

    @Test func recordsOver4KAreRefused() {
        var length = UInt32(CodePairing.maximumRecordLength + 1).bigEndian
        let header = Data(bytes: &length, count: 4)
        #expect(throws: (any Error).self) { try feed(CodePairing.Mac(), header) }
        #expect(throws: (any Error).self) { try phone("482913").receive(header) }
    }

    @Test func aNewerPhoneHearsSo() throws {
        let phone = try phone(code)
        var request = try CodePairing.decode(CodePairing.Request.self, from: Data(phone.start.dropFirst(4)))
        request.codePairing = 3
        request.oldest = 2
        let answer = try feed(CodePairing.Mac(), CodePairing.framed(request))
        #expect(answer.closes)
        #expect(throws: CodePairing.Failure.refused(.version)) { try phone.receive(answer.outgoing) }
    }

    @Test(arguments: ["", "12345", "1234567", "12345a", "١٢٣٤٥٦"]) func onlySixDigitsAreACode(_ typed: String) {
        #expect(CodePairing.normalized(typed) == nil)
    }

    @Test func spacesInACodeAreFine() {
        #expect(CodePairing.normalized(" 482 913 ") == "482913")
    }

    @Test func theHandshakeIsntTakenForAnExchange() throws {
        let hello = RemoteHandshake.Initiator(identity: RemoteIdentity(), deviceID: UUID(), macID: UUID(), expectedMacKey: Data(count: 32)).helloRecord
        #expect(!CodePairing.isRequest(hello))
        #expect(try CodePairing.isRequest(Data(phone(code).start.dropFirst(4))))
    }

    /// What an older Mac does with it: closes, as with any bad handshake.
    @Test func anOlderMacClosesOnIt() throws {
        var core = RemoteServerCore(identity: RemoteIdentity(), macID: UUID())
        let start = try phone(code).start
        #expect(throws: RemoteCryptoError.malformedHandshake) { try core.receive(start) }
    }
}

/// The limits on guessing.
struct PairingCodeBookTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func shownBook() -> PairingCodeBook {
        var book = PairingCodeBook()
        book.setShown(true, now: start)
        return book
    }

    private func guessWrong(_ book: inout PairingCodeBook, at time: Date) -> CodePairing.Refusal? {
        switch book.begin(now: time) {
        case .failure(let refusal): return refusal
        case .success(let code):
            if let refusal = book.countGuess(code.id, now: time) { return refusal }
            book.checked(code.id, correct: false, now: time)
            return nil
        }
    }

    @Test func theresNoCodeUntilSettingsShowsOne() {
        var book = PairingCodeBook()
        guard case .failure(.unavailable) = book.begin(now: start) else {
            Issue.record("a code nobody saw")
            return
        }
        #expect(book.shown(now: start).digits == nil)
    }

    @Test func renewsOnlyWhileShown() throws {
        var book = shownBook()
        let first = try book.begin(now: start).get().id
        let found1 = book.refresh(now: start.addingTimeInterval(299))
        #expect(found1 == false)
        let found2 = book.refresh(now: start.addingTimeInterval(300))
        #expect(found2)
        let found3 = try book.begin(now: start.addingTimeInterval(300)).get().id
        #expect(found3 != first)
        book.setShown(false, now: start.addingTimeInterval(310))
        // Still good, but not renewed.
        let attempt4 = book.begin(now: start.addingTimeInterval(400))
        #expect(throws: Never.self) { try attempt4.get() }
        let attempt5 = book.begin(now: start.addingTimeInterval(601))
        #expect(throws: CodePairing.Refusal.unavailable) { try attempt5.get() }
    }

    @Test func aTryUnderWayHasTwentySecondsMore() throws {
        var book = shownBook()
        let id = try book.begin(now: start.addingTimeInterval(299)).get().id
        let found6 = book.countGuess(id, now: start.addingTimeInterval(310))
        #expect(found6 == nil)
        let found7 = book.countGuess(id, now: start.addingTimeInterval(321))
        #expect(found7 == .expired)
    }

    @Test func fiveWrongReplaceTheCode() throws {
        var book = shownBook()
        let first = try book.begin(now: start).get().id
        for _ in 0..<4 {
            let found8 = guessWrong(&book, at: start)
            #expect(found8 == nil)
        }
        let found9 = try book.begin(now: start).get().id
        #expect(found9 == first)
        let found10 = guessWrong(&book, at: start)
        #expect(found10 == nil)
        let found11 = try book.begin(now: start).get().id
        #expect(found11 != first)
        let found12 = book.countGuess(first, now: start)
        #expect(found12 == .expired)
    }

    @Test func tenWrongPauseUntilNewCode() {
        var book = shownBook()
        for _ in 0..<10 {
            let found13 = guessWrong(&book, at: start)
            #expect(found13 == nil)
        }
        #expect(book.isPaused)
        #expect(book.shown(now: start).digits == nil)
        // Waiting or closing Settings doesn't lift it.
        book.setShown(false, now: start)
        book.setShown(true, now: start.addingTimeInterval(4000))
        let found14 = guessWrong(&book, at: start.addingTimeInterval(4000))
        #expect(found14 == .unavailable)
        book.renew(now: start.addingTimeInterval(4000))
        let found15 = guessWrong(&book, at: start.addingTimeInterval(4000))
        #expect(found15 == nil)
    }

    @Test func thirtyAnHourWhateverIsPressed() {
        var book = shownBook()
        for guess in 0..<30 {
            if guess % 5 == 0 { book.renew(now: start) }
            let found16 = guessWrong(&book, at: start)
            #expect(found16 == nil)
        }
        book.renew(now: start)
        let found17 = guessWrong(&book, at: start)
        #expect(found17 == .busy)
        #expect(book.shown(now: start).blockedUntil == start.addingTimeInterval(3600))
        let found18 = guessWrong(&book, at: start.addingTimeInterval(3601))
        #expect(found18 == nil)
    }

    @Test func racingGuessesDontGetMoreThanFive() throws {
        var book = shownBook()
        let id = try book.begin(now: start).get().id
        let counted = (0..<12).filter { _ in book.countGuess(id, now: start) == nil }
        #expect(counted.count == 5)
    }

    @Test func oneCodeOneDevice() throws {
        var book = shownBook()
        let id = try book.begin(now: start).get().id
        let found19 = book.countGuess(id, now: start)
        #expect(found19 == nil)
        book.checked(id, correct: true, now: start)
        let found20 = book.countGuess(id, now: start)
        #expect(found20 == .expired)
        let found21 = try book.begin(now: start).get().id
        #expect(found21 != id)
    }

    @Test func codesAreSixDigitsFromTheWholeRange() {
        let codes = (0..<5000).map { _ in PairingCodeBook.newDigits() }
        #expect(codes.allSatisfy { CodePairing.normalized($0) == $0 })
        #expect(Set(codes.map { $0.first! }).count == 10)
        #expect(Set(codes).count > 4900)
    }
}

/// A real server: the code from the app's socket, the phone over TCP or a pipe.
@Suite(.serialized) struct CodePairingHostTests {
    final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [RemoteServerMessage] = []

        func receive(_ frame: Frame) {
            guard case .control = frame, case .remote(let json)? = try? frame.decodeMessage(ServerMessage.self),
                  let message = try? JSONDecoder.nemsRemote.decode(RemoteServerMessage.self, from: json) else { return }
            lock.withLock { all.append(message) }
        }

        var messages: [RemoteServerMessage] { lock.withLock { all } }
        var code: RemotePairingCode? { messages.compactMap { if case .pairingCode(let code) = $0 { code } else { nil } }.last }
        var port: UInt16? { messages.compactMap { if case .status(let status) = $0 { status } else { nil } }.last?.port }
        var invitation: PairingInvitation? { messages.compactMap { if case .pairingInvitation(let found) = $0 { found } else { nil } }.last }
        var paired: [RemoteDevice] { messages.compactMap { if case .paired(let device) = $0 { device } else { nil } } }
    }

    final class Rig {
        let server: NemsServer
        let app: FrameConnection
        let inbox = Inbox()
        let socket = NSTemporaryDirectory() + "nems-code-\(UUID().uuidString.prefix(8)).sock"
        let base = FileManager.default.temporaryDirectory.appending(path: "nems-code-\(UUID().uuidString)")

        init() throws {
            signal(SIGPIPE, SIG_IGN)
            server = NemsServer(socketPath: socket, remoteDirectory: base.appending(path: "remote"))
            try server.start()
            app = FrameConnection(fd: try UnixSocket.connect(path: socket), queue: DispatchQueue(label: "test.code.app"))
            let inbox = inbox
            app.onFrame = { inbox.receive($0) }
            app.start()
            app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
            try send(.setEnabled(true))
            try send(.showPairingCode(true))
        }

        func send(_ message: RemoteAppMessage) throws {
            app.send(ClientMessage.remote(try JSONEncoder.nemsRemote.encode(message)))
        }

        func end() {
            app.close()
            server.stop()
            try? FileManager.default.removeItem(at: base)
        }
    }

    /// A phone that typed the code: the exchange, then the usual core on the same stream.
    final class TypingPhone: @unchecked Sendable {
        private let lock = NSLock()
        private let exchange: CodePairing.Phone
        private let identity: RemoteIdentity
        private let info: RemoteClientInfo
        private var core: RemoteClientCore?
        private var events: [RemoteEvent] = []
        private var failure: CodePairing.Failure?
        private var invitation: PairingInvitation?
        private let write: @Sendable (Data) -> Void
        /// `pair` claims to be another device than the exchange's.
        private let pairsAs: UUID?

        init(code: String, pairsAs: UUID? = nil, write: @escaping @Sendable (Data) -> Void) throws {
            identity = RemoteIdentity()
            info = RemoteClientInfo(deviceID: UUID(), name: "Typing iPhone", kind: "iPhone", appVersion: "1.0")
            exchange = try CodePairing.Phone(code: code, deviceID: info.deviceID, staticKey: identity.publicKey)
            self.pairsAs = pairsAs
            self.write = write
        }

        func start() { write(exchange.start) }

        func received(_ data: Data) {
            let out: Data = lock.withLock {
                do {
                    if var core {
                        let result = try core.receive(data)
                        self.core = core
                        events += result.packets.compactMap { try? $0.decodeEvent() }
                        return result.outgoing
                    }
                    switch try exchange.receive(data) {
                    case .needsMore: return Data()
                    case .send(let bytes): return bytes
                    case .paired(let found, _):
                        invitation = found
                        var client = info
                        if let pairsAs { client.deviceID = pairsAs }
                        let core = RemoteClientCore(identity: identity, client: client, mac: .pairing(found))
                        self.core = core
                        return core.start()
                    }
                } catch {
                    failure = error as? CodePairing.Failure
                    return Data()
                }
            }
            if !out.isEmpty { write(out) }
        }

        var gotIn: Bool { lock.withLock { events.contains { if case .welcome = $0 { true } else { false } } } }
        var failed: CodePairing.Failure? { lock.withLock { failure } }
        var found: PairingInvitation? { lock.withLock { invitation } }
        var deviceID: UUID { info.deviceID }
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    private func pipePhone(_ code: String, to rig: Rig, pairsAs: UUID? = nil) throws -> (TypingPhone, RemoteHostTests.PipeTransport) {
        let pipe = RemoteHostTests.PipeTransport()
        let phone = try TypingPhone(code: code, pairsAs: pairsAs) { [weak pipe] in pipe?.fromPhone($0) }
        pipe.toPhone = { phone.received($0) }
        rig.server.queue.sync { rig.server.remote?.accept(pipe) }
        phone.start()
        return (phone, pipe)
    }

    private func shownCode(_ rig: Rig) throws -> String {
        #expect(waitUntil { rig.inbox.code?.digits != nil })
        return try #require(rig.inbox.code?.digits)
    }

    @Test func addressAndCodePairOverTCP() throws {
        let rig = try Rig()
        defer { rig.end() }
        let code = try shownCode(rig)
        #expect(waitUntil { rig.inbox.port != nil })
        let port = try #require(rig.inbox.port)
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        defer { connection.cancel() }
        let phone = try TypingPhone(code: code) { connection.send(content: $0, completion: .idempotent) }
        @Sendable func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, done, error in
                if let data { phone.received(data) }
                if !done, error == nil { read() }
            }
        }
        connection.stateUpdateHandler = { if case .ready = $0 { phone.start(); read() } }
        connection.start(queue: DispatchQueue(label: "test.code.phone"))
        #expect(waitUntil { phone.gotIn })
        #expect(waitUntil { rig.inbox.paired.map(\.id) == [phone.deviceID] })
        #expect(phone.found?.relay == nil)
        #expect(waitUntil { rig.inbox.code?.digits != code })
    }

    @Test func aWrongCodeThenTheRightOne() throws {
        let rig = try Rig()
        defer { rig.end() }
        let code = try shownCode(rig)
        let (bad, pipe) = try pipePhone(wrong(code), to: rig)
        #expect(waitUntil { bad.failed == .refused(.wrong) && pipe.closed })
        #expect(rig.inbox.paired.isEmpty)
        let (good, _) = try pipePhone(code, to: rig)
        #expect(waitUntil { good.gotIn })
    }

    @Test func theInvitationIsForThatDeviceOnly() throws {
        let rig = try Rig()
        defer { rig.end() }
        let (phone, pipe) = try pipePhone(try shownCode(rig), to: rig, pairsAs: UUID())
        #expect(waitUntil { pipe.closed })
        #expect(!phone.gotIn && rig.inbox.paired.isEmpty)
    }

    @Test func theInvitationDiesWithItsConnection() throws {
        let rig = try Rig()
        defer { rig.end() }
        let (phone, pipe) = try pipePhone(try shownCode(rig), to: rig, pairsAs: UUID())
        #expect(waitUntil { pipe.closed })
        let invitation = try #require(phone.found)
        let other = RemoteHostTests.PipeTransport()
        let replay = RemoteHostTests.PipePhone(invitation: invitation, transport: other)
        other.toPhone = { replay.received($0) }
        rig.server.queue.sync { rig.server.remote?.accept(other) }
        replay.start()
        #expect(waitUntil { replay.events.contains { if case .response(_, .denied) = $0 { true } else { false } } })
        #expect(rig.inbox.paired.isEmpty)
    }

    @Test func qrPairingStillWorksAndSurvivesThePause() throws {
        let rig = try Rig()
        defer { rig.end() }
        for guess in 0..<10 {
            #expect(waitUntil { rig.inbox.code?.digits != nil })
            let code = try #require(rig.inbox.code?.digits)
            let (phone, pipe) = try pipePhone(wrong(code), to: rig)
            #expect(waitUntil { phone.failed == .refused(.wrong) && pipe.closed }, "guess \(guess)")
        }
        #expect(waitUntil { rig.inbox.code?.isPaused == true })
        try rig.send(.startPairing(macName: "Test Mac"))
        #expect(waitUntil { rig.inbox.invitation != nil })
        let pipe = RemoteHostTests.PipeTransport()
        let phone = RemoteHostTests.PipePhone(invitation: try #require(rig.inbox.invitation), transport: pipe)
        pipe.toPhone = { phone.received($0) }
        rig.server.queue.sync { rig.server.remote?.accept(pipe) }
        phone.start()
        #expect(waitUntil { phone.events.contains { if case .welcome = $0 { true } else { false } } })
    }

    @Test func turningTheNetworkOffTakesTheCode() throws {
        let rig = try Rig()
        defer { rig.end() }
        _ = try shownCode(rig)
        try rig.send(.setEnabled(false))
        #expect(waitUntil { rig.inbox.code.map { $0.digits == nil } == true })
    }

    /// What runs in a pane can reach the socket, but isn't the app.
    @Test func onlyTheAppGetsTheCode() throws {
        let rig = try Rig()
        defer { rig.end() }
        let code = try shownCode(rig)
        let other = FrameConnection(fd: try UnixSocket.connect(path: rig.socket), queue: DispatchQueue(label: "test.code.other"))
        defer { other.close() }
        let seen = Inbox()
        other.onFrame = { seen.receive($0) }
        other.start()
        other.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "nems-cli"))
        other.send(ClientMessage.remote(try JSONEncoder.nemsRemote.encode(RemoteAppMessage.showPairingCode(true))))
        other.send(ClientMessage.remote(try JSONEncoder.nemsRemote.encode(RemoteAppMessage.newPairingCode)))
        usleep(500_000)
        #expect(seen.code == nil)
        #expect(rig.inbox.code?.digits == code)
    }

    @Test func notThroughTheRelay() {
        let directory = FileManager.default.temporaryDirectory.appending(path: "nems-code-relay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = RelayHostLink(queue: DispatchQueue(label: "test.code.link"), store: RemoteStore(directory: directory))
        #expect(!RemoteHost.takesTypedCode(RelayRemoteTransport(link: link, deviceID: "device", tunnel: 1)))
        #expect(RemoteHost.takesTypedCode(RemoteHostTests.PipeTransport()))
    }
}
