import DashKit
import DashKitTesting
import Foundation
import SwiftUI
import Testing
@testable import Dash

/// The graph stays right as repositories and sources come and go: a removed repository leaves
/// nothing behind, one source's clean-up keeps what others link to, and look-alikes of tickets
/// and people aren't taken for them.
struct KnowledgeUpkeepTests {
    func makeRepo() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "upkeep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "billing"), withIntermediateDirectories: true)
        try "package billing\n\nfunc Sum() int {\n\treturn 1\n}\n".write(to: root.appending(path: "billing/sum.go"), atomically: true, encoding: .utf8)
        try "package billing\n\nfunc TestSum() {}\n".write(to: root.appending(path: "billing/sum_test.go"), atomically: true, encoding: .utf8)
        return root
    }

    @Test func aRemovedRepositoryLeavesNoBookkeeping() async throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        let repo = "repo:" + root.path
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.edgeCounts()["tests"] == 1)

        // Added again: indexed from scratch, its test links too.
        try await store.removeRepo(repo)
        #expect(try await store.meta("files:" + repo) == nil)
        #expect(try await store.meta("indexed:" + repo) == nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.edgeCounts()["tests"] == 1)

        // Every per-repository key goes, a sibling's and the graph's own stay.
        for prefix in ["files", "history", "calls-v2", CodeExtractors.version, "analysis-v1", "embed-v2", "indexed", "indexing"] {
            try await store.setMeta(prefix + ":repo:/code/billing", "1")
        }
        try await store.setMeta("files:repo:/code/billing-v2", "1")
        try await store.setMeta("files:repo:/other/code/billing", "1")
        try await store.removeRepo("repo:/code/billing")
        #expect(try await store.metaKeys(prefix: "").filter { $0.hasSuffix("/code/billing") } == ["files:repo:/other/code/billing"])
        #expect(try await store.meta("files:repo:/code/billing-v2") == "1")
        #expect(try await store.meta("code-revision") != nil)

        // A clone that moves into the removed one's path follows without colliding.
        try await store.upsert([KnowledgeNode(id: "repo:/code/billing-api", kind: "repo", name: "billing-api", repo: "repo:/code/billing-api")])
        try await store.setMeta("files:repo:/code/billing-api", "a.go")
        try await store.setMeta("files:repo:/code/billing", "1")
        try await store.removeRepo("repo:/code/billing")
        try await store.moveRepository(from: "/code/billing-api", to: "/code/billing")
        #expect(try await store.meta("files:repo:/code/billing") == "a.go")
    }
}
