import SwiftUI
import AppKit
import NemsProtocol

/// Settings › Tasks: what agents may do with tasks, the MCP server for agents outside
/// Nems, attachments, and the project templates (Settings › Tasks › Templates).
struct TasksSettingsView: View {
    @AppStorage("settings.tasks.section") private var section = "general"

    var body: some View {
        VStack(spacing: 0) {
            IconSwitch(selection: $section, segments: [
                .init(value: "general", title: "Agents", icon: "person.2", help: "What agents can do with your tasks"),
                .init(value: "templates", title: "Templates", icon: "square.on.square", help: "Projects to start from"),
            ])
            .padding(.top, 12)
            .padding(.bottom, 4)
            if section == "templates" {
                TemplatesEditor()
            } else {
                TasksAgentSettings()
            }
        }
    }
}

private struct TasksAgentSettings: View {
    @State private var tasks = TasksModel.shared
    @State private var copied = false
    @State private var working: MCPConnector.Client?
    @State private var results: [MCPConnector.Client: String] = [:]

    private var settings: Binding<TasksSettings> {
        Binding(get: { tasks.settings }, set: { tasks.saveSettings($0) })
    }

    private static var command: String { "claude mcp add nems -- \(MCPConnector.Server.nems.commandLine)" }

    var body: some View {
        Form {
            Section {
                ForEach(TasksSettings.AgentAccess.allCases, id: \.self) { access in
                    AccessChoice(access: access, isSelected: settings.wrappedValue.agentAccess == access) {
                        settings.wrappedValue.agentAccess = access
                    }
                }
                Toggle("Ask me before an agent deletes anything", isOn: settings.askBeforeDeleting)
                    .disabled(settings.wrappedValue.agentAccess != .readWrite)
                Toggle("Agents can create projects", isOn: settings.agentsCanCreateProjects)
                    .disabled(settings.wrappedValue.agentAccess != .readWrite)
            } header: {
                Text("Agents can")
            } footer: {
                Text("Agents use the same tasks as you through Nems' tools (`tasks_get`, `tasks_update`…) and `nems task`. Every change they make shows in the task's activity.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Text("Agents in Nems panes get the tools automatically. Others connect to the MCP server:")
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.command)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.chip, in: RoundedRectangle(cornerRadius: 6))
                HStack(spacing: 8) {
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.command, forType: .string)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    }
                    ForEach(MCPConnector.Client.allCases) { client in
                        Button("Add to \(client.name)") { add(to: client) }
                            .disabled(working != nil)
                    }
                    if working != nil { ProgressView().controlSize(.small) }
                }
                ForEach(MCPConnector.Client.allCases) { client in
                    if let result = results[client] {
                        Text(result)
                            .font(.caption)
                            .foregroundStyle(result.hasPrefix("Added") ? Theme.done : Theme.alertText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text("Use from any agent")
            }

            Section {
                Picker("Largest attachment", selection: settings.attachmentLimitMB) {
                    ForEach([10, 25, 50, 100, 250, 500], id: \.self) { size in
                        Text("\(size) MB").tag(size)
                    }
                }
            } header: {
                Text("Attachments")
            } footer: {
                Text("Files are kept once, however many tasks use them, in Nems' data folder.")
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Sync tasks to your Nems account")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.accentText)
                        Text("Pro · coming in phase 2. Same tasks on every Mac and on iPhone.")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.accentText.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Text("SOON")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.accentText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.accentBorder.opacity(0.5), in: Capsule())
                }
                .padding(10)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accentBorder))
                .listRowInsets(EdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6))
                .accessibilityElement(children: .combine)
                .accessibilityHint("Not available yet")
            }
        }
        .formStyle(.grouped)
    }

    private func add(to client: MCPConnector.Client) {
        working = client
        results[client] = nil
        Task {
            do {
                if await MCPConnector.state(of: client, server: .nems) == .connected {
                    results[client] = "Added: \(client.name) already has the nems server."
                } else {
                    try await MCPConnector.connect(client, server: .nems)
                    results[client] = "Added to \(client.name). New \(client.name) sessions get the task tools."
                }
            } catch {
                results[client] = "\(client.name): \(error)"
            }
            working = nil
        }
    }
}

/// One of the three "Agents can" choices, as a radio row with a subtitle.
private struct AccessChoice: View {
    let access: TasksSettings.AgentAccess
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Theme.textPrimary)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var title: String {
        switch access {
        case .readWrite: "Read and change tasks"
        case .readOnly: "Only read tasks"
        case .hidden: "Not see tasks"
        }
    }

    private var subtitle: String {
        switch access {
        case .readWrite: "Create, update, link, comment, attach"
        case .readOnly: "Useful for agents you don't fully trust"
        case .hidden: "The tools are hidden from agents"
        }
    }
}
