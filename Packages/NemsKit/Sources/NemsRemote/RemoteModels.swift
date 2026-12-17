import Foundation
import CryptoKit
import NemsProtocol

// What the Mac tells a paired iPhone or iPad (spec 7). Everything here is plain data,
// encoded as JSON inside the encrypted channel; terminal bytes travel separately
// (`RemotePacket.terminal`).

/// The Mac as a device sees it: the header of every screen ("MacBook Pro · Awake").
public struct RemoteMacInfo: Codable, Sendable, Equatable {
    /// Stable across launches; the same as in the pairing invitation.
    public var id: UUID
    /// The computer's name, e.g. "Jamie's MacBook Pro".
    public var name: String
    /// Model family for the icon, e.g. "MacBookPro18,1".
    public var model: String?
    public var keepAwake: RemoteKeepAwake
    /// What this device may do.
    public var access: RemoteAccess
    /// The Nems app is open (layout changes, notes and code need it); sessions run either way.
    public var isAppRunning: Bool
    /// What this Mac can do; nil from Macs that predate the list (see `supports`).
    public var features: Set<RemoteFeature>?
    /// Answers sent to agents from paired devices this week; nil from older Macs.
    public var answersThisWeek: Int?
    /// This Mac's id on the relay now; a device saved with another one (the Mac
    /// registered again) signs in to the relay again. Nil: not registered, or older Macs.
    public var relayHostID: String?
    /// Connected to the relay now: a Pro device on this network can sign in to it.
    public var isAnywhereReady: Bool?
    /// Where it is on its networks now; the saved ones go stale as addresses change.
    public var endpoints: [PairingInvitation.Endpoint]?

    public init(id: UUID, name: String, model: String? = nil, keepAwake: RemoteKeepAwake = .init(), access: RemoteAccess = .readOnly, isAppRunning: Bool = false, features: Set<RemoteFeature>? = RemoteFeature.offeredByThisBuild, answersThisWeek: Int? = nil, relayHostID: String? = nil) {
        self.id = id
        self.name = name
        self.model = model
        self.keepAwake = keepAwake
        self.access = access
        self.isAppRunning = isAppRunning
        self.features = features
        self.answersThisWeek = answersThisWeek
        self.relayHostID = relayHostID
    }
}

/// Set per device on the Mac (spec 7.3, safety).
public enum RemoteAccess: String, Codable, Sendable, CaseIterable {
    /// Watch everything; type nothing.
    case readOnly
    /// Type, run commands, open and close tabs, change keep-awake.
    case full

    /// A level from a newer Mac reads as watch-only: never more than it was given.
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .readOnly
    }
}

/// Keep-awake on the Mac (spec 1.7, 7.4).
public struct RemoteKeepAwake: Codable, Sendable, Equatable {
    public enum Mode: Codable, Sendable, Equatable, Hashable {
        case off
        case indefinitely
        case untilAgentsFinish
        case until(Date)
        /// While any agent is working.
        case automatic
    }

    public var mode: Mode
    /// Display text, e.g. "Until agents finish" or "Until 21:51".
    public var summary: String

    public init(mode: Mode = .off, summary: String = "Off") {
        self.mode = mode
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey { case mode, summary }

    /// A mode from a newer Mac reads as off; `summary` still says what it is.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? container.decode(Mode.self, forKey: .mode)) ?? .off
        summary = (try? container.decode(String.self, forKey: .summary)) ?? ""
    }
}

// MARK: - Overview

/// Everything the workspace and agent screens show, in one value. Sent whole when it
/// changes; it is small (names, ids and states, no output).
public struct RemoteOverview: Codable, Sendable, Equatable {
    public var mac: RemoteMacInfo
    /// Sidebar groups ("CLIENT A"), in order. Workspaces outside a group have none.
    @LossyArray public var groups: [RemoteGroup]
    /// In sidebar order.
    @LossyArray public var workspaces: [RemoteWorkspace]
    /// When the Mac made this overview.
    public var updatedAt: Date

