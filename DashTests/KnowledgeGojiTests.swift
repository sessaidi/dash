import Foundation
import Testing
@testable import Dash

/// goji routes written as data: found wherever the slice is built, with the prefix of the router
/// they're registered on, in the same file or another of the package.
struct KnowledgeGojiTests {
    static let table = """
        package server

        import (
        \t"example.com/hf"

        \t"goji.io/pat"
        )

        type Route struct {
        \tPattern *pat.Pattern
        \tRoute   hf.HandlerFunc
        }

        func routes(h Handlers) []Route {
        \treturn []Route{
        \t\t{pat.Get("/users"), h.Users.List},
        \t\t{pat.Post("/user"), hf.Normalize(h.User.Create)},
        \t\t// {pat.Get("/old"), h.Users.Old},
        \t\t{
        \t\t\tpat.Delete("/user/:user_id/lock"),
        \t\t\thf.Normalize(h.User.Unlock),
        \t\t},
        \t\t{Pattern: pat.Put("/user/:user_id"), Route: h.User.Update},
        \t}
        }

        func method(route Config) *pat.Pattern {
        \tswitch route.Method {
        \tcase "GET":
        \t\treturn pat.Get("/not-a-route")
        \t}
        \treturn nil
        }
        """

    static func server(prefix: String) -> String {
        """
        package server

        import (
        \t"goji.io"
        \t"goji.io/pat"
        )

        func New(h Handlers) *Server {
        \ts := &Server{rootMux: goji.NewMux(), subMux: goji.SubMux()}
        \ts.rootMux.HandleFunc(pat.Get("\(prefix)/ready"), h.Ready)
        \ts.rootMux.Handle(pat.New("\(prefix)/*"), s.subMux)
        \twireRoutes(s.subMux, routes(h))
        \treturn s
        }

        func wireRoutes(mux *goji.Mux, routes []Route) {
        \tfor _, route := range routes {
        \t\tmux.HandleFunc(route.Pattern, hf.Handle(route.Route))
        \t}
        }
        """
    }

    func endpoints(_ store: KnowledgeStore) async throws -> Set<String> {
        Set(try await store.definedEndpoints().map { String($0.dropFirst("endpoint:".count)) })
    }

    @Test func aTableMountedInAnotherFileHasItsPrefix() async throws {
        let root = try makeFixtureRepo([
            "go.mod": "module example.com/acme\n", "server/routes.go": Self.table, "server/server.go": Self.server(prefix: "/user_api"),
            "server/user.go": "package server\n\nfunc (u User) Create() {}\nfunc (u User) Update() {}\n",
            "server/user_mock.go": "package server\n\nfunc (u UserMock) Create() {}\nfunc (u UserMock) Update() {}\nfunc (u UserMock_Expecter) Create() {}\nfunc (u UserMock_Expecter) Update() {}\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await endpoints(store) == ["GET /user_api/ready", "GET /user_api/users", "POST /user_api/user", "DELETE /user_api/user/{}/lock", "PUT /user_api/user/{}"])
        // Through a wrapper, and by field name.
        for (route, handler) in [("POST /user_api/user", "User.Create"), ("PUT /user_api/user/{}", "User.Update")] {
            #expect(try await store.neighbors("endpoint:" + route, kinds: ["handled_by"]).map(\.node.qualified) == [handler])
        }

        // The mount changes in the other file: the table's routes follow.
        try Self.server(prefix: "/v2").write(to: root.appending(path: "server/server.go"), atomically: true, encoding: .utf8)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await endpoints(store) == ["GET /v2/ready", "GET /v2/users", "POST /v2/user", "DELETE /v2/user/{}/lock", "PUT /v2/user/{}"])
    }

    @Test func aTableInAVariableHasTheLoopsRouter() async throws {
        let root = try makeFixtureRepo([
            "go.mod": "module example.com/acme\n",
            "main.go": """
                package main

                import (
                \t"goji.io"
                \t"goji.io/pat"
                )

                const Prefix = "/worker"

                func New(h Handlers) {
                \tmux := goji.NewMux()
                \tall := goji.SubMux()
                \tmux.Handle(pat.New(Prefix+"/*"), all)
                \ttable := []struct {
                \t\tpat    *pat.Pattern
                \t\thandle http.HandlerFunc
                \t}{
                \t\t{pat.Get("/version"), hf.Handle(h.Version.Get)},
                \t}
                \tfor _, item := range table {
                \t\tall.HandleFunc(item.pat, item.handle)
                \t}
                \tdirect := admin(h)
                \tregister(all, direct)
                }

                func admin(h Handlers) []Route {
                \troutes := []Route{{pat.Post("/reload"), h.Admin.Reload}}
                \treturn routes
                }
                """,
            "loose/loose.go": "package loose\n\nimport \"goji.io/pat\"\n\nvar Routes = []Route{{pat.Get(\"/alone\"), alone}}\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KnowledgeStore(url: nil)
        _ = try await KnowledgeExtension.index(root.path, store: store, history: false)
        #expect(try await endpoints(store) == ["GET /worker/version", "POST /worker/reload", "GET /alone"])
    }
}
