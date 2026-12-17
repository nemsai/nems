import SwiftUI

/// The two-column main window: sidebar, then tab bar, panes and status bar.
struct MainWindowView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openWindow) private var openWindow
    @State private var dragStartWidth: Double?
    @State private var renameText = ""
    @State private var trafficLights = TrafficLightsLayout()

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            SidebarView(trafficLights: trafficLights)
                .frame(width: model.state.sidebarWidth)
            sidebarDivider
            mainColumn
        }
        .background(Theme.windowBackground.opacity(Theme.surfaceOpacity))
        .background {
            if AppearanceStore.shared.blursBackground && Theme.surfaceOpacity < 1 {
                WindowBlur()
            }
        }
        .background(WindowOpacityConfigurator(isOpaque: Theme.surfaceOpacity >= 1))
        .background(TrafficLightsReader(layout: $trafficLights))
        .ignoresSafeArea()
        .frame(minWidth: 820, minHeight: 480)
        .onAppear { model.undoManager = undoManager }
        .onChange(of: undoManager) { _, manager in model.undoManager = manager }
        // A new or reopened tab (⌘T, a link, a restored session) takes over from Scheduled.
        .onChange(of: model.selectedTab?.id) { ScheduledTasks.shared.isShown = false }
        .sheet(item: $model.settingsTarget) { target in
            SharedSettingsSheet(target: target)
        }
        // ⌘⇧F: the search panel, over everything else in the window.
        .overlay {
            FindPanelOverlay()
                .animation(.easeOut(duration: 0.15), value: FindEverywhere.shared.isPresented)
        }
        .sheet(item: $model.restoreOffer) { offer in
            RestoreSheet(offer: offer)
        }
        .sheet(isPresented: $model.isShowingWelcome) {
            WelcomeFlowView()
        }
        .modifier(TasksSheets())
        // The tour at first launch, once nothing else asks for the window.
        .onAppear { showWelcomeIfNew() }
        .onChange(of: model.restoreOffer == nil) { showWelcomeIfNew() }
        .alert(renameTitle, isPresented: Binding(
            get: { model.renameRequest != nil },
            set: { if !$0 { model.renameRequest = nil } }
        )) {
            TextField("Name", text: $renameText)
            Button("Rename") { commitRename() }
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { model.renameRequest = nil }
        }
        .onChange(of: model.renameRequest) { _, request in
            switch request {
            case .workspace(_, let name)?, .group(_, let name)?: renameText = name
            case nil: break
            }
        }
    }

    private var mainColumn: some View {
        VStack(spacing: 0) {
            if ScheduledTasks.shared.isShown {
                ScheduledPage()
            } else if let workspace = model.selectedWorkspace {
                TabBarView(workspace: workspace)
                if let tab = model.selectedTab {
                    PaneLayoutView(workspace: workspace, tab: tab)
                        // Fresh identity per tab keeps each tab's layout state separate.
                        .id(tab.id)
                } else {
                    EmptyTabState()
                }
            } else {
                WelcomeView()
            }
            StatusBarView()
                .overlay(alignment: .top) {
                    if let notice = model.closedTabsNotice {
                        ClosedTabsNoticeView(notice: notice)
                            .alignmentGuide(.top) { $0[.bottom] + 10 }
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .animation(.easeOut(duration: 0.18), value: model.closedTabsNotice)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.windowBackground.opacity(Theme.surfaceOpacity))
    }

    private var sidebarDivider: some View {
        Theme.border
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                let start = dragStartWidth ?? model.state.sidebarWidth
                                if dragStartWidth == nil { TerminalResizeHold.begin() }
                                dragStartWidth = start
                                model.state.sidebarWidth = min(max(start + value.translation.width, 220), 420)
                            }
                            .onEnded { _ in
                                dragStartWidth = nil
                                TerminalResizeHold.end()
                            }
                    )
            }
    }

    private func showWelcomeIfNew() {
        guard !UserDefaults.standard.bool(forKey: WelcomeFlowView.completedKey),
              model.restoreOffer == nil, model.settingsTarget == nil, !model.isShowingWelcome else { return }
        model.isShowingWelcome = true
    }

    private var renameTitle: String {
        switch model.renameRequest {
        case .group?: "Rename Group"
        default: "Rename Workspace"
        }
    }

    private func commitRename() {
        switch model.renameRequest {
        case .workspace(let id, _)?: model.renameWorkspace(id, to: renameText)
        case .group(let id, _)?: model.renameGroup(id, to: renameText)
        case nil: break
        }
        model.renameRequest = nil
    }
}

