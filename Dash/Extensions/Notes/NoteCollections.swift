import Foundation

/// A set of notes shown as a database: the whole vault ("All notes") or one top-level folder.
struct NoteCollection: Identifiable, Hashable {
    let id: String
    let name: String
    /// "" for the whole vault.
    let folder: String

    static let all = NoteCollection(id: "all-notes", name: "All notes", folder: "")

    /// A top-level folder's collection. The id keeps the folder's name as it is: slugs were
    /// lossy, so "All Notes" met All notes and "1:1s" met "1-1s".
    static func folder(_ name: String) -> NoteCollection {
        NoteCollection(id: "folder:" + name, name: name, folder: name)
    }

    /// "Release notes" → "release-notes": what view files were named before folders had their own ids.
    static func slug(_ name: String) -> String {
        let parts = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return parts.isEmpty ? "notes" : parts.joined(separator: "-")
    }

    /// The view file's name: "all-notes", or the folder's name percent-encoded so that no two
    /// folders share a file, in one Unicode form (a folder's name can come back from the disk
    /// in the other).
    var fileName: String { Self.fileName(folder.precomposedStringWithCanonicalMapping) }

    /// The name before it had one Unicode form, still read when there's no file by `fileName`.
    var unnormalizedFileName: String { Self.fileName(folder) }

    private static func fileName(_ folder: String) -> String {
        folder.isEmpty ? "all-notes" : "folder-" + (folder.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? slug(folder))
    }

    /// The name the view file had before (a slug), still read when there's no file by the new name.
    var legacyFileName: String { folder.isEmpty ? id : Self.slug(name) }

    func contains(_ note: NoteFile) -> Bool {
        folder.isEmpty || note.folder == folder || note.folder.hasPrefix(folder + "/")
    }
}

/// How a collection is shown. Calendar, gallery, timeline and graph come with later phases.
enum NoteViewType: String, Codable, CaseIterable, Identifiable {
    case table, board

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var systemImage: String {
        switch self {
        case .table: "tablecells"
        case .board: "rectangle.split.3x1"
        }
    }
}

enum NoteFilterOp: String, Codable, CaseIterable, Identifiable {
    case `is` = "is", isNot = "is not", contains = "contains", doesNotContain = "does not contain"
    case isEmpty = "is empty", isNotEmpty = "is not empty", before = "before", after = "after"

    var id: String { rawValue }
    var needsValue: Bool { ![.isEmpty, .isNotEmpty].contains(self) }
    /// A short form for filter chips: "Status ≠ Done".
    var symbol: String {
        switch self {
        case .is: "="
        case .isNot: "≠"
        case .contains: "∋"
        case .doesNotContain: "∌"
        case .isEmpty: "is empty"
        case .isNotEmpty: "is set"
        case .before: "<"
        case .after: ">"
        }
    }

    static func available(for type: NotePropertyType) -> [NoteFilterOp] {
        switch type {
        case .date: [.is, .before, .after, .isEmpty, .isNotEmpty]
        case .checkbox: [.is, .isNot]
        case .text: [.contains, .doesNotContain, .is, .isNot, .isEmpty, .isNotEmpty]
        default: [.is, .isNot, .contains, .doesNotContain, .isEmpty, .isNotEmpty]
        }
    }
}

struct NoteFilterRule: Codable, Equatable, Identifiable {
    var id = UUID()
    var property: String
    var op: NoteFilterOp
    var value: String = ""

    private enum CodingKeys: String, CodingKey { case property, op, value }

    /// The id only tells rules apart on screen; it isn't saved, so a rule read back is a new id
    /// and the same rule.
    static func == (a: NoteFilterRule, b: NoteFilterRule) -> Bool {
        a.property == b.property && a.op == b.op && a.value == b.value
    }
}

struct NoteFilter: Codable, Equatable {
    enum Match: String, Codable, CaseIterable { case all, any }
    var match: Match = .all
    var rules: [NoteFilterRule] = []
}