    public init(mac: RemoteMacInfo, groups: [RemoteGroup] = [], workspaces: [RemoteWorkspace] = [], updatedAt: Date = Date()) {
        self.mac = mac
        self.groups = groups
        self.workspaces = workspaces
        self.updatedAt = updatedAt
    }

    /// Every pane running an agent, "needs you" first, then by how long it has been in
    /// its state: the Agents tab and the "Needs you" card.
    public var agents: [RemoteAgentEntry] {
        var entries: [RemoteAgentEntry] = []
        for workspace in workspaces {
            for tab in workspace.tabs {
                for pane in tab.panes {
                    guard let agent = pane.terminal?.agent else { continue }
                    entries.append(RemoteAgentEntry(workspaceID: workspace.id, workspaceName: workspace.name, tabID: tab.id, tabTitle: tab.title, paneID: pane.id, status: agent,
                                                     parentPaneID: pane.parentPaneID))
                }
            }
        }
        return entries.sorted { lhs, rhs in
            if lhs.status.state.urgency != rhs.status.state.urgency { return lhs.status.state.urgency > rhs.status.state.urgency }
            return lhs.status.since < rhs.status.since
        }
    }

    public func pane(_ id: UUID) -> RemotePane? {
        for workspace in workspaces {
            for tab in workspace.tabs {
                if let pane = tab.panes.first(where: { $0.id == id }) { return pane }
            }
        }
        return nil
    }
}

public struct RemoteGroup: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

public struct RemoteWorkspace: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    /// The icon's color, "#2F6E5E".
    public var colorHex: String
    public var path: String
    public var branch: String?
    public var groupID: UUID?
    /// In tab bar order.
    @LossyArray public var tabs: [RemoteTab]
    public var selectedTabID: UUID?
    /// The colors its terminals use on the Mac (programs pick their own colors to suit
    /// them, so the phone draws them the same). Nil from older Macs.
    public var terminalColors: RemoteTerminalColors?
    /// The workspace's icon, by its content (`WorkspaceIcon.id`): the phone keeps icons it
    /// has and asks for one (`workspaceIcon`) only when this changes. Nil: no icon, or
    /// older Macs.
    public var iconID: String?

    public init(id: UUID, name: String, colorHex: String, path: String, branch: String? = nil, groupID: UUID? = nil, tabs: [RemoteTab] = [], selectedTabID: UUID? = nil, terminalColors: RemoteTerminalColors? = nil, iconID: String? = nil) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.path = path
        self.branch = branch
        self.groupID = groupID
        self.tabs = tabs
        self.selectedTabID = selectedTabID
        self.terminalColors = terminalColors
        self.iconID = iconID
    }
}

/// A workspace's icon, named by what's in it, so the same picture always has the same id
/// and a changed one a new id.
public enum WorkspaceIcon {
    /// The first 32 hex digits of the PNG's SHA-256.
    public static func id(of png: Data) -> String {
        String(sha256Hex(png).prefix(32))
    }

