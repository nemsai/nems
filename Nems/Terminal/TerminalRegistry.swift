import AppKit
import Foundation
import GhosttyTerminal
import NemsProtocol
import Observation

/// Owns the live `PaneTerminal`s and keeps them attached to their server sessions.
@Observable
final class TerminalRegistry {
    static let shared = TerminalRegistry()

    private(set) var isConnected = false
    private(set) var serverPID: Int32?
    /// Sessions the server reports as running, across all clients.
    private(set) var serverSessionCount = 0
    /// Protocol version the running server speaks; differs from ours when the server was
    /// started by an older build and is still running.
    private(set) var serverProtocolVersion: Int?
    /// Status the agent reported itself (OSC 7501), for every session in the server.
    private(set) var serverStatuses: [UUID: AgentStatus] = [:]
    /// Status read from the agent's screen, for agents that don't report.
    private(set) var screenStatuses: [UUID: AgentStatus] = [:]
    /// Coding agent identified in each session's foreground job (catalog id).
    private(set) var detectedAgents: [UUID: String] = [:]
    /// The log of the agent session each pane runs, as its hooks named it.
    @ObservationIgnored private(set) var agentSessions: [UUID: String] = [:]
    @ObservationIgnored private(set) var terminals: [UUID: PaneTerminal] = [:]

    /// A question an agent at rest ended its turn with, shown as "needs you".
    private(set) var questions: [UUID: String] = [:]
    /// What the sandbox of each pane stopped lately, newest last, for "allow this".
    private(set) var sandboxBlocks: [UUID: [SandboxBlock]] = [:]

    /// The status shown for each pane.
    var agentStatuses: [UUID: AgentStatus] {
        var result: [UUID: AgentStatus] = [:]
        for id in Set(serverStatuses.keys).union(screenStatuses.keys) {
            result[id] = status(for: id)
        }
        return result
    }

    /// The agent's own report wins over the screen. An agent that finished its turn by
    /// asking a question is waiting for an answer, so it needs you.
    func status(for id: UUID) -> AgentStatus? {
        guard let base = serverStatuses[id] ?? screenStatuses[id] else { return nil }
        guard let question = questions[id], base.state == .done || base.state == .idle else { return base }
        var asking = base
        asking.state = .blocked
        asking.kind = .question
        asking.message = question
        return asking
    }

    /// `silently` records the state without alerting, e.g. for the first look at a pane.
    func setQuestion(_ question: String?, for id: UUID, silently: Bool = false) {
        guard questions[id] != question else { return }
        let before = status(for: id)
        questions[id] = question
        if !silently { notifyIfChanged(id, from: before) }
    }

    /// The shell process of each running session, for finding the servers it started.
    @ObservationIgnored var sessionPIDs: [UUID: Int32] = [:]

    var isServerOutdated: Bool {
        serverProtocolVersion.map { $0 != nemsProtocolVersion } ?? false
    }

    /// A pane's process exited with the given status.
    @ObservationIgnored var onExit: ((UUID, Int32) -> Void)?
    /// An agent's status changed while the app was connected: (pane, before, after).
    @ObservationIgnored var onAgentStatusChange: ((UUID, AgentStatus?, AgentStatus?) -> Void)?
    /// A pane's working directory changed (reported by the server or OSC 7).
    @ObservationIgnored var onDirectoryChange: ((UUID, String) -> Void)?
    /// The server connection came up (at launch, or with a new server).
    @ObservationIgnored var onConnected: (() -> Void)?
    /// Adjusts the spec of a pane the server no longer has, before it is created again.
    @ObservationIgnored var prepareRebuiltSession: ((inout SessionSpec) -> Void)?
    /// The agent session a pane runs changed (its log, as the agent's hooks named it).
    @ObservationIgnored var onAgentSession: ((UUID, String?) -> Void)?
    /// A command finished at a pane's shell prompt (shell integration).
    @ObservationIgnored var onShellCommand: ((UUID, ShellCommand) -> Void)?
    /// A request from the `nems` tool, to answer with `agentControlReply`.
    @ObservationIgnored var onAgentControl: ((UUID, AgentControlRequest) -> Void)?

    private init() {
        let client = ServerClient.shared
        client.onMessage = { message in TerminalRegistry.shared.handle(message) }
        client.onTasksResponse = { response in TasksConnection.shared.received(response) }
        client.onConnectionChange = { connected in TerminalRegistry.shared.connectionChanged(connected) }
    }

