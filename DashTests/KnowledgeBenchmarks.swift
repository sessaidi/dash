import DashKit
import DashKitTesting
import Foundation
import Testing
@testable import Dash

/// The knowledge database the benchmark reads (a snapshot), from `DASH_KNOWLEDGE_BENCH_DB`.
enum KnowledgeBenchmarkSnapshot {
    static var url: URL? { ProcessInfo.processInfo.environment["DASH_KNOWLEDGE_BENCH_DB"].map { URL(filePath: $0) } }
}

/// How much the knowledge engine costs on a real graph: time and peak memory of a refresh with
/// nothing or a little changed, the first refresh after an update, search, linking and a cold
/// index. Off unless `DASH_KNOWLEDGE_BENCH_DB` names a snapshot of a knowledge database (run
/// `scripts/knowledge-bench.sh`). Every scenario works on fresh copies of the snapshot;
/// repositories are only read.
@MainActor
@Suite(.serialized, .enabled(if: KnowledgeBenchmarkSnapshot.url != nil))
struct KnowledgeBenchmarks {
    static var snapshot: URL? { KnowledgeBenchmarkSnapshot.url }
    static var runs: Int { Int(ProcessInfo.processInfo.environment["DASH_KNOWLEDGE_BENCH_RUNS"] ?? "") ?? 3 }
    static let folder = FileManager.default.temporaryDirectory.appending(path: "knowledge-bench-\(ProcessInfo.processInfo.processIdentifier)")
    static var results: [String] = []

    /// Generic words people search code for.
    static let queries = ["version", "config", "retry", "user", "token", "cache", "handler", "client", "error", "timeout",
                          "parse", "request", "response", "session", "payment", "event", "queue", "migration", "health", "auth"]

    // MARK: Scenarios