    /// Only ids `id(of:)` could have made: safe to use as a file name.
    public static func isValidID(_ id: String) -> Bool {
        id.count == 32 && id.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A terminal color theme, as "#RRGGBB" strings.
public struct RemoteTerminalColors: Codable, Sendable, Equatable, Hashable {
    public var background: String
    public var foreground: String
    public var cursor: String?
    public var cursorText: String?
    public var selectionBackground: String?
    public var selectionForeground: String?
    /// ANSI colors 0–15.
    public var palette: [String]

    public init(background: String, foreground: String, cursor: String? = nil, cursorText: String? = nil, selectionBackground: String? = nil, selectionForeground: String? = nil, palette: [String]) {
        self.background = background
        self.foreground = foreground
        self.cursor = cursor
        self.cursorText = cursorText
        self.selectionBackground = selectionBackground
        self.selectionForeground = selectionForeground
        self.palette = palette
    }
}

public struct RemoteTab: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var title: String
    public var isPinned: Bool
    /// In Mac reading order: left to right, top to bottom (spec 7.3, iPhone).
    @LossyArray public var panes: [RemotePane]
    public var focusedPaneID: UUID?
    public var hasNote: Bool
    /// Its browser panes, in Mac reading order (`RemoteFeature.browser`). Separate from
    /// `panes`, so builds without browsers only ever see terminals.
    @LossyArray public var browsers: [RemoteBrowserPane]

    public init(id: UUID, title: String, isPinned: Bool = false, panes: [RemotePane] = [], focusedPaneID: UUID? = nil, hasNote: Bool = false, browsers: [RemoteBrowserPane] = []) {
        self.id = id
        self.title = title
        self.isPinned = isPinned
        self.panes = panes
        self.focusedPaneID = focusedPaneID
        self.hasNote = hasNote
        self.browsers = browsers
    }
}

/// A browser pane on the Mac. The phone sees its page as pictures (`browserFrame`) and
/// uses it with `browserAction`.
public struct RemoteBrowserPane: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// Where it sits in the tab, like `RemotePane.frame`.
    public var frame: RemoteRect
    /// "" for a new page that hasn't opened anything.
    public var url: String
    public var title: String
    /// An agent driving the page ("Claude Code"), when one is; nil from older Macs.
    public var driver: String?
    /// Ports dev servers listen on in this workspace: the phone's browser forwards them
    /// from its own `localhost`, which WebKit never sends through a proxy.
    public var localPorts: [UInt16]?

    public init(id: UUID, frame: RemoteRect, url: String, title: String, driver: String? = nil, localPorts: [UInt16]? = nil) {
        self.id = id
        self.frame = frame
        self.url = url
        self.title = title
        self.driver = driver
        self.localPorts = localPorts
    }
}

/// A cookie of a browser pane, for the phone's browser (`browserCookies`).
public struct RemoteCookie: Codable, Sendable, Equatable {
    public var name: String
    public var value: String
    /// As the cookie has it: ".example.com" for subdomains too.
    public var domain: String
    public var path: String
    public var expires: Date?
    public var isSecure: Bool
    public var isHTTPOnly: Bool
    /// "Lax", "Strict" or "None"; nil when unset.
    public var sameSite: String?

    public init(name: String, value: String, domain: String, path: String, expires: Date?, isSecure: Bool, isHTTPOnly: Bool, sameSite: String?) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
        self.sameSite = sameSite
    }
}

/// The page of a browser pane as it looks on the Mac right now.
public struct RemoteBrowserFrame: Codable, Sendable, Equatable {
    public var paneID: UUID
    public var url: String
    public var title: String
    public var isLoading: Bool
    public var canGoBack: Bool
    public var canGoForward: Bool
    /// Identifies the picture: ask with it as `after` to get `image: nil` while the page
    /// looks the same.
    public var imageID: String
    /// JPEG of the visible part of the page; nil when unchanged since `after`.
    public var image: Data?
    /// The visible part of the page in CSS pixels, what `scroll` distances are in.
    public var viewportWidth: Double
    public var viewportHeight: Double
    /// A text field in the page has focus: typing goes there.
    public var isEditing: Bool
    /// An agent driving the page ("Claude Code"), when one is.
    public var driver: String?

    public init(paneID: UUID, url: String, title: String, isLoading: Bool, canGoBack: Bool, canGoForward: Bool, imageID: String, image: Data?, viewportWidth: Double, viewportHeight: Double, isEditing: Bool, driver: String?) {
        self.paneID = paneID
        self.url = url
        self.title = title
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.imageID = imageID
        self.image = image
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.isEditing = isEditing
        self.driver = driver
    }
}

