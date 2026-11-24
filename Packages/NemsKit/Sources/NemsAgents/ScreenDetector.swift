import Foundation

/// What the screen says an agent is doing.
public enum ScreenState: String, Sendable, Codable {
    case idle
    case working
    case blocked
    /// The screen shows something that says nothing about the state (a transcript
    /// viewer, a model picker); keep the previous state.
    case unknown
}

public struct ScreenDetection: Equatable, Sendable {
    public var state: ScreenState
    /// The idle state was recognized from a visible prompt, not assumed.
    public var visibleIdle = false
    /// A visible approval, question or permission UI.
    public var visibleBlocker = false
    public var visibleWorking = false
    /// The matching rule asks to keep the previous state.
    public var skipsStateUpdate = false
    /// Id of the rule that matched, for debugging.
    public var ruleID: String?
}

/// Detects an agent's state from its live screen using per-agent manifests: prioritized
/// rules that match text in regions of the screen, the terminal title (OSC 0/2), and the
/// progress report (OSC 9;4).
///
/// The rule engine and the bundled manifests are a port of herdr's agent detection
/// (https://github.com/herdrdev/herdr, Apache-2.0; see Resources/HERDR-LICENSE.txt).
public final class ScreenDetector: Sendable {
    public static let shared = ScreenDetector()

    private let manifests: [String: CompiledManifest]
    /// Rules whose patterns did not compile, for diagnostics.
    public let skippedRules: [String]

    /// Loads the manifests bundled with NemsAgents, or from `url` (for testing new ones).
    public init(url: URL? = nil) {
        let bundleURL = url ?? Bundle.module.url(forResource: "AgentManifests", withExtension: "json")
        var manifests: [String: CompiledManifest] = [:]
        var skipped: [String] = []
        if let bundleURL, let data = try? Data(contentsOf: bundleURL),
           let bundle = try? JSONDecoder().decode(ManifestBundle.self, from: data) {
            for manifest in bundle.manifests {
                let compiled = CompiledManifest(manifest, skipped: &skipped)
                guard let id = AgentCatalog.canonicalID(manifest.id) else { continue }
                manifests[id] = compiled
            }
        }
        self.manifests = manifests
        skippedRules = skipped
    }

    /// Agent ids that have a screen manifest.
    public var supportedAgents: [String] { manifests.keys.sorted() }

    /// Evaluates `agent`'s manifest. `screen` is the visible text, one line per row.
    public func detect(agent: String, screen: String, title: String = "", progress: String = "") -> ScreenDetection {
        guard let id = AgentCatalog.canonicalID(agent), let manifest = manifests[id] else {
            return ScreenDetection(state: .unknown)
        }
        var best: CompiledRule?
        for rule in manifest.rules {
            let text = Region.text(rule.region, screen: screen, title: title, progress: progress)
            guard rule.gate.matches(text, lowercased: text.lowercased()) else { continue }
            if best == nil || rule.priority > best!.priority { best = rule }
        }
        // A known agent with nothing recognizable on screen is taken to be idle.
        guard let rule = best else { return ScreenDetection(state: .idle) }
        return ScreenDetection(
            state: rule.state,
            visibleIdle: rule.visibleIdle && rule.state == .idle,
            visibleBlocker: rule.visibleBlocker && rule.state == .blocked,
            visibleWorking: rule.visibleWorking && rule.state == .working,
            skipsStateUpdate: rule.skipsStateUpdate,
            ruleID: rule.id
        )
    }
}

// MARK: - Manifest model

private struct ManifestBundle: Decodable {
    var manifests: [Manifest]
}

private struct Manifest: Decodable {
    var id: String
    var rules: [Rule]?
}

private struct Rule: Decodable {
    var id: String
    var state: ScreenState?
    var priority: Int?
    var region: String?
    var visible_idle: Bool?
    var visible_blocker: Bool?
    var visible_working: Bool?
    var skip_state_update: Bool?
    var all: [Gate]?
    var any: [Gate]?
    var not: [Gate]?
    var contains: [String]?
    var regex: [String]?
    var line_regex: [String]?
}

