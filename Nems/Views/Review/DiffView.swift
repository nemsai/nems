import SwiftUI

/// One file's diff, unified or side by side, with comments on lines.
struct DiffView: View, Equatable {
    let file: GitFileChange
    /// Parsed, laid out and colored in the background.
    let document: DiffDocument
    let isSplit: Bool
    let review: ReviewModel

    /// The line a comment is being written for.
    @State private var draft: Anchor?
    @State private var draftText = ""
    /// The visible width: unified rows are at least this wide, so their tint reaches
    /// the edge while long lines scroll sideways.
    @State private var viewportWidth: CGFloat = 0
    /// Side by side: how far both columns' code is scrolled sideways.
    @State private var sideScroll = SideScroll()
    /// Code selected by dragging across lines (a `Text` per line can't select across
    /// them). Only the rows read it, so dragging redraws those and not the whole diff.
    @State private var selection = DiffSelectionState()
    @State private var rowFrames = RowFrames()
    @State private var isDragging = false
    @FocusState private var hasFocus: Bool
    /// The rows' coordinates, for finding the line and column under the pointer.
    private static let contentSpace = "diff-content"

    static var codeCharacterWidth: CGFloat { characterWidth }
    /// The width of one character of the diff's code.
    private static let characterWidth = ("0" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)]).width

    /// Side by side: how much wider the longest line is than a column's code area (the
    /// column less its line number, marker and padding). 0: everything fits.
    private var sideOverflow: CGFloat {
        guard isSplit, viewportWidth > 0 else { return 0 }
        let codeArea = (viewportWidth - 1) / 2 - 38 - 14 - 8
        return max(0, (CGFloat(document.longestLine) * Self.characterWidth + 12 - codeArea).rounded(.up))
    }

    /// Where a comment goes: a line by its number on one side.
    struct Anchor: Equatable {
        var line: Int
        var isRemovedLine: Bool
        var text: String
        var key: AnchorKey { AnchorKey(line: line, isRemovedLine: isRemovedLine) }
    }

    struct AnchorKey: Hashable {
        var line: Int
        var isRemovedLine: Bool
    }

    /// Redrawn only when what it shows changed: the panel above updates for many reasons
    /// (a refresh, the commit box), and walking every row of a long diff each time is
    /// what made it lag. Comments are read inside, so adding one still redraws.
    static func == (lhs: DiffView, rhs: DiffView) -> Bool {
        lhs.file == rhs.file && lhs.document == rhs.document && lhs.isSplit == rhs.isSplit && lhs.review === rhs.review
    }

    private var diff: GitDiff { document.diff }
    private var rows: [DiffRow] { isSplit ? document.splitRows : document.unifiedRows }

    var body: some View {
        if diff.isBinary {
            message("Binary file — no line changes to show.")
        } else if diff.hunks.isEmpty {
            message(file.kind == .deleted ? "Deleted." : file.kind == .renamed ? "Renamed from \(file.oldPath ?? "another name"); the content is the same." : "No changes to show.")
        } else {
            // The file's comments by line, looked up once rather than filtered per row.
            let comments = Dictionary(grouping: review.comments.filter { $0.path == file.path }) {
                AnchorKey(line: $0.line, isRemovedLine: $0.isRemovedLine)
            }
            // Lines never wrap: every row is one line tall, whatever the width, so resizing
            // or zooming the panel only moves rows instead of re-measuring every line
            // (wrapping is what made filling the window lag). Unified scrolls sideways
            // for long lines. Side by side too: the rows stay where they are (line numbers,
            // the divider, comments) and both columns' code moves by the same amount.
            let overflow = sideOverflow
            ScrollView(isSplit && overflow == 0 ? .vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        switch row {
                        case .header(let hunk):
                            if isSplit, overflow > 0 {
                                PinnedRow(scroll: sideScroll, width: viewportWidth) { hunkHeader(hunk) }
                            } else {
                                hunkHeader(hunk)
                                    .frame(minWidth: isSplit || viewportWidth == 0 ? nil : viewportWidth, alignment: .leading)
                            }
                        case .line(let line):
                            VStack(alignment: .leading, spacing: 0) {
                                DiffLineRow(line: line, code: code(line), showsBothNumbers: true, minWidth: viewportWidth,
                                            selection: selection, row: index, side: .unified) { startComment(on: line) }
                                    .equatable()
                                    .modifier(RowFrameReporter(frames: rowFrames, id: row.id, index: index, space: Self.contentSpace))
                                commentsBelow(anchor(for: line), comments)
                                    .frame(width: viewportWidth > 0 ? viewportWidth : nil, alignment: .leading)
                            }
                        case .pair(let pair):
                            let content = VStack(alignment: .leading, spacing: 0) {
                                splitRow(pair, index: index, shifted: overflow > 0)
                                    .modifier(RowFrameReporter(frames: rowFrames, id: row.id, index: index, space: Self.contentSpace))
                                commentsBelow(pair.right.flatMap(anchor) ?? pair.left.flatMap(anchor), comments)
                                if let left = pair.left.flatMap(anchor), let right = pair.right.flatMap(anchor), left != right {
                                    commentsBelow(left, comments)
                                }
                            }
                            if overflow > 0 {
                                PinnedRow(scroll: sideScroll, width: viewportWidth) { content }
                            } else {
                                content
                            }
                        }
                    }
                    if diff.isTruncated {
                        message("The diff is long; the rest isn't shown.")
                    }
                }
                .coordinateSpace(.named(Self.contentSpace))
                .contentShape(Rectangle())
                .gesture(selectGesture)
                .simultaneousGesture(clickGesture)
                .focusable()
                .focusEffectDisabled()
                .focused($hasFocus)
                .onCopyCommand { copyItems() }
                .onExitCommand { selection.value = nil }
                .onChange(of: hasFocus) { selection.isActive = hasFocus }
                .onChange(of: isSplit) { selection.value = nil }
                .contextMenu {
                    Button("Copy") { copySelection() }
                }
                .padding(.bottom, 12)
                // Side by side and too wide: as wide as the overflow, for the scroller.
                .frame(width: overflow > 0 ? viewportWidth + overflow : nil, alignment: .leading)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in
                if isSplit { sideScroll.x = max(0, x) }
            }
            // A new file starts at the top, with fresh rows (lines of two files can share ids).
            .id(document.path)
            .thinScrollIndicator()
        }
    }

    private func code(_ line: GitDiff.Line) -> AttributedString {
        document.code[line.id] ?? AttributedString(line.text).expandingTabs()
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(24)
    }

    private func hunkHeader(_ hunk: GitDiff.Hunk) -> some View {
        Text(hunk.header.isEmpty ? "⋯" : hunk.header)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Theme.chip)
    }

    // MARK: - Side by side

    private func splitRow(_ pair: DiffPair, index: Int, shifted: Bool) -> some View {
        // Exactly half each: a long line must never move the divider.
        let column = viewportWidth > 0 ? max(0, (viewportWidth - 1) / 2) : nil
        return HStack(alignment: .top, spacing: 0) {
            side(pair.left, row: index, selectionSide: .old, shifted: shifted)
                .frame(width: column)
            Theme.hairline.frame(width: 1)
            side(pair.right, row: index, selectionSide: .new, shifted: shifted)
                .frame(width: column)
        }
        .frame(height: DiffLineRow.height)
    }

    @ViewBuilder
    private func side(_ line: GitDiff.Line?, row: Int, selectionSide: DiffSelection.Side, shifted: Bool) -> some View {
        if let line {
            DiffLineRow(line: line, code: code(line), showsBothNumbers: false, minWidth: nil, selection: selection,
                        row: row, side: selectionSide, shift: shifted ? sideScroll : nil) { startComment(on: line) }
                .equatable()
                .frame(maxWidth: .infinity)
        } else {
            Theme.chip.opacity(0.5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Selecting code

    /// Where a row's code starts, from the row's left edge: two line numbers and the
    /// marker in unified (42 + 42 + 14), one number and the marker per column side by side.
    private static let unifiedCodeStart: CGFloat = 98
    private static let sideCodeStart: CGFloat = 56

    /// Dragging across code selects it, from character to character and line to line.
    private var selectGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.contentSpace))
            .onChanged { value in
                if !isDragging {
                    // Started on a comment (its text field, its buttons): not a selection.
                    guard rowFrames.row(at: value.startLocation.y) != nil,
                          let start = point(at: value.startLocation, side: nil) else { return }
                    isDragging = true
                    hasFocus = true
                    // With Shift: extends the selection there is.
                    if NSEvent.modifierFlags.contains(.shift), let current = selection.value, current.side == start.side {
                        selection.value?.focus = start.point
                    } else {
                        selection.value = DiffSelection(side: start.side, anchor: start.point, focus: start.point)
                    }
                }
                guard let current = selection.value, let end = point(at: value.location, side: current.side),
                      end.point != current.focus else { return }
                selection.value?.focus = end.point
            }
            .onEnded { _ in isDragging = false }
    }

    /// A click on a line clears the selection; with Shift, it extends it to there.
    private var clickGesture: some Gesture {
        SpatialTapGesture(coordinateSpace: .named(Self.contentSpace))
            .onEnded { value in
                // A click in a comment is for the comment (its text field keeps the focus).
                guard rowFrames.row(at: value.location.y) != nil else { return }
                hasFocus = true
                if NSEvent.modifierFlags.contains(.shift), let current = selection.value,
                   let end = point(at: value.location, side: current.side) {
                    selection.value?.focus = end.point
                } else {
                    selection.value = nil
                }
            }
    }

    /// The line and column under `location`: the line row it's on, or the nearest one
    /// above it (between rows: a hunk header, a comment), on `side` when given.
    private func point(at location: CGPoint, side fixedSide: DiffSelection.Side?) -> (side: DiffSelection.Side, point: DiffSelection.Point)? {
        guard let row = rowFrames.row(at: location.y) ?? rowFrames.nearestRow(to: location.y) else { return nil }
        let side: DiffSelection.Side
        let codeStart: CGFloat
        if isSplit {
            // Side by side rows are pinned while code scrolls sideways; both moves cancel
            // out for the code, so only which column is under the pointer needs the scroll.
            let column = viewportWidth > 0 ? (viewportWidth - 1) / 2 : 0
            let isRight = fixedSide.map { $0 == .new } ?? (location.x - (sideOverflow > 0 ? sideScroll.x : 0) > column)
            side = isRight ? .new : .old
            codeStart = (isRight ? column + 1 : 0) + Self.sideCodeStart
        } else {
            side = .unified
            codeStart = Self.unifiedCodeStart
        }
        let column = max(0, Int(((location.x - codeStart) / Self.characterWidth).rounded()))
        return (side, DiffSelection.Point(row: row, column: column))
    }

    private func line(at row: Int, side: DiffSelection.Side) -> GitDiff.Line? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .header: return nil
        case .line(let line): return side == .unified ? line : nil
        case .pair(let pair): return side == .old ? pair.left : side == .new ? pair.right : nil
        }
    }

    /// The selected code as plain text: the lines' own text (tabs and all), without line
    /// numbers or +/− markers. Side by side, only the column the selection started in.
    private var selectedText: String? {
        guard let selection = selection.value, !selection.isEmpty else { return nil }
        let start = selection.start
        let end = selection.end
        var lines: [String] = []
        for row in start.row...end.row {
            guard let line = line(at: row, side: selection.side), line.kind != .note else { continue }
            let from = row == start.row ? start.column : 0
            let to = row == end.row ? end.column : Int.max
            lines.append(CodeColumns.slice(line.text, from: from, to: to))
        }
        let text = lines.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private func copyItems() -> [NSItemProvider] {
        guard let text = selectedText else { return [] }
        return [NSItemProvider(object: text as NSString)]
    }

    private func copySelection() {
        guard let text = selectedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Comments

    private func anchor(for line: GitDiff.Line) -> Anchor? {
        switch line.kind {
        case .removed: line.oldNumber.map { Anchor(line: $0, isRemovedLine: true, text: line.text) }
        case .added, .context: line.newNumber.map { Anchor(line: $0, isRemovedLine: false, text: line.text) }
        case .note: nil
        }
    }

    private func startComment(on line: GitDiff.Line) {
        guard let anchor = anchor(for: line) else { return }
        draft = anchor
        draftText = ""
    }

    @ViewBuilder
    private func commentsBelow(_ anchor: Anchor?, _ comments: [AnchorKey: [ReviewComment]]) -> some View {
        if let anchor {
            ForEach(comments[anchor.key] ?? []) { comment in
                CommentCard(comment: comment) { review.removeComment(comment.id) }
            }
            if draft == anchor {
                CommentEditor(text: $draftText) {
                    let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        review.addComment(ReviewComment(path: file.path, line: anchor.line, isRemovedLine: anchor.isRemovedLine, lineText: anchor.text, text: text))
                    }
                    draft = nil
                } onCancel: {
                    draft = nil
                }
            }
        }
    }
}

