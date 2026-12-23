@testable @_spi(DashHost) import DashKit
import Foundation
import Testing

/// The SQLite wrapper extensions get for SQL databases: values, transactions, readers.
struct SQLDatabaseTests {
    func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-sql-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func valuesComeBackAsTheyWereStored() throws {
        let db = try SQLDatabase(url: nil)
        try db.execute("CREATE TABLE items(id TEXT, count INTEGER, ratio REAL, done INTEGER, at REAL, bytes BLOB, note TEXT)")
        let id = UUID(), at = Date(timeIntervalSince1970: 1_700_000_000.5)
        let changed = try db.run("INSERT INTO items VALUES (?, ?, ?, ?, ?, ?, ?)", id, 7, 0.25, true, at, Data([1, 0, 2]), nil)
        #expect(changed == 1)
        let row = try #require(try db.row("SELECT * FROM items"))
        #expect(row.uuid("id") == id)
        #expect(row.int("count") == 7)
        #expect(row.double("ratio") == 0.25)
        #expect(row.bool("done") == true)
        #expect(row.date("at") == at)
        #expect(row.data("bytes") == Data([1, 0, 2]))
        #expect(row.string("note") == nil)
        #expect(row["missing"] == .null)
        #expect(row.json["count"]?.int == 7)
        #expect(row.json["bytes"] == nil)
    }

    @Test func textKeepsQuotesEmojiAndZeroBytes() throws {
        let db = try SQLDatabase(url: nil)
        try db.execute("CREATE TABLE t(text TEXT)")
        let text = "it's \"quoted\" 🎉\0after"
        try db.run("INSERT INTO t VALUES (?)", text)
        #expect(try db.row("SELECT text FROM t")?.string("text") == text)
    }

    @Test func mistakesAreErrorsNotSilence() throws {
        let db = try SQLDatabase(url: nil)
        try db.execute("CREATE TABLE t(a TEXT, b TEXT)")
        #expect(throws: SQLError.self) { try db.run("INSERT INTO t VALUES (?, ?)", "only one") }
        // The second statement would never run.
        #expect(throws: SQLError.self) { try db.run("INSERT INTO t VALUES ('a', 'b'); DELETE FROM t") }
        #expect(throws: SQLError.self) { try db.run("INSERT INTO nowhere VALUES (1)") }
        try db.run("INSERT INTO t VALUES ('a', 'b'); -- a comment is fine")
        #expect(try db.count("t") == 1)
    }

    @Test func aFailedTransactionLeavesNothing() throws {
        let db = try SQLDatabase(url: nil)
        try db.execute("CREATE TABLE t(a INTEGER PRIMARY KEY)")
        try db.transaction {
            try db.run("INSERT INTO t VALUES (1)")
            // An inner one that fails undoes only its own part.
            try? db.transaction {
                try db.run("INSERT INTO t VALUES (2)")
                try db.run("INSERT INTO t VALUES (1)")
            }
            try db.run("INSERT INTO t VALUES (3)")
        }
        #expect(try db.rows("SELECT a FROM t ORDER BY a").compactMap { $0.int("a") } == [1, 3])
        #expect(throws: SQLError.self) { try db.run("INSERT INTO t VALUES (?)", each: [[.integer(4)], [.integer(1)]]) }
        #expect(try db.count("t") == 2)
    }

    @Test func writesFromSeveralThreadsStayInTheirOwnTransactions() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SQLDatabase(url: folder.appending(path: "t.sqlite"))
        try db.execute("CREATE TABLE t(batch INTEGER, n INTEGER)")
        await withTaskGroup(of: Void.self) { group in
            for batch in 0..<8 {
                group.addTask {
                    // Odd batches fail at the end: none of their rows may stay.
                    _ = try? await db.perform { db in
                        try db.transaction {
                            for n in 0..<50 { try db.run("INSERT INTO t VALUES (?, ?)", batch, n) }
                            if batch % 2 == 1 { throw CancellationError() }
                        }
                    }
                }
            }
        }
        let counts = try db.rows("SELECT batch, COUNT(*) AS n FROM t GROUP BY batch ORDER BY batch")
        #expect(counts.compactMap { $0.int("batch") } == [0, 2, 4, 6])
        #expect(counts.allSatisfy { $0.int("n") == 50 })
    }

    // MARK: Readers

    @Test func aRestrictedReaderSeesOnlyWhatIsShared() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "t.sqlite")
        let db = try SQLDatabase(url: url)
        try db.execute("""
            CREATE TABLE notes(title TEXT); CREATE TABLE drafts(title TEXT);
            CREATE VIRTUAL TABLE notes_fts USING fts5(title);
            INSERT INTO notes VALUES ('shared'); INSERT INTO drafts VALUES ('private'); INSERT INTO notes_fts VALUES ('shared words');
            """)
        let reader = try SQLDatabase(url: url, readOnly: true)
        reader.restrict(to: ["notes", "notes_fts"])
        #expect(try reader.count("notes") == 1)
        #expect(try reader.rows("SELECT title FROM notes_fts WHERE notes_fts MATCH 'words'").count == 1)
        #expect(throws: SQLError.self) { try reader.rows("SELECT title FROM drafts") }
        #expect(throws: SQLError.self) { try reader.rows("SELECT * FROM notes UNION SELECT title FROM drafts") }
        #expect(throws: SQLError.self) { try reader.execute("ATTACH DATABASE '\(url.path(percentEncoded: false))' AS other") }
        #expect(try db.tables() == ["drafts", "notes", "notes_fts"])
    }

    @Test func aFileThatIsNotADatabaseIsLeftAlone() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "t.sqlite")
        let text = Data(String(repeating: "not a database ", count: 100).utf8)
        try text.write(to: url)
        #expect(throws: SQLError.self) { try SQLDatabase(url: url) }
        #expect(throws: SQLError.self) { try SQLDatabase(url: url, readOnly: true) }
        #expect(try Data(contentsOf: url) == text)
    }
}
