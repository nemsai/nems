import Foundation
import Network
import Testing
@testable import NemsProtocol
@testable import NemsRemote
@testable import NemsServer

/// The background server's remote host, end to end: a fake Nems app on the Unix socket,
/// and a fake phone over TCP using `RemoteClientCore`, as the iPhone app will.
@Suite(.serialized) struct RemoteHostTests {
    /// The app's side: remote messages from the server, and everything else.
    final class AppInbox: @unchecked Sendable {
        private let lock = NSLock()
        private var remote: [RemoteServerMessage] = []
        private var output: [UUID: Data] = [:]

        func receive(_ frame: Frame) {
            lock.lock(); defer { lock.unlock() }
            switch frame {
            case .data(let id, let bytes):
                output[id, default: Data()].append(bytes)
            case .control:
                if case .remote(let json)? = try? frame.decodeMessage(ServerMessage.self),
                   let message = try? JSONDecoder.nemsRemote.decode(RemoteServerMessage.self, from: json) {
                    remote.append(message)
                }
            case .textLine:
                break
            }
        }

        var messages: [RemoteServerMessage] {
            lock.lock(); defer { lock.unlock() }
            return remote
        }

        var invitation: PairingInvitation? {
            messages.lazy.compactMap { if case .pairingInvitation(let invitation) = $0 { invitation } else { nil } }.last
        }

        var status: RemoteHostStatus? {
            messages.lazy.compactMap { if case .status(let status) = $0 { status } else { nil } }.last
        }

        var requests: [(UUID, RemoteRequest)] {
            messages.compactMap { if case .request(let id, _, let request) = $0 { (id, request) } else { nil } }
        }
    }

    /// The phone: a TCP connection to the Mac, with the shared client core.
    final class FakePhone: @unchecked Sendable {
        private let lock = NSLock()
        private var core: RemoteClientCore
        private let connection: NWConnection
        private let queue = DispatchQueue(label: "test.phone")
        private var events: [RemoteEvent] = []
        private var output: [UUID: Data] = [:]
        private var streamFrames: [UInt32: [RemoteStreamFrame]] = [:]
        private(set) var isClosed = false
        let deviceID: UUID

        init(identity: RemoteIdentity, info: RemoteClientInfo, mac: RemoteClientCore.Mac, port: UInt16) {
            deviceID = info.deviceID
            core = RemoteClientCore(identity: identity, client: info, mac: mac)
            connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            connection.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { self?.markClosed() }
                if case .failed = state { self?.markClosed() }
            }
            connection.start(queue: queue)
            connection.send(content: core.start(), completion: .idempotent)
            receive()
        }

