import Foundation
import Testing
@testable import Dash

/// A note's Markdown to the database's parts (its front matter as written, the properties read
/// from it, the body) and back: every text comes back byte for byte.
struct NoteMarkdownCodecTests {
    /// Texts that were changed by the earlier codec, and ordinary ones.
    static let texts = [
        "# Plan\n\n- [ ] Ship it\n\n---\n\nAfter a rule.\n",
        "---\nstatus: Open\ntags: [api, \"b, c\"]\nowners:\n  - Ada\n  - Sam\ndue: \"2026-12-31\"\n---\n# Body\n",
        "---\n# Owned by the release script\nstatus: Open\nmeta:\n  team: billing\n\n  tier: 1\nsummary: |\n  First line.\ntags:\n- a\n- b\n---\nBody\n",
        "---\ntags: [a,\n---\nText\n",
        "---\nstatus: \n---\nNext word\n",
        "---\nup: [[Plan]]\n---\n",
        "---\r\nstatus: Open\r\n---\r\nLine one\r\nLine two\r\n",
        "---\nA paragraph between rules.\n\nAnother one.\n---\nTail\n",
        "---\n---\nBody",
        "---\nstatus: Open\nno end",
        "",
        "No block\n",
        "\u{FEFF}---\nstatus: Open\n---\nBody\n",
        "\u{FEFF}No block\n",
    ]

    @Test func aByteOrderMarkBeforeTheBlockKeepsItsProperties() {
        let parts = NoteMarkdownCodec.decode("\u{FEFF}---\nstatus: Open\n---\nBody\n")
        #expect(parts.frontMatter == "\u{FEFF}---\nstatus: Open\n---\n" && parts.body == "Body\n")
        #expect(parts.properties == [NoteProperty("status", .text("Open"))])
        // A property set keeps the mark where it was.
        let set = NoteMarkdownCodec.setting("status", .text("Done"), in: parts)
        #expect(NoteMarkdownCodec.encode(set) == "\u{FEFF}---\nstatus: Done\n---\nBody\n")
        // Removed: the mark goes back before the body. Set on a note with none: before the new block.
        let removed = NoteMarkdownCodec.setting("status", nil, in: parts)
        #expect(removed.frontMatter.isEmpty && removed.body == "\u{FEFF}Body\n")
        let added = NoteMarkdownCodec.setting("status", .text("Open"), in: removed)
        #expect(added.frontMatter.hasPrefix("\u{FEFF}---") && added.body == "Body\n")
    }

    @Test(arguments: texts) func everyTextComesBackByteForByte(_ text: String) {
        #expect(NoteMarkdownCodec.encode(NoteMarkdownCodec.decode(text)) == text)
    }

    @Test func theBlockIsKeptAsWrittenAndItsPropertiesReadFromIt() {
        let source = "---\r\n# kept\r\nstatus: Open\r\ntags: [api, web]\r\nup: [[Plan]]\r\nowners:\r\n  - Ada\r\n---\r\nBody\r\n"
        let parts = NoteMarkdownCodec.decode(source)
        #expect(parts.frontMatter == "---\r\n# kept\r\nstatus: Open\r\ntags: [api, web]\r\nup: [[Plan]]\r\nowners:\r\n  - Ada\r\n---\r\n")
        #expect(parts.body == "Body\r\n")
        #expect(parts.properties == [NoteProperty("status", .text("Open")), NoteProperty("tags", .list(["api", "web"])),
                                     NoteProperty("up", .text("[[Plan]]")), NoteProperty("owners", .list(["Ada"]))])
    }

    @Test func aBlockWhoseLinesArentFrontMatterIsBody() {
        for source in ["---\nA paragraph between rules.\n\nAnother one.\n---\nTail\n", "---\n---\nBody", "---\n* a bullet\n---\n"] {
            let parts = NoteMarkdownCodec.decode(source)
            #expect(parts.frontMatter.isEmpty && parts.properties.isEmpty && parts.body == source)
        }
    }

    @Test func anUnclosedOrLateBlockIsBody() {
        for source in ["---\nstatus: Open\nno end", "\n---\nstatus: Open\n---\n", "Intro\n---\na: b\n---\n"] {
            #expect(NoteMarkdownCodec.decode(source) == NoteMarkdownParts(frontMatter: "", body: source))
        }
    }
}
