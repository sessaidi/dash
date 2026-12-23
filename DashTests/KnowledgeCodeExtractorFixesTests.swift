import DashKit
import Foundation
import Testing
@testable import Dash

/// What the parser and the code extractors used to miss or get wrong, one test per defect.
@Suite("Knowledge code extractor fixes")
struct KnowledgeCodeExtractorFixesTests {
    /// What `extractor` finds in one file of a fixture folder.
    private func extract(_ extractor: any CodeExtractor, _ path: String, _ text: String) throws -> Extraction {
        let root = try makeFixtureRepo([path: text])
        defer { try? FileManager.default.removeItem(at: root) }
        return extractor.extract(try extractionInput(root, path, files: [path]))
    }

    /// "METHOD /path" → best handler name (after "#" for a symbol) for the endpoints a file declares.
    private func routes(_ path: String, _ text: String, with extractor: any CodeExtractor = EndpointExtractor()) throws -> [String: String] {
        let extraction = try extract(extractor, path, text)
        var result: [String: String] = [:]
        for node in extraction.nodes {
            let handler = extraction.refs.first { $0.src == node.id }?.names.first ?? ""
            result[String(node.id.dropFirst("endpoint:".count))] = String(handler.split(separator: "#").last ?? "")
        }
        return result
    }

    /// "caller → METHOD /path" for the endpoints a file calls.
    private func calls(_ path: String, _ text: String) throws -> Set<String> {
        Set(try extract(OutboundCallExtractor(), path, text).edges.filter { $0.kind == "calls_endpoint" }.map {
            String($0.src.split(separator: "#").last ?? "") + " → " + $0.dst.dropFirst("endpoint:".count)
        })
    }

    private func symbols(_ text: String, _ language: String) -> [String: Set<String>] {
        Dictionary(CodeParser.parse(text, language: language).symbols.map { (($0.container.isEmpty ? "" : $0.container + ".") + $0.name, $0.calls) },
                   uniquingKeysWith: { a, _ in a })
    }

    // MARK: Parser

    @Test func keepsDeclarationsNamedLikeKeywords() throws {
        let go = symbols("package a\n\nfunc (c *Client) do(r *Req) error { return c.send(r) }\nfunc (c *Client) Get(p string) error { return c.do(build(p)) }\nfunc (c *cache) delete(k string) { c.evict(len(k)) }\n", "go")
        #expect(go == ["Client.do": ["send"], "Client.Get": ["do", "build"], "cache.delete": ["evict"]])
        let swift = symbols("final class API {\n    func get(_ path: String) -> Int { fetch(path) }\n    func select(_ id: Int) { print(self.get(\"x\")) }\n}\n", "swift")
        #expect(swift == ["API": [], "API.get": ["fetch"], "API.select": ["get"]])
        let script = symbols("export class Queue {\n  constructor() {}\n  push(x: number) { this.store(x) }\n  add(x: number) { this.push(x) }\n}\nexport function filter() {}\n", "typescript")
        #expect(script == ["Queue": [], "Queue.push": ["store"], "Queue.add": ["push"], "filter": []])
        // The language's own function, unless the file declares one of that name.
        #expect(symbols("def f(x):\n    return list(x)\n", "python") == ["f": []])
        #expect(symbols("def list(x):\n    return x\n\ndef f(x):\n    return list(x)\n", "python") == ["list": [], "f": ["list"]])
        // The line parser too: `fn new` is where a Rust type is made.
        #expect(CodeParser.parse("impl Cart {\n    pub fn new() -> Self {\n        build()\n    }\n}\n", language: "rust").symbols.map(\.name) == ["Cart", "new"])

        // The decorated function is the handler, not the next one.
        let python = try routes("api/items.py", "from fastapi import APIRouter\n\nrouter = APIRouter()\n\n@router.get(\"/items\")\nasync def list():\n    return load()\n\n@router.post(\"/items\")\nasync def create():\n    return 1\n")
        #expect(python == ["GET /items": "list", "POST /items": "create"])
    }

