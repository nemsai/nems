import AppKit
import SwiftUI

/// A pretend terminal that shows history suggestions the way a pane does: type, and the
/// rest of a matching command shows dimmed; → or Tab takes it, ⌥→ one word, Return runs
/// it, ⌃R searches all of it. It plays itself once, then it's the user's turn. Nothing
/// runs for real.
struct SuggestionsDemo: View {
    let theme: NemsTheme
    /// Mirrors the setting: with suggestions off, nothing is suggested here either.
    let isOn: Bool
    /// The ⌃R setting: with it off, ⌃R does nothing here either.
    var searchesHistory = true

    @State private var history = [
        "cd ~/projects/api-server",
        "pnpm install",
        "pnpm test --watch",
        "docker compose up -d",
        "git commit -m \"Fix the login redirect\"",
        "git push origin main",
        "claude",
        "pnpm dev",
    ]
    @State private var lines: [Line] = []
    @State private var input = ""
    @State private var hasFocus = false
    @State private var userTookOver = false
    @State private var cursorOn = true
    /// The ⌃R search while it's open: what's typed in it, and the chosen row.
    @State private var searchQuery: String?
    @State private var searchSelection = 0

    private struct Line: Identifiable {
        let id = UUID()
        let text: String
        let isOutput: Bool
    }

    private let prompt = "~/api-server % "

    /// The newest command that starts with what's typed.
    private var suggestion: String? {
        guard isOn, !input.isEmpty else { return nil }
        return history.reversed().first { $0.hasPrefix(input) && $0 != input }.map { String($0.dropFirst(input.count)) }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            DemoKeyCatcher(hasFocus: $hasFocus, handle: handle)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(lines.suffix(7)) { line in
                    if line.isOutput {
                        text(line.text, 8)
                    } else {
                        text(prompt, 4) + text(line.text, nil)
                    }
                }
                HStack(spacing: 0) {
                    text(prompt, 4) + text(input, nil)
                    cursor
                    if let suggestion {
                        Text(suggestion).foregroundColor(Color(hex: theme.color(8)).opacity(0.9))
                    }
                }
                Spacer(minLength: 0)
                hint
            }
            .font(.system(size: 13, design: .monospaced))
            .lineLimit(1)
            .padding(14)
            .allowsHitTesting(false)
            if let searchQuery {
                searchPopup(query: searchQuery)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(hex: theme.background), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(hasFocus ? Theme.accent.opacity(0.7) : Color.primary.opacity(0.12), lineWidth: hasFocus ? 2 : 1)
        )
        .task { await playOnce() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(530))
                cursorOn.toggle()
            }
        }
    }

    private var cursor: some View {
        Rectangle()
            .fill(Color(hex: theme.cursor ?? theme.foreground))
            .frame(width: 8, height: 15)
            .opacity(cursorOn || !hasFocus ? 1 : 0)
    }

    // MARK: ⌃R

    /// Commands containing every typed word, newest first.
    private func searchResults(_ query: String) -> [String] {
        let words = query.lowercased().split(separator: " ")
        return history.reversed().filter { command in
            let lowered = command.lowercased()
            return words.allSatisfy { lowered.contains($0) }
        }
    }

    private func searchPopup(query: String) -> some View {
        let results = Array(searchResults(query).prefix(5))
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                HStack(spacing: 0) {
                    Text(query.isEmpty ? "" : query)
                        .foregroundStyle(Theme.textPrimary)
                    Rectangle()
                        .fill(Theme.accent)
                        .frame(width: 1.5, height: 14)
                        .opacity(cursorOn ? 1 : 0)
                    if query.isEmpty {
                        Text("Search history")
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.leading, 2)
                    }
                }
                Spacer()
                Text("⌃R")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(height: 30)
            Theme.hairline.frame(height: 1)
            if results.isEmpty {
                Text("No commands match")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.offset) { index, command in
                        Text(command)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .frame(height: 22)
                            .background(index == min(searchSelection, results.count - 1) ? Theme.accentSoft : .clear)
                    }
                }
                .padding(.vertical, 3)
            }
            Theme.hairline.frame(height: 1)
            Text("↑↓ to choose · ↩ to put it at the prompt · esc to close")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .frame(height: 20)
        }
        .background(Theme.chromeBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
    }

    /// Keys while the search is open; true when used.
    private func handleSearch(_ key: DemoKey, query: String) -> Bool {
        let results = searchResults(query)
        switch key {
        case .character(let character):
            searchQuery = query + String(character)
            searchSelection = 0
        case .delete:
            searchQuery = String(query.dropLast())
            searchSelection = 0
        case .up:
            searchSelection = max(0, min(searchSelection, results.count - 1) - 1)
        case .down, .search:
            searchSelection = min(searchSelection + 1, max(0, min(results.count, 5) - 1))
        case .run, .acceptAll:
            if results.indices.contains(min(searchSelection, results.count - 1)) {
                input = results[min(searchSelection, results.count - 1)]
            }
            searchQuery = nil
        case .escape, .clearLine:
            searchQuery = nil
        case .acceptWord:
            break
        }
        return true
    }

    @ViewBuilder private var hint: some View {
        let text: String = {
            if searchQuery != nil { return "Type a few letters of any command, from anywhere in it." }
            if !isOn { return "Suggestions are off. Turn them on below to see them." }
            if !userTookOver { return "Watch, then click here and try it: type “p” or “git”." }
            if suggestion != nil { return "Press → or Tab to take the suggestion, ⌥→ for one word." }
            return searchesHistory ? "Type the start of a command you ran before, or press ⌃R to search them all." : "Type the start of a command you ran before."
        }()
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(Color(hex: theme.color(8)))
    }

    private func text(_ string: String, _ index: Int?) -> Text {
        Text(string).foregroundColor(Color(hex: index.map(theme.color) ?? theme.foreground))
    }

    // MARK: Keys

    /// One key from the catcher; true when it was used.
    private func handle(_ key: DemoKey) -> Bool {
        if !userTookOver {
            userTookOver = true
            input = ""
        }
        if let searchQuery { return handleSearch(key, query: searchQuery) }
        switch key {
        case .character(let character):
            input.append(character)
        case .delete:
            guard !input.isEmpty else { return true }
            input.removeLast()
        case .acceptAll:
            guard let suggestion else { return false }
            input += suggestion
        case .acceptWord:
            guard let suggestion else { return false }
            input += Self.firstWord(of: suggestion)
        case .run:
            run()
        case .clearLine:
            input = ""
        case .search:
            guard searchesHistory else { return false }
            searchQuery = ""
            searchSelection = 0
        case .up, .down, .escape:
            return false
        }
        return true
    }

    /// Up to and including the end of the next word, like ⌥→ in a pane.
    static func firstWord(of text: String) -> String {
        var result = ""
        var sawWord = false
        for character in text {
            if character == " " && sawWord { break }
            if character != " " { sawWord = true }
            result.append(character)
        }
        return result
    }

    private func run() {
        let command = input.trimmingCharacters(in: .whitespaces)
        lines.append(Line(text: input, isOutput: false))
        input = ""
        guard !command.isEmpty else { return }
        lines.append(Line(text: Self.pretendOutput(for: command), isOutput: true))
        history.removeAll { $0 == command }
        history.append(command)
    }

    private static func pretendOutput(for command: String) -> String {
        if command.hasPrefix("git push") { return "To github.com:you/api-server.git   3f2a1c9..8b7e4d2  main -> main" }
        if command.hasPrefix("git") { return "[main 8b7e4d2] Fix the login redirect" }
        if command.hasPrefix("pnpm test") { return "✓ 48 tests passed (1.2s)" }
        if command.hasPrefix("pnpm dev") { return "ready on http://localhost:3000" }
        if command.hasPrefix("claude") { return "(an agent would start here)" }
        return "(this is only a demo: nothing runs)"
    }

    // MARK: The show

    /// Types "git p", waits on the suggestion, takes it and runs it, unless the user
    /// starts typing first.
    private func playOnce() async {
        try? await Task.sleep(for: .milliseconds(700))
        for character in "git p" {
            guard !userTookOver else { return }
            input.append(character)
            try? await Task.sleep(for: .milliseconds(140))
        }
        try? await Task.sleep(for: .milliseconds(1300))
        guard !userTookOver, let suggestion else { return }
        input += suggestion
        try? await Task.sleep(for: .milliseconds(700))
        guard !userTookOver else { return }
        run()
    }
}

