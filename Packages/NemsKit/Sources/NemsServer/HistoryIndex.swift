import Foundation
import SQLite3
import NemsProtocol

/// The searchable history of every session: output lines and command lines in SQLite,
/// with an FTS5 trigram index so partial words and paths match ("redir" finds
/// "redirect.ts").
///
/// Output is collected as it arrives and written in small batches on a queue of its own,
/// so indexing never holds up a terminal.
public final class HistoryIndex: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.nems.history-index", qos: .utility)
    private var db: OpaquePointer?
    private var flushTimer: DispatchSourceTimer?

    // Confined to `queue`.
    private var pending: [UUID: Data] = [:]
    private var inAlternateScreen: [UUID: Bool] = [:]
    /// Between a prompt mark (OSC 133 A) and the command starting (C), per session.
    private var inPrompt: [UUID: Bool] = [:]
    /// Recently indexed lines per session; redraws repeat lines, which are kept once.
    private var recent: [UUID: [String]] = [:]
    private var excluded: Set<UUID> = []
    /// The last command line per session: its echo after the prompt is not kept twice.
    private var lastCommand: [UUID: String] = [:]
    private var retentionDays: Int?

    public init?(path: URL) {
        try? FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            return nil
        }
        let schema = [
            "PRAGMA journal_mode=WAL",
            "PRAGMA synchronous=NORMAL",
            """
            CREATE TABLE IF NOT EXISTS sessions(
                id TEXT PRIMARY KEY, workspace_id TEXT, workspace TEXT, tab TEXT, agent TEXT,
                directory TEXT, started REAL, indexed INTEGER NOT NULL DEFAULT 1)
            """,
            "CREATE TABLE IF NOT EXISTS lines(id INTEGER PRIMARY KEY, session TEXT NOT NULL, at REAL NOT NULL, command INTEGER NOT NULL, text TEXT NOT NULL)",
            "CREATE INDEX IF NOT EXISTS lines_session ON lines(session, id)",
            "CREATE INDEX IF NOT EXISTS lines_at ON lines(at)",
            "CREATE VIRTUAL TABLE IF NOT EXISTS lines_fts USING fts5(text, content='lines', content_rowid='id', tokenize='trigram')",
            "CREATE TRIGGER IF NOT EXISTS lines_ai AFTER INSERT ON lines BEGIN INSERT INTO lines_fts(rowid, text) VALUES (new.id, new.text); END",
            "CREATE TRIGGER IF NOT EXISTS lines_ad AFTER DELETE ON lines BEGIN INSERT INTO lines_fts(lines_fts, rowid, text) VALUES ('delete', old.id, old.text); END",
        ]
        for statement in schema where sqlite3_exec(db, statement, nil, nil, nil) != SQLITE_OK {
            sqlite3_close(db)
            return nil
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in self?.flush() }
        flushTimer = timer
        timer.resume()
    }

    deinit {
        flushTimer?.cancel()
        sqlite3_close(db)
    }

    // MARK: - Recording

    public func sessionStarted(_ id: UUID, directory: String, at date: Date) {
        queue.async { [self] in
            execute("INSERT OR IGNORE INTO sessions(id, directory, started) VALUES (?, ?, ?)", [.text(id.uuidString), .text(directory), .real(date.timeIntervalSince1970)])
        }
    }

    /// Terminal output; indexed a moment later, a complete line at a time.
    public func append(_ data: Data, session id: UUID) {
        queue.async { [self] in
            guard !excluded.contains(id) else { return }
            pending[id, default: Data()].append(data)
        }
    }

    /// A command line run at the shell prompt.
    public func addCommand(_ text: String, session id: UUID, at date: Date) {
        queue.async { [self] in
            guard !excluded.contains(id), !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            lastCommand[id] = text.trimmingCharacters(in: .whitespaces)
            execute("INSERT INTO lines(session, at, command, text) VALUES (?, ?, 1, ?)", [.text(id.uuidString), .real(date.timeIntervalSince1970), .text(text)])
        }
    }

    public func describe(_ id: UUID, _ meta: SessionMeta) {
        queue.async { [self] in
            execute(
                "INSERT INTO sessions(id, workspace_id, workspace, tab, agent, indexed) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET workspace_id=excluded.workspace_id, workspace=excluded.workspace, tab=excluded.tab, agent=COALESCE(excluded.agent, sessions.agent), indexed=excluded.indexed",
                [.text(id.uuidString), meta.workspaceID.map { .text($0.uuidString) } ?? .null, .text(meta.workspace), .text(meta.tab), meta.agent.map { .text($0) } ?? .null, .int(meta.isIndexed ? 1 : 0)]
            )
            if meta.isIndexed {
                excluded.remove(id)
            } else {
                // Excluded from history: keep nothing, and forget what was kept.
                excluded.insert(id)
                pending[id] = nil
                execute("DELETE FROM lines WHERE session = ?", [.text(id.uuidString)])
            }
        }
    }

    /// Days of history to keep; nil keeps everything.
    public func setRetention(days: Int?) {
        queue.async { [self] in
            retentionDays = days
            applyRetention()
        }
    }

    public func clear() {
        queue.async { [self] in
            pending.removeAll()
            recent.removeAll()
            execute("DELETE FROM lines", [])
            execute("INSERT INTO lines_fts(lines_fts) VALUES ('rebuild')", [])
        }
    }

    private func applyRetention() {
        guard let retentionDays else { return }
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400).timeIntervalSince1970
        execute("DELETE FROM lines WHERE at < ?", [.real(cutoff)])
    }

    /// Writes the complete lines collected so far, in one transaction.
    private func flush() {
        guard !pending.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        var rows: [(UUID, String)] = []
        for (id, data) in pending {
            // Only up to the last line break; the rest waits for its line to finish.
            guard let newline = data.lastIndex(of: 0x0A) else { continue }
            var chunk = Data(data[data.startIndex...newline])
            pending[id] = Data(data[data.index(after: newline)...])
            let wasAlternate = inAlternateScreen[id] ?? false
            inAlternateScreen[id] = Self.endsInAlternateScreen(chunk, startingIn: wasAlternate)
            let wasInPrompt = inPrompt[id] ?? false
            inPrompt[id] = Self.endsInPrompt(chunk, startingIn: wasInPrompt)
            // A full-screen program still on: its screens are left out, as in scrollback.
            if wasAlternate { chunk = Data("\u{1b}[?1049h".utf8) + chunk }
            if wasInPrompt { chunk = Data("\u{1b}]133;A\u{07}".utf8) + chunk }
            var seen = recent[id] ?? []
            // Prompts and typed lines are left out; the command itself is indexed apart.
            for line in ScrollbackText.lines(from: chunk, limit: .max, dropsPrompts: true) {
                let text = line.trimmingCharacters(in: .whitespaces)
                guard text.count >= 2, !seen.contains(text) else { continue }
                // "~/repo % pnpm test": the prompt and the command, which is indexed already.
                if let command = lastCommand[id], text.count > command.count, text.hasSuffix(command) { continue }
                seen.append(text)
                rows.append((id, line))
            }
            recent[id] = Array(seen.suffix(64))
        }
        pending = pending.filter { !$0.value.isEmpty }
        guard !rows.isEmpty else { return }
        execute("BEGIN", [])
        for (id, text) in rows {
            execute("INSERT INTO lines(session, at, command, text) VALUES (?, ?, 0, ?)", [.text(id.uuidString), .real(now), .text(text)])
        }
        execute("COMMIT", [])
    }

    private static func endsInAlternateScreen(_ chunk: Data, startingIn state: Bool) -> Bool {
        let text = String(decoding: chunk, as: UTF8.self)
        let enter = ["\u{1b}[?1049h", "\u{1b}[?1047h", "\u{1b}[?47h"].compactMap { text.range(of: $0, options: .backwards)?.lowerBound }.max()
        let leave = ["\u{1b}[?1049l", "\u{1b}[?1047l", "\u{1b}[?47l"].compactMap { text.range(of: $0, options: .backwards)?.lowerBound }.max()
        switch (enter, leave) {
        case (nil, nil): return state
        case (_?, nil): return true
        case (nil, _?): return false
        case (let enter?, let leave?): return enter > leave
        }
    }

    private static func endsInPrompt(_ chunk: Data, startingIn state: Bool) -> Bool {
        let text = String(decoding: chunk, as: UTF8.self)
        let start = text.range(of: "\u{1b}]133;A", options: .backwards)?.lowerBound
        let end = ["\u{1b}]133;C", "\u{1b}]133;D"].compactMap { text.range(of: $0, options: .backwards)?.lowerBound }.max()
        switch (start, end) {
        case (nil, nil): return state
        case (_?, nil): return true
        case (nil, _?): return false
        case (let start?, let end?): return start > end
        }
    }

    /// Indexes what is collected right away (tests, and before quitting).
    public func flushNow() {
        queue.sync { flush() }
    }

    // MARK: - Searching

    public func search(_ query: HistoryQuery) -> [HistoryHit] {
        queue.sync { runSearch(query) }
    }

    private func runSearch(_ query: HistoryQuery) -> [HistoryHit] {
        let words = query.text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        // Words of three or more characters use the trigram index; shorter ones a scan.
        let indexed = words.filter { $0.count >= 3 }
        let short = words.filter { $0.count < 3 }
        var sql = """
            SELECT l.id, l.session, l.at, l.command, l.text, s.workspace_id, s.workspace, s.tab, s.agent, s.directory
            FROM lines l LEFT JOIN sessions s ON s.id = l.session
            """
        var conditions: [String] = []
        var values: [SQLValue] = []
        if !indexed.isEmpty {
            conditions.append("l.id IN (SELECT rowid FROM lines_fts WHERE lines_fts MATCH ?)")
            values.append(.text(indexed.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND ")))
        }
        for word in short {
            conditions.append("l.text LIKE ? ESCAPE '\\'")
            let escaped = word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
            values.append(.text("%" + escaped + "%"))
        }
        if let ids = query.workspaceIDs, !ids.isEmpty {
            conditions.append("s.workspace_id IN (" + ids.map { _ in "?" }.joined(separator: ",") + ")")
            values.append(contentsOf: ids.map { .text($0.uuidString) })
        }
        if let agent = query.agent {
            conditions.append("s.agent = ?")
            values.append(.text(agent))
        }
        if let since = query.since {
            conditions.append("l.at >= ?")
            values.append(.real(since.timeIntervalSince1970))
        }
        if let until = query.until {
            conditions.append("l.at <= ?")
            values.append(.real(until.timeIntervalSince1970))
        }
        if query.commandsOnly { conditions.append("l.command = 1") }
        sql += " WHERE " + conditions.joined(separator: " AND ")
        // Newest first; the app ranks within these by match and workspace.
        sql += " ORDER BY l.id DESC LIMIT ?"
        values.append(.int(Int64(query.limit)))

        var hits: [HistoryHit] = []
        rows(sql, values) { statement in
            guard let session = UUID(uuidString: Self.text(statement, 1) ?? "") else { return }
            hits.append(HistoryHit(
                id: sqlite3_column_int64(statement, 0),
                session: session,
                at: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                isCommand: sqlite3_column_int(statement, 3) == 1,
                text: Self.text(statement, 4) ?? "",
                workspaceID: Self.text(statement, 5).flatMap(UUID.init(uuidString:)),
                workspace: Self.text(statement, 6),
                tab: Self.text(statement, 7),
                agent: Self.text(statement, 8),
                directory: Self.text(statement, 9)
            ))
        }
        return hits
    }

    /// Lines of a session around one line, for the read-only replay.
    public func context(session: UUID, around id: Int64, before: Int, after: Int) -> [HistoryLine] {
        queue.sync {
            var earlier: [HistoryLine] = []
            var later: [HistoryLine] = []
            let read: (OpaquePointer) -> HistoryLine = { statement in
                HistoryLine(
                    id: sqlite3_column_int64(statement, 0),
                    at: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                    isCommand: sqlite3_column_int(statement, 2) == 1,
                    text: Self.text(statement, 3) ?? ""
                )
            }
            rows("SELECT id, at, command, text FROM lines WHERE session = ? AND id <= ? ORDER BY id DESC LIMIT ?",
                 [.text(session.uuidString), .int(id), .int(Int64(before + 1))]) { earlier.append(read($0)) }
            rows("SELECT id, at, command, text FROM lines WHERE session = ? AND id > ? ORDER BY id ASC LIMIT ?",
                 [.text(session.uuidString), .int(id), .int(Int64(after))]) { later.append(read($0)) }
            return earlier.reversed() + later
        }
    }

    // MARK: - SQLite

    private enum SQLValue {
        case text(String), int(Int64), real(Double), null
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func prepare(_ sql: String, _ values: [SQLValue]) -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .text(let text): sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case .int(let number): sqlite3_bind_int64(statement, position, number)
            case .real(let number): sqlite3_bind_double(statement, position, number)
            case .null: sqlite3_bind_null(statement, position)
            }
        }
        return statement
    }

    @discardableResult
    private func execute(_ sql: String, _ values: [SQLValue]) -> Bool {
        guard let statement = prepare(sql, values) else { return false }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_DONE
    }

    private func rows(_ sql: String, _ values: [SQLValue], _ each: (OpaquePointer) -> Void) {
        guard let statement = prepare(sql, values) else { return }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW { each(statement) }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }
}
