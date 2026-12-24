import Foundation
import Testing
@testable import Dash

/// Notes are identified by id: renames and moves (with their sub-notes) keep it, a reload keeps
/// it, a new file gets a new one.
@MainActor
struct NoteIDTests {
    private func store(_ backing: NotesBacking) -> NotesStore { .forTests(backing, "note-ids") }

    private func store() -> NotesStore {
        NotesStore(vault: FileManager.default.temporaryDirectory.appending(path: "dash-note-ids-\(UUID().uuidString)", directoryHint: .isDirectory))
    }

    @Test func idsParseFromTheirDescription() {
        let id = NoteID()
        #expect(NoteID(id.description) == id)
        #expect(id.description == id.description.lowercased())
        #expect(NoteID("not an id") == nil)
    }

    @Test(arguments: NotesBacking.allCases) func aRenameKeepsTheIdsOfTheNoteAndItsSubNotes(_ backing: NotesBacking) throws {
        let store = store(backing)
        defer { try? FileManager.default.removeItem(at: store.vault) }
        let plan = try store.create(title: "Plan", markdown: "plan\n")
        let step = try store.createChild(of: plan, title: "Step", markdown: "step\n")
        let detail = try store.createChild(of: step, title: "Detail", markdown: "detail\n")
        let renamed = try store.rename(plan, to: "Roadmap")
        #expect(renamed.id == plan.id && renamed.title == "Roadmap")
        #expect(store.note(id: step.id)?.folder == "Roadmap")
        #expect(store.note(id: detail.id)?.folder == "Roadmap/Step")
        #expect(store.note(id: plan.id).map(store.read) == "plan\n")
    }

    @Test(arguments: NotesBacking.allCases) func aMoveKeepsTheIdsOfTheNoteAndItsSubNotes(_ backing: NotesBacking) throws {
        let store = store(backing)
        defer { try? FileManager.default.removeItem(at: store.vault) }
        let plan = try store.create(title: "Plan", markdown: "", folder: "Projects")
        let step = try store.createChild(of: plan, title: "Step", markdown: "")
        let target = try store.create(title: "Archive", markdown: "")
        let moved = try store.move(plan, .inside, target)
        #expect(moved.id == plan.id && moved.folder == "Archive")
        #expect(store.note(id: step.id)?.folder == "Archive/Plan")
        // Back to the top level, and next to a sibling: still the same notes.
        let top = try store.move(moved, toFolder: "", at: 0)
        #expect(top.id == plan.id && top.folder.isEmpty)
        #expect(store.note(id: step.id)?.folder == "Plan")
        #expect(store.resolve(plan)?.id == plan.id)
    }

    @Test func aReloadKeepsIdsAndANewFileGetsItsOwn() throws {
        let store = store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        let first = try store.create(title: "First", markdown: "")
        store.reload()
        #expect(store.note(id: first.id)?.title == "First")
        try "outside\n".write(to: store.vault.appending(path: "Second.md"), atomically: true, encoding: .utf8)
        store.reload()
        let second = try #require(store.note(titled: "Second"))
        #expect(second.id != first.id && store.note(id: second.id) == second)
    }

    @Test func aTrashedNoteHasNoIdLeft() throws {
        let store = store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        let note = try store.create(title: "Gone", markdown: "")
        try FileManager.default.removeItem(at: note.url)
        store.reload()
        #expect(store.note(id: note.id) == nil)
        // Made again at the same path: a different note.
        let again = try store.create(title: "Gone", markdown: "")
        #expect(again.id != note.id)
    }
}
