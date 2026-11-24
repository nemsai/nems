import Foundation
import NemsProtocol

/// `nems browser …`: drives the browser pane of the agent's tab.
extension NemsCLIMain {
    static let browserUsage = """
    nems browser — drive the browser pane of your tab.

      open <url>                    Load <url>; opens a browser pane next to yours if needed.
      snapshot                      The page as text; interactive elements are tagged e1, e2…
      click <target>                Click an element.
      type <target> "<text>"        Replace an input's text.
      press <key> [--on <target>]   Press Enter, Tab, Escape, ArrowDown, a…
      find role <role> [--name "<name>"]
                                    Elements with that role (and accessible name).
      wait-for "<text>"             Wait until the page shows <text>.
      wait --selector "<css>"       Wait until an element matches and is visible.
      wait --text "<text>"          Same as wait-for.
      hover <target>                Hover an element: hover styles, tooltips, menus.
      screenshot [<file.png>] [<target>] [--full-page] [--width <px>]
                                    Save a PNG and print its path: what's in view, one
                                    element, or the whole page; --width lays it out that
                                    wide for the shot.
      console [--all] [--history]   Errors and warnings since the page loaded (--all: every
                                    message; --history: earlier page loads too).
      viewport [<w>x<h> | <w> | phone | tablet | desktop | reset]
                                    Lay the page out at that size until reset (no size:
                                    show the current one).
      emulate [--color-scheme dark|light|auto] [--reduced-motion reduce|no-preference|auto]
                                    Prefer dark or light, or reduced motion; `emulate reset`
                                    undoes both; no options shows what's set.
      eval "<js>"                   Run JavaScript in the page (you approve it in Nems).
      state save <file>             Save cookies and localStorage to a JSON file.
      state load <file>             Restore them.
      back | forward | reload | url

    <target> is a ref from the last snapshot (e12), a CSS selector ("#checkout"), or
    --role <role> [--name "<name>"].

    Options: --snapshot-after (after open, click, type, press), --timeout-ms <n>
    (waits and page loads; default 30000), --pane <handle> (another browser pane).
    """

    static func browser(_ arguments: [String], json: Bool) throws {
        var arguments = arguments
        var command = BrowserCommand(verb: .snapshot)
        command.snapshotAfter = take("--snapshot-after", from: &arguments)
        command.pane = try takeValue("--pane", from: &arguments)
        if let value = try takeValue("--timeout-ms", from: &arguments) {
            guard let ms = Int(value), ms > 0 else { throw UsageError("--timeout-ms takes a number of milliseconds") }
            command.timeoutMs = ms
        }
        if let value = try takeValue("--timeout", from: &arguments) {
            guard let seconds = Double(value), seconds > 0 else { throw UsageError("--timeout takes a number of seconds") }
            command.timeoutMs = Int(seconds * 1000)
        }
        guard let verb = arguments.first, !["help", "-h", "--help"].contains(verb) else {
            print(browserUsage)
            exit(arguments.isEmpty ? 2 : 0)
        }
        var rest = Array(arguments.dropFirst())
        command.verb = try parseVerb(verb, &rest)
        finish(try browserRequest(command, json: json))
    }

