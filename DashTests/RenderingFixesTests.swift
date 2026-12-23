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
}
