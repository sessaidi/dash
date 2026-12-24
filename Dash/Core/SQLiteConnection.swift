import Foundation
import SQLite3

/// A value read from or bound to SQLite, by its storage class.
enum SQLiteValue: Equatable, Sendable, ExpressibleByNilLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    init(nilLiteral: ()) { self = .null }
    init(integerLiteral value: Int) { self = .integer(Int64(value)) }
    init(floatLiteral value: Double) { self = .real(value) }
    init(stringLiteral value: String) { self = .text(value) }

    /// Text, or null when there's none.
    init(_ string: String?) { self = string.map(SQLiteValue.text) ?? .null }

    /// A number, or null when there's none.
    init(_ number: Int?) { self = number.map { .integer(Int64($0)) } ?? .null }

    /// A real number, or null when there's none.
    init(_ number: Double?) { self = number.map(SQLiteValue.real) ?? .null }

    var string: String? {
        switch self {
        case .text(let text): text
        case .integer(let number): String(number)
        case .real(let number): String(number)
        case .blob(let data): String(data: data, encoding: .utf8)
        case .null: nil
        }
    }

    var int: Int? {
        switch self {
        case .integer(let number): Int(number)
        case .real(let number): Int(number)
        case .text(let text): Int(text)
        default: nil
        }
    }

    var double: Double? {
        switch self {
        case .real(let number): number
        case .integer(let number): Double(number)
        case .text(let text): Double(text)
        default: nil
        }
    }

    var data: Data? {
        switch self {
        case .blob(let data): data
        case .text(let text): Data(text.utf8)
        default: nil
        }
    }

    var isNull: Bool { self == .null }
}

/// One row of a query's result, read by column name or position.
struct SQLiteRow {
    let columns: [String]
    let values: [SQLiteValue]

    /// The column's value; null for a column the query didn't select.
    subscript(_ column: String) -> SQLiteValue {
        columns.firstIndex(of: column).map { values[$0] } ?? .null
    }

    subscript(_ index: Int) -> SQLiteValue { values[index] }
}

/// What SQLite said went wrong, with the start of the statement it was running.
struct SQLiteError: LocalizedError {
    let code: Int32
    let message: String
    let sql: String

    var errorDescription: String? { "\(message) (\(sql.prefix(80)))" }
}

/// A schema change: brings a database from `version - 1` to `version`.
struct SQLiteMigration {
    let version: Int
    let apply: (SQLiteConnection) throws -> Void

    init(version: Int, _ apply: @escaping (SQLiteConnection) throws -> Void) {
        self.version = version
        self.apply = apply
    }
}

/// One connection to a SQLite database: statements with bound values, transactions (a nested
/// one is a savepoint, so it rolls back alone) and migrations kept in `PRAGMA user_version`.
/// Not shared between threads: whoever opens it uses it (the notes store, on the main actor).
/// Files are opened for durability over speed: write-ahead log, `synchronous = FULL`.
final class SQLiteConnection {
    private var handle: OpaquePointer?
    private var depth = 0
    let url: URL?

    /// `url` nil keeps the database in memory (tests).
    init(url: URL?) throws {
        self.url = url
        if let url { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let path = url?.path(percentEncoded: false) ?? ":memory:"
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            let error = SQLiteError(code: sqlite3_errcode(handle), message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open", sql: path)
            sqlite3_close(handle)
            handle = nil
            throw error
        }
        sqlite3_busy_timeout(handle, 5_000)
        try execute("PRAGMA foreign_keys = ON")
        if url != nil { try execute("PRAGMA journal_mode = WAL") }
        try execute("PRAGMA synchronous = FULL")
    }

    deinit { sqlite3_close_v2(handle) }

    /// Runs one or more statements without values (schema scripts, pragmas).
    func execute(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &message)
        guard code == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(message)
            throw SQLiteError(code: code, message: text, sql: sql)
        }
    }

    /// Runs one statement; returns how many rows it changed.
    @discardableResult
    func run(_ sql: String, _ values: SQLiteValue...) throws -> Int {
        try run(sql, values: values)
    }

    @discardableResult
    func run(_ sql: String, values: [SQLiteValue]) throws -> Int {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW { code = sqlite3_step(statement) }
        guard code == SQLITE_DONE else { throw error(code, sql) }
        return Int(sqlite3_changes(handle))
    }

    func query(_ sql: String, _ values: SQLiteValue...) throws -> [SQLiteRow] {
        try query(sql, values: values)
    }

    func query(_ sql: String, values: [SQLiteValue]) throws -> [SQLiteRow] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        let count = sqlite3_column_count(statement)
        let columns = (0..<count).map { String(cString: sqlite3_column_name(statement, $0)) }
        var rows: [SQLiteRow] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw error(code, sql) }
            rows.append(SQLiteRow(columns: columns, values: (0..<count).map { column(statement, $0) }))
        }
        return rows
    }

    /// The first column of the first row; null when there's no row.
    func scalar(_ sql: String, _ values: SQLiteValue...) throws -> SQLiteValue {
        try query(sql, values: values).first?.values.first ?? .null
    }

    var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }

    /// Runs `work` in a transaction: committed when it returns, rolled back when it throws.
    /// Called inside another, it's a savepoint that rolls back on its own.
    func transaction<T>(_ work: () throws -> T) throws -> T {
        let savepoint = "s\(depth)"
        try execute(depth == 0 ? "BEGIN IMMEDIATE" : "SAVEPOINT \(savepoint)")
        depth += 1
        do {
            let result = try work()
            depth -= 1
            try execute(depth == 0 ? "COMMIT" : "RELEASE \(savepoint)")
            return result
        } catch {
            depth -= 1
            try? execute(depth == 0 ? "ROLLBACK" : "ROLLBACK TO \(savepoint); RELEASE \(savepoint)")
            throw error
        }
    }

    func userVersion() throws -> Int { try scalar("PRAGMA user_version").int ?? 0 }

    /// Applies the steps above the database's version, in order, each in its own transaction
    /// with the version bump, so a failed step leaves the database as it was before it.
    func migrate(_ steps: [SQLiteMigration]) throws {
        for step in steps.sorted(by: { $0.version < $1.version }) {
            guard step.version > (try userVersion()) else { continue }
            try transaction {
                try step.apply(self)
                try execute("PRAGMA user_version = \(step.version)")
            }
        }
    }

    // MARK: Statements

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func prepare(_ sql: String, _ values: [SQLiteValue]) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK else { throw error(code, sql) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .null: sqlite3_bind_null(statement, position)
            case .integer(let number): sqlite3_bind_int64(statement, position, number)
            case .real(let number): sqlite3_bind_double(statement, position, number)
            case .text(let text): sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case .blob(let data):
                _ = data.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, position, bytes.baseAddress, Int32(bytes.count), Self.transient)
                }
            }
        }
        return statement
    }

    private func column(_ statement: OpaquePointer?, _ index: Int32) -> SQLiteValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT: return .text(sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "")
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }

    private func error(_ code: Int32, _ sql: String) -> SQLiteError {
        SQLiteError(code: code, message: String(cString: sqlite3_errmsg(handle)), sql: sql)
    }
}
