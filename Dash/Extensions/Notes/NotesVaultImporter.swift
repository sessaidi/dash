import CryptoKit
import Foundation

/// Brings a notes folder (the old vault of `.md` files) into the notes database, once. The
/// folder is only read: files through `Data(contentsOf:)`, the tree, order and views through a
/// `NotesStore` that never saves, so what's imported is exactly what Notes showed. Everything
/// goes in one transaction and is checked before it's committed (note count, folder paths,
/// sibling order, bodies and properties after a Markdown round trip, views); any difference
/// rolls it all back.
@MainActor
struct NotesVaultImporter {
    let vault: URL
    let database: NotesDatabase
    /// Tests: changes the database after the import is written and before it's checked.
    var tamper: ((NotesDatabase) throws -> Void)?

    struct Report: Equatable {
        /// Notes added.
        var imported = 0
        /// Plain folders added.
        var folders = 0
        /// Collection views added.
        var views = 0
        /// Notes whose Markdown, written back from the database, is the file's bytes exactly.
        var byteExact = 0
        var updated = 0
        var skipped = 0
        var conflicts: [String] = []
        var alreadyImported = false
    }

    enum Failure: LocalizedError, Equatable {
        case noVault
        case unreadable(String)
        case verification([String])

        var errorDescription: String? {
            switch self {
            case .noVault: "There's no notes folder to import."
            case .unreadable(let path): "“\(path)” couldn't be read as text."
            case .verification(let problems): "The imported notes didn't match the folder: " + problems.prefix(5).joined(separator: "; ")
            }
        }
    }

    /// A note file of the vault and what it holds.
    private struct Source {
        let file: NoteFile
        let path: String
        let text: String
        let sha256: String
    }

    @discardableResult
    func run() throws -> Report {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vault.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure.noVault
        }
        let store = NotesStore(vault: vault)
        store.reload()
        let sources = try store.notes.map(source)
        let bySourcePath = Dictionary(sources.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let manifest = try manifest(sources)
        var report = Report()
        try database.connection.transaction {
            let hadNotes = try !database.allRecords().isEmpty
            var ids: [String: NoteID] = [:]
            try importLevel(store.tree, parent: nil, sources: bySourcePath, ids: &ids, report: &report)
            report.views = try importViews(store)
            try tamper?(database)
            let problems = try verify(store: store, sources: sources, ids: ids, checkCount: !hadNotes)
            guard problems.isEmpty else { throw Failure.verification(problems) }
            try database.setMeta("import.manifest", manifest)
            try database.setMeta("import.date", ISO8601DateFormatter().string(from: .now))
        }
        return report
    }

    // MARK: Reading the vault

    private func source(_ file: NoteFile) throws -> Source {
        let path = Self.path(of: file)
        guard let data = try? Data(contentsOf: file.url), let text = String(data: data, encoding: .utf8) else { throw Failure.unreadable(path) }
        return Source(file: file, path: path, text: text, sha256: SHA256.hash(data: data).hex)
    }

    /// "Folder/Title.md", the note's place in the vault.
    private static func path(of file: NoteFile) -> String {
        file.folder.isEmpty ? file.url.lastPathComponent : "\(file.folder)/\(file.url.lastPathComponent)"
    }

    /// One hash over every note, the order file and the view files: the vault as imported.
    private func manifest(_ sources: [Source]) throws -> String {
        var lines = sources.map { "\($0.path)\t\($0.sha256)" }
        let dash = vault.appending(path: ".dash", directoryHint: .isDirectory)
        let order = dash.appending(path: "order.json")
        if let data = try? Data(contentsOf: order) { lines.append(".dash/order.json\t\(SHA256.hash(data: data).hex)") }
        let views = dash.appending(path: "views", directoryHint: .isDirectory)
        for url in (try? FileManager.default.contentsOfDirectory(at: views, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url) { lines.append(".dash/views/\(url.lastPathComponent)\t\(SHA256.hash(data: data).hex)") }
        }
        return SHA256.hash(data: Data(lines.sorted().joined(separator: "\n").utf8)).hex
    }

    // MARK: Writing the database

