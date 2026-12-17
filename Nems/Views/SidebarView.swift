import SwiftUI
import NemsProtocol

/// Left column: app name, history search, workspaces and groups, then the agents panel.
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    /// Position of the window buttons the header lines up with.
    var trafficLights = TrafficLightsLayout()
    @State private var isDropTargeted = false
    @State private var isTopDropTargeted = false
    /// The sidebar's height, so the agents panel can't be dragged over every workspace.
    @State private var height: CGFloat = 0
    @State private var listHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            searchButton
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    workspacesHeader
                    ForEach(model.workspaces(in: nil)) { workspace in
                        WorkspaceRow(workspace: workspace)
                    }
                    ForEach(model.state.groups) { group in
                        GroupSection(group: group)
                    }
                    if model.state.workspaces.isEmpty {
                        emptyHint
                    }
                }
                // Fills the list's whole height, so right-clicking below the last
                // workspace offers to add one; rows keep their own menus.
                .frame(maxWidth: .infinity, minHeight: listHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .contextMenu {
                    Button("New Workspace") { model.newWorkspace(rename: true) }
                    Button("New Group") { model.newGroup() }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
            // A slim indicator shows when there are more workspaces than fit.
            .thinScrollIndicator()
            AgentsPanel(maxHeight: max(80, height - 280))
            footer
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        // The 24-point header row is centered on the window's traffic lights.
        .padding(EdgeInsets(top: max(4, trafficLights.centerY - 12), leading: 12, bottom: 12, trailing: 12))
        .background {
            ZStack {
                SidebarMaterial()
                Theme.sidebarTint.opacity(0.55)
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Theme.accent, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        // Dropping a folder from Finder anywhere on the sidebar adds it as a workspace.
        .dropDestination(for: URL.self) { urls, _ in
            let folders = urls.filter { url in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            }
            guard !folders.isEmpty else { return false }
            model.addWorkspaces(folders)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    private var header: some View {
        HStack(spacing: 8) {
            // Room for the traffic lights; the logo starts 12 points after the zoom button.
            Spacer().frame(width: max(0, trafficLights.trailingX - 8))
            MascotView(size: 18)
            Text("Nems")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
        }
        .frame(height: 24)
    }

    private var searchButton: some View {
        Button {
            FindEverywhere.shared.present()
        } label: {
            searchLabel
        }
        .buttonStyle(.plain)
        .help("Find in every session, command and note (⌘⇧F)")
    }

    private var searchLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
            Text("Search history")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("⌘⇧F")
                .font(.system(size: 11))
        }
        .font(.system(size: 13))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Theme.paneBackground.opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
        .contentShape(Rectangle())
        .accessibilityLabel("Search history")
    }

    private var workspacesHeader: some View {
        HStack {
            SectionLabel("Workspaces")
            Spacer()
            Menu {
                Button("New Workspace") { model.newWorkspace(rename: true) }
                Button("New Group") { model.newGroup() }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("New workspace or group")
            .accessibilityLabel("New workspace or group")
        }
        .padding(EdgeInsets(top: 0, leading: 6, bottom: 4, trailing: 0))
        .background(isTopDropTargeted ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 6))
        // Dropping a workspace on the header takes it out of its group.
        .dropDestination(for: String.self) { items, _ in
            guard case .workspace(let id)? = items.first.flatMap(DragPayload.init) else { return false }
            model.moveWorkspace(id, toGroup: nil)
            return true
        } isTargeted: { isTopDropTargeted = $0 }
    }

    private var emptyHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Add a workspace with +, or drop a folder here.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(8)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            Divider().overlay(Theme.border)
                .padding(.bottom, 8)
            ScheduledSidebarRow()
            RemoteSidebarRow()
            KeepAwakeRow()
            SettingsSidebarRow()
        }
    }
}

/// One line of the sidebar's footer: icon, title, and a short value on the right.
struct SidebarCardRow<Trailing: View>: View {
    let icon: String
    var iconColor: Color = Theme.textTertiary
    let title: String
    var isBold = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(iconColor)
                .frame(width: 16)
            Text(title)
                .font(.system(size: 13, weight: isBold ? .semibold : .regular))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 6)
            trailing
                .font(.system(size: 12))
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: 30)
        .contentShape(Rectangle())
    }
}

