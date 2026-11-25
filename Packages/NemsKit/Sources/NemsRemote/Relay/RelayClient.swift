import Foundation

// MARK: - HTTP API

/// The relay's JSON API: registering a host, tokens, pairing codes.
public struct RelayAPI: Sendable {
    public let baseURL: URL

    public init(baseURL: URL) {
        self.baseURL = baseURL
    }

    public struct Tokens: Sendable, Equatable {
        public var accessToken: String
        public var accessExpiresAt: Date
        public var refreshToken: String
    }

    public struct Registration: Sendable {
        public var hostID: String
        public var tokens: Tokens
    }

    public struct PairingCode: Sendable {
        public var code: String
        public var expiresAt: Date
    }

    public struct Claim: Sendable {
        public var deviceID: String
        public var hostID: String
        public var hostName: String
        /// Only for a device that wasn't registered before.
        public var tokens: Tokens?
    }

    /// Registers this computer as a host. `registrationKey` is the relay's
    /// REGISTRATION_KEY, when it has one.
    public func registerHost(publicKey: Data, name: String, platform: String, registrationKey: String?) async throws -> Registration {
        var headers: [String: String] = [:]
        if let registrationKey, !registrationKey.isEmpty { headers["X-Registration-Key"] = registrationKey }
        let json = try await call("POST", "v1/hosts", body: [
            "public_key": publicKey.base64EncodedString(), "name": name, "platform": platform,
        ], headers: headers)
        return Registration(hostID: try json.string("host_id"), tokens: try Tokens(json))
    }

    public func refresh(_ refreshToken: String) async throws -> Tokens {
        try Tokens(try await call("POST", "v1/auth/refresh", body: ["refresh_token": refreshToken]))
    }

    public func createPairingCode(accessToken: String) async throws -> PairingCode {
        let json = try await call("POST", "v1/pairings", token: accessToken)
        return PairingCode(code: try json.string("code"), expiresAt: try json.date("expires_at"))
    }

    /// Pairs this device with the host that made `code`. A device that's already
    /// registered passes its access token and keeps its identity.
    public func claim(code: String, publicKey: Data, name: String, platform: String, accessToken: String?) async throws -> Claim {
        let path = "v1/pairings/\(code.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? code)/claim"
        let body: [String: String] = accessToken == nil
            ? ["public_key": publicKey.base64EncodedString(), "name": name, "platform": platform]
            : [:]
        let json = try await call("POST", path, body: body, token: accessToken)
        let host = json["host"] as? [String: Any] ?? [:]
        return Claim(
            deviceID: try json.string("device_id"),
            hostID: host["id"] as? String ?? "",
            hostName: host["name"] as? String ?? "",
            tokens: json["access_token"] == nil ? nil : try Tokens(json)
        )
    }

    /// A host's new pass, before the one it connected with runs out. A relay that
    /// requires passes disconnects a host whose pass expired.
    public func setHostPass(_ pass: String, accessToken: String) async throws {
        _ = try await call("PUT", "v1/hosts/pass", body: ["pass": pass], token: accessToken)
    }

    /// Unpairs from either side: a host removing a device, or a device removing a host.
    public func deletePairing(peerID: String, accessToken: String) async throws {
        _ = try await call("DELETE", "v1/pairings/\(peerID)", token: accessToken)
    }

    /// Where Apple's push service sends this device's alerts: development builds get
    /// sandbox tokens, TestFlight and App Store builds production ones.
    public enum PushEnvironment: String, Sendable {
        case sandbox, production
    }

    /// Stores the device's APNs token (hex) so its hosts can alert it; empty turns alerts off.
    public func setPushToken(deviceID: String, token: String, environment: PushEnvironment, accessToken: String) async throws {
        _ = try await call("PUT", "v1/devices/\(deviceID)/push-token", body: ["apns_token": token, "environment": environment.rawValue], token: accessToken)
    }

    /// The device's Live Activity push-to-start token (hex), so its hosts can start the lock
    /// screen's activity when something needs it; empty clears it.
    public func setActivityStartToken(deviceID: String, token: String, environment: PushEnvironment, accessToken: String) async throws {
        _ = try await call("PUT", "v1/devices/\(deviceID)/activity-start-token", body: ["token": token, "environment": environment.rawValue], token: accessToken)
    }

    /// The push token of the Live Activity showing `hostID`'s agents, so that host can update it.
    public func setLiveActivityToken(deviceID: String, hostID: String, token: String, environment: PushEnvironment, accessToken: String) async throws {
        _ = try await call("PUT", "v1/devices/\(deviceID)/live-activities/\(hostID)", body: ["token": token, "environment": environment.rawValue], token: accessToken)
    }