    @Test func attributesCallsOutsideFunctions() {
        let swift = symbols("""
            struct Card: View {
                let model = makeModel()
                var body: some View { VStack { Avatar(id: 1) } }
                var total: Int { compute() }
                func reload() { fetch() }
                struct Row { var height = measure() }
                deinit { cleanup() }
            }
            """, "swift")
        #expect(swift == ["Card": ["makeModel", "VStack", "Avatar", "compute", "cleanup"], "Card.reload": ["fetch"], "Card.Row": ["measure"]])
        let python = symbols("setup()\n\nclass User(Base):\n    id = Column(1)\n\n    def save(self, at=now()):\n        self.commit()\n", "python")
        #expect(python == ["User": ["Column"], "User.save": ["now", "commit"]])
        let page = symbols("export function Page() {\n  return <Layout.Main><UserCard onClick={() => go()} /><div /></Layout.Main>;\n}\n", "typescript")
        #expect(page == ["Page": ["Main", "UserCard", "go"]])
        let common = symbols("""
            exports.getUser = async (req, res) => { res.json(await find()) }
            module.exports.remove = function (req, res) { drop() }
            other.thing = () => { nothing() }
            class Store {
              load = async () => { fetchAll() }
            }
            """, "javascript")
        #expect(common == ["getUser": ["json", "find"], "remove": ["drop"], "Store": [], "Store.load": ["fetchAll"]])
    }

    // MARK: Outbound calls

