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
}
