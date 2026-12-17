import Foundation
import ImageIO

/// The readable feed of an agent pane (spec 7.3): what the user said, what the agent
/// answered, the commands it ran and the files it changed, read from the agent's own
/// session log (Claude Code's `~/.claude/projects/…/<id>.jsonl`, Codex's
/// `~/.codex/sessions/…/rollout-….jsonl`, Grok's `~/.grok/sessions/…/<id>/updates.jsonl`). Unknown record types are skipped, so a newer
/// agent version shows less rather than failing.
public enum AgentFeedReader {
    /// The most items one answer carries: the end of the session.
    public static let maxItems = 150
    /// How much of the end of the log is read (logs grow to many megabytes).
    static let window: UInt64 = 4 * 1024 * 1024

    /// The last items of the log at `url`. `agent` is the catalog id ("claude", "codex", "grok");
    /// `directory` is the pane's folder, for showing paths relative to it.
    public static func feed(fromFileAt url: URL, agent: String, directory: String?) -> [RemoteFeedItem] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > window ? size - window : 0
        try? handle.seek(toOffset: start)
        var data = (try? handle.readToEnd()) ?? Data()
        // Started mid-line: skip to the next whole one.
        if start > 0, let newline = data.firstIndex(of: 0x0A) { data = Data(data[data.index(after: newline)...]) }
        return feed(fromLines: data, agent: agent, directory: directory)
    }

    /// The items in a log's lines (JSON, one record per line).
    public static func feed(fromLines data: Data, agent: String, directory: String?) -> [RemoteFeedItem] {
        let lines = data.split(separator: 0x0A).compactMap { line -> [String: Any]? in
            (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
        }
        let items = switch agent {
        case "codex": codex(lines, directory: directory)
        case "grok": grok(lines, directory: directory)
        default: claude(lines, directory: directory)
        }
        return Array(items.suffix(maxItems))
    }

    // MARK: - Claude Code

    static func claude(_ records: [[String: Any]], directory: String?) -> [RemoteFeedItem] {
        var items: [RemoteFeedItem] = []
        var toolItems: [String: Int] = [:]
        var toolNames: [String: String] = [:]
        /// The last message typed while the agent was busy, in case it's logged again.
        var lastQueued: (text: String, at: Date)?
        /// A message logged as typed, unless it's the queued one again just after.
        func appendUserMessage(_ text: String, id: String, at: Date) {
            if let queued = lastQueued, queued.text == text, abs(at.timeIntervalSince(queued.at)) < 60 {
                lastQueued = nil
                return
            }
            items.append(RemoteFeedItem(id: id, at: at, content: .userMessage(text)))
        }
        for record in records {
            // Typed while the agent was working: logged as an attachment it took in
            // mid-turn, not as a message of its own.
            if record["type"] as? String == "attachment", let text = claudeQueuedMessage(record) {
                let at = date(record["timestamp"])
                items.append(RemoteFeedItem(id: record["uuid"] as? String ?? UUID().uuidString, at: at, content: .userMessage(text)))
                lastQueued = (text, at)
                continue
            }
            guard let type = record["type"] as? String, type == "user" || type == "assistant",
                  record["isSidechain"] as? Bool != true, record["isMeta"] as? Bool != true,
                  let message = record["message"] as? [String: Any] else { continue }
            let at = date(record["timestamp"])
            let uuid = record["uuid"] as? String ?? UUID().uuidString
            if let text = message["content"] as? String {
                if type == "user", let text = userText(text) {
                    appendUserMessage(text, id: uuid, at: at)
                }
                continue
            }
            guard let blocks = message["content"] as? [[String: Any]] else { continue }
            for (index, block) in blocks.enumerated() {
                let id = "\(uuid)-\(index)"
                switch block["type"] as? String {
                case "text":
                    guard let text = (block["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
                    if type == "assistant" {
                        items.append(RemoteFeedItem(id: id, at: at, content: .agentMessage(clip(text, 6000))))
                    } else if let text = userText(text) {
                        appendUserMessage(text, id: id, at: at)
                    }
                case "tool_use" where type == "assistant":
                    let name = block["name"] as? String ?? "Tool"
                    let content = claudeTool(name, input: block["input"] as? [String: Any] ?? [:], directory: directory)
                    if let toolID = block["id"] as? String {
                        toolItems[toolID] = items.count
                        toolNames[toolID] = name
                    }
                    items.append(RemoteFeedItem(id: id, at: at, content: content))
                case "image" where type == "user":
                    // Attached to their message ("[Image #1]").
                    items.append(RemoteFeedItem(id: id, at: at, content: claudeImage(block, fromUser: true)))
                case "tool_result" where block["is_error"] as? Bool != true:
                    // What the agent looked at: an image file it read, a screenshot.
                    for (number, image) in claudeImageBlocks(in: block).enumerated() {
                        items.append(RemoteFeedItem(id: "\(id)-\(number)", at: at, content: claudeImage(image, fromUser: false)))
                    }
                    // The user's side of a question or a plan: what they picked.
                    guard let toolID = block["tool_use_id"] as? String,
                          let reply = claudeReply(to: toolNames[toolID], result: resultText(block["content"])) else { continue }
                    items.append(RemoteFeedItem(id: id, at: at, content: .userMessage(reply)))
                case "tool_result":
                    // A failed tool turns its row red, with the error.
                    guard block["is_error"] as? Bool == true, let toolID = block["tool_use_id"] as? String,
                          let index = toolItems[toolID] else { continue }
                    // A plan or question turned down: say so (what the user said instead
                    // follows as their message).
                    if let declined = ["ExitPlanMode": "Kept planning", "AskUserQuestion": "Didn't answer"][toolNames[toolID] ?? ""] {
                        items.append(RemoteFeedItem(id: id, at: at, content: .userMessage(declined)))
                        continue
                    }
                    let error = firstLine(resultText(block["content"]))
                    switch items[index].content {
                    case .toolCall(let title, let detail, _):
                        items[index].content = .toolCall(title: title, detail: error ?? detail, isError: true)
                    case .edit(let path, _, _, _):
                        items[index].content = .toolCall(title: "Couldn't edit \(path)", detail: error, isError: true)
                    default: break
                    }
                default:
                    continue
                }
            }
        }
        return items
    }

    public static func claudeTool(_ name: String, input: [String: Any], directory: String?) -> RemoteFeedItem.Content {
        func string(_ key: String) -> String? { (input[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let path = string("file_path").map { relative($0, to: directory) }
        switch name {
        case "Bash":
            return .toolCall(title: "$ " + clip(firstLine(string("command")) ?? "", 300), detail: string("description"), isError: false)
        case "Read":
            return .toolCall(title: "Read \(path ?? "a file")", detail: nil, isError: false)
        case "Edit":
            return edit(path ?? "a file", old: string("old_string") ?? "", new: string("new_string") ?? "")
        case "MultiEdit":
            let edits = input["edits"] as? [[String: Any]] ?? []
            return edit(path ?? "a file",
                        old: edits.compactMap { $0["old_string"] as? String }.joined(separator: "\n"),
                        new: edits.compactMap { $0["new_string"] as? String }.joined(separator: "\n"))
        case "Write":
            return edit(path ?? "a file", old: "", new: string("content") ?? "")
        case "NotebookEdit":
            return .toolCall(title: "Edited \(string("notebook_path").map { relative($0, to: directory) } ?? "a notebook")", detail: nil, isError: false)
        case "Grep":
            return .toolCall(title: "Searched for “\(clip(string("pattern") ?? "", 120))”", detail: string("path").map { relative($0, to: directory) }, isError: false)
        case "Glob":
            return .toolCall(title: "Looked for \(clip(string("pattern") ?? "files", 120))", detail: nil, isError: false)
        case "WebFetch":
            return .toolCall(title: "Opened \(clip(string("url") ?? "a page", 160))", detail: nil, isError: false)
        case "WebSearch":
            return .toolCall(title: "Searched the web for “\(clip(string("query") ?? "", 120))”", detail: nil, isError: false)
        case "Task", "Agent":
            return .toolCall(title: "Started an agent", detail: string("description"), isError: false)
        case "AskUserQuestion":
            // The question and its choices, as Claude asked them; the answer follows.
            let questions = input["questions"] as? [[String: Any]] ?? []
            let text = questions.map { question -> String in
                let header = (question["header"] as? String).map { "**\($0)** · " } ?? ""
                let options = (question["options"] as? [[String: Any]] ?? []).compactMap { option -> String? in
                    guard let label = option["label"] as? String else { return nil }
                    let detail = (option["description"] as? String).map { " — \($0)" } ?? ""
                    return "• \(label)\(detail)"
                }
                return ([header + (question["question"] as? String ?? "")] + options).joined(separator: "\n")
            }.joined(separator: "\n\n")
            return text.isEmpty ? .toolCall(title: "Asked a question", detail: nil, isError: false) : .agentMessage(clip(text, 6000))
        case "ExitPlanMode":
            guard let plan = string("plan") else { return .toolCall(title: "Finished planning", detail: nil, isError: false) }
            return .agentMessage(clip("**Plan**\n\n" + plan, 6000))
        case "TodoWrite":
            let todos = input["todos"] as? [[String: Any]] ?? []
            let done = todos.filter { $0["status"] as? String == "completed" }.count
            return .toolCall(title: "Updated the to-do list", detail: todos.isEmpty ? nil : "\(done) of \(todos.count) done", isError: false)
        default:
            let shown = name.hasPrefix("mcp__") ? name.split(separator: "_").last.map(String.init) ?? name : name
            return .toolCall(title: "Used \(shown)", detail: nil, isError: false)
        }
    }

    /// What the user chose, from a question's or a plan's result; nil for other tools.
    static func claudeReply(to tool: String?, result: String?) -> String? {
        switch tool {
        case "AskUserQuestion":
            // …answered: "Which way?"="Delete the test", "Where?"="Here". You can now…
            guard let result else { return nil }
            let answers = result.matches(of: /"[^"]*"="([^"]*)"/).map { String($0.output.1) }
            return answers.isEmpty ? nil : answers.joined(separator: "\n")
        case "ExitPlanMode":
            return "Approved the plan"
        default:
            return nil
        }
    }

    /// What the user typed; nil for what Claude Code adds to the conversation itself
    /// (reminders, command output). A slash command shows as typed.
    /// A message the person typed while Claude Code was working: an attachment of type
    /// `queued_command` in prompt mode. Not the ones from background tasks or other
    /// agents, which aren't the person's words.
    static func claudeQueuedMessage(_ record: [String: Any]) -> String? {
        guard record["isSidechain"] as? Bool != true,
              let attachment = record["attachment"] as? [String: Any],
              attachment["type"] as? String == "queued_command",
              attachment["commandMode"] as? String == "prompt",
              attachment["isMeta"] as? Bool != true else { return nil }
        let origin = (attachment["origin"] as? [String: Any])?["kind"] as? String
        guard origin == nil || origin == "human" else { return nil }
        let text: String
        if let prompt = attachment["prompt"] as? String {
            text = prompt
        } else if let blocks = attachment["prompt"] as? [[String: Any]] {
            text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        } else {
            return nil
        }
        return userText(text)
    }

    static func userText(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: #"<command-name>([^<]*)</command-name>"#, options: .regularExpression) {
            let command = text[range].replacingOccurrences(of: "<command-name>", with: "").replacingOccurrences(of: "</command-name>", with: "")
            let args = text.range(of: #"<command-args>([^<]*)</command-args>"#, options: .regularExpression).map {
                text[$0].replacingOccurrences(of: "<command-args>", with: "").replacingOccurrences(of: "</command-args>", with: "")
            } ?? ""
            return (command + (args.isEmpty ? "" : " " + args)).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("Caveat:") else { return nil }
        if text.hasPrefix("[Request interrupted") { return nil }
        return clip(text, 4000)
    }

    // MARK: - Claude Code images

    /// The image blocks a tool's result carries (Read of a picture, a screenshot).
    static func claudeImageBlocks(in toolResult: [String: Any]) -> [[String: Any]] {
        (toolResult["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "image" }
    }

    /// An image block as a feed item: its size only, read from the picture's header.
    static func claudeImage(_ block: [String: Any], fromUser: Bool) -> RemoteFeedItem.Content {
        let size = imageData(of: block).flatMap(pixelSize)
        return .image(fromUser: fromUser, width: size?.width, height: size?.height)
    }

    /// The picture in an image block (`source.type` "base64").
    static func imageData(of block: [String: Any]) -> Data? {
        guard let source = block["source"] as? [String: Any], source["type"] as? String == "base64",
              let base64 = source["data"] as? String else { return nil }
        return Data(base64Encoded: base64)
    }

    /// The picture of the `.image` item `itemID` in the Claude Code log at `url`, from
    /// anywhere in the log (a phone may ask for one it kept after the log grew past
    /// `window`). Nil for other agents' logs and for ids that aren't an image.
    public static func image(itemID: String, fromFileAt url: URL, agent: String) -> Data? {
        guard agent != "codex", agent != "grok",
              let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        // "<record uuid>-<block>" for an attached one, "<record uuid>-<block>-<n>" for one
        // in a tool's result. The uuid has dashes of its own: it's the first 36 characters.
        guard itemID.count > 37, UUID(uuidString: String(itemID.prefix(36))) != nil else { return nil }
        let uuid = String(itemID.prefix(36))
        let indexes = itemID.dropFirst(37).split(separator: "-").compactMap { Int($0) }
        guard (1...2).contains(indexes.count) else { return nil }
        // Only the lines with the uuid are parsed: the record, and those that point at it.
        let needle = Data(uuid.utf8)
        var searchFrom = data.startIndex
        while let found = data.range(of: needle, in: searchFrom..<data.endIndex) {
            let lineStart = data[..<found.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
            let lineEnd = data[found.upperBound...].firstIndex(of: 0x0A) ?? data.endIndex
            searchFrom = lineEnd
            guard let record = (try? JSONSerialization.jsonObject(with: Data(data[lineStart..<lineEnd]))) as? [String: Any],
                  record["uuid"] as? String == uuid,
                  let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]],
                  blocks.indices.contains(indexes[0]) else { continue }
            let block = blocks[indexes[0]]
            if indexes.count == 1 {
                return block["type"] as? String == "image" ? imageData(of: block) : nil
            }
            let images = claudeImageBlocks(in: block)
            return images.indices.contains(indexes[1]) ? imageData(of: images[indexes[1]]) : nil
        }
        return nil
    }

    /// Width and height in pixels, from the picture's header.
    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        // Turned photos (EXIF orientation 5–8) show with the sides swapped.
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, orientation >= 5 { return (height, width) }
        return (width, height)
    }

    // MARK: - Codex

    /// Codex 0.16x (paginated logs) writes each finished step as an `item_completed` event:
    /// the messages, each command with its output and exit code, each file change. The raw
    /// model `response_item`s there repeat the messages and wrap commands in `exec`
    /// JavaScript, so they are read only for what no step covers (questions, the to-do
    /// list) and for older logs, which have nothing else.
    static func codex(_ records: [[String: Any]], directory: String?) -> [RemoteFeedItem] {
        let stepTypes = Set(records.compactMap { codexStep($0)?["type"] as? String })
        let paginated = !stepTypes.isDisjoint(with: ["UserMessage", "AgentMessage"])
        let hasPlans = stepTypes.contains("Plan")

        var items: [RemoteFeedItem?] = []
        var callNames: [String: String] = [:]          // call id → tool name
        var callRows: [String: Int] = [:]              // call id → its row
        var questions: [String: [[String: Any]]] = [:] // call id → what request_user_input asked
        var open: [String] = []                        // calls a step may still stand for
        var covered: Set<String> = []

        for (index, record) in records.enumerated() {
            let at = date(record["timestamp"])
            if let step = codexStep(record) {
                let type = step["type"] as? String ?? ""
                if codexToolSteps.contains(type) {
                    // The step is what the open tool calls did: show it instead of them.
                    for call in open {
                        if let row = callRows[call] { items[row] = nil }
                        covered.insert(call)
                    }
                    open.removeAll()
                }
                let id = step["id"] as? String ?? "codex-\(index)"
                for (offset, content) in codexStepContents(step, directory: directory).enumerated() {
                    items.append(RemoteFeedItem(id: offset == 0 ? id : "\(id)-\(offset)", at: at, content: content))
                }
                continue
            }
            guard record["type"] as? String == "response_item", let payload = record["payload"] as? [String: Any] else { continue }
            let callID = payload["call_id"] as? String
            let id = (payload["id"] as? String) ?? callID ?? "codex-\(index)"
            switch payload["type"] as? String {
            case "message" where !paginated:
                let text = (payload["content"] as? [[String: Any]] ?? [])
                    .compactMap { $0["text"] as? String }
                    .joined(separator: "\n")
                switch payload["role"] as? String {
                case "assistant":
                    guard let text = codexAgentText(text, hasPlans: hasPlans) else { continue }
                    items.append(RemoteFeedItem(id: id, at: at, content: .agentMessage(clip(text, 6000))))
                case "user":
                    guard let text = codexUserText(text) else { continue }
                    items.append(RemoteFeedItem(id: id, at: at, content: .userMessage(text)))
                default:
                    continue
                }
            case "function_call", "custom_tool_call", "local_shell_call":
                let name = payload["name"] as? String ?? "shell"
                let arguments = (payload["arguments"] as? String) ?? (payload["input"] as? String) ?? ""
                if let callID { callNames[callID] = name }
                switch name {
                case "wait", "sleep":
                    // Waiting on an `exec` cell or the clock: nothing to show.
                    continue
                case "request_user_input":
                    let json = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any]
                    let asked = json?["questions"] as? [[String: Any]] ?? []
                    if let callID { questions[callID] = asked }
                    let text = codexQuestionsText(asked)
                    items.append(RemoteFeedItem(id: id, at: at, content: text.isEmpty
                        ? .toolCall(title: "Asked a question", detail: nil, isError: false) : .agentMessage(clip(text, 6000))))
                    continue
                case "update_plan":
                    let json = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any]
                    let steps = json?["plan"] as? [[String: Any]] ?? []
                    let done = steps.filter { $0["status"] as? String == "completed" }.count
                    items.append(RemoteFeedItem(id: id, at: at, content: .toolCall(
                        title: "Updated the to-do list", detail: steps.isEmpty ? nil : "\(done) of \(steps.count) done", isError: false)))
                    continue
                default:
                    break
                }
                if let callID {
                    callRows[callID] = items.count
                    open.append(callID)
                }
                items.append(RemoteFeedItem(id: id, at: at, content: codexTool(name, arguments: arguments, payload: payload, directory: directory)))
            case "function_call_output", "custom_tool_call_output":
                guard let callID else { continue }
                let output = codexOutputText(payload["output"])
                if callNames[callID] == "request_user_input" {
                    // The user's side of the questions: what they picked.
                    let reply = codexAnswers(output, questions: questions[callID] ?? [])
                    items.append(RemoteFeedItem(id: payload["id"] as? String ?? "\(callID)-answer", at: at, content: .userMessage(reply)))
                    continue
                }
                guard !covered.contains(callID), let row = callRows[callID] else { continue }
                if callNames[callID] == "exec" {
                    let result = execResult(output)
                    if !result.running { open.removeAll { $0 == callID } }
                    if case .toolCall(let title, let detail, _)? = items[row]?.content, result.detail != nil || result.isError {
                        items[row]?.content = .toolCall(title: title, detail: result.detail ?? detail, isError: result.isError)
                    }
                } else {
                    open.removeAll { $0 == callID }
                }
            case "web_search_call" where !paginated:
                let action = payload["action"] as? [String: Any]
                let query = action?["query"] as? String ?? (action?["queries"] as? [String])?.first
                items.append(RemoteFeedItem(id: id, at: at, content: .toolCall(
                    title: query.map { "Searched the web for “\(clip($0, 120))”" } ?? "Searched the web", detail: nil, isError: false)))
            default:
                continue
            }
        }
        return items.compactMap { $0 }
    }

    /// The step of an `item_completed` event (Codex 0.16x), or nil.
    static func codexStep(_ record: [String: Any]) -> [String: Any]? {
        guard record["type"] as? String == "event_msg", let payload = record["payload"] as? [String: Any],
              payload["type"] as? String == "item_completed" else { return nil }
        return payload["item"] as? [String: Any]
    }

    /// Steps that report what a tool call did (and stand for the raw call).
    static let codexToolSteps: Set<String> = ["CommandExecution", "FileChange", "McpToolCall", "WebSearch", "ImageView",
                                              "DynamicToolCall", "CollabAgentToolCall", "ImageGeneration"]

    /// The rows of one finished step; none for reasoning and other inner workings.
    static func codexStepContents(_ step: [String: Any], directory: String?) -> [RemoteFeedItem.Content] {
        func string(_ key: String) -> String? { (step[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        switch step["type"] as? String {
        case "UserMessage":
            let text = (step["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            return codexUserText(text).map { [.userMessage($0)] } ?? []
        case "AgentMessage":
            let text = (step["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [.agentMessage(clip(text, 6000))]
        case "Plan":
            guard let text = string("text")?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return [] }
            return [.agentMessage(clip("**Plan**\n\n" + text, 6000))]
        case "CommandExecution":
            let command = shellCommand(step["command"] as? [String] ?? [])
            let status = string("status")
            let exitCode = step["exit_code"] as? Int
            let output = string("aggregated_output")?.replacingOccurrences(of: "\r", with: "")
            let isError = status == "failed" || status == "declined" || (exitCode ?? 0) != 0
            let detail = status == "declined" ? "Declined"
                : firstLine(output) ?? exitCode.flatMap { $0 == 0 ? nil : "Exit code \($0)" }
            return [.toolCall(title: "$ " + clip(firstLine(command) ?? "", 300), detail: detail, isError: isError)]
        case "FileChange":
            let changes = step["changes"] as? [String: Any] ?? [:]
            let status = string("status")
            return changes.keys.sorted().map { key -> RemoteFeedItem.Content in
                let change = changes[key] as? [String: Any] ?? [:]
                var path = relative(localPath(key), to: directory)
                if let moved = change["move_path"] as? String { path += " → " + relative(localPath(moved), to: directory) }
                if status == "failed" || status == "declined" {
                    return .toolCall(title: "Couldn't edit \(path)", detail: status == "declined" ? "Declined" : nil, isError: true)
                }
                switch change["type"] as? String {
                case "add": return edit(path, old: "", new: (change["content"] as? String ?? "").trimmingCharacters(in: .newlines))
                case "delete": return edit(path, old: (change["content"] as? String ?? "").trimmingCharacters(in: .newlines), new: "")
                default: return patchEdit(path, patch: change["unified_diff"] as? String ?? "")
                }
            }
        case "McpToolCall":
            let name = [string("server"), string("tool")].compactMap { $0 }.joined(separator: " ")
            let error = (step["error"] as? [String: Any])?["message"] as? String
            return [.toolCall(title: "Used \(name.isEmpty ? "a tool" : name)", detail: firstLine(error),
                              isError: string("status") == "failed" || error != nil)]
        case "WebSearch":
            let action = step["action"] as? [String: Any] ?? [:]
            if action["type"] as? String == "open_page", let url = action["url"] as? String {
                return [.toolCall(title: "Opened \(clip(url, 160))", detail: nil, isError: false)]
            }
            let query = string("query") ?? action["query"] as? String ?? (action["queries"] as? [String])?.first
            return [.toolCall(title: query.map { "Searched the web for “\(clip($0, 120))”" } ?? "Searched the web", detail: nil, isError: false)]
        case "ImageView":
            return [.toolCall(title: "Viewed \(string("path").map { relative(localPath($0), to: directory) } ?? "an image")", detail: nil, isError: false)]
        case "DynamicToolCall":
            return [.toolCall(title: "Used \(string("tool") ?? "a tool")", detail: firstLine(string("error")),
                              isError: string("status") == "failed")]
        case "ContextCompaction":
            return [.toolCall(title: "Compacted the conversation", detail: nil, isError: false)]
        default:
            return []
        }
    }

    /// What the user typed; nil for what Codex adds itself (AGENTS.md, the environment).
    static func codexUserText(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("# AGENTS.md instructions") else { return nil }
        return clip(text, 4000)
    }

    /// An answer as shown: a proposed plan (Plan mode) reads like Claude's; when the log
    /// also has the plan as its own step, it's left out here.
    static func codexAgentText(_ text: String, hasPlans: Bool) -> String? {
        var text = text
        if let match = text.firstMatch(of: /<proposed_plan>([\s\S]*?)<\/proposed_plan>/) {
            let plan = String(match.output.1).trimmingCharacters(in: .whitespacesAndNewlines)
            text.replaceSubrange(match.range, with: hasPlans ? "" : "**Plan**\n\n" + plan)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// request_user_input's questions, as Claude's AskUserQuestion shows.
    static func codexQuestionsText(_ questions: [[String: Any]]) -> String {
        questions.map { question -> String in
            let header = (question["header"] as? String).map { "**\($0)** · " } ?? ""
            let options = (question["options"] as? [[String: Any]] ?? []).compactMap { option -> String? in
                guard let label = option["label"] as? String else { return nil }
                let detail = (option["description"] as? String).map { " — \($0)" } ?? ""
                return "• \(label)\(detail)"
            }
            return ([header + (question["question"] as? String ?? "")] + options).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// What the user picked, from request_user_input's output
    /// (`{"answers":{"<id>":{"answers":["Python","user_note: …"]}}}`), in the order asked.
    static func codexAnswers(_ output: String?, questions: [[String: Any]]) -> String {
        guard let output, let json = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any],
              let answers = json["answers"] as? [String: Any] else { return "Didn't answer" }
        let asked = questions.compactMap { $0["id"] as? String }
        let ids = asked + answers.keys.sorted().filter { !asked.contains($0) }
        let lines = ids.compactMap { id -> String? in
            let picked = (answers[id] as? [String: Any])?["answers"] as? [String] ?? []
            let parts = picked.map { $0.hasPrefix("user_note: ") ? String($0.dropFirst("user_note: ".count)) : $0 }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " — ")
        }
        return lines.isEmpty ? "Didn't answer" : lines.joined(separator: "\n")
    }

    /// A tool output's text: a string, or the text items of a list.
    static func codexOutputText(_ output: Any?) -> String? {
        if let text = output as? String { return text }
        if let parts = output as? [[String: Any]] { return parts.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        if let body = output as? [String: Any] { return codexOutputText(body["content"]) }
        return nil
    }

    /// The command an `exec` script runs (`await tools.exec_command({cmd:"…"})`), if any.
    static func execScriptCommand(_ script: String) -> String? {
        if let match = script.firstMatch(of: /["']?\bcmd["']?\s*:\s*("(?:[^"\\]|\\.)*")/)
            ?? script.firstMatch(of: /exec_command\(\s*("(?:[^"\\]|\\.)*")/) {
            return (try? JSONSerialization.jsonObject(with: Data(match.output.1.utf8), options: .fragmentsAllowed)) as? String
        }
        if let match = script.firstMatch(of: /\bcmd\s*:\s*'((?:[^'\\]|\\.)*)'/) { return String(match.output.1) }
        return nil
    }

    /// How an `exec` script ended: "Script completed … Output:" then the tool's JSON
    /// (`{"exit_code":1,"output":"…"}`); "Script running with cell ID …" while it goes on.
    static func execResult(_ output: String?) -> (detail: String?, isError: Bool, running: Bool) {
        guard let output else { return (nil, false, false) }
        if output.hasPrefix("Script running") { return (nil, false, true) }
        for line in output.split(separator: "\n") where line.hasPrefix("{") {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let exitCode = json["exit_code"] as? Int else { continue }
            let text = (json["output"] as? String)?.replacingOccurrences(of: "\r", with: "")
            return (firstLine(text) ?? (exitCode == 0 ? nil : "Exit code \(exitCode)"), exitCode != 0, false)
        }
        if output.hasPrefix("Script failed") || output.hasPrefix("Script error") {
            return (firstLine(output.split(separator: "\n").dropFirst().joined(separator: "\n")), true, false)
        }
        return (nil, false, false)
    }

    /// ["bash", "-lc", "the command"] (or /bin/zsh -lc) shows as the command.
    static func shellCommand(_ parts: [String]) -> String {
        parts.count == 3 && parts[1].hasPrefix("-") ? parts[2] : parts.joined(separator: " ")
    }

    /// A path Codex wrote as a file:// URL, as a plain path.
    static func localPath(_ path: String) -> String {
        guard path.hasPrefix("file://"), let url = URL(string: path) else { return path }
        return url.path(percentEncoded: false)
    }

    /// An edit row from patch or unified-diff text: its +/- lines.
    static func patchEdit(_ path: String, patch: String) -> RemoteFeedItem.Content {
        let lines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        let preview = lines.compactMap { line -> RemoteDiff.Line? in
            if line.hasPrefix("+"), !line.hasPrefix("+++") { return RemoteDiff.Line(kind: .added, text: String(line.dropFirst())) }
            if line.hasPrefix("-"), !line.hasPrefix("---") { return RemoteDiff.Line(kind: .removed, text: String(line.dropFirst())) }
            return nil
        }
        return .edit(path: path, added: preview.filter { $0.kind == .added }.count, removed: preview.filter { $0.kind == .removed }.count,
                     preview: Array(preview.prefix(previewLines)))
    }

    static func codexTool(_ name: String, arguments: String, payload: [String: Any], directory: String?) -> RemoteFeedItem.Content {
        let json = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any]
        if name == "apply_patch" || arguments.hasPrefix("*** Begin Patch") {
            let patch = (json?["input"] as? String) ?? arguments
            let files = patch.split(separator: "\n").compactMap { line -> String? in
                for prefix in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] where line.hasPrefix(prefix) {
                    return relative(String(line.dropFirst(prefix.count)), to: directory)
                }
                return nil
            }
            return patchEdit(files.first.map { files.count > 1 ? "\($0) and \(files.count - 1) more" : $0 } ?? "files", patch: patch)
        }
        if name == "exec" {
            // Codex 0.16x runs tools from JavaScript: `await tools.exec_command({cmd:"…"})`.
            if let command = execScriptCommand(arguments) {
                return .toolCall(title: "$ " + clip(firstLine(command) ?? "", 300), detail: nil, isError: false)
            }
            if let match = arguments.firstMatch(of: /tools\.([A-Za-z0-9_]+)/) {
                let tool = String(match.output.1)
                let shown = tool.hasPrefix("mcp__") ? tool.split(separator: "_").last.map(String.init) ?? tool : tool
                return .toolCall(title: "Used \(shown)", detail: nil, isError: false)
            }
            return .toolCall(title: "Ran a script", detail: nil, isError: false)
        }
        var command: String?
        if let parts = json?["command"] as? [String] {
            command = shellCommand(parts)
        } else if let text = json?["command"] as? String ?? json?["cmd"] as? String {
            command = text
        } else if let action = payload["action"] as? [String: Any], let parts = action["command"] as? [String] {
            command = parts.joined(separator: " ")
        }
        if let command { return .toolCall(title: "$ " + clip(firstLine(command) ?? "", 300), detail: nil, isError: false) }
        return .toolCall(title: "Used \(name)", detail: nil, isError: false)
    }

    // MARK: - Grok

    /// Grok Build writes the conversation as ACP session updates, one per line
    /// (`{"timestamp":…, "method":"session/update", "params":{"update":{"sessionUpdate":…}}}`):
    /// messages streamed in chunks (joined here until something else comes), each tool
    /// call when it starts (`tool_call`, its `rawInput`) and again as it ends
    /// (`tool_call_update` with a `status` and `rawOutput`). Its thinking is left out.
    static func grok(_ records: [[String: Any]], directory: String?) -> [RemoteFeedItem] {
        var items: [RemoteFeedItem] = []
        var toolItems: [String: Int] = [:]
        var toolNames: [String: String] = [:]
        var message: (isUser: Bool, text: String, id: String, at: Date)?
        func flush() {
            guard let current = message else { return }
            message = nil
            let text = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            items.append(RemoteFeedItem(id: current.id, at: current.at,
                                        content: current.isUser ? .userMessage(clip(text, 4000)) : .agentMessage(text)))
        }
        for (index, record) in records.enumerated() {
            guard let params = record["params"] as? [String: Any], let update = params["update"] as? [String: Any],
                  let type = update["sessionUpdate"] as? String else { continue }
            let at = grokDate(record)
            switch type {
            case "user_message_chunk", "agent_message_chunk":
                let isUser = type == "user_message_chunk"
                let chunk = (update["content"] as? [String: Any])?["text"] as? String ?? ""
                if message?.isUser == isUser {
                    message?.text += chunk
                } else {
                    flush()
                    message = (isUser, chunk, "grok-\(index)", at)
                }
            case "tool_call":
                flush()
                let id = update["toolCallId"] as? String ?? "grok-\(index)"
                let name = update["title"] as? String ?? ""
                toolNames[id] = name
                toolItems[id] = items.count
                items.append(RemoteFeedItem(id: id, at: at, content: grokTool(name, input: update["rawInput"] as? [String: Any] ?? [:], directory: directory)))
            case "tool_call_update":
                guard let id = update["toolCallId"] as? String, let status = update["status"] as? String,
                      status == "completed" || status == "failed" else { continue }
                let output = update["rawOutput"] as? [String: Any]
                if toolNames[id] == "ask_user_question" {
                    flush()
                    items.append(RemoteFeedItem(id: id + "-answer", at: at, content: .userMessage(grokAnswers(output))))
                    continue
                }
                guard let index = toolItems[id], case .toolCall(let title, let detail, _) = items[index].content else { continue }
                let exitCode = output?["exit_code"] as? Int
                let failed = status == "failed" || (exitCode ?? 0) != 0
                guard failed else { continue }
                // What went wrong: the command's output past its "exit: N" line.
                let text = (output?["output_for_prompt"] as? String).map { text in
                    text.split(separator: "\n").filter { !$0.hasPrefix("exit: ") }.joined(separator: "\n")
                }
                let reason = firstLine(text) ?? exitCode.map { "Exit code \($0)" } ?? detail
                items[index].content = .toolCall(title: title, detail: reason, isError: true)
            case "turn_completed":
                flush()
            default:
                // Thinking, hook runs, plans: not shown, and they don't end a message.
                continue
            }
        }
        flush()
        return items
    }

    static func grokTool(_ name: String, input: [String: Any], directory: String?) -> RemoteFeedItem.Content {
        func string(_ keys: String...) -> String? {
            keys.lazy.compactMap { (input[$0] as? String).flatMap { $0.isEmpty ? nil : $0 } }.first
        }
        let path = string("file_path", "target_file", "path").map { relative($0, to: directory) }
        switch name {
        case "run_terminal_command", "run_terminal_cmd":
            return .toolCall(title: "$ " + clip(firstLine(string("command")) ?? "", 300), detail: string("description"), isError: false)
        case "search_replace":
            return edit(path ?? "a file", old: input["old_string"] as? String ?? "", new: input["new_string"] as? String ?? "")
        case "read_file":
            return .toolCall(title: "Read \(path ?? "a file")", detail: nil, isError: false)
        case "grep":
            return .toolCall(title: "Searched for “\(clip(string("pattern", "query") ?? "", 120))”", detail: path, isError: false)
        case "list_dir":
            return .toolCall(title: "Looked in \(path ?? string("directory").map { relative($0, to: directory) } ?? "a folder")", detail: nil, isError: false)
        case "web_search":
            return .toolCall(title: "Searched the web for “\(clip(string("query") ?? "", 120))”", detail: nil, isError: false)
        case "web_fetch":
            return .toolCall(title: "Opened \(clip(string("url") ?? "a page", 160))", detail: nil, isError: false)
        case "spawn_subagent":
            return .toolCall(title: "Started an agent", detail: string("description", "prompt").map { clip(firstLine($0) ?? $0, 200) }, isError: false)
        case "ask_user_question":
            let questions = input["questions"] as? [[String: Any]] ?? []
            let text = codexQuestionsText(questions)
            return text.isEmpty ? .toolCall(title: "Asked a question", detail: nil, isError: false) : .agentMessage(clip(text, 6000))
        case "exit_plan_mode":
            return .toolCall(title: "Finished planning", detail: nil, isError: false)
        default:
            // An MCP tool is "<server>__<tool>".
            let shown = name.components(separatedBy: "__").last.flatMap { $0.isEmpty ? nil : $0 } ?? name
            return .toolCall(title: "Used \(shown.isEmpty ? "a tool" : shown)", detail: nil, isError: false)
        }
    }

    /// What the user picked, from ask_user_question's output
    /// (`{"UserAnswered":{"answers":[{"question":…, "picked":["Cream"]}]}}`), in the order asked.
    static func grokAnswers(_ output: [String: Any]?) -> String {
        let answers = (output?["UserAnswered"] as? [String: Any])?["answers"] as? [[String: Any]] ?? []
        let lines = answers.compactMap { answer -> String? in
            let picked = (answer["picked"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return picked.isEmpty ? nil : picked.joined(separator: ", ")
        }
        return lines.isEmpty ? "Didn't answer" : lines.joined(separator: "\n")
    }

    /// A Grok record's time: `timestamp_us` (microseconds) or `timestamp` (seconds).
    static func grokDate(_ record: [String: Any]) -> Date {
        if let micro = record["timestamp_us"] as? Double { return Date(timeIntervalSince1970: micro / 1_000_000) }
        if let seconds = record["timestamp"] as? Double { return Date(timeIntervalSince1970: seconds) }
        return date(record["timestamp"])
    }

    // MARK: - Helpers

    static let previewLines = 16

    /// An edit's changed lines: what the old text had that the new one doesn't, and back.
    static func edit(_ path: String, old: String, new: String) -> RemoteFeedItem.Content {
        var before = old.isEmpty ? [] : old.components(separatedBy: "\n")
        var after = new.isEmpty ? [] : new.components(separatedBy: "\n")
        while let first = before.first, first == after.first { before.removeFirst(); after.removeFirst() }
        while let last = before.last, last == after.last { before.removeLast(); after.removeLast() }
        let preview = before.map { RemoteDiff.Line(kind: .removed, text: $0) } + after.map { RemoteDiff.Line(kind: .added, text: $0) }
        return .edit(path: path, added: after.count, removed: before.count, preview: Array(preview.prefix(previewLines)))
    }

    static func relative(_ path: String, to directory: String?) -> String {
        guard let directory, !directory.isEmpty else { return path }
        let base = directory.hasSuffix("/") ? directory : directory + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }

    static func resultText(_ content: Any?) -> String? {
        if let text = content as? String { return text }
        if let blocks = content as? [[String: Any]] { return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        return nil
    }

    static func firstLine(_ text: String?) -> String? {
        guard let line = text?.split(separator: "\n", omittingEmptySubsequences: true).first else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : clip(trimmed, 300)
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()

    static func date(_ value: Any?) -> Date {
        guard let text = value as? String else { return Date() }
        return (try? fractional.parse(text)) ?? (try? plain.parse(text)) ?? Date()
    }
}
