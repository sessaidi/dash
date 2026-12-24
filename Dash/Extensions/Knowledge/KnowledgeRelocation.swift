import Foundation

/// A clone moved or renamed keeps its graph: what Dashii studied about it (summaries, concepts),
/// its history links and what tickets and notes say about it.
extension KnowledgeStore {
    /// Rewrites every id, repository, source, ref, vector and meta key under the repository at
    /// `old` (an absolute path) to `new`. The path counts where it's followed by "/", "#" or ":"
    /// or ends the value, so "/code/billing" never touches "/code/billing-v2".
    func moveRepository(from old: String, to new: String) throws {
        guard old != new else { return }
        guard try node("repo:" + new) == nil else { throw StoreError.sqlite("\(new) is already in the knowledge graph.") }
        func moved(_ column: String) -> String {
            """
            CASE WHEN substr(\(column), -length(?1)) = ?1 THEN substr(\(column), 1, length(\(column)) - length(?1)) || ?2
                 ELSE replace(replace(replace(\(column), ?1 || '/', ?2 || '/'), ?1 || '#', ?2 || '#'), ?1 || ':', ?2 || ':') END
            """
        }
        let columns: [(table: String, columns: [String])] = [
            ("nodes", ["id", "repo", "url"]), ("edges", ["src", "dst", "source"]), ("refs", ["file", "repo", "src", "names"]),
            ("repo_keys", ["repo"]), ("file_stamps", ["repo"]), ("vectors", ["id", "repo"]), ("meta", ["key"]),
        ]
        try transaction {
            for (table, names) in columns {
                let set = names.map { "\($0) = \(moved($0))" }.joined(separator: ", ")
                let touched = names.map { "instr(\($0), ?1) > 0" }.joined(separator: " OR ")
                try run("UPDATE \(table) SET \(set) WHERE \(touched)", [old, new])
            }
        }
    }
}
