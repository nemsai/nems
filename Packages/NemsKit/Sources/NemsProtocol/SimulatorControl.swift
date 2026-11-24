import Foundation

/// What `nems sim …` asks about the iOS Simulator pane of the agent's tab. Agents tap
/// and type through Xcode's own tools (`xcrun mcpbridge`, DeviceInteraction…); these
/// tell them which simulator that is, and put one on screen.
public enum SimulatorVerb: Codable, Sendable, Equatable {
    /// The simulators installed with Xcode.
    case list
    /// The simulator shown in the caller's tab: its UDID and name.
    case device
    /// Shows a simulator in a pane next to the caller, booting it if needed: the one
    /// named (a UDID or a name like "iPhone 17 Pro"), else the tab's, else the newest
    /// iPhone.
    case open(device: String?)
}

public struct SimulatorCommand: Codable, Sendable, Equatable {
    public var verb: SimulatorVerb

    public init(verb: SimulatorVerb) {
        self.verb = verb
    }
}