    /// That Live Activity ended: the host stops updating it.
    public func removeLiveActivityToken(deviceID: String, hostID: String, accessToken: String) async throws {
        _ = try await call("DELETE", "v1/devices/\(deviceID)/live-activities/\(hostID)", token: accessToken)
    }

    private func call(_ method: String, _ path: String, body: [String: String]? = nil, token: String? = nil, headers: [String: String] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.timeoutInterval = 20
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            throw RelayAPIError(status: status, code: json["error"] as? String ?? "", message: json["message"] as? String ?? "")
        }
        return json
    }
}

public struct RelayAPIError: LocalizedError, Sendable, Equatable {
    public var status: Int
    /// The relay's error code, such as `unauthenticated` or `already_claimed`.
    public var code: String
    public var message: String

    /// The credentials are gone for good (revoked, or the refresh token was used twice).
    public var isSignedOut: Bool { status == 401 }

    public var errorDescription: String? {
        message.isEmpty ? "The relay answered \(status)." : message
    }
}

extension RelayAPI.Tokens {
    init(_ json: [String: Any]) throws {
        accessToken = try json.string("access_token")
        accessExpiresAt = try json.date("access_expires_at")
        refreshToken = try json.string("refresh_token")
    }
}

private extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) throws -> String {
        guard let value = self[key] as? String, !value.isEmpty else {
            throw RelayAPIError(status: 0, code: "bad_response", message: "The relay's answer is missing \(key).")
        }
        return value
    }

    /// Go writes RFC 3339 with up to nine fractional digits, more than
    /// ISO8601DateFormatter reads; the fraction doesn't matter here.
    func date(_ key: String) throws -> Date {
        var text = try string(key)
        if let dot = text.firstIndex(of: "."), let end = text[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            text.removeSubrange(dot..<end)
        }
        guard let date = ISO8601DateFormatter().date(from: text) else {
            throw RelayAPIError(status: 0, code: "bad_response", message: "The relay sent a date this app can't read.")
        }
        return date
    }
}

// MARK: - Tokens

/// The access token for one host or device, refreshed when it's about to expire.
/// Refresh tokens rotate on every use. The relay takes one again only until its
/// replacement is used (the answer may have got lost), so there's one holder per
/// sign-in and refreshes never overlap: everyone waits for the one in flight.
public actor RelayTokens {
    public let api: RelayAPI
    private var refreshToken: String
    private var accessToken: String?
    private var expiresAt = Date.distantPast
    private var refreshing: Task<RelayAPI.Tokens, Error>?
    /// Called with every new refresh token; save it, or the next start can't sign in.
    private let onRotate: @Sendable (String) -> Void
    private let keepAwake: KeepAwake?

    /// Asks the system to keep the app running; call what it returns when done.
    public typealias KeepAwake = @Sendable () async -> @Sendable () -> Void

    /// `keepAwake` is held from before each refresh is sent until its token is saved.
    public init(api: RelayAPI, refreshToken: String, accessToken: String? = nil, expiresAt: Date? = nil, keepAwake: KeepAwake? = nil, onRotate: @escaping @Sendable (String) -> Void) {
        self.api = api
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiresAt = expiresAt ?? .distantPast
        self.keepAwake = keepAwake
        self.onRotate = onRotate
    }

    public func accessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let accessToken, expiresAt.timeIntervalSinceNow > 60 { return accessToken }
        if let refreshing { return try await refreshing.value.accessToken }
        let current = refreshToken
        // All of it in the task, so the new token is saved before any caller goes on
        // and before the app may be suspended.
        let task = Task {
            let letSleep = await keepAwake?()
            defer {
                refreshing = nil
                letSleep?()
            }
            let tokens = try await api.refresh(current)
            accessToken = tokens.accessToken
            refreshToken = tokens.refreshToken
            expiresAt = tokens.accessExpiresAt
            onRotate(tokens.refreshToken)
            return tokens
        }
        refreshing = task
        return try await task.value.accessToken
    }
}

// MARK: - WebSocket

/// One long-lived WebSocket to the relay, for a host or a device: says hello with the
/// access token, keeps the heartbeat, and reconnects with backoff (0.5 s doubling to
/// 30 s, with jitter) until stopped. Everything runs on `queue`, and so does `handler`.
public final class RelaySocket: @unchecked Sendable {
    public enum Event: Sendable {
        /// Connected and authenticated; the peers paired with us and who is online.
        case connected(RelayWelcome)
        /// Anything after the welcome except pongs.
        case envelope(RelayEnvelope)
        case disconnected(reason: String)
        /// The relay won't take these credentials any more (revoked, signed out). The
        /// socket has stopped; sign in or register again.
        case signedOut
        /// A host without a valid pass (no Nems Pro place for this Mac, or it ran out).
        /// The socket tries again later on its own, or at `reconnectNow()` with a new pass.
        case passRefused(reason: String)
    }