    private static func parseVerb(_ verb: String, _ rest: inout [String]) throws -> BrowserVerb {
        switch verb {
        case "open", "goto", "navigate":
            guard let url = rest.first else { throw UsageError("nems browser open <url>") }
            return .open(url: url)
        case "snapshot": return .snapshot
        case "click":
            return .click(try target(&rest, usage: "nems browser click <target>"))
        case "type", "fill":
            let element = try target(&rest, usage: "nems browser type <target> \"<text>\"")
            guard !rest.isEmpty else { throw UsageError("nems browser type <target> \"<text>\"") }
            return .type(element, text: rest == ["-"] ? try text(rest[...]) : rest.joined(separator: " "))
        case "press":
            let on = try takeTarget("--on", from: &rest)
            guard let key = rest.first else { throw UsageError("nems browser press <key> [--on <target>]") }
            return .press(key: key, target: on)
        case "find":
            if rest.first == "role" { rest.removeFirst() }
            let name = try takeValue("--name", from: &rest)
            guard let role = rest.first else { throw UsageError("nems browser find role <role> [--name \"<name>\"]") }
            return .find(role: role, name: name)
        case "wait-for":
            guard !rest.isEmpty else { throw UsageError("nems browser wait-for \"<text>\"") }
            return .waitForText(try text(rest[...]))
        case "wait":
            if let selector = try takeValue("--selector", from: &rest) { return .waitForSelector(selector) }
            if let text = try takeValue("--text", from: &rest) { return .waitForText(text) }
            throw UsageError("nems browser wait --selector \"<css>\" [--timeout-ms <n>], or wait --text \"<text>\"")
        case "screenshot":
            let fullPage = take("--full-page", from: &rest) || take("--full", from: &rest)
            var width: Int?
            if let value = try takeValue("--width", from: &rest) {
                guard let px = Int(value), px > 0 else { throw UsageError("--width takes a number of CSS pixels, like 768") }
                width = px
            }
            var path = try takeValue("--out", from: &rest).map(absolutePath)
            var element: BrowserTarget?
            if let role = try takeValue("--role", from: &rest) {
                element = .role(role: role, name: try takeValue("--name", from: &rest))
            } else if let selector = try takeValue("--selector", from: &rest) {
                element = .selector(selector)
            }
            // A word ending in .png is the file; anything else is the element.
            for word in rest {
                if path == nil, [".png", ".jpg", ".jpeg"].contains(where: { word.lowercased().hasSuffix($0) }) {
                    path = absolutePath(word)
                } else if element == nil {
                    element = BrowserTarget.parse(word)
                } else {
                    throw UsageError("nems browser screenshot [<file.png>] [<target>] [--full-page] [--width <px>]")
                }
            }
            if fullPage, element != nil { throw UsageError("screenshot takes an element or --full-page, not both") }
            return .screenshot(path: path, target: element, fullPage: fullPage, width: width)
        case "console":
            let all = take("--all", from: &rest)
            return .console(all: all, history: take("--history", from: &rest))
        case "hover":
            return .hover(try target(&rest, usage: "nems browser hover <target>"))
        case "viewport", "resize":
            return try viewport(&rest)
        case "emulate":
            if rest.first == "reset" { return .emulate(colorScheme: "auto", reducedMotion: "auto") }
            var scheme = try takeValue("--color-scheme", from: &rest)
            if take("--dark", from: &rest) { scheme = "dark" }
            if take("--light", from: &rest) { scheme = "light" }
            let motion = try takeValue("--reduced-motion", from: &rest)
            guard rest.isEmpty else {
                throw UsageError("nems browser emulate [--color-scheme dark|light|auto] [--reduced-motion reduce|no-preference|auto], or emulate reset")
            }
            return .emulate(colorScheme: scheme?.lowercased(), reducedMotion: motion?.lowercased())
        case "eval":
            guard !rest.isEmpty else { throw UsageError("nems browser eval \"<js>\"") }
            return .eval(script: try text(rest[...]))
        case "state":
            guard rest.count >= 2, ["save", "load"].contains(rest[0]) else {
                throw UsageError("nems browser state save <file>, or state load <file>")
            }
            let path = absolutePath(rest[1])
            return rest[0] == "save" ? .saveState(path: path) : .loadState(path: path)
        case "back": return .back
        case "forward": return .forward
        case "reload": return .reload
        case "url": return .url
        default:
            throw UsageError("unknown browser command “\(verb)”. Run `nems browser help` for the commands.")
        }
    }

    /// Common sizes, in CSS pixels.
    static let viewportPresets: [String: (Int, Int)] = [
        "phone": (390, 844), "mobile": (390, 844), "tablet": (768, 1024), "laptop": (1280, 800), "desktop": (1440, 900),
    ]

    /// `viewport 390x844`, `viewport 768`, `viewport phone`, `viewport reset`, `viewport`.
    private static func viewport(_ rest: inout [String]) throws -> BrowserVerb {
        let usage = "nems browser viewport <width>x<height> (or <width>, phone, tablet, desktop, reset)"
        var width = try takeValue("--width", from: &rest).map { value -> Int in
            guard let px = Int(value), px > 0 else { throw UsageError(usage) }
            return px
        }
        var height = try takeValue("--height", from: &rest).map { value -> Int in
            guard let px = Int(value), px > 0 else { throw UsageError(usage) }
            return px
        }
        if let word = rest.first?.lowercased() {
            if word == "reset" || word == "auto" { return .resetViewport }
            if let preset = viewportPresets[word] {
                (width, height) = (preset.0, preset.1)
            } else {
                let sides = word.split(whereSeparator: { $0 == "x" || $0 == "×" || $0 == "*" }).map { Int($0) }
                guard (1...2).contains(sides.count), let first = sides[0], first > 0 else { throw UsageError(usage) }
                width = first
                if sides.count == 2 {
                    guard let second = sides[1], second > 0 else { throw UsageError(usage) }
                    height = second
                }
            }
        }
        if width == nil, height != nil { throw UsageError(usage) }
        return .viewport(width: width, height: height)
    }

    /// `--role <role> [--name <name>]`, or the next word as a ref or CSS selector.
    private static func target(_ rest: inout [String], usage: String) throws -> BrowserTarget {
        if let role = try takeValue("--role", from: &rest) {
            return .role(role: role, name: try takeValue("--name", from: &rest))
        }
        if let selector = try takeValue("--selector", from: &rest) { return .selector(selector) }
        guard !rest.isEmpty else { throw UsageError(usage) }
        return BrowserTarget.parse(rest.removeFirst())
    }

    private static func takeTarget(_ name: String, from arguments: inout [String]) throws -> BrowserTarget? {
        try takeValue(name, from: &arguments).map(BrowserTarget.parse)
    }

    private static func take(_ flag: String, from arguments: inout [String]) -> Bool {
        guard let index = arguments.firstIndex(of: flag) else { return false }
        arguments.remove(at: index)
        return true
    }

    private static func takeValue(_ name: String, from arguments: inout [String]) throws -> String? {
        guard let index = arguments.firstIndex(of: name) else { return nil }
        guard index + 1 < arguments.count else { throw UsageError("\(name) takes a value") }
        let value = arguments[index + 1]
        arguments.removeSubrange(index...index + 1)
        return value
    }

    static func absolutePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
            .standardizedFileURL.path
    }
}
