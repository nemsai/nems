import Foundation

/// What an agent asks Nems to do through the `nems` command-line tool (agents
/// controlling agents). Tabs and agents live in the app, so the server passes these on
/// to it and the answer back.
public enum AgentControlAction: Codable, Sendable, Equatable {
    /// Start `agent` on `task` in a new tab; in the background unless `foreground`.
    case run(agent: String, task: String, foreground: Bool, directory: String?)
    /// Type `message` into another pane's agent and submit it.
    case send(target: String, message: String)
    /// State of one pane, or of every helper the caller started when `target` is nil.
    case status(target: String?)
    /// The text on another pane's screen, its last `lines` lines.
    case read(target: String, lines: Int)
    /// Every agent Nems knows about.
    case list
    /// A helper's report for the agent that started it.
    case report(text: String)
    /// Drive a browser pane (`nems browser …`, and the `nems mcp` tools).
    case browser(BrowserCommand)
    /// Which iOS Simulator is in the caller's tab, or show one (`nems sim …`).
    case simulator(SimulatorCommand)
}

public struct AgentControlRequest: Codable, Sendable, Equatable {
    /// The pane the tool runs in (`NEMS_SESSION_ID`), if it runs in Nems.
    public var caller: UUID?
    public var action: AgentControlAction
    /// Answer as JSON, for scripts and agents, instead of text for people.
    public var json: Bool
    /// Set by the server, never by the tool: the caller runs in a sandboxed session, came
    /// through that session's pane socket, and `caller` is that session. The app does
    /// nothing for it that the sandbox wouldn't let the pane do itself.
    public var sandboxed: Bool?

    public init(caller: UUID?, action: AgentControlAction, json: Bool = false, sandboxed: Bool? = nil) {
        self.caller = caller
        self.action = action
        self.json = json
        self.sandboxed = sandboxed
    }
}

public struct AgentControlReply: Codable, Sendable, Equatable {
    /// The tool's exit status: 0 for success.
    public var exitCode: Int32
    /// Printed to standard output (or standard error when `exitCode` is not 0).
    public var output: String
    /// A file for the tool to save where it asked (a screenshot, a saved browser state),
    /// with `BrowserCommand.deliversFiles`. Nems never writes a file an agent names: the
    /// tool runs in the agent's session, so its sandbox decides where it may write.
    public var file: Data?

    public init(exitCode: Int32 = 0, output: String, file: Data? = nil) {
        self.exitCode = exitCode
        self.output = output
        self.file = file
    }

    public static func failure(_ message: String) -> AgentControlReply {
        AgentControlReply(exitCode: 1, output: message)
    }
}

/// One pane as `nems status` and `nems list --json` describe it.
public struct AgentPaneStatus: Codable, Sendable, Equatable {
    /// Short name to pass to other `nems` commands ("a3f9c1").
    public var handle: String
    public var workspace: String
    public var tab: String
    /// The agent's name ("Claude Code"), or nil for a plain shell.
    public var agent: String?
    /// "working", "needs-you", "done", "idle", "error", or "shell" when no agent runs.
    public var state: String
    public var directory: String?
    /// A question the agent asked and waits on, if any.
    public var question: String?
    /// The pane that started this one with `nems run`.
    public var parent: String?
    /// What the helper sent with `nems report`, or its last message once it finished.
    public var report: String?
    /// The helper started working on its task and has stopped since.
    public var isFinished: Bool

    public init(handle: String, workspace: String, tab: String, agent: String?, state: String, directory: String?, question: String?, parent: String?, report: String?, isFinished: Bool) {
        self.handle = handle
        self.workspace = workspace
        self.tab = tab
        self.agent = agent
        self.state = state
        self.directory = directory
        self.question = question
        self.parent = parent
        self.report = report
        self.isFinished = isFinished
    }
}