    public let baseURL: URL
    public let role: RelayRole
    private let queue: DispatchQueue
    private let tokens: RelayTokens
    private let clientVersion: String
    private let handler: (Event) -> Void
    private let session = URLSession(configuration: .ephemeral)

    private var task: URLSessionWebSocketTask?
    private var isRunning = false
    /// Bumped for every attempt; callbacks from older ones are ignored.
    private var generation = 0
    private var failures = 0
    private var rejectedTokens = 0
    private var heartbeat: DispatchSourceTimer?
    private var lastReceived = Date()
    private var retry: DispatchWorkItem?
    public private(set) var welcome: RelayWelcome?
    /// Sent in the hello (hosts). Set on `queue`; a new one is used at the next connection.
    public var pass: String?

    public var isConnected: Bool { welcome != nil }

    public init(baseURL: URL, role: RelayRole, tokens: RelayTokens, clientVersion: String, queue: DispatchQueue, handler: @escaping (Event) -> Void) {
        self.baseURL = baseURL
        self.role = role
        self.tokens = tokens
        self.clientVersion = clientVersion
        self.queue = queue
        self.handler = handler
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        failures = 0
        connect(forceRefresh: false)
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        tearDown(reason: "Stopped", notify: true)
    }

    /// Now instead of waiting for the next try (the network came back, the app is in front).
    public func reconnectNow() {
        guard isRunning, welcome == nil else { return }
        failures = 0
        connect(forceRefresh: false)
    }

    /// The network changed, the Mac woke or the app came to the front: a connection that
    /// looks fine may be dead (its network went away without a word, and nothing would
    /// notice for half a minute). Asks the relay, and connects again at once when it
    /// doesn't answer within `timeout`. Not connected: tries now.
    public func checkConnection(timeout: TimeInterval = 3) {
        guard isRunning else { return }
        guard welcome != nil else {
            reconnectNow()
            return
        }
        probe(timeout: timeout, reason: "No answer from the relay after the network changed")
    }

