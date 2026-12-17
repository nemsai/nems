import Foundation
import Darwin
import NemsProtocol
import NemsRemote

/// `nems scheduled-run`: runs the agent of a scheduled task (`NEMS_RUN_SPEC`) on its
/// prompt, without its interactive screen. Claude Code's progress comes as JSON and is
/// written out as readable lines ("● Read Package.swift"), so the kept output reads like
/// a log; other agents print their own.
enum ScheduledRunCLI {
    static func run() -> Never {
        let environment = ProcessInfo.processInfo.environment
        guard let json = environment["NEMS_RUN_SPEC"],
              let spec = try? JSONDecoder().decode(AgentRunSpec.self, from: Data(json.utf8)) else {
            FileHandle.standardError.write(Data("nems: scheduled-run is for scheduled tasks.\n".utf8))
            exit(2)
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = AgentRunSpec.arguments(agent: spec.agent, prompt: spec.prompt)
        guard spec.agent == "claude" else { execute(arguments) }

        var claude = arguments + ["--output-format", "stream-json", "--verbose"]
        var childEnvironment = environment
        childEnvironment.removeValue(forKey: "NEMS_RUN_SPEC")
        if spec.ifAsks != .rulesOnly, let bin = environment["NEMS_BIN"] {
            // Whatever its rules don't allow is asked through Nems (`nems approvals`).
            let server: [String: Any] = ["type": "stdio", "command": bin + "/nems", "args": ["approvals"]]
            if let config = try? JSONSerialization.data(withJSONObject: ["mcpServers": ["nems_run": server]], options: [.withoutEscapingSlashes]) {
                claude += ["--mcp-config", String(decoding: config, as: UTF8.self),
                           "--permission-prompt-tool", "mcp__nems_run__approve"]
            }
            if case .wait(let minutes) = spec.ifAsks {
                // The question may wait that long for an answer.
                childEnvironment["MCP_TOOL_TIMEOUT"] = String((minutes + 5) * 60_000)
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = claude
        process.environment = childEnvironment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.standardError
        do {
            try process.run()
        } catch {
            print("Couldn't start Claude Code: \(error.localizedDescription)")
            exit(127)
        }
        var formatter = ClaudeStreamFormatter(directory: FileManager.default.currentDirectoryPath)
        let reader = pipe.fileHandleForReading
        var pending = Data()
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                for text in formatter.lines(for: Data(line)) { print(text) }
            }
        }
        if !pending.isEmpty { for text in formatter.lines(for: pending) { print(text) } }
        process.waitUntilExit()
        let status = process.terminationStatus
        exit(status == 0 && formatter.isError ? 1 : status)
    }

    /// Replaces this process with the agent, found on the PATH.
    private static func execute(_ arguments: [String]) -> Never {
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        execvp(arguments[0], &argv)
        print("\(arguments[0]): command not found")
        exit(127)
    }
}

/// Claude Code's `--output-format stream-json` as lines a person reads.
struct ClaudeStreamFormatter {
    let directory: String
    private(set) var isError = false
    private var lastText: String?

    init(directory: String) {
        self.directory = directory
    }

    mutating func lines(for data: Data) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(decoding: data, as: UTF8.self)
            return text.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [text]
        }
        switch object["type"] as? String {
        case "assistant":
            let content = (object["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return content.flatMap { item -> [String] in
                switch item["type"] as? String {
                case "text":
                    let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return [] }
                    lastText = text
                    return Self.bulleted(text)
                case "tool_use":
                    let name = item["name"] as? String ?? "tool"
                    let input = item["input"] as? [String: Any] ?? [:]
                    return ["● " + Self.describe(name, input: input, directory: directory)]
                default:
                    return []
                }
            }
        case "user":
            let content = (object["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return content.compactMap { item in
                guard item["type"] as? String == "tool_result", item["is_error"] as? Bool == true else { return nil }
                let text: String
                if let string = item["content"] as? String {
                    text = string
                } else {
                    text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: " ")
                }
                let first = text.split(separator: "\n").first.map(String.init) ?? text
                return "  ✗ " + String(first.prefix(200))
            }
        case "result":
            var lines: [String] = []
            let result = (object["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !result.isEmpty, result != lastText {
                lines.append("")
                lines += result.components(separatedBy: "\n")
            }
            for denial in object["permission_denials"] as? [[String: Any]] ?? [] {
                let name = denial["tool_name"] as? String ?? "a tool"
                let input = denial["tool_input"] as? [String: Any] ?? [:]
                lines.append("✗ Refused: " + Self.describe(name, input: input, directory: directory))
            }
            if object["is_error"] as? Bool == true {
                isError = true
                lines.append("✗ Claude Code stopped with an error (\(object["subtype"] as? String ?? "error"))")
            }
            return lines
        default:
            return []
        }
    }

