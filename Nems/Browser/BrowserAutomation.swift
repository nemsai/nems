import AppKit
import NemsProtocol
import WebKit

/// What `nems browser` commands do to a page.
extension BrowserPane {
    /// Nems's own JavaScript world: the page can't see or tamper with the automation.
    static let automationWorld = WKContentWorld.world(name: "nems")

    /// Runs `NemsAuto.<call>` with `arguments` and answers its text.
    @discardableResult
    func automation(_ call: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        do {
            return try await webView.callAsyncJavaScript(
                BrowserScripts.automation + "\nreturn NemsAuto.\(call);",
                arguments: arguments,
                in: nil,
                contentWorld: Self.automationWorld
            )
        } catch {
            throw BrowserError(Self.message(of: error))
        }
    }

    static func message(of error: Error) -> String {
        let error = error as NSError
        if let message = error.userInfo["WKJavaScriptExceptionMessage"] as? String {
            return message.replacingOccurrences(of: "Error: ", with: "")
        }
        return error.localizedDescription
    }

    static func targetArgument(_ target: BrowserTarget) -> [String: Any] {
        switch target {
        case .ref(let ref): ["ref": ref]
        case .selector(let selector): ["selector": selector]
        case .role(let role, let name): name.map { ["role": role, "name": $0] } ?? ["role": role]
        }
    }

    func snapshotText() async throws -> String {
        try await automation("snapshot()") as? String ?? ""
    }