    @Test func readsURLVariablesWhereTheyAreAssigned() throws {
        // A helper's parameter isn't the `url` another function built.
        #expect(try calls("clients/users.go", """
            package clients

            func (c *Client) ListUsers() error {
            \turl := c.base + "/users"
            \treturn c.fetch(url)
            }

            func (c *Client) fetch(url string) error {
            \treq, _ := http.NewRequest("GET", url, nil)
            \treturn c.send(req)
            }
            """).isEmpty)
        #expect(try calls("web/users.ts", "export function listUsers() {\n  const url = '/users'\n  return getJSON(url)\n}\n\nconst getJSON = async (url: string) => {\n  return fetch(url)\n}\n").isEmpty)
        #expect(try calls("jobs/users.py", "import requests\n\ndef users():\n    url = BASE + \"/users\"\n    return get(url)\n\ndef get(url, timeout=5):\n    return requests.get(url)\n").isEmpty)
        // An enclosing function's and the module's still are.
        #expect(try calls("web/load.ts", "export function load() {\n  const url = `${BASE}/users`\n  const go = () => fetch(url)\n  return go()\n}\n\nexport function plans() {\n  return fetch(PLANS)\n}\n\nconst PLANS = '/plans'\n")
            == ["go → GET /users", "plans → GET /plans"])
        // A variable built from itself, and one added to.
        #expect(try calls("clients/orders.go", """
            package clients

            func (c *Client) Users() {
            \turl := c.base
            \turl = url + "/users"
            \thttp.Get(url)
            }

            func (c *Client) Plans() {
            \turl := c.base
            \turl = fmt.Sprintf("%s/plans", url)
            \thttp.Get(url)
            }

            func (c *Client) Orders() {
            \tu := c.base + "/v1"
            \tu += "/orders"
            \thttp.Get(u)
            }
            """) == ["Client.Users → GET /users", "Client.Plans → GET /plans", "Client.Orders → GET /v1/orders"])
    }

    // MARK: Routes

    @Test func readsLongGroupsAndHandlers() throws {
        let many = (0..<120).map { "\t\tr.Get(\"/resource\($0)/{id}\", handlers.GetResource\($0)) // number \($0)\n" }.joined()
        let go = try routes("api/routes.go", "package api\n\nimport \"github.com/go-chi/chi/v5\"\n\nfunc Router() {\n\tr := chi.NewRouter()\n\tr.Route(\"/api/v1\", func(r chi.Router) {\n\(many)\t})\n}\n")
        #expect(go.count == 120 && go.keys.allSatisfy { $0.hasPrefix("GET /api/v1/resource") })
        let body = String(repeating: "  await charge(req.body, { retries: 3 })\n", count: 200)
        #expect(try routes("web/server.ts", "import express from 'express'\n\nconst app = express()\napp.post('/orders', async (req, res) => {\n\(body)})\n") == ["POST /orders": ""])
    }

    @Test func keepsGoRouterPrefixesToTheirFunction() throws {
        #expect(try routes("api/groups.go", """
            package api

            import "github.com/gin-gonic/gin"

            func Users(r *gin.Engine) {
            \tg := r.Group("/users")
            \tg.GET("/:id", getUser)
            }

            func Orders(r *gin.Engine) {
            \tg := r.Group("/orders")
            \tg.GET("/:id", getOrder)
            \tg = g.Group("/archive")
            \tg.GET("/:id", getArchived)
            }
            """) == ["GET /users/{}": "getUser", "GET /orders/{}": "getOrder", "GET /orders/archive/{}": "getArchived"])
        // A router reassigned from itself has its prefix once.
        #expect(try routes("api/mux.go", """
            package api

            import "github.com/gorilla/mux"

            func Users(r *mux.Router) {
            \tr = r.PathPrefix("/api").Subrouter()
            \tr.HandleFunc("/users", listUsers).Methods("GET")
            }

            func Plans(r *mux.Router) {
            \tr = r.PathPrefix("/billing").Subrouter()
            \tr.HandleFunc("/plans", listPlans).Methods("GET")
            }
            """) == ["GET /api/users": "listUsers", "GET /billing/plans": "listPlans"])
        // Fields, package variables, routers passed on and sub-routers mounted after their routes.
        #expect(try routes("api/server.go", """
            package api

            import "github.com/labstack/echo/v4"

            var admin *echo.Group

            func (s *Server) Setup(e *echo.Echo) {
            \ts.v1 = e.Group("/v1")
            \tadmin = e.Group("/admin")
            \tplans := s.v1.Group("/plans")
            \tregisterPlans(s.handlers, plans)
            }

            func (s *Server) users() {
            \ts.v1.GET("/users", listUsers)
            \tadmin.GET("/users", manageUsers)
            }

            func registerPlans(h *Handlers, g *echo.Group) {
            \tg.GET("/:id", h.GetPlan)
            }
            """) == ["GET /v1/users": "listUsers", "GET /admin/users": "manageUsers", "GET /v1/plans/{}": "h.GetPlan"])
        #expect(try routes("api/mount.go", """
            package api

            import "github.com/go-chi/chi/v5"

            func Router() *chi.Mux {
            \tr := chi.NewRouter()
            \tsub := chi.NewRouter()
            \tsub.Get("/cache", showCache)
            \tr.Mount("/admin", sub)
            \treturn r
            }
            """) == ["GET /admin/cache": "showCache"])
    }

    @Test func takesEchoHandlersBeforeTheirMiddlewares() throws {
        #expect(try routes("api/echo.go", """
            package api

            import "github.com/labstack/echo/v4"

            func Routes(e *echo.Echo, h *Handlers) {
            \te.GET("/users/:id", h.GetUser, requireAuth)
            \te.POST("/users", h.CreateUser, middleware.JWT(secret))
            }
            """) == ["GET /users/{}": "h.GetUser", "POST /users": "h.CreateUser"])
    }

    @Test func normalizesPatternsWithBraces() throws {
        #expect(EndpointExtractor.normalize("/users/{id:[0-9a-f-]{36}}/plans") == "/users/{}/plans")
        #expect(EndpointExtractor.normalize("/{$}") == "/" && EndpointExtractor.normalize("/users/{$}") == "/users")
        #expect(EndpointExtractor.clean("/{$}") == "/")
    }

    // MARK: Comments and literals

    @Test func stepsOverCommentsAndRegularExpressions() throws {
        #expect(try calls("jobs/orders.py", """
            import requests

            def order():
                requests.post(
                    BASE + "/orders",  # don't retry
                    timeout=limit // 2,
                )

            def plans():
                url = BASE + "/plans"  # it's public
                requests.get(
                    url  # that's all
                )
            """) == ["order → POST /orders", "plans → GET /plans"])
        #expect(try routes("web/server.ts", """
            import express from 'express'

            const app = express()
            app.post('/orders', async (req, res) => {
              /* don't cache :( */
              res.send(1)
            })
            app.get('/search', (req, res) => {
              res.send(req.query.q.replace(/['"(]/g, '') + total / 2)
            })
            app.get('/health', health)
            """) == ["POST /orders": "", "GET /search": "", "GET /health": "health"])

        func arguments(_ text: String, _ language: String?) -> [String]? {
            SourceScan.arguments(Array(text.utf16), at: 0, limit: 1000, language: language)?.ranges.map { (text as NSString).substring(with: $0) }
        }
        #expect(arguments("{\n  # it's here\n  name = \"events\"\n}", "terraform") == ["name = \"events\""])
        #expect(arguments("(a, `#`, b # c)", "go") == ["a", "`#`", "b # c"])
        #expect(arguments("(\"\"\"it's\n(\"\"\", 7 // 2)", "python") == ["\"\"\"it's\n(\"\"\"", "7 // 2"])
        #expect(arguments("(a / b, c / d)", "typescript") == ["a / b", "c / d"])
        // Without a language, a string may span lines, as in SQL.
        #expect(arguments("('a\n)', b)", nil) == ["'a\n)'", "b"])
    }

    @Test func readsGoConstantSumsQuickly() {
        let sum = (0..<40).map { "field\($0)" }.joined(separator: " + ")
        let clock = ContinuousClock()
        var constants: [String: String] = [:]
        #expect(clock.measure { constants = SourceScan.goConstants("package a\n\nconst size = field0 + field1 + field2 + field3 + field4 + field5 + field6 + field7 + 2*n\nconst all = \(sum)\n") } < .milliseconds(200))
        #expect(constants == ["all": sum])
    }

    // MARK: OpenAPI and tests

    @Test func readsServersWrittenAtTheirKeysIndentation() throws {
        #expect(try routes("api/openapi.yaml", "openapi: 3.0.0\nservers:\n- description: Production\n  url: https://api.acme.test/v1\ntags:\n- name: users\npaths:\n  /users:\n    get:\n      operationId: listUsers\n",
                           with: OpenAPIExtractor()) == ["GET /v1/users": "listUsers"])
    }

    @Test func findsOpenAPILinesInOnePass() throws {
        let filler = String(repeating: "lorem ipsum ", count: 100)
        let paths = (0..<600).map { "\"/r\($0)/{id}\": {\"get\": {\"description\": \"\(filler)\"}}" }.joined(separator: ",\n")
        let text = "{\"openapi\": \"3.0.0\", \"paths\": {\n\(paths),\n\"\\/last\": {\"get\": {}}}}"
        let clock = ContinuousClock()
        var operations: [OpenAPIExtractor.Operation] = []
        #expect(clock.measure { operations = OpenAPIExtractor.json(text) ?? [] } < .seconds(2))
        #expect(operations.count == 601)
        #expect(operations.first { $0.path == "/r0/{id}" }?.line == 2 && operations.first { $0.path == "/r599/{id}" }?.line == 601)
        #expect(operations.first { $0.path == "/last" }?.line == 602)
    }

    @Test func readsNestJSTestRequests() throws {
        let extraction = try extract(TestRequestExtractor(), "test/app.e2e-spec.ts", "import request from 'supertest'\n\nit('lists users', () => {\n  return request(app.getHttpServer()).get('/users').expect(200)\n})\n")
        #expect(extraction.refs.map(\.names) == [["endpoint:GET /users"]])
    }
}
