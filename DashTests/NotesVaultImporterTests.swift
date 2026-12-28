import CryptoKit
import Foundation
import Testing
@testable import Dash

/// The one-time import of a notes folder into the database: the tree and order Notes shows,
/// bodies and properties, views; verified before it counts; never writing to the folder.
@MainActor
struct NotesVaultImporterTests {
    static let edited = Date(timeIntervalSince1970: 1_790_000_000)

    /// A neutral vault: plain folders (one inside another), sub-notes two levels deep, a hand
    /// arranged order, two notes sharing a title in different folders, front matter with a
    /// line Dash doesn't model, Windows line endings, saved views, and files that aren't notes.
    static func makeVault() throws -> URL {
        let vault = FileManager.default.temporaryDirectory.appending(path: "dash-import-\(UUID().uuidString)", directoryHint: .isDirectory)
        let files: [String: String] = [
            "Inbox.md": "# Inbox\n\nRemember [[Roadmap]].\n",
            "Roadmap.md": "---\nstatus: Open\ntags: [plan, q1]\n# kept by a script\n---\n# Roadmap\n\nShip the refund flow.\n",
            "Roadmap/Q1.md": "Q1 goals.\n",
            "Roadmap/Q1/Kickoff.md": "Kickoff notes.\n",
            "Meetings/Standup.md": "---\nowner: Ada\n---\nDaily.\n",
            "Meetings/Retro.md": "Went well.\r\nTo improve.\r\n",
            "Meetings/Archive/Old.md": "Old notes.\n",
            "Guides/Setup.md": "Install it.\n",
            "Guides/Inbox.md": "A guide named like the inbox.\n",
            "notes.txt": "not a note\n",
            ".git/HEAD": "ref: refs/heads/main\n",
            ".dash/order.json": #"{"": ["Roadmap", "Meetings", "Inbox", "Guides"], "Meetings": ["Retro", "Standup"]}"#,
        ]
        for (path, text) in files {
            let url = vault.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        try FileManager.default.setAttributes([.modificationDate: edited], ofItemAtPath: vault.appending(path: "Inbox.md").path)
        let store = NotesStore(vault: vault)
        store.reload()
        var meetings = store.collectionFile(.folder("Meetings"))
        meetings.current = .board
        try store.save(meetings, for: .folder("Meetings"))
        var all = store.collectionFile(.all)
        var mine = NoteViewConfig(name: "Mine", sort: [], groupBy: nil, properties: ["status"])
        mine.filter.rules = [NoteFilterRule(property: "status", op: .isNot, value: "Done")]
        all.views["table"] = mine
        try store.save(all, for: .all)
        return vault
    }

    /// Every file under the vault (hidden ones too) with its bytes' hash and modification date.
    static func snapshot(_ vault: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        let enumerator = FileManager.default.enumerator(at: vault, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey])
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            let hash = values.isDirectory == true ? "dir" : SHA256.hash(data: try Data(contentsOf: url)).description
            result[url.path.replacingOccurrences(of: vault.path, with: "")] = "\(hash) \(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
        return result
    }

    @Test func theVaultIsImportedAsNotesShowsIt() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let db = try NotesDatabase.inMemory()
        let report = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(report.imported == 9 && report.folders == 3 && report.views == 2 && report.byteExact == 9)
        #expect(report.updated == 0 && report.skipped == 0 && report.conflicts.isEmpty && !report.alreadyImported)

        let top = try db.children(of: nil)
        #expect(top.map(\.title) == ["Roadmap", "Meetings", "Inbox", "Guides"])
        #expect(top.map(\.kind) == [.note, .folder, .note, .folder])
        let meetings = top[1]
        #expect(try db.children(of: meetings.id).map(\.title) == ["Retro", "Standup", "Archive"])
        let archive = try #require(try db.children(of: meetings.id).last)
        #expect(try db.children(of: archive.id).map(\.title) == ["Old"])
        let roadmap = top[0]
        let q1 = try #require(try db.children(of: roadmap.id).first)
        #expect(try q1.title == "Q1" && db.children(of: q1.id).map(\.title) == ["Kickoff"])
        #expect(try db.children(of: top[3].id).map(\.title) == ["Inbox", "Setup"])

