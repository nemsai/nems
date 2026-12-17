import Foundation
import Testing
@testable import NemsRemote

/// The phone's readable feed, read from Claude Code and Codex session logs.
struct AgentFeedReaderTests {
    private func lines(_ records: [[String: Any]]) -> Data {
        Data(records.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n").utf8)
    }

    @Test func claudeQuestionsAndPlansWithTheUsersAnswers() {
        let log = lines([
            ["type": "assistant", "uuid": "a1", "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "q1", "name": "AskUserQuestion", "input": ["questions": [[
                    "question": "Which way?", "header": "HTTPS fix", "multiSelect": false,
                    "options": [["label": "Restore the fix", "description": "Re-add it"], ["label": "Delete the test"]],
                ]]]],
            ]]],
            ["type": "user", "uuid": "u1", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "q1", "content": "Your questions have been answered: \"Which way?\"=\"Delete the test\". You can now continue."],
            ]]],
            ["type": "assistant", "uuid": "a2", "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "p1", "name": "ExitPlanMode", "input": ["plan": "# Fix\nDo it"]],
                ["type": "tool_use", "id": "p2", "name": "ExitPlanMode", "input": ["plan": "# Again"]],
            ]]],
            ["type": "user", "uuid": "u2", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "p1", "content": "User has approved your plan."],
                ["type": "tool_result", "tool_use_id": "p2", "is_error": true, "content": "The user doesn't want to proceed with this tool use."],
            ]]],
        ])
        let items = AgentFeedReader.feed(fromLines: log, agent: "claude", directory: nil).map(\.content)
        #expect(items == [
            .agentMessage("**HTTPS fix** · Which way?\n• Restore the fix — Re-add it\n• Delete the test"),
            .userMessage("Delete the test"),
            .agentMessage("**Plan**\n\n# Fix\nDo it"),
            .agentMessage("**Plan**\n\n# Again"),
            .userMessage("Approved the plan"),
            .userMessage("Kept planning"),
        ])
    }

    @Test func claudeMessagesToolsAndEdits() {
        let log = lines([
            ["type": "permission-mode", "permissionMode": "auto"],
            ["type": "user", "uuid": "u1", "timestamp": "2026-11-07T15:20:56.399Z",
             "message": ["role": "user", "content": "Fix the login bug"]],
            ["type": "user", "uuid": "u2", "isMeta": true, "message": ["role": "user", "content": "<system-reminder>x</system-reminder>"]],
            ["type": "assistant", "uuid": "a1", "message": ["role": "assistant", "content": [
                ["type": "thinking", "thinking": "hmm"],
                ["type": "text", "text": "Looking at the session code."],
                ["type": "tool_use", "id": "t1", "name": "Read", "input": ["file_path": "/repo/src/auth.ts"]],
                ["type": "tool_use", "id": "t2", "name": "Bash", "input": ["command": "npm test\necho done", "description": "Run the tests"]],
                ["type": "tool_use", "id": "t3", "name": "Edit", "input": ["file_path": "/repo/src/auth.ts", "old_string": "a\nb\nc", "new_string": "a\nB\nc"]],
            ]]],
            ["type": "user", "uuid": "u3", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t2", "is_error": true, "content": "1 test failed\nmore"],
                ["type": "tool_result", "tool_use_id": "t1", "content": "file text"],
            ]]],
            ["type": "user", "uuid": "u4", "message": ["role": "user", "content": "<command-name>/compact</command-name>\n<command-args></command-args>"]],
            ["type": "assistant", "uuid": "a2", "isSidechain": true, "message": ["role": "assistant", "content": [["type": "text", "text": "a subagent"]]]],
        ])
        let items = AgentFeedReader.feed(fromLines: log, agent: "claude", directory: "/repo").map(\.content)
        #expect(items == [
            .userMessage("Fix the login bug"),
            .agentMessage("Looking at the session code."),
            .toolCall(title: "Read src/auth.ts", detail: nil, isError: false),
            .toolCall(title: "$ npm test", detail: "1 test failed", isError: true),
            .edit(path: "src/auth.ts", added: 1, removed: 1, preview: [
                RemoteDiff.Line(kind: .removed, text: "b"), RemoteDiff.Line(kind: .added, text: "B"),
            ]),
            .userMessage("/compact"),
        ])
    }

    /// Typed while Claude Code works: logged as a queued command, not a user message.
    @Test func claudeImagesTheUserAttachedAndTheAgentLookedAt() throws {
        // A 3×2 PNG.
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP4z8AAQQxwFgBB0gX7h/C5SAAAAABJRU5ErkJggg=="))
        func image(_ data: Data) -> [String: Any] {
            ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": data.base64EncodedString()]]
        }
        let user = "11111111-1111-1111-1111-111111111111"
        let result = "22222222-2222-2222-2222-222222222222"
        let log = lines([
            ["type": "user", "uuid": user, "message": ["role": "user", "content": [
                ["type": "text", "text": "What's this? [Image #1]"], image(png),
            ]]],
            ["type": "assistant", "uuid": "a1", "parentUuid": user, "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "r1", "name": "Read", "input": ["file_path": "/p/shot.png"]],
            ]]],
            ["type": "user", "uuid": result, "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "r1", "content": [image(png)]],
            ]]],
        ])
        let items = AgentFeedReader.feed(fromLines: log, agent: "claude", directory: "/p")
        #expect(items.map(\.content) == [
            .userMessage("What's this? [Image #1]"),
            .image(fromUser: true, width: 3, height: 2),
            .toolCall(title: "Read shot.png", detail: nil, isError: false),
            .image(fromUser: false, width: 3, height: 2),
        ])
        #expect(items[1].id == "\(user)-1")
        #expect(items[3].id == "\(result)-0-0")

        let file = FileManager.default.temporaryDirectory.appending(path: "feed-images-\(UUID().uuidString).jsonl")
        try log.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(AgentFeedReader.image(itemID: items[1].id, fromFileAt: file, agent: "claude") == png)
        #expect(AgentFeedReader.image(itemID: items[3].id, fromFileAt: file, agent: "claude") == png)
        #expect(AgentFeedReader.image(itemID: "\(user)-0", fromFileAt: file, agent: "claude") == nil)
        #expect(AgentFeedReader.image(itemID: "\(result)-0-1", fromFileAt: file, agent: "claude") == nil)
        #expect(AgentFeedReader.image(itemID: "../etc", fromFileAt: file, agent: "claude") == nil)
    }

    @Test func claudeMessagesTypedWhileWorking() {
        func queued(_ uuid: String, _ prompt: Any, origin: String?, mode: String = "prompt", at time: String) -> [String: Any] {
            var attachment: [String: Any] = ["type": "queued_command", "commandMode": mode, "prompt": prompt]
            if let origin { attachment["origin"] = ["kind": origin] }
            return ["type": "attachment", "uuid": uuid, "timestamp": time, "attachment": attachment]
        }
        let log = lines([
            ["type": "user", "uuid": "u1", "timestamp": "2026-11-27T10:00:00Z", "message": ["role": "user", "content": "Fix the build"]],
            queued("q1", "Also update the README", origin: "human", at: "2026-11-27T10:01:00Z"),
            queued("q2", [["type": "text", "text": "And this screenshot"], ["type": "image", "source": [:]]], origin: "human", at: "2026-11-27T10:02:00Z"),
            queued("q3", "<task-notification>done</task-notification>", origin: "task-notification", mode: "task-notification", at: "2026-11-27T10:03:00Z"),
            queued("q4", "from another agent", origin: "peer", at: "2026-11-27T10:04:00Z"),
            queued("q5", "Older Claude without an origin", origin: nil, at: "2026-11-27T10:05:00Z"),
            // The same message logged again as a turn of its own, just after: shown once.
            ["type": "user", "uuid": "u2", "timestamp": "2026-11-27T10:05:20Z", "message": ["role": "user", "content": "Older Claude without an origin"]],
            // Sent again much later: a message of its own.
            ["type": "user", "uuid": "u3", "timestamp": "2026-11-27T10:30:00Z", "message": ["role": "user", "content": "Also update the README"]],
        ])
        let items = AgentFeedReader.feed(fromLines: log, agent: "claude", directory: nil).map(\.content)
        #expect(items == [
            .userMessage("Fix the build"),
            .userMessage("Also update the README"),
            .userMessage("And this screenshot"),
            .userMessage("Older Claude without an origin"),
            .userMessage("Also update the README"),
        ])
    }

    @Test func codexMessagesCommandsAndPatches() {
        let log = lines([
            ["type": "session_meta", "payload": ["cwd": "/repo"]],
            ["type": "response_item", "payload": ["type": "message", "role": "developer", "content": [["type": "input_text", "text": "You are Codex"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "<environment_context>…</environment_context>"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "add a test"]]]],
            ["type": "response_item", "payload": ["type": "function_call", "name": "shell", "call_id": "c1", "arguments": #"{"command":["bash","-lc","swift test"]}"#]],
            ["type": "response_item", "payload": ["type": "custom_tool_call", "name": "apply_patch", "call_id": "c2",
                                                  "input": "*** Begin Patch\n*** Update File: /repo/a.swift\n@@\n-old\n+new\n+more\n*** End Patch"]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Done."]]]],
        ])
        let items = AgentFeedReader.feed(fromLines: log, agent: "codex", directory: "/repo").map(\.content)
        #expect(items == [
            .userMessage("add a test"),
            .toolCall(title: "$ swift test", detail: nil, isError: false),
            .edit(path: "a.swift", added: 2, removed: 1, preview: [
                RemoteDiff.Line(kind: .removed, text: "old"), RemoteDiff.Line(kind: .added, text: "new"), RemoteDiff.Line(kind: .added, text: "more"),
            ]),
            .agentMessage("Done."),
        ])
    }

    /// Codex 0.16x JavaScript `exec` calls in a log without step items: the command shows.
    @Test func codexExecScriptsInOlderLogsShowTheirCommand() {
        let log = lines([
            ["type": "response_item", "payload": ["type": "custom_tool_call", "name": "exec", "call_id": "e1",
                                                  "input": #"const r = await tools.exec_command({cmd:"printf '%s\\n' hi >> a.txt",yield_time_ms:10000}); text(r)"#]],
            ["type": "response_item", "payload": ["type": "custom_tool_call_output", "call_id": "e1", "output": [
                ["type": "input_text", "text": "Script completed\nWall time 0.1 seconds\nOutput:\n"],
                ["type": "input_text", "text": #"{"exit_code":1,"output":"zsh:1: operation not permitted: a.txt\n"}"#],
            ]]],
            ["type": "response_item", "payload": ["type": "custom_tool_call", "name": "exec", "call_id": "e2",
                                                  "input": "const r = await tools.mcp__docs__search({q: 1}); text(r)"]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [
                ["type": "output_text", "text": "Here it is.\n<proposed_plan>\n# Plan\nDo it\n</proposed_plan>"]]]],
        ])
        let items = AgentFeedReader.feed(fromLines: log, agent: "codex", directory: nil)
        #expect(items.map(\.content) == [
            .toolCall(title: #"$ printf '%s\n' hi >> a.txt"#, detail: "zsh:1: operation not permitted: a.txt", isError: true),
            .toolCall(title: "Used search", detail: nil, isError: false),
            .agentMessage("Here it is.\n**Plan**\n\n# Plan\nDo it"),
        ])
        #expect(items.map(\.id) == ["e1", "e2", "codex-3"])
    }

    /// A real Codex 0.169 session (paginated log, trimmed): two turns, a command the
    /// sandbox refused, request_user_input in Plan mode and the proposed plan.
    @Test func codexPaginatedLogReadsTheStepItems() throws {
        let folder = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        let url = folder.appending(path: "codex/rollout-plan.jsonl")
        let items = AgentFeedReader.feed(fromFileAt: url, agent: "codex", directory: "/Users/me/codex-lab")
        let contents = items.map(\.content)
        try #require(contents.count == 11)
        #expect(contents[0] == .userMessage("Append the line 'again' to notes.txt using a shell command, then run 'curl -sI https://example.com | head -1'. Then stop."))
        #expect(contents[1] == .agentMessage("I’ll append the requested line, then run the exact curl pipeline."))
        // No step item for the refused write: the exec call itself, with its error.
        #expect(contents[2] == .toolCall(title: #"$ printf '%s\n' 'again' >> notes.txt"#, detail: "zsh:1: operation not permitted: notes.txt", isError: true))
        // The step item stands for the exec call (no "Used exec").
        #expect(contents[3] == .toolCall(title: #"$ printf '%s\n' 'again' >> notes.txt && curl -sI https://example.com | head -1"#, detail: "HTTP/2 200", isError: false))
        #expect(contents[4] == .agentMessage("Appended `again` to `notes.txt`. The curl command returned `HTTP/2 200`."))
        #expect(contents[5] == .userMessage("I want to add a greeting script to this folder. Before planning, ask me (using your question tool) which language to use: Python, Bash or Node, and whether it should take a name argument. Then propose a short plan."))
        #expect(contents[6] == .agentMessage("I’ll lock down those two choices first, then I’ll propose the short plan."))
        #expect(contents[7] == .agentMessage("""
            **Language** · Which language should the greeting script use?
            • Python (Recommended) — Use a simple Python script.
            • Bash — Use a shell script.
            • Node — Use a JavaScript script for Node.js.

            **Name input** · Should the script accept a name argument?
            • Yes (Recommended) — Greet the supplied name, with a simple default if omitted.
            • No — Print a fixed greeting with no argument handling.
            """))
        #expect(contents[8] == .userMessage("Python (Recommended) — 1\nYes (Recommended) — 1"))
        if case .toolCall(let title, let detail, let isError) = contents[9] {
            #expect(title.hasPrefix("$ pwd && rg --files"))
            #expect(detail == "/Users/me/codex-lab" && !isError)
        } else { Issue.record("expected the rg command, got \(contents[9])") }
        if case .agentMessage(let text) = contents[10] {
            #expect(text.hasPrefix("**Plan**\n\n## Greeting script\n\n**Summary:**"))
        } else { Issue.record("expected the plan, got \(contents[10])") }
        // Nothing injected (instructions, environment) and no raw duplicate of a message.
        #expect(!contents.contains { if case .userMessage(let text) = $0 { text.contains("environment_context") } else { false } })
        #expect(!contents.contains { if case .toolCall(let title, _, _) = $0 { title == "Used exec" } else { false } })
        // Stable ids: the items' and calls' own.
        #expect(items[0].id == "01a1e54f-d466-76e0-837b-ec86426bbb78")
        #expect(items[3].id == "exec-6ec9ef45-ba0f-4d97-a75b-ddce9f665c91")
        #expect(items[7].id == "fc_0ccc75dda1f0e9c7016afb377c01a087d2bd1dfe52b156d5b7")
        #expect(AgentFeedReader.feed(fromFileAt: url, agent: "codex", directory: "/Users/me/codex-lab").map(\.id) == items.map(\.id))
    }

    /// Step items as Codex 0.16x writes them (codex-rs protocol/src/items.rs).
    @Test func codexStepItemsCommandsEditsAndTools() {
        func step(_ item: [String: Any]) -> [String: Any] {
            ["type": "event_msg", "payload": ["type": "item_completed", "item": item]]
        }
        func command(_ id: String, _ cmd: String, status: String, exit: Int?, output: String) -> [String: Any] {
            var item: [String: Any] = ["type": "CommandExecution", "id": id, "command": ["/bin/zsh", "-lc", cmd],
                                       "cwd": "file:///repo", "status": status, "aggregated_output": output]
            item["exit_code"] = exit
            return step(item)
        }
        let log = lines([
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "# AGENTS.md instructions for /repo\n\nBe nice"]]]],
            step(["type": "UserMessage", "id": "u0", "content": [["type": "text", "text": "# AGENTS.md instructions for /repo\n\nBe nice"]]]),
            step(["type": "UserMessage", "id": "u1", "content": [["type": "text", "text": "fix it", "text_elements": []]]]),
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "fix it"]]]],
            step(["type": "Reasoning", "id": "r1", "summary_text": [], "raw_content": []]),
            ["type": "response_item", "payload": ["type": "function_call", "name": "update_plan", "call_id": "p1",
                                                  "arguments": #"{"explanation":"x","plan":[{"step":"a","status":"completed"},{"step":"b","status":"in_progress"},{"step":"c","status":"pending"}]}"#]],
            ["type": "response_item", "payload": ["type": "function_call_output", "call_id": "p1", "output": "Plan updated"]],
            command("c1", "swift test", status: "failed", exit: 1, output: "error: 2 tests failed\nmore"),
            command("c2", "rm -rf build", status: "declined", exit: nil, output: ""),
            command("c3", "false", status: "completed", exit: 3, output: ""),
            step(["type": "FileChange", "id": "f1", "status": "completed", "changes": [
                "/repo/b.swift": ["type": "update", "unified_diff": "--- a/b.swift\n+++ b/b.swift\n@@ -1,2 +1,2 @@\n-old\n+new\n same\n", "move_path": NSNull()],
                "/repo/a.txt": ["type": "add", "content": "one\ntwo\n"],
                "/repo/c.txt": ["type": "delete", "content": "gone\n"],
            ]]),
            step(["type": "FileChange", "id": "f2", "status": "declined", "changes": ["/repo/d.txt": ["type": "add", "content": "x"]]]),
            step(["type": "McpToolCall", "id": "m1", "server": "docs", "tool": "search", "arguments": [:], "status": "failed", "error": ["message": "timed out"]]),
            step(["type": "WebSearch", "id": "w1", "query": "swift testing", "action": ["type": "search", "query": "swift testing"]]),
            ["type": "response_item", "payload": ["type": "function_call", "name": "request_user_input", "call_id": "q1",
                                                  "arguments": #"{"questions":[{"header":"Mode","id":"mode","question":"Fast or safe?","options":[{"label":"Fast","description":"Go"},{"label":"Safe"}]}]}"#]],
            ["type": "response_item", "payload": ["type": "function_call_output", "call_id": "q1", "output": "request_user_input was cancelled"]],
            step(["type": "AgentMessage", "id": "a1", "content": [["type": "Text", "text": "Done."]], "phase": "final_answer"]),
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Done."]]]],
        ])
        let items = AgentFeedReader.feed(fromLines: log, agent: "codex", directory: "/repo")
        #expect(items.map(\.content) == [
            .userMessage("fix it"),
            .toolCall(title: "Updated the to-do list", detail: "1 of 3 done", isError: false),
            .toolCall(title: "$ swift test", detail: "error: 2 tests failed", isError: true),
            .toolCall(title: "$ rm -rf build", detail: "Declined", isError: true),
            .toolCall(title: "$ false", detail: "Exit code 3", isError: true),
            .edit(path: "a.txt", added: 2, removed: 0, preview: [RemoteDiff.Line(kind: .added, text: "one"), RemoteDiff.Line(kind: .added, text: "two")]),
            .edit(path: "b.swift", added: 1, removed: 1, preview: [RemoteDiff.Line(kind: .removed, text: "old"), RemoteDiff.Line(kind: .added, text: "new")]),
            .edit(path: "c.txt", added: 0, removed: 1, preview: [RemoteDiff.Line(kind: .removed, text: "gone")]),
            .toolCall(title: "Couldn't edit d.txt", detail: "Declined", isError: true),
            .toolCall(title: "Used docs search", detail: "timed out", isError: true),
            .toolCall(title: "Searched the web for “swift testing”", detail: nil, isError: false),
            .agentMessage("**Mode** · Fast or safe?\n• Fast — Go\n• Safe"),
            .userMessage("Didn't answer"),
            .agentMessage("Done."),
        ])
        #expect(items.map(\.id) == ["u1", "p1", "c1", "c2", "c3", "f1", "f1-1", "f1-2", "f2", "m1", "w1", "q1", "q1-answer", "a1"])
    }

    @Test func findsTheCodexLogOfARunInItsFolder() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let day = String(format: "%04d/%02d/%02d", parts.year!, parts.month!, parts.day!)
        func write(_ root: URL, _ name: String, cwd: String) throws {
            let folder = root.appending(path: "sessions/\(day)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let meta = #"{"type":"session_meta","payload":{"id":"x","cwd":"\#(cwd)","base_instructions":{"text":"\#(String(repeating: "y", count: 8000))"}}}"#
            try Data((meta + "\n").utf8).write(to: folder.appending(path: name))
        }
        try write(home.appending(path: ".codex"), "rollout-a.jsonl", cwd: "/Users/me/api-server/")
        let custom = home.appending(path: "custom-codex")
        try write(custom, "rollout-b.jsonl", cwd: "file:///Users/me/web%20app")
        let started = Date().addingTimeInterval(-300)
        #expect(AgentSessionLog.file(agent: "codex", directory: "/Users/me/api-server", startedAt: started, seenAt: Date(), home: home)?.lastPathComponent == "rollout-a.jsonl")
        #expect(AgentSessionLog.file(agent: "codex", directory: "/Users/me/other", startedAt: started, seenAt: Date(), home: home) == nil)
        // CODEX_HOME: sessions under it, not ~/.codex.
        #expect(AgentSessionLog.file(agent: "codex", directory: "/Users/me/web app", startedAt: started, seenAt: Date(), home: home, codexHome: custom)?.lastPathComponent == "rollout-b.jsonl")
        #expect(AgentSessionLog.file(agent: "codex", directory: "/Users/me/api-server", startedAt: started, seenAt: Date(), home: home, codexHome: custom) == nil)
    }

    @Test func readsOnlyTheEndOfALongLogFromAWholeLine() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "feed-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let padding = String(repeating: "x", count: 1000)
        var text = ""
        for index in 0..<5000 {
            text += #"{"type":"user","uuid":"u\#(index)","message":{"role":"user","content":"message \#(index) \#(padding)"}}"# + "\n"
        }
        try Data(text.utf8).write(to: url)
        let items = AgentFeedReader.feed(fromFileAt: url, agent: "claude", directory: nil)
        #expect(items.count == AgentFeedReader.maxItems)
        #expect(items.last?.id == "u4999")
    }

    @Test func findsTheSessionLogOfAClaudeRunInItsFolder() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appending(path: ".claude/projects/-Users-me-api-server")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let older = folder.appending(path: "a.jsonl"), newer = folder.appending(path: "b.jsonl")
        try Data("{}".utf8).write(to: older)
        try Data("{}".utf8).write(to: newer)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: older.path)
        let started = Date().addingTimeInterval(-300)
        #expect(AgentSessionLog.file(agent: "claude", directory: "/Users/me/api-server", startedAt: started, seenAt: Date(), home: home)?.lastPathComponent == "b.jsonl")
        #expect(AgentSessionLog.file(agent: "claude", directory: "/Users/me/other", startedAt: started, seenAt: Date(), home: home) == nil)
        // Written long before this run started: another session's log.
        #expect(AgentSessionLog.file(agent: "claude", directory: "/Users/me/api-server", startedAt: Date().addingTimeInterval(3600), seenAt: Date().addingTimeInterval(3600), home: home) == nil)
    }
}
