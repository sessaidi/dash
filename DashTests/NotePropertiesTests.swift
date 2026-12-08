import Foundation
import Testing
@testable import Dash

/// Front matter read and written in place, and property types guessed from the notes.
struct NotePropertiesTests {
    static let note = """
        ---
        type: Investigations
        status: Open
        owner: sam-ortiz
        date: 2026-11-09
        tags: [latency, p95]
        title: "Checkout: latency spike"
        ---
        # Checkout latency spike

        p99 doubled at 13:10.
        """

    @Test func readsTextListsAndQuotedValues() {
        let (matter, body) = NoteFrontMatter.parse(Self.note)
        #expect(matter.entries.map(\.key) == ["type", "status", "owner", "date", "tags", "title"])
        #expect(matter["tags"] == .list(["latency", "p95"]) && matter["title"] == .text("Checkout: latency spike"))
        #expect(body == "# Checkout latency spike\n\np99 doubled at 13:10.")
        // Block lists ("  - value") read as lists too.
        let block = NoteFrontMatter.parse("---\ntags:\n  - a\n  - \"b c\"\nstatus: Done\n---\nBody").frontMatter
        #expect(block["tags"] == .list(["a", "b c"]) && block["status"] == .text("Done"))
        // No front matter: all body.
        #expect(NoteFrontMatter.parse("# Hi\n").frontMatter.isEmpty && NoteFrontMatter.parse("# Hi\n").body == "# Hi\n")
    }

    @Test func editsKeepOrderOtherKeysAndTheBody() {
        let moved = NoteFrontMatter.setting("status", .text("In review"), in: Self.note)
        let (matter, body) = NoteFrontMatter.parse(moved)
        #expect(matter["status"] == .text("In review") && matter.entries.map(\.key) == ["type", "status", "owner", "date", "tags", "title"])
        #expect(body == NoteFrontMatter.parse(Self.note).body)
        // A colon is quoted on the way out, so the file reads back the same.
        #expect(moved.contains(#"title: "Checkout: latency spike""#))
        let tagged = NoteFrontMatter.setting("ticket", .text("OPS-212"), in: moved)
        #expect(NoteFrontMatter.parse(tagged).frontMatter.entries.last?.key == "ticket")
        // Removing every key removes the block; a note without one gets one.
        var cleared = Self.note
        for key in ["type", "status", "owner", "date", "tags", "title"] { cleared = NoteFrontMatter.setting(key, nil, in: cleared) }
        #expect(cleared == NoteFrontMatter.parse(Self.note).body)
        #expect(NoteFrontMatter.setting("status", .text("Draft"), in: "Body\n") == "---\nstatus: Draft\n---\nBody\n")
        // The renderer's own reader still sees the values.
        #expect(NoteDocument.splitFrontmatter(moved).values["status"] == "In review")
    }

    @Test func typesAreGuessedFromTheValues() {
        let matters = [
            "---\ntype: Meetings\nstatus: Open\nowner: maya-chen\ndate: 2026-11-16\ntags: [standup]\nticket: WEB-475\nsummary: Long text about many things here\n---\n",
            "---\ntype: Decisions\nstatus: Done\ndate: 2026-11-05\ndone: true\nsummary: Another long piece of text that is long\n---\n",
        ].map { NoteFrontMatter.parse($0).frontMatter }
        let definitions = NotePropertyDefinition.inferred(from: matters)
        let types = Dictionary(uniqueKeysWithValues: definitions.map { ($0.key, $0.type) })
        #expect(definitions.map(\.key) == ["type", "status", "owner", "date", "tags", "ticket", "summary", "done"])
        #expect(types["type"] == .select && types["status"] == .select && types["owner"] == .person && types["date"] == .date)
        #expect(types["tags"] == .multiSelect && types["ticket"] == .ticket && types["done"] == .checkbox)
        #expect(definitions.first { $0.key == "status" }?.options == ["Open", "Done"])
        #expect(definitions.first { $0.key == "type" }?.options == ["Decisions", "Meetings"])
        #expect(NotePropertyDefinition.orderedOptions(["Done", "In review", "Draft", "Open"]) == ["Draft", "Open", "In review", "Done"])
        #expect(NotePropertyDefinition.displayName("end_date") == "End date")
        #expect(NoteDate.parse("2026-11-09") != nil && NoteDate.parse("Nov 9") == nil)
    }
}
