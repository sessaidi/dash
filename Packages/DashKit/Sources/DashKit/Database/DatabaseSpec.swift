import Foundation
import SwiftData

/// A database an extension owns (DashKit 2.8). Declare it in `DashExtension.databases`; Dash
/// creates it, updates its tables, backs it up and shows it in Settings, and the extension reads
/// and writes it freely through `host.database(of: self)`. Nobody else can write it.
///
///     var databases: [DatabaseSpec] {
///         [.owned(models: [StandupDay.self]),
///          .mirror(version: 2, models: AcmeSchema.models, shared: true)]
///     }
public struct DatabaseSpec: Sendable {
    /// What losing the database would mean.
    public enum Kind: String, Sendable, Codable {
        /// The only copy of its data (what the user wrote, recorded or decided). Backed up before
        /// its tables change, and never deleted or replaced by Dash on its own.
        case owned
        /// A copy of data that lives elsewhere, filled by an `Ingestor`. When it can't be opened
        /// it's made again, empty, and filled from what was fetched.
        case mirror
    }

    enum Engine: Sendable {
        case swiftData(models: [any PersistentModel.Type], plan: (any SchemaMigrationPlan.Type)?)
        case sql([SQLMigration])
    }

    /// Unique in the extension; the file's name.
    public let name: String
    public let kind: Kind
    /// The version of its tables: readers say which ones they understand. For SQL, the last migration's.
    public let version: Int
    /// The tables other extensions may read (`host.reading`); empty: private.
    public let exports: [String]
    /// What it holds, in a few words, for Settings.
    public let summary: String
    /// How many copies of it Dash keeps (3 unless `keeping(copies:)` says otherwise).
    public private(set) var copies = 3
    let engine: Engine

    /// The only copy of the extension's data, as SwiftData models. Adding a model or an optional
    /// or defaulted property needs no plan; other changes need `plan`. `shared` lets other
    /// extensions read it (whole: keep private models in a second database).
    public static func owned(_ name: String = "main", version: Int = 1, models: [any PersistentModel.Type],
                             plan: (any SchemaMigrationPlan.Type)? = nil, shared: Bool = false, summary: String = "") -> DatabaseSpec {
        DatabaseSpec(name: name, kind: .owned, version: version, exports: shared ? entities(models) : [], summary: summary,
                     engine: .swiftData(models: models, plan: plan))
    }

    /// The only copy of the extension's data, as SQL tables: for large, searched or bulk-written data.
    public static func owned(_ name: String = "main", migrations: [SQLMigration], exports: [String] = [], summary: String = "") -> DatabaseSpec {
        DatabaseSpec(name: name, kind: .owned, version: migrations.last?.version ?? 0, exports: exports, summary: summary, engine: .sql(migrations))
    }

    /// A copy of a service's data, as SwiftData models an `Ingestor` fills.
    public static func mirror(_ name: String = "mirror", version: Int = 1, models: [any PersistentModel.Type], shared: Bool = false,
                              summary: String = "") -> DatabaseSpec {
        DatabaseSpec(name: name, kind: .mirror, version: version, exports: shared ? entities(models) : [], summary: summary,
                     engine: .swiftData(models: models, plan: nil))
    }

    /// A copy of data that lives elsewhere, as SQL tables.
    public static func mirror(_ name: String = "mirror", migrations: [SQLMigration], exports: [String] = [], summary: String = "") -> DatabaseSpec {
        DatabaseSpec(name: name, kind: .mirror, version: migrations.last?.version ?? 0, exports: exports, summary: summary, engine: .sql(migrations))
    }

    /// The same database with another number of copies kept: fewer for a very large one.
    public func keeping(copies: Int) -> DatabaseSpec {
        var spec = self
        spec.copies = max(copies, 1)
        return spec
    }

    /// Its SwiftData models; empty for a SQL database.
    public var models: [any PersistentModel.Type] {
        if case .swiftData(let models, _) = engine { models } else { [] }
    }

    static func entities(_ models: [any PersistentModel.Type]) -> [String] { models.map { Schema.entityName(for: $0) } }
}

/// One of an extension's databases, open. The owner's can be written; one opened with
/// `host.reading` can't.
@MainActor
public final class ExtensionDatabase {
    public let name: String
    public let kind: DatabaseSpec.Kind
    /// The extension it belongs to.
    public let owner: String
    /// nil: in memory (tests).
    public let url: URL?
    public let isReadOnly: Bool
    /// Made just now, empty: a mirror needs filling (`Ingestor.syncTables()` does it).
    public let isNew: Bool
    /// Why a mirror's old file was replaced, when it was.
    public let replacedBecause: String?
    /// A SwiftData database's container: give it to views that use `@Query` (`.modelContainer`).
    public let container: ModelContainer?
    /// A SQL database.
    public let sql: SQLDatabase?
    private let models: [any PersistentModel.Type]

    @_spi(DashHost)
    public init(_ opened: OpenedDatabase) {
        name = opened.name
        kind = opened.kind
        owner = opened.owner
        url = opened.url
        isReadOnly = opened.isReadOnly
        isNew = opened.isNew
        replacedBecause = opened.replacedBecause
        container = opened.container
        sql = opened.sql
        models = opened.models
        if isReadOnly { container?.mainContext.autosaveEnabled = false }
    }

    /// The SwiftData context to read and write with. Only for a database declared with models.
    public var context: ModelContext {
        guard let container else { preconditionFailure("\(owner)/\(name) is a SQL database: use `sql`.") }
        return container.mainContext
    }

    /// How many rows each of its tables has.
    public func counts() -> [(table: String, rows: Int)] {
        if let container {
            return models.map { (Schema.entityName(for: $0), DatabaseFiles.count($0, in: container.mainContext) ?? 0) }
        }
        guard let sql, let tables = try? sql.tables() else { return [] }
        return tables.map { ($0, (try? sql.count($0)) ?? 0) }
    }
}
