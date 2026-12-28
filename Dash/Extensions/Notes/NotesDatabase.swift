import DashKit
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
    /// The front matter block exactly as written ("" when there's none); `properties` are read from it.
    var frontMatter: String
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

    /// Seen under a note deleted in Dash and left out (recorded with no note and version 0),
    /// unlike a note imported then deleted for good (its node gone, its version kept).
    var isWaiting: Bool { nodeID == nil && version == 0 }
}

/// Dash's notes, in the database Notes declares (`notes`, owned: Dash creates it, runs
/// `migrations` and keeps copies). Notes and folders form a tree (`parent_id`, `position`);
/// titles are unique among live siblings, ignoring case. Used from one place at a time (the
/// notes store, on the main actor; the importer).
final class NotesDatabase: Sendable {
    let sql: SQLDatabase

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

    /// Wraps the notes database Dash opened and migrated (`host.database("notes", of:)`).
    init(_ sql: SQLDatabase) {
        self.sql = sql
    }

    /// The schema, step by step. A step that shipped is never edited: add the next.
    static let migrations = [
        SQLMigration(1, """
                CREATE TABLE nodes(
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL CHECK (kind IN ('note', 'folder')),
                    parent_id TEXT REFERENCES nodes(id) ON DELETE CASCADE,
                    title TEXT NOT NULL,
                    position INTEGER NOT NULL DEFAULT 0,
                    body TEXT NOT NULL DEFAULT '',
                    front_matter TEXT NOT NULL DEFAULT '',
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
                """),
    ]

    // MARK: Reading

    private static let columns = "id, kind, parent_id, title, position, body, front_matter, preview, created, modified, version, deleted"

    func record(_ id: NoteID) throws -> NoteRecord? {
        try sql.rows("SELECT \(Self.columns) FROM nodes WHERE id = ?", id).first.flatMap(Self.record)
    }

    /// The live children of `parent` (nil: the top level) in their order.
    func children(of parent: NoteID?) throws -> [NoteRecord] {
        try sql.rows("SELECT \(Self.columns) FROM nodes WHERE ifnull(parent_id, '') = ? AND deleted IS NULL ORDER BY position, title",
                             parent?.description ?? "").compactMap(Self.record)
    }

