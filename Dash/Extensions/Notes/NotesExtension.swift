import AppKit
import DashKit
import DashKitUI
import Foundation
import Observation
import SwiftUI

/// Notes: Markdown files with native components and AI help, reachable from the sidebar,
/// from Claude (search, read, create, append) and from plugins (`host.createNote`), e.g. a
/// meeting plugin writing its notes.
@MainActor
@Observable
final class NotesExtension: DashExtension {
    let id = "notes"
    let name = "Notes"
    let systemImage = "note.text"
    let metadata = ExtensionMetadata(version: "1.0.0", summary: "Markdown notes with native components, links, backlinks and AI help.",
                                     category: .productivity, homepage: "https://github.com/sessaidi/dash")

    let store: NotesStore
    /// The note open in the Notes view and what's typed in it.
    let editor: NoteEditor
    let databases: [DatabaseSpec] = [
        // A copy a day for a week, plus the one right after the import and those Dash makes itself.
        .owned("notes", migrations: NotesDatabase.migrations, summary: "Your notes, their versions and what's recently deleted.").keeping(copies: 10),
    ]
    /// The notes database, once Dash opened it at start.
    private(set) var database: NotesDatabase?
    /// Why the notes database couldn't be opened: said in Notes and Settings, never replaced by
    /// an empty one.
    private(set) var databaseError: String?
    /// Why the notes folder couldn't be brought into the database: notes stay in the folder, and
    /// it's tried again at the next start.
    private(set) var importError: String?
    /// The folder is being brought into the database (in the background).
    private(set) var isImporting = false
    /// That import, for tests to wait on.
    @ObservationIgnored private(set) var importing: Task<Void, Never>?
    /// Notes in the old folder that are new or changed since it was imported (they're never
    /// brought in on their own: the user decides).
    private(set) var folderChanges: [String] = []
    /// What bringing them in couldn't do (a note changed in both places keeps Dash's version).
    private(set) var folderMessage: String?
    /// Why the last copy of the notes database failed; nil once one succeeds.
    private(set) var copyError: String?
    /// The look at the old folder made at start, for tests to wait on.
    @ObservationIgnored private(set) var checkingFolder: Task<Void, Never>?
    /// The database Notes last ran on, healthy, in this launch: started again on the same one
    /// (after an erase or a restore from Settings), an empty one is the user's doing.
    @ObservationIgnored private var healthy: ObjectIdentifier?
    static let lostDatabase = "Your notes were moved into Dash's notes database, but it's new and empty now. Restore a copy in Settings › Notes › Database, or bring the old notes folder in again."
    /// The copy made at start (after the import, or the day's), for tests to wait on.
    @ObservationIgnored private(set) var copying: Task<Void, Never>?
    @ObservationIgnored private var copyLoop: Task<Void, Never>?
    /// The note open in the Notes view (so Dashii knows what "this note" is), and whether it's
    /// being edited. An id: two notes in different folders can share a title.
    var openNote: NoteID?
    var openNoteEditing = false
    /// Set to a title to have the Notes view open that note (Claude's view_show).
    var openRequest: String?
    /// Set to a note's id to have the Notes view open it (a `dash://note/<id>` link).
    var openIDRequest: NoteID?
    /// The collection the Notes view shows (its id), remembered across launches.
    var selectedCollection: String { didSet { defaults.set(selectedCollection, forKey: "notes.collection") } }
    /// Bumped to bring the Notes view back to its collection (closing the open note).
    var collectionRequest = 0
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private weak var host: (any ExtensionContext)?

    init(defaults: UserDefaults = DashDefaults.shared, vault: URL? = nil) {
        self.defaults = defaults
        let saved = defaults.string(forKey: "notes.vault").map { URL(fileURLWithPath: $0, isDirectory: true) }
        // Nothing is read or written until `start` picks where the notes are.
        store = NotesStore(vault: vault ?? saved ?? NotesStore.defaultVault, backing: .notStarted)
        editor = NoteEditor(store: store)
        selectedCollection = defaults.string(forKey: "notes.collection") ?? NoteCollection.all.id
    }

    /// Shows a collection (the sidebar's rows), closing the open note.
    func showCollection(_ id: String) {
        selectedCollection = id
        collectionRequest += 1
    }