        #expect(try db.properties(of: roadmap.id) == [NoteProperty("status", .text("Open")), NoteProperty("tags", .list(["plan", "q1"]))])
        #expect(roadmap.frontMatter == "---\nstatus: Open\ntags: [plan, q1]\n# kept by a script\n---\n" && roadmap.body == "# Roadmap\n\nShip the refund flow.\n")
        let retro = try #require(try db.children(of: meetings.id).first)
        #expect(retro.body == "Went well.\r\nTo improve.\r\n")
        let inbox = top[2]
        #expect(abs(inbox.modified.timeIntervalSince(Self.edited)) < 0.001)
        #expect(try db.links(from: inbox.id) == ["Roadmap"])

        let meetingsView = try #require(try db.view(NotesDatabase.collectionID(meetings.id)))
        #expect(try JSONDecoder().decode(NoteCollectionFile.self, from: Data(meetingsView.utf8)).current == .board)
        let allView = try #require(try db.view("all-notes"))
        #expect(try JSONDecoder().decode(NoteCollectionFile.self, from: Data(allView.utf8)).views["table"]?.name == "Mine")

        #expect(try db.importSource("Roadmap/Q1/Kickoff.md")?.nodeID == db.children(of: q1.id).first?.id)
        #expect(try db.importSources().count == 9)
        #expect(try db.meta("import.manifest")?.count == 64)
    }

    @Test func theVaultIsNeverWrittenTo() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let before = try Self.snapshot(vault)
        try NotesVaultImporter(vault: vault, database: try NotesDatabase.inMemory()).run()
        #expect(try Self.snapshot(vault) == before)
    }

    @Test func aMissingVaultIsAnError() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: "dash-no-vault-\(UUID().uuidString)", directoryHint: .isDirectory)
        #expect(throws: NotesVaultImporter.Failure.noVault) { try NotesVaultImporter(vault: missing, database: try NotesDatabase.inMemory()).run() }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    // MARK: Verification

    /// Runs an import whose database is changed before it's checked; returns what verification found.
    private func problems(after tamper: @escaping @Sendable (NotesDatabase) throws -> Void) throws -> (problems: [String], db: NotesDatabase) {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let db = try NotesDatabase.inMemory()
        var importer = NotesVaultImporter(vault: vault, database: db)
        importer.tamper = tamper
        do {
            try importer.run()
            return ([], db)
        } catch NotesVaultImporter.Failure.verification(let problems) {
            return (problems, db)
        }
    }

    nonisolated private static func top(_ db: NotesDatabase, _ title: String) throws -> NoteRecord {
        try #require(try db.children(of: nil).first { $0.title == title })
    }

    @Test func aFailedCheckLeavesTheDatabaseEmpty() throws {
        let (problems, db) = try problems { db in try db.updateBody(try Self.top(db, "Inbox").id, "changed") }
        #expect(problems == ["Inbox.md: dates differ", "Inbox.md: text differs"])
        #expect(try db.allRecords().isEmpty && db.importSources().isEmpty && db.views().isEmpty && db.meta("import.manifest") == nil)
    }

    @Test func everyKindOfDifferenceIsFound() throws {
        #expect(try problems { db in try db.setProperty("status", .text("Done"), of: try Self.top(db, "Roadmap").id) }.problems
                == ["Roadmap.md: text differs", "Roadmap.md: properties differ"])
        #expect(try problems { db in try db.move(try Self.top(db, "Inbox").id, to: nil, at: 0) }.problems
                == ["“the top level” is in another order"])
        #expect(try problems { db in try db.softDelete(try Self.top(db, "Inbox").id) }.problems
                == ["9 notes in the folder, 8 in the database", "Inbox.md: missing", "“the top level” is in another order"])
        #expect(try problems { db in try db.rename(try Self.top(db, "Guides").id, to: "Docs") }.problems
                == ["Guides/Inbox.md: in the wrong folder", "Guides/Setup.md: in the wrong folder", "“the top level” is in another order"])
        #expect(try problems { db in try db.setView("{}", for: NotesDatabase.collectionID(try Self.top(db, "Meetings").id)) }.problems
                == ["the views of “Meetings” differ"])
        // A note dropped outright, a date lost, a saved filter changed.
        #expect(try problems { db in try db.sql.run("DELETE FROM nodes WHERE id = ?", try Self.top(db, "Inbox").id) }.problems
                == ["9 notes in the folder, 8 in the database", "Inbox.md: missing", "“the top level” is in another order"])
        #expect(try problems { db in try db.sql.run("UPDATE nodes SET modified = 0 WHERE id = ?", try Self.top(db, "Inbox").id) }.problems
                == ["Inbox.md: dates differ"])
        #expect(try problems { db in try db.sql.run("UPDATE nodes SET created = 0 WHERE id = ?", try Self.top(db, "Inbox").id) }.problems
                == ["Inbox.md: dates differ"])
        #expect(try problems { db in
            let json = try #require(try db.view("all-notes"))
            try db.setView(json.replacingOccurrences(of: "\"Done\"", with: "\"Open\""), for: "all-notes")
        }.problems == ["the views of “All notes” differ"])
    }

    // MARK: Running again

    @Test func runningTwiceOnTheSameFolderChangesNothing() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let db = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: vault, database: db).run()
        let before = try db.allRecords().sorted { $0.id.description < $1.id.description }
        let again = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(again.alreadyImported && again.skipped == 9 && again.imported == 0 && again.updated == 0)
        #expect(try db.allRecords().sorted { $0.id.description < $1.id.description } == before)
    }

    @Test func aChangedFolderBringsOnlyWhatChangedAndNeverOverwritesDashEdits() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let db = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: vault, database: db).run()
        let roadmap = try Self.top(db, "Roadmap")
        let q1 = try #require(try db.children(of: roadmap.id).first)
        let meetings = try Self.top(db, "Meetings")
        let standup = try #require(try db.children(of: meetings.id).first { $0.title == "Standup" })
        // In Dash: Q1 edited, Standup deleted, a note of its own, Inbox moved to the end.
        try db.updateBody(q1.id, "Edited in Dash.\n")
        try db.softDelete(standup.id)
        try db.insert(title: "Made in Dash")
        try db.move(try Self.top(db, "Inbox").id, to: nil, at: 99)
        // In the folder: Inbox and Q1 changed, a new note.
        try "# Inbox\n\nNew line.\n".write(to: vault.appending(path: "Inbox.md"), atomically: true, encoding: .utf8)
        try "Q1 changed in the folder.\n".write(to: vault.appending(path: "Roadmap/Q1.md"), atomically: true, encoding: .utf8)
        try "---\nstatus: Idea\n---\nAn idea.\n".write(to: vault.appending(path: "Ideas.md"), atomically: true, encoding: .utf8)

        let report = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(report.imported == 1 && report.updated == 1 && report.skipped == 7 && report.conflicts == ["Roadmap/Q1.md"])
        let inbox = try Self.top(db, "Inbox")
        #expect(try inbox.body == "# Inbox\n\nNew line.\n" && db.links(from: inbox.id).isEmpty)
        #expect(try db.importSource("Inbox.md")?.version == inbox.version)
        #expect(try db.record(q1.id)?.body == "Edited in Dash.\n")
        #expect(try db.record(standup.id)?.deleted != nil)
        let ideas = try Self.top(db, "Ideas")
        #expect(try db.properties(of: ideas.id) == [NoteProperty("status", .text("Idea"))])
        // A new note goes right after the one before it in the folder; Dash's own order stays.
        #expect(try db.children(of: nil).map(\.title) == ["Roadmap", "Meetings", "Guides", "Ideas", "Made in Dash", "Inbox"])
        // And once more: nothing left to bring, the conflict still said.
        let last = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(last.alreadyImported && last.conflicts == ["Roadmap/Q1.md"])
    }

    // MARK: What can't be read, and what isn't a note

    @Test func aFolderThatCantBeReadFailsTheImport() throws {
        let vault = try Self.makeVault()
        let meetings = vault.appending(path: "Meetings", directoryHint: .isDirectory)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: meetings.path)
            try? FileManager.default.removeItem(at: vault)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: meetings.path)
        let db = try NotesDatabase.inMemory()
        #expect(throws: NotesVaultImporter.Failure.unreadable("Meetings")) { try NotesVaultImporter(vault: vault, database: db).run() }
        #expect(try db.allRecords().isEmpty && db.meta("import.manifest") == nil)
    }

    @Test func aVaultThatCantBeReadFailsTheImport() throws {
        let vault = try Self.makeVault()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vault.path)
            try? FileManager.default.removeItem(at: vault)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: vault.path)
        #expect(throws: NotesVaultImporter.Failure.unreadable("")) { try NotesVaultImporter(vault: vault, database: try NotesDatabase.inMemory()).run() }
    }

    @Test func filesThatArentNotesAreListed() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        try Data([0x89, 0x50]).write(to: vault.appending(path: "Meetings/board.png"))
        try "# Old style\n".write(to: vault.appending(path: "Guides/Legacy.markdown"), atomically: true, encoding: .utf8)
        try Data().write(to: vault.appending(path: "Guides/.Offline.md.icloud"))
        try FileManager.default.createSymbolicLink(at: vault.appending(path: "Shortcut.md"), withDestinationURL: vault.appending(path: "Inbox.md"))
        try FileManager.default.createDirectory(at: vault.appending(path: "Empty/Deeper", directoryHint: .isDirectory), withIntermediateDirectories: true)
        let db = try NotesDatabase.inMemory()
        let report = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(report.imported == 9)
        #expect(report.skipped == 0)
        #expect(report.notImported == [".git/", "Empty/", "Empty/Deeper/", "Guides/.Offline.md.icloud", "Guides/Legacy.markdown",
                                       "Meetings/board.png", "Shortcut.md", "notes.txt"])
        #expect(try db.meta("import.notImported") == report.notImported.joined(separator: "\n"))
    }

    @Test func oddNamesComeInUnderSafeNamesAndAreSaid() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        try "Trailing space.\n".write(to: vault.appending(path: "Plan .md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: vault.appending(path: " Spaced", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try "Inside.\n".write(to: vault.appending(path: " Spaced/Note.md"), atomically: true, encoding: .utf8)
        try "Same name as a folder, other case.\n".write(to: vault.appending(path: "guides.md"), atomically: true, encoding: .utf8)
        let db = try NotesDatabase.inMemory()
        let report = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(report.imported == 12)
        #expect(report.renamed == ["Plan .md": "Plan", " Spaced/": "Spaced", "guides.md": "guides 2"])
        let spaced = try #require(try db.children(of: nil).first { $0.title == "Spaced" })
        #expect(try db.children(of: spaced.id).map(\.title) == ["Note"])
        #expect(try db.children(of: nil).first { $0.title == "Plan" }?.body == "Trailing space.\n")
        #expect(try db.meta("import.renamed")?.contains("guides.md → guides 2") == true)
    }

    @Test func twoThousandNotesInOneFolderImportQuickly() throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "dash-big-vault-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: vault) }
        let folder = vault.appending(path: "Daily", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for day in 0..<2000 {
            try "---\nday: \(day)\n---\nNotes for day \(day), see [[Day \(day + 1)]].\n"
                .write(to: folder.appending(path: "Day \(day).md"), atomically: false, encoding: .utf8)
        }
        let db = try NotesDatabase.inMemory()
        let clock = ContinuousClock()
        var imported = 0
        let took = clock.measure { imported = (try? NotesVaultImporter(vault: vault, database: db).run().imported) ?? -1 }
        #expect(imported == 2000)
        #expect(took < .seconds(10), "took \(took)")
        #expect(try db.children(of: db.children(of: nil)[0].id).count == 2000)
    }

    @Test func theImportRunsAwayFromTheMainThread() async throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let importer = NotesVaultImporter(vault: vault, database: try NotesDatabase.inMemory())
        let snapshot = importer.snapshot()
        let report = try await Task.detached { try importer.run(snapshot) }.value
        #expect(report.imported == 9 && report.views == 2)
    }

    @Test func aByteOrderMarkIsKeptAndByteExactMeansBytes() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("---\nstatus: Open\n---\nWith a BOM.\n".utf8)
        try bytes.write(to: vault.appending(path: "Bom.md"))
        let db = try NotesDatabase.inMemory()
        let report = try NotesVaultImporter(vault: vault, database: db).run()
        let note = try #require(try db.allRecords().first { $0.title == "Bom" })
        #expect(Data((note.frontMatter + note.body).utf8) == bytes)
        #expect(report.byteExact == report.imported)
    }

    @Test func anOrderOrViewFileThatCantBeReadFailsTheImport() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let order = vault.appending(path: ".dash/order.json")
        let saved = try Data(contentsOf: order)
        try Data("{not json".utf8).write(to: order)
        #expect(throws: NotesVaultImporter.Failure.unreadable(".dash/order.json")) {
            try NotesVaultImporter(vault: vault, database: try NotesDatabase.inMemory()).run()
        }
        try saved.write(to: order)
        try Data("nope".utf8).write(to: vault.appending(path: ".dash/views/folder-Meetings.json"))
        #expect(throws: NotesVaultImporter.Failure.unreadable(".dash/views/folder-Meetings.json")) {
            try NotesVaultImporter(vault: vault, database: try NotesDatabase.inMemory()).run()
        }
    }

    @Test func theViewsOfARenamedFolderFollowIt() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        try FileManager.default.createDirectory(at: vault.appending(path: " Spaced", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try "Inside.\n".write(to: vault.appending(path: " Spaced/Note.md"), atomically: true, encoding: .utf8)
        let store = NotesStore(vault: vault)
        store.reload()
        var file = store.collectionFile(.folder(" Spaced"))
        file.current = .board
        try store.save(file, for: .folder(" Spaced"))
        let db = try NotesDatabase.inMemory()
        let report = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(report.views == 3)
        let spaced = try #require(try db.children(of: nil).first { $0.title == "Spaced" })
        let json = try #require(try db.view(NotesDatabase.collectionID(spaced.id)))
        #expect(try JSONDecoder().decode(NoteCollectionFile.self, from: Data(json.utf8)).current == .board)
    }

    @Test func hiddenNotesAndFoldersAreListedNotLost() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        try "Secret.\n".write(to: vault.appending(path: ".Secret.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: vault.appending(path: ".Private", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try "Private.\n".write(to: vault.appending(path: ".Private/Note.md"), atomically: true, encoding: .utf8)
        var flagged = vault.appending(path: "Flagged.md")
        try "Hidden by Finder.\n".write(to: flagged, atomically: true, encoding: .utf8)
        var values = URLResourceValues()
        values.isHidden = true
        try flagged.setResourceValues(values)
        let report = try NotesVaultImporter(vault: vault, database: try NotesDatabase.inMemory()).run()
        #expect(report.imported == 9)
        #expect(report.notImported == [".Private/", ".Secret.md", ".git/", "Flagged.md", "notes.txt"])
    }

    @Test func foldersNamedAlikeStayApart() throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        for (folder, note) in [("Work", "A"), ("Work ", "B")] {
            try FileManager.default.createDirectory(at: vault.appending(path: folder, directoryHint: .isDirectory), withIntermediateDirectories: true)
            try "\(note).\n".write(to: vault.appending(path: "\(folder)/\(note).md"), atomically: true, encoding: .utf8)
        }
        let db = try NotesDatabase.inMemory()
        let report = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(report.imported == 11 && report.renamed == ["Work /": "Work 2"])
        let work = try db.children(of: nil).filter { $0.title.hasPrefix("Work") }
        #expect(try work.map { try db.children(of: $0.id).map(\.title) } == [["A"], ["B"]])
    }

    @Test func changesSinceTheImportAreFoundAwayFromTheMainThread() async throws {
        let vault = try Self.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let db = try NotesDatabase.inMemory()
        try NotesVaultImporter(vault: vault, database: db).run()
        try "Changed.\n".write(to: vault.appending(path: "Inbox.md"), atomically: true, encoding: .utf8)
        let importer = NotesVaultImporter(vault: vault, database: db)
        let changes = try await Task.detached { try importer.changedSinceImport() }.value
        #expect(changes == ["Inbox.md"])
        // Emptied since (an erase): nothing to compare with, so nothing "changed".
        try db.sql.run("DELETE FROM import_sources")
        try db.sql.run("DELETE FROM meta WHERE key = 'import.manifest'")
        #expect(try await Task.detached { try importer.changedSinceImport() }.value.isEmpty)
    }
}
