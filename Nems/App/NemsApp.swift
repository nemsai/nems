import SwiftUI
import NemsServer
import NemsPowerHelper

/// The same executable is both the app and the background server (`--server`).
@main
enum Entry {
    static func main() {
        // A peer hanging up on a socket is reported as EPIPE, never as a crash.
        signal(SIGPIPE, SIG_IGN)
        // `nems …` on the PATH of every session: the tool agents use to control agents.
        if let index = CommandLine.arguments.firstIndex(of: "--cli") {
            NemsCLIMain.run(Array(CommandLine.arguments[(index + 1)...]))
        }
        if CommandLine.arguments.contains("--server") {
            NemsServerMain.run()
        }
        // Started by launchd as root for lid-closed keep-awake (see NemsPowerHelper).
        if CommandLine.arguments.contains("--power-helper") {
            PowerHelperMain.run()
        }
        NemsApp.main()
    }
}

struct NemsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model = AppModel.shared

    var body: some Scene {
        Window("Nems", id: "main") {
            MainWindowView()
                .environment(model)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands {
            NemsCommands(model: model)
        }

        Settings {
            SettingsView()
                .environment(model)
        }

        // Notes of closed tabs.
        // Keep awake › For a While › Until a Date and Time…
        Window("Keep Awake Until", id: KeepAwakeUntilView.windowID) {
            KeepAwakeUntilView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)

        // Settings › iPhone & iPad › Activity › Open in Window.
        Window("iPhone & iPad Activity", id: RemoteActivityWindow.id) {
            RemoteActivityWindow()
        }
        .defaultSize(width: 640, height: 520)

        Window("Notes Archive", id: "notes-archive") {
            NotesArchiveView()
                .environment(model)
        }
        .defaultSize(width: 880, height: 560)

        // Mascot state and agent counts in the menu bar.
        MenuBarExtra(isInserted: Binding(
            get: { AppPreferences.shared.showsMenuBarItem },
            set: { AppPreferences.shared.showsMenuBarItem = $0 }
        )) {
            MenuBarMenu()
                .environment(model)
        } label: {
            MenuBarLabel()
                .environment(model)
        }
        // A panel, not a menu: agents are listed as two-line rows with their state.
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        // Development builds pile up in many folders under one bundle id, and macOS may
        // take notification icons from a copy without them: point it at this one.
        LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
        #endif
        #if DEBUG
        PerfProbe.launchStarted()
        #endif
        AppearanceStore.shared.apply()
        // Ready before Settings → Appearance is first opened.
        MonospacedFonts.shared.load()
        Analytics.start()
        Analytics.watchStartup()
        AppModel.shared.start()
        Updater.shared.start()
        AccountController.shared.start()
        AppModel.shared.trackLaunch()
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.saveNow()
        // Normal sleep comes back when Nems quits.
        KeepAwakeController.shared.stop()
    }

    /// Closing the window keeps the app (and the sessions) around.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

enum AppLifecycle {
    /// Ends every session by stopping the server, then quits.
    static func confirmQuitAndStopSessions() {
        let alert = NSAlert()
        alert.messageText = "Quit and stop all sessions?"
        alert.informativeText = "Every shell and command running in Nems will be ended. Your workspaces and tabs are kept."
        alert.addButton(withTitle: "Stop Sessions and Quit")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        quitAndStopServer()
    }

    /// Stops the server (ending every session) and quits, without asking.
    static func quitAndStopServer() {
        if let pid = TerminalRegistry.shared.serverPID {
            kill(pid, SIGTERM)
        }
        NSApp.terminate(nil)
    }
}
