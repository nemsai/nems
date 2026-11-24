import Foundation
import NemsProtocol

/// `nems sim …`: the iOS Simulator pane of the agent's tab. Agents tap, type and read
/// the screen through Xcode's tools (`xcrun mcpbridge`); this says which simulator to
/// give them, and puts one on screen.
extension NemsCLIMain {
    static let simulatorUsage = """
    nems sim — the iOS Simulator pane of your tab.

      open [<device>]   Show a simulator in a pane next to yours, booting it if needed:
                        <device> is a UDID or a name ("iPhone 17 Pro", "iPad Air");
                        without one, your tab's simulator, else the newest iPhone.
      device            The UDID and name of your tab's simulator.
      list              The simulators installed with Xcode.

    Tap, type and read the screen with Xcode's tools (MCP server `xcrun mcpbridge`):
    DeviceInteractionStartSession with deviceIdentifier = the UDID from `nems sim device`,
    then DeviceInteractionSynthesize. What they do shows live in the Nems pane.
    """

    static func simulator(_ arguments: [String], json: Bool) throws {
        guard let verb = arguments.first, !["help", "-h", "--help"].contains(verb) else {
            print(simulatorUsage)
            exit(arguments.isEmpty ? 2 : 0)
        }
        let command = try simulatorCommand(arguments)
        finish(try request(.simulator(command), json: json, waitingUpTo: command.replyDeadline))
    }

    /// The command for `nems sim <arguments>`.
    static func simulatorCommand(_ arguments: [String]) throws -> SimulatorCommand {
        guard let verb = arguments.first else { throw UsageError("nems sim open|device|list") }
        let rest = Array(arguments.dropFirst())
        switch verb {
        case "list", "ls":
            guard rest.isEmpty else { throw UsageError("nems sim list takes no arguments") }
            return SimulatorCommand(verb: .list)
        case "device":
            guard rest.isEmpty else { throw UsageError("nems sim device takes no arguments") }
            return SimulatorCommand(verb: .device)
        case "open", "boot", "show":
            let name = rest.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return SimulatorCommand(verb: .open(device: name.isEmpty ? nil : name))
        default:
            throw UsageError("unknown command “\(verb)” for nems sim. Run `nems sim help`.")
        }
    }
}

extension SimulatorCommand {
    /// Booting a simulator for the first time can take a minute or two.
    var replyDeadline: TimeInterval {
        if case .open = verb { return 300 }
        return 60
    }
}
