import Foundation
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
