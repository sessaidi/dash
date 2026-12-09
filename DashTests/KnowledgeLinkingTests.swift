import DashKit
import Foundation
import Testing
@testable import Dash

/// Tickets, PRs, notes, meetings and docs connect to the code they name; the same person seen
/// by git and by a meeting is one person.
struct KnowledgeLinkingTests {
    @Test func codeNamesAndPathsAreRecognised() {
        #expect(MentionIndex.isDistinctive("InvoiceExporter") && MentionIndex.isDistinctive("parse_invoice") && MentionIndex.isDistinctive("renewSubscription"))
        #expect(!MentionIndex.isDistinctive("refund") && !MentionIndex.isDistinctive("Invoices") && !MentionIndex.isDistinctive("aB"))
        #expect(MentionIndex.endpointPath("/v1/invoices/42?expand=lines") == "/v1/invoices/{}")
        #expect(MentionIndex.endpointPath("/v1/invoices/42.") == "/v1/invoices/{}")
        #expect(MentionIndex.endpointPath("/v1/users/:id/cards/{card}") == "/v1/users/{}/cards/{}")
        #expect(MentionIndex.endpointPath("/v1/orders/5b1c2d3e-0000-4000-8000-123456789abc") == "/v1/orders/{}")
    }

    func graph() async throws -> KnowledgeStore {
        let store = try KnowledgeStore(url: nil)
        func symbol(_ name: String, _ path: String) -> KnowledgeNode {
            KnowledgeNode(id: "sym:/r/\(path)#\(name)", kind: "symbol", name: name, qualified: name, repo: "repo:/r", path: path)
        }
        func file(_ path: String) -> KnowledgeNode {
            KnowledgeNode(id: "file:/r/\(path)", kind: "file", name: (path as NSString).lastPathComponent, repo: "repo:/r", path: path)
        }
        try await store.upsert([
            symbol("InvoiceExporter", "Sources/Billing/InvoiceExporter.swift"),
            symbol("renewSubscription", "billing/renew.go"), symbol("renewSubscription", "legacy/renew.go"),
        ] + (1...4).map { symbol("handleRequest", "handlers/h\($0).go") } + [
            file("internal/billing/invoices.go"), file("cmd/server/main.go"), file("tools/main.go"), file("docs/RUNBOOK.md"), file("ops/RUNBOOK.md"),
            KnowledgeNode(id: "endpoint:GET /v1/invoices/{}", kind: "endpoint", name: "GET /v1/invoices/{}"),
            KnowledgeNode(id: "endpoint:POST /v1/invoices", kind: "endpoint", name: "POST /v1/invoices"),
            KnowledgeNode(id: "table:invoice_lines", kind: "table", name: "invoice_lines"),
            KnowledgeNode(id: "table:users", kind: "table", name: "users"),
            KnowledgeNode(id: "service:billing-api", kind: "service", name: "billing-api"),
        ])
        return store
    }

    @Test func ticketsLinkToTheCodeTheyName() async throws {
        let store = try await graph()
        let mentions = try await MentionIndex.load(from: store)
        let ticket = KnowledgeEntity(id: "ticket:KAN-123", kind: "ticket", title: "InvoiceExporter drops lines",
                                     text: """
                                         Seen in internal/billing/invoices.go when calling GET /v1/invoices/42. The invoice_lines rows
                                         are missing in billing-api, and renewSubscription retries. users look fine; handleRequest is
                                         everywhere; main.go and RUNBOOK.md too, but ops/RUNBOOK.md says more. Check `users` as well.
                                         """)
        let plain = KnowledgeEntity(id: "ticket:KAN-124", kind: "ticket", title: "Some users can't pay", text: "Refund totals are wrong for users.")
        try await KnowledgeLinker.ingest([ticket, plain], source: "atlassian", into: store, mentions: mentions)

        let linked = try await store.neighbors("ticket:KAN-123", kinds: ["mentions"]).filter { !$0.incoming }
        let weights = Dictionary(uniqueKeysWithValues: linked.map { ($0.node.id, $0.edge.weight) })
        #expect(weights["sym:/r/Sources/Billing/InvoiceExporter.swift#InvoiceExporter"] == 0.8)
        #expect(weights["file:/r/internal/billing/invoices.go"] == 1.0)
        #expect(weights["endpoint:GET /v1/invoices/{}"] == 0.9 && weights["endpoint:POST /v1/invoices"] == nil)
        #expect(weights["table:invoice_lines"] == 0.6 && weights["service:billing-api"] == 0.6 && weights["table:users"] == 0.8)
        #expect(weights["sym:/r/billing/renew.go#renewSubscription"] == 0.5 && weights["sym:/r/legacy/renew.go#renewSubscription"] == 0.5)
        // Too common to mean one thing: a name four symbols share, a bare file name two files share.
        #expect(!weights.keys.contains { $0.contains("handleRequest") || $0.hasSuffix("main.go") || $0 == "file:/r/docs/RUNBOOK.md" })
        #expect(weights["file:/r/ops/RUNBOOK.md"] == 1.0)
        // A plain word isn't a table.
        #expect(try await store.neighbors("ticket:KAN-124", kinds: ["mentions"]).filter { !$0.incoming }.isEmpty)

        // Seen from the code: the ticket that names it.
        let fromCode = try await store.neighbors("file:/r/internal/billing/invoices.go", kinds: ["mentions"]).filter(\.incoming)
        #expect(fromCode.map(\.node.id) == ["ticket:KAN-123"])
        // Ingesting again replaces the links rather than adding to them.
        try await KnowledgeLinker.ingest([plain], source: "atlassian", into: store, mentions: mentions)
        #expect(try await store.neighbors("file:/r/internal/billing/invoices.go", kinds: ["mentions"]).isEmpty)
    }

    @Test func theSamePersonFromGitAndAMeetingIsOne() async throws {
        let store = try KnowledgeStore(url: nil)
        try await store.upsert([KnowledgeNode(id: "person:ada@acme.test", kind: "person", name: "Ada Lovelace", source: "git"),
                                KnowledgeNode(id: "person:grace@acme.test", kind: "person", name: "Grace Hopper", source: "git")])
        let meeting = KnowledgeEntity(id: "meeting:1", kind: "meeting", title: "Billing sync",
                                      links: [KnowledgeLink(to: "person:Adá  lovelace", kind: "attended_by"), KnowledgeLink(to: "person:ada", kind: "attended_by")])
        try await KnowledgeLinker.ingest([meeting], source: "zoom", into: store)
        try await KnowledgeLinker.linkPeople(in: store)

        let same = try await store.neighbors("person:Adá  lovelace", kinds: ["same_as"])
        #expect(same.map(\.node.id) == ["person:ada@acme.test"] && same.first?.incoming == false)
        #expect(try await store.neighbors("person:ada", kinds: ["same_as"]).isEmpty)
        #expect(try await store.neighbors("person:grace@acme.test", kinds: ["same_as"]).isEmpty)
        #expect(KnowledgeLinker.normalizedName("Adá  LOVELACE-Byron") == "ada lovelace byron")
        // Again: the links are replaced, not doubled.
        try await KnowledgeLinker.linkPeople(in: store)
        #expect(try await store.edgeCounts()["same_as"] == 1)
    }
}
