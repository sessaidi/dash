import CoreData
import Foundation
import SQLite3
import SwiftData

/// A database just opened, off the main thread if need be; `ExtensionDatabase` wraps it.
@_spi(DashHost)
public struct OpenedDatabase: Sendable {
    public let name: String
    public let kind: DatabaseSpec.Kind
    public let owner: String
    public let url: URL?
    public let isReadOnly: Bool
    public let isNew: Bool
    public let replacedBecause: String?
    let models: [any PersistentModel.Type]
    let container: ModelContainer?
    let sql: SQLDatabase?
}

/// The extensions' databases on disk, one folder per extension:
///
///     <root>/<extension id>/<name>.store     SwiftData
///     <root>/<extension id>/<name>.sqlite    SQL
///     <root>/<extension id>/databases.json   what Dash knows about them (versions, moves, restores)
///     <root>/<extension id>/Backups/         copies of the owned ones
///
/// It opens, updates, copies and moves them; which ones, and when, is the host's business.
@_spi(DashHost)
public struct DatabaseFiles: Sendable {
    /// ~/Library/Application Support/Dash/Data
    public static var defaultRoot: URL { URL.applicationSupportDirectory.appending(path: "Dash/Data", directoryHint: .isDirectory) }
    public let root: URL

    public init(root: URL = DatabaseFiles.defaultRoot) {
        self.root = root
    }

    // MARK: Places

    public func folder(of owner: String) -> URL { root.appending(path: owner, directoryHint: .isDirectory) }

    public func url(_ spec: DatabaseSpec, of owner: String) -> URL {
        folder(of: owner).appending(path: spec.name + (spec.isSQL ? ".sqlite" : ".store"))
    }

    /// Names become file names: letters, digits, "-", "_" and ".", not starting with a dot.
    static func check(_ names: String...) throws {
        for name in names where name.range(of: "^[A-Za-z0-9_-][A-Za-z0-9._-]*$", options: .regularExpression) == nil {
            throw DatabaseError.invalid("“\(name)” can't name a database: use letters, digits, “-”, “_” and “.”.")
        }
    }

    // MARK: Opening

