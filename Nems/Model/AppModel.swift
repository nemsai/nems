import AppKit
import SwiftUI
import NemsAgents
import NemsProtocol
import Observation
import WebKit

/// App-wide state and every user action on workspaces, groups, tabs and panes.
@Observable
final class AppModel {
    static let shared = AppModel()

    var state: AppState {
        didSet {
            guard state != oldValue else { return }
            store.scheduleSave(state)
            scheduleStateFollowUps()
        }
    }

    /// The work every state change leads to (broadcast groups, workspace themes, session
    /// details for the server), each a pass over every pane: done once per burst of
    /// changes (a restore changes each pane in turn), right after it.
    @ObservationIgnored private var areFollowUpsScheduled = false

    private func scheduleStateFollowUps() {
        guard !areFollowUpsScheduled else { return }
        areFollowUpsScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.areFollowUpsScheduled = false
            self.syncBroadcastGroups()
            self.applyWorkspaceThemes()
            self.syncSessionMeta()
        }
    }

    /// When the app last confirmed what each pane runs. Kept out of `state`: it changes
    /// every 30 seconds, and a change there saves the state and updates every view.
    private static let lastAliveKey = "session.lastAliveAt"

    /// Current git branch per workspace.
    private(set) var branches: [UUID: String] = [:]
    /// The branch of each folder a pane is in, by folder; "" when it isn't in a repo.
    private(set) var folderBranches: [String: String] = [:]
    /// Something the user is renaming in an alert.
    var renameRequest: RenameRequest?
    /// Workspace whose name is being edited in place in the sidebar.
    var renamingWorkspaceID: UUID?
    /// Workspace or group whose settings sheet is open.
    var settingsTarget: SettingsTarget?
    /// The pane being dragged by its handle, while the drag lasts.
    var draggingPaneID: UUID?
    /// The "Restart what was running?" sheet after the sessions were rebuilt.
    var restoreOffer: RestoreOffer?
    /// Panes rebuilt since the server came back, collected for one restore sheet.
    @ObservationIgnored private var rebuiltItems: [RestoreItem] = []
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    /// When the previous run last confirmed what was running (to tell a reboot apart).
    @ObservationIgnored private var previousLastAliveAt: Date?
    /// Panes visited before and after the current one, across tabs and workspaces, for
    /// Back and Forward (mouse buttons 4 and 5), as in an IDE.
    @ObservationIgnored private var backStack: [UUID] = []
    @ObservationIgnored private var forwardStack: [UUID] = []
    @ObservationIgnored private var currentPaneID: UUID?
    /// The pane Back or Forward is moving to; reaching it is not a new visit.
    @ObservationIgnored private var navigatingTo: UUID?
    @ObservationIgnored private var mouseButtonMonitor: Any?

    @ObservationIgnored let registry = TerminalRegistry.shared
    @ObservationIgnored private let store = StateStore()
    @ObservationIgnored weak var undoManager: UndoManager?
    /// The welcome tour (first launch, or Help › Welcome to Nems).
    var isShowingWelcome = false
    /// "Closed …  Undo", shown for a few seconds after closing tabs.
    var closedTabsNotice: ClosedTabsNotice?
    /// What `SessionFreezer` stopped in each pane of a closed tab, to resume on reopen.
    @ObservationIgnored private var frozenSessions: [UUID: [pid_t]] = [:]
    /// Sessions to end once the server is back.
    @ObservationIgnored private var sessionsToEnd: Set<UUID> = []
    @ObservationIgnored private var closedTabExpiry: Task<Void, Never>?
    @ObservationIgnored private var didEndClosedTabsKeptBeforeLaunch = false
    /// Reopens the main window after it was closed; set by a view that can open windows.
    @ObservationIgnored var openMainWindow: (() -> Void)?
    @ObservationIgnored private var branchTask: Task<Void, Never>?

    private init() {
        state = store.load()
        registry.onExit = { [weak self] id, status in self?.paneExited(id, status: status) }
        registry.onDirectoryChange = { [weak self] id, path in self?.paneDirectoryChanged(id, path) }
        registry.onAgentStatusChange = { [weak self] id, old, new in self?.agentStatusChanged(id, from: old, to: new) }
        registry.onShellCommand = { [weak self] id, command in self?.shellCommandFinished(id, command) }
        registry.onAgentSession = { [weak self] id, file in self?.agentSessionChanged(id, file) }
        registry.prepareRebuiltSession = { [weak self] spec in self?.prepareRebuiltSession(&spec) }
        TerminalParking.shared.expectedSize = { [weak self] id in self?.expectedTerminalSize(forPane: id) }
        registry.onAgentControl = { requestID, request in AgentControl.shared.handle(request, id: requestID) }
        previousLastAliveAt = UserDefaults.standard.object(forKey: Self.lastAliveKey) as? Date ?? state.lastAliveAt
        FindEverywhere.shared.model = self
        registry.onConnected = { [weak self] in
            guard let self else { return }
            self.sendPendingSessionEnds()
            if !self.didEndClosedTabsKeptBeforeLaunch {
                self.didEndClosedTabsKeptBeforeLaunch = true
                self.endClosedTabsKeptBeforeLaunch()
            } else {
                self.endExpiredClosedTabs()
            }
            self.sentSessionMeta = [:]
            self.syncSessionMeta()
            let days = AppPreferences.shared.searchRetentionDays
            ServerClient.shared.send(.setHistoryRetention(days: days == 0 ? nil : days))
        }
        syncBroadcastGroups()
    }

    func start() {
        // Taps the server connection, so it's set before that starts.
        HiddenPaneMonitor.shared.start()
        registry.start()
        startBranchPolling()
        AgentNotifier.shared.onOpenPane = { [weak self] id in
            let agent = self?.registry.status(for: id).flatMap { AgentCatalog.canonicalID($0.app ?? $0.agent) } ?? "other"
            Analytics.track("notification_clicked", ["agent": agent])
            self?.revealPane(id)
        }
        AgentNotifier.shared.start()
        AgentScreenMonitor.shared.isPaneOnScreen = { [weak self] id in self?.isPaneOnScreen(id) ?? false }
        AgentScreenMonitor.shared.start()
        #if DEBUG
        PerfProbe.event("start: terminals")
        #endif
        ensureTerminals()
        #if DEBUG
        PerfProbe.event("start: terminals made")
        #endif
        syncHiddenPanes()
        startAmbientStatus()
        KeepAwakeController.shared.activeAgentCount = { [weak self] in self?.keepAwakeAgentCount() ?? 0 }
        KeepAwakeController.shared.start()
        startRunningCommandHeartbeat()
        startMouseNavigation()
        ShortcutHints.shared.start()
        DevServerMonitor.shared.start()
        CodeChangeCounter.shared.start()
        #if DEBUG
        PerfProbe.start(model: self)
        #endif
    }

    /// Agents working or waiting for you, in workspaces that let agents keep the Mac awake.
    func keepAwakeAgentCount() -> Int {
        state.workspaces
            .filter { effectiveSettings(for: $0).keepAwake != .off }
            .flatMap(\.tabs).flatMap(\.root.panes)
            .compactMap { registry.status(for: $0.id) }
            .filter { $0.state == .working || $0.state == .blocked }
            .count
    }

    /// Every pane gets a live terminal at launch, not only the ones on screen, so agents in
    /// tabs you haven't opened yet still show their status. The tab on screen gets its
    /// terminals first; the others follow a few at a time between frames, so the window
    /// shows and responds while they are made (each one sets up a Ghostty surface).
    private func ensureTerminals() {
        var later: [(Pane, Workspace)] = []
        for workspace in state.workspaces {
            for tab in workspace.tabs {
                for pane in tab.root.panes where pane.isTerminal && registry.existingTerminal(pane.id) == nil {
                    if tab.id == selectedTab?.id {
                        _ = terminal(for: pane, in: workspace)
                    } else {
                        later.append((pane, workspace))
                    }
                }
            }
        }
        guard !later.isEmpty else { return }
        Task { @MainActor [weak self] in
            for (index, (pane, workspace)) in later.enumerated() {
                guard let self else { return }
                if index > 0, index.isMultiple(of: 3) { try? await Task.sleep(for: .milliseconds(16)) }
                // Closed meanwhile, or already made because its tab was opened.
                guard self.location(ofPane: pane.id) != nil, self.registry.existingTerminal(pane.id) == nil else { continue }
                _ = self.terminal(for: pane, in: workspace)
            }
        }
    }

    /// The pane is in the selected tab and not hidden behind a zoomed pane.
    func isPaneOnScreen(_ id: UUID) -> Bool {
        guard let tab = selectedTab, let pane = tab.root.pane(id), !pane.hidden else { return false }
        return tab.zoomedPaneID == nil || tab.zoomedPaneID == id
    }

    // MARK: - Alerts and ambient status

    /// Launch analytics: how big the setup is, and whether the Mac restarted meanwhile.
    func trackLaunch() {
        var didReboot = false
        if let boot = SessionRestore.bootTime, let lastAlive = previousLastAliveAt { didReboot = boot > lastAlive }
        Analytics.trackLaunch(
            workspaces: state.workspaces.count,
            tabs: state.workspaces.reduce(0) { $0 + $1.tabs.count },
            rebootedSinceLastRun: didReboot
        )
    }

    /// Agent analytics: which agents run, how often one needs you, and how long they work.
    /// Only known agents are named; anything else (a script reporting status) is "other".
    private func trackAgent(from old: AgentStatus?, to new: AgentStatus?) {
        guard let new else { return }
        let agent = AgentCatalog.canonicalID(new.app ?? new.agent) ?? "other"
        if old == nil {
            Analytics.track("agent_started", ["agent": agent])
        }
        if new.state == .blocked, old?.state != .blocked {
            Analytics.track("agent_needs_you", ["agent": agent, "kind": new.kind?.rawValue ?? "other"])
        }
        if new.state == .done, let old, old.state == .working {
            Analytics.track("agent_finished", ["agent": agent, "duration": Analytics.durationBucket(Date().timeIntervalSince(old.since))])
        }
    }

    private func agentStatusChanged(_ id: UUID, from old: AgentStatus?, to new: AgentStatus?) {
        AgentControl.shared.statusChanged(id, from: old, to: new)
        let location = location(ofPane: id)
        // A scheduled run's agent: the task's own Notify setting decides its alerts.
        if location == nil, ScheduledTasks.shared.run(id) != nil { return }
        trackAgent(from: old, to: new)
        let workspace = location.map { state.workspaces[$0.workspace] }
        let tab = location.map { state.workspaces[$0.workspace].tabs[$0.tab] }
        let isOnScreen = tab.map { tab in
            tab.id == selectedTab?.id && (tab.zoomedPaneID == nil || tab.zoomedPaneID == id)
        } ?? false
        AgentNotifier.shared.statusChanged(
            pane: id,
            from: old,
            to: new,
            location: workspace.flatMap { workspace in tab.map { (workspace.name, title(for: $0)) } },
            isMuted: workspace.map { effectiveSettings(for: $0).isMuted == true } ?? false,
            isOnScreen: isOnScreen
        )
    }

    /// Keeps the Dock badge in step with the "needs you" count.
    private func startAmbientStatus() {
        func track() {
            withObservationTracking {
                let count = agentSummary.needsYou
                let showsBadge = AppPreferences.shared.showsDockBadge
                NSApp.dockTile.badgeLabel = showsBadge && count > 0 ? "\(count)" : nil
                // macOS only draws Dock badges for apps allowed to notify; ask when it matters.
                if showsBadge, count > 0 {
                    Task { await AgentNotifier.shared.requestAuthorizationIfNeeded() }
                }
            } onChange: {
                Task { @MainActor in track() }
            }
        }
        track()
    }

    func saveNow() {
        recordRunningCommands()
        store.saveNow(state)
        NoteStore.shared.saveAll()
        HistoryStore.shared.saveNow()
    }

    // MARK: - Appearance

    /// Gives each pane its workspace's (or group's) terminal theme. Cheap when nothing
    /// changed: only panes whose theme differs are touched.
    private func applyWorkspaceThemes() {
        for workspace in state.workspaces {
            let theme = effectiveSettings(for: workspace).terminalTheme
            for pane in workspace.tabs.flatMap(\.root.panes) {
                registry.existingTerminal(pane.id)?.useTheme(named: theme)
            }
        }
    }

    /// ⌘+ / ⌘− / ⌘0 (or a pinch) changed one pane's font size. Remembered per pane;
    /// with "apply to all panes" on, every other pane follows.
    private func paneFontSizeChanged(_ id: UUID, _ size: Float) {
        updatePane(id) { $0.fontSize = size }
        guard AppearanceStore.shared.settings.fontShortcutsApplyToAllPanes else { return }
        for pane in state.workspaces.flatMap(\.tabs).flatMap(\.root.panes) where pane.id != id && pane.fontSize != size {
            registry.existingTerminal(pane.id)?.perform("set_font_size:\(size)")
        }
    }

    // MARK: - Find everywhere

    /// What the search index was last told about each session.
    @ObservationIgnored private var sentSessionMeta: [UUID: SessionMeta] = [:]

    /// Tells the server's search index where each session lives (workspace, tab, agent)
    /// and whether it may keep its output. Only changes are sent.
    private func syncSessionMeta() {
        guard registry.isConnected else { return }
        for workspace in state.workspaces {
            let isIndexed = effectiveSettings(for: workspace).searchableHistory ?? true
            for tab in workspace.tabs {
                let title = title(for: tab)
                for pane in tab.root.panes where pane.isTerminal {
                    let agent = registry.detectedAgents[pane.id] ?? registry.status(for: pane.id)?.app.flatMap { AgentCatalog.canonicalID($0) }
                    var meta = SessionMeta(workspaceID: workspace.id, workspace: workspace.name, tab: title, agent: agent, isIndexed: isIndexed)
                    // An agent that quit stays the session's agent, for "Resume".
                    if meta.agent == nil { meta.agent = sentSessionMeta[pane.id]?.agent }
                    guard sentSessionMeta[pane.id] != meta else { continue }
                    sentSessionMeta[pane.id] = meta
                    ServerClient.shared.send(.describeSession(id: pane.id, meta: meta))
                }
            }
        }
    }

    /// Workspace and tab names of a pane.
    func location(forPane id: UUID) -> (workspace: String, tab: String)? {
        guard let location = location(ofPane: id) else { return nil }
        let workspace = state.workspaces[location.workspace]
        return (workspace.name, title(for: workspace.tabs[location.tab]))
    }

    /// Opens a new tab (in `workspaceID` if it still exists) and runs `command` there.
    func openTab(runningCommand command: String, in directory: String?, workspace workspaceID: UUID?) {
        _ = openTab(runningCommand: command, in: directory, workspace: workspaceID, after: nil, parent: nil, select: true)
    }

    /// Opens a tab (after the tab with pane `after`, else at the end) whose shell runs
    /// `command` (a plain shell when nil), and returns its pane. Unless `select`, the tab
    /// opens in the background.
    func openTab(runningCommand command: String?, in directory: String?, workspace workspaceID: UUID?, after: UUID?, parent: UUID?, select: Bool) -> UUID? {
        guard let w = workspaceID.flatMap({ id in state.workspaces.firstIndex { $0.id == id } })
            ?? selectedWorkspace.flatMap({ selected in state.workspaces.firstIndex { $0.id == selected.id } }) else { return nil }
        let folder = directory.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? state.workspaces[w].path
        var pane = Pane(workingDirectory: folder)
        pane.parentPaneID = parent
        let tab = TerminalTab(pane: pane)
        let index = after.flatMap { id in state.workspaces[w].tabs.firstIndex { $0.root.contains(id) } }.map { $0 + 1 }
        state.workspaces[w].tabs.insert(tab, at: index ?? state.workspaces[w].tabs.endIndex)
        _ = terminal(for: tab.root.panes[0], in: state.workspaces[w])
        if let command { runWhenReady(command, in: tab.focusedPaneID) }
        if select {
            state.workspaces[w].selectedTabID = tab.id
            state.selectedWorkspaceID = state.workspaces[w].id
            revealPane(tab.focusedPaneID)
        }
        return tab.focusedPaneID
    }

    /// Opens a pane for a helper agent in the tab of `parent`, whose shell runs `command`,
    /// and returns it. The first helper splits the parent (side by side when the parent is
    /// wide, else below); more helpers stack under the last one, so the parent keeps its
    /// size. Focus stays where it is unless `focus`.
    func openHelperPane(runningCommand command: String, in directory: String?, beside parent: UUID, focus: Bool) -> UUID? {
        guard let location = location(ofPane: parent),
              let source = state.workspaces[location.workspace].tabs[location.tab].root.pane(parent) else { return nil }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        let target: UUID
        let axis: SplitAxis
        if let lastHelper = tab.root.panes.last(where: { $0.parentPaneID == parent }) {
            target = lastHelper.id
            axis = .vertical
        } else {
            target = parent
            // Cells are about twice as tall as wide: wide when columns ≥ 2 × rows.
            let size = registry.existingTerminal(parent)?.viewport
            axis = size.map { Int($0.columns) >= 2 * Int($0.rows) } ?? true ? .horizontal : .vertical
        }
        var folder = directory.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            ?? registry.existingTerminal(parent)?.currentDirectory
            ?? source.workingDirectory
        let workspace = state.workspaces[location.workspace]
        let parentSandboxed = isSandboxed(source, in: workspace)
        // A sandboxed agent's helper is sandboxed too, in the same place: a folder outside
        // the parent's sandbox would be writable for the helper. (The current directory is
        // whatever the pane's output last said, so it's checked like any other folder.)
        if parentSandboxed, let scope = sandboxPolicy(for: source, in: workspace)?.workspace {
            let standardized = (folder as NSString).standardizingPath
            if standardized != scope, !standardized.hasPrefix(scope + "/") { folder = scope }
        }
        var pane = Pane(workingDirectory: folder, fontSize: source.fontSize)
        pane.parentPaneID = parent
        if parentSandboxed { pane.sandboxed = true }
        var root = tab.root.splitting(target, axis: axis, with: pane)
        if axis == .vertical { root = root.evenedStack(containing: pane.id, axis: .vertical) }
        state.workspaces[location.workspace].tabs[location.tab].root = root
        _ = terminal(for: pane, in: state.workspaces[location.workspace])
        runWhenReady(command, in: pane.id)
        if focus { revealPane(pane.id) }
        return pane.id
    }

    /// The workspace, tab and pane with this id.
    func paneContext(_ id: UUID) -> (workspace: Workspace, tab: TerminalTab, pane: Pane)? {
        guard let location = location(ofPane: id),
              let pane = state.workspaces[location.workspace].tabs[location.tab].root.pane(id) else { return nil }
        let workspace = state.workspaces[location.workspace]
        return (workspace, workspace.tabs[location.tab], pane)
    }

    /// Every pane with its workspace and tab, in sidebar order.
    var allPanes: [(workspace: Workspace, tab: TerminalTab, pane: Pane)] {
        state.workspaces.flatMap { workspace in
            workspace.tabs.flatMap { tab in tab.root.panes.map { (workspace, tab, $0) } }
        }
    }

    /// A pane's name for lists: the tab's own name, else the pane's title.
    func displayTitle(ofPane id: UUID) -> String {
        guard let context = paneContext(id) else { return "shell" }
        return context.tab.customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? paneTitle(id)
    }

    // MARK: - Back and forward

    private func recordVisit(_ id: UUID) {
        defer { currentPaneID = id }
        if navigatingTo == id {
            navigatingTo = nil
            return
        }
        guard id != currentPaneID else { return }
        if let current = currentPaneID {
            backStack.append(current)
            if backStack.count > 100 { backStack.removeFirst() }
        }
        // A new visit after going back drops the way forward, as in a browser.
        forwardStack.removeAll()
    }

    /// The pane focused before this one (in any tab or workspace).
    func goBack() { navigate(from: &backStack, to: &forwardStack) }

    /// Undoes a Back.
    func goForward() { navigate(from: &forwardStack, to: &backStack) }

    private func navigate(from source: inout [UUID], to destination: inout [UUID]) {
        // Skip panes that were closed since.
        while let target = source.popLast() {
            guard target != currentPaneID, location(ofPane: target) != nil else { continue }
            if let current = currentPaneID { destination.append(current) }
            navigatingTo = target
            currentPaneID = target
            revealPane(target)
            return
        }
        NSSound.beep()
    }

    /// The mouse's back and forward side buttons, anywhere in the main window, even over a
    /// terminal. Mice report them as buttons 4 and 5, or (with their driver, or a Magic
    /// Mouse) as a swipe; drivers that send ⌘[ / ⌘] reach the menu items instead.
    private func startMouseNavigation() {
        mouseButtonMonitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .swipe]) { [weak self] event in
            // Only in the main window (not Settings or the notes archive).
            guard let self, let window = event.window ?? NSApp.keyWindow,
                  window.identifier?.rawValue.hasPrefix("main") == true || window.title == "Nems" else {
                return event
            }
            let direction: Int
            if event.type == .swipe {
                // As in Safari: a swipe to the right goes back.
                guard event.deltaX != 0 else { return event }
                direction = event.deltaX > 0 ? -1 : 1
            } else {
                switch event.buttonNumber {
                case 3: direction = -1
                case 4: direction = 1
                default: return event
                }
            }
            // Over a browser pane, its page goes back or forward instead of Nems.
            if let webView = Self.webView(at: event.locationInWindow, in: window) {
                if direction < 0 { webView.goBack() } else { webView.goForward() }
                return nil
            }
            if direction < 0 { self.goBack() } else { self.goForward() }
            return nil
        }
    }

    /// The browser pane's page under a point of the window, if there is one.
    private static func webView(at point: NSPoint, in window: NSWindow) -> NemsWebView? {
        var view = window.contentView?.hitTest(point)
        while let current = view {
            if let webView = current as? NemsWebView { return webView }
            view = current.superview
        }
        return nil
    }

    // MARK: - Session restore

    /// Long commands that ended in a tab out of sight, by pane, until the tab is opened
    /// (see AppModel+CommandActivity.swift).
    var finishedCommands: [UUID: FinishedCommand] = [:]
    /// Bumped when a running command turns long, so the dots showing it redraw.
    var commandActivityRevision = 0
    /// Each pane's last finished command as the shell reported it, for its exit status.
    @ObservationIgnored var lastFinishedCommand: [UUID: ShellCommand] = [:]

    /// The shell reported a command starting at its prompt, or ending (nil).
    private func runningCommandChanged(_ id: UUID, _ command: ShellCommand?) {
        commandActivityChanged(id, command)
        updatePane(id) { pane in
            guard let command else {
                pane.running = nil
                return
            }
            guard pane.running?.command != command.command || pane.running?.startedAt != command.startedAt else { return }
            pane.running = RunningCommand(
                command: command.command,
                directory: command.directory,
                startedAt: command.startedAt,
                seenAt: Date(),
                agent: registry.detectedAgents[id]
            )
        }
    }

    /// The agent in a pane named its session: kept with what runs there, so a restart
    /// resumes exactly that conversation (not another pane's in the same folder).
    private func agentSessionChanged(_ id: UUID, _ file: String?) {
        guard let file else { return }
        updatePane(id) { pane in
            guard pane.running != nil, pane.running?.sessionFile != file else { return }
            pane.running?.sessionFile = file
        }
    }

    /// Keeps the "still running" time and the agent of each running command current, so
    /// after a reboot Nems knows how long each ran.
    private func startRunningCommandHeartbeat() {
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(30))
                self?.recordRunningCommands()
            }
        }
    }

    /// Notes the time (how long commands ran, if the Mac restarts) and agents found since
    /// the last look. `state` only changes when an agent or command is new, not every time.
    private func recordRunningCommands() {
        let now = Date()
        UserDefaults.standard.set(now, forKey: Self.lastAliveKey)
        var updated = state
        for w in updated.workspaces.indices {
            for t in updated.workspaces[w].tabs.indices {
                updated.workspaces[w].tabs[t].root = updated.workspaces[w].tabs[t].root.mapPanes { pane in
                    let terminal = registry.existingTerminal(pane.id)
                    guard terminal?.attachState == .attached, terminal?.exitStatus == nil else { return }
                    let agent = registry.detectedAgents[pane.id]
                    if var running = pane.running {
                        // How long it ran comes from the last time the app was alive
                        // (prepareRebuiltSession), so `seenAt` isn't moved forward here.
                        if let agent { running.agent = agent }
                        if let session = registry.agentSessions[pane.id] { running.sessionFile = session }
                        guard running != pane.running else { return }
                        pane.running = running
                    } else if let command = pane.command, let terminal {
                        // Started as a command pane, so no shell reports it.
                        pane.running = RunningCommand(command: command, directory: pane.workingDirectory,
                                                      startedAt: terminal.startedAt, seenAt: now, agent: agent,
                                                      sessionFile: registry.agentSessions[pane.id])
                    }
                }
            }
        }
        if updated != state { state = updated }
        // Agents found since the last check go into the search index's session details.
        syncSessionMeta()
    }

    /// The server lost this pane's session (reboot, or all sessions stopped). It comes
    /// back as a plain shell; what ran in it is collected for the restore sheet.
    private func prepareRebuiltSession(_ spec: inout SessionSpec) {
        spec.command = nil
        guard let location = location(ofPane: spec.id),
              let pane = state.workspaces[location.workspace].tabs[location.tab].root.pane(spec.id) else { return }
        let workspace = state.workspaces[location.workspace]
        let tab = workspace.tabs[location.tab]
        // What ran long enough to offer again; or an offer still waiting from an earlier
        // rebuild the user never answered.
        // It was still running the last time the app was alive: the latest heartbeat (from
        // the run before a reboot, or from this run if only the server went away).
        let lastAlive = UserDefaults.standard.object(forKey: Self.lastAliveKey) as? Date ?? previousLastAliveAt
        let lastRunning = pane.running.map { running in
            var running = running
            if let lastAlive, lastAlive > running.seenAt { running.seenAt = lastAlive }
            return running
        }
        let longRunning = lastRunning.flatMap { $0.duration >= SessionRestore.minimumDuration ? $0 : nil }
        let candidate = longRunning ?? pane.restartOffer
        let rule = candidate.flatMap { candidate in
            (state.restartRules ?? []).first { $0.matches(candidate.command, workspace: workspace.id) }
        }
        let risk = candidate.flatMap { SessionRestore.risk(of: $0.command) }
        // Agents pick up their conversation where it stopped, without asking (unless the
        // setting is off, or the command looks risky: those are still asked about).
        let resumesAgent = candidate?.agent != nil && risk == nil && AppPreferences.shared.resumesAgentsAutomatically
        let restartsOnItsOwn = rule?.action == .always || resumesAgent
        // One write per pane (each one saves the state and updates every view that reads
        // it). Saved with the pane right away, so an offer survives the app quitting before
        // the user answers (it then shows as the pane's banner).
        updatePane(spec.id) { pane in
            pane.command = nil
            pane.running = nil
            pane.restartOffer = rule?.action == .never || restartsOnItsOwn ? nil : candidate
        }
        guard let running = candidate, rule?.action != .never else { return }
        let paneID = spec.id
        let workspaceID = workspace.id
        let tabTitle = tab.customTitle ?? (registry.existingTerminal(spec.id)?.title).flatMap { $0.isEmpty ? nil : $0 } ?? running.command
        // Rebuilding a session must not wait on disk: an agent's resume command means
        // looking through its session logs, done in the background.
        let pending = Task.detached(priority: .userInitiated) { SessionRestore.restartCommand(for: running) }
        restorePreparations += 1
        Task { @MainActor [weak self] in
            let restartCommand = await pending.value
            guard let self else { return }
            self.restorePreparations -= 1
            let item = RestoreItem(
                paneID: paneID,
                workspaceID: workspaceID,
                tabTitle: tabTitle,
                running: running,
                restartCommand: restartCommand,
                risk: risk,
                isAlwaysRestarted: restartsOnItsOwn,
                isResumedAgent: resumesAgent && rule?.action != .always
            )
            // Allowed to restart without asking: queued, so many agents don't all start
            // (and replay their conversations) in the same moment.
            if item.isAlwaysRestarted { self.queueRestart(item.restartCommand, in: item.paneID) }
            self.rebuiltItems.append(item)
            // Panes report one by one; show one sheet once they all did.
            self.restoreTask?.cancel()
            self.restoreTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self, self.restorePreparations == 0 else { return }
                self.presentRestoreOffer()
            }
        }
    }

    // MARK: - Expected pane sizes

    /// The room a tab's panes share (inside its padding, beside an open side panel), as
    /// last laid out; kept across launches, since terminals are made before the window
    /// is laid out.
    @ObservationIgnored var tabAreaSize: CGSize? = AppModel.loadSize("layout.tabArea") {
        didSet { if tabAreaSize != oldValue { Self.saveSize(tabAreaSize, "layout.tabArea") } }
    }
    /// A pane's header, above its terminal.
    @ObservationIgnored var paneHeaderHeight: CGFloat? = UserDefaults.standard.object(forKey: "layout.paneHeader") as? CGFloat {
        didSet { if paneHeaderHeight != oldValue { UserDefaults.standard.set(paneHeaderHeight, forKey: "layout.paneHeader") } }
    }
    /// The gap between split panes (SplitView).
    static let splitGap: CGFloat = 10

    /// The size the pane's terminal gets when its tab is shown: the tab's split tree laid
    /// out the way SplitView does it, less the pane's header.
    func expectedTerminalSize(forPane id: UUID) -> CGSize? {
        guard let area = tabAreaSize, area.width > 1, area.height > 1,
              let header = paneHeaderHeight,
              let location = location(ofPane: id) else { return nil }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        let paneSize = tab.zoomedPaneID == id ? area : Self.size(of: id, in: tab.root, size: area)
        guard let paneSize, paneSize.width > 1, paneSize.height - header > 1 else { return nil }
        return CGSize(width: paneSize.width, height: paneSize.height - header)
    }

    private static func size(of id: UUID, in node: PaneNode, size: CGSize) -> CGSize? {
        switch node {
        case .leaf(let pane):
            return pane.id == id ? size : nil
        case .split(_, let axis, let ratio, let first, let second):
            let length = axis == .horizontal ? size.width : size.height
            let total = length - splitGap
            let firstLength = max(0, total * ratio)
            let secondLength = max(0, total - firstLength)
            let firstSize = axis == .horizontal ? CGSize(width: firstLength, height: size.height) : CGSize(width: size.width, height: firstLength)
            let secondSize = axis == .horizontal ? CGSize(width: secondLength, height: size.height) : CGSize(width: size.width, height: secondLength)
            return Self.size(of: id, in: first, size: firstSize) ?? Self.size(of: id, in: second, size: secondSize)
        }
    }

    private static func loadSize(_ key: String) -> CGSize? {
        guard let values = UserDefaults.standard.array(forKey: key) as? [Double], values.count == 2 else { return nil }
        return CGSize(width: values[0], height: values[1])
    }

    private static func saveSize(_ size: CGSize?, _ key: String) {
        UserDefaults.standard.set(size.map { [Double($0.width), Double($0.height)] }, forKey: key)
    }

    /// Restore items still being prepared in the background.
    @ObservationIgnored private var restorePreparations = 0
    /// Commands restarting on their own after a rebuild, started one after another.
    @ObservationIgnored private var restartQueue: [(command: String, paneID: UUID)] = []
    @ObservationIgnored private var restartQueueTask: Task<Void, Never>?
    /// Between two restarts: an agent coming back launches its runtime and redraws its
    /// whole conversation, and a tab of them at once made the app stall.
    private static let restartSpacing: Duration = .milliseconds(1200)

    enum RestartPhase { case queued, starting }
    /// Commands waiting their turn to restart, or starting: shown on their pane and, while
    /// any are left, as progress in the status bar.
    private(set) var restartPhases: [UUID: RestartPhase] = [:]
    /// How many restarts the current round has had, for "3 of 13".
    private(set) var restartRoundTotal = 0
    /// Panes whose command is stopping to start again ("Restart Command").
    var restartingCommands: Set<UUID> = []

    private func queueRestart(_ command: String, in paneID: UUID) {
        if restartPhases.isEmpty { restartRoundTotal = 0 }
        restartRoundTotal += 1
        restartPhases[paneID] = .queued
        restartQueue.append((command, paneID))
        guard restartQueueTask == nil else { return }
        restartQueueTask = Task { @MainActor [weak self] in
            while let self, !self.restartQueue.isEmpty {
                // What the user is looking at comes back first.
                let visible = Set(self.selectedTab?.root.panes.map(\.id) ?? [])
                let index = self.restartQueue.firstIndex { visible.contains($0.paneID) } ?? 0
                let next = self.restartQueue.remove(at: index)
                self.runWhenReady(next.command, in: next.paneID)
                // Waits even when the queue is empty: rebuilt panes queue their agent one
                // by one, a few milliseconds apart, and ending here started each of them
                // at once, all together.
                try? await Task.sleep(for: Self.restartSpacing)
            }
            self?.restartQueueTask = nil
        }
    }

    private func presentRestoreOffer() {
        #if DEBUG
        PerfProbe.event("restore offer: \(rebuiltItems.count) items")
        #endif
        let items = rebuiltItems
        rebuiltItems = []
        // Everything was allowed to restart on its own: nothing to ask.
        guard items.contains(where: { !$0.isAlwaysRestarted }) else { return }
        // In sidebar order, and by tab within each workspace.
        var order: [UUID: Int] = [:]
        for workspace in state.workspaces {
            for tab in workspace.tabs {
                for pane in tab.root.panes { order[pane.id] = order.count }
            }
        }
        Analytics.track("restore_offered", ["commands": Analytics.bucket(items.filter { !$0.isAlwaysRestarted }.count)])
        let busy = Set(items.map(\.workspaceID))
        var didReboot = false
        if let boot = SessionRestore.bootTime, let lastAlive = previousLastAliveAt { didReboot = boot > lastAlive }
        restoreOffer = RestoreOffer(
            items: items.sorted { (order[$0.paneID] ?? 0) < (order[$1.paneID] ?? 0) },
            didReboot: didReboot,
            workspaceCount: state.workspaces.count,
            tabCount: state.workspaces.reduce(0) { $0 + $1.tabs.count },
            quietWorkspaces: state.workspaces.filter { !busy.contains($0.id) }.map(\.name)
        )
        NSApp.activate()
        openMainWindow?()
    }

    /// Restarts the checked commands; the others wait in a banner in their pane.
    func finishRestore(restarting chosen: Set<UUID>, alwaysRestart: Bool) {
        guard let offer = restoreOffer else { return }
        restoreOffer = nil
        // Unchecked commands keep their offer, shown as a banner in their pane.
        let restarting = offer.items.filter { !$0.isAlwaysRestarted && chosen.contains($0.paneID) }
        let asked = offer.items.filter { !$0.isAlwaysRestarted }.count
        Analytics.track("restore_answered", [
            "restarted": Analytics.bucket(restarting.count),
            "skipped": Analytics.bucket(asked - restarting.count),
            "always": alwaysRestart,
        ])
        // One change to the state for all of them: each change redraws the window and
        // schedules a save, which made the app stall with many commands.
        var updated = state
        for item in restarting {
            for w in updated.workspaces.indices where updated.workspaces[w].id == item.workspaceID {
                for t in updated.workspaces[w].tabs.indices where updated.workspaces[w].tabs[t].root.contains(item.paneID) {
                    updated.workspaces[w].tabs[t].root = updated.workspaces[w].tabs[t].root.updatingPane(item.paneID) { $0.restartOffer = nil }
                }
            }
            if alwaysRestart {
                var rules = updated.restartRules ?? []
                rules.removeAll { $0.command == item.running.command && $0.workspaceID == item.workspaceID }
                rules.append(RestartRule(command: item.running.command, workspaceID: item.workspaceID, action: .always))
                updated.restartRules = rules
            }
        }
        state = updated
        for item in restarting {
            queueRestart(item.restartCommand, in: item.paneID)
        }
    }

    /// "Never ask" for one command of the sheet: it leaves the sheet and won't come back.
    func neverAskAgain(_ item: RestoreItem) {
        addRestartRule(item.running.command, workspace: item.workspaceID, .never)
        updatePane(item.paneID) { $0.restartOffer = nil }
        restoreOffer?.items.removeAll { $0.paneID == item.paneID }
        if restoreOffer?.items.contains(where: { !$0.isAlwaysRestarted }) != true { restoreOffer = nil }
    }

    /// The banner's Restart button.
    func restartOffered(inPane id: UUID, always: Bool) {
        guard let location = location(ofPane: id),
              let offer = state.workspaces[location.workspace].tabs[location.tab].root.pane(id)?.restartOffer else { return }
        updatePane(id) { $0.restartOffer = nil }
        runWhenReady(SessionRestore.restartCommand(for: offer), in: id)
        if always { addRestartRule(offer.command, workspace: state.workspaces[location.workspace].id, .always) }
    }

    func dismissRestartOffer(inPane id: UUID) {
        updatePane(id) { $0.restartOffer = nil }
    }

    func addRestartRule(_ command: String, workspace: UUID?, _ action: RestartRule.Action) {
        var rules = state.restartRules ?? []
        rules.removeAll { $0.command == command && $0.workspaceID == workspace }
        rules.append(RestartRule(command: command, workspaceID: workspace, action: action))
        state.restartRules = rules
    }

    func updateRestartRule(_ rule: RestartRule) {
        guard let index = state.restartRules?.firstIndex(where: { $0.id == rule.id }) else { return }
        state.restartRules?[index] = rule
    }

    func removeRestartRule(_ id: UUID) {
        state.restartRules?.removeAll { $0.id == id }
    }

    /// Types `command` into the pane's shell once it shows its prompt.
    func runWhenReady(_ command: String, in paneID: UUID) {
        #if DEBUG
        PerfProbe.event("run \(command.prefix(30)) in \(paneID.uuidString.prefix(4))")
        #endif
        guard let terminal = registry.existingTerminal(paneID) else {
            restartPhases[paneID] = nil
            return
        }
        restartPhases[paneID] = .starting
        if terminal.shell?.isAtPrompt == true {
            ServerClient.shared.write(Data((command + "\r").utf8), to: paneID)
        } else {
            terminal.commandForPrompt = command
            // Shells without Nems' integration never report a prompt; give them a moment.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard terminal.commandForPrompt == command else { return }
                terminal.commandForPrompt = nil
                ServerClient.shared.write(Data((command + "\r").utf8), to: paneID)
            }
        }
        // "Restarting…" stays until the command is typed and the program had a moment to
        // draw (an agent replaying its conversation takes a while).
        Task { @MainActor [weak self] in
            let started = ContinuousClock.now
            while terminal.commandForPrompt == command, ContinuousClock.now - started < .seconds(4) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, self.restartPhases[paneID] == .starting else { return }
            self.restartPhases[paneID] = nil
        }
    }

    // MARK: - History

    /// The workspace a pane's commands belong to, and whether history is on there.
    func historyScope(forPane id: UUID) -> HistoryScope? {
        guard let location = location(ofPane: id) else { return nil }
        let workspace = state.workspaces[location.workspace]
        return HistoryScope(workspaceID: workspace.id, isEnabled: effectiveSettings(for: workspace).history ?? true)
    }

    private func shellCommandFinished(_ id: UUID, _ command: ShellCommand) {
        recordExitStatus(id, command)
        guard let scope = historyScope(forPane: id), scope.isEnabled else { return }
        HistoryStore.shared.record(command, workspace: scope.workspaceID, ignoreList: AppPreferences.shared.historyIgnorePatterns)
    }

    // MARK: - Notes

    /// Notes and Code open per tab: the selected tab's panel.
    var isNotePanelOpen: Bool { selectedTab?.sidePanel == .notes }

    static let defaultNotePanelWidth: Double = 320
    var notePanelWidth: Double { state.notePanelWidth ?? Self.defaultNotePanelWidth }

    func toggleNotePanel() {
        // One panel at a time beside the terminal: a diff needs the room.
        setSidePanel(isNotePanelOpen ? nil : .notes)
        if isNotePanelOpen { Analytics.track("note_opened") }
    }

    /// Opens or closes the selected tab's panel. Animated here, not by the view: switching
    /// to a tab with another panel open swaps it at once.
    private func setSidePanel(_ panel: SidePanel?) {
        guard let location = selectedLocation,
              state.workspaces[location.workspace].tabs[location.tab].sidePanel != panel else { return }
        withAnimation(.snappy(duration: 0.2)) {
            state.workspaces[location.workspace].tabs[location.tab].sidePanel = panel
        }
    }

    // MARK: - Review

    var isReviewPanelOpen: Bool { selectedTab?.sidePanel == .code }

    static let defaultReviewPanelWidth: Double = 620
    var reviewPanelWidth: Double { state.reviewPanelWidth ?? Self.defaultReviewPanelWidth }

    func toggleReviewPanel() {
        setSidePanel(isReviewPanelOpen ? nil : .code)
        if isReviewPanelOpen {
            Analytics.track("code_panel_opened")
        } else {
            reviewPanelZoomed = false
            focusSelectedPaneSoon()
        }
    }

    /// The Code panel fills the tab, like a zoomed pane. Kept out of `state`: a change
    /// there saves the state and makes every view that reads it (sidebar, tabs, panes)
    /// update, which is what made zooming feel slow.
    private var reviewPanelZoomed = false
    var isReviewPanelZoomed: Bool { isReviewPanelOpen && reviewPanelZoomed }

    /// The Code panel has keyboard focus, so ⌘⇧↩ zooms it instead of a pane.
    @ObservationIgnored var isReviewPanelFocused = false

    /// The Code panel fills the tab, or goes back beside the terminal.
    func toggleReviewZoom() {
        guard isReviewPanelOpen else { return }
        reviewPanelZoomed = !isReviewPanelZoomed
        if !isReviewPanelZoomed { focusSelectedPaneSoon() }
    }

    /// Opens an archived note in a new tab of its workspace (or the current one if that
    /// workspace is gone), with a fresh shell in the workspace folder.
    func reopenArchivedNote(_ note: NoteStore.ArchivedNote) {
        guard let w = state.workspaces.firstIndex(where: { $0.id == note.workspaceID })
            ?? selectedWorkspace.flatMap({ selected in state.workspaces.firstIndex { $0.id == selected.id } }) else {
            newWorkspace()
            reopenArchivedNote(note)
            return
        }
        var tab = TerminalTab(pane: Pane(workingDirectory: state.workspaces[w].path))
        tab.customTitle = note.tabTitle
        tab.sidePanel = .notes
        NoteStore.shared.restore(note.id, to: tab.id)
        state.workspaces[w].tabs.append(tab)
        state.workspaces[w].selectedTabID = tab.id
        state.selectedWorkspaceID = state.workspaces[w].id
        NSApp.activate()
        openMainWindow?()
        focusSelectedPaneSoon()
    }

    // MARK: - Lookup

    var selectedWorkspace: Workspace? {
        state.workspaces.first { $0.id == state.selectedWorkspaceID } ?? state.workspaces.first
    }

    var selectedTab: TerminalTab? {
        guard let workspace = selectedWorkspace else { return nil }
        return workspace.tabs.first { $0.id == workspace.selectedTabID } ?? workspace.tabs.first
    }

    var focusedTerminal: PaneTerminal? {
        guard let tab = selectedTab else { return nil }
        return registry.existingTerminal(tab.focusedPaneID)
    }

    /// ⌘F: find in the focused pane, a page or a terminal's output.
    func startFind() {
        guard let tab = selectedTab else { return }
        if tab.root.pane(tab.focusedPaneID)?.isBrowser == true {
            browser(forPane: tab.focusedPaneID)?.startFind()
        } else if tab.root.pane(tab.focusedPaneID)?.isTasksBoard == true {
            NotificationCenter.default.post(name: .nemsFocusTaskSearch, object: tab.focusedPaneID)
        } else {
            focusedTerminal?.startSearch()
        }
    }

    func workspaces(in groupID: UUID?) -> [Workspace] {
        state.workspaces.filter { $0.groupID == groupID }
    }

    func group(_ id: UUID?) -> WorkspaceGroup? {
        guard let id else { return nil }
        return state.groups.first { $0.id == id }
    }

    /// Workspace settings with the group's shared settings filled in.
    func effectiveSettings(for workspace: Workspace) -> SharedSettings {
        let groupSettings = group(workspace.groupID)?.settings ?? SharedSettings()
        return workspace.settings.inheriting(from: groupSettings)
    }

    func color(for workspace: Workspace) -> String {
        workspace.settings.colorHex ?? group(workspace.groupID)?.settings.colorHex ?? workspace.colorHex
    }

    func location(ofTab tabID: UUID) -> (workspace: Int, tab: Int)? {
        for (w, workspace) in state.workspaces.enumerated() {
            if let t = workspace.tabs.firstIndex(where: { $0.id == tabID }) { return (w, t) }
        }
        return nil
    }

    func location(ofPane paneID: UUID) -> (workspace: Int, tab: Int)? {
        for (w, workspace) in state.workspaces.enumerated() {
            if let t = workspace.tabs.firstIndex(where: { $0.root.contains(paneID) }) { return (w, t) }
        }
        return nil
    }

    var selectedLocation: (workspace: Int, tab: Int)? {
        guard let tab = selectedTab else { return nil }
        return location(ofTab: tab.id)
    }

    // MARK: - Sandbox

    /// The pane runs sandboxed: its own choice, else the workspace's (default off).
    func isSandboxed(_ pane: Pane, in workspace: Workspace) -> Bool {
        pane.sandboxed ?? effectiveSettings(for: workspace).sandbox ?? false
    }

    /// What the pane's sandbox allows: the workspace folder (and the pane's folder if it
    /// is elsewhere), the defaults, and the workspace's own additions. A workspace on the
    /// home folder (or above it) would let the sandbox write anywhere, so there it's
    /// limited to the folder the pane's shell starts in.
    func sandboxPolicy(for pane: Pane, in workspace: Workspace) -> SandboxPolicy? {
        guard isSandboxed(pane, in: workspace) else { return nil }
        let settings = sandboxSettings(for: workspace)
        var paths = SandboxDefaults.paths
        let workspaceFolder = (workspace.path as NSString).standardizingPath
        let paneFolder = (pane.workingDirectory as NSString).standardizingPath
        var scope = workspaceFolder
        if Self.isTooBroadForSandbox(workspaceFolder) {
            scope = paneFolder
        } else if paneFolder != workspaceFolder, !paneFolder.hasPrefix(workspaceFolder + "/"), !Self.isTooBroadForSandbox(paneFolder) {
            paths.append(paneFolder)
        }
        return SandboxPolicy(
            workspace: scope,
            writablePaths: paths,
            network: settings.network ?? SandboxDefaults.network,
            allowedHosts: SandboxDefaults.hosts + (settings.hosts ?? []),
            readAccess: settings.readAccess ?? SandboxDefaults.readAccess,
            writeAccess: settings.writeAccess ?? SandboxDefaults.writeAccess,
            readablePaths: SandboxDefaults.readablePaths,
            rules: settings.rules ?? []
        )
    }

    // MARK: - Sandbox profiles

    var sandboxProfiles: [SandboxProfile] { state.sandboxProfiles ?? [] }

    func sandboxProfile(_ id: UUID) -> SandboxProfile? {
        sandboxProfiles.first { $0.id == id }
    }

    /// The sandbox settings a workspace's panes get: its profile's, or its own (over
    /// its group's). A profile that was deleted counts as custom.
    func sandboxSettings(for workspace: Workspace) -> SandboxSettings {
        let settings = effectiveSettings(for: workspace)
        if case .profile(let id)? = settings.sandboxSource, let profile = sandboxProfile(id) {
            return profile.settings
        }
        return Self.customSandboxSettings(settings)
    }

    /// The `sandbox…` fields of settings as sandbox settings. Writable folders from before
    /// rules existed count as read & write rules.
    static func customSandboxSettings(_ settings: SharedSettings) -> SandboxSettings {
        let legacy = (settings.sandboxPaths ?? []).map { SandboxRule(path: $0, access: .readWrite) }
        let rules = legacy + (settings.sandboxRules ?? [])
        return SandboxSettings(
            network: settings.sandboxNetwork,
            readAccess: settings.sandboxReads,
            writeAccess: settings.sandboxWrites,
            hosts: settings.sandboxHosts,
            rules: rules.isEmpty ? nil : rules
        )
    }

    /// Where a workspace's sandbox settings come from, for people: "Profile “Strict”",
    /// "This workspace's settings", "Client A's settings".
    func sandboxSourceDescription(for workspace: Workspace) -> String {
        let source = effectiveSettings(for: workspace).sandboxSource
        if case .profile(let id)? = source, let profile = sandboxProfile(id) {
            return "Profile “\(profile.name)”"
        }
        if workspace.settings.sandboxSource == nil, let group = group(workspace.groupID), group.settings.sandboxSource != nil {
            return "\(group.name)'s settings"
        }
        return "This workspace's settings"
    }

    /// Workspaces whose sandbox settings come from the profile (directly or by their group).
    func workspaces(usingSandboxProfile id: UUID) -> [Workspace] {
        state.workspaces.filter { effectiveSettings(for: $0).sandboxSource == .profile(id) }
    }

    @discardableResult
    func addSandboxProfile(named name: String, settings: SandboxSettings = SandboxSettings()) -> UUID {
        let profile = SandboxProfile(name: uniqueProfileName(name), settings: settings)
        state.sandboxProfiles = sandboxProfiles + [profile]
        return profile.id
    }

    func updateSandboxProfile(_ profile: SandboxProfile) {
        guard let index = sandboxProfiles.firstIndex(where: { $0.id == profile.id }) else { return }
        state.sandboxProfiles?[index] = profile
        syncSandboxHosts()
    }

    @discardableResult
    func duplicateSandboxProfile(_ id: UUID) -> UUID? {
        guard let profile = sandboxProfile(id) else { return nil }
        return addSandboxProfile(named: profile.name + " copy", settings: profile.settings)
    }

    /// Workspaces and groups that used it keep its settings, as their own.
    func deleteSandboxProfile(_ id: UUID) {
        guard let profile = sandboxProfile(id) else { return }
        func detach(_ settings: inout SharedSettings) {
            guard settings.sandboxSource == .profile(id) else { return }
            settings.sandboxSource = .custom
            settings.sandboxNetwork = profile.settings.network
            settings.sandboxReads = profile.settings.readAccess
            settings.sandboxWrites = profile.settings.writeAccess
            settings.sandboxHosts = profile.settings.hosts
            settings.sandboxRules = profile.settings.rules
            settings.sandboxPaths = nil
        }
        for index in state.workspaces.indices { detach(&state.workspaces[index].settings) }
        for index in state.groups.indices { detach(&state.groups[index].settings) }
        state.sandboxProfiles = sandboxProfiles.filter { $0.id != id }
    }

    private func uniqueProfileName(_ name: String) -> String {
        let base = name.trimmingCharacters(in: .whitespaces).isEmpty ? "Sandbox profile" : name.trimmingCharacters(in: .whitespaces)
        let taken = Set(sandboxProfiles.map(\.name))
        guard taken.contains(base) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }

    /// Changes the sandbox settings where a workspace's come from: its profile (so every
    /// workspace sharing it), else its own.
    private func editSandboxSettings(ofWorkspace w: Int, _ change: (inout SandboxSettings) -> Void) {
        if case .profile(let id)? = effectiveSettings(for: state.workspaces[w]).sandboxSource,
           let index = sandboxProfiles.firstIndex(where: { $0.id == id }) {
            change(&state.sandboxProfiles![index].settings)
            return
        }
        var settings = SandboxSettings(
            network: state.workspaces[w].settings.sandboxNetwork,
            readAccess: state.workspaces[w].settings.sandboxReads,
            hosts: state.workspaces[w].settings.sandboxHosts,
            rules: state.workspaces[w].settings.sandboxRules
        )
        change(&settings)
        state.workspaces[w].settings.sandboxHosts = settings.hosts
        state.workspaces[w].settings.sandboxRules = settings.rules
    }

    /// The home folder, a folder above it, or the root: as a sandbox's writable folder it
    /// would leave almost everything writable.
    static func isTooBroadForSandbox(_ path: String) -> Bool {
        let folder = (path as NSString).standardizingPath
        let home = (NSHomeDirectory() as NSString).standardizingPath
        return folder == "/" || folder == home || home.hasPrefix(folder + "/")
    }

    /// Turns the pane's sandbox on or off; its shell starts again, since a sandbox only
    /// applies from a process's start. Asks first when something runs in it.
    func setSandboxed(_ on: Bool, pane paneID: UUID) {
        guard let context = paneContext(paneID) else { return }
        if on { Analytics.track("sandbox_enabled") }
        if let terminal = registry.existingTerminal(paneID), terminal.shell?.isAtPrompt == false || registry.status(for: paneID) != nil {
            let alert = NSAlert()
            alert.messageText = on ? "Restart this pane sandboxed?" : "Restart this pane without the sandbox?"
            alert.informativeText = "The sandbox applies from the start of a shell, so this pane's shell starts again. What runs in it now (\(terminal.foregroundProcess ?? "a program")) is stopped."
            alert.addButton(withTitle: "Restart")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        // Following the workspace again when that gives the same answer.
        let workspaceDefault = effectiveSettings(for: context.workspace).sandbox ?? false
        updatePane(paneID) { $0.sandboxed = on == workspaceDefault ? nil : on }
        restartShell(paneID)
    }

    /// Starts the pane's shell again (a new session in the same place), e.g. so a new
    /// sandbox setting applies. Returns the new pane id.
    @discardableResult
    func restartShell(_ paneID: UUID) -> UUID? {
        guard let location = location(ofPane: paneID),
              state.workspaces[location.workspace].tabs[location.tab].root.pane(paneID) != nil else { return nil }
        let directory = registry.existingTerminal(paneID)?.currentDirectory
        let newID = UUID()
        registry.kill(paneID)
        var tab = state.workspaces[location.workspace].tabs[location.tab]
        tab.root = tab.root.updatingPane(paneID) { pane in
            pane.id = newID
            if let directory { pane.workingDirectory = directory }
            pane.running = nil
            pane.restartOffer = nil
        }
        if tab.focusedPaneID == paneID { tab.focusedPaneID = newID }
        if tab.zoomedPaneID == paneID { tab.zoomedPaneID = newID }
        state.workspaces[location.workspace].tabs[location.tab] = tab
        // Helpers it started stay linked to it.
        for (w, workspace) in state.workspaces.enumerated() {
            for (t, other) in workspace.tabs.enumerated() {
                for child in other.root.panes where child.parentPaneID == paneID {
                    state.workspaces[w].tabs[t].root = state.workspaces[w].tabs[t].root.updatingPane(child.id) { $0.parentPaneID = newID }
                }
            }
        }
        if let pane = state.workspaces[location.workspace].tabs[location.tab].root.pane(newID) {
            _ = terminal(for: pane, in: state.workspaces[location.workspace])
        }
        if selectedTab?.focusedPaneID == newID { focusSelectedPaneSoon() }
        return newID
    }

    /// "Allow this" for a host: added to the workspace's allowlist, and given to every
    /// sandboxed pane of the workspace at once (the next connection uses it).
    func allowSandboxHost(_ host: String, fromPane paneID: UUID) {
        guard let context = paneContext(paneID),
              let w = state.workspaces.firstIndex(where: { $0.id == context.workspace.id }) else { return }
        editSandboxSettings(ofWorkspace: w) { settings in
            var hosts = settings.hosts ?? []
            if !hosts.contains(host) { hosts.append(host) }
            settings.hosts = hosts
        }
        let workspace = state.workspaces[w]
        for pane in workspace.tabs.flatMap(\.root.panes) {
            guard let terminal = registry.existingTerminal(pane.id), terminal.spec.sandbox != nil,
                  let policy = sandboxPolicy(for: pane, in: workspace) else { continue }
            terminal.spec.sandbox = policy
            ServerClient.shared.send(.setSandboxHosts(id: pane.id, hosts: policy.allowedHosts))
        }
        registry.dismissSandboxBlock(.network(host: host), in: paneID)
    }

    /// Gives every running sandboxed pane its workspace's current allowlist (the network
    /// part of the sandbox can change while it runs; the rest needs a new shell).
    func syncSandboxHosts() {
        for workspace in state.workspaces {
            for pane in workspace.tabs.flatMap(\.root.panes) {
                guard let terminal = registry.existingTerminal(pane.id), let running = terminal.spec.sandbox,
                      let policy = sandboxPolicy(for: pane, in: workspace), policy.allowedHosts != running.allowedHosts else { continue }
                terminal.spec.sandbox?.allowedHosts = policy.allowedHosts
                ServerClient.shared.send(.setSandboxHosts(id: pane.id, hosts: policy.allowedHosts))
            }
        }
    }

    /// "Allow this" for a blocked file: a rule for its folder (the path itself, for a
    /// folder) in the workspace's rules, replacing one for the same folder. It applies to
    /// shells started from now on.
    func allowSandboxPath(_ path: String, access: SandboxRule.Access, fromPane paneID: UUID) -> String? {
        guard let context = paneContext(paneID),
              let w = state.workspaces.firstIndex(where: { $0.id == context.workspace.id }) else { return nil }
        let folder = Self.folderToAllow(for: path)
        let display = (folder as NSString).abbreviatingWithTildeInPath
        editSandboxSettings(ofWorkspace: w) { settings in
            var rules = settings.rules ?? []
            rules.removeAll { ($0.path as NSString).expandingTildeInPath == folder }
            rules.append(SandboxRule(path: display, access: access))
            settings.rules = rules
        }
        // The banner stays, to offer restarting the shell.
        return folder
    }

    /// A blocked file's folder; the path itself for a folder. Never the home folder or the
    /// root as a whole.
    static func folderToAllow(for path: String) -> String {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        var folder = exists && isDirectory.boolValue ? path : (path as NSString).deletingLastPathComponent
        let home = NSHomeDirectory()
        if folder == home || folder == "/" || folder.isEmpty { folder = path }
        return folder
    }

    /// The terminal for a pane, attaching it to the server on first display.
    func terminal(for pane: Pane, in workspace: Workspace) -> PaneTerminal {
        if let existing = registry.existingTerminal(pane.id) { return existing }
        var environment = effectiveSettings(for: workspace).environment ?? [:]
        environment["NEMS_WORKSPACE"] = workspace.name
        environment["NEMS_WORKSPACE_ID"] = workspace.id.uuidString
        environment["NEMS_PANE_ID"] = pane.id.uuidString
        let spec = SessionSpec(
            id: pane.id,
            workingDirectory: pane.workingDirectory,
            command: pane.command,
            environment: environment,
            sandbox: sandboxPolicy(for: pane, in: workspace)
        )
        let terminal = registry.terminal(for: spec, fontSize: pane.fontSize)
        terminal.onFocus = { [weak self] id in self?.paneFocused(id) }
        terminal.onCloseRequest = { [weak self] id in self?.closePane(id) }
        terminal.view.onSplit = { [weak self, id = terminal.id] axis, before in self?.split(axis, pane: id, before: before, via: "right_click") }
        terminal.view.restartCommandTitle = { [weak self, id = terminal.id] in self?.restartCommandTitle(id) }
        terminal.view.onRestartCommand = { [weak self, id = terminal.id] in self?.restartCommand(id) }
        terminal.onFontSizeChange = { [weak self] id, size in self?.paneFontSizeChanged(id, size) }
        terminal.onDirectoryChange = { [weak self] id, path in self?.paneDirectoryChanged(id, path) }
        terminal.historyScope = { [weak self] id in self?.historyScope(forPane: id) }
        terminal.onRunningCommandChange = { [weak self] id, command in self?.runningCommandChanged(id, command) }
        terminal.useTheme(named: effectiveSettings(for: workspace).terminalTheme)
        return terminal
    }

    /// What a pane's terminal calls itself, else its program.
    func paneTitle(_ id: UUID) -> String {
        if let board = tasksBoardTitle(id) { return board }
        if let browser = browserTitle(id) { return browser }
        if let simulator = simulatorTitle(id) { return simulator }
        return terminalTitle(id, running: paneContext(id)?.pane.running)
    }

    /// Title shown on a tab: the user's name, else what the terminal reports.
    func title(for tab: TerminalTab) -> String {
        if let custom = tab.customTitle, !custom.isEmpty { return custom }
        let pane = tab.root.pane(tab.focusedPaneID)
        if pane?.isTasksBoard == true, let board = tasksBoardTitle(tab.focusedPaneID) { return board }
        if pane?.isBrowser == true, let browser = browserTitle(tab.focusedPaneID) { return browser }
        if pane?.isSimulator == true, let simulator = simulatorTitle(tab.focusedPaneID) { return simulator }
        return terminalTitle(tab.focusedPaneID, running: pane?.running)
    }

    /// The title the program set (Claude Code sets one); else the command typed at the
    /// prompt while it runs ("php artisan queue:work" rather than "php84"); else the
    /// program's name.
    private func terminalTitle(_ id: UUID, running: RunningCommand?) -> String {
        guard let terminal = registry.existingTerminal(id) else { return "shell" }
        if !terminal.title.isEmpty { return terminal.title }
        if let running, let title = Self.commandTitle(running.command) { return title }
        return terminal.foregroundProcess ?? "shell"
    }

    /// A command as a title: its first line, spaces collapsed, long ones cut short.
    static func commandTitle(_ command: String) -> String? {
        let line = command.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let words = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > 60 ? String(words.prefix(59)) + "…" : words
    }

    // MARK: - Agent status

    func agentStatus(forPane id: UUID) -> AgentStatus? {
        registry.status(for: id)
    }

    /// The most urgent agent status among a tab's panes: needs you, then working, then done.
    func agentStatus(for tab: TerminalTab) -> AgentStatus? {
        tab.root.panes
            .compactMap { registry.status(for: $0.id) }
            .max { $0.state.urgency < $1.state.urgency }
    }

    /// The coding agent in a tab that can write commit messages (catalog id), the focused
    /// pane's first.
    func commitMessageAgent(inTab tabID: UUID) -> String? {
        guard let location = location(ofTab: tabID) else { return nil }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        let panes = [tab.focusedPaneID] + tab.root.panes.map(\.id).filter { $0 != tab.focusedPaneID }
        return panes.lazy.compactMap { id -> String? in
            guard let agent = self.registry.detectedAgents[id] ?? self.registry.status(for: id)?.app.flatMap({ AgentCatalog.canonicalID($0) }) else { return nil }
            return CommitMessageWriter.supportedAgents.contains(agent) ? agent : nil
        }.first
    }

    func agentSummary(for workspace: Workspace) -> AgentSummary {
        AgentSummary(workspace.tabs.flatMap(\.root.panes).compactMap { registry.status(for: $0.id) })
    }

    /// Combined across a group, so a collapsed group still shows that something needs you.
    func agentSummary(forGroup id: UUID) -> AgentSummary {
        AgentSummary(workspaces(in: id).flatMap(\.tabs).flatMap(\.root.panes).compactMap { registry.status(for: $0.id) })
    }

    /// Every agent across all workspaces, most urgent first, then most recently changed.
    var agentEntries: [AgentEntry] {
        var entries: [AgentEntry] = []
        for workspace in state.workspaces {
            for tab in workspace.tabs {
                for pane in tab.root.panes {
                    guard let status = registry.status(for: pane.id) else { continue }
                    entries.append(AgentEntry(
                        paneID: pane.id,
                        workspaceName: workspace.name,
                        // The pane's own title, not the tab's: a tab with several agents
                        // takes its title from whichever pane has focus.
                        tabTitle: tab.customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? paneTitle(pane.id),
                        status: status,
                        parentID: pane.parentPaneID
                    ))
                }
            }
        }
        let sorted = entries.sorted { lhs, rhs in
            lhs.status.state.urgency == rhs.status.state.urgency
                ? lhs.status.since > rhs.status.since
                : lhs.status.state.urgency > rhs.status.state.urgency
        }
        // Helpers right under the agent that started them; the rest in order.
        let listed = Set(sorted.map(\.paneID))
        var ordered: [AgentEntry] = []
        func append(_ entry: AgentEntry, depth: Int) {
            var entry = entry
            entry.depth = depth
            ordered.append(entry)
            guard depth < 4 else { return }
            for child in sorted where child.parentID == entry.paneID && child.paneID != entry.paneID {
                append(child, depth: depth + 1)
            }
        }
        for entry in sorted where entry.parentID.map({ !listed.contains($0) }) ?? true {
            append(entry, depth: 0)
        }
        return ordered
    }

    /// Shows the pane: selects its workspace and tab, focuses it, and leaves zoom if another
    /// pane fills the tab.
    func revealPane(_ paneID: UUID) {
        guard let location = location(ofPane: paneID) else { return }
        // The pane takes the Scheduled page's place, even when it's in the tab already shown.
        ScheduledTasks.shared.isShown = false
        state.selectedWorkspaceID = state.workspaces[location.workspace].id
        state.workspaces[location.workspace].selectedTabID = state.workspaces[location.workspace].tabs[location.tab].id
        state.workspaces[location.workspace].tabs[location.tab].focusedPaneID = paneID
        // A hidden pane comes back to be seen.
        if state.workspaces[location.workspace].tabs[location.tab].root.pane(paneID)?.hidden == true { showPane(paneID) }
        if let zoomed = state.workspaces[location.workspace].tabs[location.tab].zoomedPaneID, zoomed != paneID {
            state.workspaces[location.workspace].tabs[location.tab].zoomedPaneID = nil
        }
        NSApp.activate()
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
        focusSelectedPaneSoon()
    }

    /// Where a workspace's work happens: the folder of its first tab's first pane (where
    /// that shell is now, if it's running), else the workspace's own folder.
    func folder(ofWorkspace workspace: Workspace) -> String {
        guard let pane = workspace.tabs.first?.root.panes.first else { return workspace.path }
        return registry.existingTerminal(pane.id)?.currentDirectory ?? pane.workingDirectory
    }

    /// The pane the user is looking at, to mark it in lists.
    var focusedPaneID: UUID? {
        selectedTab?.focusedPaneID
    }

    var agentSummary: AgentSummary {
        AgentSummary(state.workspaces.flatMap(\.tabs).flatMap(\.root.panes).compactMap { registry.status(for: $0.id) })
    }

    // MARK: - Workspaces

    /// Adds a workspace whose first tab starts in the home folder; no folder picking needed.
    /// With `rename`, its name is ready to type over in the sidebar (when the user asked
    /// for a workspace, rather than one made because there was none).
    func newWorkspace(group groupID: UUID? = nil, rename: Bool = false) {
        let home = NSHomeDirectory()
        let existingNames = Set(state.workspaces.map(\.name))
        var name = "Workspace"
        var number = 2
        while existingNames.contains(name) {
            name = "Workspace \(number)"
            number += 1
        }
        let color = Theme.workspacePalette[state.workspaces.count % Theme.workspacePalette.count]
        var workspace = Workspace(name: name, path: home, colorHex: color, groupID: groupID)
        let tab = TerminalTab(pane: Pane(workingDirectory: home))
        workspace.tabs = [tab]
        workspace.selectedTabID = tab.id
        state.workspaces.append(workspace)
        refreshBranch(for: workspace)
        if rename {
            // Shown, so its name field can open: a collapsed group opens.
            if let groupID, let index = state.groups.firstIndex(where: { $0.id == groupID }), state.groups[index].isCollapsed {
                state.groups[index].isCollapsed = false
            }
            // Set before selecting, so the shell doesn't take the focus from the field.
            isEditingName = true
            renamingWorkspaceID = workspace.id
        }
        selectWorkspace(workspace.id)
    }

    /// Adds folders as workspaces; folders already in the sidebar are just selected.
    func addWorkspaces(_ urls: [URL], group groupID: UUID? = nil) {
        var lastID: UUID?
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            let path = url.standardizedFileURL.path
            if let existing = state.workspaces.first(where: { $0.path == path }) {
                lastID = existing.id
                continue
            }
            let color = Theme.workspacePalette[state.workspaces.count % Theme.workspacePalette.count]
            var workspace = Workspace(name: url.lastPathComponent, path: path, colorHex: color, groupID: groupID)
            let tab = TerminalTab(pane: Pane(workingDirectory: path))
            workspace.tabs = [tab]
            workspace.selectedTabID = tab.id
            state.workspaces.append(workspace)
            lastID = workspace.id
            refreshBranch(for: workspace)
        }
        if let lastID { selectWorkspace(lastID) }
    }

    func selectWorkspace(_ id: UUID) {
        ScheduledTasks.shared.isShown = false
        state.selectedWorkspaceID = id
        focusSelectedPaneSoon()
    }

    /// The workspaces the sidebar shows, in its order: ungrouped ones, then each open
    /// group's. ⌥⌘1–⌥⌘9 reach the first nine, the numbers shown while ⌘ is held.
    var sidebarWorkspaces: [Workspace] {
        workspaces(in: nil) + state.groups.filter { !$0.isCollapsed }.flatMap { workspaces(in: $0.id) }
    }

    func selectWorkspace(at index: Int) {
        let shown = sidebarWorkspaces
        guard shown.indices.contains(index) else { return }
        selectWorkspace(shown[index].id)
    }

    /// Goes up or down the sidebar, wrapping around.
    func selectAdjacentWorkspace(_ offset: Int) {
        let shown = sidebarWorkspaces
        guard !shown.isEmpty else { return }
        guard let index = shown.firstIndex(where: { $0.id == selectedWorkspace?.id }) else {
            selectWorkspace(shown[0].id)
            return
        }
        guard shown.count > 1 else { return }
        selectWorkspace(shown[(index + offset + shown.count) % shown.count].id)
    }

    func renameWorkspace(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = state.workspaces.firstIndex(where: { $0.id == id }) else { return }
        state.workspaces[index].name = trimmed
    }

    func setColor(_ hex: String, forWorkspace id: UUID) {
        guard let index = state.workspaces.firstIndex(where: { $0.id == id }) else { return }
        state.workspaces[index].colorHex = hex
        state.workspaces[index].settings.colorHex = nil
    }

    /// Sets or removes (nil) a workspace's picture; icons no workspace uses are deleted.
    func setIcon(_ iconID: String?, forWorkspace id: UUID) {
        guard let index = state.workspaces.firstIndex(where: { $0.id == id }) else { return }
        state.workspaces[index].iconID = iconID
        WorkspaceIconStore.removeUnused(keeping: Set(state.workspaces.compactMap(\.iconID)))
    }

    /// Mutes or unmutes a workspace's alerts. Unmuting inside a muted group sets an explicit
    /// override, so the workspace really alerts again.
    func setMuted(_ muted: Bool, workspace id: UUID) {
        guard let index = state.workspaces.firstIndex(where: { $0.id == id }) else { return }
        let groupMuted = group(state.workspaces[index].groupID)?.settings.isMuted == true
        state.workspaces[index].settings.isMuted = muted == groupMuted ? nil : muted
    }

    func updateWorkspaceSettings(_ id: UUID, _ settings: SharedSettings) {
        guard let index = state.workspaces.firstIndex(where: { $0.id == id }) else { return }
        state.workspaces[index].settings = settings
        syncSandboxHosts()
    }

    /// Removes a workspace from the sidebar and ends its sessions. The folder is untouched.
    func removeWorkspace(_ id: UUID) {
        guard let index = state.workspaces.firstIndex(where: { $0.id == id }) else { return }
        let workspace = state.workspaces[index]
        for tab in workspace.tabs {
            NoteStore.shared.archive(tab: tab.id, title: title(for: tab), workspaceID: workspace.id, workspaceName: workspace.name)
        }
        for pane in workspace.tabs.flatMap(\.root.panes) {
            endPane(pane)
        }
        BrowserRegistry.removeData(for: workspace.id)
        state.workspaces.remove(at: index)
        if state.selectedWorkspaceID == id {
            state.selectedWorkspaceID = state.workspaces.first?.id
        }
    }

    /// Moves a workspace into a group (or out of all groups with nil). Undoable.
    func moveWorkspace(_ id: UUID, toGroup groupID: UUID?) {
        guard let index = state.workspaces.firstIndex(where: { $0.id == id }),
              state.workspaces[index].groupID != groupID else { return }
        undoable(groupID == nil ? "Remove from Group" : "Move to Group") {
            state.workspaces[index].groupID = groupID
            // Keep group members together so the sidebar order stays predictable.
            let workspace = state.workspaces.remove(at: index)
            let lastInGroup = state.workspaces.lastIndex { $0.groupID == groupID }
            state.workspaces.insert(workspace, at: lastInGroup.map { $0 + 1 } ?? state.workspaces.endIndex)
        }
    }

    /// Reorders a workspace before another one, adopting that one's group.
    func moveWorkspace(_ id: UUID, before targetID: UUID) {
        guard id != targetID,
              let from = state.workspaces.firstIndex(where: { $0.id == id }),
              let target = state.workspaces.first(where: { $0.id == targetID }) else { return }
        undoable("Move Workspace") {
            var workspace = state.workspaces.remove(at: from)
            workspace.groupID = target.groupID
            let to = state.workspaces.firstIndex { $0.id == targetID } ?? state.workspaces.endIndex
            state.workspaces.insert(workspace, at: to)
        }
    }

    // MARK: - Groups

    func newGroup() {
        let group = WorkspaceGroup(name: "New Group")
        state.groups.append(group)
        renameRequest = .group(group.id, group.name)
    }

    func renameGroup(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = state.groups.firstIndex(where: { $0.id == id }) else { return }
        state.groups[index].name = trimmed
    }

    func toggleCollapsed(_ id: UUID) {
        guard let index = state.groups.firstIndex(where: { $0.id == id }) else { return }
        state.groups[index].isCollapsed.toggle()
    }

    func updateGroupSettings(_ id: UUID, _ settings: SharedSettings) {
        guard let index = state.groups.firstIndex(where: { $0.id == id }) else { return }
        state.groups[index].settings = settings
        syncSandboxHosts()
    }

    func setMuted(_ muted: Bool, group id: UUID) {
        guard let index = state.groups.firstIndex(where: { $0.id == id }) else { return }
        state.groups[index].settings.isMuted = muted
        // "Mute all" also clears per-workspace overrides so the whole group follows.
        for w in state.workspaces.indices where state.workspaces[w].groupID == id {
            state.workspaces[w].settings.isMuted = nil
        }
    }

    /// Makes sure every workspace in the group has a tab, so they are all ready to use.
    func openAll(group id: UUID) {
        for w in state.workspaces.indices where state.workspaces[w].groupID == id && state.workspaces[w].tabs.isEmpty {
            let tab = TerminalTab(pane: Pane(workingDirectory: state.workspaces[w].path))
            state.workspaces[w].tabs.append(tab)
            state.workspaces[w].selectedTabID = tab.id
        }
        if let first = state.workspaces.first(where: { $0.groupID == id }) {
            selectWorkspace(first.id)
        }
    }

    /// Deletes the group; its workspaces move to the top level and keep their own settings.
    func deleteGroup(_ id: UUID) {
        undoable("Delete Group") {
            for w in state.workspaces.indices where state.workspaces[w].groupID == id {
                state.workspaces[w].groupID = nil
            }
            state.groups.removeAll { $0.id == id }
        }
    }

    // MARK: - Tabs

    func newTab() {
        guard let workspace = selectedWorkspace,
              let w = state.workspaces.firstIndex(where: { $0.id == workspace.id }) else {
            newWorkspace()
            return
        }
        let tab = TerminalTab(pane: Pane(workingDirectory: workspace.path))
        // New tabs go at the end of the row.
        state.workspaces[w].tabs.append(tab)
        state.workspaces[w].selectedTabID = tab.id
        focusSelectedPaneSoon()
    }

    func selectTab(_ id: UUID) {
        guard let location = location(ofTab: id) else { return }
        ScheduledTasks.shared.isShown = false
        state.selectedWorkspaceID = state.workspaces[location.workspace].id
        state.workspaces[location.workspace].selectedTabID = id
        focusSelectedPaneSoon()
    }

    func selectTab(at index: Int) {
        guard let workspace = selectedWorkspace, workspace.tabs.indices.contains(index) else { return }
        selectTab(workspace.tabs[index].id)
    }

    /// Cycles through tabs, wrapping around.
    func selectAdjacentTab(_ offset: Int) {
        guard let workspace = selectedWorkspace, let tab = selectedTab,
              let index = workspace.tabs.firstIndex(where: { $0.id == tab.id }), workspace.tabs.count > 1 else { return }
        let next = (index + offset + workspace.tabs.count) % workspace.tabs.count
        selectTab(workspace.tabs[next].id)
    }

    func closeTab(_ id: UUID) {
        closeTabKeepingSessions(id)
        announceClosedTabs([id])
    }

    /// Closes a tab. Its shells and agents are paused, not ended, for
    /// `closedTabLiveWindow`, so Undo or ⌘⇧T brings them back as they were.
    private func closeTabKeepingSessions(_ id: UUID) {
        guard let location = location(ofTab: id) else { return }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        // Remember the layout and folders so ⌘⇧T can bring the tab back.
        var remembered = tab
        remembered.root = tab.root.panesUpdatedWithCurrentDirectories(registry)
        var closed = ClosedTab(workspaceID: state.workspaces[location.workspace].id, tab: remembered, index: location.tab)
        // Only worth keeping while something runs: a tab closing because its shell
        // exited has nothing to bring back.
        let isLive = registry.isConnected && tab.root.panes.contains { $0.isTerminal && registry.sessionPIDs[$0.id] != nil }
        if isLive { closed.liveUntil = Date().addingTimeInterval(Self.closedTabLiveWindow) }
        state.closedTabs.append(closed)
        if state.closedTabs.count > 20 {
            let dropped = state.closedTabs.prefix(state.closedTabs.count - 20)
            for old in dropped where old.liveUntil != nil { endSessions(of: old.tab) }
            state.closedTabs.removeFirst(dropped.count)
        }
        // The note is archived, not deleted; ⌘⇧T or the Notes Archive brings it back.
        let workspace = state.workspaces[location.workspace]
        NoteStore.shared.archive(tab: tab.id, title: title(for: tab), workspaceID: workspace.id, workspaceName: workspace.name)

        for pane in tab.root.panes {
            if isLive, pane.isTerminal {
                pauseSession(pane.id)
            } else {
                endPane(pane)
            }
        }
        state.workspaces[location.workspace].tabs.remove(at: location.tab)
        let tabs = state.workspaces[location.workspace].tabs
        if state.workspaces[location.workspace].selectedTabID == id {
            state.workspaces[location.workspace].selectedTabID = tabs.isEmpty ? nil : tabs[min(location.tab, tabs.count - 1)].id
        }
        if isLive { scheduleClosedTabExpiry() }
        focusSelectedPaneSoon()
    }

    /// Closes every unpinned tab in the tab's workspace except that tab. Each one can be
    /// brought back with Reopen Closed Tab.
    func closeOtherTabs(_ id: UUID) {
        guard let location = location(ofTab: id) else { return }
        let others = state.workspaces[location.workspace].tabs.filter { $0.id != id && !$0.isPinned }
        // Closed from the right so reopening restores the original order.
        for tab in others.reversed() { closeTabKeepingSessions(tab.id) }
        announceClosedTabs(others.reversed().map(\.id))
        selectTab(id)
    }

    /// Closes every unpinned tab in a workspace. Pinned tabs stay, like in Safari.
    func closeAllTabs(inWorkspace workspaceID: UUID) {
        guard let workspace = state.workspaces.first(where: { $0.id == workspaceID }) else { return }
        let tabs = workspace.tabs.filter { !$0.isPinned }.reversed().map(\.id)
        for id in tabs { closeTabKeepingSessions(id) }
        announceClosedTabs(tabs)
    }

    /// Whether `closeOtherTabs` would close anything.
    func hasOtherClosableTabs(_ id: UUID) -> Bool {
        guard let location = location(ofTab: id) else { return false }
        return state.workspaces[location.workspace].tabs.contains { $0.id != id && !$0.isPinned }
    }

    var canReopenClosedTab: Bool {
        state.closedTabs.contains { closed in state.workspaces.contains { $0.id == closed.workspaceID } }
    }

    /// Reopens the most recently closed tab with its layout. Within a minute of closing,
    /// its sessions come back as they were; after that each pane starts a new shell in
    /// the folder it was in.
    func reopenClosedTab() {
        while let closed = state.closedTabs.popLast() {
            if reopen(closed) { return }
        }
    }

    /// Undo for the close that closed `ids` (the notice's button, ⌘Z): reopens those of
    /// them still closed, in the order they were.
    func undoClose(_ ids: [UUID]) {
        closedTabsNotice = nil
        for id in ids.reversed() {
            guard let index = state.closedTabs.lastIndex(where: { $0.tab.id == id }) else { continue }
            reopen(state.closedTabs.remove(at: index))
        }
    }

    /// Puts a closed tab back. False when its workspace is gone.
    @discardableResult
    private func reopen(_ closed: ClosedTab) -> Bool {
        guard let w = state.workspaces.firstIndex(where: { $0.id == closed.workspaceID }) else {
            if closed.liveUntil != nil { endSessions(of: closed.tab) }
            return false
        }
        var tab = closed.tab
        let closedID = tab.id
        // Before the first connection, a kept tab is from the last run and can't resume.
        if closed.liveUntil != nil, !didEndClosedTabsKeptBeforeLaunch {
            endSessions(of: closed.tab)
        }
        if closed.liveUntil != nil, didEndClosedTabsKeptBeforeLaunch {
            // Its sessions still run in the server: same ids, so the panes attach to them.
            for pane in tab.root.panes where pane.isTerminal { resumeSession(pane.id) }
            scheduleClosedTabExpiry()
        } else {
            tab.id = UUID()
            tab.root = tab.root.withFreshIDs()
            tab.focusedPaneID = tab.root.panes.first?.id ?? tab.focusedPaneID
        }
        NoteStore.shared.restore(closedID, to: tab.id)
        tab.zoomedPaneID = nil
        if closedTabsNotice?.tabIDs.contains(closedID) == true { closedTabsNotice = nil }
        let index = min(closed.index, state.workspaces[w].tabs.count)
        state.workspaces[w].tabs.insert(tab, at: index)
        state.workspaces[w].selectedTabID = tab.id
        state.selectedWorkspaceID = state.workspaces[w].id
        focusSelectedPaneSoon()
        return true
    }

    // MARK: - Closed tabs kept alive

    /// How long a closed tab's sessions wait, paused, for Undo or ⌘⇧T.
    static let closedTabLiveWindow: TimeInterval = 60

    /// Stops a closed tab's processes and drops its terminal; the session stays.
    private func pauseSession(_ id: UUID) {
        if let shell = registry.sessionPIDs[id] {
            frozenSessions[id] = SessionFreezer.freeze(shell: shell)
        }
        registry.release(id)
    }

    private func resumeSession(_ id: UUID) {
        if let pids = frozenSessions.removeValue(forKey: id) { SessionFreezer.thaw(pids) }
    }

    /// Ends the sessions a closed tab kept. They're resumed first, so they get the hangup
    /// like any closed terminal instead of being killed while stopped.
    private func endSessions(of tab: TerminalTab) {
        for pane in tab.root.panes where pane.isTerminal {
            resumeSession(pane.id)
            if !registry.isConnected { sessionsToEnd.insert(pane.id) }
            registry.kill(pane.id)
        }
    }

    /// Ends the kept sessions whose time is up (all of them with `everything`).
    private func endExpiredClosedTabs(everything: Bool = false) {
        let now = Date()
        for index in state.closedTabs.indices {
            guard let until = state.closedTabs[index].liveUntil, everything || until <= now else { continue }
            endSessions(of: state.closedTabs[index].tab)
            state.closedTabs[index].liveUntil = nil
        }
        scheduleClosedTabExpiry()
    }

    private func scheduleClosedTabExpiry() {
        closedTabExpiry?.cancel()
        guard let next = state.closedTabs.compactMap(\.liveUntil).min() else {
            closedTabExpiry = nil
            return
        }
        closedTabExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow) + 0.1))
            guard !Task.isCancelled else { return }
            self?.endExpiredClosedTabs()
        }
    }

    /// At launch: sessions a closed tab kept before Nems quit can't be resumed (what
    /// paused them is gone with that run), so they end once the server is reachable.
    private func endClosedTabsKeptBeforeLaunch() {
        endExpiredClosedTabs(everything: true)
    }

    /// The kills that couldn't be sent while the server was away.
    private func sendPendingSessionEnds() {
        for id in sessionsToEnd { registry.kill(id) }
        sessionsToEnd = []
    }

    /// Shows "Closed …  Undo" for a few seconds, and registers the same undo for ⌘Z. Only
    /// for tabs that kept something running: a tab that closed because its shell exited
    /// has nothing to bring back (⌘⇧T still reopens it).
    private func announceClosedTabs(_ ids: [UUID]) {
        let closed = ids.filter { id in state.closedTabs.contains { $0.tab.id == id && $0.liveUntil != nil } }
        guard !closed.isEmpty else { return }
        let titles = closed.compactMap { id in state.closedTabs.last { $0.tab.id == id }.map { title(for: $0.tab) } }
        let notice = ClosedTabsNotice(tabIDs: closed, title: closed.count == 1 ? "Closed \u{201C}\(titles.first ?? "tab")\u{201D}" : "Closed \(closed.count) tabs")
        closedTabsNotice = notice
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.closedTabsNotice?.id == notice.id { self?.closedTabsNotice = nil }
        }
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.undoClose(closed) }
        }
        undoManager.setActionName(closed.count == 1 ? "Close Tab" : "Close Tabs")
    }

    /// Same folders, layout and commands in a new tab next to the original.
    func duplicateTab(_ id: UUID) {
        guard let location = location(ofTab: id) else { return }
        var copy = state.workspaces[location.workspace].tabs[location.tab]
        copy.root = copy.root.panesUpdatedWithCurrentDirectories(registry).withFreshIDs()
        copy.id = UUID()
        copy.isPinned = false
        copy.zoomedPaneID = nil
        copy.isBroadcasting = false
        copy.focusedPaneID = copy.root.panes.first?.id ?? copy.focusedPaneID
        state.workspaces[location.workspace].tabs.insert(copy, at: location.tab + 1)
        state.workspaces[location.workspace].selectedTabID = copy.id
        focusSelectedPaneSoon()
    }

    func renameTab(_ id: UUID, to title: String) {
        guard let location = location(ofTab: id) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        state.workspaces[location.workspace].tabs[location.tab].customTitle = trimmed.isEmpty ? nil : trimmed
    }

    /// Pinned tabs stay at the front of the tab bar and have no close button.
    func togglePin(_ id: UUID) {
        guard let location = location(ofTab: id) else { return }
        var tabs = state.workspaces[location.workspace].tabs
        tabs[location.tab].isPinned.toggle()
        let pinned = tabs.filter(\.isPinned)
        let unpinned = tabs.filter { !$0.isPinned }
        state.workspaces[location.workspace].tabs = pinned + unpinned
    }

    func moveTab(_ id: UUID, before targetID: UUID) {
        guard id != targetID, let from = location(ofTab: id), let to = location(ofTab: targetID) else { return }
        if from.workspace != to.workspace {
            moveTab(id, toWorkspace: state.workspaces[to.workspace].id)
            return
        }
        var tabs = state.workspaces[from.workspace].tabs
        var tab = tabs.remove(at: from.tab)
        guard let target = tabs.firstIndex(where: { $0.id == targetID }) else { return }
        // Dropping between pinned tabs pins, between unpinned tabs unpins.
        tab.isPinned = tabs[target].isPinned
        tabs.insert(tab, at: target)
        state.workspaces[from.workspace].tabs = tabs
    }

    /// Moves a tab one place left (-1) or right (+1) while it is dragged along the tab
    /// bar. Pinned and unpinned tabs stay apart; answers whether it moved.
    @discardableResult
    func shiftTab(_ id: UUID, by delta: Int) -> Bool {
        guard let from = location(ofTab: id) else { return false }
        let target = from.tab + delta
        var tabs = state.workspaces[from.workspace].tabs
        guard tabs.indices.contains(target), tabs[target].isPinned == tabs[from.tab].isPinned else { return false }
        tabs.swapAt(from.tab, target)
        state.workspaces[from.workspace].tabs = tabs
        return true
    }

    func moveTabToEnd(_ id: UUID) {
        guard let from = location(ofTab: id) else { return }
        var tabs = state.workspaces[from.workspace].tabs
        var tab = tabs.remove(at: from.tab)
        tab.isPinned = false
        tabs.append(tab)
        state.workspaces[from.workspace].tabs = tabs
    }

    /// Moves a tab to another workspace. Its processes keep running and its folders stay
    /// as they were. Undoable.
    func moveTab(_ id: UUID, toWorkspace workspaceID: UUID) {
        guard let from = location(ofTab: id),
              let to = state.workspaces.firstIndex(where: { $0.id == workspaceID }),
              from.workspace != to else { return }
        undoable("Move Tab") {
            let tab = state.workspaces[from.workspace].tabs.remove(at: from.tab)
            let remaining = state.workspaces[from.workspace].tabs
            if state.workspaces[from.workspace].selectedTabID == id {
                state.workspaces[from.workspace].selectedTabID = remaining.isEmpty ? nil : remaining[min(from.tab, remaining.count - 1)].id
            }
            state.workspaces[to].tabs.append(tab)
            state.workspaces[to].selectedTabID = tab.id
            state.selectedWorkspaceID = workspaceID
        }
        focusSelectedPaneSoon()
    }

    func toggleBroadcast() {
        guard let location = selectedLocation else { return }
        state.workspaces[location.workspace].tabs[location.tab].isBroadcasting.toggle()
    }

    // MARK: - Panes

    /// Splits `paneID` (the focused pane when nil); the new pane gets focus. `before`
    /// puts the new pane on the left (or above) instead of the right (or below).
    /// `via` is for analytics: "menu" (the Pane menu and its shortcuts) or "right_click".
    func split(_ axis: SplitAxis, pane paneID: UUID? = nil, before: Bool = false, via: String = "menu") {
        guard let location = paneID.flatMap({ location(ofPane: $0) }) ?? selectedLocation else { return }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        let target = paneID ?? tab.focusedPaneID
        let source = tab.root.pane(target)
        // New panes start in the folder the split pane is in right now.
        let directory = registry.existingTerminal(target)?.currentDirectory
            ?? source?.workingDirectory
            ?? state.workspaces[location.workspace].path
        let pane = Pane(workingDirectory: directory, fontSize: source?.fontSize)
        state.workspaces[location.workspace].tabs[location.tab].root = before
            ? tab.root.inserting(pane, beside: target, axis: axis, before: true)
            : tab.root.splitting(target, axis: axis, with: pane)
        let direction = axis == .horizontal ? (before ? "left" : "right") : (before ? "up" : "down")
        Analytics.track("split_created", ["direction": direction, "source": via])
        state.workspaces[location.workspace].tabs[location.tab].focusedPaneID = pane.id
        state.workspaces[location.workspace].tabs[location.tab].zoomedPaneID = nil
        focusSelectedPaneSoon()
    }

    /// Ends what runs in a pane that closes: its session, or its web page.
    private func endPane(_ pane: Pane) {
        if pane.isTasksBoard {
            // Nothing runs in a board.
        } else if pane.isBrowser {
            BrowserRegistry.shared.close(pane.id)
        } else if pane.isSimulator {
            // The simulator keeps running: only this view of it goes.
            SimulatorRegistry.shared.close(pane.id)
        } else {
            registry.kill(pane.id)
        }
    }

    func closeFocusedPane() {
        guard let tab = selectedTab else { return }
        closePane(tab.focusedPaneID)
    }

    /// Closes a pane and ends its session; the tab closes with its last pane.
    func closePane(_ id: UUID) {
        guard let location = location(ofPane: id) else {
            registry.kill(id)
            return
        }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        guard let remaining = tab.root.removing(id) else {
            closeTab(tab.id)
            return
        }
        if let pane = tab.root.pane(id) { endPane(pane) }
        var updated = tab
        updated.root = remaining
        if updated.zoomedPaneID == id { updated.zoomedPaneID = nil }
        if updated.focusedPaneID == id {
            updated.focusedPaneID = tab.root.neighbor(of: id, toward: .left)
                ?? tab.root.neighbor(of: id, toward: .up)
                ?? remaining.visiblePanes.first?.id ?? remaining.panes.first?.id ?? id
        }
        state.workspaces[location.workspace].tabs[location.tab] = updated
        // Closing the last shown pane brings a hidden one back.
        if tab.root.pane(id)?.hidden == true || updated.root.isAllHidden { syncHiddenPanes() }
        focusSelectedPaneSoon()
    }

    func focusPane(_ direction: FocusDirection) {
        guard let location = selectedLocation else { return }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        guard tab.zoomedPaneID == nil, let next = tab.root.neighbor(of: tab.focusedPaneID, toward: direction) else { return }
        state.workspaces[location.workspace].tabs[location.tab].focusedPaneID = next
        focusSelectedPaneSoon()
    }

    func resizePane(_ direction: FocusDirection) {
        guard let location = selectedLocation else { return }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        state.workspaces[location.workspace].tabs[location.tab].root = tab.root.resizing(tab.focusedPaneID, toward: direction, by: 0.05)
    }

    func setRatio(_ ratio: Double, forSplit splitID: UUID) {
        guard let location = selectedLocation else { return }
        let root = state.workspaces[location.workspace].tabs[location.tab].root
        state.workspaces[location.workspace].tabs[location.tab].root = root.settingRatio(ratio, forSplit: splitID)
    }

    /// Fills the tab with the focused pane, or restores the layout.
    /// Zooms `paneID` (the focused pane when nil), or restores the layout.
    func toggleZoom(pane paneID: UUID? = nil) {
        // ⌘⇧↩ in the Code panel (or with it zoomed) zooms the panel.
        if paneID == nil, isReviewPanelOpen, isReviewPanelFocused || isReviewPanelZoomed {
            toggleReviewZoom()
            return
        }
        guard let location = paneID.flatMap({ location(ofPane: $0) }) ?? selectedLocation else { return }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        guard tab.root.panes.count > 1 || tab.zoomedPaneID != nil else { return }
        let target = paneID ?? tab.focusedPaneID
        state.workspaces[location.workspace].tabs[location.tab].zoomedPaneID = tab.zoomedPaneID == nil ? target : nil
        state.workspaces[location.workspace].tabs[location.tab].focusedPaneID = target
        focusSelectedPaneSoon()
    }

    /// Moves a pane out into a tab of its own. The process keeps running. Undoable.
    func movePaneToNewTab(_ paneID: UUID) {
        guard let from = location(ofPane: paneID) else { return }
        let tab = state.workspaces[from.workspace].tabs[from.tab]
        guard let pane = tab.root.pane(paneID), let remaining = tab.root.removing(paneID) else { return }
        undoable("Move Pane to New Tab") {
            var source = tab
            source.root = remaining
            if source.focusedPaneID == paneID { source.focusedPaneID = remaining.panes.first?.id ?? paneID }
            if source.zoomedPaneID == paneID { source.zoomedPaneID = nil }
            state.workspaces[from.workspace].tabs[from.tab] = source
            let newTab = TerminalTab(pane: pane)
            state.workspaces[from.workspace].tabs.insert(newTab, at: from.tab + 1)
            state.workspaces[from.workspace].selectedTabID = newTab.id
        }
        focusSelectedPaneSoon()
    }

    /// Moves a pane next to another pane of the same tab, or swaps the two (`edge` nil).
    /// Undoable.
    func movePane(_ paneID: UUID, onto targetID: UUID, edge: FocusDirection?) {
        guard paneID != targetID, let location = location(ofPane: paneID) else { return }
        var tab = state.workspaces[location.workspace].tabs[location.tab]
        guard tab.root.contains(targetID), let pane = tab.root.pane(paneID) else { return }
        undoable("Move Pane") {
            if let edge {
                guard let remaining = tab.root.removing(paneID) else { return }
                let axis: SplitAxis = edge == .left || edge == .right ? .horizontal : .vertical
                tab.root = remaining.inserting(pane, beside: targetID, axis: axis, before: edge == .left || edge == .up)
            } else {
                tab.root = tab.root.swapping(paneID, targetID)
            }
            tab.focusedPaneID = paneID
            tab.zoomedPaneID = nil
            state.workspaces[location.workspace].tabs[location.tab] = tab
        }
        focusSelectedPaneSoon()
    }

    /// Moves a pane into another tab as a new split on the right. Undoable.
    func movePane(_ paneID: UUID, toTab targetTabID: UUID) {
        guard let from = location(ofPane: paneID), location(ofTab: targetTabID) != nil else { return }
        let sourceTab = state.workspaces[from.workspace].tabs[from.tab]
        guard sourceTab.id != targetTabID, let pane = sourceTab.root.pane(paneID) else { return }
        undoable("Move Pane") {
            if let remaining = sourceTab.root.removing(paneID) {
                var source = sourceTab
                source.root = remaining
                if source.focusedPaneID == paneID { source.focusedPaneID = remaining.panes.first?.id ?? paneID }
                if source.zoomedPaneID == paneID { source.zoomedPaneID = nil }
                state.workspaces[from.workspace].tabs[from.tab] = source
            } else {
                // The pane was the tab's only one, so the tab goes away with it.
                state.workspaces[from.workspace].tabs.remove(at: from.tab)
            }
            guard let target = location(ofTab: targetTabID) else { return }
            var tab = state.workspaces[target.workspace].tabs[target.tab]
            tab.root = tab.root.splitting(tab.focusedPaneID, axis: .horizontal, with: pane)
            tab.focusedPaneID = paneID
            tab.zoomedPaneID = nil
            state.workspaces[target.workspace].tabs[target.tab] = tab
            state.workspaces[target.workspace].selectedTabID = targetTabID
            state.selectedWorkspaceID = state.workspaces[target.workspace].id
            if state.workspaces[from.workspace].selectedTabID == sourceTab.id,
               !state.workspaces[from.workspace].tabs.contains(where: { $0.id == sourceTab.id }) {
                state.workspaces[from.workspace].selectedTabID = state.workspaces[from.workspace].tabs.first?.id
            }
        }
        focusSelectedPaneSoon()
    }

    func paneFocused(_ id: UUID) {
        recordVisit(id)
        guard let location = location(ofPane: id) else { return }
        guard state.workspaces[location.workspace].tabs[location.tab].focusedPaneID != id else { return }
        state.workspaces[location.workspace].tabs[location.tab].focusedPaneID = id
    }

    func updatePane(_ id: UUID, _ update: (inout Pane) -> Void) {
        guard let location = location(ofPane: id) else { return }
        let root = state.workspaces[location.workspace].tabs[location.tab].root
        state.workspaces[location.workspace].tabs[location.tab].root = root.updatingPane(id, update)
    }

    private func paneDirectoryChanged(_ id: UUID, _ path: String) {
        updatePane(id) { $0.workingDirectory = path }
        // The header shows the new folder's branch now, not at the next poll.
        guard folderBranches[path] == nil else { return }
        Task { @MainActor [weak self] in
            let branch = await Task.detached(priority: .userInitiated) { GitInfo.branch(at: path) ?? "" }.value
            self?.folderBranches[path] = branch
        }
    }

    /// The branch of the folder a pane is in (a pane can `cd` into another repo or a
    /// worktree); the workspace's until that folder has been read.
    func branch(forPane id: UUID, in workspace: Workspace) -> String? {
        guard let folder = registry.existingTerminal(id)?.currentDirectory,
              let branch = folderBranches[folder] else { return branches[workspace.id] }
        return branch.isEmpty ? nil : branch
    }

    private func paneExited(_ id: UUID, status: Int32) {
        // A clean exit closes the pane, like closing a shell with `exit`. After a failure
        // the pane stays so the output can be read; ⌘W closes it.
        if status == 0 { closePane(id) }
    }

    /// Gives keyboard focus to the selected tab's focused pane once the view updated.
    func focusSelectedPaneSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(30))
            // A double-click selects (each click) and then renames: the focus asked for by
            // the selecting must not land after the name field opened, or it closes it.
            guard !self.isEditingName else { return }
            if let tab = self.selectedTab, tab.root.pane(tab.focusedPaneID)?.isBrowser == true {
                BrowserRegistry.shared.existing(tab.focusedPaneID)?.focus()
                return
            }
            if let tab = self.selectedTab, tab.root.pane(tab.focusedPaneID)?.isTasksBoard == true { return }
            if let tab = self.selectedTab, tab.root.pane(tab.focusedPaneID)?.isSimulator == true {
                SimulatorRegistry.shared.existing(tab.focusedPaneID)?.focus()
                return
            }
            self.focusedTerminal?.focus()
        }
    }

    /// A tab or workspace name is being edited in place; the terminal doesn't take focus.
    @ObservationIgnored var isEditingName = false

    private func syncBroadcastGroups() {
        let groups = state.workspaces.flatMap(\.tabs)
            .filter { $0.isBroadcasting && $0.root.panes.count > 1 }
            .map { $0.root.panes.map(\.id) }
        ServerClient.shared.setBroadcastGroups(groups)
    }

    // MARK: - Undo

    /// Runs a change and registers its undo (⌘Z right after a move).
    private func undoable(_ name: String, _ change: () -> Void) {
        let before = state
        change()
        guard state != before else { return }
        registerUndo(name, restoring: before)
    }

    private func registerUndo(_ name: String, restoring snapshot: AppState) {
        guard let undoManager else { return }
        let current = state
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.state = snapshot
                model.registerUndo(name, restoring: current)
                model.focusSelectedPaneSoon()
            }
        }
        undoManager.setActionName(name)
    }

    // MARK: - Git

    private func startBranchPolling() {
        branchTask?.cancel()
        branchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let folders = self.state.workspaces.map { ($0.id, $0.path) }
                let paneFolders = Set(self.registry.terminals.values.compactMap(\.currentDirectory))
                let (result, byFolder) = await Task.detached(priority: .utility) {
                    let byWorkspace = Dictionary(uniqueKeysWithValues: folders.compactMap { id, path in
                        GitInfo.branch(at: path).map { (id, $0) }
                    })
                    let byFolder = Dictionary(uniqueKeysWithValues: paneFolders.map { ($0, GitInfo.branch(at: $0) ?? "") })
                    return (byWorkspace, byFolder)
                }.value
                if result != self.branches { self.branches = result }
                if byFolder != self.folderBranches { self.folderBranches = byFolder }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func refreshBranch(for workspace: Workspace) {
        branches[workspace.id] = GitInfo.branch(at: workspace.path)
    }
}

/// A rename the user started, shown as an alert with a text field.
enum RenameRequest: Identifiable, Equatable {
    case workspace(UUID, String)
    case group(UUID, String)

    var id: UUID {
        switch self {
        case .workspace(let id, _), .group(let id, _): id
        }
    }
}

/// Owner of the settings sheet.
enum SettingsTarget: Identifiable {
    case workspace(UUID)
    case group(UUID)

    var id: UUID {
        switch self {
        case .workspace(let id), .group(let id): id
        }
    }
}

private extension PaneNode {
    /// Copies each pane's live directory into the layout before it is archived or duplicated.
    func panesUpdatedWithCurrentDirectories(_ registry: TerminalRegistry) -> PaneNode {
        var node = self
        for pane in panes {
            if let directory = registry.existingTerminal(pane.id)?.currentDirectory {
                node = node.updatingPane(pane.id) { $0.workingDirectory = directory }
            }
        }
        return node
    }
}