    /// Polls `check` until it is true, up to `timeout`.
    func wait(timeout: Duration, describing what: String, until check: () async throws -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            // A page in the middle of loading may answer nothing; try again.
            if (try? await check()) == true { return }
            if clock.now > deadline { throw BrowserError("\(what) didn't appear within \(timeout.formattedSeconds).") }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Waits a moment after an action: if it started a navigation, until the new page
    /// loaded.
    func settle(timeout: Duration) async {
        try? await Task.sleep(for: .milliseconds(150))
        if webView.isLoading { try? await waitUntilLoaded(timeout: timeout) }
    }

    /// A PNG of what's in view; of one element (`target`); or of the whole page
    /// (`fullPage`). With `width`, the page is laid out that wide for the shot.
    func screenshot(to path: String?, target: BrowserTarget? = nil, fullPage: Bool = false, width: Int? = nil) async throws -> String {
        try save(try await screenshotPNG(target: target, fullPage: fullPage, width: width), to: path)
    }

    /// The screenshot itself, for the `nems` tool to save (`BrowserCommand.deliversFiles`).
    func screenshotPNG(target: BrowserTarget? = nil, fullPage: Bool = false, width: Int? = nil) async throws -> Data {
        guard let width else { return try await capture(target: target, fullPage: fullPage) }
        let previous = viewportSize
        viewportSize = CGSize(width: CGFloat(Self.clampedSide(width)), height: previous?.height ?? max(webView.bounds.height, 200))
        await settleLayout()
        defer { viewportSize = previous }
        return try await capture(target: target, fullPage: fullPage)
    }

    private func capture(target: BrowserTarget?, fullPage: Bool) async throws -> Data {
        if let target {
            let json = try await automation("elementRect(target)", ["target": Self.targetArgument(target)]) as? String ?? ""
            guard let box = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let x = (box["x"] as? NSNumber)?.doubleValue, let y = (box["y"] as? NSNumber)?.doubleValue,
                  let w = (box["width"] as? NSNumber)?.doubleValue, let h = (box["height"] as? NSNumber)?.doubleValue else {
                throw BrowserError("couldn't find where that element is.")
            }
            guard w >= 1, h >= 1 else { throw BrowserError("\(box["what"] as? String ?? "that element") takes no space on the page.") }
            let viewWidth = (box["viewWidth"] as? NSNumber)?.doubleValue ?? webView.bounds.width
            let viewHeight = (box["viewHeight"] as? NSNumber)?.doubleValue ?? webView.bounds.height
            // Scrolled into view; give the page a frame to draw it.
            try? await Task.sleep(for: .milliseconds(120))
            if x >= 0, y >= 0, x + w <= viewWidth + 0.5, y + h <= viewHeight + 0.5 {
                return try await snapshot(rect: CGRect(x: x, y: y, width: w, height: h))
            }
            // Bigger than the view: cut it out of the whole page.
            let scrollX = (box["scrollX"] as? NSNumber)?.doubleValue ?? 0
            let scrollY = (box["scrollY"] as? NSNumber)?.doubleValue ?? 0
            return try await wholePage(crop: CGRect(x: x + scrollX, y: y + scrollY, width: w, height: h))
        }
        if fullPage { return try await wholePage(crop: nil) }
        return try await snapshot(rect: nil)
    }

    /// What's on screen, or a part of it (`rect` in CSS pixels of the view).
    private func snapshot(rect: CGRect?) async throws -> Data {
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        if let rect {
            // The web view is flipped: CSS pixels map to its points, times the zoom.
            let zoom = webView.pageZoom * webView.magnification
            configuration.rect = CGRect(x: rect.minX * zoom, y: rect.minY * zoom, width: rect.width * zoom, height: rect.height * zoom)
        }
        let image: NSImage
        do {
            image = try await webView.takeSnapshot(configuration: configuration)
        } catch {
            throw BrowserError("couldn't take the screenshot: \(error.localizedDescription)")
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw BrowserError("couldn't make a PNG of the page.")
        }
        return png
    }

    /// The whole page, top to bottom (WebKit draws it as one long PDF page), or `crop` of
    /// it, in CSS pixels from the top left of the page.
    private func wholePage(crop: CGRect?) async throws -> Data {
        let data: Data
        do {
            data = try await webView.pdf(configuration: WKPDFConfiguration())
        } catch {
            throw BrowserError("couldn't capture the whole page: \(error.localizedDescription)")
        }
        guard let page = NSPDFImageRep(data: data) else { throw BrowserError("couldn't capture the whole page.") }
        let pageSize = page.bounds.size
        let area = (crop ?? CGRect(origin: .zero, size: pageSize)).intersection(CGRect(origin: .zero, size: pageSize))
        guard area.width >= 1, area.height >= 1 else { throw BrowserError("that part of the page is empty.") }
        // Sharp like the screen, but no picture taller than 32,000 pixels.
        let screenScale = webView.window?.backingScaleFactor ?? 2
        let maxPixels: CGFloat = 32_000
        let scale = max(0.25, min(screenScale, maxPixels / area.height, maxPixels / area.width))
        let pixelsWide = Int((area.width * scale).rounded(.up)), pixelsHigh = Int((area.height * scale).rounded(.up))
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw BrowserError("the page is too big for a picture.")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh).fill()
        // PDF space starts at the bottom left.
        let drawn = NSRect(x: -area.minX * scale, y: -(pageSize.height - area.maxY) * scale, width: pageSize.width * scale, height: pageSize.height * scale)
        page.draw(in: drawn)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw BrowserError("couldn't make a PNG of the page.") }
        return png
    }

    private func save(_ png: Data, to path: String?) throws -> String {
        let url: URL
        if let path {
            url = URL(fileURLWithPath: path)
        } else {
            let folder = FileManager.default.temporaryDirectory.appending(path: "Nems Screenshots", directoryHint: .isDirectory)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            url = folder.appending(path: "browser-\(formatter.string(from: Date())).png")
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url, options: .atomic)
        } catch {
            throw BrowserError("couldn't save \(url.path): \(error.localizedDescription)")
        }
        return url.path
    }

    /// Sides of a viewport, in CSS pixels.
    static func clampedSide(_ value: Int) -> Int { min(max(value, 200), 4000) }

    /// After a size change: the page gets its resize and lays out again.
    func settleLayout() async {
        try? await Task.sleep(for: .milliseconds(350))
    }

    /// "390 × 844 CSS pixels", as the page sees it.
    func viewportDescription() async -> String {
        if let json = try? await automation("viewport()") as? String,
           let box = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
           let width = (box["width"] as? NSNumber)?.intValue, let height = (box["height"] as? NSNumber)?.intValue {
            return "\(width) × \(height) CSS pixels"
        }
        return "\(Int(webView.bounds.width)) × \(Int(webView.bounds.height)) points"
    }

    /// Console messages since the page last loaded; with `history`, earlier loads too,
    /// under a line for each.
    func consoleText(all: Bool, history: Bool) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let current = currentLoad
        let wanted = console.filter { all || $0.level == "error" || $0.level == "warn" }
        let shown = Array((history ? wanted : wanted.filter { $0.load == current?.number }).suffix(100))
        let earlier = history ? 0 : wanted.count - shown.count
        func loadLine(_ number: Int) -> String {
            guard let load = pageLoads.first(where: { $0.number == number }) else { return "── an earlier page ──" }
            return "── page loaded \(formatter.string(from: load.at)): \(load.url) ──"
        }
        var lines: [String] = []
        if let current, !history {
            lines.append("Since the page loaded at \(formatter.string(from: current.at)) (\(current.url)):")
        }
        var lastLoad: Int?
        for entry in shown {
            if history, entry.load != lastLoad {
                lines.append(loadLine(entry.load))
                lastLoad = entry.load
            }
            lines.append("\(formatter.string(from: entry.at)) \(entry.level.uppercased().padding(toLength: 5, withPad: " ", startingAt: 0)) \(entry.text)")
        }
        if shown.isEmpty {
            lines.append(all ? "No messages." : "No errors or warnings. (--all shows every message.)")
        }
        if earlier > 0 {
            lines.append("(\(earlier) from earlier page loads not shown; --history shows them.)")
        }
        return lines.joined(separator: "\n")
    }

    /// Runs the agent's JavaScript in the page's own world, with `await` allowed; the
    /// result as text (JSON for objects).
    func evaluate(_ script: String) async throws -> String {
        let body = """
        const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
        let value;
        try {
          value = (0, eval)(script);
        } catch (error) {
          if (!(error instanceof SyntaxError) || !/\\bawait\\b/.test(script)) throw error;
          const lines = script.trim().split('\\n');
          lines[lines.length - 1] = 'return ' + lines[lines.length - 1];
          value = new AsyncFunction(lines.join('\\n'))();
        }
        value = await value;
        if (value === undefined) return 'undefined';
        if (typeof value === 'string') return value;
        if (value instanceof Element) return value.outerHTML.slice(0, 4000);
        try { return JSON.stringify(value, null, 2) ?? String(value); } catch (e) { return String(value); }
        """
        do {
            let result = try await webView.callAsyncJavaScript(body, arguments: ["script": script], in: nil, contentWorld: .page)
            return result as? String ?? "\(result ?? "undefined")"
        } catch {
            throw BrowserError("the script failed: \(Self.message(of: error))")
        }
    }
}