/// Something the phone does in a browser pane.
public enum RemoteBrowserAction: Codable, Sendable, Equatable {
    /// A tap; `x` and `y` are 0…1 across the visible page.
    case tap(x: Double, y: Double)
    /// Scrolls whatever is under the point (0…1) by CSS pixels.
    case scroll(x: Double, y: Double, dx: Double, dy: Double)
    /// Types into the focused field.
    case text(String)
    /// A key like `nems browser press`: "Enter", "Tab", "Backspace", "Escape".
    case key(String)
    /// Loads an address ("localhost:3000" works).
    case open(String)
    case back
    case forward
    case reload
    /// Lays the page out at this size (points) while a phone watches, so the whole page
    /// shows there and sites use their phone layout (`RemoteFeature.browserFit`). The
    /// phone renews it every few seconds; the Mac goes back to the pane's size once it
    /// stops, or on `unfit`.
    case fit(width: Double, height: Double)
    case unfit
}

/// A terminal in a tab: always a terminal, maybe running an agent.
public struct RemotePane: Codable, Sendable, Equatable, Identifiable {
    /// Also the session id for `openTerminal`.
    public var id: UUID
    /// Where it sits in the tab on the Mac, 0…1 in both directions: the small map in
    /// each row of the pane list.
    public var frame: RemoteRect
    /// The folder the pane started in; `terminal.currentDirectory` is where it is now.
    public var workingDirectory: String
    public var isSandboxed: Bool
    /// Files changed in the pane's folder (its repo or worktree), when known.
    public var changes: RemoteChangeCount?
    /// The live session, from the background server; nil when it hasn't started yet.
    public var terminal: RemoteTerminalInfo?
    /// The pane whose agent started this one as a helper (`nems run`). Nil from a Mac
    /// that doesn't send it.
    public var parentPaneID: UUID?
    /// Hidden (folded away) on the Mac, with what happened since; nil while shown, and
    /// from Macs that can't hide panes.
    public var hidden: RemoteHiddenPane?

    public init(id: UUID, frame: RemoteRect, workingDirectory: String, isSandboxed: Bool = false, changes: RemoteChangeCount? = nil, terminal: RemoteTerminalInfo? = nil, parentPaneID: UUID? = nil, hidden: RemoteHiddenPane? = nil) {
        self.id = id
        self.frame = frame
        self.workingDirectory = workingDirectory
        self.isSandboxed = isSandboxed
        self.changes = changes
        self.terminal = terminal
        self.parentPaneID = parentPaneID
        self.hidden = hidden
    }
}

/// A pane folded away on the Mac: the dot that stands in for it there.
public struct RemoteHiddenPane: Codable, Sendable, Equatable {
    public enum Activity: String, Codable, Sendable {
        /// No output since it was hidden.
        case quiet
        /// New lines since it was hidden.
        case output
        /// Output that looks like an error, or a command that failed.
        case error
        /// An agent in it is asking something.
        case needsYou
        /// A command or agent finished there.
        case done

        /// Unknown from a newer Mac: shown as new output.
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .output
        }
    }

    public var activity: Activity

    public init(activity: Activity) {
        self.activity = activity
    }
}

/// Unit-square rectangle, origin at the top left.
public struct RemoteRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public static let whole = RemoteRect(x: 0, y: 0, width: 1, height: 1)

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// The session behind a pane, as the background server sees it.
public struct RemoteTerminalInfo: Codable, Sendable, Equatable {
    /// "zsh", "pnpm", "claude".
    public var foregroundProcess: String?
    public var currentDirectory: String?
    /// The pane's size on the Mac ("Mac size 132 × 40").
    public var columns: UInt16
    public var rows: UInt16
    public var startedAt: Date
    public var exitStatus: Int32?
    public var agent: AgentStatus?
    /// What the agent asks, in full, when its hooks report it (Claude Code under Nems).
    public var question: AgentQuestion?
    /// The last line of output with text: under the title in the pane list.
    public var lastLine: String?
    /// With shell integration: the command running now, or the last one and when it ended.
    public var runningCommand: String?
    public var lastCommand: String?
    public var lastCommandAt: Date?

