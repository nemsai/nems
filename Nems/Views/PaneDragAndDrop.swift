import SwiftUI
import AppKit

/// Where a dragged pane lands on another pane: beside it on one side, or in its place
/// (the two swap).
enum PaneDropZone: Equatable {
    case edge(FocusDirection)
    case swap

    /// The side nearest to `point`; the middle of the pane swaps.
    init(point: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else {
            self = .swap
            return
        }
        let x = point.x / size.width
        let y = point.y / size.height
        if (0.3...0.7).contains(x), (0.3...0.7).contains(y) {
            self = .swap
            return
        }
        // Distance to each edge, as a share of the pane; the closest wins.
        let edges: [(FocusDirection, CGFloat)] = [(.left, x), (.right, 1 - x), (.up, y), (.down, 1 - y)]
        self = .edge(edges.min { $0.1 < $1.1 }!.0)
    }

    var edge: FocusDirection? {
        if case .edge(let edge) = self { return edge }
        return nil
    }
}

/// The ⠿ handle in a pane header. An AppKit drag source, so Nems knows when a pane drag
/// starts and ends (SwiftUI's drags don't say when they end).
struct PaneDragHandle: NSViewRepresentable {
    let paneID: UUID
    let title: String
    var onBegin: () -> Void
    var onEnd: () -> Void
    var onHover: (Bool) -> Void

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        update(view)
        return view
    }

    func updateNSView(_ view: HandleView, context: Context) {
        update(view)
    }

    private func update(_ view: HandleView) {
        view.paneID = paneID
        view.title = title
        view.onBegin = onBegin
        view.onEnd = onEnd
        view.onHover = onHover
    }

    final class HandleView: NSView, NSDraggingSource {
        var paneID = UUID()
        var title = ""
        var onBegin: (() -> Void)?
        var onEnd: (() -> Void)?
        var onHover: ((Bool) -> Void)?
        private var mouseDownPoint: NSPoint?

        override var mouseDownCanMoveWindow: Bool { false }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownPoint = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = mouseDownPoint else { return }
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) > 3 else { return }
            mouseDownPoint = nil

            let item = NSPasteboardItem()
            item.setString(DragPayload.pane(paneID).string, forType: .string)
            let dragItem = NSDraggingItem(pasteboardWriter: item)
            let image = Self.dragImage(title: title)
            let origin = convert(event.locationInWindow, from: nil)
            dragItem.setDraggingFrame(
                NSRect(x: origin.x - 16, y: origin.y - image.size.height / 2, width: image.size.width, height: image.size.height),
                contents: image
            )
            onBegin?()
            beginDraggingSession(with: [dragItem], event: event, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownPoint = nil
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .withinApplication ? .move : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            onEnd?()
        }

        /// A small chip with the pane's name, shown under the pointer.
        static func dragImage(title: String) -> NSImage {
            let text = title as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor(Theme.textPrimary),
            ]
            let textSize = text.size(withAttributes: attributes)
            let size = NSSize(width: ceil(textSize.width) + 24, height: 26)
            return NSImage(size: size, flipped: false) { rect in
                let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
                NSColor(Theme.paneBackground).setFill()
                path.fill()
                NSColor(Theme.accent).setStroke()
                path.lineWidth = 1
                path.stroke()
                text.draw(at: NSPoint(x: 12, y: (rect.height - textSize.height) / 2), withAttributes: attributes)
                return true
            }
        }
    }
}

/// Covers a pane while another pane is dragged, so the drop lands here instead of in
/// the terminal (which would paste the drag as text). Reports the zone under the pointer.
struct PaneDropCatcher: NSViewRepresentable {
    let paneID: UUID
    var onZoneChange: (PaneDropZone?) -> Void
    var onDrop: (UUID, PaneDropZone) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.registerForDraggedTypes([.string])
        update(view)
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        update(view)
    }

    private func update(_ view: CatcherView) {
        view.paneID = paneID
        view.onZoneChange = onZoneChange
        view.onDrop = onDrop
    }

    final class CatcherView: NSView {
        var paneID = UUID()
        var onZoneChange: ((PaneDropZone?) -> Void)?
        var onDrop: ((UUID, PaneDropZone) -> Void)?

        override var isFlipped: Bool { true }

        private func draggedPane(_ info: NSDraggingInfo) -> UUID? {
            guard let string = info.draggingPasteboard.string(forType: .string),
                  case .pane(let id)? = DragPayload(string), id != paneID else { return nil }
            return id
        }

        private func zone(_ info: NSDraggingInfo) -> PaneDropZone {
            PaneDropZone(point: convert(info.draggingLocation, from: nil), in: bounds.size)
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard draggedPane(sender) != nil else { return [] }
            onZoneChange?(zone(sender))
            return .move
        }

        override func draggingExited(_ sender: NSDraggingInfo?) {
            onZoneChange?(nil)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard let id = draggedPane(sender) else { return false }
            let zone = zone(sender)
            onZoneChange?(nil)
            onDrop?(id, zone)
            return true
        }
    }
}

/// Shows where a dropped pane will go: the half of the pane it takes, or the whole pane
/// for a swap.
struct PaneDropHighlight: View {
    let zone: PaneDropZone

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let rect: CGRect = switch zone {
            case .swap: CGRect(origin: .zero, size: size)
            case .edge(.left): CGRect(x: 0, y: 0, width: size.width / 2, height: size.height)
            case .edge(.right): CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height)
            case .edge(.up): CGRect(x: 0, y: 0, width: size.width, height: size.height / 2)
            case .edge(.down): CGRect(x: 0, y: size.height / 2, width: size.width, height: size.height / 2)
            }
            RoundedRectangle(cornerRadius: 8)
                .fill(Theme.accent.opacity(0.14))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent.opacity(0.7), lineWidth: 1.5))
                .overlay {
                    Label(zone == .swap ? "Swap panes" : "Move here", systemImage: zone == .swap ? "arrow.left.arrow.right" : "rectangle.split.2x1")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.accentText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                }
                .frame(width: max(0, rect.width - 8), height: max(0, rect.height - 8))
                .offset(x: rect.minX + 4, y: rect.minY + 4)
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.12), value: zone)
    }
}
