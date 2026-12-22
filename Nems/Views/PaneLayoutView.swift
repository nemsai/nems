import SwiftUI
import AppKit
import GhosttyTerminal
import NemsProtocol

/// Draws a tab's split tree (a zoomed pane fills the whole area), with the notes panel
/// beside it.
struct PaneLayoutView: View {
    @Environment(AppModel.self) private var model
    let workspace: Workspace
    let tab: TerminalTab

    @State private var dragStartWidth: Double?
    /// Width while dragging; the model is only updated when the drag ends.
    @State private var liveNotesWidth: Double?
    @State private var isDividerHovered = false

    var body: some View {
        GeometryReader { geometry in
            let panelWidth = clampedNotesWidth(liveNotesWidth ?? self.panelWidth, availableWidth: geometry.size.width)
            HStack(spacing: 0) {
                Group {
                    if let zoomed = tab.zoomedPaneID, let pane = tab.root.pane(zoomed) {
                        PaneView(pane: pane, workspace: workspace, tab: tab)
                    } else {
                        PaneNodeView(node: tab.root, workspace: workspace, tab: tab)
                    }
                }
                // The room every tab's panes get: terminals of tabs not shown yet are made
                // at the size they'll have here (AppModel.expectedTerminalSize).
                .onGeometryChange(for: CGSize.self) { $0.size } action: { model.tabAreaSize = $0 }
                if tab.sidePanel == .code {
                    notesDivider(availableWidth: geometry.size.width)
                        .modifier(HiddenWhileCodeZoomed())
                    // The Code panel's place; the panel itself is laid over it (below).
                    Color.clear.frame(width: panelWidth)
                } else if tab.sidePanel == .notes {
                    notesDivider(availableWidth: geometry.size.width)
                    NotePanel(tab: tab)
                        .frame(width: panelWidth)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else if tab.sidePanel == .tasks {
                    notesDivider(availableWidth: geometry.size.width)
                    TasksPanel(workspace: workspace, tab: tab)
                        .frame(width: panelWidth)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            // Over the panes rather than in their row, so zooming it to the whole tab only
            // changes its width: the terminals keep their size and stay on screen behind
            // it (no resize, no parking), and the panel and its diff aren't rebuilt.
            .overlay(alignment: .trailing) {
                if tab.sidePanel == .code {
                    ZoomableCodePanel(workspace: workspace, tab: tab, width: panelWidth, zoomedWidth: geometry.size.width)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            // A task opened from the panel or a board: a drawer over the tab.
            .overlay(alignment: .trailing) {
                if let taskID = TasksModel.shared.openTaskID, showsTasks {
                    TaskDetailDrawer(taskID: taskID)
                        .frame(width: min(600, geometry.size.width - 40))
                        .transition(.move(edge: .trailing))
                        .id(taskID)
                } else if let epicID = TasksModel.shared.openEpicID, showsTasks {
                    EpicDrawer(epicID: epicID)
                        .frame(width: min(600, geometry.size.width - 40))
                        .transition(.move(edge: .trailing))
                        .id(epicID)
                }
            }
            .animation(.snappy(duration: 0.2), value: TasksModel.shared.openTaskID)
            .animation(.snappy(duration: 0.2), value: TasksModel.shared.openEpicID)
        }
        .padding(12)
        .background(Theme.windowBackground.opacity(Theme.surfaceOpacity))
    }

    /// The tab shows tasks (its panel, or a board), so a task opens over it.
    private var showsTasks: Bool {
        tab.sidePanel == .tasks || tab.root.panes.contains(where: \.isTasksBoard)
    }

    /// The width of the panel that is open: notes, review and tasks each keep their own.
    private var panelWidth: Double {
        switch tab.sidePanel {
        case .code: model.reviewPanelWidth
        case .tasks: model.tasksPanelWidth
        default: model.notePanelWidth
        }
    }

    private func savePanelWidth(_ width: Double?) {
        if tab.sidePanel == .code {
            model.state.reviewPanelWidth = width
        } else if tab.sidePanel == .tasks {
            model.state.tasksPanelWidth = width
        } else {
            model.state.notePanelWidth = width
        }
    }

    /// The terminal keeps at least this much room next to the notes.
    private static let minimumTerminalWidth: Double = 320

    private func clampedNotesWidth(_ width: Double, availableWidth: CGFloat) -> CGFloat {
        let maximum = max(240, Double(availableWidth) - Self.minimumTerminalWidth)
        return CGFloat(min(max(width, 240), maximum))
    }

    /// Drag to resize the notes; double-click to return to the default width.
    private func notesDivider(availableWidth: CGFloat) -> some View {
        Rectangle()
            .fill(isDividerHovered ? Theme.border.opacity(0.8) : .clear)
            .frame(width: 2)
            .frame(width: 12)
            .contentShape(Rectangle())
            .onHover { isDividerHovered = $0 }
            .pointerStyle(.columnResize)
            .gesture(
                // Measured in window coordinates: the divider itself moves while dragging,
                // so its own coordinates would feed back into the width and make it jitter.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartWidth ?? Double(clampedNotesWidth(panelWidth, availableWidth: availableWidth))
                        dragStartWidth = start
                        // The panel is on the right: dragging left makes it wider.
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            liveNotesWidth = Double(clampedNotesWidth(start - value.translation.width, availableWidth: availableWidth))
                        }
                    }
                    .onEnded { _ in
                        // Saved once, when the drag ends.
                        if let liveNotesWidth { savePanelWidth(liveNotesWidth) }
                        liveNotesWidth = nil
                        dragStartWidth = nil
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.snappy(duration: 0.2)) { savePanelWidth(nil) }
            }
            .accessibilityLabel("Notes divider")
            .accessibilityHint("Drag to resize the notes, double-click for the default width")
    }
}

private struct PaneNodeView: View {
    let node: PaneNode
    let workspace: Workspace
    let tab: TerminalTab
    /// Every pane here is hidden: they fold along this axis, as rails or header rows.
    var foldedAlong: SplitAxis?

    var body: some View {
        if let foldedAlong {
            HiddenPaneStrip(panes: node.panes, axis: foldedAlong)
        } else {
            switch node {
            case .leaf(let pane):
                // Keyed by pane, so moving panes around never hands one pane's view (and
                // terminal host) to another.
                PaneView(pane: pane, workspace: workspace, tab: tab)
                    .id(pane.id)
            case .split(let id, let axis, let ratio, let first, let second):
                // One side all hidden folds to its rails or rows; its share of the split is
                // kept for when it comes back. (Both hidden: the split folds further up.)
                let fold: SplitFold? = first.isAllHidden == second.isAllHidden ? nil
                    : first.isAllHidden ? .first(HiddenPaneStrip.length(count: first.panes.count))
                    : .second(HiddenPaneStrip.length(count: second.panes.count))
                SplitView(splitID: id, axis: axis, ratio: ratio, fold: fold) {
                    PaneNodeView(node: first, workspace: workspace, tab: tab, foldedAlong: fold?.isFirst == true ? axis : nil)
                } second: {
                    PaneNodeView(node: second, workspace: workspace, tab: tab, foldedAlong: fold?.isFirst == false ? axis : nil)
                }
            }
        }
    }
}

/// A side of a split whose panes are all hidden, and the room its folds take.
enum SplitFold: Equatable {
    case first(CGFloat)
    case second(CGFloat)

    var isFirst: Bool { if case .first = self { true } else { false } }
}

/// Two panes with a draggable gap between them. Double-click the gap to make them equal.
private struct SplitView<First: View, Second: View>: View {
    @Environment(AppModel.self) private var model
    let splitID: UUID
    let axis: SplitAxis
    let ratio: Double
    var fold: SplitFold?
    @ViewBuilder let first: First
    @ViewBuilder let second: Second
    @State private var isHovered = false

    private let gap: CGFloat = AppModel.splitGap

    var body: some View {
        GeometryReader { geometry in
            let total = (axis == .horizontal ? geometry.size.width : geometry.size.height) - gap
            SplitLayout(axis: axis, ratio: ratio, gap: gap, fold: fold) {
                first
                // Nothing to drag next to folded panes.
                if fold == nil {
                    divider(total: total)
                } else {
                    Color.clear
                }
                second
            }
            // The divider's drag is measured against the whole split.
            .coordinateSpace(.named(splitID))
        }
    }

    private func divider(total: CGFloat) -> some View {
        Rectangle()
            .fill(isHovered ? Theme.border.opacity(0.8) : .clear)
            .frame(width: axis == .horizontal ? 2 : nil, height: axis == .vertical ? 2 : nil)
            .frame(width: axis == .horizontal ? gap : nil, height: axis == .vertical ? gap : nil)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .pointerStyle(axis == .horizontal ? .columnResize : .rowResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named(splitID))
                    .onChanged { value in
                        guard total > 0 else { return }
                        let position = axis == .horizontal ? value.location.x : value.location.y
                        model.setRatio(Double((position - gap / 2) / total), forSplit: splitID)
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.snappy(duration: 0.2)) { model.setRatio(0.5, forSplit: splitID) }
            }
            .accessibilityLabel("Split divider")
            .accessibilityHint("Drag to resize, double-click to make the panes equal")
    }
}

/// Lays out a split's first pane, divider and second pane at exact sizes.
///
/// An HStack or VStack measures each side several times to share out the space, and
/// nested splits repeat that at every level; here each child is proposed its exact size
/// once. (Measured with ten panes it didn't change tab switch time noticeably: it is the
/// simpler layout, not a fix for a hot spot.)
private struct SplitLayout: Layout {
    let axis: SplitAxis
    var ratio: Double
    let gap: CGFloat
    var fold: SplitFold?

    /// Double-clicking a divider animates the ratio.
    var animatableData: Double {
        get { ratio }
        set { ratio = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let horizontal = axis == .horizontal
        let length = horizontal ? bounds.width : bounds.height
        let total = max(0, length - gap)
        let firstLength: CGFloat = switch fold {
        case .first(let length): min(length, total)
        case .second(let length): max(0, total - length)
        case nil: max(0, total * ratio)
        }
        let lengths = [firstLength, gap, max(0, total - firstLength)]
        var offset: CGFloat = 0
        for (subview, part) in zip(subviews, lengths) {
            let origin = horizontal
                ? CGPoint(x: bounds.minX + offset, y: bounds.minY)
                : CGPoint(x: bounds.minX, y: bounds.minY + offset)
            let size = horizontal ? CGSize(width: part, height: bounds.height) : CGSize(width: bounds.width, height: part)
            subview.place(at: origin, anchor: .topLeading, proposal: ProposedViewSize(size))
            offset += part
        }
    }
}

/// One terminal pane: a header with the process and folder, then the terminal itself.
struct PaneView: View {
    @Environment(AppModel.self) private var model
    let pane: Pane
    let workspace: Workspace
    let tab: TerminalTab
    /// Where another pane being dragged over this one would land.
    @State private var dropZone: PaneDropZone?
    @State private var isTaskTarget = false

    var body: some View {
        let isFocused = tab.focusedPaneID == pane.id
        let showsFocus = isFocused && tab.root.panes.count > 1 && tab.zoomedPaneID == nil

        content
            .background(Theme.paneBackground.opacity(Theme.surfaceOpacity))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(showsFocus ? Theme.accent.opacity(0.7) : Theme.border, lineWidth: showsFocus ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
            .overlay {
                // While another pane is dragged, this pane takes the drop (not its terminal).
                if let dragged = model.draggingPaneID, dragged != pane.id {
                    ZStack {
                        PaneDropCatcher(
                            paneID: pane.id,
                            onZoneChange: { dropZone = $0 },
                            onDrop: { id, zone in
                                model.draggingPaneID = nil
                                model.movePane(id, onto: pane.id, edge: zone.edge)
                            }
                        )
                        if let dropZone {
                            PaneDropHighlight(zone: dropZone)
                        }
                    }
                }
            }
            .onChange(of: model.draggingPaneID) { _, dragged in
                if dragged == nil { dropZone = nil }
            }
            // A task dragged from the panel or a board: drop it here to work on it.
            .overlay {
                if TasksModel.shared.draggingTaskID != nil, pane.isTerminal {
                    ZStack {
                        TaskDropCatcher(onTargetChange: { isTaskTarget = $0 }) { id in
                            TasksModel.shared.draggingTaskID = nil
                            model.work(on: id, droppedOn: pane.id)
                        }
                        if isTaskTarget {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Theme.accentSoft)
                                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accent, lineWidth: 1.5))
                                .overlay(Text("Work on this here").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accentText))
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .overlay {
                if tab.isBroadcasting && tab.root.panes.count > 1 {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Theme.alert.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                        .allowsHitTesting(false)
                }
            }
    }

    @ViewBuilder private var content: some View {
        if pane.isTasksBoard {
            TasksBoardView(pane: pane, workspace: workspace, tab: tab)
        } else if pane.isBrowser {
            BrowserPaneView(pane: pane, workspace: workspace, tab: tab)
        } else if pane.isSimulator {
            SimulatorPaneView(pane: pane, tab: tab)
        } else {
            terminalContent
        }
    }

    private var terminalContent: some View {
        let terminal = model.terminal(for: pane, in: workspace)
        return VStack(spacing: 0) {
            PaneHeader(terminal: terminal, pane: pane, workspace: workspace, tab: tab)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.paneHeaderHeight = $0 }
            // Not while the restore sheet asks about it.
            if let offer = pane.restartOffer, model.restoreOffer == nil {
                RestartBanner(paneID: pane.id, offer: offer)
            }
            if let block = model.registry.sandboxBlocks[pane.id]?.last {
                SandboxBanner(paneID: pane.id, block: block)
            }
            ZStack(alignment: .topTrailing) {
                TerminalHost(terminal: terminal)
                    .accessibilityLabel("Terminal")
                if AppPreferences.shared.showsTerminalScrollBar {
                    TerminalScrollBar(terminal: terminal)
                }
                if terminal.isSearching {
                    FindBar(
                        text: terminal.searchNeedle,
                        total: terminal.searchTotal,
                        selected: terminal.searchSelected,
                        onChange: { terminal.updateSearch($0) },
                        next: { terminal.perform("navigate_search:next") },
                        previous: { terminal.perform("navigate_search:previous") },
                        close: { terminal.endSearch() }
                    )
                    .padding(10)
                }
            }
            .overlay {
                // A blank pane says why: still connecting, or a command on its way back.
                if let phase = model.restartPhases[pane.id] {
                    PaneProgressBadge(text: phase == .queued ? "Waiting to restart…" : "Restarting…")
                } else if model.restartingCommands.contains(pane.id) {
                    PaneProgressBadge(text: "Restarting…")
                } else if terminal.attachState != .attached {
                    PaneProgressBadge(text: "Connecting…", delay: .milliseconds(400))
                }
            }
            .overlay(alignment: .top) {
                if terminal.isHistorySearchOpen {
                    HistorySearchOverlay(terminal: terminal)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let link = terminal.hoveredLink {
                    Text(link)
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

/// A small spinner with a word, in the middle of a pane that is busy getting ready.
/// With a `delay`, it shows only if the wait lasts, so quick ones don't flash.
private struct PaneProgressBadge: View {
    let text: String
    var delay: Duration = .zero
    @State private var isShown = false

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.border))
        .opacity(isShown ? 1 : 0)
        .animation(.easeOut(duration: 0.15), value: isShown)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            isShown = true
        }
    }
}

private struct PaneHeader: View {
    @Environment(AppModel.self) private var model
    let terminal: PaneTerminal
    let pane: Pane
    let workspace: Workspace
    let tab: TerminalTab
    /// Quick actions and the drag handle show while the pointer is over the header.
    @State private var isHeaderHovered = false
    @State private var isHandleHovered = false
    /// The folder was just copied: "Copied" shows in its place for a moment.
    @State private var copiedPathAt: Date?
    private var isHovering: Bool { isHeaderHovered || isHandleHovered }

    var body: some View {
        HStack(spacing: 8) {
            // The program comes before the folder: in a narrow pane the path is cut first.
            if let agent = model.agentStatus(forPane: pane.id) {
                AgentHeaderLabel(agent: agent)
                    .layoutPriority(1)
            } else {
                Text(terminal.foregroundProcess ?? "shell")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            // Folder and branch, whole or not at all: in a narrow pane the folder goes
            // first, then the branch, rather than shrinking to "…o" and an empty chip.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    directoryLabel
                    branchChip
                }
                HStack(spacing: 8) {
                    directoryLabel
                        .frame(minWidth: 0, idealWidth: 90, alignment: .leading)
                    branchChip
                }
                branchChip
                Color.clear.frame(width: 0, height: 0)
            }
            .help("\(terminal.displayDirectory) — double-click to copy, right-click to open in Finder")
            if let task = TasksModel.shared.task(forPane: pane.id) {
                Button {
                    TasksModel.shared.openTaskID = task.id
                } label: {
                    Text(task.key)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.accentText)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("Working on \(task.key): \(task.title)")
                .layoutPriority(1)
            }
            if let policy = terminal.spec.sandbox {
                SandboxBadge(policy: policy, pane: pane, workspace: workspace)
            }
            let servers = DevServerMonitor.shared.servers(inPane: pane.id)
            if !servers.isEmpty {
                DevServerChip(servers: servers, paneID: pane.id)
            }
            Spacer(minLength: 8)
            if let status = terminal.exitStatus {
                Text("Exited (\(status)) · ⌘W to close")
                    .font(.system(size: 11))
                    .foregroundStyle(status == 0 ? Theme.textSecondary : Theme.alertText)
            } else if terminal.attachState != .attached {
                ProgressView().controlSize(.mini)
                    .help("Connecting to the session")
            }
            quickActions
            if model.canHidePane(pane.id) {
                // Folds the pane to a rail or a header row; its process keeps running.
                HeaderIconButton(systemImage: "minus", help: "Hide pane (⌘⇧H)") {
                    model.hidePane(pane.id)
                }
            }
            Menu {
                Button("Split Right") { model.split(.horizontal, pane: pane.id) }
                Button("Split Down") { model.split(.vertical, pane: pane.id) }
                Button(tab.zoomedPaneID == pane.id ? "Restore Layout" : "Zoom Pane") { model.toggleZoom(pane: pane.id) }
                    .disabled(tab.root.panes.count < 2)
                Button("Hide Pane") { model.hidePane(pane.id) }
                    .disabled(!model.canHidePane(pane.id))
                Button {
                    model.scheduleFromPane(pane.id)
                } label: {
                    Label(model.scheduleMenuTitle(forPane: pane.id), systemImage: "clock")
                }
                Divider()
                Toggle("Sandboxed", isOn: Binding(
                    get: { terminal.spec.sandbox != nil },
                    set: { model.setSandboxed($0, pane: pane.id) }
                ))
                if let title = model.restartCommandTitle(pane.id) {
                    Button(title) { model.restartCommand(pane.id) }
                }
                Button("Restart Shell") { model.restartShell(pane.id) }
                Divider()
                Button("Open in Finder") { terminal.openDirectoryInFinder() }
                Divider()
                Button("Find…") { terminal.startSearch() }
                Button("Clear Screen") { terminal.perform("clear_screen") }
                if terminal.previousOutputSavedAt != nil {
                    Divider()
                    Button("Show Previous Output") { ServerClient.shared.send(.showPreviousOutput(id: pane.id)) }
                        .disabled(terminal.shell?.isAtPrompt == false)
                    Button("Discard Previous Output") { ServerClient.shared.send(.discardPreviousOutput(id: pane.id)) }
                }
                Divider()
                Button("Move Pane to New Tab") { model.movePaneToNewTab(pane.id) }
                    .disabled(tab.root.panes.count < 2)
                Menu("Move Pane to Tab") {
                    ForEach(workspace.tabs.filter { $0.id != tab.id }) { other in
                        Button(model.title(for: other)) { model.movePane(pane.id, toTab: other.id) }
                    }
                }
                .disabled(workspace.tabs.count < 2)
                Divider()
                Button("Close Pane") { model.closePane(pane.id) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Pane actions")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .contentShape(Rectangle())
        .onTapGesture { terminal.focus() }
        .overlay { dragHandle }
        // Middle-click on the header closes the pane (not inside the terminal, where
        // programs may use the middle button).
        .onMiddleClick { model.closePane(pane.id) }
        .onHover { isHeaderHovered = $0 }
        .overlay(alignment: .bottom) { Theme.hairline.frame(height: 1) }
    }

    private var directoryLabel: some View {
        Text(copiedPathAt == nil ? terminal.displayDirectory : "Copied")
            .font(.system(size: 12))
            .foregroundStyle(copiedPathAt == nil ? Theme.textSecondary : Theme.accent)
            .lineLimit(1)
            .truncationMode(.head)
            .onTapGesture(count: 2) { copyPath() }
            .contextMenu {
                Button("Open in Finder") { terminal.openDirectoryInFinder() }
                Button("Copy Path") { copyPath() }
            }
    }

    /// The pane's folder, in full (not with ~), on the clipboard.
    private func copyPath() {
        let path = terminal.directory
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        let copiedAt = Date()
        copiedPathAt = copiedAt
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            if copiedPathAt == copiedAt { copiedPathAt = nil }
        }
    }

    @ViewBuilder private var branchChip: some View {
        if let branch = model.branch(forPane: pane.id, in: workspace) {
            // A long branch name is cut in the middle (its prefix and ticket number stay)
            // rather than crowding out the rest of the title.
            Text(Self.shortBranch(branch))
                .font(Theme.mono)
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .fixedSize()
                .help("Branch \(branch)")
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Theme.chip, in: RoundedRectangle(cornerRadius: 5))
        }
    }

    /// At most 24 characters (the font is monospaced, so a fixed width), keeping both
    /// ends: "feature/NEMS-…-header-branch".
    static func shortBranch(_ branch: String) -> String {
        let limit = 24
        guard branch.count > limit else { return branch }
        let head = (limit - 1) / 2
        return branch.prefix(head) + "…" + branch.suffix(limit - 1 - head)
    }

    private var isZoomed: Bool { tab.zoomedPaneID == pane.id }

    /// Previous output (after a restart), split right, split down, zoom and close; shown
    /// on hover (zoom stays while zoomed).
    private var quickActions: some View {
        HStack(spacing: 2) {
            if let savedAt = terminal.previousOutputSavedAt {
                PreviousOutputButton(terminal: terminal, savedAt: savedAt)
                    .revealed(isHovering)
            }
            HeaderIconButton(systemImage: "rectangle.split.2x1", help: "Split right (⌘D)") {
                model.split(.horizontal, pane: pane.id)
            }
            .revealed(isHovering)
            HeaderIconButton(systemImage: "rectangle.split.1x2", help: "Split down (⌘⇧D)") {
                model.split(.vertical, pane: pane.id)
            }
            .revealed(isHovering)
            HeaderIconButton(systemImage: "globe", help: "Open a browser pane beside this one (⌥⌘B)") {
                model.openBrowserPane(url: nil, beside: pane.id)
            }
            .revealed(isHovering)
            if tab.root.panes.count > 1 || isZoomed {
                HeaderIconButton(
                    systemImage: isZoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: isZoomed ? "Restore the layout (⌘⇧↩)" : "Zoom pane (⌘⇧↩)",
                    isActive: isZoomed
                ) {
                    model.toggleZoom(pane: pane.id)
                }
                // A zoomed pane keeps showing that it is zoomed.
                .revealed(isHovering || isZoomed)
            }
            HeaderIconButton(systemImage: "xmark", help: "Close pane (⌘W)") {
                model.closePane(pane.id)
            }
            .revealed(isHovering)
        }
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }

    /// Drag to move the pane beside another one, swap two panes, or move it to a tab.
    private var dragHandle: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(Theme.chip)
            DotGrid()
                .fill(Theme.textSecondary)
                .frame(width: 13, height: 8)
            PaneDragHandle(
                paneID: pane.id,
                title: terminal.foregroundProcess ?? "shell",
                onBegin: { model.draggingPaneID = pane.id },
                onEnd: { model.draggingPaneID = nil },
                onHover: { isHandleHovered = $0 }
            )
        }
        .frame(width: 30, height: 20)
        .help("Drag to move or swap this pane, or onto a tab")
        .opacity(isHovering || model.draggingPaneID == pane.id ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

/// A server a program in the pane listens on (localhost:3000): click to open it in a
/// browser pane beside this one.
private struct DevServerChip: View {
    @Environment(AppModel.self) private var model
    let servers: [DevServer]
    let paneID: UUID
    @State private var isHovering = false

    var body: some View {
        let first = servers[0]
        Menu {
            ForEach(servers) { server in
                Section("\(server.label) · \(server.process)") {
                    Button("Open in Pane") { model.openInBrowserPane(server.url, beside: paneID) }
                    Button("Open in New Browser Tab") { model.openBrowserTab(url: server.url) }
                    Button("Open in Default Browser") {
                        if let url = URL(string: server.url) { NSWorkspace.shared.open(url) }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "globe")
                    .font(.system(size: 10))
                Text(first.label + (servers.count > 1 ? " +\(servers.count - 1)" : ""))
                    .font(Theme.mono)
                    .lineLimit(1)
            }
            .foregroundStyle(isHovering ? Theme.accentText : Theme.textTertiary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(isHovering ? Theme.accentSoft : Theme.chip, in: RoundedRectangle(cornerRadius: 5))
        } primaryAction: {
            model.openInBrowserPane(first.url, beside: paneID)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovering = $0 }
        .help("\(first.process) is serving \(first.label). Click to open it in a browser pane; more in the menu.")
    }
}

/// "Previous output" in the header of a pane rebuilt after a restart: prints what the
/// pane showed before, dimmed, above the prompt.
private struct PreviousOutputButton: View {
    let terminal: PaneTerminal
    let savedAt: Date
    @State private var isHovering = false

    /// Only at the shell prompt; a running program owns the screen.
    private var isAvailable: Bool { terminal.shell?.isAtPrompt != false }

    var body: some View {
        Button {
            ServerClient.shared.send(.showPreviousOutput(id: terminal.id))
        } label: {
            // Quiet like the other header icons; the tooltip says what it does.
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 12))
                .foregroundStyle(isHovering ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 24, height: 22)
                .background(isHovering ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Show previous output")
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        .opacity(isAvailable ? 1 : 0.4)
        .onHover { isHovering = $0 }
        .help(isAvailable
            ? "Show what this pane showed before the restart (saved \(savedAt.formatted(date: .abbreviated, time: .shortened)))"
            : "Available at the shell prompt")
    }
}

/// A small icon button for the pane header.
struct HeaderIconButton: View {
    let systemImage: String
    let help: String
    var isActive = false
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12))
                .foregroundStyle(isActive ? Theme.accent : isHovering ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 24, height: 22)
                .background(isHovering ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovering = $0 }
    }
}

extension View {
    /// Shown, or invisible and not clickable (keeping its place, so nothing shifts).
    func revealed(_ isShown: Bool) -> some View {
        opacity(isShown ? 1 : 0).allowsHitTesting(isShown)
    }
}

/// Six dots in two rows: the drag handle's grip.
struct DotGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let dot: CGFloat = 2.4
        for row in 0..<2 {
            for column in 0..<3 {
                let x = rect.minX + CGFloat(column) * (rect.width - dot) / 2
                let y = rect.minY + CGFloat(row) * (rect.height - dot)
                path.addEllipse(in: CGRect(x: x, y: y, width: dot, height: dot))
            }
        }
        return path
    }
}

/// Agent name, state and time in state, e.g. "Claude Code · Needs you · 2 min".
private struct AgentHeaderLabel: View {
    let agent: AgentStatus

    var body: some View {
        HStack(spacing: 6) {
            AgentIndicator(state: agent.state, size: 8)
            // In narrow panes the least useful parts go first: the time, then the state
            // word (the indicator still shows it), then the name gets truncated.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    name
                    state(withTime: true)
                }
                HStack(spacing: 6) {
                    name
                    state(withTime: false)
                }
                // The last choice also takes less than its width, truncated.
                name
            }
            // What the agent is on: its title (e.g. the session topic), else its message.
            if let detail = agent.title ?? agent.message {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
                    .layoutPriority(-1)
            }
        }
        .help(agent.message ?? "\(agent.agent): \(agent.stateLabel.lowercased())")
        .accessibilityElement(children: .combine)
    }

    private var name: some View {
        Text(agent.agent)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.textPrimary)
            .lineLimit(1)
    }

