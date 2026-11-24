import AppKit
import NemsAgents
import NemsProtocol
import WebKit

/// Answers `nems browser …` (and the `nems mcp` tools): finds the browser pane of the
/// agent's tab and does the command there.
@MainActor
enum BrowserControl {
    private static var model: AppModel { AppModel.shared }

    /// `sandboxed`: the caller runs in a sandboxed session (the server says so; see
    /// `AgentControlRequest.sandboxed`). It only drives the browser in its own tab, only
    /// loads web addresses, and Nems reads and writes no file for it.
    static func perform(_ command: BrowserCommand, caller: UUID?, sandboxed: Bool = false) async -> AgentControlReply {
        do {
            var file: Data?
            let output = try await run(command, caller: caller, sandboxed: sandboxed, file: &file)
            return AgentControlReply(output: output, file: file)
        } catch let error as BrowserError {
            return .failure(error.message)
        } catch {
            return .failure("\(error)")
        }
    }

    private static func run(_ command: BrowserCommand, caller: UUID?, sandboxed: Bool, file: inout Data?) async throws -> String {
        let timeout = Duration.milliseconds(command.timeoutMs ?? 30_000)
        // The server already holds sandboxed panes to these; checked again here.
        let deliversFiles = command.deliversFiles == true || sandboxed
        if sandboxed {
            if case .loadState = command.verb { throw BrowserError("a sandboxed pane loads a state through the nems tool. Restart Nems.") }
            if case .open(let text) = command.verb,
               !["http", "https"].contains(BrowserPane.address(from: text)?.scheme?.lowercased() ?? "") {
                throw BrowserError("a sandboxed pane can only open http and https addresses.")
            }
        }
        let (paneID, opened) = try browserPane(for: command, caller: caller, sandboxed: sandboxed)
        // Only the verb ("click", "screenshot"), never its URL, text or target.
        Analytics.track("browser_command", ["verb": Analytics.caseName(command.verb)])
        guard let browser = model.browser(forPane: paneID) else { throw BrowserError("that pane isn't a browser.") }
        let agent = agentName(caller)
        browser.drivenBy(agent)
        // The user took over by clicking into the page: wait until they hand it back.
        try await browser.waitForControl()

        var output: String
        switch command.verb {
        case .open(let text):
            guard let url = BrowserPane.address(from: text) else { throw BrowserError("“\(text)” isn't an address.") }
            if !opened || browser.url?.absoluteString != url.absoluteString {
                browser.load(url.absoluteString)
            }
            try await browser.waitUntilLoaded(timeout: timeout)
            output = "Opened \(browser.url?.absoluteString ?? url.absoluteString)" + (browser.title.isEmpty ? "" : " — \(browser.title)")
            if opened { output += "\n(in a new browser pane, \(AgentControl.shared.handle(paneID)))" }

        case .snapshot:
            return try await browser.snapshotText()

        case .click(let target):
            output = try await browser.automation("click(target)", ["target": BrowserPane.targetArgument(target)]) as? String ?? "Clicked."
            await browser.settle(timeout: timeout)

        case .type(let target, let text):
            output = try await browser.automation("type(target, text)", ["target": BrowserPane.targetArgument(target), "text": text]) as? String ?? "Typed."

        case .press(let key, let target):
            var arguments: [String: Any] = ["key": key]
            if let target { arguments["target"] = BrowserPane.targetArgument(target) }
            let call = target == nil ? "press(key, null)" : "press(key, target)"
            output = try await browser.automation(call, arguments) as? String ?? "Pressed \(key)."
            await browser.settle(timeout: timeout)

        case .find(let role, let name):
            var arguments: [String: Any] = ["role": role]
            if let name { arguments["name"] = name }
            return try await browser.automation(name == nil ? "find(role, null)" : "find(role, name)", arguments) as? String ?? ""

        case .waitForText(let text):
            try await browser.wait(timeout: timeout, describing: "“\(text)”") {
                try await browser.automation("hasText(text)", ["text": text]) as? Bool == true
            }
            output = "The page shows “\(text)”."

        case .waitForSelector(let selector):
            try await browser.wait(timeout: timeout, describing: "An element matching “\(selector)”") {
                try await browser.automation("hasSelector(selector)", ["selector": selector]) as? Bool == true
            }
            output = "“\(selector)” is on the page."

        case .screenshot(let path, let target, let fullPage, let width):
            guard deliversFiles else {
                return try await browser.screenshot(to: path, target: target, fullPage: fullPage, width: width)
            }
            file = try await browser.screenshotPNG(target: target, fullPage: fullPage, width: width)
            return path ?? ""

        case .console(let all, let history):
            return browser.consoleText(all: all, history: history)

        case .viewport(let width, let height):
            guard let width else {
                let size = await browser.viewportDescription()
                return browser.viewportSize == nil
                    ? "The page is laid out at the pane's size: \(size)."
                    : "The page is laid out at \(size), set with `nems browser viewport` (`viewport reset` for the pane's size)."
            }
            let side = BrowserPane.clampedSide
            let currentHeight = browser.viewportSize?.height ?? browser.webView.bounds.height
            browser.viewportSize = CGSize(width: CGFloat(side(width)), height: CGFloat(side(height ?? Int(currentHeight))))
            browser.overriddenBy = agent
            await browser.settleLayout()
            output = "The page is laid out at \(await browser.viewportDescription()) now, until `nems browser viewport reset`."
            if !model.isPaneVisible(paneID) || browser.viewportSize!.width > browser.webView.superview?.bounds.width ?? .infinity {
                output += " (Larger than the pane shows: screenshots still capture all of it.)"
            }

        case .resetViewport:
            browser.viewportSize = nil
            if !browser.hasOverrides { browser.overriddenBy = nil }
            await browser.settleLayout()
            output = "Back to the pane's size: \(await browser.viewportDescription())."

        case .emulate(let scheme, let motion):
            if scheme != nil || motion != nil {
                if let scheme, !["dark", "light", "auto"].contains(scheme) {
                    throw BrowserError("--color-scheme takes dark, light or auto.")
                }
                if let motion, !["reduce", "no-preference", "auto"].contains(motion) {
                    throw BrowserError("--reduced-motion takes reduce, no-preference or auto.")
                }
                await browser.emulate(colorScheme: scheme, reducedMotion: motion)
                browser.overriddenBy = browser.hasOverrides ? agent : nil
                try? await Task.sleep(for: .milliseconds(150))
            }
            let schemeText = browser.colorScheme.map { "prefers \($0)" } ?? "color scheme follows the Mac"
            let motionText = browser.reducedMotion.map { $0 == "reduce" ? "prefers reduced motion" : "no motion preference" } ?? "motion follows the Mac"
            output = "The page \(schemeText); \(motionText)."
            if browser.reducedMotion != nil {
                output += " (Reduced motion applies to the page's prefers-reduced-motion CSS in its own stylesheets and to matchMedia.)"
            }

        case .hover(let target):
            output = try await browser.automation("hover(target)", ["target": BrowserPane.targetArgument(target)]) as? String ?? "Hovering."
            try? await Task.sleep(for: .milliseconds(150))

        case .eval(let script):
            if !browser.allowsEval, !model.isPaneVisible(paneID) {
                NSApp.requestUserAttention(.informationalRequest)
            }
            guard await browser.approveEval(script, agent: agent) else {
                throw BrowserError("the user didn't allow running this JavaScript.")
            }
            return try await browser.evaluate(script)

        case .saveState(let path):
            guard deliversFiles else { return try await BrowserState.save(browser, to: path) }
            let (data, summary) = try await BrowserState.data(of: browser, savedTo: path)
            file = data
            return summary

        case .loadState(let path):
            return try await BrowserState.load(browser, from: path)

        case .loadStateContents(let data, let path):
            return try await BrowserState.load(browser, data: data, from: path)

        case .back:
            guard browser.webView.canGoBack else { throw BrowserError("there is no page to go back to.") }
            browser.webView.goBack()
            try await browser.waitUntilLoaded(timeout: timeout)
            output = "Back at \(browser.url?.absoluteString ?? "")"

        case .forward:
            guard browser.webView.canGoForward else { throw BrowserError("there is no page to go forward to.") }
            browser.webView.goForward()
            try await browser.waitUntilLoaded(timeout: timeout)
            output = "Forward at \(browser.url?.absoluteString ?? "")"

        case .reload:
            browser.webView.reload()
            try await browser.waitUntilLoaded(timeout: timeout)
            output = "Reloaded \(browser.url?.absoluteString ?? "")"

        case .url:
            return [browser.url?.absoluteString ?? "(no page)", browser.title].filter { !$0.isEmpty }.joined(separator: "\n")
        }

        if command.snapshotAfter {
            output += "\n\n" + (try await browser.snapshotText())
        }
        return output
    }

