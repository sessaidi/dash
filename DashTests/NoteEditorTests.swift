@_spi(DashHost) import DashKit
import DashKitTesting
import Foundation
import Testing
@testable import Dash

/// The open note's typed text is never dropped without the user choosing to: whatever takes the
/// note away saves it first, or keeps it as a note of its own and says so.
@MainActor
struct NoteEditorTests {
    private func make() throws -> (editor: NoteEditor, store: NotesStore, db: NotesDatabase) {
        let db = try NotesDatabase.inMemory()
        let store = NotesStore(database: db, vault: FileManager.default.temporaryDirectory.appending(path: "dash-editor-\(UUID().uuidString)", directoryHint: .isDirectory))
        return (NoteEditor(store: store), store, db)
    }

    /// Notes started on database files in `folder`, as Dash runs it.
    private func launch(folder: URL) async throws -> (NotesExtension, TestHost) {
        let notes = NotesExtension(defaults: UserDefaults(suiteName: "notes-editor-\(UUID())")!,
                                   vault: FileManager.default.temporaryDirectory.appending(path: "dash-editor-vault-\(UUID().uuidString)", directoryHint: .isDirectory))
        let host = try TestHost([notes])
        host.databaseFolder = folder
        notes.start(host: host)
        await notes.importing?.value
        await notes.copying?.value
        return (notes, host)
    }

    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "dash-editor-db-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    // MARK: (a) The note deleted elsewhere

    @Test func aNoteDeletedElsewhereKeepsWhatWasTyped() throws {
        let (editor, store, _) = try make()
        let note = try store.create(title: "Plan", markdown: "Start.\n")
        #expect(editor.open(note))
        editor.buffer.text = "Start.\nTyped, not saved yet.\n"
        // Dashii (or another view) deletes it.
        try store.delete(note)
        editor.sync()
        let kept = try #require(editor.kept)
        #expect(kept.noteWasDeleted && kept.note.title == "Plan (my version)")
        #expect(store.read(try #require(store.note(id: kept.note.id))) == "Start.\nTyped, not saved yet.\n")
        #expect(editor.selection == nil && editor.error == nil)
    }

    @Test func aNoteDeletedWhileTheConflictBannerShowsKeepsWhatWasTyped() throws {
        let (editor, store, _) = try make()
        let note = try store.create(title: "Plan", markdown: "Start.\n")
        editor.open(note)
        editor.buffer.text = "Mine.\n"
        // Changed elsewhere, then the editor's save is refused: the banner shows.
        try store.write("Dashii's.\n", to: note)
        editor.save(editor.buffer.text, to: note.id)
        #expect(editor.conflict)
        try store.delete(try #require(store.note(id: note.id)))
        editor.sync()
        let kept = try #require(editor.kept)
        #expect(store.read(try #require(store.note(id: kept.note.id))) == "Mine.\n")
        #expect(editor.selection == nil && !editor.conflict)
    }

    // MARK: (b) Notes turned off

    @Test func turningNotesOffSavesWhatWasTyped() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (notes, host) = try await launch(folder: folder)
        let note = try notes.store.create(title: "Plan", markdown: "Start.\n")
        notes.editor.open(note)
        notes.editor.buffer.text = "Typed just before turning Notes off.\n"
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.read(try #require(notes.store.note(id: note.id))) == "Typed just before turning Notes off.\n")
        #expect(notes.editor.kept == nil && notes.editor.error == nil)
    }

    // MARK: (c) Notes' data erased or restored from Settings

    @Test func anEraseFromSettingsKeepsWhatWasTypedAsANote() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (notes, host) = try await launch(folder: folder)
        let note = try notes.store.create(title: "Plan", markdown: "Start.\n")
        notes.editor.open(note)
        notes.editor.buffer.text = "Typed while Settings erased.\n"
        // As Settings › Erase does: the file emptied in place, then Notes stopped and started.
        let spec = try #require(notes.databases.first)
        try await DatabaseFiles(root: folder).erase(spec, of: notes.id, current: try host.database("notes", of: notes)) { _ in }
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        notes.editor.sync()
        let kept = try #require(notes.editor.kept)
        #expect(kept.noteWasDeleted)
        #expect(notes.store.notes.map(\.title) == ["Plan (my version)"])
        #expect(notes.store.read(try #require(notes.store.note(id: kept.note.id))) == "Typed while Settings erased.\n")
        #expect(notes.store.database != nil && notes.notice == nil && notes.editor.selection == nil)
    }

