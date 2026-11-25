import Foundation
import Network
import NemsRemote

/// This Mac on the relay, for phones that aren't on the same network. Registers once
/// (with the relay's registration key), then keeps a WebSocket open while remote access
/// from anywhere is on and paid for. A phone reaches the Mac by opening a tunnel; each tunnel becomes a
/// `RelayRemoteTransport` handed to `RemoteHost.accept`, so the handshake, pairing proof
/// and sealed records are exactly the same as on the local network. The relay only
/// forwards the bytes.
///
/// Relays that sell Nems Pro also want a pass from the website: proof that this Mac has a
/// place on an active plan. It lasts an hour; the link asks the website for a new one
/// every half hour with the account token the app hands over, and gives it to the relay.
/// Without one the relay turns this Mac away, so its phones can't reach it from anywhere.
///
/// Free use never touches the relay: until the website says this Mac's plan covers it,
/// nothing here registers, connects, refreshes, pushes or unpairs. Not knowing (the
/// server just started, signed out, the website never answered) counts as no.
///
/// Everything runs on the server's queue.
final class RelayHostLink: @unchecked Sendable {
    private let queue: DispatchQueue
    private let store: RemoteStore
    /// Gets the tunnels; set right after init.
    weak var host: RemoteHost?
    /// Status changed (connected, a problem): tell the app.
    var onStatusChange: (() -> Void)?

    private var socket: RelaySocket?
    private var tokens: RelayTokens?
    private var tunnels: [String: RelayRemoteTransport] = [:]
    /// Paired devices on the relay (relay ID → public key), from the welcome and peer lists.
    private var relayDevices: [String: RelayPeer] = [:]
    private var isRunning = false
    private var isRegistering = false
    private var problem: String?

    // The pass (see above).
    private var websiteURL: URL?
    /// The Nems account's token, from the app. Kept in memory only: the app sends it again
    /// when the server starts.
    private var accountToken: String?
    private var pass: String?
    private var passExpiresAt: Date?
    /// Why there's no pass, when the website said so (not on the plan, no Pro).
    private var passProblem: String?
    private var isFetchingPass = false
    private var passTimer: DispatchWorkItem?

    // The plan (see above). In memory only, like the token.
    /// The app said which website and account this is, possibly none.
    private var hasHeardFromApp = false
    /// The website said yes, and that holds until then.
    private var planCoversMacUntil: Date?
    private var isCheckingPlan = false
    /// Asked again while a check was out: its answer may predate claiming a place.
    private var needsAnotherCheck = false
    private var planTimer: DispatchWorkItem?
    private var isShutDown = false
    /// How long a yes holds while the website can't be reached, like a pass.
    static let planGrace: TimeInterval = 60 * 60
    static let planRecheck: TimeInterval = 15 * 60

    /// A pass this long before it runs out is renewed.
    static let passRenewal: TimeInterval = 30 * 60

    /// Tunnel bytes go in envelopes well under the relay's 256 KB frame limit.
    static let chunkSize = 128 * 1024
    static let clientVersion = "nems-mac/1"

    init(queue: DispatchQueue, store: RemoteStore) {
        self.queue = queue
        self.store = store
    }

    /// Network changes (Wi-Fi to Ethernet, a new network, waking from sleep): the link
    /// may be dead without knowing, and phones can't reach this Mac until it's back.
    private var pathMonitor: NWPathMonitor?
    private var lastPath: NWPath?

    private func startMonitoringPath() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        lastPath = nil
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // The first update is the network as it is now, not a change.
            defer { self.lastPath = path }
            guard let previous = self.lastPath, path.status == .satisfied, path != previous else { return }
            self.networkChanged()
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    /// Checks the link now (and tests do, to stand in for the network changing).
    func networkChanged() {
        socket?.checkConnection()
    }

    var status: RemoteRelayStatus? {
        guard let config = store.config.relay else { return nil }
        return RemoteRelayStatus(url: config.url, hostID: config.hostID, isConnected: isConnected, problem: passProblem ?? problem, hasAccount: accountToken != nil, isEntitled: isEntitled)
    }

    /// Connected, so a pairing code can include the relay.
    var isConnected: Bool { socket?.isConnected ?? false }

    /// Covered by a plan the website knows of.
    var hasPro: Bool {
        guard websiteURL != nil, accountToken != nil, let until = planCoversMacUntil else { return false }
        return until > Date()
    }

    /// May use the relay. A build without a website has no plans to check.
    var isEntitled: Bool { hasHeardFromApp && (websiteURL == nil || hasPro) }

