import Foundation

/// A row of the notes database: a note (with its Markdown body, sub-notes as children) or a
/// plain folder.
struct NoteRecord: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case note, folder
    }

    let id: NoteID
    var kind: Kind
    var parentID: NoteID?
    var title: String
    /// Place among its siblings, 0 first.
    var position: Int
    /// The Markdown after the front matter.
    var body: String
    /// Front matter lines Dash doesn't model as properties (comments, nested maps…), kept as written.
    var extraFrontMatter: String
    /// The first lines of the body, for cards and search results.
    var preview: String
    var created: Date
    var modified: Date
    /// Bumped on every change to the body: a save made against an older version is a conflict.
    var version: Int
    /// When it went to Recently Deleted; nil while it's live.
    var deleted: Date?
}

/// One of a note's properties (what its front matter held): a text or a list, in its place.
struct NoteProperty: Equatable, Sendable {
    let key: String
    let value: NoteFrontMatter.Value

    init(_ key: String, _ value: NoteFrontMatter.Value) {
        self.key = key
        self.value = value
    }
}

/// A Markdown file a note was imported from: its path in the old folder, its SHA-256, and the
/// note's version right after the import (a later version means it was edited in Dash).
struct NoteImportSource: Equatable, Sendable {
    let path: String
    let sha256: String
    let nodeID: NoteID?
    let version: Int
    let imported: Date
}

/// Dash's notes, in their own SQLite file (`notes.sqlite`), apart from Dash's other stores so a
/// bad migration can't touch them. Notes and folders form a tree (`parent_id`, `position`);
/// titles are unique among live siblings, ignoring case. Used from one place at a time (the
/// notes store, on the main actor; the importer).
final class NotesDatabase {
    let connection: SQLiteConnection

    static let schemaVersion = 1

    enum Failure: LocalizedError, Equatable {
        case titleTaken(String)
        case notFound
        case insideItself
        case versionConflict(expected: Int, actual: Int)

        var errorDescription: String? {
            switch self {
            case .titleTaken(let title): "There's already a page named “\(title)” here."
            case .notFound: "That note no longer exists."
            case .insideItself: "A page can't go inside itself or one of its own sub-pages."
            case .versionConflict: "This note changed since it was opened."
            }
        }
    }

    /// `url` nil keeps everything in memory (tests).
    init(url: URL?) throws {
        connection = try SQLiteConnection(url: url)
        try connection.migrate(Self.migrations)
    }

    static var migrations: [SQLiteMigration] { [
        SQLiteMigration(version: 1) { db in
            try db.execute("""
                CREATE TABLE nodes(
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL CHECK (kind IN ('note', 'folder')),
                    parent_id TEXT REFERENCES nodes(id) ON DELETE CASCADE,
                    title TEXT NOT NULL,
                    position INTEGER NOT NULL DEFAULT 0,
                    body TEXT NOT NULL DEFAULT '',
                    extra_front_matter TEXT NOT NULL DEFAULT '',
                    preview TEXT NOT NULL DEFAULT '',
                    created REAL NOT NULL,
                    modified REAL NOT NULL,
                    version INTEGER NOT NULL DEFAULT 1,
                    deleted REAL);
                CREATE UNIQUE INDEX nodes_unique_title ON nodes(ifnull(parent_id, ''), title COLLATE NOCASE) WHERE deleted IS NULL;
                CREATE INDEX nodes_parent ON nodes(parent_id, position);
                CREATE TABLE properties(
                    note_id TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
                    key TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    value TEXT NOT NULL,
                    is_list INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(note_id, key)) WITHOUT ROWID;
                CREATE TABLE links(
                    source_id TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
                    target_title TEXT NOT NULL COLLATE NOCASE,
                    PRIMARY KEY(source_id, target_title)) WITHOUT ROWID;
                CREATE INDEX links_target ON links(target_title);
                CREATE TABLE revisions(
                    id INTEGER PRIMARY KEY,
                    note_id TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
                    created REAL NOT NULL,
                    title TEXT NOT NULL,
                    body TEXT NOT NULL,
                    properties TEXT NOT NULL DEFAULT '[]',
                    origin TEXT NOT NULL,
                    hash TEXT NOT NULL);
                CREATE INDEX revisions_note ON revisions(note_id, created);
                CREATE TABLE collection_views(collection_id TEXT PRIMARY KEY, json TEXT NOT NULL);
                CREATE TABLE import_sources(
                    path TEXT PRIMARY KEY,
                    sha256 TEXT NOT NULL,
                    node_id TEXT REFERENCES nodes(id) ON DELETE SET NULL,
                    version INTEGER NOT NULL,
                    imported REAL NOT NULL);
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE VIRTUAL TABLE nodes_fts USING fts5(id UNINDEXED, title, body, tokenize = 'trigram');
                CREATE TRIGGER nodes_fts_insert AFTER INSERT ON nodes BEGIN
                    INSERT INTO nodes_fts(id, title, body) VALUES (new.id, new.title, new.body);
                END;
                CREATE TRIGGER nodes_fts_update AFTER UPDATE OF title, body ON nodes BEGIN
                    UPDATE nodes_fts SET title = new.title, body = new.body WHERE id = old.id;
                END;
                CREATE TRIGGER nodes_fts_delete AFTER DELETE ON nodes BEGIN
                    DELETE FROM nodes_fts WHERE id = old.id;
                END;
                """)
        },
    ] }

