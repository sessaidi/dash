import Foundation
import SQLite3
import Testing
@testable import Dash

/// Search vectors are kept at 8 bits: a quarter of the room, the same similarities.
struct KnowledgeVectorTests {
    func random(_ seed: inout UInt64, count: Int = 512) -> [Float] {
        (0..<count).map { _ in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: seed >> 11) % 2000) / 1000 - 1
        }
    }

    @Test func eightBitVectorsKeepTheirSimilarities() {
        var seed: UInt64 = 42
        let query = random(&seed)
        for _ in 0..<50 {
            let other = random(&seed)
            let exact = KnowledgeAnalysis.cosine(query, other)
            let approximate = KnowledgeAnalysis.cosine(KnowledgeVectors.quantize(query), KnowledgeVectors.quantize(other))
            #expect(abs(exact - approximate) < 0.02, "\(exact) vs \(approximate)")
        }
        #expect(KnowledgeVectors.quantize([3, 4]) == [76, 102])
        #expect(KnowledgeVectors.quantize([0, 0]) == [0, 0])
    }

    @Test func vectorsAreStoredAtOneBytePerComponent() async throws {
        let store = try KnowledgeStore(url: nil)
        var seed: UInt64 = 7
        let vector = random(&seed)
        try await store.setVectors(repo: "repo:/r", [(id: "sym:/r/a.swift#renew", hash: "h", vector: vector)], removing: [])
        let stored = try #require(try await store.vectors().first)
        #expect(stored.id == "sym:/r/a.swift#renew" && stored.vector.count == 512 && stored.vector == KnowledgeVectors.quantize(vector))
        #expect(try await store.meta("vectors-format") == KnowledgeVectors.format)
    }

    @MainActor
    @Test func ticketsConceptsAndDocsAreFoundByMeaning() async throws {
        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "vectors-\(UUID())")!, url: nil)
        let store = try #require(knowledge.store)
        try await store.upsert([
            KnowledgeNode(id: "ticket:KAN-123", kind: "ticket", name: "Refund the customer's last payment",
                          signature: "The customer was charged twice for the same month and wants the money back."),
            KnowledgeNode(id: "concept:billing", kind: "concept", name: "Subscription billing", repo: "repo:/r",
                          summary: "Charging customers every month and retrying failed payments."),
            KnowledgeNode(id: "sym:/r/a.swift#Renewal", kind: "symbol", name: "Renewal", repo: "repo:/r", path: "a.swift", language: "struct"),
            KnowledgeNode(id: "sym:/r/a.swift#tmp", kind: "symbol", name: "tmp", repo: "repo:/r", path: "a.swift", language: "variable"),
        ])
        try await KnowledgeAnalysis.embed(repo: "repo:/r", store: store)
        try await KnowledgeAnalysis.embedEntities(store: store)
        #expect(Set(try await store.vectors().map(\.id)) == ["ticket:KAN-123", "concept:billing", "sym:/r/a.swift#Renewal"])
        #expect(try await store.vectorHashes(repo: "").keys.sorted() == ["ticket:KAN-123"])
        #expect(await knowledge.semanticSearch("refund the customer's last payment", limit: 5).first == "ticket:KAN-123")

        // Unchanged text keeps its vector; a ticket that's gone loses it.
        let before = try await store.vectorHashes(repo: "")
        try await KnowledgeAnalysis.embedEntities(store: store)
        #expect(try await store.vectorHashes(repo: "") == before)
        try await store.removeNode("ticket:KAN-123")
        try await KnowledgeAnalysis.embedEntities(store: store)
        #expect(try await store.vectorHashes(repo: "").isEmpty)
    }

    @Test func floatVectorsFromBeforeAreConvertedInPlace() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "knowledge-vectors-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        // A database from before: one node (so opening doesn't migrate), a 32-bit vector.
        do {
            let store = try KnowledgeStore(url: url)
            try await store.upsert([KnowledgeNode(id: "sym:/r/a.swift#renew", kind: "symbol", name: "renew")])
            try await store.run("DELETE FROM meta WHERE key = 'vectors-format'", [])
        }
        var seed: UInt64 = 9
        let vector = random(&seed)
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO vectors(id, repo, hash, vector) VALUES ('sym:/r/a.swift#renew', 'repo:/r', 'h', ?1)", -1, &statement, nil)
        _ = vector.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        #expect(sqlite3_step(statement) == SQLITE_DONE)
        sqlite3_finalize(statement)
        sqlite3_close(db)

        let store = try KnowledgeStore(url: url)
        try await store.prepare()
        let stored = try #require(try await store.vectors().first)
        #expect(stored.vector == KnowledgeVectors.quantize(vector))
        #expect(try await store.meta("vectors-format") == KnowledgeVectors.format)
        // Once only: preparing again leaves the 8-bit vectors alone.
        try await store.prepare()
        #expect(try await store.vectors().first?.vector == stored.vector)
    }
}
