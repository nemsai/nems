import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsRemote
@testable import NemsServer

/// The relay's wire format, checked against bytes from the Go relay's generated code
/// (nems-relay/proto/envelope.proto), so the hand-written coder can't drift from it.
@Suite struct RelayWireTests {
    private func hex(_ string: String) -> Data {
        var data = Data()
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    @Test func envelopeMatchesGo() throws {
        let go = hex("080112076465765f6162631a08686f73745f78797a28ac0230163a04000102ff40effdfad7ecd9fef6fe01")
        let envelope = try RelayEnvelope(decoding: go)
        #expect(envelope.version == 1)
        #expect(envelope.from == "dev_abc")
        #expect(envelope.to == "host_xyz")
        #expect(envelope.seq == 300)
        #expect(envelope.knownKind == .tunnelData)
        #expect(envelope.payload == Data([0, 1, 2, 255]))
        #expect(envelope.tunnel == 0xfeedfacecafebeef)
        // Same field order as Go, so the bytes match exactly.
        #expect(envelope.encoded() == go)
    }

    @Test func helloMatchesGo() {
        #expect(RelayHello(token: "v1.abc.def", clientVersion: "nems-mac/1").encoded() == hex("0a0a76312e6162632e646566120a6e656d732d6d61632f31"))
    }

    /// A host's pass is field 3; devices (no pass) send exactly what they did before.
    @Test func helloCarriesAHostsPass() {
        #expect(RelayHello(token: "v1.abc.def", clientVersion: "nems-mac/1", pass: "NP1.p.s").encoded() == hex("0a0a76312e6162632e646566120a6e656d732d6d61632f311a074e50312e702e73"))
        #expect(RelayHello(token: "v1.abc.def", clientVersion: "nems-mac/1", pass: "").encoded() == RelayHello(token: "v1.abc.def", clientVersion: "nems-mac/1").encoded())
    }

    @Test func welcomeFromGo() throws {
        let welcome = try RelayWelcome(decoding: hex("0a0273311208686f73745f78797a1a300a076465765f6162631002180120fbd0c8a1a633280232104a616d6965e2809973206950686f6e653a066970686f6e6520a09c01"))
        #expect(welcome.sessionID == "s1")
        #expect(welcome.selfID == "host_xyz")
        #expect(welcome.heartbeatInterval == 20)
        let peer = try #require(welcome.peers.first)
        #expect(peer.id == "dev_abc")
        #expect(peer.role == .device)
        #expect(peer.isOnline)
        #expect(peer.access == 2)
        #expect(peer.name == "Jamie’s iPhone")
        #expect(peer.platform == "iphone")
        #expect(peer.lastSeen == Date(timeIntervalSince1970: 1_762_617_600.123))
    }

    @Test func errorAndPresenceFromGo() throws {
        let error = try RelayError(decoding: hex("080a120a72657374617274696e6718b96022076465765f6162633815"))
        #expect(error.code == .serverRestart)
        #expect(error.message == "restarting")
        #expect(error.retryAfter == 12.345)
        #expect(error.refTo == "dev_abc")
        #expect(error.refKind == RelayKind.tunnelOpen.rawValue)

        let presence = try RelayPresence(decoding: hex("0a076465765f616263100220fbd0c8a1a633"))
        #expect(presence.id == "dev_abc")
        #expect(!presence.isOnline)
        #expect(presence.lastSeen != nil)
    }

    @Test func unknownFieldsAndKindsSurvive() throws {
        // Field 15 (a varint) and 16 (bytes) from some future relay are skipped.
        var data = RelayEnvelope(kind: .tunnelOpen, to: "host_1", tunnel: 9).encoded()
        data.append(contentsOf: [0x78, 0x05, 0x82, 0x01, 0x02, 0xAA, 0xBB])
        let envelope = try RelayEnvelope(decoding: data)
        #expect(envelope.knownKind == .tunnelOpen)
        #expect(envelope.tunnel == 9)

        var future = RelayEnvelope(kind: .unspecified)
        future.kind = 99
        #expect(try RelayEnvelope(decoding: future.encoded()).kind == 99)
        #expect(try RelayEnvelope(decoding: future.encoded()).knownKind == nil)
    }

    @Test func truncatedDataThrows() {
        let data = RelayEnvelope(kind: .tunnelData, to: "host_1", payload: Data(repeating: 7, count: 50)).encoded()
        #expect(throws: ProtoError.self) { try RelayEnvelope(decoding: data.prefix(data.count - 10)) }
    }

    @Test func pushMatchesGo() throws {
        let push = RelayPush(sealed: Data([1, 2, 3]), category: .needsYou, collapseID: "pane-1")
        #expect(push.encoded() == hex("0a0301020310011a0670616e652d31"))
        let peers = try RelayPeerList(decoding: hex("0a0d0a056465765f31100242020909"))
        #expect(peers.peers.first?.publicKey == Data([9, 9]))
        #expect(peers.peers.first?.role == .device)
    }

    @Test func pushSealOpensOnlyForTheDevice() throws {
        let mac = RemoteIdentity()
        let phone = RemoteIdentity()
        let alert = PushAlert(category: .needsYou, title: "Claude Code needs you", body: "Allow rm -rf build?", macID: UUID(), paneID: "p1",
                              sentAt: Date(timeIntervalSince1970: 1_762_617_600))
        let sealed = try PushSeal.seal(alert, mac: mac, devicePublicKey: phone.publicKey)
        #expect(sealed.first == PushSeal.version)
        #expect(try PushSeal.open(sealed, device: phone, macPublicKey: mac.publicKey) == alert)
        // Another device, or another Mac's key, can't open it.
        #expect(throws: (any Error).self) { try PushSeal.open(sealed, device: RemoteIdentity(), macPublicKey: mac.publicKey) }
        #expect(throws: (any Error).self) { try PushSeal.open(sealed, device: phone, macPublicKey: RemoteIdentity().publicKey) }
        var tampered = sealed
        tampered[tampered.count - 1] ^= 1
        #expect(throws: (any Error).self) { try PushSeal.open(tampered, device: phone, macPublicKey: mac.publicKey) }
        // Long text is cut so the alert stays within the relay's limit.
        var long = alert
        long.body = String(repeating: "é", count: 5000)
        #expect(try PushSeal.seal(long, mac: mac, devicePublicKey: phone.publicKey).count <= PushSeal.maxSealedBytes)
    }

    @Test func invitationKeepsRelayFields() throws {
        let invitation = PairingInvitation(macID: UUID(), macName: "Mac", macPublicKey: Data(repeating: 1, count: 32),
                                           relay: URL(string: "https://relay.example"), relayHostID: "host_1", relayCode: "ABCD-EFGH")
        let read = try #require(PairingInvitation(url: invitation.url))
        #expect(read.relayHostID == "host_1")
        #expect(read.relayCode == "ABCD-EFGH")
        // An invitation from before the relay still reads.
        var old = invitation
        old.relayHostID = nil
        old.relayCode = nil
        old.relay = nil
        let readOld = try #require(PairingInvitation(url: old.url))
        #expect(readOld.relay == nil && readOld.relayCode == nil && readOld.macID == old.macID)
    }
}

/// The Mac and a phone through a real relay. Needs one running:
///
///     NEMS_RELAY_TEST_URL=http://localhost:18090 NEMS_RELAY_TEST_KEY=… swift test --filter RelayEndToEndTests
@Suite struct RelayPushTargetTests {
    private func peer(_ id: String, online: Bool = false, seen: TimeInterval? = nil) -> RelayPeer {
        var peer = RelayPeer()
        peer.id = id
        peer.role = .device
        peer.isOnline = online
        peer.lastSeen = seen.map { Date(timeIntervalSince1970: $0) }
        peer.publicKey = Data([1, 2, 3])
        return peer
    }

