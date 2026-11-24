import Foundation
import NemsProtocol

/// One row of the Agents panel.
struct AgentEntry: Identifiable, Equatable {
    var paneID: UUID
    var workspaceName: String
    var tabTitle: String
    var status: AgentStatus
    /// The agent that started this one with `nems run`, when it is listed too.
    var parentID: UUID?
    /// 1 for a helper listed under its parent, 2 for a helper's helper, and so on.
    var depth = 0

    var id: UUID { paneID }
}

/// Agents with the same state, under a heading ("Working 2").
struct AgentGroup: Identifiable, Equatable {
    var state: AgentState
    var entries: [AgentEntry]
    var id: AgentState { state }
}

extension Array where Element == AgentEntry {
    /// The list split by state, most urgent first. Helpers stay under the agent that
    /// started them, in its group.
    var groupedByState: [AgentGroup] {
        var groups: [AgentGroup] = []
        var current: AgentState?
        for entry in self {
            let state = entry.depth == 0 ? entry.status.state : current ?? entry.status.state
            if entry.depth == 0 { current = state }
            if let index = groups.firstIndex(where: { $0.state == state }) {
                groups[index].entries.append(entry)
            } else {
                groups.append(AgentGroup(state: state, entries: [entry]))
            }
        }
        return groups.sorted { $0.state.urgency > $1.state.urgency }
    }
}

/// Counts of agents by state, for badges and the status bar.
struct AgentSummary: Equatable {
    var needsYou = 0
    var working = 0
    var done = 0
    var failed = 0
    var idle = 0

    init(_ statuses: [AgentStatus]) {
        for status in statuses {
            switch status.state {
            case .blocked: needsYou += 1
            case .working: working += 1
            case .done: done += 1
            case .error: failed += 1
            case .idle: idle += 1
            }
        }
    }

    var total: Int { needsYou + working + done + failed + idle }

    /// The state to show when only one indicator fits.
    var mostUrgent: AgentState? {
        if needsYou > 0 { return .blocked }
        if failed > 0 { return .error }
        if working > 0 { return .working }
        if done > 0 { return .done }
        if idle > 0 { return .idle }
        return nil
    }

    func count(of state: AgentState) -> Int {
        switch state {
        case .blocked: needsYou
        case .error: failed
        case .working: working
        case .done: done
        case .idle: idle
        }
    }
}

extension AgentState {
    var label: String {
        switch self {
        case .blocked: "Needs you"
        case .working: "Working"
        case .done: "Done"
        case .error: "Failed"
        case .idle: "Idle"
        }
    }
}

extension AgentStatus {
    /// "Needs you", or what it needs: "Needs permission".
    var stateLabel: String {
        guard state == .blocked, let kind else { return state.label }
        switch kind {
        case .permission: return "Needs permission"
        case .question: return "Has a question"
        case .auth: return "Needs sign-in"
        }
    }
}
