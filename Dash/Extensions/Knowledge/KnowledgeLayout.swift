import Foundation
import SQLite3

/// How the knowledge database keeps its bulk small: most edges come from code and git, so the
/// index by source only holds the others (what extractors file under a file, what extensions
/// hand in), and queries by such a source say so for the planner to use it.
extension KnowledgeStore {
    /// Sources the source index leaves out: nearly every edge has one of them.
    static let unindexedSources: Set<String> = ["code", "git"]
    /// The condition a query by source adds so the partial index applies.
    static let filedSource = "source NOT IN ('code', 'git')"

    /// What a symbol calls, as it was stored before `calls` (Dashii's SQL reads it by that name):
    /// full ids, the repository's id spelled out.
    static let symbolCallsView = """
        CREATE VIEW IF NOT EXISTS symbol_calls(src, name, repo) AS
            SELECT 'sym:' || substr(k.repo, 6) || '/' || c.src, c.name, k.repo FROM calls c JOIN repo_keys k ON k.id = c.repo
        """

    /// Brings an older database's tables and indexes to the current layout.
    static func prepareLayout(_ db: OpaquePointer?) throws {
        if let sql = schemaSQL(db, "edges_source"), !sql.contains("WHERE") {
            try exec(db, """
                DROP INDEX edges_source;
                CREATE INDEX edges_source ON edges(source) WHERE \(filedSource);
                """)
        }
        // Calls by name used to repeat the repository's path in every row, twice with the index.
        if let sql = schemaSQL(db, "symbol_calls"), sql.hasPrefix("CREATE TABLE") {
            try exec(db, "BEGIN IMMEDIATE")
            do {
                try exec(db, """
                    INSERT OR IGNORE INTO repo_keys(repo) SELECT DISTINCT repo FROM symbol_calls;
                    INSERT OR IGNORE INTO calls(repo, src, name)
                        SELECT k.id, CASE WHEN substr(c.src, 1, length(c.repo)) = 'sym:' || substr(c.repo, 6) || '/'
                                          THEN substr(c.src, length(c.repo) + 1) ELSE c.src END, c.name
                        FROM symbol_calls c JOIN repo_keys k ON k.repo = c.repo;
                    DROP TABLE symbol_calls;
                    \(symbolCallsView);
                    COMMIT;
                    """)
            } catch {
                try? exec(db, "ROLLBACK")
                throw error
            }
        }
    }

    /// An older database (made without incremental auto-vacuum) is rewritten once: it gives back
    /// what the migrations freed and from then on frees pages as they empty (`reclaim`).
    static func compact(_ db: OpaquePointer?) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA auto_vacuum", -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else { return }
        let mode = sqlite3_column_int(statement, 0)
        sqlite3_finalize(statement)
        statement = nil
        // 2 is INCREMENTAL.
        guard mode != 2 else { return }
        try exec(db, "PRAGMA auto_vacuum = INCREMENTAL; VACUUM;")
    }

    /// Gives the pages emptied since the last time back to the disk (after a refresh).
    func reclaim() throws {
        try exec("PRAGMA incremental_vacuum")
    }

    /// The statement that created a table or index, nil when there's none.
    static func schemaSQL(_ db: OpaquePointer?, _ name: String) -> String? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT sql FROM sqlite_master WHERE name = ?1", -1, &statement, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(statement, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    /// How SQLite would run a query (tests check an index is used).
    func plan(_ sql: String) throws -> String {
        let statement = try prepare("EXPLAIN QUERY PLAN " + sql)
        defer { sqlite3_finalize(statement) }
        var steps: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { steps.append(text(statement, 3)) }
        return steps.joined(separator: "\n")
    }
}
