import SwiftUI

/// Settings for history suggestions and the ⌃R search.
struct HistorySettingsSection: View {
    @State private var preferences = AppPreferences.shared
    @State private var savedCount = HistoryStore.shared.totalCount
    @State private var isConfirmingClear = false

    var body: some View {
        Section {
            Toggle("Suggest commands from history as you type", isOn: $preferences.suggestsFromHistory)
                .help("→ or Tab accepts the dimmed suggestion, ⌥→ accepts one word.")
            Toggle("⌃R searches history", isOn: $preferences.searchesHistoryWithControlR)
            Toggle("↓ while typing opens history", isOn: $preferences.opensHistoryWithDownArrow)
                .help("Only on a new command line: after ↑, in multi-line commands or in a Tab completion list, ↓ stays with the shell.")
            Picker("Show the search", selection: $preferences.historySearchPlacement) {
                ForEach(HistorySearchPlacement.allCases) { placement in
                    Text(placement.label).tag(placement)
                }
            }
            .disabled(!preferences.searchesHistoryWithControlR && !preferences.opensHistoryWithDownArrow)
            Toggle("Include my shell's own history", isOn: $preferences.usesShellHistory)
                .help("Commands from ~/.zsh_history, ~/.bash_history and fish's history, used after the workspace's own.")
                .onChange(of: preferences.usesShellHistory) { HistoryStore.shared.reloadShellHistory() }
            VStack(alignment: .leading, spacing: 6) {
                Text("Never save")
                TextEditor(text: $preferences.historyIgnoreList)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 54)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Theme.chip, in: RoundedRectangle(cornerRadius: 6))
                Text("One per line: a command (`ssh` also covers `ssh my-host`) or a pattern with `*`.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Saved commands") {
                HStack {
                    Text("\(savedCount)")
                        .foregroundStyle(.secondary)
                    Button("Clear History…") { isConfirmingClear = true }
                        .disabled(savedCount == 0)
                }
            }
        } header: {
            Text("Command history")
        } footer: {
            Text("History is kept per workspace and shared by its tabs. It works at the prompt of zsh, bash and fish through Nems' shell integration, which new shells load automatically, and steps aside when you already use zsh-autosuggestions, fish's own suggestions, fzf or atuin. Commands that look like they contain passwords or tokens, and commands starting with a space, are never saved. Turn history off for a workspace in its settings.")
                .foregroundStyle(.secondary)
        }
        .confirmationDialog("Clear the command history of every workspace?", isPresented: $isConfirmingClear) {
            Button("Clear History", role: .destructive) {
                HistoryStore.shared.clear()
                savedCount = 0
            }
        }
        .onAppear { savedCount = HistoryStore.shared.totalCount }
    }
}