    /// A device paired again has two relay entries: one alert, to the one in use.
    @Test func aDeviceOnTheRelayTwiceIsAlertedOnce() {
        let old = peer("dev_old", seen: 100)
        let new = peer("dev_new", seen: 200)
        #expect(RelayHostLink.newest(of: [old, new], tunnels: []).map(\.id) == "dev_new")
        #expect(RelayHostLink.newest(of: [new, old], tunnels: []).map(\.id) == "dev_new")
        #expect(RelayHostLink.newest(of: [peer("dev_old", online: true, seen: 100), new], tunnels: []).map(\.id) == "dev_old")
        #expect(RelayHostLink.newest(of: [old, new], tunnels: ["dev_old"]).map(\.id) == "dev_old")
        #expect(RelayHostLink.newest(of: [], tunnels: []) == nil)
    }
}

@Suite(.serialized) struct RelayEndToEndTests {
    static let relayURL = ProcessInfo.processInfo.environment["NEMS_RELAY_TEST_URL"].flatMap(URL.init(string:))
    static let registrationKey = ProcessInfo.processInfo.environment["NEMS_RELAY_TEST_KEY"]
    /// Where `relay-client fake-apns` writes the pushes it gets (the relay started with
    /// APNS_ENDPOINT pointing at it); the push part is skipped without it.
    static let fakeAPNsLog = ProcessInfo.processInfo.environment["NEMS_FAKE_APNS_LOG"]

