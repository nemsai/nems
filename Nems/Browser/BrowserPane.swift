import AppKit
import NemsProtocol
import Observation
import WebKit

/// The web page of a browser pane (spec 6.1). It lives as long as the pane, shown or
/// not, so agents can drive pages in tabs that aren't open; off screen its view waits in
/// a parking window.
@MainActor @Observable
final class BrowserPane {
    struct ConsoleEntry {
        var level: String
        var text: String
        var at: Date
        /// The page load it came from (`PageLoad.number`).
        var load: Int
    }

    /// A page the pane loaded (each navigation and reload), so the console can tell new
    /// messages from ones of the page before.
    struct PageLoad {
        var number: Int
        var url: String
        var at: Date
    }

    /// JavaScript an agent wants to run with `nems browser eval`, waiting for the user.
    struct PendingEval: Identifiable {
        let id = UUID()
        var agent: String
        var script: String
    }

    let id: UUID
    let workspaceID: UUID
    @ObservationIgnored let webView: NemsWebView
    @ObservationIgnored private let delegate = Delegate()

    var title = ""
    var url: URL?
    var isLoading = false
    var progress = 0.0
    var canGoBack = false
    var canGoForward = false
    /// Why the last load failed, shown over the page.
    var loadError: String?
    /// The agent driving the page ("Claude Code"), while it does.
    var driver: String?
    /// The user clicked into the page while an agent drove it; the agent's next command
    /// waits until the user hands control back.
    var userHasControl = false
    var pendingEval: PendingEval?
    /// The find bar (⌘F), while it's open.
    var find: BrowserFind?
    @ObservationIgnored var findTask: Task<Void, Never>?
    /// Marks drawn over the frozen page, while the user annotates it.
    private(set) var annotation: BrowserAnnotation?
    /// Laid out at a phone's size while it shows the page (`RemoteBrowserAction.fit`);
    /// nil at the pane's own size.
    var phoneSize: CGSize? {
        didSet { applyForcedSize() }
    }
    /// `nems browser viewport`: the page laid out at this size (CSS pixels) until reset.
    /// Wins over a phone's size.
    var viewportSize: CGSize? {
        didSet { applyForcedSize() }
    }
    /// `nems browser emulate`: "dark" or "light" (nil follows the Mac), and "reduce" or
    /// "no-preference" for reduced motion (nil: the Mac's own setting).
    private(set) var colorScheme: String?
    private(set) var reducedMotion: String?
    /// Who set the size or the emulation, for the badge over the page.
    var overriddenBy: String?
    var hasOverrides: Bool { viewportSize != nil || colorScheme != nil || reducedMotion != nil }
    /// The parked view's own size, while a forced size replaced it.
    @ObservationIgnored private var parkedNaturalSize: CGSize?
    @ObservationIgnored private var phoneSizeLease: Task<Void, Never>?
    /// "Use Pane Size" clicked here: the phone's renewals are ignored until it stops.
    @ObservationIgnored private var declinedPhoneSize = false
    /// "Always allow" for `eval` in this pane, until Nems quits.
    @ObservationIgnored var allowsEval = false

    @ObservationIgnored private(set) var console: [ConsoleEntry] = []
    @ObservationIgnored private(set) var pageLoads: [PageLoad] = []
    @ObservationIgnored private var loadNumber = 0
    @ObservationIgnored private var evalContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var lastDrivenAt = Date.distantPast
    @ObservationIgnored private var driverTimeout: Task<Void, Never>?
    /// localStorage from `state load` for origins not open yet: set when one loads.
    @ObservationIgnored var pendingLocalStorage: [String: [String: String]] = [:]

    @ObservationIgnored var onURLChange: ((UUID, String) -> Void)?
    @ObservationIgnored var onFocus: ((UUID) -> Void)?

    // MARK: - Annotating

    /// Whether the page can be annotated now: it shows something, and no agent is
    /// driving it (unless the user took over).
    var canAnnotate: Bool {
        url != nil && loadError == nil && (driver == nil || userHasControl)
    }

