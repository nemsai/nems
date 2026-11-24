import AppKit
import Foundation

/// iOS Simulator panes in tabs. Mac only: never sent to paired devices.
extension AppModel {
    /// The session of a simulator pane, made the first time it is needed; nil when the
    /// pane isn't a simulator.
    func simulatorSession(forPane id: UUID) -> SimulatorSession? {
        if let existing = SimulatorRegistry.shared.existing(id) { return existing }
        guard let page = paneContext(id)?.pane.simulator else { return nil }
        let session = SimulatorRegistry.shared.session(for: id, page: page)
        session.onDeviceChange = { [weak self] id, page in
            self?.updatePane(id) { pane in
                if pane.simulator != page { pane.simulator = page }
            }
        }
        session.onFocus = { [weak self] id in self?.paneFocused(id) }
        return session
    }

    /// The first simulator pane in the tab of pane `id`.
    func simulatorPaneID(inTabOf id: UUID) -> UUID? {
        paneContext(id)?.tab.root.panes.first(where: \.isSimulator)?.id
    }

    /// The pane already showing this simulator, if one does: a device shows in one pane.
    func simulatorPaneID(showing udid: String) -> UUID? {
        allPanes.first { $0.pane.simulator?.udid.caseInsensitiveCompare(udid) == .orderedSame }?.pane.id
    }

    /// Splits pane `target` (the focused pane when nil) with a pane showing `device`,
    /// and returns it. Side by side unless `axis` says otherwise.
    @discardableResult
    func openSimulatorPane(_ device: SimulatorPage, beside target: UUID? = nil, axis: SplitAxis = .horizontal, focus: Bool = true, source: String = "user") -> UUID? {
        guard let location = target.flatMap({ location(ofPane: $0) }) ?? selectedLocation else { return nil }
        Analytics.track("simulator_pane_opened", ["source": source, "as": "pane"])
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        let source = target ?? tab.focusedPaneID
        var pane = Pane(workingDirectory: tab.root.pane(source)?.workingDirectory ?? state.workspaces[location.workspace].path)
        pane.simulator = device
        state.workspaces[location.workspace].tabs[location.tab].root = tab.root.splitting(source, axis: axis, with: pane)
        state.workspaces[location.workspace].tabs[location.tab].zoomedPaneID = nil
        _ = simulatorSession(forPane: pane.id)
        if focus {
            state.workspaces[location.workspace].tabs[location.tab].focusedPaneID = pane.id
            focusSelectedPaneSoon()
        }
        return pane.id
    }

    /// Opens a tab with a simulator pane in it (in the selected workspace when nil).
    @discardableResult
    func openSimulatorTab(_ device: SimulatorPage, workspace workspaceID: UUID? = nil, select: Bool = true, source: String = "user") -> UUID? {
        guard let w = workspaceID.flatMap({ id in state.workspaces.firstIndex { $0.id == id } })
            ?? selectedWorkspace.flatMap({ selected in state.workspaces.firstIndex { $0.id == selected.id } }) else { return nil }
        Analytics.track("simulator_pane_opened", ["source": source, "as": "tab"])
        var pane = Pane(workingDirectory: state.workspaces[w].path)
        pane.simulator = device
        let tab = TerminalTab(pane: pane)
        state.workspaces[w].tabs.append(tab)
        _ = simulatorSession(forPane: pane.id)
        if select {
            state.workspaces[w].selectedTabID = tab.id
            state.selectedWorkspaceID = state.workspaces[w].id
            focusSelectedPaneSoon()
        }
        return pane.id
    }

    /// From the menus: a pane (or tab) with the preferred simulator, or the pane already
    /// showing it.
    func openSimulator(asTab: Bool) {
        Task {
            let devices: [SimulatorDevice]
            do {
                devices = try await SimulatorCatalog.shared.current()
            } catch {
                presentSimulatorProblem("\(error)")
                return
            }
            guard let device = SimulatorService.preferred(in: devices) else {
                presentSimulatorProblem("No iOS simulators are installed. Add one in Xcode › Settings › Components.")
                return
            }
            if let existing = simulatorPaneID(showing: device.udid) {
                revealPane(existing)
                return
            }
            let page = SimulatorPage(udid: device.udid, name: device.name)
            if asTab { openSimulatorTab(page) } else { openSimulatorPane(page) }
        }
    }

    private func presentSimulatorProblem(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Can't open the iOS Simulator"
        alert.informativeText = message
        alert.runModal()
    }

    /// A short title for a simulator pane: its device's name.
    func simulatorTitle(_ id: UUID) -> String? {
        guard let page = paneContext(id)?.pane.simulator else { return nil }
        return SimulatorRegistry.shared.existing(id)?.name ?? page.name
    }
}

