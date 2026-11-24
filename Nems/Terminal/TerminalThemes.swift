import Foundation
import GhosttyTerminal
import GhosttyTheme
import NemsProtocol
import Observation

/// A terminal color scheme: background, foreground, cursor, selection and the 16 ANSI
/// colors, as "#RRGGBB" strings.
struct NemsTheme: Codable, Equatable, Identifiable, Hashable {
    enum Source: String, Codable {
        case builtIn, community, custom
    }

    var name: String
    var background: String
    var foreground: String
    var cursor: String?
    var cursorText: String?
    var selectionBackground: String?
    var selectionForeground: String?
    /// ANSI colors 0–15.
    var palette: [String]
    var source: Source = .custom

    var id: String { name }

    var isDark: Bool { Self.luminance(background) < 0.5 }

    func color(_ index: Int) -> String {
        palette.indices.contains(index) ? palette[index] : foreground
    }

    var terminalConfiguration: TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withBackground(background)
            builder.withForeground(foreground)
            if let cursor { builder.withCursorColor(cursor) }
            if let cursorText { builder.withCursorText(cursorText) }
            if let selectionBackground { builder.withSelectionBackground(selectionBackground) }
            if let selectionForeground { builder.withSelectionForeground(selectionForeground) }
            for (index, color) in palette.enumerated() where index < 16 {
                builder.withPalette(index, color: color)
            }
        }
    }

    /// Relative luminance of a "#RRGGBB" color, 0 (black) to 1 (white).
    static func luminance(_ hex: String) -> Double {
        guard let (r, g, b) = components(hex) else { return 0 }
        return 0.299 * r + 0.587 * g + 0.114 * b
    }

    static func components(_ hex: String) -> (Double, Double, Double)? {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count >= 6, let value = UInt32(digits.prefix(6), radix: 16) else { return nil }
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    static func normalized(_ hex: String) -> String {
        let digits = hex.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
        return "#" + digits.prefix(6).uppercased()
    }

    // MARK: - Built-in

    static let nemsLight = NemsTheme(
        name: "Nems Light",
        background: "#FFFFFF", foreground: "#2A2824", cursor: "#1D1C1A", cursorText: nil,
        selectionBackground: "#F1DDB8", selectionForeground: "#1D1C1A",
        palette: [
            "#1D1C1A", "#B91C1C", "#15803D", "#A16207", "#1D4ED8", "#7E22CE", "#0E7490", "#D6D3CD",
            "#8F8A80", "#DC2626", "#16A34A", "#B5782C", "#2563EB", "#9333EA", "#0891B2", "#F2F0EB",
        ],
        source: .builtIn
    )

    static let nemsDark = NemsTheme(
        name: "Nems Dark",
        background: "#1A1917", foreground: "#E8E4DC", cursor: "#D8B07A", cursorText: nil,
        selectionBackground: "#4A3A26", selectionForeground: "#F1DDB8",
        palette: [
            "#2A2824", "#F87171", "#4ADE80", "#E0B25B", "#60A5FA", "#C084FC", "#22D3EE", "#D6D3CD",
            "#6B6760", "#FCA5A5", "#86EFAC", "#F1DDB8", "#93C5FD", "#D8B4FE", "#67E8F9", "#FFFFFF",
        ],
        source: .builtIn
    )
}

extension NemsTheme {
    // MARK: - Ghostty theme files

    /// Ghostty's theme format: `key = value` lines (`background`, `foreground`,
    /// `cursor-color`, `cursor-text`, `selection-background`, `selection-foreground`,
    /// `palette = N=#rrggbb`).
    init?(ghosttyTheme text: String, name: String) {
        var values: [String: String] = [:]
        var palette = Array(repeating: "", count: 16)
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if key == "palette" {
                let parts = value.split(separator: "=", maxSplits: 1)
                if parts.count == 2, let index = Int(parts[0].trimmingCharacters(in: .whitespaces)), (0..<16).contains(index) {
                    palette[index] = Self.normalized(String(parts[1]))
                }
            } else {
                values[key] = Self.normalized(value)
            }
        }
        guard let background = values["background"], let foreground = values["foreground"] else { return nil }
        self.init(
            name: name,
            background: background,
            foreground: foreground,
            cursor: values["cursor-color"],
            cursorText: values["cursor-text"],
            selectionBackground: values["selection-background"],
            selectionForeground: values["selection-foreground"],
            palette: palette.map { $0.isEmpty ? foreground : $0 }
        )
    }

    /// The theme in Ghostty's format, to share it or use it in Ghostty.
    var ghosttyThemeText: String {
        var lines = palette.enumerated().map { "palette = \($0.offset)=\($0.element.lowercased())" }
        lines.append("background = \(background.lowercased())")
        lines.append("foreground = \(foreground.lowercased())")
        if let cursor { lines.append("cursor-color = \(cursor.lowercased())") }
        if let cursorText { lines.append("cursor-text = \(cursorText.lowercased())") }
        if let selectionBackground { lines.append("selection-background = \(selectionBackground.lowercased())") }
        if let selectionForeground { lines.append("selection-foreground = \(selectionForeground.lowercased())") }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - iTerm2 color files

    /// iTerm2's `.itermcolors`: a property list of color dictionaries with
    /// "Red/Green/Blue Component" values from 0 to 1.
    init?(itermColors data: Data, name: String) {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        func hex(_ key: String) -> String? {
            guard let color = plist[key] as? [String: Any] else { return nil }
            func component(_ name: String) -> Int {
                let value = (color["\(name) Component"] as? NSNumber)?.doubleValue ?? 0
                return Int((min(max(value, 0), 1) * 255).rounded())
            }
            return String(format: "#%02X%02X%02X", component("Red"), component("Green"), component("Blue"))
        }
        guard let background = hex("Background Color"), let foreground = hex("Foreground Color") else { return nil }
        self.init(
            name: name,
            background: background,
            foreground: foreground,
            cursor: hex("Cursor Color"),
            cursorText: hex("Cursor Text Color"),
            selectionBackground: hex("Selection Color"),
            selectionForeground: hex("Selected Text Color"),
            palette: (0..<16).map { hex("Ansi \($0) Color") ?? foreground }
        )
    }
}

