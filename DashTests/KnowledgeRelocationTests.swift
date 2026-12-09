import DashKitTesting
import Foundation
import Testing
@testable import Dash

/// A clone that moves keeps everything the graph knew about it.
struct KnowledgeRelocationTests {
    @Test func movingARepositoryRewritesEverythingUnderItsPath() async throws {
        let store = try KnowledgeStore(url: nil)
        let old = "/code/billing", new = "/work/billing-api"
        try await store.upsert([
            KnowledgeNode(id: "repo:\(old)", kind: "repo", name: "billing", qualified: "acme/billing-api", repo: "repo:\(old)"),
            KnowledgeNode(id: "dir:\(old)/invoices", kind: "directory", name: "invoices", repo: "repo:\(old)", path: "invoices", summary: "Builds invoices."),
            KnowledgeNode(id: "sym:\(old)/invoices/a.go#Total", kind: "symbol", name: "Total", repo: "repo:\(old)", path: "invoices/a.go"),
            KnowledgeNode(id: "service:repo:\(old):api", kind: "service", name: "billing-api", repo: "repo:\(old)"),
            KnowledgeNode(id: "repo:/code/billing-v2", kind: "repo", name: "billing-v2", repo: "repo:/code/billing-v2"),
            KnowledgeNode(id: "sym:/code/billing-v2/a.go#Total", kind: "symbol", name: "Total", repo: "repo:/code/billing-v2", path: "a.go"),
            KnowledgeNode(id: "ticket:KAN-123", kind: "ticket", name: "Invoice total is off"),
        ])
        try await store.upsert([KnowledgeEdge(src: "ticket:KAN-123", dst: "sym:\(old)/invoices/a.go#Total", kind: "mentions", source: "atlassian"),
                                KnowledgeEdge(src: "service:repo:\(old):api", dst: "dir:\(old)/invoices", kind: "runs", source: "file:\(old)/Dockerfile")])
        try await store.setMeta("indexed:repo:\(old)", "2026-12-09")
        try await store.setVectors(repo: "repo:\(old)", [(id: "sym:\(old)/invoices/a.go#Total", hash: "h", vector: [1, 0])], removing: [])
        try await store.replaceSymbolCalls(repo: "repo:\(old)", path: "\(old)/invoices/a.go", [(id: "sym:\(old)/invoices/a.go#Total", names: ["Sum"])])

        try await store.moveRepository(from: old, to: new)

        #expect(try await store.node("repo:\(new)")?.qualified == "acme/billing-api")
        #expect(try await store.node("dir:\(new)/invoices")?.summary == "Builds invoices.")
        #expect(try await store.node("dir:\(old)/invoices") == nil)
        #expect(try await store.neighbors("sym:\(new)/invoices/a.go#Total", kinds: ["mentions"]).map(\.node.id) == ["ticket:KAN-123"])
        #expect(try await store.neighbors("service:repo:\(new):api", kinds: ["runs"]).first?.edge.source == "file:\(new)/Dockerfile")
        #expect(try await store.meta("indexed:repo:\(new)") == "2026-12-09")
        #expect(try await store.vectors().map(\.id) == ["sym:\(new)/invoices/a.go#Total"])
        #expect(try await store.symbolCalls(repo: "repo:\(new)", calling: ["Sum"]).keys.sorted() == ["sym:\(new)/invoices/a.go#Total"])
        // The sibling whose path starts the same is untouched.
        let sibling = try await store.node("sym:/code/billing-v2/a.go#Total"), siblingRepo = try await store.node("repo:/code/billing-v2")
        #expect(sibling != nil && siblingRepo != nil)
        // Never onto a repository the graph already has.
        await #expect(throws: KnowledgeStore.StoreError.self) { try await store.moveRepository(from: "/code/billing-v2", to: new) }
    }

    @MainActor
    @Test func aRenamedCloneIsFoundByItsOrigin() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "relocate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let clone = root.appending(path: "billing-renamed")
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
        for arguments in [["init", "-q"], ["remote", "add", "origin", "git@github.com:acme/billing-api.git"]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", clone.path] + arguments
            try process.run()
            process.waitUntilExit()
        }
        let other = root.appending(path: "billing-api-tools")
        try FileManager.default.createDirectory(at: other.appending(path: ".git"), withIntermediateDirectories: true)

        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "relocate-\(UUID())")!, url: nil)
        let store = try #require(knowledge.store)
        let old = root.appending(path: "billing").path
        try await store.upsert([KnowledgeNode(id: "repo:\(old)", kind: "repo", name: "billing", qualified: "acme/billing-api", repo: "repo:\(old)")])
        knowledge.repositories = [old]
        await knowledge.relocateMovedRepositories(roots: [root])
        let target = clone.standardizedFileURL.path
        #expect(knowledge.repositories == [target])
        #expect(try await store.node("repo:\(target)") != nil && knowledge.lastError == nil)
    }
}