    /// A ping, and the connection given up when nothing at all comes back in `timeout`
    /// (anything counts: on a slow link a pong may queue behind other data).
    private func probe(timeout: TimeInterval, reason: String) {
        let attempt = generation
        let sentAt = Date()
        send(RelayEnvelope(kind: .ping))
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, attempt == self.generation, self.welcome != nil, self.lastReceived < sentAt else { return }
            self.failures = 0
            self.lost(reason, retryAfter: 0)
        }
    }

    /// How long a heartbeat's ping may go unanswered before the connection counts as dead.
    static let pingTimeout: TimeInterval = 10

    /// Queues an envelope; false when not connected. `sent` runs on the queue once it left.
    @discardableResult
    public func send(_ envelope: RelayEnvelope, sent: (@Sendable () -> Void)? = nil) -> Bool {
        guard let task, welcome != nil else { return false }
        let attempt = generation
        task.send(.data(envelope.encoded())) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                if let error, attempt == self.generation { self.lost("Send failed: \(error.localizedDescription)") }
                sent?()
            }
        }
        return true
    }

    // MARK: Connecting

    private var socketURL: URL {
        var components = URLComponents(url: baseURL.appending(path: role.path), resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        return components.url!
    }

    private func connect(forceRefresh: Bool) {
        retry?.cancel()
        tearDown(reason: "Reconnecting", notify: false)
        generation += 1
        let attempt = generation
        let tokens = tokens
        Task { [weak self] in
            let result: Result<String, Error>
            do {
                result = .success(try await tokens.accessToken(forceRefresh: forceRefresh))
            } catch {
                result = .failure(error)
            }
            guard let socket = self else { return }
            socket.queue.async { socket.tokenReady(result, attempt: attempt) }
        }
    }

    private func tokenReady(_ result: Result<String, Error>, attempt: Int) {
        guard attempt == generation else { return }
        switch result {
        case .success(let token):
            open(token: token, attempt: attempt)
        case .failure(let error as RelayAPIError) where error.isSignedOut:
            signedOut(attempt: attempt)
        case .failure(let error):
            handler(.disconnected(reason: "Can't reach the relay: \(error.localizedDescription)"))
            scheduleRetry()
        }
    }

    private func open(token: String, attempt: Int) {
        guard isRunning, attempt == generation else { return }
        let task = session.webSocketTask(with: socketURL)
        task.maximumMessageSize = 512 * 1024
        self.task = task
        task.resume()
        var hello = RelayEnvelope(kind: .hello, payload: RelayHello(token: token, clientVersion: clientVersion, pass: pass).encoded())
        hello.version = RelayEnvelope.protocolVersion
        task.send(.data(hello.encoded())) { _ in }
        lastReceived = Date()
        receive(attempt: attempt)
        // No welcome in time: try again.
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, attempt == self.generation, self.welcome == nil, self.task != nil else { return }
            self.lost("The relay didn't answer")
        }
    }

    private func receive(attempt: Int) {
        task?.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard attempt == self.generation else { return }
                switch result {
                case .success(.data(let data)):
                    self.received(data)
                    if attempt == self.generation { self.receive(attempt: attempt) }
                case .success:
                    self.receive(attempt: attempt)
                case .failure(let error):
                    self.lost(error.localizedDescription)
                }
            }
        }
    }

    private func received(_ data: Data) {
        lastReceived = Date()
        guard let envelope = try? RelayEnvelope(decoding: data) else { return }
        let kind = envelope.knownKind
        if welcome == nil {
            switch kind {
            case .welcome:
                guard let welcome = try? RelayWelcome(decoding: envelope.payload) else {
                    lost("Unreadable welcome")
                    return
                }
                self.welcome = welcome
                failures = 0
                rejectedTokens = 0
                startHeartbeat(every: welcome.heartbeatInterval)
                handler(.connected(welcome))
            case .error:
                let error = try? RelayError(decoding: envelope.payload)
                if error?.code == .unauthenticated {
                    // Most likely an expired access token: once with a fresh one.
                    rejectedTokens += 1
                    if rejectedTokens >= 3 {
                        signedOut(attempt: generation)
                    } else {
                        tearDown(reason: "Signing in again", notify: false)
                        connect(forceRefresh: true)
                    }
                    return
                }
                if error?.code == .subscriptionRequired {
                    refusedPass(error?.message ?? "")
                    return
                }
                lost(error.map { "Relay: \($0.message)" } ?? "Refused by the relay")
            default:
                lost("Unexpected first message")
            }
            return
        }
        switch kind {
        case .pong:
            return
        case .error:
            guard let error = try? RelayError(decoding: envelope.payload) else { return }
            switch error.code {
            case .serverRestart:
                // The relay is being updated: back in a moment, spread out.
                lost("The relay is restarting", retryAfter: max(0.2, error.retryAfter))
                return
            case .revoked:
                signedOut(attempt: generation)
                return
            case .sessionReplaced:
                lost("Connected again from somewhere else", retryAfter: 30)
                return
            case .subscriptionRequired:
                refusedPass(error.message)
                return
            default:
                handler(.envelope(envelope))
            }
        default:
            handler(.envelope(envelope))
        }
    }

    private func startHeartbeat(every interval: TimeInterval) {
        heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.welcome != nil else { return }
            // A dead connection is noticed within a beat and the ping's timeout, not
            // three beats: the phone or Mac moved networks, and should be back soon.
            self.probe(timeout: Self.pingTimeout, reason: "No answer from the relay")
        }
        heartbeat = timer
        timer.resume()
    }

    // MARK: Losing it

    private func lost(_ reason: String, retryAfter: TimeInterval? = nil) {
        tearDown(reason: reason, notify: true)
        scheduleRetry(after: retryAfter)
    }

    /// Not a network problem: trying again soon wouldn't help. Once in a while anyway,
    /// and right away when the owner has a new pass (`reconnectNow()`).
    private func refusedPass(_ reason: String) {
        tearDown(reason: "Nems Pro isn't active for this Mac", notify: true)
        scheduleRetry(after: Self.passRetry)
        handler(.passRefused(reason: reason))
    }

    static let passRetry: TimeInterval = 10 * 60

    private func signedOut(attempt: Int) {
        guard attempt == generation else { return }
        isRunning = false
        tearDown(reason: "Signed out", notify: true)
        handler(.signedOut)
    }

    private func tearDown(reason: String, notify: Bool) {
        generation += 1
        heartbeat?.cancel()
        heartbeat = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        let wasConnected = welcome != nil
        welcome = nil
        if notify, wasConnected { handler(.disconnected(reason: reason)) }
    }

    private func scheduleRetry(after delay: TimeInterval? = nil) {
        guard isRunning else { return }
        failures += 1
        let backoff = min(30, 0.5 * pow(2, Double(min(failures - 1, 6))))
        let wait = delay ?? (backoff / 2 + Double.random(in: 0...(backoff / 2)))
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.connect(forceRefresh: false)
        }
        retry?.cancel()
        retry = item
        queue.asyncAfter(deadline: .now() + wait, execute: item)
    }
}
