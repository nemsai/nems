import SwiftUI
import NemsAgents
import NemsProtocol

/// Settings › Agents: how Nems knows what agents are doing, the `nems` skills, and the
/// `nems mcp` server for Claude Code and Codex.
struct AgentToolsSettingsView: View {
    @State private var refresh = 0
    @State private var installError: String?

    var body: some View {
        Form {
            AgentStatusSettingsSection()

            Section {
                SkillsGrid(refresh: $refresh, error: $installError)
            } header: {
                Text("Skills")
            } footer: {
                Text("Skills teach agents the `nems` command. They install into ~/.claude/skills and ~/.codex/skills. From a terminal: npx skills add nemsai/nems")
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(MCPConnector.Client.allCases) { client in
                    MCPRow(client: client, server: .nems)
                }
                LabeledContent("Command") {
                    Text(MCPConnector.commandLine)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
            } header: {
                Text("MCP server")
            } footer: {
                Text("`nems mcp` offers the browser commands as MCP tools (browser_open, browser_snapshot, browser_click…), sim_open and sim_device for the iOS Simulator pane, and tasks_list, tasks_get, tasks_update… for your Tasks. Agents started in a Nems pane drive the panes of their tab. Other MCP clients can use the command above.")
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(MCPConnector.Client.allCases) { client in
                    MCPRow(client: client, server: .xcode)
                }
            } header: {
                Text("Xcode tools")
            } footer: {
                Text("Xcode's own MCP server (`xcrun mcpbridge`) lets agents tap, type and read the screen of a simulator, and build and run the project open in Xcode. Open a simulator pane, and agents use the one in their tab: `nems sim device` gives its ID. The first time an agent opens your project through them, Xcode asks you to approve it.")
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Environment") {
                    Text("NEMS_PANE_ID · NEMS_WORKSPACE_ID · NEMS_SOCKET_PATH")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            } header: {
                Text("Panes")
            } footer: {
                Text("Every pane gets these variables. Browser panes keep cookies and logins separate per workspace. Right-click a page and choose Inspect Element for the Web Inspector, or attach Safari's from its Develop menu.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .alert("Couldn't install the skill", isPresented: Binding(get: { installError != nil }, set: { if !$0 { installError = nil } })) {
            Button("OK") { installError = nil }
        } message: {
            Text(installError ?? "")
        }
    }
}

/// The agents Nems recognizes, each with its mark, and the escape sequence for everything else.
private struct AgentStatusSettingsSection: View {
    @State private var copiedExample = false

    static let scriptExample = #"printf '\e]7501;state=working:app=my-tool\a'"#

    private static let agents = AgentCatalog.all.sorted {
        AgentCatalog.displayName(for: $0).localizedCaseInsensitiveCompare(AgentCatalog.displayName(for: $1)) == .orderedAscending
    }

    var body: some View {
        Section {
            LabeledContent("Detected automatically") {
                Text("\(Self.agents.count) agents")
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .leading), count: 3), alignment: .leading, spacing: 8) {
                ForEach(Self.agents, id: \.self) { agent in
                    HStack(spacing: 7) {
                        AgentBadge(agent: agent, size: 18)
                        Text(AgentCatalog.displayName(for: agent))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .help(AgentCatalog.displayName(for: agent))
                }
            }
            .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text("Your own scripts")
                HStack {
                    Text(Self.scriptExample)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button(copiedExample ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.scriptExample, forType: .string)
                        copiedExample = true
                    }
                }
                Text("States: idle, working, blocked (needs you), done, error, clear. Add :msg=<base64> for a short note.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Agent status")
        } footer: {
            Text("Nothing to set up. Nems recognizes these agents when they run in a pane and reads their screen to tell whether they are working, need you, or are done. Agents that report their own status through the Program Status Protocol (OSC 7501), like Claude Code, are used as they report. Other programs run normally, with no status shown.")
                .foregroundStyle(.secondary)
        }
    }
}

/// Skills down the side, Claude Code and Codex across the top: each cell installs, updates
/// or removes one skill for one agent.
private struct SkillsGrid: View {
    @Binding var refresh: Int
    @Binding var error: String?

    private static let cellWidth: CGFloat = 104

