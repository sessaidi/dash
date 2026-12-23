import Foundation

extension KnowledgeLinker {
    /// Names tools put where no real name is known ("Former user" in Jira, "Your Name" from an
    /// unset git config, bots): everyone behind them would become one person.
    static let placeholderNames: Set<String> = [
        "former user", "your name", "your full name", "unknown", "unknown user", "deleted user", "root", "github", "jira",
        "gitlab", "github actions", "github enterprise", "no reply", "noreply", "admin", "administrator", "system administrator",
        "first last", "firstname lastname", "anonymous", "ghost",
    ]

    /// The same person seen by git, Jira, GitHub or Zoom: nodes whose names are the same full
    /// name (case and accents aside) get a `same_as` edge to one of them (git's, which carries
    /// the commits). Single words ("ada") are never merged: they're logins, not names, and
    /// neither are placeholder names or bots. One person committing from a work and a personal
    /// address is common, two different people with one full name much rarer: same full name,
    /// same person.
    static func linkPeople(in store: KnowledgeStore) async throws {
        var groups: [String: [KnowledgeNode]] = [:]
        for person in try await store.nodes(kind: "person", limit: 100_000) {
            let key = normalizedName(person.name)
            guard key.contains(" "), !placeholderNames.contains(key), !key.hasSuffix(" bot") else { continue }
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

    /// The login an email stands for: "ada@acme.test" and "ada+work@acme.test" → "ada", and
    /// GitHub's "123+ada@users.noreply.github.com" → "ada". Anything else is its own login.
    static func login(of email: String) -> String {
        let lowered = email.lowercased()
        guard let at = lowered.firstIndex(of: "@") else { return lowered }
        let local = lowered[..<at]
        if lowered.hasSuffix("@users.noreply.github.com"), let plus = local.lastIndex(of: "+") {
            return String(local[local.index(after: plus)...])
        }
        return String(local.prefix { $0 != "+" })
    }
}
