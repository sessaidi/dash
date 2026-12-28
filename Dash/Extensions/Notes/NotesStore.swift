import DashKit
import Foundation
import Observation

/// What identifies a note for as long as it exists: renames and moves keep it, so the editor,
/// a board drag or an export choice never point at a file that moved away.
struct NoteID: Hashable, Codable, Sendable, CustomStringConvertible {
    let uuid: UUID

    init(_ uuid: UUID = UUID()) { self.uuid = uuid }

    /// Parses the form `description` gives.
    init?(_ string: String) {
        guard let uuid = UUID(uuidString: string) else { return nil }
        self.uuid = uuid
    }

    var description: String { uuid.uuidString.lowercased() }
}

/// A row of the notes tree: a note (maybe with sub-notes) or a plain folder.
struct NoteNode: Identifiable, Hashable {
    let id: String
    let title: String
    let note: NoteFile?
    let children: [NoteNode]?
}

/// One Markdown file in the vault.
struct NoteFile: Identifiable, Hashable {
    let url: URL
    let modified: Date
    /// When the file was made (the modification date when the disk doesn't say).
    var created: Date?
    /// The note's identity; the store keeps it across renames and moves.
    var id = NoteID()
    /// File name without `.md`: what `[[wikilinks]]` refer to.
    var title: String { url.deletingPathExtension().lastPathComponent }
    /// The folder inside the vault ("" at the top level).
    let folder: String
    /// The database's version of the note (0 for a file): a save made against an older one is refused.
    var version = 0
}

/// Dash's notes, linked with `[[Title]]`: in the notes database once they were imported, else
/// plain Markdown files in a folder (the vault). Either way the views see the same notes (with a
/// folder path and a title), the same order and the same Markdown.
@MainActor
@Observable
final class NotesStore {
    /// What holds the notes.
    enum Backing {
        /// The vault folder's files (before the import, or while it can't be verified).
        case files
        case database(NotesDatabase)
        /// The notes database couldn't be opened: no notes, nothing written, the reason said.
        case unavailable(String)
        /// Notes hasn't started (or is off): nothing read or written until it picks one of the above.
        case notStarted
    }

    private(set) var backing = Backing.files
    /// The folder of `.md` files: the notes themselves with `.files`, where they came from after.
    private(set) var vault: URL
    private(set) var notes: [NoteFile] = []
    /// Hand-arranged order of each folder's pages (folder → titles), from `.dash/order.json`.
    /// Pages not listed come after, alphabetically.
    private(set) var order: [String: [String]] = [:]
    /// Note texts by file, kept while the file's modification time and size don't change:
    /// search, backlinks and collection rows read every note.
    @ObservationIgnored private var texts: [URL: (stamp: FileStamp, text: String)] = [:]
    @ObservationIgnored private var textBytes = 0
    @ObservationIgnored private var memoryPressure: ActivitySubscription?
    /// Each note's id by its path inside the vault: kept while Dash runs, carried along by
    /// renames and moves (with the sub-notes'), so an id keeps pointing at the same note.
    @ObservationIgnored private var ids: [String: NoteID] = [:]
    @ObservationIgnored private var byID: [NoteID: NoteFile] = [:]
    /// Past this many bytes of cached text, the cache starts over.
    static let textCacheLimit = 32 << 20

    /// The database's records and Markdown (with its version), while backed by the database.
    @ObservationIgnored private var records: [NoteID: NoteRecord] = [:]
    @ObservationIgnored private var markdown: [NoteID: (version: Int, text: String)] = [:]

    init(vault: URL, backing: Backing = .files) {
        self.vault = vault
        self.backing = backing
        memoryPressure = DashResources.onMemoryPressure { [weak self] _ in self?.forgetTexts() }
    }

    /// Notes from the database; `vault` is only where they once came from.
    convenience init(database: NotesDatabase, vault: URL) {
        self.init(vault: vault)
        backing = .database(database)
        reload()
    }