/// Settings, the footer's last row.
private struct SettingsSidebarRow: View {
    var body: some View {
        SettingsLink {
            SidebarCardRow(icon: "gearshape", title: "Settings") { EmptyView() }
        }
        .buttonStyle(.plain)
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.44)
            .foregroundStyle(Theme.textSecondary)
    }
}

/// One workspace: colored initial, name, git branch.
struct WorkspaceRow: View {
    @Environment(AppModel.self) private var model
    let workspace: Workspace
    @State private var isHovered = false
    @State private var isDropTargeted = false
    @State private var isRenaming = false
    @State private var draftName = ""
    @FocusState private var isEditing: Bool

    /// The Scheduled page, while shown, is the sidebar's selection instead.
    private var isSelected: Bool { model.selectedWorkspace?.id == workspace.id && !ScheduledTasks.shared.isShown }

    /// ⌥⌘1–⌥⌘9, shown while ⌘ is held (`ShortcutHints`).
    private var shortcutNumber: Int? {
        guard ShortcutHints.shared.isShowing,
              let index = model.sidebarWorkspaces.prefix(9).firstIndex(where: { $0.id == workspace.id }) else { return nil }
        return index + 1
    }

    var body: some View {
        HStack(spacing: 10) {
            WorkspaceBadge(workspace: workspace)
            VStack(alignment: .leading, spacing: 1) {
                if isRenaming {
                    TextField("Workspace name", text: $draftName)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        // A field box, as on a tab being renamed: on the tinted row a bare
                        // field looked like the name itself. The text stays in place.
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.accent, lineWidth: 1.5))
                        .padding(.horizontal, -5)
                        .focused($isEditing)
                        .onSubmit(commitRename)
                        .onExitCommand(perform: cancelRename)
                        .onChange(of: isEditing) { _, editing in
                            if !editing { commitRename() }
                        }
                        .onDisappear { model.isEditingName = false }
                } else {
                    Text(workspace.name)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                }
                if let branch = model.branches[workspace.id], !Theme.isCompact {
                    Text(branch)
                        .font(Theme.mono)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            // One mark per row: an agent asking for attention first, then a long command
            // (a dev server, a build), then agents at rest.
            let agentSummary = model.agentSummary(for: workspace)
            let agentNeedsAttention = [.blocked, .working, .error].contains(agentSummary.mostUrgent)
            if !agentNeedsAttention, let activity = model.commandActivity(forWorkspace: workspace) {
                CommandActivityDot(activity: activity)
            } else {
                AgentSummaryIndicator(summary: agentSummary)
            }
            if model.effectiveSettings(for: workspace).isMuted == true {
                Image(systemName: "bell.slash")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .help("Notifications muted")
            }
        }
        // Compact density (Settings → Appearance) fits more workspaces.
        .padding(.horizontal, 8)
        .padding(.vertical, Theme.isCompact ? 4 : 8)
        // Over the row's right end (its agents and mute marks), so nothing shifts.
        .overlay(alignment: .trailing) {
            if let shortcutNumber {
                ShortcutBadge(text: "⌥⌘\(shortcutNumber)")
                    .padding(.trailing, 6)
            }
        }
        .animation(.easeOut(duration: 0.12), value: shortcutNumber)
        .background(background, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent, lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        // Select immediately; the double-click is recognized alongside, so it adds no delay.
        .onTapGesture {
            // A click in the name field being edited places the cursor; it isn't a select.
            guard !isRenaming else { return }
            model.selectWorkspace(workspace.id)
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded { beginRename() })
        .onChange(of: model.renamingWorkspaceID) { _, id in
            if id == workspace.id { beginRename() }
        }
        // A workspace just added appears already asked to be renamed.
        .onAppear {
            if model.renamingWorkspaceID == workspace.id, !isRenaming { beginRename() }
        }
        .help(workspace.path)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(named: "Rename") { beginRename() }
        .draggable(DragPayload.workspace(workspace.id).string)
        // Tabs dropped here move into this workspace; workspaces dropped here reorder.
        .dropDestination(for: String.self) { items, _ in
            switch items.first.flatMap(DragPayload.init) {
            case .tab(let id)?:
                model.moveTab(id, toWorkspace: workspace.id)
                return true
            case .workspace(let id)?:
                model.moveWorkspace(id, before: workspace.id)
                return true
            default:
                return false
            }
        } isTargeted: { isDropTargeted = $0 }
        .contextMenu { WorkspaceMenu(workspace: workspace) }
    }

    private var background: Color {
        if isSelected { return Theme.selectedRow }
        return isHovered ? Theme.hoverRow : .clear
    }

    private func beginRename() {
        draftName = workspace.name
        isRenaming = true
        model.isEditingName = true
        // Focus once the text field is in the hierarchy.
        Task { @MainActor in isEditing = true }
    }

    /// Saves the new name; an empty name keeps the old one.
    private func commitRename() {
        guard isRenaming else { return }
        isRenaming = false
        model.renameWorkspace(workspace.id, to: draftName)
        if model.renamingWorkspaceID == workspace.id { model.renamingWorkspaceID = nil }
        model.isEditingName = false
        model.focusSelectedPaneSoon()
    }

    private func cancelRename() {
        isRenaming = false
        if model.renamingWorkspaceID == workspace.id { model.renamingWorkspaceID = nil }
        model.isEditingName = false
        model.focusSelectedPaneSoon()
    }
}

/// Actions on a workspace, shared by the context menu.
struct WorkspaceMenu: View {
    @Environment(AppModel.self) private var model
    let workspace: Workspace

