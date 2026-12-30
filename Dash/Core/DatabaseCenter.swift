@_spi(DashHost) import DashKit
import Foundation
import Observation
import SwiftData

/// The databases extensions declare (`DashExtension.databases`): opened before they start, handed
/// to their owners to write and to others to read, copied, restored and emptied from Settings.
/// How each is opened and kept safe is `DatabaseFiles`' work.
@MainActor
@Observable
final class DatabaseCenter {
    /// nil: every database lives in memory (tests).
    @ObservationIgnored let files: DatabaseFiles?
    /// Where databases were before they were declared, by "<extension>/<name>": moved at first opening.
    @ObservationIgnored private let formerFiles: [String: URL]
    /// Dash's own store, where a new database's rows may still be. nil in tests without one.
    @ObservationIgnored private let shared: SharedStore?
    /// Why a database isn't open, by "<extension>/<name>". Its file is kept.
    private(set) var failures: [String: String] = [:]
    /// Databases that get a copy put back when Dash restarts.
    private(set) var restoring: Set<String> = []
    /// Bumped by what Settings can change, so its counts refresh.
    private(set) var revision = 0
    @ObservationIgnored private var open: [String: ExtensionDatabase] = [:]
    /// Bumped when a database opens: views drawn before then take its container.
    private var openings = 0
    @ObservationIgnored private var readers: [String: ExtensionDatabase] = [:]
    /// What views query while their database isn't open, by extension (`emptyContainer`).
    @ObservationIgnored private var empties: [String: ModelContainer] = [:]

    /// Where integrations kept their tables before DashKit 2.8 ("<extension>.store"). They're
    /// copies of what was fetched, so once an integration's mirror is open its old file goes.
    @ObservationIgnored private let formerMirrors: URL?

    init(files: DatabaseFiles?, shared: SharedStore? = nil, formerFiles: [String: URL] = [:], formerMirrors: URL? = nil) {
        self.files = files
        self.shared = shared
        self.formerFiles = formerFiles
        self.formerMirrors = formerMirrors
    }

    static func key(_ name: String, _ owner: any DashExtension) -> String { "\(owner.id)/\(name)" }

    // MARK: Opening

    /// Opens every database of these extensions, off the main thread: a large one whose tables
    /// change is copied and rewritten, which takes seconds.
    func openAll(of items: [any DashExtension]) async {
        guard let files else { return }
        for item in items {
            let owner = item.id
            for spec in item.databases where open[Self.key(spec.name, item)] == nil {
                let former = formerFiles[Self.key(spec.name, item)], shared = shared
                let result = await Task.detached(priority: .userInitiated) { Result { try Self.open(spec, of: owner, in: files, former: former, shared: shared) } }.value
                // Asked for meanwhile, so already open.
                if open[Self.key(spec.name, item)] == nil { _ = try? register(result, spec, of: item) }
            }
        }
    }

    /// Opens an extension's databases before it starts while Dash runs: a plugin just loaded, or one
    /// turned on that was off at launch.
    func openNow(_ owner: any DashExtension) {
        for spec in owner.databases { _ = try? database(spec.name, of: owner) }
    }

    func database(_ name: String, of owner: any DashExtension) throws -> ExtensionDatabase {
        let key = Self.key(name, owner)
        if let database = open[key] { return database }
        guard let spec = owner.databases.first(where: { $0.name == name }) else {
            throw ToolError("\(owner.name) declares no database named “\(name)”.")
        }
        // Tried once: what failed at launch fails again until something is done about it (`retry`).
        if let failure = failures[key] { throw ToolError(failure) }
        return try register(Result { try Self.open(spec, of: owner.id, in: files, former: formerFiles[key], shared: shared) }, spec, of: owner)
    }

    private nonisolated static func open(_ spec: DatabaseSpec, of owner: String, in files: DatabaseFiles?, former: URL?, shared: SharedStore?) throws -> OpenedDatabase {
        guard let files else { return try DatabaseFiles.openInMemory(spec, of: owner) }
        if let former { try files.relocate(spec, of: owner, from: former) }
        // When its rows can't be moved it isn't opened: an empty database in their place would
        // hide them, and stop the next launch from trying again.
        if let shared { try files.adopt(spec, of: owner, from: shared.sources) }
        return try files.open(spec, of: owner)
    }