    /// A phone on the relay: claims the code, opens a tunnel, runs the client core in it.
    final class RelayPhone: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.relay-phone")
        private var core: RemoteClientCore
        private var socket: RelaySocket?
        private(set) var events: [RemoteEvent] = []
        private(set) var relayEvents: [String] = []
        private(set) var peerCounts: [Int] = []
        private let tunnel = UInt64.random(in: 1...UInt64.max)
        private let hostID: String

        init(invitation: PairingInvitation, identity: RemoteIdentity, deviceID: UUID, paired: Bool = false) {
            core = RemoteClientCore(
                identity: identity,
                client: RemoteClientInfo(deviceID: deviceID, name: "Relay iPhone", kind: "iPhone", appVersion: "1.0"),
                mac: paired ? .paired(id: invitation.macID, publicKey: invitation.macPublicKey) : .pairing(invitation)
            )
            hostID = invitation.relayHostID ?? ""
        }

        func connect(baseURL: URL, tokens: RelayTokens) {
            let socket = RelaySocket(baseURL: baseURL, role: .device, tokens: tokens, clientVersion: "test", queue: queue) { [weak self] event in
                self?.handle(event)
            }
            self.socket = socket
            queue.sync { socket.start() }
        }

        private func handle(_ event: RelaySocket.Event) {
            switch event {
            case .connected:
                relayEvents.append("connected")
                socket?.send(RelayEnvelope(kind: .tunnelOpen, to: hostID, tunnel: tunnel))
                socket?.send(RelayEnvelope(kind: .tunnelData, to: hostID, tunnel: tunnel, payload: core.start()))
            case .envelope(let envelope):
                switch envelope.knownKind {
                case .tunnelData:
                    guard let result = try? core.receive(envelope.payload) else { return }
                    events += result.packets.compactMap { try? $0.decodeEvent() }
                    if !result.outgoing.isEmpty {
                        socket?.send(RelayEnvelope(kind: .tunnelData, to: hostID, tunnel: tunnel, payload: result.outgoing))
                    }
                case .tunnelClose:
                    relayEvents.append("tunnel closed")
                case .peers:
                    peerCounts.append((try? RelayPeerList(decoding: envelope.payload))?.peers.count ?? -1)
                default:
                    break
                }
            case .disconnected(let reason):
                relayEvents.append("disconnected: \(reason)")
            case .signedOut:
                relayEvents.append("signed out")
            case .passRefused(let reason):
                relayEvents.append("pass refused: \(reason)")
            }
        }

        var gotWelcome: Bool {
            queue.sync { events.contains { if case .welcome = $0 { true } else { false } } }
        }

        var log: String { queue.sync { relayEvents.joined(separator: ", ") } }
        var lastPeerCount: Int? { queue.sync { peerCounts.last } }

        func stop() { queue.sync { socket?.stop() } }
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    @Test(.enabled(if: RelayEndToEndTests.relayURL != nil))
    func aPhonePairsThroughTheRelay() async throws {
        signal(SIGPIPE, SIG_IGN)
        let relayURL = try #require(Self.relayURL)
        let base = FileManager.default.temporaryDirectory.appending(path: "nems-relay-test-\(UUID().uuidString)")
        let socketPath = NSTemporaryDirectory() + "nems-relay-\(getpid()).sock"
        let server = NemsServer(socketPath: socketPath, remoteDirectory: base.appending(path: "remote"))
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: base)
        }

        let app = FrameConnection(fd: try UnixSocket.connect(path: socketPath), queue: DispatchQueue(label: "test.app"))
        let appInbox = RemoteHostTests.AppInbox()
        app.onFrame = { appInbox.receive($0) }
        app.start()
        defer { app.close() }
        app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        func sendRemote(_ message: RemoteAppMessage) throws {
            app.send(ClientMessage.remote(try JSONEncoder.nemsRemote.encode(message)))
        }

