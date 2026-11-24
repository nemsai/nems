import SwiftUI
import NemsProtocol

/// The menu bar icon: the mascot's face in its current mood, without counts (the menu
/// lists the agents).
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let summary = model.agentSummary
        let keepingAwake = KeepAwakeController.shared.isKeepingAwake
        // The menu bar keeps only an image and plain text in a label, so a coffee cup
        // saying Nems keeps the Mac awake is drawn into the icon itself.
        Image(nsImage: MenuBarIcon.image(mood: MascotMood(summary), keepingAwake: keepingAwake))
        // Lets alerts and other code bring the window back after it was closed.
        .onAppear { model.openMainWindow = { openWindow(id: "main") } }
        // Replaces the image's own description, so it says about the cup too.
        .accessibilityLabel(Self.spokenCounts(summary) + (keepingAwake ? ", keeping the Mac awake" : ""))
    }

    /// Working, needs you and done counts as symbols and numbers; zero counts are left out.
    static func counts(_ summary: AgentSummary) -> Text {
        let parts: [(String, Int)] = [
            ("circle.dashed", summary.working),
            ("exclamationmark.circle.fill", summary.needsYou),
            ("checkmark.circle", summary.done),
        ]
        var text: Text?
        for (symbol, count) in parts where count > 0 {
            let part = Text("\(Image(systemName: symbol))\u{2009}\(count)")
            text = text.map { Text("\($0)  \(part)") } ?? part
        }
        return text ?? Text(verbatim: "")
    }

    /// "◌2 !1 ✓3": working, needs you, done.
    static func plainCounts(_ summary: AgentSummary) -> String {
        [("◌", summary.working), ("!", summary.needsYou), ("✓", summary.done)]
            .filter { $0.1 > 0 }
            .map { "\($0.0)\($0.1)" }
            .joined(separator: " ")
    }

    static func spokenCounts(_ summary: AgentSummary) -> String {
        guard summary.total > 0 else { return "Nems, no agents running" }
        return "Nems, \(summary.working) working, \(summary.needsYou) need you, \(summary.done) done"
    }
}

