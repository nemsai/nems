import SwiftUI

/// "Welcome back. Restart what was running?" after the sessions were rebuilt.
struct RestoreSheet: View {
    @Environment(AppModel.self) private var model
    let offer: RestoreOffer

    @State private var checked: Set<UUID> = []
    @State private var restartAutomatically = false
    @State private var didLoad = false
    /// Restart was clicked: a spinner until the commands are on their way.
    @State private var isRestarting = false

    private var askable: [RestoreItem] { offer.items.filter { !$0.isAlwaysRestarted } }
    /// Agents resumed on their own aren't listed, only counted.
    private var listed: [RestoreItem] { offer.items.filter { !$0.isResumedAgent } }
    private var resumedAgents: [RestoreItem] { offer.items.filter(\.isResumedAgent) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                MascotView(size: 34)
                    .frame(width: 48, height: 48)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 6) {
                    Text("Welcome back. Restart what was running?")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding([.horizontal, .top], 24)
            .padding(.bottom, 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(groups, id: \.name) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.name.uppercased())
                                .font(.system(size: 11, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.bottom, 6)
                            ForEach(group.items) { item in
                                row(item)
                            }
                        }
                    }
                    if !resumedAgents.isEmpty {
                        Label(resumedNote, systemImage: "arrow.counterclockwise")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.accentText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !offer.quietWorkspaces.isEmpty {
                        Text(quietNote)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 18)
            }
            .frame(maxHeight: 420)
            .disabled(isRestarting)

            Theme.hairline.frame(height: 1)
            HStack(spacing: 12) {
                Toggle("Restart checked commands automatically next time", isOn: $restartAutomatically)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .disabled(isRestarting)
                Spacer()
                if isRestarting {
                    ProgressView()
                        .controlSize(.small)
                    Text(checked.count == 1 ? "Restarting 1 command…" : "Restarting \(checked.count) commands…")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                }
                Button("Not now") {
                    model.finishRestore(restarting: [], alwaysRestart: false)
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isRestarting)
                Button(checked.isEmpty ? "Restart" : "Restart \(checked.count) \(checked.count == 1 ? "command" : "commands")") {
                    restart()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(checked.isEmpty || isRestarting)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .frame(width: 620)
        .background(Theme.paneBackground)
        .interactiveDismissDisabled(isRestarting)
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            // Risky commands (sudo, deploys, pushes, deletions) start unchecked.
            checked = Set(askable.filter { $0.risk == nil }.map(\.paneID))
        }
    }