struct NoteSort: Codable, Equatable {
    enum Direction: String, Codable { case asc, desc }
    var property: String
    var direction: Direction = .desc
}

/// One view type's settings in a collection.
struct NoteViewConfig: Codable, Equatable {
    var name: String
    var filter = NoteFilter()
    var sort: [NoteSort] = []
    /// Table rows are grouped by it; board columns come from it.
    var groupBy: String?
    /// Visible properties in order; the title is always shown first.
    var properties: [String] = []
    /// Type options: table `rowHeight` (compact|tall), `longText` (cut|wrap), `rowNumbers`
    /// (hidden|shown); board `cardSize` (small|large), `cardShows` (preview|properties),
    /// `emptyColumns` (shown|hidden).
    var options: [String: String] = [:]
    var showEmptyGroups = false
    var collapseGroups = false
    var summaryRow = true

    func option(_ key: String, _ fallback: String) -> String { options[key] ?? fallback }
}

/// A collection's views and property definitions, in `<vault>/.dash/views/<id>.json`. Values
/// stay in each note's front matter: this file only says how they're shown.
struct NoteCollectionFile: Codable, Equatable {
    var collection: String
    var name: String
    var folder: String
    var current: NoteViewType = .table
    var views: [String: NoteViewConfig] = [:]
    /// nil until the user edits them: guessed from the notes meanwhile.
    var definitions: [NotePropertyDefinition]?

    init(collection: NoteCollection) {
        self.collection = collection.id
        name = collection.name
        folder = collection.folder
    }

    /// The settings of a view type, with defaults picked from the properties when it was never set.
    func view(_ type: NoteViewType, definitions: [NotePropertyDefinition]) -> NoteViewConfig {
        if let saved = views[type.rawValue] { return saved }
        let keys = definitions.map(\.key)
        let firstSelect = definitions.first { $0.key == "status" && $0.type == .select } ?? definitions.first { $0.type == .select }
        // Without a type property, the top-level folder says what a note is: All notes groups by it.
        let kind = keys.contains("type") ? "type" : folder.isEmpty ? NotePropertyDefinition.folder.key : nil
        switch type {
        case .table:
            let dateKey = definitions.first { $0.type == .date }?.key
            let own = Array(keys.filter { $0 != "type" }.prefix(7))
            return NoteViewConfig(name: "Table", sort: [NoteSort(property: dateKey ?? "edited", direction: .desc)], groupBy: kind,
                                  properties: own + (own.count < 4 ? ["created", "edited"] : []))
        case .board:
            return NoteViewConfig(name: "Board", sort: [NoteSort(property: "edited", direction: .desc)], groupBy: firstSelect?.key ?? kind,
                                  properties: Array(keys.prefix(6)), summaryRow: false)
        }
    }
}

/// A note with its front matter, as views list it.
struct NoteRow: Identifiable, Hashable {
    let note: NoteFile
    let matter: NoteFrontMatter
    /// The first lines of the body, for cards.
    let preview: String

    var id: NoteID { note.id }

    static func == (a: NoteRow, b: NoteRow) -> Bool { a.note == b.note && a.matter == b.matter }

    /// The first lines of a body that read as text (no headings, components, fences or rules).
    nonisolated static func preview(of body: String) -> String {
        let lines = body.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("@") && !$0.hasPrefix("```") && $0 != "---" }
        return String(lines.prefix(3).joined(separator: " ").prefix(240))
    }
    func hash(into hasher: inout Hasher) { hasher.combine(note) }

    /// A property's value; the built-ins come from the file.
    func value(_ key: String) -> NoteFrontMatter.Value? {
        switch key {
        case NotePropertyDefinition.title.key: .text(note.title)
        case NotePropertyDefinition.folder.key: note.folder.split(separator: "/").first.map { .text(String($0)) }
        case NotePropertyDefinition.created.key: .text(NoteDate.string(note.created ?? note.modified))
        case NotePropertyDefinition.edited.key: .text(NoteDate.string(note.modified))
        default: matter[key]
        }
    }

    func date(_ key: String) -> Date? {
        switch key {
        case NotePropertyDefinition.edited.key: note.modified
        case NotePropertyDefinition.created.key: note.created ?? note.modified
        default: value(key).flatMap { NoteDate.parse($0.text) }
        }
    }
}