    // MARK: Reading

    private static let columns = "id, kind, parent_id, title, position, body, extra_front_matter, preview, created, modified, version, deleted"

    func record(_ id: NoteID) throws -> NoteRecord? {
        try connection.query("SELECT \(Self.columns) FROM nodes WHERE id = ?", .text(id.description)).first.flatMap(Self.record)
    }

    /// The live children of `parent` (nil: the top level) in their order.
    func children(of parent: NoteID?) throws -> [NoteRecord] {
        try connection.query("SELECT \(Self.columns) FROM nodes WHERE ifnull(parent_id, '') = ? AND deleted IS NULL ORDER BY position, title",
                             .text(parent?.description ?? "")).compactMap(Self.record)
    }

    /// Every live note and folder.
    func allRecords() throws -> [NoteRecord] {
        try connection.query("SELECT \(Self.columns) FROM nodes WHERE deleted IS NULL").compactMap(Self.record)
    }

    /// The titles of a node's ancestors, the top level's first.
    func path(of id: NoteID) throws -> [String] {
        var titles: [String] = []
        var current = try record(id)?.parentID
        while let parent = current, let node = try record(parent) {
            titles.insert(node.title, at: 0)
            current = node.parentID
        }
        return titles
    }

    private static func record(_ row: SQLiteRow) -> NoteRecord? {
        guard let id = row["id"].string.flatMap(NoteID.init), let kind = row["kind"].string.flatMap(NoteRecord.Kind.init) else { return nil }
        return NoteRecord(id: id, kind: kind, parentID: row["parent_id"].string.flatMap(NoteID.init), title: row["title"].string ?? "",
                          position: row["position"].int ?? 0, body: row["body"].string ?? "",
                          extraFrontMatter: row["extra_front_matter"].string ?? "", preview: row["preview"].string ?? "",
                          created: Date(timeIntervalSince1970: row["created"].double ?? 0),
                          modified: Date(timeIntervalSince1970: row["modified"].double ?? 0),
                          version: row["version"].int ?? 1, deleted: row["deleted"].double.map(Date.init(timeIntervalSince1970:)))
    }

    // MARK: Writing