    /// Freezes the page under a layer for marks (`BrowserAnnotation`).
    func startAnnotating() async {
        guard annotation == nil, canAnnotate, let host = webView.superview, webView.bounds.width > 1 else { return }
        guard let image = await snapshotWithSolidBackdrops() else { return }
        // The page's place in its host, from the top left like SwiftUI: the whole host,
        // or a phone's size centred at the top.
        let frame = webView.frame
        let top = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
        let annotation = BrowserAnnotation(snapshot: image, pageRect: CGRect(x: frame.minX, y: top, width: frame.width, height: frame.height))
        // Drawing focuses this pane, and keys go nowhere instead of to whatever had them
        // (a terminal beside it, or the live page under the snapshot). The text tool's
        // field takes them once it shows.
        annotation.onInteract = { [weak self] in
            guard let self else { return }
            self.onFocus?(self.id)
            self.webView.window?.makeFirstResponder(nil)
        }
        self.annotation = annotation
        annotation.onInteract?()
    }

    /// The page as shown, with frosted elements solid (`BrowserScripts.findBackdrops`):
    /// a first snapshot gives the colour each one shows, the second has them painted it.
    private func snapshotWithSolidBackdrops() async -> NSImage? {
        let found = (try? await webView.callAsyncJavaScript(BrowserScripts.findBackdrops, arguments: [:], in: nil, contentWorld: .defaultClient)) as? [String: Any]
        let rects = (found?["rects"] as? [[Double]]) ?? []
        guard !rects.isEmpty else { return try? await webView.takeSnapshot(configuration: WKSnapshotConfiguration()) }
        guard let first = try? await webView.takeSnapshot(configuration: WKSnapshotConfiguration()) else { return nil }
        let colors = Self.backdropColors(in: first, rects: rects, cssWidth: found?["width"] as? Double ?? 0)
        let flattened = (try? await webView.callAsyncJavaScript(
            BrowserScripts.flattenBackdrops,
            arguments: ["colors": colors.map { $0 ?? NSNull() as Any }],
            in: nil, contentWorld: .defaultClient
        )) as? Int ?? 0
        let image = try? await webView.takeSnapshot(configuration: WKSnapshotConfiguration())
        if flattened > 0 {
            _ = try? await webView.callAsyncJavaScript(BrowserScripts.restoreBackdrops, arguments: [:], in: nil, contentWorld: .defaultClient)
        }
        return image
    }

