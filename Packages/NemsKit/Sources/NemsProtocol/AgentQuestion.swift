import Foundation

/// What an agent is asking, as its hooks report it: the whole question with every
/// choice, however little of it fits the pane on screen. The phone shows it and answers
/// by typing, as in the terminal.
public struct AgentQuestion: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Questions with choices (Claude Code's AskUserQuestion).
        case question
        /// May it run this tool ("Bash", the command).
        case permission
        /// Approve this plan (Claude Code's ExitPlanMode).
        case plan
    }

    public struct Option: Codable, Sendable, Equatable {
        public var label: String
        public var detail: String?

        public init(label: String, detail: String? = nil) {
            self.label = label
            self.detail = detail
        }
    }

    public struct Item: Codable, Sendable, Equatable {
        public var text: String
        /// Its short name ("Fruit"), on the tab above the question.
        public var header: String?
        /// Choices are ticked, several at once.
        public var multiSelect: Bool
        public var options: [Option]

        public init(text: String, header: String? = nil, multiSelect: Bool = false, options: [Option]) {
            self.text = text
            self.header = header
            self.multiSelect = multiSelect
            self.options = options
        }
    }

    public var kind: Kind
    /// For `question`: asked one after the other.
    public var questions: [Item]
    /// For `permission`: the tool ("Bash", "Edit", "mcp__github__create_issue").
    public var tool: String?
    /// For `permission`: what it would do (the command, the file, the address).
    public var detail: String?
    /// For `plan`: the plan, in Markdown.
    public var plan: String?
    public var askedAt: Date

    public init(kind: Kind, questions: [Item] = [], tool: String? = nil, detail: String? = nil, plan: String? = nil, askedAt: Date = Date()) {
        self.kind = kind
        self.questions = questions
        self.tool = tool
        self.detail = detail
        self.plan = plan
        self.askedAt = askedAt
    }
}

/// One run of an agent hook (`nems hook`, fed the hook's JSON on standard input), and
/// what it means for the pane's question.
public enum AgentHookEvent: Codable, Equatable, Sendable {
    /// The agent is asking this.
    case ask(AgentQuestion)
    /// It moved on: what it asked is answered. With a tool: only a question about that
    /// tool is (it ran, or failed); another tool finishing, say a subagent's, says nothing
    /// about it.
    case clear(tool: String?)
    /// The agent itself (not a subagent) started another tool: a question or plan it
    /// asked is behind it, answered, even if the hook saying so never came.
    case movedOn(tool: String)
    /// Nothing to do with questions.
    case ignore
    /// The log file of the session the agent runs (Claude Code's and Grok's
    /// `transcript_path`), for the phone's chat: exact where the folder alone can't tell
    /// two sessions apart.
    case transcript(path: String)

    /// The session log a hook names, from the hooks that only the main session runs
    /// (a prompt submitted, a session starting), so a subagent's log never replaces it.
    public static func transcriptPath(_ data: Data) -> String? {
        guard let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = input["hook_event_name"] as? String, event == "UserPromptSubmit" || event == "SessionStart",
              let path = input["transcript_path"] as? String, path.hasPrefix("/") else { return nil }
        return path
    }

    /// The longest detail or plan kept; past this the phone shows the terminal anyway.
    static let longest = 20_000

    /// From Claude Code's hook input (code.claude.com/docs/en/hooks).
    public static func claudeCode(_ data: Data) -> AgentHookEvent {
        guard let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = input["hook_event_name"] as? String else { return .ignore }
        let tool = input["tool_name"] as? String
        let toolInput = input["tool_input"] as? [String: Any] ?? [:]
        switch event {
        case "PreToolUse", "PermissionRequest":
            switch tool {
            case "AskUserQuestion":
                return question(from: toolInput).map { .ask($0) } ?? .ignore
            case "ExitPlanMode":
                let plan = (toolInput["plan"] as? String).map { String($0.prefix(longest)) }
                return .ask(AgentQuestion(kind: .plan, plan: plan))
            case let tool? where event == "PermissionRequest":
                return .ask(AgentQuestion(kind: .permission, tool: tool, detail: detail(of: tool, input: toolInput)))
            case let tool? where (input["agent_id"] as? String ?? "").isEmpty:
                // Only a subagent's hooks carry `agent_id`: its tools run while the
                // question waits, the agent's own don't.
                return .movedOn(tool: tool)
            default:
                return .ignore
            }
        case "PostToolUse", "PostToolUseFailure":
            return .clear(tool: tool)
        case "UserPromptSubmit", "Stop", "SessionStart", "SessionEnd":
            return .clear(tool: nil)
        default:
            return .ignore
        }
    }

