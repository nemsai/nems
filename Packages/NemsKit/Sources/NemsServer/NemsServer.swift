import Foundation
import Darwin
import os
import NemsProtocol
import NemsAgents
import NemsRemote

/// The background server: owns every terminal session and serves them to clients over
/// a Unix socket. Sessions keep running when clients disconnect, so quitting or
/// crashing the app never loses work.
///
/// All state is confined to `queue`.
public final class NemsServer: @unchecked Sendable {
    /// Agents' questions as their hooks report them, and why each one went away:
    /// `log stream --predicate 'subsystem == "app.nems.server"'`.
    static let questionLog = Logger(subsystem: "app.nems.server", category: "questions")

    public let queue = DispatchQueue(label: "dev.nems.server")
    private let socketPath: String
    private let replayCapacity: Int
    /// Where the shell integration scripts live; nil leaves shells untouched.
    private let shellIntegrationDirectory: URL?
    /// Where each session's recent output is kept as text, to show it again after a
    /// reboot; nil keeps nothing.
    private let scrollbackDirectory: URL?
    private var scrollbackTimer: DispatchSourceTimer?
    /// Searchable history of every session's output and commands; nil keeps none.
    let historyIndex: HistoryIndex?
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var statusTimer: DispatchSourceTimer?
    // Internal (not private) for the remote host (RemoteHost.swift), on `queue` too.
    var clients: [ObjectIdentifier: Client] = [:]
    var sessions: [UUID: Session] = [:]
    /// iPhone and iPad access (spec 7); nil when the server keeps no data for it.
    var remote: RemoteHost?
    /// Scheduled tasks; nil when the server keeps no data for them.
    var scheduler: Scheduler?
    private let scheduledDirectory: URL?
    /// Tasks (projects, tasks, templates); nil when the server keeps no data for them.
    var tasks: TasksService?
    private let tasksDirectory: URL?
    /// Runs task calls off `queue`, one at a time.
    private let tasksQueue = DispatchQueue(label: "dev.nems.server.tasks", qos: .userInitiated)
    /// Clients that asked for `tasksEvent`s.
    private var tasksSubscribers: Set<ObjectIdentifier> = []
    private let remoteDirectory: URL?
    private let remotePort: UInt16?
    private let advertisesAsThisMac: Bool
    /// Killed sessions whose process has not been reaped yet.
    private var dying: [pid_t: DispatchSourceProcess] = [:]
    /// Requests from the `nems` tool waiting for the app's answer, and who asked.
    private var pendingAgentControl: [UUID: ObjectIdentifier] = [:]

    /// Shell for new sessions; nil means the user's login shell.
    private let shellOverride: String?
    /// Nems's own data (`NemsPaths.dataDirectory`), which sandboxed sessions may not touch.
    private let privateDirectory: URL?
    private let historyIndexPath: URL?

    public init(
        socketPath: String,
        replayCapacity: Int = 4 * 1024 * 1024,
        shellIntegrationDirectory: URL? = nil,
        scrollbackDirectory: URL? = nil,
        historyIndexPath: URL? = nil,
        remoteDirectory: URL? = nil,
        remotePort: UInt16? = nil,
        // Only for Nems itself. Phones find their Mac by this name, so a test server
        // using it would be dialled by them, and its test phones would dial the real Mac.
        advertisesAsThisMac: Bool = false,
        privateDirectory: URL? = nil,
        scheduledDirectory: URL? = nil,
        tasksDirectory: URL? = nil,
        shell: String? = nil
    ) {
        self.scheduledDirectory = scheduledDirectory
        self.tasksDirectory = tasksDirectory
        self.privateDirectory = privateDirectory
        self.historyIndexPath = historyIndexPath
        self.remoteDirectory = remoteDirectory
        self.remotePort = remotePort
        self.advertisesAsThisMac = advertisesAsThisMac
        self.historyIndex = historyIndexPath.flatMap(HistoryIndex.init(path:))
        self.scrollbackDirectory = scrollbackDirectory
        self.socketPath = socketPath
        self.shellOverride = shell
        self.replayCapacity = replayCapacity
        self.shellIntegrationDirectory = shellIntegrationDirectory
    }

    // MARK: - Lifecycle

