import Foundation
import Network
import Testing
@testable import NemsProtocol
@testable import NemsRemote
@testable import NemsServer

/// Free use never touches the relay. A real server talks to a fake website and a fake
/// relay, which counts every connection made to it, whatever it's for.
@Suite(.serialized) struct RelayGateTests {
    /// Answers one HTTP request per connection, on 127.0.0.1.
    final class FakeHTTP: @unchecked Sendable {
        typealias Answer = (status: Int, body: String)

        private let lock = NSLock()
        private let queue = DispatchQueue(label: "test.http")
        private let listener: NWListener
        private var answer: @Sendable (String) -> Answer
        private var accepted = 0
        private var lines: [String] = []

        init(_ answer: @escaping @Sendable (String) -> Answer) throws {
            self.answer = answer
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.newConnectionHandler = { [weak self] in self?.serve($0) }
            listener.start(queue: queue)
            guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
        }

        var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }
        var connections: Int { lock.withLock { accepted } }
        func count(_ line: String) -> Int { lock.withLock { lines.filter { $0.hasPrefix(line) }.count } }
        func set(_ answer: @escaping @Sendable (String) -> Answer) { lock.withLock { self.answer = answer } }
        func stop() { listener.cancel() }

        private func serve(_ connection: NWConnection) {
            lock.withLock { accepted += 1 }
            connection.start(queue: queue)
            read(connection, Data())
        }

        private func read(_ connection: NWConnection, _ received: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
                guard let self else { return }
                let all = received + (data ?? Data())
                guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                    if done || error != nil { connection.cancel() } else { self.read(connection, all) }
                    return
                }
                let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
                let length = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                guard all.count - end.upperBound >= length || done else {
                    self.read(connection, all)
                    return
                }
                let request = head.components(separatedBy: "\r\n")[0]
                let answer = self.lock.withLock { self.lines.append(request); return self.answer }(request)
                let text = "HTTP/1.1 \(answer.status) X\r\nContent-Type: application/json\r\nContent-Length: \(answer.body.utf8.count)\r\nConnection: close\r\n\r\n\(answer.body)"
                connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    /// A server, the app on its socket, the website and the relay.
    final class Rig {
        let server: NemsServer
        let app: FrameConnection
        let inbox = RemoteHostTests.AppInbox()
        let website: FakeHTTP
        let relay: FakeHTTP
        let base: URL

        init(website answer: @escaping @Sendable (String) -> FakeHTTP.Answer) throws {
            signal(SIGPIPE, SIG_IGN)
            website = try FakeHTTP(answer)
            // Registers, then turns the socket away: what matters is being contacted.
            relay = try FakeHTTP { line in
                line.hasPrefix("POST /v1/hosts")
                    ? (200, #"{"host_id":"host_test","access_token":"access","refresh_token":"refresh","access_expires_at":"2099-01-01T00:00:00Z"}"#)
                    : (503, "{}")
            }
            base = FileManager.default.temporaryDirectory.appending(path: "nems-gate-\(UUID().uuidString)")
            let socket = NSTemporaryDirectory() + "nems-gate-\(UUID().uuidString.prefix(8)).sock"
            server = NemsServer(socketPath: socket, remoteDirectory: base.appending(path: "remote"))
            try server.start()
            app = FrameConnection(fd: try UnixSocket.connect(path: socket), queue: DispatchQueue(label: "test.app"))
            let inbox = inbox
            app.onFrame = { inbox.receive($0) }
            app.start()
            app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
            try send(.setRelay(url: relay.url, registrationKey: nil))
        }

        func send(_ message: RemoteAppMessage) throws {
            app.send(ClientMessage.remote(try JSONEncoder.nemsRemote.encode(message)))
        }

        func signIn() throws { try send(.setAccount(websiteURL: website.url, token: "account-token")) }

        func end() {
            app.close()
            server.stop()
            website.stop()
            relay.stop()
            try? FileManager.default.removeItem(at: base)
        }
    }

