import Foundation
import Observation

/// The note open in the Notes view and the text typed in it. Notes keeps it, not the view, so
/// whatever takes the note away (another note, the view closing, Notes turned off, the note
/// deleted elsewhere, its database erased or restored) saves the text first. When it can't go
/// back into its note it becomes a note of its own, said in a banner; when it can't be saved at
/// all it stays on screen with the error. It's never dropped unless the user chooses to.
@MainActor
@Observable
final class NoteEditor {
    let store: NotesStore
    /// The open note, by id: looked up again on every use, so a rename or move (by the user or
    /// Dashii) never leaves the editor saving to where the note was.
    private(set) var selection: NoteID?
    /// The open note's text, and what its note held when last read or written.
    var buffer = NoteBuffer()
    /// The title field.
    var title = ""
    /// The title as last read from the store, to tell a rename made elsewhere from a title
    /// being typed.
    private(set) var knownTitle = ""
    /// The note's version the text builds on: a save against an older one is refused.
    private(set) var openedVersion = 0
    /// The note changed elsewhere while there were edits here: nothing saves until the user picks.
    private(set) var conflict = false
    /// Text kept as a note of its own because its note changed or went meanwhile.
    var kept: Kept?
    var error: String?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    struct Kept: Equatable {
        let note: NoteFile
        /// Its note was gone (deleted, erased), rather than changed.
        let noteWasDeleted: Bool
    }

    init(store: NotesStore) {
        self.store = store
    }

    /// The open note as it is now.
    var note: NoteFile? { selection.flatMap(store.note(id:)) }

    /// The open note is gone and its text couldn't be kept anywhere yet: it's still here.
    var isStranded: Bool { selection != nil && note == nil && buffer.isEdited }

    /// Opens `note`, after saving what was typed in the open one. False when that couldn't be
    /// saved: the open note stays, with its text and the error.
    @discardableResult
    func open(_ note: NoteFile) -> Bool {
        guard flush() else { return false }
        selection = note.id
        buffer.load(store.read(note))
        openedVersion = note.version
        conflict = false
        title = note.title
        knownTitle = note.title
        error = nil
        return true
    }

    /// Closes the open note after saving its text; false (and still open) when that failed.
    @discardableResult
    func close() -> Bool {
        guard flush() else { return false }
        clear()
        return true
    }

    /// The open note was deleted here, on purpose: nothing of it is kept.
    func deleted(_ id: NoteID) {
        guard selection == id else { return }
        saveTask?.cancel()
        clear()
    }

    /// Throws away the text of a note that's gone (the user chose to).
    func discard() {
        saveTask?.cancel()
        clear()
        error = nil
    }

    private func clear() {
        selection = nil
        buffer = NoteBuffer()
        conflict = false
    }

    /// Saves the open note's edits now. When the note changed or went meanwhile they become a
    /// "(my version)" note, and `kept` says so. False when nothing could be written: the text
    /// stays here with the error.
    @discardableResult
    func flush() -> Bool {
        saveTask?.cancel()
        saveTask = nil
        guard let selection, buffer.isEdited else { return true }
        do {
            switch try store.saveEdits(buffer.text, to: selection, title: knownTitle, basedOn: openedVersion) {
            case .saved(let note):
                buffer.didSave(buffer.text)
                openedVersion = note.version
            case .keptAsCopy(let copy):
                let current = store.note(id: selection)
                kept = Kept(note: copy, noteWasDeleted: current == nil)
                if let current {
                    buffer.load(store.read(current))
                    openedVersion = current.version
                } else {
                    clear()
                }
            }
            conflict = false
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// The notes changed (Dashii's notes_update, an answer, a move, a delete, Notes started
    /// again): shows the open note's new title and text unless there are edits not saved yet.
    /// A note gone keeps what was typed as a note of its own first.
    func sync() {
        guard let selection else { return }
        // Not running (turned off, starting, unavailable): nothing to compare with yet.
        switch store.backing {
        case .notStarted, .unavailable: return
        case .files, .database: break
        }
        guard let current = store.note(id: selection) else {
            if flush() { clear() }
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

    /// Saves edits after a pause. Text that came from the note (a reload) isn't an edit and
    /// isn't written back.
    func scheduleSave() {
        saveTask?.cancel()
        guard let id = selection, buffer.isEdited else { return }
        let snapshot = buffer.text
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, selection == id, snapshot != buffer.saved else { return }
            save(snapshot, to: id)
        }
    }

    /// Writes to the note where it is now. A deleted one isn't brought back. The open note is
    /// saved against the version its text builds on, unless the user chose to keep their text.
    func save(_ snapshot: String, to id: NoteID, overwriting: Bool = false) {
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

    /// The conflict banner's "Keep My Text": written over the newer version.
    func keepMyText() {
        guard let selection else { return }
        save(buffer.text, to: selection, overwriting: true)
    }

    /// The conflict banner's "Show the New Version": the edits are dropped for the note as it is now.
    func takeNewVersion() {
        guard let current = note else { return }
        buffer.load(store.read(current))
        openedVersion = current.version
        conflict = false
    }

    /// Renames the open note to the title typed, after saving its text.
    func renameIfNeeded() {
        guard let note, title != note.title else { return }
        guard flush() else {
            title = note.title
            return
        }
        do {
            let renamed = try store.rename(note, to: title)
            title = renamed.title
            knownTitle = renamed.title
        } catch {
            self.error = error.localizedDescription
            title = note.title
        }
    }
}