    public init(foregroundProcess: String? = nil, currentDirectory: String? = nil, columns: UInt16, rows: UInt16, startedAt: Date, exitStatus: Int32? = nil, agent: AgentStatus? = nil, question: AgentQuestion? = nil, lastLine: String? = nil, runningCommand: String? = nil, lastCommand: String? = nil, lastCommandAt: Date? = nil) {
        self.foregroundProcess = foregroundProcess
        self.currentDirectory = currentDirectory
        self.columns = columns
        self.rows = rows
        self.startedAt = startedAt
        self.exitStatus = exitStatus
        self.agent = agent
        self.question = question
        self.lastLine = lastLine
        self.runningCommand = runningCommand
        self.lastCommand = lastCommand
        self.lastCommandAt = lastCommandAt
    }
}

/// One row of the Agents tab.
public struct RemoteAgentEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID { paneID }
    public var workspaceID: UUID
    public var workspaceName: String
    public var tabID: UUID
    public var tabTitle: String
    public var paneID: UUID
    public var status: AgentStatus
    /// The pane whose agent started this one (`RemotePane.parentPaneID`).
    public var parentPaneID: UUID?

    public init(workspaceID: UUID, workspaceName: String, tabID: UUID, tabTitle: String, paneID: UUID, status: AgentStatus, parentPaneID: UUID? = nil) {
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.tabID = tabID
        self.tabTitle = tabTitle
        self.paneID = paneID
        self.status = status
        self.parentPaneID = parentPaneID
    }
}

// MARK: - Note

/// A tab's Markdown note; view only for now (spec 7.3).
public struct RemoteNote: Codable, Sendable, Equatable {
    public var tabID: UUID
    public var markdown: String
    /// Image files the Markdown refers to (by the same relative path); fetch each with
    /// `noteAsset`.
    public var assets: [String]
    public var editedAt: Date?

    public init(tabID: UUID, markdown: String, assets: [String] = [], editedAt: Date? = nil) {
        self.tabID = tabID
        self.markdown = markdown
        self.assets = assets
        self.editedAt = editedAt
    }
}

// MARK: - Code

public struct RemoteChangeCount: Codable, Sendable, Equatable {
    public var files: Int
    public var added: Int
    public var removed: Int

    public init(files: Int, added: Int, removed: Int) {
        self.files = files
        self.added = added
        self.removed = removed
    }
}

/// What changed in a pane's folder since the last commit (the Code view).
public struct RemoteChanges: Codable, Sendable, Equatable {
    public var paneID: UUID
    /// The repository's top folder; nil when the pane's folder isn't in one.
    public var repositoryRoot: String?
    public var branch: String?
    @LossyArray public var files: [RemoteFileChange]
    /// Where the branch pushes to ("origin/main"); nil without an upstream.
    public var upstream: String?
    /// Commits not on the upstream yet, and the upstream's not here. Nil from a Mac
    /// that doesn't say.
    public var ahead: Int?
    public var behind: Int?
    /// There's something to push: commits ahead, or a branch with no upstream yet that
    /// has a remote to go to.
    public var canPush: Bool?
    /// The tab's coding agent that can write a commit message ("claude", "codex"); nil
    /// when there's none, or from a Mac that can't.
    public var messageAgent: String?

    public init(
        paneID: UUID, repositoryRoot: String?, branch: String? = nil, files: [RemoteFileChange] = [],
        upstream: String? = nil, ahead: Int? = nil, behind: Int? = nil, canPush: Bool? = nil,
        messageAgent: String? = nil
    ) {
        self.paneID = paneID
        self.repositoryRoot = repositoryRoot
        self.branch = branch
        self.files = files
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.canPush = canPush
        self.messageAgent = messageAgent
    }

