import Foundation

/// HTTP endpoints a repository serves, `endpoint:<METHOD> <path>`: path parameters (`:id`,
/// `{id}`, `<int:id>`, `[id]`, `(?P<id>…)`) are written `{}`, so the same route declared by a
/// server and called from elsewhere is one node. Found in route registrations: Go net/http (with
/// Go 1.22 method patterns), goji, gorilla/mux, chi, gin, echo, fiber and httprouter; Express,
/// Koa, Fastify, Hono, NestJS and Next.js; Flask, FastAPI and Django; Vapor. Prefixes from
/// groups, sub-routers and mounts in the same file are applied; string constants are read from
/// the file (in Go, its package or an imported one). Tests and mocks are skipped. Each endpoint
/// is `defined_in` its file and gets a ref to its handler (`handled_by`, resolved by name).
struct EndpointExtractor: CodeExtractor {
    let name = "endpoints"
    var sharedKinds: [String] { ["endpoint"] }

    struct Route: Equatable {
        var method: String
        var path: String
        var line: Int
        /// Candidate names for the handler, best first ("sym:…" when it's known exactly).
        var handler: [String] = []
        var framework: String
    }

    static let methods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "CONNECT", "TRACE"]

    static func id(method: String, path: String) -> String { "endpoint:" + method + " " + path }

    func accepts(path: String, language: String) -> Bool {
        ["go", "typescript", "javascript", "python", "swift"].contains(language) && !SourceScan.isTest(path)
    }

    func extract(_ file: ExtractionInput) -> Extraction {
        let routes: [Route] = switch file.language {
        case "go": GoRoutes.find(file)
        case "typescript", "javascript": ScriptRoutes.find(file)
        case "python": PythonRoutes.find(file)
        case "swift": VaporRoutes.find(file)
        default: []
        }
        return Self.extraction(routes, in: file)
    }

    /// Endpoint nodes, `defined_in` edges and handler refs for routes found in a file.
    static func extraction(_ routes: [Route], in file: ExtractionInput) -> Extraction {
        var result = Extraction()
        var seen = Set<String>()
        for route in routes {
            let method = methods.contains(route.method.uppercased()) ? route.method.uppercased() : "ANY"
            let path = normalize(route.path)
            let id = id(method: method, path: path)
            guard seen.insert(id).inserted else { continue }
            let handler = route.handler.first.map { $0.hasPrefix("sym:") ? String($0.split(separator: "#").last ?? "") : $0 } ?? ""
            result.nodes.append(KnowledgeNode(id: id, kind: "endpoint", name: method + " " + clean(route.path), qualified: method + " " + path,
                                              language: route.framework, signature: method + " " + path + (handler.isEmpty ? "" : " → " + handler),
                                              source: "code"))
            result.edges.append(KnowledgeEdge(src: id, dst: file.fileID, kind: "defined_in"))
            if !route.handler.isEmpty { result.refs.append(KnowledgeRef(src: id, kind: "handled_by", names: route.handler, line: route.line)) }
        }
        return result
    }

    // MARK: Paths

    /// The path as written, tidied: no scheme or host, one leading slash, no doubled or trailing
    /// slash, no query, no regular-expression anchors.
    static func clean(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = path.range(of: "://") {
            let rest = path[scheme.upperBound...]
            path = rest.firstIndex(of: "/").map { String(rest[$0...]) } ?? "/"
        }
        if path.hasPrefix("^") { path.removeFirst() }
        if path.hasSuffix("$") { path.removeLast() }
        // Go 1.22: `/{$}` is the path itself, without what's below it.
        if path.hasSuffix("/{$}") { path.removeLast(3) }
        if !path.contains("(?"), let query = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = String(path[..<query]) }
        path = path.replacingOccurrences(of: #"/{2,}"#, with: "/", options: .regularExpression)
        if !path.hasPrefix("/") { path = "/" + path }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// The path every framework's spelling of it maps to: parameters as `{}`, catch-alls as `*`.
    static func normalize(_ raw: String) -> String {
        let path = clean(raw).replacingOccurrences(of: #"\(\?P<\w+>[^)]*\)"#, with: "{}", options: .regularExpression)
        let segments = path.split(separator: "/").map { segment -> String in
            if segment.hasPrefix(":") || (segment.hasPrefix("[") && segment.hasSuffix("]")) { return "{}" }
            if segment.hasPrefix("*") { return "*" }
            return String(segment)
                // A parameter's pattern may have braces too: `{id:[0-9a-f-]{36}}`.
                .replacingOccurrences(of: #"\{(?:[^{}]|\{[^{}]*\})*\}"#, with: "{}", options: .regularExpression)
                .replacingOccurrences(of: #"<[^>]*>"#, with: "{}", options: .regularExpression)
        }
        return "/" + segments.joined(separator: "/")
    }

    /// A prefix and a path joined with one slash.
    static func join(_ prefix: String, _ path: String) -> String {
        guard !prefix.isEmpty else { return path }
        let tail = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let head = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        return tail.isEmpty ? head : head + "/" + tail
    }

    // MARK: Handlers

    /// Calls that wrap a handler rather than being it.
    static let wrappers: Set<String> = ["handle", "handlefunc", "handlerfunc", "handler", "normalize", "wrap", "chain", "with", "use", "then",
                                        "stripprefix", "timeouthandler", "timeout", "as_view", "bind", "asyncHandler".lowercased(), "catchasync"]

    /// Candidate handler names in a handler argument, best first: references before calls (a
    /// wrapper such as `hf.Handle(h.Get)` calls something else), the last one first. None for
    /// an anonymous function.
    static func handlerNames(_ argument: String) -> [String] {
        let text = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("(") || text.hasPrefix("{")
            || text.range(of: #"^(?:(?:func|async|function|lambda)\b|[\w$]+\s*=>)"#, options: .regularExpression) != nil { return [] }
        var references: [String] = [], calls: [String] = []
        let string = text.replacingOccurrences(of: #""[^"]*"|'[^']*'|`[^`]*`"#, with: "\"\"", options: .regularExpression) as NSString
        for match in SourceScan.regex(#"[A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)*"#).matches(in: string as String, range: NSRange(location: 0, length: string.length)) {
            let chain = string.substring(with: match.range)
            let after = match.range.location + match.range.length
            var next = after
            while next < string.length, SourceScan.isSpace(string.character(at: next)) { next += 1 }
            let called = next < string.length && string.character(at: next) == 40
            let last = String(chain.split(separator: ".").last ?? "").lowercased()
            if ["nil", "null", "true", "false", "this", "self", "req", "res", "ctx", "new"].contains(chain) { continue }
            if called {
                if !wrappers.contains(last) && !last.hasPrefix("apply") && !last.contains("middleware") { calls.append(chain) }
            } else {
                references.append(chain)
            }
        }
        // `X.as_view()` (Django) names the view X.
        if let view = SourceScan.matches(#"([\w.]+)\.as_view\s*\("#, in: text).first?[1] { references.append(view) }
        // A call that isn't a wrapper makes the handler: `users.Get(repo)` comes before `repo`.
        let factory = SourceScan.matches(#"^([A-Za-z_$][\w$.]*)\s*\("#, in: text).first.map { $0[1] }.flatMap { calls.contains($0) ? $0 : nil }
        var seen = Set<String>()
        return ([factory].compactMap { $0 } + references.reversed() + calls.reversed()).filter { seen.insert($0).inserted }
    }
}

/// Prefixes that apply to routes registered on a receiver: from a sub-router bound to a name, or
/// within a closure (Vapor `group`). Go's are read by `GoPrefixes`.
struct RoutePrefixes {
    var byReceiver: [String: String] = [:]
    var scoped: [(range: NSRange, receiver: String, prefix: String)] = []

    func prefix(receiver: String, offset: Int) -> String {
        if let scope = scoped.filter({ NSLocationInRange(offset, $0.range) && $0.receiver == receiver }).min(by: { $0.range.length < $1.range.length }) {
            return scope.prefix
        }
        return byReceiver[receiver] ?? ""
    }

    /// `r.With(auth)` → `r`; `s.mux` stays: the name routes are registered on.
    static func key(_ receiver: String) -> String {
        guard let call = receiver.firstIndex(of: "(") else { return receiver }
        let head = String(receiver[..<call])
        return head.contains(".") ? String(head[..<head.lastIndex(of: ".")!]) : head
    }
}

// MARK: - Go

/// Prefixes of the routers of a Go file. A variable's is the one it was last given before the route,
/// in the same function (`g := r.Group("/users")` in one, `g := r.Group("/orders")` in the next); a
/// field's (`s.api`) or package variable's holds in the whole file. A router passed to a function of
/// the file, or a function mounted on a path, carries its prefix there. Each is worked out from the
/// router it was made from, as that one was at that point.
private final class GoPrefixes {
    struct Binding {
        /// The router it's made from ("" for none) and what's added to its prefix.
        var parent: String
        var path: String
        var offset: Int
        /// `r.Mount("/admin", sub)`: holds for what `sub` registered before too.
        var mounted = false
        /// `router := newTraced(cfg, api)`: the prefix of the only argument that has one.
        var wraps: [String] = []
        /// Declared where it's bound (`:=`).
        var declared = false
    }

    private let file: ExtractionInput
    /// By variable: "<line of its function>:<name>", ":<name>" for the whole file.
    private var variables: [String: [Binding]] = [:]
    private var closures: [(range: NSRange, parameter: String, binding: Binding)] = []
    private var mountedFunctions: [String: Binding] = [:]
    private var passed: [String: [Binding]] = [:]
    /// Being worked out: a router mounted on itself, or functions calling each other, end there.
    private var pending = Set<String>()
    private var functions: [Int: ParsedFile.Symbol?] = [:]
    /// Where a function first declares a name, by key.
    private var declarations: [String: Int?] = [:]

    init(_ file: ExtractionInput) { self.file = file }

    private func function(at offset: Int) -> ParsedFile.Symbol? {
        let line = file.line(at: offset)
        if let known = functions[line] { return known }
        let found = file.function(at: line)
        functions[line] = .some(found)
        return found
    }

    /// The key of a name used at `offset`: its function's when it's a variable or parameter there.
    private func key(_ name: String, at offset: Int) -> String {
        guard !name.contains("."), let function = function(at: offset) else { return ":" + name }
        let local = "\(function.line):" + name
        if declarations[local] == nil { declarations[local] = .some(declaration(of: name, in: function)) }
        return declarations[local]!.map { $0 <= offset } == true ? local : ":" + name
    }

    private func declaration(of name: String, in function: ParsedFile.Symbol) -> Int? {
        let start = file.offset(ofLine: function.line)
        if file.isParameter(name, of: function) { return start }
        let end = function.endLine > function.line ? file.offset(ofLine: function.endLine) : file.string.length
        let escaped = NSRegularExpression.escapedPattern(for: name)
        return SourceScan.regex(#"\b"# + escaped + #"\b[\w\s,]*:=|\bvar\s+"# + escaped + #"\b"#)
            .firstMatch(in: file.text, range: NSRange(location: start, length: end - start))?.range.location
    }

    func bind(_ name: String, _ binding: Binding) { variables[key(name, at: binding.offset), default: []].append(binding) }
    func mount(function: String, _ binding: Binding) { mountedFunctions[function] = binding }
    func pass(to function: String, _ binding: Binding) { passed[function, default: []].append(binding) }
    func open(_ range: NSRange, parameter: String, _ binding: Binding) { closures.append((range, parameter, binding)) }

    /// The prefix of routes registered on `receiver` at `offset`.
    func prefix(_ receiver: String, at offset: Int) -> String {
        if let known = known(receiver, at: offset) { return known }
        guard let function = function(at: offset) else { return "" }
        if let known = guarded("func " + function.name, { [self] in
            if let mounted = mountedFunctions[function.name] { return value(mounted) }
            return passed[function.name]?.lazy.compactMap { self.known($0.parent, at: $0.offset) }.first
        }) { return known }
        // A parameter no call in the file fills, named as the one router of that name declared elsewhere in it.
        guard passed[function.name] == nil, file.isParameter(receiver, of: function) else { return "" }
        let namesakes = Set(variables.filter { $0.key.hasSuffix(":" + receiver) }.values.compactMap { $0.last { $0.declared }.flatMap(value) })
        return namesakes.count == 1 ? namesakes.first! : ""
    }

    /// The prefix a router was given, nil when nothing gives it one.
    private func known(_ receiver: String, at offset: Int) -> String? {
        if let closure = closures.filter({ NSLocationInRange(offset, $0.range) && $0.parameter == receiver }).min(by: { $0.range.length < $1.range.length }) {
            return value(closure.binding)
        }
        let name = key(receiver, at: offset)
        let bindings = (variables[name] ?? []).filter { name.hasPrefix(":") || $0.mounted || $0.offset < offset }
        return bindings.sorted { $0.offset > $1.offset }.lazy.compactMap { self.value($0) }.first
    }

    private func value(_ binding: Binding) -> String? {
        guarded("\(binding.offset) \(binding.path) \(binding.mounted)") { [self] in
            if binding.wraps.isEmpty { return EndpointExtractor.join(prefix(binding.parent, at: binding.offset), binding.path) }
            let wrapped = binding.wraps.compactMap { known($0, at: binding.offset) }
            return wrapped.count == 1 ? wrapped[0] : nil
        }
    }

    private func guarded(_ id: String, _ body: () -> String?) -> String? {
        guard pending.insert(id).inserted else { return nil }
        defer { pending.remove(id) }
        return body()
    }
}

enum GoRoutes {
    private static let verbs = "HandleFunc|Handle|Get|Post|Put|Patch|Delete|Head|Options|Connect|Trace|GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS|Any|All|Method|MethodFunc|Add|Match|Path"

    static func framework(_ imports: [String]) -> String {
        let known = [("gin-gonic/gin", "gin"), ("labstack/echo", "echo"), ("go-chi/chi", "chi"), ("gofiber/fiber", "fiber"), ("gorilla/mux", "gorilla"),
                     ("goji.io", "goji"), ("zenazn/goji", "goji"), ("julienschmidt/httprouter", "httprouter")]
        return known.first { needle, _ in imports.contains { $0.contains(needle) } }?.1 ?? "net/http"
    }

    private static func registrations(_ file: ExtractionInput) -> [NSTextCheckingResult] {
        file.matches(SourceScan.regex(#"\.(\#(verbs)|PathPrefix|Group|Route|Mount)\s*\("#))
    }

    /// A pattern argument's value: `pat.Get("/x")` → ("GET", "/x"), a string expression → (nil, value).
    static func pattern(_ argument: String, in file: ExtractionInput) -> (method: String?, path: String)? {
        if argument.hasPrefix("pat."), let open = argument.firstIndex(of: "("), argument.hasSuffix(")") {
            let verb = String(argument[argument.index(argument.startIndex, offsetBy: 4)..<open])
            guard let path = file.evaluate(String(argument[argument.index(after: open)..<argument.index(before: argument.endIndex)])) else { return nil }
            return (verb == "New" ? "ANY" : verb.uppercased(), path)
        }
        guard let value = file.evaluate(argument) else { return nil }
        // Go 1.22: "GET /users/{id}", optionally with a host before the path.
        if let match = SourceScan.matches(#"^([A-Z]+)\s+(\S+)$"#, in: value).first, EndpointExtractor.methods.contains(match[1]) {
            let rest = match[2]
            return (match[1], rest.hasPrefix("/") ? rest : rest.firstIndex(of: "/").map { String(rest[$0...]) } ?? "/")
        }
        return (nil, value)
    }

    /// The routers' prefixes, and where a sub-router is mounted rather than a route registered.
    private static func prefixes(_ file: ExtractionInput, calls: [NSTextCheckingResult]) -> (GoPrefixes, mounts: Set<Int>) {
        let functions = Set(file.parsed.symbols.filter { $0.kind == "function" || $0.kind == "method" }.map(\.name))
        let routers = Set(calls.map { RoutePrefixes.key(file.receiver(before: $0.range.location)) })
        let prefixes = GoPrefixes(file)
        /// Where a mounted handler's routes live: a sub-router's name, or a function of this file.
        func mountTarget(_ argument: String) -> (receiver: String?, function: String?) {
            var target = argument
            if let inner = SourceScan.matches(#"^http\.StripPrefix\(.*,\s*([\w.]+)\s*\)$"#, in: target).first?[1] { target = inner }
            if let name = SourceScan.matches(#"^([A-Za-z_]\w*)\s*\("#, in: target).first?[1], functions.contains(name) { return (nil, name) }
            if target.range(of: #"^[A-Za-z_][\w.]*$"#, options: .regularExpression) != nil {
                return functions.contains(target) ? (nil, target) : (target, nil)
            }
            return (nil, nil)
        }
        var mounts = Set<Int>()
        for call in calls {
            let verb = file.text(call.range(at: 1))
            guard ["PathPrefix", "Group", "Route", "Mount", "Handle", "HandleFunc"].contains(verb) else { continue }
            let dot = call.range.location
            let open = call.range.location + call.range.length - 1
            guard let arguments = file.arguments(at: open), let first = arguments.ranges.first.map(file.text) else { continue }
            let receiver = file.receiver(before: dot)
            let parent = RoutePrefixes.key(receiver)
            switch verb {
            case "PathPrefix", "Group":
                // `api := r.PathPrefix("/api").Subrouter()`, `s.v1 = e.Group("/v1")`.
                guard let value = file.evaluate(first),
                      let lhs = SourceScan.matches(#"([A-Za-z_][\w.]*)\s*(:?=)\s*$"#, in: file.lineText(before: dot - (receiver as NSString).length)).first
                else { continue }
                prefixes.bind(lhs[1], .init(parent: parent, path: value, offset: dot, declared: lhs[2] == ":="))
            case "Route":
                // chi: r.Route("/v1", func(r chi.Router) { … }).
                guard arguments.ranges.count >= 2, let value = file.evaluate(first),
                      let parameter = SourceScan.matches(#"^func\s*\(\s*(\w+)"#, in: file.text(arguments.ranges[1])).first?[1] else { continue }
                prefixes.open(arguments.ranges[1], parameter: parameter, .init(parent: parent, path: value, offset: dot))
            default:
                guard arguments.ranges.count == 2, let mounted = pattern(first, in: file), mounted.method == nil || mounted.method == "ANY" else { continue }
                let value = mounted.path
                let target = mountTarget(file.text(arguments.ranges[1]))
                // A net/http subtree ("/static/") is a route unless a router of this file is behind it.
                let isMount = verb == "Mount" || value.hasSuffix("/*")
                    || (value.hasSuffix("/") && value.count > 1 && (target.function != nil || target.receiver.map(routers.contains) == true))
                guard isMount, target.receiver != nil || target.function != nil else { continue }
                var base = value
                if base.hasSuffix("/*") { base.removeLast(2) }
                let binding = GoPrefixes.Binding(parent: parent, path: base, offset: dot, mounted: true)
                if let name = target.receiver { prefixes.bind(name, binding) }
                if let name = target.function { prefixes.mount(function: name, binding) }
                mounts.insert(dot)
            }
        }
        // A sub-router handed to a function of this file: `registerUsers(api)`, `s.users(h, api)`.
        for match in file.matches(SourceScan.regex(#"\b([A-Za-z_]\w*)\("#)) {
            let name = file.text(match.range(at: 1))
            guard functions.contains(name), let arguments = file.arguments(at: match.range.location + match.range.length - 1) else { continue }
            for argument in arguments.ranges.map(file.text) where argument.range(of: #"^[A-Za-z_][\w.]*$"#, options: .regularExpression) != nil {
                prefixes.pass(to: name, .init(parent: argument, path: "", offset: match.range.location))
            }
        }
        // A router wrapping a sub-router: `router := newTracedRouter(cfg, api)`.
        for match in file.matches(SourceScan.regex(#"\b([A-Za-z_]\w*)\s*(:?=)\s*[A-Za-z_][\w.]*\(([^()]*)\)"#)) {
            let names = file.text(match.range(at: 3)).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.range(of: #"^[A-Za-z_][\w.]*$"#, options: .regularExpression) != nil }
            guard !names.isEmpty else { continue }
            prefixes.bind(file.text(match.range(at: 1)), .init(parent: "", path: "", offset: match.range.location, wraps: names, declared: file.text(match.range(at: 2)) == ":="))
        }
        return (prefixes, mounts)
    }

    static func find(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        let calls = registrations(file)
        guard !calls.isEmpty else { return [] }
        let framework = framework(file.parsed.imports)

        /// `"GET"`, `http.MethodGet` or a constant → "GET".
        func method(_ argument: String) -> String? {
            file.evaluate(argument)?.uppercased() ?? SourceScan.matches(#"Method(\w+)$"#, in: argument).first.map { $0[1].uppercased() }
        }
        func chainedMethods(_ chain: [(name: String, arguments: [NSRange], end: Int)]) -> [String] {
            let listed = chain.first { $0.name == "Methods" }?.arguments.compactMap { method(file.text($0)) } ?? []
            return listed.isEmpty ? ["ANY"] : listed
        }

        // Prefixes first, then routes.
        let (prefixes, mounts) = prefixes(file, calls: calls)
        var routes: [EndpointExtractor.Route] = []
        for call in calls {
            let verb = file.text(call.range(at: 1))
            let dot = call.range.location
            guard !mounts.contains(dot), !["PathPrefix", "Group", "Route", "Mount"].contains(verb) else { continue }
            let open = call.range.location + call.range.length - 1
            guard let arguments = file.arguments(at: open) else { continue }
            let texts = arguments.ranges.map(file.text)
            let receiver = file.receiver(before: dot)
            guard !receiver.isEmpty else { continue }
            var methods: [String] = []
            var path: String?
            var handler = ""
            switch verb {
            case "HandleFunc", "Handle":
                if texts.count == 3, let verb = file.evaluate(texts[0]), EndpointExtractor.methods.contains(verb) {
                    // gin: r.Handle("GET", "/x", h).
                    methods = [verb]
                    path = file.evaluate(texts[1])
                    handler = texts[2]
                } else if texts.count >= 2, let registered = pattern(texts[0], in: file) {
                    path = registered.path
                    handler = texts[texts.count - 1]
                    // gorilla: .Methods("GET", "POST") after the registration.
                    methods = registered.method.map { [$0] } ?? chainedMethods(file.chain(after: arguments.end))
                }
            case "Path":
                // gorilla: r.Path("/x").Methods("GET").HandlerFunc(h).
                let chain = file.chain(after: arguments.end)
                guard let first = texts.first, let call = chain.first(where: { $0.name == "HandlerFunc" || $0.name == "Handler" }), let argument = call.arguments.first else { continue }
                path = file.evaluate(first)
                handler = file.text(argument)
                methods = chainedMethods(chain)
            case "Method", "MethodFunc", "Add":
                guard texts.count >= 3, let verb = method(texts[0]) else { continue }
                methods = [verb]
                path = file.evaluate(texts[1])
                handler = texts[2]
            case "Match":
                guard texts.count >= 3 else { continue }
                methods = SourceScan.matches(#""(\w+)""#, in: texts[0]).map { $0[1] }
                path = file.evaluate(texts[1])
                handler = texts[2]
            default:
                // chi, fiber, echo, gin, httprouter: r.Get("/x", h). net/http has no such methods,
                // and an HTTP client's `Post(url, contentType, body)` isn't a route.
                let last = receiver.split(separator: ".").last.map { String($0.prefix { $0 != "(" }) } ?? ""
                guard framework != "net/http", !last.lowercased().hasSuffix("client"),
                      texts.count >= 2, let value = file.evaluate(texts[0]), value.hasPrefix("/") else { continue }
                methods = [["Any", "All"].contains(verb) ? "ANY" : verb.uppercased()]
                path = value
                // echo's middlewares come after the handler: `e.GET("/x", h.Get, auth)`.
                handler = framework == "echo" ? texts[1] : texts[texts.count - 1]
            }
            guard var value = path, value.hasPrefix("/") || value.isEmpty, !methods.isEmpty else { continue }
            value = EndpointExtractor.join(prefixes.prefix(RoutePrefixes.key(receiver), at: dot), value)
            let names = EndpointExtractor.handlerNames(handler)
            for method in methods {
                routes.append(.init(method: method, path: value, line: file.line(at: dot), handler: names, framework: framework))
            }
        }
        return routes + GojiTables.find(file, prefixes: prefixes)
    }

    /// The prefix pass alone, for a file whose routers serve another file's routes.
    fileprivate static func prefixes(_ file: ExtractionInput) -> GoPrefixes { prefixes(file, calls: registrations(file)).0 }
}

/// goji routes listed as data and registered in a loop: `{pat.Get("/users"), h.Users.List}` in a
/// slice a function returns or a variable holds. The router they end up on is where that slice is
/// ranged over or handed over with a router (`wireRoutes(s.subMux, routes(h))`), in the same file
/// or another of the package.
private enum GojiTables {
    static func find(_ file: ExtractionInput, prefixes: GoPrefixes) -> [EndpointExtractor.Route] {
        guard file.text.contains("goji.io/pat") else { return [] }
        var routes: [EndpointExtractor.Route] = []
        var known: [String: String] = [:]
        for match in file.matches(SourceScan.regex(#"\bpat\.(?:Get|Post|Put|Patch|Delete|Head|Options|New)\("#)) {
            let offset = match.range.location
            guard !file.lineText(before: offset).contains("//"), let open = opening(before: offset, in: file), let entry = file.arguments(at: open) else { continue }
            // `Pattern: pat.Get("/x")` is the same field as `pat.Get("/x")`.
            let fields = entry.ranges.map { file.text($0).replacingOccurrences(of: #"^\w+\s*:\s*"#, with: "", options: .regularExpression) }.filter { !$0.isEmpty }
            guard fields.count >= 2, let index = fields.firstIndex(where: { $0.hasPrefix("pat.") }),
                  let registered = GoRoutes.pattern(fields[index], in: file), let method = registered.method, registered.path.hasPrefix("/") else { continue }
            let table = table(around: open, in: file)
            let key = table.map { "\($0.name) \($0.within?.location ?? -1)" } ?? ""
            let prefix = known[key] ?? table.flatMap { prefix(of: $0, in: file, prefixes: prefixes) } ?? ""
            known[key] = prefix
            routes.append(.init(method: method, path: EndpointExtractor.join(prefix, registered.path), line: file.line(at: offset),
                                handler: EndpointExtractor.handlerNames(fields[index + 1 < fields.count ? index + 1 : 0]), framework: "goji"))
        }
        return routes
    }

    /// The `{` of the composite literal a pattern is a field of, nil when it's anything else (an
    /// argument, a returned value, a statement).
    private static func opening(before offset: Int, in file: ExtractionInput) -> Int? {
        guard let open = bracket(before: offset, in: file) else { return nil }
        let before = file.text(NSRange(location: open + 1, length: offset - open - 1))
        return before.range(of: #"^\s*(?:[^,{}()=;]+,\s*)*(?:\w+\s*:\s*)?$"#, options: .regularExpression) != nil ? open : nil
    }

    /// The `{` around an offset; nil when a `(` or `[` is closer.
    private static func bracket(before offset: Int, in file: ExtractionInput) -> Int? {
        var depth = 0
        for index in stride(from: offset - 1, through: 0, by: -1) {
            switch file.units[index] {
            case 41, 93, 125: depth += 1
            case 40, 91, 123:
                if depth == 0 { return file.units[index] == 123 ? index : nil }
                depth -= 1
            default: break
            }
        }
        return nil
    }

    private struct Table {
        /// The variable holding it, or the function returning it.
        var name: String
        /// Where a local variable is known; nil for the whole package.
        var within: NSRange?
    }

    private static func table(around entry: Int, in file: ExtractionInput) -> Table? {
        guard let open = bracket(before: entry, in: file) else { return nil }
        let function = file.function(at: file.line(at: entry))
        let start = function.map { file.offset(ofLine: $0.line) } ?? 0
        let assigned = SourceScan.regex(#"(?m)(?:^\s*|\bvar\s+)(\w+)[^\n=:]*:?=\s*(?:\[|map\[)|\breturn\s+(?:\[|map\[)"#)
            .matches(in: file.text, range: NSRange(location: start, length: open - start)).last
        guard let assigned else { return nil }
        if assigned.range(at: 1).location == NSNotFound { return function.map { Table(name: $0.name) } }
        let name = file.text(assigned.range(at: 1))
        guard let function else { return Table(name: name) }
        // Built in a variable, then returned.
        let end = function.endLine > function.line ? file.offset(ofLine: function.endLine) : file.string.length
        let range = NSRange(location: start, length: max(end - start, 0))
        let returned = SourceScan.regex(#"\breturn\s+"# + name + #"\b"#).firstMatch(in: file.text, range: range) != nil
        return returned ? Table(name: function.name) : Table(name: name, within: range)
    }

    private static func prefix(of table: Table, in file: ExtractionInput, prefixes: GoPrefixes) -> String? {
        if let found = prefix(of: table, usedIn: file, prefixes: prefixes) { return found }
        guard table.within == nil else { return nil }
        for (path, text) in file.context.goSources(in: file.directory) where path != file.path && text.contains(table.name) && text.contains("goji.io") {
            let other = ExtractionInput(root: file.root, path: path, language: "go", text: text, parsed: CodeParser.parse(text, language: "go"), symbolIDs: [],
                                        files: file.files, context: file.context)
            if let found = prefix(of: table, usedIn: other, prefixes: GoRoutes.prefixes(other)) { return found }
        }
        return nil
    }

    /// The prefix of the router a file gives the table to, nil when it doesn't.
    private static func prefix(of table: Table, usedIn file: ExtractionInput, prefixes: GoPrefixes, depth: Int = 0) -> String? {
        let range = table.within ?? NSRange(location: 0, length: file.string.length)
        func matches(_ pattern: String, _ range: NSRange) -> [NSTextCheckingResult] { SourceScan.regex(pattern).matches(in: file.text, range: range) }
        // `for _, route := range routes(h) { mux.HandleFunc(route.Pattern, …) }`.
        for loop in matches(#"\brange\s+(?:\w+\.)*"# + table.name + #"\b(?:\([^{}\n]*\))?\s*\{"#, range) {
            let open = loop.range.location + loop.range.length - 1
            guard let close = file.closing(at: open),
                  let registered = matches(#"\.Handle(?:Func)?\("#, NSRange(location: open, length: close - open)).first else { continue }
            return prefixes.prefix(RoutePrefixes.key(file.receiver(before: registered.range.location)), at: registered.range.location)
        }
        // `wireRoutes(s.subMux, routes(h))`: the prefix of the only router beside it.
        for use in matches(#"\b"# + table.name + #"\b"#, range) {
            guard let open = call(around: use.range.location, in: file), let arguments = file.arguments(at: open) else { continue }
            let texts = arguments.ranges.map(file.text)
            guard texts.contains(where: { $0.range(of: #"^(?:\w+\.)*"# + table.name + #"(?:\(|$)"#, options: .regularExpression) != nil }) else { continue }
            let routers = Set(texts.filter { $0.range(of: #"^[A-Za-z_][\w.]*$"#, options: .regularExpression) != nil && $0 != table.name }
                .map { prefixes.prefix($0, at: open) }.filter { !$0.isEmpty })
            if routers.count == 1 { return routers.first }
        }
        // `table := routes(h)`, used under that name.
        guard depth < 2 else { return nil }
        for alias in matches(#"\b(\w+)\s*:?=\s*(?:\w+\.)*"# + table.name + #"\("#, range) {
            guard let function = file.function(at: file.line(at: alias.range.location)) else { continue }
            let start = alias.range.location + alias.range.length
            let end = function.endLine > function.line ? file.offset(ofLine: function.endLine) : file.string.length
            let local = Table(name: file.text(alias.range(at: 1)), within: NSRange(location: start, length: max(end - start, 0)))
            if let found = prefix(of: local, usedIn: file, prefixes: prefixes, depth: depth + 1) { return found }
        }
        return nil
    }

    /// The `(` of the call an offset is a direct argument of.
    private static func call(around offset: Int, in file: ExtractionInput) -> Int? {
        var depth = 0
        for index in stride(from: offset - 1, through: max(offset - 2_000, 0), by: -1) {
            switch file.units[index] {
            case 41, 93, 125: depth += 1
            case 40, 91, 123:
                if depth == 0 { return file.units[index] == 40 ? index : nil }
                depth -= 1
            default: break
            }
        }
        return nil
    }
}

// MARK: - TypeScript and JavaScript

enum ScriptRoutes {
    private static let serverModules = ["express", "koa", "@koa/router", "koa-router", "fastify", "hono", "restify", "polka", "@hapi/hapi", "router"]
    /// Receivers that are HTTP clients, whose `get('/x', options)` calls out instead of serving.
    private static let clientWords: Set<String> = ["axios", "http", "https", "httpclient", "$http", "client", "request", "superagent", "got", "ky",
                                                   "fetch", "supertest", "agent", "instance", "api"]

    static func find(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        nextJS(file) + nest(file) + routers(file)
    }

    private static func framework(_ file: ExtractionInput) -> String {
        for (module, name) in [("@nestjs", "nestjs"), ("fastify", "fastify"), ("hono", "hono"), ("koa", "koa"), ("@hapi", "hapi"), ("express", "express")]
        where file.parsed.imports.contains(where: { $0.hasPrefix(module) }) { return name }
        return "express"
    }

    /// Express-style routers: `router.get('/x', auth, handler)`, `router.route('/x').get(h)`,
    /// `fastify.route({ method, url, handler })`, with `app.use('/api', router)` prefixes.
    private static func routers(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        let calls = file.matches(SourceScan.regex(#"\.(get|post|put|patch|delete|del|head|options|all|route|use)\s*\("#))
        guard !calls.isEmpty else { return [] }
        let framework = framework(file)
        var prefixes = RoutePrefixes()
        var routerNames = Set<String>()
        for match in SourceScan.matches(#"(?:const|let|var)\s+(\w+)\s*(?::\s*[\w.<>]+)?\s*=\s*(?:new\s+)?((?:express\.)?Router|express|Koa|KoaRouter|Router|Hono|fastify|Fastify|polka)\s*\(([^)]*)\)"#, in: file.text) {
            routerNames.insert(match[1])
            if let prefix = SourceScan.matches(#"prefix\s*:\s*['"`]([^'"`]+)['"`]"#, in: match[3]).first?[1] { prefixes.byReceiver[match[1]] = prefix }
        }
        let serves = !routerNames.isEmpty || file.parsed.imports.contains { module in serverModules.contains { module == $0 || module.hasPrefix($0 + "/") } }
        guard serves else { return [] }

        func isClient(_ receiver: String) -> Bool {
            receiver.lowercased().split(separator: ".").contains { clientWords.contains(String($0)) || $0.hasSuffix("client") }
        }
        // app.use('/api', router)
        for call in calls where file.text(call.range(at: 1)) == "use" {
            guard let arguments = file.arguments(at: call.range.location + call.range.length - 1), arguments.ranges.count == 2,
                  let value = file.evaluate(file.text(arguments.ranges[0])), value.hasPrefix("/") else { continue }
            let target = file.text(arguments.ranges[1])
            guard target.range(of: #"^[A-Za-z_$][\w$.]*$"#, options: .regularExpression) != nil else { continue }
            let receiver = file.receiver(before: call.range.location)
            prefixes.byReceiver[target] = EndpointExtractor.join(prefixes.prefix(receiver: RoutePrefixes.key(receiver), offset: call.range.location), value)
        }

        var routes: [EndpointExtractor.Route] = []
        for call in calls {
            let verb = file.text(call.range(at: 1))
            guard verb != "use" else { continue }
            let dot = call.range.location
            let receiver = file.receiver(before: dot)
            let root = String(RoutePrefixes.key(receiver).split(separator: ".").first ?? "")
            guard !receiver.isEmpty, routerNames.contains(root) || !isClient(receiver),
                  let arguments = file.arguments(at: call.range.location + call.range.length - 1) else { continue }
            let texts = arguments.ranges.map(file.text)
            let prefix = prefixes.prefix(receiver: RoutePrefixes.key(receiver), offset: dot)
            let line = file.line(at: dot)
            if verb == "route" {
                if let object = texts.first, object.hasPrefix("{") {
                    // fastify.route({ method: 'GET', url: '/x', handler }) and hapi's server.route({ method, path, handler }).
                    guard let url = SourceScan.matches(#"\b(?:url|path)\s*:\s*(['"`][^'"`]*['"`])"#, in: object).first.flatMap({ SourceScan.literal($0[1]) }) else { continue }
                    var methods = SourceScan.matches(#"\bmethod\s*:\s*['"`](\w+)['"`]"#, in: object).map { $0[1] }
                    if let list = SourceScan.matches(#"\bmethod\s*:\s*\[([^\]]*)\]"#, in: object).first?[1] { methods += SourceScan.matches(#"['"`](\w+)['"`]"#, in: list).map { $0[1] } }
                    let handler = SourceScan.matches(#"\bhandler\s*:\s*([\w$.]+)"#, in: object).first?[1] ?? (object.range(of: #"\bhandler\s*[,}]"#, options: .regularExpression) != nil ? "handler" : "")
                    for method in methods.isEmpty ? ["ANY"] : methods {
                        routes.append(.init(method: method, path: EndpointExtractor.join(prefix, url), line: line, handler: handler.isEmpty ? [] : [handler], framework: framework))
                    }
                } else if texts.count == 1, let value = file.evaluate(texts[0]), value.hasPrefix("/") {
                    // router.route('/x').get(list).post(create)
                    for link in file.chain(after: arguments.end) where EndpointExtractor.methods.contains(link.name.uppercased()) || link.name == "all" {
                        routes.append(.init(method: link.name == "all" ? "ANY" : link.name, path: EndpointExtractor.join(prefix, value), line: line,
                                            handler: link.arguments.last.map { EndpointExtractor.handlerNames(file.text($0)) } ?? [], framework: framework))
                    }
                }
                continue
            }
            // A route has a handler after the path; a client's options object would come last.
            guard texts.count >= 2, let value = file.evaluate(texts[0]), value.hasPrefix("/") || value == "*",
                  let last = texts.last, !last.hasPrefix("{") else { continue }
            routes.append(.init(method: verb == "all" ? "ANY" : verb == "del" ? "DELETE" : verb, path: EndpointExtractor.join(prefix, value), line: line,
                                handler: EndpointExtractor.handlerNames(last), framework: framework))
        }
        return routes
    }

    /// NestJS: `@Get(':id')` on a method of a `@Controller('users')` class.
    private static func nest(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        guard file.text.contains("@Controller") else { return [] }
        var controllers: [(offset: Int, prefix: String)] = []
        for match in file.matches(SourceScan.regex(#"@Controller\s*\("#)) {
            guard let arguments = file.arguments(at: match.range.location + match.range.length - 1) else { continue }
            let first = arguments.ranges.first.map(file.text) ?? ""
            let prefix = SourceScan.literal(first) ?? SourceScan.matches(#"path\s*:\s*(['"`][^'"`]*['"`])"#, in: first).first.flatMap { SourceScan.literal($0[1]) } ?? ""
            controllers.append((match.range.location, prefix))
        }
        var routes: [EndpointExtractor.Route] = []
        for match in file.matches(SourceScan.regex(#"@(Get|Post|Put|Patch|Delete|Head|Options|All)\s*\("#)) {
            guard let controller = controllers.last(where: { $0.offset < match.range.location }),
                  let arguments = file.arguments(at: match.range.location + match.range.length - 1) else { continue }
            let sub = arguments.ranges.first.flatMap { SourceScan.literal(file.text($0)) } ?? ""
            let line = file.line(at: match.range.location)
            let handler = file.symbol(after: line).map { [$0.id] } ?? []
            let verb = file.text(match.range(at: 1))
            routes.append(.init(method: verb == "All" ? "ANY" : verb, path: EndpointExtractor.join("/" + controller.prefix, sub), line: line, handler: handler, framework: "nestjs"))
        }
        return routes
    }

    /// Next.js: `pages/api/**` files and `app/**/route.ts` handlers exported per method.
    private static func nextJS(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        let parts = file.path.split(separator: "/").map(String.init)
        let base = (file.fileName as NSString).deletingPathExtension
        if let pages = parts.firstIndex(of: "pages"), pages + 2 < parts.count, parts[pages + 1] == "api" {
            var segments = Array(parts[(pages + 1)..<(parts.count - 1)]) + [base]
            if base == "index" { segments.removeLast() }
            let handler = file.parsed.symbols.firstIndex { $0.signature.contains("export default") } ?? file.parsed.symbols.firstIndex { $0.name == "handler" }
            return [.init(method: "ANY", path: "/" + segments.joined(separator: "/"), line: 1, handler: handler.map { [file.symbolIDs[$0]] } ?? [], framework: "nextjs")]
        }
        guard base == "route", let app = parts.lastIndex(of: "app"), app < parts.count - 1 else { return [] }
        let segments = parts[(app + 1)..<(parts.count - 1)].filter { !($0.hasPrefix("(") && $0.hasSuffix(")")) && !$0.hasPrefix("@") }
        return file.parsed.symbols.indices.compactMap { index in
            let symbol = file.parsed.symbols[index]
            guard symbol.container.isEmpty, EndpointExtractor.methods.contains(symbol.name), symbol.signature.contains("export") else { return nil }
            return .init(method: symbol.name, path: "/" + segments.joined(separator: "/"), line: symbol.line, handler: [file.symbolIDs[index]], framework: "nextjs")
        }
    }
}

// MARK: - Python

enum PythonRoutes {
    static func find(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        decorated(file) + django(file)
    }

    /// Flask and FastAPI: `@app.route('/x', methods=[…])`, `@router.get('/x')`, with Blueprint and
    /// APIRouter prefixes set in the file.
    private static func decorated(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        let decorators = file.matches(SourceScan.regex(#"(?m)^[ \t]*@([\w.]+)\.(route|get|post|put|patch|delete|head|options|api_route)\s*\("#))
        guard !decorators.isEmpty else { return [] }
        let framework = file.parsed.imports.contains { $0.hasPrefix("fastapi") } ? "fastapi" : file.parsed.imports.contains { $0.hasPrefix("flask") } ? "flask" : "python"
        var prefixes: [String: String] = [:]
        func keyword(_ name: String, in arguments: [String]) -> String? {
            arguments.first { $0.hasPrefix(name + "=") || $0.hasPrefix(name + " =") }.flatMap { argument in
                argument.firstIndex(of: "=").flatMap { SourceScan.literal(argument[argument.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
            }
        }
        for match in file.matches(SourceScan.regex(#"(?m)^\s*(\w+)\s*=\s*(?:[\w.]+\.)?(?:Blueprint|APIRouter)\s*\("#)) {
            guard let arguments = file.arguments(at: match.range.location + match.range.length - 1) else { continue }
            if let prefix = keyword("url_prefix", in: arguments.ranges.map(file.text)) ?? keyword("prefix", in: arguments.ranges.map(file.text)) {
                prefixes[file.text(match.range(at: 1))] = prefix
            }
        }
        for match in file.matches(SourceScan.regex(#"\.(?:register_blueprint|include_router)\s*\("#)) {
            guard let arguments = file.arguments(at: match.range.location + match.range.length - 1), let target = arguments.ranges.first.map(file.text) else { continue }
            if let prefix = keyword("url_prefix", in: arguments.ranges.map(file.text)) ?? keyword("prefix", in: arguments.ranges.map(file.text)) {
                prefixes[target] = EndpointExtractor.join(prefix, prefixes[target] ?? "")
            }
        }
        var routes: [EndpointExtractor.Route] = []
        for match in decorators {
            guard let arguments = file.arguments(at: match.range.location + match.range.length - 1), let first = arguments.ranges.first,
                  let path = SourceScan.literal(file.text(first)) ?? file.evaluate(file.text(first)) else { continue }
            let texts = arguments.ranges.map(file.text)
            let verb = file.text(match.range(at: 2))
            var methods = [verb.uppercased()]
            if verb == "route" || verb == "api_route" {
                let list = texts.first { $0.hasPrefix("methods") }.map { SourceScan.matches(#"['"](\w+)['"]"#, in: $0).map { $0[1] } } ?? []
                methods = list.isEmpty ? ["GET"] : list
            }
            let line = file.line(at: match.range.location)
            let handler = file.symbol(after: line).map { [$0.id] } ?? []
            let receiver = file.text(match.range(at: 1))
            for method in methods {
                routes.append(.init(method: method, path: EndpointExtractor.join(prefixes[receiver] ?? "", path), line: line, handler: handler, framework: framework))
            }
        }
        return routes
    }

    /// Django: `path('users/<int:pk>/', views.detail)` and `re_path(r'^…$', …)` in URL modules.
    private static func django(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        guard file.fileName == "urls.py" || file.text.contains("urlpatterns") else { return [] }
        var routes: [EndpointExtractor.Route] = []
        for match in file.matches(SourceScan.regex(#"(?<![\w.])(path|re_path|url)\s*\("#)) {
            guard let arguments = file.arguments(at: match.range.location + match.range.length - 1), arguments.ranges.count >= 2,
                  var route = SourceScan.literal(file.text(arguments.ranges[0])) else { continue }
            let view = file.text(arguments.ranges[1])
            guard !view.hasPrefix("include") else { continue }
            if route.hasPrefix("^") { route.removeFirst() }
            routes.append(.init(method: "ANY", path: "/" + route, line: file.line(at: match.range.location), handler: EndpointExtractor.handlerNames(view), framework: "django"))
        }
        return routes
    }
}

// MARK: - Swift (Vapor)

enum VaporRoutes {
    static func find(_ file: ExtractionInput) -> [EndpointExtractor.Route] {
        guard file.parsed.imports.contains("Vapor") else { return [] }
        var prefixes = RoutePrefixes()
        func components(_ ranges: [NSRange]) -> [String] {
            ranges.map(file.text).prefix { !$0.contains(":") || SourceScan.literal($0) != nil }.compactMap(SourceScan.literal)
        }
        // let users = routes.grouped("users"); routes.group("admin") { admin in … }
        for match in file.matches(SourceScan.regex(#"let\s+(\w+)\s*=\s*([\w.]+)\.grouped\s*\("#)) {
            guard let arguments = file.arguments(at: match.range.location + match.range.length - 1) else { continue }
            let parent = prefixes.prefix(receiver: file.text(match.range(at: 2)), offset: match.range.location)
            prefixes.byReceiver[file.text(match.range(at: 1))] = EndpointExtractor.join(parent, "/" + components(arguments.ranges).joined(separator: "/"))
        }
        for match in file.matches(SourceScan.regex(#"([\w.]+)\.group\s*\("#)) {
            guard let arguments = file.arguments(at: match.range.location + match.range.length - 1) else { continue }
            let rest = file.string.substring(from: arguments.end)
            guard let parameter = SourceScan.matches(#"^\s*\{\s*(\w+)\s+in"#, in: String(rest.prefix(80))).first?[1] else { continue }
            let brace = arguments.end + (rest as NSString).range(of: "{").location
            guard let end = file.closing(at: brace) else { continue }
            let parent = prefixes.prefix(receiver: file.text(match.range(at: 1)), offset: match.range.location)
            prefixes.scoped.append((NSRange(location: brace, length: end - brace), parameter, EndpointExtractor.join(parent, "/" + components(arguments.ranges).joined(separator: "/"))))
        }
        var routes: [EndpointExtractor.Route] = []
        for match in file.matches(SourceScan.regex(#"\.(get|post|put|patch|delete|on)\s*\("#)) {
            guard let arguments = file.arguments(at: match.range.location + match.range.length - 1) else { continue }
            var texts = arguments.ranges.map(file.text)
            let receiver = file.receiver(before: match.range.location)
            var method = file.text(match.range(at: 1)).uppercased()
            if method == "ON" {
                guard let first = texts.first, first.hasPrefix(".") else { continue }
                method = String(first.dropFirst()).uppercased()
                texts.removeFirst()
            }
            let handler = texts.first { $0.hasPrefix("use:") }.map { String($0.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
            let trailing = String(file.string.substring(from: arguments.end).prefix(60))
            guard handler != nil || trailing.range(of: #"^\s*\{\s*(?:\(?\w+(?:\s*:\s*[\w.]+)?\)?\s*(?:async\s*)?(?:throws\s*)?(?:->\s*[\w.<>?\[\]]+\s*)?in\b|\$0)"#,
                                                   options: .regularExpression) != nil,
                  !receiver.isEmpty else { continue }
            let pathParts = texts.prefix { !$0.hasPrefix("use:") }.compactMap(SourceScan.literal)
            guard pathParts.count == texts.prefix(while: { !$0.hasPrefix("use:") }).count else { continue }
            let prefix = prefixes.prefix(receiver: RoutePrefixes.key(receiver), offset: match.range.location)
            routes.append(.init(method: method, path: EndpointExtractor.join(prefix, "/" + pathParts.joined(separator: "/")), line: file.line(at: match.range.location),
                                handler: handler.map(EndpointExtractor.handlerNames) ?? [], framework: "vapor"))
        }
        return routes
    }
}