    // MARK: - Lifecycle

    /// The one place the relay is turned on or off: wanted, set up and entitled.
    func update() {
        if !isShutDown, store.config.relay != nil, store.config.isAnywhereOn, isEntitled {
            start()
        } else if isRunning {
            stop()
        }
    }

    /// The server is going away.
    func shutDown() {
        isShutDown = true
        planTimer?.cancel()
        stop()
    }

    private func start() {
        guard !isRunning else { return }
        isRunning = true
        startMonitoringPath()
        if store.config.relay?.hostID == nil || store.config.relay?.refreshToken == nil {
            register()
        } else {
            openSocket(initial: nil)
        }
    }

    private func stop() {
        isRunning = false
        passTimer?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        socket?.stop()
        socket = nil
        // `tokens` stays: a refresh token works once, so there is only ever one holder.
        closeAllTunnels()
        onStatusChange?()
    }

    /// A new relay, a new key, or none. A different relay means registering there.
    func configure(url: URL?, registrationKey: String?) {
        stop()
        problem = nil
        if url != store.config.relay?.url { tokens = nil }
        let key = registrationKey.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if let url {
            if var config = store.config.relay, config.url == url {
                config.registrationKey = key ?? config.registrationKey
                // Not registered yet: maybe this key works.
                store.config.relay = config
            } else {
                store.config.relay = RemoteStore.RelayConfig(url: url, registrationKey: key)
            }
        } else {
            store.config.relay = nil
        }
        update()
        checkPlan()
        onStatusChange?()
    }

    // MARK: - The pass

    /// The account signed in on the Mac (nil: signed out), and the website it belongs to.
    /// Sent by the app after each account check, so it also means "check again now".
    func setAccount(websiteURL: URL?, token: String?) {
        let changed = websiteURL != self.websiteURL || token != accountToken
        hasHeardFromApp = true
        self.websiteURL = websiteURL
        accountToken = token
        if changed {
            planCoversMacUntil = nil
            pass = nil
            passExpiresAt = nil
            passProblem = nil
            socket?.pass = nil
        }
        let wasRunning = isRunning
        update()
        checkPlan()
        // Just started: that fetches a pass. Else a fresh pass is kept, and one that's
        // missing, refused before or running out is asked for now.
        guard wasRunning, isRunning else {
            onStatusChange?()
            return
        }
        if let expires = passExpiresAt, expires.timeIntervalSinceNow > Self.passRenewal { return }
        fetchPass()
    }

    /// Asks the website whether the plan covers this Mac; the relay follows the answer.
    private func checkPlan() {
        planTimer?.cancel()
        guard !isShutDown, store.config.relay != nil, let websiteURL, let token = accountToken else { return }
        guard !isCheckingPlan else {
            needsAnotherCheck = true
            return
        }
        isCheckingPlan = true
        let api = NemsAccountAPI(baseURL: websiteURL)
        Task { [weak self] in
            let result: Result<NemsAccountAPI.Me, Error>
            do {
                result = .success(try await api.me(token: token))
            } catch {
                result = .failure(error)
            }
            guard let link = self else { return }
            link.queue.async { link.checkedPlan(result, websiteURL: websiteURL, token: token) }
        }
    }

    private func checkedPlan(_ result: Result<NemsAccountAPI.Me, Error>, websiteURL: URL, token: String) {
        isCheckingPlan = false
        guard !isShutDown else { return }
        // Signed out or in as someone else meanwhile, or asked again: ask for the current answer.
        guard websiteURL == self.websiteURL, token == accountToken, !needsAnotherCheck else {
            needsAnotherCheck = false
            checkPlan()
            return
        }
        var next = Self.planRecheck
        switch result {
        case .success(let me):
            let now = Date()
            if me.plan.isActive(at: now), me.isDeviceAllowed == true {
                var until = now.addingTimeInterval(Self.planGrace)
                if me.plan.state == .trial, let ends = me.plan.trialEndsAt { until = min(until, ends) }
                planCoversMacUntil = until
                next = min(next, max(1, until.timeIntervalSince(now) + 1))
            } else {
                planCoversMacUntil = nil
            }
        case .failure(let error as NemsAccountError) where error.isSignedOut:
            planCoversMacUntil = nil
        case .failure:
            // Offline or the website is down: a yes holds until it runs out, never longer.
            next = 2 * 60
        }
        update()
        onStatusChange?()
        schedulePlanCheck(in: next)
    }

