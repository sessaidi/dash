import Foundation
import Testing
@testable import Dash

/// The small SQLite helper the notes database is built on: values, transactions (nested ones
/// as savepoints), migrations by `user_version`, foreign keys and the file settings.
struct SQLiteConnectionTests {
    private struct Boom: Error {}

    @Test func valuesOfEveryTypeComeBackAsWritten() throws {
        let db = try SQLiteConnection(url: nil)
        try db.execute("CREATE TABLE t(a, b, c, d, e)")
        let blob = Data([0, 1, 2, 255])
        try db.run("INSERT INTO t VALUES (?, ?, ?, ?, ?)", nil, 42, 2.5, "héllo · 世界", .blob(blob))
        let row = try #require(try db.query("SELECT * FROM t").first)
        #expect(row["a"] == .null)
        #expect(row["b"] == .integer(42) && row["b"].int == 42)
        #expect(row["c"] == .real(2.5) && row["c"].double == 2.5)
        #expect(row["d"].string == "héllo · 世界")
        #expect(row["e"].data == blob)
        #expect(row[1] == .integer(42))
        #expect(row["missing"] == .null)
        #expect(try db.scalar("SELECT count(*) FROM t").int == 1)
    }

    @Test func runReportsChangesAndTheLastRowID() throws {
        let db = try SQLiteConnection(url: nil)
        try db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")
        try db.run("INSERT INTO t(v) VALUES (?)", "a")
        try db.run("INSERT INTO t(v) VALUES (?)", values: ["b"])
        #expect(db.lastInsertRowID == 2)
        #expect(try db.run("UPDATE t SET v = 'c'") == 2)
    }

    @Test func aTransactionThatThrowsLeavesNothingBehind() throws {
        let db = try SQLiteConnection(url: nil)
        try db.execute("CREATE TABLE t(v)")
        #expect(throws: Boom.self) {
            try db.transaction {
                try db.run("INSERT INTO t VALUES (1)")
                throw Boom()
            }
        }
        #expect(try db.scalar("SELECT count(*) FROM t").int == 0)
        let value = try db.transaction {
            try db.run("INSERT INTO t VALUES (2)")
            return "done"
        }
        #expect(try value == "done" && db.scalar("SELECT count(*) FROM t").int == 1)
    }

    @Test func anInnerTransactionRollsBackAlone() throws {
        let db = try SQLiteConnection(url: nil)
        try db.execute("CREATE TABLE t(v)")
        try db.transaction {
            try db.run("INSERT INTO t VALUES ('outer')")
            try? db.transaction {
                try db.run("INSERT INTO t VALUES ('inner')")
                throw Boom()
            }
        }
        #expect(try db.query("SELECT v FROM t").map { $0["v"].string } == ["outer"])
    }

    @Test func migrationsRunOnceInOrderAndAFailedOneChangesNothing() throws {
        let db = try SQLiteConnection(url: nil)
        var ran: [Int] = []
        let steps = [
            SQLiteMigration(version: 1) { db in ran.append(1); try db.execute("CREATE TABLE a(v)") },
            SQLiteMigration(version: 2) { db in ran.append(2); try db.execute("CREATE TABLE b(v)") },
        ]
        try db.migrate(steps)
        try db.migrate(steps)
        #expect(try ran == [1, 2] && db.userVersion() == 2)

        let failing = steps + [SQLiteMigration(version: 3) { db in
            try db.execute("CREATE TABLE c(v)")
            throw Boom()
        }]
        #expect(throws: Boom.self) { try db.migrate(failing) }
        #expect(try db.userVersion() == 2)
        #expect(try db.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'c'").int == 0)
    }

    @Test func foreignKeysAreEnforced() throws {
        let db = try SQLiteConnection(url: nil)
        try db.execute("""
            CREATE TABLE parent(id TEXT PRIMARY KEY);
            CREATE TABLE child(parent_id TEXT NOT NULL REFERENCES parent(id) ON DELETE CASCADE);
            """)
        #expect(throws: SQLiteError.self) { try db.run("INSERT INTO child VALUES ('nobody')") }
        try db.run("INSERT INTO parent VALUES ('p')")
        try db.run("INSERT INTO child VALUES ('p')")
        try db.run("DELETE FROM parent")
        #expect(try db.scalar("SELECT count(*) FROM child").int == 0)
    }

    @Test func aFileDatabaseIsDurableAndKeepsItsData() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-sqlite-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "test.sqlite")
        do {
            let db = try SQLiteConnection(url: url)
            #expect(try db.scalar("PRAGMA journal_mode").string == "wal")
            #expect(try db.scalar("PRAGMA synchronous").int == 2)
            try db.execute("CREATE TABLE t(v)")
            try db.run("INSERT INTO t VALUES ('kept')")
        }
        let reopened = try SQLiteConnection(url: url)
        #expect(try reopened.scalar("SELECT v FROM t").string == "kept")
    }

    @Test func errorsSayWhatFailed() throws {
        let db = try SQLiteConnection(url: nil)
        do {
            try db.run("SELEKT 1")
            Issue.record("bad SQL ran")
        } catch let error as SQLiteError {
            #expect(error.localizedDescription.contains("syntax error"))
            #expect(error.localizedDescription.contains("SELEKT 1"))
        }
    }
}
