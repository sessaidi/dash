import Foundation
import Testing
@testable import Dash

/// Notes written back out as a folder of Markdown in the old vault's layout: every note, its
/// folder, the order and the views, so the folder imports again as the same notes.
@MainActor
struct NotesMarkdownExporterTests {
    private func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "dash-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    @Test func anExportImportsAgainAsTheSameNotes() throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let export = temporary("export")
        defer { [vault, export].forEach { try? FileManager.default.removeItem(at: $0) } }
        let db = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: vault, database: db).run()

        let report = try NotesMarkdownExporter(database: db).export(to: export)
        #expect(report.notes == 9 && report.folders == 3 && report.views == 2)
        // The same files, with their dates.
        for path in ["Inbox.md", "Roadmap.md", "Roadmap/Q1.md", "Roadmap/Q1/Kickoff.md", "Meetings/Standup.md", "Meetings/Archive/Old.md", "Guides/Inbox.md"] {
            #expect(try Data(contentsOf: export.appending(path: path)) == Data(contentsOf: vault.appending(path: path)), "\(path)")
        }
        let date = try export.appending(path: "Inbox.md").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        #expect(abs((date ?? .distantPast).timeIntervalSince(NotesVaultImporterTests.edited)) < 1)

        let again = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: export, database: again).run()
        func shape(_ db: NotesDatabase, _ parent: NoteID? = nil) throws -> [String] {
            try db.children(of: parent).flatMap { node in
                ["\(node.kind.rawValue):\(node.title):\(node.body)"] + (try shape(db, node.id))
            }
        }
        #expect(try shape(again) == shape(db))
        #expect(try again.views().count == 2)
    }

    @Test func itWritesOnlyIntoANewOrEmptyFolder() throws {
        let export = temporary("export-used")
        defer { try? FileManager.default.removeItem(at: export) }
        try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
        try "mine\n".write(to: export.appending(path: "Mine.md"), atomically: true, encoding: .utf8)
        let db = try NotesDatabase.inMemory()
        try db.insert(title: "Plan")
        #expect(throws: NotesMarkdownExporter.Failure.notEmpty) { try NotesMarkdownExporter(database: db).export(to: export) }
        #expect(try String(contentsOf: export.appending(path: "Mine.md"), encoding: .utf8) == "mine\n")
    }
}