    private func register(_ result: Result<OpenedDatabase, any Error>, _ spec: DatabaseSpec, of owner: any DashExtension) throws -> ExtensionDatabase {
        let key = Self.key(spec.name, owner)
        do {
            let database = ExtensionDatabase(try result.get())
            open[key] = database
            openings += 1
            failures[key] = nil
            restoring.remove(key)
            // A mirror made again replaced the file readers had open.
            readers = readers.filter { !$0.key.hasPrefix(key + "|") }
            if spec.kind == .mirror, let formerMirrors { DatabaseFiles.delete(formerMirrors.appending(path: owner.id + ".store")) }
            return database
        } catch {
            failures[key] = error.localizedDescription
            DashLog.error("\(key) isn't open: \(error.localizedDescription)", category: "database")
            throw error
        }
    }

    /// Another extension's database, read-only. The opened file is kept: features ask often.
    func reading(_ spec: DatabaseSpec, of owner: any DashExtension, models: [any PersistentModel.Type], versions: ClosedRange<Int>) -> ExtensionDatabase? {
        guard let files else { return nil }
        let key = "\(Self.key(spec.name, owner))|\(versions)|" + models.map { "\(ObjectIdentifier($0))" }.joined(separator: ",")
        if let reader = readers[key] { return reader }
        guard let opened = files.openToRead(spec, of: owner.id, models: models, versions: versions) else { return nil }
        let reader = ExtensionDatabase(opened)
        readers[key] = reader
        return reader
    }

    /// The open database with SwiftData models an extension's views query (`@Query`): its first.
    func container(for owner: any DashExtension) -> ModelContainer? {
        _ = openings
        for spec in owner.databases where !spec.models.isEmpty {
            if let container = open[Self.key(spec.name, owner)]?.container { return container }
        }
        return nil
    }

    /// An empty store with the tables an extension's views query, for when its database isn't open
    /// (it's turned off, or the file can't be read). nil when it declares none. `@Query` on a store
    /// without its table closes Dash at that store's next save, so Dash's own can't stand in.
    func emptyContainer(for owner: any DashExtension) -> ModelContainer? {
        guard let spec = owner.databases.first(where: { !$0.models.isEmpty }) else { return nil }
        if let known = empties[owner.id] { return known }
        let made = (try? DatabaseFiles.openInMemory(spec, of: owner.id)).flatMap { ExtensionDatabase($0).container }
        empties[owner.id] = made
        return made
    }

    /// Why an extension's databases aren't all open, nil when they are (or weren't tried).
    func failure(of owner: any DashExtension) -> String? {
        owner.databases.lazy.compactMap { self.failures[Self.key($0.name, owner)] }.first
    }

    // MARK: Settings

    /// What Settings shows of one database.
    struct Status: Identifiable {
        let spec: DatabaseSpec
        let url: URL?
        let bytes: Int
        let tables: [(table: String, rows: Int)]
        let backups: [DatabaseFiles.Backup]
        let failure: String?
        let restoresAtRestart: Bool
        var id: String { spec.name }
        var rows: Int { tables.reduce(0) { $0 + $1.rows } }
    }

    /// `counting` false leaves the tables out: counting a large one takes a moment (`tables`).
    func status(of owner: any DashExtension, counting: Bool = true) -> [Status] {
        _ = revision
        return owner.databases.map { spec in
            let key = Self.key(spec.name, owner), url = files?.url(spec, of: owner.id)
            return Status(spec: spec, url: url, bytes: url.map(Self.size) ?? 0, tables: counting ? open[key]?.counts() ?? [] : [],
                          backups: files?.backups(spec, of: owner.id) ?? [], failure: failures[key], restoresAtRestart: restoring.contains(key))
        }
    }

    /// A database's tables and their rows, counted off the main thread when it's a SQL one.
    func tables(_ spec: DatabaseSpec, of owner: any DashExtension) async -> [(table: String, rows: Int)] {
        guard let database = open[Self.key(spec.name, owner)] else { return [] }
        guard let sql = database.sql else { return database.counts() }
        let counted = try? await sql.perform { sql in try sql.tables().map { ($0, try sql.count($0)) } }
        return (counted ?? []).map { (table: $0.0, rows: $0.1) }
    }

