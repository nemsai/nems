import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsRemote
@testable import NemsServer

/// The phone⇄Mac contract (spec 7): pairing, the encrypted channel and the messages,
/// with both ends run against each other in memory.
@Suite struct RemoteProtocolTests {
    let mac = RemoteIdentity()
    let macID = UUID()
    let phone = RemoteIdentity()
    let phoneInfo = RemoteClientInfo(deviceID: UUID(), name: "Test iPhone", kind: "iPhone", appVersion: "1.0")

    /// Runs the handshake; returns both ends, and the first packet the phone sent.
    func connect(_ mode: RemoteClientCore.Mac) throws -> (RemoteClientCore, RemoteServerCore, RemotePacket) {
        var client = RemoteClientCore(identity: phone, client: phoneInfo, mac: mode)
        var server = RemoteServerCore(identity: mac, macID: macID)
        let serverHello = try server.receive(client.start())
        #expect(server.isConnected)
        #expect(serverHello.packets.isEmpty)
        let afterHandshake = try client.receive(serverHello.outgoing)
        #expect(client.isConnected)
        let first = try server.receive(afterHandshake.outgoing)
        #expect(first.packets.count == 1)
        return (client, server, first.packets[0])
    }

    func invitation(secret: Data = PairingInvitation.newSecret(), expiresIn: TimeInterval = 300) -> PairingInvitation {
        // Whole seconds: dates travel as milliseconds.
        let expiresAt = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + expiresIn).rounded())
        return PairingInvitation(macID: macID, macName: "Test Mac", macPublicKey: mac.publicKey, secret: secret, expiresAt: expiresAt, bonjourName: "Test Mac", endpoints: [.init(host: "test.local", port: 4242)])
    }

    // MARK: - Pairing

    @Test func pairingSendsAProofOfTheQRCodeSecret() throws {
        let invitation = invitation()
        let (_, server, first) = try connect(.pairing(invitation))
        guard case .pair(let info, let proof) = try first.decodeRequest()?.request else {
            Issue.record("Expected a pair request")
            return
        }
        #expect(info == phoneInfo)
        #expect(server.deviceKey == phone.publicKey)
        let transcript = try #require(server.transcript)
        #expect(PairingProof.isValid(proof, secret: invitation.secret, transcript: transcript))
        // Another secret, or another connection's transcript, doesn't verify.
        #expect(!PairingProof.isValid(proof, secret: PairingInvitation.newSecret(), transcript: transcript))
        #expect(!PairingProof.isValid(proof, secret: invitation.secret, transcript: Data(repeating: 0, count: 32)))
    }

    @Test func pairedDevicesSayHello() throws {
        let (_, server, first) = try connect(.paired(id: macID, publicKey: mac.publicKey))
        #expect(try first.decodeRequest()?.request == .hello(phoneInfo))
        #expect(server.clientHello?.deviceID == phoneInfo.deviceID)
    }

    @Test func invitationRoundTripsThroughTheQRCodeURL() throws {
        let original = invitation()
        let url = original.url
        #expect(url.absoluteString.hasPrefix("nems://pair?d="))
        let decoded = try #require(PairingInvitation(url: url))
        #expect(decoded == original)
        #expect(!decoded.isExpired)
        #expect(invitation(expiresIn: -1).isExpired)
        #expect(PairingInvitation(url: URL(string: "nems://pair?d=garbage")!) == nil)
        #expect(PairingInvitation(url: URL(string: "https://example.com/pair")!) == nil)
    }

    @Test func confirmationCodeIsSixDigitsFromTheSecret() {
        let secret = PairingInvitation.newSecret()
        let code = invitation(secret: secret).confirmationCode
        #expect(code.count == 7)
        #expect(code.filter(\.isNumber).count == 6)
        #expect(invitation(secret: secret).confirmationCode == code)
    }

    // MARK: - Handshake and channel

    @Test func aMacWithAnotherKeyIsRefused() throws {
        // The phone expects the key from the QR code; an impostor has another one.
        let impostor = RemoteServerCore(identity: RemoteIdentity(), macID: macID)
        var client = RemoteClientCore(identity: phone, client: phoneInfo, mac: .paired(id: macID, publicKey: mac.publicKey))
        var server = impostor
        let reply = try server.receive(client.start())
        #expect(throws: RemoteCryptoError.unexpectedMac) { try client.receive(reply.outgoing) }
    }

    @Test func aHelloForAnotherMacIsRefused() throws {
        var client = RemoteClientCore(identity: phone, client: phoneInfo, mac: .paired(id: UUID(), publicKey: mac.publicKey))
        var server = RemoteServerCore(identity: mac, macID: macID)
        #expect(throws: RemoteCryptoError.unexpectedMac) { try server.receive(client.start()) }
    }

    @Test func messagesAndTerminalBytesGoBothWays() throws {
        var (client, server, _) = try connect(.paired(id: macID, publicKey: mac.publicKey))
        let pane = UUID()

        // Phone → Mac: a request and keys.
        let requestID = UUID()
        var bytes = try client.send(.openTerminal(paneID: pane, fit: nil), id: requestID)
        bytes.append(try client.seal(.terminal(paneID: pane, bytes: Data("ls\r".utf8))))
        let received = try server.receive(bytes)
        #expect(received.packets.count == 2)
        #expect(try received.packets[0].decodeRequest() == RemoteRequestEnvelope(id: requestID, request: .openTerminal(paneID: pane, fit: nil)))
        #expect(received.packets[1] == .terminal(paneID: pane, bytes: Data("ls\r".utf8)))

        // Mac → phone: the answer and output, arriving in small pieces.
        var reply = try server.send(.response(requestID: requestID, .terminalOpened(paneID: pane, size: .init(columns: 132, rows: 40))))
        reply.append(try server.seal(.terminal(paneID: pane, bytes: Data("README.md\r\n".utf8))))
        var packets: [RemotePacket] = []
        for byte in reply {
            packets += try client.receive(Data([byte])).packets
        }
        #expect(packets.count == 2)
        #expect(try packets[0].decodeEvent() == .response(requestID: requestID, .terminalOpened(paneID: pane, size: .init(columns: 132, rows: 40))))
        #expect(packets[1] == .terminal(paneID: pane, bytes: Data("README.md\r\n".utf8)))
    }

    @Test func tamperedReplayedOrReorderedRecordsAreRejected() throws {
        var (client, server, _) = try connect(.paired(id: macID, publicKey: mac.publicKey))
        let first = try client.send(.subscribeOverview)
        let second = try client.send(.subscribeOverview)

        // Tampered: one bit flipped in the ciphertext.
        var tampered = first
        tampered[tampered.count - 20] ^= 0x01
        var copy = server
        #expect(throws: RemoteCryptoError.authenticationFailed) { try copy.receive(tampered) }

        // Out of order: the second record before the first.
        copy = server
        #expect(throws: RemoteCryptoError.authenticationFailed) { try copy.receive(second) }

        // In order it works; the same record again doesn't.
        #expect(try server.receive(first).packets.count == 1)
        copy = server
        #expect(throws: RemoteCryptoError.authenticationFailed) { try copy.receive(first) }
        #expect(try server.receive(second).packets.count == 1)
    }

    @Test func eachConnectionGetsItsOwnKeys() throws {
        let (_, firstServer, _) = try connect(.paired(id: macID, publicKey: mac.publicKey))
        let (_, secondServer, _) = try connect(.paired(id: macID, publicKey: mac.publicKey))
        #expect(firstServer.transcript != secondServer.transcript)
    }

    @Test func aPhoneOnlyOnANewerProtocolIsRefusedWithAReply() throws {
        var hello = RemoteHandshake.ClientHello(protocolVersion: nemsRemoteProtocolVersion + 1, deviceID: UUID(), macID: macID, staticKey: phone.publicKey, ephemeralKey: RemoteIdentity().publicKey)
        var server = RemoteServerCore(identity: mac, macID: macID)
        let record = RemoteRecord.frame(try JSONEncoder.nemsRemote.encode(hello))
        let refused = try server.receive(record)
        #expect(refused.refused?.mismatch.isOursTooOld == true)
        #expect(!refused.outgoing.isEmpty)
        #expect(!server.isConnected)
        hello.protocolVersion = nemsRemoteProtocolVersion
        var fresh = RemoteServerCore(identity: mac, macID: macID)
        #expect(try fresh.receive(RemoteRecord.frame(try JSONEncoder.nemsRemote.encode(hello))).refused == nil)
        #expect(fresh.isConnected)
    }

    @Test func identitiesSurviveSavingAndFingerprintsAreShort() throws {
        let restored = try RemoteIdentity(rawRepresentation: mac.rawRepresentation)
        #expect(restored.publicKey == mac.publicKey)
        let fingerprint = RemoteIdentity.fingerprint(of: mac.publicKey)
        #expect(fingerprint.count == 9)
        #expect(fingerprint == RemoteIdentity.fingerprint(of: restored.publicKey))
    }

    // MARK: - Framing and messages

    @Test func oversizedRecordsAreRefused() {
        var decoder = RemoteRecord.Decoder()
        var length = UInt32(RemoteRecord.maximumLength + 1).bigEndian
        decoder.append(Data(bytes: &length, count: 4))
        #expect(throws: RemoteWireError.recordTooLarge(RemoteRecord.maximumLength + 1)) { try decoder.next() }
    }

    @Test func requestsKnowWhoAnswersThemAndWhatTheyNeed() {
        let pane = UUID()
        #expect(RemoteRequest.typeText(paneID: pane, text: "yes", submit: true).needsFullAccess)
        #expect(RemoteRequest.newTab(workspaceID: UUID(), command: nil).needsFullAccess)
        #expect(RemoteRequest.setKeepAwake(.untilAgentsFinish).needsFullAccess)
        #expect(!RemoteRequest.openTerminal(paneID: pane, fit: nil).needsFullAccess)
        #expect(!RemoteRequest.diff(paneID: pane, path: "a.swift").needsFullAccess)
        #expect(RemoteRequest.note(tabID: UUID()).isForApp)
        #expect(RemoteRequest.closeTab(tabID: UUID()).isForApp)
        #expect(!RemoteRequest.openTerminal(paneID: pane, fit: nil).isForApp)
        #expect(!RemoteRequest.typeText(paneID: pane, text: "", submit: false).isForApp)
    }

    @Test func commitMessagesAreWrittenByTheAppWithTime() throws {
        let pane = UUID()
        let request = RemoteRequest.writeCommitMessage(paneID: pane, paths: ["a.swift"])
        #expect(request.needsFullAccess)
        #expect(request.isForApp)
        #expect(request.feature == .commitMessage)
        #expect(request.answerTimeout > 60)
        #expect(RemoteRequest.diff(paneID: pane, path: "a.swift").answerTimeout == 30)
        let decoded = try JSONDecoder().decode(RemoteRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
        let answer = RemoteResponse.commitMessage("Fix the thing")
        #expect(try JSONDecoder().decode(RemoteResponse.self, from: JSONEncoder().encode(answer)) == answer)
        // A Mac that doesn't say who'd write it.
        var changes = RemoteChanges(paneID: pane, repositoryRoot: "/r", messageAgent: "claude")
        let roundTripped = try JSONDecoder().decode(RemoteChanges.self, from: JSONEncoder().encode(changes))
        #expect(roundTripped.messageAgent == "claude")
        changes.messageAgent = nil
        let older = try JSONDecoder().decode(RemoteChanges.self, from: JSONEncoder().encode(changes))
        #expect(older.messageAgent == nil)
    }

    @Test func liveActivityUpdatesWaitUnlessSomethingNeedsYou() throws {
        let start = Date(timeIntervalSince1970: 1000)
        let quiet = RemoteActivityState(working: 1, agents: ["Claude Code"])
        var busier = quiet
        busier.working = 2
        var asking = quiet
        asking.needsYou = 1
        // First time: sent; urgent only if something needs the user.
        #expect(RemoteHost.activityPush(quiet, last: nil, now: start) == false)
        #expect(RemoteHost.activityPush(asking, last: nil, now: start) == true)
        // Unchanged (whenever made): nothing to send.
        var later = quiet
        later.updatedAt += 60
        #expect(RemoteHost.activityPush(later, last: (quiet, start), now: start.addingTimeInterval(60)) == nil)
        // Changed: waits out the interval, unless more need the user.
        #expect(RemoteHost.activityPush(busier, last: (quiet, start), now: start.addingTimeInterval(5)) == nil)
        #expect(RemoteHost.activityPush(busier, last: (quiet, start), now: start.addingTimeInterval(16)) == false)
        #expect(RemoteHost.activityPush(asking, last: (quiet, start), now: start.addingTimeInterval(1)) == true)
        // Fewer needing the user isn't urgent.
        #expect(RemoteHost.activityPush(quiet, last: (asking, start), now: start.addingTimeInterval(1)) == nil)
    }

    @Test func liveActivityIsOffUnlessADeviceTurnsItOn() throws {
        let older = try JSONDecoder().decode(RemoteNotificationPreferences.self, from: Data(#"{"needsYou":false,"done":true}"#.utf8))
        #expect(!older.liveActivity && !older.needsYou)
        let on = RemoteNotificationPreferences(liveActivity: true)
        #expect(try JSONDecoder().decode(RemoteNotificationPreferences.self, from: JSONEncoder().encode(on)).liveActivity)
        // The pushed content-state is the phone's ContentState: these keys, no dates.
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RemoteActivityState(needsYou: 2, agents: ["Codex"], updatedAt: 5))) as? [String: Any]
        #expect(Set(json?.keys.map { $0 } ?? []) == ["needsYou", "working", "done", "agents", "updatedAt"])
        let message = RelayLiveActivity(contentState: Data("{}".utf8), attributes: Data("{}".utf8), urgent: true).encoded()
        #expect(!message.isEmpty)
    }

    @Test func overviewListsAgentsNeedsYouFirst() throws {
        let working = AgentStatus(agent: "Codex", app: "codex", state: .working, since: Date(timeIntervalSince1970: 100))
        let blocked = AgentStatus(agent: "Claude Code", app: "claude-code", state: .blocked, since: Date(timeIntervalSince1970: 200))
        func pane(_ status: AgentStatus?) -> RemotePane {
            RemotePane(id: UUID(), frame: .whole, workingDirectory: "/tmp", terminal: RemoteTerminalInfo(columns: 80, rows: 24, startedAt: Date(timeIntervalSince1970: 50), agent: status))
        }
        let shell = pane(nil)
        let codex = pane(working)
        let claude = pane(blocked)
        let overview = RemoteOverview(
            mac: RemoteMacInfo(id: macID, name: "Test Mac"),
            workspaces: [RemoteWorkspace(id: UUID(), name: "api-server", colorHex: "#2F6E5E", path: "/tmp", tabs: [
                RemoteTab(id: UUID(), title: "fix auth", panes: [shell, codex, claude]),
            ])],
            // Whole milliseconds: dates travel as milliseconds.
            updatedAt: Date(timeIntervalSince1970: 300)
        )
        #expect(overview.agents.map(\.paneID) == [claude.id, codex.id])
        #expect(overview.pane(shell.id) == shell)

        // And it survives the wire.
        let event = RemoteEvent.overview(overview)
        let decoded = try RemotePacket.event(event).decodeEvent()
        #expect(decoded == event)
    }

    @Test func notificationPreferencesDefaultToEverythingAndFilterAlerts() throws {
        // A device that never chose, and settings a newer phone adds, read as on.
        let empty = try JSONDecoder().decode(RemoteNotificationPreferences.self, from: Data("{}".utf8))
        #expect(empty == RemoteNotificationPreferences())
        let older = try JSONDecoder().decode(RemoteDevice.self, from: JSONEncoder().encode(
            RemoteDevice(id: UUID(), name: "iPhone", kind: "iPhone", publicKey: Data([1]), access: .full, pairedAt: Date())))
        #expect(older.notifications == nil)

        let onlyNeedsYou = RemoteNotificationPreferences(needsYou: true, done: false)
        #expect(onlyNeedsYou.wants(.needsYou))
        #expect(!onlyNeedsYou.wants(.done))
        #expect(!RemoteNotificationPreferences(needsYou: false, done: false).wants(.macRestarted))
        #expect(!RemoteRequest.setNotifications(onlyNeedsYou).needsFullAccess)
        #expect(RemoteRequest.setNotifications(onlyNeedsYou).feature == .notificationSettings)
    }
}

