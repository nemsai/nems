import AppKit
import Observation
import Sparkle

/// Automatic updates through Sparkle.
///
/// Sparkle checks the appcast (`NEMS_UPDATE_FEED_URL`) in the background and downloads a
/// new version by itself. The status bar says when one is found (a click shows Sparkle's
/// window, with the download's progress), and again once it's ready; clicking that installs
/// it, stops the background server, and relaunches Nems, which starts the new version's
/// server and restarts the panes' commands. If nobody clicks, the update installs the next
/// time Nems quits, and the old server keeps the sessions running.
///
/// Off in builds without a feed and public key (the public repository), and in Debug
/// builds unless `defaults write <bundle id> NemsUpdatesInDebug -bool YES`.
@MainActor @Observable
final class Updater: NSObject {
    static let shared = Updater()

    /// Whether this build updates itself at all.
    private(set) var isEnabled = false
    /// A newer version Sparkle found, before it's downloaded and ready.
    private(set) var availableVersion: String?
    /// The downloaded version waiting to be installed.
    private(set) var readyVersion: String?

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var installNow: (() -> Void)?

    override private init() {}

    func start() {
        guard controller == nil, BuildConfig.isUpdatingEnabled else { return }
        #if DEBUG
        guard UserDefaults.standard.bool(forKey: "NemsUpdatesInDebug") else { return }
        #endif
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        do {
            try controller.updater.start()
            self.controller = controller
            isEnabled = true
        } catch {
            NSLog("Nems: automatic updates are off: \(error.localizedDescription)")
        }
    }

    /// App menu › Check for Updates…, with Sparkle's own windows.
    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    /// The status bar note: installs the downloaded update and relaunches, with a new
    /// server too: the old one would keep running the previous version's code.
    func installAndRelaunch() {
        guard let installNow else { return }
        if let pid = TerminalRegistry.shared.serverPID {
            kill(pid, SIGTERM)
        }
        installNow()
    }

    fileprivate func updateFound(version: String?) {
        availableVersion = version
    }

    fileprivate func updateIsReady(version: String, install: @escaping () -> Void) {
        availableVersion = nil
        readyVersion = version
        installNow = install
    }
}

extension Updater: SPUUpdaterDelegate {
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        BuildConfig.updateFeedURL?.absoluteString
    }

    /// Found, before it downloads: the status bar says one is coming. Sparkle calls its
    /// delegate on the main thread.
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        MainActor.assumeIsolated { updateFound(version: version) }
    }

    /// A later check found nothing newer (say, the update was pulled): no note.
    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { updateFound(version: nil) }
    }

    /// Downloaded and ready: Nems shows the note instead of Sparkle's window. Sparkle
    /// calls its delegate on the main thread.
    nonisolated func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        let version = item.displayVersionString
        nonisolated(unsafe) let install = immediateInstallHandler
        MainActor.assumeIsolated {
            updateIsReady(version: version, install: install)
        }
        return true
    }
}