/// Every theme Nems offers: its own pair, Ghostty's community themes, and the user's.
@Observable
final class ThemeLibrary {
    static let shared = ThemeLibrary()

    /// A short list shown first, before the full catalog.
    static let popularNames = [
        "Catppuccin Latte", "Catppuccin Mocha", "Dracula", "GitHub Light Default", "GitHub Dark Default",
        "Gruvbox Light", "Gruvbox Dark", "Nord", "Nord Light", "One Half Light", "One Half Dark",
        "Rose Pine Dawn", "Rose Pine", "TokyoNight Day", "TokyoNight", "Kanagawa Wave",
    ]

    private(set) var custom: [NemsTheme] = []
    @ObservationIgnored private(set) lazy var community: [NemsTheme] = {
        // The catalog has no public list, and an empty search matches nothing; every
        // theme name has a letter or a digit, so searching for each one finds them all.
        var definitions: [String: GhosttyThemeDefinition] = [:]
        for character in "abcdefghijklmnopqrstuvwxyz0123456789" {
            for definition in GhosttyThemeCatalog.search(String(character)) {
                definitions[definition.name] = definition
            }
        }
        return definitions.values
            .map { definition in
                NemsTheme(
                    name: definition.name,
                    background: NemsTheme.normalized(definition.background),
                    foreground: NemsTheme.normalized(definition.foreground),
                    cursor: definition.cursorColor.map(NemsTheme.normalized),
                    cursorText: definition.cursorText.map(NemsTheme.normalized),
                    selectionBackground: definition.selectionBackground.map(NemsTheme.normalized),
                    selectionForeground: definition.selectionForeground.map(NemsTheme.normalized),
                    palette: (0..<16).map { definition.palette[$0].map(NemsTheme.normalized) ?? NemsTheme.normalized(definition.foreground) },
                    source: .community
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }()

    var builtIn: [NemsTheme] { [.nemsLight, .nemsDark] }

    var popular: [NemsTheme] {
        Self.popularNames.compactMap { name in community.first { $0.name == name } }
    }

    static var folder: URL {
        NemsPaths.dataDirectory.appending(path: "themes", directoryHint: .isDirectory)
    }

    private init() {
        loadCustom()
    }

    /// Looks a theme up by name: the user's first, then built-in, then the catalog.
    func theme(named name: String) -> NemsTheme? {
        custom.first { $0.name == name }
            ?? builtIn.first { $0.name == name }
            ?? community.first { $0.name == name }
    }

    func search(_ query: String) -> [NemsTheme] {
        let all = custom + builtIn + community
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    // MARK: - The user's themes

    private func loadCustom() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        custom = files
            .filter { $0.pathExtension == "ghostty-theme" }
            .compactMap { url in
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return NemsTheme(ghosttyTheme: text, name: url.deletingPathExtension().lastPathComponent)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Saves (or replaces) one of the user's themes.
    func save(_ theme: NemsTheme) throws {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try Data(theme.ghosttyThemeText.utf8).write(to: file(for: theme.name), options: .atomic)
        loadCustom()
    }

    func delete(_ name: String) {
        try? FileManager.default.removeItem(at: file(for: name))
        loadCustom()
    }

    /// Imports a Ghostty theme file or an iTerm2 `.itermcolors` file. The file name
    /// becomes the theme's name.
    @discardableResult
    func importTheme(from url: URL) throws -> NemsTheme {
        let data = try Data(contentsOf: url)
        var name = url.deletingPathExtension().lastPathComponent
        if builtIn.contains(where: { $0.name == name }) || community.contains(where: { $0.name == name }) {
            name += " (imported)"
        }
        let theme: NemsTheme? = url.pathExtension.lowercased() == "itermcolors"
            ? NemsTheme(itermColors: data, name: name)
            : NemsTheme(ghosttyTheme: String(decoding: data, as: UTF8.self), name: name)
        guard var theme else { throw ThemeImportError.unreadable(url.lastPathComponent) }
        theme.source = .custom
        try save(theme)
        return theme
    }

    /// A file name that keeps "/" and ":" out of the theme name.
    private func file(for name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return Self.folder.appending(path: "\(safe).ghostty-theme")
    }
}

enum ThemeImportError: LocalizedError {
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let file): "“\(file)” is not a Ghostty theme or an iTerm2 color file."
        }
    }
}