    var body: some View {
        Button("New Tab") {
            model.selectWorkspace(workspace.id)
            model.newTab()
        }
        Divider()
        Button("Rename") { model.renamingWorkspaceID = workspace.id }
        Menu("Color") {
            ForEach(Theme.workspacePalette, id: \.self) { hex in
                Button {
                    model.setColor(hex, forWorkspace: workspace.id)
                } label: {
                    Label { Text(Theme.colorName(hex)) } icon: { Theme.swatch(hex, checked: workspace.colorHex == hex) }
                }
            }
            Divider()
            // Any color, from the color well in Workspace Settings.
            Button("Custom…") { model.settingsTarget = .workspace(workspace.id) }
        }
        // A picture of its own, or the website's icon: chosen in Workspace Settings.
        Button(workspace.iconID == nil ? "Set Icon…" : "Change Icon…") { model.settingsTarget = .workspace(workspace.id) }
        Menu("Move to Group") {
            Button("None") { model.moveWorkspace(workspace.id, toGroup: nil) }
                .disabled(workspace.groupID == nil)
            if !model.state.groups.isEmpty { Divider() }
            ForEach(model.state.groups) { group in
                Button(group.name) { model.moveWorkspace(workspace.id, toGroup: group.id) }
                    .disabled(workspace.groupID == group.id)
            }
        }
        let isMuted = model.effectiveSettings(for: workspace).isMuted == true
        Button(isMuted ? "Unmute Notifications" : "Mute Notifications") {
            model.setMuted(!isMuted, workspace: workspace.id)
        }
        Button("Workspace Settings…") { model.settingsTarget = .workspace(workspace.id) }
        Divider()
        Button("Remove Workspace", role: .destructive) { model.removeWorkspace(workspace.id) }
    }

}

/// A collapsible group of workspaces.
struct GroupSection: View {
    @Environment(AppModel.self) private var model
    let group: WorkspaceGroup
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { model.toggleCollapsed(group.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(group.isCollapsed ? 0 : 90))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 12)
                    if let hex = group.settings.colorHex {
                        Circle().fill(Color(hex: hex)).frame(width: 7, height: 7)
                    }
                    SectionLabel(group.name)
                    Spacer()
                    if group.settings.isMuted == true {
                        Image(systemName: "bell.slash")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if group.isCollapsed {
                        // A collapsed group still shows its agents, so "needs you" is never hidden.
                        let summary = model.agentSummary(forGroup: group.id)
                        if summary.total > 0 {
                            AgentSummaryIndicator(summary: summary)
                        } else {
                            Text("\(model.workspaces(in: group.id).count)")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                .padding(EdgeInsets(top: 10, leading: 4, bottom: 4, trailing: 6))
                .background(isDropTargeted ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(group.name) group, \(group.isCollapsed ? "collapsed" : "expanded")")
            .dropDestination(for: String.self) { items, _ in
                guard case .workspace(let id)? = items.first.flatMap(DragPayload.init) else { return false }
                model.moveWorkspace(id, toGroup: group.id)
                return true
            } isTargeted: { isDropTargeted = $0 }
            .contextMenu {
                Button("New Workspace in Group") { model.newWorkspace(group: group.id, rename: true) }
                Button("Open All Workspaces") { model.openAll(group: group.id) }
                Button(group.settings.isMuted == true ? "Unmute All" : "Mute All") {
                    model.setMuted(group.settings.isMuted != true, group: group.id)
                }
                Divider()
                Button("Rename…") { model.renameRequest = .group(group.id, group.name) }
                Button("Group Settings…") { model.settingsTarget = .group(group.id) }
                Divider()
                Button("Delete Group", role: .destructive) { model.deleteGroup(group.id) }
            }

            if !group.isCollapsed {
                ForEach(model.workspaces(in: group.id)) { workspace in
                    WorkspaceRow(workspace: workspace)
                }
                if model.workspaces(in: group.id).isEmpty {
                    Text("Drag workspaces here")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(EdgeInsets(top: 2, leading: 22, bottom: 6, trailing: 0))
                }
            }
        }
    }
}

/// Every agent across workspaces, "needs you" first. Clicking a row opens its pane.
struct AgentsPanel: View {
    @Environment(AppModel.self) private var model
    /// The most the list may take; the rest of the sidebar stays with the workspaces.
    let maxHeight: CGFloat
    @State private var listHeight: CGFloat = 0
    /// How tall the list may grow before it scrolls; set by dragging the divider above it.
    @AppStorage("sidebar.agentsHeight") private var heightLimit: Double = Self.defaultHeight
    @State private var dragStartHeight: CGFloat?
    @State private var isDividerHovered = false

    private static let defaultHeight: Double = 300
    private static let minHeight: CGFloat = 60

    /// The list's height as shown: its rows, up to the limit.
    private var shownHeight: CGFloat {
        min(listHeight, min(CGFloat(heightLimit), maxHeight))
    }

    /// The line between workspaces and agents. Drag it to give agents more or less room;
    /// double-click for the default.
    private var divider: some View {
        Divider().overlay(isDividerHovered || dragStartHeight != nil ? Theme.accent : Theme.border)
            .frame(maxWidth: .infinity)
            .frame(height: 9)
            .contentShape(Rectangle())
            .pointerStyle(.rowResize)
            .onHover { isDividerHovered = $0 }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartHeight ?? shownHeight
                        dragStartHeight = start
                        // Up (negative) makes the agents list taller.
                        heightLimit = Double(min(max(start - value.translation.height, Self.minHeight), maxHeight))
                    }
                    .onEnded { _ in dragStartHeight = nil }
            )
            .onTapGesture(count: 2) { heightLimit = Self.defaultHeight }
            .help("Drag to resize the agents list; double-click to reset")
            .accessibilityLabel("Agents list divider")
    }

