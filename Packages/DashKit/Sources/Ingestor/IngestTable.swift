import DashKit
import Foundation
import SwiftData

/// A row of an integration's own table (`IngestTable`): a SwiftData model with typed fields its
/// widgets query (`@Query`, predicates, sorting), filled from the answers Ingestor stored.
///
///     @Model final class AcmeIssue: IngestRow {
///         var rowKey = ""
///         var item = ""
///         var syncedAt = Date.distantPast
///         var key = ""
///         var status = ""
///         init() {}
///         func update(from item: JSONValue) {
///             key = item["key"]?.string ?? ""
///             status = item["status"]?.string ?? ""
///         }
///     }
public protocol IngestRow: PersistentModel {
    /// Unique in the table: the stamped input values and the item's id ("acme/billing-api#7").
    var rowKey: String { get set }
    /// The item as stored, in JSON: unchanged items aren't written again, and fields the model
    /// doesn't map stay readable.
    var item: String { get set }
    /// When Dash fetched it.
    var syncedAt: Date { get set }
    init()
    /// Sets the typed fields from the item (which carries the stamped input fields), unless the
    /// table maps them (`IngestTable(…, map:)`).
    func update(from item: JSONValue)
}

extension IngestRow {
    public func update(from item: JSONValue) {}
}

/// One of an integration's tables: which resources fill it and how their items are told apart.
/// The table mirrors the cache: every item of those resources in the ingestor's scope, the
/// newest copy of each, and nothing else. It can be dropped and rebuilt at any time.
@MainActor
public struct IngestTable {
    public let name: String
    let kinds: Set<String>
    let sync: @MainActor (Ingestor, ModelContext) throws -> Void

    /// `stamp`: input fields copied onto each item and into its key (e.g. "repo"); `id`: the
    /// item's id within them (e.g. its number); `map`: sets a row's fields from an item (nil: the
    /// row's own `update(from:)`). `items`: where the list is in answers that nest it (a board's
    /// "issues"); answers without it are read as usual (the answer itself, its `items`, or the
    /// answer as one item). `inherit`: fields of the answer copied onto each item (the board's
    /// "board").
    public init<Row: IngestRow>(_ row: Row.Type, from resources: [IngestResource], stamp: [String] = [],
                                items: String? = nil, inherit: [String] = [],
                                id: @escaping (JSONValue) -> String, map: ((Row, JSONValue) -> Void)? = nil) {
        let update = map ?? { row, item in row.update(from: item) }
        name = String(describing: row)
        kinds = Set(resources.map(\.kind))
        sync = { ingestor, context in
            let wanted = ingestor.keyedRows(resources, stamp: stamp, items: items, inherit: inherit, id: id)
            var existing: [String: Row] = [:]
            for row in try context.fetch(FetchDescriptor<Row>()) {
                if existing[row.rowKey] == nil { existing[row.rowKey] = row } else { context.delete(row) }
            }
            for (key, item, syncedAt, _) in wanted {
                let json = item.jsonString()
                if let row = existing.removeValue(forKey: key) {
                    if row.item != json {
                        row.item = json
                        update(row, item)
                    }
                    if row.syncedAt != syncedAt { row.syncedAt = syncedAt }
                } else {
                    let row = Row()
                    row.rowKey = key
                    row.item = json
                    row.syncedAt = syncedAt
                    update(row, item)
                    context.insert(row)
                }
            }
            // An answer too big to read keeps the rows it had until a readable copy replaces it.
            let kept = ingestor.cutShortPrefixes(resources, stamp: stamp).map { $0 + "#" }
            for (key, row) in existing where !kept.contains(where: { key.hasPrefix($0) }) { context.delete(row) }
            if context.hasChanges { try context.save() }
        }
    }

    /// `id` is a path in the item ("number", "key", "metadata.uid").
    public init<Row: IngestRow>(_ row: Row.Type, from resources: [IngestResource], stamp: [String] = [],
                                items: String? = nil, inherit: [String] = [], id: String,
                                map: ((Row, JSONValue) -> Void)? = nil) {
        self.init(row, from: resources, stamp: stamp, items: items, inherit: inherit, id: { IngestRoute.text($0.at(id)) ?? "" }, map: map)
    }
}

/// Typed values out of an item, for table mappers: `row.number = item.int("number")`.
extension JSONValue {
    public func string(_ path: String) -> String { at(path)?.string ?? "" }
    public func int(_ path: String) -> Int { at(path)?.int ?? 0 }
    public func bool(_ path: String) -> Bool { at(path)?.bool ?? false }
    public func date(_ path: String) -> Date? { at(path).flatMap { DashDate.parse($0) } }
    public func strings(_ path: String) -> [String] { at(path)?.array?.compactMap(\.string) ?? [] }
}

