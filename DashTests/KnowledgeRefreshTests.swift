import DashKit
import DashKitTesting
import Foundation
import SwiftUI
import Testing
@testable import Dash

/// A refresh where little changed does little: unchanged files aren't read, and the passes over
/// a whole repository run only when something moved.
struct KnowledgeRefreshTests {
    func makeRepo() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "refresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "billing"), withIntermediateDirectories: true)
        try "package billing\n\nfunc Total() int {\n\treturn Sum()\n}\n".write(to: root.appending(path: "billing/total.go"), atomically: true, encoding: .utf8)
        try "package billing\n\nfunc Sum() int {\n\treturn 1\n}\n".write(to: root.appending(path: "billing/sum.go"), atomically: true, encoding: .utf8)
        return root
    }

    @Test func unchangedFilesAreNotReadAgain() async throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        let first = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(first.parsed == 2)
        let stamps = try await store.fileStamps(repo: "repo:" + root.path)
        #expect(stamps.keys.sorted() == ["billing/sum.go", "billing/total.go"])
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: false).parsed == 0)

        // Touched but the same: read once to compare, not parsed; its stamp moves on.
        let sum = root.appending(path: "billing/sum.go")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: sum.path)
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: false).parsed == 0)
        #expect(try await store.fileStamps(repo: "repo:" + root.path)["billing/sum.go"] != stamps["billing/sum.go"])

        // Edited: parsed again.
        try "package billing\n\nfunc Sum() int {\n\treturn 2\n}\n\nfunc Avg() int { return 1 }\n".write(to: sum, atomically: true, encoding: .utf8)
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: false).parsed == 1)
        #expect(try await store.search("Avg").first?.name == "Avg")

        // Removed: its stamp goes with it.
        try FileManager.default.removeItem(at: sum)
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: false).removed == 1)
        #expect(try await store.fileStamps(repo: "repo:" + root.path).keys.sorted() == ["billing/total.go"])
    }
}

extension KnowledgeRefreshTests {
    func git(_ root: URL, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=Ada Lovelace", "-c", "user.email=ada@acme.test", "-c", "commit.gpgsign=false"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }

    @Test func historyIsReadAgainOnlyForANewCommit() async throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, "init", "-q")
        try git(root, "add", ".")
        try git(root, "commit", "-q", "-m", "KAN-123 first")
        let store = try KnowledgeStore(url: nil)
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: true).history)
        #expect(try await store.edgeCounts()["authored"] == 2)
        #expect(!(try await KnowledgeExtension.index(root.path, store: store, history: true).history))

        try "package billing\n\nfunc Sum() int { return 3 }\n".write(to: root.appending(path: "billing/sum.go"), atomically: true, encoding: .utf8)
        try git(root, "commit", "-q", "-am", "KAN-124 second")
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: true).history)
        #expect(try await store.neighbors("ticket:KAN-124", kinds: ["touches"]).count == 1)
    }

    @Test func testLinksAndDirectoriesFollowTheFileList() async throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.edgeCounts()["tests"] == nil)
        try "package billing\n\nfunc TestSum() {}\n".write(to: root.appending(path: "billing/sum_test.go"), atomically: true, encoding: .utf8)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.edgeCounts()["tests"] == 1)
        // The same files: the links aren't rebuilt (a link removed by hand stays removed).
        try await store.removeEdges(source: "code-tests")
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.edgeCounts()["tests"] == nil)
        // A new folder: its directory node comes.
        try FileManager.default.createDirectory(at: root.appending(path: "refunds"), withIntermediateDirectories: true)
        try "package refunds\n\nfunc Refund() {}\n".write(to: root.appending(path: "refunds/refund.go"), atomically: true, encoding: .utf8)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.nodes(kind: "directory", repo: "repo:" + root.path).map(\.path).sorted() == ["billing", "refunds"])
    }
}

/// Tickets handed to the knowledge graph, changed by the test.
@MainActor
private final class TicketSource: DashExtension {
    let id = "tickets"
    let name = "Tickets"
    let systemImage = "ticket"
    var knowledge: [KnowledgeEntity] = []
    func settingsView() -> AnyView { AnyView(EmptyView()) }
    func start(host: any ExtensionContext) {}
}

extension KnowledgeRefreshTests {
    @MainActor
    @Test func knowledgeIsIngestedAgainOnlyWhenItChanged() async throws {
        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "ingest-\(UUID())")!, url: nil)
        let tickets = TicketSource()
        tickets.knowledge = [KnowledgeEntity(id: "ticket:KAN-123", kind: "ticket", title: "Refund total is off", text: "Off by a cent.")]
        let host = try TestHost([knowledge, tickets])
        defer { _ = host }
        knowledge.start(host: host)
        knowledge.stop()
        let store = try #require(knowledge.store)
        #expect(await knowledge.ingestEntities())
        #expect(try await store.node("ticket:KAN-123")?.name == "Refund total is off")
        #expect(!(await knowledge.ingestEntities()))

        tickets.knowledge = [KnowledgeEntity(id: "ticket:KAN-123", kind: "ticket", title: "Refund total is off by a cent", text: "Off by a cent.")]
        #expect(await knowledge.ingestEntities())
        #expect(try await store.node("ticket:KAN-123")?.name == "Refund total is off by a cent")
        #expect(!(await knowledge.ingestEntities()))

        // New code may be what a ticket mentions: read again.
        try await store.setMeta("code-revision", "after a change")
        #expect(await knowledge.ingestEntities())
    }
}

extension KnowledgeRefreshTests {
    @Test func weightsAreWrittenOnlyWhereTheyMoved() async throws {
        let store = try KnowledgeStore(url: nil)
        let callee = KnowledgeNode(id: "sym:/r/a.go#Sum", kind: "symbol", name: "Sum"), caller = KnowledgeNode(id: "sym:/r/b.go#Total", kind: "symbol", name: "Total")
        try await store.upsert([callee, caller])
        try await store.upsert([KnowledgeEdge(src: caller.id, dst: callee.id, kind: "calls", source: "code")])
        #expect(try await store.updateWeights() == 1)
        #expect(try await store.updateWeights() == 0)
        try await store.removeEdges(source: "code")
        #expect(try await store.updateWeights() == 1)
        #expect(try await store.strings("SELECT weight FROM nodes WHERE id = 'sym:/r/a.go#Sum'", []) == ["0.0"])
    }
}
