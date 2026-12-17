import Foundation
import Darwin
import SystemConfiguration
import Network
import NemsProtocol
import NemsRemote
import NemsPairing
import NemsAgents

/// Where the server sends a client's frames: a local socket, or a paired phone. Used on
/// the server's queue only.
protocol ServerClientConnection: AnyObject, Sendable {
    func send(_ frame: Frame)
    func send<M: Encodable>(_ message: M)
    func close()
}

extension FrameConnection: ServerClientConnection {}

/// iPhone and iPad access to this Mac (spec 7), inside the background server so the
/// sessions stay reachable while the app is closed.
///
/// Phones connect on the local network (Bonjour `_nems._tcp`) or through the relay
/// (`RelayHostLink`, one tunnel per phone), run the handshake of `RemoteServerCore`, and say `hello` (paired) or `pair`
/// (with the QR code's secret). Each one then becomes a client of the server: terminals,
/// replay and typing work as for the app, at the Mac's size unless the phone asks to fit
/// the pane to its screen. Layout, notes, code and tab actions belong to the Nems app,
/// so those requests go to it (`RemoteServerMessage.request`).
///
/// Everything runs on the server's queue.
final class RemoteHost: @unchecked Sendable {
    private unowned let server: NemsServer
    private var queue: DispatchQueue { server.queue }
    private let store: RemoteStore
    private var listener: NWListener?
    private var peers: [ObjectIdentifier: Peer] = [:]
    private var invitation: PairingInvitation?
    /// The code to type; separate from the QR code's `invitation`.
    private var codes = PairingCodeBook()
    /// The app's connections whose Settings show the code.
    private var codeViewers: Set<ObjectIdentifier> = []
    /// The layout from the app, without the live sessions.
    private var baseOverview: RemoteOverview?
    private var isOverviewDirty = false
    private var overviewTimer: DispatchSourceTimer?
    /// Requests passed to the app: our id → who asked, and their id.
    private var pendingAppRequests: [UUID: (peer: ObjectIdentifier, requestID: UUID)] = [:]
    private var port: UInt16?
    /// Where a Mac nobody paired with listens, so a typed address needs no port.
    private let defaultPort: UInt16?
    /// The port to use was busy: another for now, without forgetting that one.
    private var usesTemporaryPort = false
    /// Where this Mac is reached while listening; follows the network.
    private var endpoints: [PairingInvitation.Endpoint] = []
    private var problem: String?
    /// Access from anywhere; idle unless a relay is set up.
    private(set) var relay: RelayHostLink!
    /// Bumped by every startPairing/cancelPairing, so a late relay code is dropped.
    private var pairingGeneration = 0
    private let advertisesAsThisMac: Bool
    /// What Bonjour shows and phones look for: this Mac's name (as it is now), or for
    /// any other server a name no real phone looks for.
    var serviceName: String { advertisesAsThisMac ? Self.macName : "Nems test \(store.config.macID.uuidString.prefix(8))" }

    private var lastStrangerLog = Date.distantPast
    /// How long agents waited for you this week, for the plan card.
    private var weekStats: WeekStatsTracker!
    /// The app was told about the week's numbers this long ago.
    private var weekStatsSentAt = Date.distantPast

    /// Devices that proved who they are, connected at once.
    static let maximumPeers = 8
    /// Connections that haven't yet. Past this the oldest makes room, so strangers
    /// holding connections open can't keep a paired phone out.
    static let maximumPendingPeers = 16
    /// Strangers' refused attempts are logged once per this interval.
    static let strangerLogInterval: TimeInterval = 10
    /// A name a device gave itself is kept no longer than this.
    static let longestDeviceName = 64
    /// Typing in one pane is logged once per this interval, not per key.
    static let typingLogInterval: TimeInterval = 60

    init(server: NemsServer, directory: URL, defaultPort: UInt16? = nil, advertisesAsThisMac: Bool) {
        self.server = server
        self.defaultPort = defaultPort
        self.advertisesAsThisMac = advertisesAsThisMac
        store = RemoteStore(directory: directory)
        baseOverview = store.savedOverview
        relay = RelayHostLink(queue: server.queue, store: store)
        relay.host = self
        relay.onStatusChange = { [weak self] in
            self?.sendStatus()
            self?.isOverviewDirty = true
        }
        weekStats = WeekStatsTracker(directory: directory, queue: server.queue)
        weekStats.onChange = { [weak self] in self?.weekStatsChanged() }
    }

    func start() {
        if store.config.isEnabled { startListening() }
        relay.update()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Live state (agent states, last lines) changes all the time; at most once a second.
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        var ticks = 0
        timer.setEventHandler { [weak self] in
            ticks += 1
            // The last lines of output change without any event: every few seconds.
            if ticks % 4 == 0 { self?.isOverviewDirty = true }
            if ticks % 5 == 0 { self?.refreshEndpoints() }
            self?.refreshCode()
            self?.flushOverview()
            self?.flushActivity()
        }
        overviewTimer = timer
        timer.resume()
    }

    func stop() {
        overviewTimer?.cancel()
        relay.shutDown()
        for peer in peers.values { close(peer) }
        listener?.cancel()
        listener = nil
    }

    // MARK: - Listening

