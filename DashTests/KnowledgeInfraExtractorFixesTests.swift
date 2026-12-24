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

    // MARK: Migrations

    @Test func leavesDownSectionsOutOfTheHistory() async throws {
        let root = try makeFixtureRepo([
            // goose, with two up/down pairs and a statement block.
            "migrations/001_users.sql": """
                -- +goose Up
                CREATE TABLE app.users (id INT, email TEXT);
                -- +goose StatementBegin
                CREATE TABLE app.teams (id INT);
                -- +goose StatementEnd

                -- +goose Down
                -- +goose StatementBegin
                DROP TABLE app.teams;
                -- +goose StatementEnd
                DROP TABLE app.users;

                -- +goose Up
                CREATE TABLE app.roles (id INT);
                -- +goose Down
                DROP TABLE app.roles;
                """,
            "migrations/002_phone.sql": "-- migrate:up\nALTER TABLE app.users ADD COLUMN phone TEXT;\n-- migrate:down\nALTER TABLE app.users DROP COLUMN phone;\n",
            "migrations/003_name.sql": "-- +migrate Up\nALTER TABLE app.users ADD COLUMN name TEXT;\n-- +migrate Down\nALTER TABLE app.users DROP COLUMN name;\n",
            "migrations/004_legacy.sql": "DROP TABLE app.roles;\n",
            "db.go": "package db\n\nfunc Load(db *sql.DB) {\n\tdb.Query(\"SELECT id FROM users WHERE id = $1\", 1)\n}\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        _ = try await index(root, store: store)
        try await ServiceLinks.link(store: store)
        #expect(try await store.node("table:app.users")?.signature == "table app.users (id, email, phone, name)")
        #expect(try await store.node("table:app.teams")?.signature == "table app.teams (id)")
        #expect(try await store.node("table:app.teams")?.line == 4)
        // A drop on the way up still counts.
        #expect(try await store.node("table:app.roles")?.signature == "table app.roles, dropped in migrations/004_legacy.sql")
        // The table is alive: a bare name in code finds it.
        #expect(try await targets("sym:\(root.path)/db.go#Load", "reads_table", store: store) == ["table:app.users"])
    }

    // MARK: SQL in code

    @Test func tellsSQLFromEnglish() async throws {
        for english in ["Update the user using the billing client.\n\nValues are read from the request, where present.\nlimit: max",
                        "Select the best model from candidates and set it.", "Delete the document from the index, where name in the list = x",
                        "Insert values into the table from cache", "with a timeout = 3 from config", "Select files from the disk * all of them"] {
            #expect(!SQLInCode.looksLikeSQL(english), "\(english)")
        }
        for sql in ["select * from users", "select id, name from users", "select count(*) from users", "select u.id from users u join teams t on t.id = u.team_id",
                    "select id from users where deleted_at is null", "select id from users where id in (?, ?)", "select id from users where lower(email) = :email",
                    "Select id From users Where active and id = 3", "select id from users order by id", "select id from users limit 10",
                    "insert into users (id, name) values (1, 'a')", "insert into users values (1)", "insert into archive select * from users",
                    "update users set name = $1 where id = $2", "update users u set name = 'x'", "update only app.users set (a, b) = (1, 2)",
                    "delete from users where id = %s", "delete from users where id like 'x%'", "with recent as (select 1) select * from recent",
                    "merge into users u using staged s on s.id = u.id when matched then delete", "SELECT id FROM users"] {
            #expect(SQLInCode.looksLikeSQL(sql), "\(sql)")
        }

        let root = try makeFixtureRepo(["app/users.py": #"""
            """Select * from the_module where x = 1"""


            def documented(cursor) -> None:  # noqa
                """Select * from docs where x = 1"""
                cursor.execute(
                    """
                    select id
                    from accounts
                    where id = %s
                    """, (1,))


            QUERIES = {
                "all":
                    "select * from invoices",
            }
            """#])
        defer { try? FileManager.default.removeItem(at: root) }
        let refs = DatabaseExtractor().extract(try extractionInput(root, "app/users.py")).refs
        #expect(refs.flatMap(\.names).sorted() == ["accounts", "invoices"])
    }

    // MARK: Flags and config keys

    @Test func tellsCommandLineFlagsFromFeatureFlagsAndConfig() throws {
        let root = try makeFixtureRepo([
            "cmd/root.go": """
                package cmd

                import (
                \t"os"

                \t"github.com/spf13/cobra"
                \t"github.com/spf13/viper"
                )

                func Run(cmd *cobra.Command, v *viper.Viper) {
                \tcmd.MarkFlagRequired("output")
                \tcmd.MarkPersistentFlagRequired("region")
                \tviper.BindPFlag("port", cmd.Flags().Lookup("port"))
                \tname, _ := cmd.Flags().GetString("namespace")
                \tflags := cmd.PersistentFlags()
                \tkind, _ := flags.GetString("kind")
                \thome := os.Getenv("HOME")
                \tspan.SetAttributes(attribute.StringValue("http"))
                \tport := viper.GetInt("server.port")
                \thost := v.Get("server.host")
                \tif isFeatureEnabled("new-checkout") && client.BooleanValue(ctx, "dark-mode", false, user) {}
                }
                """,
            "web/theme.ts": "export function theme(gb) {\n  return gb.getFeatureValue('theme', 'light')\n}\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        func found(_ extractor: any CodeExtractor, _ path: String) throws -> Set<String> {
            Set(extractor.extract(try extractionInput(root, path)).edges.map(\.dst))
        }
        #expect(try found(FeatureFlagExtractor(), "cmd/root.go") == ["flag:new-checkout", "flag:dark-mode"])
        #expect(try found(FeatureFlagExtractor(), "web/theme.ts") == ["flag:theme"])
        #expect(try found(ConfigKeyExtractor(), "cmd/root.go") == ["config:server.port", "config:server.host"])
    }

    // MARK: CI

    @Test func aJobWaitingForADeployDoesNotDeploy() async throws {
        let root = try makeFixtureRepo([
            "charts/billing/Chart.yaml": "apiVersion: v2\nname: billing\n",
            ".github/workflows/ci.yml": """
                on: push
                jobs:
                  deploy:
                    runs-on: ubuntu-latest
                    steps:
                      - run: helm upgrade billing charts/billing
                  smoke:
                    needs: [deploy]
                    if: needs.deploy.result == 'success'
                    permissions:
                      deployments: read
                    runs-on: ubuntu-latest
                    steps:
                      - if: github.job != 'deploy'
                        run: go test ./charts/billing
                """,
            ".circleci/config.yml": """
                workflows:
                  main:
                    jobs:
                      - notify:
                          requires: [deploy]
                """,
        ], git: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        let repo = try await index(root, store: store).repoID
        let billing = ServiceExtractor.id(repo: repo, name: "billing")
        #expect(try await targets(CIExtractor.id(repo: repo, workflow: "ci", job: "deploy"), "deploys", store: store) == [billing])
        let smoke = try #require(try await store.node(CIExtractor.id(repo: repo, workflow: "ci", job: "smoke")))
        #expect(smoke.signature == "GitHub Actions job smoke in ci · on push · runs on ubuntu-latest · needs deploy")
        #expect(try await targets(smoke.id, "deploys", store: store).isEmpty)
        #expect(try await targets(smoke.id, "about", store: store) == [billing])
        #expect(try await store.node(CIExtractor.id(repo: repo, workflow: "main", job: "notify"))?.signature == "CircleCI job notify in main · needs deploy")
    }

    // MARK: Dependencies

    @Test func joinsNPMPackagesAcrossJavaScriptAndTypeScript() async throws {
        let library = try makeFixtureRepo(["package.json": #"{"name": "@acme/ui"}"#, "tsconfig.json": "{}", "index.ts": "export const a = 1\n"])
        let app = try makeFixtureRepo(["package.json": #"{"name": "@acme/app", "dependencies": {"@acme/ui": "^1.0.0"}}"#, "index.js": "import '@acme/ui'\n"])
        let admin = try makeFixtureRepo(["package.json": #"{"name": "admin", "dependencies": {"@acme/app": "^1.0.0"}}"#, "tsconfig.json": "{}"])
        defer { for url in [library, app, admin] { try? FileManager.default.removeItem(at: url) } }
        let store = try KnowledgeStore(url: nil)
        for root in [library, app, admin] { _ = try await index(root, store: store) }
        let pairs = try await store.repositoryDependencies().map { "\($0.src) \($0.dst)" }
        #expect(Set(pairs) == ["repo:\(app.path) repo:\(library.path)", "repo:\(admin.path) repo:\(app.path)"] && pairs.count == 2)
    }

    // MARK: Makefiles

    @Test func readsSelfDocumentingMakefiles() {
        let make = StructuredParser.parse("""
            include common.mk # shared
            run: build ## Run with ENV=dev
            \tgo run . # test
            build: ## Build the binary
            \tgo build
            test: ## Run tests then build and lint
            \tgo test
            lint: build
            """, language: "makefile")
        #expect(make.symbols.map(\.name) == ["run", "build", "test", "lint"])
        #expect(make.symbols.map(\.calls) == [["build"], [], [], ["build"]])
        #expect(make.imports == ["common.mk"])
        // What it's for stays readable.
        #expect(make.symbols[1].signature == "build: ## Build the binary")
    }
}
