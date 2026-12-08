import Foundation
import Network
import Testing
@testable import NemsProtocol
@testable import NemsRemote
@testable import NemsServer

/// The phone's connection through a real relay on bad networks: how long connecting,
/// opening a busy pane and answering take, and how fast it comes back after the network
/// drops, stalls or changes. Slow (minutes), so only when asked:
///
///     NEMS_RELAY_TEST_URL=http://127.0.0.1:18090 NEMS_RELAY_TEST_KEY=… NEMS_RELAY_STRESS=1 \
///         swift test --filter RelayStressTests
///
/// A `NetworkShaper` sits between the phone and the relay (and another between the Mac
/// and the relay): a one-way delay, a bandwidth limit with a TCP-like window (so a slow
/// phone pushes back on the relay as a real one does), and outages. The report is
/// printed, and written to `NEMS_RELAY_STRESS_REPORT` when set.
@Suite(.serialized) struct RelayStressTests {
    static let isEnabled = RelayEndToEndTests.relayURL != nil && ProcessInfo.processInfo.environment["NEMS_RELAY_STRESS"] != nil

    // MARK: - Networks

    struct Profile: Sendable {
        var name: String
        /// One way, each direction.
        var delay: TimeInterval
        /// Bytes a second, relay → phone and phone → relay; nil is unlimited.
        var down: Double?
        var up: Double?

        static let direct = Profile(name: "no shaping", delay: 0, down: nil, up: nil)
        static let wifi = Profile(name: "good Wi-Fi (20 ms, 50 Mbit/s)", delay: 0.010, down: 50e6 / 8, up: 20e6 / 8)
        static let lte = Profile(name: "LTE (60 ms, 10 Mbit/s)", delay: 0.030, down: 10e6 / 8, up: 5e6 / 8)
        static let threeG = Profile(name: "3G (200 ms, 1.5 Mbit/s)", delay: 0.100, down: 1.5e6 / 8, up: 0.75e6 / 8)
        static let poor = Profile(name: "one bar (400 ms, 400 kbit/s)", delay: 0.200, down: 0.4e6 / 8, up: 0.2e6 / 8)

        var rtt: TimeInterval { delay * 2 }
    }

    /// A TCP proxy that shapes what goes through it.
    final class NetworkShaper: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.shaper")
        private let listener: NWListener
        private let target: NWEndpoint
        private var pipes: [Pipe] = []
        private(set) var profile: Profile
        /// New connections are refused (closed at once) while set.
        private var refusesNew = false
        private(set) var port: UInt16 = 0

        init(to targetURL: URL, profile: Profile) throws {
            target = .hostPort(host: NWEndpoint.Host(targetURL.host ?? "127.0.0.1"), port: NWEndpoint.Port(rawValue: UInt16(targetURL.port ?? 80))!)
            self.profile = profile
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { state in if case .ready = state { ready.signal() } }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
            _ = ready.wait(timeout: .now() + 5)
            port = listener.port?.rawValue ?? 0
        }

        var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

        func set(_ profile: Profile) {
            queue.sync {
                self.profile = profile
                for pipe in pipes { pipe.set(profile) }
            }
        }

        /// The network goes quiet: nothing passes either way, nothing is closed (a lift,
        /// a tunnel, a captive Wi-Fi). What was on its way arrives once it's back.
        func stall() { queue.sync { for pipe in pipes { pipe.isStalled = true } } }
        func resume() { queue.sync { for pipe in pipes { pipe.isStalled = false } } }

        /// The phone moved to another network: the old connections are dead without a
        /// word (stalled for good), new ones work.
        func switchNetwork() {
            queue.sync {
                for pipe in pipes { pipe.isStalled = true; pipe.isAbandoned = true }
                pipes.removeAll()
            }
        }

        /// Every connection is closed at once (a reset), as when the network says so.
        func cut() { queue.sync { for pipe in pipes { pipe.close() }; pipes.removeAll() } }

        func refuse(_ refuses: Bool) { queue.sync { refusesNew = refuses } }

        func stop() {
            queue.sync {
                for pipe in pipes { pipe.close() }
                pipes.removeAll()
                listener.cancel()
            }
        }