    public var count: RemoteChangeCount {
        RemoteChangeCount(files: files.count, added: files.reduce(0) { $0 + ($1.added ?? 0) }, removed: files.reduce(0) { $0 + ($1.removed ?? 0) })
    }
}

public struct RemoteFileChange: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case modified, added, deleted, renamed, untracked, conflicted

        /// A kind from a newer Mac shows as modified.
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .modified
        }
    }

    public var id: String { path }
    /// Relative to the repository root.
    public var path: String
    public var oldPath: String?
    public var kind: Kind
    public var isStaged: Bool
    /// Nil for binary files.
    public var added: Int?
    public var removed: Int?

    public init(path: String, oldPath: String? = nil, kind: Kind, isStaged: Bool = false, added: Int? = nil, removed: Int? = nil) {
        self.path = path
        self.oldPath = oldPath
        self.kind = kind
        self.isStaged = isStaged
        self.added = added
        self.removed = removed
    }
}

/// One file's diff, in hunks; the phone lays it out unified or split.
public struct RemoteDiff: Codable, Sendable, Equatable {
    public var paneID: UUID
    public var path: String
    @LossyArray public var hunks: [Hunk]
    public var isBinary: Bool
    /// The diff was cut at a size limit.
    public var isTruncated: Bool
    /// For syntax highlighting, from the file name: "swift", "ts".
    public var language: String?

    public struct Hunk: Codable, Sendable, Equatable {
        /// "@@ -18,9 +18,17 @@ export function redirect".
        public var header: String
        @LossyArray public var lines: [Line]

        public init(header: String, lines: [Line]) {
            self.header = header
            self.lines = lines
        }
    }

    public struct Line: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable {
            case context, added, removed

            /// A kind from a newer Mac shows as an unchanged line.
            public init(from decoder: Decoder) throws {
                self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .context
            }
        }
        public var kind: Kind
        public var text: String
        public var oldNumber: Int?
        public var newNumber: Int?

        public init(kind: Kind, text: String, oldNumber: Int? = nil, newNumber: Int? = nil) {
            self.kind = kind
            self.text = text
            self.oldNumber = oldNumber
            self.newNumber = newNumber
        }
    }

    public init(paneID: UUID, path: String, hunks: [Hunk] = [], isBinary: Bool = false, isTruncated: Bool = false, language: String? = nil) {
        self.paneID = paneID
        self.path = path
        self.hunks = hunks
        self.isBinary = isBinary
        self.isTruncated = isTruncated
        self.language = language
    }

    public var added: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .added }.count } }
    public var removed: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .removed }.count } }
}

/// The read-only file browser of a pane's folder.
public struct RemoteFileEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    /// Relative to the folder being browsed.
    public var path: String
    public var name: String
    public var isDirectory: Bool
    public var size: Int64?
    public var modifiedAt: Date?

    public init(path: String, name: String, isDirectory: Bool, size: Int64? = nil, modifiedAt: Date? = nil) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public struct RemoteFileContent: Codable, Sendable, Equatable {
    public var path: String
    /// Nil when the file isn't text (`isBinary`) or is too large (`isTruncated` and empty).
    public var text: String?
    public var isBinary: Bool
    public var isTruncated: Bool
    public var language: String?

    public init(path: String, text: String?, isBinary: Bool = false, isTruncated: Bool = false, language: String? = nil) {
        self.path = path
        self.text = text
        self.isBinary = isBinary
        self.isTruncated = isTruncated
        self.language = language
    }
}

// MARK: - Readable feed