    /// One level of the tree, in the order Notes shows it, then each row's own level.
    private func importLevel(_ nodes: [NoteNode], parent: NoteID?, sources: [String: Source], ids: inout [String: NoteID],
                             report: inout Report) throws {
        for (index, node) in nodes.enumerated() {
            let id: NoteID
            if let file = node.note, let source = sources[Self.path(of: file)] {
                let parts = NoteMarkdownCodec.decode(source.text)
                let record = try database.insert(title: file.title, in: parent, at: index, body: parts.body,
                                                  extraFrontMatter: parts.extraFrontMatter, properties: parts.properties,
                                                  created: file.created ?? file.modified, modified: file.modified, uniquing: false)
                try database.recordImportSource(path: source.path, sha256: source.sha256, node: record.id, version: record.version)
                report.imported += 1
                if NoteMarkdownCodec.encode(parts) == source.text { report.byteExact += 1 }
                id = record.id
                ids[source.path] = id
            } else {
                id = try database.insert(.folder, title: node.title, in: parent, at: index, uniquing: false).id
                report.folders += 1
            }
            try importLevel(node.children ?? [], parent: id, sources: sources, ids: &ids, report: &report)
        }
    }

    /// The collections' saved views (the ones that differ from a fresh collection's), under
    /// "all-notes" or the id of their top-level folder or note.
    private func importViews(_ store: NotesStore) throws -> Int {
        var count = 0
        for collection in store.collections {
            let file = store.collectionFile(collection)
            guard file != NoteCollectionFile(collection: collection) else { continue }
            let key: String
            if collection.folder.isEmpty {
                key = NotesDatabase.collectionID(nil)
            } else {
                guard let node = try database.children(of: nil).first(where: { $0.title == collection.folder }) else { continue }
                key = NotesDatabase.collectionID(node.id)
            }
            try database.setView(String(decoding: try NotesStore.viewEncoder.encode(file), as: UTF8.self), for: key)
            count += 1
        }
        return count
    }

    // MARK: Verification

    /// What differs between the vault and the database; empty when the import is faithful.
    private func verify(store: NotesStore, sources: [Source], ids: [String: NoteID], checkCount: Bool) throws -> [String] {
        var problems: [String] = []
        if checkCount {
            let notes = try database.allRecords().filter { $0.kind == .note }.count
            if notes != sources.count { problems.append("\(sources.count) notes in the folder, \(notes) in the database") }
        }
        for source in sources.sorted(by: { $0.path < $1.path }) {
            let known = try ids[source.path] ?? database.importSource(source.path)?.nodeID
            guard let id = known, let record = try database.record(id), record.deleted == nil else {
                problems.append("\(source.path): missing")
                continue
            }
            if record.title != source.file.title { problems.append("\(source.path): titled “\(record.title)”") }
            let folder = source.file.folder.isEmpty ? [] : source.file.folder.split(separator: "/").map(String.init)
            if try database.path(of: id) != folder { problems.append("\(source.path): in the wrong folder") }
            let expected = NoteMarkdownCodec.decode(source.text)
            let stored = NoteMarkdownParts(properties: try database.properties(of: id), extraFrontMatter: record.extraFrontMatter, body: record.body)
            if stored != expected || NoteMarkdownCodec.decode(NoteMarkdownCodec.encode(stored)) != expected {
                problems.append("\(source.path): text or properties differ")
            }
        }
        problems += try verifyOrder(store.tree, parent: nil, path: "")
        for collection in store.collections {
            let file = store.collectionFile(collection)
            guard file != NoteCollectionFile(collection: collection) else { continue }
            let key = collection.folder.isEmpty ? NotesDatabase.collectionID(nil)
                : try database.children(of: nil).first { $0.title == collection.folder }.map { NotesDatabase.collectionID($0.id) }
            guard let key, let json = try database.view(key),
                  (try? JSONDecoder().decode(NoteCollectionFile.self, from: Data(json.utf8))) == file else {
                problems.append("the views of “\(collection.name)” differ")
                continue
            }
        }
        return problems
    }

    /// Each level's rows in the database come in the vault's order, with the same kinds.
    private func verifyOrder(_ nodes: [NoteNode], parent: NoteID?, path: String) throws -> [String] {
        let children = try database.children(of: parent)
        let shown = nodes.map { "\($0.note == nil ? "folder" : "note"):\($0.title)" }
        let stored = children.map { "\($0.kind.rawValue):\($0.title)" }
        var problems = shown == stored ? [] : ["“\(path.isEmpty ? "the top level" : path)” is in another order"]
        for node in nodes {
            guard let child = children.first(where: { $0.title == node.title && ($0.kind == .folder) == (node.note == nil) }) else { continue }
            problems += try verifyOrder(node.children ?? [], parent: child.id, path: path.isEmpty ? node.title : "\(path)/\(node.title)")
        }
        return problems
    }
}

extension SHA256.Digest {
    /// Lowercase hexadecimal.
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
