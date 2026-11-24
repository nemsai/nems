import Foundation
import Testing
@testable import NemsRemote

@Suite struct AgentResumeTests {
    @Test func aHelpersTaskIsNotSentAgain() {
        let wrapper = "'/Users/me/Library/Application Support/Nems/shell-integration/bin/claude'"
        let task = "$'Pick a fruit.\\n\\n---\\nYou were started by another agent (it\\'s 6954fc).'"
        #expect(AgentResume.claude("\(wrapper) \(task)", session: "abc-123") == "\(wrapper) --resume abc-123")
        #expect(AgentResume.claude("claude 'fix the bug'", session: "abc") == "claude --resume abc")
        #expect(AgentResume.claude("claude --dangerously-skip-permissions \"fix it\"", session: nil) == "claude --dangerously-skip-permissions")
    }

    @Test func optionsAndTheirValuesStay() {
        #expect(AgentResume.withoutPrompt("claude") == "claude")
        #expect(AgentResume.withoutPrompt("claude --model opus") == "claude --model opus")
        #expect(AgentResume.withoutPrompt("claude --append-system-prompt 'be brief'") == "claude --append-system-prompt 'be brief'")
        #expect(AgentResume.withoutPrompt("claude hello") == "claude hello")
        #expect(AgentResume.withoutPrompt("claude 'unterminated") == "claude 'unterminated")
    }

    @Test func shellWordsReadQuotes() {
        let words = AgentResume.shellWords(#"a 'b c' $'d\ne' "f \"g\"" h\ i"#).map(\.text)
        #expect(words == ["a", "b c", "d\ne", #"f "g""#, "h i"])
    }

    @Test func theSessionTheHooksNamedWins() {
        let logs = ["/p/new.jsonl", "/p/old.jsonl"].map { URL(filePath: $0) }
        #expect(AgentResume.claudeSession(named: "/p/mine.jsonl", candidates: logs, exists: { _ in true }) == "mine")
        // Gone (deleted): the logs decide.
        #expect(AgentResume.claudeSession(named: "/p/mine.jsonl", candidates: Array(logs.prefix(1)), exists: { _ in false }) == "new")
    }

    /// Two panes in one folder: which log was whose can't be told, so neither is taken.
    @Test func severalLogsAreNotGuessedBetween() {
        let logs = ["/p/new.jsonl", "/p/old.jsonl"].map { URL(filePath: $0) }
        #expect(AgentResume.claudeSession(named: nil, candidates: logs) == nil)
        #expect(AgentResume.claudeSession(named: nil, candidates: logs, newestOfSeveral: true) == "new")
        #expect(AgentResume.claudeSession(named: nil, candidates: []) == nil)
    }
}