/// Rows of a table section or board column: notes sharing a value (nil: no value).
struct NoteGroup: Identifiable, Equatable {
    let value: String?
    var rows: [NoteRow]
    var id: String { value ?? "\u{0}none" }
}

/// Filtering, sorting, grouping and summaries: what every view does to a collection's rows.
enum NoteQuery {
    static func filtered(_ rows: [NoteRow], _ filter: NoteFilter, definitions: [NotePropertyDefinition], search: String = "") -> [NoteRow] {
        let types = Dictionary(definitions.map { ($0.key, $0.type) }, uniquingKeysWith: { first, _ in first })
        let words = search.trimmingCharacters(in: .whitespaces)
        return rows.filter { row in
            if !words.isEmpty, !(row.note.title.localizedCaseInsensitiveContains(words) || row.preview.localizedCaseInsensitiveContains(words)
                                 || row.matter.entries.contains { $0.value.text.localizedCaseInsensitiveContains(words) }) {
                return false
            }
            guard !filter.rules.isEmpty else { return true }
            let results = filter.rules.map { matches(row, $0, type: types[$0.property] ?? .text) }
            return filter.match == .all ? results.allSatisfy { $0 } : results.contains(true)
        }
    }

    static func matches(_ row: NoteRow, _ rule: NoteFilterRule, type: NotePropertyType) -> Bool {
        let items = row.value(rule.property)?.items ?? []
        let wanted = rule.value.trimmingCharacters(in: .whitespaces)
        func same(_ item: String) -> Bool { item.caseInsensitiveCompare(wanted) == .orderedSame }
        switch rule.op {
        case .isEmpty: return items.isEmpty
        case .isNotEmpty: return !items.isEmpty
        case .is:
            if type == .date, let day = NoteDate.parse(wanted) { return row.date(rule.property).map { Calendar.current.isDate($0, inSameDayAs: day) } ?? false }
            return items.contains(where: same)
        case .isNot: return !items.contains(where: same)
        case .contains: return items.contains { $0.localizedCaseInsensitiveContains(wanted) }
        case .doesNotContain: return !items.contains { $0.localizedCaseInsensitiveContains(wanted) }
        case .before, .after:
            guard let day = NoteDate.parse(wanted), let date = row.date(rule.property) else { return false }
            return rule.op == .before ? date < day : date > Calendar.current.startOfDay(for: day).addingTimeInterval(86_399)
        }
    }

