import DashKit
import DashKitUI
import SwiftUI

/// Notes: the collection chosen in the sidebar shown as a database (Table or Board, with
/// filters, sorts and groups over the notes' front matter), or the open note with an
/// edit/preview toggle, components, `[[links]]`, backlinks and AI. Right-click works on notes in
/// views and on selected text in the editor. Edits save as you type.
struct NotesView: View {
    let notes: NotesExtension
    @Environment(ExtensionHost.self) private var host
    @Environment(ChatSession.self) private var chat
    /// The open note, by id: looked up again on every use, so a rename or move (by the user or
    /// Dashii) never leaves the editor saving to where the note was.
    @State private var selection: NoteID?
    /// The open note's title as last read from the store, to tell a rename made elsewhere from
    /// a title being typed.
    @State private var knownTitle = ""
    /// The note's version the editor's text builds on: a save against an older one is refused.
    @State private var openedVersion = 0
    /// The note changed elsewhere while there were edits here: nothing saves until the user picks.
    @State private var conflict = false
    /// Edits kept as a note of their own because their note changed meanwhile.
    @State private var kept: NoteFile?
    /// The collection on screen when no note is open.
    @State private var model: NoteCollectionModel?
    /// The document kind being asked for (its topic sheet is open).
    @State private var drafting: DocKind?
    /// The open note's text, and what its file held when last read or written.
    @State private var buffer = NoteBuffer()
    @State private var title = ""
    @State private var preview = false
    @State private var saveTask: Task<Void, Never>?
    @State private var working: String?
    @State private var error: String?
    @State private var exporting = false
    @State private var exportTarget: NoteFile?
    @State private var showingDeleted = false

    private var store: NotesStore { notes.store }

