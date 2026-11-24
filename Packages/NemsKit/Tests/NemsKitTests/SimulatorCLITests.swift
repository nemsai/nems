import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

/// `nems sim …`: what each command asks the app.
struct SimulatorCLITests {
    @Test func parsesEachCommand() throws {
        #expect(try NemsCLIMain.simulatorCommand(["list"]) == SimulatorCommand(verb: .list))
        #expect(try NemsCLIMain.simulatorCommand(["ls"]) == SimulatorCommand(verb: .list))
        #expect(try NemsCLIMain.simulatorCommand(["device"]) == SimulatorCommand(verb: .device))
        #expect(try NemsCLIMain.simulatorCommand(["open"]) == SimulatorCommand(verb: .open(device: nil)))
        #expect(try NemsCLIMain.simulatorCommand(["boot"]) == SimulatorCommand(verb: .open(device: nil)))
    }

    @Test func aDeviceNameMayBeUnquoted() throws {
        #expect(try NemsCLIMain.simulatorCommand(["open", "iPhone", "17", "Pro"]) == SimulatorCommand(verb: .open(device: "iPhone 17 Pro")))
        #expect(try NemsCLIMain.simulatorCommand(["open", "iPad Air 13-inch (M4)"]) == SimulatorCommand(verb: .open(device: "iPad Air 13-inch (M4)")))
        #expect(try NemsCLIMain.simulatorCommand(["open", "  "]) == SimulatorCommand(verb: .open(device: nil)))
    }

    @Test func refusesWhatItDoesntKnow() {
        #expect(throws: NemsCLIMain.UsageError.self) { try NemsCLIMain.simulatorCommand([]) }
        #expect(throws: NemsCLIMain.UsageError.self) { try NemsCLIMain.simulatorCommand(["tap", "10", "20"]) }
        #expect(throws: NemsCLIMain.UsageError.self) { try NemsCLIMain.simulatorCommand(["device", "extra"]) }
        #expect(throws: NemsCLIMain.UsageError.self) { try NemsCLIMain.simulatorCommand(["list", "extra"]) }
    }

    @Test func openWaitsLongEnoughToBoot() {
        #expect(SimulatorCommand(verb: .open(device: nil)).replyDeadline >= 120)
        #expect(SimulatorCommand(verb: .device).replyDeadline < SimulatorCommand(verb: .open(device: nil)).replyDeadline)
    }

    /// A sandboxed pane may ask: the app holds it to its own tab.
    @Test func passesTheSandboxUnchanged() throws {
        let action = AgentControlAction.simulator(SimulatorCommand(verb: .open(device: "iPhone 17")))
        let policy = SandboxPolicy(workspace: "/w", writablePaths: [], network: .off, allowedHosts: [])
        #expect(try NemsServer.checkedForSandbox(action, policy: policy).get() == action)
    }

    @Test func roundTripsOnTheWire() throws {
        let request = AgentControlRequest(caller: UUID(), action: .simulator(SimulatorCommand(verb: .open(device: "iPad"))))
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(AgentControlRequest.self, from: data) == request)
    }
}
