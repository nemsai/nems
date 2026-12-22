import SwiftUI
import AppKit
import NemsProtocol
import NemsAgents

/// Tabs of the selected workspace, with a "+" for a new tab.
struct TabBarView: View {
    /// Just taller than the selected tab, which reaches its bottom edge.
    static let barHeight: CGFloat = 42
    @Environment(AppModel.self) private var model
    let workspace: Workspace
    @State private var renamingTabID: UUID?
    @State private var isEndDropTargeted = false
    @State private var stripWidth: CGFloat = 0
    @State private var tabsWidth: CGFloat = 0
    @State private var scrollPosition = ScrollPosition(idType: UUID.self)
    @State private var scrollMetrics = ScrollMetrics()
    @State private var wheelMonitor: Any?
    @State private var isStripHovered = false
    /// The strip moved lately: the indicator shows until it has been still a moment.
    @State private var isScrolling = false
    @State private var scrollQuietTask: Task<Void, Never>?
    /// The tab being dragged along the bar, and how far.
    @State private var drag: TabDrag?
    @State private var chipWidths: [UUID: CGFloat] = [:]

    struct TabDrag: Equatable {
        var id: UUID
        /// The pointer's movement since the drag started.
        var translation: CGFloat = 0
        /// How far the tab's own place moved as it swapped with its neighbors.
        var shift: CGFloat = 0
        var offset: CGFloat { translation - shift }
    }

    private static let tabSpacing: CGFloat = 6

    struct ScrollMetrics: Equatable {
        var offset: CGFloat = 0
        var contentWidth: CGFloat = 0
        var visibleWidth: CGFloat = 0
    }

    /// Room the inline "+" and the minimum end area need after the tabs.
    private let trailingRoom: CGFloat = 6 + NewTabButton.width + 6 + 40

    /// Tabs no longer fit. Measured from the tabs alone, so moving "+" in or out of the
    /// strip cannot flip the result back and forth.
    private var isOverflowing: Bool {
        stripWidth > 0 && tabsWidth + trailingRoom > stripWidth + 0.5
    }