    private static let pro: @Sendable (String) -> FakeHTTP.Answer = { line in
        line.contains("/relay-pass") ? (503, #"{"error":"unavailable"}"#) : (200, me("active", allowed: "true"))
    }

    private static func me(_ state: String, allowed: String, trialEnds: String? = nil) -> String {
        let ends = trialEnds.map { "\"\($0)\"" } ?? "null"
        return #"{"user":{"id":1,"name":"A","email":"a@example.com"},"plan":{"state":"\#(state)","trial_available":false,"trial_ends_at":\#(ends)},"device":{"allowed":\#(allowed)}}"#
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    /// Everything a free user does on the Mac.
    private func useForFree(_ rig: Rig) throws {
        try rig.send(.setEnabled(true))
        #expect(waitUntil { rig.inbox.status?.port != nil })
        try rig.send(.startPairing(macName: "Test Mac"))
        #expect(waitUntil { rig.inbox.invitation != nil })
        #expect(rig.inbox.invitation?.relayCode == nil)
        #expect(rig.inbox.invitation?.relay == nil)
        try rig.send(.removeDevice(UUID()))
        try rig.send(.setAnywhereEnabled(true))
        usleep(700_000)
        #expect(rig.inbox.status?.relay?.isEntitled != true)
        #expect(rig.relay.connections == 0)
    }

    @Test func noRelayBeforeTheAppSaysWhoIsSignedIn() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try useForFree(rig)
    }

    @Test func noRelaySignedOut() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.setAccount(websiteURL: rig.website.url, token: nil))
        try useForFree(rig)
        #expect(rig.website.connections == 0)
    }

    enum NoPro: CaseIterable {
        case free, notOnThePlan, notLinked, trialOver, websiteDown, tokenRefused
    }

    @Test(arguments: NoPro.allCases) func noRelayWithoutPro(_ reason: NoPro) throws {
        let answer: FakeHTTP.Answer = switch reason {
        case .free: (200, Self.me("none", allowed: "true"))
        case .notOnThePlan: (200, Self.me("active", allowed: "false"))
        case .notLinked: (200, Self.me("active", allowed: "null"))
        case .trialOver: (200, Self.me("trial", allowed: "true", trialEnds: "2020-01-01T00:00:00Z"))
        case .websiteDown: (500, "{}")
        case .tokenRefused: (401, "{}")
        }
        let status = answer.status, body = answer.body
        let rig = try Rig(website: { _ in (status, body) })
        defer { rig.end() }
        try rig.signIn()
        #expect(waitUntil { rig.website.connections > 0 })
        try useForFree(rig)
    }