    @Test func aRestoreFromSettingsKeepsWhatWasTypedBesideTheRestoredNote() async throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (notes, host) = try await launch(folder: folder)
        let note = try notes.store.create(title: "Plan", markdown: "In the copy.\n")
        let spec = try #require(notes.databases.first)
        let files = DatabaseFiles(root: folder)
        let copy = try files.backUp(spec, of: notes.id)
        try notes.store.write("Later.\n", to: try #require(notes.store.note(id: note.id)))
        notes.editor.open(try #require(notes.store.note(id: note.id)))
        notes.editor.buffer.text = "Later, and typed while Settings restored.\n"
        // As Settings › Restore does: the copy goes in, then Notes is stopped and started.
        #expect(try files.restore(copy, spec, of: notes.id, current: try host.database("notes", of: notes)))
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        notes.editor.sync()
        let kept = try #require(notes.editor.kept)
        #expect(!kept.noteWasDeleted && kept.note.title == "Plan (my version)")
        #expect(notes.store.read(try #require(notes.store.note(id: kept.note.id))) == "Later, and typed while Settings restored.\n")
        #expect(notes.store.read(try #require(notes.store.note(id: note.id))) == "In the copy.\n")
    }

    // MARK: (d) The database refuses a write

    @Test func aRefusedSaveKeepsTheNoteOpenWithItsText() throws {
        let (editor, store, db) = try make()
        let plan = try store.create(title: "Plan", markdown: "Start.\n")
        let other = try store.create(title: "Other")
        editor.open(plan)
        editor.buffer.text = "Typed while the disk is full.\n"
        try db.sql.execute("CREATE TRIGGER refuse BEFORE UPDATE ON nodes BEGIN SELECT RAISE(ABORT, 'disk is full'); END")
        try db.sql.execute("CREATE TRIGGER refuseNew BEFORE INSERT ON nodes BEGIN SELECT RAISE(ABORT, 'disk is full'); END")
        // Opening another note, going back to the collection, or the note going away elsewhere:
        // the note stays open with its text and the error.
        #expect(!editor.open(other))
        #expect(!editor.close())
        #expect(editor.selection == plan.id && editor.buffer.text == "Typed while the disk is full.\n")
        #expect(editor.error?.contains("disk is full") == true)

        // Fixed: the next try saves it, and the other note opens.
        try db.sql.execute("DROP TRIGGER refuse")
        try db.sql.execute("DROP TRIGGER refuseNew")
        #expect(editor.open(other))
        #expect(store.read(try #require(store.note(id: plan.id))) == "Typed while the disk is full.\n" && editor.error == nil)
    }

    @Test func aDeletedNoteWhoseTextCantBeSavedStaysOnScreen() throws {
        let (editor, store, db) = try make()
        let plan = try store.create(title: "Plan", markdown: "Start.\n")
        editor.open(plan)
        editor.buffer.text = "Typed.\n"
        try store.delete(plan)
        try db.sql.execute("CREATE TRIGGER refuseNew BEFORE INSERT ON nodes BEGIN SELECT RAISE(ABORT, 'disk is full'); END")
        editor.sync()
        // Nothing to save it to, and no room for a copy: it stays, said, until saved or discarded.
        #expect(editor.isStranded && editor.buffer.text == "Typed.\n" && editor.error?.contains("disk is full") == true)
        try db.sql.execute("DROP TRIGGER refuseNew")
        #expect(editor.flush())
        #expect(!editor.isStranded && store.notes.map(\.title) == ["Plan (my version)"])
    }
}