    /// The file and what SQLite keeps beside it.
    private static func size(_ url: URL) -> Int {
        ["", "-wal"].reduce(0) { total, suffix in
            let path = url.path(percentEncoded: false) + suffix
            return total + ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0)
        }
    }

    /// Everything in the databases' folder, copies included.
    var totalBytes: Int {
        _ = revision
        guard let files, let all = FileManager.default.enumerator(at: files.root, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return all.reduce(0) { $0 + ((try? ($1 as? URL)?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func backUp(_ spec: DatabaseSpec, of owner: any DashExtension, reason: String = "manual") async throws {
        guard let files else { return }
        try save(spec, of: owner)
        let id = owner.id
        try await Task.detached { _ = try files.backUp(spec, of: id, reason: reason) }.value
        revision += 1
    }

    /// Writes a complete copy where the user chose.
    func export(_ spec: DatabaseSpec, of owner: any DashExtension, to destination: URL) async throws {
        guard let files else { return }
        try save(spec, of: owner)
        let source = files.url(spec, of: owner.id)
        try await Task.detached { try SQLDatabase(url: source, readOnly: true).copy(to: destination) }.value
    }

    /// Puts a copy back, now when it can be done with the database open, else at the next launch.
    func restore(_ backup: DatabaseFiles.Backup, _ spec: DatabaseSpec, of owner: any DashExtension) async throws {
        guard let files else { return }
        let key = Self.key(spec.name, owner), current = open[key], id = owner.id
        try save(spec, of: owner)
        defer { revision += 1 }
        if try await Task.detached(operation: { try files.restore(backup.url, spec, of: id, current: current) }).value {
            if current == nil { retry(owner) }
        } else {
            restoring.insert(key)
        }
    }

    /// Empties a database. An owned one's content goes to the Trash first.
    func erase(_ spec: DatabaseSpec, of owner: any DashExtension) async throws {
        let current = open[Self.key(spec.name, owner)], id = owner.id, files = files ?? DatabaseFiles()
        // In memory and not open: there's nothing.
        guard current != nil || self.files != nil else { return }
        try save(spec, of: owner)
        defer { revision += 1 }
        try await Task.detached { try await files.erase(spec, of: id, current: current) }.value
        (owner as? any DatabaseErasing)?.databaseErased(spec.name)
        if current == nil { retry(owner) }
    }

    /// Tries again to open what failed (after a restore, or when the extension is turned on).
    func retry(_ owner: any DashExtension) {
        for spec in owner.databases {
            guard failures.removeValue(forKey: Self.key(spec.name, owner)) != nil else { continue }
            _ = try? database(spec.name, of: owner)
        }
    }

    /// SwiftData keeps recent changes in memory: they belong in the copy.
    private func save(_ spec: DatabaseSpec, of owner: any DashExtension) throws {
        guard let context = open[Self.key(spec.name, owner)]?.container?.mainContext, context.hasChanges else { return }
        try context.save()
    }
}

/// An extension told when the user empties one of its databases (Settings › Erase), so it can
/// tell the empty database that opens next from one that was lost.
@MainActor
protocol DatabaseErasing {
    func databaseErased(_ name: String)
}

/// Copies of a database its extension asks for, beside the ones Dash makes on its own (before its
/// tables change, before a restore): Notes makes one right after its import, then one a day.
protocol DatabaseCopying: Sendable {
    /// Copies the database `name` of the extension `owner` (its id).
    func copyDatabase(_ name: String, of owner: String, reason: String) async throws
    /// When the newest copy was made; nil when there's none.
    func lastDatabaseCopy(_ name: String, of owner: String) async -> Date?
}

extension ExtensionHost: DatabaseCopying {
    func copyDatabase(_ name: String, of owner: String, reason: String) async throws {
        guard let item = extensions.first(where: { $0.id == owner }), let spec = item.databases.first(where: { $0.name == name }) else { return }
        try await databases.backUp(spec, of: item, reason: reason)
    }

    func lastDatabaseCopy(_ name: String, of owner: String) async -> Date? {
        guard let item = extensions.first(where: { $0.id == owner }) else { return nil }
        return databases.status(of: item, counting: false).first { $0.spec.name == name }?.backups.map(\.date).max()
    }
}