    /// Shows where the visible tabs sit in the whole strip, only while tabs overflow.
    @ViewBuilder private var scrollIndicator: some View {
        let metrics = scrollMetrics
        if metrics.contentWidth > metrics.visibleWidth + 0.5, metrics.visibleWidth > 0 {
            let fraction = metrics.visibleWidth / metrics.contentWidth
            let thumbWidth = max(24, metrics.visibleWidth * fraction)
            let travel = metrics.visibleWidth - thumbWidth
            let progress = min(max(metrics.offset / (metrics.contentWidth - metrics.visibleWidth), 0), 1)
            Capsule()
                .fill(Theme.textSecondary.opacity(isStripHovered ? 0.7 : 0.4))
                .frame(width: thumbWidth, height: 3)
                // Like macOS's overlay scrollers: only while scrolling.
                .opacity(isScrolling ? 1 : 0)
                .animation(.easeOut(duration: isScrolling ? 0.1 : 0.4), value: isScrolling)
                .offset(x: travel * progress)
                .frame(width: metrics.visibleWidth, alignment: .leading)
                .padding(.leading, 12)
                .padding(.bottom, 4)
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.15), value: isStripHovered)
                .accessibilityHidden(true)
        }
    }

    private var newTabButton: some View {
        NewTabButton()
    }

    /// A horizontal strip ignores a plain mouse wheel; this turns vertical wheel movement
    /// over the tab bar into horizontal scrolling. Trackpad swipes scroll natively.
    private func installWheelMonitor() {
        guard wheelMonitor == nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            MainActor.assumeIsolated {
                let metrics = scrollMetrics
                guard metrics.contentWidth > metrics.visibleWidth,
                      abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return event }
                let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12
                let maxOffset = metrics.contentWidth - metrics.visibleWidth
                let target = min(max(metrics.offset - step, 0), maxOffset)
                scrollPosition.scrollTo(x: target)
                return nil
            }
        }
    }

    /// Shows the indicator, and hides it once the strip has been still for a moment.
    private func scrollMoved() {
        if !isScrolling { isScrolling = true }
        scrollQuietTask?.cancel()
        scrollQuietTask = Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            isScrolling = false
        }
    }

    private func removeWheelMonitor() {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
    }

    /// Empty space after the last tab: it is the window's title bar, so a double-click
    /// zooms (or whatever the system setting says); drop a tab to move it last, drop a
    /// pane to give it a tab of its own.
    /// What double-clicking a title bar does in System Settings › Desktop & Dock:
    /// zoom (the default), minimize, or nothing.
    private static func titleBarDoubleClick() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.miniaturize(nil)
        case "None", "Do Nothing": break
        default: window.zoom(nil)
        }
    }

    private var endArea: some View {
        Color.clear
            .frame(minWidth: 40, maxWidth: .infinity, minHeight: 32)
            .background(isEndDropTargeted ? Theme.accentSoft.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { Self.titleBarDoubleClick() }
            .dropDestination(for: String.self) { items, _ in
                switch items.first.flatMap(DragPayload.init) {
                case .tab(let id)?:
                    model.moveTabToEnd(id)
                    return true
                case .pane(let id)?:
                    model.movePaneToNewTab(id)
                    return true
                default:
                    return false
                }
            } isTargeted: { isEndDropTargeted = $0 }
    }

    /// Moves the tab along the bar under the pointer: it swaps places with a neighbor once
    /// it is past half of it. Dragged out of the bar, it becomes a regular drag, to drop on
    /// a workspace in the sidebar or into a pane.
    private func dragChanged(_ tab: TerminalTab, _ value: DragGesture.Value) {
        var current = drag?.id == tab.id ? drag! : TabDrag(id: tab.id)
        if drag?.id != tab.id, tab.id != model.selectedTab?.id { model.selectTab(tab.id) }
        if abs(value.translation.height) > 36 {
            drag = nil
            TabDragSource.shared.begin(tabID: tab.id, title: model.title(for: tab))
            return
        }
        current.translation = value.translation.width
        let width = chipWidths[tab.id] ?? 0
        // The model's order: `workspace` is this view's copy from before any swap.
        while let tabs = model.state.workspaces.first(where: { $0.id == workspace.id })?.tabs,
              let index = tabs.firstIndex(where: { $0.id == tab.id }) {
            if current.offset > 0, index + 1 < tabs.count {
                let next = chipWidths[tabs[index + 1].id] ?? width
                guard current.offset > next / 2 + Self.tabSpacing / 2, swap(tab.id, by: 1) else { break }
                current.shift += next + Self.tabSpacing
            } else if current.offset < 0, index > 0 {
                let previous = chipWidths[tabs[index - 1].id] ?? width
                guard -current.offset > previous / 2 + Self.tabSpacing / 2, swap(tab.id, by: -1) else { break }
                current.shift -= previous + Self.tabSpacing
            } else {
                break
            }
        }
        drag = current
    }

    /// `workspace` is a value from before the swap; the model has the new order.
    private func swap(_ id: UUID, by delta: Int) -> Bool {
        withAnimation(.snappy(duration: 0.18)) { model.shiftTab(id, by: delta) }
    }

    private func dragEnded() {
        withAnimation(.snappy(duration: 0.2)) { drag = nil }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            // The strip takes all the width the bar has and scrolls once tabs overflow.
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    HStack(alignment: .bottom, spacing: 6) {
                        ForEach(workspace.tabs) { tab in
                            let isDragged = drag?.id == tab.id
                            let index = workspace.tabs.firstIndex { $0.id == tab.id } ?? 9
                            TabChip(
                                tab: tab,
                                workspace: workspace,
                                isSelected: tab.id == model.selectedTab?.id,
                                shortcutNumber: index < 9 ? index + 1 : nil,
                                renamingTabID: $renamingTabID,
                                isDragged: isDragged,
                                onDrag: { dragChanged(tab, $0) },
                                onDragEnd: { dragEnded() }
                            )
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { chipWidths[tab.id] = $0 }
                            .offset(x: isDragged ? drag?.offset ?? 0 : 0)
                            .zIndex(isDragged ? 2 : (tab.id == model.selectedTab?.id ? 1 : 0))
                            // The dragged tab follows the pointer exactly; the others slide.
                            .transaction { if isDragged { $0.animation = nil } }
                            // Middle-click closes a tab, as in browsers.
                            .onMiddleClick { model.closeTab(tab.id) }
                            .id(tab.id)
                        }
                    }
                    // Tabs keep their natural width; the strip scrolls instead of squeezing them.
                    .fixedSize(horizontal: true, vertical: false)
                    // Room for the selected tab's feet at the strip's ends.
                    .padding(.horizontal, ConnectedTabShape.foot)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabsWidth = $0 }
                    // While everything fits, "+" follows the last tab.
                    if !isOverflowing { newTabButton.frame(height: ConnectedTabShape.height) }
                    endArea.frame(height: ConnectedTabShape.height)
                }
                // The tabs sit on the bar's bottom edge; "+" and the end area stay level with them.
                .frame(minWidth: stripWidth, minHeight: Self.barHeight, alignment: .bottomLeading)
                .scrollTargetLayout()
            }
            // System scrollers would take layout space in the bar when a mouse is attached,
            // so a thin indicator is drawn instead.
            .scrollIndicators(.never)
            .scrollPosition($scrollPosition)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stripWidth = $0 }
            .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                ScrollMetrics(offset: geometry.contentOffset.x, contentWidth: geometry.contentSize.width, visibleWidth: geometry.containerSize.width)
            } action: { old, metrics in
                scrollMetrics = metrics
                if metrics.offset != old.offset { scrollMoved() }
            }
            .onHover { hovering in
                isStripHovered = hovering
                hovering ? installWheelMonitor() : removeWheelMonitor()
            }
            .onDisappear { removeWheelMonitor() }
            // Bring the selected tab into view on launch and when switching workspaces.
            .task(id: workspace.id) {
                try? await Task.sleep(for: .milliseconds(50))
                if let id = model.selectedTab?.id { scrollPosition.scrollTo(id: id) }
            }
            .onChange(of: model.selectedTab?.id) { _, id in
                guard let id else { return }
                withAnimation(.snappy(duration: 0.2)) { scrollPosition.scrollTo(id: id) }
            }

            // With many tabs, "+" stays pinned at the edge so it is always reachable. These
            // sit level with the tab titles (the tabs are on the bar's bottom edge).
            if isOverflowing { newTabButton.frame(height: ConnectedTabShape.height) }

            PanelToggles(tab: model.selectedTab)
                .frame(height: ConnectedTabShape.height)

            if model.selectedTab?.isBroadcasting == true {
                Button {
                    model.toggleBroadcast()
                } label: {
                    Label("Broadcasting", systemImage: "dot.radiowaves.left.and.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.alertText)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Theme.alertSoft, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.alertBorder))
                }
                .buttonStyle(.plain)
                .help("Typing goes to every pane in this tab. Click to stop (⌥⌘I).")
                .frame(height: ConnectedTabShape.height)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Self.barHeight)
        // The bottom line is under the tabs, so the selected one covers it and stays open
        // to its content.
        .background(alignment: .bottom) {
            ZStack(alignment: .bottom) {
                Theme.chromeBackground.opacity(Theme.surfaceOpacity)
                Theme.border.frame(height: 1)
            }
        }
        .overlay(alignment: .bottomLeading) { scrollIndicator }
    }
}

