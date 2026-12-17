import Foundation

/// Bumped whenever the wire format or message shapes change incompatibly.
public let nemsProtocolVersion = 22

/// Everything needed to start a new terminal session in the server.
public struct SessionSpec: Codable, Sendable, Equatable {
    public var id: UUID
    /// Folder the process starts in.
    public var workingDirectory: String
    /// Shell command to run instead of an interactive login shell.
    public var command: String?
    /// Extra environment variables, layered over the server's defaults.
    public var environment: [String: String]
    public var columns: UInt16
    public var rows: UInt16
    /// Runs the session under the macOS sandbox; nil for no sandbox.
    public var sandbox: SandboxPolicy?
    /// `command` runs in an interactive login shell, so it finds what the user's startup
    /// files (.zshrc) put on the PATH, as typed in a pane would. Scheduled runs use it.
    public var readsShellStartupFiles: Bool?

    public init(
        id: UUID,
        workingDirectory: String,
        command: String? = nil,
        environment: [String: String] = [:],
        columns: UInt16 = 80,
        rows: UInt16 = 24,
        sandbox: SandboxPolicy? = nil
    ) {
        self.sandbox = sandbox
        self.id = id
        self.workingDirectory = workingDirectory
        self.command = command
        self.environment = environment
        self.columns = columns
        self.rows = rows
    }
}

/// A snapshot of one session as the server sees it.
public struct SessionInfo: Codable, Sendable, Equatable {
    public var id: UUID
    public var pid: Int32
    public var startedAt: Date
    public var isRunning: Bool
    public var exitStatus: Int32?
    /// Name of the process currently in the foreground of the terminal (e.g. "zsh", "claude").
    public var foregroundProcess: String?
    /// Current working directory of the foreground process.
    public var currentDirectory: String?
    public var columns: UInt16
    public var rows: UInt16
    /// Status the agent in this session reported through OSC 7501, if any.
    public var agent: AgentStatus?
    /// Coding agent identified from the foreground job (e.g. "codex"), reported or not.
    public var detectedAgent: String?
    /// When output from before the session was rebuilt (a reboot) was saved; it can be
    /// shown on demand (`showPreviousOutput`). Nil when there is none.
    public var previousOutputSavedAt: Date?
    /// The interactive shell, when it runs Nems shell integration.
    public var shell: ShellPromptState?
    /// The log of the agent session running in it, as the agent's hooks named it (Claude
    /// Code's `transcript_path`): exactly the conversation to resume after a restart,
    /// where looking through the logs can't tell two panes in one folder apart.
    public var agentSession: String?

    public init(
        id: UUID,
        pid: Int32,
        startedAt: Date,
        isRunning: Bool,
        exitStatus: Int32?,
        foregroundProcess: String?,
        currentDirectory: String?,
        columns: UInt16,
        rows: UInt16,
        agent: AgentStatus? = nil,
        detectedAgent: String? = nil,
        shell: ShellPromptState? = nil,
        previousOutputSavedAt: Date? = nil,
        agentSession: String? = nil
    ) {
        self.shell = shell
        self.agentSession = agentSession
        self.previousOutputSavedAt = previousOutputSavedAt
        self.agent = agent
        self.detectedAgent = detectedAgent
        self.id = id
        self.pid = pid
        self.startedAt = startedAt
        self.isRunning = isRunning
        self.exitStatus = exitStatus
        self.foregroundProcess = foregroundProcess
        self.currentDirectory = currentDirectory
        self.columns = columns
        self.rows = rows
    }
}

