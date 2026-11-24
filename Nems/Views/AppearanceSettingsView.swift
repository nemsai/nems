import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Settings → Appearance: themes, text, cursor, window and font size shortcuts.
struct AppearanceSettingsView: View {
    @State private var store = AppearanceStore.shared
    @State private var library = ThemeLibrary.shared
    @State private var fonts = MonospacedFonts.shared
    @State private var editing: ThemeEditorRequest?
    @State private var importError: String?
    @State private var isConfirmingReset = false

    private var settings: Binding<AppearanceSettings> { $store.settings }

    var body: some View {
        Form {
            Section {
                SettingRow(store.settings.mode) {
                    Picker("Appearance", selection: settings.mode) {
                        ForEach(AppearanceSettings.Mode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                SettingRow(store.settings.lightTheme) {
                    ThemeChooser(title: "Light theme", selection: settings.lightTheme)
                }
                SettingRow(store.settings.darkTheme) {
                    ThemeChooser(title: "Dark theme", selection: settings.darkTheme)
                }
                Toggle("Window follows the terminal theme", isOn: settings.linksWindowToTheme)
                    .help("A dark terminal theme gives a dark window and sidebar, a light one a light window.")
                ThemePreview(theme: store.activeTheme, settings: store.settings)
                    .frame(height: 150)
                HStack {
                    Button("Edit Theme…") {
                        editing = ThemeEditorRequest(theme: store.activeTheme)
                    }
                    Button("New Theme…") {
                        var theme = store.activeTheme
                        theme.name = "My Theme"
                        theme.source = .custom
                        editing = ThemeEditorRequest(theme: theme)
                    }
                    Button("Use Default Themes") {
                        store.settings.mode = .system
                        store.settings.lightTheme = AppearanceSettings().lightTheme
                        store.settings.darkTheme = AppearanceSettings().darkTheme
                        store.settings.linksWindowToTheme = true
                    }
                    .disabled(store.settings.lightTheme == AppearanceSettings().lightTheme
                        && store.settings.darkTheme == AppearanceSettings().darkTheme
                        && store.settings.mode == .system && store.settings.linksWindowToTheme)
                    .help("Nems Light and Nems Dark, matching macOS")
                    Spacer()
                    Button("Import…", action: importTheme)
                        .help("A Ghostty theme file or an iTerm2 .itermcolors file")
                    Button("Export…") { ThemeFiles.export(store.activeTheme) }
                }
            } header: {
                Text("Theme")
            } footer: {
                Text("Each mode has its own terminal theme, so Nems switches with macOS at sunset. \(library.community.count) Ghostty community themes are included; workspaces and groups can have a theme of their own in their settings.")
                    .foregroundStyle(.secondary)
            }

            Section("Text") {
                SettingRow(FontMenu(selected: store.settings.fontFamily, families: fonts.families)) {
                    Picker("Font", selection: settings.fontFamily) {
                        Text("Default (JetBrains Mono)").tag(String?.none)
                        Divider()
                        ForEach(fonts.families(keeping: store.settings.fontFamily), id: \.self) { Text($0).tag(Optional($0)) }
                    }
                }
                // Fonts installed since the last time.
                .task { fonts.load() }
                Stepper(value: settings.fontSize, in: 8...36, step: 1) {
                    LabeledContent("Size", value: "\(Int(store.settings.fontSize)) pt")
                }
                PercentSlider(title: "Line height", value: settings.lineHeight, range: -20...60)
                PercentSlider(title: "Letter spacing", value: settings.letterSpacing, range: -20...40)
                Toggle("Ligatures", isOn: settings.ligatures)
                    .help("Joined glyphs like → for -> in fonts that have them.")
                Toggle("Bold text", isOn: settings.boldText)
            }

            Section("Cursor") {
                SettingRow(store.settings.cursorStyle) {
                    Picker("Shape", selection: settings.cursorStyle) {
                        ForEach(AppearanceSettings.CursorStyle.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Toggle("Blinking", isOn: settings.cursorBlinks)
            }

            Section("Window") {
                LabeledContent("Background opacity") {
                    HStack {
                        Slider(value: settings.backgroundOpacity, in: 0.5...1)
                        Text("\(Int((store.settings.backgroundOpacity * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                Toggle("Blur what is behind the window", isOn: settings.backgroundBlur)
                    .disabled(store.settings.backgroundOpacity >= 1)
                LabeledContent("Padding") {
                    HStack {
                        Slider(value: settings.paddingX, in: 0...32, step: 2) { Text("Sides") }
                        Text("\(Int(store.settings.paddingX)) × \(Int(store.settings.paddingY))")
                            .monospacedDigit()
                            .frame(width: 52, alignment: .trailing)
                    }
                }
                Slider(value: settings.paddingY, in: 0...32, step: 2) { Text("Top and bottom") }
                SettingRow(store.settings.sidebarDensity) {
                    Picker("Sidebar", selection: settings.sidebarDensity) {
                        ForEach(AppearanceSettings.SidebarDensity.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            }

            Section {
                Toggle("Font size shortcuts change every pane", isOn: settings.fontShortcutsApplyToAllPanes)
            } header: {
                Text("Font size")
            } footer: {
                Text("⌘+ and ⌘− make the text bigger or smaller, ⌘0 goes back to the size above. Pinching on the trackpad does the same. Each pane remembers its size.")
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Spacer()
                    Button("Restore Defaults…") { isConfirmingReset = true }
                        .disabled(store.settings == AppearanceSettings())
                }
            } footer: {
                Text("Puts themes, text, cursor, window and font size settings back as they were when Nems was installed. Your own themes are kept.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Restore the default appearance?", isPresented: $isConfirmingReset) {
            Button("Restore Defaults", role: .destructive) {
                store.settings = AppearanceSettings()
            }
        } message: {
            Text("Themes, font, cursor, window and font size settings go back to their defaults. Your own themes and each workspace's theme stay as they are.")
        }
        .sheet(item: $editing) { request in
            ThemeEditor(original: request.theme)
        }
        .alert("Could not import the theme", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
    }

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose Ghostty theme files or iTerm2 .itermcolors files"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            do {
                let theme = try ThemeLibrary.shared.importTheme(from: url)
                // Put it to use in the mode it suits.
                if theme.isDark { store.settings.darkTheme = theme.name } else { store.settings.lightTheme = theme.name }
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}

/// The fixed-pitch font families installed on the Mac, for the font menu. Found off the
/// main thread, from the fonts' descriptions: opening every installed family to ask
/// (as before) held up the first opening of Settings → Appearance by about 300 ms.
@Observable
final class MonospacedFonts {
    static let shared = MonospacedFonts()

    private(set) var families: [String] = []
    @ObservationIgnored private var isLoading = false

    private init() {}

    /// Looks again in the background; the list updates when done.
    func load() {
        guard !isLoading else { return }
        isLoading = true
        Task.detached(priority: .utility) {
            let found = Self.find()
            await MainActor.run {
                let fonts = MonospacedFonts.shared
                fonts.isLoading = false
                if fonts.families != found { fonts.families = found }
            }
        }
    }

    /// The list, with `selected` in it even before the list is in (or after its font
    /// was removed), so the menu always shows the choice.
    func families(keeping selected: String?) -> [String] {
        guard let selected, !families.contains(selected) else { return families }
        return families + [selected]
    }

    /// Every face's description carries its family and traits, so no font is opened.
    nonisolated private static func find() -> [String] {
        let collection = CTFontCollectionCreateFromAvailableFonts(nil)
        let descriptors = (CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor]) ?? []
        var families = Set<String>()
        for descriptor in descriptors {
            guard let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any],
                  let symbolic = (traits[kCTFontSymbolicTrait] as? NSNumber)?.uint32Value,
                  symbolic & CTFontSymbolicTraits.traitMonoSpace.rawValue != 0,
                  let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
                  !family.hasPrefix(".") else { continue }
            families.insert(family)
        }
        return families.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }
}

/// A row of the form that SwiftUI updates only when `value`, what it shows, changes.
/// The form reads all the settings, so each step of a slider updated every row, and each
/// segmented control and menu measured itself again: most of the time a drag took.
private struct SettingRow<Value: Equatable, Content: View>: View {
    let value: Value
    let content: Content

    init(_ value: Value, @ViewBuilder content: () -> Content) {
        self.value = value
        self.content = content()
    }

    var body: some View {
        EquatableView(content: Compared(value: value, content: content))
    }

    /// Compared on the main actor, like every view.
    private struct Compared: View, @MainActor Equatable {
        let value: Value
        let content: Content

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.value == rhs.value }

        var body: some View { content }
    }
}

/// What the font menu shows.
private struct FontMenu: Equatable {
    var selected: String?
    var families: [String]
}

private struct PercentSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        LabeledContent(title) {
            HStack {
                Slider(value: $value, in: range, step: 5)
                Text(value == 0 ? "Normal" : String(format: "%+d%%", Int(value)))
                    .monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
            }
        }
    }
}

private struct ThemeEditorRequest: Identifiable {
    let id = UUID()
    let theme: NemsTheme
}

// MARK: - Choosing a theme

/// A theme setting: swatch and name, opening a searchable list of every theme.
struct ThemeChooser: View {
    let title: String
    @Binding var selection: String
    /// Shown for the "no theme of its own" choice when given (workspace settings).
    var noneLabel: String?
    @State private var isBrowsing = false

    var body: some View {
        LabeledContent(title) {
            Button {
                isBrowsing = true
            } label: {
                HStack(spacing: 8) {
                    if let theme = ThemeLibrary.shared.theme(named: selection) {
                        ThemeSwatch(theme: theme)
                    }
                    Text(selection.isEmpty ? (noneLabel ?? "None") : selection)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .popover(isPresented: $isBrowsing, arrowEdge: .trailing) {
                ThemeBrowser(selection: $selection, noneLabel: noneLabel) { isBrowsing = false }
            }
        }
    }
}

/// Search over the user's themes, Nems' own, popular picks and the whole catalog.
private struct ThemeBrowser: View {
    @Binding var selection: String
    let noneLabel: String?
    let done: () -> Void
    @State private var query = ""
    @State private var library = ThemeLibrary.shared

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search \(library.community.count + library.builtIn.count + library.custom.count) themes", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            List {
                if let noneLabel, query.isEmpty {
                    row(name: "", label: noneLabel, theme: nil)
                }
                if query.isEmpty {
                    if !library.custom.isEmpty {
                        Section("Your themes") { ForEach(library.custom) { row($0) } }
                    }
                    Section("Nems") { ForEach(library.builtIn) { row($0) } }
                    Section("Popular") { ForEach(library.popular) { row($0) } }
                    Section("All themes") { ForEach(library.community) { row($0) } }
                } else {
                    ForEach(library.search(query)) { row($0) }
                }
            }
            .listStyle(.sidebar)
        }
        .frame(width: 320, height: 440)
    }

    private func row(_ theme: NemsTheme) -> some View {
        row(name: theme.name, label: theme.name, theme: theme)
    }

    private func row(name: String, label: String, theme: NemsTheme?) -> some View {
        Button {
            selection = name
            done()
        } label: {
            HStack(spacing: 8) {
                if let theme { ThemeSwatch(theme: theme) } else { Image(systemName: "circle.dashed").frame(width: 46) }
                Text(label).lineLimit(1)
                Spacer()
                if selection == name {
                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The theme's background with a few of its colors.
struct ThemeSwatch: View {
    let theme: NemsTheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach([1, 2, 3, 4, 5], id: \.self) { index in
                Circle()
                    .fill(Color(hex: theme.color(index)))
                    .frame(width: 5, height: 5)
            }
        }
        .padding(.horizontal, 5)
        .frame(width: 46, height: 16)
        .background(Color(hex: theme.background), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.12)))
    }
}

// MARK: - Preview

/// A small terminal drawn with the theme and text settings.
struct ThemePreview: View {
    let theme: NemsTheme
    let settings: AppearanceSettings

    private var font: Font {
        let size = min(settings.fontSize, 13)
        if let family = settings.fontFamily, let nsFont = NSFont(name: family, size: size) {
            return Font(nsFont)
        }
        return .system(size: size, design: .monospaced)
    }

    var body: some View {
        let lineSpacing = CGFloat(settings.lineHeight / 100 * 13)
        VStack(alignment: .leading, spacing: 2 + max(0, lineSpacing)) {
            (colored("~/api-server", 4) + colored(" main", 2) + colored(" % ", nil) + colored("pnpm dev", nil))
            colored("> api-server@1.4.0 dev", 8)
            colored("✓ Compiled in 412 ms", 2)
            colored("⚠ 2 warnings", 3)
            colored("✗ GET /login 500", 1)
            HStack(spacing: 0) {
                colored("~/api-server % ", nil)
                Text("git push")
                    .foregroundStyle(Color(hex: theme.selectionForeground ?? theme.foreground))
                    .background(Color(hex: theme.selectionBackground ?? theme.color(8)))
                cursor
            }
            HStack(spacing: 3) {
                ForEach(0..<16, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(hex: theme.color(index)))
                        .frame(width: 14, height: 10)
                }
            }
            .padding(.top, 4)
        }
        .font(font)
        .tracking(settings.letterSpacing / 100 * 7)
        .bold(false)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, max(6, settings.paddingX))
        .padding(.vertical, max(6, settings.paddingY))
        .background(Color(hex: theme.background).opacity(settings.backgroundOpacity), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1)))
    }

    private var cursor: some View {
        let color = Color(hex: theme.cursor ?? theme.foreground)
        return Group {
            switch settings.cursorStyle {
            case .block: Rectangle().fill(color).frame(width: 7, height: 14)
            case .bar: Rectangle().fill(color).frame(width: 2, height: 14)
            case .underline: Rectangle().fill(color).frame(width: 7, height: 2).offset(y: 6)
            }
        }
    }

    private func colored(_ text: String, _ index: Int?) -> Text {
        Text(text).foregroundColor(Color(hex: index.map(theme.color) ?? theme.foreground))
    }
}

// MARK: - Editor

/// Edits a copy of a theme with a live preview; saves it as one of the user's themes.
private struct ThemeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = AppearanceStore.shared
    @State private var theme: NemsTheme
    private let original: NemsTheme

    init(original: NemsTheme) {
        self.original = original
        var copy = original
        // Nems' and the catalog's themes stay as they are; editing makes a copy.
        if original.source != .custom { copy.name = original.name + " Copy" }
        copy.source = .custom
        _theme = State(initialValue: copy)
    }

    private static let paletteNames = ["Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Theme Editor").font(.headline)
            HStack(alignment: .top, spacing: 18) {
                Form {
                    TextField("Name", text: $theme.name)
                    color("Background", $theme.background)
                    color("Text", $theme.foreground)
                    color("Cursor", optional($theme.cursor, fallback: theme.foreground))
                    color("Selection", optional($theme.selectionBackground, fallback: theme.color(8)))
                    color("Selected text", optional($theme.selectionForeground, fallback: theme.foreground))
                    Section("Colors") {
                        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                            GridRow {
                                Text("")
                                Text("Normal").font(.caption).foregroundStyle(.secondary)
                                Text("Bright").font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(0..<8, id: \.self) { index in
                                GridRow {
                                    Text(Self.paletteNames[index]).font(.callout)
                                    ColorPicker("", selection: paletteBinding(index)).labelsHidden()
                                    ColorPicker("", selection: paletteBinding(index + 8)).labelsHidden()
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(width: 300)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Preview").font(.caption).foregroundStyle(.secondary)
                    ThemePreview(theme: theme, settings: store.settings)
                        .frame(width: 330, height: 190)
                }
                .padding(.top, 20)
            }
            HStack {
                Button("Export…") { ThemeFiles.export(theme) }
                if original.source == .custom {
                    Button("Delete", role: .destructive) {
                        ThemeLibrary.shared.delete(original.name)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save and Use") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(theme.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 700, height: 620)
    }

    private func save() {
        theme.name = theme.name.trimmingCharacters(in: .whitespaces)
        if ThemeLibrary.shared.builtIn.contains(where: { $0.name == theme.name })
            || ThemeLibrary.shared.community.contains(where: { $0.name == theme.name }) {
            theme.name += " Copy"
        }
        do {
            try ThemeLibrary.shared.save(theme)
            if original.source == .custom, original.name != theme.name { ThemeLibrary.shared.delete(original.name) }
            if theme.isDark { store.settings.darkTheme = theme.name } else { store.settings.lightTheme = theme.name }
            TerminalAppearance.applySettings()
            dismiss()
        } catch {
            NSSound.beep()
        }
    }

    private func color(_ title: String, _ hex: Binding<String>) -> some View {
        ColorPicker(title, selection: Binding(
            get: { Color(hex: hex.wrappedValue) },
            set: { hex.wrappedValue = $0.hexString }
        ), supportsOpacity: false)
    }

    private func optional(_ value: Binding<String?>, fallback: String) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? fallback }, set: { value.wrappedValue = $0 })
    }

    private func paletteBinding(_ index: Int) -> Binding<Color> {
        Binding(
            get: { Color(hex: theme.color(index)) },
            set: { color in
                while theme.palette.count < 16 { theme.palette.append(theme.foreground) }
                theme.palette[index] = color.hexString
            }
        )
    }
}

enum ThemeFiles {
    /// Saves a theme as a Ghostty theme file, to share it or use it in Ghostty.
    static func export(_ theme: NemsTheme) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = theme.name
        panel.message = "Export “\(theme.name)” as a Ghostty theme file"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? Data(theme.ghosttyThemeText.utf8).write(to: url, options: .atomic)
    }
}

extension Color {
    /// "#RRGGBB" in sRGB (the other way round from `init(hex:)`).
    var hexString: String {
        let color = NSColor(self).usingColorSpace(.sRGB) ?? .black
        return String(
            format: "#%02X%02X%02X",
            Int((color.redComponent * 255).rounded()),
            Int((color.greenComponent * 255).rounded()),
            Int((color.blueComponent * 255).rounded())
        )
    }
}
