import Foundation
import SQLite3

/// Whole copies of a database: backups, exports, restores.
extension SQLDatabase {
    /// Writes a complete copy to `destination` (one file, readable by the user only), even while
    /// the database is in use. The copy appears whole or not at all.
    public func copy(to destination: URL) throws {
        let folder = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString)")
        defer { Self.removeFiles(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw SQLError(code: Int(SQLITE_CANTOPEN), message: "Couldn't write in \(folder.lastPathComponent)")
        }
        try {
            let copy = try SQLDatabase(url: temporary)
            try withConnection { source in try copy.withConnection { try Self.transfer(from: source, to: $0) } }
            // A single file, without a write-ahead log beside it.
            try copy.execute("PRAGMA journal_mode = DELETE")
        }()
        guard rename(temporary.path(percentEncoded: false), destination.path(percentEncoded: false)) == 0 else {
            throw SQLError(code: Int(errno), message: "Couldn't save \(destination.lastPathComponent)")
        }
    }

    /// Replaces everything in this database with what `other` holds, at once.
    @_spi(DashHost)
    public func replaceContents(with other: SQLDatabase) throws {
        try other.withConnection { source in try withConnection { try Self.transfer(from: source, to: $0) } }
    }

    private static func transfer(from source: OpaquePointer?, to destination: OpaquePointer?) throws {
        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
            throw SQLError(code: Int(sqlite3_errcode(destination)), message: String(cString: sqlite3_errmsg(destination)))
        }
        var status = sqlite3_backup_step(backup, -1)
        // Another connection is writing: wait for it, as a statement would.
        var waits = 0
        while status == SQLITE_BUSY || status == SQLITE_LOCKED, waits < 100 {
            sqlite3_sleep(50)
            waits += 1
            status = sqlite3_backup_step(backup, -1)
        }
        let finished = sqlite3_backup_finish(backup)
        guard status == SQLITE_DONE, finished == SQLITE_OK else {
            throw SQLError(code: Int(status), message: "Copying the database failed: \(String(cString: sqlite3_errstr(status)))")
        }
    }

    /// Deletes a database file and what SQLite keeps beside it.
    static func removeFiles(at url: URL) {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(at: URL(filePath: url.path(percentEncoded: false) + suffix))
        }
    }
}
