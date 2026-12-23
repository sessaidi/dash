import DashKit
import Foundation
import Testing
@testable import Dash

/// Infrastructure extractors on what real repositories write: values kept out of the graph, big
/// translation files, block scalars in lists, migrations with their undo, English that looks like
/// SQL, command-line flags, jobs waiting for a deploy, npm packages across JS and TS, and
/// self-documenting Makefiles.
@MainActor
@Suite("Knowledge infrastructure extractor fixes")
struct KnowledgeInfraExtractorFixesTests {
    private func index(_ root: URL, store: KnowledgeStore) async throws -> CodeIndexer {
        var indexer = CodeIndexer(root: root, store: store)
        indexer.readHistory = false
        _ = try await indexer.index()
        return indexer
    }

    private func targets(_ id: String, _ kind: String, store: KnowledgeStore) async throws -> Set<String> {
        Set(try await store.neighbors(id, kinds: [kind]).filter { !$0.incoming }.map(\.node.id))
    }

    // MARK: Secrets

    @Test func keepsValuesOutOfTheGraph() async throws {
        let token = "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
        let root = try makeFixtureRepo([
            "config/app.yaml": "database_password: hunter2-prod\nstripe: whsec_5Zk39fjskQ\nserver:\n  port: 80\n",
            "package.json": """
                {"name": "web", "scripts": {"db": "psql postgres://admin:hunter2-prod@db/prod", "build": "vite build"},
                 "dependencies": {"ui": "git+https://x:\(token)@github.com/acme/ui.git"}}
                """,
            "infra/main.tf": """
                variable "db_password" { default = "hunter2-prod" }
                module "vpc" {
                  source = "git::https://ci:hunter2-prod@git.acme.com/vpc.git"
                }
                """,
            "Makefile": "login: ## Log in with password=hunter2-prod\n\tdocker login\n",
            "README.md": "# Setup\n\n## password: hunter2-prod\n",
            ".gitlab-ci.yml": "push:\n  script:\n    - echo \(String(repeating: "x", count: 95)) \(token)\n",
        ], git: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        let indexer = try await index(root, store: store)
        func signature(_ path: String, _ symbol: String) async throws -> String? {
            try await store.node("sym:\(root.path)/\(path)#\(symbol)")?.signature
        }
        #expect(try await signature("config/app.yaml", "database_password") == "database_password")
        #expect(try await signature("config/app.yaml", "stripe") == "stripe")
        #expect(try await signature("package.json", "build") == "build: vite build")
        #expect(try await signature("package.json", "db") == "db: psql postgres://admin:[REDACTED]@db/prod")
        #expect(try await signature("infra/main.tf", "var.db_password") == #"variable "db_password" {"#)
        // The document's own title and sections are `RepoDocExtractor`'s.
        let everything = try await store.nodes("SELECT * FROM nodes WHERE kind != 'doc'", []).flatMap { [$0.id, $0.name, $0.signature, $0.summary] }
            + (try await store.refs(repo: indexer.repoID)).flatMap(\.ref.names)
        #expect(everything.filter { $0.contains("hunter2") || $0.contains("whsec_") || $0.contains("ghp_abc") }.isEmpty)
    }

    // MARK: Large files

    @Test func readsBigTranslationFilesInOnePass() {
        let keys = (0..<4000).map { "  \"checkout.label_\($0)\": \"text \($0)\"" }
        let json = "{\n" + keys.joined(separator: ",\n") + "\n}\n"
        let list = "hosts: [\n" + (0..<15_000).map { "  item\($0)," }.joined(separator: "\n") + "\n]\nport: 80\n"
        let clock = ContinuousClock()
        var parsed: ParsedFile?
        var root: YAMLNode?
        #expect(clock.measure { parsed = StructuredParser.parse(json, language: "json") } < .seconds(3))
        #expect(clock.measure { root = YAMLTree.parse(list) } < .seconds(3))
        #expect(parsed?.symbols.count == 4000 && parsed?.symbols.first { $0.name == "checkout.label_7" }?.line == 9)
        #expect(root?["hosts"]?.items.count == 15_000 && root?["port"]?.string == "80")
        // A key is where its text is first quoted, as a value too.
        let small = StructuredParser.parse("{\n  \"a\": \"b\",\n  \"b\": 1, \"c\": 2\n}\n", language: "json")
        #expect(small.symbols.map { "\($0.name) \($0.line)" } == ["a 2", "b 2", "c 3"])
    }

    // MARK: YAML lists

    @Test func readsBlockScalarsAndFlowCollectionsInLists() throws {
        let root = try #require(YAMLTree.parse("""
            script:
            - |
              set -e

              echo one
            - >-
              folded
              text
            - |2-
                kept
            - {name: DB_HOST, value: db}
            - [a, b]
            - {{ .Values.extra }}
            - a plain scalar
              over two lines
            - last
            after: yes
            """))
        let items = root["script"]?.items ?? []
        try #require(items.count == 8)
        #expect(items[0].string == "set -e\n\necho one" && items[1].string == "folded text" && items[2].string == "kept")
        #expect(items[3]["name"]?.string == "DB_HOST" && items[4].strings == ["a", "b"])
        #expect(items[5].string == "{{ .Values.extra }}" && items[7].string == "last" && items[7].line == 16)
        #expect(root["after"]?.string == "yes")

        let workloads = RuntimeExtractor.manifests("""
            apiVersion: apps/v1
            kind: Deployment
            metadata:
              name: api
            spec:
              template:
                spec:
                  containers:
                  - name: init
                    args:
                    - |
                      echo hi
                    - --verbose
                    image: acme/init:1
                  - name: api
                    image: acme/api:1
                    env:
                    - {name: DB_HOST, value: db}
                    ports:
                    - containerPort: 8080
            """)
        #expect(workloads.map(\.facts) == [["kind=Deployment", "image=acme/init", "image=acme/api", "port=8080", "env=DB_HOST"]])

        let jobs = CIExtractor.gitlab(try #require(YAMLTree.parse("""
            release:
              script:
                - |
                  set -e
                  echo start
                - helm upgrade --install billing charts/billing
            """)))
        #expect(jobs.first?.steps == ["set -e …", "helm upgrade --install billing charts/billing"])
        #expect(jobs.first.map(CIExtractor.deploys) == true)
    }
}
