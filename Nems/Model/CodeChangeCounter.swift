import AppKit
import Observation

/// Lines added and removed in the selected tab's repository, for the Code button.
///
/// Kept cheap: one `git diff --shortstat` at a time, off the main thread, for the selected
/// tab only, every few seconds and only while Nems is in front. While the Code panel is
/// open it runs no git at all and reads the panel's own totals. The main thread only
/// writes when the numbers change.
@MainActor @Observable
final class CodeChangeCounter {
    static let shared = CodeChangeCounter()

    struct Counts: Equatable {
        var tabID: UUID
        var added: Int
        var removed: Int
        /// Changed files, new (untracked) ones included: what the dot shows. A new file or
        /// a changed image has no lines in `git diff` but is still a change.
        var files: Int
        var newFiles = 0

        var hasChanges: Bool { files > 0 || added > 0 || removed > 0 }
    }

    /// For the selected tab; nil outside a repository or before the first count.
    private(set) var counts: Counts?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isCounting = false
    /// A count was asked for while one ran: run again right after it.
    @ObservationIgnored private var countAgain = false

    private static let interval: Duration = .seconds(5)

    private init() {}

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.count()
                try? await Task.sleep(for: Self.interval)
            }
        }
        // Nothing is counted while Nems is in the back; count as soon as it's in front.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { CodeChangeCounter.shared.refreshSoon() }
        }
    }

    /// Counts now (after a tab switch), instead of at the next tick.
    func refreshSoon() {
        Task { await count() }
    }

    private func count() async {
        let model = AppModel.shared
        guard NSApp.isActive, let workspace = model.selectedWorkspace, let tab = model.selectedTab else { return }
        guard !isCounting else {
            // A tab switch during a count: its count follows, not at the next tick.
            countAgain = true
            return
        }
        if model.isReviewPanelOpen {
            // The panel follows the repository already.
            let review = ReviewStore.shared.model(for: tab.id)
            if review.root != nil, !review.isLoading {
                set(Counts(tabID: tab.id, added: review.totalAdded, removed: review.totalRemoved,
                           files: review.trackedFiles.count + review.untrackedFiles.count, newFiles: review.untrackedFiles.count))
            } else if review.isNotRepository {
                set(nil)
            }
            // Otherwise the panel hasn't read the repository yet (it just opened): the
            // last count stays until it has.
            return
        }
        let directory = ReviewPanel.directory(of: tab, in: workspace, model: model)
        isCounting = true
        let result = await Self.changes(in: directory)
        isCounting = false
        // The tab may have changed meanwhile: count the one in front now.
        if countAgain || model.selectedTab?.id != tab.id {
            countAgain = false
            if model.selectedTab?.id != tab.id {
                await count()
                return
            }
        }
        set(result.map { Counts(tabID: tab.id, added: $0.added, removed: $0.removed, files: $0.files, newFiles: $0.newFiles) })
    }

    /// Lines from `git diff`, files from `git status` (new files too); nil outside a repository.
    private static func changes(in directory: String) async -> (added: Int, removed: Int, files: Int, newFiles: Int)? {
        async let lines = shortstat(in: directory)
        async let status = Git.run(["status", "--porcelain=v1", "-z", "--untracked-files=normal"], in: directory)
        let (counted, listed) = await (lines, status)
        guard listed.succeeded else { return counted.map { ($0.added, $0.removed, 0, 0) } }
        var files = 0
        var newFiles = 0
        var fields = listed.output.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        while let field = fields.next() {
            guard field.count > 3 else { continue }
            files += 1
            if field.hasPrefix("??") { newFiles += 1 }
            // A rename is followed by the path it came from.
            if field.first == "R" || field.first == "C" { _ = fields.next() }
        }
        return (counted?.added ?? 0, counted?.removed ?? 0, files, newFiles)
    }

    private func set(_ new: Counts?) {
        if new != counts { counts = new }
    }

    /// "3 files changed, 15 insertions(+), 5 deletions(-)" against HEAD (staged or not);
    /// nil outside a repository.
    private static func shortstat(in directory: String) async -> (added: Int, removed: Int)? {
        var result = await Git.run(["diff", "HEAD", "--shortstat", "--no-ext-diff", "--no-color"], in: directory)
        if !result.succeeded {
            // A repository without commits yet.
            result = await Git.run(["diff", Git.emptyTree, "--shortstat", "--no-ext-diff", "--no-color"], in: directory)
            guard result.succeeded else { return nil }
        }
        func number(before word: String) -> Int {
            guard let range = result.output.range(of: word) else { return 0 }
            let digits = result.output[..<range.lowerBound].reversed().drop { $0 == " " }.prefix { $0.isNumber }
            return Int(String(digits.reversed())) ?? 0
        }
        return (number(before: " insertion"), number(before: " deletion"))
    }
}
