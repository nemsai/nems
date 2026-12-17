import SwiftUI
import NemsProtocol
import NemsAgents

/// The sheets and alerts of Tasks, on the main window.
struct TasksSheets: ViewModifier {
    @State private var tasks = TasksModel.shared

    func body(content: Content) -> some View {
        @Bindable var tasks = tasks
        content
            .sheet(item: $tasks.newProject) { NewProjectSheet(request: $0) }
            .sheet(item: $tasks.exportRequest) { TasksExportSheet(request: $0) }
            .sheet(item: $tasks.importPreview) { TasksImportSheet(request: $0) }
            .sheet(item: Binding(
                get: { WorkRequest(ids: tasks.workOnTaskIDs ?? tasks.workOnTaskID.map { [$0] } ?? []) },
                set: { if $0 == nil { tasks.workOnTaskID = nil; tasks.workOnTaskIDs = nil } }
            )) { request in
                WorkOnTaskSheet(tasks: AppModel.workOrder(request.ids.compactMap { tasks.summary($0) }))
            }
            .alert("Tasks", isPresented: Binding(get: { tasks.problem != nil }, set: { if !$0 { tasks.problem = nil } })) {
                Button("OK", role: .cancel) { tasks.problem = nil }
            } message: {
                Text(tasks.problem ?? "")
            }
    }
}

/// The tasks "Work on" was asked for.
private struct WorkRequest: Identifiable {
    let ids: [String]
    var id: String { ids.joined(separator: ",") }

    init?(ids: [String]) {
        guard !ids.isEmpty else { return nil }
        self.ids = ids
    }
}

/// "Work on this" (or on several): which agent, and where — a new tab, or an agent pane.
struct WorkOnTaskSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let tasks: [TaskSummary]
    private var task: TaskSummary { tasks[0] }

    @State private var agent = "claude"
    /// nil: a new tab.
    @State private var paneID: UUID?

    private var workspace: Workspace? {
        let project = TasksModel.shared.project(task.projectID)
        return project?.workspaceID.flatMap(UUID.init(uuidString:)).flatMap { id in model.state.workspaces.first { $0.id == id } }
            ?? model.selectedWorkspace
    }

    /// Agents Nems knows, the workspace's default first.
    private var agents: [(id: String, name: String)] {
        var ids = ["claude", "codex", "gemini", "opencode", "cursor-agent", "amp", "grok"]
        let preferred = model.defaultAgentCommand(for: workspace)
        ids.removeAll { $0 == preferred }
        ids.insert(preferred, at: 0)
        return ids.map { id in (id, AgentCatalog.canonicalID(id).map(AgentCatalog.displayName(for:)) ?? id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if tasks.count == 1 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Work on \(task.key)").font(.system(size: 15, weight: .semibold))
                    Text(task.title).font(.system(size: 13)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Work on \(tasks.count) tasks").font(.system(size: 15, weight: .semibold))
                    Text("One agent does them one at a time, in this order:")
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("\(index + 1).").font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.textSecondary)
                                        .frame(width: 18, alignment: .trailing)
                                    Text(task.key).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                                    Text(task.title).font(.system(size: 12)).lineLimit(1)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 140)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            Form {
                Picker("Where", selection: $paneID) {
                    Text("A new tab in \(workspace?.name ?? "this workspace")").tag(UUID?.none)
                    let panes = workspace.map { model.agentPanes(in: $0) } ?? []
                    if !panes.isEmpty {
                        Divider()
                        ForEach(panes, id: \.paneID) { pane in
                            Text(pane.note.map { "\(pane.title) — \($0)" } ?? pane.title).tag(Optional(pane.paneID))
                                // Typing into a question or permission prompt could answer it.
                                .selectionDisabled(pane.note == "needs you")
                        }
                    }
                }
                if paneID == nil {
                    Picker("Agent", selection: $agent) {
                        ForEach(agents, id: \.id) { agent in
                            Text(agent.name).tag(agent.id)
                        }
                    }
                }
            }
            .formStyle(.columns)
            if let paneID, let workspace,
               let note = model.agentPanes(in: workspace).first(where: { $0.paneID == paneID })?.note {
                Label(note == "busy"
                      ? "This agent is busy. The task waits in its input and starts when it's done."
                      : "This agent is waiting for you. Answer it first.",
                      systemImage: "clock")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("The agent gets:").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Text(AppModel.workPrompt(for: tasks))
                    .lineLimit(6)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.chip, in: RoundedRectangle(cornerRadius: 6))
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Start") {
                    AppModel.LastWorkChoice.save(agent: agent, paneID: paneID)
                    model.work(on: tasks, agent: agent, inPane: paneID)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear(perform: restoreLastChoice)
    }

    /// The agent and place picked last time, when they're still on offer.
    private func restoreLastChoice() {
        let last = AppModel.LastWorkChoice.agent
        agent = last.flatMap { id in agents.contains { $0.id == id } ? id : nil } ?? model.defaultAgentCommand(for: workspace)
        if let pane = AppModel.LastWorkChoice.paneID, let workspace,
           let choice = model.agentPanes(in: workspace).first(where: { $0.paneID == pane }), choice.note != "needs you" {
            paneID = pane
        }
    }
}
