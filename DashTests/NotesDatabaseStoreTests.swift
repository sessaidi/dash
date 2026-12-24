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
        let standup = try db.insert(title: "Daily standup", in: meetings.id, body: "Daily.\n", properties: [NoteProperty("owner", .text("Ada"))])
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
}
