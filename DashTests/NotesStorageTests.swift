@_spi(DashHost) import DashKit
import DashKitTesting
import Foundation
import Testing
@testable import Dash

/// Notes owns its database: declared to Dash, opened at start (again after a restore), and a
/// file that can't be opened is said plainly instead of starting empty.
@MainActor
struct NotesStorageTests {
    private func notes() -> NotesExtension {
        NotesExtension(defaults: UserDefaults(suiteName: "notes-storage-\(UUID())")!,
                       vault: FileManager.default.temporaryDirectory.appending(path: "dash-notes-storage-\(UUID().uuidString)", directoryHint: .isDirectory))
    }

    @Test func notesDeclaresOneOwnedDatabaseItSharesWithNoOne() throws {
        let notes = notes()
        let spec = try #require(notes.databases.first)
        #expect(notes.databases.count == 1)
        #expect(spec.name == "notes" && spec.kind == .owned && spec.exports.isEmpty && !spec.summary.isEmpty)
        #expect(spec.version == NotesDatabase.schemaVersion)
    }

    @Test func itOpensAtStartAndTheSameOneAfterARestore() throws {
        let notes = notes()
        let host = try TestHost([notes])
        notes.start(host: host)
        let database = try #require(notes.database)
        #expect(try database.sql.version == NotesDatabase.schemaVersion && notes.databaseError == nil)
        try database.insert(title: "Kept")
        // After a restore or an erase, Dash stops and starts Notes on the same database.
        notes.stop()
        notes.start(host: host)
        #expect(notes.database?.sql === database.sql)
        #expect(try notes.database?.children(of: nil).map(\.title) == ["Kept"])
    }

    @Test func aDatabaseThatCantBeOpenedIsSaid() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-damaged-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let notes = notes()
        let spec = try #require(notes.databases.first)
        let file = DatabaseFiles(root: folder).url(spec, of: notes.id)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(String(repeating: "damaged ", count: 200).utf8).write(to: file)
        let host = try TestHost([notes])
        host.databaseFolder = folder
        notes.start(host: host)
        #expect(notes.database == nil)
        #expect(notes.databaseError?.contains("damaged") == true)
    }
}