    /// The colour most of each rect shows in `image`, as CSS `rgb()`: per channel, the
    /// median of a grid of pixels, so text and icons on the element don't tint it. Rects
    /// are in CSS pixels from the viewport's top left; nil for one off screen.
    nonisolated static func backdropColors(in image: NSImage, rects: [[Double]], cssWidth: Double) -> [String?] {
        guard cssWidth > 0, let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return rects.map { _ in nil } }
        let scale = Double(picture.width) / cssWidth
        let bounds = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        return rects.map { rect in
            guard rect.count == 4 else { return nil }
            let box = CGRect(x: rect[0] * scale, y: rect[1] * scale, width: rect[2] * scale, height: rect[3] * scale)
                .integral.intersection(bounds)
            guard !box.isNull, box.width >= 1, box.height >= 1, let crop = picture.cropping(to: box) else { return nil }
            let width = min(Int(box.width), 48), height = min(Int(box.height), 48)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                // Nearest pixels, not an average: the median then ignores the text.
                context.interpolationQuality = .none
                context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
            let median = { (channel: Int) -> UInt8 in
                let values = stride(from: channel, to: pixels.count, by: 4).map { pixels[$0] }.sorted()
                return values[values.count / 2]
            }
            return "rgb(\(median(0)), \(median(1)), \(median(2)))"
        }
    }

    func stopAnnotating() {
        annotation = nil
        focus()
    }

    init(id: UUID, workspaceID: UUID, url: String?) {
        self.id = id
        self.workspaceID = workspaceID
        let configuration = WKWebViewConfiguration()
        // Cookies, logins and storage are separate per workspace.
        configuration.websiteDataStore = BrowserRegistry.dataStore(for: workspaceID)
        configuration.preferences.isElementFullscreenEnabled = true
        // Without "Version/… Safari/…" sites like Google see an unknown old browser and
        // send their basic pages; say what Safari on this Mac would.
        configuration.applicationNameForUserAgent = Self.safariUserAgentSuffix
        // Inspect Element in the page's menu opens the Web Inspector.
        configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
        configuration.userContentController.addUserScript(WKUserScript(
            source: BrowserScripts.consoleCapture,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
        configuration.userContentController.add(delegate, contentWorld: .page, name: "nemsConsole")
        webView = NemsWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 640), configuration: configuration)
        webView.isInspectable = true
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        delegate.pane = self
        webView.onUserInteraction = { [weak self] in self?.userInteracted() }
        webView.onFocus = { [weak self] in
            guard let self else { return }
            self.onFocus?(self.id)
        }
        observe()
        BrowserParking.shared.park(webView)
        if let url, let address = Self.address(from: url) {
            webView.load(URLRequest(url: address))
        }
    }

    /// "Version/26.0 Safari/605.1.15", with the installed Safari's version.
    static let safariUserAgentSuffix: String = {
        let info = NSDictionary(contentsOfFile: "/Applications/Safari.app/Contents/Info.plist")
        let version = info?["CFBundleShortVersionString"] as? String ?? "26.0"
        return "Version/\(version) Safari/605.1.15"
    }()

    private func observe() {
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.set(\.title, view.title ?? "") }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, self.url != view.url else { return }
                    self.url = view.url
                    if let address = view.url?.absoluteString, !address.isEmpty, address != "about:blank" {
                        self.onURLChange?(self.id, address)
                    }
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.set(\.isLoading, view.isLoading) }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.set(\.progress, view.estimatedProgress) }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.set(\.canGoBack, view.canGoBack) }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.set(\.canGoForward, view.canGoForward) }
            },
        ]
    }

    /// Writes only changes, so views that read a value don't redraw for nothing.
    private func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<BrowserPane, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    func focus() {
        guard let window = webView.window, !BrowserParking.shared.isParked(webView) else { return }
        window.makeFirstResponder(webView)
    }

    func close() {
        driverTimeout?.cancel()
        evalContinuation?.resume(returning: false)
        evalContinuation = nil
        observations.removeAll()
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.removeFromSuperview()
    }

    // MARK: - Navigation

    /// "localhost:3000" and "example.com" as URLs; text that isn't an address searches.
    static func address(from text: String) -> URL? {
        BrowserCommand.address(from: text)
    }

    func reload() {
        loadError = nil
        webView.reload()
    }

    /// A phone's size for the page, for as long as it keeps asking (it renews every few
    /// seconds); then the pane's own size again.
    func fitForPhone(_ size: CGSize?) {
        phoneSizeLease?.cancel()
        guard let size, size.width >= 200, size.height >= 200 else {
            // The phone left: its next visit fits again.
            phoneSize = nil
            declinedPhoneSize = false
            return
        }
        if !declinedPhoneSize, phoneSize != size { phoneSize = size }
        phoneSizeLease = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.phoneSize = nil
            self?.declinedPhoneSize = false
        }
    }

    private func applyForcedSize() {
        let size = viewportSize ?? phoneSize
        webView.forcedSize = size
        // A parked page has no host to lay it out: resize it here.
        guard BrowserParking.shared.isParked(webView) else { return }
        if let size {
            if parkedNaturalSize == nil { parkedNaturalSize = webView.frame.size }
            webView.setFrameSize(size)
        } else if let natural = parkedNaturalSize {
            webView.setFrameSize(natural)
            parkedNaturalSize = nil
        }
    }

    /// Sets what `emulate` asks for; nil leaves a setting as it is, "auto" clears it.
    func emulate(colorScheme scheme: String?, reducedMotion motion: String?) async {
        if let scheme { colorScheme = scheme == "auto" ? nil : scheme }
        if let motion { reducedMotion = motion == "auto" ? nil : motion }
        switch colorScheme {
        case "dark": webView.appearance = NSAppearance(named: .darkAqua)
        case "light": webView.appearance = NSAppearance(named: .aqua)
        default: webView.appearance = nil
        }
        installPageScripts()
        // The page that's open now, too.
        if motion != nil {
            _ = try? await webView.callAsyncJavaScript(
                BrowserScripts.motionEmulation(reducedMotion) + "\nreturn true;",
                arguments: [:], in: nil, contentWorld: .page
            )
        }
    }

    /// Scripts every page gets at document start: the console capture, and reduced
    /// motion while it's emulated.
    private func installPageScripts() {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: BrowserScripts.consoleCapture, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        if let reducedMotion {
            controller.addUserScript(WKUserScript(source: BrowserScripts.motionEmulation(reducedMotion), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
    }

    /// The badge's Reset: the pane's own size and the Mac's own preferences again.
    func resetOverrides() {
        viewportSize = nil
        overriddenBy = nil
        Task { await emulate(colorScheme: "auto", reducedMotion: "auto") }
    }

    /// "Use Pane Size": back to the pane's size while this phone keeps watching.
    func declinePhoneSize() {
        declinedPhoneSize = true
        phoneSize = nil
    }

    func load(_ text: String) {
        guard let url = Self.address(from: text) else { return }
        loadError = nil
        webView.load(URLRequest(url: url))
    }

    /// Waits until the page stops loading, up to `timeout`.
    func waitUntilLoaded(timeout: Duration) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        // A navigation that was just asked for may not have started yet.
        try? await Task.sleep(for: .milliseconds(60))
        while webView.isLoading {
            if clock.now > deadline { throw BrowserError("the page is still loading after \(timeout.formattedSeconds).") }
            try await Task.sleep(for: .milliseconds(100))
        }
        if let loadError { throw BrowserError("the page didn't load: \(loadError)") }
    }

    // MARK: - Agents in control

    /// Marks the page as driven by `agent`; the badge goes away a while after its last command.
    func drivenBy(_ agent: String) {
        driver = agent
        lastDrivenAt = Date()
        driverTimeout?.cancel()
        driverTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard let self, !Task.isCancelled, !self.userHasControl else { return }
            self.driver = nil
        }
    }

    private func userInteracted() {
        guard driver != nil, !userHasControl else { return }
        userHasControl = true
        driverTimeout?.cancel()
    }

    func handBack() {
        userHasControl = false
        if driver != nil { drivenBy(driver!) }
    }

    /// Waits while the user has control (up to five minutes).
    func waitForControl() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(300)
        while userHasControl {
            if clock.now > deadline { throw BrowserError("the user has taken over this browser pane and hasn't handed it back.") }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Asks the user before an agent runs its own JavaScript; false when denied or
    /// unanswered for five minutes.
    func approveEval(_ script: String, agent: String) async -> Bool {
        if allowsEval { return true }
        evalContinuation?.resume(returning: false)
        pendingEval = PendingEval(agent: agent, script: script)
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled else { return }
            self?.answerEval(false)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            evalContinuation = continuation
        }
    }

    func answerEval(_ allowed: Bool, always: Bool = false) {
        if allowed, always { allowsEval = true }
        pendingEval = nil
        evalContinuation?.resume(returning: allowed)
        evalContinuation = nil
    }

    // MARK: - Console

    fileprivate func logged(level: String, text: String) {
        console.append(ConsoleEntry(level: level, text: text, at: Date(), load: loadNumber))
        if console.count > 300 { console.removeFirst(console.count - 300) }
    }

    /// A new page replaced the old one (a navigation or reload, not an in-page route).
    fileprivate func committedLoad() {
        loadNumber += 1
        pageLoads.append(PageLoad(number: loadNumber, url: webView.url?.absoluteString ?? "", at: Date()))
        if pageLoads.count > 50 { pageLoads.removeFirst(pageLoads.count - 50) }
    }

    var currentLoad: PageLoad? { pageLoads.last { $0.number == loadNumber } }

    fileprivate func navigationFailed(_ error: Error) {
        let error = error as NSError
        // A link that replaced the load, or a download.
        guard error.code != NSURLErrorCancelled, error.code != 102 else { return }
        loadError = error.localizedDescription
        logged(level: "error", text: "Navigation failed: \(error.localizedDescription)")
    }

    fileprivate func finishedLoading() {
        loadError = nil
        // A new page has no highlights: find again in it.
        if find != nil { searchPage(step: 0) }
        guard let origin = webView.url.flatMap(BrowserState.origin(of:)),
              let storage = pendingLocalStorage.removeValue(forKey: origin) else { return }
        Task { try? await BrowserState.setLocalStorage(storage, in: webView) }
    }

    // MARK: - Delegates

    private final class Delegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        weak var pane: BrowserPane?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let level = body["level"] as? String ?? "log"
            let text = body["text"] as? String ?? ""
            MainActor.assumeIsolated { pane?.logged(level: level, text: String(text.prefix(4000))) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            MainActor.assumeIsolated { pane?.finishedLoading() }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            MainActor.assumeIsolated { pane?.committedLoad() }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            MainActor.assumeIsolated { pane?.navigationFailed(error) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            MainActor.assumeIsolated { pane?.navigationFailed(error) }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            MainActor.assumeIsolated {
                pane?.logged(level: "error", text: "The page's web process stopped; reloading.")
            }
            webView.reload()
        }

        /// Links that open a new window open here instead.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
            MainActor.assumeIsolated {
                pane?.logged(level: "info", text: "alert: \(message)")
                // While an agent drives the page nobody is there to press OK.
                guard pane?.driver == nil || pane?.userHasControl == true, let window = webView.window, window.isVisible else {
                    completionHandler()
                    return
                }
                let alert = NSAlert()
                alert.messageText = webView.url?.host() ?? "This page"
                alert.informativeText = message
                alert.beginSheetModal(for: window) { _ in completionHandler() }
            }
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
            MainActor.assumeIsolated {
                pane?.logged(level: "info", text: "confirm: \(message) (answered OK)")
                guard pane?.driver == nil || pane?.userHasControl == true, let window = webView.window, window.isVisible else {
                    completionHandler(true)
                    return
                }
                let alert = NSAlert()
                alert.messageText = webView.url?.host() ?? "This page"
                alert.informativeText = message
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Cancel")
                alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
            }
        }

        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
            MainActor.assumeIsolated {
                let panel = NSOpenPanel()
                panel.allowsMultipleSelection = parameters.allowsMultipleSelection
                panel.canChooseDirectories = parameters.allowsDirectories
                panel.begin { completionHandler($0 == .OK ? panel.urls : nil) }
            }
        }
    }
}