    /// The browser pane a command is for: the one named with `--pane`, else the one in
    /// the caller's tab. `open` makes one when there is none. Also answers whether it
    /// was just made.
    /// A sandboxed caller only gets the browser in its own tab: another tab's browser has
    /// its own logins, and would reach sites its sandbox doesn't.
    private static func browserPane(for command: BrowserCommand, caller: UUID?, sandboxed: Bool) throws -> (UUID, Bool) {
        let anchor = caller.flatMap { model.paneContext($0) != nil ? $0 : nil }
        if sandboxed, anchor == nil { throw BrowserError("this pane is gone.") }
        if let handle = command.pane?.trimmingCharacters(in: .whitespaces).lowercased(), !handle.isEmpty {
            let matches = model.allPanes.filter { $0.pane.isBrowser && $0.pane.id.uuidString.lowercased().hasPrefix(handle) }
            guard matches.count == 1 else {
                throw BrowserError(matches.isEmpty ? "no browser pane \(handle)." : "\(handle) matches several panes; give more of it.")
            }
            if sandboxed, let anchor, model.browserPaneID(inTabOf: anchor) != matches[0].pane.id {
                throw BrowserError("a sandboxed pane can only drive the browser in its own tab.")
            }
            return (matches[0].pane.id, false)
        }
        if let anchor, let existing = model.browserPaneID(inTabOf: anchor) { return (existing, false) }
        // From outside Nems: the browser pane of the tab on screen.
        if anchor == nil, let tab = model.selectedTab, let existing = tab.root.panes.first(where: \.isBrowser) {
            return (existing.id, false)
        }
        guard case .open = command.verb else {
            throw BrowserError("there is no browser pane in your tab. Open one with: nems browser open <url>")
        }
        let opened = if let anchor {
            model.openBrowserPane(url: nil, beside: anchor, axis: wideAxis(anchor), focus: false, source: "agent")
        } else {
            model.openBrowserTab(url: nil, select: true, source: "agent")
        }
        guard let opened else { throw BrowserError("there is no workspace to open a browser in.") }
        return (opened, true)
    }

    /// Side by side next to a wide terminal, else below it.
    static func wideAxis(_ pane: UUID) -> SplitAxis {
        guard let size = TerminalRegistry.shared.existingTerminal(pane)?.viewport else { return .horizontal }
        return Int(size.columns) >= 2 * Int(size.rows) ? .horizontal : .vertical
    }

    /// "Claude Code", for the "Driven by" badge.
    private static func agentName(_ caller: UUID?) -> String {
        guard let caller else { return "a script" }
        let registry = TerminalRegistry.shared
        if let agent = registry.status(for: caller)?.agent { return agent }
        if let detected = registry.detectedAgents[caller] { return AgentCatalog.displayName(for: detected) }
        return "an agent"
    }
}

extension AppModel {
    /// The pane is in the tab on screen (and not hidden behind a zoomed pane).
    func isPaneVisible(_ id: UUID) -> Bool {
        guard let tab = selectedTab, tab.root.contains(id) else { return false }
        return tab.zoomedPaneID == nil || tab.zoomedPaneID == id
    }
}