/// The "Readable" view of a pane running an agent: messages, tool calls, diffs and
/// approvals instead of the raw terminal (spec 7.3). The Mac reads them from the agent's
/// own session log (`AgentFeedReader`); what the agent is waiting for comes with the
/// pane's status, so approvals aren't in the feed yet.
public struct RemoteFeedItem: Codable, Sendable, Equatable, Identifiable {
    public enum Content: Codable, Sendable, Equatable {
        case userMessage(String)
        case agentMessage(String)
        /// "Read src/auth/session.ts", "Run tests: 18 passed · 1 failed".
        case toolCall(title: String, detail: String?, isError: Bool)
        case edit(path: String, added: Int, removed: Int, preview: [RemoteDiff.Line])
        /// "Wants to run a command": answered by typing into the pane.
        case approval(title: String, command: String?, choices: [RemoteChoice])
        /// A picture in the conversation: one the agent looked at (an image file it read, a
        /// screenshot) or one the user attached. Only its size comes with the feed, so the
        /// phone can make room for it; the picture itself is asked for by the item's id
        /// (`feedImage`, `RemoteFeature.feedImages`). Older phones read it as `.unknown`.
        case image(fromUser: Bool, width: Int?, height: Int?)
        /// Something a newer Mac sends that this build can't show.
        case unknown
    }

    public var id: String
    public var at: Date
    public var content: Content

    public init(id: String, at: Date, content: Content) {
        self.id = id
        self.at = at
        self.content = content
    }

    private enum CodingKeys: String, CodingKey { case id, at, content }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        at = try container.decode(Date.self, forKey: .at)
        content = (try? container.decode(Content.self, forKey: .content)) ?? .unknown
    }
}

/// One answer to an agent's prompt, and the keys that pick it in the terminal.
public struct RemoteChoice: Codable, Sendable, Equatable {
    /// "Approve", "Deny", "Always allow in api-server".
    public var label: String
    public var keys: String

    public init(label: String, keys: String) {
        self.label = label
        self.keys = keys
    }
}

// MARK: - Devices and the log (for the Mac's settings)

/// A paired iPhone or iPad, as the Mac lists it.
public struct RemoteDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    /// "iPhone", "iPad".
    public var kind: String
    /// Curve25519 key-agreement public key, raw representation.
    public var publicKey: Data
    public var access: RemoteAccess
    public var pairedAt: Date
    public var lastSeenAt: Date?
    public var isConnected: Bool
    /// For push notifications through the relay (spec 7.2), once registered.
    public var pushToken: Data?
    /// Which alerts the device wants; nil (a device that never said) is all of them.
    public var notifications: RemoteNotificationPreferences?

    public init(id: UUID, name: String, kind: String, publicKey: Data, access: RemoteAccess, pairedAt: Date, lastSeenAt: Date? = nil, isConnected: Bool = false, pushToken: Data? = nil, notifications: RemoteNotificationPreferences? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.publicKey = publicKey
        self.access = access
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.isConnected = isConnected
        self.pushToken = pushToken
        self.notifications = notifications
    }
}

/// The alerts a phone or iPad wants from its computers (spec 7.2), chosen in its
/// Settings and sent to each computer it connects to.
public struct RemoteNotificationPreferences: Codable, Sendable, Equatable {
    /// An agent is waiting for an answer or an approval.
    public var needsYou: Bool
    /// An agent finished its turn.
    public var done: Bool
    /// The lock screen's Live Activity: the Mac pushes its agent counts (only counts and
    /// agent names, readable on the way) while the device isn't connected. Off unless a
    /// device turns it on.
    public var liveActivity: Bool

    public init(needsYou: Bool = true, done: Bool = true, liveActivity: Bool = false) {
        self.needsYou = needsYou
        self.done = done
        self.liveActivity = liveActivity
    }

    /// Alerts a newer phone adds read as on; the Live Activity as off.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        needsYou = try container.decodeIfPresent(Bool.self, forKey: .needsYou) ?? true
        done = try container.decodeIfPresent(Bool.self, forKey: .done) ?? true
        liveActivity = try container.decodeIfPresent(Bool.self, forKey: .liveActivity) ?? false
    }

    public func wants(_ category: PushAlert.Category) -> Bool {
        switch category {
        case .needsYou: needsYou
        case .done: done
        case .macRestarted: needsYou || done
        }
    }
}