    /// A new note or folder under `parent` at `index` (clamped; nil: last). The title is made
    /// unique among its siblings ("Plan 2") unless `uniquing` is off, when a taken one throws.
    @discardableResult
    func insert(_ kind: NoteRecord.Kind = .note, title: String, in parent: NoteID? = nil, at index: Int? = nil,
                body: String = "", extraFrontMatter: String = "", properties: [NoteProperty] = [], created: Date = .now, modified: Date? = nil,
                id: NoteID = NoteID(), uniquing: Bool = true) throws -> NoteRecord {
        try connection.transaction {
            if let parent, try record(parent).map({ $0.deleted == nil }) != true { throw Failure.notFound }
            let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = wanted.isEmpty ? "Untitled" : wanted
            let unique = uniquing ? try uniqueTitle(base, in: parent) : base
            guard try !isTaken(unique, in: parent) else { throw Failure.titleTaken(unique) }
            try connection.run("""
                INSERT INTO nodes(id, kind, parent_id, title, position, body, extra_front_matter, preview, created, modified)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, .text(id.description), .text(kind.rawValue), SQLiteValue(parent?.description), .text(unique), .integer(Int64.max),
                .text(body), .text(extraFrontMatter), .text(NoteRow.preview(of: body)),
                .real(created.timeIntervalSince1970), .real((modified ?? created).timeIntervalSince1970))
            var order = try children(of: parent).map(\.id).filter { $0 != id }
            order.insert(id, at: min(max(index ?? order.count, 0), order.count))
            try renumber(order)
            try saveLinks(of: id, body: body)
            try writeProperties(properties, of: id)
            guard let inserted = try record(id) else { throw Failure.notFound }
            return inserted
        }
    }

    /// Saves a note's body: a new version, its preview and its links follow. With
    /// `expectedVersion`, a note changed since that version isn't overwritten.
    @discardableResult
    func updateBody(_ id: NoteID, _ body: String, expectedVersion: Int? = nil, modified: Date = .now) throws -> NoteRecord {
        try connection.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            if let expectedVersion, expectedVersion != node.version {
                throw Failure.versionConflict(expected: expectedVersion, actual: node.version)
            }
            try connection.run("UPDATE nodes SET body = ?, preview = ?, modified = ?, version = version + 1 WHERE id = ?",
                               .text(body), .text(NoteRow.preview(of: body)), .real(modified.timeIntervalSince1970), .text(id.description))
            try saveLinks(of: id, body: body)
            guard let saved = try record(id) else { throw Failure.notFound }
            return saved
        }
    }

    /// A note's properties in their order.
    func properties(of id: NoteID) throws -> [NoteProperty] {
        try connection.query("SELECT key, value, is_list FROM properties WHERE note_id = ? ORDER BY position", .text(id.description)).map { row in
            let text = row["value"].string ?? ""
            guard row["is_list"].int == 1 else { return NoteProperty(row["key"].string ?? "", .text(text)) }
            let items = (try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? []
            return NoteProperty(row["key"].string ?? "", .list(items))
        }
    }

    /// Replaces all of a note's properties (a new version).
    @discardableResult
    func setProperties(_ properties: [NoteProperty], of id: NoteID, modified: Date = .now) throws -> NoteRecord {
        try connection.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            try writeProperties(properties, of: id)
            return try touch(id, modified: modified)
        }
    }

    /// Sets one property in its place (a new key goes last); nil, an empty text or an empty
    /// list removes it.
    @discardableResult
    func setProperty(_ key: String, _ value: NoteFrontMatter.Value?, of id: NoteID, modified: Date = .now) throws -> NoteRecord {
        try connection.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            var list = try properties(of: id)
            let kept = value.flatMap { $0.items.isEmpty ? nil : NoteProperty(key, $0) }
            if let index = list.firstIndex(where: { $0.key == key }) {
                if let kept { list[index] = kept } else { list.remove(at: index) }
            } else if let kept {
                list.append(kept)
            }
            try writeProperties(list, of: id)
            return try touch(id, modified: modified)
        }
    }

    private func writeProperties(_ properties: [NoteProperty], of id: NoteID) throws {
        try connection.run("DELETE FROM properties WHERE note_id = ?", .text(id.description))
        for (position, property) in properties.enumerated() {
            let (value, isList): (String, Bool)
            switch property.value {
            case .list(let items): (value, isList) = (String(decoding: try JSONEncoder().encode(items), as: UTF8.self), true)
            case .text(let text): (value, isList) = (text, false)
            }
            try connection.run("INSERT OR REPLACE INTO properties(note_id, key, position, value, is_list) VALUES (?, ?, ?, ?, ?)",
                               .text(id.description), .text(property.key), .integer(Int64(position)), .text(value),
                               .integer(isList ? 1 : 0))
        }
    }

    /// A new version of the note, changed at `modified`.
    private func touch(_ id: NoteID, modified: Date) throws -> NoteRecord {
        try connection.run("UPDATE nodes SET modified = ?, version = version + 1 WHERE id = ?", .real(modified.timeIntervalSince1970), .text(id.description))
        guard let node = try record(id) else { throw Failure.notFound }
        return node
    }

    /// Replaces a note's body, extra front matter lines and properties at once: one new version.
    @discardableResult
    func replaceContent(_ id: NoteID, with parts: NoteMarkdownParts, expectedVersion: Int? = nil, modified: Date = .now) throws -> NoteRecord {
        try connection.transaction {
            try updateBody(id, parts.body, expectedVersion: expectedVersion, modified: modified)
            try connection.run("UPDATE nodes SET extra_front_matter = ? WHERE id = ?", .text(parts.extraFrontMatter), .text(id.description))
            try writeProperties(parts.properties, of: id)
            guard let saved = try record(id) else { throw Failure.notFound }
            return saved
        }
    }

    /// The titles a note's `[[links]]` point at.
    func links(from id: NoteID) throws -> [String] {
        try connection.query("SELECT target_title FROM links WHERE source_id = ? ORDER BY target_title", .text(id.description))
            .compactMap { $0["target_title"].string }
    }

    /// The live notes linking to `title` (ignoring case), by title.
    func backlinks(to title: String) throws -> [NoteID] {
        try connection.query("""
            SELECT n.id FROM links l JOIN nodes n ON n.id = l.source_id
            WHERE l.target_title = ? AND n.deleted IS NULL ORDER BY n.title
            """, .text(title)).compactMap { $0["id"].string.flatMap(NoteID.init) }
    }

    private func saveLinks(of id: NoteID, body: String) throws {
        try connection.run("DELETE FROM links WHERE source_id = ?", .text(id.description))
        for target in NotesStore.links(in: body) where !target.isEmpty {
            try connection.run("INSERT OR IGNORE INTO links(source_id, target_title) VALUES (?, ?)", .text(id.description), .text(target))
        }
    }

    /// Gives a note or folder another title, exactly (a taken one throws). A blank title changes nothing.
    @discardableResult
    func rename(_ id: NoteID, to title: String, modified: Date = .now) throws -> NoteRecord {
        try connection.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wanted.isEmpty, wanted != node.title else { return node }
            guard try !isTaken(wanted, in: node.parentID, excluding: id) else { throw Failure.titleTaken(wanted) }
            try connection.run("UPDATE nodes SET title = ?, modified = ? WHERE id = ?",
                               .text(wanted), .real(modified.timeIntervalSince1970), .text(id.description))
            guard let renamed = try record(id) else { throw Failure.notFound }
            return renamed
        }
    }

    /// Moves a note or folder, with everything under it, into `parent` (nil: the top level) at
    /// `index` (clamped). Its title must be free there; it can't go inside itself.
    func move(_ id: NoteID, to parent: NoteID?, at index: Int) throws {
        try connection.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            var ancestor = parent
            while let current = ancestor {
                guard current != id else { throw Failure.insideItself }
                guard let above = try record(current), above.deleted == nil else { throw Failure.notFound }
                ancestor = above.parentID
            }
            if parent != node.parentID {
                guard try !isTaken(node.title, in: parent, excluding: id) else { throw Failure.titleTaken(node.title) }
                try connection.run("UPDATE nodes SET parent_id = ? WHERE id = ?", SQLiteValue(parent?.description), .text(id.description))
                try renumber(try children(of: node.parentID).map(\.id))
            }
            var order = try children(of: parent).map(\.id).filter { $0 != id }
            order.insert(id, at: min(max(index, 0), order.count))
            try renumber(order)
        }
    }

    /// Sends a note or folder, with everything under it, to Recently Deleted: hidden from the
    /// tree, its title free again, its rows kept until purged.
    func softDelete(_ id: NoteID, at date: Date = .now) throws {
        try connection.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            try connection.run("""
                WITH RECURSIVE subtree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent_id = s.id)
                UPDATE nodes SET deleted = ? WHERE id IN subtree AND deleted IS NULL
                """, .text(id.description), .real(date.timeIntervalSince1970))
            try renumber(try children(of: node.parentID).map(\.id))
        }
    }

    // MARK: Collection views

    /// What a collection's views are kept under: "all-notes", or "node:<id>" for a folder's
    /// (or a note's sub-notes') collection, so a rename keeps them.
    static func collectionID(_ node: NoteID?) -> String {
        node.map { "node:\($0)" } ?? "all-notes"
    }

    /// A collection's saved views and definitions (`NoteCollectionFile` as JSON); nil when never saved.
    func view(_ collectionID: String) throws -> String? {
        try connection.scalar("SELECT json FROM collection_views WHERE collection_id = ?", .text(collectionID)).string
    }

    func setView(_ json: String, for collectionID: String) throws {
        try connection.run("INSERT OR REPLACE INTO collection_views(collection_id, json) VALUES (?, ?)", .text(collectionID), .text(json))
    }

    /// Every saved view, by collection.
    func views() throws -> [String: String] {
        Dictionary(try connection.query("SELECT collection_id, json FROM collection_views").map {
            ($0["collection_id"].string ?? "", $0["json"].string ?? "")
        }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Import bookkeeping

    func meta(_ key: String) throws -> String? {
        try connection.scalar("SELECT value FROM meta WHERE key = ?", .text(key)).string
    }

    func setMeta(_ key: String, _ value: String) throws {
        try connection.run("INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", .text(key), .text(value))
    }

    func importSource(_ path: String) throws -> NoteImportSource? {
        try connection.query("SELECT * FROM import_sources WHERE path = ?", .text(path)).first.map(Self.importSource)
    }

    /// Every imported file, by path.
    func importSources() throws -> [NoteImportSource] {
        try connection.query("SELECT * FROM import_sources ORDER BY path").map(Self.importSource)
    }

    func recordImportSource(path: String, sha256: String, node: NoteID?, version: Int, at date: Date = .now) throws {
        try connection.run("INSERT OR REPLACE INTO import_sources(path, sha256, node_id, version, imported) VALUES (?, ?, ?, ?, ?)",
                           .text(path), .text(sha256), SQLiteValue(node?.description), .integer(Int64(version)),
                           .real(date.timeIntervalSince1970))
    }

    private static func importSource(_ row: SQLiteRow) -> NoteImportSource {
        NoteImportSource(path: row["path"].string ?? "", sha256: row["sha256"].string ?? "",
                         nodeID: row["node_id"].string.flatMap(NoteID.init), version: row["version"].int ?? 1,
                         imported: Date(timeIntervalSince1970: row["imported"].double ?? 0))
    }

    /// `title`, or "title 2", "title 3"… whichever no live sibling has (ignoring case).
    func uniqueTitle(_ title: String, in parent: NoteID?, excluding id: NoteID? = nil) throws -> String {
        var candidate = title
        var counter = 2
        while try isTaken(candidate, in: parent, excluding: id) {
            candidate = "\(title) \(counter)"
            counter += 1
        }
        return candidate
    }

    private func isTaken(_ title: String, in parent: NoteID?, excluding id: NoteID? = nil) throws -> Bool {
        try connection.scalar("""
            SELECT count(*) FROM nodes WHERE ifnull(parent_id, '') = ? AND title = ? COLLATE NOCASE AND deleted IS NULL AND id != ?
            """, .text(parent?.description ?? ""), .text(title), .text(id?.description ?? "")).int ?? 0 > 0
    }

    /// Gives `ids` the positions 0, 1, 2… in that order.
    private func renumber(_ ids: [NoteID]) throws {
        for (position, id) in ids.enumerated() {
            try connection.run("UPDATE nodes SET position = ? WHERE id = ? AND position != ?",
                               .integer(Int64(position)), .text(id.description), .integer(Int64(position)))
        }
    }
}