    var body: some View {
        Group {
            if let note = selection.flatMap(store.note(id:)) {
                editor(note)
            } else if let model {
                collectionView(model)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Notes not in their database as they should be: said above them.
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if let kept {
                    HStack(spacing: 10) {
                        Label("The note changed while you typed, so your text was kept as “\(kept.title)”.", systemImage: "doc.on.doc").font(.callout)
                        Spacer()
                        Button("Open It") { self.kept = nil; if let note = store.note(id: kept.id) { open(note) } }
                        Button("OK") { self.kept = nil }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.12))
                }
                if let notice = notes.notice {
                    HStack(spacing: 10) {
                        Label(notice, systemImage: "exclamationmark.triangle").font(.callout)
                        Spacer()
                        if notes.canImportFolderAgain {
                            Button("Bring In the Notes Folder") { notes.importFolderAgain(); model?.reload() }
                        }
                        if !notes.folderChanges.isEmpty, !notes.isImporting {
                            Button("Bring In the Changes") { notes.bringFolderChanges() }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.12))
                }
            }
        }
        .onAppear {
            store.reload()
            loadCollection()
        }
        .onDisappear {
            flush()
            notes.openNote = nil
        }
        // Quitting with edits not saved yet: saved (or kept) first.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in flush() }
        // Another collection picked in the sidebar, or the same one again: back to the collection.
        .onChange(of: notes.selectedCollection) { closeNote(); loadCollection() }
        .onChange(of: notes.collectionRequest) { closeNote(); model?.reload() }
        .onChange(of: store.notes) {
            model?.reload()
            syncOpenNote()
        }
        // Claude asked to show a note.
        // A `dash://note/<id>` link.
        .task(id: notes.openIDRequest) {
            guard let id = notes.openIDRequest else { return }
            notes.openIDRequest = nil
            if let note = store.note(id: id) { open(note) }
        }
        .task(id: notes.openRequest) {
            guard let title = notes.openRequest else { return }
            notes.openRequest = nil
            if let note = store.note(titled: title) { open(note) }
        }
        .onChange(of: preview, initial: true) { notes.openNoteEditing = !preview }
        .sheet(isPresented: $exporting) { NoteExportSheet(store: store, current: exportTarget) }
        // Errors from the collection's menus (an export, a new note): the editor shows its own.
        .alert("Notes", isPresented: Binding(get: { selection == nil && error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .sheet(isPresented: $showingDeleted) { RecentlyDeletedSheet(store: store) { open($0) } }
        .sheet(item: $drafting) { kind in
            DocRequestSheet(kind: kind) { topic in
                drafting = nil
                host.askDashii(kind.prompt(topic: topic))
            } cancel: { drafting = nil }
        }
    }

    private var currentCollection: NoteCollection {
        store.collections.first { $0.id == notes.selectedCollection } ?? .all
    }

    private func loadCollection() {
        let collection = currentCollection
        if model?.collection != collection { model = NoteCollectionModel(store: store, collection: collection) } else { model?.reload() }
    }

    private func closeNote() {
        flush()
        selection = nil
        notes.openNote = nil
    }

    /// The vault changed (Dashii's notes_update, notes_append, an answer, a move): show the open
    /// note's new title and text, unless there are edits not saved yet.
    private func syncOpenNote() {
        guard let selection else { return }
        guard let current = store.note(id: selection) else {
            // Trashed: nothing left to show or save.
            saveTask?.cancel()
            self.selection = nil
            notes.openNote = nil
            buffer = NoteBuffer()
            return
        }
        if current.title != knownTitle {
            knownTitle = current.title
            title = current.title
        }
        buffer.diskChanged(store.read(current))
        // Nothing typed since: the editor has this version now. With edits, it keeps the one
        // they were made on, so their save is checked against it.
        if !buffer.isEdited { openedVersion = current.version }
    }

    private func exportPDF(_ note: NoteFile?) {
        flush()
        exportTarget = note
        exporting = true
    }

    // MARK: Collection

    private func collectionView(_ model: NoteCollectionModel) -> some View {
        NotesCollectionView(model: model, open: open, askDashii: {
            host.askDashii("Look at my notes in “\(model.collection.name)” (notes_search, notes_read): what's open, what's stale, and what should I do next?")
        }, rowMenu: { note in noteMenu(note) }, newMenu: {
            Button("New Note", systemImage: "square.and.pencil") { newNote() }
            if !store.collections.dropFirst().isEmpty {
                Menu("New Note In", systemImage: "folder") {
                    ForEach(store.collections.dropFirst()) { collection in
                        Button(collection.name) { attempt { open(try store.create(title: "Untitled", markdown: "", folder: collection.folder)); preview = false } }
                    }
                }
            }
            Divider()
            ForEach(DocKind.allCases) { kind in
                Button("Write a \(kind.title)…", systemImage: kind.systemImage) { drafting = kind }
            }
        }, moreMenu: {
            Button("Export All as PDF…", systemImage: "doc.richtext") { exportPDF(nil) }
            if store.database == nil {
                Button("Show Vault in Finder", systemImage: "folder") { NSWorkspace.shared.open(store.vault) }
            } else {
                Button("Export All as Markdown…", systemImage: "square.and.arrow.up") { attempt { try notes.exportMarkdownWithPanel() } }
                Button("Recently Deleted…", systemImage: "trash") { showingDeleted = true }
            }
        })
    }

    @ViewBuilder
    private func noteMenu(_ note: NoteFile) -> some View {
        Button("New Sub-note", systemImage: "plus.rectangle.on.rectangle") { newSubNote(of: note) }
            .disabled(!store.canHaveChildren(note))
        Button("Duplicate", systemImage: "plus.square.on.square") { attempt { open(try store.duplicate(note)) } }
        Menu("Move", systemImage: "arrow.up.and.down.and.arrow.left.and.right") {
            let siblings = store.siblingTitles(in: note.folder)
            let index = siblings.firstIndex(of: note.title) ?? 0
            Button("Move Up", systemImage: "arrow.up") { attempt { open(try store.move(note, toFolder: note.folder, at: index - 1)) } }
                .disabled(index == 0)
            Button("Move Down", systemImage: "arrow.down") { attempt { open(try store.move(note, toFolder: note.folder, at: index + 1)) } }
                .disabled(index >= siblings.count - 1)
            if let parent = store.parent(of: note) {
                Button("Move Out of “\(parent.title)”", systemImage: "arrow.up.left") { attempt { open(try store.move(note, .after, parent)) } }
            } else if !note.folder.isEmpty {
                Button("Move to Top Level", systemImage: "arrow.up.left") { attempt { open(try store.move(note, toFolder: "", at: Int.max)) } }
            }
            let targets = store.notes.filter { $0.folder == note.folder && $0 != note && store.canHaveChildren($0) }
            if !targets.isEmpty {
                Menu("Make Sub-page of") {
                    ForEach(store.arranged(targets, in: note.folder) { $0.title }) { target in
                        Button(target.title) { attempt { open(try store.move(note, .inside, target)) } }
                    }
                }
            }
            Divider()
            Button("Sort This Level A–Z") { store.resetOrder(of: note.folder) }
        }
        Button("Copy Link", systemImage: "link") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("[[\(note.title)]]", forType: .string)
        }
        Divider()
        Menu("AI", systemImage: "sparkles") {
            ForEach(NotesExtension.Action.allCases) { action in
                Button(action.title, systemImage: action.systemImage) { open(note); run(action, on: note) }
            }
            Button("Ask \(host.persona.name) About It") { askAbout(note) }
        }
        Button("Export as PDF…", systemImage: "doc.richtext") { open(note); exportPDF(note) }
        Divider()
        if store.database == nil {
            Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([note.url]) }
            Button("Move to Trash", systemImage: "trash", role: .destructive) { delete(note) }
        } else {
            Button("Delete", systemImage: "trash", role: .destructive) { delete(note) }
        }
    }