        // Turn remote access on with the relay: the Mac registers and connects.
        try sendRemote(.setRelay(url: relayURL, registrationKey: Self.registrationKey))
        try sendRemote(.setEnabled(true))
        // No website: nothing to check a plan with.
        try sendRemote(.setAccount(websiteURL: nil, token: nil))
        #expect(waitUntil { appInbox.status?.relay?.isConnected == true }, "relay status: \(String(describing: appInbox.status?.relay))")
        let hostID = try #require(appInbox.status?.relay?.hostID)

        // The QR code carries the relay and a one-time code.
        try sendRemote(.startPairing(macName: "Test Mac"))
        #expect(waitUntil { appInbox.invitation != nil })
        let invitation = try #require(appInbox.invitation)
        #expect(invitation.relay == relayURL)
        #expect(invitation.relayHostID == hostID)
        let code = try #require(invitation.relayCode)

        // The phone claims the code, connects to the relay, and pairs through a tunnel.
        let identity = RemoteIdentity()
        let api = RelayAPI(baseURL: relayURL)
        let claim = try await api.claim(code: code, publicKey: identity.publicKey, name: "Relay iPhone", platform: "iphone", accessToken: nil)
        #expect(claim.hostID == hostID)
        let issued = try #require(claim.tokens)
        let tokens = RelayTokens(api: api, refreshToken: issued.refreshToken, accessToken: issued.accessToken, expiresAt: issued.accessExpiresAt, onRotate: { _ in })
        let deviceID = UUID()
        var phone = RelayPhone(invitation: invitation, identity: identity, deviceID: deviceID)
        phone.connect(baseURL: relayURL, tokens: tokens)
        defer { phone.stop() }

        #expect(waitUntil { phone.gotWelcome }, "phone: \(phone.log)")
        #expect(waitUntil { appInbox.status?.devices.first?.isConnected == true })

        if let logPath = Self.fakeAPNsLog {
            // The phone goes to the background; an agent then needs the user.
            let token = String(repeating: "ab", count: 32) + String(UInt32.random(in: 0...UInt32.max), radix: 16)
            try await api.setPushToken(deviceID: claim.deviceID, token: token, environment: .sandbox, accessToken: try await tokens.accessToken())
            phone.stop()
            #expect(waitUntil { appInbox.status?.devices.first?.isConnected == false })
            let pane = UUID()
            server.queue.sync {
                server.remote?.agentStatusChanged(of: pane, from: nil, to: AgentStatus(agent: "Claude Code", state: .blocked, message: "Allow rm -rf build?", since: Date()))
            }
            // Apple got it with the generic text; only the phone can open the real one.
            var pushed: [String: Any]?
            #expect(waitUntil {
                let lines = (try? String(contentsOfFile: logPath, encoding: .utf8))?.split(separator: "\n") ?? []
                pushed = lines.lazy.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }.first { $0["token"] as? String == token }
                return pushed != nil
            }, "no push for \(token) in \(logPath)")
            let payload = try #require(pushed?["payload"] as? [String: Any])
            #expect(pushed?["collapse"] as? String == pane.uuidString)
            let alert = try #require((payload["aps"] as? [String: Any])?["alert"] as? [String: Any])
            #expect(alert["body"] as? String == "An agent needs you")
            let nems = try #require(payload["nems"] as? [String: Any])
            #expect(nems["host"] as? String == hostID)
            let sealedText = try #require(nems["sealed"] as? String)
            let sealed = try #require(Data(base64Encoded: sealedText))
            let opened = try PushSeal.open(sealed, device: identity, macPublicKey: invitation.macPublicKey)
            #expect(opened.title == "Claude Code needs you")
            #expect(opened.body.hasPrefix("Allow rm -rf build?"))
            #expect(opened.macID == invitation.macID && opened.category == .needsYou)

            // Back in the foreground: connected, so no alerts.
            phone = RelayPhone(invitation: invitation, identity: identity, deviceID: deviceID, paired: true)
            phone.connect(baseURL: relayURL, tokens: tokens)
            #expect(waitUntil { phone.gotWelcome }, "phone: \(phone.log)")
            #expect(waitUntil { appInbox.status?.devices.first?.isConnected == true })
        }

        // Removing the device on the Mac closes the tunnel and unpairs it on the relay.
        let device = try #require(appInbox.status?.devices.first)
        try sendRemote(.removeDevice(device.id))
        #expect(waitUntil { phone.events.contains { if case .unpaired = $0 { true } else { false } } }, "phone: \(phone.log)")
        #expect(waitUntil { phone.lastPeerCount == 0 }, "phone: \(phone.log)")
    }
}
