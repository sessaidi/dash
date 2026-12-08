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

    init(store: NotesStore, collection: NoteCollection) {
        self.store = store
        self.collection = collection
        file = store.collectionFile(collection)
        reload()
    }

    /// Re-reads the notes (after an edit, or when the vault changed).
    func reload() {
        rows = store.rows(in: collection)
    }

    var definitions: [NotePropertyDefinition] { store.definitions(file, rows: rows) }

    /// Every property a view can show or sort by: the built-ins and the collection's own.
    var allProperties: [NotePropertyDefinition] {
        let own = definitions
        return [NotePropertyDefinition.title] + own + NotePropertyDefinition.builtIns.filter { built in
            built.key != NotePropertyDefinition.title.key && !own.contains { $0.key == built.key }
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
        do {
            try store.save(copy, for: collection)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: What the view shows

    var visibleRows: [NoteRow] {
        let config = view
        let filtered = NoteQuery.filtered(rows, config.filter, definitions: allProperties, search: search)
        return NoteQuery.sorted(filtered, config.sort, definitions: allProperties)
    }

    var groups: [NoteGroup] {
        let config = view
        return NoteQuery.grouped(visibleRows, by: config.groupBy, definition: config.groupBy.flatMap(definition), showEmpty: config.showEmptyGroups)
    }

    /// The columns shown, title first.
    var columns: [NotePropertyDefinition] {
        [NotePropertyDefinition.title] + view.properties.filter { $0 != NotePropertyDefinition.title.key }.compactMap(definition)
    }

    var viewFilePath: String { ".dash/views/\(collection.id).json" }

    var viewFileJSON: String {
        (try? String(decoding: NotesStore.viewEncoder.encode(file), as: UTF8.self)) ?? "{}"
    }

    // MARK: Notes

    /// Sets a property on a note (a board move, a cell edit) and refreshes the rows.
    func set(_ key: String, _ value: NoteFrontMatter.Value?, on note: NoteFile) {
        do {
            try store.setProperty(key, value, on: note)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        reload()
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
