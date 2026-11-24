import Foundation
import NemsProtocol

/// Answers `nems sim …` (and the `sim_*` MCP tools): which simulator is in the agent's
/// tab, and putting one there. Agents tap, type and read it through Xcode's own tools
/// (`xcrun mcpbridge`); what they do shows live in the pane.
enum SimulatorControl {
    private static var model: AppModel { AppModel.shared }

    private struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// One device, as `--json` prints it.
    private struct DeviceInfo: Encodable {
        let udid: String
        let name: String
        let state: String
        let runtime: String
        /// In the caller's tab.
        let inYourTab: Bool
    }

    static func perform(_ command: SimulatorCommand, caller: UUID?, sandboxed: Bool, json: Bool) async -> AgentControlReply {
        do {
            return try await answer(command, caller: caller, sandboxed: sandboxed, json: json)
        } catch let failure as Failure {
            return .failure(failure.message)
        } catch {
            return .failure("\(error)")
        }
    }

    private static func answer(_ command: SimulatorCommand, caller: UUID?, sandboxed: Bool, json: Bool) async throws -> AgentControlReply {
        let anchor = caller.flatMap { model.paneContext($0) != nil ? $0 : nil }
        // A sandboxed pane only reaches the simulator in its own tab.
        if sandboxed, anchor == nil { throw Failure("this pane is gone.") }
        let tabPane = anchor.flatMap(model.simulatorPaneID(inTabOf:))
            // From outside Nems: the simulator of the tab on screen.
            ?? (anchor == nil ? model.selectedTab?.root.panes.first(where: \.isSimulator)?.id : nil)

        switch command.verb {
        case .list:
            let devices = try await SimulatorCatalog.shared.current()
            let tabUDID = tabPane.flatMap { model.paneContext($0)?.pane.simulator?.udid }
            if json {
                return try encode(devices.map { info($0, inTab: $0.udid == tabUDID) })
            }
            guard !devices.isEmpty else { return AgentControlReply(output: "No iOS simulators are installed. Add one in Xcode › Settings › Components.") }
            let rows = devices.map { device in
                "\(device.udid)  \(device.name) (\(device.runtime))  \(device.state)\(device.udid == tabUDID ? "  ← your tab" : "")"
            }
            return AgentControlReply(output: rows.joined(separator: "\n"))

        case .device:
            guard let tabPane, let page = model.paneContext(tabPane)?.pane.simulator else {
                throw Failure("there is no simulator in your tab. Open one with: nems sim open [<device>]")
            }
            let device = try? await SimulatorCatalog.shared.current().first { $0.udid == page.udid }
            if json {
                return try encode(DeviceInfo(udid: page.udid, name: device?.name ?? page.name, state: device?.state ?? "Unknown", runtime: device?.runtime ?? "", inYourTab: true))
            }
            return AgentControlReply(output: "\(page.udid)  \(device?.name ?? page.name)\(device.map { " (\($0.runtime))  \($0.state)" } ?? "")")

        case .open(let query):
            let devices = try await SimulatorCatalog.shared.current()
            let current = tabPane.flatMap { model.paneContext($0)?.pane.simulator }
            let device: SimulatorDevice
            if let query {
                do { device = try SimulatorService.match(query, in: devices) } catch let error as SimulatorService.Failure { throw Failure(error.description) }
            } else if let current, let known = devices.first(where: { $0.udid == current.udid }) {
                device = known
            } else if let preferred = SimulatorService.preferred(in: devices) {
                device = preferred
            } else {
                throw Failure("no iOS simulators are installed. Add one in Xcode › Settings › Components.")
            }
            let page = SimulatorPage(udid: device.udid, name: device.name)
            let pane = try show(page, tabPane: tabPane, anchor: anchor, sandboxed: sandboxed)
            if !device.isBooted {
                do { try await SimulatorService.boot(device.udid) } catch { throw Failure("couldn't boot \(device.name): \(error)") }
                SimulatorRegistry.shared.existing(pane)?.start()
            }
            if json {
                return try encode(DeviceInfo(udid: device.udid, name: device.name, state: "Booted", runtime: device.runtime, inYourTab: true))
            }
            return AgentControlReply(output: """
            \(device.name) (\(device.runtime)) is booted and showing in Nems.
            UDID: \(device.udid)
            Drive it with Xcode's MCP tools: DeviceInteractionStartSession with deviceIdentifier "\(device.udid)", then DeviceInteractionSynthesize. Build and install with: xcodebuild -destination id=\(device.udid) …, then xcrun simctl install \(device.udid) <app> and xcrun simctl launch \(device.udid) <bundle id>.
            """)
        }
    }

    /// Shows `page` in the caller's tab: in its simulator pane (switching device), else in
    /// a new pane beside the caller. A device already in another tab's pane moves here,
    /// unless the caller is sandboxed.
    private static func show(_ page: SimulatorPage, tabPane: UUID?, anchor: UUID?, sandboxed: Bool) throws -> UUID {
        if let elsewhere = model.simulatorPaneID(showing: page.udid), elsewhere != tabPane {
            guard !sandboxed else { throw Failure("\(page.name) is showing in another tab. A sandboxed pane can only use a simulator in its own tab: pick another device.") }
            if tabPane == nil, anchor == nil { return elsewhere }
            model.closePane(elsewhere)
        }
        if let tabPane {
            if let session = model.simulatorSession(forPane: tabPane), session.udid != page.udid {
                session.switchTo(page)
            }
            return tabPane
        }
        let opened = if let anchor {
            model.openSimulatorPane(page, beside: anchor, axis: BrowserControl.wideAxis(anchor), focus: false, source: "agent")
        } else {
            model.openSimulatorTab(page, select: true, source: "agent")
        }
        guard let opened else { throw Failure("there is no workspace to open a simulator in.") }
        return opened
    }

    private static func info(_ device: SimulatorDevice, inTab: Bool) -> DeviceInfo {
        DeviceInfo(udid: device.udid, name: device.name, state: device.state, runtime: device.runtime, inYourTab: inTab)
    }

    private static func encode(_ value: some Encodable) throws -> AgentControlReply {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return AgentControlReply(output: String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
