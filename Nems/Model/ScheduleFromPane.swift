import Foundation
import NemsAgents
import NemsProtocol
import NemsRemote

/// "Schedule a Prompt…" / "Schedule a Command…" in a pane's menu: the New task sheet,
/// filled in from what was typed in that pane.
extension AppModel {
    /// The agent running in a pane, as a catalog id ("claude"), if any.
    func agentID(inPane id: UUID) -> String? {
        if let detected = registry.detectedAgents[id] { return AgentCatalog.canonicalID(detected) ?? detected }
        if let status = agentStatus(forPane: id) {
            return AgentCatalog.canonicalID(status.app ?? status.agent)
        }
        return paneContext(id)?.pane.running?.agent
    }

    /// "Schedule a Prompt…" in an agent's pane, "Schedule a Command…" in a shell's.
    func scheduleMenuTitle(forPane id: UUID) -> String {
        agentID(inPane: id) == nil ? "Schedule a Command…" : "Schedule a Prompt…"
    }

    /// Opens the New task sheet for a pane: its folder and workspace, and its prompts (or
    /// commands) to pick from, newest first.
    func scheduleFromPane(_ id: UUID) {
        guard let context = paneContext(id) else { return }
        let terminal = registry.existingTerminal(id)
        let directory = terminal?.currentDirectory ?? context.pane.workingDirectory
        var draft = ScheduledTaskDraft()
        draft.workspaceID = context.workspace.id
        draft.directory = directory
        Analytics.track("scheduled_task_from_pane")

        guard let agent = agentID(inPane: id) else {
            draft.isAgent = false
            draft.suggestions = HistoryStore.shared.recentCommands(workspace: context.workspace.id, directory: directory, limit: 8)
                .map { ScheduledTaskDraft.Suggestion(text: $0.command, at: $0.lastRun) }
            if let first = draft.suggestions.first { draft.command = first.text }
            ScheduledTasks.shared.newTask(draft)
            return
        }
        draft.isAgent = true
        draft.agent = ScheduledTaskEditor.agents.contains(agent) ? agent : "claude"
        let named = registry.agentSessions[id] ?? context.pane.running?.sessionFile
        let startedAt = context.pane.running?.startedAt ?? Date().addingTimeInterval(-86_400)
        // The agent's log can be large: read it off the main thread.
        Task.detached(priority: .userInitiated) {
            let file = named.map { URL(filePath: $0) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                ?? AgentSessionLog.file(agent: agent, directory: directory, startedAt: startedAt, seenAt: Date())
            let items = file.map { AgentFeedReader.feed(fromFileAt: $0, agent: agent, directory: directory) } ?? []
            var seen: Set<String> = []
            let prompts = items.reversed().compactMap { item -> ScheduledTaskDraft.Suggestion? in
                guard case .userMessage(let text) = item.content else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), seen.insert(trimmed).inserted else { return nil }
                return ScheduledTaskDraft.Suggestion(text: trimmed, at: item.at)
            }
            await MainActor.run {
                var draft = draft
                draft.suggestions = Array(prompts.prefix(8))
                if let first = draft.suggestions.first { draft.prompt = first.text }
                ScheduledTasks.shared.newTask(draft)
            }
        }
    }
}
