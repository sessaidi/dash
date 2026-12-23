import Foundation
import SQLite3

/// A statement SQLite refused, or a database it couldn't open.
public struct SQLError: LocalizedError, Sendable {
    /// SQLite's result code.
    public let code: Int
    public let message: String
    /// The start of the statement that failed.
    public let sql: String

    public var errorDescription: String? { sql.isEmpty ? message : "\(message) (\(sql))" }

    init(code: Int, message: String, sql: String = "") {
        self.code = code
        self.message = message
        self.sql = String(sql.prefix(120))
    }
}

/// A SQLite database: for tables that are large, searched as text, or written in bulk. Get one
/// from Dash (`host.database(of: self).sql`), which creates it, migrates it and backs it up.
///
///     try db.run("INSERT INTO notes(id, title) VALUES (?, ?)", note.id, note.title)
///     let titles = try db.rows("SELECT title FROM notes WHERE folder = ?", folder).compactMap { $0.string("title") }
///
/// It can be used from any thread: one statement, or one `transaction`, runs at a time. Short
/// reads are fine on the main thread; use `perform` for the rest.
public final class SQLDatabase: @unchecked Sendable {
    /// nil: in memory.
    public let url: URL?
    public let isReadOnly: Bool

    // Guarded by `lock`, held for a whole transaction so no other thread's write lands inside it.
    private let lock = NSRecursiveLock()
    private var connection: OpaquePointer?
    private var depth = 0
    /// Tables a reader may see (nil: all), checked by SQLite itself on every statement.
    private var visible: Set<String>?
    /// Full-text tables among them: SQLite keeps each one's index in "<name>_…" tables.
    private var visibleIndexes: Set<String> = []

    /// Opens (or creates) a database. Extensions ask the host for theirs instead.
    @_spi(DashHost)
    public init(url: URL?, readOnly: Bool = false) throws {
        self.url = url
        isReadOnly = readOnly
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let path = url?.path(percentEncoded: false) ?? ":memory:"
        let status = sqlite3_open_v2(path, &connection, flags | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open the database"
            sqlite3_close_v2(connection)
            connection = nil
            throw SQLError(code: Int(status), message: message)
        }
        sqlite3_busy_timeout(connection, 5000)
        do {
            if readOnly {
                // Opening alone doesn't read the file: find out now if it isn't a database.
                _ = try rows("SELECT COUNT(*) FROM sqlite_master")
            } else {
                // Auto-vacuum only takes on a new file, before anything else is written.
                try execute("PRAGMA auto_vacuum = INCREMENTAL; PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;")
            }
        } catch {
            sqlite3_close_v2(connection)
            connection = nil
            // Shown to the user in Settings: what's wrong with the file, not the statement that found out.
            guard let error = error as? SQLError else { throw error }
            throw SQLError(code: error.code, message: error.code == Int(SQLITE_NOTADB) ? "The file is damaged, or isn't a database." : error.message)
        }
    }

    deinit { sqlite3_close_v2(connection) }

    /// SQLite's own handle, for host code that prepares its own statements (Knowledge).
    @_spi(DashHost)
    public var handle: OpaquePointer? { connection }

    // MARK: Statements

    /// Runs a script: any number of statements, without values.
    public func execute(_ sql: String) throws {
        try lock.withLock {
            var message: UnsafeMutablePointer<CChar>?
            let status = sqlite3_exec(connection, sql, nil, nil, &message)
            defer { sqlite3_free(message) }
            guard status == SQLITE_OK else {
                throw SQLError(code: Int(status), message: message.map { String(cString: $0) } ?? "SQLite error \(status)", sql: sql)
            }
        }
    }

    /// Runs one statement and returns how many rows it changed.
    @discardableResult
    public func run(_ sql: String, _ values: (any SQLConvertible)?...) throws -> Int {
        try run(sql, values: values.map { $0?.sqlValue ?? .null })
    }

