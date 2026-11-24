import AppKit
import Foundation
import NemsProtocol

/// Browser panes in tabs (spec 6.1).
extension AppModel {
    /// The page of a browser pane, made the first time it is needed.
    func browser(for pane: Pane, in workspace: Workspace) -> BrowserPane {
        if let existing = BrowserRegistry.shared.existing(pane.id) { return existing }
        let browser = BrowserRegistry.shared.pane(for: pane.id, workspaceID: workspace.id, url: pane.browser?.url)
        browser.onURLChange = { [weak self] id, url in
            self?.updatePane(id) { pane in
                if pane.browser?.url != url { pane.browser?.url = url }
            }
        }
        browser.onFocus = { [weak self] id in self?.paneFocused(id) }
        return browser
    }

    /// The browser of a pane by id, made if needed; nil when the pane isn't a browser.
    func browser(forPane id: UUID) -> BrowserPane? {
        guard let context = paneContext(id), context.pane.isBrowser else { return nil }
        return browser(for: context.pane, in: context.workspace)
    }

    /// The focused pane's page, when the focused pane is a browser.
    var focusedBrowser: BrowserPane? {
        guard let tab = selectedTab, tab.root.pane(tab.focusedPaneID)?.isBrowser == true else { return nil }
        return BrowserRegistry.shared.existing(tab.focusedPaneID)
    }

    /// The first browser pane in the tab of pane `id`.
    func browserPaneID(inTabOf id: UUID) -> UUID? {
        paneContext(id)?.tab.root.panes.first(where: \.isBrowser)?.id
    }

    /// Splits pane `target` (the focused pane when nil) with a browser pane showing
    /// `url`, and returns it. Side by side unless `axis` says otherwise.
    @discardableResult
    func openBrowserPane(url: String?, beside target: UUID? = nil, axis: SplitAxis = .horizontal, focus: Bool = true, source: String = "user") -> UUID? {
        guard let location = target.flatMap({ location(ofPane: $0) }) ?? selectedLocation else { return nil }
        Analytics.track("browser_pane_opened", ["source": source, "as": "pane"])
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        let source = target ?? tab.focusedPaneID
        var pane = Pane(workingDirectory: tab.root.pane(source)?.workingDirectory ?? state.workspaces[location.workspace].path)
        pane.browser = BrowserPage(url: url ?? "")
        state.workspaces[location.workspace].tabs[location.tab].root = tab.root.splitting(source, axis: axis, with: pane)
        state.workspaces[location.workspace].tabs[location.tab].zoomedPaneID = nil
        _ = browser(for: pane, in: state.workspaces[location.workspace])
        if focus {
            state.workspaces[location.workspace].tabs[location.tab].focusedPaneID = pane.id
            focusSelectedPaneSoon()
        }
        return pane.id
    }

    /// Opens a tab with a browser pane in it (in the selected workspace when nil).
    @discardableResult
    func openBrowserTab(url: String?, workspace workspaceID: UUID? = nil, select: Bool = true, source: String = "user") -> UUID? {
        guard let w = workspaceID.flatMap({ id in state.workspaces.firstIndex { $0.id == id } })
            ?? selectedWorkspace.flatMap({ selected in state.workspaces.firstIndex { $0.id == selected.id } }) else { return nil }
        Analytics.track("browser_pane_opened", ["source": source, "as": "tab"])
        var pane = Pane(workingDirectory: state.workspaces[w].path)
        pane.browser = BrowserPage(url: url ?? "")
        let tab = TerminalTab(pane: pane)
        state.workspaces[w].tabs.append(tab)
        _ = browser(for: pane, in: state.workspaces[w])
        if select {
            state.workspaces[w].selectedTabID = tab.id
            state.selectedWorkspaceID = state.workspaces[w].id
            focusSelectedPaneSoon()
        }
        return pane.id
    }

    /// Opens `url` in the focused tab's browser pane, or in a new one beside the focused
    /// pane ("Open in pane" for a dev server).
    func openInBrowserPane(_ url: String, beside paneID: UUID? = nil) {
        let anchor = paneID ?? selectedTab?.focusedPaneID
        if let anchor, let existing = browserPaneID(inTabOf: anchor), let browser = browser(forPane: existing) {
            browser.load(url)
            revealPane(existing)
        } else {
            openBrowserPane(url: url, beside: anchor)
        }
    }

    /// A short title for a browser pane: its page's title, else its host.
    func browserTitle(_ id: UUID) -> String? {
        guard let context = paneContext(id), context.pane.isBrowser else { return nil }
        let browser = BrowserRegistry.shared.existing(id)
        if let title = browser?.title, !title.isEmpty { return title }
        let address = browser?.url?.absoluteString ?? context.pane.browser?.url ?? ""
        return URL(string: address)?.host() ?? (address.isEmpty ? "New Page" : address)
    }
}

/// Showing an agent a picture (an annotated page).
extension AppModel {
    /// The agent of a tab, to send it something: the focused pane when it runs an agent,
    /// else the first pane that does.
    func agentPane(inTab tabID: UUID) -> UUID? {
        guard let tab = state.workspaces.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }) else { return nil }
        if registry.status(for: tab.focusedPaneID) != nil { return tab.focusedPaneID }
        return tab.root.panes.first { registry.status(for: $0.id) != nil }?.id
    }

    static func putImageOnPasteboard(_ png: Data) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        // Some readers only take TIFF (Ghostty's image paste, older tools).
        if let tiff = NSImage(data: png)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        pasteboard.writeObjects([item])
    }

    /// Puts `png` into the prompt of the agent in `pane`, without submitting it, and
    /// switches to that pane so the user says what to do with it. Claude Code and Codex
    /// read an image from the clipboard on Ctrl+V (as when the user pastes one); other
    /// agents get the path of a file they can read, sandboxed or not (the temporary
    /// folder is under /private/var/folders).
    func sendImage(_ png: Data, toAgent pane: UUID) {
        let agent = registry.status(for: pane)?.agent
        if agent == "Claude Code" || agent == "Codex" {
            Self.putImageOnPasteboard(png)
            ServerClient.shared.sendInput(from: pane, Data([0x16]))
        } else {
            let folder = FileManager.default.temporaryDirectory.appending(path: "nems-annotations", directoryHint: .isDirectory)
            let stamp = Date.now.formatted(.verbatim("\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: .current))
            let name = "annotation-\(stamp).png"
            let file = folder.appending(path: name)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: file)
            } catch {
                return
            }
            ServerClient.shared.send(.typeText(id: pane, text: file.path + " ", submit: false))
        }
        revealPane(pane)
    }
}