    /// "● First line" then the rest indented under it.
    static func bulleted(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first else { return [] }
        return ["● " + first] + lines.dropFirst().map { $0.isEmpty ? "" : "  " + $0 }
    }

    /// "Read Package.swift", "$ swift build · Build the package".
    static func describe(_ name: String, input: [String: Any], directory: String?) -> String {
        switch AgentFeedReader.claudeTool(name, input: input, directory: directory) {
        case .toolCall(let title, let detail, _):
            return detail.map { "\(title) · \($0)" } ?? title
        case .edit(let path, let added, let removed, _):
            return "Edited \(path) (+\(added) −\(removed))"
        case .agentMessage(let text), .userMessage(let text):
            return String((text.split(separator: "\n").first.map(String.init) ?? name).prefix(200))
        case .approval(let title, _, _):
            return title
        case .image, .unknown:
            return name
        }
    }
}

/// `nems approvals`: an MCP server with one tool, `approve`, that Claude Code calls
/// (`--permission-prompt-tool`) when a scheduled run wants something its approval rules
/// don't allow. The server asks the user and the answer comes back here, maybe much later.
enum ScheduledApprovalsMCP {
    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = message["method"] as? String, let id = message["id"] else { continue }
            let params = message["params"] as? [String: Any] ?? [:]
            func reply(_ result: Any) {
                write(["jsonrpc": "2.0", "id": id, "result": result])
            }
            switch method {
            case "initialize":
                reply([
                    "protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "nems-scheduled-run", "version": "1.0"],
                ])
            case "ping":
                reply([String: Any]())
            case "tools/list":
                reply(["tools": [[
                    "name": "approve",
                    "description": "Asks the Nems user to allow a tool use in a scheduled run.",
                    "inputSchema": [
                        "type": "object",
                        "properties": [
                            "tool_name": ["type": "string"],
                            "input": ["type": "object"],
                            "tool_use_id": ["type": "string"],
                        ],
                        "required": ["tool_name", "input"],
                    ],
                ]]])
            case "tools/call":
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let tool = arguments["tool_name"] as? String ?? "a tool"
                let input = arguments["input"] as? [String: Any] ?? [:]
                let (allow, reason) = ask(tool: tool, input: input)
                let decision: [String: Any] = allow
                    ? ["behavior": "allow", "updatedInput": input]
                    : ["behavior": "deny", "message": reason ?? "The user refused this."]
                let text = (try? JSONSerialization.data(withJSONObject: decision, options: [.withoutEscapingSlashes]))
                    .map { String(decoding: $0, as: UTF8.self) } ?? #"{"behavior":"deny","message":"Nems couldn't answer."}"#
                reply(["content": [["type": "text", "text": text]]])
            default:
                write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
            }
        }
        exit(0)
    }

    /// Asks the server, and waits for the user's answer (the server gives up first).
    private static func ask(tool: String, input: [String: Any]) -> (Bool, String?) {
        let environment = ProcessInfo.processInfo.environment
        guard let run = environment["NEMS_SCHEDULED_RUN"].flatMap(UUID.init(uuidString:)) else {
            return (false, "Not a scheduled run.")
        }
        let socket = environment["NEMS_SOCKET_PATH"] ?? environment["NEMS_SOCKET"] ?? NemsPaths.socket.path
        guard let fd = try? UnixSocket.connect(path: socket) else { return (false, "Couldn't reach Nems.") }
        let connection = BlockingFrames(fd: fd)
        defer { connection.close() }
        let detail = ClaudeStreamFormatter.describe(tool, input: input, directory: FileManager.default.currentDirectoryPath)
        let requestID = UUID()
        do {
            try connection.send(.message(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "nems-approvals")))
            try connection.send(.message(ClientMessage.scheduler(.ask(requestID: requestID, runID: run, tool: tool, detail: detail))))
        } catch {
            return (false, "Couldn't reach Nems.")
        }
        let deadline = Date().addingTimeInterval(2 * 86_400)
        while let frame = try? connection.receive(until: deadline) {
            guard let message = try? frame.decodeMessage(ServerMessage.self) else { continue }
            if case .scheduler(.approval(let id, let allow, let reason)) = message, id == requestID {
                return (allow, reason)
            }
        }
        return (false, "Nems didn't answer.")
    }

    private static func write(_ object: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
}
