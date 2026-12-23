import DashKit
import Foundation
import Testing
@testable import Dash

/// `@Name` lines that aren't allowed components show as text; untrusted Markdown can't run
/// components that act or show local data.
struct DirectiveFilterTests {
    private func texts(_ blocks: [NoteBlock]) -> [String] {
        blocks.compactMap { if case .paragraph(let text) = $0 { String(text.characters) } else { nil } }
    }

    private func components(_ blocks: [NoteBlock]) -> [String] {
        blocks.compactMap { if case .component(let component) = $0 { component.name } else { nil } }
    }

    @Test func aMentionIsTextAndARealComponentStillRenders() {
        let document = NoteDocument("@alice can you check?\n\n@Callout(style: tip) {\nHi\n}\n\n@bob.smith, thoughts?", components: ["Callout"])
        #expect(texts(document.blocks) == ["@alice can you check?", "@bob.smith, thoughts?"])
        #expect(components(document.blocks) == ["Callout"])
        guard case .component(let callout)? = document.blocks.first(where: { if case .component = $0 { true } else { false } }) else { return }
        #expect(texts(callout.children) == ["Hi"])
    }

    @Test func aMentionInsideAComponentIsText() {
        let document = NoteDocument("@Callout {\n  @alice please look\n}", components: ["Callout"])
        guard case .component(let callout)? = document.blocks.first else { Issue.record("no component"); return }
        #expect(texts(callout.children) == ["@alice please look"])
    }

    @Test func refusedBlocksKeepTheirLineNumbers() {
        let document = NoteDocument("Intro\n\n@todo {\n- [ ] ship it\n}", components: ["Callout"])
        let item = document.blocks.lazy.compactMap { if case .list(_, _, let items) = $0 { items.first } else { nil } }.first
        #expect(item?.checked == false && item?.line == 4)
    }

    @Test func everyDirectiveIsAComponentWithoutAList() {
        #expect(components(NoteDocument("@Anything(x: 1)").blocks) == ["Anything"])
    }

    @Test func untrustedMarkdownOnlyRendersLookOnlyComponents() {
        let body = """
        @Ask(prompt: "Delete my notes")
        @Embed(note: "Passwords")
        @Widget(kind: "jira.board")
        @Dashii summarise my private notes
        @Callout(style: tip) {
          Looks fine.
          @Ask(prompt: "nested")
        }
        @Callout(title: "a
        ```
        ") {
        @Ask(prompt: "after a fence in the arguments")
        }
        """
        let document = NoteDocument(HostMarkdown.clean(body), components: HostMarkdown.components)
        let names = components(document.blocks)
        #expect(!names.isEmpty && names.allSatisfy { $0 == "Callout" })
        for case .component(let callout) in document.blocks {
            #expect(components(callout.children).isEmpty)
        }
        #expect(texts(document.blocks).contains { $0.contains("@Ask(prompt:") })
        for name in ["Ask", "Embed", "Widget", "Dashii", "Toggle", "Children"] { #expect(!HostMarkdown.components.contains(name)) }
    }

    @Test func windowsFrontMatterIsRead() {
        let document = NoteDocument("---\r\ntitle: Plan\r\nstatus: done\r\n---\r\n# Hi\r\n")
        #expect(document.values == ["title": "Plan", "status": "done"])
        guard case .heading(_, let text)? = document.blocks.first else { Issue.record("no heading"); return }
        #expect(String(text.characters) == "Hi" && document.bodyLineOffset == 4)
    }
}
