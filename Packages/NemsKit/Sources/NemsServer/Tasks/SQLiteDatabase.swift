import Foundation
import SQLite3

/// A small SQLite wrapper for the task store: statements with bound values, rows read by
/// column name, and transactions. Not thread-safe: `TaskStore` uses it on one queue.
final class SQLiteDatabase {
    enum Value: Equatable {
        case null
        case int(Int64)
        case real(Double)
        case text(String)
        case blob(Data)

        static func optional(_ text: String?) -> Value { text.map(Value.text) ?? .null }
        static func optional(_ int: Int64?) -> Value { int.map(Value.int) ?? .null }
    }

    struct Row {
        fileprivate var values: [String: Value]

        subscript(_ column: String) -> Value { values[column] ?? .null }

        func string(_ column: String) -> String? {
            switch self[column] {
            case .text(let text): text
            case .int(let int): String(int)
            case .real(let real): String(real)
            case .blob(let data): String(decoding: data, as: UTF8.self)
            case .null: nil
            }
        }

        func text(_ column: String) -> String { string(column) ?? "" }

        func int(_ column: String) -> Int? {
            switch self[column] {
            case .int(let int): Int(int)
            case .real(let real): Int(real)
            case .text(let text): Int(text)
            default: nil
            }
        }

        func int64(_ column: String) -> Int64? {
            switch self[column] {
            case .int(let int): int
            case .real(let real): Int64(real)
            case .text(let text): Int64(text)
            default: nil
            }
        }

        func bool(_ column: String) -> Bool { (int(column) ?? 0) != 0 }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private var transactionDepth = 0

    init(path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open"
            sqlite3_close(db)
            throw Failure(description: "Couldn't open \(path): \(message)")
        }
        sqlite3_busy_timeout(db, 5000)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(db)
    }

    var lastError: String { db.map { String(cString: sqlite3_errmsg($0)) } ?? "no database" }

    /// Runs statements that take no values (schema, pragmas).
    func execute(script: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, script, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? lastError
            sqlite3_free(error)
            throw Failure(description: message)
        }
    }

    @discardableResult
    func run(_ sql: String, _ values: [Value] = []) throws -> Int {
        let statement = try prepare(sql, values)
        defer { sqlite3_reset(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else { throw Failure(description: "\(lastError) in \(sql)") }
        return Int(sqlite3_changes(db))
    }

    func query(_ sql: String, _ values: [Value] = []) throws -> [Row] {
        let statement = try prepare(sql, values)
        defer { sqlite3_reset(statement) }
        var rows: [Row] = []
        let columns = sqlite3_column_count(statement)
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw Failure(description: "\(lastError) in \(sql)") }
            var row = Row(values: [:])
            for index in 0..<columns {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: row.values[name] = .int(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT: row.values[name] = .real(sqlite3_column_double(statement, index))
                case SQLITE_TEXT: row.values[name] = .text(String(cString: sqlite3_column_text(statement, index)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, index))
                    let bytes = sqlite3_column_blob(statement, index)
                    row.values[name] = .blob(bytes.map { Data(bytes: $0, count: count) } ?? Data())
                default: row.values[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }

    func first(_ sql: String, _ values: [Value] = []) throws -> Row? {
        try query(sql, values).first
    }

    func scalar(_ sql: String, _ values: [Value] = []) throws -> Int {
        try first(sql, values).flatMap { row in row.values.values.first }.flatMap { value -> Int? in
            if case .int(let int) = value { return Int(int) }
            return nil
        } ?? 0
    }

    /// Runs `body` in a transaction: committed when it returns, rolled back when it
    /// throws. Nested calls join the outer transaction (through savepoints).
    func transaction<T>(_ body: () throws -> T) throws -> T {
        let savepoint = "sp\(transactionDepth)"
        try execute(script: transactionDepth == 0 ? "BEGIN IMMEDIATE" : "SAVEPOINT \(savepoint)")
        transactionDepth += 1
        do {
            let result = try body()
            transactionDepth -= 1
            try execute(script: transactionDepth == 0 ? "COMMIT" : "RELEASE \(savepoint)")
            return result
        } catch {
            transactionDepth -= 1
            try? execute(script: transactionDepth == 0 ? "ROLLBACK" : "ROLLBACK TO \(savepoint); RELEASE \(savepoint)")
            throw error
        }
    }

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        let statement: OpaquePointer
        if let cached = statements[sql] {
            statement = cached
            sqlite3_reset(cached)
            sqlite3_clear_bindings(cached)
        } else {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
                throw Failure(description: "\(lastError) in \(sql)")
            }
            statements[sql] = prepared
            statement = prepared
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .null: sqlite3_bind_null(statement, index)
            case .int(let int): sqlite3_bind_int64(statement, index, int)
            case .real(let real): sqlite3_bind_double(statement, index, real)
            case .text(let text): sqlite3_bind_text(statement, index, text, -1, transient)
            case .blob(let data):
                _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) }
            }
        }
        return statement
    }
}

/// Fractional index keys (base 62, like `a0`, `a0V`): a key between any two others, so
/// moving a card rewrites one row. The scheme of rocicorp's `fractional-indexing`.
enum SortKey {
    static let digits = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
    private static let zero = digits[0]
    private static let smallestInteger = "A" + String(repeating: "0", count: 26)