    /// Opens an extension's database, creating it or bringing its tables up to date. An owned one
    /// is copied first when its tables are about to change; if that or the change fails, it isn't
    /// opened and its file stays. A mirror that can't be opened is made again, empty.
    public func open(_ spec: DatabaseSpec, of owner: String) throws -> OpenedDatabase {
        try Self.check(owner, spec.name)
        let url = url(spec, of: owner)
        try FileManager.default.createDirectory(at: folder(of: owner), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try applyPendingRestore(spec, of: owner)
        let existed = Self.exists(url)
        do {
            return try openFile(spec, of: owner, at: url, isNew: !existed, replacedBecause: nil)
        } catch where spec.kind == .mirror && existed {
            DashLog.error("\(owner)/\(spec.name) is made again: \(error.localizedDescription)", category: "database")
            Self.remove(url)
            return try openFile(spec, of: owner, at: url, isNew: true, replacedBecause: error.localizedDescription)
        }
    }

    private func openFile(_ spec: DatabaseSpec, of owner: String, at url: URL, isNew: Bool, replacedBecause: String?) throws -> OpenedDatabase {
        var container: ModelContainer?, sql: SQLDatabase?
        switch spec.engine {
        case .swiftData(let models, let plan):
            if !isNew {
                let stored = record(spec.name, of: owner)?.version ?? 0
                guard stored <= spec.version else { throw DatabaseError.newer(stored: stored, supported: spec.version) }
                if spec.kind == .owned, try !Self.matches(models, url) { try backUpBeforeChange(spec, of: owner, from: stored) }
            }
            let schema = Schema(models)
            guard spec.kind == .mirror || !schema.entities.contains(where: { $0.attributes.contains { $0.options.contains(.externalStorage) } }) else {
                throw DatabaseError.invalid("\(owner)/\(spec.name) keeps values in files beside it (`.externalStorage`), which copies would miss.")
            }
            container = try ModelContainer(for: schema, migrationPlan: plan, configurations: ModelConfiguration(spec.name, schema: schema, url: url))
        case .sql(let migrations):
            let database = try SQLDatabase(url: url)
            // The only copy of something: a save is on the disk when it returns, even if the power
            // goes out (`fullfsync`: macOS otherwise leaves it in the drive's cache). A mirror can
            // be fetched again, so it does without.
            if spec.kind == .owned { try database.execute("PRAGMA synchronous = FULL; PRAGMA fullfsync = ON;") }
            let stored = try database.version
            if !isNew, spec.kind == .owned, stored < spec.version, try !database.tables().isEmpty {
                try backUpBeforeChange(spec, of: owner, from: stored)
            }
            try database.migrate(migrations)
            sql = database
        }
        update(spec.name, of: owner) {
            $0.version = spec.version
            $0.opened = .now
            $0.changing = nil
        }
        return OpenedDatabase(name: spec.name, kind: spec.kind, owner: owner, url: url, isReadOnly: false, isNew: isNew,
                              replacedBecause: replacedBecause, models: spec.models, container: container, sql: sql)
    }

    /// Opens a database that lives in memory (tests).
    public static func openInMemory(_ spec: DatabaseSpec, of owner: String) throws -> OpenedDatabase {
        try check(owner, spec.name)
        var container: ModelContainer?, sql: SQLDatabase?
        switch spec.engine {
        case .swiftData(let models, _):
            let schema = Schema(models)
            // A name of its own: containers in memory with one name may share their rows.
            container = try ModelContainer(for: schema, configurations: ModelConfiguration("\(owner)-\(spec.name)-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true))
        case .sql(let migrations):
            let database = try SQLDatabase(url: nil)
            try database.migrate(migrations)
            sql = database
        }
        return OpenedDatabase(name: spec.name, kind: spec.kind, owner: owner, url: nil, isReadOnly: false, isNew: true, replacedBecause: nil,
                              models: spec.models, container: container, sql: sql)
    }

    /// Opens another extension's database to read it. nil when it doesn't exist, isn't shared, is
    /// at a version outside `versions`, or (SwiftData) doesn't match the reader's `models`.
    public func openToRead(_ spec: DatabaseSpec, of owner: String, models: [any PersistentModel.Type], versions: ClosedRange<Int>) -> OpenedDatabase? {
        let url = url(spec, of: owner)
        guard !spec.exports.isEmpty, Self.exists(url) else { return nil }
        var container: ModelContainer?, sql: SQLDatabase?
        if spec.isSQL {
            guard let database = try? SQLDatabase(url: url, readOnly: true), let version = try? database.version, versions.contains(version) else { return nil }
            database.restrict(to: spec.exports)
            sql = database
        } else {
            // Checked first: SwiftData would try to migrate a file that doesn't match.
            guard !models.isEmpty, let version = record(spec.name, of: owner)?.version, versions.contains(version),
                  (try? Self.matches(models, url)) == true else { return nil }
            let schema = Schema(models)
            container = try? ModelContainer(for: schema, configurations: ModelConfiguration(spec.name, schema: schema, url: url, allowsSave: false))
            guard container != nil else { return nil }
        }
        return OpenedDatabase(name: spec.name, kind: spec.kind, owner: owner, url: url, isReadOnly: true, isNew: false, replacedBecause: nil,
                              models: models, container: container, sql: sql)
    }

    // MARK: Backups

    public struct Backup: Sendable, Hashable, Identifiable {
        public let url: URL
        public let date: Date
        public let bytes: Int
        public var id: URL { url }
    }

    private func backupsFolder(of owner: String) -> URL { folder(of: owner).appending(path: "Backups", directoryHint: .isDirectory) }

    /// Copies a database into its extension's Backups folder and drops the oldest copies. A
    /// damaged one isn't worth a copy: it throws, and the copies there are stay.
    @discardableResult
    public func backUp(_ spec: DatabaseSpec, of owner: String, reason: String = "manual", now: Date = .now) throws -> URL {
        let made = try copy(spec, of: owner, reason: reason, keep: spec.copies, now: now)
        guard Self.isSound(made) else {
            Self.remove(made)
            throw DatabaseError.damaged
        }
        return made
    }

    /// The same, saying how many copies to keep. The version it was at is noted with it: a
    /// SwiftData file doesn't say.
    private func copy(_ spec: DatabaseSpec, of owner: String, reason: String, keep: Int, now: Date = .now) throws -> URL {
        let made = try Self.backUp(url(spec, of: owner), named: spec.name, into: backupsFolder(of: owner), reason: reason, keep: keep, now: now)
        let version = record(spec.name, of: owner)?.version ?? 0, kept = Set(backups(spec, of: owner).map(\.url.lastPathComponent))
        update(spec.name, of: owner) { record in
            record.copies = (record.copies ?? [:]).filter { kept.contains($0.key) }
            record.copies?[made.lastPathComponent] = version
        }
        return made
    }

    /// Copies any SQLite file to "<folder>/<name>-<date>-<reason>.<ext>" and drops the oldest
    /// copies of that name, unless the new one is damaged: an older one may be the last that's
    /// good. Dash's own store is copied this way too.
    @discardableResult
    public static func backUp(_ source: URL, named name: String, into folder: URL, reason: String, keep: Int, now: Date = .now) throws -> URL {
        // Two in one second: the second doesn't take the first's place.
        var destination = folder.appending(path: "\(name)-\(stamp(now))-\(reason).\(source.pathExtension)"), number = 2
        while exists(destination) {
            destination = folder.appending(path: "\(name)-\(stamp(now))-\(reason)-\(number).\(source.pathExtension)")
            number += 1
        }
        try SQLDatabase(url: source, readOnly: true).copy(to: destination)
        let made = copies(of: name, in: folder, extension: source.pathExtension)
        if made.count > keep, isSound(destination) { for old in made.dropFirst(keep) { remove(old.url) } }
        return destination
    }

    /// Whether SQLite finds a file whole: copying a damaged one copies the damage.
    private static func isSound(_ url: URL) -> Bool {
        guard let result = try? SQLDatabase(url: url, readOnly: true).value("PRAGMA quick_check(1)") else { return false }
        return result == .text("ok")
    }

    /// The copy made before a database's tables change. A change that keeps failing, launch after
    /// launch, makes one copy, not one each time (which would push the older ones out).
    private func backUpBeforeChange(_ spec: DatabaseSpec, of owner: String, from version: Int) throws {
        if let made = record(spec.name, of: owner)?.changing, Self.exists(backupsFolder(of: owner).appending(path: made)) { return }
        // Kept even when it's damaged: it's what there was before the change.
        let copy = try copy(spec, of: owner, reason: "v\(version)", keep: spec.copies)
        update(spec.name, of: owner) { $0.changing = copy.lastPathComponent }
    }

    /// A database's copies, newest first.
    public func backups(_ spec: DatabaseSpec, of owner: String) -> [Backup] {
        Self.copies(of: spec.name, in: backupsFolder(of: owner), extension: spec.isSQL ? "sqlite" : "store")
    }

    /// The copies `backUp` made under a name, newest first.
    public static func copies(of name: String, in folder: URL, extension ext: String) -> [Backup] {
        let prefix = name + "-"
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.compactMap { url -> Backup? in
            let name = url.lastPathComponent
            // "main-…" isn't a copy of "main-2": what follows the prefix has to be a date.
            guard url.pathExtension == ext, name.hasPrefix(prefix), let date = date(String(name.dropFirst(prefix.count).prefix(18))) else { return nil }
            return Backup(url: url, date: date, bytes: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        .sorted { ($0.date, $0.url.lastPathComponent) > ($1.date, $1.url.lastPathComponent) }
    }

    private static let stampFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyy-MM-dd-HHmmss'Z'"
        return formatter
    }()

    static func stamp(_ date: Date) -> String { stampFormat.string(from: date) }
    static func date(_ text: String) -> Date? { stampFormat.date(from: text) }

    // MARK: Restoring

    /// Where a copy waits to take the database's place.
    private func pendingRestore(_ spec: DatabaseSpec, of owner: String) -> URL {
        folder(of: owner).appending(path: ".\(spec.name)-restore.\(spec.isSQL ? "sqlite" : "store")")
    }

    /// Puts a copy back, keeping what's there now as another copy. True when it's done; false
    /// when SwiftData has the file open (`current`), and it's done the next time it's opened.
    /// When it fails, the database and its copies are what they were.
    public func restore(_ backup: URL, _ spec: DatabaseSpec, of owner: String, current: ExtensionDatabase?) throws -> Bool {
        let copy = try SQLDatabase(url: backup, readOnly: true)
        guard Self.isSound(backup) else { throw DatabaseError.invalid("This copy is damaged; try another one.") }
        let version = spec.isSQL ? try copy.version : record(spec.name, of: owner)?.copies?[backup.lastPathComponent] ?? 0
        guard version <= spec.version else { throw DatabaseError.newer(stored: version, supported: spec.version) }
        if let sql = current?.sql, case .sql(let migrations) = spec.engine {
            // Nothing is pruned until it's done: the oldest copy may be the one chosen.
            let before = try self.copy(spec, of: owner, reason: "before-restore", keep: .max)
            try sql.replaceContents(with: copy)
            do {
                try sql.migrate(migrations)
            } catch {
                try sql.replaceContents(with: SQLDatabase(url: before, readOnly: true))
                throw error
            }
            prune(spec, of: owner)
            return true
        }
        let pending = pendingRestore(spec, of: owner)
        try copy.copy(to: pending)
        do {
            try keepCurrent(spec, of: owner, isOpen: current != nil)
        } catch {
            Self.remove(pending)
            throw error
        }
        update(spec.name, of: owner) { $0.restoring = version }
        guard current == nil else { return false }
        try applyPendingRestore(spec, of: owner)
        return true
    }

    private func prune(_ spec: DatabaseSpec, of owner: String) {
        for old in backups(spec, of: owner).dropFirst(spec.copies) { Self.remove(old.url) }
    }

    /// Copies the content about to be replaced. A damaged file, which can't be copied, is moved
    /// instead, with its latest changes.
    private func keepCurrent(_ spec: DatabaseSpec, of owner: String, isOpen: Bool) throws {
        let url = url(spec, of: owner)
        guard Self.exists(url) else { return }
        do {
            _ = try copy(spec, of: owner, reason: "before-restore", keep: .max)
        } catch let error as SQLError where !isOpen && [Int(SQLITE_NOTADB), Int(SQLITE_CORRUPT)].contains(error.code) {
            let folder = backupsFolder(of: owner)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let aside = folder.appending(path: "\(spec.name)-\(Self.stamp(.now))-damaged.\(url.pathExtension)")
            for suffix in ["-wal", ""] {
                let side = URL(filePath: url.path(percentEncoded: false) + suffix)
                if Self.exists(side) { try FileManager.default.moveItem(at: side, to: URL(filePath: aside.path(percentEncoded: false) + suffix)) }
            }
        }
    }

    private func applyPendingRestore(_ spec: DatabaseSpec, of owner: String) throws {
        let pending = pendingRestore(spec, of: owner), url = url(spec, of: owner)
        guard Self.exists(pending) else { return }
        Self.remove(url)
        try FileManager.default.moveItem(at: pending, to: url)
        // The version of what's there now, or an older extension would still be refused it.
        update(spec.name, of: owner) {
            $0.version = $0.restoring ?? 0
            $0.restoring = nil
            $0.changing = nil
        }
        prune(spec, of: owner)
        DashLog.notice("Restored \(owner)/\(spec.name) from a copy", category: "database")
    }

    // MARK: Emptying

    /// Deletes everything in a database, keeping its tables. Of an owned one, a copy goes to
    /// `discard` (the Trash) first. `current` nil: it couldn't be opened, and its file goes.
    public func erase(_ spec: DatabaseSpec, of owner: String, current: ExtensionDatabase?,
                      discard: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) async throws {
        if let url = current == nil ? url(spec, of: owner) : current?.url, Self.exists(url), spec.kind == .owned {
            let copy = FileManager.default.temporaryDirectory.appending(path: "\(owner) \(spec.name) \(Self.stamp(.now)).\(url.pathExtension)")
            do {
                try SQLDatabase(url: url, readOnly: true).copy(to: copy)
            } catch where current == nil {
                try FileManager.default.copyItem(at: url, to: copy)
            }
            defer { Self.remove(copy) }
            try discard(copy)
        }
        guard let current else { return Self.remove(url(spec, of: owner)) }
        if let sql = current.sql, case .sql(let migrations) = spec.engine {
            try sql.replaceContents(with: SQLDatabase(url: nil))
            try sql.migrate(migrations)
        } else {
            try await MainActor.run {
                for model in spec.models { try Self.deleteAll(model, in: current.context) }
                try current.context.save()
            }
        }
    }

    /// One by one: SwiftData's batch delete refuses models with some relationships.
    @MainActor private static func deleteAll<Model: PersistentModel>(_ type: Model.Type, in context: ModelContext) throws {
        for row in try context.fetch(FetchDescriptor<Model>()) { context.delete(row) }
    }

    // MARK: Moving files

    /// Puts a SQL database that lived elsewhere (`old`) in its place, when there's none yet: the
    /// file is renamed, not copied. Throws when another process has it open, rather than leave
    /// its latest changes behind.
    public func relocate(_ spec: DatabaseSpec, of owner: String, from old: URL) throws {
        try Self.check(owner, spec.name)
        let url = url(spec, of: owner)
        guard Self.exists(old), !Self.exists(url) else { return }
        // Leaving WAL mode folds the write-ahead log into the file, and SQLite only allows it when
        // nobody else has the file open.
        do {
            try SQLDatabase(url: old).execute("PRAGMA busy_timeout = 500; PRAGMA journal_mode = DELETE")
        } catch let error as SQLError where error.code == Int(SQLITE_BUSY) || error.code == Int(SQLITE_LOCKED) {
            throw DatabaseError.invalid("\(old.lastPathComponent) is in use by another copy of Dash. Quit it, then restart Dash.")
        }
        try FileManager.default.createDirectory(at: folder(of: owner), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.moveItem(at: old, to: url)
        Self.remove(old)
    }

    // MARK: Moving out of a shared store

    /// Gives a new owned database the rows its models had in a store shared by every extension
    /// (Dash's, before DashKit 2.8), read from the first of `sources` that holds any. The
    /// source isn't changed. The rows are counted on both sides; when they differ, nothing is
    /// kept and it throws. nil when there's nothing to move.
    @discardableResult
    public func adopt(_ spec: DatabaseSpec, of owner: String, from sources: [URL]) throws -> [String: Int]? {
        try Self.check(owner, spec.name)
        let url = url(spec, of: owner)
        guard spec.kind == .owned, !spec.isSQL, !Self.exists(url), !Self.exists(pendingRestore(spec, of: owner)) else { return nil }
        let entities = DatabaseSpec.entities(spec.models)
        guard let (shared, source) = try Self.source(of: entities, in: sources) else { return nil }
        let expected = source.mapValues(\.rows)

        let work = folder(of: owner).appending(path: ".adopting-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        // The whole store is copied, then opened with this extension's models only: SwiftData
        // drops every other table and keeps these rows as they are, with their links.
        let clone = work.appending(path: "clone.store")
        try shared.copy(to: clone)
        try autoreleasepool {
            let schema = Schema(spec.models)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(spec.name, schema: schema, url: clone))
            let context = ModelContext(container)
            for model in spec.models {
                let entity = Schema.entityName(for: model), found = Self.count(model, in: context)
                guard found == expected[entity] else {
                    throw DatabaseError.invalid("Moving \(entity): \(found ?? 0) of \(expected[entity] ?? 0) rows arrived. Nothing was changed.")
                }
            }
        }
        // Written again from its live rows, so nothing of the other tables is left in free pages.
        let clean = work.appending(path: "clean.store")
        try SQLDatabase(url: clone).run("VACUUM INTO ?", clean.path(percentEncoded: false))
        guard try Self.counts(entities, in: SQLDatabase(url: clean, readOnly: true)) == expected else {
            throw DatabaseError.invalid("Moving \(owner)'s rows: the copy doesn't match. Nothing was changed.")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: clean.path(percentEncoded: false))
        try FileManager.default.moveItem(at: clean, to: url)
        update(spec.name, of: owner) {
            $0.version = 0
            $0.opened = nil
            $0.adopted = source
        }
        DashLog.notice("Moved \(expected.values.reduce(0, +)) rows of \(owner) into its own database", category: "database")
        return expected
    }

    /// The first store with rows of these models. A store that has their tables, empty because
    /// the user deleted the rows, ends the search: older copies must not bring them back. Tables
    /// that never held a row (made again after they were lost) don't.
    private static func source(of entities: [String], in stores: [URL]) throws -> (SQLDatabase, [String: Fingerprint])? {
        for url in stores where !Set(storedEntities(url)).isDisjoint(with: entities) {
            let store = try SQLDatabase(url: url, readOnly: true), found = try fingerprints(entities, in: store)
            if found.values.contains(where: { $0.rows > 0 }) { return (store, found) }
            if found.values.contains(where: { $0.lastKey > 0 }) { return nil }
        }
        return nil
    }

    /// Whether `shared` can drop its tables of these models: they're empty, or their rows were
    /// moved, haven't changed since, and the new database has opened.
    public func hasSettled(_ spec: DatabaseSpec, of owner: String, from shared: URL) -> Bool {
        guard let database = try? SQLDatabase(url: shared, readOnly: true),
              let now = try? Self.fingerprints(DatabaseSpec.entities(spec.models), in: database) else { return false }
        if now.values.allSatisfy({ $0.rows == 0 }) { return true }
        guard let record = record(spec.name, of: owner), record.opened != nil, Self.exists(url(spec, of: owner)) else { return false }
        return now == record.adopted
    }

    /// What a store holds of one model, cheap to compare: any row added, deleted or edited
    /// changes it (Core Data counts each row's edits in Z_OPT).
    struct Fingerprint: Codable, Sendable, Hashable {
        var rows = 0
        var edits = 0
        var keys = 0
        /// The last key given to a row, deleted ones included.
        var lastKey = 0
    }

    /// Core Data's table for an entity is "Z" and its name in capitals.
    private static func fingerprints(_ entities: [String], in database: SQLDatabase) throws -> [String: Fingerprint] {
        let tables = Set(try database.tables())
        return try Dictionary(uniqueKeysWithValues: entities.map { entity in
            let table = "Z" + entity.uppercased()
            guard tables.contains(table), let row = try database.row("SELECT COUNT(*) AS n, TOTAL(Z_OPT) AS edits, TOTAL(Z_PK) AS keys FROM \(SQLDatabase.quoted(table))")
            else { return (entity, Fingerprint()) }
            let last = try database.row("SELECT Z_MAX FROM Z_PRIMARYKEY WHERE Z_NAME = ?", entity)?.int("Z_MAX") ?? 0
            return (entity, Fingerprint(rows: row.int("n") ?? 0, edits: row.int("edits") ?? 0, keys: row.int("keys") ?? 0, lastKey: last))
        })
    }

    static func counts(_ entities: [String], in database: SQLDatabase) throws -> [String: Int] {
        try fingerprints(entities, in: database).mapValues(\.rows)
    }

    // MARK: SwiftData files

    /// The models a SwiftData file has tables for.
    public static func storedEntities(_ url: URL) -> [String] {
        guard exists(url), let metadata = try? metadata(url) else { return [] }
        return ((metadata[NSStoreModelVersionHashesKey] as? [String: Any])?.keys).map { $0.sorted() } ?? []
    }

    private static func metadata(_ url: URL) throws -> [String: Any] {
        try NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: url)
    }

    /// Whether a file's tables are exactly these models' (opening it changes nothing).
    public static func matches(_ models: [any PersistentModel.Type], _ url: URL) throws -> Bool {
        let metadata = try metadata(url)
        return NSManagedObjectModel.makeManagedObjectModel(for: models)?.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) ?? false
    }

    static func count<Model: PersistentModel>(_ type: Model.Type, in context: ModelContext) -> Int? {
        try? context.fetchCount(FetchDescriptor<Model>())
    }

    // MARK: What Dash knows about them

    /// What `databases.json` keeps of one database.
    struct Record: Codable, Sendable {
        /// The declared version it was last opened with (SQL files carry their own too).
        var version = 0
        /// When it last opened well.
        var opened: Date?
        /// The copy made before a change that hasn't succeeded yet.
        var changing: String?
        /// The rows it was given from a shared store, by model.
        var adopted: [String: Fingerprint]?
        /// The version each of its copies was made at, by file name.
        var copies: [String: Int]?
        /// The version of the copy waiting to take its place.
        var restoring: Int?
    }

    private static let recordsLock = NSLock()

    private func recordsURL(of owner: String) -> URL { folder(of: owner).appending(path: "databases.json") }

    private func records(of owner: String) -> [String: Record] {
        (try? Data(contentsOf: recordsURL(of: owner))).flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
    }

    func record(_ name: String, of owner: String) -> Record? {
        Self.recordsLock.withLock { records(of: owner)[name] }
    }

    private func update(_ name: String, of owner: String, _ change: (inout Record) -> Void) {
        Self.recordsLock.withLock {
            var all = records(of: owner)
            change(&all[name, default: Record()])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                try encoder.encode(all).write(to: recordsURL(of: owner), options: .atomic)
            } catch {
                DashLog.error("Couldn't note \(owner)/\(name): \(error.localizedDescription)", category: "database")
            }
        }
    }

    // MARK: Files

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    static func remove(_ url: URL) { SQLDatabase.removeFiles(at: url) }

    /// Deletes a database file for good, with what SQLite keeps beside it. For copies of data
    /// that lives elsewhere.
    public static func delete(_ url: URL) { remove(url) }
}

extension DatabaseSpec {
    var isSQL: Bool { if case .sql = engine { true } else { false } }
}