/// Terminal output compressed for phones that read it (`RemotePacket.compressedTerminalKind`).
@Suite struct TerminalCompressionTests {
    private func redraws(_ count: Int) -> Data {
        var data = Data()
        for frame in 0..<count {
            data.append(Data("\u{1b}[?2026h\u{1b}[H  frame \(frame): ✻ Thinking… (esc to interrupt)\r\n\u{1b}[?2026l".utf8))
        }
        return data
    }

    @Test func aBigOutputGoesCompressedAndComesBackTheSame() throws {
        let pane = UUID()
        let packet = RemotePacket.terminal(paneID: pane, bytes: redraws(2000))
        let encoded = packet.encoded(compressingTerminal: true)
        #expect(encoded.first == RemotePacket.compressedTerminalKind)
        #expect(encoded.count * 5 < packet.encoded.count)
        #expect(try RemotePacket(decoding: encoded) == packet)
    }

    @Test func smallOutputAndOlderPhonesGetItAsIs() throws {
        let small = RemotePacket.terminal(paneID: UUID(), bytes: Data("ls\r\n".utf8))
        #expect(small.encoded(compressingTerminal: true).first == RemotePacket.terminalKind)
        let big = RemotePacket.terminal(paneID: UUID(), bytes: redraws(500))
        #expect(big.encoded.first == RemotePacket.terminalKind)
        let message = RemotePacket.message(Data(repeating: 0x61, count: 10_000))
        #expect(message.encoded(compressingTerminal: true) == message.encoded)
    }

