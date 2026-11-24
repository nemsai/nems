import Foundation

/// What a sandboxed session may touch (spec 5.1). The server starts the session's shell
/// under the macOS sandbox with a profile made from this; everything the shell starts,
/// agents included, inherits it.
public struct SandboxPolicy: Codable, Sendable, Equatable {
    public enum Network: String, Codable, Sendable, CaseIterable {
        /// No internet; localhost still works (dev servers).
        case off
        /// Only the hosts in `allowedHosts`, through a local proxy the server runs.
        case allowlist
        /// No limit on the network.
        case open
    }

    public enum ReadAccess: String, Codable, Sendable, CaseIterable {
        /// Files can be read anywhere (writing is still limited).
        case everywhere
        /// Only the system, the workspace, `readablePaths`, writable paths and rules.
        case allowedOnly
    }

    public enum WriteAccess: String, Codable, Sendable, CaseIterable {
        /// Only the pane's folder, temporary folders, `writablePaths` and rules.
        case folderOnly
        /// Files can be written anywhere the user can (rules can still forbid paths).
        case everywhere
    }

    /// The pane's folder (the "current directory"): readable and writable, with
    /// everything in it, unless a rule says otherwise.
    public var workspace: String
    /// Other folders and files that may be written (agent state, caches).
    public var writablePaths: [String]
    public var network: Network
    /// For `allowlist`: host names; each also allows its subdomains.
    public var allowedHosts: [String]
    public var readAccess: ReadAccess
    public var writeAccess: WriteAccess
    /// With `allowedOnly`: what shells and tools need to start (dotfiles, toolchains).
    public var readablePaths: [String]
    /// The user's rules, over everything above (see `SandboxRule`).
    public var rules: [SandboxRule]

    public init(
        workspace: String,
        writablePaths: [String],
        network: Network,
        allowedHosts: [String],
        readAccess: ReadAccess = .everywhere,
        writeAccess: WriteAccess = .folderOnly,
        readablePaths: [String] = [],
        rules: [SandboxRule] = []
    ) {
        self.workspace = workspace
        self.writablePaths = writablePaths
        self.network = network
        self.allowedHosts = allowedHosts
        self.readAccess = readAccess
        self.writeAccess = writeAccess
        self.readablePaths = readablePaths
        self.rules = rules
    }

    /// Whether `host` is on the allowlist: the host itself or a subdomain of an entry.
    /// "*.example.com" and ".example.com" mean the same as "example.com".
    public static func allows(_ host: String, in hosts: [String]) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return hosts.contains { entry in
            var entry = entry.lowercased().trimmingCharacters(in: .whitespaces)
            if entry.hasPrefix("*.") { entry.removeFirst(2) }
            entry = entry.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !entry.isEmpty else { return false }
            return entry == "*" || host == entry || host.hasSuffix("." + entry)
        }
    }
}

/// A user's rule for what a sandboxed pane may do with a path.
///
/// - A relative path (`.env`, `dist`, `config/secrets`) is inside the pane's folder; an
///   absolute or `~/` path is anywhere.
/// - `*` matches within one name, `**` any number of folders: `**/.env*` is every `.env`
///   file in the project.
/// - A rule covers the path and everything in it. When rules overlap, patterns win over
///   plain paths, and among those the deeper path wins: `data` blocked with `data/public`
///   read & write leaves `data/public` writable.
public struct SandboxRule: Codable, Sendable, Equatable, Hashable, Identifiable {
    public enum Access: String, Codable, Sendable, CaseIterable {
        case readWrite
        case readOnly
        /// Neither read nor written.
        case blocked

        public var label: String {
            switch self {
            case .readWrite: "Read & write"
            case .readOnly: "Read only"
            case .blocked: "Blocked"
            }
        }
    }

    public var id: UUID
    public var path: String
    public var access: Access

    public init(id: UUID = UUID(), path: String, access: Access) {
        self.id = id
        self.path = path
        self.access = access
    }

    /// Inside the pane's folder rather than anywhere.
    public var isRelative: Bool {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        return !trimmed.hasPrefix("/") && !trimmed.hasPrefix("~")
    }

    public var isPattern: Bool { path.contains("*") }

    /// A workspace's rules over its group's: a rule for the same path replaces the group's.
    public static func merged(_ parent: [SandboxRule]?, _ child: [SandboxRule]?) -> [SandboxRule]? {
        guard parent != nil || child != nil else { return nil }
        let own = child ?? []
        let ownPaths = Set(own.map { $0.path.trimmingCharacters(in: .whitespaces) })
        return (parent ?? []).filter { !ownPaths.contains($0.path.trimmingCharacters(in: .whitespaces)) } + own
    }
}

/// Something the sandbox stopped, for "allow this".
public enum SandboxBlock: Codable, Sendable, Equatable, Hashable {
    /// Reading or writing a path the sandbox doesn't allow.
    case file(path: String)
    /// A connection to a host that isn't on the allowlist.
    case network(host: String)
}