/// The menu bar panel: every agent as a two-line row (click to open it), then Keep
/// Awake, Do Not Disturb and app commands.
struct MenuBarMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var preferences = AppPreferences.shared

    var body: some View {
        let entries = model.agentEntries
        VStack(alignment: .leading, spacing: 0) {
            header(count: entries.count)
            if entries.isEmpty {
                Text("No agents running")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        let groups = entries.groupedByState
                        ForEach(groups) { group in
                            AgentGroupHeader(group: group)
                                .padding(.horizontal, 10)
                                .padding(.top, group.state == groups.first?.state ? 0 : 8)
                                .padding(.bottom, 2)
                            ForEach(group.entries) { entry in
                                MenuBarAgentRow(entry: entry) { open(entry.paneID) }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider().padding(.vertical, 6)
            commands
        }
        .padding(.top, 10)
        .padding(.bottom, 6)
        .frame(width: 320)
    }

    /// "Agents" on the left, how many on the right; the sections below say who needs you.
    private func header(count: Int) -> some View {
        HStack {
            Text("Agents")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            if count > 0 {
                Text(count == 1 ? "1 agent" : "\(count) agents")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var commands: some View {
        VStack(spacing: 0) {
            Menu {
                KeepAwakeModeItems()
            } label: {
                MenuBarCommandLabel(title: "Keep Awake", detail: KeepAwakeController.shared.summary)
            }
            .menuStyle(.button)
            .buttonStyle(MenuBarRowButtonStyle())
            .menuIndicator(.hidden)

            Button {
                preferences.doNotDisturb.toggle()
            } label: {
                MenuBarCommandLabel(title: "Do Not Disturb", detail: preferences.doNotDisturb ? "On" : nil, isChecked: preferences.doNotDisturb)
            }
            .buttonStyle(MenuBarRowButtonStyle())

            Divider().padding(.vertical, 6)

            Button {
                dismissPanel()
                openWindow(id: "main")
                NSApp.activate()
            } label: {
                MenuBarCommandLabel(title: "Open Nems")
            }
            .buttonStyle(MenuBarRowButtonStyle())

            SettingsLink {
                MenuBarCommandLabel(title: "Settings…", shortcut: "⌘,")
            }
            .buttonStyle(MenuBarRowButtonStyle())
            .simultaneousGesture(TapGesture().onEnded {
                dismissPanel()
                NSApp.activate()
            })

            Button {
                NSApp.terminate(nil)
            } label: {
                MenuBarCommandLabel(title: "Quit Nems", shortcut: "⌘Q")
            }
            .buttonStyle(MenuBarRowButtonStyle())
            .keyboardShortcut("q")
        }
        .padding(.horizontal, 6)
    }

    private func open(_ pane: UUID) {
        dismissPanel()
        // Next turn: switching to the pane redraws the window, and done in this one it
        // kept the icon highlighted until that finished.
        DispatchQueue.main.async {
            if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                openWindow(id: "main")
            }
            model.revealPane(pane)
        }
    }

    /// The panel stays open after a click unless closed; it opens again from the icon.
    /// Its icon is un-highlighted right away, not when SwiftUI next notices.
    private func dismissPanel() {
        NSApp.windows
            .first { $0.isVisible && String(describing: type(of: $0)).contains("MenuBarExtra") }?
            .close()
        for window in NSApp.windows where String(describing: type(of: window)).contains("StatusBarWindow") {
            (window.contentView.flatMap(Self.statusButton(in:)))?.highlight(false)
        }
    }

    private static func statusButton(in view: NSView) -> NSStatusBarButton? {
        if let button = view as? NSStatusBarButton { return button }
        return view.subviews.lazy.compactMap(statusButton(in:)).first
    }
}

/// One agent: its state dot, name, and "workspace › tab · what it's doing". A row that
/// needs you is tinted.
private struct MenuBarAgentRow: View {
    let entry: AgentEntry
    let action: () -> Void
    @State private var isHovered = false

    private var needsYou: Bool { entry.status.state == .blocked }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                // Centered on the name's line (13 pt text is about 16 pt tall).
                AgentIndicator(state: entry.status.state, size: 8)
                    .padding(.top, 4.5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.status.agent)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    detail
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 10 + CGFloat(entry.depth) * 14)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(entry.status.message ?? entry.status.stateLabel)
        .accessibilityLabel("\(entry.status.agent), \(entry.status.stateLabel), \(entry.workspaceName), \(entry.tabTitle)")
    }

    private var background: Color {
        if needsYou { return isHovered ? Theme.alertSoft.opacity(0.75) : Theme.alertSoft }
        return isHovered ? Theme.hoverRow : .clear
    }

    /// "api-server › fix auth · wants to run a command"; the time for a working agent.
    @ViewBuilder private var detail: some View {
        let place = "\(entry.workspaceName) › \(entry.tabTitle)"
        switch entry.status.state {
        case .working:
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text("\(place) · \(ElapsedText.format(context.date.timeIntervalSince(entry.status.since)))")
            }
        case .blocked:
            Text("\(place) · \(Self.firstLine(entry.status.message) ?? entry.status.stateLabel.lowercased())")
        default:
            Text("\(place) · \(entry.status.state.label.lowercased())")
        }
    }

    private static func firstLine(_ text: String?) -> String? {
        guard let line = text?.split(whereSeparator: \.isNewline).first else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// A command row in the panel: title, optional detail or shortcut on the right.
private struct MenuBarCommandLabel: View {
    let title: String
    var detail: String?
    var shortcut: String?
    var isChecked = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 8)
            if let detail {
                Text(detail).foregroundStyle(Theme.textSecondary)
            }
            if let shortcut {
                Text(shortcut).foregroundStyle(Theme.textSecondary)
            }
            if isChecked {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Full-width rows that highlight on hover, like menu items.
private struct MenuBarRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(configuration.isPressed ? Theme.hoverRow.opacity(1) : (isHovered ? Theme.hoverRow : .clear))
                )
                .onHover { isHovered = $0 }
        }
    }
}
