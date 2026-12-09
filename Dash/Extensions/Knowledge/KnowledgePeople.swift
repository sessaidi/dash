import Foundation

extension KnowledgeLinker {
    /// The same person seen by git, Jira, GitHub or Zoom: nodes whose names are the same full
    /// name (case and accents aside) get a `same_as` edge to one of them (git's, which carries
    /// the commits). Single words ("ada") are never merged: they're logins, not names.
    static func linkPeople(in store: KnowledgeStore) async throws {
        var groups: [String: [KnowledgeNode]] = [:]
        for person in try await store.nodes(kind: "person", limit: 100_000) {
            let key = normalizedName(person.name)
            guard key.contains(" ") else { continue }
            groups[key, default: []].append(person)
        }
        var edges: [KnowledgeEdge] = []
        for people in groups.values where people.count > 1 {
            let sorted = people.sorted { ($0.source == "git" ? 0 : 1, $0.id) < ($1.source == "git" ? 0 : 1, $1.id) }
            for other in sorted.dropFirst() { edges.append(KnowledgeEdge(src: other.id, dst: sorted[0].id, kind: "same_as", source: "people")) }
        }
        try await store.removeEdges(source: "people")
        try await store.upsert(edges)
    }

    /// "Ada  Lovelace", "ada lovelace", "Adá Lovelace" → "ada lovelace".
    static func normalizedName(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter }.joined(separator: " ")
    }
}
