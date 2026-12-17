import Foundation
import Darwin
import GhosttyTerminal
import NemsProtocol
import os

/// The app's connection to the background server.
///
/// Starts the server when it is not running, reconnects when it goes away, and moves
/// terminal bytes between the socket and each pane's `InMemoryTerminalSession` without
/// touching the main thread. Control messages are handed to `onMessage` on the main actor.
nonisolated final class ServerClient: @unchecked Sendable {
    static let shared = ServerClient()

    private let queue = DispatchQueue(label: "dev.nems.client", qos: .userInteractive)
    private let lock = NSLock()
    private let logger = Logger(subsystem: "dev.nems", category: "client")

    // Guarded by `lock`.
    private var connection: FrameConnection?
    private var sinks: [UUID: InMemoryTerminalSession] = [:]
    private var broadcastTargets: [UUID: [UUID]] = [:]
    private var tapped: Set<UUID> = []
    /// Sessions just attached: their next data is the replay of output from before.
    private var replaying: Set<UUID> = []

    // Confined to `queue`.
    private var isStarted = false
    private var connectAttempts = 0
    private var serverWatcher: DispatchSourceProcess?

    /// Called on the main actor for every control message from the server.
    var onMessage: (@MainActor @Sendable (ServerMessage) -> Void)?
    /// Output of a pane in `setTapped`, on the connection's queue, without the replay
    /// that comes on attaching. Set once, before start.
    var onTappedOutput: (@Sendable (UUID, Data) -> Void)?
    /// A tapped pane attached: commands reported right after are from before. On the
    /// connection's queue.
    var onTappedAttach: (@Sendable (UUID) -> Void)?
    /// Answers to task calls, on the connection's queue, so they never wait for the main
    /// thread. Set once, before start.
    var onTasksResponse: (@Sendable (TasksResponse) -> Void)?
    /// Called on the main actor when the connection comes up or goes down.
    var onConnectionChange: (@MainActor @Sendable (Bool) -> Void)?

    func start() {
        queue.async { [self] in
            guard !isStarted else { return }
            isStarted = true
            connect()
        }
    }

    // MARK: - Routing

    /// Output for `id` is fed straight into `session`.
    func register(_ session: InMemoryTerminalSession, for id: UUID) {
        lock.withLock { sinks[id] = session }
    }

    func unregister(_ id: UUID) {
        lock.withLock { _ = sinks.removeValue(forKey: id) }
    }

    /// Output of these panes is also handed to `onTappedOutput` (on the connection's
    /// queue): hidden panes, whose new lines are counted.
    func setTapped(_ ids: Set<UUID>) {
        lock.withLock { tapped = ids }
    }

    /// While a tab broadcasts, input typed in any of its panes goes to all of them.
    func setBroadcastGroups(_ groups: [[UUID]]) {
        var targets: [UUID: [UUID]] = [:]
        for group in groups {
            for id in group { targets[id] = group }
        }
        lock.withLock { broadcastTargets = targets }
    }

    // MARK: - Sending

    func send(_ message: ClientMessage) {
        lock.withLock { connection }?.send(message)
    }

    /// Input for one session only, never broadcast (e.g. a command Nems restarts).
    func write(_ bytes: Data, to id: UUID) {
        lock.withLock { connection }?.send(Frame.data(session: id, bytes: bytes))
    }

    /// Keystrokes and pastes from a pane.
    func sendInput(from id: UUID, _ bytes: Data) {
        let (connection, targets) = lock.withLock { (self.connection, broadcastTargets[id] ?? [id]) }
        guard let connection else { return }
        for target in targets {
            connection.send(Frame.data(session: target, bytes: bytes))
        }
    }

    // MARK: - Connection

    private func connect() {
        let path = NemsPaths.socket.path
        if let fd = try? UnixSocket.connect(path: path) {
            connectAttempts = 0
            attach(fd)
            return
        }
        if connectAttempts == 0 {
            spawnServer()
        }
        connectAttempts += 1
        // Poll quickly while the server starts; back off if it keeps failing.
        let delay: DispatchTimeInterval = connectAttempts < 40 ? .milliseconds(50) : .seconds(2)
        if connectAttempts > 80 { connectAttempts = 0 }
        queue.asyncAfter(deadline: .now() + delay) { [self] in connect() }
    }

    private func attach(_ fd: Int32) {
        let connection = FrameConnection(fd: fd, queue: queue)
        connection.onFrame = { [weak self] frame in self?.received(frame) }
        connection.onClose = { [weak self] in self?.disconnected() }
        lock.withLock { self.connection = connection }
        connection.start()
        connection.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        let handler = onConnectionChange
        Task { @MainActor in handler?(true) }
    }

    private func disconnected() {
        lock.withLock { connection = nil }
        logger.notice("Lost connection to the server; reconnecting")
        let handler = onConnectionChange
        Task { @MainActor in handler?(false) }
        queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [self] in connect() }
    }

    private func received(_ frame: Frame) {
        switch frame {
        case .data(let id, let bytes):
            let (sink, isTapped) = lock.withLock {
                let isReplay = replaying.remove(id) != nil
                return (sinks[id], tapped.contains(id) && !isReplay)
            }
            sink?.receive(bytes)
            if isTapped { onTappedOutput?(id, bytes) }
        case .control:
            guard let message = try? frame.decodeMessage(ServerMessage.self) else { return }
            if case .tasks(let response) = message, let onTasksResponse {
                onTasksResponse(response)
                return
            }
            if case .attached(let info) = message {
                let isTapped = lock.withLock {
                    replaying.insert(info.id)
                    return tapped.contains(info.id)
                }
                if isTapped { onTappedAttach?(info.id) }
            }
            let handler = onMessage
            Task { @MainActor in handler?(message) }
        case .textLine:
            break // Only scripts send text lines, and only to the server.
        }
    }

    /// Launches this same executable in server mode, detached into its own session so it
    /// keeps running after the app quits.
    private func spawnServer() {
        guard let executable = Bundle.main.executablePath else { return }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // New session (no controlling terminal), and no inherited file descriptors.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        // Debugger and launch hooks of the app process must not leak into user shells.
        let dropped = ["DYLD_", "__XPC_", "OS_ACTIVITY_", "Malloc", "NSZombie", "__CF"]
        let environment = ProcessInfo.processInfo.environment
            .filter { key, _ in !dropped.contains { key.hasPrefix($0) } }
            .map { "\($0.key)=\($0.value)" }

        let arguments = [executable, "--server"]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, nil, &attributes, &argv, &envp)
        if result == 0 {
            logger.notice("Started server, pid \(pid)")
            // Reap it if it exits while the app runs (e.g. another server already held the lock).
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            source.setEventHandler { [weak self] in
                var status: Int32 = 0
                waitpid(pid, &status, WNOHANG)
                self?.serverWatcher?.cancel()
                self?.serverWatcher = nil
            }
            serverWatcher = source
            source.resume()
        } else {
            logger.error("Could not start server: \(String(cString: strerror(result)))")
        }
    }
}
