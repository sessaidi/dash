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

    /// Words a question is asked with rather than about.
    static let questionWords: Set<String> = [
        "a", "about", "an", "and", "any", "are", "as", "at", "be", "been", "by", "can", "could", "did", "do", "does", "for", "from", "had", "has",
        "have", "how", "i", "if", "in", "into", "is", "it", "its", "me", "my", "of", "on", "or", "our", "s", "should", "show", "so", "t", "tell",
        "that", "the", "their", "them", "there", "these", "they", "this", "those", "to", "us", "was", "we", "were", "what", "when", "where",
        "which", "who", "why", "will", "with", "would", "you", "your",
    ]

    /// The words of a question that say what it's about, all of them when none does.
    static func subject(of terms: [String]) -> [String] {
        let kept = terms.filter { !questionWords.contains($0.lowercased()) }
        return kept.isEmpty ? terms : kept
    }
}

extension KnowledgeStore {
    /// The search index's layout: bump it to rebuild the index on the next launch.
    static let searchIndexVersion = "2"

    /// Adds `words` and `weight` to an older database and (re)builds the full-text index over
    /// name, qualified name, signature, summary and words, kept in step by triggers.
    static func prepareSearch(_ db: OpaquePointer?) throws {
        var columns = Set<String>()
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(nodes)", -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW { columns.insert(String(cString: sqlite3_column_text(statement, 1))) }
        }
        sqlite3_finalize(statement)
        if !columns.contains("words") { try exec(db, "ALTER TABLE nodes ADD COLUMN words TEXT NOT NULL DEFAULT ''") }
        if !columns.contains("weight") { try exec(db, "ALTER TABLE nodes ADD COLUMN weight REAL NOT NULL DEFAULT 0") }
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

    /// Edge kinds every node of its type has (a symbol is defined in a file): not a sign that
    /// anything relies on it.
    static let structuralEdges = ["contains", "defines", "member_of", "step"]

    /// How central each node is: the edges reaching it, structural ones aside. Search ranks
    /// what much of the graph points at higher. Run after a refresh that changed something; only
    /// the nodes whose count moved are written. Returns how many were.
    @discardableResult
    func updateWeights() throws -> Int {
        let kinds = Self.structuralEdges.map { "'\($0)'" }.joined(separator: ",")
        let before = try int("SELECT total_changes()")
        try transaction {
            try exec("""
                UPDATE nodes SET weight = c.w
                FROM (SELECT dst, count(*) AS w FROM edges WHERE kind NOT IN (\(kinds)) GROUP BY dst) AS c
                WHERE nodes.id = c.dst AND nodes.weight != c.w;
                UPDATE nodes SET weight = 0
                WHERE weight != 0 AND NOT EXISTS (SELECT 1 FROM edges e WHERE e.dst = nodes.id AND e.kind NOT IN (\(kinds)));
                """)
            try setMeta("weights", "1")
        }
        return Int(try int("SELECT total_changes()") - before) - 1
    }

    /// Kinds whose relevance fades: what happened recently matters more.
    static let dated: Set<String> = ["ticket", "pr", "note", "meeting", "observation", "doc"]

    /// Full-text search over names, their parts, qualified names, signatures and summaries, best
    /// first. A name equal to the query (ignoring case, or written without its spaces:
    /// "invoice exporter" is InvoiceExporter) comes first; then matches ranked by text relevance,
    /// how central the node is, how recent (for tickets, PRs, notes…), and whether its name starts
    /// with a word of the query. A camelCase or snake_case word of the query also matches its parts.
    /// Every word has to match; with `question`, those it's asked with ("how does…") don't count, and
    /// what matches only some of the others comes after what matches them all.
    func search(_ query: String, kinds: [String] = [], limit: Int = 30, question: Bool = false, now: Date = .now) throws -> [KnowledgeNode] {
        let words = query.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
        guard question else { return try search(query, terms: words, kinds: kinds, limit: limit, anyTerm: false, now: now) }
        let subject = KnowledgeWords.subject(of: words)
        let all = try search(query, terms: subject, kinds: kinds, limit: limit, anyTerm: false, now: now)
        guard all.count < limit, subject.count > 1 else { return all }
        var seen = Set(all.map(\.id))
        let some = try search(query, terms: subject, kinds: kinds, limit: limit, anyTerm: true, now: now)
        return Array((all + some.filter { seen.insert($0.id).inserted }).prefix(limit))
    }

    private func search(_ query: String, terms: [String], kinds: [String], limit: Int, anyTerm: Bool, now: Date) throws -> [KnowledgeNode] {
        guard !terms.isEmpty else { return [] }
        let kindFilter = kinds.isEmpty ? "" : " AND n.kind IN (\(kinds.map { "'\($0.replacingOccurrences(of: "'", with: ""))'" }.joined(separator: ",")))"
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let squashed = terms.joined().replacingOccurrences(of: "_", with: "")
        let exact = try nodes("""
            SELECT * FROM nodes n WHERE (n.name = ?1 COLLATE NOCASE OR n.name = ?2 COLLATE NOCASE)\(kindFilter) ORDER BY n.weight DESC LIMIT ?3
            """, [trimmed, squashed, limit])

        let expression = terms.map { term -> String in
            let parts = KnowledgeWords.subwords(term)
            let whole = "\"\(term.lowercased())\"*"
            guard parts.count > 1 else { return whole }
            return "(\(whole) OR (\(parts.map { "\"\($0)\"*" }.joined(separator: " "))))"
        }.joined(separator: anyTerm ? " OR " : " ")
        let statement = try prepare("""
            SELECT n.*, bm25(nodes_fts, 10.0, 5.0, 2.0, 1.0, 6.0) FROM nodes_fts f JOIN nodes n ON n.rowid = f.rowid
            WHERE nodes_fts MATCH ?1\(kindFilter) ORDER BY bm25(nodes_fts, 10.0, 5.0, 2.0, 1.0, 6.0) LIMIT ?2
            """)
        defer { sqlite3_finalize(statement) }
        bind(statement, [expression, max(limit * 4, 40)])
        let lowered = terms.map { $0.lowercased() }
        var scored: [(node: KnowledgeNode, score: Double)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let node = readNode(statement, offset: 0)
            let weight = sqlite3_column_double(statement, 17)
            let relevance = -sqlite3_column_double(statement, 18)
            var score = relevance * (1 + 0.15 * log(1 + max(weight, 0)))
            if Self.dated.contains(node.kind) { score *= 1 + 0.3 * exp(-max(now.timeIntervalSince(node.updated), 0) / (30 * 86_400)) }
            if lowered.contains(where: { node.name.lowercased().hasPrefix($0) }) { score *= 1.2 }
            scored.append((node, score))
        }
        var seen = Set<String>()
        return (exact + scored.sorted { $0.score > $1.score }.map(\.node)).filter { seen.insert($0.id).inserted }.prefix(limit).map { $0 }
    }
}