/// One line of the remote activity log on the Mac (spec 7.3: "every remote command is
/// logged").
public struct RemoteLogEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var at: Date
    public var deviceID: UUID?
    public var deviceName: String
    /// "Connected", "Typed in claude · api-server › fix auth", "Opened a tab in website".
    public var action: String
    /// Set when the Mac refused it (read-only device, unknown pane).
    public var wasDenied: Bool

    public init(id: UUID = UUID(), at: Date = Date(), deviceID: UUID?, deviceName: String, action: String, wasDenied: Bool = false) {
        self.id = id
        self.at = at
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.action = action
        self.wasDenied = wasDenied
    }
}

/// The remote host's state, for the Mac's settings and sidebar.
public struct RemoteHostStatus: Codable, Sendable, Equatable {
    public var isEnabled: Bool
    /// Listening on the local network (port), when enabled.
    public var port: UInt16?
    public var devices: [RemoteDevice]
    /// The last thing that went wrong (port in use, local network access denied).
    public var problem: String?
    /// The relay, when one is set up.
    public var relay: RemoteRelayStatus?
    /// How long agents waited for you, for the plan card.
    public var weekStats: RemoteWeekStats?
    /// Access from anywhere is switched on (it also needs Pro); `isEnabled` is the local
    /// network's switch. Nil from servers with the one switch.
    public var isAnywhereEnabled: Bool?
    /// Where a typed address reaches this Mac, best first, while listening. Nil from
    /// older servers.
    public var addresses: [String]?

    public init(isEnabled: Bool = false, port: UInt16? = nil, devices: [RemoteDevice] = [], problem: String? = nil, relay: RemoteRelayStatus? = nil, weekStats: RemoteWeekStats? = nil, isAnywhereEnabled: Bool? = nil) {
        self.isAnywhereEnabled = isAnywhereEnabled
        self.isEnabled = isEnabled
        self.port = port
        self.devices = devices
        self.problem = problem
        self.relay = relay
        self.weekStats = weekStats
    }


    public var connectedDevices: [RemoteDevice] { devices.filter(\.isConnected) }
}

/// How the Mac is doing with the relay, for its settings.
public struct RemoteRelayStatus: Codable, Sendable, Equatable {
    public var url: URL
    /// This Mac's id on the relay, once registered.
    public var hostID: String?
    public var isConnected: Bool
    /// Why it isn't connected, in words for the settings.
    public var problem: String?
    /// The server has the account token (for the relay pass). False after the server
    /// started: the app sends it again. Nil from servers before passes.
    public var hasAccount: Bool?
    /// This Mac may use the relay (Pro, or a build without plans). Nil from older servers.
    public var isEntitled: Bool?

    public init(url: URL, hostID: String? = nil, isConnected: Bool = false, problem: String? = nil, hasAccount: Bool? = nil, isEntitled: Bool? = nil) {
        self.isEntitled = isEntitled
        self.url = url
        self.hostID = hostID
        self.isConnected = isConnected
        self.problem = problem
        self.hasAccount = hasAccount
    }
}

/// The code to type on a phone, as the Mac's settings show it.
public struct RemotePairingCode: Codable, Sendable, Equatable {
    /// Six digits; nil while there is none to show.
    public var digits: String?
    public var expiresAt: Date?
    /// Too many wrong codes were typed: none until "New code".
    public var isPaused: Bool
    /// The hourly limit was reached: none until then.
    public var blockedUntil: Date?

    public init(digits: String? = nil, expiresAt: Date? = nil, isPaused: Bool = false, blockedUntil: Date? = nil) {
        self.digits = digits
        self.expiresAt = expiresAt
        self.isPaused = isPaused
        self.blockedUntil = blockedUntil
    }
}
