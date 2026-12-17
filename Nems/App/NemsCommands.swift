import SwiftUI
import NemsProtocol

/// Menu bar commands and the default shortcuts from the spec.
struct NemsCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if Updater.shared.isEnabled {
                Button("Check for Updates…") { Updater.shared.checkForUpdates() }
            }
        }

        CommandGroup(before: .help) {
            Button("Welcome to Nems") { model.isShowingWelcome = true }
        }

        CommandGroup(after: .appSettings) {
            Toggle("Do Not Disturb", isOn: Binding(
                get: { AppPreferences.shared.doNotDisturb },
                set: { AppPreferences.shared.doNotDisturb = $0 }
            ))
            .keyboardShortcut("d", modifiers: [.command, .option, .shift])
        }

        CommandGroup(after: .appTermination) {
            Button("Quit and Stop All Sessions…") { AppLifecycle.confirmQuitAndStopSessions() }
                .keyboardShortcut("q", modifiers: [.command, .option])
        }

        CommandGroup(replacing: .newItem) {
            Button("New Tab") { model.newTab() }
                .keyboardShortcut("t")
            Button("New Workspace") { model.newWorkspace(rename: true) }
                .keyboardShortcut("o")
            Button("New Group") { model.newGroup() }
            Button("New Browser Tab") { model.openBrowserTab(url: nil) }
                .keyboardShortcut("b", modifiers: [.command, .shift])
            Button("New iOS & iPadOS Simulator Tab") { model.openSimulator(asTab: true) }
            Button("New Task") { model.newTaskInCurrentProject() }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Divider()
            Button("Reopen Closed Tab") { model.reopenClosedTab() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!model.canReopenClosedTab)
        }

        CommandGroup(replacing: .saveItem) {
            Button("Close Pane") { model.closeFocusedPane() }
                .keyboardShortcut("w")
                .disabled(model.selectedTab == nil)
            Button("Close Tab") {
                if let tab = model.selectedTab { model.closeTab(tab.id) }
            }
            .keyboardShortcut("w", modifiers: [.command, .option])
            .disabled(model.selectedTab == nil)
        }

        CommandGroup(replacing: .importExport) {
            Button("Export Tasks…") {
                let tasks = TasksModel.shared
                let board = model.selectedTab.flatMap { $0.root.pane($0.focusedPaneID)?.tasksBoard?.projectID }
                tasks.exportRequest = TasksModel.ExportRequest(projectID: board ?? tasks.project(forWorkspace: model.selectedWorkspace?.id)?.id)
            }
            Button("Import Tasks…") { TasksModel.shared.chooseImport() }
        }

        CommandGroup(after: .textEditing) {
            Divider()
            Button("Find…") { model.startFind() }
                .keyboardShortcut("f")
            Button("Clear Screen") { model.focusedTerminal?.perform("clear_screen") }
                .keyboardShortcut("k")
        }

        CommandGroup(after: .sidebar) {
            Button(model.isNotePanelOpen ? "Hide Notes" : "Show Notes") { model.toggleNotePanel() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button(model.isReviewPanelOpen ? "Hide Code" : "Show Code") { model.toggleReviewPanel() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button(model.isTasksPanelOpen ? "Hide Tasks" : "Show Tasks") { model.toggleTasksPanel() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            Button("Tasks Board") { model.openTasksBoard() }
                .keyboardShortcut("t", modifiers: [.command, .option])
            NotesArchiveMenuItem()
            ScheduledTasksMenuItem()
            FindEverywhereMenuItem()
        }

        CommandMenu("Pane") {
            Button("Split Right") { model.split(.horizontal) }
                .keyboardShortcut("d")
            // ⌃⌥⌘ and an arrow for the other sides: ⌥⌘D is the system's Dock shortcut,
            // ⌥⌘ arrows move the focus and ⌃⌘ arrows resize.
            Button("Split Left") { model.split(.horizontal, before: true) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option, .control])
            Button("Split Down") { model.split(.vertical) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Split Up") { model.split(.vertical, before: true) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option, .control])
            Button("Open Browser Pane") { model.openBrowserPane(url: nil) }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(model.selectedTab == nil)
            Button("Open iOS & iPadOS Simulator Pane") { model.openSimulator(asTab: false) }
                .disabled(model.selectedTab == nil)
            Button("Reload Page") { model.focusedBrowser?.reload() }
                .keyboardShortcut("r")
                .disabled(model.focusedBrowser == nil)
            Button(model.isReviewPanelZoomed ? "Restore Layout" : "Zoom Pane") { model.toggleZoom() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
            // Pressed again, brings the pane back.
            Button("Hide Pane") { model.toggleHidePane() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(model.selectedTab.map { $0.root.panes.count < 2 } ?? true)
            if let pane = model.selectedTab?.focusedPaneID {
                Button(model.scheduleMenuTitle(forPane: pane)) { model.scheduleFromPane(pane) }
                    .disabled(model.paneContext(pane)?.pane.isTerminal != true)
            }
            Divider()
            Menu("Focus") {
                Button("Left") { model.focusPane(.left) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("Right") { model.focusPane(.right) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("Up") { model.focusPane(.up) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Down") { model.focusPane(.down) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            }
            Menu("Resize") {
                Button("Wider Left") { model.resizePane(.left) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
                Button("Wider Right") { model.resizePane(.right) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
                Button("Taller Up") { model.resizePane(.up) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .control])
                Button("Taller Down") { model.resizePane(.down) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .control])
            }
            Divider()
            Button(model.selectedTab?.isBroadcasting == true ? "Stop Broadcasting Input" : "Broadcast Input to All Panes") {
                model.toggleBroadcast()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            Button("Move Pane to New Tab") {
                if let tab = model.selectedTab { model.movePaneToNewTab(tab.focusedPaneID) }
            }
            Divider()
            // Also the mouse's back and forward buttons. Mouse drivers such as Logitech's
            // send ⌘[ and ⌘] for them, the browser shortcuts.
            Button("Back to Previous Pane") { model.goBack() }
                .keyboardShortcut("[", modifiers: .command)
            Button("Forward to Next Pane") { model.goForward() }
                .keyboardShortcut("]", modifiers: .command)
        }

        CommandMenu("Tab") {
            Button("Previous Tab") { model.selectAdjacentTab(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Next Tab") { model.selectAdjacentTab(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Divider()
            ForEach(1...9, id: \.self) { number in
                Button("Tab \(number)") { model.selectTab(at: number - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(number)")))
            }
            Divider()
            Button("Duplicate Tab") {
                if let tab = model.selectedTab { model.duplicateTab(tab.id) }
            }
            Button(model.selectedTab?.isPinned == true ? "Unpin Tab" : "Pin Tab") {
                if let tab = model.selectedTab { model.togglePin(tab.id) }
            }
            Divider()
            Button("Close Other Tabs") {
                if let tab = model.selectedTab { model.closeOtherTabs(tab.id) }
            }
            .disabled(model.selectedTab.map { !model.hasOtherClosableTabs($0.id) } ?? true)
            Button("Close All Tabs") {
                if let workspace = model.selectedWorkspace { model.closeAllTabs(inWorkspace: workspace.id) }
            }
            .disabled(model.selectedTab == nil)
        }

        CommandMenu("Workspace") {
            Button("Previous Workspace") { model.selectAdjacentWorkspace(-1) }
                .keyboardShortcut("[", modifiers: [.command, .option])
            Button("Next Workspace") { model.selectAdjacentWorkspace(1) }
                .keyboardShortcut("]", modifiers: [.command, .option])
            Divider()
            // In the sidebar's order, as numbered while ⌘ is held.
            ForEach(Array(model.sidebarWorkspaces.prefix(9).enumerated()), id: \.element.id) { index, workspace in
                Button(workspace.name) { model.selectWorkspace(at: index) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .option])
            }
            Divider()
            Button("New Workspace") { model.newWorkspace(rename: true) }
        }
    }
}

/// Opens Find Everywhere.
private struct FindEverywhereMenuItem: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Find Everywhere…") {
            let find = FindEverywhere.shared
            find.isPresented ? find.dismiss() : find.present()
        }
            .keyboardShortcut("f", modifiers: [.command, .shift])
    }
}

/// Shows the Scheduled page in the main window.
private struct ScheduledTasksMenuItem: View {
    var body: some View {
        Button("Scheduled Tasks") { ScheduledTasks.shared.show() }
    }
}

/// Opens the Notes Archive window (needs the environment's window opener).
private struct NotesArchiveMenuItem: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Notes Archive") { openWindow(id: "notes-archive") }
            .keyboardShortcut("n", modifiers: [.command, .option, .shift])
    }
}