enum DemoKey {
    case character(Character)
    case delete, acceptAll, acceptWord, run, clearLine, search, up, down, escape
}

/// Takes the keyboard for the demo when clicked (or when it appears) and reports keys.
private struct DemoKeyCatcher: NSViewRepresentable {
    @Binding var hasFocus: Bool
    let handle: (DemoKey) -> Bool

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onKey = handle
        view.onFocus = { focused in DispatchQueue.main.async { hasFocus = focused } }
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.onKey = handle
    }

    final class CatcherView: NSView {
        var onKey: ((DemoKey) -> Bool)?
        var onFocus: ((Bool) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
        }

        override func becomeFirstResponder() -> Bool {
            onFocus?(true)
            return true
        }

        override func resignFirstResponder() -> Bool {
            onFocus?(false)
            return true
        }

        override func keyDown(with event: NSEvent) {
            if let key = Self.key(for: event), onKey?(key) == true { return }
            super.keyDown(with: event)
        }

        private static func key(for event: NSEvent) -> DemoKey? {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch event.keyCode {
            case 124: return flags.contains(.option) ? .acceptWord : .acceptAll // →
            case 48: return .acceptAll // Tab
            case 51: return .delete
            case 36, 76: return .run // Return, Enter
            case 126: return .up
            case 125: return .down
            case 53: return .escape
            default: break
            }
            if flags.contains(.control), event.charactersIgnoringModifiers == "u" { return .clearLine }
            if flags.contains(.control), event.charactersIgnoringModifiers == "r" { return .search }
            guard flags.isDisjoint(with: [.command, .control]),
                  let characters = event.characters, let character = characters.first,
                  characters.count == 1, !character.isNewline,
                  character.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
            return .character(character)
        }
    }
}
