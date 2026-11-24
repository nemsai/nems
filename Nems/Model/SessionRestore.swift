import Foundation
import NemsRemote
import Darwin

/// A command that was running in a pane, kept so it can be offered again when the
/// sessions are rebuilt (after a reboot, or after all sessions were stopped).
nonisolated struct RunningCommand: Codable, Equatable, Hashable, Sendable {
    var command: String
    var directory: String?
    var startedAt: Date
    /// The last time Nems saw it still running.
    var seenAt: Date
    /// Catalog id of the coding agent it was ("claude", "codex"), if any.
    var agent: String?
    /// The agent's session log, as its hooks named it (Claude Code): the conversation
    /// to resume, for certain.
    var sessionFile: String?

    var duration: TimeInterval { max(0, seenAt.timeIntervalSince(startedAt)) }
}

/// What to do with a command when the sessions are rebuilt, chosen by the user.
struct RestartRule: Codable, Equatable, Identifiable {
    enum Action: String, Codable, CaseIterable {
        /// Start it again right away, without asking.
        case always
        /// Don't offer it again.
        case never

        var label: String {
            switch self {
            case .always: "Always restart"
            case .never: "Never ask"
            }
        }
    }

    var id = UUID()
    var command: String
    /// Nil applies in every workspace.
    var workspaceID: UUID?
    var action: Action

    func matches(_ command: String, workspace: UUID) -> Bool {
        self.command == command && (workspaceID == nil || workspaceID == workspace)
    }
}

/// One command the restore sheet offers to start again.
struct RestoreItem: Identifiable, Equatable {
    var paneID: UUID
    var workspaceID: UUID
    var tabTitle: String
    var running: RunningCommand
    /// What runs on restart: the command as typed, or the agent's resume command.
    var restartCommand: String
    var risk: String?
    var isAlwaysRestarted: Bool
    /// An agent session resumed on its own (Settings: resume agents automatically); the
    /// sheet only mentions it.
    var isResumedAgent = false
    var id: UUID { paneID }
}

/// The restore sheet's content.
struct RestoreOffer: Identifiable, Equatable {
    var id = UUID()
    var items: [RestoreItem]
    var didReboot: Bool
    var workspaceCount: Int
    var tabCount: Int
    /// Workspaces whose tabs had nothing running worth restarting.
    var quietWorkspaces: [String]
}

nonisolated enum SessionRestore {
    /// Commands shorter than this are not offered again.
    static let minimumDuration: TimeInterval = 10

    /// Why a command should not restart without a second look, or nil.
    static func risk(of command: String) -> String? {
        let checks: [(String, String)] = [
            (#"(^|[;&|(]\s*)sudo\b"#, "Uses sudo"),
            (#"(?i)\bdeploy\b|\bfly\s+deploy|vercel\s+(deploy\s+)?--prod|\bnetlify\s+deploy|\bcap\s+\w+\s+deploy"#, "Deploy"),
            (#"\bgit\s+push\b"#, "Pushes code"),
            (#"(^|[;&|(]\s*)(rm|rmdir|shred)\b|\bfind\b.*-delete\b"#, "Deletes files"),
            (#"(?i)\b(kubectl\s+(delete|apply)|terraform\s+(apply|destroy)|helm\s+(install|upgrade|uninstall|delete)|pulumi\s+up)\b"#, "Changes infrastructure"),
            (#"(?i)\b(npm|pnpm|yarn|cargo|gem|twine)\s+publish\b"#, "Publishes"),
            (#"(?i)\bdrop\s+(table|database)\b"#, "Drops data"),
        ]
        for (pattern, label) in checks where command.range(of: pattern, options: .regularExpression) != nil {
            return label
        }
        return nil
    }

    /// When the Mac last started; nil if unknown.
    static var bootTime: Date? {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &time, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000)
    }

    /// "ran 1 h 12 min", "ran 25 min", "ran 40 s".
    static func durationLabel(_ duration: TimeInterval) -> String {
        let minutes = Int(duration / 60)
        if minutes < 1 { return "ran \(Int(duration)) s" }
        if minutes < 60 { return "ran \(minutes) min" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "ran \(hours) h" : "ran \(hours) h \(rest) min"
    }

    // MARK: - Agents

    /// What starts the agent again where it stopped: its resume command when Nems can
    /// find the session; plain commands as typed. Claude Code without one it can be sure
    /// of starts afresh (`AgentResume.claude`); `newestOfSeveral` resumes whatever ran
    /// there last instead (a search result: no pane to mix up).
    static func restartCommand(for running: RunningCommand, newestOfSeveral: Bool = false) -> String {
        let command = running.command.trimmingCharacters(in: .whitespaces)
        switch running.agent {
        case "claude":
            if command.range(of: #"(^|\s)(--resume|-r|--continue|-c)(\s|=|$)"#, options: .regularExpression) != nil {
                return command
            }
            return AgentResume.claude(command, session: claudeSession(for: running, newestOfSeveral: newestOfSeveral))
        case "codex":
            if let id = codexSession(for: running) { return "codex resume " + id }
            return "codex resume --last"
        default:
            return command
        }
    }

    /// The agent's own session log for this run (Claude Code and Codex), for resuming
    /// it. The server finds the same file for the phone's transcript.
    static func sessionFile(for running: RunningCommand) -> URL? {
        guard let agent = running.agent else { return nil }
        return AgentSessionLog.file(agent: agent, directory: running.directory, startedAt: running.startedAt, seenAt: running.seenAt)
    }

    /// Claude Code's session id (the log's name): the one its hooks named, else the only
    /// one written in its folder while it ran.
    private static func claudeSession(for running: RunningCommand, newestOfSeveral: Bool) -> String? {
        guard running.agent == "claude" else { return nil }
        let candidates = AgentSessionLog.claudeFiles(directory: running.directory, startedAt: running.startedAt,
                                                     seenAt: running.seenAt, home: FileManager.default.homeDirectoryForCurrentUser)
        return AgentResume.claudeSession(named: running.sessionFile, candidates: candidates, newestOfSeveral: newestOfSeveral)
    }

    /// Codex's session id: the UUID at the end of the log's name.
    private static func codexSession(for running: RunningCommand) -> String? {
        guard running.agent == "codex", let newest = sessionFile(for: running) else { return nil }
        let name = newest.deletingPathExtension().lastPathComponent
        return name.range(of: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#, options: .regularExpression)
            .map { String(name[$0]) }
    }
}
