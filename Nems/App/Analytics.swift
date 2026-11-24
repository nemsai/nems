import AppKit
import Aptabase
import NemsRemote

/// Anonymous usage analytics, sent to the Aptabase server in the build settings
/// (NEMS_ANALYTICS_URL, NEMS_ANALYTICS_APP_KEY).
///
/// What is sent is what happened and rough sizes, never what was in it: no terminal
/// output, commands, paths, URLs, names, messages or ids. Counts go in ranges. Aptabase
/// itself keeps no user id; each event carries the app version, macOS version, locale
/// and a session that resets. Nothing is sent when the build has no server or key (as
/// built from the public repository), from test copies (NEMS_DATA_DIR), or when the
/// user turns "Share anonymous usage data" off in Settings.
@MainActor
enum Analytics {
    private static var isStarted = false
    private static var activeObserver: NSObjectProtocol?

    private enum Keys {
        static let lastDailyDay = "analytics.lastDailyDay"
        static let lastVersion = "analytics.lastVersion"
    }

    static func start() {
        guard !isStarted,
              ProcessInfo.processInfo.environment["NEMS_DATA_DIR"] == nil,
              let url = BuildConfig.analyticsURL,
              let key = BuildConfig.analyticsAppKey else { return }
        Aptabase.shared.initialize(appKey: key, with: InitOptions(host: url.absoluteString))
        isStarted = true
        trackUpdate()
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { trackDailyActive() }
        }
    }

    /// Sends `event` unless analytics are off. Property values are plain strings,
    /// numbers and flags; callers pass ranges (`bucket`), not raw counts or text.
    static func track(_ event: String, _ properties: [String: any Value] = [:]) {
        guard isStarted, AppPreferences.shared.sharesUsageData else { return }
        Aptabase.shared.trackEvent(event, with: properties)
    }

    // MARK: - Once per launch, day and version

    /// The app opened, with how big the setup is.
    static func trackLaunch(workspaces: Int, tabs: Int, rebootedSinceLastRun: Bool) {
        track("app_launched", [
            "workspaces": bucket(workspaces),
            "tabs": bucket(tabs),
            "restored_after_reboot": rebootedSinceLastRun,
        ])
        trackDailyActive()
    }

    /// Once a calendar day, at launch or when the app is next used.
    static func trackDailyActive() {
        let day = Self.day.string(from: Date())
        guard isStarted, UserDefaults.standard.string(forKey: Keys.lastDailyDay) != day else { return }
        UserDefaults.standard.set(day, forKey: Keys.lastDailyDay)
        let model = AppModel.shared
        let plan: String = switch AccountController.shared.plan?.state {
        case .active?: "pro"
        case .trial?: "trial"
        default: "free"
        }
        track("daily_active", [
            "agents": bucket(model.agentSummary.total),
            "remote_enabled": RemoteAccessController.shared.isEnabled,
            "plan": plan,
        ])
    }

    /// The first launch of a new version, after an earlier one ran.
    private static func trackUpdate() {
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "?"
        let current = "\(version) (\(build))"
        let previous = UserDefaults.standard.string(forKey: Keys.lastVersion)
        UserDefaults.standard.set(current, forKey: Keys.lastVersion)
        if let previous, previous != current {
            track("update_installed", ["from_version": previous])
        }
    }

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    // MARK: - Ranges

    /// A count as a range, so no exact size is sent.
    static func bucket(_ count: Int) -> String {
        switch count {
        case ..<1: "0"
        case 1: "1"
        case 2...5: "2-5"
        case 6...10: "6-10"
        case 11...25: "11-25"
        default: "26+"
        }
    }

    /// A length of time as a range.
    static func durationBucket(_ seconds: TimeInterval) -> String {
        switch seconds {
        case ..<60: "<1m"
        case ..<300: "1-5m"
        case ..<900: "5-15m"
        case ..<3600: "15-60m"
        default: "1h+"
        }
    }

    /// The name of an enum case without its values ("open(url: …)" → "open"), so a URL
    /// or text inside it is never sent.
    static func caseName(_ value: Any) -> String {
        String(String(describing: value).prefix { $0.isLetter || $0.isNumber || $0 == "_" })
    }

    // MARK: - Slow startups

    /// Watches the main thread for a minute after launch from a background thread, and
    /// reports once if it was blocked for more than 2 seconds in a row.
    static func watchStartup() {
        guard isStarted else { return }
        let lastBeat = OSAllocatedUnfairLockBox(Date())
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in lastBeat.set(Date()) }
        RunLoop.main.add(timer, forMode: .common)
        let started = Date()
        Thread.detachNewThread {
            var longest: TimeInterval = 0
            while Date().timeIntervalSince(started) < 60 {
                Thread.sleep(forTimeInterval: 0.25)
                longest = max(longest, Date().timeIntervalSince(lastBeat.get()))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    timer.invalidate()
                    guard longest > 2 else { return }
                    let range = switch longest {
                    case ..<4: "2-4s"
                    case ..<8: "4-8s"
                    default: "8s+"
                    }
                    track("slow_startup", ["blocked": range])
                }
            }
        }
    }
}

/// A value shared between threads behind a lock.
private final class OSAllocatedUnfairLockBox<Stored: Sendable>: @unchecked Sendable {
    private var value: Stored
    private let lock = NSLock()
    init(_ value: Stored) { self.value = value }
    func get() -> Stored { lock.withLock { value } }
    func set(_ newValue: Stored) { lock.withLock { value = newValue } }
}