    var body: some View {
        let _ = refresh
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                ForEach(NemsSkills.Agent.allCases) { agent in
                    VStack(spacing: 5) {
                        AgentBadge(agent: agent.badgeID, size: 26)
                        Text(agent.name)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: Self.cellWidth)
                }
            }
            ForEach(NemsSkills.all) { skill in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(skill.id, systemImage: skill.symbol)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        Text(skill.summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(NemsSkills.Agent.allCases) { agent in
                        SkillCell(skill: skill, agent: agent, refresh: $refresh, error: $error)
                            .frame(width: Self.cellWidth)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct SkillCell: View {
    let skill: NemsSkills.Skill
    let agent: NemsSkills.Agent
    @Binding var refresh: Int
    @Binding var error: String?

    var body: some View {
        let _ = refresh
        let state = NemsSkills.state(of: skill, for: agent)
        switch state {
        case .installed:
            Menu {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([NemsSkills.file(of: skill, for: agent)])
                }
                Divider()
                Button("Remove", role: .destructive) {
                    try? NemsSkills.remove(skill, for: agent)
                    refresh += 1
                }
            } label: {
                Label("Installed", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(Theme.done)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("\(skill.id) is installed for \(agent.name)")
        case .missing, .outdated:
            Button(state == .outdated ? "Update" : "Install") {
                do {
                    try NemsSkills.install(skill, for: agent)
                } catch {
                    self.error = error.localizedDescription
                }
                refresh += 1
            }
            .buttonStyle(.borderedProminent)
            .tint(state == .outdated ? Theme.alert : .accentColor)
            .controlSize(.small)
            .help("\(state == .outdated ? "Update" : "Install") \(skill.id) for \(agent.name)")
        }
    }
}

private extension NemsSkills.Agent {
    /// The catalog id `AgentBadge` draws the mark for.
    var badgeID: String { self == .claudeCode ? "claude" : "codex" }
}

private extension NemsSkills.Skill {
    var symbol: String {
        switch id {
        case "nems-browser": "globe"
        case "nems-simulator": "iphone"
        default: "person.2"
        }
    }
}

private extension MCPConnector.Client {
    var badgeID: String { self == .claudeCode ? "claude" : "codex" }
}

private struct MCPRow: View {
    let client: MCPConnector.Client
    let server: MCPConnector.Server
    @State private var state: MCPConnector.State = .checking
    @State private var isWorking = false
    @State private var message: String?

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                if isWorking || state == .checking {
                    ProgressView().controlSize(.small)
                }
                switch state {
                case .connected:
                    Button("Disconnect") { run { try await MCPConnector.disconnect(client, server: server) } }
                case .notConnected:
                    Button("Connect") { run { try await MCPConnector.connect(client, server: server) } }
                case .unavailable:
                    Text("\(client.command) isn't installed")
                        .foregroundStyle(.secondary)
                case .serverUnavailable:
                    Text("This Xcode has no mcpbridge")
                        .foregroundStyle(.secondary)
                case .checking:
                    EmptyView()
                }
            }
            .disabled(isWorking)
        } label: {
            HStack(spacing: 8) {
                AgentBadge(agent: client.badgeID, size: 20)
                mcpLabel
            }
        }
        .task { state = await MCPConnector.state(of: client, server: server) }
    }

    private var mcpLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(client.name)
            if state == .connected {
                Text("Connected").font(.caption).foregroundStyle(Theme.done)
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(Theme.alertText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        isWorking = true
        message = nil
        Task {
            do {
                try await action()
            } catch {
                message = "\(error)"
            }
            state = await MCPConnector.state(of: client, server: server)
            isWorking = false
        }
    }
}

/// Adds `nems mcp`, or Xcode's `xcrun mcpbridge`, to Claude Code and Codex with their
/// own `mcp add` commands.
enum MCPConnector {
    enum Server {
        case nems
        case xcode

        /// The name it's added under.
        var name: String { self == .nems ? "nems" : "xcode" }

        /// The command the agent runs, shell-quoted.
        var commandLine: String {
            switch self {
            case .nems: "'" + MCPConnector.executable.replacingOccurrences(of: "'", with: "'\\''") + "' mcp"
            case .xcode: "xcrun mcpbridge"
            }
        }
    }

    enum Client: String, CaseIterable, Identifiable {
        case claudeCode
        case codex

        var id: String { rawValue }
        var name: String { self == .claudeCode ? "Claude Code" : "Codex" }
        var command: String { self == .claudeCode ? "claude" : "codex" }
    }

    /// `unavailable`: the agent isn't installed; `serverUnavailable`: the server isn't
    /// (an Xcode without mcpbridge).
    enum State { case checking, connected, notConnected, unavailable, serverUnavailable }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// The `nems` script the server keeps on every pane's PATH; its path doesn't change
    /// when Nems moves.
    static var executable: String {
        NemsPaths.dataDirectory.appending(path: "shell-integration/bin/nems").path
    }

    static var commandLine: String {
        "'\(executable)' mcp"
    }

    static func state(of client: Client, server: Server) async -> State {
        guard await shell("command -v \(client.command)").status == 0 else { return .unavailable }
        if server == .xcode, await shell("xcrun --find mcpbridge").status != 0 { return .serverUnavailable }
        let result = await shell("\(client.command) mcp get \(server.name)")
        return result.status == 0 ? .connected : .notConnected
    }

    static func connect(_ client: Client, server: Server) async throws {
        let command = switch client {
        case .claudeCode: "claude mcp add --scope user \(server.name) -- \(server.commandLine)"
        case .codex: "codex mcp add \(server.name) -- \(server.commandLine)"
        }
        let result = await shell(command)
        guard result.status == 0 else {
            throw Failure(description: result.output.isEmpty ? "\(client.command) failed." : String(result.output.prefix(300)))
        }
    }

    static func disconnect(_ client: Client, server: Server) async throws {
        let command = switch client {
        case .claudeCode: "claude mcp remove --scope user \(server.name)"
        case .codex: "codex mcp remove \(server.name)"
        }
        let result = await shell(command)
        guard result.status == 0 else {
            throw Failure(description: result.output.isEmpty ? "\(client.command) failed." : String(result.output.prefix(300)))
        }
    }

    /// Runs in a login shell, so the agents' commands are on the PATH as in Terminal.
    private static func shell(_ command: String) async -> (status: Int32, output: String) {
        await Task.detached {
            let process = Process()
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-l", "-c", command]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return (Int32(-1), error.localizedDescription)
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }.value
    }
}