    /// Switches what holds the notes (Notes' start decides) and reads them again.
    func use(_ backing: Backing) {
        self.backing = backing
        records = [:]
        markdown = [:]
        forgetTexts()
        reload()
    }

    /// The notes are the vault's files.
    var isFiles: Bool {
        if case .files = backing { true } else { false }
    }

    var database: NotesDatabase? {
        if case .database(let database) = backing { database } else { nil }
    }

    /// The note a `dash://note/<id>/…` address names; nil for any other address.
    nonisolated static func noteID(in url: URL) -> NoteID? {
        guard url.scheme == "dash", url.host() == "note" else { return nil }
        return url.pathComponents.dropFirst().first.flatMap(NoteID.init)
    }

    /// A note's address: `dash://note/<id>/<Title>.md` (its last component is still the file name).
    nonisolated static func url(of id: NoteID, title: String) -> URL {
        var components = URLComponents()
        components.scheme = "dash"
        components.host = "note"
        components.path = "/\(id)/\(title).md"
        return components.url ?? URL(string: "dash://note/\(id)")!
    }

    /// When a file last changed and how big it is: enough to tell a cached text is current.
    struct FileStamp: Equatable {
        let seconds: Int
        let nanoseconds: Int
        let size: Int64

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            size = info.st_size
        }
    }

    /// How many note texts are cached (tests).
    var cachedTextCount: Int { texts.count }

    func forgetTexts() {
        texts = [:]
        textBytes = 0
        markdown = [:]
    }

    static var defaultVault: URL {
        // Tests never touch the real vault.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return FileManager.default.temporaryDirectory.appending(path: "dash-test-vault-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: "Documents/Dash Notes", directoryHint: .isDirectory)
    }

    func setVault(_ url: URL) {
        vault = url
        ids = [:]
        reload()
    }

    /// A note's path inside the vault, "Folder/Title.md": what its id is kept by.
    private static func key(folder: String, file: String) -> String {
        folder.isEmpty ? file : "\(folder)/\(file)"
    }

    /// The note with this id, wherever it is now; nil once it's gone.
    func note(id: NoteID) -> NoteFile? { byID[id] }

    /// Carries the ids of a note and its sub-notes from where they were to `folder/title`.
    private func carryIDs(of note: NoteFile, toFolder folder: String, title: String) {
        let (old, new) = (Self.key(folder: note.folder, file: note.url.lastPathComponent), Self.key(folder: folder, file: "\(title).md"))
        let (oldFolder, newFolder) = (String(old.dropLast(3)) + "/", String(new.dropLast(3)) + "/")
        for (path, id) in ids where path == old || path.hasPrefix(oldFolder) {
            ids[path] = nil
            ids[path == old ? new : newFolder + path.dropFirst(oldFolder.count)] = id
        }
    }

    /// Re-reads the notes, newest first.
    func reload() {
        switch backing {
        case .files: reloadFiles()
        case .database(let database): reloadDatabase(database)
        case .unavailable, .notStarted:
            notes = []
            order = [:]
            byID = [:]
        }
    }

    /// The database's live notes, each with its folder path; every level's order is its positions.
    private func reloadDatabase(_ database: NotesDatabase) {
        let all: [NoteRecord]
        do {
            all = try database.allRecords()
        } catch {
            // Never shown as no notes (and written over): unavailable until it reads again.
            DashLog.error("The notes database couldn't be read: \(error.localizedDescription)", category: "notes")
            backing = .unavailable("The notes database couldn't be read: \(error.localizedDescription). Restore a copy in Settings › Notes › Database.")
            reload()
            return
        }
        records = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var paths: [NoteID: String] = [:]
        func path(_ record: NoteRecord) -> String {
            if let known = paths[record.id] { return known }
            let parent = record.parentID.flatMap { records[$0] }
            let folder = parent.map { path($0).isEmpty ? $0.title : path($0) + "/" + $0.title } ?? ""
            paths[record.id] = folder
            return folder
        }
        let found = all.filter { $0.kind == .note }.map { record in
            NoteFile(url: Self.url(of: record.id, title: record.title), modified: record.modified, created: record.created,
                     id: record.id, folder: path(record), version: record.version)
        }
        notes = found.sorted { $0.modified > $1.modified }
        byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        order = Dictionary(grouping: all) { path($0) }.mapValues { $0.sorted { $0.position < $1.position }.map(\.title) }
        markdown = markdown.filter { records[$0.key]?.version == $0.value.version }
    }

    /// Re-reads the vault (every `.md`). Hidden files and folders (`.git`) are skipped.
    private func reloadFiles() {
        // The vault folder is created by the first note, not by looking.
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]
        let enumerator = FileManager.default.enumerator(at: vault, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        var found: [NoteFile] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension.lowercased() == "md",
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            // Compare resolved paths (/var vs /private/var and the like).
            let root = vault.resolvingSymlinksInPath().pathComponents
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents
            let folder = parent.starts(with: root) ? parent.dropFirst(root.count).joined(separator: "/") : ""
            let path = Self.key(folder: folder, file: url.lastPathComponent)
            let id = ids[path] ?? NoteID()
            ids[path] = id
            found.append(NoteFile(url: url, modified: values.contentModificationDate ?? .distantPast, created: values.creationDate, id: id, folder: folder))
        }
        notes = found.sorted { $0.modified > $1.modified }
        byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let paths = Set(found.map { Self.key(folder: $0.folder, file: $0.url.lastPathComponent) })
        ids = ids.filter { paths.contains($0.key) }
        let present = Set(found.map(\.url))
        if texts.keys.contains(where: { !present.contains($0) }) {
            texts = texts.filter { present.contains($0.key) }
            textBytes = texts.values.reduce(0) { $0 + $1.text.utf8.count }
        }
        order = (try? JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: orderURL))) ?? [:]
    }

    // MARK: Order

    /// Hidden, so the vault's notes stay plain Markdown (the enumerator skips it).
    private var orderURL: URL { vault.appending(path: ".dash/order.json") }

    private func saveOrder() {
        // Drop entries for pages that no longer exist.
        var cleaned: [String: [String]] = [:]
        for (folder, titles) in order {
            let present = Set(notes.filter { $0.folder == folder }.map(\.title)).union(plainFolders(in: folder))
            let kept = titles.filter(present.contains)
            if !kept.isEmpty { cleaned[folder] = kept }
        }
        order = cleaned
        do {
            try FileManager.default.createDirectory(at: orderURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(cleaned).write(to: orderURL, options: .atomic)
        } catch {}
    }

    /// Sorts a folder's rows: arranged ones first in their order, then the rest by title.
    func arranged<T>(_ items: [T], in folder: String, title: (T) -> String) -> [T] {
        let ranks = Dictionary((order[folder] ?? []).enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return items.sorted {
            let (a, b) = (ranks[title($0)] ?? Int.max, ranks[title($1)] ?? Int.max)
            return a != b ? a < b : title($0).localizedStandardCompare(title($1)) == .orderedAscending
        }
    }

    /// The titles of a folder's rows in display order (notes and plain folders).
    func siblingTitles(in folder: String) -> [String] {
        let titles = Set(notes.filter { $0.folder == folder }.map(\.title)).union(plainFolders(in: folder))
        return arranged(Array(titles), in: folder) { $0 }
    }

    /// Folders under `folder` that aren't a note's sub-notes (e.g. "Meetings").
    private func plainFolders(in folder: String) -> Set<String> {
        let prefix = folder.isEmpty ? "" : folder + "/"
        let titles = Set(notes.filter { $0.folder == folder }.map(\.title))
        return Set(notes.compactMap { note -> String? in
            guard note.folder.hasPrefix(prefix), note.folder != folder else { return nil }
            return note.folder.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
        }).subtracting(titles)
    }

    /// Puts `title` at `index` in its folder's order (clamped), writing the whole order down.
    private func arrange(_ title: String, in folder: String, at index: Int) {
        var titles = siblingTitles(in: folder).filter { $0 != title }
        titles.insert(title, at: min(max(index, 0), titles.count))
        order[folder] = titles
    }

    /// Where a drop lands relative to another row.
    enum Placement: Equatable {
        case before, after, inside
    }

    /// Moves `note` next to `target` (same folder as it) or inside it as a sub-page.
    @discardableResult
    func move(_ note: NoteFile, _ placement: Placement, _ target: NoteFile) throws -> NoteFile {
        guard note != target else { return note }
        switch placement {
        case .inside:
            guard canHaveChildren(target) else {
                throw ToolError("Notes nest at most \(Self.maxDepth) levels deep; “\(target.title)” is already at level \(depth(target)).")
            }
            let folder = childFolder(target)
            return try move(note, toFolder: folder, at: siblingTitles(in: folder).count)
        case .before, .after:
            var titles = siblingTitles(in: target.folder)
            if note.folder == target.folder { titles.removeAll { $0 == note.title } }
            let index = (titles.firstIndex(of: target.title) ?? titles.count) + (placement == .after ? 1 : 0)
            return try move(note, toFolder: target.folder, at: index)
        }
    }

    /// Moves `note` (with its sub-pages) into `folder` ("" is the top level) at position `index`.
    @discardableResult
    func move(_ note: NoteFile, toFolder folder: String, at index: Int) throws -> NoteFile {
        let database = try writableDatabase()
        if folder == note.folder {
            if let database {
                try database.move(note.id, to: try node(at: folder, in: database), at: index)
                reload()
                return self.note(id: note.id) ?? note
            }
            arrange(note.title, in: folder, at: index)
            saveOrder()
            return note
        }
        let own = childFolder(note)
        guard folder != own, !folder.hasPrefix(own + "/") else { throw ToolError("A page can't go inside one of its own sub-pages.") }
        let newDepth = folder.isEmpty ? 1 : folder.split(separator: "/").count + 1
        guard newDepth + subtreeHeight(note) - 1 <= Self.maxDepth else {
            throw ToolError("That would nest “\(note.title)” or its sub-pages more than \(Self.maxDepth) levels deep.")
        }
        if let database {
            do {
                try database.move(note.id, to: try node(at: folder, in: database), at: index)
            } catch NotesDatabase.Failure.titleTaken {
                throw ToolError("“\(folder.isEmpty ? "The top level" : folder)” already has a page named “\(note.title)”.")
            }
            try database.pruneEmptyFolders()
            reload()
            return self.note(id: note.id) ?? note
        }
        let directory = folder.isEmpty ? vault : vault.appending(path: folder, directoryHint: .isDirectory)
        let destination = directory.appending(path: "\(note.title).md")
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw ToolError("“\(folder.isEmpty ? "The top level" : folder)” already has a page named “\(note.title)”.")
        }
        // A folder there named after the note would become its sub-notes (or stop its own from following).
        guard !FileManager.default.fileExists(atPath: directory.appending(path: note.title, directoryHint: .isDirectory).path) else {
            throw ToolError("“\(folder.isEmpty ? "The top level" : folder)” already has a folder named “\(note.title)”.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: note.url, to: destination)
        let children = childFolderURL(note)
        let newOwn = folder.isEmpty ? note.title : "\(folder)/\(note.title)"
        if FileManager.default.fileExists(atPath: children.path) {
            try FileManager.default.moveItem(at: children, to: directory.appending(path: note.title, directoryHint: .isDirectory))
        }
        carryIDs(of: note, toFolder: folder, title: note.title)
        // The sub-pages' arrangement moves with them.
        for key in order.keys where key == own || key.hasPrefix(own + "/") {
            order[newOwn + key.dropFirst(own.count)] = order.removeValue(forKey: key)
        }
        order[note.folder]?.removeAll { $0 == note.title }
        reload(keepingOrder: true)
        arrange(note.title, in: folder, at: index)
        saveOrder()
        return self.note(id: note.id) ?? note
    }

    /// Levels in a note's subtree, counting itself (1 when it has no sub-pages).
    func subtreeHeight(_ note: NoteFile) -> Int {
        let own = childFolder(note)
        let deepest = notes.filter { $0.folder == own || $0.folder.hasPrefix(own + "/") }.map { depth($0) }.max()
        return deepest.map { $0 - depth(note) + 1 } ?? 1
    }

    /// Sorts a folder alphabetically again (forgets its hand-arranged order).
    func resetOrder(of folder: String) {
        guard (try? writableDatabase()) != nil || isFiles else { return }
        if let database = try? writableDatabase() {
            // nil is the top level: `try?` would read it as "no such folder".
            let parent: NoteID?
            do { parent = try node(at: folder, in: database, creating: false) } catch { return }
            let rows = ((try? database.children(of: parent)) ?? []).sorted {
                ($0.kind == .folder ? 1 : 0, $0.title.lowercased()) < ($1.kind == .folder ? 1 : 0, $1.title.lowercased())
            }
            for (index, row) in rows.enumerated() { try? database.move(row.id, to: parent, at: index) }
            reload()
            return
        }
        order[folder] = nil
        saveOrder()
    }

    private func reload(keepingOrder: Bool) {
        let kept = order
        reload()
        if keepingOrder { order = kept }
    }

    /// The database to write to; nil while the notes are files. Throws why there's nothing to
    /// write to when the database couldn't be opened.
    private func writableDatabase() throws -> NotesDatabase? {
        switch backing {
        case .files: nil
        case .database(let database): database
        case .unavailable(let reason): throw ToolErrorMessage(reason)
        case .notStarted: throw ToolErrorMessage("Notes hasn't started yet, or is turned off.")
        }
    }

    /// The node a folder path names (nil: the top level); missing folders are made, as folders,
    /// unless `creating` is off.
    private func node(at folder: String, in database: NotesDatabase, creating: Bool = true) throws -> NoteID? {
        var parent: NoteID?
        // "." and ".." name no folder: a path never climbs out of the notes.
        for part in folder.split(separator: "/").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty && part != "." && part != ".." {
            if let child = try database.children(of: parent).first(where: { $0.title.caseInsensitiveCompare(part) == .orderedSame }) {
                parent = child.id
            } else if creating {
                parent = try database.insert(.folder, title: part, in: parent, uniquing: false).id
            } else {
                throw NotesDatabase.Failure.notFound
            }
        }
        return parent
    }

    func read(_ note: NoteFile) -> String {
        switch backing {
        case .files: break
        case .database:
            guard let record = records[note.id] else { return "" }
            if let cached = markdown[note.id], cached.version == record.version { return cached.text }
            let text = record.frontMatter + record.body
            markdown[note.id] = (record.version, text)
            return text
        case .unavailable, .notStarted: return ""
        }
        guard let stamp = FileStamp(note.url) else { return "" }
        if let cached = texts[note.url], cached.stamp == stamp { return cached.text }
        let text = (try? String(contentsOf: note.url, encoding: .utf8)) ?? ""
        if textBytes + text.utf8.count > Self.textCacheLimit { forgetTexts() }
        textBytes += text.utf8.count - (texts[note.url]?.text.utf8.count ?? 0)
        texts[note.url] = (stamp, text)
        return text
    }

    /// What became of the editor's text when it was saved on leaving a note.
    enum SaveOutcome {
        case saved(NoteFile)
        /// The note changed meanwhile (or went): the text is this new note beside it instead.
        case keptAsCopy(NoteFile)
    }

    /// Saves the editor's text, typed on `version` of the note, without ever losing it: when the
    /// note changed since (Dashii, a tool, another window) or went to Recently Deleted, the text
    /// becomes a new note beside it, "Title (my version)".
    func saveEdits(_ text: String, to id: NoteID, title: String, basedOn version: Int?) throws -> SaveOutcome {
        guard let note = note(id: id) else {
            return .keptAsCopy(try create(title: "\(title) (my version)", markdown: text))
        }
        do {
            try write(text, to: note, expectedVersion: database != nil ? version : nil)
            return .saved(self.note(id: id) ?? note)
        } catch NotesDatabase.Failure.versionConflict {
            return .keptAsCopy(try create(title: "\(note.title) (my version)", markdown: text, folder: note.folder.isEmpty ? nil : note.folder))
        } catch NotesDatabase.Failure.notFound {
            // Gone from under the list shown (its database erased or restored): kept at the top.
            return .keptAsCopy(try create(title: "\(title) (my version)", markdown: text))
        }
    }

    /// Saves a note's Markdown. With `expectedVersion` (the version the editor opened), a note
    /// changed since (by Dashii, a tool, another window) isn't written over: that throws.
    func write(_ text: String, to note: NoteFile, expectedVersion: Int? = nil) throws {
        if let database = try writableDatabase() {
            try database.replaceContent(note.id, with: NoteMarkdownCodec.decode(text), expectedVersion: expectedVersion)
            reload()
            return
        }
        try text.write(to: note.url, atomically: true, encoding: .utf8)
        reload()
    }

    /// A new note; the title is made safe for a file name and kept unique within its folder.
    @discardableResult
    func create(title: String, markdown: String = "", folder: String? = nil) throws -> NoteFile {
        if let database = try writableDatabase() {
            let parts = NoteMarkdownCodec.decode(markdown)
            let name = Self.fileName(title.isEmpty ? "Untitled" : title)
            let parent = try node(at: folder ?? "", in: database)
            // A folder of that name here (one `[[link]]` names): it becomes the note, its pages its sub-notes.
            if let folder = try database.children(of: parent).first(where: { $0.kind == .folder && $0.title.caseInsensitiveCompare(name) == .orderedSame }) {
                try database.turnIntoNote(folder.id, with: parts)
                reload()
                guard let note = note(id: folder.id) else { throw NotesDatabase.Failure.notFound }
                return note
            }
            let record = try database.insert(title: name, in: parent, body: parts.body, frontMatter: parts.frontMatter)
            reload()
            guard let note = note(id: record.id) else { throw NotesDatabase.Failure.notFound }
            return note
        }
        let directory = folder.map { vault.appending(path: $0, directoryHint: .isDirectory) } ?? vault
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = Self.fileName(title.isEmpty ? "Untitled" : title)
        var url = directory.appending(path: "\(base).md")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appending(path: "\(base) \(counter).md")
            counter += 1
        }
        try markdown.write(to: url, atomically: true, encoding: .utf8)
        reload()
        return notes.first { $0.url.standardizedFileURL == url.standardizedFileURL }
            ?? NoteFile(url: url, modified: .now, created: .now, folder: folder ?? "")
    }

    func rename(_ note: NoteFile, to title: String) throws -> NoteFile {
        let name = Self.fileName(title)
        guard !name.isEmpty, name != note.title else { return note }
        if let database = try writableDatabase() {
            do {
                try database.rename(note.id, to: name)
            } catch NotesDatabase.Failure.titleTaken {
                throw ToolErrorMessage("A note named “\(name)” already exists.")
            }
            reload()
            return self.note(id: note.id) ?? note
        }
        let url = note.url.deletingLastPathComponent().appending(path: "\(name).md")
        guard !FileManager.default.fileExists(atPath: url.path) else { throw ToolErrorMessage("A note named “\(name)” already exists.") }
        // A folder named like the new title would become the note's sub-notes (or stop its own from following).
        guard !FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appending(path: name, directoryHint: .isDirectory).path) else {
            throw ToolErrorMessage("A folder named “\(name)” already exists next to this note.")
        }
        try FileManager.default.moveItem(at: note.url, to: url)
        // Its sub-notes' folder follows.
        let children = childFolderURL(note)
        if FileManager.default.fileExists(atPath: children.path) {
            try FileManager.default.moveItem(at: children, to: url.deletingLastPathComponent().appending(path: name, directoryHint: .isDirectory))
        }
        carryIDs(of: note, toFolder: note.folder, title: name)
        // Keep its place, and its sub-pages' arrangement.
        let own = childFolder(note)
        let renamed = note.folder.isEmpty ? name : "\(note.folder)/\(name)"
        for key in order.keys where key == own || key.hasPrefix(own + "/") {
            order[renamed + key.dropFirst(own.count)] = order.removeValue(forKey: key)
        }
        order[note.folder] = order[note.folder]?.map { $0 == note.title ? name : $0 }
        reload(keepingOrder: true)
        saveOrder()
        return self.note(id: note.id) ?? note
    }

    /// Moves the note, and its sub-notes, to the Trash (recoverable).
    func delete(_ note: NoteFile) throws {
        if let database = try writableDatabase() {
            try database.softDelete(note.id)
            try database.pruneEmptyFolders()
            reload()
            return
        }
        let children = childFolderURL(note)
        try FileManager.default.trashItem(at: note.url, resultingItemURL: nil)
        if FileManager.default.fileExists(atPath: children.path) { try FileManager.default.trashItem(at: children, resultingItemURL: nil) }
        reload()
    }

    @discardableResult
    func duplicate(_ note: NoteFile) throws -> NoteFile {
        try create(title: "\(note.title) copy", markdown: read(note), folder: note.folder.isEmpty ? nil : note.folder)
    }

    // MARK: Recently Deleted

    /// A deletion in Recently Deleted: the note (with its sub-notes), where it was, and when.
    struct DeletedNote: Identifiable, Hashable {
        let id: NoteID
        let title: String
        /// Its folder when it was deleted ("" for the top level).
        let folder: String
        let deleted: Date
    }

    /// How long deleted notes are kept.
    static let deletedDays = 30

    /// Deleted notes, newest first (none while notes are files: those go to the Trash).
    func recentlyDeleted() -> [DeletedNote] {
        guard let database else { return [] }
        return ((try? database.recentlyDeleted()) ?? []).map { record in
            DeletedNote(id: record.id, title: record.title, folder: ((try? database.path(of: record.id)) ?? []).joined(separator: "/"),
                        deleted: record.deleted ?? .distantPast)
        }
    }

    /// Brings a deleted note back (see `NotesDatabase.restore`); returns it as it is now.
    @discardableResult
    func restore(_ id: NoteID) throws -> NoteFile? {
        guard let database = try writableDatabase() else { return nil }
        try database.restore(id)
        reload()
        return note(id: id)
    }

    /// Removes for good what was deleted more than `deletedDays` ago.
    func purgeDeleted(now: Date = .now) {
        guard let database else { return }
        do {
            try database.purgeDeleted(before: now.addingTimeInterval(-Double(Self.deletedDays) * 86_400))
        } catch {
            DashLog.error("Deleted notes couldn't be purged: \(error.localizedDescription)", category: "notes")
        }
    }

    // MARK: Nesting

    /// A note's sub-notes live in a folder named after it, next to it: `Plan.md` and `Plan/`.
    func childFolder(_ note: NoteFile) -> String {
        note.folder.isEmpty ? note.title : "\(note.folder)/\(note.title)"
    }

    private func childFolderURL(_ note: NoteFile) -> URL {
        note.url.deletingLastPathComponent().appending(path: note.title, directoryHint: .isDirectory)
    }

    /// Notes nest at most this deep (a top-level note is level 1).
    static let maxDepth = 4

    /// 1 for a top-level note, 2 for its sub-notes…
    func depth(_ note: NoteFile) -> Int {
        note.folder.isEmpty ? 1 : note.folder.split(separator: "/").count + 1
    }

    func canHaveChildren(_ note: NoteFile) -> Bool { depth(note) < Self.maxDepth }

    @discardableResult
    func createChild(of parent: NoteFile, title: String = "Untitled", markdown: String = "") throws -> NoteFile {
        guard canHaveChildren(parent) else {
            throw ToolError("Notes nest at most \(Self.maxDepth) levels deep; “\(parent.title)” is already at level \(depth(parent)).")
        }
        return try create(title: title, markdown: markdown, folder: childFolder(parent))
    }

    func children(of note: NoteFile) -> [NoteFile] {
        let folder = childFolder(note)
        return arranged(notes.filter { $0.folder == folder }, in: folder) { $0.title }
    }

    func parent(of note: NoteFile) -> NoteFile? {
        guard !note.folder.isEmpty else { return nil }
        let parts = note.folder.split(separator: "/").map(String.init)
        let folder = parts.dropLast().joined(separator: "/")
        return notes.first { $0.folder == folder && $0.title == parts.last }
    }

    /// The vault as a tree: notes with their sub-notes, and plain folders (without a note of
    /// their own) as groups.
    var tree: [NoteNode] { nodes(in: "") }

    private func nodes(in folder: String) -> [NoteNode] {
        let here = notes.filter { $0.folder == folder }
        let noteTitles = Set(here.map(\.title))
        var result = here.map { note in
            let children = nodes(in: childFolder(note))
            return NoteNode(id: note.url.path, title: note.title, note: note, children: children.isEmpty ? nil : children)
        }
        // Folders that aren't a note's sub-notes (e.g. "Meetings", "Automations").
        let prefix = folder.isEmpty ? "" : folder + "/"
        let subfolders = Set(notes.compactMap { note -> String? in
            guard note.folder.hasPrefix(prefix), note.folder != folder else { return nil }
            return note.folder.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
        })
        for name in subfolders.sorted() where !noteTitles.contains(name) {
            let children = nodes(in: prefix + name)
            result.append(NoteNode(id: "folder:" + prefix + name, title: name, note: nil, children: children))
        }
        // Hand-arranged rows first, then notes before plain folders, by title.
        let ranks = Dictionary((order[folder] ?? []).enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return result.sorted {
            let a = (ranks[$0.title] ?? Int.max, $0.note == nil ? 1 : 0, $0.title.lowercased())
            let b = (ranks[$1.title] ?? Int.max, $1.note == nil ? 1 : 0, $1.title.lowercased())
            return a < b
        }
    }

    /// Notes whose title or text contains `query` (case-insensitive), newest first.
    func search(_ query: String) -> [NoteFile] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return notes }
        return notes.filter { $0.title.localizedCaseInsensitiveContains(query) || read($0).localizedCaseInsensitiveContains(query) }
    }

    /// Where a note is now: the note with its id, else the one at its path, else the only note
    /// with its title (moved outside Dash). Nil when it's gone or its title is ambiguous.
    func resolve(_ note: NoteFile) -> NoteFile? {
        if let same = byID[note.id] ?? notes.first(where: { $0.url == note.url }) { return same }
        let named = notes.filter { $0.title.caseInsensitiveCompare(note.title) == .orderedSame }
        return named.count == 1 ? named[0] : nil
    }

    func note(titled title: String) -> NoteFile? {
        notes.first { $0.title.caseInsensitiveCompare(title) == .orderedSame }
    }

    /// Notes that link to `note` with `[[Title]]` (or `[[Title|alias]]`).
    func backlinks(to note: NoteFile) -> [NoteFile] {
        notes.filter { $0 != note && Self.links(in: read($0)).contains { $0.caseInsensitiveCompare(note.title) == .orderedSame } }
    }

    /// The targets of `[[wikilinks]]` in a text.
    nonisolated static func links(in text: String) -> [String] {
        text.matches(of: /\[\[([^\]|#]+)(?:#[^\]|]*)?(?:\|[^\]]*)?\]\]/).map { String($0.output.1).trimmingCharacters(in: .whitespaces) }
    }

    /// `[[Title]]` and `[[Title|alias]]` as Markdown links Dash can open (`dash-note://Title`).
    nonisolated static func linkified(_ text: String) -> String {
        text.replacing(/\[\[([^\]|#]+)(?:#[^\]|]*)?(?:\|([^\]]*))?\]\]/) { match in
            let target = String(match.output.1).trimmingCharacters(in: .whitespaces)
            let label = match.output.2.map(String.init) ?? target
            let encoded = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
            return "[\(label)](dash-note://\(encoded))"
        }
    }

    nonisolated static func fileName(_ title: String) -> String {
        title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ToolErrorMessage: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
