import CryptoKit
import Foundation

/// Brings a notes folder (the old vault of `.md` files) into the notes database, once. The
/// folder is only read: files through `Data(contentsOf:)`, the tree, order and views through a
/// `NotesStore` that never saves, so what's imported is exactly what Notes showed. Everything
/// goes in one transaction and is checked before it's committed (note count, folder paths,
/// sibling order, bodies and properties after a Markdown round trip, views); any difference
/// rolls it all back. Run again, it brings only what changed in the folder since: an unchanged
/// file is skipped, a changed one replaces its note unless the note was edited (or deleted) in
/// Dash since, which is reported as a conflict and left alone; a new file becomes a new note
/// right after the one before it in the folder. Only `snapshot()` needs the main actor (it
/// asks a `NotesStore` what Notes showed); the rest can run anywhere.
struct NotesVaultImporter: Sendable {
    let vault: URL
    let database: NotesDatabase
    /// Written as the database's `notes.home` with the import, in its transaction: the database
    /// is the notes' once their import is in, not before.
    var home: String?
    /// Tests: changes the database after the import is written and before it's checked.
    var tamper: (@Sendable (NotesDatabase) throws -> Void)?

    /// What Notes showed of the folder: its tree in order, its notes, and each collection's
    /// saved views. Taken on the main actor, read anywhere.
    struct Snapshot: Sendable {
        let tree: [NoteNode]
        let notes: [NoteFile]
        let views: [(collection: NoteCollection, file: NoteCollectionFile)]
    }

