import AppKit
import NemsProtocol
import Observation
import SwiftUI

/// Marks drawn over a browser pane's page, to show an agent what to look at. The page is
/// frozen while it lasts: a snapshot sits under the marks, so what you draw on is exactly
/// what is copied or sent, and the page can't scroll, animate or take clicks meanwhile.
@MainActor @Observable
final class BrowserAnnotation {
    enum Tool: String, CaseIterable, Identifiable {
        case pen, rectangle, ellipse, arrow, text
        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .pen: "scribble"
            case .rectangle: "rectangle"
            case .ellipse: "circle"
            case .arrow: "arrow.up.right"
            case .text: "textformat"
            }
        }

        var label: String {
            switch self {
            case .pen: "Draw"
            case .rectangle: "Rectangle (⇧ for a square)"
            case .ellipse: "Ellipse (⇧ for a circle)"
            case .arrow: "Arrow"
            case .text: "Text"
            }
        }
    }

    /// Fixed colors, not the theme's: they're on a picture of someone else's page.
    enum Ink: String, CaseIterable, Identifiable {
        case red, yellow, green, blue, black
        var id: String { rawValue }

        var color: Color {
            switch self {
            case .red: Color(red: 0.90, green: 0.18, blue: 0.20)
            case .yellow: Color(red: 0.98, green: 0.74, blue: 0.10)
            case .green: Color(red: 0.13, green: 0.62, blue: 0.36)
            case .blue: Color(red: 0.10, green: 0.45, blue: 0.95)
            case .black: Color(white: 0.1)
            }
        }
    }

    enum Shape: Equatable {
        case stroke([CGPoint])
        case rectangle(CGRect)
        case ellipse(CGRect)
        case arrow(from: CGPoint, to: CGPoint)
        case text(String, at: CGPoint)
    }

    struct Mark: Equatable {
        var shape: Shape
        var ink: Ink
    }

    /// Text being typed, before it becomes a mark.
    struct TextDraft: Equatable {
        var at: CGPoint
        var text = ""
    }

    /// The page as it was when annotating started.
    let snapshot: NSImage
    /// Where the page is in the layer, from the top left: the whole pane, or a phone's
    /// size centred at the top while one shows the page.
    let pageRect: CGRect

    private(set) var marks: [Mark] = []
    /// The shape being dragged out.
    private(set) var drawing: Mark?
    var draft: TextDraft?
    /// Starts as the one last used, in any pane.
    var tool = BrowserAnnotation.lastTool {
        didSet {
            if tool != .text { commitDraft() }
            UserDefaults.standard.set(tool.rawValue, forKey: Self.lastToolKey)
        }
    }

    private static let lastToolKey = "browserAnnotationTool"
    private static var lastTool: Tool {
        UserDefaults.standard.string(forKey: lastToolKey).flatMap(Tool.init(rawValue:)) ?? .pen
    }
    var ink = Ink.red
    /// The user started a mark: the pane takes the focus (see `BrowserPane.startAnnotating`).
    @ObservationIgnored var onInteract: (() -> Void)?

    init(snapshot: NSImage, pageRect: CGRect) {
        self.snapshot = snapshot
        self.pageRect = pageRect
    }

    var isEmpty: Bool { marks.isEmpty && drawing == nil }

    // MARK: - Drawing

    func drag(from start: CGPoint, to point: CGPoint, square: Bool) {
        guard tool != .text else { return }
        if drawing == nil { onInteract?() }
        switch tool {
        case .pen:
            if case .stroke(var points)? = drawing?.shape {
                // Every point would be a lot for a long stroke; one per two points of travel.
                if let last = points.last, hypot(point.x - last.x, point.y - last.y) < 2 { return }
                points.append(point)
                drawing?.shape = .stroke(points)
            } else {
                drawing = Mark(shape: .stroke([start, point]), ink: ink)
            }
        case .rectangle:
            drawing = Mark(shape: .rectangle(Self.box(start, point, square: square)), ink: ink)
        case .ellipse:
            drawing = Mark(shape: .ellipse(Self.box(start, point, square: square)), ink: ink)
        case .arrow:
            drawing = Mark(shape: .arrow(from: start, to: point), ink: ink)
        case .text:
            break
        }
    }

    func endDrag(at point: CGPoint) {
        if tool == .text {
            // A click: the text typed so far is kept, and a new one starts here.
            onInteract?()
            commitDraft()
            draft = TextDraft(at: point)
            return
        }
        defer { drawing = nil }
        guard let drawing, Self.isVisible(drawing.shape) else { return }
        marks.append(drawing)
    }

    func commitDraft() {
        guard let draft else { return }
        self.draft = nil
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        marks.append(Mark(shape: .text(text, at: draft.at), ink: ink))
    }

    func undo() {
        if draft != nil {
            draft = nil
        } else if !marks.isEmpty {
            marks.removeLast()
        }
    }

    func clear() {
        draft = nil
        drawing = nil
        marks.removeAll()
    }

    /// The rectangle a drag spans; with Shift, the square of its longer side.
    static func box(_ a: CGPoint, _ b: CGPoint, square: Bool) -> CGRect {
        var width = b.x - a.x
        var height = b.y - a.y
        if square {
            let side = max(abs(width), abs(height))
            width = width < 0 ? -side : side
            height = height < 0 ? -side : side
        }
        return CGRect(x: a.x, y: a.y, width: width, height: height).standardized
    }

    /// A click without a drag draws nothing worth keeping.
    static func isVisible(_ shape: Shape) -> Bool {
        switch shape {
        case .stroke(let points): points.count > 1
        case .rectangle(let rect), .ellipse(let rect): rect.width > 3 || rect.height > 3
        case .arrow(let from, let to): hypot(to.x - from.x, to.y - from.y) > 6
        case .text(let text, _): !text.isEmpty
        }
    }

    // MARK: - The image

    /// The page and its marks as a PNG, sharp on this screen. Only the page: marks drawn
    /// beside a phone-sized page are cut off.
    func png(scale: CGFloat) -> Data? {
        commitDraft()
        let renderer = ImageRenderer(content: AnnotationImage(snapshot: snapshot, pageRect: pageRect, marks: marks))
        renderer.scale = scale
        guard let image = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

// MARK: - Drawing the marks

/// How marks look, on screen and in the image: one routine for both.
enum AnnotationDrawing {
    static let lineWidth: CGFloat = 3
    static let textSize: CGFloat = 17
    /// Around each mark, so a dark mark shows on a dark page and a light one on a light page.
    private static let halo = Color.white.opacity(0.85)
    /// Behind text: more solid, so the page's own text doesn't show through.
    private static let textBacking = Color.white.opacity(0.94)

    static func draw(_ mark: BrowserAnnotation.Mark, in context: inout GraphicsContext) {
        let color = mark.ink.color
        let style = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
        let haloStyle = StrokeStyle(lineWidth: lineWidth + 3, lineCap: .round, lineJoin: .round)
        switch mark.shape {
        case .stroke(let points):
            var path = Path()
            path.addLines(points)
            context.stroke(path, with: .color(halo), style: haloStyle)
            context.stroke(path, with: .color(color), style: style)
        case .rectangle(let rect):
            let path = Path(roundedRect: rect, cornerRadius: 3)
            context.stroke(path, with: .color(halo), style: haloStyle)
            context.stroke(path, with: .color(color), style: style)
        case .ellipse(let rect):
            let path = Path(ellipseIn: rect)
            context.stroke(path, with: .color(halo), style: haloStyle)
            context.stroke(path, with: .color(color), style: style)
        case .arrow(let from, let to):
            let angle = atan2(to.y - from.y, to.x - from.x)
            let headLength: CGFloat = 16
            let spread: CGFloat = 0.45
            let left = CGPoint(x: to.x - headLength * cos(angle - spread), y: to.y - headLength * sin(angle - spread))
            let right = CGPoint(x: to.x - headLength * cos(angle + spread), y: to.y - headLength * sin(angle + spread))
            // The shaft stops inside the head, so its round end doesn't poke out of the tip.
            let shaftEnd = CGPoint(x: to.x - headLength * 0.6 * cos(angle), y: to.y - headLength * 0.6 * sin(angle))
            var shaft = Path()
            shaft.move(to: from)
            shaft.addLine(to: shaftEnd)
            var head = Path()
            head.move(to: to)
            head.addLine(to: left)
            head.addLine(to: right)
            head.closeSubpath()
            context.stroke(shaft, with: .color(halo), style: haloStyle)
            context.stroke(head, with: .color(halo), style: haloStyle)
            context.stroke(shaft, with: .color(color), style: style)
            context.fill(head, with: .color(color))
            context.stroke(head, with: .color(color), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        case .text(let text, let at):
            let resolved = context.resolve(Text(text).font(.system(size: textSize, weight: .semibold)).foregroundStyle(color))
            let size = resolved.measure(in: CGSize(width: 800, height: 600))
            let box = CGRect(x: at.x - 5, y: at.y - 3, width: size.width + 10, height: size.height + 6)
            context.fill(Path(roundedRect: box, cornerRadius: 5), with: .color(textBacking))
            context.draw(resolved, at: at, anchor: .topLeading)
        }
    }
}

/// The marks, drawn in the layer's coordinates.
private struct AnnotationCanvas: View {
    let marks: [BrowserAnnotation.Mark]

    var body: some View {
        Canvas { context, _ in
            for mark in marks { AnnotationDrawing.draw(mark, in: &context) }
        }
        .allowsHitTesting(false)
    }
}

/// What is copied and sent: the page's snapshot and the marks on it.
private struct AnnotationImage: View {
    let snapshot: NSImage
    let pageRect: CGRect
    let marks: [BrowserAnnotation.Mark]

    var body: some View {
        ZStack(alignment: .topLeading) {
            Image(nsImage: snapshot)
                .resizable()
                .frame(width: pageRect.width, height: pageRect.height)
            Canvas { context, _ in
                context.translateBy(x: -pageRect.minX, y: -pageRect.minY)
                for mark in marks { AnnotationDrawing.draw(mark, in: &context) }
            }
            .frame(width: pageRect.width, height: pageRect.height)
        }
        .frame(width: pageRect.width, height: pageRect.height)
    }
}

// MARK: - Over the page

/// The frozen page with the marks, taking every click and drag while annotating.
struct AnnotationLayer: View {
    let annotation: BrowserAnnotation
    @FocusState private var isTyping: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Image(nsImage: annotation.snapshot)
                .resizable()
                .frame(width: annotation.pageRect.width, height: annotation.pageRect.height)
                .offset(x: annotation.pageRect.minX, y: annotation.pageRect.minY)
            // Takes the drags; under the text field, which takes its own clicks.
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            annotation.drag(from: value.startLocation, to: value.location, square: NSEvent.modifierFlags.contains(.shift))
                        }
                        .onEnded { value in annotation.endDrag(at: value.location) }
                )
                .pointerStyle(annotation.tool == .text ? .horizontalText : .rectSelection)
            AnnotationCanvas(marks: annotation.marks + [annotation.drawing].compactMap { $0 })
            if let draft = annotation.draft {
                textField(at: draft.at)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .accessibilityLabel("Annotations on the page")
    }

    private func textField(at point: CGPoint) -> some View {
        TextField("Type, then Return", text: Binding(
            get: { annotation.draft?.text ?? "" },
            set: { annotation.draft?.text = $0 }
        ))
        .textFieldStyle(.plain)
        .font(.system(size: AnnotationDrawing.textSize, weight: .semibold))
        .foregroundStyle(annotation.ink.color)
        .fixedSize()
        .frame(minWidth: 140, alignment: .leading)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(annotation.ink.color.opacity(0.6), lineWidth: 1))
        // The box sits where the text will be drawn (its top left at the click).
        .offset(x: point.x - 5, y: point.y - 3)
        .focused($isTyping)
        .onAppear { isTyping = true }
        .onChange(of: annotation.draft?.at) { _, new in if new != nil { isTyping = true } }
        .onSubmit { annotation.commitDraft() }
        .onExitCommand { annotation.draft = nil }
    }
}

