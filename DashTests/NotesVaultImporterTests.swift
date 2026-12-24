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
        all.views["table"] = NoteViewConfig(name: "Mine", sort: [], groupBy: nil, properties: ["status"])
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
        let db = try NotesDatabase(url: nil)
        let report = try NotesVaultImporter(vault: vault, database: db).run()
        #expect(report.imported == 9 && report.folders == 3 && report.views == 2 && report.byteExact == 8)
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
        #expect(roadmap.extraFrontMatter == "# kept by a script" && roadmap.body == "# Roadmap\n\nShip the refund flow.\n")
        let retro = try #require(try db.children(of: meetings.id).first)
        #expect(retro.body == "Went well.\nTo improve.\n")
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
        try NotesVaultImporter(vault: vault, database: try NotesDatabase(url: nil)).run()
        #expect(try Self.snapshot(vault) == before)
    }

    @Test func aMissingVaultIsAnError() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: "dash-no-vault-\(UUID().uuidString)", directoryHint: .isDirectory)
        #expect(throws: NotesVaultImporter.Failure.noVault) { try NotesVaultImporter(vault: missing, database: try NotesDatabase(url: nil)).run() }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
}