/// `nems browser state save / load`: cookies of the workspace and the page's
/// localStorage, in Playwright's storage-state format.
enum BrowserState {
    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host() else { return nil }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    }

    /// The workspace's cookies and the page's localStorage as JSON, and what it holds
    /// ("Saved 3 cookies and 2 localStorage items to <path>.").
    @MainActor
    static func data(of pane: BrowserPane, savedTo path: String) async throws -> (data: Data, summary: String) {
        let cookies = await pane.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        var origins: [[String: Any]] = []
        if let text = try? await pane.automation("readLocalStorage()") as? String,
           let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            origins.append(object)
        }
        let state: [String: Any] = [
            "cookies": cookies.map(json(of:)),
            "origins": origins,
        ]
        let data = try JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let items = (origins.first?["localStorage"] as? [Any])?.count ?? 0
        return (data, "Saved \(cookies.count) cookie\(cookies.count == 1 ? "" : "s") and \(items) localStorage item\(items == 1 ? "" : "s") to \(path).")
    }

    @MainActor
    static func save(_ pane: BrowserPane, to path: String) async throws -> String {
        let (data, summary) = try await data(of: pane, savedTo: path)
        do {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            throw BrowserError("couldn't write \(path): \(error.localizedDescription)")
        }
        return summary
    }

    @MainActor
    static func load(_ pane: BrowserPane, from path: String) async throws -> String {
        guard let data = FileManager.default.contents(atPath: path) else { throw BrowserError("can't read \(path).") }
        return try await load(pane, data: data, from: path)
    }

    /// Restores a saved state; `path` only names it in messages.
    @MainActor
    static func load(_ pane: BrowserPane, data: Data, from path: String) async throws -> String {
        guard let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BrowserError("\(path) isn't a saved browser state.")
        }
        let store = pane.webView.configuration.websiteDataStore.httpCookieStore
        var cookieCount = 0
        for entry in state["cookies"] as? [[String: Any]] ?? [] {
            guard let cookie = cookie(from: entry) else { continue }
            await store.setCookie(cookie)
            cookieCount += 1
        }
        var lines = ["Loaded \(cookieCount) cookie\(cookieCount == 1 ? "" : "s")."]
        let current = pane.webView.url.flatMap(origin(of:))
        for entry in state["origins"] as? [[String: Any]] ?? [] {
            guard let origin = entry["origin"] as? String else { continue }
            var items: [String: String] = [:]
            for item in entry["localStorage"] as? [[String: Any]] ?? [] {
                if let name = item["name"] as? String, let value = item["value"] as? String { items[name] = value }
            }
            guard !items.isEmpty else { continue }
            if origin == current {
                try await setLocalStorage(items, in: pane.webView)
                lines.append("Set \(items.count) localStorage item\(items.count == 1 ? "" : "s") for \(origin).")
            } else {
                pane.pendingLocalStorage[origin] = items
                lines.append("localStorage for \(origin) is set when it opens.")
            }
        }
        lines.append("Reload the page (nems browser reload) if it should pick them up.")
        return lines.joined(separator: "\n")
    }

    @MainActor
    static func setLocalStorage(_ items: [String: String], in webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript(
            "for (const [k, v] of Object.entries(items)) localStorage.setItem(k, v); return true;",
            arguments: ["items": items],
            in: nil,
            contentWorld: BrowserPane.automationWorld
        )
    }

    private static func json(of cookie: HTTPCookie) -> [String: Any] {
        var entry: [String: Any] = [
            "name": cookie.name,
            "value": cookie.value,
            "domain": cookie.domain,
            "path": cookie.path,
            "expires": cookie.expiresDate?.timeIntervalSince1970 ?? -1,
            "httpOnly": cookie.isHTTPOnly,
            "secure": cookie.isSecure,
        ]
        if let policy = cookie.sameSitePolicy {
            entry["sameSite"] = policy == .sameSiteStrict ? "Strict" : "Lax"
        } else {
            entry["sameSite"] = "None"
        }
        return entry
    }

    private static func cookie(from entry: [String: Any]) -> HTTPCookie? {
        guard let name = entry["name"] as? String, let value = entry["value"] as? String,
              let domain = entry["domain"] as? String else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: entry["path"] as? String ?? "/",
        ]
        if let expires = (entry["expires"] as? NSNumber)?.doubleValue, expires > 0 {
            properties[.expires] = Date(timeIntervalSince1970: expires)
        }
        if entry["secure"] as? Bool == true { properties[.secure] = "TRUE" }
        if entry["httpOnly"] as? Bool == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        switch entry["sameSite"] as? String {
        case "Strict": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
        case "Lax": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
        default: break
        }
        return HTTPCookie(properties: properties)
    }
}