private struct TabChip: View {
    @Environment(AppModel.self) private var model
    let tab: TerminalTab
    let workspace: Workspace
    let isSelected: Bool
    /// ⌘1–⌘9 reach the first nine tabs: shown while ⌘ is held (`ShortcutHints`).
    var shortcutNumber: Int?
    @Binding var renamingTabID: UUID?
    var isDragged = false
    var onDrag: (DragGesture.Value) -> Void = { _ in }
    var onDragEnd: () -> Void = {}
    @State private var isHovered = false
    @State private var isDropTargeted = false
    @State private var draftTitle = ""
    @FocusState private var isEditing: Bool

    private var showsShortcut: Bool { shortcutNumber != nil && ShortcutHints.shared.isShowing }

    var body: some View {
        HStack(spacing: 8) {
            if tab.isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.textSecondary)
            }
            // A Tasks board leads with the checklist, like the Tasks button.
            if tab.root.panes.first?.isTasksBoard == true, tab.root.panes.count == 1 {
                Image(systemName: "checklist")
                    .font(.system(size: 12))
                    .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
            }
            let agents = tab.root.panes.compactMap { model.registry.status(for: $0.id) }
            // The agents' marks lead; their state follows the name (below).
            if !agents.isEmpty {
                // The most urgent agent's state sits on the front mark, as in the agents
                // list: a spinner while working.
                AgentBadgeStack(agents: agents, state: agents.max(by: { $0.state.urgency < $1.state.urgency })?.state)
                    .help(agents.map { "\($0.agent): \($0.stateLabel)\($0.message.map { " — \($0)" } ?? "")" }.joined(separator: "\n"))
            }
            if renamingTabID == tab.id {
                TextField("Tab name", text: $draftTitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 120)
                    .focused($isEditing)
                    .onSubmit(commitRename)
                    .onExitCommand {
                        renamingTabID = nil
                        model.isEditingName = false
                        model.focusSelectedPaneSoon()
                    }
                    .onDisappear { model.isEditingName = false }
                    .onChange(of: isEditing) { _, editing in
                        if !editing { commitRename() }
                    }
            } else {
                Text(model.title(for: tab))
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textTertiary)
                    .lineLimit(1)
                    .frame(maxWidth: 180)
            }
            // Without an agent, a ring after the name when the shell's command failed; a
            // tab that's fine shows nothing.
            if agents.isEmpty, let terminal = model.registry.existingTerminal(tab.focusedPaneID),
               let status = terminal.exitStatus, status != 0 {
                StatusDot(terminal: terminal, agent: nil)
            } else if let activity = model.commandActivity(forTab: tab) {
                // Also beside agents: their state sits on their marks before the name, a
                // dev server in the next pane gets its dot after it.
                CommandActivityDot(activity: activity)
                    // Opening the tab shows how it ended.
                    .task(id: isSelected) {
                        if isSelected, case .finished = activity { model.clearFinishedCommands(inTab: tab) }
                    }
            }
            if tab.root.panes.contains(where: { model.registry.existingTerminal($0.id)?.spec.sandbox != nil }) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.done)
                    .help("Sandboxed")
            }
            if tab.root.panes.count > 1 {
                Text("\(tab.root.panes.count)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 4)
                    .background(Theme.chip, in: Capsule())
                    .help("\(tab.root.panes.count) panes")
            }
            if !tab.isPinned {
                Button {
                    model.closeTab(tab.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity((isSelected || isHovered) && !showsShortcut ? 1 : 0)
                .help("Close tab")
                .accessibilityLabel("Close tab")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, tab.isPinned ? 12 : 6)
        .frame(height: 32)
        // Over the close button's place, so the tabs don't shift.
        .overlay(alignment: .trailing) {
            if showsShortcut, let shortcutNumber {
                ShortcutBadge(text: "⌘\(shortcutNumber)")
                    .padding(.trailing, 4)
            }
        }
        .animation(.easeOut(duration: 0.12), value: showsShortcut)
        .background(!isSelected && isHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent, lineWidth: 1.5)
            }
        }
        // As tall as the space down to the bar's bottom edge: the selected tab reaches it
        // and opens into the tab's content, as in a browser.
        .padding(.vertical, ConnectedTabShape.inset)
        .background {
            if isSelected {
                ConnectedTabShape()
                    .fill(Theme.windowBackground.opacity(Theme.surfaceOpacity))
                ConnectedTabShape(isOutline: true)
                    .stroke(Theme.border, lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            // The tab bar is the window's title bar: over a tab, a drag moves the tab,
            // never the window.
            if let window = NSApp.currentEvent?.window { window.isMovable = !hovering }
        }
        .onDisappear {
            if isHovered { NSApp.windows.forEach { if !$0.isMovable { $0.isMovable = true } } }
        }
        // Select on the first click right away; a double-click recognized alongside it
        // renames. Stacking a count-2 tap before a single tap would delay every switch.
        .onTapGesture {
            // A click in the name field being edited places the cursor; it isn't a select.
            guard renamingTabID != tab.id else { return }
            model.selectTab(tab.id)
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded { beginRename() })
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        // A drag of its own rather than `.draggable`: the tab moves along the bar live, and
        // the gesture keeps the title bar from taking the drag to move the window.
        .gesture(
            // Measured in the window: the tab itself moves under the pointer.
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged(onDrag)
                .onEnded { _ in onDragEnd() },
            including: renamingTabID == tab.id ? .subviews : .all
        )
        .shadow(color: .black.opacity(isDragged ? 0.18 : 0), radius: 6, y: 2)
        // Tabs dropped on a tab reorder; panes dropped on a tab join it as a split.
        .dropDestination(for: String.self) { items, _ in
            switch items.first.flatMap(DragPayload.init) {
            case .tab(let id)?:
                withAnimation(.snappy(duration: 0.2)) { model.moveTab(id, before: tab.id) }
                return true
            case .pane(let id)?:
                model.movePane(id, toTab: tab.id)
                return true
            default:
                return false
            }
        } isTargeted: { isDropTargeted = $0 }
        .contextMenu { menu }
    }

    @ViewBuilder private var menu: some View {
        Button("Rename…") { beginRename() }
        Button("Duplicate") { model.duplicateTab(tab.id) }
        Button(tab.isPinned ? "Unpin" : "Pin") { model.togglePin(tab.id) }
        Menu("Move to Workspace") {
            ForEach(model.state.workspaces.filter { $0.id != workspace.id }) { other in
                Button(other.name) { model.moveTab(tab.id, toWorkspace: other.id) }
            }
        }
        .disabled(model.state.workspaces.count < 2)
        Divider()
        Button("Close Tab") { model.closeTab(tab.id) }
        Button("Close Other Tabs") { model.closeOtherTabs(tab.id) }
            .disabled(!model.hasOtherClosableTabs(tab.id))
        Button("Close All Tabs") { model.closeAllTabs(inWorkspace: workspace.id) }
        Divider()
        Button("Reopen Closed Tab") { model.reopenClosedTab() }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!model.canReopenClosedTab)
    }

    private func beginRename() {
        draftTitle = tab.customTitle ?? model.title(for: tab)
        renamingTabID = tab.id
        model.isEditingName = true
        // Focus once the text field is in the hierarchy.
        Task { @MainActor in isEditing = true }
    }

    private func commitRename() {
        guard renamingTabID == tab.id else { return }
        model.renameTab(tab.id, to: draftTitle)
        renamingTabID = nil
        model.isEditingName = false
        model.focusSelectedPaneSoon()
    }
}

