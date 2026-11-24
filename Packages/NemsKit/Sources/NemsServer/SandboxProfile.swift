import Foundation
import Darwin
import NemsProtocol

/// The macOS sandbox profile (SBPL) for a sandboxed session, given to `sandbox-exec`.
///
/// In order, so later lines win (the sandbox takes the last rule that matches):
/// 1. Reading is open, or (with `allowedOnly`) only the system, the pane's folder, the
///    readable and writable paths. File metadata stays readable everywhere, so tools
///    can still resolve paths; only contents and folder listings are refused.
/// 2. Writing is open (`everywhere`), or limited to the pane's folder, temporary
///    folders, devices and the writable paths.
/// 3. The user's rules, from the broadest to the most specific (`orderedRules`).
/// 4. The network: open, off (localhost and local sockets only), or only reachable
///    through the allowlist proxy on localhost.
/// 5. Nems's own files and sockets (`Guard`), whatever the policy says.
enum SandboxProfile {
    /// What any process needs to read to run at all.
    static let systemReadable = ["/System", "/usr", "/bin", "/sbin", "/Library", "/private/etc", "/private/var", "/dev", "/Applications", "/opt", "/private/tmp"]
    static let systemWritable = ["/private/tmp", "/private/var/folders", "/dev"]

    /// What a sandboxed session may never touch, whatever its policy allows: Nems's data
    /// (the Mac's remote key and relay token, the saved state that holds the sandbox
    /// settings), the scripts every unsandboxed shell runs, the app, and the server's
    /// sockets, which would let it ask Nems for anything. Its only way to Nems is its own
    /// pane socket, which the server answers on its behalf.
    struct Guard: Sendable, Equatable {
        /// Neither readable nor writable, and no socket in them reachable.
        var privateDirectories: [String] = []
        /// Inside those, what the session still reads: the shell integration it runs.
        var readableInside: [String] = []
        /// Never writable.
        var unwritable: [String] = []
        /// Sockets it may not connect to: the server's main socket.
        var blockedSockets: [String] = []
        /// The session's own socket to Nems: reachable, even inside a private folder.
        var paneSocket: String?
    }

