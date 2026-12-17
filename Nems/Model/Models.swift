import Foundation
import NemsProtocol

/// Settings a group shares with its workspaces. `nil` means "inherit": a workspace
/// falls back to its group, a group falls back to the app default.
struct SharedSettings: Codable, Equatable {
    var environment: [String: String]?
    var isMuted: Bool?
    var keepAwake: KeepAwakeMode?
    var defaultAgent: String?
    var colorHex: String?
    /// Command history (saving, suggestions and ⌃R search); nil inherits, default on.
    var history: Bool?
    /// Terminal color theme for this workspace or group; nil uses the app's.
    var terminalTheme: String?
    /// Output and commands are kept for Find Everywhere; nil inherits, default on.
    var searchableHistory: Bool?
    /// New panes run sandboxed (spec 5.1); nil inherits, default off.
    var sandbox: Bool?
    var sandboxNetwork: SandboxPolicy.Network?
    /// Hosts and paths allowed on top of the defaults (and of the group's).
    var sandboxHosts: [String]?
    /// Writable folders from before rules existed; read as read & write rules.
    var sandboxPaths: [String]?
    /// Reading everywhere, or only the pane's folder, the defaults and the rules.
    var sandboxReads: SandboxPolicy.ReadAccess?
    /// Writing only in the pane's folder (and the rules), or anywhere.
    var sandboxWrites: SandboxPolicy.WriteAccess?
    /// What may be read or written where (see `SandboxRule`); a workspace's rule replaces
    /// its group's rule for the same path.
    var sandboxRules: [SandboxRule]?
    /// Where the sandbox settings come from: these fields (custom), or a shared profile;
    /// nil inherits the group's choice.
    var sandboxSource: SandboxSource?

    /// Layers `self` over `parent`: values set here win.
    func inheriting(from parent: SharedSettings) -> SharedSettings {
        SharedSettings(
            environment: (parent.environment ?? [:]).merging(environment ?? [:]) { _, own in own },
            isMuted: isMuted ?? parent.isMuted,
            keepAwake: keepAwake ?? parent.keepAwake,
            defaultAgent: defaultAgent ?? parent.defaultAgent,
            colorHex: colorHex ?? parent.colorHex,
            history: history ?? parent.history,
            terminalTheme: terminalTheme ?? parent.terminalTheme,
            searchableHistory: searchableHistory ?? parent.searchableHistory,
            sandbox: sandbox ?? parent.sandbox,
            sandboxNetwork: sandboxNetwork ?? parent.sandboxNetwork,
            sandboxHosts: Self.union(parent.sandboxHosts, sandboxHosts),
            sandboxPaths: Self.union(parent.sandboxPaths, sandboxPaths),
            sandboxReads: sandboxReads ?? parent.sandboxReads,
            sandboxWrites: sandboxWrites ?? parent.sandboxWrites,
            sandboxRules: SandboxRule.merged(parent.sandboxRules, sandboxRules),
            sandboxSource: sandboxSource ?? parent.sandboxSource
        )
    }

    private static func union(_ lhs: [String]?, _ rhs: [String]?) -> [String]? {
        guard lhs != nil || rhs != nil else { return nil }
        var seen = Set<String>()
        return ((lhs ?? []) + (rhs ?? [])).filter { seen.insert($0).inserted }
    }
}

/// Keep-awake modes; the behavior itself arrives with spec 1.7.
enum KeepAwakeMode: String, Codable, CaseIterable, Identifiable {
    case off, on, untilAgentsFinish, automatic
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .on: "On"
        case .untilAgentsFinish: "Until agents finish"
        case .automatic: "Automatic"
        }
    }
}

/// An optional level above workspaces ("Client A", "Personal").
struct WorkspaceGroup: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var isCollapsed = false
    var settings = SharedSettings()
}

/// One project folder, usually a repository.
struct Workspace: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var path: String
    var colorHex: String
    var groupID: UUID?
    var tabs: [TerminalTab] = []
    var selectedTabID: UUID?
    var settings = SharedSettings()
    /// Its own picture instead of the colored initial (`WorkspaceIconStore`); nil: none.
    var iconID: String?

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    var initial: String { name.first.map { String($0).uppercased() } ?? "?" }
}

/// One task inside a workspace, with its own panes.
struct TerminalTab: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Set when the user renames the tab; otherwise the title follows the terminal.
    var customTitle: String?
    var isPinned = false
    var root: PaneNode
    var focusedPaneID: UUID
    var zoomedPaneID: UUID?
    /// While on, typing in any pane is sent to every pane of the tab.
    var isBroadcasting = false
    /// The panel open beside this tab's panes, if any: each tab keeps its own.
    var sidePanel: SidePanel?

    init(pane: Pane) {
        root = .leaf(pane)
        focusedPaneID = pane.id
    }
}

/// What can open beside a tab's panes.
enum SidePanel: String, Codable {
    case code
    case notes
    case tasks
}