    @Test func outputThatDoesntShrinkGoesAsIs() {
        let random = Data((0..<64 * 1024).map { _ in UInt8.random(in: 0...255) })
        let packet = RemotePacket.terminal(paneID: UUID(), bytes: random)
        #expect(packet.encoded(compressingTerminal: true) == packet.encoded)
    }

    /// Never more unpacked than the packet says, and never more than the limit.
    @Test func aPacketLyingAboutItsSizeIsRefused() throws {
        let pane = UUID()
        let encoded = RemotePacket.terminal(paneID: pane, bytes: redraws(2000)).encoded(compressingTerminal: true)
        let sizeRange = (1 + 16)..<(1 + 20)
        for size in [UInt32(10), UInt32(RemotePacket.maximumUnpackedSize + 1), 0] {
            var lying = encoded
            withUnsafeBytes(of: size.bigEndian) { lying.replaceSubrange(sizeRange, with: $0) }
            #expect(throws: RemoteWireError.self) { try RemotePacket(decoding: lying) }
        }
        #expect(throws: RemoteWireError.self) { try RemotePacket(decoding: encoded.prefix(21)) }
    }

    @Test func phonesSayWhatTheyRead() throws {
        let info = RemoteClientInfo(deviceID: UUID(), name: "iPhone", kind: "iPhone", appVersion: "1.0")
        #expect(info.acceptsCompressedTerminal && info.acceptsTerminalFlow)
        let decoded = try JSONDecoder.nemsRemote.decode(RemoteClientInfo.self, from: try JSONEncoder.nemsRemote.encode(info))
        #expect(decoded == info)
        // An older phone says nothing: it gets output as before.
        let old = #"{"deviceID":"\#(UUID().uuidString)","name":"iPhone","kind":"iPhone","appVersion":"1.0"}"#
        let older = try JSONDecoder.nemsRemote.decode(RemoteClientInfo.self, from: Data(old.utf8))
        #expect(older.accepts == nil && !older.acceptsCompressedTerminal && !older.acceptsTerminalFlow)
    }
}