    /// A key after `a` and before `b`; either may be nil for "the start" or "the end".
    /// Keys that don't follow the scheme (hand-edited imports) are treated as missing.
    static func between(_ a: String?, _ b: String?) -> String {
        let a = a.flatMap { isValid($0) ? $0 : nil }
        var b = b.flatMap { isValid($0) ? $0 : nil }
        if let a, let bb = b, a >= bb { b = nil }
        return (try? keyBetween(a, b)) ?? ((a ?? "a0") + "V")
    }

    /// `count` keys in order after `a`.
    static func sequence(after a: String?, count: Int) -> [String] {
        var keys: [String] = []
        var last = a
        for _ in 0..<count {
            let key = between(last, nil)
            keys.append(key)
            last = key
        }
        return keys
    }

    static func isValid(_ key: String) -> Bool {
        guard let head = key.first, key.allSatisfy({ digits.contains($0) }), let length = integerLength(head),
              key.count >= length, key != smallestInteger else { return false }
        let fraction = key.dropFirst(length)
        return fraction.last != zero
    }

    private struct Invalid: Error {}

    private static func integerLength(_ head: Character) -> Int? {
        guard let ascii = head.asciiValue else { return nil }
        if head >= "a" && head <= "z" { return Int(ascii) - 97 + 2 }
        if head >= "A" && head <= "Z" { return 90 - Int(ascii) + 2 }
        return nil
    }

    private static func integerPart(_ key: String) throws -> String {
        guard let head = key.first, let length = integerLength(head), key.count >= length else { throw Invalid() }
        return String(key.prefix(length))
    }

    private static func index(_ character: Character) -> Int { digits.firstIndex(of: character) ?? 0 }

    private static func midpoint(_ a: String, _ b: String?) throws -> String {
        if let b, a >= b { throw Invalid() }
        if a.last == zero || b?.last == zero { throw Invalid() }
        let aChars = Array(a)
        if let b {
            let bChars = Array(b)
            var n = 0
            while n < bChars.count, (n < aChars.count ? aChars[n] : zero) == bChars[n] { n += 1 }
            if n > 0 {
                return String(bChars[0..<n]) + (try midpoint(String(aChars.dropFirst(min(n, aChars.count))), String(bChars.dropFirst(n))))
            }
        }
        let digitA = aChars.first.map(index) ?? 0
        let digitB = b.flatMap { $0.first }.map(index) ?? digits.count
        if digitB - digitA > 1 {
            return String(digits[Int((0.5 * Double(digitA + digitB)).rounded())])
        }
        if let b, b.count > 1 { return String(b.prefix(1)) }
        return String(digits[digitA]) + (try midpoint(String(aChars.dropFirst()), nil))
    }

    private static func increment(_ x: String) -> String? {
        var chars = Array(x)
        let head = chars.removeFirst()
        var carry = true
        var i = chars.count - 1
        while carry && i >= 0 {
            let d = index(chars[i]) + 1
            if d == digits.count { chars[i] = zero } else { chars[i] = digits[d]; carry = false }
            i -= 1
        }
        guard carry else { return String(head) + String(chars) }
        if head == "Z" { return "a" + String(zero) }
        if head == "z" { return nil }
        let next = Character(UnicodeScalar(head.asciiValue! + 1))
        if next > "a" { chars.append(zero) } else { chars.removeLast() }
        return String(next) + String(chars)
    }

    private static func decrement(_ x: String) -> String? {
        var chars = Array(x)
        let head = chars.removeFirst()
        var borrow = true
        var i = chars.count - 1
        while borrow && i >= 0 {
            let d = index(chars[i]) - 1
            if d == -1 { chars[i] = digits[digits.count - 1] } else { chars[i] = digits[d]; borrow = false }
            i -= 1
        }
        guard borrow else { return String(head) + String(chars) }
        if head == "a" { return "Z" + String(digits[digits.count - 1]) }
        if head == "A" { return nil }
        let previous = Character(UnicodeScalar(head.asciiValue! - 1))
        if previous < "Z" { chars.append(digits[digits.count - 1]) } else { chars.removeLast() }
        return String(previous) + String(chars)
    }

    private static func keyBetween(_ a: String?, _ b: String?) throws -> String {
        guard let a else {
            guard let b else { return "a" + String(zero) }
            let ib = try integerPart(b)
            let fb = String(b.dropFirst(ib.count))
            if ib == smallestInteger { return ib + (try midpoint("", fb)) }
            if ib < b { return ib }
            guard let result = decrement(ib) else { throw Invalid() }
            return result
        }
        let ia = try integerPart(a)
        let fa = String(a.dropFirst(ia.count))
        guard let b else {
            return try increment(ia) ?? (ia + midpoint(fa, nil))
        }
        let ib = try integerPart(b)
        let fb = String(b.dropFirst(ib.count))
        if ia == ib { return ia + (try midpoint(fa, fb)) }
        guard let i = increment(ia) else { throw Invalid() }
        if i < b { return i }
        return ia + (try midpoint(fa, nil))
    }
}