    var body: some View {
        let entries = model.agentEntries
        // Scheduled runs behave like agents: they show here with a clock while they run.
        let runs = ScheduledTasks.shared.activeRuns
        let count = entries.count + runs.count
        VStack(alignment: .leading, spacing: 4) {
            divider
                .padding(.bottom, 2)
            HStack {
                SectionLabel("Agents")
                Spacer()
                Text(count == 1 ? "1 agent" : "\(count) agents")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 4)
            if count == 0 {
                Text("Agents like Claude Code show up here while they run.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 6)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                // Grows with its rows up to a cap, then scrolls, so workspaces keep room.
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(runs) { run in
                            ScheduledRunAgentRow(run: run)
                        }
                        let groups = entries.groupedByState
                        ForEach(groups) { group in
                            AgentGroupHeader(group: group)
                                .padding(.horizontal, 8)
                                .padding(.top, group.state == groups.first?.state && runs.isEmpty ? 0 : 8)
                            ForEach(group.entries) { entry in
                                // The Scheduled page, while shown, is the sidebar's selection instead.
                                AgentRow(entry: entry, isCurrent: entry.paneID == model.focusedPaneID && !ScheduledTasks.shared.isShown)
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                // A slim indicator shows when there are more agents than fit.
                .thinScrollIndicator()
                .frame(height: shownHeight)
            }
        }
    }
}

/// "Working 2": the state in its color, and how many agents are in it.
struct AgentGroupHeader: View {
    let group: AgentGroup

    var body: some View {
        HStack(spacing: 6) {
            Text(group.state.label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(group.state.headerColor)
            Text("\(group.entries.count)")
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension AgentState {
    var headerColor: Color {
        switch self {
        case .blocked, .error: Theme.alertText
        case .working: Theme.working
        case .done: Theme.done
        case .idle: Theme.textSecondary
        }
    }
}

/// An agent: state, name, "workspace › tab", and how long it has been in its state.
private struct AgentRow: View {
    @Environment(AppModel.self) private var model
    let entry: AgentEntry
    let isCurrent: Bool
    @State private var isHovered = false

    private var status: AgentStatus { entry.status }
    private var needsYou: Bool { status.state == .blocked }

    var body: some View {
        Button {
            model.revealPane(entry.paneID)
        } label: {
            // The connector stays outside the row's highlight, so a helper that needs you
            // (or is selected) is boxed on its own, not with the line to its parent.
            HStack(spacing: 2) {
                if entry.depth > 0 {
                    HelperConnector()
                        .padding(.leading, 8 + CGFloat(entry.depth - 1) * 14)
                }
                row
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(([status.stateLabel, status.title, status.message] + [entry.parentID == nil ? nil : "Helper started with nems run"]).compactMap { $0 }.joined(separator: " — "))
        .accessibilityLabel("\(status.agent), \(status.stateLabel), \(entry.workspaceName), \(entry.tabTitle)")
        .accessibilityHint("Opens the agent's pane")
    }

    private var row: some View {
        HStack(spacing: 9) {
            AgentBadge(agent: status.app ?? status.agent, state: status.state, size: 22)
            VStack(alignment: .leading, spacing: 1) {
                // Where it runs first; the agent's name and latest line small below.
                Text("\(entry.workspaceName) › \(entry.tabTitle)")
                    .font(.system(size: 12.5, weight: needsYou ? .semibold : .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text([status.agent, TasksModel.shared.task(forPane: entry.paneID)?.key, status.message ?? status.title].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            trailing
                .font(.system(size: 11, weight: needsYou ? .semibold : .regular))
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, Theme.isCompact ? 3 : 5)
        .background(background, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(needsYou ? Theme.alertBorder : .clear)
        }
    }

    /// "Needs you", time while working, otherwise the state.
    @ViewBuilder private var trailing: some View {
        switch status.state {
        case .blocked:
            // Short enough for the row; the kind (permission, question…) is in the tooltip.
            Text("Needs you").foregroundStyle(Theme.alertText)
        case .working:
            Group {
                if let progress = status.progress {
                    Text("\(progress)%")
                } else {
                    ElapsedText(since: status.since)
                }
            }
            .foregroundStyle(Theme.working)
        case .done:
            Text("Done").foregroundStyle(Theme.done)
        case .error:
            Text("Failed").foregroundStyle(Theme.alertText)
        case .idle:
            Text("Idle").foregroundStyle(Theme.textSecondary)
        }
    }

    private var background: Color {
        if needsYou { return Theme.alertSoft }
        if isCurrent { return Theme.selectedRow }
        return isHovered ? Theme.hoverRow : .clear
    }
}

/// The bend from a parent agent down to a helper it started with `nems run`.
private struct HelperConnector: View {
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 3, y: -6))
            path.addLine(to: CGPoint(x: 3, y: 8))
            path.addQuadCurve(to: CGPoint(x: 9, y: 13), control: CGPoint(x: 3, y: 13))
            path.addLine(to: CGPoint(x: 12, y: 13))
        }
        .stroke(Theme.textSecondary.opacity(0.45), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        .frame(width: 12, height: 22)
        .accessibilityHidden(true)
    }
}
