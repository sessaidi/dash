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
}