    /// `extraReadable`: what Nems itself needs in the session (its shell integration and
    /// the `nems` tool), readable whatever the policy.
    static func make(for policy: SandboxPolicy, extraReadable: [String] = [], guard shield: Guard = Guard()) -> String {
        var lines = ["(version 1)", "(allow default)"]
        if policy.readAccess == .allowedOnly {
            lines.append("(deny file-read-data)")
            lines.append("(allow file-read-data (literal \"/\")")
            for path in readableBase(policy, extraReadable: extraReadable) {
                lines.append("    \(subpath(path))")
            }
            lines.append(")")
        }
        if policy.writeAccess == .folderOnly {
            lines.append("(deny file-write*)")
            lines.append("(allow file-write*")
            for path in writableBase(policy) {
                // The path and everything in it, plus files next to it that start with its
                // name: agents save `~/.claude.json` through `~/.claude.json.tmp.123`.
                lines.append("    \(subpath(path))")
                lines.append("    (regex #\"^\(regexEscaped(path))[^/]*$\")")
            }
            lines.append(")")
        }
        // The read operations are named: a rule for `file-read*` doesn't override the
        // `file-read-data` limit above (the sandbox lets the named operation win).
        let read = "file-read-data file-read-metadata file-read-xattr"
        for rule in orderedRules(policy) {
            let filter = rule.filter
            switch rule.access {
            case .readWrite:
                lines.append("(allow \(read) \(filter))")
                lines.append("(allow file-write* \(filter))")
            case .readOnly:
                lines.append("(allow \(read) \(filter))")
                lines.append("(deny file-write* \(filter))")
            case .blocked:
                lines.append("(deny \(read) \(filter))")
                lines.append("(deny file-write* \(filter))")
            }
        }
        switch policy.network {
        case .open:
            break
        case .off, .allowlist:
            // Local sockets (the Nems server, ssh-agent, DNS) and localhost stay reachable;
            // with the allowlist, the proxy is on localhost too.
            lines.append("(deny network-outbound)")
            lines.append("(allow network-outbound (remote unix-socket) (remote ip \"localhost:*\"))")
        }
        lines += guardRules(shield)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Last in the profile, so nothing above can give these back. Reads are denied by the
    /// named operations, like the allows above, or a named allow would win over them.
    /// File metadata stays readable, so paths through these folders still resolve.
    static func guardRules(_ shield: Guard) -> [String] {
        var lines: [String] = []
        let privateDirectories = shield.privateDirectories.map(resolved)
        for directory in privateDirectories {
            lines.append("(deny file-read-data file-read-xattr file-write* \(subpath(directory)))")
        }
        for directory in shield.readableInside.map(resolved) {
            lines.append("(allow file-read-data file-read-xattr \(subpath(directory)))")
        }
        for path in shield.unwritable.map(resolved) {
            lines.append("(deny file-write* \(subpath(path)))")
        }
        for directory in privateDirectories {
            lines.append("(deny network-outbound (remote unix-socket (path-regex #\"^\(regexEscaped(directory))/\")))")
        }
        for socket in shield.blockedSockets.map(resolved) {
            lines.append("(deny network-outbound (remote unix-socket (path-literal \(quoted(socket)))))")
        }
        if let paneSocket = shield.paneSocket.map(resolved) {
            lines.append("(allow network-outbound (remote unix-socket (path-literal \(quoted(paneSocket)))))")
        }
        return lines
    }

    static func readableBase(_ policy: SandboxPolicy, extraReadable: [String]) -> [String] {
        let paths = systemReadable + extraReadable + policy.readablePaths + [policy.workspace] + policy.writablePaths
        return Array(Set(paths.map(resolved))).sorted()
    }

    static func writableBase(_ policy: SandboxPolicy) -> [String] {
        Array(Set((systemWritable + [policy.workspace] + policy.writablePaths).map(resolved))).sorted()
    }

    // MARK: - Rules

    /// A rule ready for the profile: where it applies, and how specific it is.
    struct ResolvedRule {
        let access: SandboxRule.Access
        /// A resolved path (with everything in it), or a regular expression for a pattern.
        let path: String?
        let pattern: String?
        /// Folders deep, for ordering.
        let depth: Int

        var filter: String {
            if let pattern { return "(regex #\"\(pattern)\")" }
            return SandboxProfile.subpath(path ?? "/")
        }

        func matches(_ resolvedPath: String) -> Bool {
            if let pattern {
                return resolvedPath.range(of: pattern, options: .regularExpression) != nil
            }
            guard let path else { return false }
            return resolvedPath == path || resolvedPath.hasPrefix(path == "/" ? "/" : path + "/")
        }
    }

    /// The rules from the broadest to the most specific, so the most specific is last and
    /// wins: plain paths by depth, then patterns by depth (a pattern like `**/.env` is
    /// about particular files, so it overrides a folder rule).
    static func orderedRules(_ policy: SandboxPolicy) -> [ResolvedRule] {
        let workspace = resolved(policy.workspace)
        let resolvedRules = policy.rules.compactMap { rule -> ResolvedRule? in
            var path = rule.path.trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty else { return nil }
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            if path.hasPrefix("./") { path.removeFirst(2) }
            let absolute: String
            if path.hasPrefix("~") {
                absolute = (path as NSString).expandingTildeInPath
            } else if path.hasPrefix("/") {
                absolute = path
            } else {
                absolute = (workspace as NSString).appendingPathComponent(path)
            }
            if rule.isPattern {
                // The part before the first wildcard is a real folder: resolved like any path.
                let components = (absolute as NSString).pathComponents
                let fixedCount = components.firstIndex { $0.contains("*") } ?? components.count
                let fixed = resolved(NSString.path(withComponents: Array(components.prefix(fixedCount))))
                let rest = components.dropFirst(fixedCount).joined(separator: "/")
                let regex = "^" + regexEscaped(fixed == "/" ? "" : fixed) + "/" + globToRegex(rest) + "(/.*)?$"
                return ResolvedRule(access: rule.access, path: nil, pattern: regex, depth: fixedCount)
            }
            let full = resolved((absolute as NSString).standardizingPath)
            return ResolvedRule(access: rule.access, path: full, pattern: nil, depth: (full as NSString).pathComponents.count)
        }
        return resolvedRules.enumerated().sorted { lhs, rhs in
            let (l, r) = (lhs.element, rhs.element)
            if (l.pattern != nil) != (r.pattern != nil) { return l.pattern == nil }
            if l.depth != r.depth { return l.depth < r.depth }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// `*`: anything within one name; `**`: any number of folders.
    static func globToRegex(_ glob: String) -> String {
        var regex = ""
        var characters = Array(glob)[...]
        while let character = characters.first {
            characters = characters.dropFirst()
            if character == "*" {
                if characters.first == "*" {
                    characters = characters.dropFirst()
                    if characters.first == "/" {
                        characters = characters.dropFirst()
                        regex += "(.*/)?"
                    } else {
                        regex += ".*"
                    }
                } else {
                    regex += "[^/]*"
                }
            } else {
                regex += regexEscaped(String(character))
            }
        }
        return regex
    }

    /// What the profile lets a sandboxed process do with `path`, worked out the same way
    /// the sandbox does: for "allow this", and checked against the real sandbox in tests.
    static func access(to path: String, under policy: SandboxPolicy, extraReadable: [String] = [], guard shield: Guard = Guard()) -> (read: Bool, write: Bool) {
        let target = resolved(path)
        func within(_ base: String) -> Bool { target == base || target.hasPrefix(base == "/" ? "/" : base + "/") }
        var read = policy.readAccess == .everywhere
            || target == "/"
            || readableBase(policy, extraReadable: extraReadable).contains(where: within)
        var write = policy.writeAccess == .everywhere || writableBase(policy).contains { base in
            within(base) || (target.hasPrefix(base) && !target.dropFirst(base.count).contains("/"))
        }
        for rule in orderedRules(policy) where rule.matches(target) {
            switch rule.access {
            case .readWrite: (read, write) = (true, true)
            case .readOnly: (read, write) = (true, false)
            case .blocked: (read, write) = (false, false)
            }
        }
        // The guard, in the same order as `guardRules`.
        if shield.privateDirectories.map(resolved).contains(where: within) { (read, write) = (false, false) }
        if shield.readableInside.map(resolved).contains(where: within) { read = true }
        if shield.unwritable.map(resolved).contains(where: within) { write = false }
        return (read, write)
    }

    // MARK: - Paths

    /// The real path: the sandbox matches resolved paths (`/tmp` is `/private/tmp`).
    /// A path that doesn't exist yet keeps its resolved parent.
    static func resolved(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if let real = realpath(expanded, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        let parent = (expanded as NSString).deletingLastPathComponent
        guard parent != expanded, !parent.isEmpty else { return expanded }
        return (resolved(parent) as NSString).appendingPathComponent((expanded as NSString).lastPathComponent)
    }

    static func subpath(_ path: String) -> String {
        "(subpath \(quoted(path)))"
    }

    private static func quoted(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func regexEscaped(_ path: String) -> String {
        var escaped = ""
        for character in path {
            if "\\^$.|?*+()[]{}\"".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    /// Paths in "Operation not permitted" errors (what a blocked write prints), for
    /// "allow this". Formats of zsh, bash and coreutils, Node, Python and git. Relative
    /// paths ("../notes.txt") are resolved against `directory`.
    static func blockedPaths(in output: String, relativeTo directory: String? = nil) -> [String] {
        var paths: [String] = []
        // Without terminal escapes: OSC (prompt marks, titles: ESC ] … BEL or ESC \),
        // CSI (colors, cursor) and the rest.
        let text = output
            .replacingOccurrences(of: #"\u{1b}\][^\u{07}\u{1b}]*(?:\u{07}|\u{1b}\\)?"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\u{1b}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\u{1b}[@-_]"#, with: "", options: .regularExpression)
        let range = NSRange(text.startIndex..., in: text)
        for pattern in patterns {
            pattern.enumerateMatches(in: text, range: range) { match, _, _ in
                guard let match, let captured = Range(match.range(at: 1), in: text) else { return }
                // Quotes around it, and punctuation after it; leading dots are part of
                // the path ("../notes.txt").
                var trimmed = Substring(text[captured])
                while let first = trimmed.first, "'\"".contains(first) { trimmed.removeFirst() }
                while let last = trimmed.last, "'\",.:;)".contains(last) { trimmed.removeLast() }
                let path = String(trimmed)
                if path.hasPrefix("/") || path.hasPrefix("~/") {
                    paths.append(path)
                } else if let directory, !path.isEmpty {
                    paths.append(((directory as NSString).appendingPathComponent(path) as NSString).standardizingPath)
                }
            }
        }
        return paths
    }

    private static let patterns: [NSRegularExpression] = [
        // zsh: "operation not permitted: /path"
        #"(?i)operation not permitted: ([^\s'"\x00-\x1f]+)"#,
        // bash, mkdir, touch, cp, git: "/path: Operation not permitted"
        // (after "cmd: " or a space, so "zsh: operation not permitted" isn't read as a path)
        #"(?<=: |\s)([^\s:'"\x00-\x1f]+): (?i:operation not permitted)"#,
        // Node: "EPERM: operation not permitted, open '/path'"
        #"(?i)EPERM: operation not permitted, \w+ '([^']+)'"#,
        // Python: "PermissionError: [Errno 1] Operation not permitted: '/path'"
        #"(?i)\[Errno 1\] Operation not permitted: '([^']+)'"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }
}