    private func state(withTime: Bool) -> some View {
        // Only what needs the user is spelled out (needs you, error); working, done and
        // idle are plain from the indicator beside the name.
        let showsWord = agent.state == .blocked || agent.state == .error
        return HStack(spacing: 4) {
            if showsWord {
                Text(agent.stateLabel)
                    .fontWeight(agent.state == .blocked ? .semibold : .regular)
            }
            if let progress = agent.progress {
                Text("\(progress)%")
            }
            if withTime {
                if showsWord || agent.progress != nil { Text("·") }
                ElapsedText(since: agent.since)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(color)
        .lineLimit(1)
        .fixedSize()
    }

    private var color: Color {
        switch agent.state {
        case .blocked, .error: Theme.alertText
        case .working: Theme.working
        case .done: Theme.done
        case .idle: Theme.textSecondary
        }
    }
}

/// A find bar over a pane: the terminal's output (Ghostty's search) or a web page.
struct FindBar: View {
    let text: String
    /// Matches, and the current one from 0; nil before a search.
    let total: Int?
    let selected: Int?
    /// Changes when ⌘F is pressed again: the field takes the keyboard back.
    var focusRequest = 0
    let onChange: (String) -> Void
    let next: () -> Void
    let previous: () -> Void
    let close: () -> Void
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            TextField("Find", text: Binding(get: { text }, set: onChange))
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .frame(width: 180)
                .focused($isFieldFocused)
                .onSubmit(next)
                .onExitCommand(perform: close)
            if let total {
                Text(total == 0 ? "No results" : "\((selected ?? 0) + 1) of \(total)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
            Button {
                previous()
            } label: {
                Image(systemName: "chevron.up")
            }
            .help("Previous match (⇧↩)")
            .keyboardShortcut(.return, modifiers: .shift)
            Button {
                next()
            } label: {
                Image(systemName: "chevron.down")
            }
            .help("Next match (↩)")
            Button {
                close()
            } label: {
                Image(systemName: "xmark")
            }
            .help("Close (Esc)")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
        .shadow(color: .black.opacity(0.08), radius: 8, y: 4)
        .onAppear { isFieldFocused = true }
        .onChange(of: focusRequest) { isFieldFocused = true }
    }
}

/// Holds terminal sizes while the sidebar is dragged. Each size change reaches the
/// program in the pane, and agents like Claude Code redraw their whole screen on every
/// one: dragging made them flicker. They get one resize, when the drag ends.
enum TerminalResizeHold {
    @MainActor private(set) static var isHeld = false

    @MainActor static func begin() {
        guard !isHeld else { return }
        isHeld = true
        // If the drag's end is never reported, the terminals still get their size once
        // the mouse button is up.
        Task { @MainActor in
            while isHeld {
                try? await Task.sleep(for: .milliseconds(300))
                if NSEvent.pressedMouseButtons & 1 == 0 { end() }
            }
        }
    }

    @MainActor static func end() {
        guard isHeld else { return }
        isHeld = false
        NotificationCenter.default.post(name: .nemsTerminalResizeReleased, object: nil)
    }
}

extension Notification.Name {
    /// Terminal sizes are no longer held: hosts lay their terminals out again.
    static let nemsTerminalResizeReleased = Notification.Name("nems.terminal.resizeReleased")
    /// A terminal view went back to the parking window (`object`: the view).
    static let nemsTerminalParked = Notification.Name("nems.terminal.parked")
}

/// Hosts a pane's persistent terminal view. The same NSView moves between hosts as the
/// layout changes, so Ghostty keeps the screen and scrollback.
struct TerminalHost: NSViewRepresentable {
    let terminal: PaneTerminal

    func makeNSView(context: Context) -> HostView {
        HostView()
    }

    func updateNSView(_ host: HostView, context: Context) {
        host.host(terminal.view)
    }

    static func dismantleNSView(_ host: HostView, coordinator: ()) {
        host.release()
    }

    final class HostView: NSView {
        private weak var hosted: NSView?
        private var parkedObserver: NSObjectProtocol?

        private var releaseObserver: NSObjectProtocol?

        override init(frame: NSRect) {
            super.init(frame: frame)
            // A held terminal can be bigger than its pane for a moment.
            clipsToBounds = true
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            clipsToBounds = true
        }

        deinit {
            if let parkedObserver { NotificationCenter.default.removeObserver(parkedObserver) }
            if let releaseObserver { NotificationCenter.default.removeObserver(releaseObserver) }
        }

        /// SwiftUI can keep more than one host for a pane while the layout changes (e.g. a
        /// split collapsing when its other pane closes). When the one that let the terminal
        /// go is not the one on screen, the host on screen takes it back.
        private func reclaimIfParked() {
            guard window != nil, let terminal = hosted as? NemsTerminalView,
                  terminal.superview == nil || TerminalParking.shared.isParked(terminal) else { return }
            host(terminal)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reclaimIfParked()
        }

        func host(_ view: NSView) {
            hosted = view
            if parkedObserver == nil {
                parkedObserver = NotificationCenter.default.addObserver(forName: .nemsTerminalParked, object: nil, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self, (note.object as? NSView) === self.hosted else { return }
                        self.reclaimIfParked()
                    }
                }
            }
            // Exactly one terminal per host: one left here from an earlier pane goes back
            // to the parking window (its own host takes it from there).
            for case let other as NemsTerminalView in subviews where other !== view {
                other.removeFromSuperview()
                TerminalParking.shared.park(other)
            }
            if view.superview !== self {
                let wasParked = TerminalParking.shared.isParked(view)
                #if DEBUG
                if wasParked { PerfProbe.event("unpark into \(Int(bounds.width))x\(Int(bounds.height)), parked at \(Int(view.frame.width))x\(Int(view.frame.height))") }
                #endif
                view.removeFromSuperview()
                view.frame = bounds
                view.autoresizingMask = [.width, .height]
                addSubview(view, positioned: .below, relativeTo: nil)
                if wasParked { TerminalRegistry.shared.attachNowIfQueued(view) }
                if wasParked, let terminal = view as? NemsTerminalView {
                    SurfaceReveal.shared.reveal(terminal)
                    return
                }
            }
            guard let terminal = view as? NemsTerminalView, !SurfaceReveal.shared.isWaiting(terminal) else { return }
            terminal.setSurfaceVisible(true)
        }

        /// Gives the view up, unless another host already took it. It goes back to the
        /// parking window so the terminal stays alive off screen.
        func release() {
            let released = hosted
            // This host is going away: it must not take the terminal back when the
            // "parked" notice below arrives (it is still in the window while SwiftUI
            // dismantles it). It did, so a tab left behind kept its terminals in
            // detached hosts instead of the parking window, and opening that tab again
            // turned every surface on at once instead of in turn.
            hosted = nil
            if let parkedObserver { NotificationCenter.default.removeObserver(parkedObserver) }
            parkedObserver = nil
            if let terminal = released as? NemsTerminalView, terminal.superview === self {
                terminal.removeFromSuperview()
                TerminalParking.shared.park(terminal)
                // Another host on screen may still be showing this pane.
                NotificationCenter.default.post(name: .nemsTerminalParked, object: terminal)
            }
        }

        /// While the sidebar is dragged, the terminal keeps its size (clipped, or with a
        /// little room around it) and gets the final one when the drag ends.
        override func resizeSubviews(withOldSize oldSize: NSSize) {
            guard !TerminalResizeHold.isHeld else { return }
            super.resizeSubviews(withOldSize: oldSize)
        }

        override func layout() {
            super.layout()
            reclaimIfParked()
            if releaseObserver == nil {
                releaseObserver = NotificationCenter.default.addObserver(forName: .nemsTerminalResizeReleased, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.needsLayout = true }
                }
            }
            guard !TerminalResizeHold.isHeld else { return }
            if let terminal = hosted as? NemsTerminalView, terminal.superview === self {
                terminal.frame = bounds
                terminal.fitToSize()
                if bounds.width > 1, bounds.height > 1 { TerminalParking.shared.typicalSize = bounds.size }
            }
        }
    }
}

/// Shows terminals coming back from the parking window one after another.
///
/// A terminal's first frames after it is shown again are expensive, and Ghostty draws
/// them on the main thread waiting for the GPU. Showing a tab of eight agents at once
/// made all eight do it in the same moment, and the app stopped responding for seconds.
/// One at a time, the window keeps handling events in between.
final class SurfaceReveal {
    static let shared = SurfaceReveal()