    /// From Grok Build's hook input (~/.grok/docs/user-guide/10-hooks.md): the same as
    /// Claude Code's, with Claude's snake_case keys alongside its own camelCase ones, and
    /// its own tool names (`ask_user_question`, `exit_plan_mode`), named here as Claude's
    /// so a question clears the same way. Its plan is a file the hook doesn't get, and
    /// permission prompts come as a bare notification: the screen shows those.
    public static func grok(_ data: Data) -> AgentHookEvent {
        guard let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = input["hook_event_name"] as? String else { return .ignore }
        let tool = (input["tool_name"] as? String).map(grokToolName)
        let toolInput = input["tool_input"] as? [String: Any] ?? [:]
        switch event {
        case "PreToolUse":
            switch tool {
            case "AskUserQuestion": return question(from: toolInput).map { .ask($0) } ?? .ignore
            case "ExitPlanMode": return .ask(AgentQuestion(kind: .plan))
            default: return .ignore
            }
        case "PostToolUse", "PostToolUseFailure", "PermissionDenied":
            return .clear(tool: tool)
        case "UserPromptSubmit", "Stop", "StopCancelled", "StopFailure", "SessionEnd":
            return .clear(tool: nil)
        default:
            return .ignore
        }
    }

    /// Grok's names for the tools a question is about, as Claude Code's.
    static func grokToolName(_ name: String) -> String {
        switch name {
        case "ask_user_question": "AskUserQuestion"
        case "exit_plan_mode": "ExitPlanMode"
        default: name
        }
    }

    private static func question(from input: [String: Any]) -> AgentQuestion? {
        guard let raw = input["questions"] as? [[String: Any]] else { return nil }
        let items: [AgentQuestion.Item] = raw.compactMap { question in
            guard let text = question["question"] as? String else { return nil }
            let options = (question["options"] as? [[String: Any]] ?? []).compactMap { option -> AgentQuestion.Option? in
                guard let label = option["label"] as? String else { return nil }
                let detail = (option["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return AgentQuestion.Option(label: label, detail: detail)
            }
            return AgentQuestion.Item(text: text, header: question["header"] as? String,
                                      multiSelect: question["multiSelect"] as? Bool ?? question["multi_select"] as? Bool ?? false,
                                      options: options)
        }
        return items.isEmpty ? nil : AgentQuestion(kind: .question, questions: items)
    }

    /// Whether `.clear(tool:)` ends `question`.
    /// The agent started `tool` with this asked: a question or a plan is answered by
    /// then (it waits on them). Not a permission prompt: parallel tools start while one
    /// waits.
    public static func movedOn(from question: AgentQuestion, to tool: String) -> Bool {
        switch question.kind {
        case .question: tool != "AskUserQuestion"
        case .plan: tool != "ExitPlanMode"
        case .permission: false
        }
    }

    public static func clears(_ question: AgentQuestion, tool: String?) -> Bool {
        guard let tool else { return true }
        switch question.kind {
        case .question: return tool == "AskUserQuestion"
        case .plan: return tool == "ExitPlanMode"
        case .permission: return tool == question.tool
        }
    }

    /// What the tool would do, in a line or a few: the command, the file, the address.
    static func detail(of tool: String, input: [String: Any]) -> String? {
        let keys = ["command", "file_path", "notebook_path", "url", "query", "pattern", "path", "prompt"]
        let main = keys.lazy.compactMap { input[$0] as? String }.first
        var text: String?
        if let main {
            text = main
            if let description = input["description"] as? String, !description.isEmpty, tool == "Bash" {
                text = description + "\n" + main
            }
        } else if !input.isEmpty,
                  let json = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys]) {
            text = String(decoding: json, as: UTF8.self)
        }
        return text.map { String($0.prefix(longest)) }
    }
}