/// The floating bar at the bottom of the page while annotating.
struct AnnotationToolbar: View {
    @Environment(AppModel.self) private var model
    let annotation: BrowserAnnotation
    let browser: BrowserPane
    let pane: Pane
    let tab: TerminalTab
    @State private var copied = false

    private var isTyping: Bool { annotation.draft != nil }
    /// ⌘Z, ⌘C and Esc work for the whole window: only while this pane has the focus, so
    /// they still reach a terminal beside it (Esc interrupts agents).
    private var hasShortcuts: Bool { !isTyping && model.focusedPaneID == pane.id }
    private var agentPane: UUID? { model.agentPane(inTab: tab.id) }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(BrowserAnnotation.Tool.allCases) { tool in
                    toolButton(tool)
                }
            }
            divider
            HStack(spacing: 5) {
                ForEach(BrowserAnnotation.Ink.allCases) { ink in
                    swatch(ink)
                }
            }
            divider
            HStack(spacing: 2) {
                iconButton("arrow.uturn.backward", help: "Undo (⌘Z)") { annotation.undo() }
                    .keyboardShortcut(hasShortcuts ? KeyboardShortcut("z", modifiers: .command) : nil)
                    .disabled(annotation.marks.isEmpty && !isTyping)
                iconButton("trash", help: "Clear") { annotation.clear() }
                    .disabled(annotation.isEmpty && !isTyping)
            }
            divider
            Button(copied ? "Copied" : "Copy") { copy() }
                .keyboardShortcut(hasShortcuts ? KeyboardShortcut("c", modifiers: .command) : nil)
                .help("Copy the page with your marks as an image (⌘C)")
            Button(sendTitle) { send() }
                .buttonStyle(.borderedProminent)
                .disabled(agentPane == nil)
                .help(agentPane == nil
                      ? "No agent runs in this tab"
                      : "Paste the image into the agent's prompt, then type what you want done")
            Button("Done") { browser.stopAnnotating() }
                .keyboardShortcut(hasShortcuts ? KeyboardShortcut(.escape, modifiers: []) : nil)
                .help("Back to the page (Esc)")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .padding(.bottom, 12)
    }

    private var sendTitle: String {
        guard let agentPane, let name = model.registry.status(for: agentPane)?.agent else { return "Send to Agent" }
        return "Send to \(name)"
    }

    private var divider: some View {
        Theme.border.frame(width: 1, height: 18)
    }

    private func toolButton(_ tool: BrowserAnnotation.Tool) -> some View {
        Button {
            annotation.tool = tool
        } label: {
            Image(systemName: tool.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(annotation.tool == tool ? Theme.accentText : Theme.textSecondary)
                .frame(width: 26, height: 24)
                .background(annotation.tool == tool ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tool.label)
        .accessibilityLabel(tool.label)
        .accessibilityAddTraits(annotation.tool == tool ? .isSelected : [])
    }

    private func swatch(_ ink: BrowserAnnotation.Ink) -> some View {
        Button {
            annotation.ink = ink
        } label: {
            Circle()
                .fill(ink.color)
                .frame(width: 14, height: 14)
                .overlay(Circle().strokeBorder(.white.opacity(0.8), lineWidth: 1))
                .padding(2)
                .overlay(Circle().strokeBorder(annotation.ink == ink ? Theme.textPrimary : .clear, lineWidth: 1.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(ink.rawValue.capitalized)
        .accessibilityLabel("\(ink.rawValue.capitalized) ink")
        .accessibilityAddTraits(annotation.ink == ink ? .isSelected : [])
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.textSecondary)
        .help(help)
        .accessibilityLabel(help)
    }

    private var scale: CGFloat {
        browser.webView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func copy() {
        guard let png = annotation.png(scale: scale) else { return }
        AppModel.putImageOnPasteboard(png)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    private func send() {
        guard let agentPane, let png = annotation.png(scale: scale) else { return }
        model.sendImage(png, toAgent: agentPane)
        browser.stopAnnotating()
    }
}
