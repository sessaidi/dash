import DashKit
import Foundation
import Testing
@testable import Dash

/// Indexing keeps the graph right when a run stops halfway, when a supertype moves, when a file's
/// meaning depends on another file, and with remotes, diffs and vectors that aren't the usual ones.
struct KnowledgeIndexingFixesTests {
    // MARK: Kubernetes names

    @Test func longHelmMetadataParsesQuickly() {
        let labels = (1...20).map { "    label\($0): value-\($0)" }.joined(separator: "\n")
        // A name the pattern can't take (quotes inside a template): the kind stands for it.
        let unmatched = "apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  labels:\n\(labels)\n  name: {{ include \"chart.fullname\" . }}\nspec:\n  replicas: 1\n"
        // A templated name it can take.
        let templated = "apiVersion: v1\nkind: Service\nmetadata:\n  annotations:\n\(labels)\n  name: {{ .Release.Name }}-api\nspec:\n  ports: []\n"
        let clock = ContinuousClock()
        var parsed: [ParsedFile] = []
        let elapsed = clock.measure {
            parsed = [StructuredParser.parse(unmatched, language: "yaml"), StructuredParser.parse(templated, language: "yaml")]
        }
        #expect(elapsed < .seconds(1))
        #expect(parsed[0].symbols.first?.name == "Deployment" && parsed[0].symbols.first?.kind == "k8s.Deployment")
        #expect(parsed[1].symbols.first?.name == "{{ .Release.Name }}-api")
        #expect(StructuredParser.parse("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  labels:\n    app: x\n  name: settings\n", language: "yaml").symbols.first?.name == "settings")
        // Windows line endings keep the name.
        #expect(StructuredParser.parse("apiVersion: v1\r\nkind: ConfigMap\r\nmetadata:\r\n  labels:\r\n    app: x\r\n  name: settings\r\n", language: "yaml").symbols.first?.name == "settings")
    }

    // MARK: Interrupted runs

