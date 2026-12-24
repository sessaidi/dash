import Foundation
import Testing
@testable import Dash

/// Indexing leaves the Mac to the user: it rests as it works, and in the background it stays there.
@MainActor
struct KnowledgePaceTests {
    @Test func restsAsLongAsItWorked() async {
        #expect(KnowledgePace.rest(after: .milliseconds(300), lowPower: false) == .milliseconds(300))
        #expect(KnowledgePace.rest(after: .milliseconds(300), lowPower: true) == .milliseconds(600))
        #expect(KnowledgePace.rest(after: .seconds(30), lowPower: false) == .seconds(2))
        #expect(KnowledgePace.isHot(.serious) && KnowledgePace.isHot(.critical) && !KnowledgePace.isHot(.fair) && !KnowledgePace.isHot(.nominal))
        // Short work goes straight on.
        var pace = KnowledgePace()
        let clock = ContinuousClock()
        #expect(await clock.measure { for _ in 0..<1_000 { await pace.breathe() } } < KnowledgePace.stretch)
    }

    /// The priority the extractors run at, seen from inside an index.
    private final class Probe: CodeExtractor, @unchecked Sendable {
        let name = "probe"
        var priority: TaskPriority?
        func accepts(path: String, language: String) -> Bool { true }
        func extract(_ file: ExtractionInput) -> Extraction { priority = Task.currentPriority; return Extraction() }
    }

    @Test func aBackgroundRefreshIndexesInTheBackground() async throws {
        let root = try makeFixtureRepo(["a.go": "package a\n\nfunc A() {}\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil), probe = Probe()
        let done = AsyncStream<Void>.makeStream()
        // As the loop does; nothing waits for the task itself, which would raise it.
        Task(priority: .background) { @MainActor in
            _ = try? await KnowledgeExtension.index(root.path, store: store, history: false, extractors: [probe])
            done.continuation.finish()
        }
        for await _ in done.stream {}
        #expect(probe.priority == .background)
    }
}
