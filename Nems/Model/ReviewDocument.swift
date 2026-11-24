import SwiftUI

/// Lines added and removed in a file.
nonisolated struct GitLineCount: Equatable, Sendable {
    var added: Int
    var removed: Int
}

/// What the Code panel lists for a repository: read and parsed off the main thread.
nonisolated struct GitSnapshot: Sendable {
    var files: [GitFileChange]
    var lineCounts: [String: GitLineCount]
    var branch: GitBranchState
    /// The repository's local branches, most recent first.
    var localBranches: [String]
    /// Branches checked out in another worktree, and its folder.
    var branchWorktrees: [String: String] = [:]
    /// Changes when anything listed changes; the main thread only compares this.
    var signature: Int
}

/// A side-by-side row: the old line on the left, the new one on the right.
nonisolated struct DiffPair: Identifiable, Sendable {
    var id: Int
    var left: GitDiff.Line?
    var right: GitDiff.Line?

    /// Removed and added lines next to each other, in the order they come.
    static func pairs(_ lines: [GitDiff.Line]) -> [DiffPair] {
        var pairs: [DiffPair] = []
        var removed: [GitDiff.Line] = []
        var added: [GitDiff.Line] = []
        func flush() {
            for index in 0..<max(removed.count, added.count) {
                let left = index < removed.count ? removed[index] : nil
                let right = index < added.count ? added[index] : nil
                pairs.append(DiffPair(id: (left ?? right)!.id, left: left, right: right))
            }
            removed = []
            added = []
        }
        for line in lines {
            switch line.kind {
            case .removed: removed.append(line)
            case .added: added.append(line)
            case .context, .note:
                flush()
                pairs.append(DiffPair(id: line.id, left: line, right: line))
            }
        }
        flush()
        return pairs
    }
}

/// Columns of a line of code as the diff draws it: monospaced, with a tab reaching the
/// next multiple of 4, so a column is a fixed distance from the start of the code.
nonisolated enum CodeColumns {
    static let tabWidth = 4

    /// The characters of `text` that start in columns `from..<to`.
    static func slice(_ text: String, from: Int, to: Int) -> String {
        var result = ""
        var column = 0
        for character in text {
            guard column < to else { break }
            if column >= from { result.append(character) }
            column += character == "\t" ? tabWidth - column % tabWidth : 1
        }
        return result
    }
}

extension AttributedString {
    /// Tabs as spaces up to the next multiple of 4 columns (`CodeColumns`), keeping the
    /// colors: a tab drawn by `Text` lands on its own stops, not on a column.
    nonisolated func expandingTabs() -> AttributedString {
        guard characters.contains("\t") else { return self }
        var result = AttributedString()
        var column = 0
        for run in runs {
            var text = ""
            for character in self[run.range].characters {
                if character == "\t" {
                    let width = CodeColumns.tabWidth - column % CodeColumns.tabWidth
                    text += String(repeating: " ", count: width)
                    column += width
                } else {
                    text.append(character)
                    column += 1
                }
            }
            result += AttributedString(text, attributes: run.attributes)
        }
        return result
    }
}

/// One row of the diff list.
nonisolated enum DiffRow: Identifiable, Sendable {
    case header(GitDiff.Hunk)
    case line(GitDiff.Line)
    case pair(DiffPair)

    var id: String {
        switch self {
        case .header(let hunk): "h\(hunk.id)"
        case .line(let line): "l\(line.id)"
        case .pair(let pair): "p\(pair.id)"
        }
    }
}

/// A file's diff, ready to draw: parsed, laid out in rows both ways, and colored. Built
/// in the background, so showing it only takes the main thread to draw what's on screen.
nonisolated struct DiffDocument: Sendable, Equatable {
    let path: String
    let diff: GitDiff
    /// Changes when the diff changes.
    let signature: Int
    let unifiedRows: [DiffRow]
    let splitRows: [DiffRow]
    /// The colored code of each line, by line id.
    let code: [Int: AttributedString]
    /// The longest line, in characters (a tab counts 4, a clipped line its note too):
    /// how far side by side scrolls sideways.
    let longestLine: Int

    /// The signature stands for the content: comparing it is enough (and cheap), so a
    /// refresh that read the same diff doesn't make SwiftUI walk thousands of rows.
    static func == (lhs: DiffDocument, rhs: DiffDocument) -> Bool {
        lhs.path == rhs.path && lhs.signature == rhs.signature
    }

    init(path: String, diff: GitDiff, signature: Int) {
        self.path = path
        self.diff = diff
        self.signature = signature
        unifiedRows = diff.hunks.flatMap { hunk in [DiffRow.header(hunk)] + hunk.lines.map(DiffRow.line) }
        splitRows = diff.hunks.flatMap { hunk in [DiffRow.header(hunk)] + DiffPair.pairs(hunk.lines).map(DiffRow.pair) }
        let highlighter = SyntaxHighlighter(path: path)
        var code: [Int: AttributedString] = [:]
        var longest = 0
        for hunk in diff.hunks {
            for line in hunk.lines where line.kind != .note {
                code[line.id] = highlighter.highlight(line.text.isEmpty ? " " : line.text).expandingTabs()
                let tabs = line.text.utf8.reduce(0) { $1 == 9 ? $0 + 1 : $0 }
                longest = max(longest, line.text.count + tabs * 3 + (line.clipped > 0 ? 28 : 0))
            }
        }
        self.code = code
        longestLine = longest
    }
}
