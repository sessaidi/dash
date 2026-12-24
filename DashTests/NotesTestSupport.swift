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

@_spi(DashHost) import DashKit
import DashKitTesting

/// Copies for tests, made where the test host keeps its databases (`databaseFolder`).
extension TestHost: DatabaseCopying {
    public func copyDatabase(_ name: String, of owner: String, reason: String) async throws {
        guard let folder = databaseFolder, let spec = spec(name, of: owner) else { return }
        _ = try DatabaseFiles(root: folder).backUp(spec, of: owner, reason: reason)
    }

    public func lastDatabaseCopy(_ name: String, of owner: String) async -> Date? {
        guard let folder = databaseFolder, let spec = spec(name, of: owner) else { return nil }
        return DatabaseFiles(root: folder).backups(spec, of: owner).map(\.date).max()
    }

    private func spec(_ name: String, of owner: String) -> DatabaseSpec? {
        extensions.first { $0.id == owner }?.databases.first { $0.name == name }
    }
}
