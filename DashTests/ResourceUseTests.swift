@_spi(DashHost) import DashKit
import DashKitTesting
import Foundation
import Testing
@testable import Dash

/// What Dash lets go of when memory runs short.
@MainActor
@Suite(.serialized)
struct ResourceUseTests {
    @Test func knowledgeDropsItsSearchVectorsUnderMemoryPressure() throws {
        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "pressure-\(UUID())")!, url: nil)
        let host = try TestHost([knowledge])
        defer { _ = host }
        knowledge.start(host: host)
        knowledge.vectorCache = (3, [("sym:a", [0.1, 0.2])])
        DashResources.memoryPressure(critical: false)
        #expect(knowledge.vectorCache.items.isEmpty && knowledge.vectorCache.revision == -1)

        knowledge.stop()
        knowledge.vectorCache = (3, [("sym:a", [0.1, 0.2])])
        DashResources.memoryPressure(critical: true)
        #expect(knowledge.vectorCache.items.count == 1)
    }

    @Test func noteTextsAreReadOnceUntilTheFileChanges() throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "dash-texts-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: vault) }
        let store = NotesStore(vault: vault)
        let note = try store.create(title: "Billing", markdown: "Invoice totals")
        #expect(store.read(note) == "Invoice totals" && store.cachedTextCount == 1)
        #expect(store.search("invoice").map(\.title) == ["Billing"])

        // Changed outside Dash (an editor, a git pull): the next read sees it, even through an
        // old NoteFile.
        try "Refund totals, longer now".write(to: note.url, atomically: true, encoding: .utf8)
        #expect(store.read(note) == "Refund totals, longer now")
        #expect(store.search("refund").map(\.title) == ["Billing"] && store.search("invoice").isEmpty)

        let other = try store.create(title: "Gone", markdown: "Soon deleted")
        _ = store.read(other)
        try store.delete(other)
        #expect(store.cachedTextCount == 1)

        DashResources.memoryPressure(critical: false)
        #expect(store.cachedTextCount == 0)
        #expect(store.read(note) == "Refund totals, longer now")
    }
}
