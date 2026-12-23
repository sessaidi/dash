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
}
