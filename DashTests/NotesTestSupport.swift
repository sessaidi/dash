import Foundation
import Testing
@testable import Dash

/// What a notes test runs on: the folder of files, or the notes database.
enum NotesBacking: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case files, database

    var testDescription: String { rawValue }
}

extension NotesStore {
    /// A store on a new temporary vault (files), or on an in-memory database whose vault folder
    /// is never made.
    static func forTests(_ backing: NotesBacking, _ name: String = "notes") -> NotesStore {
        let vault = FileManager.default.temporaryDirectory.appending(path: "dash-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        switch backing {
        case .files: return NotesStore(vault: vault)
        case .database: return NotesStore(database: try! NotesDatabase.inMemory(), vault: vault)
        }
    }
}