/// State indicator on tabs: the agent's state when one reports through OSC 7501,
/// otherwise a plain shell dot, or a ring when the process failed.
struct StatusDot: View {
    let terminal: PaneTerminal?
    let agent: AgentStatus?

    var body: some View {
        if let agent {
            AgentIndicator(state: agent.state)
                .help("\(agent.agent): \(agent.stateLabel)\(agent.message.map { " — \($0)" } ?? "")")
        } else if let status = terminal?.exitStatus, status != 0 {
            Circle()
                .strokeBorder(Theme.alert, lineWidth: 1.5)
                .frame(width: 8, height: 8)
                .help("Exited with status \(status)")
        } else {
            Circle()
                .fill(Theme.idle)
                .frame(width: 8, height: 8)
        }
    }
}

/// The agents running in a tab's panes: one mark per kind of agent, tightly overlapping
/// like a stack of cards (the first pane's in front). Past three kinds, a "+N" count. The
/// tab shows their most urgent state after its name.
private struct AgentBadgeStack: View {
    let agents: [AgentStatus]
    /// Drawn on the front mark.
    var state: AgentState?
    private static let size: CGFloat = 16
    private static let maxShown = 3

    /// The marks to draw: each agent once, in pane order.
    private var kinds: [String] {
        var seen = Set<String>()
        return agents
            .map { $0.app ?? $0.agent }
            .filter { seen.insert(AgentCatalog.canonicalID($0) ?? $0.lowercased()).inserted }
    }