    private func startListening() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = false
            let wanted = usesTemporaryPort ? nil : Self.preferredPort(saved: store.config.port, hasDevices: !store.devices.isEmpty, default: defaultPort)
            let requested = wanted.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
            let listener = try NWListener(using: parameters, on: requested)
            listener.service = NWListener.Service(name: serviceName, type: PairingInvitation.bonjourType)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener else { return }
                switch state {
                case .ready:
                    self.port = listener.port?.rawValue
                    self.problem = nil
                    self.refreshEndpoints()
                    if !self.usesTemporaryPort, self.store.config.port != self.port { self.store.config.port = self.port }
                    self.sendStatus()
                case .failed(let error):
                    self.listener = nil
                    self.port = nil
                    if case .posix(let code) = error, code == .EADDRINUSE, wanted != nil {
                        // Taken: another until the next start, which tries it again.
                        self.usesTemporaryPort = true
                        self.startListening()
                        return
                    }
                    self.problem = "Can't listen on the local network: \(error.localizedDescription)"
                    self.sendStatus()
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(NetworkRemoteTransport(connection))
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            problem = "Can't listen on the local network: \(error.localizedDescription)"
            sendStatus()
        }
    }

    /// Paired phones saved this Mac's port, so it keeps it; without any, the default.
    static func preferredPort(saved: UInt16?, hasDevices: Bool, default defaultPort: UInt16?) -> UInt16? {
        if hasDevices, let saved { return saved }
        return defaultPort ?? saved
    }

    private func stopListening() {
        usesTemporaryPort = false
        listener?.cancel()
        listener = nil
        port = nil
        endpoints = []
        invitation = nil
        codes.clear()
        codes.setShown(false)
        sendCode()
        // Phones connected from anywhere stay: that has its own switch.
        for peer in peers.values where !peer.isThroughRelay { close(peer) }
        sendStatus()
    }

    /// A new network, VPN or address: the advertisement, settings and phones follow.
    private func refreshEndpoints() {
        guard let listener, let port else { return }
        let now = Self.localEndpoints(port: port)
        guard now != endpoints else { return }
        endpoints = now
        var txt = ["id": store.config.macID.uuidString, "port": String(port)]
        // The number, for the phone's list of computers found; names are in the service.
        if let address = now.first(where: { !$0.host.hasSuffix(".local") })?.host { txt["address"] = address }
        listener.service = NWListener.Service(name: serviceName, type: PairingInvitation.bonjourType, txtRecord: NWTXTRecord(txt))
        isOverviewDirty = true
        sendStatus()
    }

    // MARK: - Peers

    /// One connected phone; used on the server's queue only.
    private final class Peer: @unchecked Sendable {
        let transport: any RemoteTransport
        let acceptedAt = DispatchTime.now()
        var core: RemoteServerCore
        /// A phone on this network may start with the typed-code exchange: until the
        /// first record is whole, its bytes wait here. Nil once that's decided.
        var firstBytes: Data?
        var codePairing: CodePairing.Mac?
        /// The code its exchange started with.
        var codeID: UUID?
        /// From the exchange: works on this connection, for this device, only.
        var codeInvitation: (invitation: PairingInvitation, deviceID: UUID, key: Data)?
        var device: RemoteDevice?
        var client: NemsServer.Client?
        var isSubscribed = false
        var lastOverview: RemoteOverview?
        var openTerminals: Set<UUID> = []
        /// Terminal flow (`RemoteFeature.terminalFlow`): the sealed terminal bytes sent and
        /// the phone said it got, and the panes whose output was held back meanwhile.
        var holdsTerminalBack = false
        var terminalSent = 0
        var terminalAcknowledged = 0
        var heldBack: Set<UUID> = []
        var terminalInFlight: Int { terminalSent - terminalAcknowledged }
        var lastTypingLog: [UUID: Date] = [:]
        /// The phone reads `RemotePacket.stream` (`RemoteFeature.webTunnel`).
        var acceptsStreams = false
        /// Its browser's connections through this Mac; made on the first.
        var streams: RemoteStreamTable?
        var isClosed = false
        var isThroughRelay: Bool { transport is RelayRemoteTransport }

        init(transport: any RemoteTransport, core: RemoteServerCore) {
            self.transport = transport
            self.core = core
            if RemoteHost.takesTypedCode(transport) { firstBytes = Data() }
        }
    }

    /// The server's view of a phone: frames from the server become packets for it.
    private final class PeerConnection: ServerClientConnection, @unchecked Sendable {
        weak var host: RemoteHost?
        let peer: ObjectIdentifier

        init(host: RemoteHost, peer: ObjectIdentifier) {
            self.host = host
            self.peer = peer
        }

        func send(_ frame: Frame) {
            host?.forward(frame, to: peer)
        }

        func send<M: Encodable>(_ message: M) {
            send(Frame.message(message))
        }

        func close() {
            guard let host, let peer = host.peers[peer] else { return }
            host.close(peer)
        }
    }

    /// A device reached this Mac: on the local network now, through the relay later.
    /// Must be called on the server's queue.
    func accept(_ transport: any RemoteTransport) {
        let isAllowed = transport is RelayRemoteTransport ? store.config.isAnywhereOn : store.config.isEnabled
        guard isAllowed else {
            transport.close()
            return
        }
        let pending = peers.values.filter { $0.device == nil }
        if pending.count >= Self.maximumPendingPeers, let oldest = pending.min(by: { $0.acceptedAt < $1.acceptedAt }) {
            close(oldest)
        }
        let peer = Peer(transport: transport, core: RemoteServerCore(identity: store.identity, macID: store.config.macID))
        let key = ObjectIdentifier(peer)
        peers[key] = peer
        transport.start(queue: queue) { [weak self] event in
            guard let self, let peer = self.peers[key], !peer.isClosed else { return }
            switch event {
            case .received(let data): self.received(data, from: peer)
            case .closed: self.close(peer)
            }
        }
        // A phone that hasn't proven who it is within a while is dropped.
        queue.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, let peer = self.peers[key], peer.device == nil else { return }
            self.close(peer)
        }
    }

    private func received(_ data: Data, from peer: Peer) {
        if let exchange = peer.codePairing {
            continueCodePairing(exchange, data, from: peer)
            return
        }
        if var first = peer.firstBytes {
            first.append(data)
            guard first.count >= 4 else {
                peer.firstBytes = first
                return
            }
            let length = first.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            if length <= RemoteRecord.maximumUnauthenticatedLength {
                guard first.count >= 4 + length else {
                    peer.firstBytes = first
                    return
                }
            }
            peer.firstBytes = nil
            if length <= RemoteRecord.maximumUnauthenticatedLength, CodePairing.isRequest(Data(first.dropFirst(4).prefix(length))) {
                let exchange = CodePairing.Mac()
                peer.codePairing = exchange
                continueCodePairing(exchange, first, from: peer)
            } else {
                receivedHandshake(first, from: peer)
            }
            return
        }
        receivedHandshake(data, from: peer)
    }

    /// Typed codes work on the local network only: the relay would let anyone anywhere guess.
    static func takesTypedCode(_ transport: any RemoteTransport) -> Bool {
        !(transport is RelayRemoteTransport)
    }

    /// The typed code's exchange, then the usual handshake on the same connection.
    private func continueCodePairing(_ exchange: CodePairing.Mac, _ data: Data, from peer: Peer) {
        let result: CodePairing.Mac.Received
        do {
            result = try exchange.receive(
                data,
                code: {
                    switch codes.begin() {
                    case .success(let code):
                        peer.codeID = code.id
                        return .success(code.digits)
                    case .failure(let refusal):
                        return .failure(refusal)
                    }
                },
                countGuess: {
                    guard let id = peer.codeID else { return .expired }
                    return codes.countGuess(id)
                },
                invitation: { codeInvitation() }
            )
        } catch {
            close(peer)
            return
        }
        if let correct = result.wasCorrect, let id = peer.codeID {
            codes.checked(id, correct: correct)
            sendCode()
            if !correct { logStranger("A device", "Tried to pair with a wrong code") }
        }
        if result.closes {
            peer.transport.send(result.outgoing) { [weak self] in
                guard let self else { return }
                self.queue.async { self.close(peer) }
            }
            return
        }
        if !result.outgoing.isEmpty { peer.transport.send(result.outgoing) }
        guard let invitation = result.invitation, let deviceID = exchange.deviceID, let key = exchange.deviceKey else { return }
        peer.codePairing = nil
        peer.codeInvitation = (invitation, deviceID, key)
        if !result.remainder.isEmpty { receivedHandshake(result.remainder, from: peer) }
    }

    /// What a right code gets: the usual invitation, short-lived and without the relay.
    private func codeInvitation() -> PairingInvitation {
        PairingInvitation(
            macID: store.config.macID,
            macName: Self.shortened(Self.macName),
            macPublicKey: store.identity.publicKey,
            expiresAt: Date().addingTimeInterval(CodePairing.invitationLifetime),
            bonjourName: Self.shortened(serviceName),
            // It has to fit in a 4 KB record; the welcome brings them all.
            endpoints: Array(Self.localEndpoints(port: port ?? store.config.port).prefix(6))
        )
    }

    private func refreshCode() {
        if codes.refresh() { sendCode() }
    }

    private func sendCode() {
        sendToApp(.pairingCode(codes.shown()))
    }

    private func receivedHandshake(_ data: Data, from peer: Peer) {
        let result: RemoteServerCore.Received
        do {
            result = try peer.core.receive(data)
        } catch {
            // A bad handshake or a record that doesn't open: nothing more to say.
            close(peer)
            return
        }
        if let refusal = result.refused {
            // A phone on a protocol this Mac doesn't share: it hears why, then we close.
            let device = store.devices.first { $0.id == refusal.deviceID }
            let fix = refusal.mismatch.isOursTooOld ? "Update Nems on this Mac" : "Update Nems on the \(device?.kind ?? "device")"
            let action = "Couldn't connect: different versions of Nems. \(fix)."
            if let device { log(device, action, denied: true) } else { logStranger("A device", action) }
            peer.transport.send(result.outgoing) { [weak self] in
                guard let self else { return }
                self.queue.async { self.close(peer) }
            }
            return
        }
        if !result.outgoing.isEmpty { peer.transport.send(result.outgoing) }
        for packet in result.packets {
            guard !peer.isClosed else { return }
            handle(packet, from: peer)
        }
    }

    private func close(_ peer: Peer) {
        guard !peer.isClosed else { return }
        peer.isClosed = true
        let key = ObjectIdentifier(peer)
        peers.removeValue(forKey: key)
        for id in peer.openTerminals { endFit(of: id, by: peer) }
        peer.streams?.closeAll()
        if let client = peer.client { server.removeRemoteClient(client) }
        pendingAppRequests = pendingAppRequests.filter { $0.value.peer != key }
        peer.transport.close()
        if let device = peer.device {
            updateDevice(device.id) { $0.isConnected = peers.values.contains { $0.device?.id == device.id }; $0.lastSeenAt = Date() }
            log(device, "Disconnected")
        }
    }

    private func send(_ event: RemoteEvent, to peer: Peer) {
        send(.event(event), to: peer)
    }

    private func send(_ packet: RemotePacket, to peer: Peer, sent: (@Sendable (_ bytes: Int) -> Void)? = nil) {
        guard !peer.isClosed, let bytes = try? peer.core.seal(packet) else { return }
        // What the phone counts: the record, not its length prefix.
        if case .terminal = packet { peer.terminalSent += bytes.count - 4 }
        guard let sent else {
            peer.transport.send(bytes)
            return
        }
        let count = bytes.count
        peer.transport.send(bytes) { sent(count) }
    }

    /// A last word, then the connection closes once it has been sent.
    private func sendAndClose(_ event: RemoteEvent, to peer: Peer) {
        guard !peer.isClosed, let bytes = try? peer.core.seal(.event(event)) else {
            close(peer)
            return
        }
        peer.transport.send(bytes) { [weak self] in
            guard let self else { return }
            self.queue.async { self.close(peer) }
        }
    }

    private func respond(_ requestID: UUID, _ response: RemoteResponse, to peer: Peer, sent: (@Sendable (_ bytes: Int) -> Void)? = nil) {
        send(.event(.response(requestID: requestID, response)), to: peer, sent: sent)
    }

    // MARK: - Requests

    private func handle(_ packet: RemotePacket, from peer: Peer) {
        switch packet {
        case .terminal(let id, let bytes):
            // Access as it is now: it may have been lowered since the phone connected.
            guard let device = currentDevice(of: peer), peer.openTerminals.contains(id) else { return }
            guard device.access == .full else { return }
            server.writeRemote(bytes, to: id)
            logTyping(in: id, by: peer)
        case .stream(let id, let frame):
            guard let streams = peer.streams else { return }
            guard currentDevice(of: peer)?.access == .full else {
                streams.closeAll()
                return
            }
            streams.received(frame, for: id)
        case .message:
            switch packet.readRequest() {
            case .request(let envelope):
                if peer.device == nil {
                    authenticate(envelope, peer)
                } else {
                    handle(envelope, from: peer)
                }
            case .unreadable(let id, let name):
                // A request from a newer phone: say so right away rather than leave it
                // waiting. Before hello or pair, it's no one we know.
                guard let device = peer.device, let id else {
                    close(peer)
                    return
                }
                respond(id, .unsupported(Self.updateMac), to: peer)
                log(device, "Asked for something this version of Nems can't do (\(name ?? "unknown request")). Update Nems on this Mac.", denied: true)
            case nil:
                break
            }
        }
    }

    /// The first request: `hello` from a paired device, or `pair` with the QR code's proof.
    private func authenticate(_ envelope: RemoteRequestEnvelope, _ peer: Peer) {
        guard let deviceKey = peer.core.deviceKey, let transcript = peer.core.transcript else {
            close(peer)
            return
        }
        switch envelope.request {
        case .hello(let info):
            guard let device = store.devices.first(where: { $0.id == info.deviceID && $0.publicKey == deviceKey }) else {
                // Removed on the Mac, or never paired: it has to scan a code again.
                sendAndClose(.unpaired, to: peer)
                return
            }
            admit(peer, as: device, info: info, requestID: envelope.id)
        case .pair(let info, let proof):
            // After a typed code, only that exchange's invitation, for that device.
            let typed = peer.codeInvitation
            if let typed, typed.deviceID != info.deviceID || typed.key != deviceKey {
                logStranger(info.name, "Tried to pair as another device")
                close(peer)
                return
            }
            guard let invitation = typed?.invitation ?? self.invitation, !invitation.isExpired,
                  PairingProof.isValid(proof, secret: invitation.secret, transcript: transcript) else {
                logStranger(info.name, "Tried to pair with an old code")
                sendAndClose(.response(requestID: envelope.id, .denied("This pairing code has expired or was already used. Show a new one on your Mac.")), to: peer)
                return
            }
            // One code, one device. A typed code was used up when it was checked.
            if typed == nil { self.invitation = nil } else { peer.codeInvitation = nil }
            // Pairing again doesn't lift read-only: that's changed in this Mac's settings.
            let isReadOnly = store.devices.contains { ($0.id == info.deviceID || $0.publicKey == deviceKey) && $0.access == .readOnly }
            let device = RemoteDevice(id: info.deviceID, name: Self.shortened(info.name), kind: Self.shortened(info.kind), publicKey: deviceKey, access: isReadOnly ? .readOnly : .full, pairedAt: Date())
            store.devices.removeAll { $0.id == device.id }
            store.devices.append(device)
            sendToApp(.paired(device))
            log(device, "Paired")
            admit(peer, as: device, info: info, requestID: envelope.id)
        default:
            close(peer)
        }
    }

    private func admit(_ peer: Peer, as device: RemoteDevice, info: RemoteClientInfo, requestID: UUID) {
        // A device reconnecting doesn't count against itself: its old connection may linger.
        let others = peers.values.filter { $0 !== peer && $0.device != nil && $0.device?.id != device.id }
        guard others.count < Self.maximumPeers else {
            close(peer)
            return
        }
        peer.device = device
        peer.core.deviceAdmitted()
        peer.core.compressesTerminal = info.acceptsCompressedTerminal
        peer.holdsTerminalBack = info.acceptsTerminalFlow
        peer.acceptsStreams = info.acceptsWebTunnel
        if let tunnel = peer.transport as? RelayRemoteTransport { relay.admitted(tunnel, as: device.id) }
        peer.client = server.addRemoteClient(PeerConnection(host: self, peer: ObjectIdentifier(peer)))
        updateDevice(device.id) { $0.isConnected = true; $0.lastSeenAt = Date() }
        send(.welcome(macInfo(for: peer), protocolVersion: nemsRemoteProtocolVersion), to: peer)
        respond(requestID, .ok, to: peer)
        log(device, "Connected")
    }

    private func handle(_ envelope: RemoteRequestEnvelope, from peer: Peer) {
        guard let device = currentDevice(of: peer), let client = peer.client else { return }
        let request = envelope.request

        if request.needsFullAccess, device.access != .full {
            respond(envelope.id, .denied("This \(device.kind) can only watch. Give it full access in Nems on your Mac."), to: peer)
            log(device, describe(request), denied: true)
            return
        }
        if let feature = request.feature, !RemoteFeature.offeredByThisBuild.contains(feature) {
            respond(envelope.id, .unsupported(Self.updateMac), to: peer)
            return
        }
        if request.isForApp {
            forwardToApp(envelope, from: peer, device: device)
            return
        }
        switch request {
        case .hello, .pair:
            respond(envelope.id, .ok, to: peer)

        case .subscribeOverview:
            peer.isSubscribed = true
            let overview = mergedOverview(for: peer)
            peer.lastOverview = overview
            respond(envelope.id, .overview(overview), to: peer)

        case .openTerminal(let id, let fit):
            peer.openTerminals.insert(id)
            peer.heldBack.remove(id)
            // Answer first, so the phone sizes its terminal before the replay arrives.
            guard let session = server.sessions[id] else {
                peer.openTerminals.remove(id)
                respond(envelope.id, .failure("This pane isn't running on the Mac."), to: peer)
                return
            }
            if let fit, device.access == .full { applyFit(fit, to: session, by: peer) }
            let size = session.process.size()
            respond(envelope.id, .terminalOpened(paneID: id, size: RemoteTerminalSize(columns: size.columns, rows: size.rows)), to: peer)
            if let replay = server.attachRemote(client, to: id) {
                Self.logTiming("opened a pane \(Self.route(of: peer)): sent \(Self.kilobytes(replay.sent)) of the \(Self.kilobytes(replay.kept)) of output kept")
            }
            log(device, "Opened \(describePane(id))")

        case .closeTerminal(let id):
            endFit(of: id, by: peer)
            peer.openTerminals.remove(id)
            peer.heldBack.remove(id)
            server.detachRemote(client, from: id)
            respond(envelope.id, .ok, to: peer)

        case .fitTerminal(let id, let size):
            guard let session = server.sessions[id], peer.openTerminals.contains(id) else {
                respond(envelope.id, .failure("Open the pane first."), to: peer)
                return
            }
            if let size {
                applyFit(size, to: session, by: peer)
            } else {
                endFit(of: id, by: peer)
            }
            respond(envelope.id, .ok, to: peer)

        case .typeText(let id, let text, let submit):
            guard server.sessions[id] != nil else {
                respond(envelope.id, .failure("This pane isn't running on the Mac."), to: peer)
                return
            }
            server.typeText(text, into: id, submit: submit)
            respond(envelope.id, .ok, to: peer)
            if submit, server.sessions[id]?.remoteAgent?.state == .blocked { weekStats.answeredFromDevice() }
            log(device, "Sent “\(text.prefix(60))” to \(describePane(id))")

        case .feed(let id):
            answerFeed(envelope, pane: id, known: nil, to: peer)

        case .feedChanges(let id, let known):
            answerFeed(envelope, pane: id, known: known, to: peer)

        case .feedImage(let id, let itemID):
            answerFeedImage(envelope, pane: id, itemID: itemID, to: peer)

        case .relayAccess:
            guard let config = store.config.relay, let hostID = config.hostID, relay.isConnected else {
                respond(envelope.id, .unavailable("Your computer can't be reached from anywhere right now."), to: peer)
                return
            }
            relay.makePairingCode { [weak self] code in
                guard let self else { return }
                if let code {
                    self.respond(envelope.id, .relayAccess(url: config.url, hostID: hostID, code: code.code), to: peer)
                    self.log(device, "Signed in again for access from anywhere")
                } else {
                    self.respond(envelope.id, .failure("Couldn't get a pairing code. Try again in a moment."), to: peer)
                }
            }

        case .pasteImage(let id, let data, let fileExtension):
            guard server.sessions[id] != nil else {
                respond(envelope.id, .failure("This pane isn't running on the Mac."), to: peer)
                return
            }
            do {
                let file = try PastedImages.save(data, fileExtension: fileExtension)
                server.typeText(file.path, into: id, submit: false)
                respond(envelope.id, .ok, to: peer)
                log(device, "Pasted an image into \(describePane(id))")
            } catch {
                respond(envelope.id, .failure(error.localizedDescription), to: peer)
            }

        case .searchHistory(let query):
            guard let index = server.historyIndex else {
                respond(envelope.id, .historyResults([]), to: peer)
                return
            }
            // Off the server queue; the answer is sealed back on it.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let hits = index.search(query)
                self?.queue.async { [weak self] in
                    guard let self, !peer.isClosed else { return }
                    self.respond(envelope.id, .historyResults(hits), to: peer)
                }
            }

        case .registerPushToken(let token):
            updateDevice(device.id) { $0.pushToken = token }
            respond(envelope.id, .ok, to: peer)

        case .setNotifications(let preferences):
            updateDevice(device.id) { $0.notifications = preferences }
            respond(envelope.id, .ok, to: peer)

        case .openStream(let id, let host, let port):
            guard peer.acceptsStreams else {
                respond(envelope.id, .unsupported(Self.updateMac), to: peer)
                return
            }
            let streams = peer.streams ?? RemoteStreamTable(queue: queue) { [weak self, weak peer] id, frame in
                guard let self, let peer else { return }
                self.send(.stream(id: id, frame), to: peer)
            }
            peer.streams = streams
            let known = streams.hosts.count
            streams.open(id: id, host: host, port: port) { [weak self] problem in
                guard let self, !peer.isClosed else { return }
                self.respond(envelope.id, problem.map { .failure($0) } ?? .ok, to: peer)
            }
            // Once per address and connection, or a page would fill the log.
            if streams.hosts.count > known, known < 20 { log(device, "Browsed \(host):\(port) through this Mac") }

        case .checkCertificate(let host, let chain):
            // Trust settings can mean a look at the keychain or the network: off the queue.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let problem = Self.certificateProblem(host: host, chain: chain)
                self?.queue.async { [weak self] in
                    guard let self, !peer.isClosed else { return }
                    self.respond(envelope.id, problem.map { .failure($0) } ?? .ok, to: peer)
                }
            }

        case .workspaceIcon(let id):
            // By content id only, never a path the phone chose.
            guard WorkspaceIcon.isValidID(id),
                  let data = try? Data(contentsOf: NemsPaths.workspaceIcons.appending(path: "\(id).png")) else {
                respond(envelope.id, .failure("This icon isn't on the computer anymore."), to: peer)
                return
            }
            respond(envelope.id, .asset(data), to: peer)

        case .received(let bytes):
            // Not answered: it comes every few dozen kilobytes.
            peer.terminalAcknowledged = min(peer.terminalSent, max(peer.terminalAcknowledged, bytes))
            catchUp(peer)

        default:
            respond(envelope.id, .failure("Unknown request."), to: peer)
        }
    }

    /// A pane's feed, read from its agent's log: all of it, or the changes from what the
    /// device has (`known`) when they line up.
    /// Where a pane's agent keeps its log, or the answer saying why there's none.
    private struct FeedSource {
        var agent: String
        var directory: String?
        var startedAt: Date
        var transcript: String?

        /// The log the agent's hooks named, else the newest in its folder. Reads the disk:
        /// off the server queue.
        func file() -> URL? {
            let named = transcript.map { URL(filePath: $0) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            return named ?? AgentSessionLog.file(agent: agent, directory: directory, startedAt: startedAt, seenAt: Date())
        }
    }

    /// Answers the request itself when there's no log to read.
    private func feedSource(of id: UUID, answering envelope: RemoteRequestEnvelope, to peer: Peer) -> FeedSource? {
        guard let session = server.sessions[id] else {
            respond(envelope.id, .failure("This pane isn't running on the computer."), to: peer)
            return nil
        }
        guard let agent = session.detectedAgent
                ?? session.remoteAgent.flatMap({ AgentCatalog.canonicalID($0.app ?? $0.agent) }) else {
            respond(envelope.id, .unavailable("No agent is running in this pane."), to: peer)
            return nil
        }
        guard agent == "claude" || agent == "codex" || agent == "grok" else {
            respond(envelope.id, .unavailable("The transcript works with Claude Code, Codex and Grok for now. Use Terminal to see this agent."), to: peer)
            return nil
        }
        return FeedSource(
            agent: agent,
            directory: session.currentDirectory ?? session.pendingCommand?.directory ?? session.spec.workingDirectory,
            startedAt: session.pendingCommand?.startedAt ?? session.startedAt,
            transcript: session.agentTranscript)
    }

    /// A picture from the pane's feed (`feedImage`), read from the agent's log.
    private func answerFeedImage(_ envelope: RemoteRequestEnvelope, pane id: UUID, itemID: String, to peer: Peer) {
        guard let source = feedSource(of: id, answering: envelope, to: peer) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let data = source.file().flatMap { AgentFeedReader.image(itemID: itemID, fromFileAt: $0, agent: source.agent) }
            self?.queue.async { [weak self] in
                guard let self, !peer.isClosed else { return }
                self.respond(envelope.id, data.map { .asset($0) } ?? .failure("This picture isn't in the agent's log anymore."), to: peer)
            }
        }
    }

    private func answerFeed(_ envelope: RemoteRequestEnvelope, pane id: UUID, known: RemoteFeedKnown?, to peer: Peer) {
        guard let source = feedSource(of: id, answering: envelope, to: peer) else { return }
        let agent = source.agent
        let directory = source.directory
        let route = Self.route(of: peer)
        // Reading the log is off the server queue; the answer is sealed back on it.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let started = DispatchTime.now()
            let file = source.file()
            let items = file.map { AgentFeedReader.feed(fromFileAt: $0, agent: agent, directory: directory) } ?? []
            let read = Self.milliseconds(since: started)
            let logSize = file.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
            self?.queue.async { [weak self] in
                guard let self, !peer.isClosed else { return }
                let answering = DispatchTime.now()
                // Only what changed, when it carries on from what the device has.
                let answer: RemoteResponse = known.flatMap { RemoteFeedDelta.make(fresh: items, known: $0) }.map { .feedChanges($0) } ?? .feed(items)
                self.respond(envelope.id, answer, to: peer) { bytes in
                    // Only the slow ones, or the log fills up every two seconds.
                    let sending = Self.milliseconds(since: answering)
                    guard read + sending >= 250 else { return }
                    Self.logTiming("transcript \(route): read \(Self.kilobytes(logSize)) of log in \(read) ms, sent \(Self.describe(answer, of: items.count)) (\(Self.kilobytes(bytes))) in \(sending) ms")
                }
            }
        }
    }

    private static func describe(_ answer: RemoteResponse, of count: Int) -> String {
        if case .feedChanges(let delta) = answer {
            return "\(delta.appended.count) new and \(delta.updated.count) changed of \(count) items"
        }
        return "\(count) items"
    }

    /// The device as stored now (its access may have changed since it connected).
    private func currentDevice(of peer: Peer) -> RemoteDevice? {
        guard let id = peer.device?.id else { return nil }
        return store.devices.first { $0.id == id }
    }

    // MARK: - Terminal size

    /// "Fit to this screen": the pane takes the phone's size while it shows there.
    private func applyFit(_ size: RemoteTerminalSize, to session: NemsServer.Session, by peer: Peer) {
        guard let client = peer.client, size.columns >= 10, size.rows >= 4 else { return }
        if session.macSize == nil {
            let current = session.process.size()
            session.macSize = (current.columns, current.rows)
        }
        session.remoteFit = (ObjectIdentifier(client), size)
        session.resize(columns: size.columns, rows: size.rows)
        notifyResized(session.id, size)
    }

    /// Back to the Mac's size, if this phone had fitted it.
    private func endFit(of id: UUID, by peer: Peer) {
        guard let session = server.sessions[id], let client = peer.client,
              let fit = session.remoteFit, fit.client == ObjectIdentifier(client) else { return }
        session.remoteFit = nil
        if let mac = session.macSize {
            session.resize(columns: mac.columns, rows: mac.rows)
            notifyResized(id, RemoteTerminalSize(columns: mac.columns, rows: mac.rows))
        }
    }

    /// The app resized the pane: the user is back at the Mac, so a fit ends.
    func sessionResizedOnMac(_ id: UUID, columns: UInt16, rows: UInt16) {
        guard let session = server.sessions[id] else { return }
        session.remoteFit = nil
        notifyResized(id, RemoteTerminalSize(columns: columns, rows: rows))
    }

    private func notifyResized(_ id: UUID, _ size: RemoteTerminalSize) {
        for peer in peers.values where peer.openTerminals.contains(id) {
            send(.terminalResized(paneID: id, size: size), to: peer)
        }
    }

    // MARK: - Push

    /// When each pane last alerted, and for what, so a flapping agent alerts once.
    private var lastAlerts: [UUID: (category: PushAlert.Category, at: Date)] = [:]
    static let repeatAlertInterval: TimeInterval = 30

    /// An agent's hooks reported a question, or that it was answered.
    func agentQuestionChanged(of id: UUID) {
        isOverviewDirty = true
    }

    /// An agent started waiting for the user or finished: alert the paired devices that
    /// aren't connected right now (a connected one shows it live).
    func agentStatusChanged(of id: UUID, from old: AgentStatus?, to new: AgentStatus?) {
        weekStats.agentStateChanged(of: id, to: new?.state)
        // A status read from the Mac's screen reaches no phone as `agentStatus`.
        isOverviewDirty = true
        // A scheduled run alerts by its task's own setting (`scheduledRunAlert`).
        if server.scheduler?.isRun(id) == true { return }
        guard store.config.isAnywhereOn, relay.isConnected, let new, new.state != old?.state else { return }
        let category: PushAlert.Category
        switch new.state {
        case .blocked: category = .needsYou
        case .done: category = .done
        default: return
        }
        let now = Date()
        if let last = lastAlerts[id], last.category == category, now.timeIntervalSince(last.at) < Self.repeatAlertInterval { return }
        let connected = Set(peers.values.compactMap { $0.device?.id })
        let targets = store.devices.filter { !connected.contains($0.id) && ($0.notifications ?? RemoteNotificationPreferences()).wants(category) }
        Self.logPush("\(category) for \(describePane(id)): \(targets.count) device(s) to alert, \(connected.count) connected (not alerted)")
        guard !targets.isEmpty else { return }
        lastAlerts[id] = (category, now)
        if lastAlerts.count > 200 { lastAlerts = lastAlerts.filter { now.timeIntervalSince($0.value.at) < Self.repeatAlertInterval } }

        let title = category == .needsYou ? "\(new.agent) needs you" : "\(new.agent) finished"
        let pane = describePane(id)
        let body = new.message.map { "\($0)\n\(pane)" } ?? pane
        let alert = PushAlert(category: category, title: title, body: body, macID: store.config.macID, paneID: id.uuidString)
        for device in targets { relay.push(alert, to: device) }
    }

    /// A scheduled run failed or waits for the user: the same alert as on the Mac, to every
    /// paired device that wants "needs you" alerts (no phone shows scheduled runs live).
    func scheduledRunAlert(_ run: ScheduledRun) {
        guard store.config.isAnywhereOn, relay.isConnected else { return }
        let category: PushAlert.Category = run.outcome == .succeeded ? .done : .needsYou
        let targets = store.devices.filter { ($0.notifications ?? RemoteNotificationPreferences()).wants(category) }
        Self.logPush("scheduled run \(run.outcome.rawValue): \(targets.count) device(s) to alert")
        guard !targets.isEmpty else { return }
        let title: String = switch run.outcome {
        case .needsYou: "\(run.taskName) needs you"
        case .succeeded: "\(run.taskName) finished"
        case .stopped: "\(run.taskName) stopped"
        default: "\(run.taskName) failed"
        }
        let body = run.question ?? run.summary ?? "Scheduled task"
        let alert = PushAlert(category: category, title: title, body: body, macID: store.config.macID)
        for device in targets { relay.push(alert, to: device) }
    }

    // MARK: - Live Activity

    /// What each device's lock-screen Live Activity was last sent, and when.
    private var activitySent: [UUID: (state: RemoteActivityState, at: Date)] = [:]
    /// Unless something newly needs the user, at most one update this often per device:
    /// Apple budgets Live Activity pushes.
    static let activityInterval: TimeInterval = 15

    /// This Mac's agents, counted for the Live Activity: what needs the user, what's
    /// working, what's done, and which agent apps run. Counts and names only.
    func activityState(now: Date = Date()) -> RemoteActivityState {
        var state = RemoteActivityState(updatedAt: now.timeIntervalSince1970)
        var names: [String] = []
        for session in server.sessions.values where session.exitStatus == nil {
            switch session.remoteAgent?.state {
            case .blocked: state.needsYou += 1
            case .working: state.working += 1
            case .done: state.done += 1
            default: break
            }
            let name = session.remoteAgent.map(\.agent) ?? session.detectedAgent.map(AgentCatalog.displayName(for:))
            if let name, !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        state.agents = Array(names.sorted().prefix(RemoteActivityState.maxAgents))
        return state
    }

    /// Sends each device that shows the Live Activity, and isn't connected (its app keeps
    /// it current then), the counts when they change: right away when something newly
    /// needs the user, else at most every `activityInterval`.
    private func flushActivity() {
        guard store.config.isAnywhereOn, relay.isConnected else { return }
        let connected = Set(peers.values.compactMap { $0.device?.id })
        // Connected, its app shows its own: once it goes, send it the counts afresh.
        for id in connected { activitySent[id] = nil }
        let targets = store.devices.filter { $0.notifications?.liveActivity == true && !connected.contains($0.id) }
        guard !targets.isEmpty else { return }
        let now = Date()
        let state = activityState(now: now)
        let attributes = RemoteActivityAttributes(macID: store.config.macID.uuidString, macName: Self.macName)
        for device in targets {
            let last = activitySent[device.id]
            guard let urgent = Self.activityPush(state, last: last, now: now) else { continue }
            if relay.pushActivity(state, attributes: attributes, to: device, urgent: urgent) {
                activitySent[device.id] = (state, now)
            }
        }
    }

    /// Whether to send `state` now, given what was sent last: nil to wait (unchanged, or
    /// too soon), else whether it's urgent (more need the user than before).
    static func activityPush(_ state: RemoteActivityState, last: (state: RemoteActivityState, at: Date)?, now: Date) -> Bool? {
        if let last, last.state.sameAs(state) { return nil }
        let urgent = state.needsYou > (last?.state.needsYou ?? 0)
        if !urgent, let last, now.timeIntervalSince(last.at) < activityInterval { return nil }
        return urgent
    }

    /// How far terminal output may run ahead of what a phone said it got. A request waits
    /// behind at most this much (about a second on 3G), and a window a round trip long
    /// still carries megabytes a second on a good network.
    static let terminalWindow = 192 * 1024

    /// The phone caught up with what was sent: the panes held back get their screen again,
    /// from a reset, as when a pane opens.
    private func catchUp(_ peer: Peer) {
        guard !peer.heldBack.isEmpty, peer.terminalInFlight < Self.terminalWindow / 2 else { return }
        let panes = peer.heldBack
        peer.heldBack = []
        for id in panes where peer.openTerminals.contains(id) {
            guard let session = server.sessions[id] else { continue }
            let screen = Data("\u{1b}c\u{1b}[3J".utf8) + session.replay.screen(limit: NemsServer.remoteReplayLimit)
            send(.terminal(paneID: id, bytes: screen), to: peer)
        }
    }

    /// Into the server's log: how long what a phone waits for takes, to find why a pane
    /// or a transcript is slow to show.
    static func logTiming(_ message: String) {
        FileHandle.standardError.write(Data("[\(Date().formatted(.iso8601))] Remote timing: \(message)\n".utf8))
    }

    private static func route(of peer: Peer) -> String {
        peer.isThroughRelay ? "from anywhere" : "on this network"
    }

    static func kilobytes(_ bytes: Int) -> String {
        bytes >= 1024 * 1024 ? String(format: "%.1f MB", Double(bytes) / 1_048_576) : "\(bytes / 1024) KB"
    }

    static func milliseconds(since start: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }

    /// Into the server's log (its standard error): why an alert went out or didn't.
    static func logPush(_ message: String) {
        FileHandle.standardError.write(Data("[\(Date().formatted(.iso8601))] Push: \(message)\n".utf8))
    }

    // MARK: - Frames from the server

    /// What the server sends a phone's client, translated for the phone.
    fileprivate func forward(_ frame: Frame, to key: ObjectIdentifier) {
        guard let peer = peers[key] else { return }
        switch frame {
        case .data(let id, let bytes):
            guard peer.openTerminals.contains(id) else { return }
            // A phone that fell behind gets no more until it catches up, then the screen
            // afresh: queued output would only make it wait longer.
            if peer.holdsTerminalBack, peer.heldBack.contains(id) || peer.terminalInFlight >= Self.terminalWindow {
                peer.heldBack.insert(id)
                return
            }
            // A pane's replay, mostly: how long the network takes to carry it.
            guard bytes.count >= 64 * 1024 else {
                send(.terminal(paneID: id, bytes: bytes), to: peer)
                return
            }
            let route = Self.route(of: peer)
            let started = DispatchTime.now()
            send(.terminal(paneID: id, bytes: bytes), to: peer) { sent in
                Self.logTiming("sent \(Self.kilobytes(sent)) of terminal output \(route) in \(Self.milliseconds(since: started)) ms")
            }
        case .control:
            guard let message = try? frame.decodeMessage(ServerMessage.self) else { return }
            switch message {
            case .exited(let id, let status):
                if peer.openTerminals.contains(id) { send(.terminalExited(paneID: id, status: status), to: peer) }
                isOverviewDirty = true
            case .agentStatus, .status, .shellState:
                isOverviewDirty = true
            default:
                break
            }
        case .textLine:
            break
        }
    }

    // MARK: - Overview

    private func flushOverview() {
        guard isOverviewDirty, peers.values.contains(where: \.isSubscribed) else { return }
        isOverviewDirty = false
        for peer in peers.values where peer.isSubscribed {
            let overview = mergedOverview(for: peer)
            // Unchanged apart from the time it was made: nothing to send.
            var comparable = overview
            comparable.updatedAt = peer.lastOverview?.updatedAt ?? overview.updatedAt
            guard comparable != peer.lastOverview else { continue }
            peer.lastOverview = overview
            send(.overview(overview), to: peer)
        }
    }

    /// The app's layout with the live sessions filled in.
    private func mergedOverview(for peer: Peer) -> RemoteOverview {
        var overview = baseOverview ?? RemoteOverview(mac: macInfo(for: peer))
        overview.mac = macInfo(for: peer)
        for w in overview.workspaces.indices {
            for t in overview.workspaces[w].tabs.indices {
                for p in overview.workspaces[w].tabs[t].panes.indices {
                    let id = overview.workspaces[w].tabs[t].panes[p].id
                    overview.workspaces[w].tabs[t].panes[p].terminal = server.sessions[id].map(terminalInfo)
                }
            }
        }
        return overview
    }

    func terminalInfo(_ session: NemsServer.Session) -> RemoteTerminalInfo {
        let size = session.exitStatus == nil ? session.process.size() : (session.spec.columns, session.spec.rows)
        let lastCommand = session.lastCommand
        return RemoteTerminalInfo(
            foregroundProcess: session.foregroundProcess,
            currentDirectory: session.currentDirectory,
            columns: size.0,
            rows: size.1,
            startedAt: session.startedAt,
            exitStatus: session.exitStatus,
            agent: session.remoteAgent,
            question: session.question,
            lastLine: Self.lastLine(of: session.replay.tail(8 * 1024)),
            runningCommand: session.shell?.runningCommand?.command,
            lastCommand: lastCommand?.command,
            lastCommandAt: lastCommand?.startedAt
        )
    }

    /// The last line of output with text in it, without escape sequences.
    static func lastLine(of output: Data) -> String? {
        ScrollbackText.lines(from: output, limit: 40)
            .lazy
            .reversed()
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
            .map { String($0.prefix(200)) }
    }

    static let updateMac = "This version of Nems on your Mac can't do that yet. Update Nems on your Mac to use it."

    private func macInfo(for peer: Peer?) -> RemoteMacInfo {
        var info = RemoteMacInfo(
            id: store.config.macID,
            name: Self.macName,
            model: Self.macModel,
            keepAwake: baseOverview?.mac.keepAwake ?? RemoteKeepAwake(),
            access: peer.flatMap(currentDevice)?.access ?? .readOnly,
            isAppRunning: server.appClient != nil,
            features: RemoteFeature.offeredByThisBuild,
            answersThisWeek: weekStats.stats.answers,
            relayHostID: store.config.relay?.hostID
        )
        info.isAnywhereReady = relay.isConnected
        info.endpoints = endpoints.isEmpty ? nil : endpoints
        return info
    }

    // MARK: - Week stats

    private func weekStatsChanged() {
        // Answers and finished waits; the app doesn't need them more than once a minute.
        guard Date().timeIntervalSince(weekStatsSentAt) > 60 else { return }
        sendStatus()
    }

    // MARK: - The app

    func appConnected(_ client: NemsServer.Client) {
        sendStatus(to: client)
        isOverviewDirty = true
    }

    func appDisconnected() {
        let apps = server.clients.values.filter { $0.appSince != nil }.map { ObjectIdentifier($0) }
        codeViewers.formIntersection(apps)
        if codeViewers.isEmpty { codes.setShown(false) }
        // Nobody to answer what was passed on.
        for (_, pending) in pendingAppRequests {
            if let peer = peers[pending.peer] {
                respond(pending.requestID, .unavailable("Nems was closed on your Mac."), to: peer)
            }
        }
        pendingAppRequests.removeAll()
        isOverviewDirty = true
    }

    func handle(_ message: RemoteAppMessage, from client: NemsServer.Client) {
        switch message {
        case .setEnabled(let enabled):
            guard enabled != store.config.isEnabled else {
                sendStatus(to: client)
                return
            }
            if !enabled {
                // With Pro, leaving this network's switch doesn't cut off access from
                // anywhere. Without, forget that choice, so a later upgrade can't quietly
                // open a Mac that was turned off.
                store.config.anywhereEnabled = relay.hasPro ? store.config.isAnywhereOn : nil
            }
            store.config.isEnabled = enabled
            if enabled { startListening() } else { stopListening() }
            relay.update()
            sendStatus()

        case .setAnywhereEnabled(let enabled):
            store.config.anywhereEnabled = enabled
            relay.update()
            sendStatus()

        case .startPairing(let macName):
            // Showing a code doesn't turn access on.
            guard store.config.isEnabled || relay.isConnected else {
                sendStatus(to: client)
                return
            }
            pairingGeneration += 1
            let generation = pairingGeneration
            let send = { [weak self] (code: RelayAPI.PairingCode?) in
                guard let self, generation == self.pairingGeneration else { return }
                let relayConfig = code == nil ? nil : self.store.config.relay
                let invitation = PairingInvitation(
                    macID: self.store.config.macID,
                    macName: macName,
                    macPublicKey: self.store.identity.publicKey,
                    bonjourName: self.serviceName,
                    endpoints: self.store.config.isEnabled ? Self.localEndpoints(port: self.port ?? self.store.config.port) : [],
                    relay: relayConfig?.url,
                    relayHostID: relayConfig?.hostID,
                    relayCode: code?.code
                )
                self.invitation = invitation
                client.connection.send(ServerMessage.remote(Self.encode(.pairingInvitation(invitation))))
                self.sendStatus()
            }
            // With the relay, the code also lets the phone reach this Mac from anywhere.
            if relay.isConnected { relay.makePairingCode(send) } else { send(nil) }

        case .showPairingCode(let shown):
            // The code is for the app alone, not for what runs in a pane.
            guard client.appSince != nil else { return }
            if shown { codeViewers.insert(ObjectIdentifier(client)) } else { codeViewers.remove(ObjectIdentifier(client)) }
            codes.setShown(store.config.isEnabled && !codeViewers.isEmpty)
            sendCode()

        case .newPairingCode:
            guard client.appSince != nil, store.config.isEnabled else { return }
            codes.renew()
            sendCode()

        case .cancelPairing:
            pairingGeneration += 1
            invitation = nil

        case .setRelay(let url, let registrationKey):
            relay.configure(url: url, registrationKey: registrationKey)
            sendStatus()

        case .setAccount(let websiteURL, let token):
            relay.setAccount(websiteURL: websiteURL, token: token)
            sendStatus()

        case .setAccess(let id, let access):
            updateDevice(id) { $0.access = access }
            for peer in peers.values where peer.device?.id == id {
                send(.accessChanged(access), to: peer)
                // Read-only now: the pane goes back to the Mac's size.
                if access == .readOnly {
                    for terminal in peer.openTerminals { endFit(of: terminal, by: peer) }
                    peer.streams?.closeAll()
                }
            }
            isOverviewDirty = true

        case .removeDevice(let id):
            for peer in peers.values where peer.device?.id == id {
                sendAndClose(.unpaired, to: peer)
            }
            if let device = store.devices.first(where: { $0.id == id }) { log(device, "Removed on the Mac") }
            store.devices.removeAll { $0.id == id }
            relay.unpairRemovedDevices()
            sendStatus()

        case .publishOverview(let overview):
            baseOverview = overview
            store.saveOverview(overview)
            isOverviewDirty = true

        case .reply(let id, let response):
            guard let pending = pendingAppRequests.removeValue(forKey: id), let peer = peers[pending.peer] else { return }
            respond(pending.requestID, response, to: peer)

        case .loadLog(let limit):
            client.connection.send(ServerMessage.remote(Self.encode(.log(Array(store.log.suffix(limit))))))

        case .clearLog:
            store.clearLog()
        }
    }

    private func forwardToApp(_ envelope: RemoteRequestEnvelope, from peer: Peer, device: RemoteDevice) {
        guard let app = server.appClient else {
            respond(envelope.id, .unavailable("Open Nems on your computer for this. Your sessions are still running."), to: peer)
            return
        }
        let id = UUID()
        pendingAppRequests[id] = (ObjectIdentifier(peer), envelope.id)
        app.connection.send(ServerMessage.remote(Self.encode(.request(requestID: id, device: device, envelope.request))))
        if case .browserAction(let id, let action, _) = envelope.request {
            // Every tap is a request: log opening pages, and using a page once a minute.
            if case .open(let address) = action {
                log(device, "Opened \(address) in a browser pane")
            } else if Date().timeIntervalSince(peer.lastTypingLog[id] ?? .distantPast) >= Self.typingLogInterval {
                peer.lastTypingLog[id] = Date()
                log(device, "Used a browser pane")
            }
        } else if envelope.request.needsFullAccess {
            log(device, describe(envelope.request))
        }
        queue.asyncAfter(deadline: .now() + envelope.request.answerTimeout) { [weak self] in
            guard let self, let pending = self.pendingAppRequests.removeValue(forKey: id), let peer = self.peers[pending.peer] else { return }
            self.respond(pending.requestID, .failure("Your Mac didn't answer in time."), to: peer)
        }
    }

    private func sendToApp(_ message: RemoteServerMessage) {
        let frame = Frame.message(ServerMessage.remote(Self.encode(message)))
        for client in server.clients.values where client.appSince != nil {
            client.connection.send(frame)
        }
    }

    private var status: RemoteHostStatus {
        var status = RemoteHostStatus(isEnabled: store.config.isEnabled, port: port, devices: store.devices, problem: problem, relay: relay?.status, weekStats: weekStats?.stats, isAnywhereEnabled: store.config.isAnywhereOn)
        status.addresses = endpoints.map { LocalAddress(host: $0.host, port: $0.port).text }
        return status
    }

    private func sendStatus(to client: NemsServer.Client? = nil) {
        weekStatsSentAt = Date()
        if let client {
            client.connection.send(ServerMessage.remote(Self.encode(.status(status))))
        } else {
            sendToApp(.status(status))
        }
    }

    private func updateDevice(_ id: UUID, _ change: (inout RemoteDevice) -> Void) {
        guard let index = store.devices.firstIndex(where: { $0.id == id }) else { return }
        var device = store.devices[index]
        change(&device)
        guard device != store.devices[index] else { return }
        store.devices[index] = device
        sendStatus()
    }

    private static func encode(_ message: RemoteServerMessage) -> Data {
        (try? JSONEncoder.nemsRemote.encode(message)) ?? Data()
    }

    // MARK: - The log

    private func log(_ device: RemoteDevice?, name: String? = nil, _ action: String, denied: Bool = false) {
        let entry = RemoteLogEntry(deviceID: device?.id, deviceName: device?.name ?? name ?? "Unknown device", action: action, wasDenied: denied)
        store.append(entry)
        sendToApp(.logEntry(entry))
    }

    /// A refused attempt by someone who isn't paired: their words, so cut short, and not
    /// often, so they can't fill the log.
    private func logStranger(_ name: String, _ action: String) {
        let now = Date()
        guard now.timeIntervalSince(lastStrangerLog) >= Self.strangerLogInterval else { return }
        lastStrangerLog = now
        log(nil, name: Self.shortened(name), action, denied: true)
    }

    /// A device's own words on one short line.
    static func shortened(_ text: String) -> String {
        let line = String(text.prefix(longestDeviceName)).components(separatedBy: .newlines).joined(separator: " ")
        // One character can carry any number of combining marks: bound the bytes too.
        guard line.utf8.count > longestDeviceName * 4 else { return line }
        return String(decoding: Array(line.utf8.prefix(longestDeviceName * 4)), as: UTF8.self)
    }

    /// Typing is logged when it starts in a pane, then once a minute at most.
    private func logTyping(in id: UUID, by peer: Peer) {
        guard let device = peer.device else { return }
        let now = Date()
        if let last = peer.lastTypingLog[id], now.timeIntervalSince(last) < Self.typingLogInterval { return }
        peer.lastTypingLog[id] = now
        log(device, "Typed in \(describePane(id))")
    }

    /// "claude · api-server › fix auth".
    private func describePane(_ id: UUID) -> String {
        let program = server.sessions[id].flatMap { $0.remoteAgent?.agent ?? $0.foregroundProcess } ?? "a pane"
        for workspace in baseOverview?.workspaces ?? [] {
            for tab in workspace.tabs where tab.panes.contains(where: { $0.id == id }) {
                return "\(program) · \(workspace.name) › \(tab.title)"
            }
        }
        return program
    }

    private func describe(_ request: RemoteRequest) -> String {
        switch request {
        case .typeText(let id, let text, _): "Sent “\(text.prefix(60))” to \(describePane(id))"
        case .pasteImage(let id, let data, _): "Pasted an image (\(data.count / 1024) KB) into \(describePane(id))"
        case .fitTerminal(let id, let size): size == nil ? "Back to Mac size: \(describePane(id))" : "Fitted \(describePane(id)) to its screen"
        case .newTab(let workspace, let command):
            "Opened a tab\(command.map { " running \($0)" } ?? "") in \(baseOverview?.workspaces.first { $0.id == workspace }?.name ?? "a workspace")"
        case .closeTab(let id): "Closed the tab \(baseOverview?.workspaces.flatMap(\.tabs).first { $0.id == id }?.title ?? "")"
        case .splitPane(let id, _, let command): "Split \(describePane(id))\(command.map { " to run \($0)" } ?? "")"
        case .closePane(let id): "Closed \(describePane(id))"
        case .setKeepAwake(let mode): "Keep awake: \(mode)"
        case .saveNote(let id, _, _): "Edited the note of \(baseOverview?.workspaces.flatMap(\.tabs).first { $0.id == id }?.title ?? "a tab")"
        case .addNoteImage(let id, let data, _):
            "Added an image (\(data.count / 1024) KB) to the note of \(baseOverview?.workspaces.flatMap(\.tabs).first { $0.id == id }?.title ?? "a tab")"
        case .push(let id): "Pushed the branch of \(describePane(id))"
        case .commit(let id, let message, let paths):
            "Committed \(paths.count == 1 ? "1 file" : "\(paths.count) files") in \(describePane(id)): “\(message.prefix(60))”"
        default: "\(request)"
        }
    }

    // MARK: - This Mac

    /// "Jamie's MacBook Pro".
    static var macName: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    /// "Mac15,6".
    static var macModel: String? {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return nil }
        var model = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The `.local` name and the IPv4 addresses of this Mac: Wi-Fi and Ethernet first,
    /// then bridges, then VPNs (`utun`).
    static func localEndpoints(port: UInt16?) -> [PairingInvitation.Endpoint] {
        guard let port else { return [] }
        var hosts: [String] = []
        // Not ProcessInfo's host name: that can wait on DNS, on the server's queue.
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty { hosts.append("\(name).local") }
        var found: [(rank: Int, host: String)] = []
        var addresses: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&addresses) == 0, let first = addresses {
            var pointer: UnsafeMutablePointer<ifaddrs>? = first
            while let current = pointer {
                let interface = current.pointee
                let name = String(validatingCString: interface.ifa_name) ?? ""
                if let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                   (interface.ifa_flags & UInt32(IFF_UP)) != 0, (interface.ifa_flags & UInt32(IFF_LOOPBACK)) == 0,
                   let rank = ["en", "bridge", "utun"].firstIndex(where: { name.hasPrefix($0) }) {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let address = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        // Self-assigned: there's no network behind it.
                        if !address.hasPrefix("169.254.") { found.append((rank, address)) }
                    }
                }
                pointer = interface.ifa_next
            }
            freeifaddrs(first)
        }
        for rank in 0..<3 { hosts += found.filter { $0.rank == rank }.map(\.host) }
        return hosts.map { PairingInvitation.Endpoint(host: $0, port: port) }
    }
}
