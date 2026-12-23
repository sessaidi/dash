import DashKit
import Foundation
import Testing
@testable import Dash

/// What the knowledge tools answer about questions, packages, deletions and endless queries, and
/// what the graph keeps after a study, a move or a rename.
@MainActor
struct KnowledgeCoreFixesTests {
    func makeRoot(_ files: [String: String], commit: Bool = false) throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "dash-core-\(UUID().uuidString.prefix(8))")
        for (path, text) in files { try write(text, to: path, in: root) }
        if commit {
            for arguments in [["init", "-q", "-b", "main"], ["add", "-A"],
                              ["-c", "user.email=t@x.io", "-c", "user.name=T", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "init"]] {
                _ = CodeIndexer.git(root, arguments)
            }
        }
        return root
    }

    func write(_ text: String, to path: String, in root: URL) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func makeKnowledge() -> KnowledgeExtension { KnowledgeExtension(defaults: UserDefaults(suiteName: "core-\(UUID())")!, url: nil) }

    func tool(_ name: String, _ knowledge: KnowledgeExtension) throws -> DashiiTool { try #require(knowledge.tools.first { $0.name == name }) }

    // MARK: Questions

    @Test func aPlainQuestionFindsWhatItIsAbout() async throws {
        let knowledge = makeKnowledge()
        let store = try #require(knowledge.store)
        try await store.upsert([
            KnowledgeNode(id: "dir:/r/renewal", kind: "directory", name: "renewal", qualified: "renewal", repo: "repo:/r", path: "renewal",
                          summary: "Handles subscription renewal: charges the card and extends the subscription."),
            KnowledgeNode(id: "dir:/r/video", kind: "directory", name: "video", qualified: "video", repo: "repo:/r", path: "video", summary: "Plays videos."),
        ])
        for question in ["How does subscription renewal work?", "Where do we renew a subscription?", "what handles subscription renewal"] {
            let context = try await tool("knowledge_context", knowledge).run(["question": .string(question)])
            #expect(context["matches"]?[0]?["id"] == "dir:/r/renewal", "\(question)")
            let found = try await tool("knowledge_search", knowledge).run(["query": .string(question)])
            #expect(found.array?.contains { $0["id"] == "dir:/r/renewal" } == true, "\(question)")
        }
        // Outside a question every word still has to match.
        #expect(try await store.search("subscription video").isEmpty)
        #expect(KnowledgeWords.subject(of: ["Where", "is", "it"]) == ["Where", "is", "it"])
    }

    // MARK: Impact

    @Test func theImportersOfAGoFileAreItsPackages() async throws {
        let root = try makeRoot([
            "go.mod": "module example.com/app\n",
            "store/store.go": "package store\n\nfunc Load() int { return 1 }\n",
            "api/api.go": "package api\n\nimport \"example.com/app/store\"\n\nfunc Get() int { return store.Load() }\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let knowledge = makeKnowledge()
        _ = try await KnowledgeExtension.index(root.path, store: try #require(knowledge.store), history: false)
        for id in ["file:\(root.path)/store/store.go", "sym:\(root.path)/store/store.go#Load"] {
            let impact = try await tool("knowledge_impact", knowledge).run(["id": .string(id)])
            #expect(impact["importers"]?.array?.compactMap { $0["path"]?.string } == ["api/api.go"])
        }
    }
}