/// Shown before any workspace exists.
private struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            MascotView(size: 72)
            Text("Welcome to Nems")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text("Add a workspace to start. Each workspace has its own tabs.")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button("Add Workspace") { model.newWorkspace(rename: true) }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.large)
            Text("or drop a folder on the sidebar")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown when a workspace has no open tabs: the mascot, asleep, since nothing runs.
private struct EmptyTabState: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            MascotView(size: 72, mood: .asleep)
                // Slow breathing; still with Reduce Motion.
                .phaseAnimator(reduceMotion ? [false] : [false, true]) { mascot, inhaled in
                    mascot
                        .scaleEffect(inhaled ? 1.04 : 1, anchor: .bottom)
                        .offset(y: inhaled ? -1.5 : 0)
                } animation: { _ in
                    .easeInOut(duration: 1.8)
                }
                .padding(.bottom, 6)
            Text("No open tabs")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text("Open a tab to start a shell in this workspace.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
            HStack(spacing: 8) {
                Button("New Tab") { model.newTab() }
                    .keyboardShortcut("t", modifiers: .command)
                if model.canReopenClosedTab {
                    Button("Reopen Closed Tab") { model.reopenClosedTab() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Bottom bar: pane and agent counts, and the app's state.
struct StatusBarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let agents = model.agentSummary
        HStack(spacing: 16) {
            Text(sessionsLabel)
            if agents.total > 0 {
                Text(agents.total == 1 ? "1 agent" : "\(agents.total) agents")
            }
            if agents.needsYou > 0 {
                Text("\(agents.needsYou) needs you")
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.alertText)
            }
            Spacer()
            if !model.restartPhases.isEmpty {
                let total = max(model.restartRoundTotal, model.restartPhases.count)
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Restarting commands · \(total - model.restartPhases.count + 1) of \(total)")
                        .monospacedDigit()
                }
                .help("Commands come back one after another, so they don't all start at once")
            }
            if KeepAwakeController.shared.mode != .off {
                Text("Awake: \(KeepAwakeController.shared.summary)")
                    .help(KeepAwakeController.shared.lidClosedBlocker.map { "Lid closed mode is paused: \($0)" } ?? "Nems keeps the Mac awake")
            }
            if Updater.shared.readyVersion == nil, let version = Updater.shared.availableVersion {
                // Found and downloading in the background; the click shows Sparkle's window.
                Button {
                    Updater.shared.checkForUpdates()
                } label: {
                    Label("Nems \(version) is available", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .help("Downloading in the background. Once it's ready, a click here restarts Nems to update.")
            }
            if let version = Updater.shared.readyVersion {
                Button {
                    Updater.shared.installAndRelaunch()
                } label: {
                    Label("Nems \(version) is ready — Restart to Update", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .help("Installs the update and reopens Nems with a new background server. Running commands are stopped, then restarted in their panes.")
            }
            if model.registry.isServerOutdated {
                Button("Server is from an older build — restart sessions to update") {
                    Analytics.track("server_restarted", ["reason": "outdated"])
                    AppLifecycle.confirmQuitAndStopSessions()
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.alertText)
                .help("The background server was started by an earlier version of Nems. Agent status needs the new one.")
            }
            #if DEBUG
            // Development shortcut: a fresh server on the next run, no questions asked.
            Button {
                AppLifecycle.quitAndStopServer()
            } label: {
                Label("Quit + Server", systemImage: "power")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.alertText)
            .help("Debug builds only: stop the background server (ending all sessions) and quit Nems.")
            #endif
            HStack(spacing: 5) {
                Circle()
                    .fill(model.registry.isConnected ? Theme.done : Theme.alert)
                    .frame(width: 6, height: 6)
                Text(model.registry.isConnected ? "Sessions run in the background" : "Starting server…")
            }
            .help("Quitting Nems leaves sessions running. Use Quit and Stop All Sessions (⌥⌘Q) to end them.")
        }
        .font(.system(size: 11.5))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(Theme.chromeBackground.opacity(Theme.surfaceOpacity))
        .overlay(alignment: .top) { Theme.border.frame(height: 1) }
    }

    private var sessionsLabel: String {
        let panes = model.state.workspaces.flatMap(\.tabs).reduce(0) { $0 + $1.root.panes.count }
        let hidden = model.hiddenPaneCount
        return (panes == 1 ? "1 pane" : "\(panes) panes") + (hidden > 0 ? " · \(hidden) hidden" : "")
    }
}
