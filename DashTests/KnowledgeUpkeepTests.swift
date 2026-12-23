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

    @Test func aPrunedEntityOthersMentionStaysAsAPlaceholder() async throws {
        let store = try KnowledgeStore(url: nil)
        let tickets = [KnowledgeEntity(id: "ticket:KAN-123", kind: "ticket", title: "Refund total is off", text: "Off by a cent."),
                       KnowledgeEntity(id: "ticket:KAN-124", kind: "ticket", title: "Unrelated", text: "")]
        let pr = KnowledgeEntity(id: "pr:acme/billing#7", kind: "pr", title: "Fix the refund total", text: "Fixes KAN-123.")
        try await KnowledgeLinker.ingest(tickets, source: "atlassian", into: store)
        try await KnowledgeLinker.ingest([pr], source: "github", into: store)

        // The tickets leave Jira's list: the one the PR names stays, with the PR's link.
        try await KnowledgeLinker.ingest([], source: "atlassian", into: store)
        let ticket = try #require(try await store.node("ticket:KAN-123"))
        #expect(ticket.source == "link" && ticket.signature.isEmpty)
        #expect(try await store.neighbors("ticket:KAN-123", kinds: ["mentions"]).map(\.node.id) == ["pr:acme/billing#7"])
        #expect(try await store.node("ticket:KAN-124") == nil)
        // Back in the list: the full ticket again.
        try await KnowledgeLinker.ingest(tickets, source: "atlassian", into: store)
        #expect(try await store.node("ticket:KAN-123")?.name == "Refund total is off")
        #expect(try await store.neighbors("ticket:KAN-123", kinds: ["mentions"]).count == 1)
    }

    @Test func standardsAreNotTickets() {
        let text = "Use UTF-8, SHA-256 and AES-256; dates are ISO-8601 (RFC-3339, see RFC-7231); fixes CVE-2024 and KAN-12, MD-5, TLS-13."
        #expect(KnowledgeLinker.ticketKeys(in: text) == ["KAN-12"])
        #expect(KnowledgeLinker.ticketKeys(in: "ESC-4 and OPS-3") == ["ESC-4", "OPS-3"])
        // Short prefixes are tickets unless the number is the standard's.
        #expect(KnowledgeLinker.ticketKeys(in: "PS-123, ES-42, MD-12 and PEP-1001; PS-256, ES-2015, SSL-3, PEP-8") == ["PS-123", "ES-42", "MD-12", "PEP-1001"])
    }

    @Test func placeholderNamesStayApartAndOnePersonsAddressesMerge() async throws {
        let store = try KnowledgeStore(url: nil)
        func person(_ id: String, _ name: String, _ source: String) -> KnowledgeNode {
            KnowledgeNode(id: "person:" + id, kind: "person", name: name, source: source)
        }
        try await store.upsert([
            person("a@acme.test", "Your Name", "git"), person("b@acme.test", "Your Name", "git"),
            person("former-1", "Former user", "atlassian"), person("former-2", "Former user", "atlassian"),
            person("renovate@acme.test", "Renovate Bot", "git"), person("renovate", "Renovate Bot", "github"),
            // One person committing from a work and a personal address, and in meetings.
            person("sam.smith@acme.test", "Sam Smith", "git"), person("ssmith@other.test", "Sam Smith", "git"), person("Sam Smith", "Sam Smith", "zoom"),
            // One person with a work and a GitHub address.
            person("ada@acme.test", "Ada Lovelace", "git"), person("123+ada@users.noreply.github.com", "Ada Lovelace", "git"),
            person("Ada Lovelace", "Ada Lovelace", "zoom"),
        ])
        try await KnowledgeLinker.linkPeople(in: store)

        let edges = try await store.strings("SELECT src || ' > ' || dst FROM edges WHERE kind = 'same_as' ORDER BY src", [])
        #expect(edges == ["person:Ada Lovelace > person:123+ada@users.noreply.github.com",
                          "person:Sam Smith > person:sam.smith@acme.test",
                          "person:ada@acme.test > person:123+ada@users.noreply.github.com",
                          "person:ssmith@other.test > person:sam.smith@acme.test"])
        #expect(KnowledgeLinker.login(of: "Ada+work@Acme.test") == "ada")
    }
}

/// Tickets handed to the knowledge graph by an extension the test turns off.
@MainActor
private final class UpkeepTickets: DashExtension {
    let id = "upkeep-tickets"
    let name = "Tickets"
    let systemImage = "ticket"
    var knowledge: [KnowledgeEntity] = [KnowledgeEntity(id: "ticket:OPS-7", kind: "ticket", title: "Rotate keys", text: "")]
    func settingsView() -> AnyView { AnyView(EmptyView()) }
    func start(host: any ExtensionContext) {}
}

extension KnowledgeUpkeepTests {
    @MainActor
    @Test func aTurnedOffExtensionsEntitiesGo() async throws {
        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "upkeep-\(UUID())")!, url: nil)
        let tickets = UpkeepTickets()
        let host = try TestHost([knowledge, tickets])
        knowledge.start(host: host)
        knowledge.stop()
        let store = try #require(knowledge.store)
        #expect(await knowledge.ingestEntities())
        #expect(try await store.node("ticket:OPS-7") != nil)

        host.disabled.insert(tickets.id)
        #expect(await knowledge.ingestEntities())
        #expect(try await store.node("ticket:OPS-7") == nil)
        #expect(try await store.meta("ingest:" + tickets.id) == nil)
        #expect(!(await knowledge.ingestEntities()))

        // Turned on again: read afresh.
        host.disabled.remove(tickets.id)
        #expect(await knowledge.ingestEntities())
        #expect(try await store.node("ticket:OPS-7")?.name == "Rotate keys")
    }

    @MainActor
    @Test func aRepositoryRemovedWhileItIsIndexedStaysRemoved() async throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "upkeep-\(UUID())")!, url: nil)
        let store = try #require(knowledge.store)
        knowledge.readHistory = false
        knowledge.repositories = [root.path]
        let refresh = Task { await knowledge.refresh() }
        while !knowledge.status.hasPrefix("Indexing") { await Task.yield() }
        knowledge.removeRepository(root.path)
        await refresh.value
        #expect(try await store.node("repo:" + root.path) == nil)
        #expect(try await store.repositoryPaths().isEmpty)
        #expect(try await store.meta("indexed:repo:" + root.path) == nil)
    }
}