    private func schedulePlanCheck(in delay: TimeInterval) {
        planTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.update()
            self?.checkPlan()
        }
        planTimer = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// The website refused this Mac: off the relay now, not at the next check.
    private func planEnded(_ reason: String) {
        planCoversMacUntil = nil
        noPass(reason)
        update()
        schedulePlanCheck(in: Self.planRecheck)
    }

    private func fetchPass() {
        passTimer?.cancel()
        guard isRunning else { return }
        guard let websiteURL, let token = accountToken, let hostID = store.config.relay?.hostID else {
            if accountToken == nil { passProblem = nil }
            return
        }
        guard !isFetchingPass else { return }
        isFetchingPass = true
        let api = NemsAccountAPI(baseURL: websiteURL)
        Task { [weak self] in
            let result: Result<NemsAccountAPI.RelayPass, Error>
            do {
                result = .success(try await api.relayPass(relayHostID: hostID, token: token))
            } catch {
                result = .failure(error)
            }
            guard let link = self else { return }
            link.queue.async { link.fetched(result, token: token, hostID: hostID) }
        }
    }

    private func fetched(_ result: Result<NemsAccountAPI.RelayPass, Error>, token: String, hostID: String) {
        isFetchingPass = false
        guard isRunning else { return }
        // Signed out or registered again meanwhile: that answer is stale.
        guard token == accountToken, hostID == store.config.relay?.hostID else {
            fetchPass()
            return
        }
        switch result {
        case .success(.issued(let newPass, let expiresAt)):
            pass = newPass
            passExpiresAt = expiresAt
            passProblem = nil
            socket?.pass = newPass
            if socket?.isConnected == true {
                sendPassToRelay(newPass)
            } else {
                // Turned away for lack of a pass: try now.
                socket?.reconnectNow()
            }
            schedulePassFetch(in: max(60, expiresAt.timeIntervalSinceNow - Self.passRenewal))
        case .success(.proRequired):
            planEnded("Nems Pro isn't active for this account.")
        case .success(.macNotOnPlan):
            planEnded("This Mac isn't on your Nems Pro plan.")
        case .success(.notAMac), .success(.unavailable):
            // Nothing this Mac can fix; the relay may not need a pass at all.
            pass = nil
            passProblem = nil
            schedulePassFetch(in: 30 * 60)
        case .failure(let error as NemsAccountError) where error.isSignedOut:
            // The app finds out at its next check and sends nil.
            planEnded("Sign in again to use this Mac from anywhere.")
        case .failure:
            // Offline or the website is down: the pass in hand still counts until it runs out.
            schedulePassFetch(in: 2 * 60)
        }
        onStatusChange?()
    }

    private func noPass(_ reason: String?) {
        pass = nil
        passExpiresAt = nil
        passProblem = reason
        socket?.pass = nil
        // The app sends the account again after a plan change; this is the fallback.
        schedulePassFetch(in: 15 * 60)
    }

    private func schedulePassFetch(in delay: TimeInterval) {
        passTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.fetchPass() }
        passTimer = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// The connection outlives the pass it was opened with: the relay gets each new one.
    private func sendPassToRelay(_ pass: String) {
        guard let config = store.config.relay, let tokens else { return }
        let api = RelayAPI(baseURL: config.url)
        Task {
            do {
                try await api.setHostPass(pass, accessToken: try await tokens.accessToken())
            } catch let error as RelayAPIError where error.status == 404 {
                // A relay that doesn't know passes doesn't need them.
            } catch {
                // Not fatal: the relay asks again by turning the Mac away when the old
                // one runs out, and the next connection carries the new pass.
            }
        }
    }

    // MARK: - Registering

    private func register() {
        guard let config = store.config.relay, !isRegistering else { return }
        isRegistering = true
        problem = "Setting up access from anywhere…"
        onStatusChange?()
        let api = RelayAPI(baseURL: config.url)
        let key = store.identity.publicKey
        let name = RemoteHost.macName
        let registrationKey = config.registrationKey
        Task { [weak self] in
            let result: Result<RelayAPI.Registration, Error>
            do {
                result = .success(try await api.registerHost(publicKey: key, name: name, platform: "macos", registrationKey: registrationKey))
            } catch {
                result = .failure(error)
            }
            guard let link = self else { return }
            link.queue.async { link.registered(result, url: config.url) }
        }
    }

