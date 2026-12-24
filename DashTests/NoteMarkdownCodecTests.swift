import Foundation
import Testing
@testable import Dash

/// A note's Markdown to the database's parts (properties, extra front matter lines, body) and
/// back: nothing is lost, and what Dash wrote comes back byte for byte.
struct NoteMarkdownCodecTests {
    private func roundTrips(_ source: String) -> Bool {
        let parts = NoteMarkdownCodec.decode(source)
        return NoteMarkdownCodec.decode(NoteMarkdownCodec.encode(parts)) == parts
    }

    @Test func markdownWithoutFrontMatterIsAllBody() {
        let source = "# Plan\n\n- [ ] Ship it\n\n---\n\nAfter a rule.\n"
        let parts = NoteMarkdownCodec.decode(source)
        #expect(parts == NoteMarkdownParts(properties: [], extraFrontMatter: "", body: source))
        #expect(NoteMarkdownCodec.encode(parts) == source)
    }

    @Test func frontMatterBecomesPropertiesInOrder() {
        let source = "---\nstatus: Open\ntags: [api, \"b, c\"]\nowners:\n  - Ada\n  - Sam\ndue: \"2026-12-31\"\ntitle: \"a: b\"\n---\n# Body\n"
        let parts = NoteMarkdownCodec.decode(source)
        #expect(parts.properties == [NoteProperty("status", .text("Open")), NoteProperty("tags", .list(["api", "b, c"])),
                                     NoteProperty("owners", .list(["Ada", "Sam"])), NoteProperty("due", .text("2026-12-31")),
                                     NoteProperty("title", .text("a: b"))])
        #expect(parts.extraFrontMatter.isEmpty && parts.body == "# Body\n")
        #expect(NoteMarkdownCodec.encode(parts) == "---\nstatus: Open\ntags: [api, \"b, c\"]\nowners: [Ada, Sam]\ndue: 2026-12-31\ntitle: \"a: b\"\n---\n# Body\n")
        #expect(roundTrips(source))
    }

    @Test func linesDashDoesNotModelAreKeptAsWritten() {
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
        let parts = NoteMarkdownCodec.decode(source)
        #expect(parts.properties == [NoteProperty("status", .text("Open")), NoteProperty("tags", .list(["a", "b"]))])
        #expect(parts.extraFrontMatter == "# Owned by the release script\nmeta:\n  team: billing\n\n  tier: 1\nsummary: |\n  First line.\n  Second line.")
        #expect(parts.body == "Body\n")
        #expect(NoteMarkdownCodec.encode(parts) == "---\nstatus: Open\ntags: [a, b]\n" + parts.extraFrontMatter + "\n---\nBody\n")
        #expect(roundTrips(source))
    }

    @Test func aKeyWithoutAValueIsAnEmptyProperty() {
        let parts = NoteMarkdownCodec.decode("---\nstatus:\nowner: Ada\n---\n")
        #expect(parts.properties == [NoteProperty("status", .text("")), NoteProperty("owner", .text("Ada"))])
        #expect(NoteMarkdownCodec.encode(parts) == "---\nstatus:\nowner: Ada\n---\n")
    }

    @Test func blankLinesInsideABlockListLoseNoItem() {
        let parts = NoteMarkdownCodec.decode("---\ntags:\n  - a\n\n  - b\nstatus: Open\n---\n")
        #expect(parts.properties == [NoteProperty("tags", .list(["a", "b"])), NoteProperty("status", .text("Open"))])
        #expect(parts.extraFrontMatter.isEmpty)
    }

    @Test func aRepeatedKeyKeepsItsFirstValueAndTheRestAsLines() {
        let parts = NoteMarkdownCodec.decode("---\nstatus: Open\nstatus: Done\n---\nx")
        #expect(parts.properties == [NoteProperty("status", .text("Open"))])
        #expect(parts.extraFrontMatter == "status: Done")
    }

    @Test func anUnclosedOrLateBlockIsBody() {
        for source in ["---\nstatus: Open\nno end", "\n---\nstatus: Open\n---\n", "Intro\n---\na: b\n---\n"] {
            #expect(NoteMarkdownCodec.decode(source) == NoteMarkdownParts(properties: [], extraFrontMatter: "", body: source))
        }
    }

    @Test func windowsLineEndingsAreReadAsPlainOnes() {
        let parts = NoteMarkdownCodec.decode("---\r\nstatus: Open\r\n---\r\nLine one\r\nLine two\r\n")
        #expect(parts.properties == [NoteProperty("status", .text("Open"))])
        #expect(parts.body == "Line one\nLine two\n")
        #expect(NoteMarkdownCodec.decode("A\r\nB").body == "A\nB")
    }

    @Test func anEmptyBlockGoesAway() {
        let parts = NoteMarkdownCodec.decode("---\n---\nBody")
        #expect(parts == NoteMarkdownParts(properties: [], extraFrontMatter: "", body: "Body"))
        #expect(NoteMarkdownCodec.encode(parts) == "Body")
    }

    @Test func whatDashWroteComesBackByteForByte() {
        var matter = NoteFrontMatter()
        matter.set("status", .text("In review"))
        matter.set("tags", .list(["api", "web, mobile", "#1"]))
        matter.set("owner", .text("- Grace"))
        let written = [
            matter.render(body: "# Plan\n\nSee [[Roadmap]].\n"),
            NoteFrontMatter.setting("status", .text("Open"), in: "Plain body\n"),
            "Just text, no block\n",
            "",
        ]
        for source in written {
            #expect(NoteMarkdownCodec.encode(NoteMarkdownCodec.decode(source)) == source)
        }
    }
}
