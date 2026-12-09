import Foundation
import SQLite3
import Testing
@testable import Dash

/// Search finds code by the words inside its names and puts exact names first; older databases
/// are migrated in place.
struct KnowledgeSearchTests {
    @Test func namesSplitIntoTheirWords() {
        #expect(KnowledgeWords.subwords("minimumSupportedClientVersion") == ["minimum", "supported", "client", "version"])
        #expect(KnowledgeWords.subwords("HTTPServer") == ["http", "server"])
        #expect(KnowledgeWords.subwords("parse_invoice-total.v2") == ["parse", "invoice", "total", "v", "2"])
        #expect(KnowledgeWords.subwords("OAuth2Token") == ["o", "auth", "2", "token"])
        #expect(KnowledgeWords.subwords("Rechnung prüfen") == ["rechnung", "prüfen"])
        let file = KnowledgeNode(id: "file:/r/Sources/InvoiceExporter.swift", kind: "file", name: "InvoiceExporter.swift", path: "Sources/InvoiceExporter.swift")
        #expect(KnowledgeWords.words(of: file) == "invoice exporter swift")
    }

    func symbol(_ name: String, in file: String = "Billing.swift") -> KnowledgeNode {
        KnowledgeNode(id: "sym:/r/\(file)#\(name)", kind: "symbol", name: name, qualified: name, repo: "repo:/r", path: file, signature: "func \(name)()")
    }

    @Test func wordsInsideNamesAreFound() async throws {
        let store = try KnowledgeStore(url: nil)
        try await store.upsert(["minimumSupportedClientVersion", "clientVersion", "VersionInfo", "HTTPServer", "renderInvoice"].map { symbol($0) })
        #expect(Set(try await store.search("version").map(\.name)) == ["minimumSupportedClientVersion", "clientVersion", "VersionInfo"])
        #expect(Set(try await store.search("client version").map(\.name)) == ["minimumSupportedClientVersion", "clientVersion"])
        // A camelCase word of the query matches its parts too.
        #expect(try await store.search("supportedClient").map(\.name) == ["minimumSupportedClientVersion"])
        #expect(try await store.search("server").map(\.name) == ["HTTPServer"])
    }

    @Test func exactNamesComeFirstIgnoringCaseAndSpaces() async throws {
        let store = try KnowledgeStore(url: nil)
        try await store.upsert([symbol("InvoiceExporterTests"), symbol("InvoiceExporter"), symbol("exportInvoice")])
        #expect(try await store.search("invoice exporter").first?.name == "InvoiceExporter")
        #expect(try await store.search("invoiceexporter").first?.name == "InvoiceExporter")
        #expect(try await store.search("invoice_exporter").first?.name == "InvoiceExporter")
    }

    @Test func anOlderDatabaseIsMigratedInPlace() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "knowledge-old-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        // The schema before the words column: four indexed columns, triggers without words.
        try KnowledgeStore.exec(db, """
            CREATE TABLE nodes(id TEXT PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL, qualified TEXT, repo TEXT, path TEXT,
                line INTEGER, end_line INTEGER, language TEXT, signature TEXT, summary TEXT, url TEXT, hash TEXT,
                source TEXT, updated REAL, summarized REAL);
            CREATE VIRTUAL TABLE nodes_fts USING fts5(name, qualified, signature, summary, content='nodes', content_rowid='rowid', tokenize='unicode61');
            CREATE TRIGGER nodes_ai AFTER INSERT ON nodes BEGIN
                INSERT INTO nodes_fts(rowid, name, qualified, signature, summary) VALUES (new.rowid, new.name, new.qualified, new.signature, new.summary);
            END;
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO nodes(id, kind, name, qualified, repo, path, line, end_line, language, signature, summary, url, hash, source, updated, summarized)
                VALUES ('dir:/r/billing', 'directory', 'billing', 'billing', 'repo:/r', 'billing', 0, 0, '', '', 'Bills customers every month.', '', '', 'code', 0, 1);
            INSERT INTO nodes(id, kind, name, qualified, repo, path, line, end_line, language, signature, summary, url, hash, source, updated, summarized)
                VALUES ('sym:/r/a.swift#renewSubscriptionPlan', 'symbol', 'renewSubscriptionPlan', 'renewSubscriptionPlan', 'repo:/r', 'a.swift', 3, 9, 'swift', 'func renewSubscriptionPlan()', '', '', '', 'code', 0, NULL);
            """)
        sqlite3_close(db)

        let store = try KnowledgeStore(url: url)
        #expect(try await store.node("dir:/r/billing")?.summary == "Bills customers every month.")
        #expect(try await store.search("subscription").map(\.name) == ["renewSubscriptionPlan"])
        #expect(try await store.search("customers").first?.id == "dir:/r/billing")
        #expect(try await store.meta("search-index") == KnowledgeStore.searchIndexVersion)
        // Writes after the migration stay searchable, and opening again doesn't rebuild.
        try await store.upsert([symbol("cancelSubscription")])
        #expect(Set(try await store.search("subscription").map(\.name)) == ["renewSubscriptionPlan", "cancelSubscription"])
        let again = try KnowledgeStore(url: url)
        #expect(try await again.search("cancel").map(\.name) == ["cancelSubscription"])
    }
}