    public func start() throws {
        if let shellIntegrationDirectory {
            do {
                try ShellIntegration.install(in: shellIntegrationDirectory)
                try Self.installCommandLineTool(in: shellIntegrationDirectory)
            } catch {
                FileHandle.standardError.write(Data("Could not install shell integration: \(error)\n".utf8))
            }
        }
        // Sessions don't outlive the server, so neither do their pane sockets.
        try? FileManager.default.removeItem(atPath: paneSocketDirectory)
        try queue.sync {
            listenFD = try UnixSocket.listen(path: socketPath)
            let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
            let listener = listenFD
            source.setEventHandler { [weak self] in self?.acceptClients(on: listener) }
            let fd = listenFD
            source.setCancelHandler { close(fd) }
            acceptSource = source
            source.resume()

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.pollStatus() }
            statusTimer = timer
            timer.resume()

            if let scrollbackDirectory {
                try? FileManager.default.createDirectory(at: scrollbackDirectory, withIntermediateDirectories: true)
                let saver = DispatchSource.makeTimerSource(queue: queue)
                saver.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(3))
                saver.setEventHandler { [weak self] in self?.saveScrollback() }
                scrollbackTimer = saver
                saver.resume()
            }
            if let remoteDirectory {
                remote = RemoteHost(server: self, directory: remoteDirectory, defaultPort: remotePort, advertisesAsThisMac: advertisesAsThisMac)
                remote?.start()
            }
            if let scheduledDirectory {
                scheduler = Scheduler(server: self, directory: scheduledDirectory,
                                      nemsTool: shellIntegrationDirectory?.appending(path: "bin/nems"))
                scheduler?.start()
            }
            if let tasksDirectory {
                do {
                    let service = TasksService(store: try TaskStore(dataDirectory: tasksDirectory))
                    service.onEvent = { [weak self] event in
                        self?.queue.async { self?.publishTasksEvent(event) }
                    }
                    tasks = service
                } catch {
                    FileHandle.standardError.write(Data("Could not open tasks: \(error)\n".utf8))
                }
            }
        }
    }

    // MARK: - Scrollback across reboots

    private func scrollbackFile(for id: UUID) -> URL? {
        scrollbackDirectory?.appending(path: "\(id.uuidString).txt")
    }

    /// The output a rebuilt session had before, set aside until the user asks for it.
    private func previousOutputFile(for id: UUID) -> URL? {
        scrollbackDirectory?.appending(path: "\(id.uuidString).previous.txt")
    }

    /// A rebuilt session starts clean: its saved output moves aside (replacing an older
    /// one nobody looked at), so the new session's saves don't overwrite it.
    private func setAsidePreviousOutput(for id: UUID) -> Date? {
        guard let current = scrollbackFile(for: id), let previous = previousOutputFile(for: id) else { return nil }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: current.path),
           ((try? Data(contentsOf: current))?.isEmpty == false) {
            try? fileManager.removeItem(at: previous)
            try? fileManager.moveItem(at: current, to: previous)
        }
        guard fileManager.fileExists(atPath: previous.path) else { return nil }
        return (try? previous.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
    }

    /// Prints the set-aside output above the prompt, then has the shell draw its prompt
    /// again below it. Only at the shell prompt: a running program owns the screen.
    private func showPreviousOutput(of session: Session) {
        guard session.isShellInForeground, let url = previousOutputFile(for: session.id),
              let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        let savedAt = session.previousOutputSavedAt ?? Date()
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        let size = session.process.size()
        // Clear the prompt line first; the shell redraws it after the resize nudge.
        var bytes = Data("\r\u{1b}[2K".utf8)
        bytes.append(ScrollbackText.restoredBanner(lines: lines, savedAt: savedAt, columns: Int(max(size.0, 20))))
        session.replay.append(bytes)
        let frame = Frame.data(session: session.id, bytes: bytes)
        for key in session.attachedClients {
            clients[key]?.connection.send(frame)
        }
        discardPreviousOutput(of: session)
        let (columns, rows) = size
        if rows > 1 {
            session.resize(columns: columns, rows: rows - 1)
            let id = session.id
            queue.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                self?.sessions[id]?.resize(columns: columns, rows: rows)
            }
        }
    }

    private func discardPreviousOutput(of session: Session) {
        if let url = previousOutputFile(for: session.id) { try? FileManager.default.removeItem(at: url) }
        guard session.previousOutputSavedAt != nil else { return }
        session.previousOutputSavedAt = nil
        broadcast(.status(session.info), for: session)
    }

    /// Writes the recent output of sessions that printed something since the last save.
    private func saveScrollback() {
        for session in sessions.values where session.scrollbackDirty {
            session.scrollbackDirty = false
            guard let url = scrollbackFile(for: session.id) else { continue }
            let lines = ScrollbackText.lines(from: session.replay.bytes)
            try? Data(lines.joined(separator: "\n").utf8).write(to: url, options: .atomic)
        }
    }

    /// Stops listening and hangs up every session.
    public func stop() {
        queue.sync {
            acceptSource?.cancel()
            statusTimer?.cancel()
            scrollbackTimer?.cancel()
            scheduler?.stop()
            historyIndex?.flushNow()
            // Keep what was on screen for when the sessions are rebuilt.
            for session in sessions.values { session.scrollbackDirty = true }
            saveScrollback()
            unlink(socketPath)
            remote?.stop()
            for session in sessions.values {
                closePaneSocket(of: session)
                session.process.hangUp()
            }
        }
    }

    /// Number of live sessions; used by tests.
    public var sessionCount: Int { queue.sync { sessions.count } }

    // MARK: - Clients

    final class Client {
        let connection: any ServerClientConnection
        var attached: Set<UUID> = []
        /// The Nems app (not the `nems` tool or a script), and when it said hello.
        var appSince: Date?
        /// A paired iPhone or iPad (through the remote host), not a local process.
        var isRemote = false
        /// Connected through the pane socket of this sandboxed session: it acts for that
        /// session only, and may only ask what `isAllowedFromPane` lets through.
        var paneSession: UUID?
        init(connection: any ServerClientConnection) { self.connection = connection }
    }

    /// The app that answers the `nems` tool: the one connected last.
    var appClient: Client? {
        clients.values.filter { $0.appSince != nil }.max { $0.appSince! < $1.appSince! }
    }

    private func acceptClients(on listener: Int32, paneSession: UUID? = nil) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            let connection = FrameConnection(fd: fd, queue: queue)
            let client = Client(connection: connection)
            client.paneSession = paneSession
            let key = ObjectIdentifier(client)
            clients[key] = client
            connection.onFrame = { [weak self] frame in self?.handle(frame, from: key) }
            connection.onClose = { [weak self] in self?.clientDisconnected(key) }
            connection.start()
        }
    }

    private func clientDisconnected(_ key: ObjectIdentifier) {
        guard let client = clients.removeValue(forKey: key) else { return }
        for id in client.attached {
            sessions[id]?.attachedClients.remove(key)
        }
        pendingAgentControl = pendingAgentControl.filter { $0.value != key }
        tasksSubscribers.remove(key)
        scheduler?.clientDisconnected(key)
        if client.appSince != nil { remote?.appDisconnected() }
    }

    /// Lets a paired phone in as a client; its frames go to `connection`.
    func addRemoteClient(_ connection: any ServerClientConnection) -> Client {
        let client = Client(connection: connection)
        client.isRemote = true
        clients[ObjectIdentifier(client)] = client
        return client
    }

    func removeRemoteClient(_ client: Client) {
        let key = ObjectIdentifier(client)
        clientDisconnected(key)
    }

    /// Shows a session to a phone at its current size (the Mac's): no resize, so the
    /// Mac's layout and full-screen programs are left alone. Sends the end of the recent
    /// output (`remoteReplayLimit`); answers how much was sent, of how much kept.
    @discardableResult
    func attachRemote(_ client: Client, to id: UUID) -> (sent: Int, kept: Int)? {
        guard let session = sessions[id] else { return nil }
        let key = ObjectIdentifier(client)
        session.attachedClients.insert(key)
        client.attached.insert(id)
        let replay = session.replay.screen(limit: Self.remoteReplayLimit)
        client.connection.send(Frame.data(session: id, bytes: replay))
        if let status = session.exitStatus {
            client.connection.send(ServerMessage.exited(id: id, status: status))
        }
        return (replay.count, session.replay.bytes.count)
    }

    /// The most recent output a phone gets when it opens a pane. The Mac's own window
    /// keeps all of it (`replayCapacity`); a phone on a slow network would wait seconds
    /// for megabytes of an agent's old redraws.
    static let remoteReplayLimit = 512 * 1024

    func detachRemote(_ client: Client, from id: UUID) {
        client.attached.remove(id)
        sessions[id]?.attachedClients.remove(ObjectIdentifier(client))
    }

    /// Keys from a phone, as typed.
    func writeRemote(_ bytes: Data, to id: UUID) {
        sessions[id]?.write(bytes)
    }

    private func handle(_ frame: Frame, from key: ObjectIdentifier) {
        guard let client = clients[key] else { return }
        switch frame {
        case .data(let id, let bytes):
            // Typing into terminals is for the app; a sandboxed pane types into its own.
            guard client.paneSession == nil else { return }
            sessions[id]?.write(bytes)
        case .textLine(let line):
            // A one-shot status report from a hook script; the connection closes after it
            // so `nc` exits right away. From a pane socket, only about that pane.
            if let (id, report) = OSC7501.parseStatusLine(line), let session = sessions[id],
               client.paneSession == nil || client.paneSession == id {
                apply(report, to: session)
            }
            client.connection.close()
        case .control:
            guard let message = try? frame.decodeMessage(ClientMessage.self) else {
                client.connection.send(ServerMessage.error("Unreadable message"))
                return
            }
            if let pane = client.paneSession, !Self.isAllowedFromPane(message, pane: pane) {
                client.connection.send(ServerMessage.error("Not allowed from a sandboxed pane"))
                return
            }
            handle(message, from: client, key: key)
        }
    }

    /// What a sandboxed session may ask through its pane socket: the `nems` tool
    /// (answered for that session, see `.agentControl`) and its own agent hooks. Never
    /// sessions, typing, history, the sandbox's own settings or remote access.
    static func isAllowedFromPane(_ message: ClientMessage, pane: UUID) -> Bool {
        switch message {
        case .hello, .agentControl, .tasks: true
        case .agentHook(let id, _): id == pane
        default: false
        }
    }

    private func handle(_ message: ClientMessage, from client: Client, key: ObjectIdentifier) {
        switch message {
        case .hello(_, let name):
            if name == "Nems.app", client.paneSession == nil { client.appSince = Date() }
            client.connection.send(ServerMessage.hello(protocolVersion: nemsProtocolVersion, serverPID: getpid()))
            if client.appSince != nil { remote?.appConnected(client) }

        case .list:
            client.connection.send(ServerMessage.sessions(sessions.values.map(\.info).sorted { $0.startedAt < $1.startedAt }))

        case .create(let spec):
            if let existing = sessions[spec.id] {
                // Creating an id that already exists is treated as attaching to it.
                attach(client, key: key, to: existing, columns: spec.columns, rows: spec.rows)
                return
            }
            do {
                let previousOutputSavedAt = setAsidePreviousOutput(for: spec.id)
                let session = try createSession(spec)
                session.previousOutputSavedAt = previousOutputSavedAt
                session.attachedClients.insert(key)
                client.attached.insert(spec.id)
                client.connection.send(ServerMessage.attached(session.info))
            } catch {
                client.connection.send(ServerMessage.error("Could not start session: \(error)"))
            }

        case .attach(let id, let columns, let rows):
            guard let session = sessions[id] else {
                client.connection.send(ServerMessage.notFound(id: id))
                return
            }
            attach(client, key: key, to: session, columns: columns, rows: rows)

        case .detach(let id):
            client.attached.remove(id)
            sessions[id]?.attachedClients.remove(key)

        case .resize(let id, let columns, let rows):
            guard let session = sessions[id] else { return }
            session.resize(columns: columns, rows: rows)
            // The Mac's own size: a phone showing the pane fitted to its screen gives
            // way, since the user is back at the Mac.
            session.macSize = (columns, rows)
            remote?.sessionResizedOnMac(id, columns: columns, rows: rows)

        case .kill(let id):
            client.attached.remove(id)
            killSession(id)

        case .showPreviousOutput(let id):
            if let session = sessions[id] { showPreviousOutput(of: session) }

        case .discardPreviousOutput(let id):
            if let session = sessions[id] { discardPreviousOutput(of: session) }

        case .describeSession(let id, let meta):
            sessions[id]?.workspaceID = meta.workspaceID
            historyIndex?.describe(id, meta)

        case .searchHistory(let requestID, let query):
            // Off the server queue, so a search never holds up a terminal.
            guard let historyIndex else {
                client.connection.send(ServerMessage.historyResults(requestID: requestID, hits: []))
                return
            }
            let connection = client.connection
            DispatchQueue.global(qos: .userInitiated).async {
                connection.send(ServerMessage.historyResults(requestID: requestID, hits: historyIndex.search(query)))
            }

        case .historyContext(let requestID, let session, let around, let before, let after):
            guard let historyIndex else { return }
            let connection = client.connection
            DispatchQueue.global(qos: .userInitiated).async {
                let lines = historyIndex.context(session: session, around: around, before: before, after: after)
                connection.send(ServerMessage.historyContext(requestID: requestID, session: session, lines: lines))
            }

        case .setHistoryRetention(let days):
            historyIndex?.setRetention(days: days)

        case .clearHistory:
            historyIndex?.clear()

        case .agentControl(let requestID, var request):
            // From a pane socket the caller is that pane, whatever the tool said, and the
            // app is told it's sandboxed; from the main socket nobody can claim to be.
            if let pane = client.paneSession {
                request.caller = pane
                request.sandboxed = true
                // Checked against the session's policy as it is now (the allowlist can grow).
                let checked = sessions[pane]?.sandbox.map { Self.checkedForSandbox(request.action, policy: $0) }
                    ?? .failure(SandboxRefusal("this pane's session has ended."))
                switch checked {
                case .success(let action): request.action = action
                case .failure(let refusal):
                    client.connection.send(ServerMessage.agentControlReply(requestID: requestID, reply: .failure(refusal.message)))
                    return
                }
            } else {
                request.sandboxed = nil
            }
            // Tabs and agents live in the app; without it there is nobody to ask.
            guard let app = appClient else {
                client.connection.send(ServerMessage.agentControlReply(
                    requestID: requestID,
                    reply: .failure("The Nems app isn't running. Open Nems and try again.")
                ))
                return
            }
            pendingAgentControl[requestID] = key
            app.connection.send(ServerMessage.agentControl(requestID: requestID, request: request))

        case .agentControlReply(let requestID, let reply):
            guard let asker = pendingAgentControl.removeValue(forKey: requestID) else { return }
            clients[asker]?.connection.send(ServerMessage.agentControlReply(requestID: requestID, reply: reply))

        case .agentHook(let id, let event):
            guard let session = sessions[id] else {
                Self.questionLog.notice("hook for unknown session \(id.uuidString, privacy: .public)")
                return
            }
            switch event {
            case .ask(let question):
                Self.questionLog.notice("\(id.uuidString, privacy: .public): asks \(question.kind.rawValue, privacy: .public) \(question.questions.first?.text ?? question.tool ?? "", privacy: .public)")
                setQuestion(question, of: session, reason: "asked")
            case .clear(let tool):
                if let question = session.question, AgentHookEvent.clears(question, tool: tool) {
                    setQuestion(nil, of: session, reason: "hook: \(tool ?? "turn ended")")
                }
            case .movedOn(let tool):
                if let question = session.question, AgentHookEvent.movedOn(from: question, to: tool) {
                    setQuestion(nil, of: session, reason: "hook: moved on to \(tool)")
                }
            case .transcript(let path):
                guard session.agentTranscript != path else { return }
                session.agentTranscript = path
                // The app keeps it with the pane, to resume this conversation after a restart.
                broadcast(.status(session.info), for: session)
            case .ignore:
                break
            }

        case .screenAgentStatus(let id, let status):
            guard let session = sessions[id], session.screenAgent != status else { return }
            session.screenAgent = status
            publishRemoteAgentStatus(of: session)

        case .setSandboxHosts(let id, let hosts):
            guard let session = sessions[id] else { return }
            session.sandbox?.allowedHosts = hosts
            session.proxy?.setHosts(hosts)

        case .typeText(let id, let text, let submit):
            typeText(text, into: id, submit: submit)

        case .remote(let json):
            guard let message = try? JSONDecoder.nemsRemote.decode(RemoteAppMessage.self, from: json) else { return }
            remote?.handle(message, from: client)

        case .scheduler(let request):
            guard let scheduler else {
                client.connection.send(ServerMessage.error("Scheduled tasks are off in this server"))
                return
            }
            scheduler.handle(request, from: client, key: key)

        case .tasks(let request):
            handleTasks(request, from: client, key: key)
        }
    }

    // MARK: - Tasks

    private func handleTasks(_ request: TasksRequest, from client: Client, key: ObjectIdentifier) {
        let connection = client.connection
        guard let tasks, !client.isRemote else {
            connection.send(ServerMessage.tasks(TasksResponse(requestID: request.id, reply: nil, error: TaskError(.storage, "Tasks aren't available in this server."))))
            return
        }
        if case .subscribe = request.operation { tasksSubscribers.insert(key) }
        let actor = tasksActor(for: request, from: client)
        let sandboxed = client.paneSession != nil
        tasksQueue.async {
            let result = tasks.perform(request.operation, actor: actor, sandboxed: sandboxed)
            let response: TasksResponse
            switch result {
            case .success(let reply): response = TasksResponse(requestID: request.id, reply: reply, error: nil)
            case .failure(let error): response = TasksResponse(requestID: request.id, reply: nil, error: error)
            }
            connection.send(ServerMessage.tasks(response))
        }
    }

    /// Who a task call is from: the app is the user; a pane's agent is that agent (its
    /// pane, workspace and name from the session); a tool outside Nems is what it says,
    /// `mcp` or `cli`, never the user or an agent.
    func tasksActor(for request: TasksRequest, from client: Client) -> TaskActor {
        if client.appSince != nil, client.paneSession == nil { return .user }
        let claimed = request.actor
        let paneID = client.paneSession ?? claimed?.paneID.flatMap(UUID.init(uuidString:))
        var actor = TaskActor(kind: claimed?.kind == .mcp ? .mcp : .cli, client: claimed?.client)
        if let paneID, let session = sessions[paneID] {
            actor.paneID = paneID.uuidString
            actor.workspaceID = session.workspaceID?.uuidString
            if let agent = session.detectedAgent ?? session.publishedAgent {
                actor.kind = .agent
                actor.name = AgentCatalog.displayName(for: agent)
            }
        } else if client.paneSession != nil {
            actor.kind = .agent
        }
        return actor
    }

    private func publishTasksEvent(_ event: TasksEvent) {
        let frame = Frame.message(ServerMessage.tasksEvent(event))
        for key in tasksSubscribers {
            clients[key]?.connection.send(frame)
        }
    }

    /// Types text as one paste, then Return when `submit`.
    func typeText(_ text: String, into id: UUID, submit: Bool) {
        guard let session = sessions[id] else { return }
        session.type(text)
        guard submit else { return }
        // Agents like Claude Code take a Return right after a paste as part of it.
        queue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            self?.sessions[id]?.write(Data("\r".utf8))
        }
    }

    // MARK: - Sandbox

    /// What a sandboxed shell needs from Nems itself, whatever it may read: the shell
    /// integration (ZDOTDIR) and the app, which the `nems` tool runs.
    private var nemsReadablePaths: [String] {
        [shellIntegrationDirectory?.path, Bundle.main.bundlePath].compactMap { $0 }
    }

    /// Where the pane sockets of sandboxed sessions live: in Nems's data, or next to the
    /// main socket when the server keeps none (tests).
    private var paneSocketDirectory: String {
        privateDirectory?.appending(path: "panes").path ?? socketPath + ".panes"
    }

    /// What no sandboxed session may touch: everything Nems keeps, the scripts and the
    /// app every unsandboxed session runs, and every socket of the server but its own.
    private func sandboxGuard(paneSocket: String?) -> SandboxProfile.Guard {
        let kept = [privateDirectory, remoteDirectory, scrollbackDirectory, historyIndexPath].compactMap { $0?.path }
        return SandboxProfile.Guard(
            privateDirectories: kept + [paneSocketDirectory],
            readableInside: [shellIntegrationDirectory?.path].compactMap { $0 },
            unwritable: [shellIntegrationDirectory?.path, Bundle.main.bundlePath].compactMap { $0 },
            blockedSockets: [socketPath],
            paneSocket: paneSocket
        )
    }

    /// Listens on a new pane socket for session `id`; everything that connects acts for
    /// that session only. Nil when it can't (the session then has no way to Nems).
    private func openPaneSocket(for id: UUID) -> (path: String, source: DispatchSourceRead)? {
        let directory = paneSocketDirectory
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        // Short, so the path fits a socket address even under a long home folder.
        let name = id.uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        let path = (directory as NSString).appendingPathComponent("\(name).sock")
        guard let fd = try? UnixSocket.listen(path: path) else { return nil }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClients(on: fd, paneSession: id) }
        source.setCancelHandler { close(fd) }
        source.resume()
        return (path, source)
    }

    private func closePaneSocket(of session: Session) {
        session.paneSocketSource?.cancel()
        session.paneSocketSource = nil
        if let path = session.paneSocketPath { unlink(path) }
        session.paneSocketPath = nil
    }

    struct SandboxRefusal: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// A `nems` request from a sandboxed pane, made safe for Nems to carry out with its
    /// own access: files are left to the tool (which runs in the sandbox), and the browser
    /// only opens what the pane's network policy reaches. Rewritten (the address the app
    /// will load, exactly), or refused.
    static func checkedForSandbox(_ action: AgentControlAction, policy: SandboxPolicy) -> Result<AgentControlAction, SandboxRefusal> {
        guard case .browser(var command) = action else { return .success(action) }
        command.deliversFiles = true
        switch command.verb {
        case .open(let text):
            guard let url = BrowserCommand.address(from: text),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host?.lowercased(), !host.isEmpty else {
                return .failure(SandboxRefusal("a sandboxed pane can only open http and https addresses."))
            }
            guard Self.sandbox(policy, reaches: host) else {
                return .failure(SandboxRefusal("\(host) isn't reachable from this pane's sandbox (network: \(policy.network.rawValue))."))
            }
            command.verb = .open(url: url.absoluteString)
        case .loadState:
            // The tool sends what it read (`loadStateContents`); a path would be read by Nems.
            return .failure(SandboxRefusal("this version of the nems tool can't load a state in a sandboxed pane. Restart Nems."))
        default:
            break
        }
        return .success(.browser(command))
    }

    /// The pane's own network would reach `host`: anything when open, else localhost,
    /// plus the allowlist's hosts.
    static func sandbox(_ policy: SandboxPolicy, reaches host: String) -> Bool {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let isLocal = ["localhost", "127.0.0.1", "::1"].contains(bare) || bare.hasSuffix(".localhost")
        switch policy.network {
        case .open: return true
        case .off: return isLocal
        case .allowlist: return isLocal || SandboxPolicy.allows(bare, in: policy.allowedHosts)
        }
    }

    /// Blocked reads and writes show as "Operation not permitted" in the output; paths
    /// the sandbox doesn't fully allow are reported for "allow this".
    private func findBlockedWrites(in output: Data, of session: Session) {
        guard let policy = session.sandbox,
              output.range(of: Data("not permitted".utf8)) != nil || output.range(of: Data("EPERM".utf8)) != nil else { return }
        let directory = session.currentDirectory ?? session.spec.workingDirectory
        for path in SandboxProfile.blockedPaths(in: String(decoding: output, as: UTF8.self), relativeTo: directory) {
            let full = SandboxProfile.resolved(path)
            let access = SandboxProfile.access(to: full, under: policy, extraReadable: nemsReadablePaths)
            guard !(access.read && access.write) else { continue }
            reportBlock(.file(path: full), in: session.id)
        }
    }

    private func reportBlock(_ block: SandboxBlock, in id: UUID) {
        guard let session = sessions[id] else { return }
        let key = "\(block)"
        guard session.reportedBlocks.insert(key).inserted else { return }
        broadcastToAll(.sandboxBlocked(id: id, block: block))
    }

    /// `nems` on every session's PATH: a script that runs this executable as the
    /// command-line tool, so agents can start and talk to other agents.
    private static func installCommandLineTool(in directory: URL) throws {
        guard let executable = Bundle.main.executablePath ?? CommandLine.arguments.first else { return }
        let bin = directory.appending(path: "bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = "#!/bin/sh\n# Installed by Nems: lets agents start and talk to other agents.\nexec \(quoted) --cli \"$@\"\n"
        let url = bin.appending(path: "nems")
        try writeIfChanged(script, to: url, executable: true)
        try installAgentHooks(in: directory, nems: url)
        // Grok is optional: a failure there leaves the rest installed.
        try? installGrokHooks(nems: url)
    }

    /// Grok Build's hooks, for the same reason as Claude Code's. Grok has no flag to add
    /// hooks for one run, so they go in its own hooks folder (~/.grok/hooks, or under
    /// $GROK_HOME), where every Grok session loads them; outside a Nems pane they exit at
    /// once. Only when Grok is installed (its folder exists). Grok runs them in folders
    /// it trusts.
    static func installGrokHooks(nems: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        let grokHome = environment["GROK_HOME"].flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
            ?? home.appending(path: ".grok")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: grokHome.path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
        // Grok reads no "async": the hook just returns quickly (it prints nothing, so it
        // never blocks or changes anything).
        let command = #"[ -z "$NEMS_PANE_ID" ] || "# + shellQuoted(nems.path) + " hook grok"
        let handler: [String: Any] = ["type": "command", "command": command, "timeout": 10]
        let all: [[String: Any]] = [["hooks": [handler]]]
        let settings: [String: Any] = ["hooks": [
            "PreToolUse": [["matcher": "ask_user_question|exit_plan_mode", "hooks": [handler]]],
            "PostToolUse": all,
            "PostToolUseFailure": all,
            "PermissionDenied": all,
            "UserPromptSubmit": all,
            "Stop": all,
            "StopCancelled": all,
            "StopFailure": all,
            "SessionStart": all,
            "SessionEnd": all,
        ]]
        let json = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try writeIfChanged(String(decoding: json, as: UTF8.self) + "\n", to: grokHome.appending(path: "hooks/nems.json"), executable: false)
    }

    private static func writeIfChanged(_ contents: String, to url: URL, executable: Bool) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != contents {
            try Data(contents.utf8).write(to: url, options: .atomic)
        }
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    /// `claude` on every session's PATH: runs the real Claude Code with Nems' hooks added
    /// through `--settings`, which adds to the user's own settings without touching them.
    /// The hooks only tell Nems what Claude asks (`nems hook`), in the background, so
    /// phones can show whole questions whatever the pane's size. They never answer.
    static func installAgentHooks(in directory: URL, nems: URL) throws {
        let hooksFile = directory.appending(path: "agent-hooks/claude-code.json")
        let command = shellQuoted(nems.path) + " hook claude"
        let handler: [String: Any] = ["type": "command", "command": command, "async": true, "timeout": 10]
        let all: [[String: Any]] = [["hooks": [handler]]]
        let settings: [String: Any] = ["hooks": [
            // Every tool: the agent starting another one says its question is answered.
            "PreToolUse": all,
            "PermissionRequest": all,
            "PostToolUse": all,
            "PostToolUseFailure": all,
            "UserPromptSubmit": all,
            "SessionStart": all,
            "Stop": all,
        ]]
        let json = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        try writeIfChanged(String(decoding: json, as: UTF8.self) + "\n", to: hooksFile, executable: false)

        let shim = """
        #!/bin/sh
        # Installed by Nems: runs Claude Code with Nems' hooks added (--settings adds them to
        # your own settings, which stay untouched). They tell Nems what Claude asks, so your
        # phone can show it in full. NEMS_NO_AGENT_HOOKS=1 runs plain claude.
        here=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
        real=
        old_ifs=$IFS
        IFS=:
        for dir in $PATH; do
            [ -z "$dir" ] && continue
            [ "$dir" = "$here" ] && continue
            if [ -x "$dir/claude" ] && [ ! -d "$dir/claude" ]; then real="$dir/claude"; break; fi
        done
        IFS=$old_ifs
        if [ -z "$real" ]; then
            echo "claude: command not found" >&2
            exit 127
        fi
        if [ -n "$NEMS_NO_AGENT_HOOKS" ] || [ -z "$NEMS_PANE_ID" ] || [ ! -f \(shellQuoted(hooksFile.path)) ]; then
            exec "$real" "$@"
        fi
        # Its own settings, or a subcommand that takes none: as typed.
        for arg in "$@"; do
            case "$arg" in --settings|--settings=*) exec "$real" "$@" ;; esac
        done
        case "$1" in
            mcp|config|update|upgrade|install|doctor|plugin|plugins|setup-token|migrate-installer|auth|agents|-v|--version|-h|--help) exec "$real" "$@" ;;
        esac
        exec "$real" --settings \(shellQuoted(hooksFile.path)) "$@"

        """
        try writeIfChanged(shim, to: directory.appending(path: "bin/claude"), executable: true)
    }

    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func attach(_ client: Client, key: ObjectIdentifier, to session: Session, columns: UInt16, rows: UInt16) {
        session.attachedClients.insert(key)
        client.attached.insert(session.id)
        client.connection.send(ServerMessage.attached(session.info))
        // The client starts from a blank terminal, so it gets the recent output first.
        client.connection.send(Frame.data(session: session.id, bytes: session.replay.screen))
        // Commands that finished while no client was attached still go into history.
        for command in session.unsentCommands {
            client.connection.send(ServerMessage.shellCommand(id: session.id, command: command))
        }
        session.unsentCommands.removeAll()
        if let status = session.exitStatus {
            client.connection.send(ServerMessage.exited(id: session.id, status: status))
            return
        }

        let previous = session.process.size()
        session.resize(columns: columns, rows: rows)
        // A full-screen program only redraws on SIGWINCH. If the size did not change,
        // wiggle it so the reattached client gets a clean frame instead of a stale replay.
        if session.replay.isAlternateScreen, previous == (columns, rows), rows > 1 {
            session.resize(columns: columns, rows: rows - 1)
            let id = session.id
            queue.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                self?.sessions[id]?.resize(columns: columns, rows: rows)
            }
        }
    }

    private func broadcast(_ message: ServerMessage, for session: Session) {
        let frame = Frame.message(message)
        for key in session.attachedClients {
            clients[key]?.connection.send(frame)
        }
    }

    /// Sends to every connected client, attached to the session or not.
    func broadcastToAll(_ message: ServerMessage) {
        let frame = Frame.message(message)
        for client in clients.values {
            client.connection.send(frame)
        }
    }

    // MARK: - Agent status

    private func apply(_ report: ProgramStatusReport, to session: Session) {
        switch report {
        case .query:
            // Answer at once, ahead of the emulator's DA1 reply, so the program turns the
            // protocol on even when no window shows this session.
            session.write(OSC7501.queryReply)
            return
        case .clear(let id):
            if let id {
                session.records = session.records.filter { $0.key != id && !$0.key.hasPrefix(id + "/") }
            } else {
                session.records.removeAll()
            }
        case .set(let record):
            // Each report replaces its record completely.
            let previous = session.records[record.id]
            let since = previous?.record.state == record.state ? previous?.since ?? Date() : Date()
            session.records[record.id] = (record, since)
            if session.records.count > 256,
               let oldest = session.records.min(by: { $0.value.since < $1.value.since })?.key {
                session.records.removeValue(forKey: oldest)
            }
            // Reported from the shell prompt itself (e.g. a manual printf)? Then the status
            // is not tied to a foreground program and must not be auto-cleared.
            session.agentReportedByShell = session.isShellInForeground
        }
        publishAgentStatus(of: session)
    }

    /// What the agent asks now, from its hooks; phones show it.
    private func setQuestion(_ question: AgentQuestion?, of session: Session, reason: String) {
        // The same question again (Claude Code reports one through two hooks): keep the first.
        var same = question
        if let asked = session.question?.askedAt { same?.askedAt = asked }
        guard session.question != same else { return }
        if question == nil {
            Self.questionLog.notice("\(session.id.uuidString, privacy: .public): question cleared (\(reason, privacy: .public))")
        }
        session.question = question
        remote?.agentQuestionChanged(of: session.id)
    }

    /// Drops records that only make sense while the program runs. Per the spec, `done`
    /// and `error` survive the program exiting or returning to the shell prompt.
    private func dropTransientRecords(of session: Session) {
        // Nobody is left to answer it.
        setQuestion(nil, of: session, reason: "agent left")
        if session.agentTranscript != nil {
            session.agentTranscript = nil
            broadcast(.status(session.info), for: session)
        }
        // The same rule for what the app read from the screen.
        if let screen = session.screenAgent, screen.state != .done, screen.state != .error {
            session.screenAgent = nil
            publishRemoteAgentStatus(of: session)
        }
        let kept = session.records.filter { $0.value.record.state == .done || $0.value.record.state == .error }
        guard kept.count != session.records.count else { return }
        session.records = kept
        publishAgentStatus(of: session)
    }

    /// A new command at the prompt replaces whatever ran before it in the pane, so a
    /// finished agent's `done` or `error` (kept past its exit, see above) goes too.
    /// Otherwise the next command (`composer update`) shows as that agent, still done.
    private func dropFinishedAgent(of session: Session) {
        dropTransientRecords(of: session)
        if session.screenAgent != nil {
            session.screenAgent = nil
            publishRemoteAgentStatus(of: session)
        }
        guard !session.records.isEmpty else { return }
        session.records.removeAll()
        publishAgentStatus(of: session)
    }

    private func publishAgentStatus(of session: Session) {
        let status = session.aggregatedStatus()
        if status != session.agent {
            session.agent = status
            broadcastToAll(.agentStatus(id: session.id, status: status))
        }
        publishRemoteAgentStatus(of: session)
    }

    /// Phones see the agent's own report, or else what the app read from its screen.
    /// Local clients get only the reported status (`agent`): the app has the screen one
    /// already, and sending it back would make it look reported.
    private func publishRemoteAgentStatus(of session: Session) {
        let status = session.agent ?? session.screenAgent
        guard status != session.remoteAgent else { return }
        let previous = session.remoteAgent
        session.remoteAgent = status
        remote?.agentStatusChanged(of: session.id, from: previous, to: status)
    }

    // MARK: - Shell integration

    private func apply(_ event: ShellEvent, to session: Session) {
        var state = session.shell ?? ShellPromptState(shell: session.shellName)
        switch event {
        case .promptStart:
            state.isAtPrompt = true
            state.promptCount += 1
            state.runningCommand = nil
            state.buffer = nil
            state.cursor = nil
            state.isOnNewestHistoryLine = nil
        case .inputStart:
            state.isAtPrompt = true
        case .commandStart:
            state.isAtPrompt = false
            state.buffer = nil
            state.cursor = nil
            dropFinishedAgent(of: session)
        case .commandFinished(let status):
            state.runningCommand = nil
            if var command = session.pendingCommand {
                command.exitStatus = status
                session.pendingCommand = nil
                publish(command, of: session)
            }
        case .capabilities(let shell, let suggestions, let historySearch):
            if !shell.isEmpty { state.shell = shell }
            state.hasOwnSuggestions = suggestions
            state.hasOwnHistorySearch = historySearch
        case .buffer(let text, let cursor, let isNewest):
            // zle reports the line only while it edits one, so this is the prompt.
            state.isAtPrompt = true
            state.buffer = text
            state.cursor = cursor
            state.isOnNewestHistoryLine = isNewest
        case .command(let text, let directory):
            // A command whose end was never reported is still history.
            if let unfinished = session.pendingCommand { publish(unfinished, of: session) }
            session.pendingCommand = ShellCommand(command: text, directory: directory, exitStatus: nil, startedAt: Date())
            historyIndex?.addCommand(text, session: session.id, at: Date())
            state.runningCommand = session.pendingCommand
        }
        guard state != session.shell else { return }
        session.shell = state
        broadcast(.shellState(id: session.id, state: state), for: session)
    }

    private func publish(_ command: ShellCommand, of session: Session) {
        session.lastCommand = command
        // Only the Mac app keeps history; a phone watching the pane doesn't count.
        if !session.attachedClients.contains(where: { clients[$0]?.isRemote == false }) {
            session.unsentCommands.append(command)
            if session.unsentCommands.count > 200 { session.unsentCommands.removeFirst() }
        } else {
            broadcast(.shellCommand(id: session.id, command: command), for: session)
        }
    }

    // MARK: - Sessions

    final class Session {
        let id: UUID
        let spec: SessionSpec
        let process: PTYProcess
        let startedAt = Date()
        var replay: ReplayBuffer
        var attachedClients: Set<ObjectIdentifier> = []
        var exitStatus: Int32?
        var foregroundProcess: String?
        var currentDirectory: String?
        var readSource: DispatchSourceRead?
        var exitSource: DispatchSourceProcess?
        var scanner = OSCScanner(prefixes: ["7501;", "133;", "7502;"])
        /// Name of the interactive shell ("zsh"), or nil for a command session.
        var shellName = ""
        /// Prompt state from the shell integration, once it reported.
        var shell: ShellPromptState?
        /// The command running at the prompt, until the shell reports it finished.
        var pendingCommand: ShellCommand?
        /// Finished commands not delivered yet because no client was attached.
        var unsentCommands: [ShellCommand] = []
        /// New output since the scrollback was last saved.
        var scrollbackDirty = false
        /// Output from before a rebuild, waiting to be shown on demand.
        var previousOutputSavedAt: Date?
        /// OSC 7501 records by id ("" is the root), with when each entered its state.
        var records: [String: (record: ProgramStatusRecord, since: Date)] = [:]
        /// The status last sent to clients (OSC 7501 only).
        var agent: AgentStatus?
        /// What the app read from the agent's screen, for agents that don't report.
        var screenAgent: AgentStatus?
        /// What phones see: `agent`, or else `screenAgent`.
        var remoteAgent: AgentStatus?
        /// What the agent asks, as its hooks reported it; nil once answered.
        var question: AgentQuestion?
        /// The agent's session log as its hooks named it (`AgentHookEvent.transcript`).
        var agentTranscript: String?
        var agentReportedByShell = false
        /// Agent identified from the foreground job (catalog id, e.g. "codex").
        var detectedAgent: String?
        /// The workspace the app shows it in (`describeSession`).
        var workspaceID: UUID?
        var publishedAgent: String?
        var identifiedLeader: pid_t?
        /// The program asked for bracketed paste (`ESC[?2004h`), so typed text can be
        /// wrapped in paste markers.
        var bracketedPaste = false
        /// The session runs under the macOS sandbox with this policy.
        var sandbox: SandboxPolicy?
        /// Its network allowlist, when the policy has one.
        var proxy: SandboxProxy?
        /// A sandboxed session's only way to Nems (`NEMS_SOCKET` in it), and its listener.
        var paneSocketPath: String?
        var paneSocketSource: DispatchSourceRead?
        /// Blocked writes already reported, so each is reported once.
        var reportedBlocks: Set<String> = []
        /// The size the Mac app last gave it; a phone's "fit to this screen" returns to it.
        var macSize: (columns: UInt16, rows: UInt16)?
        /// A phone showing it at its own size, and which one.
        var remoteFit: (client: ObjectIdentifier, size: RemoteTerminalSize)?
        /// The last command finished at the prompt, for the phone's pane list.
        var lastCommand: ShellCommand?

        /// The interactive shell is at its prompt. A session started with a command has no
        /// shell to come back to (zsh replaces itself with the command), so this is never true.
        var isShellInForeground: Bool {
            spec.command == nil && (process.foregroundProcessGroup() ?? process.pid) == process.pid
        }

        /// The most urgent record, with `app` and `title` taken from the nearest ancestor
        /// that has them.
        func aggregatedStatus() -> AgentStatus? {
            guard let (record, since) = Self.shownRecords(records).max(by: { lhs, rhs in
                lhs.record.state.urgency == rhs.record.state.urgency
                    ? lhs.since < rhs.since
                    : lhs.record.state.urgency < rhs.record.state.urgency
            }) else { return nil }
            let lineage = ancestors(of: record.id)
            let app = record.app ?? lineage.lazy.compactMap { self.records[$0]?.record.app }.first
            let title = record.title ?? lineage.lazy.compactMap { self.records[$0]?.record.title }.first
            let name = app.map { AgentCatalog.canonicalID($0).map(AgentCatalog.displayName(for:)) ?? OSC7501.displayName(forApp: $0) }
                ?? detectedAgent.map(AgentCatalog.displayName(for:))
                ?? foregroundProcess ?? "Program"
            return AgentStatus(
                agent: name,
                app: app,
                state: record.state,
                kind: record.kind,
                message: record.message,
                title: title,
                progress: record.progress,
                since: since
            )
        }

        /// The records that count for the pane's state. An agent at rest (its own record,
        /// id "", idle or done) is finished even while a background task it started still
        /// works: Claude Code reports each one, and a tunnel or dev server never ends.
        /// One that needs the user, or failed, still counts.
        static func shownRecords(_ records: [String: (record: ProgramStatusRecord, since: Date)]) -> [(record: ProgramStatusRecord, since: Date)] {
            guard let root = records[""], root.record.state == .idle || root.record.state == .done else {
                return Array(records.values)
            }
            return records.filter { $0.key.isEmpty || $0.value.record.state != .working }.map(\.value)
        }

        /// `a/b/c` → `a/b`, `a`, and the root "".
        private func ancestors(of id: String) -> [String] {
            guard !id.isEmpty else { return [] }
            var result: [String] = []
            var parts = id.split(separator: "/").map(String.init)
            while !parts.isEmpty {
                parts.removeLast()
                result.append(parts.joined(separator: "/"))
            }
            return result
        }

        init(spec: SessionSpec, process: PTYProcess, replayCapacity: Int) {
            id = spec.id
            self.spec = spec
            self.process = process
            replay = ReplayBuffer(capacity: replayCapacity)
            currentDirectory = spec.workingDirectory
        }

        var info: SessionInfo {
            let size = exitStatus == nil ? process.size() : (spec.columns, spec.rows)
            return SessionInfo(
                id: id,
                pid: process.pid,
                startedAt: startedAt,
                isRunning: exitStatus == nil,
                exitStatus: exitStatus,
                foregroundProcess: foregroundProcess,
                currentDirectory: currentDirectory,
                columns: size.0,
                rows: size.1,
                agent: agent,
                detectedAgent: detectedAgent,
                shell: shell,
                previousOutputSavedAt: previousOutputSavedAt,
                agentSession: agentTranscript
            )
        }

        func write(_ bytes: Data) {
            guard exitStatus == nil else { return }
            var offset = 0
            // The pty is non-blocking; input bursts are small, so a short retry loop is enough.
            var attempts = 0
            while offset < bytes.count, attempts < 1000 {
                let written = bytes.withUnsafeBytes { raw in
                    Darwin.write(process.master, raw.baseAddress! + offset, raw.count - offset)
                }
                if written > 0 {
                    offset += written
                } else if errno == EAGAIN || errno == EINTR {
                    attempts += 1
                    usleep(1000)
                } else {
                    return
                }
            }
        }

        /// Types text as a paste. Programs that don't take pastes get it on one line, so
        /// its line breaks don't each submit a line.
        func type(_ text: String) {
            if bracketedPaste {
                write(Data(("\u{1b}[200~" + text + "\u{1b}[201~").utf8))
            } else {
                write(Data(text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").utf8))
            }
        }

        /// Follows `ESC[?2004h` / `ESC[?2004l` in the output; the last one in a chunk wins.
        func trackBracketedPaste(in output: Data) {
            let on = output.range(of: Self.pasteOn, options: .backwards)?.lowerBound
            let off = output.range(of: Self.pasteOff, options: .backwards)?.lowerBound
            switch (on, off) {
            case (let on?, let off?): bracketedPaste = on > off
            case (_?, nil): bracketedPaste = true
            case (nil, _?): bracketedPaste = false
            case (nil, nil): break
            }
        }

        private static let pasteOn = Data("\u{1b}[?2004h".utf8)
        private static let pasteOff = Data("\u{1b}[?2004l".utf8)

        func resize(columns: UInt16, rows: UInt16) {
            guard exitStatus == nil, columns > 0, rows > 0 else { return }
            process.resize(columns: columns, rows: rows)
        }
    }

    private func createSession(_ spec: SessionSpec) throws -> Session {
        let shell = shellOverride ?? ProcessInspector.loginShell()
        let shellName = (shell as NSString).lastPathComponent
        var arguments: [String]
        if let command = spec.command, !command.isEmpty {
            arguments = spec.readsShellStartupFiles == true
                ? [shellName, "-l", "-i", "-c", command]
                : [shellName, "-l", "-c", command]
        } else {
            // A leading dash makes the shell a login shell, like Terminal.app does.
            arguments = ["-" + shellName]
        }

        var environment = Self.baseEnvironment()
        environment["SHELL"] = shell
        environment["NEMS_SESSION_ID"] = spec.id.uuidString
        // Hooks without a terminal report status here (see `OSC7501`).
        environment["NEMS_SOCKET"] = socketPath
        environment["NEMS_SOCKET_PATH"] = socketPath
        environment["NEMS_PANE_ID"] = spec.id.uuidString
        environment["PWD"] = spec.workingDirectory
        environment.merge(spec.environment) { _, new in new }
        // The `nems` tool, for agents to start and talk to other agents.
        if let shellIntegrationDirectory {
            let bin = shellIntegrationDirectory.appending(path: "bin").path
            environment["NEMS_BIN"] = bin
            environment["PATH"] = bin + ":" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        }

        var integrated = false
        if spec.command == nil, let shellIntegrationDirectory,
           environment["NEMS_SHELL_INTEGRATION"] != "0" {
            integrated = ShellIntegration.prepare(
                shellName: shellName,
                arguments: &arguments,
                environment: &environment,
                directory: shellIntegrationDirectory
            )
        }
        if !integrated { environment.removeValue(forKey: "NEMS_SHELL_INTEGRATION") }

        // Sandboxed: the shell starts under `sandbox-exec`, and everything it starts
        // inherits the profile. A leading dash (login shell) can't pass through
        // sandbox-exec, so a login shell gets `-l` instead.
        var executable = shell
        var proxy: SandboxProxy?
        var paneSocket: (path: String, source: DispatchSourceRead)?
        if let policy = spec.sandbox {
            if policy.network == .allowlist {
                let id = spec.id
                proxy = SandboxProxy(hosts: policy.allowedHosts) { [weak self] host in
                    self?.queue.async { self?.reportBlock(.network(host: host), in: id) }
                }
                if let proxy { environment.merge(proxy.environment) { _, new in new } }
            }
            // Its own socket instead of the server's: the profile blocks the server's, and
            // whatever comes through this one acts for this session only.
            paneSocket = openPaneSocket(for: spec.id)
            for name in ["NEMS_SOCKET", "NEMS_SOCKET_PATH"] { environment[name] = paneSocket?.path }
            environment["NEMS_SANDBOX"] = policy.network.rawValue
            let shellArguments = arguments.first?.hasPrefix("-") == true ? ["-l"] + arguments.dropFirst() : Array(arguments.dropFirst())
            let profile = SandboxProfile.make(for: policy, extraReadable: nemsReadablePaths, guard: sandboxGuard(paneSocket: paneSocket?.path))
            arguments = ["sandbox-exec", "-p", profile, shell] + shellArguments
            executable = "/usr/bin/sandbox-exec"
        }

        let process: PTYProcess
        do {
            process = try PTYProcess.spawn(
                executable: executable,
                arguments: arguments,
                environment: environment,
                workingDirectory: spec.workingDirectory,
                columns: max(spec.columns, 2),
                rows: max(spec.rows, 2)
            )
        } catch {
            proxy?.stop()
            paneSocket?.source.cancel()
            if let path = paneSocket?.path { unlink(path) }
            throw error
        }
        let session = Session(spec: spec, process: process, replayCapacity: replayCapacity)
        session.sandbox = spec.sandbox
        session.proxy = proxy
        session.paneSocketPath = paneSocket?.path
        session.paneSocketSource = paneSocket?.source
        historyIndex?.sessionStarted(spec.id, directory: spec.workingDirectory, at: session.startedAt)
        if integrated { session.shellName = shellName }
        sessions[spec.id] = session

        let reader = DispatchSource.makeReadSource(fileDescriptor: process.master, queue: queue)
        reader.setEventHandler { [weak self, weak session] in
            guard let self, let session else { return }
            self.readOutput(of: session)
        }
        let master = process.master
        reader.setCancelHandler { close(master) }
        session.readSource = reader
        reader.resume()

        let exitWatcher = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: .exit, queue: queue)
        exitWatcher.setEventHandler { [weak self, weak session] in
            guard let self, let session else { return }
            self.processExited(session)
        }
        session.exitSource = exitWatcher
        exitWatcher.resume()
        return session
    }

    private func readOutput(of session: Session) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var collected = Data()
        while collected.count < 1024 * 1024 {
            let count = buffer.withUnsafeMutableBytes { read(session.process.master, $0.baseAddress, $0.count) }
            if count > 0 {
                collected.append(contentsOf: buffer[0..<count])
            } else if count < 0, errno == EAGAIN || errno == EINTR {
                break
            } else {
                // EOF or EIO: the last process holding the terminal is gone.
                session.readSource?.cancel()
                session.readSource = nil
                break
            }
        }
        guard !collected.isEmpty else { return }
        var answeredQuery = false
        for body in session.scanner.scan(collected) {
            if body.hasPrefix("7501;") {
                guard let report = OSC7501.parse(String(body.dropFirst(5))) else { continue }
                if report == .query { answeredQuery = true }
                apply(report, to: session)
            } else if !session.shellName.isEmpty, let event = ShellEvent.parse(body) {
                apply(event, to: session)
            }
        }
        // The server answered the probe; the emulator must not answer it again.
        if answeredQuery {
            collected = OSC7501.removingQueries(from: collected)
            guard !collected.isEmpty else { return }
        }
        session.replay.append(collected)
        session.trackBracketedPaste(in: collected)
        if session.sandbox != nil { findBlockedWrites(in: collected, of: session) }
        session.scrollbackDirty = true
        historyIndex?.append(collected, session: session.id)
        scheduler?.output(collected, of: session.id)
        let frame = Frame.data(session: session.id, bytes: collected)
        for key in session.attachedClients {
            clients[key]?.connection.send(frame)
        }
    }

    private func processExited(_ session: Session) {
        var status: Int32 = 0
        guard waitpid(session.process.pid, &status, WNOHANG) == session.process.pid else { return }
        session.exitSource?.cancel()
        session.exitSource = nil
        // Deliver whatever the process printed last before reporting the exit.
        if session.readSource != nil {
            readOutput(of: session)
            session.readSource?.cancel()
            session.readSource = nil
        }
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        session.exitStatus = code
        session.proxy?.stop()
        session.proxy = nil
        closePaneSocket(of: session)
        dropTransientRecords(of: session)
        broadcast(.exited(id: session.id, status: code), for: session)
        scheduler?.sessionExited(session.id, status: code)
    }

    // MARK: - Scheduled runs

    /// Starts the session of a scheduled run, with nobody attached, and names it for
    /// history search.
    func startScheduledSession(_ spec: SessionSpec, meta: SessionMeta) throws {
        _ = try createSession(spec)
        historyIndex?.describe(spec.id, meta)
    }

    /// Asks a run's process and its children to end: SIGTERM (commands inherit the
    /// server's ignored SIGHUP), then SIGKILL for whatever is left after 3 seconds.
    func hangUpScheduledSession(_ id: UUID) {
        guard let session = sessions[id], session.exitStatus == nil else { return }
        let pid = session.process.pid
        killpg(pid, SIGTERM)
        kill(pid, SIGTERM)
        session.process.hangUp()
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let session = self?.sessions[id], session.exitStatus == nil else { return }
            killpg(pid, SIGKILL)
            kill(pid, SIGKILL)
        }
    }

    /// Forgets a finished run's session; its output is kept by the scheduler.
    func endScheduledSession(_ id: UUID) {
        killSession(id)
    }

    private func killSession(_ id: UUID) {
        for url in [scrollbackFile(for: id), previousOutputFile(for: id)].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
        guard let session = sessions.removeValue(forKey: id) else { return }
        session.proxy?.stop()
        session.proxy = nil
        closePaneSocket(of: session)
        // Its tools lose their way to Nems along with the session.
        for client in clients.values where client.paneSession == id { client.connection.close() }
        session.readSource?.cancel()
        session.readSource = nil
        session.exitSource?.cancel()
        session.exitSource = nil
        guard session.exitStatus == nil else { return }

        let pid = session.process.pid
        session.process.hangUp()
        // Reap the process once it exits; escalate if it ignores the hangup.
        let reaper = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        reaper.setEventHandler { [weak self] in
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid {
                self?.dying.removeValue(forKey: pid)?.cancel()
            }
        }
        dying[pid] = reaper
        reaper.resume()
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.dying[pid] != nil else { return }
            killpg(pid, SIGKILL)
            kill(pid, SIGKILL)
        }
    }

    private func pollStatus() {
        for session in sessions.values where session.exitStatus == nil {
            let leader = session.process.foregroundProcessGroup() ?? session.process.pid
            // The spec drops working/blocked/idle records when the program exits or the shell
            // prompt returns. Without shell integration, "the shell is back in the foreground"
            // stands in for the prompt (OSC 133 A).
            if session.isShellInForeground, session.agent != nil || session.screenAgent != nil, !session.agentReportedByShell {
                dropTransientRecords(of: session)
            }
            if session.isShellInForeground, session.question != nil {
                setQuestion(nil, of: session, reason: "shell in foreground")
            }
            let name = ProcessInspector.name(of: leader) ?? ProcessInspector.name(of: session.process.pid)
            let directory = ProcessInspector.currentDirectory(of: leader)
                ?? ProcessInspector.currentDirectory(of: session.process.pid)
            // Which coding agent runs in the foreground; re-checked only when the job changes.
            if leader != session.identifiedLeader || name != session.foregroundProcess {
                session.identifiedLeader = leader
                session.detectedAgent = session.isShellInForeground ? nil : Self.identifyAgent(inGroup: leader)
            }
            guard name != session.foregroundProcess
                || session.detectedAgent != session.publishedAgent
                || (directory != nil && directory != session.currentDirectory) else {
                continue
            }
            session.foregroundProcess = name
            session.publishedAgent = session.detectedAgent
            if let directory { session.currentDirectory = directory }
            broadcast(.status(session.info), for: session)
        }
    }

    /// Identifies the agent among a foreground job's processes, looking through runtime
    /// and shell wrappers (`node /opt/homebrew/bin/qwen`).
    static func identifyAgent(inGroup group: pid_t) -> String? {
        let processes = ProcessInspector.processes(inGroup: group).map { pid in
            AgentCatalog.Process(
                pid: pid,
                name: ProcessInspector.name(of: pid) ?? "",
                arguments: ProcessInspector.arguments(of: pid)
            )
        }
        return AgentCatalog.identify(foregroundGroup: group, processes: processes)
    }

    // MARK: - Environment

    /// The server's own environment minus variables that only make sense for the app
    /// process (Xcode debugging hooks, launchd/XPC bookkeeping).
    static func baseEnvironment() -> [String: String] {
        let droppedPrefixes = ["DYLD_", "__XPC_", "XPC_", "OS_ACTIVITY_", "__CF", "Malloc", "NSZombie", "NSUnbuffered", "NEMS_DATA_DIR"]
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !droppedPrefixes.contains { key.hasPrefix($0) }
        }
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "Nems"
        environment.removeValue(forKey: "TERM_SESSION_ID")
        environment.removeValue(forKey: "INSIDE_EMACS")
        if environment["LANG"] == nil {
            environment["LANG"] = "en_US.UTF-8"
        }
        if environment["HOME"] == nil {
            environment["HOME"] = NSHomeDirectory()
        }
        return environment
    }
}