/// The database an integration's ingestor fills. Since DashKit 2.8 it's one the integration
/// declares as a mirror, which Dash opens:
///
///     var databases: [DatabaseSpec] { [.mirror(version: AcmeSchema.version, models: AcmeSchema.models, shared: true)] }
///     // start(host:): database = IngestDatabase(try host.database("mirror", of: self))
///
/// When it can't be opened (a model changed in a way SwiftData can't migrate, a damaged file)
/// it's made again empty; `isNew` says the tables need rebuilding from the cache
/// (`Ingestor.syncTables()` does it).
@MainActor
public final class IngestDatabase {
    public let name: String
    public let container: ModelContainer
    public private(set) var isNew: Bool
    /// Opened with `reading`: another integration's database, never written.
    public let isReadOnly: Bool
    /// Why the old file was replaced, when it was.
    public private(set) var replacedBecause: String?

    public var context: ModelContext { container.mainContext }

    /// Where its file is; nil in memory.
    public let url: URL?

    /// A database Dash opened: the integration's own mirror, or another's that `host.reading`
    /// gave a feature. It has to be one declared with SwiftData models.
    public init(_ database: ExtensionDatabase) {
        guard let container = database.container else { preconditionFailure("\(database.owner)/\(database.name) has no SwiftData models.") }
        name = database.name
        self.container = container
        url = database.url
        isNew = database.isNew
        isReadOnly = database.isReadOnly
        replacedBecause = database.replacedBecause
    }

    /// What an integration puts in its `exports` under "database", for features built before
    /// DashKit 2.8 (`reading(name:models:folder:)`); later ones ask `host.reading`. nil in memory.
    public func export(version: Int) -> JSONValue? {
        guard let url else { return nil }
        return ["name": .string(name), "folder": .string(url.deletingLastPathComponent().path(percentEncoded: false)), "schema": .number(Double(version))]
    }

    /// ~/Library/Application Support/Dash/Ingest: where these files were before DashKit 2.8.
    public static var folder: URL { URL.applicationSupportDirectory.appending(path: "Dash/Ingest") }

    /// Opens a file of its own, without Dash's help. Declare the database instead (see above).
    public init(name: String, models: [any PersistentModel.Type], folder: URL? = nil, inMemory: Bool = false) throws {
        self.name = name
        self.url = inMemory ? nil : (folder ?? Self.folder).appending(path: name + ".store")
        isReadOnly = false
        let schema = Schema(models)
        if inMemory {
            container = try ModelContainer(for: schema, configurations: ModelConfiguration(name, schema: schema, isStoredInMemoryOnly: true))
            isNew = true
            return
        }
        let folder = folder ?? Self.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name + ".store")
        let existed = FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        let configuration = ModelConfiguration(name, schema: schema, url: url)
        do {
            container = try ModelContainer(for: schema, configurations: configuration)
            isNew = !existed
        } catch {
            replacedBecause = error.localizedDescription
            Self.deleteFiles(at: url)
            container = try ModelContainer(for: schema, configurations: configuration)
            isNew = true
        }
    }

    private init(name: String, url: URL, readOnly container: ModelContainer) {
        self.name = name
        self.url = url
        self.container = container
        isNew = false
        isReadOnly = true
    }

    /// Opens an integration's database to read it: a feature reading the integration it depends
    /// on, with the same row models (compiled from the integration's schema file). The file is
    /// never changed; nil when it doesn't exist or doesn't match `models` (the integration has
    /// another schema version), and the feature reads through the integration's readers instead.
    public static func reading(name: String, models: [any PersistentModel.Type], folder: URL? = nil) -> IngestDatabase? {
        let url = (folder ?? Self.folder).appending(path: name + ".store")
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        let schema = Schema(models)
        guard let container = try? ModelContainer(for: schema, configurations: ModelConfiguration(name, schema: schema, url: url, allowsSave: false))
        else { return nil }
        container.mainContext.autosaveEnabled = false
        return IngestDatabase(name: name, url: url, readOnly: container)
    }

    /// How many rows the table of `Row` has.
    public func count<Row: PersistentModel>(_ type: Row.Type) -> Int {
        (try? context.fetchCount(FetchDescriptor<Row>())) ?? 0
    }

    /// The store and its SQLite side files.
    static func deleteFiles(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix))
        }
    }
}

extension Ingestor {
    /// Rebuilds every table from the cache (at start, or after the database was made again).
    public func syncTables() throws {
        guard let database else { return }
        for table in tables { try table.sync(self, database.context) }
    }

    /// Updates the tables filled by `kind`.
    func syncTables(for kind: String) throws {
        guard let database else { return }
        for table in tables where table.kinds.contains(kind) { try table.sync(self, database.context) }
    }
}
