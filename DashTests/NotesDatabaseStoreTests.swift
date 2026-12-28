import Foundation
import Testing
@testable import Dash

/// `NotesStore` backed by the notes database: the views see the same notes, tree, order and
/// Markdown as with the folder, and the folder is never touched.
@MainActor
struct NotesDatabaseStoreTests {
    /// A store on an in-memory database; its vault folder is never created.
    private func make() throws -> (store: NotesStore, db: NotesDatabase) {
        let db = try NotesDatabase.inMemory()
        let vault = FileManager.default.temporaryDirectory.appending(path: "dash-db-store-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (NotesStore(database: db, vault: vault), db)
    }

    // MARK: Reading

    @Test func notesComeFromTheDatabaseAsTheViewsKnowThem() throws {
        let (store, db) = try make()
        let meetings = try db.insert(.folder, title: "Meetings")
        let standup = try db.insert(title: "Daily standup", in: meetings.id, body: "Daily.\n", frontMatter: "---\nowner: Ada\n---\n")
        let archive = try db.insert(.folder, title: "Archive", in: meetings.id)
        let old = try db.insert(title: "Old", in: archive.id, modified: .distantPast)
        let plan = try db.insert(title: "Plan", body: "See [[Daily standup]].\n")
        let step = try db.insert(title: "Step", in: plan.id)
        store.reload()

        #expect(Set(store.notes.map(\.id)) == [standup.id, old.id, plan.id, step.id])
        #expect(store.notes.last?.id == old.id)
        let daily = try #require(store.note(id: standup.id))
        #expect(daily.title == "Daily standup" && daily.folder == "Meetings")
        #expect(daily.url.absoluteString == "dash://note/\(standup.id)/Daily%20standup.md")
        #expect(daily.url.lastPathComponent == "Daily standup.md")
        #expect(store.read(daily) == "---\nowner: Ada\n---\nDaily.\n")
        #expect(store.note(id: old.id)?.folder == "Meetings/Archive")

        #expect(store.tree.map(\.title) == ["Meetings", "Plan"])
        #expect(store.tree.first?.children?.map(\.title) == ["Daily standup", "Archive"])
        #expect(store.siblingTitles(in: "Meetings") == ["Daily standup", "Archive"])
        let planNote = try #require(store.note(id: plan.id))
        #expect(store.children(of: planNote).map(\.id) == [step.id])
        #expect(store.parent(of: try #require(store.note(id: step.id)))?.id == plan.id)
        #expect(store.collections.map(\.name) == ["All notes", "Meetings", "Plan"])
        #expect(store.search("daily.").map(\.id) == [standup.id])
        #expect(store.backlinks(to: daily).map(\.id) == [plan.id])
        #expect(store.row(daily).value("owner") == .text("Ada"))

        try db.softDelete(plan.id)
        store.reload()
        #expect(store.note(id: plan.id) == nil && store.note(id: step.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: store.vault.path(percentEncoded: false)))
    }

    // MARK: Writing

    @Test func writingKeepsPropertiesAndBodyInTheirPlaces() throws {
        let (store, db) = try make()
        let plan = try store.create(title: "Plan: Q1", markdown: "---\nstatus: Open\n---\nBody [[Risks]]\n", folder: "Projects/2026")
        #expect(plan.title == "Plan- Q1" && plan.folder == "Projects/2026")
        let projects = try #require(try db.children(of: nil).first)
        #expect(projects.kind == .folder && projects.title == "Projects")
        #expect(try db.children(of: projects.id).map(\.kind) == [.folder])
        #expect(try db.properties(of: plan.id) == [NoteProperty("status", .text("Open"))])
        #expect(try db.record(plan.id)?.body == "Body [[Risks]]\n" && db.links(from: plan.id) == ["Risks"])

        try store.write("---\nstatus: Done\ntags: [a]\n---\nShipped.\n", to: plan)
        #expect(try db.properties(of: plan.id) == [NoteProperty("status", .text("Done")), NoteProperty("tags", .list(["a"]))])
        #expect(store.read(try #require(store.note(id: plan.id))) == "---\nstatus: Done\ntags: [a]\n---\nShipped.\n")
        try store.setProperty("status", nil, on: try #require(store.note(id: plan.id)))
        #expect(try db.properties(of: plan.id) == [NoteProperty("tags", .list(["a"]))])

        #expect(try store.create(title: "Plan: Q1", folder: "Projects/2026").title == "Plan- Q1 2")
        #expect(try store.create(title: "").title == "Untitled")
        let copy = try store.duplicate(try #require(store.note(id: plan.id)))
        let original = try #require(store.note(id: plan.id))
        #expect(copy.title == "Plan- Q1 copy" && store.read(copy) == store.read(original))
        let child = try store.createChild(of: copy, title: "Step")
        #expect(try store.parent(of: child)?.id == copy.id && db.record(child.id)?.parentID == copy.id)
        #expect(!FileManager.default.fileExists(atPath: store.vault.path(percentEncoded: false)))
    }

    @Test func renamesMovesAndDeletesChangeTheDatabase() throws {
        let (store, db) = try make()
        let plan = try store.create(title: "Plan")
        let step = try store.createChild(of: plan, title: "Step")
        try store.create(title: "Risks")
        #expect(throws: ToolErrorMessage.self) { try store.rename(plan, to: "risks") }
        let roadmap = try store.rename(plan, to: "Roadmap")
        #expect(try roadmap.id == plan.id && db.record(plan.id)?.title == "Roadmap")
        #expect(store.note(id: step.id)?.folder == "Roadmap")

        let archived = try store.move(roadmap, toFolder: "Archive", at: 0)
        #expect(archived.folder == "Archive" && store.note(id: step.id)?.folder == "Archive/Roadmap")
        #expect(try db.children(of: nil).map(\.title) == ["Risks", "Archive"])

        try store.create(title: "Zed")
        try store.create(title: "Alpha")
        store.resetOrder(of: "")
        #expect(store.tree.map(\.title) == ["Alpha", "Risks", "Zed", "Archive"])

        try store.delete(try #require(store.note(id: plan.id)))
        #expect(store.note(id: plan.id) == nil && store.note(id: step.id) == nil)
        #expect(try db.record(step.id)?.deleted != nil)
        #expect(!FileManager.default.fileExists(atPath: store.vault.path(percentEncoded: false)))
    }

    // MARK: Views

    @Test func collectionViewsAreKeptInTheDatabaseAndFollowARename() throws {
        let (store, db) = try make()
        let plan = try store.create(title: "Plan")
        try store.createChild(of: plan, title: "Step", markdown: "---\nstatus: Open\n---\n")
        let model = NoteCollectionModel(store: store, collection: .folder("Plan"))
        model.viewType = .board
        #expect(model.viewFilePath == "the notes database")
        let planNode = try #require(try db.children(of: nil).first)
        let json = try #require(try db.view(NotesDatabase.collectionID(planNode.id)))
        #expect(try JSONDecoder().decode(NoteCollectionFile.self, from: Data(json.utf8)).current == .board)
        #expect(NoteCollectionModel(store: store, collection: .folder("Plan")).viewType == .board)

        // Renamed: its collection has the new name and the same views.
        try store.rename(plan, to: "Roadmap")
        #expect(NoteCollectionModel(store: store, collection: .folder("Roadmap")).viewType == .board)

        let all = NoteCollectionModel(store: store, collection: .all)
        all.updateView { $0.name = "Everything" }
        #expect(try db.view("all-notes")?.contains("Everything") == true)
        #expect(!FileManager.default.fileExists(atPath: store.vault.path(percentEncoded: false)))
    }

    // MARK: Recently Deleted

    @Test func deletedNotesAreListedRestoredAndPurgedAfterThirtyDays() throws {
        let (store, db) = try make()
        let plan = try store.create(title: "Plan", folder: "Projects")
        let step = try store.createChild(of: plan, title: "Step")
        try store.delete(plan)
        let deleted = try #require(store.recentlyDeleted().first)
        #expect(store.recentlyDeleted().count == 1 && deleted.id == plan.id && deleted.title == "Plan" && deleted.folder == "Projects")
        let back = try store.restore(plan.id)
        #expect(back?.folder == "Projects" && store.note(id: step.id)?.folder == "Projects/Plan")
        #expect(store.recentlyDeleted().isEmpty)

        try store.delete(try #require(store.note(id: plan.id)))
        store.purgeDeleted(now: .now.addingTimeInterval(29 * 86_400))
        #expect(store.recentlyDeleted().count == 1)
        store.purgeDeleted(now: .now.addingTimeInterval(31 * 86_400))
        #expect(try store.recentlyDeleted().isEmpty && db.record(plan.id) == nil)
    }

    @Test(arguments: NoteMarkdownCodecTests.texts) func whatTheEditorSavesComesBackAsTyped(_ text: String) throws {
        let (store, _) = try make()
        let note = try store.create(title: "Typed")
        var buffer = NoteBuffer()
        buffer.load(store.read(note))
        buffer.text = text
        try store.write(buffer.text, to: try #require(store.note(id: note.id)))
        buffer.didSave(buffer.text)
        let saved = store.read(try #require(store.note(id: note.id)))
        #expect(saved == text)
        // The store changed because of this save: the editor isn't reloaded from it.
        #expect(!buffer.diskChanged(saved) && buffer.text == text)
    }

    // MARK: Folders

    @Test func aFolderPathIsTrimmedPartByPart() throws {
        let (store, db) = try make()
        let first = try store.create(title: "One", folder: "Meetings / 2026")
        let second = try store.create(title: "Two", folder: " Meetings/2026 ")
        #expect(first.folder == "Meetings/2026" && second.folder == "Meetings/2026")
        #expect(try db.children(of: nil).map(\.title) == ["Meetings"])
    }

    @Test func aNoteNamedLikeAFolderBecomesThatFolder() throws {
        let (store, db) = try make()
        let standup = try store.create(title: "Standup", folder: "Meetings")
        let meetings = try store.create(title: "Meetings", markdown: "All our meetings.\n")
        #expect(meetings.title == "Meetings" && store.read(meetings) == "All our meetings.\n")
        #expect(try db.children(of: nil).map(\.kind) == [.note])
        #expect(store.parent(of: try #require(store.note(id: standup.id)))?.id == meetings.id)
        #expect(store.note(titled: "Meetings 2") == nil)
    }

    @Test func aFolderLeftEmptyGoesAwayAndComesBackWithItsNote() throws {
        let (store, db) = try make()
        try store.create(title: "A")
        let report = try store.create(title: "Report", folder: "Reports")
        try store.delete(report)
        #expect(try db.children(of: nil).map(\.title) == ["A"] && store.siblingTitles(in: "") == ["A"])
        #expect(store.recentlyDeleted().map(\.title) == ["Report"])
        // Restored: back in its folder.
        #expect(try store.restore(report.id)?.folder == "Reports")
        // Emptied by a move: gone too; a new note there makes it again, under its own name.
        let old = try store.create(title: "X", folder: "Old")
        try store.move(old, toFolder: "", at: 0)
        #expect(try db.children(of: nil).map(\.title) == ["X", "A", "Reports"])
        try store.delete(try #require(store.note(id: report.id)))
        #expect(try store.create(title: "New", folder: "Reports").folder == "Reports")
    }

    @Test func aCollectionReadsItsViewsAgainWhenReloaded() throws {
        let (store, db) = try make()
        try store.create(title: "Plan")
        let model = NoteCollectionModel(store: store, collection: .all)
        model.viewType = .board
        // As a restore from Settings leaves it: the views from before.
        try db.setView(String(decoding: try NotesStore.viewEncoder.encode(NoteCollectionFile(collection: .all)), as: UTF8.self), for: "all-notes")
        model.reload()
        #expect(model.viewType == .table)
    }

    @Test func aSaveMadeAgainstAnOlderVersionIsRefused() throws {
        let (store, _) = try make()
        let note = try store.create(title: "Plan", markdown: "Mine.\n")
        let opened = try #require(store.note(id: note.id)?.version)
        // Dashii rewrites it while the editor still has the version it opened.
        try store.write("Dashii's.\n", to: note)
        #expect(store.note(id: note.id)?.version == opened + 1)
        #expect(throws: NotesDatabase.Failure.versionConflict(expected: opened, actual: opened + 1)) {
            try store.write("My typing.\n", to: note, expectedVersion: opened)
        }
        #expect(store.read(try #require(store.note(id: note.id))) == "Dashii's.\n")
        // Kept on purpose: written over.
        try store.write("My typing.\n", to: note, expectedVersion: opened + 1)
        #expect(store.read(try #require(store.note(id: note.id))) == "My typing.\n")
    }

    @Test func typedTextIsNeverLostToAConflict() throws {
        let (store, _) = try make()
        let note = try store.create(title: "Plan", markdown: "Mine.\n", folder: "Projects")
        let opened = try #require(store.note(id: note.id)?.version)
        try store.write("Dashii's.\n", to: note)
        // Leaving the note with text typed on the older version: kept beside it.
        let outcome = try store.saveEdits("My typing.\n", to: note.id, title: note.title, basedOn: opened)
        guard case .keptAsCopy(let copy) = outcome else { Issue.record("written over Dashii's change"); return }
        #expect(copy.title == "Plan (my version)" && copy.folder == "Projects" && store.read(copy) == "My typing.\n")
        #expect(store.read(try #require(store.note(id: note.id))) == "Dashii's.\n")
        // On the current version: saved in place.
        let current = try #require(store.note(id: note.id)?.version)
        guard case .saved = try store.saveEdits("Agreed.\n", to: note.id, title: note.title, basedOn: current) else { Issue.record("not saved"); return }
        #expect(store.read(try #require(store.note(id: note.id))) == "Agreed.\n")
        // Deleted meanwhile: kept at the top level.
        try store.delete(try #require(store.note(id: note.id)))
        guard case .keptAsCopy(let orphan) = try store.saveEdits("Late.\n", to: note.id, title: note.title, basedOn: current) else {
            Issue.record("lost"); return
        }
        #expect(orphan.title == "Plan (my version)" && store.read(orphan) == "Late.\n")
    }

    @Test func aFolderPathNeverClimbsOut() throws {
        let (store, db) = try make()
        let note = try store.create(title: "X", folder: "../Escape/./Here")
        #expect(note.folder == "Escape/Here")
        #expect(try db.children(of: nil).map(\.title) == ["Escape"])
    }
}
