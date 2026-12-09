import Foundation
import SQLite3

/// The words inside code names, for search: `minimumSupportedClientVersion` is one token to the
/// full-text index, so "version" wouldn't find it without its parts.
enum KnowledgeWords {
    /// Lowercase parts of an identifier or text: a word starts at a capital after a lowercase
    /// letter or digit, at the last capital of an acronym followed by lowercase ("HTTPServer" is
    /// http, server), and where letters and digits meet; anything else separates.
    static func subwords(_ text: String) -> [String] {
        let characters = Array(text)
        var words: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty { words.append(current.lowercased()) }
            current = ""
        }
        for (index, character) in characters.enumerated() {
            guard character.isLetter || character.isNumber else {
                flush()
                continue
            }
            if let previous = current.last {
                let nextIsLower = index + 1 < characters.count && characters[index + 1].isLowercase
                let startsWord = character.isUppercase && (previous.isLowercase || previous.isNumber || (previous.isUppercase && nextIsLower))
                if startsWord || character.isNumber != previous.isNumber { flush() }
            }
            current.append(character)
        }
        flush()
        return words
    }

    /// What the index's `words` column holds for a node: the parts of its name and qualified name,
    /// and of its file or folder name; each once, in order.
    static func words(of node: KnowledgeNode) -> String {
        var seen = Set<String>()
        var parts = subwords(node.name) + subwords(node.qualified)
        if node.kind == "file" || node.kind == "directory" { parts += subwords((node.path as NSString).lastPathComponent) }
        return parts.filter { seen.insert($0).inserted }.joined(separator: " ")
    }
}

extension KnowledgeStore {
    /// The search index's layout: bump it to rebuild the index on the next launch.
    static let searchIndexVersion = "2"

    /// Adds `words` to an older database and (re)builds the full-text index over
    /// name, qualified name, signature, summary and words, kept in step by triggers.
    static func prepareSearch(_ db: OpaquePointer?) throws {
        var columns = Set<String>()
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(nodes)", -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW { columns.insert(String(cString: sqlite3_column_text(statement, 1))) }
        }
        sqlite3_finalize(statement)
        if !columns.contains("words") { try exec(db, "ALTER TABLE nodes ADD COLUMN words TEXT NOT NULL DEFAULT ''") }
        try exec(db, "CREATE INDEX IF NOT EXISTS nodes_name_nocase ON nodes(name COLLATE NOCASE)")

        var version: String?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'search-index'", -1, &statement, nil) == SQLITE_OK,
           sqlite3_step(statement) == SQLITE_ROW {
            version = String(cString: sqlite3_column_text(statement, 0))
        }
        sqlite3_finalize(statement)
        guard version != searchIndexVersion else { return }

