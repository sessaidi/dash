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

    /// Brings an older database's indexes to the current layout.
    static func prepareLayout(_ db: OpaquePointer?) throws {
        if let sql = schemaSQL(db, "edges_source"), !sql.contains("WHERE") {
            try exec(db, """
                DROP INDEX edges_source;
                CREATE INDEX edges_source ON edges(source) WHERE \(filedSource);
                """)
        }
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
