import Foundation

/// The coding agents Nems recognizes, and how to tell them apart from other processes.
///
/// The list, aliases and wrapper rules follow herdr's agent detection
/// (https://github.com/herdrdev/herdr, Apache-2.0).
public enum AgentCatalog {
    /// Canonical agent ids, as used by the detection manifests.
    public static let all: [String] = [
        "amp", "agy", "claude", "cline", "codex", "cursor", "devin", "droid", "gemini", "grok",
        "hermes", "kilo", "kimi", "kiro", "letta", "maki", "mastracode", "muse", "omp",
        "opencode", "copilot", "pi", "qodercli", "qwen",
    ]

    /// Name shown in the UI.
    public static func displayName(for id: String) -> String {
        switch canonicalID(id) ?? id {
        case "amp": "Amp"
        case "agy": "Antigravity"
        case "claude": "Claude Code"
        case "cline": "Cline"
        case "codex": "Codex"
        case "cursor": "Cursor Agent"
        case "devin": "Devin"
        case "droid": "Droid"
        case "gemini": "Gemini CLI"
        case "grok": "Grok"
        case "hermes": "Hermes"
        case "kilo": "Kilo Code"
        case "kimi": "Kimi Code"
        case "kiro": "Kiro"
        case "letta": "Letta Code"
        case "maki": "Maki"
        case "mastracode": "MastraCode"
        case "muse": "Muse"
        case "omp": "OMP"
        case "opencode": "OpenCode"
        case "copilot": "GitHub Copilot"
        case "pi": "Pi"
        case "qodercli": "Qoder"
        case "qwen": "Qwen Code"
        default: id
        }
    }

    /// The canonical id for a process name or label (e.g. "claude-code" → "claude").
    public static func canonicalID(_ name: String) -> String? {
        let lower = normalized(basename(name))
        switch lower {
        case "pi": return "pi"
        case "claude", "claude-code": return "claude"
        case "codex": return "codex"
        case "gemini": return "gemini"
        case "cursor", "cursor-agent": return "cursor"
        case "devin", "devin-cli", "devin cli": return "devin"
        case "agy", "antigravity", "antigravity-cli": return "agy"
        case "cline", ".cline": return "cline"
        case "omp": return "omp"
        case "mastracode", "mastra-code", "mastra code": return "mastracode"
        case "opencode", "opencode2", "open-code": return "opencode"
        case "copilot", "github-copilot", "ghcs": return "copilot"
        case "kimi", "kimi-code", "kimi code": return "kimi"
        case "kiro", "kiro-cli": return "kiro"
        case "droid": return "droid"
        case "amp", "amp-local": return "amp"
        case "grok", "grok-build": return "grok"
        case "hermes", "hermes-agent": return "hermes"
        case "kilo", "kilo-code", "kilo code": return "kilo"
        case "qodercli", "qoderclicn", "qoder", "qodercn": return "qodercli"
        case "qwen", "qwen-code", "qwen code": return "qwen"
        case "letta", "letta-code", "letta code": return "letta"
        case "maki": return "maki"
        case "muse", "muse-code", "muse-cli": return "muse"
        default:
            // Muse ships versioned binaries such as "muse-1.4.2".
            if lower.hasPrefix("muse-"), lower.dropFirst(5).first?.isNumber == true { return "muse" }
            return nil
        }
    }

    /// A process in the terminal's foreground job.
    public struct Process: Sendable {
        public var pid: Int32
        /// Executable name from the kernel (`p_comm`).
        public var name: String
        /// Command-line arguments, including argv[0], when readable.
        public var arguments: [String]

        public init(pid: Int32, name: String, arguments: [String]) {
            self.pid = pid
            self.name = name
            self.arguments = arguments
        }
    }

    /// Which agent, if any, runs in a foreground job. The process group leader wins;
    /// otherwise the process whose agent name was unwrapped from a runtime or shell.
    public static func identify(foregroundGroup groupID: Int32, processes: [Process]) -> String? {
        if let leader = processes.first(where: { $0.pid == groupID }), let id = identify(leader) {
            return id
        }
        var best: (score: Int, id: String)?
        for process in processes {
            guard let id = identify(process) else { continue }
            let score = isRuntimeOrShell(process.name) ? 1 : 2
            if best == nil || score > best!.score { best = (score, id) }
        }
        return best?.id
    }