/// A line of the diff: numbers, marker, code. Hover it to comment.
private struct DiffLineRow: View, Equatable {
    let line: GitDiff.Line
    /// The code, already colored.
    let code: AttributedString
    let showsBothNumbers: Bool
    /// Unified: the row is at least this wide and its code keeps its full length (the
    /// diff scrolls sideways). nil (side by side): the code is cut at the column's edge.
    let minWidth: CGFloat?
    /// The diff's selection, and where this line is in it.
    let selection: DiffSelectionState
    let row: Int
    let side: DiffSelection.Side
    /// Side by side, when lines are wider than the column: the code moves by this much.
    var shift: SideScroll?
    let onComment: () -> Void
    @State private var isHovered = false

    /// One line of 11.5-point monospaced code with its padding.
    static let height: CGFloat = 16

    /// A line's colored code follows from the line itself, so comparing the line (and
    /// not the attributed text, nor the closure) is enough.
    static func == (lhs: DiffLineRow, rhs: DiffLineRow) -> Bool {
        lhs.line == rhs.line && lhs.showsBothNumbers == rhs.showsBothNumbers && lhs.minWidth == rhs.minWidth
            && lhs.shift === rhs.shift && lhs.selection === rhs.selection && lhs.row == rhs.row && lhs.side == rhs.side
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if showsBothNumbers {
                number(line.oldNumber)
                number(line.newNumber)
            } else {
                number(line.kind == .removed ? line.oldNumber : line.newNumber)
            }
            Text(marker)
                .foregroundStyle(markerColor)
                .frame(width: 14)
            if let shift {
                // The full line, moved sideways with the other column and cut at this one's edge.
                ShiftedCode(shift: shift) {
                    codeText
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .background(alignment: .leading) { selectionHighlight }
                }
                // Narrower than the line it holds: the rest is scrolled to, not laid out.
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()
            } else {
                let text = codeText
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // Unified: the full line, measured once at its natural width; a new
                    // panel width doesn't lay it out again.
                    .fixedSize(horizontal: minWidth != nil, vertical: false)
                    .background(alignment: .leading) { selectionHighlight }
                if minWidth == nil {
                    // Side by side: a selection past the line's end stays in its column.
                    text.frame(maxWidth: .infinity, alignment: .leading).clipped()
                } else {
                    text
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11.5, design: .monospaced))
        .padding(.trailing, 8)
        .frame(minWidth: minWidth, maxWidth: minWidth == nil ? .infinity : nil, alignment: .leading)
        .frame(height: Self.height)
        .background(background)
        .overlay(alignment: .topLeading) {
            if isHovered, line.kind != .note {
                Button(action: onComment) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .padding(.leading, 2)
                .help("Comment on this line")
            }
        }
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var codeText: some View {
        Group {
                if line.kind == .note {
                    Text(line.text).italic().foregroundStyle(Theme.textSecondary)
                } else {
                    if line.clipped > 0 {
                        Text(code)
                            .foregroundStyle(Theme.textPrimary)
                        + Text("  … \(line.clipped.formatted()) more characters")
                            .foregroundStyle(Theme.textSecondary)
                            .italic()
                    } else {
                        Text(code)
                            .foregroundStyle(Theme.textPrimary)
                    }
                }
        }
        .pointerStyle(.horizontalText)
    }

    /// Behind the selected characters; to the row's edge when the selection goes on to
    /// the next line.
    @ViewBuilder
    private var selectionHighlight: some View {
        if line.kind != .note, let current = selection.value, current.side == side, let selected = current.columns(row: row) {
            let width = DiffView.codeCharacterWidth
            let start = CGFloat(selected.lowerBound) * width
            let length = selected.upperBound == Int.max ? 4000 : CGFloat(selected.upperBound - selected.lowerBound) * width
            Color(nsColor: selection.isActive ? .selectedTextBackgroundColor : .unemphasizedSelectedTextBackgroundColor)
                .frame(width: max(2, length), height: Self.height)
                .offset(x: start)
        }
    }

    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .foregroundStyle(Theme.textSecondary.opacity(0.7))
            .frame(width: 38, alignment: .trailing)
            .padding(.trailing, 4)
    }

