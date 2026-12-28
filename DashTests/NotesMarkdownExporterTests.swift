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

    @Test func namesThatCollideOrEscapeAreMadeSafeAndNothingIsLost() throws {
        let outside = temporary("export-parent")
        let export = outside.appending(path: "Export", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "not to be touched\n".write(to: outside.appending(path: "Inside.md"), atomically: true, encoding: .utf8)
        let db = try NotesDatabase.inMemory()
        let titles = ["What?", "What-", "École", "école", "Caf\u{E9}", "Cafe\u{301}", ".env notes", String(repeating: "Long title ", count: 30)]
        for title in titles { try db.insert(title: title, body: "\(title)\n", uniquing: false) }
        let dots = try db.insert(.folder, title: "..")
        try db.insert(title: "Inside", in: dots.id, body: "inside\n")

        let report = try NotesMarkdownExporter(database: db).export(to: export)
        #expect(report.notes == titles.count + 1)
        #expect(try String(contentsOf: outside.appending(path: "Inside.md"), encoding: .utf8) == "not to be touched\n")
        var files: [String] = []
        let walk = FileManager.default.enumerator(at: export, includingPropertiesForKeys: nil)
        while let url = walk?.nextObject() as? URL {
            // Relative to the export (/var is /private/var: both resolved).
            if url.pathExtension == "md" { files.append(url.resolvingSymlinksInPath().path.replacingOccurrences(of: export.resolvingSymlinksInPath().path + "/", with: "")) }
        }
        #expect(files.count == titles.count + 1)
        #expect(Set(files.map { $0.precomposedStringWithCanonicalMapping.lowercased() }).count == files.count)
        #expect(!files.contains { $0.split(separator: "/").contains { $0.hasPrefix(".") } })
        #expect(files.allSatisfy { ($0.split(separator: "/").last?.utf8.count ?? 0) <= 255 })

        // It imports again with every note's text.
        let again = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: export, database: again).run()
        let bodies = try again.allRecords().filter { $0.kind == .note }.map(\.body).sorted()
        #expect(bodies == (titles.map { "\($0)\n" } + ["inside\n"]).sorted())
    }

    @Test func theViewsOfAnAccentedFolderComeBack() throws {
        let export = temporary("export-accents")
        defer { try? FileManager.default.removeItem(at: export) }
        let db = try NotesDatabase.inMemory()
        // Accented folders, either Unicode form, each with its saved views.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        for name in ["\u{C9}cole", "Cafe\u{301}"] {
            let folder = try db.insert(.folder, title: name)
            try db.insert(title: "Inside", in: folder.id, body: "in \(name)\n")
            var file = NoteCollectionFile(collection: .folder(name))
            file.current = .board
            try db.setView(String(decoding: try encoder.encode(file), as: UTF8.self), for: NotesDatabase.collectionID(folder.id))
        }
        #expect(try NotesMarkdownExporter(database: db).export(to: export).views == 2)
        let again = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: export, database: again).run()
        #expect(try again.views().count == 2)
        for (key, json) in try again.views() {
            #expect(try JSONDecoder().decode(NoteCollectionFile.self, from: Data(json.utf8)).current == .board, "\(key)")
        }
    }

    @Test func joinedEmojiAndLongNamesComeBackAsTheyWere() throws {
        let export = temporary("export-names")
        defer { try? FileManager.default.removeItem(at: export) }
        let db = try NotesDatabase.inMemory()
        let titles = ["\u{1F469}\u{200D}\u{1F4BB} Work", "Flag \u{1F3F3}\u{FE0F}\u{200D}\u{1F308}", String(repeating: "Long title ", count: 22) + "end"]
        for title in titles { try db.insert(title: title, body: "\(title)\n") }
        try NotesMarkdownExporter(database: db).export(to: export)
        let again = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: export, database: again).run()
        #expect(try again.children(of: nil).map(\.title).sorted() == titles.sorted())
    }

    @Test func namesTheFileSystemTakesForTheSameAreKeptApart() throws {
        let export = temporary("export-alike")
        defer { try? FileManager.default.removeItem(at: export) }
        let db = try NotesDatabase.inMemory()
        // A note named like a file, with sub-notes (its folder ends in ".md"); a note and another
        // named like its file; names macOS takes for the same (ß and SS, a ligature and its letters).
        let titles = ["Plan.md", "README", "README.md", "Straße", "STRASSE", "\u{FB01}n", "fin"]
        for title in titles {
            let note = try db.insert(title: title, body: "\(title)\n", uniquing: false)
            try db.insert(title: "Under", in: note.id, body: "under \(title)\n")
        }
        let folder = try db.insert(.folder, title: "Archive.md")
        try db.insert(title: "Old", in: folder.id, body: "old\n")

        let report = try NotesMarkdownExporter(database: db).export(to: export)
        #expect(report.notes == titles.count * 2 + 1)
        #expect(FileManager.default.fileExists(atPath: export.appending(path: ".dash/order.json").path))
        let again = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: export, database: again).run()
        func bodies(_ db: NotesDatabase) throws -> [String] { try db.allRecords().filter { $0.kind == .note }.map(\.body).sorted() }
        #expect(try bodies(again) == bodies(db))
        // Each note keeps its sub-note.
        for record in try again.allRecords() where record.kind == .note && !record.body.hasPrefix("under") && record.body != "old\n" {
            #expect(try again.children(of: record.id).map(\.body) == ["under \(record.body)"], "\(record.title)")
        }
    }
}