    @discardableResult
    public func run(_ sql: String, values: [SQLValue]) throws -> Int {
        try lock.withLock {
            _ = try query(sql, values, limit: 0)
            return Int(sqlite3_changes(connection))
        }
    }

    /// Runs one statement for each set of values, prepared once and in one transaction: the fast
    /// way to write many rows.
    public func run(_ sql: String, each sets: [[SQLValue]]) throws {
        guard !sets.isEmpty else { return }
        try transaction {
            let statement = try prepare(sql)
            defer { sqlite3_finalize(statement) }
            for values in sets {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                try bind(values, to: statement, sql: sql)
                var status = sqlite3_step(statement)
                while status == SQLITE_ROW { status = sqlite3_step(statement) }
                guard status == SQLITE_DONE else { throw failure(status, sql) }
            }
        }
    }

    /// Every row of one statement's answer.
    public func rows(_ sql: String, _ values: (any SQLConvertible)?...) throws -> [SQLRow] {
        try rows(sql, values: values.map { $0?.sqlValue ?? .null })
    }

    public func rows(_ sql: String, values: [SQLValue]) throws -> [SQLRow] {
        try lock.withLock { try query(sql, values, limit: .max) }
    }

    /// The answer's first row.
    public func row(_ sql: String, _ values: (any SQLConvertible)?...) throws -> SQLRow? {
        try lock.withLock { try query(sql, values.map { $0?.sqlValue ?? .null }, limit: 1).first }
    }

    /// The first column of the answer's first row (`SELECT COUNT(*) …`), `.null` when there's none.
    public func value(_ sql: String, _ values: (any SQLConvertible)?...) throws -> SQLValue {
        try lock.withLock { try query(sql, values.map { $0?.sqlValue ?? .null }, limit: 1).first?.values.first ?? .null }
    }