    private var marker: String {
        switch line.kind {
        case .added: "+"
        case .removed: "−"
        default: " "
        }
    }

    private var markerColor: Color {
        line.kind == .added ? Theme.done : line.kind == .removed ? Theme.alert : Theme.textSecondary
    }

    private var background: Color {
        switch line.kind {
        case .added: Theme.done.opacity(0.13)
        case .removed: Theme.alert.opacity(0.13)
        default: .clear
        }
    }
}

/// A comment waiting to be sent, under the line it's about.
private struct CommentCard: View {
    let comment: ReviewComment
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "text.bubble")
                .foregroundStyle(Theme.accent)
            Text(comment.text)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Button(action: onDelete) {
                Image(systemName: "trash").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textSecondary)
            .help("Delete this comment")
        }
        .padding(8)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.accentBorder))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}

/// Writing a comment: ⌘↩ adds it, esc cancels.
private struct CommentEditor: View {
    @Binding var text: String
    let onSave: () -> Void
    let onCancel: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            TextField("Comment for the agent", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .lineLimit(2...6)
                .focused($isFocused)
                .padding(7)
                .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.accentBorder))
                .onSubmit(onSave)
            HStack {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                // Return adds it (the field submits); ⌘↩ is the panel's Commit.
                Button("Add Comment", action: onSave)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .onAppear { isFocused = true }
    }
}