    /// One frame. Measured with ten agents: closer together no longer stalls the window;
    /// 40 ms took over half a second to show a tab of ten.
    private static let spacing: Duration = .milliseconds(16)
    private var waiting: [NemsTerminalView] = []
    private var task: Task<Void, Never>?

    func isWaiting(_ view: NemsTerminalView) -> Bool {
        waiting.contains { $0 === view }
    }

    func reveal(_ view: NemsTerminalView) {
        guard !isWaiting(view) else { return }
        // Nothing waiting: show this one now; the next ones wait their turn.
        if task == nil {
            view.setSurfaceVisible(true)
            #if DEBUG
            PerfProbe.event("reveal (first)")
            #endif
        } else {
            waiting.append(view)
        }
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: Self.spacing)
                guard let self, !self.waiting.isEmpty else { break }
                let next = self.waiting.removeFirst()
                // Parked again (another tab was chosen) before its turn: it stays hidden.
                if !TerminalParking.shared.isParked(next), next.window != nil {
                    next.setSurfaceVisible(true)
                    #if DEBUG
                    PerfProbe.event("reveal")
                    #endif
                }
            }
            self?.task = nil
        }
    }
}

/// The Code panel at its width, or the whole tab's when zoomed. Only this view reads the
/// zoom, so zooming doesn't make the tab's layout (and every terminal in it) update.
private struct ZoomableCodePanel: View {
    @Environment(AppModel.self) private var model
    let workspace: Workspace
    let tab: TerminalTab
    let width: CGFloat
    let zoomedWidth: CGFloat

