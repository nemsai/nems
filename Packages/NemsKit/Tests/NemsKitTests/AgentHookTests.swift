import Foundation
import Testing
@testable import NemsProtocol

/// What Claude Code's hooks tell Nems about its questions (`nems hook claude`).
struct AgentHookTests {
    private func event(_ input: [String: Any]) -> AgentHookEvent {
        AgentHookEvent.claudeCode(try! JSONSerialization.data(withJSONObject: input))
    }

    @Test func aQuestionComesWithEveryChoice() {
        let found = event([
            "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion", "session_id": "s",
            "tool_input": ["questions": [
                ["question": "Pick a fruit", "header": "Fruit", "multiSelect": false, "options": [
                    ["label": "Apple", "description": "Red"], ["label": "Pear", "description": ""],
                    ["label": "Plum", "description": "Purple"], ["label": "Kiwi", "description": "Green"],
                ]],
                ["question": "Pick toppings", "header": "Toppings", "multiSelect": true, "options": [
                    ["label": "Cream", "description": "Whipped"], ["label": "Nuts", "description": "Roasted"],
                ]],
            ]],
        ])
        guard case .ask(let question) = found else { Issue.record("not a question: \(found)"); return }
        #expect(question.kind == .question)
        #expect(question.questions.count == 2)
        #expect(question.questions[0].options.map(\.label) == ["Apple", "Pear", "Plum", "Kiwi"])
        #expect(question.questions[0].options[1].detail == nil)
        #expect(question.questions[0].header == "Fruit")
        #expect(question.questions[1].multiSelect)
        #expect(question.questions[1].options[0].detail == "Whipped")
    }

    @Test func aPermissionShowsWhatItWouldRun() {
        let found = event([
            "hook_event_name": "PermissionRequest", "tool_name": "Bash",
            "tool_input": ["command": "rm -rf build", "description": "Clean the build folder"],
        ])
        guard case .ask(let question) = found else { Issue.record("not a permission: \(found)"); return }
        #expect(question.kind == .permission)
        #expect(question.tool == "Bash")
        #expect(question.detail == "Clean the build folder\nrm -rf build")

        guard case .ask(let edit) = event([
            "hook_event_name": "PermissionRequest", "tool_name": "Edit",
            "tool_input": ["file_path": "/tmp/a.swift", "old_string": "a", "new_string": "b"],
        ]) else { Issue.record("not a permission"); return }
        #expect(edit.detail == "/tmp/a.swift")
    }

    @Test func aPlanToApprove() {
        let found = event(["hook_event_name": "PreToolUse", "tool_name": "ExitPlanMode", "tool_input": ["plan": "# Plan\n1. Do it"]])
        guard case .ask(let question) = found else { Issue.record("not a plan: \(found)"); return }
        #expect(question.kind == .plan)
        #expect(question.plan == "# Plan\n1. Do it")
    }

    /// The answer's own hook can go missing: the agent starting another tool clears a
    /// question or plan all the same, never a permission prompt (parallel tools).
    @Test func startingAnotherToolClearsAQuestion() {
        let question = AgentQuestion(kind: .question, questions: [.init(text: "Q", options: [.init(label: "A")])])
        let plan = AgentQuestion(kind: .plan, plan: "# Plan")
        let permission = AgentQuestion(kind: .permission, tool: "Bash", detail: "ls")
        #expect(AgentHookEvent.movedOn(from: question, to: "Read"))
        #expect(!AgentHookEvent.movedOn(from: question, to: "AskUserQuestion"))
        #expect(AgentHookEvent.movedOn(from: plan, to: "Edit"))
        #expect(!AgentHookEvent.movedOn(from: plan, to: "ExitPlanMode"))
        #expect(!AgentHookEvent.movedOn(from: permission, to: "Read"))
    }

    @Test func answeringOrMovingOnClearsIt() {
        let question = AgentQuestion(kind: .question, questions: [.init(text: "Q", options: [.init(label: "A")])])
        let permission = AgentQuestion(kind: .permission, tool: "Bash", detail: "ls")
        #expect(event(["hook_event_name": "PostToolUse", "tool_name": "AskUserQuestion"]) == .clear(tool: "AskUserQuestion"))
        #expect(event(["hook_event_name": "Stop"]) == .clear(tool: nil))
        #expect(event(["hook_event_name": "UserPromptSubmit", "prompt": "hi"]) == .clear(tool: nil))
        #expect(AgentHookEvent.clears(question, tool: "AskUserQuestion"))
        #expect(AgentHookEvent.clears(permission, tool: "Bash"))
        // A subagent's Read finishing says nothing about the Bash still waiting.
        #expect(!AgentHookEvent.clears(permission, tool: "Read"))
        #expect(AgentHookEvent.clears(permission, tool: nil))
    }

    @Test func otherHooksAndBadInputDoNothing() {
        #expect(event(["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": ["command": "ls"]]) == .movedOn(tool: "Bash"))
        // A subagent's tools run while the question waits.
        #expect(event(["hook_event_name": "PreToolUse", "tool_name": "Bash", "agent_id": "a1"]) == .ignore)
        #expect(event(["hook_event_name": "Notification", "message": "Claude needs your permission"]) == .ignore)
        #expect(AgentHookEvent.claudeCode(Data("not json".utf8)) == .ignore)
    }

    @Test func itTravelsToTheServer() throws {
        let sent = ClientMessage.agentHook(id: UUID(), event: .ask(AgentQuestion(kind: .permission, tool: "Bash", detail: "ls")))
        let data = try JSONEncoder().encode(sent)
        #expect(try JSONDecoder().decode(ClientMessage.self, from: data) == sent)
    }
}