/// Code selected in a diff, from where the drag started (`anchor`) to where it is now.
struct DiffSelection: Equatable {
    /// Unified, or one column of side by side (a selection stays in the column it began in).
    enum Side { case unified, old, new }

    struct Point: Comparable {
        /// The row's index in the diff's rows.
        var row: Int
        /// In columns of drawn code (`CodeColumns`).
        var column: Int

        static func < (lhs: Point, rhs: Point) -> Bool {
            (lhs.row, lhs.column) < (rhs.row, rhs.column)
        }
    }

    var side: Side
    var anchor: Point
    var focus: Point

    var start: Point { min(anchor, focus) }
    var end: Point { max(anchor, focus) }
    var isEmpty: Bool { anchor == focus }

    /// The selected columns of `row`: to `Int.max` where the selection goes on below.
    func columns(row: Int) -> Range<Int>? {
        guard !isEmpty, row >= start.row, row <= end.row else { return nil }
        let from = row == start.row ? start.column : 0
        let to = row == end.row ? end.column : Int.max
        return from < to ? from..<to : nil
    }
}

/// A diff's selection, observed by its rows.
@Observable
final class DiffSelectionState {
    var value: DiffSelection?
    /// The diff has the focus: the selection shows in the selection color, else in gray.
    var isActive = false
}