    /// Runs `body` as one change: all of it is kept, or none when it throws. Can be nested.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            let name = "dash_\(depth)"
            try execute(depth == 0 ? (isReadOnly ? "BEGIN" : "BEGIN IMMEDIATE") : "SAVEPOINT \(name)")
            depth += 1
            defer { depth -= 1 }
            do {
                let result = try body()
                try execute(depth == 1 ? "COMMIT" : "RELEASE \(name)")
                return result
            } catch {
                try? execute(depth == 1 ? "ROLLBACK" : "ROLLBACK TO \(name); RELEASE \(name)")
                throw error
            }
        }
    }

    /// Runs `body` off the main thread: long reads, bulk writes.
    public func perform<T: Sendable>(_ body: @escaping @Sendable (SQLDatabase) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try body(self) })
            }
        }
    }

    // MARK: What it holds

    /// The user's tables, without SQLite's own or the ones behind a full-text index.
    public func tables() throws -> [String] {
        let all = try rows("SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name")
        let indexes = all.filter { $0.string("sql")?.uppercased().hasPrefix("CREATE VIRTUAL TABLE") ?? false }.compactMap { $0.string("name") }
        return all.compactMap { $0.string("name") }.filter { name in !indexes.contains { name.hasPrefix($0 + "_") } }
    }

    public func count(_ table: String) throws -> Int {
        guard case .integer(let count) = try value("SELECT COUNT(*) FROM \(Self.quoted(table))") else { return 0 }
        return Int(count)
    }

    /// A table or column name, quoted for a statement. Values never need it: bind them.
    public static func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Lets this connection read only these tables (and what's behind their full-text indexes).
    @_spi(DashHost)
    public func restrict(to tables: [String]) {
        let indexes = (try? rows("SELECT name FROM sqlite_master WHERE sql LIKE 'CREATE VIRTUAL TABLE%'"))?.compactMap { $0.string("name") } ?? []
        lock.withLock {
            visible = Set(tables)
            visibleIndexes = Set(indexes).intersection(tables)
        }
        sqlite3_set_authorizer(connection, { context, action, first, second, _, _ in
            guard let context else { return SQLITE_OK }
            let database = Unmanaged<SQLDatabase>.fromOpaque(context).takeUnretainedValue()
            switch action {
            case SQLITE_ATTACH, SQLITE_DETACH: return SQLITE_DENY
            case SQLITE_READ: return database.mayRead(first.map { String(cString: $0) } ?? "") ? SQLITE_OK : SQLITE_DENY
            default: return SQLITE_OK
            }
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func mayRead(_ table: String) -> Bool {
        guard let visible, !table.isEmpty, !table.hasPrefix("sqlite_"), !table.hasPrefix("pragma_") else { return true }
        return visible.contains(table) || visibleIndexes.contains { index in
            ["_data", "_idx", "_content", "_docsize", "_config"].contains { table == index + $0 }
        }
    }

    // MARK: Statements, inside the lock

    private func query(_ sql: String, _ values: [SQLValue], limit: Int) throws -> [SQLRow] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement, sql: sql)
        let columns = (0..<sqlite3_column_count(statement)).map { String(cString: sqlite3_column_name(statement, $0)) }
        var result: [SQLRow] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw failure(status, sql) }
            // A write that also answers (RETURNING) still runs to its end.
            guard result.count < limit else {
                if limit > 0, sqlite3_stmt_readonly(statement) != 0 { return result }
                continue
            }
            result.append(SQLRow(columns: columns, values: columns.indices.map { Self.read(statement, Int32($0)) }))
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        let rest: String = try sql.withCString { text in
            var tail: UnsafePointer<CChar>?
            let status = sqlite3_prepare_v2(connection, text, -1, &statement, &tail)
            guard status == SQLITE_OK else { throw failure(status, sql) }
            return tail.map { String(cString: $0) } ?? ""
        }
        // Only the first statement would run: say so instead of dropping the others.
        let next = rest.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ";")))
        guard statement != nil, next.isEmpty || next.hasPrefix("--") else {
            sqlite3_finalize(statement)
            throw SQLError(code: Int(SQLITE_MISUSE), message: "Expected one statement; use execute for a script", sql: sql)
        }
        return statement
    }

    private func bind(_ values: [SQLValue], to statement: OpaquePointer?, sql: String) throws {
        let expected = Int(sqlite3_bind_parameter_count(statement))
        guard values.count == expected else {
            throw SQLError(code: Int(SQLITE_MISUSE), message: "The statement takes \(expected) values, not \(values.count)", sql: sql)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let status = switch value {
            case .null: sqlite3_bind_null(statement, position)
            case .integer(let number): sqlite3_bind_int64(statement, position, number)
            case .real(let number): sqlite3_bind_double(statement, position, number)
            // By length: a text may hold a zero byte.
            case .text(let text): sqlite3_bind_text(statement, position, text, Int32(text.utf8.count), transient)
            case .blob(let data) where data.isEmpty: sqlite3_bind_zeroblob(statement, position, 0)
            case .blob(let data): data.withUnsafeBytes { sqlite3_bind_blob(statement, position, $0.baseAddress, Int32(data.count), transient) }
            }
            guard status == SQLITE_OK else { throw failure(status, sql) }
        }
    }

    private static func read(_ statement: OpaquePointer?, _ column: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT:
            guard let bytes = sqlite3_column_text(statement, column) else { return .null }
            return .text(String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self))
        case SQLITE_BLOB:
            guard let bytes = sqlite3_column_blob(statement, column) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column))))
        default: return .null
        }
    }

    private func failure(_ status: Int32, _ sql: String) -> SQLError {
        SQLError(code: Int(status), message: String(cString: sqlite3_errmsg(connection)), sql: sql)
    }

    /// Holds the lock while `body` uses the raw connection.
    func withConnection<T>(_ body: (OpaquePointer?) throws -> T) rethrows -> T {
        try lock.withLock { try body(connection) }
    }
}
