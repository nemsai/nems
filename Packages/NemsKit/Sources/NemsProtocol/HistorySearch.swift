import Foundation

/// What the app knows about a session that the server doesn't: where it lives and
/// whether its output may be indexed. Sent whenever it changes.
public struct SessionMeta: Codable, Sendable, Equatable {
    public var workspaceID: UUID?
    public var workspace: String
    public var tab: String
    /// Catalog id of the agent last seen in it ("claude"), if any.
    public var agent: String?
    /// False for workspaces excluded from history: nothing is kept, and what was is deleted.
    public var isIndexed: Bool

    public init(workspaceID: UUID?, workspace: String, tab: String, agent: String?, isIndexed: Bool) {
        self.workspaceID = workspaceID
        self.workspace = workspace
        self.tab = tab
        self.agent = agent
        self.isIndexed = isIndexed
    }
}

/// A search in the history of every session ("find everywhere").
public struct HistoryQuery: Codable, Sendable, Equatable {
    public var text: String
    /// Only these workspaces; nil searches all.
    public var workspaceIDs: [UUID]?
    public var agent: String?
    public var since: Date?
    public var until: Date?
    /// Only command lines run at the prompt, not their output.
    public var commandsOnly: Bool
    public var limit: Int

    public init(text: String, workspaceIDs: [UUID]? = nil, agent: String? = nil, since: Date? = nil, until: Date? = nil, commandsOnly: Bool = false, limit: Int = 300) {
        self.text = text
        self.workspaceIDs = workspaceIDs
        self.agent = agent
        self.since = since
        self.until = until
        self.commandsOnly = commandsOnly
        self.limit = limit
    }
}

/// One matching line.
public struct HistoryHit: Codable, Sendable, Equatable, Identifiable {
    public var id: Int64
    public var session: UUID
    public var at: Date
    public var isCommand: Bool
    public var text: String
    public var workspaceID: UUID?
    public var workspace: String?
    public var tab: String?
    public var agent: String?
    public var directory: String?

    public init(id: Int64, session: UUID, at: Date, isCommand: Bool, text: String, workspaceID: UUID?, workspace: String?, tab: String?, agent: String?, directory: String?) {
        self.id = id
        self.session = session
        self.at = at
        self.isCommand = isCommand
        self.text = text
        self.workspaceID = workspaceID
        self.workspace = workspace
        self.tab = tab
        self.agent = agent
        self.directory = directory
    }
}

/// A line of a session's history, for the read-only replay.
public struct HistoryLine: Codable, Sendable, Equatable, Identifiable {
    public var id: Int64
    public var at: Date
    public var isCommand: Bool
    public var text: String

    public init(id: Int64, at: Date, isCommand: Bool, text: String) {
        self.id = id
        self.at = at
        self.isCommand = isCommand
        self.text = text
    }
}