struct BrowserError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension Duration {
    var formattedSeconds: String {
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        return seconds == seconds.rounded() ? "\(Int(seconds)) s" : String(format: "%.1f s", seconds)
    }
}

/// The page's view: tells its pane when the user clicks or types in it, so an agent
/// driving the page gives way.
final class NemsWebView: WKWebView {
    /// A phone's page size while it watches (`BrowserPane.phoneSize`): the host lays the
    /// page out at this size instead of its own.
    var forcedSize: CGSize? {
        didSet { if forcedSize != oldValue { superview?.needsLayout = true } }
    }
    var onUserInteraction: (() -> Void)?
    var onFocus: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onUserInteraction?()
        onFocus?()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onUserInteraction?()
        super.rightMouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        onUserInteraction?()
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
    }
}

/// Keeps browser views that aren't in a pane on screen inside a window, so their pages
/// keep running and can be screenshotted.
@MainActor
extension Notification.Name {
    /// A browser page went to the parking window (`object`: its web view).
    static let nemsBrowserParked = Notification.Name("nems.browser.parked")
}

final class BrowserParking {
    static let shared = BrowserParking()
    private let window: NSWindow

    private init() {
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 1000, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.collectionBehavior = [.ignoresCycle, .transient, .stationary]
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 640))
    }

    func park(_ view: NSView) {
        guard view.window == nil || view.window === window else { return }
        let size = view.frame.width > 1 && view.frame.height > 1 ? view.frame.size : NSSize(width: 1000, height: 640)
        view.removeFromSuperview()
        view.frame = NSRect(origin: .zero, size: size)
        view.autoresizingMask = []
        window.contentView?.addSubview(view)
        NotificationCenter.default.post(name: .nemsBrowserParked, object: view)
    }

    func isParked(_ view: NSView) -> Bool { view.window === window }
}