    var body: some View {
        let kinds = kinds
        let shown = min(kinds.count, Self.maxShown)
        HStack(spacing: 4) {
            // Each mark behind shows only a sliver: ~6 points per extra agent.
            HStack(spacing: -Self.size * 0.62) {
                ForEach(Array(kinds.prefix(shown).enumerated()), id: \.offset) { index, agent in
                    AgentBadge(agent: agent, state: index == 0 ? state : nil, size: Self.size)
                        // A thin ring in the chip's color keeps overlapping marks apart.
                        .background(
                            RoundedRectangle(cornerRadius: Self.size * 0.3)
                                .fill(Theme.paneBackground)
                                .padding(-1.5)
                        )
                        .zIndex(Double(shown - index))
                }
            }
            if kinds.count > shown {
                Text("+\(kinds.count - shown)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .help(agents.map { "\($0.agent): \($0.stateLabel)\($0.message.map { " — \($0)" } ?? "")" }.joined(separator: "\n"))
        .accessibilityElement()
        .accessibilityLabel(agents.map { "\($0.agent), \($0.stateLabel)" }.joined(separator: "; "))
    }
}

/// Tasks, Code and Notes: one icon group on a gray track. The open panel's icon is a
/// raised tile with a › pointing the way the panel slides away, so it reads as "click
/// to close"; the tooltip says so, with the shortcut.
private struct PanelToggles: View {
    @Environment(AppModel.self) private var model
    let tab: TerminalTab?

    /// 147, 4k, 12k, 1.3m: short enough for a tooltip line.
    static func compact(_ value: Int) -> String {
        switch value {
        case ..<1_000: "\(value)"
        // Up to 999,499: anything above would round to "1000k".
        case ..<999_500: "\(Int((Double(value) / 1_000).rounded()))k"
        case ..<10_000_000: String(format: "%.1fm", Double(value) / 1_000_000).replacingOccurrences(of: ".0m", with: "m")
        default: "\(Int((Double(value) / 1_000_000).rounded()))m"
        }
    }

    var body: some View {
        let ready = TasksModel.shared.readyCount(workspace: model.selectedWorkspace?.id) ?? 0
        let counts = CodeChangeCounter.shared.counts.flatMap { $0.tabID == tab?.id && $0.hasChanges ? $0 : nil }
        let hasNote = tab.map { NoteStore.shared.hasNote($0.id) } ?? false
        let changes = counts.map { counts in
            let lines = [counts.added > 0 ? "+\(Self.compact(counts.added))" : nil, counts.removed > 0 ? "−\(Self.compact(counts.removed))" : nil]
                .compactMap { $0 }.joined(separator: " ")
            let files = counts.files > 0 ? "\(counts.files) file\(counts.files == 1 ? "" : "s") changed\(counts.newFiles > 0 ? " (\(counts.newFiles) new)" : "")" : nil
            return [files, lines.isEmpty ? nil : "\(lines) lines"].compactMap { $0 }.joined(separator: " · ")
        }
        HStack(spacing: 2) {
            PanelToggle(
                name: "Tasks", icon: "checklist", shortcut: "⌘⇧K",
                isOpen: model.isTasksPanelOpen,
                badge: ready > 0 ? .count(ready) : nil,
                detail: ready > 0 ? "\(ready) ready" : nil,
                action: model.toggleTasksPanel
            )
            PanelToggle(
                name: "Code", icon: "chevron.left.forwardslash.chevron.right", shortcut: "⌘⇧R",
                isOpen: model.isReviewPanelOpen,
                badge: counts == nil ? nil : .dot(Theme.done),
                detail: changes,
                action: model.toggleReviewPanel
            )
            PanelToggle(
                name: "Notes", icon: "note.text", shortcut: "⌘⇧N",
                isOpen: model.isNotePanelOpen,
                badge: hasNote ? .dot(Theme.accent) : nil,
                detail: hasNote ? "This tab has a note" : nil,
                action: model.toggleNotePanel
            )
        }
        // A switched tab is counted now, not at the next tick (its dot would be missing).
        .task(id: tab?.id) { CodeChangeCounter.shared.refreshSoon() }
        .padding(3)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 9))
        .fixedSize()
    }
}

/// One icon of the group. Closed: the icon, with a badge when there's something to see.
/// Open: a raised tile with the icon and a ›, which darkens on hover.
private struct PanelToggle: View {
    enum Badge {
        case count(Int)
        case dot(Color)
    }

