import GhosttyTerminal

/// The Ghostty configuration of every terminal: the user's appearance settings, the
/// keybindings Nems handles itself, and a color theme.
///
/// Terminals share one controller per theme: the app's theme, plus one for each
/// workspace (or group) theme in use. Changing a setting reconfigures every controller
/// in place, so panes keep their screens.
enum TerminalAppearance {
    /// Nil is the app's theme (light or dark as the app is).
    private static var controllers: [String: TerminalController] = [:]
    private static let appThemeKey = ""

    /// The controller for terminals using `themeName`, or the app's theme when nil.
    static func controller(themeName: String? = nil) -> TerminalController {
        let key = themeName ?? appThemeKey
        if let existing = controllers[key] { return existing }
        let controller = TerminalController(theme: terminalTheme(for: themeName)) { builder in
            baseConfiguration(&builder)
        }
        controller.setTerminalConfiguration(userConfiguration)
        controllers[key] = controller
        return controller
    }

    /// The app's controller (terminals without a workspace theme).
    static var controller: TerminalController { controller(themeName: nil) }

    /// Pushes changed settings, and themes unless `theme` is false (they didn't change),
    /// to every controller.
    static func applySettings(theme: Bool = true) {
        let configuration = userConfiguration
        for (key, controller) in controllers {
            controller.setTerminalConfiguration(configuration)
            if theme { controller.setTheme(terminalTheme(for: key == appThemeKey ? nil : key)) }
        }
    }

    /// The same theme in light and dark: Nems picks light or dark itself (see
    /// `AppearanceStore.activeTheme`), so the window can follow the theme.
    private static func terminalTheme(for themeName: String?) -> TerminalTheme {
        let theme = themeName.flatMap { ThemeLibrary.shared.theme(named: $0) } ?? AppearanceStore.shared.activeTheme
        let configuration = theme.terminalConfiguration
        return TerminalTheme(light: configuration, dark: configuration)
    }

    /// What every Nems terminal needs, whatever the user's settings.
    private static func baseConfiguration(_ builder: inout TerminalConfiguration.Builder) {
        builder.withCustom("window-padding-balance", "true")
        builder.withCustom("confirm-close-surface", "false")
        builder.withCustom("mouse-hide-while-typing", "true")
        // Panes are closed by Nems, never by Ghostty waiting for a key press.
        builder.withCustom("wait-after-command", "false")
        for trigger in unboundTriggers {
            builder.withCustom("keybind", "\(trigger)=unbind")
        }
    }

    /// The user's text, cursor and window settings.
    private static var userConfiguration: TerminalConfiguration {
        let settings = AppearanceStore.shared.settings
        return TerminalConfiguration { builder in
            if let family = settings.fontFamily, !family.isEmpty {
                builder.withFontFamily(family)
            }
            builder.withFontSize(Float(settings.fontSize))
            if settings.lineHeight != 0 {
                builder.withCustom("adjust-cell-height", "\(Int(settings.lineHeight))%")
            }
            if settings.letterSpacing != 0 {
                builder.withCustom("adjust-cell-width", "\(Int(settings.letterSpacing))%")
            }
            if !settings.ligatures {
                for feature in ["-calt", "-liga", "-dlig"] {
                    builder.withCustom("font-feature", feature)
                }
            }
            if !settings.boldText {
                builder.withCustom("font-style-bold", "false")
                builder.withCustom("font-style-bold-italic", "false")
            }
            builder.withCursorStyle(cursorStyle(settings.cursorStyle))
            builder.withCursorStyleBlink(settings.cursorBlinks)
            builder.withBackgroundOpacity(settings.backgroundOpacity)
            builder.withWindowPaddingX(Int(settings.paddingX))
            builder.withWindowPaddingY(Int(settings.paddingY))
        }
    }

    private static func cursorStyle(_ style: AppearanceSettings.CursorStyle) -> TerminalCursorStyle {
        switch style {
        case .block: .block
        case .bar: .bar
        case .underline: .underline
        }
    }

    /// Ghostty binds these to its own tab and split actions. Unbinding them lets the
    /// key equivalents reach the Nems menus (⌘T, ⌘D, ⌘1…⌘9, ...). Copy, paste, ⌘K clear,
    /// ⌘F find and font size stay with Ghostty.
    private static let unboundTriggers: [String] = {
        var triggers = [
            "super+t", "super+n", "super+w", "super+shift+w", "super+alt+w", "super+q",
            "super+shift+t", "super+d", "super+shift+d", "super+shift+enter",
            "super+shift+[", "super+shift+]", "super+[", "super+]",
            "super+ctrl+f", "super+comma", "super+shift+comma", "super+alt+i",
            "super+ctrl+equal", "super+shift+f", "super+ctrl+[", "super+ctrl+]",
        ]
        for direction in ["arrow_left", "arrow_right", "arrow_up", "arrow_down"] {
            triggers.append("super+alt+\(direction)")
            triggers.append("super+ctrl+\(direction)")
        }
        for digit in 1...9 {
            triggers.append("super+\(digit)")
        }
        return triggers
    }()
}