/// Every browser pane's page, by pane id.
@MainActor @Observable
final class BrowserRegistry {
    static let shared = BrowserRegistry()

    @ObservationIgnored private var panes: [UUID: BrowserPane] = [:]
    @ObservationIgnored private static var dataStores: [UUID: WKWebsiteDataStore] = [:]

    /// The workspace's own cookies and storage, kept on disk between launches.
    static func dataStore(for workspaceID: UUID) -> WKWebsiteDataStore {
        if let store = dataStores[workspaceID] { return store }
        let store = WKWebsiteDataStore(forIdentifier: workspaceID)
        dataStores[workspaceID] = store
        return store
    }

    func existing(_ id: UUID) -> BrowserPane? { panes[id] }

    func pane(for id: UUID, workspaceID: UUID, url: String?) -> BrowserPane {
        if let pane = panes[id] { return pane }
        let pane = BrowserPane(id: id, workspaceID: workspaceID, url: url)
        panes[id] = pane
        return pane
    }

    func close(_ id: UUID) {
        panes.removeValue(forKey: id)?.close()
    }

    /// Deletes a removed workspace's cookies and storage.
    static func removeData(for workspaceID: UUID) {
        dataStores[workspaceID] = nil
        // WebKit crashes removing a data store before it set itself up in this run (no
        // browser opened since launch); making one first does that.
        _ = WKWebsiteDataStore(forIdentifier: workspaceID)
        removeData(workspaceID, attempt: 1)
    }

    /// The workspace's pages close a moment after it's removed; until then WebKit says the
    /// data is in use, so it tries again a few times.
    private static func removeData(_ workspaceID: UUID, attempt: Int) {
        WKWebsiteDataStore.remove(forIdentifier: workspaceID) { error in
            guard error != nil, attempt < 5 else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                removeData(workspaceID, attempt: attempt + 1)
            }
        }
    }
}
