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

    // MARK: Changes

    @Test func removedFunctionsAndFilesAreReported() async throws {
        let root = try makeRoot([
            "go.mod": "module example.com/app\n",
            "a.go": "package app\n\nfunc Keep() int {\n\treturn 1\n}\nfunc Gone() int {\n\treturn 2\n}\n",
            "b.go": "package app\n\nfunc Other() int {\n\treturn 3\n}\n",
            "c.go": "package app\n\nfunc Use() int {\n\treturn Gone() + Other()\n}\n",
            "d.go": "package app\n\nfunc Moving() int {\n\treturn 4\n}\n\nfunc Stays() {}\n",
        ], commit: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let knowledge = makeKnowledge()
        let store = try #require(knowledge.store)
        knowledge.repositories = [root.path]
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        try write("package app\n\nfunc Keep() int {\n\treturn 1\n}\n", to: "a.go", in: root)
        try FileManager.default.removeItem(at: root.appending(path: "b.go"))
        try write("package app\n\nfunc Use() int {\n\treturn Gone() + Other()\n}\n\nfunc Moving() int {\n\treturn 4\n}\n", to: "c.go", in: root)
        try write("package app\n\nfunc Stays() {}\n", to: "d.go", in: root)

        // Before the graph saw the change, and after it dropped what went.
        for indexed in [false, true] {
            if indexed {
                _ = CodeIndexer.git(root, ["add", "-A"])
                _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
            }
            let changes = try await tool("knowledge_changes", knowledge).run(["repository": .string(root.path)])
            func symbols(_ file: String) -> [String: String] {
                let entry = changes["files"]?.array?.first { $0["file"]?.string == file }
                return Dictionary((entry?["symbols"]?.array ?? []).map { ($0["symbol"]?.string ?? "", $0["change"]?.string ?? "") }, uniquingKeysWith: { a, _ in a })
            }
            #expect(changes["files_changed"] == 4)
            #expect(symbols("a.go") == ["Gone": "removed"])
            #expect(symbols("b.go") == ["Other": "removed"])
            #expect(symbols("c.go") == ["Moving": "added"])
            #expect(symbols("d.go") == ["Moving": "moved"])
            #expect(changes["files"]?.array?.first { $0["file"] == "b.go" }?["deleted"] == true)
            #expect(changes["removed_with_callers"]?.array?.compactMap(\.string) == ["Gone", "Other"], "indexed: \(indexed)")
        }
    }

    @Test func aSignatureChangeIsSeenBeforeTheNextIndex() async throws {
        let root = try makeRoot(["go.mod": "module example.com/app\n", "a.go": "package app\n\nfunc A() {}\n\nfunc B(x int) {\n\tA()\n}\n"], commit: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let knowledge = makeKnowledge()
        knowledge.repositories = [root.path]
        _ = try await KnowledgeExtension.index(root.path, store: try #require(knowledge.store), history: false)
        try write("package app\n\n// One\n// Two\n// Three\n\nfunc A() {}\n\nfunc B(x string) {\n\tA()\n}\n", to: "a.go", in: root)
        let changes = try await tool("knowledge_changes", knowledge).run(["repository": .string(root.path)])
        let symbols = changes["files"]?[0]?["symbols"]?.array ?? []
        #expect(symbols.map { $0["symbol"]?.string } == ["B"] && symbols.first?["change"] == "signature")
    }

    @Test func diffsAreReadByHunk() {
        let diff = "diff --git a/q.sql b/q.sql\n--- a/q.sql\n+++ b/q.sql\n@@ -2 +2 @@\n--- a/old comment\r\n+++ b/new comment\r\n@@ -9,2 +8,0 @@ x\n-a\n-b\n"
            + "diff --git a/gone.go b/gone.go\n--- a/gone.go\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-a\n-b\n"
        #expect(KnowledgeExtension.parseDiff(diff) == [
            .init(old: "q.sql", new: "q.sql", written: [2...2], cuts: [8]),
            .init(old: "gone.go", new: nil, written: [], cuts: [0]),
        ])
        let cut = KnowledgeExtension.FileDiff(old: "a", new: "a", cuts: [5])
        #expect(!cut.touches(3...5) && cut.touches(3...6) && cut.touches(5...8) && !cut.touches(6...8))
    }

    // MARK: Secrets

    @Test func documentsAreMaskedFromTitleToText() async throws {
        let root = try makeRoot([
            "docs/setup.md": "# Setup with api_key=abcd1234efgh\n\n## Use password=hunter2-prod here\n\nSome text about the setup of things.\n",
            "docs/adr/0001.md": "# ADR 1: Keep db_password=hunter2-prod in Vault\n\nStatus: Accepted\n\nThe old value was client_secret=abcd1234efgh.\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.nodes(kind: "decision").count == 1)
        #expect(try await store.nodes(kind: "doc").count == 2)
        let leaks = try await store.query("SELECT id FROM nodes WHERE name || qualified || signature || summary LIKE '%hunter2%' OR name || qualified || signature || summary LIKE '%abcd1234%'")
        #expect(leaks.isEmpty, "\(leaks)")
    }

    // MARK: Queries

    @Test func anEndlessQueryIsStopped() async throws {
        let store = try KnowledgeStore(url: nil)
        try await store.upsert([KnowledgeEdge(src: "a", dst: "b", kind: "calls"), KnowledgeEdge(src: "b", dst: "a", kind: "calls")])
        let endless = "WITH RECURSIVE c(id) AS (SELECT 'a' UNION ALL SELECT e.dst FROM edges e JOIN c ON e.src = c.id) SELECT count(*) AS n FROM c"
        await #expect(throws: KnowledgeStore.StoreError.self) { _ = try await store.query(endless, timeout: .milliseconds(200)) }
        // The store works as before, without a limit left behind.
        let ended = try await store.query(endless.replacingOccurrences(of: "UNION ALL", with: "UNION"), timeout: .seconds(5))
        #expect(ended.first?["n"] == 2)
        #expect(try await store.query("SELECT src FROM edges").count == 2)
    }

    // MARK: What stays in the graph

    @Test func aNewStudyReplacesTheConceptsOfTheLast() async throws {
        let knowledge = makeKnowledge()
        let store = try #require(knowledge.store)
        let a = KnowledgeNode(id: "dir:/r/a", kind: "directory", name: "a", repo: "repo:/r", path: "a")
        let b = KnowledgeNode(id: "dir:/r/b", kind: "directory", name: "b", repo: "repo:/r", path: "b")
        try await store.upsert([a, b])
        func study(_ node: KnowledgeNode, _ concepts: [String]) async throws {
            try await knowledge.save(.init(summary: "S", responsibilities: [], concepts: concepts.map { .init(name: $0, description: $0) }), for: node, store: store)
        }
        try await study(a, ["Billing", "Shared"])
        try await study(b, ["Shared"])
        try await study(a, ["Invoices"])
        #expect(try await store.neighbors(a.id, kinds: ["about"]).map(\.node.name) == ["Invoices"])
        // "Shared" is still b's; "Billing" is nobody's.
        #expect(Set(try await store.nodes(kind: "concept", repo: "repo:/r").map(\.name)) == ["Invoices", "Shared"])
    }

    @Test func aMovedRepositoryKeepsItsDecoratedHandlers() async throws {
        let root = try makeRoot(["app.py": "from flask import Flask\napp = Flask(__name__)\n\n@app.route('/users')\ndef users():\n    return []\n",
                                 "b.py": "def x():\n    return 1\n"])
        let moved = root.deletingLastPathComponent().appending(path: root.lastPathComponent + "-moved")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: moved) }
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        try FileManager.default.moveItem(at: root, to: moved)
        try await store.moveRepository(from: root.path, to: moved.path)
        try write("def x():\n    return 22\n", to: "b.py", in: moved)
        _ = try await KnowledgeExtension.index(moved.path, store: store, history: false)
        #expect(try await store.neighbors("endpoint:GET /users", kinds: ["handled_by"]).map(\.node.id) == ["sym:\(moved.path)/app.py#users"])
    }

    @Test func importsThroughAParentFolderResolve() async throws {
        let root = try makeRoot(["web/app.ts": "import { a } from '../lib/a'\nimport { b } from '..'\nimport { c } from '../../outside'\n", "lib/a.ts": "export const a = 1\n",
                                 "index.ts": "export const b = 1\n", "docs/guide.md": "# Guide\n\nSee [the code](../lib/a.ts) and [all of it](../lib).\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        let imports = try await store.importTargets(repo: "repo:" + root.path)
        #expect(imports["file:\(root.path)/web/app.ts"] == ["file:\(root.path)/lib/a.ts", "file:\(root.path)/index.ts", "pkg:typescript:../../outside"])
        #expect(imports["file:\(root.path)/docs/guide.md"] == ["file:\(root.path)/lib/a.ts", "dir:\(root.path)/lib"])
    }

    @Test func aRenamedModuleKeepsItsImporters() async throws {
        let root = try makeRoot(["src/util.js": "export function helper() { return 1 }\n",
                                 "web/app.ts": "import { helper } from '../src/util'\nexport function run() { return helper() }\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        try FileManager.default.moveItem(at: root.appending(path: "src/util.js"), to: root.appending(path: "src/util.ts"))
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.importTargets(repo: "repo:" + root.path)["file:\(root.path)/web/app.ts"] == ["file:\(root.path)/src/util.ts"])
        #expect(try await store.callees("sym:\(root.path)/web/app.ts#run").map(\.1) == [0.85])
    }
}