        private func accept(_ client: NWConnection) {
            guard !refusesNew else {
                client.start(queue: queue)
                client.cancel()
                return
            }
            let server = NWConnection(to: target, using: .tcp)
            let pipe = Pipe(client: client, server: server, profile: profile, queue: queue)
            pipes.append(pipe)
            pipe.start()
        }

        final class Pipe: @unchecked Sendable {
            let client: NWConnection
            let server: NWConnection
            let up: Direction
            let down: Direction
            var isAbandoned = false
            var isStalled = false {
                didSet {
                    up.isStalled = isStalled
                    down.isStalled = isStalled
                }
            }

            init(client: NWConnection, server: NWConnection, profile: Profile, queue: DispatchQueue) {
                self.client = client
                self.server = server
                up = Direction(from: client, to: server, delay: profile.delay, rate: profile.up, queue: queue)
                down = Direction(from: server, to: client, delay: profile.delay, rate: profile.down, queue: queue)
            }

            func start() {
                let queue = up.queue
                for connection in [client, server] {
                    connection.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .failed, .cancelled: self?.close()
                        default: break
                        }
                    }
                    connection.start(queue: queue)
                }
                up.pump()
                down.pump()
            }

            func set(_ profile: Profile) {
                up.delay = profile.delay
                up.rate = profile.up
                down.delay = profile.delay
                down.rate = profile.down
            }

            func close() {
                // A switched-away network never says goodbye.
                guard !isAbandoned else { return }
                client.cancel()
                server.cancel()
            }
        }

        /// One way through: each chunk waits for the link to be free, takes its size over
        /// the rate to go through, then the delay. At most `window` bytes are on their
        /// way; beyond that it stops reading, so the sender's buffers fill as with TCP.
        final class Direction: @unchecked Sendable {
            let source: NWConnection
            let destination: NWConnection
            var delay: TimeInterval
            var rate: Double?
            let queue: DispatchQueue
            static let window = 256 * 1024
            private var inFlight = 0
            private var waitsForWindow = false
            private var linkFree = DispatchTime.now()
            private var held: [Data] = []
            var isStalled = false {
                didSet {
                    guard !isStalled, oldValue else { return }
                    linkFree = .now()
                    let waiting = held
                    held = []
                    for data in waiting { forward(data) }
                }
            }

            init(from source: NWConnection, to destination: NWConnection, delay: TimeInterval, rate: Double?, queue: DispatchQueue) {
                self.source = source
                self.destination = destination
                self.delay = delay
                self.rate = rate
                self.queue = queue
            }

            func pump() {
                source.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
                    guard let self else { return }
                    if let data, !data.isEmpty { self.schedule(data) }
                    if isComplete || error != nil {
                        self.queue.asyncAfter(deadline: .now() + self.delay + 0.05) { self.destination.cancel() }
                        return
                    }
                    if self.inFlight < Self.window { self.pump() } else { self.waitsForWindow = true }
                }
            }

            private func schedule(_ data: Data) {
                inFlight += data.count
                let now = DispatchTime.now()
                let start = max(now, linkFree)
                let transfer = rate.map { Double(data.count) / $0 } ?? 0
                linkFree = start + transfer
                queue.asyncAfter(deadline: linkFree + delay) { [weak self] in
                    guard let self else { return }
                    if self.isStalled { self.held.append(data) } else { self.forward(data) }
                }
            }

            private func forward(_ data: Data) {
                destination.send(content: data, completion: .contentProcessed { [weak self] _ in
                    guard let self else { return }
                    self.inFlight -= data.count
                    if self.waitsForWindow, self.inFlight < Self.window {
                        self.waitsForWindow = false
                        self.pump()
                    }
                })
            }
        }
    }

    // MARK: - The phone

    /// A phone on the relay, as the app is: the shared relay socket, a tunnel to the Mac
    /// opened again whenever the socket connects, the client core in it. Times everything.
    final class Phone: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.stress-phone")
        private let invitation: PairingInvitation
        private let identity: RemoteIdentity
        private let info: RemoteClientInfo
        private var core: RemoteClientCore
        private var socket: RelaySocket?
        private var tunnel: UInt64 = 0
        private var isPaired: Bool
        private(set) var relayConnects: [Date] = []
        private(set) var relayDrops: [(Date, String)] = []
        private(set) var welcomes: [Date] = []
        private(set) var tunnelCloses: [Date] = []
        private var sentAt: [UUID: Date] = [:]
        private var answers: [UUID: (Date, RemoteResponse)] = [:]
        /// Terminal output by pane: when each piece arrived and its size.
        private var output: [UUID: [(Date, Int)]] = [:]
        private var openPanes: Set<UUID> = []
        /// Reopen the panes after a reconnect, as the app does.
        var reopensPanes = true

        init(invitation: PairingInvitation, identity: RemoteIdentity, deviceID: UUID, paired: Bool) {
            self.invitation = invitation
            self.identity = identity
            info = RemoteClientInfo(deviceID: deviceID, name: "Stress iPhone", kind: "iPhone", appVersion: "1.0")
            isPaired = paired
            core = Self.core(invitation: invitation, identity: identity, info: info, paired: paired)
        }

        private static func core(invitation: PairingInvitation, identity: RemoteIdentity, info: RemoteClientInfo, paired: Bool) -> RemoteClientCore {
            RemoteClientCore(identity: identity, client: info, mac: paired ? .paired(id: invitation.macID, publicKey: invitation.macPublicKey) : .pairing(invitation))
        }

        func connect(baseURL: URL, tokens: RelayTokens) {
            let socket = RelaySocket(baseURL: baseURL, role: .device, tokens: tokens, clientVersion: "stress", queue: queue) { [weak self] event in
                self?.handle(event)
            }
            queue.sync {
                self.socket = socket
                socket.start()
            }
        }

        func stop() { queue.sync { socket?.stop() } }

        /// What the app does when the network changes or it comes to the front.
        func networkChanged() { queue.sync { socket?.checkConnection() } }

        private func openTunnel() {
            tunnel = UInt64.random(in: 1...UInt64.max)
            core = Self.core(invitation: invitation, identity: identity, info: info, paired: isPaired)
            let hostID = invitation.relayHostID ?? ""
            socket?.send(RelayEnvelope(kind: .tunnelOpen, to: hostID, tunnel: tunnel))
            socket?.send(RelayEnvelope(kind: .tunnelData, to: hostID, tunnel: tunnel, payload: core.start()))
        }

        private func handle(_ event: RelaySocket.Event) {
            switch event {
            case .connected:
                relayConnects.append(Date())
                openTunnel()
            case .envelope(let envelope):
                switch envelope.knownKind {
                case .tunnelData where envelope.tunnel == tunnel:
                    guard let result = try? core.receive(envelope.payload) else { return }
                    for packet in result.packets { received(packet) }
                    if !result.outgoing.isEmpty { write(result.outgoing) }
                case .tunnelClose where envelope.tunnel == tunnel:
                    tunnelCloses.append(Date())
                    // The Mac dropped us: start over.
                    openTunnel()
                case .presence:
                    // The Mac is back on the relay: straight to it, as the app does.
                    if let presence = try? RelayPresence(decoding: envelope.payload), presence.isOnline,
                       presence.id == invitation.relayHostID {
                        openTunnel()
                    }
                default:
                    break
                }
            case .disconnected(let reason):
                relayDrops.append((Date(), reason))
            case .signedOut, .passRefused:
                relayDrops.append((Date(), "\(event)"))
            }
        }

        private func received(_ packet: RemotePacket) {
            switch packet {
            case .terminal(let pane, let bytes):
                output[pane, default: []].append((Date(), bytes.count))
            case .message:
                switch try? packet.decodeEvent() {
                case .welcome?:
                    welcomes.append(Date())
                    isPaired = true
                    if reopensPanes {
                        for pane in openPanes { send(.openTerminal(paneID: pane, fit: nil), id: UUID()) }
                    }
                case .response(let id, let response)?:
                    answers[id] = (Date(), response)
                default:
                    break
                }
            case .stream:
                break
            }
        }

        private func write(_ bytes: Data) {
            socket?.send(RelayEnvelope(kind: .tunnelData, to: invitation.relayHostID ?? "", tunnel: tunnel, payload: bytes))
        }

        private func send(_ request: RemoteRequest, id: UUID) {
            guard let bytes = try? core.send(request, id: id) else { return }
            sentAt[id] = Date()
            write(bytes)
        }

        /// Sends now; the id to wait for.
        @discardableResult
        func request(_ request: RemoteRequest) -> UUID {
            let id = UUID()
            queue.sync {
                if case .openTerminal(let pane, _) = request { openPanes.insert(pane) }
                send(request, id: id)
            }
            return id
        }

        func answer(to id: UUID) -> (at: Date, response: RemoteResponse)? {
            queue.sync { answers[id].map { ($0.0, $0.1) } }
        }

        /// Seconds from sending to the answer.
        func latency(of id: UUID) -> TimeInterval? {
            queue.sync {
                guard let sent = sentAt[id], let answered = answers[id]?.0 else { return nil }
                return answered.timeIntervalSince(sent)
            }
        }

        func output(of pane: UUID, since: Date) -> [(Date, Int)] {
            queue.sync { (output[pane] ?? []).filter { $0.0 >= since } }
        }

        var lastWelcome: Date? { queue.sync { welcomes.last } }
        var lastRelayConnect: Date? { queue.sync { relayConnects.last } }
        var drops: [(Date, String)] { queue.sync { relayDrops } }
        var closes: [Date] { queue.sync { tunnelCloses } }
    }

    // MARK: - The bench

    /// The Mac (a server with a busy pane), the relay, the phone and the networks.
    final class Bench {
        let server: NemsServer
        let app: FrameConnection
        let appInbox = RemoteHostTests.AppInbox()
        let base: URL
        let phoneNetwork: NetworkShaper
        let macNetwork: NetworkShaper
        let invitation: PairingInvitation
        let identity: RemoteIdentity
        let deviceID: UUID
        let tokens: RelayTokens
        var phone: Phone
        /// A pane printing like a busy agent: frames of redraws, a full replay to start.
        let busyPane = UUID()
        let generator: URL

        init(profile: Profile) async throws {
            signal(SIGPIPE, SIG_IGN)
            let relayURL = try #require(RelayEndToEndTests.relayURL)
            phoneNetwork = try NetworkShaper(to: relayURL, profile: profile)
            // One Mac for the whole run, on one address: the relay lets an address
            // register only a few hosts a minute.
            macNetwork = try Self.sharedMacNetwork(relayURL)
            macNetwork.set(.direct)
            base = FileManager.default.temporaryDirectory.appending(path: "nems-relay-stress-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            generator = base.appending(path: "agent.py")
            try Self.generatorScript.write(to: generator, atomically: true, encoding: .utf8)
            let socketPath = NSTemporaryDirectory() + "nems-stress-\(getpid()).sock"
            server = NemsServer(socketPath: socketPath, remoteDirectory: Self.macDirectory)
            try server.start()

            let app = FrameConnection(fd: try UnixSocket.connect(path: socketPath), queue: DispatchQueue(label: "test.stress-app"))
            self.app = app
            let inbox = appInbox
            app.onFrame = { inbox.receive($0) }
            app.start()
            app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
            func sendRemote(_ message: RemoteAppMessage) throws {
                app.send(ClientMessage.remote(try JSONEncoder.nemsRemote.encode(message)))
            }
            let macNetwork = macNetwork
            try sendRemote(.setRelay(url: macNetwork.url, registrationKey: RelayEndToEndTests.registrationKey))
            try sendRemote(.setEnabled(true))
            try sendRemote(.setAccount(websiteURL: nil, token: nil))
            try #require(waitUntil { inbox.status?.relay?.isConnected == true })

            // One phone for the whole run, paired through the relay the first time: the
            // relay takes only so many devices for a Mac.
            let pairing: Pairing
            let isNew: Bool
            if let paired = Self.pairing {
                pairing = paired
                isNew = false
            } else {
                try sendRemote(.startPairing(macName: "Stress Mac"))
                try #require(waitUntil { inbox.invitation?.relayCode != nil })
                let invitation = try #require(inbox.invitation)
                let api = RelayAPI(baseURL: relayURL)
                let identity = RemoteIdentity()
                let claim = try await api.claim(code: try #require(invitation.relayCode), publicKey: identity.publicKey, name: "Stress iPhone", platform: "iphone", accessToken: nil)
                let issued = try #require(claim.tokens)
                let tokens = RelayTokens(api: api, refreshToken: issued.refreshToken, accessToken: issued.accessToken, expiresAt: issued.accessExpiresAt, onRotate: { _ in })
                pairing = Pairing(invitation: invitation, identity: identity, deviceID: UUID(), tokens: tokens)
                Self.pairing = pairing
                isNew = true
            }
            invitation = pairing.invitation
            identity = pairing.identity
            deviceID = pairing.deviceID
            tokens = pairing.tokens
            let phone = Phone(invitation: pairing.invitation, identity: pairing.identity, deviceID: pairing.deviceID, paired: !isNew)
            self.phone = phone
            phone.connect(baseURL: phoneNetwork.url, tokens: pairing.tokens)
            try #require(waitUntil(timeout: 30) { phone.lastWelcome != nil }, "the phone didn't connect: \(phone.drops)")
            let deviceID = pairing.deviceID
            try #require(waitUntil { inbox.status?.devices.contains { $0.id == deviceID && $0.isConnected } == true })
        }

        struct Pairing: @unchecked Sendable {
            var invitation: PairingInvitation
            var identity: RemoteIdentity
            var deviceID: UUID
            var tokens: RelayTokens
        }

        private nonisolated(unsafe) static var pairing: Pairing?

        /// Starts the busy pane: `initial` bytes of redraws at once, then `rate` a second.
        func startAgent(initial: Int, rate: Int) throws {
            app.send(ClientMessage.create(SessionSpec(id: busyPane, workingDirectory: base.path, command: "/usr/bin/python3 -u '\(generator.path)' \(initial) \(rate)")))
            let server = server
            let pane = busyPane
            try #require(waitUntil(timeout: 30) {
                server.queue.sync { server.sessions[pane].map { String(decoding: $0.replay.tail(64 * 1024), as: UTF8.self).contains("READY") } ?? false }
            }, "the agent never got going")
        }

        var replayKept: Int { server.queue.sync { server.sessions[busyPane]?.replay.bytes.count ?? 0 } }

        private nonisolated(unsafe) static var macNetwork: NetworkShaper?
        private static let lock = NSLock()
        static let macDirectory = FileManager.default.temporaryDirectory.appending(path: "nems-relay-stress-mac-\(getpid())")

        static func sharedMacNetwork(_ relayURL: URL) throws -> NetworkShaper {
            lock.lock(); defer { lock.unlock() }
            if let macNetwork { return macNetwork }
            let network = try NetworkShaper(to: relayURL, profile: .direct)
            macNetwork = network
            return network
        }

        /// A fresh phone, as when the app starts: nothing connected yet.
        func restartPhone() {
            phone.stop()
            phone = Phone(invitation: invitation, identity: identity, deviceID: deviceID, paired: true)
            phone.connect(baseURL: phoneNetwork.url, tokens: tokens)
        }

        func stop() {
            phone.stop()
            app.close()
            server.stop()
            phoneNetwork.stop()
            macNetwork.cut()
            try? FileManager.default.removeItem(at: base)
        }

        /// Prints frames like a full-screen agent: synchronized redraws of a 40-line screen,
        /// of random words, so it compresses less than real output does (about 3.6 times).
        static let generatorScript = #"""
        import os, random, sys, time
        initial, rate = int(sys.argv[1]), int(sys.argv[2])
        out = os.fdopen(1, 'wb', 0)
        words = [w.encode() for w in "the agent edited file src app view model test build error warning return function const let var import from export class async await if else for while true false null undefined string number".split()]
        def frame(i):
            rows = b''.join(b'\x1b[%dH\x1b[2K  ' % (r + 1) + b' '.join(random.choice(words) for _ in range(12)) + b' %d' % random.randrange(100000) for r in range(40))
            return b'\x1b[?2026h' + rows + b'\x1b[?2026l'
        i = sent = 0
        while sent < initial:
            f = frame(i); out.write(f); sent += len(f); i += 1
        out.write(b'\r\nREADY\r\n')
        if rate <= 0:
            time.sleep(100000)
        tick = 0.05
        while True:
            started = time.time(); budget = rate * tick
            while budget > 0:
                f = frame(i); out.write(f); budget -= len(f); i += 1
            time.sleep(max(0, tick - (time.time() - started)))
        """#
    }

    // MARK: - Report

    final class Report: @unchecked Sendable {
        static let shared = Report()
        private let lock = NSLock()
        private var lines: [String] = []

        func add(_ line: String) {
            lock.lock(); lines.append(line); lock.unlock()
            print("STRESS " + line)
            if let path = ProcessInfo.processInfo.environment["NEMS_RELAY_STRESS_REPORT"] {
                lock.lock(); let text = lines.joined(separator: "\n") + "\n"; lock.unlock()
                try? text.write(toFile: path, atomically: true, encoding: .utf8)
            }
        }
    }

    static func ms(_ seconds: TimeInterval?) -> String {
        seconds.map { "\(Int(($0 * 1000).rounded())) ms" } ?? "never"
    }

    static func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        Self.waitUntil(timeout: timeout, condition)
    }

    // MARK: - Scenarios

    static let profiles: [Profile] = [.wifi, .lte, .threeG, .poor]

    /// From nothing to the Mac's welcome, then opening a pane whose agent has filled its
    /// replay, with a small request sent just after (it waits behind the replay).
    @Test(.enabled(if: RelayStressTests.isEnabled), arguments: RelayStressTests.profiles)
    func connectAndOpenABusyPane(_ profile: Profile) async throws {
        let bench = try await Bench(profile: profile)
        defer { bench.stop() }
        try bench.startAgent(initial: 6 * 1024 * 1024, rate: 0)

        let started = Date()
        bench.restartPhone()
        let phone = bench.phone
        #expect(waitUntil(timeout: 30) { phone.lastWelcome != nil })
        let relay = phone.lastRelayConnect.map { $0.timeIntervalSince(started) }
        let welcome = phone.lastWelcome.map { $0.timeIntervalSince(started) }

        let opened = Date()
        let open = phone.request(.openTerminal(paneID: bench.busyPane, fit: nil))
        let overview = phone.request(.subscribeOverview)
        #expect(waitUntil(timeout: 60) { !phone.output(of: bench.busyPane, since: opened).isEmpty && phone.answer(to: overview) != nil })
        let replay = phone.output(of: bench.busyPane, since: opened)
        let bytes = replay.reduce(0) { $0 + $1.1 }
        let last = replay.last.map { $0.0.timeIntervalSince(opened) }
        // What the link alone would take: the bytes at the rate, plus a round trip.
        let ideal = profile.rtt + (profile.down.map { Double(bytes) / $0 } ?? 0)

        Report.shared.add("""
        [\(profile.name)] connect: relay \(Self.ms(relay)), Mac's welcome \(Self.ms(welcome)) \
        | open busy pane: answer \(Self.ms(phone.latency(of: open))), replay \(bytes / 1024) KB of \(bench.replayKept / 1024) KB kept \
        by \(Self.ms(last)) (link alone \(Self.ms(ideal))) | small request sent behind it: \(Self.ms(phone.latency(of: overview)))
        """)
        // Connecting is a handful of round trips (in production TCP and TLS add ~2 more).
        #expect((welcome ?? .infinity) < 1 + profile.rtt * 6, "connecting took \(Self.ms(welcome))")
        #expect((last ?? .infinity) < 1 + ideal * 1.5, "the replay took \(Self.ms(last)), the link alone \(Self.ms(ideal))")
        #expect(phone.drops.isEmpty, "dropped: \(phone.drops)")
    }

    /// An agent printing faster than the phone's network carries: the phone should stay
    /// connected and its requests answered in reasonable time.
    static let floods: [(Profile, Int)] = [(.threeG, 300 * 1024), (.threeG, 2 * 1024 * 1024), (.lte, 2 * 1024 * 1024)]

    @Test(.enabled(if: RelayStressTests.isEnabled), arguments: RelayStressTests.floods)
    func anAgentPrintingFasterThanTheNetwork(_ profile: Profile, rate: Int) async throws {
        let bench = try await Bench(profile: profile)
        defer { bench.stop() }
        // Redraws faster than the network carries (before compression).
        try bench.startAgent(initial: 0, rate: rate)
        let phone = bench.phone
        let opened = Date()
        phone.request(.openTerminal(paneID: bench.busyPane, fit: nil))

        var latencies: [TimeInterval] = []
        var unanswered = 0
        for _ in 0..<20 {
            let id = phone.request(.subscribeOverview)
            if waitUntil(timeout: 5, { phone.answer(to: id) != nil }), let latency = phone.latency(of: id) {
                latencies.append(latency)
            } else {
                unanswered += 1
            }
            usleep(500_000)
        }
        let received = phone.output(of: bench.busyPane, since: opened).reduce(0) { $0 + $1.1 }
        let seconds = Date().timeIntervalSince(opened)
        let sorted = latencies.sorted()
        Report.shared.add("""
        [\(profile.name)] agent printing \(rate / 1024) KB/s for \(Int(seconds)) s: phone got \(received / 1024) KB \
        (\(Int(Double(received) / seconds / 1024)) KB/s) | requests: median \(Self.ms(sorted.isEmpty ? nil : sorted[sorted.count / 2])), \
        worst \(Self.ms(sorted.last)), unanswered in 5 s: \(unanswered) | relay drops: \(phone.drops.count) \(phone.drops.map(\.1)) \
        | tunnel closes: \(phone.closes.count)
        """)
        #expect(phone.drops.isEmpty, "dropped: \(phone.drops)")
        #expect(unanswered == 0)
        #expect((sorted.last ?? .infinity) < 2, "a request took \(Self.ms(sorted.last))")
    }

    /// The network goes quiet for a few seconds, then comes back: everything should go on
    /// at once, on the same connection.
    @Test(.enabled(if: RelayStressTests.isEnabled), arguments: [3.0, 15.0])
    func aShortStall(_ seconds: TimeInterval) async throws {
        let bench = try await Bench(profile: .lte)
        defer { bench.stop() }
        let phone = bench.phone
        bench.phoneNetwork.stall()
        sleep(UInt32(seconds))
        bench.phoneNetwork.resume()
        let resumed = Date()
        let id = phone.request(.subscribeOverview)
        #expect(waitUntil(timeout: 90) { phone.answer(to: id) != nil })
        let answered = phone.answer(to: id).map { $0.at.timeIntervalSince(resumed) }
        Report.shared.add("[LTE] stalled \(Int(seconds)) s: first answer \(Self.ms(answered)) after it came back | relay drops: \(phone.drops.map(\.1))")
        #expect((answered ?? .infinity) < 1, "took \(Self.ms(answered))")
    }

    /// The phone moves to another network (Wi-Fi to cellular): the old connection is dead
    /// without a word. With and without the app's nudge on the network change.
    @Test(.enabled(if: RelayStressTests.isEnabled), arguments: [false, true])
    func theNetworkChanges(nudged: Bool) async throws {
        let bench = try await Bench(profile: .lte)
        defer { bench.stop() }
        let phone = bench.phone
        let welcomes = phone.lastWelcome
        bench.phoneNetwork.switchNetwork()
        let switched = Date()
        if nudged { phone.networkChanged() }
        // Ask as the app would right away, and again until something answers.
        var answeredAt: Date?
        let deadline = Date().addingTimeInterval(120)
        while answeredAt == nil, Date() < deadline {
            let id = phone.request(.subscribeOverview)
            if waitUntil(timeout: 2, { phone.answer(to: id) != nil }) { answeredAt = phone.answer(to: id)?.at }
        }
        let back = answeredAt.map { $0.timeIntervalSince(switched) }
        Report.shared.add("""
        [LTE] network changed\(nudged ? ", app nudged the socket" : ""): working again after \(Self.ms(back)) \
        | relay drops: \(phone.drops.map { "\(Self.ms($0.0.timeIntervalSince(switched))): \($0.1)" }) \
        | new welcome: \(phone.lastWelcome != welcomes)
        """)
        // The app nudges on every network change; without it, the heartbeat notices.
        #expect((back ?? .infinity) < (nudged ? 5 : 35), "took \(Self.ms(back))")
    }

    /// The network resets the connection (the relay is still there): straight back.
    @Test(.enabled(if: RelayStressTests.isEnabled))
    func theConnectionIsReset() async throws {
        let bench = try await Bench(profile: .lte)
        defer { bench.stop() }
        let phone = bench.phone
        let before = phone.lastWelcome
        let cut = Date()
        bench.phoneNetwork.cut()
        #expect(waitUntil(timeout: 60) { phone.lastWelcome != before })
        let back = phone.lastWelcome.map { $0.timeIntervalSince(cut) }
        Report.shared.add("[LTE] connection reset: the Mac's welcome again after \(Self.ms(back))")
        #expect((back ?? .infinity) < 2, "took \(Self.ms(back))")
    }

    /// The phone is out of reach for a while (cut and refused), then back: after a run
    /// of failed tries, how long until it's connected once the network is back.
    @Test(.enabled(if: RelayStressTests.isEnabled), arguments: [(10.0, false), (60.0, false), (60.0, true)])
    func backAfterBeingOffline(_ seconds: TimeInterval, nudged: Bool) async throws {
        let bench = try await Bench(profile: .lte)
        defer { bench.stop() }
        let phone = bench.phone
        let before = phone.lastWelcome
        bench.phoneNetwork.refuse(true)
        bench.phoneNetwork.cut()
        sleep(UInt32(seconds))
        bench.phoneNetwork.refuse(false)
        let back = Date()
        // The network coming back is a change the app sees.
        if nudged { phone.networkChanged() }
        let waited = waitUntil(timeout: 60) { phone.lastWelcome != before }
        let connected = phone.lastWelcome.map { $0.timeIntervalSince(back) }
        Report.shared.add("[LTE] offline \(Int(seconds)) s, then back\(nudged ? ", app nudged" : ""): connected after \(Self.ms(waited ? connected : nil))")
        // Without a nudge, the socket's own backoff (at most 30 s) decides.
        #expect((connected ?? .infinity) < (nudged ? 2 : 31), "took \(Self.ms(connected))")
    }

    /// The Mac's own link to the relay drops (it moved networks, the router restarted):
    /// how long until the phone can reach it again.
    @Test(.enabled(if: RelayStressTests.isEnabled))
    func theMacsLinkDrops() async throws {
        let bench = try await Bench(profile: .lte)
        defer { bench.stop() }
        let phone = bench.phone
        let inbox = bench.appInbox
        let cut = Date()
        bench.macNetwork.cut()
        #expect(waitUntil(timeout: 5) { inbox.status?.relay?.isConnected == false })
        #expect(waitUntil(timeout: 60) { inbox.status?.relay?.isConnected == true })
        let macBack = Date().timeIntervalSince(cut)
        var answeredAt: Date?
        let deadline = Date().addingTimeInterval(60)
        while answeredAt == nil, Date() < deadline {
            let id = phone.request(.subscribeOverview)
            if waitUntil(timeout: 2, { phone.answer(to: id) != nil }) { answeredAt = phone.answer(to: id)?.at }
        }
        let phoneBack = answeredAt.map { $0.timeIntervalSince(cut) }
        Report.shared.add("[LTE] Mac's link reset: Mac on the relay again after \(Self.ms(macBack)), phone answered after \(Self.ms(phoneBack)) | phone's tunnel closes: \(phone.closes.count)")
        #expect((phoneBack ?? .infinity) < 3, "took \(Self.ms(phoneBack))")
    }

    /// The Mac's network goes quiet for good (it slept, or moved without a word): how
    /// long until the phone hears, and the Mac is back once its network is.
    @Test(.enabled(if: RelayStressTests.isEnabled), arguments: [false, true])
    func theMacsNetworkChanges(nudged: Bool) async throws {
        let bench = try await Bench(profile: .lte)
        defer { bench.stop() }
        let phone = bench.phone
        let inbox = bench.appInbox
        _ = inbox
        let switched = Date()
        bench.macNetwork.switchNetwork()
        // What the Mac's network monitor does when the path changes.
        if nudged { bench.server.queue.sync { bench.server.remote?.relay.networkChanged() } }
        // The phone keeps asking, as the app would while the Mac seems away.
        var answeredAt: Date?
        let deadline = Date().addingTimeInterval(120)
        while answeredAt == nil, Date() < deadline {
            let id = phone.request(.subscribeOverview)
            if waitUntil(timeout: 2, { phone.answer(to: id) != nil }) { answeredAt = phone.answer(to: id)?.at }
        }
        let phoneBack = answeredAt.map { $0.timeIntervalSince(switched) }
        Report.shared.add("[LTE] Mac's network changed\(nudged ? ", monitor nudged the link" : ""): phone answered again after \(Self.ms(phoneBack)) | phone's tunnel closes: \(phone.closes.count)")
        #expect((phoneBack ?? .infinity) < (nudged ? 7 : 35), "took \(Self.ms(phoneBack))")
    }
}

extension RelayStressTests.Profile: CustomTestStringConvertible {
    var testDescription: String { name }
}
