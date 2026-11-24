import Foundation

/// An element of a browser pane's page, as `nems browser` commands name it.
public enum BrowserTarget: Codable, Sendable, Equatable {
    /// A ref from the last `nems browser snapshot` ("e12").
    case ref(String)
    /// A CSS selector ("#checkout", "form button[type=submit]").
    case selector(String)
    /// The first element with this ARIA role and, if given, accessible name.
    case role(role: String, name: String?)

    /// "e12" is a ref; anything else is a CSS selector.
    public static func parse(_ text: String) -> BrowserTarget {
        if text.range(of: #"^e[0-9]+$"#, options: .regularExpression) != nil { return .ref(text) }
        return .selector(text)
    }
}

/// What `nems browser …` asks a browser pane to do.
public enum BrowserVerb: Codable, Sendable, Equatable {
    /// Loads `url` in the browser pane of the caller's tab, opening one if there is none.
    case open(url: String)
    /// The page as readable text, with interactive elements tagged e1, e2…
    case snapshot
    case click(BrowserTarget)
    /// Replaces the element's text with `text`.
    case type(BrowserTarget, text: String)
    /// A key ("Enter", "Tab", "Escape", "ArrowDown", "a"…), on `target` or the focused element.
    case press(key: String, target: BrowserTarget?)
    /// Waits until the page shows `text`.
    case waitForText(String)
    /// Waits until an element matches `selector` and is visible.
    case waitForSelector(String)
    /// Saves a PNG at `path` (a new file when nil) and answers its path. With `target`,
    /// only that element; with `fullPage`, the whole page, not only what's in view; with
    /// `width`, laid out that many CSS pixels wide for the shot.
    case screenshot(path: String?, target: BrowserTarget? = nil, fullPage: Bool = false, width: Int? = nil)
    /// Console errors and warnings since the page last loaded (every message when `all`;
    /// earlier page loads too, marked, with `history`).
    case console(all: Bool, history: Bool = false)
    /// Lays the page out at this size in CSS pixels, like a phone or tablet; both nil
    /// answers the current size. `height` nil keeps the pane's height.
    case viewport(width: Int?, height: Int?)
    /// Back to the pane's own size.
    case resetViewport
    /// Pretends the user prefers a color scheme ("dark", "light"; "auto" follows the Mac)
    /// or reduced motion ("reduce", "no-preference"; "auto"). Both nil answers what is set.
    case emulate(colorScheme: String?, reducedMotion: String?)
    /// Moves the pointer over an element: hover styles and hover scripts (tooltips, menus).
    case hover(BrowserTarget)
    /// Runs JavaScript in the page and answers its result; the user approves it first.
    case eval(script: String)
    /// Elements with this role (and name), as snapshot lines with their refs.
    case find(role: String, name: String?)
    /// Writes the workspace's cookies and the page's localStorage to `path` (JSON).
    case saveState(path: String)
    /// Restores what `saveState` wrote.
    case loadState(path: String)
    /// Restores a saved state the tool read itself from `from` (`deliversFiles`).
    case loadStateContents(data: Data, from: String)
    case back
    case forward
    case reload
    /// The page's address and title.
    case url
}

public struct BrowserCommand: Codable, Sendable, Equatable {
    public var verb: BrowserVerb
    /// A browser pane's handle; nil means the one in the caller's tab.
    public var pane: String?
    /// Add a snapshot of the page to the answer, after the action.
    public var snapshotAfter: Bool
    /// For waits (and the page load after `open`), in milliseconds.
    public var timeoutMs: Int?
    /// The tool reads and writes files itself: Nems answers a screenshot or `saveState`
    /// with the file's bytes (`AgentControlReply.file`) instead of writing it, and takes
    /// a state to load as `loadStateContents`. Always on for sandboxed panes, so the agent's
    /// own sandbox decides which files it may touch.
    public var deliversFiles: Bool?

    public init(verb: BrowserVerb, pane: String? = nil, snapshotAfter: Bool = false, timeoutMs: Int? = nil, deliversFiles: Bool? = nil) {
        self.verb = verb
        self.pane = pane
        self.snapshotAfter = snapshotAfter
        self.timeoutMs = timeoutMs
        self.deliversFiles = deliversFiles
    }

    /// The address `open` loads for what was typed: a URL, a file path, "localhost:3000"
    /// or a bare port, a domain, or else a web search. Shared by the app and the server,
    /// so the server checks the same address the app will load.
    public static func address(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           ["http", "https", "file", "about", "data"].contains(scheme) {
            return url
        }
        if trimmed.hasPrefix("/"), FileManager.default.fileExists(atPath: trimmed) {
            return URL(fileURLWithPath: trimmed)
        }
        let local = trimmed.range(of: #"^(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]|[A-Za-z0-9-]+\.local)(:\d+)?(/.*)?$"#, options: .regularExpression) != nil
        if local || trimmed.range(of: #"^\d+$"#, options: .regularExpression) != nil {
            let host = local ? trimmed : "localhost:\(trimmed)"
            return URL(string: "http://" + host)
        }
        if !trimmed.contains(" "), trimmed.contains("."), let url = URL(string: "https://" + trimmed), url.host != nil {
            return url
        }
        var search = URLComponents(string: "https://duckduckgo.com/")!
        search.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return search.url
    }

    /// How long the tool waits for the app's answer: the command's own wait, plus time
    /// for the user to approve JavaScript or hand control back.
    public var replyDeadline: TimeInterval {
        Double(timeoutMs ?? 30_000) / 1000 + 330
    }
}