    /// Shows the spinner first, then does the work once it's drawn: restarting redraws
    /// every pane it touches, which can take a moment with many commands.
    private func restart() {
        guard !isRestarting else { return }
        isRestarting = true
        let chosen = checked
        let always = restartAutomatically
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            model.finishRestore(restarting: chosen, alwaysRestart: always)
        }
    }

    private var subtitle: String {
        let reason = offer.didReboot ? "Your Mac restarted." : "The sessions were stopped."
        let workspaces = offer.workspaceCount == 1 ? "Your workspace" : "All \(offer.workspaceCount) workspaces"
        let tabs = offer.tabCount == 1 ? "1 tab" : "\(offer.tabCount) tabs"
        return "\(reason) \(workspaces), \(tabs) and their notes are back. Pick the commands to start again."
    }

    private var resumedNote: String {
        let tabs = resumedAgents.map(\.tabTitle).joined(separator: ", ")
        let count = resumedAgents.count
        return "\(count == 1 ? "1 agent session was" : "\(count) agent sessions were") resumed where \(count == 1 ? "it" : "they") left off: \(tabs)."
    }

    private var quietNote: String {
        let names = offer.quietWorkspaces.joined(separator: ", ")
        return offer.quietWorkspaces.count == 1
            ? "\(names) had no long-running commands. Its tabs open as fresh shells in the same folders."
            : "\(names) had no long-running commands. Their tabs open as fresh shells in the same folders."
    }

    private var groups: [(name: String, items: [RestoreItem])] {
        var result: [(name: String, items: [RestoreItem])] = []
        for item in listed {
            let name = model.state.workspaces.first { $0.id == item.workspaceID }?.name ?? "Workspace"
            if let index = result.firstIndex(where: { $0.name == name }) {
                result[index].items.append(item)
            } else {
                result.append((name, [item]))
            }
        }
        return result
    }

    private func row(_ item: RestoreItem) -> some View {
        let isChecked = item.isAlwaysRestarted || checked.contains(item.paneID)
        return HStack(spacing: 12) {
            Toggle("", isOn: Binding(
                get: { isChecked },
                set: { on in
                    if on { checked.insert(item.paneID) } else { checked.remove(item.paneID) }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(item.isAlwaysRestarted)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.tabTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if item.running.agent != nil {
                        Text("Agent")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 4))
                    }
                    if let risk = item.risk {
                        Label("\(risk), off by default", systemImage: "exclamationmark.triangle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.alertText)
                    }
                    if item.isAlwaysRestarted {
                        Text("· always restarts")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Text(item.restartCommand)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.restartCommand + (item.running.directory.map { "\nin \($0)" } ?? ""))
            }
            Spacer(minLength: 12)
            Text(SessionRestore.durationLabel(item.running.duration))
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(isChecked && !item.isAlwaysRestarted ? Theme.chip.opacity(0.7) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button("Never Ask for This Command") { model.neverAskAgain(item) }
        }
    }
}

/// "Was running before the restart: pnpm dev" at the top of a pane, after "Not now".
struct RestartBanner: View {
    @Environment(AppModel.self) private var model
    let paneID: UUID
    let offer: RunningCommand
    @State private var alwaysRestart = false
    /// The resume command; finding an agent's session reads its logs, so not on every draw.
    @State private var command: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accentText)
            Text("Was running before the restart:")
                .font(.system(size: 12))
                .foregroundStyle(Theme.accentText)
            Text(command ?? offer.command)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 5))
            Spacer(minLength: 8)
            Toggle("Always restart", isOn: $alwaysRestart)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
                .fixedSize()
            Button("Restart") {
                model.restartOffered(inPane: paneID, always: alwaysRestart)
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .tint(Theme.textPrimary)
            Button {
                model.dismissRestartOffer(inPane: paneID)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accentText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.accentSoft)
        .task(id: offer) {
            let offer = offer
            command = await Task.detached(priority: .userInitiated) { SessionRestore.restartCommand(for: offer) }.value
        }
        .overlay(alignment: .bottom) { Theme.accentBorder.frame(height: 1) }
    }
}

/// Settings: the "Always restart" and "Never ask" choices.
struct RestoreSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var preferences = AppPreferences.shared
        Section {
            Toggle("Resume agent sessions automatically", isOn: $preferences.resumesAgentsAutomatically)
            Text("Claude Code, Codex and other agents continue their conversation with their resume command. Turn it off to be asked about them too.")
                .font(.callout)
                .foregroundStyle(.secondary)
            let rules = model.state.restartRules ?? []
            if rules.isEmpty {
                Text("No choices yet. They are added from the restore sheet and the pane banner after a restart.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(rules) { rule in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.command)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(rule.workspaceID.flatMap { id in model.state.workspaces.first { $0.id == id }?.name } ?? "All workspaces")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: Binding(
                        get: { rule.action },
                        set: { action in
                            var changed = rule
                            changed.action = action
                            model.updateRestartRule(changed)
                        }
                    )) {
                        ForEach(RestartRule.Action.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Button {
                        model.removeRestartRule(rule.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Forget this choice")
                }
            }
        } header: {
            Text("After a restart")
        } footer: {
            Text("When your Mac restarts or all sessions are stopped, Nems brings back every workspace, tab, note and the recent output of each pane, then resumes agent sessions and asks which other long-running commands to start again. Commands restart on their own only if you chose “Always restart”; ones with sudo, deploys, pushes or deletions are always asked about and start unchecked.")
                .foregroundStyle(.secondary)
        }
    }
}