    var body: some View {
        ReviewPanel(workspace: workspace, tab: tab)
            .frame(width: model.isReviewPanelZoomed ? zoomedWidth : width)
    }
}

/// Hides the panel divider while the Code panel fills the tab.
private struct HiddenWhileCodeZoomed: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content
            .opacity(model.isReviewPanelZoomed ? 0 : 1)
            .allowsHitTesting(!model.isReviewPanelZoomed)
    }
}

/// A shield in the pane header: the pane runs sandboxed. Hovering it shows what the
/// sandbox allows.
private struct SandboxBadge: View {
    @Environment(AppModel.self) private var model
    /// What the running shell got (settings changed since apply to its next start).
    let policy: SandboxPolicy
    let pane: Pane
    let workspace: Workspace
    @State private var isBadgeHovered = false
    @State private var isPopoverHovered = false
    @State private var isShowingDetails = false

    /// The writable folder is the home folder (or above): the sandbox hardly limits writes.
    private var isTooBroad: Bool { policy.writeAccess == .folderOnly && AppModel.isTooBroadForSandbox(policy.workspace) }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: isTooBroad ? "exclamationmark.shield" : "shield.lefthalf.filled")
            Text(networkLabel)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(isTooBroad ? Theme.alertText : Theme.done)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background((isTooBroad ? Theme.alert : Theme.done).opacity(isBadgeHovered || isShowingDetails ? 0.22 : 0.12), in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onHover { hovering in
            isBadgeHovered = hovering
            updateDetails()
        }
        .onTapGesture { isShowingDetails.toggle() }
        .popover(isPresented: $isShowingDetails, arrowEdge: .bottom) {
            SandboxDetails(
                policy: policy,
                source: model.sandboxSourceDescription(for: workspace),
                isOutdated: model.sandboxPolicy(for: pane, in: workspace) != policy,
                isTooBroad: isTooBroad,
                onEdit: {
                    isShowingDetails = false
                    model.settingsTarget = .workspace(workspace.id)
                },
                onRestart: {
                    isShowingDetails = false
                    model.restartShell(pane.id)
                }
            )
            .onHover { hovering in
                isPopoverHovered = hovering
                updateDetails()
            }
        }
        .accessibilityLabel("Sandboxed, \(networkLabel)")
        .accessibilityHint("Shows what the sandbox allows")
    }

    /// Opens shortly after the pointer rests on the badge; stays while it is over the
    /// badge or the popup, and closes a moment after it leaves both.
    private func updateDetails() {
        let wanted = isBadgeHovered || isPopoverHovered
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(wanted ? 350 : 300))
            let stillWanted = isBadgeHovered || isPopoverHovered
            guard stillWanted == wanted, isShowingDetails != wanted else { return }
            isShowingDetails = wanted
        }
    }

    private var networkLabel: String {
        switch policy.network {
        case .off: "Offline"
        case .allowlist: "Allowed hosts"
        case .open: "Sandboxed"
        }
    }
}