    /// The agent one process is, looking through `node`, `bun`, `python` and shell wrappers.
    public static func identify(_ process: Process) -> String? {
        let argv0 = process.arguments.first.map(basename) ?? process.name
        if !isRuntimeOrShell(argv0), let id = canonicalID(argv0) ?? canonicalID(process.name) {
            // Letta's helper processes are not the interactive agent.
            if id == "letta", !isInteractiveLetta(process.arguments) { return nil }
            return id
        }
        let runtime = normalized(isRuntimeOrShell(argv0) ? argv0 : process.name)
        guard isRuntimeOrShell(runtime) else { return nil }
        let id: String?
        switch runtime {
        case "node", "bun", "deno":
            id = cursorBundledNode(process.arguments) ?? scriptArgument(process.arguments, evalFlags: ["-e", "--eval", "-p", "--print"])
        case "sh", "bash", "zsh", "fish":
            id = scriptArgument(process.arguments, evalFlags: ["-c"])
        case let python where python.hasPrefix("python"):
            id = scriptArgument(process.arguments, evalFlags: ["-c"], moduleFlags: ["-m"])
        default:
            id = nil
        }
        if id == "letta", !isInteractiveLetta(process.arguments) { return nil }
        return id
    }

    // MARK: - Helpers

    private static func isRuntimeOrShell(_ name: String) -> Bool {
        let lower = normalized(basename(name))
        return lower.hasPrefix("python") || ["sh", "bash", "zsh", "fish", "tmux", "node", "bun", "deno"].contains(lower)
    }

    /// The first script path after the runtime's own flags, resolved to an agent.
    private static func scriptArgument(_ arguments: [String], evalFlags: [String], moduleFlags: [String] = []) -> String? {
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                return index + 1 < arguments.count ? agentFromPath(arguments[index + 1]) : nil
            }
            if evalFlags.contains(where: { argument == $0 || argument.hasPrefix($0 + "=") }) { return nil }
            if moduleFlags.contains(argument) {
                // `python -m hermes_cli` style: the module names the agent.
                return index + 1 < arguments.count ? canonicalID(arguments[index + 1].components(separatedBy: ".").first ?? "") : nil
            }
            if argument.hasPrefix("-") {
                if ["-r", "--require", "--loader", "--import", "--experimental-loader", "--inspect-port", "-W", "-X", "-S", "-L", "-o"].contains(argument) {
                    index += 1
                }
                index += 1
                continue
            }
            return agentFromPath(argument)
        }
        return nil
    }

    /// Cursor ships its own node: `…/cursor-agent/versions/<v>/node …/index.js`.
    private static func cursorBundledNode(_ arguments: [String]) -> String? {
        guard arguments.count >= 2, basename(arguments[1]).lowercased() == "index.js" else { return nil }
        let components = arguments[1].split(separator: "/").map { $0.lowercased() }
        guard let versions = components.lastIndex(of: "versions"), versions > 0,
              components[versions - 1] == "cursor-agent" else { return nil }
        return "cursor"
    }

    private static func agentFromPath(_ token: String) -> String? {
        let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if let id = canonicalID(trimmed) { return id }
        // Scripts like `…/node_modules/@qwen-code/qwen-code/cli.js`: try the package folders.
        for component in trimmed.split(separator: "/").reversed().dropFirst().prefix(3) {
            if let id = canonicalID(String(component)) { return id }
        }
        return nil
    }

    /// Letta's interactive entry point, not its background helpers.
    private static func isInteractiveLetta(_ arguments: [String]) -> Bool {
        !arguments.contains { ["server", "--server", "daemon", "--daemon", "mcp"].contains($0) }
    }

    static func basename(_ path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    static func normalized(_ name: String) -> String {
        var lower = name.trimmingCharacters(in: .whitespaces).lowercased()
        for suffix in [".exe", ".cmd", ".bat", ".ps1", ".js"] where lower.hasSuffix(suffix) {
            lower.removeLast(suffix.count)
            break
        }
        return lower
    }
}