/// Control messages sent from a client (the app, later the CLI and the relay) to the server.
public enum ClientMessage: Codable, Sendable, Equatable {
    case hello(protocolVersion: Int, client: String)
    /// Start a new session and attach this client to it.
    case create(SessionSpec)
    /// Attach to an existing session. The server answers with `attached` followed by
    /// a data frame replaying recent output, or with `notFound`.
    case attach(id: UUID, columns: UInt16, rows: UInt16)
    case detach(id: UUID)
    case resize(id: UUID, columns: UInt16, rows: UInt16)
    /// Terminate the session's process and forget the session.
    case kill(id: UUID)
    /// Print the output saved before the session was rebuilt, dimmed, above the prompt.
    case showPreviousOutput(id: UUID)
    /// Forget that output.
    case discardPreviousOutput(id: UUID)
    /// Where a session lives, and whether its output may be indexed for history search.
    case describeSession(id: UUID, meta: SessionMeta)
    /// Search the history of every session; answered with `historyResults`.
    case searchHistory(requestID: UUID, query: HistoryQuery)
    /// Lines of a session around one line (`id`), for the read-only replay.
    case historyContext(requestID: UUID, session: UUID, around: Int64, before: Int, after: Int)
    /// Days of history to keep; nil keeps everything.
    case setHistoryRetention(days: Int?)
    case clearHistory
    case list
    /// From the `nems` tool: passed on to the app, answered with `agentControlReply`.
    case agentControl(requestID: UUID, request: AgentControlRequest)
    /// From the app: the answer to an `agentControl` request it was passed.
    case agentControlReply(requestID: UUID, reply: AgentControlReply)
    /// From an agent's hook (`nems hook`): what the agent in session `id` is asking now.
    case agentHook(id: UUID, event: AgentHookEvent)
    /// Type text into a session as the user would, and press Return after it when
    /// `submit`. Sent as a bracketed paste when the program asked for those, so a
    /// message with several lines arrives as one.
    case typeText(id: UUID, text: String, submit: Bool)
    /// New allowlist for a sandboxed session's network; applies at once.
    case setSandboxHosts(id: UUID, hosts: [String])
    /// From the app: the status it reads from the screen of an agent that doesn't report
    /// one itself (e.g. Codex); nil when it cleared. The server shows it to phones when the
    /// session has no OSC 7501 status, and never echoes it back to local clients.
    /// Additive: an older server answers `error("Unreadable message")` and ignores it.
    case screenAgentStatus(id: UUID, status: AgentStatus?)
    /// From the app, about remote access for the iPhone and iPad: a JSON-encoded
    /// `RemoteAppMessage` (NemsRemote).
    case remote(Data)
    /// Scheduled tasks: from the app, and from `nems approvals` in a scheduled run.
    case scheduler(SchedulerRequest)
    /// Tasks: a call to the task store, answered with `ServerMessage.tasks`.
    case tasks(TasksRequest)
}

/// Control messages sent from the server to a client.
public enum ServerMessage: Codable, Sendable, Equatable {
    case hello(protocolVersion: Int, serverPID: Int32)
    case sessions([SessionInfo])
    case attached(SessionInfo)
    case notFound(id: UUID)
    /// Foreground process or directory changed.
    case status(SessionInfo)
    case exited(id: UUID, status: Int32)
    /// An agent's OSC 7501 status changed; nil when it cleared. Sent to every client,
    /// attached or not, so status shows for panes that are not on screen.
    case agentStatus(id: UUID, status: AgentStatus?)
    /// The shell's prompt state changed (shell integration).
    case shellState(id: UUID, state: ShellPromptState)
    /// A command line finished at the shell prompt; the app adds it to history.
    case shellCommand(id: UUID, command: ShellCommand)
    case historyResults(requestID: UUID, hits: [HistoryHit])
    case historyContext(requestID: UUID, session: UUID, lines: [HistoryLine])
    /// To the app: a request from the `nems` tool, to answer with `agentControlReply`.
    case agentControl(requestID: UUID, request: AgentControlRequest)
    /// To the `nems` tool: the app's answer.
    case agentControlReply(requestID: UUID, reply: AgentControlReply)
    /// The sandbox of a session stopped something (sent to every client).
    case sandboxBlocked(id: UUID, block: SandboxBlock)
    /// To the app, about remote access: a JSON-encoded `RemoteServerMessage` (NemsRemote).
    case remote(Data)
    /// Scheduled tasks: their state to the app, and answers to `nems approvals`.
    case scheduler(SchedulerEvent)
    /// The answer to a `ClientMessage.tasks` request.
    case tasks(TasksResponse)
    /// Tasks changed (to every client that sent `TasksOperation.subscribe`).
    case tasksEvent(TasksEvent)
    case error(String)
}
