import AppKit
import SwiftUI

/// A run's output as one read-only text view, so a selection can span any number of
/// lines and be copied with ⌘C or the context menu.
struct RunOutputText: NSViewRepresentable {
    let lines: [String]
    /// Lines left out above `lines`, so coloring still knows where the output starts.
    let hiddenLines: Int
    let isActive: Bool
    let color: (_ line: String, _ index: Int, _ count: Int) -> Color

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.textContainerInset = NSSize(width: 12, height: 14)
        textView.textContainer?.lineFragmentPadding = 4
        textView.layoutManager?.allowsNonContiguousLayout = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView,
              let storage = textView.textStorage else { return }
        let key = Coordinator.Key(lines: lines, hiddenLines: hiddenLines, isActive: isActive)
        guard key != context.coordinator.key else { return }
        context.coordinator.key = key

        // While it runs, stay at the end unless the user scrolled up to read.
        let clip = scrollView.contentView
        let wasAtEnd = clip.bounds.maxY >= (scrollView.documentView?.frame.height ?? 0) - 24
        let selection = textView.selectedRanges

        storage.setAttributedString(attributed())

        let length = storage.length
        textView.selectedRanges = selection.compactMap {
            let range = $0.rangeValue
            guard range.location <= length else { return nil }
            return NSValue(range: NSRange(location: range.location, length: min(range.length, length - range.location)))
        }.nilIfEmpty ?? [NSValue(range: NSRange(location: 0, length: 0))]
        if isActive, wasAtEnd { textView.scrollToEndOfDocument(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        struct Key: Equatable {
            var lines: [String]
            var hiddenLines: Int
            var isActive: Bool
        }
        var key: Key?
    }

    private func attributed() -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let result = NSMutableAttributedString()
        let count = lines.count + hiddenLines
        // Consecutive lines of one color go in as one run.
        var run = ""
        var runColor: Color?
        func flush() {
            guard let runColor, !run.isEmpty else { return }
            result.append(NSAttributedString(string: run, attributes: [
                .font: font, .foregroundColor: NSColor(runColor), .paragraphStyle: paragraph,
            ]))
            run = ""
        }
        for (offset, line) in lines.enumerated() {
            let lineColor = color(line, offset + hiddenLines, count)
            if lineColor != runColor {
                flush()
                runColor = lineColor
            }
            run += offset == lines.count - 1 ? line : line + "\n"
        }
        flush()
        return result
    }
}

private extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}