    let name: String
    let icon: String
    let shortcut: String
    let isOpen: Bool
    let badge: Badge?
    /// A second tooltip line: "3 ready", "+12 −4 lines changed".
    let detail: String?
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .frame(width: 18, height: 18)
                    .overlay(alignment: .topTrailing) {
                        if !isOpen { badgeView.offset(x: 6, y: -5) }
                    }
                if isOpen {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHovered ? Theme.textPrimary : Theme.textSecondary)
                }
            }
            .foregroundStyle(isOpen || isHovered ? Theme.textPrimary : Theme.textTertiary)
            .padding(.horizontal, isOpen ? 9 : 8)
            .frame(height: 26)
            .background {
                if isOpen {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Theme.paneBackground)
                        .shadow(color: .black.opacity(0.10), radius: 1.5, y: 0.5)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border))
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 6).fill(Theme.hoverRow)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.snappy(duration: 0.15), value: isOpen)
        .help((isOpen ? "Close \(name) panel \(shortcut)" : "Show \(name) panel \(shortcut)") + (detail.map { "\n\($0)" } ?? ""))
        .accessibilityLabel(name)
        .accessibilityValue(detail ?? "")
        .accessibilityHint(isOpen ? "Closes the \(name) panel" : "Opens the \(name) panel")
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    @ViewBuilder private var badgeView: some View {
        switch badge {
        case .count(let count):
            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 3.5)
                .frame(minWidth: 13, minHeight: 13)
                .background(Color(light: 0xC2780A, dark: 0xE0962A), in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.chip, lineWidth: 1.5))
        case .dot(let color):
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .overlay(Circle().strokeBorder(Theme.chip, lineWidth: 1.5))
                .offset(x: -1, y: 1)
        case nil:
            EmptyView()
        }
    }
}

