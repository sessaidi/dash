import DashKit
import Foundation

/// Brings what extensions know (tickets, PRs, agent sessions, meetings, notes) into the graph
/// and connects it to the code: explicit links from the entity, ticket keys mentioned in its
/// text, and repository/file references resolved to the local clones.
enum KnowledgeLinker {
    private static let ticketPattern = try! NSRegularExpression(pattern: #"\b([A-Z][A-Z0-9]{1,9}-[1-9][0-9]{0,6})\b"#)

    /// Prefixes of standards, algorithms and versions written like a ticket key ("UTF-8",
    /// "SHA-256", "ISO-8601", "RFC-7231", "CVE-2024"): each would become a phantom ticket that
    /// links everything mentioning it.
    static let notTicketPrefixes: Set<String> = [
        "UTF", "UCS", "SHA", "ISO", "AES", "RSA", "RFC", "TLS", "HTTP", "IPV", "ECMA",
        "ANSI", "IEEE", "CVE", "CWE", "UTC", "GMT", "JSR", "WCAG", "GPT", "COVID",
    ]

    /// Short prefixes that are also plausible project keys ("PS-123", "ES-42"): not a ticket only
    /// with the numbers the standard uses ("PS-256", "MD-5", "ES-2015", "SSL-3").
    static let standardNumbers: [String: Set<Int>] = [
        "PS": [256, 384, 512], "RS": [256, 384, 512], "HS": [256, 384, 512], "ES": Set([5, 6, 256, 384, 512] + Array(2015...2035)),
        "MD": [2, 4, 5], "SSL": [2, 3], "DES": [3], "PEP": [8, 20, 257, 484],
    ]

    /// Whether a key-shaped word names a standard or an algorithm rather than a ticket.
    static func isStandard(_ key: String) -> Bool {
        let parts = key.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return false }
        if notTicketPrefixes.contains(parts[0]) { return true }
        return Int(parts[1]).map { standardNumbers[parts[0]]?.contains($0) == true } ?? false
    }

    /// Jira-style keys ("PROJ-123") in a text, in order, without repeats.
    static func ticketKeys(in text: String) -> [String] {
        var seen = Set<String>()
        return ticketPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }.filter { key in
            !isStandard(key) && seen.insert(key).inserted
        }
    }

    /// Replaces everything `source` (an extension id) handed in before with `entities`. With
    /// `mentions`, what each entity's text names of the code (symbols, files, endpoints, tables…)
    /// becomes `mentions` edges weighted by how sure the match is.
    static func ingest(_ entities: [KnowledgeEntity], source: String, into store: KnowledgeStore, mentions: MentionIndex? = nil) async throws {
        var nodes: [KnowledgeNode] = []
        var edges: [KnowledgeEdge] = []
        var placeholders: [KnowledgeNode] = []
        for entity in entities {
            nodes.append(KnowledgeNode(id: entity.id, kind: entity.kind, name: entity.title, qualified: key(of: entity.id),
                                       signature: String(entity.text.prefix(entity.kind == "doc" ? 20_000 : 4000)), url: entity.url?.absoluteString ?? "",
                                       source: source, updated: entity.updated ?? .now))
            for link in entity.links {
                guard let target = try await resolve(link.to, store: store) else { continue }
                edges.append(KnowledgeEdge(src: entity.id, dst: target, kind: link.kind, source: source))
                if target.hasPrefix("ticket:") || target.hasPrefix("person:") || target.hasPrefix("pr:") {
                    placeholders.append(placeholder(target))
                }
            }
            for ticket in ticketKeys(in: entity.title + "\n" + entity.text) where "ticket:" + ticket != entity.id {
                edges.append(KnowledgeEdge(src: entity.id, dst: "ticket:" + ticket, kind: "mentions", source: source))
                placeholders.append(placeholder("ticket:" + ticket))
            }
            if let mentions, entity.kind != "person" {
                for mention in mentions.mentions(in: entity.title + "\n" + entity.text) {
                    edges.append(KnowledgeEdge(src: entity.id, dst: mention.id, kind: "mentions", weight: mention.weight, source: source))
                }
            }
        }
        // Placeholders first, so an entity handed in now replaces a placeholder for the same id.
        try await store.ensure(placeholders)
        try await store.removeEdges(source: source)
        try await store.upsert(nodes)
        try await store.upsert(edges)
        try await store.prune(source: source, keep: Set(nodes.map(\.id)))
    }

    /// What `ingest` would write for these entities, as a hash (FNV-1a over every field and link,
    /// and the code's revision, which the mentions depend on): the same fingerprint as last time
    /// means there's nothing to write.
    static func fingerprint(_ entities: [KnowledgeEntity], codeRevision: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        func add(_ text: String) {
            for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
            hash = (hash ^ 0x1f) &* 0x100000001b3
        }
        add(codeRevision)
        for entity in entities {
            for field in [entity.id, entity.kind, entity.title, entity.text, entity.url?.absoluteString ?? "",
                          entity.updated.map { String($0.timeIntervalSince1970) } ?? ""] { add(field) }
            for link in entity.links { add(link.to); add(link.kind) }
        }
        return String(hash, radix: 36)
    }

    /// "repo:owner/name" and "repofile:owner/name:path" become the local clone's nodes (nil
    /// when that repository isn't indexed); other ids pass through.
    static func resolve(_ id: String, store: KnowledgeStore) async throws -> String? {
        if id.hasPrefix("repo:"), !id.dropFirst(5).hasPrefix("/") {
            return try await store.node(qualified: String(id.dropFirst(5)), kind: "repo")?.id
        }
        if id.hasPrefix("repofile:") {
            let rest = id.dropFirst(9)
            guard let colon = rest.firstIndex(of: ":") else { return nil }
            guard let repo = try await store.node(qualified: String(rest[..<colon]), kind: "repo") else { return nil }
            let path = String(rest[rest.index(after: colon)...])
            let file = "file:" + String(repo.id.dropFirst(5)) + "/" + path
            return try await store.node(file) != nil ? file : nil
        }
        return id
    }

    private static func key(of id: String) -> String {
        id.firstIndex(of: ":").map { String(id[id.index(after: $0)...]) } ?? id
    }

    private static func placeholder(_ id: String) -> KnowledgeNode {
        let kind = String(id.prefix { $0 != ":" })
        return KnowledgeNode(id: id, kind: kind, name: key(of: id), qualified: key(of: id), source: "link")
    }
}

/// Builds Dash's own entities: notes (with their [[links]]).
@MainActor
enum BuiltInKnowledge {
    static func notes(_ store: NotesStore) -> [KnowledgeEntity] {
        store.notes.map { note in
            let text = store.read(note)
            let links = NotesStore.links(in: text).map { KnowledgeLink(to: "note:" + $0, kind: "links_to") }
            return KnowledgeEntity(id: "note:" + note.title, kind: "note", title: note.title, text: text,
                                   url: note.url, updated: note.modified, links: links)
        }
    }
}
