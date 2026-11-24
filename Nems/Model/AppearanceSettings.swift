import AppKit
import Observation

/// How Nems and its terminals look. Saved in UserDefaults as one JSON value.
struct AppearanceSettings: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var label: String {
            switch self {
            case .system: "Match macOS"
            case .light: "Light"
            case .dark: "Dark"
            }
        }
    }

    enum CursorStyle: String, Codable, CaseIterable, Identifiable {
        case block, bar, underline
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }

    enum SidebarDensity: String, Codable, CaseIterable, Identifiable {
        case comfortable, compact
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }

    var mode = Mode.system
    /// Terminal theme in light mode, and in dark mode.
    var lightTheme = "Nems Light"
    var darkTheme = "Nems Dark"
    /// The window follows the terminal theme: a dark theme gives a dark window.
    var linksWindowToTheme = true

    /// Nil uses Ghostty's built-in font.
    var fontFamily: String?
    var fontSize: Double = 13
    /// Extra line height and letter spacing, in percent.
    var lineHeight: Double = 0
    var letterSpacing: Double = 0
    var ligatures = true
    var boldText = true

    var cursorStyle = CursorStyle.block
    var cursorBlinks = true

    /// 1 is opaque.
    var backgroundOpacity: Double = 1
    var backgroundBlur = false
    var paddingX: Double = 12
    var paddingY: Double = 8
    var sidebarDensity = SidebarDensity.comfortable

    /// ⌘+ / ⌘− / ⌘0 change every pane instead of the focused one.
    var fontShortcutsApplyToAllPanes = false

    /// Whether going from `old` to these settings changes the terminals' theme.
    func changesTheme(from old: AppearanceSettings) -> Bool {
        mode != old.mode || lightTheme != old.lightTheme || darkTheme != old.darkTheme
    }

    /// Whether it changes the terminals' configuration (`TerminalAppearance.userConfiguration`):
    /// the window's blur, the sidebar or the font size shortcuts don't.
    func changesTerminals(from old: AppearanceSettings) -> Bool {
        fontFamily != old.fontFamily || fontSize != old.fontSize || lineHeight != old.lineHeight
            || letterSpacing != old.letterSpacing || ligatures != old.ligatures || boldText != old.boldText
            || cursorStyle != old.cursorStyle || cursorBlinks != old.cursorBlinks
            || backgroundOpacity != old.backgroundOpacity || paddingX != old.paddingX || paddingY != old.paddingY
    }
}

/// Holds the appearance settings and applies them: the window look, and the terminal
/// configuration of every pane.
@Observable
final class AppearanceStore {
    static let shared = AppearanceStore()

    var settings: AppearanceSettings {
        didSet {
            guard settings != oldValue else { return }
            save()
            updateWindowValues()
            apply(changedFrom: oldValue)
        }
    }

    /// The settings views all over the main window read (`Theme.surfaceOpacity`,
    /// `Theme.isCompact`), kept apart from `settings`: reading `settings` made the whole
    /// window redraw on every step of any slider in Settings → Appearance.
    private(set) var surfaceOpacity: Double = 1
    private(set) var sidebarDensity = AppearanceSettings.SidebarDensity.comfortable
    private(set) var blursBackground = false

    /// Only when they change: setting an observed property redraws its readers even
    /// when the value is the same.
    private func updateWindowValues() {
        if surfaceOpacity != settings.backgroundOpacity { surfaceOpacity = settings.backgroundOpacity }
        if sidebarDensity != settings.sidebarDensity { sidebarDensity = settings.sidebarDensity }
        if blursBackground != settings.backgroundBlur { blursBackground = settings.backgroundBlur }
    }

    /// Whether macOS itself is in dark mode (independent of Nems' own choice).
    private(set) var systemIsDark: Bool

    private static let key = "appearance.settings"
    /// A test copy (NEMS_DATA_DIR) keeps its own settings, away from the real app's.
    private static let defaults: UserDefaults = ProcessInfo.processInfo.environment["NEMS_DATA_DIR"].flatMap { _ in
        UserDefaults(suiteName: "dev.nems.test-appearance")
    } ?? .standard

    private init() {
        if let data = Self.defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(AppearanceSettings.self, from: data) {
            settings = saved
        } else {
            settings = AppearanceSettings()
        }
        systemIsDark = Self.readSystemIsDark()
        updateWindowValues()
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let store = AppearanceStore.shared
                store.systemIsDark = Self.readSystemIsDark()
                store.apply()
            }
        }
    }

    private static func readSystemIsDark() -> Bool {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            Self.defaults.set(data, forKey: Self.key)
        }
    }

    /// Light or dark right now, from the mode and macOS.
    var isDark: Bool {
        switch settings.mode {
        case .system: systemIsDark
        case .light: false
        case .dark: true
        }
    }

    /// The terminal theme in use right now (light or dark).
    var activeTheme: NemsTheme {
        let name = isDark ? settings.darkTheme : settings.lightTheme
        return ThemeLibrary.shared.theme(named: name) ?? (isDark ? .nemsDark : .nemsLight)
    }

    /// The window's look: linked to the terminal theme, or the chosen mode.
    var windowAppearance: NSAppearance? {
        if settings.linksWindowToTheme {
            return NSAppearance(named: activeTheme.isDark ? .darkAqua : .aqua)
        }
        switch settings.mode {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    func apply() {
        applyWindowAppearance()
        TerminalAppearance.applySettings()
    }

    /// After a change in Settings: only what it affects. Each terminal reconfiguration
    /// has Ghostty parse its whole configuration again, once per slider step.
    private func apply(changedFrom old: AppearanceSettings) {
        applyWindowAppearance()
        let theme = settings.changesTheme(from: old)
        if theme || settings.changesTerminals(from: old) {
            TerminalAppearance.applySettings(theme: theme)
        }
    }

    /// Setting the app's appearance redraws every window, even when it's the same one.
    private func applyWindowAppearance() {
        let appearance = windowAppearance
        guard NSApp.appearance?.name != appearance?.name else { return }
        NSApp.appearance = appearance
    }
}