/// What the sandbox just stopped, with "allow this".
private struct SandboxBanner: View {
    @Environment(AppModel.self) private var model
    let paneID: UUID
    let block: SandboxBlock
    /// Set once a folder was allowed: it needs a new shell.
    @State private var allowedFolder: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.alertText)
            message
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            actions
                .controlSize(.small)
            Button {
                model.registry.dismissSandboxBlock(block, in: paneID)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.alertText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.alertSoft)
        .overlay(alignment: .bottom) { Theme.alertBorder.frame(height: 1) }
        .onChange(of: block) { allowedFolder = nil }
    }

    @ViewBuilder private var message: some View {
        if let allowedFolder {
            Text("Allowed \(Self.short(allowedFolder)). Restart the shell to use it.")
                .foregroundStyle(Theme.textPrimary)
        } else {
            switch block {
            case .network(let host):
                Text("Sandbox blocked a connection to ") .foregroundStyle(Theme.alertText) + Text(host).bold().foregroundStyle(Theme.textPrimary)
            case .file(let path):
                Text("Sandbox blocked access to ").foregroundStyle(Theme.alertText) + Text(Self.short(path)).bold().foregroundStyle(Theme.textPrimary)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if allowedFolder != nil {
            Button("Restart Shell") {
                model.registry.dismissSandboxBlock(block, in: paneID)
                model.restartShell(paneID)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.textPrimary)
        } else {
            switch block {
            case .network(let host):
                Button("Allow") { model.allowSandboxHost(host, fromPane: paneID) }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.textPrimary)
                    .help("Add \(host) to this workspace's allowlist; it works right away")
            case .file(let path):
                let folder = Self.short(AppModel.folderToAllow(for: path))
                Button("Allow Reading") {
                    allowedFolder = model.allowSandboxPath(path, access: .readOnly, fromPane: paneID)
                }
                .help("Add a rule: sandboxed shells of this workspace may read \(folder)")
                Button("Allow Read & Write") {
                    allowedFolder = model.allowSandboxPath(path, access: .readWrite, fromPane: paneID)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.textPrimary)
                .help("Add a rule: sandboxed shells of this workspace may read and write \(folder)")
            }
        }
    }

    private static func short(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

/// The popup of the shield badge: what this pane's sandbox allows.
private struct SandboxDetails: View {
    let policy: SandboxPolicy
    /// Where the settings come from ("Profile “Strict”").
    let source: String
    /// The settings changed since this shell started.
    let isOutdated: Bool
    let isTooBroad: Bool
    let onEdit: () -> Void
    let onRestart: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(isTooBroad ? Theme.alertText : Theme.done)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sandboxed").font(.system(size: 13, weight: .semibold))
                    Text(source).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            }

            if isOutdated {
                HStack(spacing: 8) {
                    Text("The settings changed since this shell started.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.alertText)
                    Spacer(minLength: 4)
                    Button("Restart Shell", action: onRestart)
                        .controlSize(.small)
                }
                .padding(8)
                .background(Theme.alertSoft, in: RoundedRectangle(cornerRadius: 6))
            }

            item("Writes", writes)
            item("Reads", reads)
            item("Network", network)

            VStack(alignment: .leading, spacing: 5) {
                Text("Rules")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                if policy.rules.isEmpty {
                    Text("None")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                } else {
                    ForEach(policy.rules) { rule in
                        HStack(spacing: 8) {
                            Text(rule.path)
                                .font(.system(size: 11.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(rule.access.label)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(color(rule.access))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(color(rule.access).opacity(0.12), in: Capsule())
                        }
                    }
                }
            }

            Divider()
            HStack {
                Text("Pane menu › Sandboxed turns it off here.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 8)
                Button("Edit Sandbox Settings…", action: onEdit)
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    private func item(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func short(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    private var writes: String {
        guard policy.writeAccess == .folderOnly else {
            return policy.rules.contains { $0.access != .readWrite } ? "Any file, except what the rules make read-only or block." : "Any file."
        }
        var text = "Only in \(Self.short(policy.workspace)), temporary folders, agent state, caches and the keychain"
        let defaults = Set(SandboxDefaults.paths)
        let extra = policy.writablePaths.filter { !defaults.contains($0) }.map(Self.short)
        if !extra.isEmpty { text += ", and \(extra.joined(separator: ", "))" }
        text += "."
        if isTooBroad { text += " That folder is your home folder (or above), so this hardly limits writes." }
        return text
    }

    private var reads: String {
        switch policy.readAccess {
        case .everywhere: "Everywhere."
        case .allowedOnly: "Only files in \(Self.short(policy.workspace)), plus the system, shell setup and toolchains, and what the rules allow."
        }
    }

    private var network: String {
        switch policy.network {
        case .off:
            return "Off: localhost only."
        case .open:
            return "Open."
        case .allowlist:
            let defaults = Set(SandboxDefaults.hosts)
            let extra = policy.allowedHosts.filter { !defaults.contains($0) }
            var text = "Only allowed hosts: \(SandboxDefaults.hosts.count) defaults (agents' APIs, GitHub, package registries)"
            if !extra.isEmpty { text += " and \(extra.joined(separator: ", "))" }
            return text + ", through a proxy for tools that use HTTP(S)_PROXY."
        }
    }

    private func color(_ access: SandboxRule.Access) -> Color {
        switch access {
        case .readWrite: Theme.done
        case .readOnly: Theme.working
        case .blocked: Theme.alertText
        }
    }
}