/// Where the line rows on screen are, for finding the one under the pointer. Not
/// observed: rows report their frames as they lay out, which mustn't redraw the diff.
/// By row id, and only rows on screen (lazy rows drop theirs when they go), so a row of
/// the other layout, or one laid out before a comment moved it, is never picked.
final class RowFrames {
    private var frames: [String: (index: Int, frame: CGRect)] = [:]

    func set(_ id: String, index: Int, frame: CGRect) { frames[id] = (index, frame) }
    func remove(_ id: String) { frames[id] = nil }

    /// The row at `y`, if a line row is there.
    func row(at y: CGFloat) -> Int? {
        frames.values.first { $0.frame.minY <= y && y < $0.frame.maxY }?.index
    }

    /// The nearest row above `y` (between rows: a header, a comment), else the first.
    func nearestRow(to y: CGFloat) -> Int? {
        frames.values.filter { $0.frame.maxY <= y }.max { $0.frame.maxY < $1.frame.maxY }?.index
            ?? frames.values.min { $0.frame.minY < $1.frame.minY }?.index
    }
}

/// A line row telling `RowFrames` where it is.
private struct RowFrameReporter: ViewModifier {
    let frames: RowFrames
    let id: String
    let index: Int
    let space: String

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { frames.set(id, index: index, frame: $0) }
            .onDisappear { frames.remove(id) }
    }
}

/// How far side by side's code is scrolled sideways. Only the views that move with it
/// read it, so scrolling redraws those and not the rows around them.
@Observable
final class SideScroll {
    var x: CGFloat = 0
}

/// A row kept in view while the diff scrolls sideways: the whole width, moved back by
/// the scroll, so only its code (`ShiftedCode`) appears to scroll.
private struct PinnedRow<Content: View>: View {
    let scroll: SideScroll
    let width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: width, alignment: .leading)
            .offset(x: scroll.x)
    }
}

/// One side's code, moved by the sideways scroll.
private struct ShiftedCode<Content: View>: View {
    let shift: SideScroll
    @ViewBuilder let content: Content

    var body: some View {
        content.offset(x: -shift.x)
    }
}
