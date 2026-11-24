import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsRemote
@testable import NemsServer

/// Grok Build: its hooks (`nems hook grok`) and its session log (`updates.jsonl`), from
/// records as Grok 1.4 writes them.
struct GrokAgentTests {
    private func hook(_ input: [String: Any]) -> AgentHookEvent {
        AgentHookEvent.grok(try! JSONSerialization.data(withJSONObject: input))
    }

    private func lines(_ records: [[String: Any]]) -> Data {
        Data(records.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n").utf8)
    }

    private func update(_ update: [String: Any], at seconds: Int = 1_794_909_515) -> [String: Any] {
        ["timestamp": seconds, "method": "session/update", "params": ["sessionId": "s", "update": update]]
    }

    @Test func aQuestionComesWithEveryChoiceAndPickSeveral() {
        let found = hook([
            "hookEventName": "pre_tool_use", "hook_event_name": "PreToolUse", "toolName": "ask_user_question",
            "tool_name": "ask_user_question",
            "tool_input": ["questions": [
                ["question": "Pick toppings", "multi_select": true, "options": [
                    ["label": "Cream", "description": "A smooth dairy topping."], ["label": "Nuts", "description": "Crunchy chopped nuts."],
                ]],
                ["question": "Pick a fruit", "multi_select": false, "options": [["label": "Apple", "description": "A crisp apple."]]],
            ]],
        ])
        guard case .ask(let question) = found else { Issue.record("not a question: \(found)"); return }
        #expect(question.kind == .question)
        #expect(question.questions.map(\.text) == ["Pick toppings", "Pick a fruit"])
        #expect(question.questions[0].multiSelect)
        #expect(!question.questions[1].multiSelect)
        #expect(question.questions[0].options.map(\.label) == ["Cream", "Nuts"])
        #expect(AgentHookEvent.clears(question, tool: "AskUserQuestion"))
    }

    @Test func answeringOrEndingTheTurnClearsIt() {
        #expect(hook(["hook_event_name": "PostToolUse", "tool_name": "ask_user_question"]) == .clear(tool: "AskUserQuestion"))
        #expect(hook(["hook_event_name": "PostToolUse", "tool_name": "run_terminal_command"]) == .clear(tool: "run_terminal_command"))
        #expect(hook(["hook_event_name": "Stop", "reason": "end_turn"]) == .clear(tool: nil))
        #expect(hook(["hook_event_name": "StopCancelled"]) == .clear(tool: nil))
        #expect(hook(["hook_event_name": "PreToolUse", "tool_name": "run_terminal_command"]) == .ignore)
        #expect(hook(["hook_event_name": "Notification", "notification_type": "elicitation_dialog"]) == .ignore)
        guard case .ask(let plan) = hook(["hook_event_name": "PreToolUse", "tool_name": "exit_plan_mode", "tool_input": [:]]) else {
            Issue.record("no plan"); return
        }
        #expect(plan.kind == .plan)
    }

    @Test func logMessagesCommandsEditsAndAnswers() {
        let notes = "/work/app/notes.txt"
        let log = lines([
            update(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "Make notes"]]),
            update(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Thinking…"]]),
            update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "I'll create "]]),
            update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "`notes.txt`."]]),
            update(["sessionUpdate": "tool_call", "toolCallId": "e1", "title": "search_replace",
                    "rawInput": ["file_path": notes, "old_string": "two", "new_string": "TWO"]]),
            update(["sessionUpdate": "tool_call_update", "toolCallId": "e1", "status": "completed", "rawOutput": ["type": "SearchReplace"]]),
            update(["sessionUpdate": "tool_call", "toolCallId": "c1", "title": "run_terminal_command",
                    "rawInput": ["command": "cat missing.txt", "description": "Read a missing file"]]),
            update(["sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed",
                    "rawOutput": ["type": "Bash", "exit_code": 1, "output_for_prompt": "exit: 1\ncat: missing.txt: No such file or directory\n"]]),
            update(["sessionUpdate": "tool_call", "toolCallId": "q1", "title": "ask_user_question",
                    "rawInput": ["questions": [["question": "Pick toppings", "multi_select": true,
                                                "options": [["label": "Cream", "description": "Smooth"], ["label": "Nuts", "description": "Crunchy"]]]]]]),
            update(["sessionUpdate": "tool_call_update", "toolCallId": "q1", "status": "completed",
                    "rawOutput": ["type": "AskUserQuestion", "UserAnswered": ["answers": [["question": "Pick toppings", "picked": ["Cream", "Nuts"]]]]]]),
            ["timestamp": 1_794_909_528, "method": "_x.ai/session/update", "params": ["update": ["sessionUpdate": "turn_completed"]]],
        ])
        let items = AgentFeedReader.feed(fromLines: log, agent: "grok", directory: "/work/app")
        let contents = items.map(\.content)
        #expect(contents.count == 6)
        #expect(contents[0] == .userMessage("Make notes"))
        #expect(contents[1] == .agentMessage("I'll create `notes.txt`."))
        #expect(contents[2] == .edit(path: "notes.txt", added: 1, removed: 1, preview: [
            RemoteDiff.Line(kind: .removed, text: "two"), RemoteDiff.Line(kind: .added, text: "TWO"),
        ]))
        #expect(contents[3] == .toolCall(title: "$ cat missing.txt", detail: "cat: missing.txt: No such file or directory", isError: true))
        guard case .agentMessage(let asked) = contents[4] else { Issue.record("no question: \(contents[4])"); return }
        #expect(asked.contains("Pick toppings") && asked.contains("• Nuts — Crunchy"))
        #expect(contents[5] == .userMessage("Cream, Nuts"))
        #expect(items[0].at == Date(timeIntervalSince1970: 1_794_909_515))
    }

    @Test func findsTheSessionLogByFolder() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "grok-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let group = home.appending(path: "sessions/%2Fwork%2Fmy-app")
        for (id, age) in [("old", 3600.0), ("new", 10.0)] {
            let folder = group.appending(path: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let log = folder.appending(path: "updates.jsonl")
            try Data("{}\n".utf8).write(to: log)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: log.path)
        }
        // A subagent's session, newer still: its parent's is the pane's.
        let child = group.appending(path: "child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: child.appending(path: "updates.jsonl"))
        try FileManager.default.createDirectory(at: group.appending(path: "new/subagents"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: group.appending(path: "new/subagents/child.json"))

        let found = AgentSessionLog.file(agent: "grok", directory: "/work/my-app", startedAt: Date().addingTimeInterval(-120), seenAt: Date(),
                                         home: home, grokHome: home)
        #expect(found?.deletingLastPathComponent().lastPathComponent == "new")
    }

    @Test func installsItsHooksOnlyWhereGrokIs() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "grok-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let nems = URL(filePath: "/Applications/Nems Support/bin/nems")
        try NemsServer.installGrokHooks(nems: nems, environment: [:], home: home)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".grok").path))

        try FileManager.default.createDirectory(at: home.appending(path: ".grok"), withIntermediateDirectories: true)
        try NemsServer.installGrokHooks(nems: nems, environment: [:], home: home)
        let data = try Data(contentsOf: home.appending(path: ".grok/hooks/nems.json"))
        let hooks = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["hooks"] as? [String: Any])
        let pre = try #require((hooks["PreToolUse"] as? [[String: Any]])?.first)
        #expect(pre["matcher"] as? String == "ask_user_question|exit_plan_mode")
        let handler = try #require((pre["hooks"] as? [[String: Any]])?.first)
        #expect(handler["command"] as? String == #"[ -z "$NEMS_PANE_ID" ] || '/Applications/Nems Support/bin/nems' hook grok"#)
        #expect(handler["async"] == nil)
        #expect(Set(hooks.keys).isSuperset(of: ["PostToolUse", "UserPromptSubmit", "Stop", "StopCancelled"]))
    }

    @Test func thePromptHookNamesTheSessionLog() {
        func path(_ input: [String: Any]) -> String? { AgentHookEvent.transcriptPath(try! JSONSerialization.data(withJSONObject: input)) }
        #expect(path(["hook_event_name": "UserPromptSubmit", "transcript_path": "/u/.grok/sessions/a/1/updates.jsonl"]) == "/u/.grok/sessions/a/1/updates.jsonl")
        #expect(path(["hook_event_name": "SessionStart", "transcript_path": "/u/.claude/projects/x/2.jsonl"]) == "/u/.claude/projects/x/2.jsonl")
        // A tool hook may run in a subagent: its log isn't the pane's.
        #expect(path(["hook_event_name": "PostToolUse", "transcript_path": "/u/sub.jsonl"]) == nil)
        #expect(path(["hook_event_name": "UserPromptSubmit"]) == nil)
    }
}