    @Test func anInterruptedRunParsesEverythingAgain() async throws {
        let root = try makeFixtureRepo([
            "billing/total.go": "package billing\n\nfunc Total() int {\n\treturn Sum()\n}\n",
            "billing/sum.go": "package billing\n\nfunc Sum() int {\n\treturn 1\n}\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        let repo = "repo:" + root.path
        let total = "sym:\(root.path)/billing/total.go#Total"
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: false).parsed == 2)
        #expect(try await store.meta("indexing:" + repo) == nil)
        #expect(try await store.callees(total).map(\.0) == ["sym:\(root.path)/billing/sum.go#Sum"])

        // A run that wrote the files and stopped before the calls: its marker is still there.
        try await store.setMeta("indexing:" + repo, "1")
        try await store.run("DELETE FROM edges WHERE kind = 'calls'", [])
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: false).parsed == 2)
        #expect(try await store.callees(total).map(\.0) == ["sym:\(root.path)/billing/sum.go#Sum"])
        #expect(try await store.meta("indexing:" + repo) == nil)
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: false).parsed == 0)
    }

    // MARK: Inheritance

    @Test func aSubclassFollowsItsBaseToAnotherFile() async throws {
        let root = try makeFixtureRepo([
            "Base.swift": "class Base {}\n",
            "Circle.swift": "final class Circle: Base {\n    func area() -> Double { 0 }\n}\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        let circle = "sym:\(root.path)/Circle.swift#Circle"
        func supertypes() async throws -> [String] {
            try await store.strings("SELECT dst FROM edges WHERE src = ?1 AND kind = 'inherits'", [circle])
        }
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await supertypes() == ["sym:\(root.path)/Base.swift#Base"])

        // Base moves to another file; Circle.swift doesn't change.
        try FileManager.default.removeItem(at: root.appending(path: "Base.swift"))
        try "class Base {}\n".write(to: root.appending(path: "Shapes.swift"), atomically: true, encoding: .utf8)
        let report = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(report.parsed == 1 && report.removed == 1)
        #expect(try await supertypes() == ["sym:\(root.path)/Shapes.swift#Base"])
    }

    // MARK: Files read through other files

    @Test func aChangedGoConstantReparsesTheFilesUsingIt() async throws {
        let root = try makeFixtureRepo([
            "go.mod": "module example.com/acme\n",
            "api/paths.go": "package api\n\nconst Base = \"/v1\"\n",
            "api/server.go": """
                package api

                import "github.com/go-chi/chi/v5"

                func Router() {
                \tr := chi.NewRouter()
                \tr.Get(Base+"/users", listUsers)
                }
                """,
            "api/other.go": "package api\n\nfunc helper() int { return 1 }\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.node("endpoint:GET /v1/users") != nil)

        // An edit that leaves the package's constants alone parses only that file.
        try "package api\n\nfunc helper() int { return 2 }\n".write(to: root.appending(path: "api/other.go"), atomically: true, encoding: .utf8)
        #expect(try await KnowledgeExtension.index(root.path, store: store, history: false).parsed == 1)

        // The constant changes: server.go spells its route with it, so it's parsed again.
        try "package api\n\nconst Base = \"/v2\"\n".write(to: root.appending(path: "api/paths.go"), atomically: true, encoding: .utf8)
        let report = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(report.parsed == 3)
        #expect(try await store.node("endpoint:GET /v2/users") != nil)
    }

    @Test func aNewFileResolvesRelativeImportsThatPointedAtNothing() async throws {
        let root = try makeFixtureRepo([
            "web/app.ts": "import { add } from './util'\n\nexport function main() { return add(1, 2) }\n",
            "web/other.ts": "export const x = 1\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        let app = "file:\(root.path)/web/app.ts"
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await store.importTargets(repo: "repo:" + root.path)[app] == ["pkg:typescript:./util"])

        try "export function add(a: number, b: number) { return a + b }\n".write(to: root.appending(path: "web/util.ts"), atomically: true, encoding: .utf8)
        let report = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(report.parsed == 2)
        #expect(try await store.importTargets(repo: "repo:" + root.path)[app] == ["file:\(root.path)/web/util.ts"])
        #expect(CodeIndexer.isUnresolvedRelative("pkg:typescript:./util") && !CodeIndexer.isUnresolvedRelative("pkg:typescript:react"))
        #expect(!CodeIndexer.isUnresolvedRelative("pkg:markdown:https://example.com") && !CodeIndexer.isUnresolvedRelative("pkg:go:fmt"))
    }

    // MARK: Remotes

    @Test func repositoryLinksKeepTheirHost() async throws {
        #expect(CodeIndexer.parseRemote("git@gitlab.com:group/sub/app.git").map { "\($0.host ?? "-") \($0.slug)" } == "gitlab.com group/sub/app")
        #expect(CodeIndexer.parseRemote("ssh://git@git.acme.test:2222/team/api.git").map { "\($0.host ?? "-") \($0.slug)" } == "git.acme.test team/api")
        #expect(CodeIndexer.parseRemote("https://ada@github.com/acme/api").map { "\($0.host ?? "-") \($0.slug)" } == "github.com acme/api")
        #expect(CodeIndexer.parseRemote("/srv/repos/api").map { "\($0.host ?? "-") \($0.slug)" } == "- /srv/repos/api")
        // An SSH alias stands for the host its config names, else github.com.
        #expect(CodeIndexer.isAlias("github-work") && !CodeIndexer.isAlias("gitlab.com") && !CodeIndexer.isAlias("localhost"))
        #expect(CodeIndexer.sshHostName("user git\nhostname gitlab.acme.test\nport 22\n") == "gitlab.acme.test")
        #expect(CodeIndexer.sshHostName("hostname github-work\n") == nil && CodeIndexer.sshHostName(nil) == nil)

        let root = try makeFixtureRepo(["main.go": "package main\n\nfunc main() {}\n"], git: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = CodeIndexer.git(root, ["remote", "add", "origin", "git@gitlab.com:acme/billing-api.git"])
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        let node = try #require(try await store.node("repo:" + root.path))
        #expect(node.qualified == "acme/billing-api" && node.url == "https://gitlab.com/acme/billing-api")
        #expect(CodeIndexer.remoteSlug(root) == "acme/billing-api")
    }

    // MARK: Diffs

    @MainActor
    @Test func changesIgnoreTheUsersDiffSettings() async throws {
        let root = try makeFixtureRepo([
            "cmd/serve.go": "package main\n\nfunc Serve() {\n}\n",
            "notes/read me.md": "# Notes\n",
            "café.go": "package main\n\nfunc Brew() {\n}\n",
        ], git: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Settings that change git diff's output.
        for (key, value) in [("diff.noprefix", "true"), ("diff.mnemonicPrefix", "true"), ("core.quotePath", "true"), ("diff.external", "/usr/bin/false")] {
            _ = CodeIndexer.git(root, ["config", key, value])
        }
        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "indexing-fixes-\(UUID())")!, url: nil)
        let store = try #require(knowledge.store)
        knowledge.repositories = [root.path]
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)

        try "package main\n\nfunc Serve() {\n\tprintln(1)\n}\n".write(to: root.appending(path: "cmd/serve.go"), atomically: true, encoding: .utf8)
        try "# Notes\n\nMore.\n".write(to: root.appending(path: "notes/read me.md"), atomically: true, encoding: .utf8)
        try "package main\n\nfunc Brew() {\n\tprintln(2)\n}\n".write(to: root.appending(path: "café.go"), atomically: true, encoding: .utf8)
        let tool = try #require(knowledge.tools.first { $0.name == "knowledge_changes" })
        let changes = try await tool.run(["repository": .string(root.path)])
        #expect(changes["files_changed"]?.double == 3)
        #expect(Set(changes["files"]?.array?.compactMap { $0["file"]?.string } ?? []) == ["cmd/serve.go", "notes/read me.md", "café.go"])
        #expect(changes["files"]?.array?.first { $0["file"] == "cmd/serve.go" }?["symbols"]?[0]?["symbol"] == "Serve")
    }

    // MARK: Vectors

    @Test func vectorsAlreadyAtEightBitsAreNotConvertedAgain() async throws {
        let dimension = try #require(KnowledgeVectors.dimension)
        let store = try KnowledgeStore(url: nil)
        let floats = (0..<dimension).map { Float($0 % 7) - 3 }
        let bytes = KnowledgeVectors.quantize(floats)
        func hex(_ data: [UInt8]) -> String { data.map { String(format: "%02X", $0) }.joined() }
        let floatBytes = floats.withUnsafeBytes { Array($0) }
        // A float vector left from before, and one written at 8 bits after a conversion that failed.
        try await store.exec("""
            DELETE FROM meta WHERE key = 'vectors-format';
            INSERT INTO vectors(id, repo, hash, vector) VALUES ('old', 'repo:/r', 'h', X'\(hex(floatBytes))');
            INSERT INTO vectors(id, repo, hash, vector) VALUES ('new', 'repo:/r', 'h', X'\(hex(bytes.map { UInt8(bitPattern: $0) }))');
            """)
        try await store.prepare()
        let vectors = Dictionary(uniqueKeysWithValues: try await store.vectors().map { ($0.id, $0.vector) })
        #expect(vectors["old"] == bytes)
        #expect(vectors["new"] == bytes)
        #expect(try await store.meta("vectors-format") == KnowledgeVectors.format)
    }
}