    func start(host: any ExtensionContext) {
        self.host = host
        // Started again after a restore or an erase: the same database, read afresh.
        do {
            let opened = try host.database("notes", of: self)
            guard let sql = opened.sql else { throw ToolError("The notes database isn't a SQL database.") }
            let database = NotesDatabase(sql)
            self.database = database
            databaseError = nil
            if try isHome(database, sql: sql) {
                importFolderIfNeeded(into: database)
            } else {
                importError = nil
                healthy = nil
                store.use(.unavailable(Self.lostDatabase))
            }
        } catch {
            database = nil
            databaseError = error.localizedDescription
            importError = nil
            store.use(.unavailable("Notes couldn't open their database: \(error.localizedDescription)"))
        }
        // Folder collections were named by slug before they had their own ids: keep the remembered one.
        if !store.collections.contains(where: { $0.id == selectedCollection }),
           let match = store.collections.dropFirst().first(where: { NoteCollection.slug($0.name) == selectedCollection }) {
            selectedCollection = match.id
        }
    }

    /// Asks where to put a Markdown copy of every note, then writes it there in a new folder
    /// ("Dash Notes <date>"), in the layout the notes folder had. Returns what was written.
    @discardableResult
    func exportMarkdownWithPanel() throws -> NotesMarkdownExporter.Report? {
        guard let database = store.database else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Your notes are written as Markdown files in a new folder here."
        guard panel.runModal() == .OK, let parent = panel.url else { return nil }
        let stamp = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        var folder = parent.appending(path: "Dash Notes \(stamp)", directoryHint: .isDirectory)
        var number = 2
        while FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) {
            folder = parent.appending(path: "Dash Notes \(stamp) \(number)", directoryHint: .isDirectory)
            number += 1
        }
        let report = try NotesMarkdownExporter(database: database).export(to: folder)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
        return report
    }

    /// A copy of the notes database when the last one is more than a day old (or there's none).
    func copyIfDue(now: Date = .now) async {
        guard store.database != nil, let copies = host as? any DatabaseCopying else { return }
        if let last = await copies.lastDatabaseCopy("notes", of: id), now.timeIntervalSince(last) < 86_400 { return }
        await copy(reason: "daily", with: copies)
    }

    private func copy(reason: String, with copies: any DatabaseCopying) async {
        do {
            try await copies.copyDatabase("notes", of: id, reason: reason)
            copyError = nil
        } catch {
            copyError = error.localizedDescription
            DashLog.error("The notes database couldn't be copied: \(error.localizedDescription)", category: "notes")
        }
    }

    /// Right after an import, a copy of what it made; then one a day while Dash runs.
    private func startCopies(afterImport: Bool) {
        copying?.cancel()
        copyLoop?.cancel()
        copying = Task { [weak self] in
            guard let self else { return }
            if afterImport, let copies = host as? any DatabaseCopying {
                await copy(reason: "imported", with: copies)
            } else {
                await copyIfDue()
            }
        }
        copyLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                await self?.copyIfDue()
            }
        }
    }

    /// What Notes says above its notes when they aren't in their database as they should be.
    var notice: String? {
        if let databaseError {
            return "Notes couldn't open their database: \(databaseError). Restore a copy in Settings › Notes › Database."
        }
        if case .unavailable(let reason) = store.backing { return importError.map { "\(reason) \($0)." } ?? reason }
        if isImporting { return "Bringing your notes into Dash's database… They show here once every one is checked." }
        // What bringing the changes in found comes first: it's why they may still be waiting.
        if let folderMessage { return folderMessage }
        if let copyError { return "Dash couldn't make its daily copy of your notes: \(copyError). Your notes are fine; older copies are kept." }
        if !folderChanges.isEmpty {
            return "Your old notes folder changed after the import: \(folderChanges.count) note\(folderChanges.count == 1 ? "" : "s") new or edited there."
        }
        if let importError {
            if store.database != nil { return "\(importError). Dash looks again the next time it starts." }
            return "Your notes are still in their folder, because copying them into Dash's database didn't check out: \(importError). Dash tries again the next time it starts."
        }
        return nil
    }

    /// The first time, the notes folder is copied into the database (the folder is only read).
    /// After that, or when the database already has notes, it's never read again: an emptied
    /// database stays empty. A copy that can't be verified leaves notes in the folder for now.
    private func importFolderIfNeeded(into database: NotesDatabase) {
        importError = nil
        guard !defaults.bool(forKey: "notes.imported") else { return finishStart(on: database, imported: false) }
        let state = Self.folderState(store.vault)
        guard state == .present else {
            // Nothing to bring yet: notes start in the database, and the folder is looked for
            // again next time (a disk not plugged in, a folder made later, access given).
            if state == .blocked || defaults.string(forKey: "notes.vault") != nil { importError = folderProblem(state) }
            return finishStart(on: database, imported: false)
        }
        // Listed here, read and written in the background: nothing is shown meanwhile.
        let importer = NotesVaultImporter(vault: store.vault, database: database, home: defaults.string(forKey: Self.homeKey))
        let snapshot = importer.snapshot()
        store.use(.notStarted)
        isImporting = true
        importing = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try importer.run(snapshot) } }.value
            guard let self else { return }
            isImporting = false
            switch result {
            case .success:
                defaults.set(true, forKey: "notes.imported")
                finishStart(on: database, imported: true)
            case .failure(let error) where (error as? NotesVaultImporter.Failure) == .noVault:
                finishStart(on: database, imported: false)
            case .failure(let error):
                importError = error.localizedDescription
                // Notes already live in the database (made before the folder showed up): they
                // stay on screen; only a first import falls back to the folder's files.
                if (try? database.allRecords().contains { $0.kind == .note }) == true {
                    DashLog.error("The notes folder couldn't be brought in: \(error.localizedDescription)", category: "notes")
                    finishStart(on: database, imported: false)
                } else {
                    DashLog.error("Notes stay in their folder: \(error.localizedDescription)", category: "notes")
                    store.use(.files)
                }
            }
        }
    }

    /// Whether `database` is where this Mac's notes live. Notes' preferences and the database
    /// both keep one id (`notes.home`): a database without it, when the preferences have one,
    /// is not the notes' (lost, moved away, an empty file) and is never taken for empty notes,
    /// at this launch or the next. The first database gets the id; one with notes (or an
    /// import) gets it too, since it was made before the id existed (an earlier version, a copy
    /// restored); an emptied one gets it back when it's the one Notes was running on (an erase or
    /// restore from Settings).
    private func isHome(_ database: NotesDatabase, sql: SQLDatabase) throws -> Bool {
        let stored = try database.meta(Self.homeKey)
        // Imported before preferences kept the id (or they were lost): the database says so.
        let imported = try database.meta("import.manifest") != nil
        if imported { defaults.set(true, forKey: "notes.imported") }
        let erased = defaults.bool(forKey: Self.erasedKey)
        defaults.removeObject(forKey: Self.erasedKey)
        if let stored {
            defaults.set(stored, forKey: Self.homeKey)
            return true
        }
        let expected = defaults.string(forKey: Self.homeKey) ?? (defaults.bool(forKey: "notes.imported") ? "" : nil)
        let hasNotes = try imported || sql.value("SELECT EXISTS(SELECT 1 FROM nodes)") == .integer(1)
        guard expected == nil || hasNotes || erased || healthy == ObjectIdentifier(sql) else { return false }
        let home = expected.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
        try database.setMeta(Self.homeKey, home)
        defaults.set(home, forKey: Self.homeKey)
        return true
    }

    nonisolated static let homeKey = "notes.home"
    /// Set when the user empties the notes database from Settings: the empty one that opens
    /// next is theirs (Notes may be off, so not running on it).
    static let erasedKey = "notes.erased"

    /// Whether the notes folder is there, missing, or there but out of reach (a folder around it
    /// Dash may not open): told apart, since only the user can fix the last.
    enum FolderState { case present, missing, blocked }

    static func folderState(_ url: URL) -> FolderState {
        var info = stat()
        if stat(url.path(percentEncoded: false), &info) == 0 { return info.st_mode & S_IFMT == S_IFDIR ? .present : .missing }
        return errno == EACCES || errno == EPERM ? .blocked : .missing
    }

    private func folderProblem(_ state: FolderState) -> String {
        let path = (store.vault.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
        return state == .blocked
            ? "Your notes folder can't be opened (\(path)): Dash isn't allowed into it or a folder around it"
            : "Your notes folder isn't there (\(path)). Its notes come in once it's back"
    }

    /// Notes from the database from now on.
    private func finishStart(on database: NotesDatabase, imported: Bool) {
        healthy = ObjectIdentifier(database.sql)
        store.use(.database(database))
        store.purgeDeleted()
        startCopies(afterImport: imported)
        if !imported, defaults.bool(forKey: "notes.imported") { checkFolder(database) }
    }

    /// Looks for notes added or changed in the old folder since the import (hashing them in
    /// the background).
    private func checkFolder(_ database: NotesDatabase) {
        folderChanges = []
        guard FileManager.default.fileExists(atPath: store.vault.path(percentEncoded: false)) else { return }
        let importer = NotesVaultImporter(vault: store.vault, database: database)
        checkingFolder = Task { [weak self] in
            let changes = await Task.detached(priority: .utility) { (try? importer.changedSinceImport()) ?? [] }.value
            self?.folderChanges = changes
        }
    }

    /// Brings in what changed in the old folder since the import (the user asked): new notes,
    /// and changed ones not edited in Dash since; the others are said, not overwritten.
    func bringFolderChanges() {
        guard let database = store.database else { return }
        let importer = NotesVaultImporter(vault: store.vault, database: database)
        let snapshot = importer.snapshot()
        isImporting = true
        importing = Task { [weak self] in
            // A copy of the notes as they are, first: what comes in can be undone.
            if let self, let copies = host as? any DatabaseCopying { await copy(reason: "before-changes", with: copies) }
            let result = await Task.detached(priority: .userInitiated) { Result { try importer.run(snapshot) } }.value
            guard let self else { return }
            isImporting = false
            switch result {
            case .success(let report):
                folderChanges = []
                var said: [String] = []
                if !report.conflicts.isEmpty { said.append("Changed in both places, so Dash kept its own version: " + report.conflicts.joined(separator: ", ") + ".") }
                if !report.deletedInDash.isEmpty { said.append("Changed in the folder after you deleted them in Dash, so not brought back: " + report.deletedInDash.joined(separator: ", ") + ".") }
                if !report.underDeleted.isEmpty { said.append("New in the folder under a note you deleted in Dash, so not brought in: " + report.underDeleted.joined(separator: ", ") + ".") }
                folderMessage = said.isEmpty ? nil : said.joined(separator: " ")
            case .failure(let error):
                folderMessage = error.localizedDescription
            }
            store.reload()
        }
    }

    /// Asks the Notes view to open the note a `dash://note/<id>/…` address names, wherever
    /// it is now; false when it isn't one, or no live note has that id.
    func requestOpen(_ url: URL) -> Bool {
        guard let id = NotesStore.noteID(in: url), store.note(id: id) != nil else { return false }
        openIDRequest = id
        return true
    }

    /// What the old folder holds that isn't in the database: not notes (images, other files,
    /// empty folders), or notes under one deleted in Dash. The folder must not be moved to the
    /// Trash while it has any.
    var notImported: [String] { importLines("import.notImported") }

    /// Notes and folders brought in under another name ("Plan .md → Plan").
    var renamedAtImport: [String] { importLines("import.renamed") }

    private func importLines(_ key: String) -> [String] {
        ((try? store.database?.meta(key)) ?? nil).map { $0.split(separator: "\n").map(String.init) } ?? []
    }

    /// The database is new where notes were expected: the user may bring the old folder in again.
    var canImportFolderAgain: Bool {
        if case .unavailable(let reason) = store.backing { return reason == Self.lostDatabase && database != nil }
        return false
    }

    /// Copies the old notes folder into the database again (the user's choice, from the notice).
    func importFolderAgain() {
        guard let database else { return }
        // Not there, or not reachable: said, and nothing changes (still waiting for a copy or the folder).
        let state = Self.folderState(store.vault)
        guard state == .present else {
            importError = folderProblem(state)
            return
        }
        // The user chose this database for their notes: it's marked theirs with the import, so
        // one that doesn't finish (it fails, Dash quits) leaves it as it was, said at every start.
        if defaults.string(forKey: Self.homeKey) == nil { defaults.set(UUID().uuidString, forKey: Self.homeKey) }
        defaults.removeObject(forKey: "notes.imported")
        importFolderIfNeeded(into: database)
    }

    /// Turned off, or about to start again after a restore: nothing read or written meanwhile.
    /// What's typed in the open note is saved first (or kept as a note of its own).
    func stop() {
        editor.flush()
        copying?.cancel()
        copyLoop?.cancel()
        copyLoop = nil
        store.use(.notStarted)
    }

    func setVault(_ url: URL) {
        defaults.set(url.path(percentEncoded: false), forKey: "notes.vault")
        store.setVault(url)
    }

    func settingsView() -> AnyView { AnyView(NotesSettings(notes: self)) }

    /// Notes by the day they were last changed.
    var activitySeries: [ActivitySeries] {
        [ActivitySeries(id: "edited", title: "Notes edited", unit: "notes", systemImage: "note.text") { [weak self] interval in
            ActivitySeries.countPerDay(self?.store.notes.map(\.modified) ?? [], in: interval)
        }]
    }

    /// The built-in note components (`@Callout`, `@Columns`, `@Widget`…).
    var components: [MarkdownComponentType] { CoreComponents.all }

    // MARK: AI

    enum Action: String, CaseIterable, Identifiable {
        case summarize, continueWriting, actionItems
        var id: String { rawValue }
        var title: String {
            switch self {
            case .summarize: "Summarize"
            case .continueWriting: "Continue Writing"
            case .actionItems: "Extract Action Items"
            }
        }
        var systemImage: String {
            switch self {
            case .summarize: "text.badge.star"
            case .continueWriting: "text.append"
            case .actionItems: "checklist"
            }
        }
    }

    static let assistTask = AITask(
        id: "assist", title: "Writing help",
        summary: "Summarizes, continues and extracts action items from a note.",
        models: [.balanced, .fast, .strong], defaultModel: .balanced, efforts: [.low, .medium, .high], defaultEffort: .low,
        templates: [
            AITemplate(id: Action.summarize.rawValue, title: "Summarize",
                       defaultText: "Summarize this note in 3 to 5 bullet points. Reply with Markdown only.\n\n# {{title}}\n{{text}}",
                       variables: ["title": "Note title", "text": "Note text"], multiline: true),
            AITemplate(id: Action.continueWriting.rawValue, title: "Continue writing",
                       defaultText: "Continue this note in the same voice and format, adding one or two paragraphs. Reply with only the new text.\n\n# {{title}}\n{{text}}",
                       variables: ["title": "Note title", "text": "Note text"], multiline: true),
            AITemplate(id: "selection", title: "Selected text",
                       defaultText: "{{instruction}} Reply with only the replacement text, in Markdown, no preamble.\n\nFrom the note “{{title}}”:\n\n{{selection}}",
                       variables: ["instruction": "What to do (rewrite, translate…)", "title": "Note title", "selection": "The selected text"], multiline: true),
            AITemplate(id: Action.actionItems.rawValue, title: "Action items",
                       defaultText: "List the action items in this note as a Markdown checklist (- [ ] …), with owners when named. Reply with the checklist only.\n\n# {{title}}\n{{text}}",
                       variables: ["title": "Note title", "text": "Note text"], multiline: true),
        ])

    var aiTasks: [AITask] { [Self.assistTask] }

    /// Runs an AI action on a note's text and returns Markdown to insert.
    func run(_ action: Action, title: String, text: String) async throws -> String {
        guard let host else { throw ToolError("Notes isn't running.") }
        let settings = host.aiSettings(.extension(id), tasks: aiTasks)
        let prompt = settings.render(Self.assistTask.id, action.rawValue, ["title": title, "text": text])
        return try await host.dashii.complete(task: Self.assistTask.id, settings: settings,
                                              system: "You help write notes. Reply with Markdown only, no preamble.", prompt: prompt)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs an AI action on selected text and returns the replacement.
    func run(_ action: NoteSelectionAction, selection: String, title: String) async throws -> String {
        guard let host else { throw ToolError("Notes isn't running.") }
        let settings = host.aiSettings(.extension(id), tasks: aiTasks)
        let prompt = settings.render(Self.assistTask.id, "selection", ["instruction": action.instruction, "title": title, "selection": selection])
        return try await host.dashii.complete(task: Self.assistTask.id, settings: settings,
                                              system: "You edit text in notes. Reply with Markdown only, no preamble.", prompt: prompt)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Claude tools

    private struct SearchInput: Decodable { let query: String? }
    private struct TitleInput: Decodable { let title: String }
    private struct CreateInput: Decodable { let title: String; let markdown: String; let folder: String? }
    private struct AppendInput: Decodable { let title: String; let markdown: String }
    private struct RenameInput: Decodable { let title: String; let new_title: String }
    private struct AnswerInput: Decodable { let title: String; let block: String; let markdown: String }
    private struct MoveInput: Decodable { let title: String; let parent: String?; let before: String?; let after: String? }

    /// How to write a Dash note, put into the writing tools' descriptions so Claude uses the
    /// components without being asked (and without an extra notes_components call).
    static func writingGuide(_ components: [MarkdownComponentType]) -> String {
        let examples = components.map { "- \($0.name): \($0.summary) e.g. `\($0.example.replacingOccurrences(of: "\n", with: " "))`" }
        return """
            Write a rich Dash note, not plain Markdown: Markdown plus component directives, used where they help the reader. \
            Typically: @TOC right under the title when the note has 3 or more sections; @Callout(style: tip|note|warning|danger, title: "…") { … } \
            for tips, warnings and gotchas; @Tabs with @Tab(title: …) for alternatives (per OS, per environment); @Columns for side-by-side \
            comparisons; @Toggle for checklists; @Ask(label:, prompt:) for a follow-up the reader may want; [[Other note]] to link notes. \
            @Dashii(ask: …) blocks are requests the user leaves for you in a note; answer them with notes_answer, never by rewriting the note. \
            Code goes in fenced blocks with a language. A directive with a body uses braces on its own lines.
            Components:
            \(examples.joined(separator: "\n"))
            """
    }

    var tools: [DashiiTool] {
        let components = host.map { host in host.extensions.filter { host.isEnabled($0) }.flatMap(\.components) } ?? CoreComponents.all
        let guide = Self.writingGuide(components)
        return [
            DocKind.tool,
            DashiiTool(name: "notes_search", description: "Search the user's notes by title and text; returns titles, folders and dates (newest first).",
                       properties: ["query": JSONSchema.string("Words to look for; empty lists recent notes.")]) { [weak self] input in
                guard let self else { return nil }
                let query = try input.toolInput(SearchInput.self).query ?? ""
                return .array(store.search(query).prefix(30).map { note in
                    ["title": .string(note.title), "folder": .string(note.folder), "modified": .string(note.modified.formatted(.iso8601))]
                })
            },
            DashiiTool(name: "notes_read", description: "Read one note's Markdown by title.",
                       properties: ["title": JSONSchema.string("Note title (file name without .md).")], required: ["title"]) { [weak self] input in
                guard let self else { return nil }
                let title = try input.toolInput(TitleInput.self).title
                guard let note = store.note(titled: title) else { throw ToolError("No note titled “\(title)”. Use notes_search.") }
                return .string(store.read(note))
            },
            DashiiTool(name: "notes_components", description: "List the components notes can use (MDX-like block directives such as @Callout or @Widget) with their parameters and an example each. Call before writing a note with components.") { [weak self] _ in
                guard let host = self?.host else { return [] }
                let all = host.extensions.filter { host.isEnabled($0) }.flatMap(\.components)
                return .array(all.map { component in
                    ["name": .string(component.name), "summary": .string(component.summary),
                     "children": .bool(component.acceptsChildren), "example": .string(component.example),
                     "parameters": .array(component.parameters.map { parameter in
                         ["name": .string(parameter.name), "type": .string(parameter.type), "summary": .string(parameter.summary),
                          "required": .bool(parameter.required), "options": .array(parameter.options.map { .string($0) })]
                     })]
                })
            },
            DashiiTool(name: "notes_create", description: "Create a new note in the user's vault. To change a note that exists, use notes_update instead of creating another.\n\n" + guide,
                       properties: ["title": JSONSchema.string("Title (becomes the file name)."), "markdown": JSONSchema.string("Content."),
                                    "folder": JSONSchema.string("Optional sub-folder, e.g. Meetings.")],
                       required: ["title", "markdown"], requiresApproval: true) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(CreateInput.self)
                if store.note(titled: request.title) != nil {
                    throw ToolError("A note titled “\(request.title)” already exists. Use notes_update to rewrite it, or pick another title.")
                }
                return .string(try store.create(title: request.title, markdown: request.markdown, folder: request.folder).title)
            },
            DashiiTool(name: "notes_update", description: "Replace an existing note's whole content (read it first with notes_read). Use this to rewrite or restructure a note.\n\n" + guide,
                       properties: ["title": JSONSchema.string("Note title."), "markdown": JSONSchema.string("The note's new full content.")],
                       required: ["title", "markdown"], requiresApproval: true) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(AppendInput.self)
                guard let note = store.note(titled: request.title) else { throw ToolError("No note titled “\(request.title)”. Use notes_create.") }
                try store.write(request.markdown.hasSuffix("\n") ? request.markdown : request.markdown + "\n", to: note)
                return .string("updated")
            },
            DashiiTool(name: "notes_answer", description: "Write your answer into a @Dashii block of a note (the user asked you something there). Replaces that block's previous answer; the rest of the note is untouched.\n\n" + guide,
                       properties: ["title": JSONSchema.string("Note title."), "block": JSONSchema.string("The block's id, or its question if it has no id."),
                                    "markdown": JSONSchema.string("The answer.")],
                       required: ["title", "block", "markdown"]) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(AnswerInput.self)
                guard let note = store.note(titled: request.title) else { throw ToolError("No note titled “\(request.title)”.") }
                try store.write(try DashiiBlocks.answering(request.block, with: request.markdown, in: store.read(note)), to: note)
                return .string("answered")
            },
            DashiiTool(name: "notes_delete", description: "Delete a note and its sub-notes. They're kept in Recently Deleted for 30 days (notes still in a folder go to the macOS Trash), so the user can get them back. Use after merging notes, or when asked to remove one.",
                       properties: ["title": JSONSchema.string("Note title.")], required: ["title"], requiresApproval: true) { [weak self] input in
                guard let self else { return nil }
                let title = try input.toolInput(TitleInput.self).title
                guard let note = store.note(titled: title) else { throw ToolError("No note titled “\(title)”.") }
                let children = store.subtreeHeight(note) > 1
                let place = store.database == nil ? "the Trash" : "Recently Deleted"
                try store.delete(note)
                return .string("moved to \(place)" + (children ? " with its sub-notes" : ""))
            },
            DashiiTool(name: "notes_rename", description: "Rename a note (its sub-notes follow). [[Links]] to the old title are not rewritten; mention that to the user.",
                       properties: ["title": JSONSchema.string("Current title."), "new_title": JSONSchema.string("New title.")],
                       required: ["title", "new_title"], requiresApproval: true) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(RenameInput.self)
                guard let note = store.note(titled: request.title) else { throw ToolError("No note titled “\(request.title)”.") }
                return .string(try store.rename(note, to: request.new_title).title)
            },
            DashiiTool(name: "notes_move", description: "Move a note (with its sub-notes) in the sidebar: under another note as a sub-note, to the top level, and/or before or after a sibling. Notes nest at most \(NotesStore.maxDepth) levels.",
                       properties: ["title": JSONSchema.string("The note to move."),
                                    "parent": JSONSchema.string("Note to put it under; \"\" for the top level. Omit to keep its parent."),
                                    "before": JSONSchema.string("Place it just before this sibling."),
                                    "after": JSONSchema.string("Place it just after this sibling.")],
                       required: ["title"], requiresApproval: true) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(MoveInput.self)
                guard var note = store.note(titled: request.title) else { throw ToolError("No note titled “\(request.title)”.") }
                if let parent = request.parent {
                    if parent.isEmpty {
                        note = try store.move(note, toFolder: "", at: Int.max)
                    } else {
                        guard let target = store.note(titled: parent) else { throw ToolError("No note titled “\(parent)”.") }
                        note = try store.move(note, .inside, target)
                    }
                }
                if let sibling = request.before ?? request.after {
                    guard let target = store.note(titled: sibling) else { throw ToolError("No note titled “\(sibling)”.") }
                    note = try store.move(note, request.before != nil ? .before : .after, target)
                }
                return ["title": .string(note.title), "parent": store.parent(of: note).map { .string($0.title) } ?? .null,
                        "position": .number(Double((store.siblingTitles(in: note.folder).firstIndex(of: note.title) ?? 0) + 1))]
            },
            DashiiTool(name: "notes_append", description: "Append to the end of an existing note, using the same note syntax:\n\n" + guide,
                       properties: ["title": JSONSchema.string("Note title."), "markdown": JSONSchema.string("Text to add.")],
                       required: ["title", "markdown"], requiresApproval: true) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(AppendInput.self)
                guard let note = store.note(titled: request.title) else { throw ToolError("No note titled “\(request.title)”.") }
                let text = store.read(note)
                try store.write(text + (text.hasSuffix("\n") || text.isEmpty ? "" : "\n") + "\n" + request.markdown + "\n", to: note)
                return .string("appended")
            },
        ]
    }
}