/// A tab dragged out of the tab bar: a regular drag, so it can be dropped on a workspace
/// in the sidebar, on the end of the bar, or into a pane.
@MainActor
final class TabDragSource: NSObject, NSDraggingSource {
    static let shared = TabDragSource()

    func begin(tabID: UUID, title: String) {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDragged,
              let view = event.window?.contentView else { return }
        let item = NSPasteboardItem()
        item.setString(DragPayload.tab(tabID).string, forType: .string)
        let dragItem = NSDraggingItem(pasteboardWriter: item)
        let image = PaneDragHandle.HandleView.dragImage(title: title)
        let point = view.convert(event.locationInWindow, from: nil)
        dragItem.setDraggingFrame(
            NSRect(x: point.x - 16, y: point.y - image.size.height / 2, width: image.size.width, height: image.size.height),
            contents: image
        )
        view.beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
}

/// The selected tab: rounded at the top, open at the bottom, with feet that curve out
/// into the bar's bottom line, so it reads as the top of the content below it. The
/// outline leaves the bottom open.
struct ConnectedTabShape: Shape {
    var isOutline = false

    /// The chip is 32 tall; this much above and below makes it reach the bar's bottom.
    static let inset: CGFloat = 3
    static let height: CGFloat = 32 + inset * 2
    /// How far each foot reaches past the tab's sides.
    static let foot: CGFloat = 8
    private let corner: CGFloat = 9

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let foot = Self.foot
        // Half a point in, so the 1-point outline is crisp and its ends meet the bar's line.
        let bottom = rect.maxY - (isOutline ? 0.5 : 0)
        let left = rect.minX + (isOutline ? 0.5 : 0)
        let right = rect.maxX - (isOutline ? 0.5 : 0)
        let top = rect.minY + (isOutline ? 0.5 : 0)
        path.move(to: CGPoint(x: left - foot, y: bottom))
        path.addQuadCurve(to: CGPoint(x: left, y: bottom - foot), control: CGPoint(x: left, y: bottom))
        path.addLine(to: CGPoint(x: left, y: top + corner))
        path.addQuadCurve(to: CGPoint(x: left + corner, y: top), control: CGPoint(x: left, y: top))
        path.addLine(to: CGPoint(x: right - corner, y: top))
        path.addQuadCurve(to: CGPoint(x: right, y: top + corner), control: CGPoint(x: right, y: top))
        path.addLine(to: CGPoint(x: right, y: bottom - foot))
        path.addQuadCurve(to: CGPoint(x: right + foot, y: bottom), control: CGPoint(x: right, y: bottom))
        if !isOutline { path.closeSubpath() }
        return path
    }
}
