import Foundation
import CoreGraphics

enum FocusDirection {
    case left, right, up, down
}

extension PaneNode {
    var panes: [Pane] {
        switch self {
        case .leaf(let pane): [pane]
        case .split(_, _, _, let first, let second): first.panes + second.panes
        }
    }

    /// The panes that aren't hidden.
    var visiblePanes: [Pane] { panes.filter { !$0.hidden } }

    /// Every pane in this part of the tree is hidden: it folds to rails or header rows.
    var isAllHidden: Bool { panes.allSatisfy(\.hidden) }

    func pane(_ id: UUID) -> Pane? {
        panes.first { $0.id == id }
    }

    func contains(_ paneID: UUID) -> Bool {
        pane(paneID) != nil
    }

    /// Gives every pane of a stack the same share: a stack is panes split one after another
    /// along `axis` (each new one splitting the last), as helper agents are opened. Split in
    /// half each time, the tenth helper got a thousandth of the column.
    func evenedStack(containing paneID: UUID, axis: SplitAxis) -> PaneNode {
        guard case .split(let id, let splitAxis, let ratio, let first, let second) = self else { return self }
        if isStack(axis: axis), contains(paneID) { return evenedStack(axis: axis) }
        return .split(
            id: id, axis: splitAxis, ratio: ratio,
            first: first.evenedStack(containing: paneID, axis: axis),
            second: second.evenedStack(containing: paneID, axis: axis)
        )
    }

    private func isStack(axis: SplitAxis) -> Bool {
        switch self {
        case .leaf: true
        case .split(_, let splitAxis, _, .leaf, let second): splitAxis == axis && second.isStack(axis: axis)
        case .split: false
        }
    }

    private func evenedStack(axis: SplitAxis) -> PaneNode {
        guard case .split(let id, let splitAxis, _, let first, let second) = self else { return self }
        return .split(id: id, axis: splitAxis, ratio: 1 / Double(panes.count), first: first, second: second.evenedStack(axis: axis))
    }

    /// Replaces the pane with a split holding the original and `newPane`.
    func splitting(_ paneID: UUID, axis: SplitAxis, with newPane: Pane) -> PaneNode {
        switch self {
        case .leaf(let pane) where pane.id == paneID:
            return .split(id: UUID(), axis: axis, ratio: 0.5, first: self, second: .leaf(newPane))
        case .leaf:
            return self
        case .split(let id, let splitAxis, let ratio, let first, let second):
            return .split(
                id: id, axis: splitAxis, ratio: ratio,
                first: first.splitting(paneID, axis: axis, with: newPane),
                second: second.splitting(paneID, axis: axis, with: newPane)
            )
        }
    }

    /// Applies `update` to every pane.
    func mapPanes(_ update: (inout Pane) -> Void) -> PaneNode {
        switch self {
        case .leaf(var pane):
            update(&pane)
            return .leaf(pane)
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(id: id, axis: axis, ratio: ratio, first: first.mapPanes(update), second: second.mapPanes(update))
        }
    }

    /// Puts `newPane` beside `paneID`, on the side given: before it (left/above) or after.
    func inserting(_ newPane: Pane, beside paneID: UUID, axis: SplitAxis, before: Bool) -> PaneNode {
        switch self {
        case .leaf(let pane) where pane.id == paneID:
            return before
                ? .split(id: UUID(), axis: axis, ratio: 0.5, first: .leaf(newPane), second: self)
                : .split(id: UUID(), axis: axis, ratio: 0.5, first: self, second: .leaf(newPane))
        case .leaf:
            return self
        case .split(let id, let splitAxis, let ratio, let first, let second):
            return .split(
                id: id, axis: splitAxis, ratio: ratio,
                first: first.inserting(newPane, beside: paneID, axis: axis, before: before),
                second: second.inserting(newPane, beside: paneID, axis: axis, before: before)
            )
        }
    }

    /// Exchanges the places of two panes; the layout stays the same.
    func swapping(_ a: UUID, _ b: UUID) -> PaneNode {
        guard let paneA = pane(a), let paneB = pane(b) else { return self }
        switch self {
        case .leaf(let pane):
            return pane.id == a ? .leaf(paneB) : pane.id == b ? .leaf(paneA) : self
        case .split(let id, let axis, let ratio, let first, let second):
            func swapped(_ node: PaneNode) -> PaneNode {
                switch node {
                case .leaf(let pane):
                    return pane.id == a ? .leaf(paneB) : pane.id == b ? .leaf(paneA) : node
                case .split(let id, let axis, let ratio, let first, let second):
                    return .split(id: id, axis: axis, ratio: ratio, first: swapped(first), second: swapped(second))
                }
            }
            return .split(id: id, axis: axis, ratio: ratio, first: swapped(first), second: swapped(second))
        }
    }

    /// Removes a pane; its sibling takes the parent's place. Nil when the tree becomes empty.
    func removing(_ paneID: UUID) -> PaneNode? {
        switch self {
        case .leaf(let pane):
            return pane.id == paneID ? nil : self
        case .split(let id, let axis, let ratio, let first, let second):
            let newFirst = first.removing(paneID)
            let newSecond = second.removing(paneID)
            switch (newFirst, newSecond) {
            case (nil, nil): return nil
            case (let only?, nil), (nil, let only?): return only
            case (let a?, let b?): return .split(id: id, axis: axis, ratio: ratio, first: a, second: b)
            }
        }
    }