    private func registered(_ result: Result<RelayAPI.Registration, Error>, url: URL) {
        isRegistering = false
        guard isRunning, store.config.relay?.url == url else { return }
        switch result {
        case .success(let registration):
            store.config.relay?.hostID = registration.hostID
            store.config.relay?.refreshToken = registration.tokens.refreshToken
            store.config.relay?.devices = [:]
            problem = nil
            // A pass names this host id, so a new registration needs a new pass.
            pass = nil
            passExpiresAt = nil
            fetchPass()
            openSocket(initial: registration.tokens)
        case .failure(let error as RelayAPIError) where error.status == 403:
            problem = "Access from anywhere isn't available in this build."
            onStatusChange?()
        case .failure(let error):
            problem = "Can't set up access from anywhere: \(error.localizedDescription)"
            onStatusChange?()
            queue.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self, self.isRunning, self.socket == nil else { return }
                self.register()
            }
        }
    }

    // MARK: - The socket

    private func openSocket(initial: RelayAPI.Tokens?) {
        guard isRunning, let config = store.config.relay, let refresh = config.refreshToken else { return }
        let tokens = (initial == nil ? self.tokens : nil) ?? RelayTokens(
            api: RelayAPI(baseURL: config.url),
            refreshToken: refresh,
            accessToken: initial?.accessToken,
            expiresAt: initial?.accessExpiresAt,
            onRotate: { [weak self] token in
                guard let link = self else { return }
                link.queue.async {
                    guard link.store.config.relay?.url == config.url else { return }
                    link.store.config.relay?.refreshToken = token
                }
            }
        )
        let socket = RelaySocket(baseURL: config.url, role: .host, tokens: tokens, clientVersion: Self.clientVersion, queue: queue) { [weak self] event in
            self?.handle(event)
        }
        self.tokens = tokens
        self.socket = socket
        socket.pass = pass
        socket.start()
        if pass == nil { fetchPass() }
    }

    private func handle(_ event: RelaySocket.Event) {
        switch event {
        case .connected(let welcome):
            problem = nil
            relayDevices = Self.devices(in: welcome.peers)
            unpairRemovedDevices()
            onStatusChange?()
        case .disconnected(let reason):
            closeAllTunnels()
            problem = isRunning ? reason : nil
            onStatusChange?()
        case .signedOut:
            // The relay forgot us (or our refresh token leaked and was used twice).
            // Register again; phones have to scan a new code to use the relay.
            closeAllTunnels()
            socket = nil
            tokens = nil
            store.config.relay?.hostID = nil
            store.config.relay?.refreshToken = nil
            store.config.relay?.devices = nil
            if isRunning { register() }
        case .passRefused:
            closeAllTunnels()
            // Most likely the pass ran out: get a new one, which reconnects.
            pass = nil
            passExpiresAt = nil
            socket?.pass = nil
            if accountToken == nil { passProblem = "Sign in to Nems Pro to use this Mac from anywhere." }
            fetchPass()
            onStatusChange?()
        case .envelope(let envelope):
            route(envelope)
        }
    }

    private func route(_ envelope: RelayEnvelope) {
        switch envelope.knownKind {
        case .tunnelOpen:
            // A device's new tunnel replaces its old one.
            tunnels[envelope.from]?.closedByPeer()
            let transport = RelayRemoteTransport(link: self, deviceID: envelope.from, tunnel: envelope.tunnel)
            tunnels[envelope.from] = transport
            host?.accept(transport)
        case .tunnelData:
            if let transport = tunnels[envelope.from], transport.tunnel == envelope.tunnel {
                transport.deliver(envelope.payload)
            } else {
                // Left over from a tunnel that's gone: tell the device.
                socket?.send(RelayEnvelope(kind: .tunnelClose, to: envelope.from, tunnel: envelope.tunnel))
            }
        case .tunnelClose:
            if let transport = tunnels[envelope.from], transport.tunnel == envelope.tunnel { transport.closedByPeer() }
        case .presence:
            if let presence = try? RelayPresence(decoding: envelope.payload), !presence.isOnline {
                tunnels[presence.id]?.closedByPeer()
            }
        case .peers:
            if let list = try? RelayPeerList(decoding: envelope.payload) {
                relayDevices = Self.devices(in: list.peers)
                let paired = Set(list.peers.map(\.id))
                for (id, transport) in tunnels where !paired.contains(id) { transport.closedByPeer() }
            }
        case .error:
            // Our bytes for a device that left or was unpaired.
            if let error = try? RelayError(decoding: envelope.payload), error.code == .peerOffline || error.code == .notPaired {
                tunnels[error.refTo]?.closedByPeer()
            }
        default:
            break
        }
    }

    // MARK: - Tunnels

    fileprivate func send(_ bytes: Data, for transport: RelayRemoteTransport, sent: (@Sendable () -> Void)?) {
        guard let socket, socket.isConnected, tunnels[transport.deviceID] === transport else {
            sent?()
            return
        }
        var offset = 0
        repeat {
            let end = min(offset + Self.chunkSize, bytes.count)
            let chunk = bytes.subdata(in: offset..<end)
            offset = end
            let isLast = offset >= bytes.count
            let envelope = RelayEnvelope(kind: .tunnelData, to: transport.deviceID, tunnel: transport.tunnel, payload: chunk)
            if !socket.send(envelope, sent: isLast ? sent : nil) {
                if isLast { sent?() }
                return
            }
        } while offset < bytes.count
    }

    fileprivate func closing(_ transport: RelayRemoteTransport, tellPeer: Bool) {
        guard tunnels[transport.deviceID] === transport else { return }
        tunnels.removeValue(forKey: transport.deviceID)
        if tellPeer {
            socket?.send(RelayEnvelope(kind: .tunnelClose, to: transport.deviceID, tunnel: transport.tunnel))
        }
    }

    private func closeAllTunnels() {
        for transport in tunnels.values { transport.closedByPeer() }
        tunnels.removeAll()
    }

    // MARK: - Push

    /// Alerts a paired device through the relay and Apple, sealed so only it can read
    /// the text. Dropped when the relay isn't connected or doesn't know the device (it
    /// was paired on the local network only).
    func push(_ alert: PushAlert, to device: RemoteDevice) {
        guard let socket, socket.isConnected else {
            RemoteHost.logPush("not sent to \(device.name): not connected to the relay")
            return
        }
        let entries = relayDevices.values.filter { $0.publicKey == device.publicKey }
        guard let target = Self.newest(of: entries, tunnels: Set(tunnels.keys)) else {
            RemoteHost.logPush("not sent to \(device.name): the relay doesn't list it (\(relayDevices.count) device(s) listed)")
            return
        }
        guard let sealed = try? PushSeal.seal(alert, mac: store.identity, devicePublicKey: device.publicKey) else { return }
        RemoteHost.logPush("sent to \(device.name) through the relay" + (entries.count > 1 ? " (newest of its \(entries.count) relay entries)" : ""))
        let category: RelayPush.Category = switch alert.category {
        case .needsYou: .needsYou
        case .done: .done
        case .macRestarted: .hostRestarted
        }
        let push = RelayPush(sealed: sealed, category: category, collapseID: alert.paneID ?? "mac")
        socket.send(RelayEnvelope(kind: .push, to: target.id, payload: push.encoded()))
    }

    /// The lock-screen Live Activity's counts, for a paired device: unsealed (a Live
    /// Activity can't open a sealed push), so only counts and agent names. Returns whether
    /// it went to the relay.
    @discardableResult
    func pushActivity(_ state: RemoteActivityState, attributes: RemoteActivityAttributes, to device: RemoteDevice, urgent: Bool) -> Bool {
        guard let socket, socket.isConnected,
              let target = Self.newest(of: relayDevices.values.filter { $0.publicKey == device.publicKey }, tunnels: Set(tunnels.keys)),
              let contentState = try? JSONEncoder().encode(state),
              let attributesData = try? JSONEncoder().encode(attributes) else { return false }
        let message = RelayLiveActivity(contentState: contentState, attributes: attributesData, urgent: urgent)
        socket.send(RelayEnvelope(kind: .liveActivity, to: target.id, payload: message.encoded()))
        return true
    }

    /// One device can be on the relay more than once: pairing again without its old
    /// relay login adds an entry with the same key, and the old one keeps its push token.
    /// Alerting each would show the alert twice, so only the entry in use gets it: the
    /// one connected through now, else online, else the one seen last.
    static func newest(of entries: [RelayPeer], tunnels: Set<String>) -> RelayPeer? {
        entries.max { a, b in
            let rank = { (peer: RelayPeer) in (tunnels.contains(peer.id) ? 2 : 0) + (peer.isOnline ? 1 : 0) }
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            return (a.lastSeen ?? .distantPast, a.id) < (b.lastSeen ?? .distantPast, b.id)
        }
    }

    private static func devices(in peers: [RelayPeer]) -> [String: RelayPeer] {
        var devices: [String: RelayPeer] = [:]
        for peer in peers where peer.role == .device && !peer.publicKey.isEmpty { devices[peer.id] = peer }
        return devices
    }

    // MARK: - Pairing and devices

    /// A one-time code for the QR code, or nil (not connected, or no answer within a
    /// few seconds: the code then works on the local network only).
    func makePairingCode(_ completion: @escaping (RelayAPI.PairingCode?) -> Void) {
        guard let tokens, let config = store.config.relay, isConnected else {
            completion(nil)
            return
        }
        let request = PairingCodeRequest(completion)
        let api = RelayAPI(baseURL: config.url)
        let queue = queue
        Task {
            let code = try? await api.createPairingCode(accessToken: try await tokens.accessToken())
            queue.async { request.finish(code) }
        }
        queue.asyncAfter(deadline: .now() + 5) { request.finish(nil) }
    }

    /// A device that came through the relay proved who it is.
    func admitted(_ transport: RelayRemoteTransport, as deviceID: UUID) {
        guard store.config.relay != nil else { return }
        var devices = store.config.relay?.devices ?? [:]
        guard devices[transport.deviceID] != deviceID else { return }
        devices[transport.deviceID] = deviceID
        store.config.relay?.devices = devices
    }

    /// Devices removed on the Mac are removed on the relay too: now when it's connected,
    /// else the next time it is (a free Mac doesn't contact the relay to say so).
    func unpairRemovedDevices() {
        guard isConnected, let config = store.config.relay, let tokens else { return }
        let paired = Set(store.devices.map(\.id))
        let removed = (config.devices ?? [:]).filter { !paired.contains($0.value) }
        guard !removed.isEmpty else { return }
        let api = RelayAPI(baseURL: config.url)
        Task { [weak self] in
            guard let token = try? await tokens.accessToken() else { return }
            var done: [String: UUID] = [:]
            for (id, device) in removed {
                do {
                    try await api.deletePairing(peerID: id, accessToken: token)
                    done[id] = device
                } catch let error as RelayAPIError where error.status == 404 {
                    done[id] = device
                } catch {
                    // Tried again when the relay next connects.
                }
            }
            guard let link = self, !done.isEmpty else { return }
            link.queue.async { [done] in
                guard link.store.config.relay?.url == config.url, var devices = link.store.config.relay?.devices else { return }
                for (id, device) in done where devices[id] == device { devices[id] = nil }
                link.store.config.relay?.devices = devices
            }
        }
    }
}