    /// Lists the folder as Notes does (no file's text is read here).
    @MainActor
    func snapshot() -> Snapshot {
        let store = NotesStore(vault: vault)
        store.reload()
        return Snapshot(tree: store.tree, notes: store.notes, views: store.collections.map { ($0, store.collectionFile($0)) })
    }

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
        /// What in the folder isn't a note Dash reads (images, other text files, links, cloud
        /// placeholders, empty folders), and notes waiting under one deleted in Dash, by path
        /// ("Folder/" for a folder): not copied, so the folder must not go to the Trash while it
        /// has any.
        var notImported: [String] = []
        /// Names that couldn't be kept (spaces around them, another note or folder of that name
        /// ignoring case): the file's path ("Folder/" for a folder) → the name it has in Notes.
        var renamed: [String: String] = [:]
        /// Changed in the folder after their notes were deleted in Dash for good: not brought back.
        var deletedInDash: [String] = []
        /// New in the folder under a note or folder deleted in Dash: not brought in, said once.
        var underDeleted: [String] = []
        var alreadyImported = false
    }

    enum Failure: LocalizedError, Equatable {
        case noVault
        case unreadable(String)
        case verification([String])

        var errorDescription: String? {
            switch self {
            case .noVault: "There's no notes folder to import."
            case .unreadable(let path): path.isEmpty ? "The notes folder couldn't be read." : "“\(path)” couldn't be read."
            case .verification(let problems): "The imported notes didn't match the folder: " + problems.prefix(5).joined(separator: "; ")
            }
        }
    }

    /// What a run did so far, and what its verification looks at.
    private struct Progress {
        var report = Report()
        /// Notes written by this run, by path: their text, folder and title are checked.
        var written: [String: NoteID] = [:]
        /// Collections whose views this run added.
        var views: [NoteCollection] = []
        /// Each note's and folder's name in Notes, by its place in the folder: "A/Plan" (the
        /// note `A/Plan.md`, which is also its sub-notes' folder) or "A/Folder".
        var names: [String: String] = [:]
        /// Notes this run added, with the parent it put them under.
        var inserted: [String: NoteID?] = [:]
        /// Into an empty database: every folder is new (two named alike stay two).
        var first = false
    }

    /// A note file of the vault and what it holds.
    private struct Source {
        let file: NoteFile
        let path: String
        let text: String
        let data: Data
        let sha256: String
    }

    /// The notes in the folder that are new or changed since they were imported, by path. Read
    /// with the folder's own walk (no main actor). Nothing when there's no import to compare
    /// with (none yet, or the database was emptied since).
    /// A file left out under a note deleted in Dash counts once that note is back, not before.
    func changedSinceImport() throws -> [String] {
        guard try database.meta("import.manifest") != nil else { return [] }
        return try walk().notes.compactMap { path -> String? in
            let known = try database.importSource(path)
            if let known, known.isWaiting { return try canComeIn(path) ? path : nil }
            guard let data = try? Data(contentsOf: vault.appending(path: path)) else { return path }
            return known?.sha256 == SHA256.hash(data: data).hex ? nil : path
        }.sorted()
    }

    /// Whether a file left out under a deleted note can come in now: the nearest note above it
    /// is live again (or waits too, and can come in). A folder above is made again if needed.
    private func canComeIn(_ path: String) throws -> Bool {
        var parts = path.split(separator: "/").dropLast()
        while !parts.isEmpty {
            let above = parts.joined(separator: "/") + ".md"
            if let source = try database.importSource(above) {
                guard let id = source.nodeID else { return try source.isWaiting && canComeIn(above) }
                guard let record = try database.record(id) else { return false }
                return record.deleted == nil
            }
            parts = parts.dropLast()
        }
        return true
    }

    /// Files left out under a deleted note that's back now.
    private func waitingCanComeIn() throws -> Bool {
        try database.importSources().contains { try $0.isWaiting && canComeIn($0.path) }
    }

    /// Imports on the main actor (tests, small folders).
    @MainActor
    @discardableResult
    func run() throws -> Report { try run(snapshot()) }

    @discardableResult
    func run(_ snapshot: Snapshot) throws -> Report {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vault.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure.noVault
        }
        // Read on its own first, failing on anything it can't read: what the store lists is
        // checked against it.
        let walk = try walk()
        let sources = try snapshot.notes.map(source)
        let bySourcePath = Dictionary(sources.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let manifest = try manifest(sources)
        func lines(_ key: String) throws -> [String] { try database.meta(key).map { $0.split(separator: "\n").map(String.init) } ?? [] }
        if try database.meta("import.manifest") == manifest, try !waitingCanComeIn() {
            return Report(skipped: sources.count, conflicts: try lines("import.conflicts"), notImported: try lines("import.notImported"),
                          renamed: Dictionary(try lines("import.renamed").compactMap { line -> (String, String)? in
                              let parts = line.components(separatedBy: " → ")
                              return parts.count == 2 ? (parts[0], parts[1]) : nil
                          }, uniquingKeysWith: { first, _ in first }), alreadyImported: true)
        }
        return try database.sql.transaction {
            let first = try database.allRecords().isEmpty
            var progress = Progress()
            progress.first = first
            try importLevel(snapshot.tree, parent: nil, blocked: false, sources: bySourcePath, progress: &progress)
            progress.report.views = try importViews(snapshot, progress: &progress)
            progress.report.conflicts.sort()
            progress.report.deletedInDash.sort()
            progress.report.underDeleted.sort()
            // What waits under a deleted note isn't in either: listed, so the folder is kept.
            let waiting = try database.importSources().filter { $0.isWaiting && walk.notes.contains($0.path) }.map(\.path)
            progress.report.notImported = (walk.notImported + waiting).sorted()
            try tamper?(database)
            var problems = Set(sources.map(\.path)).symmetricDifference(walk.notes).sorted().map { "\($0): listed differently by a second read" }
            problems += try verify(snapshot, sources: sources, progress: progress, first: first)
            guard problems.isEmpty else { throw Failure.verification(problems) }
            try database.setMeta("import.manifest", manifest)
            try database.setMeta("import.conflicts", progress.report.conflicts.joined(separator: "\n"))
            try database.setMeta("import.notImported", progress.report.notImported.joined(separator: "\n"))
            try database.setMeta("import.renamed", progress.report.renamed.sorted { $0.key < $1.key }.map { "\($0.key) → \($0.value)" }.joined(separator: "\n"))
            try database.setMeta("import.date", ISO8601DateFormatter().string(from: .now))
            if let home { try database.setMeta(NotesExtension.homeKey, home) }
            return progress.report
        }
    }

    // MARK: Reading the vault

    /// The folder as a second, independent read sees it.
    private struct Walk {
        /// The notes' paths ("Folder/Title.md").
        var notes: Set<String> = []
        var notImported: [String] = []
    }

    /// Every entry under the vault, read with errors reported: anything that can't be read
    /// fails the import instead of being left out. Hidden files and folders (`.git`, a cloud
    /// placeholder `.Name.md.icloud`, a note Finder hides) are listed, not brought in.
    private func walk() throws -> Walk {
        let manager = FileManager.default
        guard (try? manager.contentsOfDirectory(atPath: vault.path(percentEncoded: false))) != nil else { throw Failure.unreadable("") }
        let root = vault.resolvingSymlinksInPath().pathComponents
        func relative(_ url: URL) -> String {
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents
            let folder = parent.starts(with: root) ? parent.dropFirst(root.count).joined(separator: "/") : ""
            return folder.isEmpty ? url.lastPathComponent : "\(folder)/\(url.lastPathComponent)"
        }
        var unreadable: String?
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey]
        let enumerator = manager.enumerator(at: vault, includingPropertiesForKeys: keys, options: []) { url, _ in
            if unreadable == nil { unreadable = relative(url) }
            return true
        }
        var walk = Walk()
        var folders: [String] = []
        var filled: Set<String> = []
        while let url = enumerator?.nextObject() as? URL {
            let path = relative(url), name = url.lastPathComponent
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { unreadable = unreadable ?? path; continue }
            // Hidden (a leading dot, or Finder's hidden flag): Notes never showed it, so it isn't
            // brought in, but it's listed; Dash's own `.dash` and Finder's `.DS_Store` aren't.
            if name.hasPrefix(".") || values.isHidden == true {
                if values.isDirectory == true { enumerator?.skipDescendants() }
                guard name != ".dash", name != ".DS_Store" else { continue }
                walk.notImported.append(values.isDirectory == true ? path + "/" : path)
                filled.formUnion(Self.ancestors(of: path))
                continue
            }
            if values.isSymbolicLink != true, values.isDirectory == true {
                folders.append(path)
                continue
            }
            if values.isSymbolicLink != true, values.isRegularFile == true, url.pathExtension.lowercased() == "md" {
                walk.notes.insert(path)
            } else {
                walk.notImported.append(path)
            }
            filled.formUnion(Self.ancestors(of: path))
        }
        if let unreadable { throw Failure.unreadable(unreadable) }
        // Dash's own files: the order and the views must read, or they'd be lost without a word.
        let dash = vault.appending(path: ".dash", directoryHint: .isDirectory)
        let order = dash.appending(path: "order.json")
        if manager.fileExists(atPath: order.path(percentEncoded: false)) {
            guard let data = try? Data(contentsOf: order), (try? JSONDecoder().decode([String: [String]].self, from: data)) != nil else {
                throw Failure.unreadable(".dash/order.json")
            }
        }
        let views = dash.appending(path: "views", directoryHint: .isDirectory)
        for url in (try? manager.contentsOfDirectory(at: views, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url), (try? JSONDecoder().decode(NoteCollectionFile.self, from: data)) != nil else {
                throw Failure.unreadable(".dash/views/\(url.lastPathComponent)")
            }
        }
        walk.notImported += folders.filter { !filled.contains($0) }.map { $0 + "/" }
        walk.notImported.sort()
        return walk
    }

    /// "A/B/c.md" → "A", "A/B".
    private static func ancestors(of path: String) -> [String] {
        let parts = path.split(separator: "/").dropLast()
        return parts.indices.map { parts[...$0].joined(separator: "/") }
    }

    private func source(_ file: NoteFile) throws -> Source {
        let path = Self.path(of: file)
        // Valid UTF-8, read without dropping a byte-order mark: the text is the file's bytes.
        guard let data = try? Data(contentsOf: file.url), String(data: data, encoding: .utf8) != nil else { throw Failure.unreadable(path) }
        let text = String(decoding: data, as: UTF8.self)
        guard Data(text.utf8) == data else { throw Failure.unreadable(path) }
        return Source(file: file, path: path, text: text, data: data, sha256: SHA256.hash(data: data).hex)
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

    /// One level of the tree, in the order Notes shows it, then each row's own level. `blocked`:
    /// the level's parent couldn't be made, so nothing new can go under it.
    private func importLevel(_ nodes: [NoteNode], parent: NoteID?, blocked: Bool, sources: [String: Source],
                             progress: inout Progress) throws {
        // This level's rows already in the database, in the folder's order: a new one goes after the last.
        var placed: [NoteID] = []
        func nextIndex() throws -> Int {
            guard let last = placed.last, let record = try database.record(last) else { return 0 }
            return record.position + 1
        }
        /// A name Notes can keep here: trimmed, and not another live page's (ignoring case).
        func name(for title: String, at path: String, key: String) throws -> String {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = try database.uniqueTitle(trimmed.isEmpty ? "Untitled" : trimmed, in: parent)
            if name != title { progress.report.renamed[path] = name }
            progress.names[key] = name
            return name
        }
        /// A new note for `file`; nil when its parent is deleted (left out, said once).
        func insert(_ file: NoteFile, _ source: Source, under parent: NoteID?, said: Bool) throws -> NoteID? {
            do {
                let parts = NoteMarkdownCodec.decode(source.text)
                let title = try name(for: file.title, at: source.path, key: String(source.path.dropLast(3)))
                let record = try database.insert(title: title, in: parent, at: try nextIndex(), body: parts.body,
                                                  frontMatter: parts.frontMatter,
                                                  created: file.created ?? file.modified, modified: file.modified, uniquing: false)
                try database.recordImportSource(path: source.path, sha256: source.sha256, node: record.id, version: record.version)
                progress.report.imported += 1
                if Data(NoteMarkdownCodec.encode(parts).utf8) == source.data { progress.report.byteExact += 1 }
                progress.written[source.path] = record.id
                progress.inserted[source.path] = parent
                placed.append(record.id)
                return record.id
            } catch NotesDatabase.Failure.notFound {
                if said {
                    try database.recordImportSource(path: source.path, sha256: source.sha256, node: nil, version: 0)
                    progress.report.skipped += 1
                } else {
                    try leftUnder(source, progress: &progress)
                }
                return nil
            }
        }
        for node in nodes {
            var id: NoteID?
            if let file = node.note, let source = sources[Self.path(of: file)] {
                if let known = try database.importSource(source.path), known.isWaiting {
                    // Left out under a note deleted in Dash (said then): in once that note is back.
                    if blocked {
                        try database.recordImportSource(path: source.path, sha256: source.sha256, node: nil, version: 0)
                        progress.report.skipped += 1
                    } else {
                        id = try insert(file, source, under: parent, said: true)
                    }
                } else if let known = try database.importSource(source.path), known.nodeID.flatMap({ try? database.record($0) }) == nil {
                    // Imported, then deleted in Dash for good: it stays deleted.
                    if known.sha256 == source.sha256 { progress.report.skipped += 1 } else { progress.report.deletedInDash.append(source.path) }
                } else if let known = try database.importSource(source.path), let nodeID = known.nodeID, let record = try database.record(nodeID) {
                    id = nodeID
                    if record.deleted == nil { placed.append(nodeID) }
                    if known.sha256 == source.sha256 {
                        progress.report.skipped += 1
                    } else if record.deleted == nil, record.version == known.version {
                        let updated = try database.replaceContent(nodeID, with: NoteMarkdownCodec.decode(source.text), modified: file.modified)
                        try database.recordImportSource(path: source.path, sha256: source.sha256, node: nodeID, version: updated.version)
                        progress.report.updated += 1
                        progress.written[source.path] = nodeID
                    } else {
                        progress.report.conflicts.append(source.path)
                    }
                } else if blocked {
                    try leftUnder(source, progress: &progress)
                } else {
                    id = try insert(file, source, under: parent, said: false)
                }
            } else if !blocked {
                let path = String(node.id.dropFirst("folder:".count))
                let trimmed = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !progress.first, let existing = try database.children(of: parent).first(where: {
                    $0.kind == .folder && $0.title.caseInsensitiveCompare(trimmed) == .orderedSame
                }) {
                    id = existing.id
                    progress.names[path] = existing.title
                } else {
                    do {
                        let title = try name(for: node.title, at: path + "/", key: path)
                        id = try database.insert(.folder, title: title, in: parent, at: try nextIndex(), uniquing: false).id
                        progress.report.folders += 1
                    } catch NotesDatabase.Failure.notFound {}
                }
                if let id { placed.append(id) }
            }
            try importLevel(node.children ?? [], parent: id, blocked: id == nil, sources: sources, progress: &progress)
        }
    }

    /// A new file whose note or folder was deleted in Dash: remembered as seen (so it's said
    /// once, not at every start), not brought in.
    private func leftUnder(_ source: Source, progress: inout Progress) throws {
        try database.recordImportSource(path: source.path, sha256: source.sha256, node: nil, version: 0)
        progress.report.underDeleted.append(source.path)
    }

    /// The collections' saved views (the ones that differ from a fresh collection's) not in
    /// the database yet, under "all-notes" or the id of their top-level folder or note.
    private func importViews(_ snapshot: Snapshot, progress: inout Progress) throws -> Int {
        // As Notes writes view files.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        for (collection, file) in snapshot.views {
            guard file != NoteCollectionFile(collection: collection), let key = try viewKey(collection, names: progress.names), try database.view(key) == nil else { continue }
            try database.setView(String(decoding: try encoder.encode(file), as: UTF8.self), for: key)
            progress.views.append(collection)
        }
        return progress.views.count
    }

    /// `names`: what the import called the top-level folder or note (it may have renamed it).
    private func viewKey(_ collection: NoteCollection, names: [String: String]) throws -> String? {
        guard !collection.folder.isEmpty else { return NotesDatabase.collectionID(nil) }
        let title = names[collection.folder] ?? collection.folder
        return try database.children(of: nil).first { $0.title == title }.map { NotesDatabase.collectionID($0.id) }
    }

    // MARK: Verification

    /// What differs between the vault and the database; empty when the import is faithful. The
    /// notes and views this run wrote are checked; a first import also checks the count and
    /// every level's order (later, the order and folders are Dash's to change).
    private func verify(_ snapshot: Snapshot, sources: [Source], progress: Progress, first: Bool) throws -> [String] {
        var problems: [String] = []
        if first {
            let notes = try database.allRecords().filter { $0.kind == .note }.count
            if notes != sources.count { problems.append("\(sources.count) notes in the folder, \(notes) in the database") }
        }
        for source in sources.sorted(by: { $0.path < $1.path }) {
            guard let id = progress.written[source.path] else {
                if first, !progress.report.conflicts.contains(source.path) { problems.append("\(source.path): missing") }
                continue
            }
            guard let record = try database.record(id), record.deleted == nil else {
                problems.append("\(source.path): missing")
                continue
            }
            // A note this run added has the name and place it was given; one it updated keeps
            // the ones Dash gave it since (renamed, moved).
            if let parent = progress.inserted[source.path] {
                if record.title != progress.names[String(source.path.dropLast(3))] ?? source.file.title {
                    problems.append("\(source.path): titled “\(record.title)”")
                }
                if first {
                    // Each folder above it, by the name it was given.
                    let parts = source.file.folder.isEmpty ? [] : source.file.folder.split(separator: "/").map(String.init)
                    let folder = parts.indices.map { progress.names[parts[...$0].joined(separator: "/")] ?? parts[$0] }
                    if try database.path(of: id) != folder { problems.append("\(source.path): in the wrong folder") }
                } else if record.parentID != parent {
                    problems.append("\(source.path): in the wrong folder")
                }
            }
            // Imported notes keep the file's dates (an update keeps its creation date).
            let created = source.file.created ?? source.file.modified
            if abs(record.modified.timeIntervalSince(source.file.modified)) > 1
                || (progress.inserted[source.path] != nil && abs(record.created.timeIntervalSince(created)) > 1) {
                problems.append("\(source.path): dates differ")
            }
            // Against the file's own text, not a decoding of it: the database must give it back as it was.
            if Data((record.frontMatter + record.body).utf8) != source.data { problems.append("\(source.path): text differs") }
            if try database.properties(of: id) != NoteMarkdownCodec.decode(source.text).properties {
                problems.append("\(source.path): properties differ")
            }
        }
        if first { problems += try verifyOrder(snapshot.tree, parent: nil, path: "", names: progress.names) }
        for collection in progress.views {
            guard let file = snapshot.views.first(where: { $0.collection == collection })?.file, let key = try viewKey(collection, names: progress.names), let json = try database.view(key),
                  (try? JSONDecoder().decode(NoteCollectionFile.self, from: Data(json.utf8))) == file else {
                problems.append("the views of “\(collection.name)” differ")
                continue
            }
        }
        return problems
    }

    /// Each level's rows in the database come in the vault's order, with the same kinds.
    private func verifyOrder(_ nodes: [NoteNode], parent: NoteID?, path: String, names: [String: String]) throws -> [String] {
        let children = try database.children(of: parent)
        func name(_ node: NoteNode) -> String {
            let key = node.note.map { String(Self.path(of: $0).dropLast(3)) } ?? String(node.id.dropFirst("folder:".count))
            return names[key] ?? node.title
        }
        let shown = nodes.map { "\($0.note == nil ? "folder" : "note"):\(name($0))" }
        let stored = children.map { "\($0.kind.rawValue):\($0.title)" }
        var problems = shown == stored ? [] : ["“\(path.isEmpty ? "the top level" : path)” is in another order"]
        for node in nodes {
            guard let child = children.first(where: { $0.title == name(node) && ($0.kind == .folder) == (node.note == nil) }) else { continue }
            problems += try verifyOrder(node.children ?? [], parent: child.id, path: path.isEmpty ? node.title : "\(path)/\(node.title)", names: names)
        }
        return problems
    }
}

extension SHA256.Digest {
    /// Lowercase hexadecimal.
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
