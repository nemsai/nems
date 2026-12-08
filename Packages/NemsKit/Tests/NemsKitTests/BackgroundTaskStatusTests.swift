import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

/// A background task an agent started (Claude Code reports each under its own id) keeps
/// working after the agent has finished: an ngrok tunnel, a dev server.
@Suite struct BackgroundTaskStatusTests {
    private func records(_ pairs: [(String, AgentState)]) -> [String: (record: ProgramStatusRecord, since: Date)] {
        Dictionary(uniqueKeysWithValues: pairs.map { ($0.0, (ProgramStatusRecord(id: $0.0, state: $0.1), Date())) })
    }

    private func shown(_ pairs: [(String, AgentState)]) -> AgentState? {
        NemsServer.Session.shownRecords(records(pairs)).max { $0.record.state.urgency < $1.record.state.urgency }?.record.state
    }

    @Test func finishedAgentWithARunningTaskIsFinished() {
        #expect(shown([("", .done), ("task-1", .working)]) == .done)
        #expect(shown([("", .idle), ("task-1", .working)]) == .idle)
    }

    @Test func workingAgentStaysWorking() {
        #expect(shown([("", .working), ("task-1", .working)]) == .working)
        #expect(shown([("", .working), ("task-1", .done)]) == .working)
    }

    @Test func aTaskThatNeedsYouStillShows() {
        #expect(shown([("", .done), ("task-1", .blocked)]) == .blocked)
        #expect(shown([("", .idle), ("task-1", .error)]) == .error)
    }

    @Test func withoutTheAgentsOwnRecordEveryTaskCounts() {
        #expect(shown([("task-1", .working)]) == .working)
    }
}