        private func markClosed() {
            lock.lock(); isClosed = true; lock.unlock()
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.lock.lock()
                    let result = try? self.core.receive(data)
                    for packet in result?.packets ?? [] {
                        switch packet {
                        case .terminal(let id, let bytes): self.output[id, default: Data()].append(bytes)
                        case .message: if let event = try? packet.decodeEvent() { self.events.append(event) }
                        case .stream(let id, let frame): self.streamFrames[id, default: []].append(frame)
                        }
                    }
                    self.lock.unlock()
                    if let outgoing = result?.outgoing, !outgoing.isEmpty {
                        self.connection.send(content: outgoing, completion: .idempotent)
                    }
                }
                if complete || error != nil { self.markClosed() } else { self.receive() }
            }
        }

        @discardableResult
        func send(_ request: RemoteRequest) -> UUID {
            let id = UUID()
            lock.lock()
            let bytes = try? core.send(request, id: id)
            lock.unlock()
            if let bytes { connection.send(content: bytes, completion: .idempotent) }
            return id
        }

        func send(_ frame: RemoteStreamFrame, on stream: UInt32) {
            lock.lock()
            let bytes = try? core.seal(.stream(id: stream, frame))
            lock.unlock()
            if let bytes { connection.send(content: bytes, completion: .idempotent) }
        }

        /// The data received on a stream so far.
        func streamData(_ id: UInt32) -> Data {
            lock.lock(); defer { lock.unlock() }
            return (streamFrames[id] ?? []).reduce(into: Data()) { if case .data(let bytes) = $1 { $0.append(bytes) } }
        }

        func streamClosed(_ id: UInt32) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return (streamFrames[id] ?? []).contains { if case .close = $0 { true } else { false } }
        }

        func type(_ text: String, in pane: UUID) {
            lock.lock()
            let bytes = try? core.seal(.terminal(paneID: pane, bytes: Data(text.utf8)))
            lock.unlock()
            if let bytes { connection.send(content: bytes, completion: .idempotent) }
        }

        func response(to id: UUID) -> RemoteResponse? {
            lock.lock(); defer { lock.unlock() }
            return events.lazy.compactMap { if case .response(id, let response) = $0 { response } else { nil } }.first
        }

        var all: [RemoteEvent] {
            lock.lock(); defer { lock.unlock() }
            return events
        }

        func text(for pane: UUID) -> String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: output[pane] ?? Data(), as: UTF8.self)
        }

        func close() {
            connection.cancel()
        }
    }

    func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    func sendRemote(_ message: RemoteAppMessage, on app: FrameConnection) throws {
        app.send(ClientMessage.remote(try JSONEncoder.nemsRemote.encode(message)))
    }

    @Test func pairOpenATerminalTypeAndGetUnpaired() throws {
        signal(SIGPIPE, SIG_IGN)
        let base = FileManager.default.temporaryDirectory.appending(path: "nems-remote-test-\(UUID().uuidString)")
        let socket = NSTemporaryDirectory() + "nems-remote-\(getpid()).sock"
        let server = NemsServer(socketPath: socket, remoteDirectory: base.appending(path: "remote"))
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: base)
        }

        // The app: say hello, turn remote access on, ask for a code.
        let queue = DispatchQueue(label: "test.app")
        let app = FrameConnection(fd: try UnixSocket.connect(path: socket), queue: queue)
        let appInbox = AppInbox()
        app.onFrame = { appInbox.receive($0) }
        app.start()
        app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        try sendRemote(.setEnabled(true), on: app)
        #expect(waitUntil { appInbox.status?.port != nil })
        try sendRemote(.startPairing(macName: "Test Mac"), on: app)
        #expect(waitUntil { appInbox.invitation != nil })
        let invitation = try #require(appInbox.invitation)
        // Never this Mac's name: phones nearby would dial the test, test phones the real Mac.
        let serviceName = try #require(invitation.bonjourName)
        #expect(serviceName.hasPrefix("Nems test "))
        #expect(serviceName != RemoteHost.macName)
        let port = try #require(appInbox.status?.port)
        #expect(invitation.endpoints.allSatisfy { $0.port == port })

        // A session in a tab, and the layout as the app would publish it.
        let pane = UUID()
        app.send(ClientMessage.create(SessionSpec(id: pane, workingDirectory: NSTemporaryDirectory(), command: "/bin/sh")))
        let tab = RemoteTab(id: UUID(), title: "fix auth", panes: [RemotePane(id: pane, frame: .whole, workingDirectory: NSTemporaryDirectory())])
        let workspace = RemoteWorkspace(id: UUID(), name: "api-server", colorHex: "#2F6E5E", path: NSTemporaryDirectory(), tabs: [tab])
        try sendRemote(.publishOverview(RemoteOverview(mac: RemoteMacInfo(id: invitation.macID, name: "Test Mac"), workspaces: [workspace])), on: app)

        // The phone pairs with the code.
        let identity = RemoteIdentity()
        let info = RemoteClientInfo(deviceID: UUID(), name: "Test iPhone", kind: "iPhone", appVersion: "1.0")
        let phone = FakePhone(identity: identity, info: info, mac: .pairing(invitation), port: port)
        #expect(waitUntil { phone.all.contains { if case .welcome(let mac, _) = $0 { mac.access == .full } else { false } } })
        #expect(waitUntil { appInbox.messages.contains { if case .paired(let device) = $0 { device.id == info.deviceID } else { false } } })
        #expect(waitUntil { appInbox.status?.devices.first?.isConnected == true })

        // The overview has the live session filled in.
        let overviewRequest = phone.send(.subscribeOverview)
        #expect(waitUntil { phone.response(to: overviewRequest) != nil })
        guard case .overview(let overview)? = phone.response(to: overviewRequest) else {
            Issue.record("Expected an overview")
            return
        }
        #expect(overview.workspaces.first?.tabs.first?.panes.first?.terminal != nil)
        #expect(overview.mac.isAppRunning)

        // Open the terminal at the Mac's size, type, see the output.
        let open = phone.send(.openTerminal(paneID: pane, fit: nil))
        #expect(waitUntil { phone.response(to: open) != nil })
        phone.type("echo remote-$((40 + 2))\r", in: pane)
        #expect(waitUntil { phone.text(for: pane).contains("remote-42") })

        // A photo: saved on the Mac, its path typed into the pane for the agent.
        let photo = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
        let pasted = phone.send(.pasteImage(paneID: pane, data: photo, fileExtension: "jpg"))
        #expect(waitUntil { phone.response(to: pasted) == .ok })
        #expect(waitUntil { phone.text(for: pane).contains("nems-images/image-") })
        let folder = FileManager.default.temporaryDirectory.appending(path: "nems-images")
        let saved = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first { FileManager.default.contents(atPath: $0.path) == photo }
        #expect(saved != nil)
        saved.map { try? FileManager.default.removeItem(at: $0) }
        phone.type("\u{15}", in: pane)
        let notAPhoto = phone.send(.pasteImage(paneID: pane, data: Data("#!/bin/sh".utf8), fileExtension: "sh"))
        #expect(waitUntil { if case .failure? = phone.response(to: notAPhoto) { true } else { false } })

        // The device's choice of alerts is kept with it on the Mac.
        let quiet = RemoteNotificationPreferences(needsYou: true, done: false)
        let chose = phone.send(.setNotifications(quiet))
        #expect(waitUntil { phone.response(to: chose) == .ok })
        #expect(waitUntil { appInbox.status?.devices.first?.notifications == quiet })

        // The transcript is the server's: answered without the app (no agent runs in this shell).
        let feed = phone.send(.feed(paneID: pane))
        #expect(waitUntil { if case .unavailable? = phone.response(to: feed) { true } else { false } })
        #expect(!appInbox.requests.contains { $0.1 == .feed(paneID: pane) })

        // App-owned requests are passed to the app and answered through it.
        let note = phone.send(.note(tabID: tab.id))
        #expect(waitUntil { appInbox.requests.contains { $0.1 == .note(tabID: tab.id) } })
        let forwarded = try #require(appInbox.requests.first { $0.1 == .note(tabID: tab.id) })
        try sendRemote(.reply(requestID: forwarded.0, .note(RemoteNote(tabID: tab.id, markdown: "# Fix login"))), on: app)
        #expect(waitUntil { phone.response(to: note) == .note(RemoteNote(tabID: tab.id, markdown: "# Fix login")) })

        // Read only: typing is refused and doesn't reach the shell.
        try sendRemote(.setAccess(deviceID: info.deviceID, .readOnly), on: app)
        #expect(waitUntil { phone.all.contains(.accessChanged(.readOnly)) })
        let typed = phone.send(.typeText(paneID: pane, text: "echo should-not-run", submit: true))
        #expect(waitUntil { if case .denied? = phone.response(to: typed) { true } else { false } })
        phone.type("echo nor-this\r", in: pane)
        usleep(400_000)
        #expect(!phone.text(for: pane).contains("nor-this"))

        // Reconnecting later: hello with the same key works without a code.
        phone.close()
        #expect(waitUntil { appInbox.status?.devices.first?.isConnected == false })
        let again = FakePhone(identity: identity, info: info, mac: .paired(id: invitation.macID, publicKey: invitation.macPublicKey), port: port)
        #expect(waitUntil { again.all.contains { if case .welcome = $0 { true } else { false } } })

        // The code worked once; a second phone with it is refused.
        let thief = FakePhone(identity: RemoteIdentity(), info: RemoteClientInfo(deviceID: UUID(), name: "Other", kind: "iPhone", appVersion: "1.0"), mac: .pairing(invitation), port: port)
        #expect(waitUntil { thief.isClosed })
        #expect(!thief.all.contains { if case .welcome = $0 { true } else { false } })

        // Removed on the Mac: told so, and disconnected.
        try sendRemote(.removeDevice(info.deviceID), on: app)
        #expect(waitUntil { again.all.contains(.unpaired) })
        #expect(waitUntil { again.isClosed })
        #expect(waitUntil { appInbox.status?.devices.isEmpty == true })

        // Everything above is in the log.
        try sendRemote(.loadLog(limit: 50), on: app)
        #expect(waitUntil {
            appInbox.messages.contains { message in
                guard case .log(let entries) = message else { return false }
                let actions = entries.map(\.action)
                return actions.contains("Paired") && actions.contains { $0.hasPrefix("Typed in") } && entries.contains(where: \.wasDenied)
            }
        })
        app.close()
    }

    /// A stream that isn't a network connection, as a relay session will be: the host's
    /// end of an in-memory pipe whose other end is a phone in this test.
    final class PipeTransport: RemoteTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var queue: DispatchQueue?
        private var handler: (@Sendable (RemoteTransportEvent) -> Void)?
        private var isClosed = false
        /// Bytes the host sent, for the phone.
        var toPhone: (@Sendable (Data) -> Void)?

        func start(queue: DispatchQueue, handler: @escaping @Sendable (RemoteTransportEvent) -> Void) {
            lock.lock(); self.queue = queue; self.handler = handler; lock.unlock()
        }

        func send(_ bytes: Data, sent: (@Sendable () -> Void)?) {
            toPhone?(bytes)
            if let sent { queue?.async { sent() } }
        }

        func close() {
            lock.lock()
            guard !isClosed else { lock.unlock(); return }
            isClosed = true
            let handler = handler, queue = queue
            lock.unlock()
            queue?.async { handler?(.closed) }
        }

        /// Bytes from the phone, for the host.
        func fromPhone(_ bytes: Data) {
            lock.lock(); let handler = handler, queue = queue, closed = isClosed; lock.unlock()
            guard !closed else { return }
            queue?.async { handler?(.received(bytes)) }
        }

        var closed: Bool {
            lock.lock(); defer { lock.unlock() }
            return isClosed
        }
    }

    /// The phone at the other end of a `PipeTransport`.
    final class PipePhone: @unchecked Sendable {
        private let lock = NSLock()
        private var core: RemoteClientCore
        private var received: [RemoteEvent] = []
        private let transport: PipeTransport

        init(invitation: PairingInvitation, transport: PipeTransport) {
            core = RemoteClientCore(
                identity: RemoteIdentity(),
                client: RemoteClientInfo(deviceID: UUID(), name: "Pipe iPhone", kind: "iPhone", appVersion: "1.0"),
                mac: .pairing(invitation)
            )
            self.transport = transport
        }

        func start() {
            let hello = lock.withLock { core.start() }
            transport.fromPhone(hello)
        }

        func received(_ bytes: Data) {
            let result = lock.withLock { () -> RemoteClientCore.Received? in
                let result = try? core.receive(bytes)
                received += (result?.packets ?? []).compactMap { try? $0.decodeEvent() }
                return result
            }
            if let outgoing = result?.outgoing, !outgoing.isEmpty { transport.fromPhone(outgoing) }
        }

        var events: [RemoteEvent] {
            lock.withLock { received }
        }

        /// A message as JSON, for requests this build doesn't have.
        func send(json: Data) {
            guard let bytes = lock.withLock({ try? core.seal(.message(json)) }) else { return }
            transport.fromPhone(bytes)
        }

        func send(_ request: RemoteRequest, id: UUID) {
            guard let bytes = lock.withLock({ try? core.send(request, id: id) }) else { return }
            transport.fromPhone(bytes)
        }

        func response(to id: UUID) -> RemoteResponse? {
            events.lazy.compactMap { if case .response(id, let response) = $0 { response } else { nil } }.first
        }
    }

    @Test func aPhoneCanPairOverAnyByteStream() throws {
        signal(SIGPIPE, SIG_IGN)
        let base = FileManager.default.temporaryDirectory.appending(path: "nems-remote-test-\(UUID().uuidString)")
        let socket = NSTemporaryDirectory() + "nems-remote-pipe-\(getpid()).sock"
        let server = NemsServer(socketPath: socket, remoteDirectory: base.appending(path: "remote"))
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: base)
        }

        let app = FrameConnection(fd: try UnixSocket.connect(path: socket), queue: DispatchQueue(label: "test.app"))
        let appInbox = AppInbox()
        app.onFrame = { appInbox.receive($0) }
        app.start()
        app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        try sendRemote(.setEnabled(true), on: app)
        #expect(waitUntil { appInbox.status?.isEnabled == true })
        try sendRemote(.startPairing(macName: "Test Mac"), on: app)
        #expect(waitUntil { appInbox.invitation != nil })
        let invitation = try #require(appInbox.invitation)

        // The phone's side of the pipe: the same client core as over TCP.
        let transport = PipeTransport()
        let phone = PipePhone(invitation: invitation, transport: transport)
        transport.toPhone = { phone.received($0) }
        server.queue.sync { server.remote?.accept(transport) }
        phone.start()

        #expect(waitUntil { phone.events.contains { if case .welcome = $0 { true } else { false } } })
        #expect(waitUntil { appInbox.status?.devices.first?.isConnected == true })

        // The welcome lists what this Mac can do.
        let welcome = phone.events.lazy.compactMap { if case .welcome(let mac, _) = $0 { mac } else { nil } }.first
        #expect(welcome?.features == RemoteFeature.offeredByThisBuild)

        // A request from a newer phone is answered at once, not left to time out.
        let unknownID = UUID()
        phone.send(json: Data(#"{"id":"\#(unknownID.uuidString)","request":{"teleport":{}}}"#.utf8))
        #expect(waitUntil { phone.response(to: unknownID) != nil })
        if case .unsupported = phone.response(to: unknownID) {} else { Issue.record("Expected unsupported, got \(String(describing: phone.response(to: unknownID)))") }

        // So is one for a feature this Mac doesn't offer.
        let pushID = UUID()
        phone.send(.registerPushToken(Data([1, 2, 3])), id: pushID)
        #expect(waitUntil { phone.response(to: pushID) != nil })
        if case .unsupported = phone.response(to: pushID) {} else { Issue.record("Expected unsupported, got \(String(describing: phone.response(to: pushID)))") }

        // Ending the stream disconnects the device on the Mac.
        transport.close()
        #expect(waitUntil { appInbox.status?.devices.first?.isConnected == false })

        // With remote access off, a stream is refused.
        try sendRemote(.setEnabled(false), on: app)
        #expect(waitUntil { appInbox.status?.isEnabled == false })
        let refused = PipeTransport()
        server.queue.sync { server.remote?.accept(refused) }
        #expect(refused.closed)
        app.close()
    }

    /// A server with remote access on and a pairing code showing, for the tests below.
    func withHost(_ body: (NemsServer, AppInbox, FrameConnection, PairingInvitation) throws -> Void) throws {
        signal(SIGPIPE, SIG_IGN)
        let base = FileManager.default.temporaryDirectory.appending(path: "nems-remote-test-\(UUID().uuidString)")
        let socket = NSTemporaryDirectory() + "nems-rh-\(UUID().uuidString.prefix(8)).sock"
        let server = NemsServer(socketPath: socket, remoteDirectory: base.appending(path: "remote"))
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: base)
        }
        let app = FrameConnection(fd: try UnixSocket.connect(path: socket), queue: DispatchQueue(label: "test.app"))
        let inbox = AppInbox()
        app.onFrame = { inbox.receive($0) }
        app.start()
        defer { app.close() }
        app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        try sendRemote(.setEnabled(true), on: app)
        try sendRemote(.startPairing(macName: "Test Mac"), on: app)
        #expect(waitUntil { inbox.invitation != nil })
        try body(server, inbox, app, try #require(inbox.invitation))
    }

    private func connectPipePhone(_ invitation: PairingInvitation, to server: NemsServer) -> (PipePhone, PipeTransport) {
        let transport = PipeTransport()
        let phone = PipePhone(invitation: invitation, transport: transport)
        transport.toPhone = { phone.received($0) }
        server.queue.sync { server.remote?.accept(transport) }
        phone.start()
        return (phone, transport)
    }

    @Test func pairingAgainKeepsReadOnly() throws {
        try withHost { _, inbox, app, first in
            let port = try #require(inbox.status?.port)
            var shown = first
            func pair(_ identity: RemoteIdentity, _ id: UUID) -> FakePhone {
                FakePhone(identity: identity, info: RemoteClientInfo(deviceID: id, name: "Test iPhone", kind: "iPhone", appVersion: "1.0"), mac: .pairing(shown), port: port)
            }
            func newCode() throws {
                let used = shown.secret
                try sendRemote(.startPairing(macName: "Test Mac"), on: app)
                try #require(waitUntil { inbox.invitation.map { $0.secret != used } == true })
                shown = try #require(inbox.invitation)
            }
            func welcomed(_ phone: FakePhone, _ access: RemoteAccess) -> Bool {
                waitUntil { phone.all.contains { if case .welcome(let mac, _) = $0 { mac.access == access } else { false } } }
            }
            let identity = RemoteIdentity()
            let id = UUID()
            var phones = [pair(identity, id)]
            defer { phones.forEach { $0.close() } }
            #expect(welcomed(phones[0], .full))

            // Pairing again leaves full access as it is.
            try newCode()
            phones.append(pair(identity, id))
            #expect(welcomed(phones[1], .full))

            try sendRemote(.setAccess(deviceID: id, .readOnly), on: app)
            #expect(waitUntil { inbox.status?.devices.first { $0.id == id }?.access == .readOnly })

            // The same phone again, without its old connection closing first.
            try newCode()
            let again = pair(identity, id)
            phones.append(again)
            #expect(welcomed(again, .readOnly))
            #expect(inbox.status?.devices.filter { $0.id == id }.count == 1)
            let typed = again.send(.typeText(paneID: UUID(), text: "no", submit: true))
            #expect(waitUntil { if case .denied? = again.response(to: typed) { true } else { false } })

            // Nor is it lifted by the same key under another id, or the same id with another key.
            try newCode()
            phones.append(pair(identity, UUID()))
            #expect(welcomed(phones[3], .readOnly))
            try newCode()
            phones.append(pair(RemoteIdentity(), id))
            #expect(welcomed(phones[4], .readOnly))

            // Another phone starts with full access.
            try newCode()
            phones.append(pair(RemoteIdentity(), UUID()))
            #expect(welcomed(phones[5], .full))
        }
    }

    @Test func strangersHoldingConnectionsDontKeepAPhoneOut() throws {
        try withHost { server, _, _, invitation in
            let idle = (0..<RemoteHost.maximumPendingPeers).map { _ in PipeTransport() }
            server.queue.sync { for transport in idle { server.remote?.accept(transport) } }
            #expect(idle.allSatisfy { !$0.closed })
            let (phone, _) = connectPipePhone(invitation, to: server)
            #expect(waitUntil { phone.events.contains { if case .welcome = $0 { true } else { false } } })
            // The oldest made room, and only that one.
            #expect(idle.filter(\.closed).count == 1)
            #expect(idle[0].closed)
        }
    }

    @Test func aStrangerCantSendALargeRecord() throws {
        try withHost { server, _, _, _ in
            let stranger = PipeTransport()
            server.queue.sync { server.remote?.accept(stranger) }
            var length = UInt32(RemoteRecord.maximumUnauthenticatedLength + 1).bigEndian
            // Refused at its length, before any of it is held in memory.
            stranger.fromPhone(Data(bytes: &length, count: 4))
            #expect(waitUntil { stranger.closed })
        }
    }

    @Test func aPairedPhoneMaySendALargeRecord() throws {
        try withHost { server, _, _, invitation in
            let (phone, transport) = connectPipePhone(invitation, to: server)
            #expect(waitUntil { phone.events.contains { if case .welcome = $0 { true } else { false } } })
            let id = UUID()
            phone.send(.pasteImage(paneID: UUID(), data: Data(repeating: 1, count: 300_000), fileExtension: "jpg"), id: id)
            #expect(waitUntil { phone.response(to: id) != nil })
            #expect(!transport.closed)
        }
    }

    @Test func strangersCantFillTheLog() throws {
        try withHost { server, inbox, _, invitation in
            var wrong = invitation
            wrong.secret = Data(repeating: 0, count: 32)
            for _ in 0..<5 {
                let (_, transport) = connectPipePhone(wrong, to: server)
                #expect(waitUntil { transport.closed })
            }
            let logged = inbox.messages.filter { if case .logEntry(let entry) = $0 { entry.wasDenied } else { false } }
            #expect(logged.count == 1)
            #expect(RemoteHost.shortened(String(repeating: "x", count: 5000)).count == RemoteHost.longestDeviceName)
            #expect(RemoteHost.shortened("a" + String(repeating: "\u{301}", count: 50_000)).utf8.count <= RemoteHost.longestDeviceName * 4 + 4)
            #expect(!RemoteHost.shortened("Phone\nPaired").contains("\n"))
        }
    }
}