    /// Sorted by each key in turn; notes without a value go last whatever the direction.
    static func sorted(_ rows: [NoteRow], _ sort: [NoteSort], definitions: [NotePropertyDefinition]) -> [NoteRow] {
        let byKey = Dictionary(definitions.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.sorted { a, b in
            for key in sort {
                let (hasA, hasB) = (a.value(key.property) != nil, b.value(key.property) != nil)
                if hasA != hasB { return hasA }
                let order = compare(a, b, key.property, definition: byKey[key.property])
                if order != .orderedSame { return key.direction == .asc ? order == .orderedAscending : order == .orderedDescending }
            }
            return a.note.title.localizedStandardCompare(b.note.title) == .orderedAscending
        }
    }

    private static func compare(_ a: NoteRow, _ b: NoteRow, _ key: String, definition: NotePropertyDefinition?) -> ComparisonResult {
        let type = [NotePropertyDefinition.edited.key, NotePropertyDefinition.created.key].contains(key) ? .date : definition?.type ?? .text
        switch type {
        case .date:
            guard let x = a.date(key), let y = b.date(key) else { return .orderedSame }
            return x == y ? .orderedSame : x < y ? .orderedAscending : .orderedDescending
        case .select:
            let options = definition?.options ?? []
            let x = a.value(key).flatMap { options.firstIndex(of: $0.text) } ?? Int.max
            let y = b.value(key).flatMap { options.firstIndex(of: $0.text) } ?? Int.max
            return x == y ? .orderedSame : x < y ? .orderedAscending : .orderedDescending
        default:
            return (a.value(key)?.text ?? "").localizedStandardCompare(b.value(key)?.text ?? "")
        }
    }

    /// Rows in groups by a property: options in their order, then other values by name, "no
    /// value" last. Empty option groups only when asked. A multi-select puts a note in each of
    /// its values' groups.
    static func grouped(_ rows: [NoteRow], by key: String?, definition: NotePropertyDefinition?, showEmpty: Bool) -> [NoteGroup] {
        guard let key else { return [NoteGroup(value: nil, rows: rows)] }
        var buckets: [String: [NoteRow]] = [:]
        var none: [NoteRow] = []
        for row in rows {
            let items = row.value(key)?.items ?? []
            if items.isEmpty { none.append(row) }
            for item in items { buckets[item, default: []].append(row) }
        }
        let options = definition?.options ?? []
        let others = buckets.keys.filter { !options.contains($0) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var groups = (options + others).compactMap { value -> NoteGroup? in
            let rows = buckets[value] ?? []
            return rows.isEmpty && !showEmpty ? nil : NoteGroup(value: value, rows: rows)
        }
        if !none.isEmpty || (showEmpty && groups.isEmpty) { groups.append(NoteGroup(value: nil, rows: none)) }
        return groups
    }

    /// The summary row's cell for a column: "16 notes", "25% done", "3 people"…
    static func summary(_ rows: [NoteRow], _ definition: NotePropertyDefinition) -> String {
        let values = rows.compactMap { $0.value(definition.key) }
        let distinct = Set(values.flatMap(\.items)).count
        func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }
        switch definition.type {
        case _ where definition.key == NotePropertyDefinition.title.key: return count(rows.count, "note", "notes")
        case .select:
            guard let last = definition.options.last, !rows.isEmpty, ["done", "closed", "shipped", "resolved"].contains(last.lowercased()) else {
                return count(distinct, "value", "values")
            }
            let done = rows.filter { $0.value(definition.key)?.text == last }.count
            return "\(Int((Double(done) / Double(rows.count) * 100).rounded()))% \(last.lowercased())"
        case .person: return count(distinct, "person", "people")
        case .date: return count(rows.filter { $0.date(definition.key) != nil }.count, "dated", "dated")
        case .multiSelect: return count(distinct, "tag", "tags")
        case .ticket: return count(distinct, "ticket", "tickets")
        case .service: return count(distinct, "service", "services")
        case .pr: return count(distinct, "PR", "PRs")
        case .checkbox: return count(values.filter { ["true", "yes"].contains($0.text.lowercased()) }.count, "checked", "checked")
        case .text: return count(values.filter { !$0.text.isEmpty }.count, "filled", "filled")
        }
    }

    /// Done fraction of a select whose last option means finished, for the summary bar.
    static func doneFraction(_ rows: [NoteRow], _ definition: NotePropertyDefinition) -> Double? {
        guard definition.type == .select, let last = definition.options.last, !rows.isEmpty,
              ["done", "closed", "shipped", "resolved"].contains(last.lowercased()) else { return nil }
        return Double(rows.filter { $0.value(definition.key)?.text == last }.count) / Double(rows.count)
    }
}

// MARK: - Store

extension NotesStore {
    /// "All notes", then each top-level folder, by name.
    var collections: [NoteCollection] {
        let folders = Set(notes.compactMap { $0.folder.split(separator: "/").first.map(String.init) })
        return [.all] + folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map(NoteCollection.folder)
    }

    func count(in collection: NoteCollection) -> Int { notes.filter(collection.contains).count }