private struct Gate: Decodable {
    var all: [Gate]?
    var any: [Gate]?
    var not: [Gate]?
    var contains: [String]?
    var regex: [String]?
    var line_regex: [String]?
}

// MARK: - Compiled form

private struct CompiledManifest: Sendable {
    var rules: [CompiledRule]

    init(_ manifest: Manifest, skipped: inout [String]) {
        rules = (manifest.rules ?? []).compactMap { rule in
            do {
                return try CompiledRule(rule)
            } catch {
                skipped.append("\(manifest.id).\(rule.id): \(error)")
                return nil
            }
        }
    }
}

private struct CompiledRule: Sendable {
    var id: String
    var state: ScreenState
    var priority: Int
    var region: String
    var visibleIdle: Bool
    var visibleBlocker: Bool
    var visibleWorking: Bool
    var skipsStateUpdate: Bool
    var gate: CompiledGate

    init(_ rule: Rule) throws {
        id = rule.id
        state = rule.state ?? .unknown
        priority = rule.priority ?? 0
        region = (rule.region ?? "whole_recent").trimmingCharacters(in: .whitespaces)
        visibleIdle = rule.visible_idle ?? false
        visibleBlocker = rule.visible_blocker ?? false
        visibleWorking = rule.visible_working ?? false
        skipsStateUpdate = rule.skip_state_update ?? false
        gate = try CompiledGate(Gate(all: rule.all, any: rule.any, not: rule.not, contains: rule.contains, regex: rule.regex, line_regex: rule.line_regex))
    }
}

private struct CompiledGate: @unchecked Sendable {
    var all: [CompiledGate]
    var any: [CompiledGate]
    var not: [CompiledGate]
    var contains: [String]
    var regex: [NSRegularExpression]
    var lineRegex: [NSRegularExpression]

    init(_ gate: Gate) throws {
        all = try (gate.all ?? []).map(CompiledGate.init)
        any = try (gate.any ?? []).map(CompiledGate.init)
        not = try (gate.not ?? []).map(CompiledGate.init)
        contains = (gate.contains ?? []).map { $0.lowercased() }
        regex = try (gate.regex ?? []).map { try NSRegularExpression(pattern: Self.icuPattern($0)) }
        lineRegex = try (gate.line_regex ?? []).map { try NSRegularExpression(pattern: Self.icuPattern($0)) }
    }

    /// The manifests are written for Rust's regex engine. ICU understands the same syntax
    /// except Rust's `\u{FE0F}` code point escape, which ICU spells `\x{FE0F}`.
    private static let rustCodePointEscape = try! NSRegularExpression(pattern: #"(?<!\\)\\u\{([0-9A-Fa-f]{1,6})\}"#)

    static func icuPattern(_ pattern: String) -> String {
        rustCodePointEscape.stringByReplacingMatches(
            in: pattern,
            range: NSRange(pattern.startIndex..., in: pattern),
            withTemplate: #"\\x{$1}"#
        )
    }

    /// Every listed matcher must hold; at least one `any` (when given); no `not`.
    func matches(_ text: String, lowercased: String) -> Bool {
        guard contains.allSatisfy({ lowercased.contains($0) }) else { return false }
        guard regex.allSatisfy({ $0.matches(text) }) else { return false }
        if !lineRegex.isEmpty {
            let lines = text.components(separatedBy: "\n")
            guard lineRegex.allSatisfy({ pattern in lines.contains { pattern.matches($0) } }) else { return false }
        }
        guard all.allSatisfy({ $0.matches(text, lowercased: lowercased) }) else { return false }
        if !any.isEmpty, !any.contains(where: { $0.matches(text, lowercased: lowercased) }) { return false }
        if not.contains(where: { $0.matches(text, lowercased: lowercased) }) { return false }
        return true
    }
}

private extension NSRegularExpression {
    func matches(_ text: String) -> Bool {
        firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
