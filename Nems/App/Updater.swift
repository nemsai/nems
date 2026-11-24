import AppKit
import Observation
import Sparkle

/// Automatic updates through Sparkle.
///
/// Sparkle checks the appcast (`NEMS_UPDATE_FEED_URL`) in the background and downloads a
/// new version by itself. Once it's ready, the status bar says so; clicking that installs
/// it and relaunches Nems. Sessions keep running in the background server meanwhile, as on
/// any quit. If nobody clicks, the update installs the next time Nems quits.
///
/// Off in builds without a feed and public key (the public repository), and in Debug
/// builds unless `defaults write <bundle id> NemsUpdatesInDebug -bool YES`.
@MainActor @Observable
final class Updater: NSObject {
    static let shared = Updater()

    /// Whether this build updates itself at all.
    private(set) var isEnabled = false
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

    /// The status bar note: installs the downloaded update and relaunches.
    func installAndRelaunch() {
        installNow?()
    }

    fileprivate func updateIsReady(version: String, install: @escaping () -> Void) {
        readyVersion = version
        installNow = install
    }
}

extension Updater: SPUUpdaterDelegate {
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        BuildConfig.updateFeedURL?.absoluteString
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
