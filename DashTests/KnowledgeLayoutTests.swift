import Foundation
import Testing
@testable import Dash

/// The knowledge database keeps its bulk small without changing what queries see.
struct KnowledgeLayoutTests {
    @Test func theSourceIndexOnlyHoldsFiledEdgesAndIsUsed() async throws {
        let store = try KnowledgeStore(url: nil)
        #expect(KnowledgeStore.schemaSQL(nil, "x") == nil)
        let plan = try await store.plan("DELETE FROM edges WHERE source = 'file:/r/a.go' AND \(KnowledgeStore.filedSource)")
        #expect(plan.contains("edges_source"), "\(plan)")
    }

    @Test func deletingBySourceStillRemovesTheRightEdges() async throws {
        let store = try KnowledgeStore(url: nil)
        let a = "sym:/r/a.go#A", b = "sym:/r/b.go#B"
        try await store.upsert([KnowledgeNode(id: a, kind: "symbol", name: "A", repo: "repo:/r", path: "a.go"),
                                KnowledgeNode(id: b, kind: "symbol", name: "B", repo: "repo:/r", path: "b.go")])
        try await store.upsert([KnowledgeEdge(src: a, dst: b, kind: "calls", source: "code"),
                                KnowledgeEdge(src: a, dst: b, kind: "handled_by", source: "file:/r/a.go"),
                                KnowledgeEdge(src: "person:ada@acme.test", dst: a, kind: "authored", source: "git"),
                                KnowledgeEdge(src: "ticket:KAN-1", dst: a, kind: "mentions", source: "atlassian")])
        try await store.removeEdges(source: "atlassian")
        try await store.removeEdges(source: "git", repo: "repo:/r")
        #expect(try await store.edgeCounts() == ["calls": 1, "handled_by": 1])
        // A file's extractor edges go with the file.
        try await store.replaceFile(repo: "repo:/r", path: "a.go", nodes: [KnowledgeNode(id: a, kind: "symbol", name: "A", repo: "repo:/r", path: "a.go")], edges: [])
        #expect(try await store.edgeCounts()["handled_by"] == nil)
    }

    @Test func anOlderFullSourceIndexBecomesPartial() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "knowledge-layout-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let store = try KnowledgeStore(url: url)
            try await store.upsert([KnowledgeNode(id: "repo:/r", kind: "repo", name: "r")])
            try await store.exec("DROP INDEX edges_source; CREATE INDEX edges_source ON edges(source)")
        }
        let store = try KnowledgeStore(url: url)
        #expect(try await store.strings("SELECT sql FROM sqlite_master WHERE name = 'edges_source'", []).first?.contains("WHERE") == false)
        try await store.prepare()
        #expect(try await store.strings("SELECT sql FROM sqlite_master WHERE name = 'edges_source'", []).first?.contains("WHERE source NOT IN") == true)
    }
}