    /// Every live note and folder.
    func allRecords() throws -> [NoteRecord] {
        try sql.rows("SELECT \(Self.columns) FROM nodes WHERE deleted IS NULL").compactMap(Self.record)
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

    private static func record(_ row: SQLRow) -> NoteRecord? {
        guard let id = row.string("id").flatMap(NoteID.init), let kind = row.string("kind").flatMap(NoteRecord.Kind.init) else { return nil }
        return NoteRecord(id: id, kind: kind, parentID: row.string("parent_id").flatMap(NoteID.init), title: row.string("title") ?? "",
                          position: row.int("position") ?? 0, body: row.string("body") ?? "",
                          frontMatter: row.string("front_matter") ?? "", preview: row.string("preview") ?? "",
                          created: Date(timeIntervalSince1970: row.double("created") ?? 0),
                          modified: Date(timeIntervalSince1970: row.double("modified") ?? 0),
                          version: row.int("version") ?? 1, deleted: row.double("deleted").map(Date.init(timeIntervalSince1970:)))
    }

    // MARK: Writing

    /// A new note or folder under `parent` at `index` (clamped; nil: last). The title is made
    /// unique among its siblings ("Plan 2") unless `uniquing` is off, when a taken one throws.
    @discardableResult
    func insert(_ kind: NoteRecord.Kind = .note, title: String, in parent: NoteID? = nil, at index: Int? = nil,
                body: String = "", frontMatter: String = "", created: Date = .now, modified: Date? = nil,
                id: NoteID = NoteID(), uniquing: Bool = true) throws -> NoteRecord {
        try sql.transaction {
            if let parent, try record(parent).map({ $0.deleted == nil }) != true { throw Failure.notFound }
            let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = wanted.isEmpty ? "Untitled" : wanted
            let unique = uniquing ? try uniqueTitle(base, in: parent) : base
            guard try !isTaken(unique, in: parent) else { throw Failure.titleTaken(unique) }
            // Its place: after the last sibling, or where the sibling now at `index` is (that one
            // and those after it move down one). Only positions are read, not the siblings' rows.
            let parentKey = parent?.description ?? ""
            let last = try sql.row("SELECT max(position) AS p FROM nodes WHERE ifnull(parent_id, '') = ? AND deleted IS NULL", parentKey)?.int("p")
            var position = (last ?? -1) + 1
            if let index, let at = try sql.row("""
                SELECT position FROM nodes WHERE ifnull(parent_id, '') = ? AND deleted IS NULL ORDER BY position, title LIMIT 1 OFFSET ?
                """, parentKey, max(index, 0))?.int("position") {
                try sql.run("UPDATE nodes SET position = position + 1 WHERE ifnull(parent_id, '') = ? AND deleted IS NULL AND position >= ?", parentKey, at)
                position = at
            }
            try sql.run("""
                INSERT INTO nodes(id, kind, parent_id, title, position, body, front_matter, preview, created, modified)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, id, kind.rawValue, parent, unique, position,
                body, frontMatter, NoteRow.preview(of: body),
                created, modified ?? created)
            try saveLinks(of: id, body: body)
            try writeProperties(NoteMarkdownParts(frontMatter: frontMatter, body: body).properties, of: id)
            guard let inserted = try record(id) else { throw Failure.notFound }
            return inserted
        }
    }

    /// Saves a note's body: a new version, its preview and its links follow. With
    /// `expectedVersion`, a note changed since that version isn't overwritten.
    @discardableResult
    func updateBody(_ id: NoteID, _ body: String, expectedVersion: Int? = nil, modified: Date = .now) throws -> NoteRecord {
        try sql.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            if let expectedVersion, expectedVersion != node.version {
                throw Failure.versionConflict(expected: expectedVersion, actual: node.version)
            }
            try sql.run("UPDATE nodes SET body = ?, preview = ?, modified = ?, version = version + 1 WHERE id = ?",
                               body, NoteRow.preview(of: body), modified, id)
            try saveLinks(of: id, body: body)
            guard let saved = try record(id) else { throw Failure.notFound }
            return saved
        }
    }

    /// A note's properties in their order.
    func properties(of id: NoteID) throws -> [NoteProperty] {
        try sql.rows("SELECT key, value, is_list FROM properties WHERE note_id = ? ORDER BY position", id).map(Self.property)
    }

    private static func property(_ row: SQLRow) -> NoteProperty {
        let text = row.string("value") ?? ""
        guard row.int("is_list") == 1 else { return NoteProperty(row.string("key") ?? "", .text(text)) }
        return NoteProperty(row.string("key") ?? "", .list((try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? []))
    }

    /// Sets one property in the note's front matter (a new version): only that key's lines
    /// change. Nil, an empty text or an empty list removes it.
    @discardableResult
    func setProperty(_ key: String, _ value: NoteFrontMatter.Value?, of id: NoteID, modified: Date = .now) throws -> NoteRecord {
        try sql.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            let parts = NoteMarkdownCodec.setting(key, value, in: NoteMarkdownParts(frontMatter: node.frontMatter, body: node.body))
            return try replaceContent(id, with: parts, modified: modified)
        }
    }

    private func writeProperties(_ properties: [NoteProperty], of id: NoteID) throws {
        try sql.run("DELETE FROM properties WHERE note_id = ?", id)
        for (position, property) in properties.enumerated() {
            let (value, isList): (String, Bool)
            switch property.value {
            case .list(let items): (value, isList) = (String(decoding: try JSONEncoder().encode(items), as: UTF8.self), true)
            case .text(let text): (value, isList) = (text, false)
            }
            try sql.run("INSERT OR REPLACE INTO properties(note_id, key, position, value, is_list) VALUES (?, ?, ?, ?, ?)",
                               id, property.key, position, value,
                               isList)
        }
    }

    /// A new version of the note, changed at `modified`.
    private func touch(_ id: NoteID, modified: Date) throws -> NoteRecord {
        try sql.run("UPDATE nodes SET modified = ?, version = version + 1 WHERE id = ?", modified, id)
        guard let node = try record(id) else { throw Failure.notFound }
        return node
    }

    /// Replaces a note's front matter and body at once (its properties follow): one new version.
    @discardableResult
    func replaceContent(_ id: NoteID, with parts: NoteMarkdownParts, expectedVersion: Int? = nil, modified: Date = .now) throws -> NoteRecord {
        try sql.transaction {
            try updateBody(id, parts.body, expectedVersion: expectedVersion, modified: modified)
            try sql.run("UPDATE nodes SET front_matter = ? WHERE id = ?", parts.frontMatter, id)
            try writeProperties(parts.properties, of: id)
            guard let saved = try record(id) else { throw Failure.notFound }
            return saved
        }
    }

    /// Makes a folder a note with this content; what was in it becomes its sub-notes.
    @discardableResult
    func turnIntoNote(_ id: NoteID, with parts: NoteMarkdownParts) throws -> NoteRecord {
        try sql.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            try sql.run("UPDATE nodes SET kind = 'note' WHERE id = ?", id)
            return try replaceContent(id, with: parts)
        }
    }

    /// The titles a note's `[[links]]` point at.
    func links(from id: NoteID) throws -> [String] {
        try sql.rows("SELECT target_title FROM links WHERE source_id = ? ORDER BY target_title", id)
            .compactMap { $0.string("target_title") }
    }

    /// The live notes linking to `title` (ignoring case), by title.
    func backlinks(to title: String) throws -> [NoteID] {
        try sql.rows("""
            SELECT n.id FROM links l JOIN nodes n ON n.id = l.source_id
            WHERE l.target_title = ? AND n.deleted IS NULL ORDER BY n.title
            """, title).compactMap { $0.string("id").flatMap(NoteID.init) }
    }

    private func saveLinks(of id: NoteID, body: String) throws {
        try sql.run("DELETE FROM links WHERE source_id = ?", id)
        for target in NotesStore.links(in: body) where !target.isEmpty {
            try sql.run("INSERT OR IGNORE INTO links(source_id, target_title) VALUES (?, ?)", id, target)
        }
    }

    /// Gives a note or folder another title, exactly (a taken one throws). A blank title changes nothing.
    @discardableResult
    func rename(_ id: NoteID, to title: String, modified: Date = .now) throws -> NoteRecord {
        try sql.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wanted.isEmpty, wanted != node.title else { return node }
            guard try !isTaken(wanted, in: node.parentID, excluding: id) else { throw Failure.titleTaken(wanted) }
            try sql.run("UPDATE nodes SET title = ?, modified = ? WHERE id = ?",
                               wanted, modified, id)
            guard let renamed = try record(id) else { throw Failure.notFound }
            return renamed
        }
    }

    /// Moves a note or folder, with everything under it, into `parent` (nil: the top level) at
    /// `index` (clamped). Its title must be free there; it can't go inside itself.
    func move(_ id: NoteID, to parent: NoteID?, at index: Int) throws {
        try sql.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            var ancestor = parent
            while let current = ancestor {
                guard current != id else { throw Failure.insideItself }
                guard let above = try record(current), above.deleted == nil else { throw Failure.notFound }
                ancestor = above.parentID
            }
            if parent != node.parentID {
                guard try !isTaken(node.title, in: parent, excluding: id) else { throw Failure.titleTaken(node.title) }
                try sql.run("UPDATE nodes SET parent_id = ? WHERE id = ?", parent, id)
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
        try sql.transaction {
            guard let node = try record(id), node.deleted == nil else { throw Failure.notFound }
            try sql.run("""
                WITH RECURSIVE subtree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent_id = s.id)
                UPDATE nodes SET deleted = ? WHERE id IN subtree AND deleted IS NULL
                """, id, date)
            try renumber(try children(of: node.parentID).map(\.id))
        }
    }

    // MARK: Recently Deleted

    /// What was deleted, one row per deletion (a note deleted with its sub-notes is one), newest first.
    func recentlyDeleted() throws -> [NoteRecord] {
        let columns = Self.columns.split(separator: ", ").map { "n.\($0)" }.joined(separator: ", ")
        return try sql.rows("""
            SELECT \(columns) FROM nodes n WHERE n.deleted IS NOT NULL AND n.kind = 'note'
            AND NOT EXISTS (SELECT 1 FROM nodes p WHERE p.id = n.parent_id AND p.deleted = n.deleted)
            ORDER BY n.deleted DESC, n.title
            """).compactMap(Self.record)
    }

    /// Brings a deleted note back with what was deleted along with it: under its parent when
    /// that's live, else at the top level; last among its siblings; renamed ("Plan 2") when its
    /// title was taken meanwhile.
    @discardableResult
    func restore(_ id: NoteID) throws -> NoteRecord {
        try sql.transaction {
            guard let node = try record(id), let deleted = node.deleted else { throw Failure.notFound }
            // A folder that went away when this note left it comes back with it.
            if let parent = try node.parentID.flatMap({ try record($0) }), parent.kind == .folder, parent.deleted != nil {
                try restore(parent.id)
            }
            let parentIsLive = try node.parentID.flatMap { try record($0) }.map { $0.deleted == nil } ?? false
            let parent = parentIsLive ? node.parentID : nil
            let title = try uniqueTitle(node.title, in: parent, excluding: id)
            // Placed first, while it's still deleted (its title can't clash yet).
            try sql.run("UPDATE nodes SET parent_id = ?, title = ?, position = ? WHERE id = ?", parent, title, Int64.max, id)
            try sql.run("""
                WITH RECURSIVE subtree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN subtree s ON n.parent_id = s.id WHERE n.deleted = ?)
                UPDATE nodes SET deleted = NULL WHERE id IN subtree
                """, id, deleted)
            // Back where it was among its siblings; last when its parent is gone.
            var order = try children(of: parent).map(\.id).filter { $0 != id }
            let index = parent == node.parentID ? node.position : order.count
            order.insert(id, at: min(max(index, 0), order.count))
            try renumber(order)
            guard let restored = try record(id) else { throw Failure.notFound }
            return restored
        }
    }

    /// Folders with nothing live in them go too (a folder exists for its notes): set aside like
    /// deleted notes, so a note restored into one brings it back.
    func pruneEmptyFolders(at date: Date = .now) throws {
        try sql.transaction {
            while try sql.run("""
                UPDATE nodes SET deleted = ? WHERE kind = 'folder' AND deleted IS NULL
                AND NOT EXISTS (SELECT 1 FROM nodes c WHERE c.parent_id = nodes.id AND c.deleted IS NULL)
                """, date) > 0 {}
        }
    }

    /// Removes for good what was deleted before `date`; returns how many notes and folders went.
    @discardableResult
    func purgeDeleted(before date: Date) throws -> Int {
        try sql.transaction {
            let count = try sql.row("SELECT count(*) AS n FROM nodes WHERE deleted IS NOT NULL AND deleted < ?", date)?.int("n") ?? 0
            try sql.run("DELETE FROM nodes WHERE deleted IS NOT NULL AND deleted < ?", date)
            return count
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
        try sql.row("SELECT json FROM collection_views WHERE collection_id = ?", collectionID)?.string("json")
    }

    func setView(_ json: String, for collectionID: String) throws {
        try sql.run("INSERT OR REPLACE INTO collection_views(collection_id, json) VALUES (?, ?)", collectionID, json)
    }

    /// Every saved view, by collection.
    func views() throws -> [String: String] {
        Dictionary(try sql.rows("SELECT collection_id, json FROM collection_views").map {
            ($0.string("collection_id") ?? "", $0.string("json") ?? "")
        }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Import bookkeeping

    func meta(_ key: String) throws -> String? {
        try sql.row("SELECT value FROM meta WHERE key = ?", key)?.string("value")
    }

    func setMeta(_ key: String, _ value: String) throws {
        try sql.run("INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", key, value)
    }

    func importSource(_ path: String) throws -> NoteImportSource? {
        try sql.rows("SELECT * FROM import_sources WHERE path = ?", path).first.map(Self.importSource)
    }

    /// Every imported file, by path.
    func importSources() throws -> [NoteImportSource] {
        try sql.rows("SELECT * FROM import_sources ORDER BY path").map(Self.importSource)
    }

    func recordImportSource(path: String, sha256: String, node: NoteID?, version: Int, at date: Date = .now) throws {
        try sql.run("INSERT OR REPLACE INTO import_sources(path, sha256, node_id, version, imported) VALUES (?, ?, ?, ?, ?)",
                           path, sha256, node, version,
                           date)
    }

    private static func importSource(_ row: SQLRow) -> NoteImportSource {
        NoteImportSource(path: row.string("path") ?? "", sha256: row.string("sha256") ?? "",
                         nodeID: row.string("node_id").flatMap(NoteID.init), version: row.int("version") ?? 1,
                         imported: Date(timeIntervalSince1970: row.double("imported") ?? 0))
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
        try sql.row("""
            SELECT count(*) AS n FROM nodes WHERE ifnull(parent_id, '') = ? AND title = ? COLLATE NOCASE AND deleted IS NULL AND id != ?
            """, parent?.description ?? "", title, id?.description ?? "")?.int("n") ?? 0 > 0
    }

    /// Gives `ids` the positions 0, 1, 2… in that order.
    private func renumber(_ ids: [NoteID]) throws {
        for (position, id) in ids.enumerated() {
            try sql.run("UPDATE nodes SET position = ? WHERE id = ? AND position != ?",
                               position, id, position)
        }
    }
}

/// A note's id is stored as its lowercase UUID text.
extension NoteID: SQLConvertible {
    var sqlValue: SQLValue { .text(description) }
}