    func start() {
        ServerClient.shared.start()
    }

    /// The terminal for a pane, created (and attached) on first use.
    func terminal(for spec: SessionSpec, fontSize: Float?) -> PaneTerminal {
        if let existing = terminals[spec.id] { return existing }
        let terminal = PaneTerminal(spec: spec, fontSize: fontSize)
        terminals[spec.id] = terminal
        // Give the view a moment to report its real size; replaying output at the
        // wrong size would wrap it incorrectly. Fall back to 80x24 if it never does.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            self?.attachIfReady(spec.id, force: true)
        }
        return terminal
    }

    func existingTerminal(_ id: UUID) -> PaneTerminal? {
        terminals[id]
    }

    /// Ends the session in the server and drops the terminal.
    func dismissSandboxBlock(_ block: SandboxBlock, in id: UUID) {
        guard var blocks = sandboxBlocks[id] else { return }
        blocks.removeAll { $0 == block }
        sandboxBlocks[id] = blocks.isEmpty ? nil : blocks
    }

    func kill(_ id: UUID) {
        sandboxBlocks.removeValue(forKey: id)
        sessionPIDs.removeValue(forKey: id)
        ServerClient.shared.send(.kill(id: id))
        terminals.removeValue(forKey: id)?.tearDown()
        serverStatuses.removeValue(forKey: id)
        screenStatuses.removeValue(forKey: id)
        detectedAgents.removeValue(forKey: id)
        questions.removeValue(forKey: id)
    }

    /// Drops the pane's terminal but leaves its session in the server, so closing its tab
    /// can be undone; `kill` ends it later.
    func release(_ id: UUID) {
        ServerClient.shared.send(.detach(id: id))
        terminals.removeValue(forKey: id)?.tearDown()
        attachQueue.removeAll { $0 == id }
        sandboxBlocks.removeValue(forKey: id)
        screenStatuses.removeValue(forKey: id)
        questions.removeValue(forKey: id)
    }

    /// Records what the screen says; reports live changes of the shown status.
    func setScreenStatus(_ status: AgentStatus?, for id: UUID, silently: Bool = false) {
        guard screenStatuses[id] != status else { return }
        let before = self.status(for: id)
        screenStatuses[id] = status
        // Phones see it through the server when the agent reports nothing itself.
        ServerClient.shared.send(.screenAgentStatus(id: id, status: status))
        if !silently { notifyIfChanged(id, from: before) }
    }

    private func setServerStatus(_ status: AgentStatus?, for id: UUID) {
        guard serverStatuses[id] != status else { return }
        let before = self.status(for: id)
        serverStatuses[id] = status
        notifyIfChanged(id, from: before)
    }

    private func notifyIfChanged(_ id: UUID, from before: AgentStatus?) {
        let after = status(for: id)
        guard before?.state != after?.state || before?.agent != after?.agent else { return }
        onAgentStatusChange?(id, before, after)
    }

    func refreshSessionCount() {
        ServerClient.shared.send(.list)
    }

    // MARK: - Attaching

    func viewportChanged(_ id: UUID, columns: UInt16, rows: UInt16) {
        guard let terminal = terminals[id] else { return }
        #if DEBUG
        if terminal.viewport == nil { PerfProbe.event("first viewport \(id.uuidString.prefix(4)) \(columns)x\(rows)") }
        #endif
        if let previous = terminal.viewport, previous != (columns, rows) {
            terminal.lastResizeAt = Date()
            #if DEBUG
            PerfProbe.event("resize \(id.uuidString.prefix(4)) \(previous.columns)x\(previous.rows) -> \(columns)x\(rows)")
            #endif
        }
        terminal.viewport = (columns, rows)
        terminal.positionGhostSoon()
        attachIfReady(id, force: false)
    }

    /// Attaches again, so a rebuilt surface gets the recent output replayed.
    func reattach(_ id: UUID) {
        guard let terminal = terminals[id] else { return }
        ServerClient.shared.send(.detach(id: id))
        terminal.attachState = .waiting
        attachIfReady(id, force: true)
    }

    private func attachIfReady(_ id: UUID, force: Bool) {
        guard isConnected, let terminal = terminals[id], terminal.attachState == .waiting else { return }
        guard terminal.viewport != nil || force else { return }
        // On screen: right away. Off screen: in turn. Attaching replays up to megabytes of
        // a pane's recent output into its terminal; every pane at once (launching with a
        // tab full of agents) stalled the app.
        if TerminalParking.shared.isParked(terminal.view) {
            queueAttach(id)
        } else {
            sendAttach(id)
        }
    }

    private func sendAttach(_ id: UUID) {
        guard isConnected, let terminal = terminals[id], terminal.attachState == .waiting else { return }
        attachQueue.removeAll { $0 == id }
        let size = terminal.viewport ?? (80, 24)
        terminal.attachState = .attaching
        ServerClient.shared.send(.attach(id: id, columns: size.columns, rows: size.rows))
    }

    /// Panes off screen waiting to attach, oldest first.
    @ObservationIgnored private var attachQueue: [UUID] = []
    @ObservationIgnored private var attachQueueTask: Task<Void, Never>?
    /// Below this much unparsed output, the previous pane's replay counts as done.
    private static let replaySettledBytes = 64 * 1024

    private func queueAttach(_ id: UUID) {
        guard !attachQueue.contains(id) else { return }
        attachQueue.append(id)
        guard attachQueueTask == nil else { return }
        attachQueueTask = Task { @MainActor [weak self] in
            while let self, !self.attachQueue.isEmpty {
                let id = self.attachQueue.removeFirst()
                guard let terminal = self.terminals[id], terminal.attachState == .waiting else { continue }
                self.sendAttach(id)
                // Paced by the work, not a fixed delay: the next pane attaches once this
                // one's replay is mostly parsed (or after a while, whatever happens).
                let started = ContinuousClock.now
                try? await Task.sleep(for: .milliseconds(30))
                while ContinuousClock.now - started < .milliseconds(1500),
                      terminal.attachState != .waiting,
                      terminal.attachState == .attaching || terminal.session.pendingOutputByteCount > Self.replaySettledBytes {
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            self?.attachQueueTask = nil
        }
    }

    /// A parked terminal is being shown: if it still waits its turn, it attaches now.
    func attachNowIfQueued(_ view: NSView) {
        guard let id = terminals.first(where: { $0.value.view === view })?.key, attachQueue.contains(id) else { return }
        sendAttach(id)
    }

    private func connectionChanged(_ connected: Bool) {
        // Lost while the app runs: the server quit or crashed.
        if !connected, isConnected { Analytics.track("server_restarted", ["reason": "lost"]) }
        isConnected = connected
        if connected {
            onConnected?()
            for (id, status) in screenStatuses {
                ServerClient.shared.send(.screenAgentStatus(id: id, status: status))
            }
            for (id, terminal) in terminals {
                terminal.attachState = .waiting
                attachIfReady(id, force: terminal.viewport != nil)
            }
            refreshSessionCount()
        } else {
            serverPID = nil
            serverProtocolVersion = nil
            serverStatuses = [:]
            screenStatuses = [:]
            detectedAgents = [:]
            questions = [:]
            for terminal in terminals.values where terminal.attachState != .waiting {
                // The sessions lived in the server that just went away.
                terminal.attachState = .waiting
                terminal.session.receive("\r\n\u{1b}[2m[Nems server stopped. A new shell starts when it is back.]\u{1b}[0m\r\n")
            }
        }
    }

    // MARK: - Messages

    private func handle(_ message: ServerMessage) {
        switch message {
        case .hello(let version, let pid):
            serverPID = pid
            serverProtocolVersion = version
            RemoteAccessController.shared.serverConnected()
            ScheduledTasks.shared.connected()
            TasksModel.shared.connected()

        case .sessions(let sessions):
            serverSessionCount = sessions.filter(\.isRunning).count
            sessionPIDs = Dictionary(sessions.filter(\.isRunning).map { ($0.id, $0.pid) }) { first, _ in first }
            var statuses: [UUID: AgentStatus] = [:]
            var agents: [UUID: String] = [:]
            for session in sessions {
                if let agent = session.agent { statuses[session.id] = agent }
                if let detected = session.detectedAgent { agents[session.id] = detected }
                setAgentSession(session.agentSession, for: session.id)
            }
            // The list at connect time updates silently, so reconnecting or relaunching
            // never replays alerts; only live changes below are reported.
            if statuses != serverStatuses { serverStatuses = statuses }
            if agents != detectedAgents { detectedAgents = agents }

        case .agentStatus(let id, let status):
            setServerStatus(status, for: id)

        case .attached(let info):
            guard let terminal = terminals[info.id] else { return }
            if terminal.attachState != .attached { terminal.attachState = .attached }
            // A resize sent while the session was still being created (or before the
            // attach) never reached it; the shell must learn the size it is drawn at.
            if let size = terminal.viewport, size != (info.columns, info.rows) {
                ServerClient.shared.send(.resize(id: info.id, columns: size.columns, rows: size.rows))
            }
            apply(info, to: terminal)
            if info.isRunning { sessionPIDs[info.id] = info.pid }
            terminal.shellStateChanged(info.shell)
            terminal.startedAt = info.startedAt
            if info.isRunning, terminal.exitStatus != nil { terminal.exitStatus = nil }
            refreshSessionCount()

        case .notFound(let id):
            // The server does not know this pane (first launch, or after a reboot): start it.
            guard let terminal = terminals[id] else { return }
            var spec = terminal.spec
            if let size = terminal.viewport {
                spec.columns = size.columns
                spec.rows = size.rows
            }
            if !FileManager.default.fileExists(atPath: spec.workingDirectory) {
                spec.workingDirectory = NSHomeDirectory()
            }
            // A pane rebuilt after a reboot starts as a plain shell; what it ran before is
            // offered again instead of started behind the user's back.
            prepareRebuiltSession?(&spec)
            terminal.spec = spec
            ServerClient.shared.send(.create(spec))

        case .status(let info):
            guard let terminal = terminals[info.id] else { return }
            apply(info, to: terminal)

        case .exited(let id, let status):
            sessionPIDs.removeValue(forKey: id)
            guard let terminal = terminals[id] else { return }
            if terminal.exitStatus != status { terminal.exitStatus = status }
            let runtime = UInt64(max(0, Date().timeIntervalSince(terminal.startedAt)) * 1000)
            terminal.session.finish(exitCode: UInt32(bitPattern: status), runtimeMilliseconds: runtime)
            refreshSessionCount()
            onExit?(id, status)

        case .shellState(let id, let state):
            terminals[id]?.shellStateChanged(state)

        case .shellCommand(let id, let command):
            onShellCommand?(id, command)

        case .scheduler(let event):
            ScheduledTasks.shared.handle(event)

        case .tasks(let response):
            TasksConnection.shared.received(response)

        case .tasksEvent(let event):
            TasksModel.shared.handle(event)

        case .historyResults(let requestID, let hits):
            FindEverywhere.shared.received(requestID: requestID, hits: hits)

        case .historyContext(let requestID, _, let lines):
            FindEverywhere.shared.received(requestID: requestID, lines: lines)

        case .agentControl(let requestID, let request):
            onAgentControl?(requestID, request)

        case .agentControlReply:
            break // Only for the `nems` tool.

        case .sandboxBlocked(let id, let block):
            guard terminals[id] != nil else { return }
            var blocks = sandboxBlocks[id, default: []].filter { $0 != block }
            blocks.append(block)
            sandboxBlocks[id] = Array(blocks.suffix(3))

        case .remote(let json):
            RemoteAccessController.shared.receive(json)

        case .error(let text):
            print("Nems server error: \(text)")
        }
    }

    private func setAgentSession(_ file: String?, for id: UUID) {
        guard agentSessions[id] != file else { return }
        agentSessions[id] = file
        onAgentSession?(id, file)
    }

    private func apply(_ info: SessionInfo, to terminal: PaneTerminal) {
        setAgentSession(info.agentSession, for: info.id)
        if serverStatuses[info.id] != info.agent { serverStatuses[info.id] = info.agent }
        if detectedAgents[info.id] != info.detectedAgent { detectedAgents[info.id] = info.detectedAgent }
        if terminal.foregroundProcess != info.foregroundProcess { terminal.foregroundProcess = info.foregroundProcess }
        if terminal.previousOutputSavedAt != info.previousOutputSavedAt {
            terminal.previousOutputSavedAt = info.previousOutputSavedAt
        }
        if let directory = info.currentDirectory, directory != terminal.currentDirectory {
            terminal.currentDirectory = directory
            onDirectoryChange?(info.id, directory)
        }
    }
}
