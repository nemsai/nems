import Foundation
import Testing
@testable import NemsServer

/// `claude` on a session's PATH: the real Claude Code, with Nems' hooks added.
struct ClaudeShimTests {
    /// Runs the shim with a fake `claude` further along PATH that prints its arguments.
    private func run(_ arguments: [String], environment extra: [String: String] = [:]) throws -> String {
        let root = FileManager.default.temporaryDirectory.appending(path: "shim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let integration = root.appending(path: "shell integration")
        try NemsServer.installAgentHooks(in: integration, nems: integration.appending(path: "bin/nems"))
        let real = root.appending(path: "real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("#!/bin/sh\nprintf '%s|' \"$@\"\n".utf8).write(to: real.appending(path: "claude"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: real.appending(path: "claude").path)

        let process = Process()
        process.executableURL = integration.appending(path: "bin/claude")
        process.arguments = arguments
        var environment = ["PATH": integration.appending(path: "bin").path + ":" + real.path + ":/usr/bin:/bin", "NEMS_PANE_ID": UUID().uuidString]
        environment.merge(extra) { $1 }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return printed.replacingOccurrences(of: integration.path, with: "<nems>")
    }

    @Test func addsTheHooksToTheRealClaude() throws {
        #expect(try run(["fix the bug"]) == "--settings|<nems>/agent-hooks/claude-code.json|fix the bug|")
        #expect(try run(["-p", "hi there"]) == "--settings|<nems>/agent-hooks/claude-code.json|-p|hi there|")
    }

    @Test func leavesItAloneWhenAsked() throws {
        #expect(try run(["--settings", "mine.json", "go"]) == "--settings|mine.json|go|")
        #expect(try run(["mcp", "list"]) == "mcp|list|")
        #expect(try run(["--version"]) == "--version|")
        #expect(try run(["go"], environment: ["NEMS_NO_AGENT_HOOKS": "1"]) == "go|")
    }

    @Test func theHooksFileIsValidSettings() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "hooks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try NemsServer.installAgentHooks(in: root, nems: root.appending(path: "bin/nems"))
        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "agent-hooks/claude-code.json"))) as? [String: Any]
        let hooks = try #require(settings?["hooks"] as? [String: Any])
        #expect(Set(hooks.keys) == ["PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "SessionStart", "Stop"])
        let pre = try #require((hooks["PreToolUse"] as? [[String: Any]])?.first)
        // Every tool: starting another one says a question is answered.
        #expect(pre["matcher"] == nil)
        let handler = try #require((pre["hooks"] as? [[String: Any]])?.first)
        #expect(handler["async"] as? Bool == true)
        #expect((handler["command"] as? String)?.hasSuffix("bin/nems' hook claude") == true)
    }
}