        try exec(db, "BEGIN IMMEDIATE")
        do {
            try exec(db, """
                DROP TRIGGER IF EXISTS nodes_ai; DROP TRIGGER IF EXISTS nodes_ad; DROP TRIGGER IF EXISTS nodes_au;
                DROP TABLE IF EXISTS nodes_fts;
                """)
            try fillWords(db)
            try exec(db, """
                CREATE VIRTUAL TABLE nodes_fts USING fts5(
                    name, qualified, signature, summary, words, content='nodes', content_rowid='rowid', tokenize='unicode61');
                CREATE TRIGGER nodes_ai AFTER INSERT ON nodes BEGIN
                    INSERT INTO nodes_fts(rowid, name, qualified, signature, summary, words)
                    VALUES (new.rowid, new.name, new.qualified, new.signature, new.summary, new.words);
                END;
                CREATE TRIGGER nodes_ad AFTER DELETE ON nodes BEGIN
                    INSERT INTO nodes_fts(nodes_fts, rowid, name, qualified, signature, summary, words)
                    VALUES ('delete', old.rowid, old.name, old.qualified, old.signature, old.summary, old.words);
                END;
                CREATE TRIGGER nodes_au AFTER UPDATE OF name, qualified, signature, summary, words ON nodes BEGIN
                    INSERT INTO nodes_fts(nodes_fts, rowid, name, qualified, signature, summary, words)
                    VALUES ('delete', old.rowid, old.name, old.qualified, old.signature, old.summary, old.words);
                    INSERT INTO nodes_fts(rowid, name, qualified, signature, summary, words)
                    VALUES (new.rowid, new.name, new.qualified, new.signature, new.summary, new.words);
                END;
                INSERT INTO nodes_fts(nodes_fts) VALUES ('rebuild');
                INSERT INTO meta(key, value) VALUES ('search-index', '\(searchIndexVersion)')
                    ON CONFLICT(key) DO UPDATE SET value = excluded.value;
                COMMIT;
                """)
        } catch {
            try? exec(db, "ROLLBACK")
            throw error
        }
    }

    /// Computes `words` for every node (an older database, or a new way of splitting).
    private static func fillWords(_ db: OpaquePointer?) throws {
        var select: OpaquePointer?, update: OpaquePointer?
        defer { sqlite3_finalize(select); sqlite3_finalize(update) }
        guard sqlite3_prepare_v2(db, "SELECT rowid, kind, name, qualified, path FROM nodes", -1, &select, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "UPDATE nodes SET words = ?1 WHERE rowid = ?2", -1, &update, nil) == SQLITE_OK else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        func column(_ index: Int32) -> String { sqlite3_column_text(select, index).map { String(cString: $0) } ?? "" }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        while sqlite3_step(select) == SQLITE_ROW {
            let node = KnowledgeNode(id: "", kind: column(1), name: column(2), qualified: column(3), path: column(4))
            sqlite3_reset(update)
            sqlite3_bind_text(update, 1, KnowledgeWords.words(of: node), -1, transient)
            sqlite3_bind_int64(update, 2, sqlite3_column_int64(select, 0))
            guard sqlite3_step(update) == SQLITE_DONE else { throw StoreError.sqlite(String(cString: sqlite3_errmsg(db))) }
        }
    }

    /// Full-text search over names, their parts, qualified names, signatures and summaries, best
    /// first. A name equal to the query (ignoring case, or written without its spaces:
    /// "invoice exporter" is InvoiceExporter) comes first. A camelCase or snake_case word of the
    /// query also matches its parts.
    func search(_ query: String, kinds: [String] = [], limit: Int = 30) throws -> [KnowledgeNode] {
        let terms = query.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
        guard !terms.isEmpty else { return [] }
        let kindFilter = kinds.isEmpty ? "" : " AND n.kind IN (\(kinds.map { "'\($0.replacingOccurrences(of: "'", with: ""))'" }.joined(separator: ",")))"
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let squashed = terms.joined().replacingOccurrences(of: "_", with: "")
        let exact = try nodes("""
            SELECT * FROM nodes n WHERE (n.name = ?1 COLLATE NOCASE OR n.name = ?2 COLLATE NOCASE)\(kindFilter) LIMIT ?3
            """, [trimmed, squashed, limit])

        let expression = terms.map { term -> String in
            let parts = KnowledgeWords.subwords(term)
            let whole = "\"\(term.lowercased())\"*"
            guard parts.count > 1 else { return whole }
            return "(\(whole) OR (\(parts.map { "\"\($0)\"*" }.joined(separator: " "))))"
        }.joined(separator: " ")
        let matches = try nodes("""
            SELECT n.* FROM nodes_fts f JOIN nodes n ON n.rowid = f.rowid
            WHERE nodes_fts MATCH ?1\(kindFilter) ORDER BY bm25(nodes_fts, 10.0, 5.0, 2.0, 1.0, 6.0) LIMIT ?2
            """, [expression, limit])
        var seen = Set<String>()
        return (exact + matches).filter { seen.insert($0.id).inserted }.prefix(limit).map { $0 }
    }
}
