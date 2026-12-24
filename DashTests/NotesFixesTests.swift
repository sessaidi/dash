import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Dash

/// Notes fixes from the 2026-12-23 audit: front matter edited in place, collection ids, moves
/// onto existing folders, reloading the open note, the editor's undo, board drops and folder picks.
@MainActor
struct NotesFixesTests {
    private func store() -> NotesStore {
        NotesStore(vault: FileManager.default.temporaryDirectory.appending(path: "dash-notes-fixes-\(UUID().uuidString)", directoryHint: .isDirectory))
    }

    // MARK: Front matter (M5, M6, M7)

    @Test func settingAPropertyKeepsLinesItDoesNotModel() {
        let source = """
            ---
            # Owned by the release script
            status: Open
            meta:
              team: billing
              tier: 1
            summary: |
              First line.
              Second line.
            tags:
            - a
            - b
            ---
            Body
            """
        let edited = NoteFrontMatter.setting("status", .text("Done"), in: source)
        #expect(edited == source.replacingOccurrences(of: "status: Open", with: "status: Done"))
        // A block list is replaced as a whole; the lines around it stay.
        let tagged = NoteFrontMatter.setting("tags", .list(["c"]), in: source)
        #expect(tagged == source.replacingOccurrences(of: "tags:\n- a\n- b", with: "tags: [c]"))
        // Removing a key with nested lines removes them too, and only them.
        let removed = NoteFrontMatter.setting("meta", nil, in: source)
        #expect(removed == source.replacingOccurrences(of: "meta:\n  team: billing\n  tier: 1\n", with: ""))
        // A new key goes at the end of the block; the comment is still not a key.
        let added = NoteFrontMatter.setting("owner", .text("ada"), in: source)
        #expect(added == source.replacingOccurrences(of: "- b\n---", with: "- b\nowner: ada\n---"))
        #expect(NoteFrontMatter.parse(source).frontMatter.entries.map(\.key) == ["status", "meta", "summary", "tags"])
    }

