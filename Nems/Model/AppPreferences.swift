import AppKit
import Observation

/// App-wide preferences, stored in UserDefaults.
@Observable
final class AppPreferences {
    static let shared = AppPreferences()

    private let defaults = UserDefaults.standard

    /// Send macOS notifications when an agent needs you, finishes or fails.
    var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: Keys.notifications) }
    }

    /// Silences every notification until turned off again.
    var doNotDisturb: Bool {
        didSet { defaults.set(doNotDisturb, forKey: Keys.doNotDisturb) }
    }

    /// Sound when an agent finishes; see `AgentSound` ("" for none).
    var doneSound: String {
        didSet { defaults.set(doneSound, forKey: Keys.doneSound) }
    }

    /// Sound when an agent needs you (a question, a permission) or fails.
    var needsYouSound: String {
        didSet { defaults.set(needsYouSound, forKey: Keys.needsYouSound) }
    }

    /// Also notify when an agent finishes, not only when it needs you.
    var notifiesWhenDone: Bool {
        didSet { defaults.set(notifiesWhenDone, forKey: Keys.notifyDone) }
    }

    var showsMenuBarItem: Bool {
        didSet { defaults.set(showsMenuBarItem, forKey: Keys.menuBar) }
    }

    var showsDockBadge: Bool {
        didSet { defaults.set(showsDockBadge, forKey: Keys.dockBadge) }
    }

    /// Anonymous usage analytics (see Analytics): on unless turned off.
    var sharesUsageData: Bool {
        didSet { defaults.set(sharesUsageData, forKey: Keys.analytics) }
    }

    /// Dimmed inline suggestions from history at the shell prompt.
    var suggestsFromHistory: Bool {
        didSet { defaults.set(suggestsFromHistory, forKey: Keys.historySuggestions) }
    }

    /// ⌃R at the shell prompt opens the Nems history search.
    var searchesHistoryWithControlR: Bool {
        didSet { defaults.set(searchesHistoryWithControlR, forKey: Keys.historySearch) }
    }

    /// ↓ while typing a command opens the history menu.
    var opensHistoryWithDownArrow: Bool {
        didSet { defaults.set(opensHistoryWithDownArrow, forKey: Keys.historyDownArrow) }
    }

    /// After the sessions were rebuilt (a reboot, or all sessions stopped), coding agents
    /// come back with their resume command on their own; only other long-running commands
    /// are asked about.
    /// Holding ⌘ shows each tab's ⌘1–⌘9 (`ShortcutHints`).
    var showsShortcutHints: Bool {
        didSet { defaults.set(showsShortcutHints, forKey: Keys.shortcutHints) }
    }

    /// Terminal panes show a scroll bar over their right edge while scrolling or hovered.
    var showsTerminalScrollBar: Bool {
        didSet { defaults.set(showsTerminalScrollBar, forKey: Keys.terminalScrollBar) }
    }

    var resumesAgentsAutomatically: Bool {
        didSet { defaults.set(resumesAgentsAutomatically, forKey: Keys.resumeAgents) }
    }

    /// Days of terminal output kept for Find Everywhere; 0 keeps everything.
    var searchRetentionDays: Int {
        didSet {
            defaults.set(searchRetentionDays, forKey: Keys.searchRetention)
            ServerClient.shared.send(.setHistoryRetention(days: searchRetentionDays == 0 ? nil : searchRetentionDays))
        }
    }

    /// Where the ⌃R search opens.
    var historySearchPlacement: HistorySearchPlacement {
        didSet { defaults.set(historySearchPlacement.rawValue, forKey: Keys.historySearchPlacement) }
    }

    /// Also suggest from the shells' own history files (~/.zsh_history and the like).
    var usesShellHistory: Bool {
        didSet { defaults.set(usesShellHistory, forKey: Keys.shellHistory) }
    }

    /// Commands never saved to history: one glob or command prefix per line.
    var historyIgnoreList: String {
        didSet { defaults.set(historyIgnoreList, forKey: Keys.historyIgnoreList) }
    }

    var historyIgnorePatterns: [String] {
        historyIgnoreList.split(whereSeparator: \.isNewline).map(String.init)
    }

    private enum Keys {
        static let notifications = "notifications.enabled"
        static let doNotDisturb = "notifications.doNotDisturb"
        /// The old on/off switch for sounds; only read to carry "off" over.
        static let sound = "notifications.sound"
        static let doneSound = "notifications.sound.done"
        static let needsYouSound = "notifications.sound.needsYou"
        static let notifyDone = "notifications.done"
        static let menuBar = "ambient.menuBar"
        static let dockBadge = "ambient.dockBadge"
        static let analytics = "privacy.analytics"
        static let historySuggestions = "history.suggestions"
        static let historySearch = "history.controlR"
        static let historyIgnoreList = "history.ignoreList"
        static let shellHistory = "history.shellHistory"
        static let historySearchPlacement = "history.searchPlacement"
        static let historyDownArrow = "history.downArrow"
        static let searchRetention = "search.retentionDays"
        static let resumeAgents = "restore.resumeAgents"
        static let shortcutHints = "keyboard.shortcutHints"
        static let terminalScrollBar = "terminal.scrollBar"
    }

    private init() {
        defaults.register(defaults: [
            Keys.notifications: true,
            Keys.doNotDisturb: false,
            Keys.notifyDone: true,
            Keys.menuBar: true,
            Keys.dockBadge: true,
            Keys.analytics: true,
            Keys.historySuggestions: true,
            Keys.historySearch: true,
            Keys.historyIgnoreList: "",
            Keys.shellHistory: true,
            Keys.historyDownArrow: true,
            Keys.searchRetention: 90,
            Keys.resumeAgents: true,
            Keys.shortcutHints: true,
            Keys.terminalScrollBar: true,
        ])
        notificationsEnabled = defaults.bool(forKey: Keys.notifications)
        doNotDisturb = defaults.bool(forKey: Keys.doNotDisturb)
        // Someone who had turned sounds off keeps them off.
        let soundWasOff = defaults.object(forKey: Keys.sound) as? Bool == false
        doneSound = defaults.string(forKey: Keys.doneSound) ?? (soundWasOff ? AgentSound.none : "Submarine")
        needsYouSound = defaults.string(forKey: Keys.needsYouSound) ?? (soundWasOff ? AgentSound.none : "Tink")
        notifiesWhenDone = defaults.bool(forKey: Keys.notifyDone)
        showsMenuBarItem = defaults.bool(forKey: Keys.menuBar)
        showsDockBadge = defaults.bool(forKey: Keys.dockBadge)
        sharesUsageData = defaults.bool(forKey: Keys.analytics)
        suggestsFromHistory = defaults.bool(forKey: Keys.historySuggestions)
        searchesHistoryWithControlR = defaults.bool(forKey: Keys.historySearch)
        historyIgnoreList = defaults.string(forKey: Keys.historyIgnoreList) ?? ""
        usesShellHistory = defaults.bool(forKey: Keys.shellHistory)
        opensHistoryWithDownArrow = defaults.bool(forKey: Keys.historyDownArrow)
        searchRetentionDays = defaults.integer(forKey: Keys.searchRetention)
        resumesAgentsAutomatically = defaults.bool(forKey: Keys.resumeAgents)
        showsShortcutHints = defaults.bool(forKey: Keys.shortcutHints)
        showsTerminalScrollBar = defaults.bool(forKey: Keys.terminalScrollBar)
        historySearchPlacement = defaults.string(forKey: Keys.historySearchPlacement)
            .flatMap(HistorySearchPlacement.init(rawValue:)) ?? .top
    }
}

/// The sounds an agent alert can play: none, the system alert sound, or one of the
/// sounds in /System/Library/Sounds by name.
enum AgentSound {
    static let none = ""
    static let systemAlert = "system"
    static let named = ["Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse",
                        "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink"]

    @MainActor static func play(_ sound: String) {
        switch sound {
        case none: break
        case systemAlert: NSSound.beep()
        default:
            // A copy each time, so two agents finishing together both sound.
            (NSSound(named: NSSound.Name(sound))?.copy() as? NSSound)?.play()
        }
    }
}