    /// The collection's notes with their front matter.
    func rows(in collection: NoteCollection) -> [NoteRow] {
        notes.filter(collection.contains).map(row)
    }

    func row(_ note: NoteFile) -> NoteRow {
        let parts = NoteMarkdownCodec.decode(read(note))
        return NoteRow(note: note, matter: NoteFrontMatter.parse(parts.frontMatter).frontMatter, preview: NoteRow.preview(of: parts.body))
    }

    /// Sets one property in a note's front matter (nil removes it); returns the note as it is now.
    @discardableResult
    func setProperty(_ key: String, _ value: NoteFrontMatter.Value?, on note: NoteFile) throws -> NoteFile {
        try write(NoteMarkdownCodec.encode(NoteMarkdownCodec.setting(key, value, in: NoteMarkdownCodec.decode(read(note)))), to: note)
        return self.note(id: note.id) ?? note
    }

    // MARK: View files

    private var viewsFolder: URL { vault.appending(path: ".dash/views", directoryHint: .isDirectory) }

    func viewFileURL(_ collection: NoteCollection) -> URL { viewsFolder.appending(path: collection.fileName + ".json") }

    /// The collection's saved views and definitions, or a fresh file when there's none yet. A file
    /// under the old slug name counts only when it was saved for this very folder.
    func collectionFile(_ collection: NoteCollection) -> NoteCollectionFile {
        if !isFiles, database == nil { return NoteCollectionFile(collection: collection) }
        if let database {
            guard let key = viewKey(collection, in: database), let json = try? database.view(key),
                  var file = try? JSONDecoder().decode(NoteCollectionFile.self, from: Data(json.utf8)) else { return NoteCollectionFile(collection: collection) }
            // Named after the folder as it is now (a rename keeps the views).
            file.collection = collection.id
            file.name = collection.name
            file.folder = collection.folder
            return file
        }
        let candidates = [viewFileURL(collection), viewsFolder.appending(path: collection.unnormalizedFileName + ".json"),
                          viewsFolder.appending(path: collection.legacyFileName + ".json")]
        guard var file = candidates.lazy.compactMap({ url -> NoteCollectionFile? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(NoteCollectionFile.self, from: data)
        }).first(where: { $0.folder == collection.folder }) else { return NoteCollectionFile(collection: collection) }
        file.collection = collection.id
        file.name = collection.name
        file.folder = collection.folder
        return file
    }

    func save(_ file: NoteCollectionFile, for collection: NoteCollection) throws {
        if case .unavailable(let reason) = backing { throw ToolErrorMessage(reason) }
        if case .notStarted = backing { throw ToolErrorMessage("Notes hasn't started yet, or is turned off.") }
        if let database {
            guard let key = viewKey(collection, in: database) else { throw NotesDatabase.Failure.notFound }
            try database.setView(String(decoding: try Self.viewEncoder.encode(file), as: UTF8.self), for: key)
            return
        }
        try FileManager.default.createDirectory(at: viewsFolder, withIntermediateDirectories: true)
        try Self.viewEncoder.encode(file).write(to: viewFileURL(collection), options: .atomic)
    }

    /// Where a collection's views are kept in the database: "all-notes", or its top-level
    /// folder's (or note's) id.
    private func viewKey(_ collection: NoteCollection, in database: NotesDatabase) -> String? {
        guard !collection.folder.isEmpty else { return NotesDatabase.collectionID(nil) }
        let node = (try? database.children(of: nil))?.first { $0.title.caseInsensitiveCompare(collection.folder) == .orderedSame }
        return node.map { NotesDatabase.collectionID($0.id) }
    }

    /// The definitions in use: the saved ones, else guessed from the collection's notes.
    func definitions(_ file: NoteCollectionFile, rows: [NoteRow]) -> [NotePropertyDefinition] {
        file.definitions ?? NotePropertyDefinition.inferred(from: rows.map(\.matter))
    }

    static let viewEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}