/// Answers once: with the code, or with nil when it takes too long. Used on the
/// server's queue only.
private final class PairingCodeRequest: @unchecked Sendable {
    private var completion: ((RelayAPI.PairingCode?) -> Void)?

    init(_ completion: @escaping (RelayAPI.PairingCode?) -> Void) {
        self.completion = completion
    }

    func finish(_ code: RelayAPI.PairingCode?) {
        guard let completion else { return }
        self.completion = nil
        completion(code)
    }
}

/// One phone's tunnel through the relay, as a byte stream for `RemoteHost`.
final class RelayRemoteTransport: RemoteTransport, @unchecked Sendable {
    /// The device's id on the relay.
    let deviceID: String
    let tunnel: UInt64
    private weak var link: RelayHostLink?
    private var handler: (@Sendable (RemoteTransportEvent) -> Void)?
    /// Bytes that came before `start`.
    private var early: [Data] = []
    private var isClosed = false

    init(link: RelayHostLink, deviceID: String, tunnel: UInt64) {
        self.link = link
        self.deviceID = deviceID
        self.tunnel = tunnel
    }

    func start(queue: DispatchQueue, handler: @escaping @Sendable (RemoteTransportEvent) -> Void) {
        self.handler = handler
        for data in early { handler(.received(data)) }
        early.removeAll()
    }

    func send(_ bytes: Data, sent: (@Sendable () -> Void)?) {
        guard !isClosed, let link else {
            sent?()
            return
        }
        link.send(bytes, for: self, sent: sent)
    }

    /// Our side ends it: the device hears about it.
    func close() {
        guard !isClosed else { return }
        link?.closing(self, tellPeer: true)
        finish()
    }

    fileprivate func deliver(_ data: Data) {
        guard !isClosed else { return }
        if let handler { handler(.received(data)) } else { early.append(data) }
    }

    /// The device ended it, left, or the relay connection dropped.
    fileprivate func closedByPeer() {
        guard !isClosed else { return }
        link?.closing(self, tellPeer: false)
        finish()
    }

    private func finish() {
        isClosed = true
        let handler = handler
        self.handler = nil
        handler?(.closed)
    }
}
