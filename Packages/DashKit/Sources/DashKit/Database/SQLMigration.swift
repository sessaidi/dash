import Foundation
import SQLite3

/// One step of a SQL database's schema, numbered from 1. Dash runs the ones a database hasn't
/// had, in order, each in its own transaction; the first creates the tables. A step that has
/// shipped is never edited: add another.
///
///     [SQLMigration(1, "CREATE TABLE notes(id TEXT PRIMARY KEY, title TEXT NOT NULL)"),
///      SQLMigration(2, "ALTER TABLE notes ADD COLUMN folder TEXT NOT NULL DEFAULT ''")]
public struct SQLMigration: Sendable {
    public let version: Int
    let apply: @Sendable (SQLDatabase) throws -> Void

    /// A step written in SQL (any number of statements).
    public init(_ version: Int, _ sql: String) {
        self.version = version
        apply = { try $0.execute(sql) }
    }

    /// A step that needs code, such as filling a new column from old ones.
    public init(_ version: Int, _ apply: @escaping @Sendable (SQLDatabase) throws -> Void) {
        self.version = version
        self.apply = apply
    }
}

/// Why Dash didn't open a database. Its file is left as it was.
public enum DatabaseError: LocalizedError, Sendable, Equatable {
    /// Written by a newer version of the extension than this one.
    case newer(stored: Int, supported: Int)
    /// A step of the schema failed and was undone.
    case migration(version: Int, String)
    /// SQLite finds the file damaged, so it wasn't copied: older copies may be the good ones.
    case damaged
    /// A name with characters a file name can't have, migrations out of order…
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .newer(let stored, let supported):
            "This database is at version \(stored), made by a newer version of the extension, which knows up to \(supported). Update the extension."
        case .migration(let version, let reason): "Updating the database to version \(version) failed: \(reason)"
        case .damaged: "The database is damaged, so no copy was made and the older ones were kept. Restore one of them."
        case .invalid(let reason): reason
        }
    }
}

extension SQLDatabase {
    /// The last migration it had (0: none yet).
    public var version: Int {
        get throws {
            guard case .integer(let version) = try value("PRAGMA user_version") else { return 0 }
            return Int(version)
        }
    }

    /// Runs the migrations it hasn't had. A failing one is undone and stops there, leaving the
    /// database at the version before it.
    @_spi(DashHost)
    public func migrate(_ migrations: [SQLMigration]) throws {
        guard migrations.allSatisfy({ $0.version > 0 }), zip(migrations, migrations.dropFirst()).allSatisfy({ $0.version < $1.version }) else {
            throw DatabaseError.invalid("Migrations are numbered from 1, each higher than the one before.")
        }
        let stored = try version, latest = migrations.last?.version ?? 0
        guard stored <= latest else { throw DatabaseError.newer(stored: stored, supported: latest) }
        guard stored < latest else { return }
        // Off while tables are rebuilt (SQLite ignores this inside a transaction), checked instead
        // before each step is kept.
        try execute("PRAGMA foreign_keys = OFF")
        defer { try? execute("PRAGMA foreign_keys = ON") }
        for migration in migrations where migration.version > stored {
            do {
                try transaction {
                    try migration.apply(self)
                    if let broken = try row("PRAGMA foreign_key_check") {
                        throw SQLError(code: Int(SQLITE_CONSTRAINT), message: "\(broken.string("table") ?? "A table") refers to rows that don't exist")
                    }
                    try execute("PRAGMA user_version = \(migration.version)")
                }
            } catch {
                throw DatabaseError.migration(version: migration.version, error.localizedDescription)
            }
        }
    }
}
