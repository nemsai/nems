import Foundation

/// What is being dragged inside the window, carried as a plain string.
/// Pure value type; drop handlers run outside the main actor.
nonisolated enum DragPayload: Equatable {
    case workspace(UUID)
    case tab(UUID)
    case pane(UUID)

    private static let prefix = "nems-drag:"

    var string: String {
        switch self {
        case .workspace(let id): "\(Self.prefix)workspace:\(id.uuidString)"
        case .tab(let id): "\(Self.prefix)tab:\(id.uuidString)"
        case .pane(let id): "\(Self.prefix)pane:\(id.uuidString)"
        }
    }

    init?(_ string: String) {
        guard string.hasPrefix(Self.prefix) else { return nil }
        let parts = string.dropFirst(Self.prefix.count).split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[1])) else { return nil }
        switch parts[0] {
        case "workspace": self = .workspace(id)
        case "tab": self = .tab(id)
        case "pane": self = .pane(id)
        default: return nil
        }
    }
}