extension NotesExtension: DatabaseErasing {
    func databaseErased(_ name: String) {
        guard name == "notes" else { return }
        defaults.set(true, forKey: Self.erasedKey)
    }
}

private struct NotesSettings: View {
    let notes: NotesExtension
    @State private var exporting = false
    @State private var templates = false
    @State private var exported: String?
    @State private var showingImport = false

    var body: some View {
        SettingsPage("Notes", "Where notes are kept, and how Dashii helps with them.") {
            SettingsGroup("Storage", footer: inDatabase ? "Notes live in Dash's notes database, copied before every change to its tables. Link notes with [[Title]]."
                          : "Plain Markdown files, so a sync plugin (git) or any editor can use them. Link notes with [[Title]].") {
                if let notice = notes.notice {
                    Text(notice).font(.callout).foregroundStyle(.orange)
                }
                SettingsRow("Stored in", inDatabase ? "Dash's notes database" : (notes.store.vault.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath) {
                    Text("\(notes.store.notes.count) notes").foregroundStyle(.secondary)
                }
                if !inDatabase { vaultRow }
                if inDatabase, !notes.notImported.isEmpty || !notes.renamedAtImport.isEmpty {
                    SettingsRow("From the old folder", "What wasn't brought in, and what came in under another name.") {
                        Button("Show…") { showingImport = true }
                    }
                }
                if inDatabase {
                    SettingsRow("Export as Markdown", exported ?? "Every note as a Markdown file, in folders, as they were in the notes folder.") {
                        Button("Export…") {
                            do { exported = try notes.exportMarkdownWithPanel().map { "Exported \($0.notes) notes." } ?? exported } catch { exported = error.localizedDescription }
                        }
                        .disabled(notes.store.notes.isEmpty)
                    }
                }
                SettingsRow("Export as PDF", "Choose individual notes or export your entire vault.") {
                    Button("Export…") { exporting = true }.disabled(notes.store.notes.isEmpty)
                }
                SettingsRow("Database", notes.databaseError.map { "It couldn't be opened: \($0)" } ?? "Its size and copies, to restore, export or empty it.") {
                    DatabasesButton(item: notes)
                }
            }
            SettingsGroup("Dashii and notes", spark: true) {
                TaskDefaultsRow(owner: notes.id, task: NotesExtension.assistTask)
                SettingsRow("Prompt templates", "Customise summaries, writing suggestions and action items.") {
                    Button("Manage…") { templates = true }
                }
            }
        }
        .sheet(isPresented: $exporting) { NoteExportSheet(store: notes.store, current: nil) }
        .sheet(isPresented: $showingImport) {
            VStack(alignment: .leading, spacing: 12) {
                Text("From the old notes folder").font(.title3.weight(.semibold))
                if !notes.notImported.isEmpty {
                    Text("Not brought in (not notes, or under a note you deleted). They're still only in the folder:").font(.callout)
                    List(notes.notImported, id: \.self) { Text($0).font(.callout.monospaced()) }
                }
                if !notes.renamedAtImport.isEmpty {
                    Text("Brought in under another name:").font(.callout)
                    List(notes.renamedAtImport, id: \.self) { Text($0).font(.callout) }
                }
                HStack { Spacer(); Button("Done") { showingImport = false }.keyboardShortcut(.defaultAction) }
            }
            .padding(20)
            .frame(width: 520, height: 420)
        }
        .sheet(isPresented: $templates) {
            VStack {
                AISettingsView(scope: .extension(notes.id), tasks: notes.aiTasks)
                Button("Done") { templates = false }.keyboardShortcut(.defaultAction).padding()
            }
            .frame(width: 640, height: 580)
        }
    }

    private var inDatabase: Bool { notes.store.database != nil }

    /// The folder of Markdown files, while notes are still kept there.
    private var vaultRow: some View {
        SettingsRow("Vault", "The folder Dash reads and writes notes in.") {
            HStack(spacing: 8) {
                Button("Show in Finder") { NSWorkspace.shared.open(notes.store.vault) }
                Button("Choose Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    panel.prompt = "Use as Vault"
                    if panel.runModal() == .OK, let url = panel.url { notes.setVault(url) }
                }
            }
        }
    }
}
