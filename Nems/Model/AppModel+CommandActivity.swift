import Foundation
import NemsProtocol

/// A long command (not an agent) that ended in a tab out of sight.
struct FinishedCommand: Equatable {
    var command: String
    var duration: TimeInterval
    /// Filled in when the shell reports it, just after the end.
    var exitStatus: Int32?
}

/// What a tab or workspace shows for plain shell commands: one running for a while, or
/// one that ended while you were elsewhere.
enum CommandActivity: Equatable {
    case running(command: String, startedAt: Date)
    case finished(FinishedCommand)

    var isFailure: Bool {
        if case .finished(let finished) = self, let status = finished.exitStatus { return status != 0 }
        return false
    }
}

extension AppModel {
    /// A command counts as long once it has run this long.
    static let longCommandThreshold: TimeInterval = 10

    /// The command activity of a tab: running wins over finished.
    func commandActivity(forTab tab: TerminalTab) -> CommandActivity? {
        _ = commandActivityRevision
        let panes = tab.root.panes
        let now = Date()
        for pane in panes {
            if let running = pane.running, isPlainCommand(pane.id, running: running),
               now.timeIntervalSince(running.startedAt) >= Self.longCommandThreshold {
                return .running(command: running.command, startedAt: running.startedAt)
            }
        }
        // A failure is the one to point out.
        let finished = panes.compactMap { finishedCommands[$0.id] }.map(CommandActivity.finished)
        return finished.first(where: \.isFailure) ?? finished.first
    }

    /// Across a workspace's tabs: a running command, else a failed one, else a finished one.
    func commandActivity(forWorkspace workspace: Workspace) -> CommandActivity? {
        let all = workspace.tabs.compactMap(commandActivity(forTab:))
        if let running = all.first(where: { if case .running = $0 { true } else { false } }) { return running }
        return all.first(where: \.isFailure) ?? all.first
    }

    /// The tab is on screen: what ended there has been seen.
    func clearFinishedCommands(inTab tab: TerminalTab) {
        for pane in tab.root.panes where finishedCommands[pane.id] != nil {
            finishedCommands[pane.id] = nil
        }
    }

    /// From `runningCommandChanged`, before the pane's `running` changes.
    func commandActivityChanged(_ id: UUID, _ command: ShellCommand?) {
        guard let location = location(ofPane: id) else { return }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        let pane = tab.root.panes.first(where: { $0.id == id })
        if let command {
            // A new command replaces the mark of the last one.
            if finishedCommands[id] != nil { finishedCommands[id] = nil }
            // Redraw once it turns long.
            let startedAt = command.startedAt
            Task { @MainActor [weak self] in
                let wait = Self.longCommandThreshold - Date().timeIntervalSince(startedAt)
                if wait > 0 { try? await Task.sleep(for: .seconds(wait + 0.1)) }
                self?.commandActivityRevision += 1
            }
            return
        }
        guard let running = pane?.running, isPlainCommand(id, running: running) else { return }
        let duration = Date().timeIntervalSince(running.startedAt)
        guard duration >= Self.longCommandThreshold else { return }
        // On screen as it ended: its output says so already.
        guard selectedTab?.id != tab.id else { return }
        let reported = lastFinishedCommand[id]
        finishedCommands[id] = FinishedCommand(
            command: running.command,
            duration: duration,
            exitStatus: reported?.command == running.command ? reported?.exitStatus : nil
        )
    }

    /// From the shell's report of the finished command, which carries its exit status.
    /// It comes just before the end of the running command, or after it.
    func recordExitStatus(_ id: UUID, _ command: ShellCommand) {
        lastFinishedCommand[id] = command
        HiddenPaneMonitor.shared.commandFinished(id, status: command.exitStatus)
        guard var finished = finishedCommands[id], finished.exitStatus == nil,
              finished.command == command.command, let status = command.exitStatus else { return }
        finished.exitStatus = status
        finishedCommands[id] = finished
    }

    /// Not an agent: those have their own indicator.
    private func isPlainCommand(_ id: UUID, running: RunningCommand) -> Bool {
        running.agent == nil && registry.detectedAgents[id] == nil && registry.status(for: id) == nil
    }
}
