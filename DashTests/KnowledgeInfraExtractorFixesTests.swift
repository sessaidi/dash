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
}