    @Test func quotedValuesRoundTripWithoutGainingBackslashes() {
        var source = "Body\n"
        let value = #"Fix "login": C:\temp"#
        source = NoteFrontMatter.setting("title", .text(value), in: source)
        #expect(NoteFrontMatter.parse(source).frontMatter["title"] == .text(value))
        // Saving what was read, twice, changes nothing.
        for _ in 0..<2 {
            let read = NoteFrontMatter.parse(source).frontMatter["title"]
            source = NoteFrontMatter.setting("title", read, in: source)
        }
        #expect(NoteFrontMatter.parse(source).frontMatter["title"] == .text(value))
        // A value that starts with a quote keeps it.
        let quoted = NoteFrontMatter.setting("title", .text(#""quoted""#), in: "Body\n")
        #expect(NoteFrontMatter.parse(quoted).frontMatter["title"] == .text(#""quoted""#))

        // Commas inside quoted list items don't split them.
        let list = NoteFrontMatter.parse("---\ntags: [a, \"b, c\", 'd, e', \"say \\\"hi\\\"\"]\n---\n").frontMatter
        #expect(list["tags"] == .list(["a", "b, c", "d, e", #"say "hi""#]))
        var listSource = NoteFrontMatter.setting("tags", .list(["a", "b, c", #"x "y""#]), in: "Body\n")
        for _ in 0..<2 {
            listSource = NoteFrontMatter.setting("tags", NoteFrontMatter.parse(listSource).frontMatter["tags"], in: listSource)
        }
        #expect(NoteFrontMatter.parse(listSource).frontMatter["tags"] == .list(["a", "b, c", #"x "y""#]))
    }

    @Test func crlfFrontMatterIsFoundAndEditedInPlace() {
        let source = "---\r\nstatus: Open\r\nowner: ada\r\n---\r\nBody\r\n"
        let (matter, body) = NoteFrontMatter.parse(source)
        #expect(matter["status"] == .text("Open") && matter["owner"] == .text("ada"))
        #expect(body == "Body\n")
        let edited = NoteFrontMatter.setting("status", .text("Done"), in: source)
        #expect(edited == "---\r\nstatus: Done\r\nowner: ada\r\n---\r\nBody\r\n")
        // No second block.
        #expect(edited.components(separatedBy: "---").count == 3)
    }

    // MARK: Collections (M8)

    @Test func collectionIdsAndViewFilesDontCollide() throws {
        let store = store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        for folder in ["All Notes", "1:1s", "1-1s"] { try store.create(title: "Note", markdown: "", folder: folder) }
        let collections = store.collections
        #expect(Set(collections.map(\.id)).count == 4 && Set(collections.map(\.fileName)).count == 4)
        #expect(!collections.dropFirst().contains { $0.id == NoteCollection.all.id })

        // Saving the "All Notes" folder's views leaves All notes' file alone.
        let allNotesFolder = NoteCollection.folder("All Notes")
        var file = store.collectionFile(allNotesFolder)
        file.current = .board
        try store.save(file, for: allNotesFolder)
        #expect(store.collectionFile(.all).current == .table)
        #expect(store.collectionFile(allNotesFolder).current == .board)
        var oneOnOne = store.collectionFile(.folder("1:1s"))
        oneOnOne.current = .board
        try store.save(oneOnOne, for: .folder("1:1s"))
        #expect(store.collectionFile(.folder("1-1s")).current == .table)
    }

    @Test func viewFilesSavedUnderTheOldSlugAreStillRead() throws {
        let store = store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        try store.create(title: "Standup", markdown: "", folder: "Meetings")
        try store.create(title: "Note", markdown: "", folder: "All Notes")
        let views = store.vault.appending(path: ".dash/views", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: views, withIntermediateDirectories: true)
        var legacy = NoteCollectionFile(collection: NoteCollection(id: "meetings", name: "Meetings", folder: "Meetings"))
        legacy.current = .board
        try NotesStore.viewEncoder.encode(legacy).write(to: views.appending(path: "meetings.json"))
        #expect(store.collectionFile(.folder("Meetings")).current == .board)
        // The old All notes file belongs to All notes, not to a folder that slugged the same.
        var all = NoteCollectionFile(collection: .all)
        all.current = .board
        try NotesStore.viewEncoder.encode(all).write(to: views.appending(path: "all-notes.json"))
        #expect(store.collectionFile(.folder("All Notes")).current == .table)
        #expect(store.collectionFile(.all).current == .board)
    }

    // MARK: Moves onto an existing folder (M9)

    @Test func moveAndRenameRefuseAFolderNamedLikeTheNote() throws {
        let store = store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        // A plain folder "Plan" with an unrelated note, and a note "Plan" elsewhere with a sub-note.
        try store.create(title: "Unrelated", markdown: "", folder: "Plan")
        let plan = try store.create(title: "Plan", markdown: "", folder: "Archive")
        try store.createChild(of: plan, title: "Step", markdown: "")
        #expect(throws: (any Error).self) { try store.move(plan, toFolder: "", at: 0) }
        // Nothing moved.
        #expect(store.note(titled: "Plan")?.folder == "Archive" && store.note(titled: "Step")?.folder == "Archive/Plan")
        #expect(store.note(titled: "Unrelated")?.folder == "Plan")

        // Without sub-notes it would adopt the folder's notes: refused too.
        let draft = try store.create(title: "Draft", markdown: "")
        #expect(throws: (any Error).self) { try store.rename(draft, to: "Plan") }
        let unrelated = try #require(store.note(titled: "Unrelated"))
        #expect(store.note(titled: "Draft") != nil && store.parent(of: unrelated) == nil)
        // An unrelated name still works.
        #expect(try store.rename(draft, to: "Ideas").title == "Ideas")
    }

    // MARK: The open note (H2)

    @Test func theOpenNoteFollowsTheFileUnlessThereAreEdits() throws {
        let store = store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        let note = try store.create(title: "Plan", markdown: "v1\n")
        var buffer = NoteBuffer()
        buffer.load(store.read(note))
        #expect(!buffer.isEdited)

        // Dashii rewrites the note: the editor takes the new text and has nothing to save.
        try store.write("v2 from Dashii\n", to: note)
        let reloaded = buffer.diskChanged(store.read(note))
        #expect(reloaded)
        #expect(buffer.text == "v2 from Dashii\n" && !buffer.isEdited)

        // With edits not saved yet, the file doesn't overwrite them.
        buffer.text = "my edit\n"
        try store.write("v3 from Dashii\n", to: note)
        let overwritten = buffer.diskChanged(store.read(note))
        #expect(!overwritten && buffer.text == "my edit\n" && buffer.isEdited)
        buffer.didSave("my edit\n")
        #expect(!buffer.isEdited)

        // A moved note is found again by its title; a trashed one isn't.
        let moved = try store.move(note, toFolder: "Projects", at: 0)
        #expect(store.resolve(note)?.url == moved.url)
        try FileManager.default.removeItem(at: moved.url)
        store.reload()
        #expect(store.resolve(note) == nil)
    }

    // MARK: Editor undo (M21)

    @Test func replacingTheEditorsTextClearsItsUndoHistory() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.allowsUndo = true
        window.contentView?.addSubview(textView)
        textView.insertText("typed by the user", replacementRange: NSRange(location: 0, length: 0))
        #expect(textView.undoManager?.canUndo == true)
        NoteTextEditor.replaceText(of: textView, with: "short")
        #expect(textView.string == "short" && textView.undoManager?.canUndo == false)
    }

    // MARK: Board drops and folder picks (M22, LOW)

    @Test func boardDropsSwapOneValueOfAList() throws {
        let value = NoteCollectionModel.value
        #expect(value(.list(["api", "web"]), "api", "infra", .multiSelect) == .list(["web", "infra"]))
        #expect(value(.list(["api", "web"]), "api", nil, .multiSelect) == .list(["web"]))
        #expect(value(.list(["api"]), "api", nil, .multiSelect) == nil)
        #expect(value(nil, nil, "api", .multiSelect) == .text("api"))
        #expect(value(.text("ada"), "ada", "sam", .person) == .text("sam"))
        #expect(value(.text("Open"), "Open", "Done", .select) == .text("Done"))
        #expect(value(.text("Open"), "Open", nil, .select) == nil)

        let dragged = NoteFile(url: URL(fileURLWithPath: "/v/A.md"), modified: .now, folder: "")
        #expect(NotesBoardView<EmptyView>.dragged(NotesBoardView<EmptyView>.payload(dragged, column: "Open")) == (dragged.id, "Open"))
        #expect(NotesBoardView<EmptyView>.dragged(NotesBoardView<EmptyView>.payload(dragged, column: nil)) == (dragged.id, nil))
        #expect(NotesBoardView<EmptyView>.dragged("/v/A.md\n=Open").id == nil)

        let store = store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        try store.create(title: "Card", markdown: "---\ntags: [api, web]\n---\n", folder: "Board")
        let model = NoteCollectionModel(store: store, collection: .folder("Board"))
        let row = try #require(model.rows.first)
        model.move(row, key: "tags", from: "api", to: "infra")
        let card = try #require(store.note(titled: "Card"))
        #expect(store.row(card).value("tags") == .list(["web", "infra"]))
    }

    @Test func pickingTheFolderANoteIsInDoesNotMoveIt() throws {
        let store = store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        let parent = try store.create(title: "Plan", markdown: "", folder: "Projects")
        let child = try store.createChild(of: parent, title: "Step", markdown: "")
        let model = NoteCollectionModel(store: store, collection: .all)
        model.set("folder", .text("Projects"), on: child)
        #expect(store.note(titled: "Step")?.folder == "Projects/Plan")
        // Another folder still moves it.
        model.set("folder", .text("Archive"), on: child)
        #expect(store.note(titled: "Step")?.folder == "Archive")
    }

    @Test func aSavedFilterReadsBackEqual() throws {
        let rule = NoteFilterRule(property: "status", op: .is, value: "Open")
        let data = try JSONEncoder().encode(rule)
        #expect(try JSONDecoder().decode(NoteFilterRule.self, from: data) == JSONDecoder().decode(NoteFilterRule.self, from: data))
        #expect(try JSONDecoder().decode(NoteFilterRule.self, from: data) == rule)
    }
}
