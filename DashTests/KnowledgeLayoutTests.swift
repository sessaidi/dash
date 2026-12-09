import Foundation
import Testing
@testable import Dash

/// The knowledge database keeps its bulk small without changing what queries see.
struct KnowledgeLayoutTests {
    @Test func theSourceIndexOnlyHoldsFiledEdgesAndIsUsed() async throws {
        let store = try KnowledgeStore(url: nil)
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

    @Test func callsByNameAreKeptWithoutTheRepositoryPath() async throws {
        let store = try KnowledgeStore(url: nil)
        try await store.replaceSymbolCalls(repo: "repo:/code/billing", path: "/code/billing/a.go",
                                           [(id: "sym:/code/billing/a.go#Renew", names: ["Charge", "Log"]), (id: "sym:/code/billing/a.go#Cancel", names: ["Log"])])
        try await store.replaceSymbolCalls(repo: "repo:/code/billing", path: "/code/billing/b.go", [(id: "sym:/code/billing/b.go#Charge", names: ["Log"])])
        #expect(try await store.strings("SELECT src FROM calls ORDER BY src, name", []) == ["a.go#Cancel", "a.go#Renew", "a.go#Renew", "b.go#Charge"])
        let callers = try await store.symbolCalls(repo: "repo:/code/billing", calling: ["Charge"])
        #expect(callers == ["sym:/code/billing/a.go#Renew": ["Charge", "Log"]])
        // Dashii's SQL still sees full ids.
        #expect(try await store.strings("SELECT src FROM symbol_calls WHERE name = 'Charge'", []) == ["sym:/code/billing/a.go#Renew"])
        try await store.removeSymbolCalls(repo: "repo:/code/billing", path: "/code/billing/a.go")
        #expect(Set(try await store.symbolCalls(repo: "repo:/code/billing", calling: ["Log"]).keys) == ["sym:/code/billing/b.go#Charge"])
        #expect(try await store.symbolCalls(repo: "repo:/elsewhere", calling: ["Log"]).isEmpty)
        try await store.removeRepo("repo:/code/billing")
        #expect(try await store.strings("SELECT count(*) FROM calls", []) == ["0"])
    }

    @Test func anOlderCallsTableIsConvertedInPlace() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "knowledge-calls-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let store = try KnowledgeStore(url: url)
            try await store.upsert([KnowledgeNode(id: "repo:/code/billing", kind: "repo", name: "billing")])
            try await store.exec("""
                DROP VIEW symbol_calls;
                CREATE TABLE symbol_calls(src TEXT NOT NULL, name TEXT NOT NULL, repo TEXT NOT NULL, PRIMARY KEY(src, name)) WITHOUT ROWID;
                CREATE INDEX symbol_calls_name ON symbol_calls(repo, name);
                INSERT INTO symbol_calls VALUES ('sym:/code/billing/a.go#Renew', 'Charge', 'repo:/code/billing'),
                                                ('sym:/code/billing/a.go#Renew', 'Log', 'repo:/code/billing');
                """)
        }
        let store = try KnowledgeStore(url: url)
        try await store.prepare()
        #expect(try await store.strings("SELECT src FROM calls", []) == ["a.go#Renew", "a.go#Renew"])
        #expect(try await store.symbolCalls(repo: "repo:/code/billing", calling: ["Charge"]) == ["sym:/code/billing/a.go#Renew": ["Charge", "Log"]])
        #expect(try await store.strings("SELECT type FROM sqlite_master WHERE name = 'symbol_calls'", []) == ["view"])
    }

    @Test func freedSpaceGoesBackToTheDisk() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "knowledge-vacuum-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        func size() -> Int { ["", "-wal"].reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: url.path + $1)[.size] as? Int) ?? 0) } }
        // A database made before incremental auto-vacuum.
        do {
            let store = try KnowledgeStore(url: url)
            try await store.exec("PRAGMA auto_vacuum = NONE; VACUUM;")
            try await store.upsert((0..<3000).map { KnowledgeNode(id: "sym:/r/f\($0).go#F", kind: "symbol", name: "F\($0)", signature: String(repeating: "x", count: 400)) })
        }
        let store = try KnowledgeStore(url: url)
        #expect(try await store.strings("PRAGMA auto_vacuum", []) == ["0"])
        try await store.prepare()
        #expect(try await store.strings("PRAGMA auto_vacuum", []) == ["2"])
        try await store.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let full = size()
        try await store.exec("DELETE FROM nodes")
        try await store.reclaim()
        try await store.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(try await store.strings("PRAGMA freelist_count", []) == ["0"])
        #expect(size() < full / 2, "\(size()) of \(full)")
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
