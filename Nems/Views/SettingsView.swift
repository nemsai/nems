import SwiftUI
import NemsAgents
import NemsProtocol

/// The app's Settings window: General, Alerts, Appearance, Agents, Sandbox (profiles),
/// iPhone & iPad.
struct SettingsView: View {
    /// Kept, so the sidebar's iPhone row can open the right tab.
    @AppStorage("settings.tab") private var tab = "general"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
            AlertsSettingsView()
                .tabItem { Label("Alerts", systemImage: "bell") }
                .tag("alerts")
            AppearanceSettingsView()
                .tabItem { Label("Appearance", systemImage: "paintpalette") }
                .tag("appearance")
            AgentToolsSettingsView()
                .tabItem { Label("Agents", systemImage: "sparkles") }
                .tag("agents")
            TasksSettingsView()
                .tabItem { Label("Tasks", systemImage: "checklist") }
                .tag("tasks")
            SandboxProfilesSettingsView()
                .tabItem { Label("Sandbox", systemImage: "shield.lefthalf.filled") }
                .tag("sandbox")
            RemoteSettingsView()
                .tabItem { Label("iPhone & iPad", systemImage: "iphone") }
                .tag("remote")
        }
        .frame(width: 560, height: 680)
        // Esc closes Settings. A key equivalent of the window, so it works whatever has focus.
        .background {
            Button("Close Settings") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

/// Notifications and sounds for agents, and Do Not Disturb.
struct AlertsSettingsView: View {
    @State private var preferences = AppPreferences.shared

    var body: some View {
        Form {
            Section {
                Toggle("Notify me when an agent needs me", isOn: $preferences.notificationsEnabled)
                Toggle("Also notify when an agent is done", isOn: $preferences.notifiesWhenDone)
                    .disabled(!preferences.notificationsEnabled)
            } header: {
                Text("Notifications")
            } footer: {
                Text("Clicking a notification opens the agent's tab.")
                    .foregroundStyle(.secondary)
            }

            Section {
                AgentSoundPicker(title: "When an agent needs me", selection: $preferences.needsYouSound)
                AgentSoundPicker(title: "When an agent is done", selection: $preferences.doneSound)
            } header: {
                Text("Sounds")
            } footer: {
                Text("Sounds play even with notifications off, but not for the pane you're looking at.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Do Not Disturb", isOn: $preferences.doNotDisturb)
            } footer: {
                Text("Silences every notification and sound; also from the menu bar (⌥⇧⌘D). Mute single workspaces or groups from their menu in the sidebar.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Keep awake, history, restore, agents and the background server.
struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model

    @State private var preferences = AppPreferences.shared

    var body: some View {
        Form {
            KeepAwakeSettingsSection()

            HistorySettingsSection()

            SearchHistorySettingsSection()

            RestoreSettingsSection()

            Section("Terminal") {
                Toggle("Show scroll bar", isOn: $preferences.showsTerminalScrollBar)
                Text("Appears on the right edge of a pane while scrolling or when the pointer is near it. Drag it to move through the output.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section("Keyboard") {
                Toggle("Show shortcuts while holding ⌘", isOn: $preferences.showsShortcutHints)
                Text("Tabs show ⌘1 to ⌘9 and workspaces ⌥⌘1 to ⌥⌘9 until you let go. ⌥⌘[ and ⌥⌘] go to the previous and next workspace.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section("Menu bar and Dock") {
                Toggle("Show Nems in the menu bar", isOn: $preferences.showsMenuBarItem)
                Toggle("Show the “needs you” count on the Dock icon", isOn: $preferences.showsDockBadge)
            }

            if BuildConfig.analyticsAppKey != nil {
                Section("Privacy") {
                    Toggle("Share anonymous usage data", isOn: $preferences.sharesUsageData)
                    Text("Which features are used and how often, the app and macOS version, and rough sizes like the number of tabs. Never what's in your terminals, commands, files, folders, names or web pages, and nothing that identifies you.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Background server") {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(model.registry.isConnected ? Theme.done : Theme.idle)
                            .frame(width: 7, height: 7)
                        Text(model.registry.isConnected ? "Running" : "Not connected")
                    }
                }
                if let pid = model.registry.serverPID {
                    LabeledContent("Process", value: "\(pid)")
                }
                LabeledContent("Sessions", value: "\(model.registry.serverSessionCount)")
                Text("Sessions run in the background server, so quitting Nems leaves them running. Reopen the app to pick up where you left off.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Show Data Folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([NemsPaths.state])
                    }
                    Spacer()
                    Button("Quit and Stop All Sessions…", role: .destructive) {
                        AppLifecycle.confirmQuitAndStopSessions()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.registry.refreshSessionCount() }
    }

    /// One line any script can print to report its status.
}

/// Picks an alert sound; choosing one plays it.
private struct AgentSoundPicker: View {
    let title: String
    @Binding var selection: String

    var body: some View {
        Picker(title, selection: $selection) {
            Text("None").tag(AgentSound.none)
            Text("Alert sound").tag(AgentSound.systemAlert)
            Divider()
            ForEach(AgentSound.named, id: \.self) { name in
                Text(name).tag(name)
            }
        }
        .onChange(of: selection) { _, sound in AgentSound.play(sound) }
    }
}