/// A terminal in a tab. Its id is also the id of the session in the background server.
struct Pane: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Last known working directory, used to recreate the shell after a reboot.
    var workingDirectory: String
    /// Command the pane was started with; nil for a plain shell.
    var command: String?
    var fontSize: Float?
    /// What was running in the pane, kept to offer it again after a reboot.
    var running: RunningCommand?
    /// A command the user chose not to restart yet ("Not now"); shown as a banner.
    var restartOffer: RunningCommand?
    /// The pane whose agent started this one with `nems run`; its helper's report goes
    /// back there, and the agents panel shows the two linked.
    var parentPaneID: UUID?
    /// Runs sandboxed whatever the workspace says; nil follows the workspace.
    var sandboxed: Bool?
    /// Set for a browser pane (spec 6.1): a web page instead of a terminal. A browser
    /// pane has no session in the server.
    var browser: BrowserPage?
    /// Set for an iOS Simulator pane: a simulator's screen instead of a terminal. Mac
    /// only: never shown on a paired iPhone or iPad. Has no session in the server.
    var simulator: SimulatorPage?
    /// Folded away to a rail or a header row; it keeps its place in the split and its
    /// process keeps running. Nil (from older saves) is shown.
    var isHidden: Bool?
    /// Set for a Tasks board pane (a Tasks tab): a project's board instead of a
    /// terminal. Has no session in the server.
    var tasksBoard: TasksBoardPage?
    /// The task the agent in this pane works on ("Work on this"): its key shows on the pane.
    var taskID: String?

    var isBrowser: Bool { browser != nil }
    var hidden: Bool { isHidden == true }
    var isSimulator: Bool { simulator != nil }
    var isTasksBoard: Bool { tasksBoard != nil }
    /// Shown on this Mac only, never on a paired iPhone or iPad.
    var isMacOnly: Bool { simulator != nil || tasksBoard != nil }
    /// A terminal, with a session in the server: not a browser, simulator or board.
    var isTerminal: Bool { browser == nil && simulator == nil && tasksBoard == nil }
}

/// Which project a Tasks board shows, and how.
struct TasksBoardPage: Codable, Equatable {
    var projectID: String?
    var isList: Bool?
}

/// What a browser pane shows, saved so it comes back after a relaunch.
struct BrowserPage: Codable, Equatable {
    var url: String
}

/// Which simulator a simulator pane shows, saved so it comes back after a relaunch.
struct SimulatorPage: Codable, Equatable {
    var udid: String
    /// As Xcode names it ("iPhone 17 Pro"), shown until the simulator is found again.
    var name: String
}

enum SplitAxis: String, Codable {
    /// Panes side by side.
    case horizontal
    /// Panes stacked top to bottom.
    case vertical
}

/// Layout of a tab: a binary tree of splits with panes at the leaves.
indirect enum PaneNode: Codable, Equatable {
    case leaf(Pane)
    case split(id: UUID, axis: SplitAxis, ratio: Double, first: PaneNode, second: PaneNode)
}

/// A closed tab kept so it can be reopened with its layout.
struct ClosedTab: Codable, Equatable {
    var workspaceID: UUID
    var tab: TerminalTab
    var index: Int
    /// Until when its sessions are kept, paused, so reopening it brings back what ran
    /// there; nil once they ended (reopening starts new shells).
    var liveUntil: Date?
}

/// Everything saved to `state.json`.
/// Where a workspace's (or group's) sandbox settings come from.
enum SandboxSource: Codable, Equatable, Hashable {
    /// Its own: `SharedSettings.sandbox…`, layered over the group's.
    case custom
    /// A profile shared with other workspaces (`AppState.sandboxProfiles`).
    case profile(UUID)
}

/// The sandbox part of the settings: what a sandboxed pane may read and reach.
struct SandboxSettings: Codable, Equatable {
    var network: SandboxPolicy.Network?
    var readAccess: SandboxPolicy.ReadAccess?
    var writeAccess: SandboxPolicy.WriteAccess?
    /// On top of the default hosts.
    var hosts: [String]?
    var rules: [SandboxRule]?
}

/// Named sandbox settings that workspaces and groups can share: editing the profile
/// changes them all.
struct SandboxProfile: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var settings = SandboxSettings()
}

struct AppState: Codable, Equatable {
    static let currentVersion = 1

    var version = AppState.currentVersion
    var groups: [WorkspaceGroup] = []
    var workspaces: [Workspace] = []
    var selectedWorkspaceID: UUID?
    var closedTabs: [ClosedTab] = []
    var sidebarWidth: Double = 264
    /// Width of the notes panel, in points.
    var notePanelWidth: Double?
    var reviewPanelWidth: Double?
    var tasksPanelWidth: Double?
    /// "Always restart" and "Never ask" choices for commands after a reboot.
    var restartRules: [RestartRule]?
    /// Sandbox profiles shared across workspaces (spec 5.1).
    var sandboxProfiles: [SandboxProfile]?
    /// When the app last confirmed what each pane was running.
    var lastAliveAt: Date?
}