    @Test func benchmark() async throws {
        let snapshot = try #require(Self.snapshot)
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: Self.folder) }
        let repositories = try await KnowledgeStore(url: try copy(snapshot)).repositoryPaths().filter { FileManager.default.fileExists(atPath: $0) }
        let runs = Self.runs
        Self.results = ["| Scenario | Runs | Median | Min | Max | Memory added (peak) |", "|---|---|---|---|---|---|"]

        // An older database brought to the current layout (once per launch after an update).
        try await measure("Convert the database", runs: max(1, runs - 1)) {
            let url = try copy(snapshot)
            return { try await KnowledgeStore(url: url).prepare() }
        }
        let prepared = try copy(snapshot)
        try await KnowledgeStore(url: prepared).prepare()

        // The first refresh after updating: stamps every file, reads history, embeds once.
        try await measure("First refresh after updating", runs: max(1, runs - 1)) {
            let (knowledge, host) = try self.knowledge(at: try copy(prepared), repositories: repositories)
            return { _ = host; await knowledge.refresh() }
        }
        let steady = try copy(prepared)
        do {
            let (knowledge, host) = try self.knowledge(at: steady, repositories: repositories)
            defer { _ = host }
            await knowledge.refresh()
            try await knowledge.store?.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        }

        try await measure("Refresh, nothing changed", runs: runs + 2) {
            let (knowledge, host) = try self.knowledge(at: try copy(steady), repositories: repositories)
            return { _ = host; await knowledge.refresh() }
        }
        for changed in [1, 20] {
            try await measure("Refresh, \(changed) file\(changed == 1 ? "" : "s") changed", runs: runs) {
                let url = try copy(steady)
                try await self.forget(changed, in: url, repositories: repositories)
                let (knowledge, host) = try self.knowledge(at: url, repositories: repositories)
                return { _ = host; await knowledge.refresh() }
            }
        }

        // Search: each query ten times; the median and slowest of all.
        let store = try KnowledgeStore(url: try copy(steady))
        var latencies: [Double] = []
        for _ in 0..<10 {
            for query in Self.queries {
                let start = ContinuousClock.now
                _ = try await store.search(query, limit: 20)
                latencies.append(Self.milliseconds(ContinuousClock.now - start))
            }
        }
        latencies.sort()
        Self.results.append("| Search (\(Self.queries.count) queries × 10) | \(latencies.count) | \(Self.format(latencies[latencies.count / 2])) ms | \(Self.format(latencies[0])) ms | \(Self.format(latencies[latencies.count - 1])) ms (p95 \(Self.format(latencies[latencies.count * 95 / 100])) ms) | — |")

        // By meaning: the first query loads every vector; the next ones reuse them.
        try await measure("Semantic search, first query", runs: runs) {
            let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "bench-\(UUID())")!, url: try copy(steady))
            try await knowledge.store?.prepare()
            return { _ = await knowledge.semanticSearch("retry a failed payment", limit: 20) }
        }
        do {
            let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "bench-\(UUID())")!, url: try copy(steady))
            try await knowledge.store?.prepare()
            _ = await knowledge.semanticSearch("warm up", limit: 1)
            try await measure("Semantic search, next queries", runs: runs * 3) {
                { _ = await knowledge.semanticSearch("where are sessions refreshed", limit: 20) }
            }
        }

        // Linking: what the code graph recognises, then every entity's text scanned.
        try await measure("Mention index and scan", runs: runs) {
            { () async throws in
                let index = try await MentionIndex.load(from: store)
                for kind in ["ticket", "doc", "pr", "note", "meeting"] {
                    for node in try await store.nodes(kind: kind, limit: 100_000) { _ = index.mentions(in: node.name + "\n" + node.signature) }
                }
            }
        }

        // A first index of every repository into an empty graph.
        for (number, path) in repositories.enumerated() {
            let files = try await store.fileHashes(repo: "repo:" + path).count
            try await measure("Cold index, repo \(number + 1) (\(files) files)", runs: 1) {
                let empty = Self.folder.appending(path: "empty-\(UUID().uuidString).sqlite")
                let store = try KnowledgeStore(url: empty)
                return { _ = try await KnowledgeExtension.index(path, store: store, history: true) }
            }
        }

        let report = Self.results.joined(separator: "\n")
        print("KNOWLEDGE BENCHMARK\n" + report)
        if let out = ProcessInfo.processInfo.environment["DASH_KNOWLEDGE_BENCH_OUT"] {
            try report.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }

    // MARK: Helpers

    /// A fresh copy of a database file in the benchmark's folder.
    func copy(_ url: URL) throws -> URL {
        let target = Self.folder.appending(path: UUID().uuidString + ".sqlite")
        try FileManager.default.copyItem(at: url, to: target)
        return target
    }

    /// Knowledge on `url`, started on a test host and stopped (so only `refresh` runs). Keep the
    /// host while it's used: the extension holds it weakly.
    func knowledge(at url: URL, repositories: [String]) throws -> (KnowledgeExtension, TestHost) {
        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "bench-\(UUID())")!, url: url)
        let host = try TestHost([knowledge])
        knowledge.start(host: host)
        knowledge.stop()
        knowledge.repositories = repositories
        return (knowledge, host)
    }

    /// Makes the indexer read `count` files of the largest repository again as if they'd been
    /// edited: their stamps go and their stored hashes no longer match.
    func forget(_ count: Int, in url: URL, repositories: [String]) async throws {
        let store = try KnowledgeStore(url: url)
        var largest: (repo: String, paths: [String]) = ("", [])
        for path in repositories {
            let files = try await store.fileHashes(repo: "repo:" + path).keys.sorted()
            if files.count > largest.paths.count { largest = ("repo:" + path, files) }
        }
        let step = max(1, largest.paths.count / max(count, 1))
        for path in stride(from: 0, to: largest.paths.count, by: step).prefix(count).map({ largest.paths[$0] }) {
            try await store.run("DELETE FROM file_stamps WHERE repo = ?1 AND path = ?2", [largest.repo, path])
            try await store.run("UPDATE nodes SET hash = 'bench' WHERE repo = ?1 AND path = ?2 AND kind = 'file'", [largest.repo, path])
        }
    }

    /// Runs `setup` then times what it returns, `runs` times; records time and peak footprint.
    func measure(_ name: String, runs: Int, _ setup: () async throws -> (() async throws -> Void)) async throws {
        var times: [Double] = [], added: [Double] = [], peaks: [Double] = []
        for _ in 0..<runs {
            let body = try await setup()
            let sampler = FootprintSampler()
            let before = FootprintSampler.footprintMB()
            sampler.start()
            let start = ContinuousClock.now
            try await body()
            let elapsed = ContinuousClock.now - start
            let grew = sampler.stop()
            added.append(grew)
            peaks.append(before + grew)
            times.append(Self.milliseconds(elapsed))
        }
        times.sort()
        added.sort()
        peaks.sort()
        let line = "| \(name) | \(runs) | \(Self.duration(times[times.count / 2])) | \(Self.duration(times[0])) | \(Self.duration(times[times.count - 1])) | +\(Int(added[added.count / 2])) MB (\(Int(peaks[peaks.count / 2])) MB) |"
        print("BENCH " + line)
        Self.results.append(line)
    }

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func format(_ value: Double) -> String { String(format: value < 10 ? "%.2f" : "%.0f", value) }

    static func duration(_ milliseconds: Double) -> String {
        milliseconds < 1000 ? "\(format(milliseconds)) ms" : String(format: "%.2f s", milliseconds / 1000)
    }
}