    @Test func proConnects() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.setEnabled(true))
        try rig.signIn()
        #expect(waitUntil { rig.relay.count("POST /v1/hosts") == 1 })
        #expect(waitUntil { rig.inbox.status?.relay?.isEntitled == true })
    }

    @Test func buyingProConnectsWithoutPairingAgain() throws {
        let free = Self.me("none", allowed: "true")
        let rig = try Rig(website: { _ in (200, free) })
        defer { rig.end() }
        try rig.signIn()
        try useForFree(rig)
        rig.website.set(Self.pro)
        // The app sends the account after each of its own checks.
        try rig.signIn()
        #expect(waitUntil { rig.relay.count("POST /v1/hosts") == 1 })
    }

    @Test func losingProStopsTheRelayAndKeepsTheNetwork() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.setEnabled(true))
        try rig.signIn()
        #expect(waitUntil { rig.inbox.status?.relay?.hostID != nil })
        let free = Self.me("none", allowed: "true")
        rig.website.set { _ in (200, free) }
        try rig.signIn()
        #expect(waitUntil { rig.inbox.status?.relay?.isEntitled == false })
        usleep(400_000)
        let after = rig.relay.connections
        usleep(3_000_000)
        #expect(rig.relay.connections == after)
        #expect(rig.inbox.status?.port != nil)
    }

    @Test func signingOutStopsTheRelay() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.setEnabled(true))
        try rig.signIn()
        #expect(waitUntil { rig.inbox.status?.relay?.hostID != nil })
        try rig.send(.setAccount(websiteURL: rig.website.url, token: nil))
        #expect(waitUntil { rig.inbox.status?.relay?.isEntitled == false })
        usleep(400_000)
        let after = rig.relay.connections
        usleep(3_000_000)
        #expect(rig.relay.connections == after)
    }

    /// The relay treats a refresh token used twice as stolen and signs the Mac out.
    @Test func turningItOffAndOnKeepsTheOneSetOfTokens() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.setEnabled(true))
        try rig.signIn()
        #expect(waitUntil { rig.inbox.status?.relay?.hostID != nil })
        for enabled in [false, true, false, true] {
            try rig.send(.setAnywhereEnabled(enabled))
            usleep(200_000)
        }
        #expect(rig.relay.count("POST /v1/auth/refresh") == 0)
        #expect(rig.relay.count("POST /v1/hosts") == 1)
    }

    @Test func withProEachSwitchIsItsOwn() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.setEnabled(true))
        try rig.signIn()
        #expect(waitUntil { rig.inbox.status?.relay?.isEntitled == true })
        try rig.send(.setEnabled(false))
        #expect(waitUntil { rig.inbox.status?.isEnabled == false })
        #expect(rig.inbox.status?.isAnywhereEnabled == true)
        #expect(rig.inbox.status?.port == nil)
        try rig.send(.setAnywhereEnabled(false))
        #expect(waitUntil { rig.inbox.status?.isAnywhereEnabled == false })
        try rig.send(.setEnabled(true))
        #expect(waitUntil { rig.inbox.status?.isEnabled == true })
        #expect(rig.inbox.status?.isAnywhereEnabled == false)
    }

    @Test func turnedOffWhileFreeStaysOffAfterUpgrading() throws {
        let free = Self.me("none", allowed: "true")
        let rig = try Rig(website: { _ in (200, free) })
        defer { rig.end() }
        try rig.signIn()
        try useForFree(rig)
        try rig.send(.setEnabled(false))
        #expect(waitUntil { rig.inbox.status?.isEnabled == false })
        rig.website.set(Self.pro)
        try rig.signIn()
        #expect(waitUntil { rig.inbox.status?.relay?.isEntitled == true })
        usleep(500_000)
        #expect(rig.inbox.status?.isAnywhereEnabled == false)
        #expect(rig.relay.connections == 0)
    }

    @Test func proWithAccessOffDoesntConnect() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.signIn()
        #expect(waitUntil { rig.inbox.status?.relay?.isEntitled == true })
        usleep(500_000)
        #expect(rig.relay.connections == 0)
    }

    @Test func showingACodeDoesntTurnAccessOn() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.startPairing(macName: "Test Mac"))
        usleep(400_000)
        #expect(rig.inbox.invitation == nil)
        #expect(rig.inbox.status?.isEnabled != true)
    }

    @Test func aBuildWithoutPlansUsesItsRelay() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.setEnabled(true))
        try rig.send(.setAccount(websiteURL: nil, token: nil))
        #expect(waitUntil { rig.relay.count("POST /v1/hosts") == 1 })
        #expect(rig.website.connections == 0)
        // Its one switch still turns everything off.
        try rig.send(.setEnabled(false))
        #expect(waitUntil { rig.inbox.status?.isAnywhereEnabled == false })
    }

    @Test func aConfigFromBeforeTheSwitchesKeepsItsMac() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "nems-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        for enabled in [true, false] {
            try Data(#"{"macID":"\#(id.uuidString)","isEnabled":\#(enabled),"port":51234}"#.utf8).write(to: directory.appending(path: "remote.json"))
            let store = RemoteStore(directory: directory)
            #expect(store.config.macID == id)
            #expect(store.config.port == 51234)
            #expect(store.config.isAnywhereOn == enabled)
        }
    }

    @Test func theSettingsGetAnAddressToType() throws {
        let rig = try Rig(website: Self.pro)
        defer { rig.end() }
        try rig.send(.setEnabled(true))
        #expect(waitUntil { rig.inbox.status?.addresses?.isEmpty == false })
        let first = try #require(rig.inbox.status?.addresses?.first)
        #expect(LocalAddress(first)?.port == rig.inbox.status?.port)
        try rig.send(.setEnabled(false))
        #expect(waitUntil { rig.inbox.status?.addresses?.isEmpty == true })
    }

    @Test func pairedMacsKeepTheirPort() {
        #expect(RemoteHost.preferredPort(saved: 51234, hasDevices: true, default: 47820) == 51234)
        #expect(RemoteHost.preferredPort(saved: 51234, hasDevices: false, default: 47820) == 47820)
        #expect(RemoteHost.preferredPort(saved: nil, hasDevices: true, default: 47820) == 47820)
        #expect(RemoteHost.preferredPort(saved: nil, hasDevices: false, default: nil) == nil)
    }
}
