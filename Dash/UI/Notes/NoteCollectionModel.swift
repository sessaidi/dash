import Foundation
import Observation

/// One collection on screen: its rows, definitions and the view being shown. Every change to
/// the view is written to the collection's view file at once ("changes save as you go"); edits
/// to a property go into the note's front matter.
@MainActor
@Observable
final class NoteCollectionModel {
    let store: NotesStore
    let collection: NoteCollection
    private(set) var file: NoteCollectionFile
    private(set) var rows: [NoteRow] = []
    var search = ""
    private(set) var error: String?
    /// Bumped when the rows or the view file change: what the derived values below are kept by
    /// (a render reads them many times; inferring definitions walks every row).
    private var revision = 0
    @ObservationIgnored private var properties: (revision: Int, own: [NotePropertyDefinition], all: [NotePropertyDefinition])?
    @ObservationIgnored private var shown: (revision: Int, search: String, rows: [NoteRow], groups: [NoteGroup]?)?

    init(store: NotesStore, collection: NoteCollection) {
        self.store = store
        self.collection = collection
        file = store.collectionFile(collection)
        reload()
    }

    /// Re-reads the notes and the saved views (after an edit, a change elsewhere, or a restore).
    func reload() {
        file = store.collectionFile(collection)
        rows = store.rows(in: collection)
        revision += 1
    }

    var definitions: [NotePropertyDefinition] { derivedProperties.own }

    /// Every property a view can show or sort by: the built-ins and the collection's own. Folder's
    /// options are the vault's top-level folders.
    var allProperties: [NotePropertyDefinition] { derivedProperties.all }

    private var derivedProperties: (own: [NotePropertyDefinition], all: [NotePropertyDefinition]) {
        if let properties, properties.revision == revision { return (properties.own, properties.all) }
        let own = store.definitions(file, rows: rows)
        var folder = NotePropertyDefinition.folder
        folder.options = store.collections.dropFirst().map(\.name)
        let builtIns = [folder, NotePropertyDefinition.created, NotePropertyDefinition.edited]
        let all = [NotePropertyDefinition.title] + own + builtIns.filter { built in !own.contains { $0.key == built.key } }
        properties = (revision, own, all)
        return (own, all)
    }

    /// The collection's notes have no properties yet (only the built-ins show).
    var hasNoProperties: Bool { file.definitions == nil && definitions.isEmpty }

    /// Adds Status, Owner, Date and Tags to the collection and shows them; notes get a value
    /// when you set one.
    func addSuggestedProperties() {
        updateDefinitions { list in
            for property in NotePropertyDefinition.suggested where !list.contains(where: { $0.key == property.key }) { list.append(property) }
        }
        updateView { view in
            let keys = NotePropertyDefinition.suggested.map(\.key)
            view.properties = keys + view.properties.filter { !keys.contains($0) }
        }
    }

    func definition(_ key: String) -> NotePropertyDefinition? { allProperties.first { $0.key == key } }

    var viewType: NoteViewType {
        get { file.current }
        set { change { $0.current = newValue } }
    }

    var view: NoteViewConfig { file.view(file.current, definitions: definitions) }

    func updateView(_ edit: (inout NoteViewConfig) -> Void) {
        var config = view
        edit(&config)
        change { $0.views[$0.current.rawValue] = config }
    }

    /// Changes the definitions; the guessed ones are saved the first time.
    func updateDefinitions(_ edit: (inout [NotePropertyDefinition]) -> Void) {
        var list = definitions
        edit(&list)
        change { $0.definitions = list }
    }

    private func change(_ edit: (inout NoteCollectionFile) -> Void) {
        var copy = file
        edit(&copy)
        guard copy != file else { return }
        file = copy
        revision += 1
        do {
            try store.save(copy, for: collection)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: What the view shows

    var visibleRows: [NoteRow] {
        if let shown, shown.revision == revision, shown.search == search { return shown.rows }
        let config = view
        let filtered = NoteQuery.filtered(rows, config.filter, definitions: allProperties, search: search)
        let sorted = NoteQuery.sorted(filtered, config.sort, definitions: allProperties)
        shown = (revision, search, sorted, nil)
        return sorted
    }

    var groups: [NoteGroup] {
        let visible = visibleRows
        if let groups = shown?.groups { return groups }
        let config = view
        let groups = NoteQuery.grouped(visible, by: config.groupBy, definition: config.groupBy.flatMap(definition), showEmpty: config.showEmptyGroups)
        shown?.groups = groups
        return groups
    }

    /// The columns shown, title first.
    var columns: [NotePropertyDefinition] {
        [NotePropertyDefinition.title] + view.properties.filter { $0 != NotePropertyDefinition.title.key }.compactMap(definition)
    }

    /// Where the view is saved, for the view settings: its file, or the notes database.
    var viewFilePath: String { store.database == nil ? ".dash/views/\(collection.fileName).json" : "the notes database" }

    var viewFileJSON: String {
        (try? String(decoding: NotesStore.viewEncoder.encode(file), as: UTF8.self)) ?? "{}"
    }

    // MARK: Notes

    /// Sets a property on a note (a board move, a cell edit) and refreshes the rows. Folder moves
    /// the file (with its sub-notes) to that top-level folder; created and edited can't be set.
    func set(_ key: String, _ value: NoteFrontMatter.Value?, on note: NoteFile) {
        // The folder it's already in: moving would take a sub-note out of its parent.
        if key == NotePropertyDefinition.folder.key, (value?.text ?? "") == (note.folder.split(separator: "/").first.map(String.init) ?? "") {
            return
        }
        do {
            switch key {
            case NotePropertyDefinition.folder.key: try store.move(note, toFolder: value?.text ?? "", at: Int.max)
            case NotePropertyDefinition.created.key, NotePropertyDefinition.edited.key, NotePropertyDefinition.title.key: break
            default: try store.setProperty(key, value, on: note)
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        reload()
    }

    /// A board card dragged from the `source` column to the `target` one (nil: "No value").
    func move(_ row: NoteRow, key: String, from source: String?, to target: String?) {
        guard source != target else { return }
        set(key, Self.value(row.value(key), movedFrom: source, to: target, type: definition(key)?.type), on: row.note)
    }

    /// The value after a card moves between columns. A note with several values sits in several
    /// columns, so only the column it left is swapped for the one it joined; a single value is
    /// replaced.
    static func value(_ value: NoteFrontMatter.Value?, movedFrom source: String?, to target: String?,
                      type: NotePropertyType?) -> NoteFrontMatter.Value? {
        let isList: Bool
        if case .list = value { isList = true } else { isList = [.multiSelect, .person, .ticket, .service, .pr].contains(type) }
        guard isList else { return target.map { .text($0) } }
        var items = value?.items ?? []
        if let source { items.removeAll { $0 == source } }
        if let target, !items.contains(target) { items.append(target) }
        if items.isEmpty { return nil }
        if case .list = value { return .list(items) }
        return items.count == 1 ? .text(items[0]) : .list(items)
    }

    /// A new note in the collection's folder, with the given properties in its front matter.
    func newNote(_ properties: [String: NoteFrontMatter.Value] = [:]) throws -> NoteFile {
        var matter = NoteFrontMatter()
        for key in definitions.map(\.key) where properties[key] != nil { matter.set(key, properties[key]) }
        for (key, value) in properties where matter[key] == nil { matter.set(key, value) }
        let note = try store.create(title: "Untitled", markdown: matter.render(body: ""), folder: collection.folder.isEmpty ? nil : collection.folder)
        reload()
        return note
    }
}