    func updatingPane(_ paneID: UUID, _ update: (inout Pane) -> Void) -> PaneNode {
        switch self {
        case .leaf(var pane):
            if pane.id == paneID { update(&pane) }
            return .leaf(pane)
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(
                id: id, axis: axis, ratio: ratio,
                first: first.updatingPane(paneID, update),
                second: second.updatingPane(paneID, update)
            )
        }
    }

    func settingRatio(_ newRatio: Double, forSplit splitID: UUID) -> PaneNode {
        switch self {
        case .leaf:
            return self
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(
                id: id, axis: axis,
                ratio: id == splitID ? min(max(newRatio, 0.1), 0.9) : ratio,
                first: first.settingRatio(newRatio, forSplit: splitID),
                second: second.settingRatio(newRatio, forSplit: splitID)
            )
        }
    }

    /// Grows or shrinks the pane along `direction` by moving the nearest matching divider.
    func resizing(_ paneID: UUID, toward direction: FocusDirection, by amount: Double) -> PaneNode {
        let axis: SplitAxis = (direction == .left || direction == .right) ? .horizontal : .vertical
        let delta = (direction == .right || direction == .down) ? amount : -amount
        return resized(paneID, axis: axis, delta: delta).node
    }

    private func resized(_ paneID: UUID, axis: SplitAxis, delta: Double) -> (node: PaneNode, done: Bool) {
        guard case .split(let id, let splitAxis, let ratio, let first, let second) = self, contains(paneID) else {
            return (self, false)
        }
        // Prefer the innermost matching divider, like tmux and Ghostty.
        let inFirst = first.contains(paneID)
        let child = inFirst ? first.resized(paneID, axis: axis, delta: delta) : second.resized(paneID, axis: axis, delta: delta)
        if child.done {
            return (inFirst
                ? .split(id: id, axis: splitAxis, ratio: ratio, first: child.node, second: second)
                : .split(id: id, axis: splitAxis, ratio: ratio, first: first, second: child.node), true)
        }
        guard splitAxis == axis else { return (self, false) }
        let newRatio = min(max(ratio + delta, 0.1), 0.9)
        return (.split(id: id, axis: splitAxis, ratio: newRatio, first: first, second: second), true)
    }

    /// Frames of every pane in a unit square, used for directional focus.
    func frames(in rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [UUID: CGRect] {
        switch self {
        case .leaf(let pane):
            return [pane.id: rect]
        case .split(_, let axis, let ratio, let first, let second):
            let (a, b): (CGRect, CGRect)
            if axis == .horizontal {
                let width = rect.width * ratio
                a = CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
                b = CGRect(x: rect.minX + width, y: rect.minY, width: rect.width - width, height: rect.height)
            } else {
                let height = rect.height * ratio
                a = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: height)
                b = CGRect(x: rect.minX, y: rect.minY + height, width: rect.width, height: rect.height - height)
            }
            return first.frames(in: a).merging(second.frames(in: b)) { lhs, _ in lhs }
        }
    }

    /// The pane next to `paneID` in `direction`, if any.
    func neighbor(of paneID: UUID, toward direction: FocusDirection) -> UUID? {
        let frames = frames()
        guard let origin = frames[paneID] else { return nil }
        let epsilon = 0.0001
        let hidden = Set(panes.filter(\.hidden).map(\.id))
        let candidates = frames.filter { id, frame in
            // Hidden panes take no focus.
            guard id != paneID, !hidden.contains(id) else { return false }
            switch direction {
            case .left: return frame.maxX <= origin.minX + epsilon && overlaps(frame, origin, vertical: true)
            case .right: return frame.minX >= origin.maxX - epsilon && overlaps(frame, origin, vertical: true)
            case .up: return frame.maxY <= origin.minY + epsilon && overlaps(frame, origin, vertical: false)
            case .down: return frame.minY >= origin.maxY - epsilon && overlaps(frame, origin, vertical: false)
            }
        }
        return candidates.min { lhs, rhs in
            distance(lhs.value, origin) < distance(rhs.value, origin)
        }?.key
    }

    private func overlaps(_ a: CGRect, _ b: CGRect, vertical: Bool) -> Bool {
        vertical ? (a.minY < b.maxY && a.maxY > b.minY) : (a.minX < b.maxX && a.maxX > b.minX)
    }

    private func distance(_ a: CGRect, _ b: CGRect) -> Double {
        hypot(a.midX - b.midX, a.midY - b.midY)
    }

    /// The same layout with fresh pane ids, for duplicating or reopening a tab.
    func withFreshIDs() -> PaneNode {
        switch self {
        case .leaf(var pane):
            pane.id = UUID()
            return .leaf(pane)
        case .split(_, let axis, let ratio, let first, let second):
            return .split(id: UUID(), axis: axis, ratio: ratio, first: first.withFreshIDs(), second: second.withFreshIDs())
        }
    }
}
