import Foundation
import Testing
@testable import Dash

/// Collections over the vault: rows with their front matter, filters, sorts, groups, summaries,
/// view files, and properties written back into the notes.
@MainActor
struct NoteCollectionsTests {
    private func store() throws -> NotesStore {
        let store = NotesStore(vault: FileManager.default.temporaryDirectory.appending(path: "dash-collections-\(UUID().uuidString)", directoryHint: .isDirectory))
        try store.create(title: "Daily standup 16 Nov", markdown: "---\ntype: Meetings\nstatus: Open\nowner: maya-chen\ndate: 2026-11-16\ntags: [standup, daily]\nticket: WEB-475\n---\nMaya: M2 review done.", folder: "Meetings")
        try store.create(title: "Backend meeting 13 Nov", markdown: "---\ntype: Meetings\nstatus: Done\nowner: sam-ortiz\ndate: 2026-11-13\ntags: [backend]\n---\nAgenda: retry policy.", folder: "Meetings")
        try store.create(title: "Checkout latency spike", markdown: "---\ntype: Investigations\nstatus: Open\nowner: sam-ortiz\ndate: 2026-11-09\ntags: [latency]\nticket: OPS-212\n---\n# Checkout\n\np95 went from 380 ms to 1.4 s.", folder: "Investigations")
        try store.create(title: "Retry policy options", markdown: "---\ntype: Decisions\nstatus: Draft\nowner: sam-ortiz\n---\nCompare fixed delay.", folder: "Decisions")
        try store.create(title: "Scratch", markdown: "No front matter here.")
        return store
    }

    @Test func collectionsAreTheVaultAndItsTopFolders() throws {
        let store = try store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        #expect(store.collections.map(\.name) == ["All notes", "Decisions", "Investigations", "Meetings"])
        #expect(store.count(in: .all) == 5 && store.count(in: .folder("Meetings")) == 2)
        let rows = store.rows(in: .folder("Investigations"))
        #expect(rows.first?.value("status") == .text("Open") && rows.first?.value("title") == .text("Checkout latency spike"))
        #expect(rows.first?.preview == "p95 went from 380 ms to 1.4 s.")
        #expect(NoteCollection.slug("Release notes") == "release-notes")
    }

    @Test func filtersSortsGroupsAndSummaries() throws {
        let store = try store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        let rows = store.rows(in: .all)
        let definitions = NotePropertyDefinition.inferred(from: rows.map(\.matter))
        var filter = NoteFilter(rules: [NoteFilterRule(property: "status", op: .isNot, value: "Done"), NoteFilterRule(property: "owner", op: .is, value: "sam-ortiz")])
        #expect(Set(NoteQuery.filtered(rows, filter, definitions: definitions).map(\.note.title)) == ["Checkout latency spike", "Retry policy options"])
        // Any rule: a note without a status isn't "Done" either.
        filter.match = .any
        #expect(NoteQuery.filtered(rows, filter, definitions: definitions).count == 5)
        #expect(NoteQuery.filtered(rows, NoteFilter(rules: [NoteFilterRule(property: "tags", op: .is, value: "standup")]), definitions: definitions).map(\.note.title) == ["Daily standup 16 Nov"])
        #expect(NoteQuery.filtered(rows, NoteFilter(rules: [NoteFilterRule(property: "date", op: .before, value: "2026-11-13")]), definitions: definitions).map(\.note.title) == ["Checkout latency spike"])
        #expect(NoteQuery.filtered(rows, NoteFilter(rules: [NoteFilterRule(property: "ticket", op: .isEmpty)]), definitions: definitions).count == 3)
        #expect(NoteQuery.filtered(rows, NoteFilter(), definitions: definitions, search: "retry").map(\.note.title).sorted() == ["Backend meeting 13 Nov", "Retry policy options"])

        // Newest first; notes without a date go last either way.
        let byDate = NoteQuery.sorted(rows, [NoteSort(property: "date", direction: .desc)], definitions: definitions).map(\.note.title)
        #expect(Array(byDate.prefix(3)) == ["Daily standup 16 Nov", "Backend meeting 13 Nov", "Checkout latency spike"])
        let ascending = NoteQuery.sorted(rows, [NoteSort(property: "date", direction: .asc)], definitions: definitions).map(\.note.title)
        #expect(Array(ascending.prefix(3)) == ["Checkout latency spike", "Backend meeting 13 Nov", "Daily standup 16 Nov"])

        let status = try #require(definitions.first { $0.key == "status" })
        let groups = NoteQuery.grouped(rows, by: "status", definition: status, showEmpty: false)
        // Guessed options follow the order the notes were read in; "no value" stays last.
        #expect(Set(groups.map(\.value)) == ["Open", "Done", "Draft", nil] && groups.last?.value == nil)
        #expect(groups.first { $0.value == "Open" }?.rows.count == 2)
        let ordered = NotePropertyDefinition(key: "status", name: "Status", type: .select, options: ["Draft", "Open", "In review", "Done"])
        #expect(NoteQuery.grouped(rows, by: "status", definition: ordered, showEmpty: true).map(\.value) == ["Draft", "Open", "In review", "Done", nil])
        #expect(NoteQuery.summary(rows, ordered) == "20% done" && NoteQuery.summary(rows, .title) == "5 notes")
        #expect(NoteQuery.summary(rows, try #require(definitions.first { $0.key == "owner" })) == "2 people")
        #expect(NoteQuery.summary(rows, try #require(definitions.first { $0.key == "ticket" })) == "2 tickets")
    }

    @Test func viewFilesKeepSettingsAndBoardMovesWriteFrontMatter() throws {
        let store = try store()
        defer { try? FileManager.default.removeItem(at: store.vault) }
        let collection = NoteCollection.folder("Meetings")
        var file = store.collectionFile(collection)
        let definitions = store.definitions(file, rows: store.rows(in: collection))
        #expect(file.view(.table, definitions: definitions).groupBy == "type" && file.view(.board, definitions: definitions).groupBy == "status")
        #expect(!FileManager.default.fileExists(atPath: store.viewFileURL(collection).path(percentEncoded: false)))

        var board = file.view(.board, definitions: definitions)
        board.filter.rules = [NoteFilterRule(property: "status", op: .isNot, value: "Done")]
        file.views["board"] = board
        file.current = .board
        file.definitions = definitions
        try store.save(file, for: collection)
        let again = store.collectionFile(collection)
        #expect(again.current == .board && again.views["board"]?.filter.rules.first?.value == "Done" && again.definitions == definitions)
        let json = try String(contentsOf: store.viewFileURL(collection), encoding: .utf8)
        #expect(json.contains(#""collection" : "meetings""#) && !json.contains(#""id""#))
        // The view file is hidden: it's not a note.
        store.reload()
        #expect(store.notes.count == 5)

        // Dragging a card to "Done" writes the note's front matter, and nothing else changes.
        let note = try #require(store.note(titled: "Daily standup 16 Nov"))
        let before = store.read(note)
        let moved = try store.setProperty("status", .text("Done"), on: note)
        #expect(store.row(moved).value("status") == .text("Done"))
        #expect(store.read(moved) == before.replacingOccurrences(of: "status: Open", with: "status: Done"))
        try store.setProperty("tags", .list(["standup"]), on: moved)
        #expect(store.read(moved).contains("tags: [standup]"))
    }
}