    // MARK: Editor

    private func editor(_ note: NoteFile) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Button { closeNote(); model?.reload() } label: { Label("Notes", systemImage: "chevron.left") }
                            .buttonStyle(.link)
                            .help("Back to \(currentCollection.name)")
                        if !note.folder.isEmpty {
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            Text(note.folder.replacingOccurrences(of: "/", with: " › ")).foregroundStyle(.secondary)
                        }
                        if let parent = store.parent(of: note) {
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            Button(parent.title) { open(parent) }.buttonStyle(.link)
                        }
                    }
                    .font(.caption)
                    // Wraps instead of being cut off when the toolbar leaves little room; Return renames.
                    TextField("Title", text: $title, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.title2.bold())
                        .lineLimit(1...3)
                        .onChange(of: title) {
                            if title.contains("\n") {
                                title = title.replacingOccurrences(of: "\n", with: "")
                                renameIfNeeded(note)
                            }
                        }
                        .onSubmit { renameIfNeeded(note) }
                }
                Spacer()
                if let working { ProgressView().controlSize(.small).help("\(working)…") }
                Menu {
                    ForEach(inserts, id: \.name) { component in
                        Button(component.name) {
                            preview = false
                            let text = buffer.text
                            buffer.text += (text.isEmpty || text.hasSuffix("\n\n") ? "" : text.hasSuffix("\n") ? "\n" : "\n\n") + component.example + "\n"
                            scheduleSave(note.id)
                        }
                    }
                } label: {
                    Label("Insert", systemImage: "plus.square.on.square")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Insert a component (also in the editor's right-click menu)")
                Menu {
                    ForEach(NotesExtension.Action.allCases) { action in
                        Button(action.title, systemImage: action.systemImage) { run(action, on: note) }
                    }
                    Divider()
                    Button("New Sub-note", systemImage: "plus.rectangle.on.rectangle") { newSubNote(of: note) }
                        .disabled(!store.canHaveChildren(note))
                    Button("Ask \(host.persona.name) About This Note", systemImage: "bubble.left.and.text.bubble.right") { askAbout(note) }
                } label: {
                    Label("AI", systemImage: "sparkles")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(working != nil)
                Button("Export PDF", systemImage: "doc.richtext") { exportPDF(note) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Export as PDF")
                Picker("Mode", selection: $preview) {
                    Image(systemName: "pencil").tag(false).help("Edit")
                    Image(systemName: "eye").tag(true).help("Preview")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 20)
            }
            if conflict {
                HStack(spacing: 10) {
                    Label("This note changed elsewhere while you typed. Your text is still here, not saved.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                    Spacer()
                    Button("Show the New Version") { takeNewVersion(note) }
                    Button("Keep My Text") { save(buffer.text, to: note.id, overwriting: true) }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(.orange.opacity(0.12))
            }
            Divider()
            if preview {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            // Markdown plus components; task boxes and interactive components edit the note.
                            NoteRenderer(source: buffer.text, noteTitle: note.title) { updated in
                                buffer.text = updated
                                save(updated, to: note.id)
                            }
                            backlinks(note)
                        }
                        .padding(.horizontal, 32)
                        .padding(.vertical, 20)
                        // A readable column, centred in whatever width the window gives.
                        .frame(maxWidth: 880, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .environment(\.openURL, OpenURLAction { url in
                        switch url.scheme {
                        case "dash-note":
                            openLink(url.host(percentEncoded: false) ?? url.absoluteString.replacingOccurrences(of: "dash-note://", with: "").removingPercentEncoding ?? "")
                            return .handled
                        case "dash-heading":
                            withAnimation { proxy.scrollTo(url.host(percentEncoded: false) ?? "", anchor: .top) }
                            return .handled
                        default:
                            return .systemAction
                        }
                    })
                }
            } else {
                NoteTextEditor(text: $buffer.text, inserts: inserts) { action, selected in
                    await apply(action, to: selected, in: note)
                }
                // A fresh editor (and undo history) per note: undoing into another note's text corrupts it.
                .id(note.id)
                .onChange(of: buffer.text) { scheduleSave(note.id) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Components to insert: Dash's and the installed plugins' (not the ones only used inside others).
    private var inserts: [(name: String, example: String)] {
        host.extensions.filter { host.isEnabled($0) }.flatMap(\.components)
            .filter { !["Column", "Tab"].contains($0.name) }
            .map { ($0.name, $0.example) }
    }

    @ViewBuilder
    private func backlinks(_ note: NoteFile) -> some View {
        let links = store.backlinks(to: note)
        let children = store.children(of: note)
        if !links.isEmpty || !children.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                if !children.isEmpty {
                    Text("Sub-notes").font(.caption.bold()).foregroundStyle(.secondary)
                    ForEach(children) { child in Button(child.title) { open(child) }.buttonStyle(.link) }
                }
                if !links.isEmpty {
                    Text("Linked from").font(.caption.bold()).foregroundStyle(.secondary)
                    ForEach(links) { link in Button(link.title) { open(link) }.buttonStyle(.link) }
                }
            }
        }
    }

    // MARK: Actions

    private func open(_ note: NoteFile) {
        flush()
        selection = note.id
        notes.openNote = note.id
        buffer.load(store.read(note))
        openedVersion = note.version
        conflict = false
        title = note.title
        knownTitle = note.title
        error = nil
    }

    /// Runs a change to the notes, saving the open note's edits first (a move takes the file as it is on disk).
    private func attempt(_ work: () throws -> Void) {
        flush()
        do { try work() } catch { self.error = error.localizedDescription }
    }

    private func newNote() {
        attempt {
            open(try store.create(title: "Untitled", markdown: ""))
            preview = false
        }
    }

    private func newSubNote(of parent: NoteFile) {
        attempt {
            open(try store.createChild(of: parent))
            preview = false
        }
    }

    private func delete(_ note: NoteFile) {
        attempt {
            try store.delete(note)
            if selection == note.id { selection = nil; buffer = NoteBuffer(); notes.openNote = nil }
        }
    }

    private func renameIfNeeded(_ note: NoteFile) {
        guard title != note.title else { return }
        do {
            flush()
            let renamed = try store.rename(note, to: title)
            title = renamed.title
            knownTitle = renamed.title
        } catch {
            self.error = error.localizedDescription
            title = note.title
        }
    }

    /// `[[Title]]` in preview: open it, or create it when it doesn't exist yet.
    private func openLink(_ target: String) {
        let target = target.trimmingCharacters(in: .whitespaces)
        if let note = store.note(titled: target) {
            open(note)
        } else {
            attempt {
                open(try store.create(title: target, markdown: ""))
                preview = false
            }
        }
    }

    /// Saves edits after a pause. Text that came from the file (a reload) isn't an edit and isn't written back.
    private func scheduleSave(_ id: NoteID) {
        saveTask?.cancel()
        guard buffer.isEdited else { return }
        let snapshot = buffer.text
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, selection == id, snapshot != buffer.saved else { return }
            save(snapshot, to: id)
        }
    }

    /// Saves the open note's edits before leaving it (or before a change to the notes). They
    /// are never dropped: when the note changed meanwhile they become a "(my version)" note
    /// beside it, and the banner says so.
    private func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard let selection, buffer.isEdited else { return }
        do {
            switch try store.saveEdits(buffer.text, to: selection, title: knownTitle, basedOn: openedVersion) {
            case .saved(let note):
                buffer.didSave(buffer.text)
                openedVersion = note.version
            case .keptAsCopy(let copy):
                kept = copy
                if let current = store.note(id: selection) {
                    buffer.load(store.read(current))
                    openedVersion = current.version
                }
            }
            conflict = false
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Writes to the note where it is now. A trashed one isn't brought back. The open note is
    /// saved against the version its text builds on, unless the user chose to keep their text.
    private func save(_ snapshot: String, to id: NoteID, overwriting: Bool = false) {
        guard let note = store.note(id: id) else { return }
        let isOpen = selection == id
        guard !(isOpen && conflict && !overwriting) else { return }
        do {
            try store.write(snapshot, to: note, expectedVersion: isOpen && !overwriting && store.database != nil ? openedVersion : nil)
            if isOpen {
                buffer.didSave(snapshot)
                openedVersion = store.note(id: id)?.version ?? openedVersion
                conflict = false
                error = nil
            }
        } catch NotesDatabase.Failure.versionConflict {
            if isOpen { conflict = true }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Drops the edits for the note as it is now.
    private func takeNewVersion(_ note: NoteFile) {
        guard let current = store.note(id: note.id) else { return }
        buffer.load(store.read(current))
        openedVersion = current.version
        conflict = false
    }

    /// The editor's right-click actions on selected text.
    private func apply(_ action: NoteSelectionAction, to selected: String, in note: NoteFile) async -> String? {
        if let formatted = action.format(selected) { return formatted }
        switch action {
        case .explain:
            ask("In my note “\(note.title)”, explain this:\n\n\(selected)")
            return nil
        case .extractSubNote:
            let firstLine = selected.split(separator: "\n").first.map(String.init) ?? "Untitled"
            let childTitle = String(firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "#*-> ")).prefix(60))
            do {
                let child = try store.createChild(of: note, title: childTitle.isEmpty ? "Untitled" : childTitle, markdown: selected)
                return "[[\(child.title)]]"
            } catch {
                self.error = error.localizedDescription
                return nil
            }
        default:
            working = action.title
            defer { working = nil }
            do {
                return try await notes.run(action, selection: selected, title: note.title)
            } catch {
                self.error = error.localizedDescription
                return nil
            }
        }
    }

    private func run(_ action: NotesExtension.Action, on note: NoteFile) {
        working = action.title
        error = nil
        let current = buffer.text
        Task {
            defer { working = nil }
            do {
                let result = try await notes.run(action, title: note.title, text: current)
                // Trashed meanwhile: writing would bring it back. A rename or move is followed.
                guard let current = store.note(id: note.id) else {
                    self.error = "“\(note.title)” was deleted while \(action.title.lowercased()) ran; the result wasn't saved."
                    return
                }
                // The user may have opened another note meanwhile: build on this note's own text.
                let base = selection == note.id ? buffer.text : store.read(current)
                let updated: String
                switch action {
                case .summarize: updated = "> [!summary]\n" + result.split(separator: "\n").map { "> \($0)" }.joined(separator: "\n") + "\n\n" + base
                case .continueWriting: updated = base + (base.hasSuffix("\n") ? "\n" : "\n\n") + result + "\n"
                case .actionItems: updated = base + (base.hasSuffix("\n") ? "\n" : "\n\n") + "## Action items\n" + result + "\n"
                }
                if selection == note.id { buffer.text = updated }
                save(updated, to: note.id)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func askAbout(_ note: NoteFile) {
        flush()
        ask("Read my note “\(note.title)” (notes_read) and tell me what stands out, what's missing, and what I should do next.")
    }

    /// Sends a request to Dashii. While it's answering, a send would be dropped: the request waits
    /// in the composer instead, as Filter with Dashii does.
    private func ask(_ prompt: String) {
        chat.isPanelVisible = true
        if chat.isRunning || chat.isSummarizing { chat.pendingDraft = prompt } else { chat.send(prompt) }
    }
}

/// The open note's text and what its file held when last read or written, so edits (what
/// differs) are told apart from a newer version on disk.
struct NoteBuffer: Equatable {
    var text = ""
    private(set) var saved = ""

    /// There are changes the file doesn't have yet.
    var isEdited: Bool { text != saved }

    mutating func load(_ disk: String) {
        text = disk
        saved = disk
    }

    mutating func didSave(_ snapshot: String) { saved = snapshot }

    /// The file has `disk` now: show it, unless there are edits not saved yet (they win, as before).
    /// Returns whether the text changed.
    @discardableResult
    mutating func diskChanged(_ disk: String) -> Bool {
        guard disk != saved, !isEdited else { return false }
        load(disk)
        return true
    }
}

/// Asks what a generated document should be about, then hands it to Dashii.
private struct DocRequestSheet: View {
    let kind: DocKind
    let start: (String) -> Void
    let cancel: () -> Void
    @State private var topic = ""
    @Environment(ExtensionHost.self) private var host

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("New \(kind.title)", systemImage: kind.systemImage).font(.title3.weight(.semibold))
            Text("\(host.persona.name) gathers the facts from the knowledge graph, what it learned, your activity and the connected integrations, then writes the note.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField(kind.topicPrompt, text: $topic, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .onSubmit { if canStart { start(topic) } }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("Write It", systemImage: "sparkles") { start(topic) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canStart)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    /// Meeting and daily notes default to the latest; the others need a topic.
    private var canStart: Bool { [.meetingNotes, .dailyNote].contains(kind) || !topic.trimmingCharacters(in: .whitespaces).isEmpty }
}

/// Notes deleted in the last 30 days, each with Restore. A note comes back with its sub-notes,
/// under its parent when that's still there.
private struct RecentlyDeletedSheet: View {
    let store: NotesStore
    let open: (NoteFile) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Recently Deleted").font(.title3.weight(.semibold))
                Text("Deleted notes are kept for \(NotesStore.deletedDays) days, then removed for good.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(16)
            Divider()
            let deleted = store.recentlyDeleted()
            if deleted.isEmpty {
                ContentUnavailableView("Nothing deleted", systemImage: "trash")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(deleted) { note in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(note.title)
                            Text((note.folder.isEmpty ? "" : note.folder.replacingOccurrences(of: "/", with: " › ") + " · ")
                                 + "deleted \(note.deleted.formatted(.relative(presentation: .named)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Restore") {
                            do {
                                if let restored = try store.restore(note.id) { dismiss(); open(restored) }
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 16) }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 480, height: 420)
    }
}
