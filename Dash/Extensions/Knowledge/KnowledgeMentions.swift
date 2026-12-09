import Foundation
import SQLite3

/// What the code graph can recognise in a ticket, PR, note, meeting or doc: symbols by their
/// distinctive names, files by path, endpoints by URL path, and tables, topics and services by
/// name. Built once per refresh from the store; `mentions(in:)` gives the ids a text names, each
/// with how sure the match is (the `mentions` edge's weight).
struct MentionIndex: Sendable {
    /// Identifier → symbol ids, for names few enough symbols share to mean one thing.
    var symbols: [String: [String]] = [:]
    /// The last one, two or three segments of a file's path → file ids.
    var paths: [String: [String]] = [:]
    /// Path with parameters written `{}` → endpoint ids (any method).
    var endpoints: [String: [String]] = [:]
    /// Lowercased table, topic and service name → ids.
    var names: [String: [String]] = [:]

    static let symbolLimit = 3
    static let fileExtensions = "swift|go|ts|tsx|js|jsx|mjs|py|rb|java|kt|rs|cs|php|proto|graphql|gql|sql|ya?ml|json|toml|tf|sh|md"

    static func load(from store: KnowledgeStore) async throws -> MentionIndex {
        var index = MentionIndex()
        for (name, id) in try await store.pairs("SELECT name, id FROM nodes WHERE kind = 'symbol'") where isDistinctive(name) {
            index.symbols[name, default: []].append(id)
        }
        index.symbols = index.symbols.filter { $0.value.count <= symbolLimit }
        for (path, id) in try await store.pairs("SELECT path, id FROM nodes WHERE kind = 'file'") {
            let segments = path.split(separator: "/")
            for count in 1...min(3, max(segments.count, 1)) where !segments.isEmpty {
                index.paths[segments.suffix(count).joined(separator: "/"), default: []].append(id)
            }
        }
        for (id, _) in try await store.pairs("SELECT id, name FROM nodes WHERE kind = 'endpoint'") {
            guard let space = id.firstIndex(of: " ") else { continue }
            index.endpoints[String(id[id.index(after: space)...]), default: []].append(id)
        }
        for (name, id) in try await store.pairs("SELECT name, id FROM nodes WHERE kind IN ('table', 'topic', 'service')") where name.count >= 3 {
            index.names[name.lowercased(), default: []].append(id)
        }
        return index
    }

    /// A name that reads as code rather than a word: camelCase, PascalCase with a second word,
    /// or snake_case, six characters or more.
    static func isDistinctive(_ name: String) -> Bool {
        guard name.count >= 6, name.first?.isLetter == true || name.first == "_" else { return false }
        let characters = Array(name)
        let hasCase = zip(characters, characters.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
        let hasUnderscore = name.dropFirst().dropLast().contains("_") && name.contains { $0.isLetter }
        return hasCase || hasUnderscore
    }

    /// An endpoint path as the graph writes it: numbers, UUIDs and parameters (`:id`, `{id}`,
    /// `<id>`) become `{}`; a trailing slash and the query go.
    static func endpointPath(_ raw: String) -> String {
        // A path at the end of a sentence keeps its full stop otherwise.
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,:;"))
        let path = trimmed.split(separator: "?").first.map(String.init) ?? trimmed
        let segments = path.split(separator: "/").map { segment -> String in
            let text = String(segment)
            if text.hasPrefix(":") || (text.hasPrefix("{") && text.hasSuffix("}")) || (text.hasPrefix("<") && text.hasSuffix(">")) { return "{}" }
            if text.allSatisfy(\.isNumber) { return "{}" }
            if text.count == 36, text.filter({ $0 == "-" }).count == 4 { return "{}" }
            return text
        }
        return "/" + segments.joined(separator: "/")
    }

    private static let identifier = try! NSRegularExpression(pattern: #"\b[A-Za-z_][A-Za-z0-9_]{5,}\b"#)
    private static let filePath = try! NSRegularExpression(pattern: #"[A-Za-z0-9_.\-/]*[A-Za-z0-9_\-]\.(?:"# + fileExtensions + #")\b"#)
    private static let urlPath = try! NSRegularExpression(pattern: #"(?:\b(GET|POST|PUT|PATCH|DELETE)\s+)?(?<![A-Za-z0-9.])(/[A-Za-z0-9_\-.{}:<>]+(?:/[A-Za-z0-9_\-.{}:<>]+)+)"#)
    private static let backticked = try! NSRegularExpression(pattern: #"`([^`\n]{3,80})`"#)
    private static let nameToken = try! NSRegularExpression(pattern: #"[A-Za-z0-9][A-Za-z0-9_.\-]{2,}[A-Za-z0-9]"#)

    /// The graph ids `text` names, most certain first, at most `limit`.
    func mentions(in text: String, limit: Int = 25) -> [(id: String, weight: Double)] {
        var best: [String: Double] = [:]
        func add(_ ids: [String], _ weight: Double) {
            for id in ids where weight > (best[id] ?? 0) { best[id] = weight }
        }
        func strings(_ regex: NSRegularExpression, group: Int = 0) -> [String] {
            regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                Range(match.range(at: group), in: text).map { String(text[$0]) }
            }
        }
        for name in Set(strings(Self.identifier)) where Self.isDistinctive(name) {
            if let ids = symbols[name] { add(ids, ids.count == 1 ? 0.8 : 0.5) }
        }
        for path in Set(strings(Self.filePath)) {
            let segments = path.split(separator: "/")
            for count in stride(from: min(3, segments.count), through: 1, by: -1) {
                // A bare file name ("AGENTS.md") must be the only one; with folders, two may share it.
                guard let ids = paths[segments.suffix(count).joined(separator: "/")], ids.count <= (count > 1 ? 2 : 1) else { continue }
                add(ids, count > 1 ? 1.0 : 0.7)
                break
            }
        }
        for match in Self.urlPath.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let pathRange = Range(match.range(at: 2), in: text) else { continue }
            let path = Self.endpointPath(String(text[pathRange]))
            guard let ids = endpoints[path], ids.count <= 6 else { continue }
            let method = Range(match.range(at: 1), in: text).map { String(text[$0]) }
            let chosen = method.map { method in ids.filter { $0.hasPrefix("endpoint:" + method + " ") } } ?? ids
            add(chosen.isEmpty ? ids : chosen, 0.9)
        }
        // Names that are only words ("users") count when they're written as code.
        let code = Set(strings(Self.backticked, group: 1).map { $0.lowercased() })
        for token in Set(strings(Self.nameToken).map { $0.lowercased() } + code) {
            guard let ids = names[token], ids.count <= 3 else { continue }
            if code.contains(token) { add(ids, 0.8) } else if token.contains(where: { "-_.".contains($0) }) { add(ids, 0.6) }
        }
        return best.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(limit).map { ($0.key, $0.value) }
    }
}

extension KnowledgeStore {
    /// Two text columns of a query's rows.
    func pairs(_ sql: String, _ values: [Any?] = []) throws -> [(String, String)] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(statement, values)
        var result: [(String, String)] = []
        while sqlite3_step(statement) == SQLITE_ROW { result.append((text(statement, 0), text(statement, 1))) }
        return result
    }
}
