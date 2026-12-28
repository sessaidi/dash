@_spi(DashHost) import DashKit
import DashKitTesting
import Foundation
import Testing
@testable import Dash

/// Notes owns its database: declared to Dash, opened at start (again after a restore), and a
/// file that can't be opened is said plainly instead of starting empty.
@MainActor
struct NotesStorageTests {
    private func notes(vault: URL? = nil, defaults: UserDefaults = UserDefaults(suiteName: "notes-storage-\(UUID())")!) -> NotesExtension {
        NotesExtension(defaults: defaults,
                       vault: vault ?? FileManager.default.temporaryDirectory.appending(path: "dash-notes-storage-\(UUID().uuidString)", directoryHint: .isDirectory))
    }

    @Test func notesDeclaresOneOwnedDatabaseItSharesWithNoOne() async throws {
        let notes = notes()
        let spec = try #require(notes.databases.first)
        #expect(notes.databases.count == 1)
        #expect(spec.name == "notes" && spec.kind == .owned && spec.exports.isEmpty && !spec.summary.isEmpty)
        #expect(spec.version == NotesDatabase.schemaVersion)
    }

    @Test func itOpensAtStartAndTheSameOneWhenStartedAgain() async throws {
        let notes = notes()
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        let database = try #require(notes.database)
        #expect(try database.sql.version == NotesDatabase.schemaVersion && notes.databaseError == nil)
        try database.insert(title: "Kept")
        // After a restore or an erase, Dash stops and starts Notes on the same database.
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.database?.sql === database.sql)
        #expect(try notes.database?.children(of: nil).map(\.title) == ["Kept"])
    }

    @Test func aDatabaseThatCantBeOpenedIsSaidAndNothingElseStarts() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-damaged-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let before = try NotesVaultImporterTests.snapshot(vault)
        let notes = notes(vault: vault)
        let spec = try #require(notes.databases.first)
        let file = DatabaseFiles(root: folder).url(spec, of: notes.id)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(String(repeating: "damaged ", count: 200).utf8).write(to: file)
        let host = try TestHost([notes])
        host.databaseFolder = folder
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.database == nil)
        #expect(notes.databaseError?.contains("damaged") == true)
        // No empty notes, no import from the folder, nothing written anywhere.
        #expect(notes.store.notes.isEmpty)
        #expect(notes.notice?.hasPrefix("Notes couldn't open their database:") == true)
        #expect(notes.notice?.contains("Settings") == true)
        #expect(throws: (any Error).self) { try notes.store.create(title: "Lost") }
        #expect(try NotesVaultImporterTests.snapshot(vault) == before)
    }

    // MARK: The import

    @Test func theFolderIsImportedAtTheFirstStartOnly() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let before = try NotesVaultImporterTests.snapshot(vault)
        let defaults = UserDefaults(suiteName: "notes-import-\(UUID())")!
        let notes = notes(vault: vault, defaults: defaults)
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.database != nil && notes.importError == nil && notes.notice == nil)
        #expect(notes.store.notes.count == 9)
        #expect(notes.store.tree.map(\.title) == ["Roadmap", "Meetings", "Inbox", "Guides"])
        #expect(try NotesVaultImporterTests.snapshot(vault) == before)

        // Started again (after a restore): what's in the database stays as it is.
        let inbox = try #require(notes.store.note(titled: "Inbox"))
        try notes.store.delete(inbox)
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.notes.count == 8 && notes.store.note(id: inbox.id) == nil)

        // Emptied on purpose (an erase from Settings): not filled again from the old folder.
        try #require(notes.database).sql.run("DELETE FROM nodes")
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.database != nil && notes.store.notes.isEmpty && notes.notice == nil)
    }

    @Test func withoutAFolderNotesStartInTheDatabaseAndLookAgainNextTime() async throws {
        let defaults = UserDefaults(suiteName: "notes-no-folder-\(UUID())")!
        let notes = notes(defaults: defaults)
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.database != nil && notes.importError == nil && notes.notice == nil)
        try notes.store.create(title: "First")
        #expect(try notes.database?.children(of: nil).map(\.title) == ["First"])
        #expect(!FileManager.default.fileExists(atPath: notes.store.vault.path(percentEncoded: false)))
        // Nothing was imported, so a folder that shows up later still is.
        #expect(!defaults.bool(forKey: "notes.imported"))
        try FileManager.default.createDirectory(at: notes.store.vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: notes.store.vault) }
        try "Late.\n".write(to: notes.store.vault.appending(path: "Late.md"), atomically: true, encoding: .utf8)
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.note(titled: "Late") != nil && notes.store.note(titled: "First") != nil)
        #expect(defaults.bool(forKey: "notes.imported"))
    }

    @Test func aChosenFolderThatIsMissingIsSaidAndTriedAgain() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "dash-ejected-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: vault) }
        let defaults = UserDefaults(suiteName: "notes-ejected-\(UUID())")!
        defaults.set(vault.path(percentEncoded: false), forKey: "notes.vault")
        let notes = NotesExtension(defaults: defaults)
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.notice?.contains("isn't there") == true && !defaults.bool(forKey: "notes.imported"))
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try "Back.\n".write(to: vault.appending(path: "Back.md"), atomically: true, encoding: .utf8)
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.notice == nil && notes.store.note(titled: "Back") != nil && defaults.bool(forKey: "notes.imported"))
    }

    // MARK: A damaged or lost database

    @Test func aDatabaseThatCantBeReadIsNeverShownAsEmpty() async throws {
        let notes = notes()
        notes.start(host: try TestHost([notes]))
        await notes.importing?.value
        try notes.store.create(title: "Plan", markdown: "---\nstatus: Open\n---\nBody\n")
        let sql = try #require(notes.database).sql
        try sql.execute("ALTER TABLE nodes RENAME TO nodes_lost")
        notes.store.reload()
        #expect(notes.store.notes.isEmpty && notes.store.database == nil)
        #expect(notes.notice?.contains("couldn't be read") == true)
        #expect(throws: (any Error).self) { try notes.store.create(title: "Lost") }
        // Mended: read again.
        try sql.execute("ALTER TABLE nodes_lost RENAME TO nodes")
        notes.stop()
        notes.start(host: try TestHost([notes]))
        await notes.importing?.value
    }

    /// A launch of Notes over the database files in `folder`, with `defaults` (as Dash keeps them).
    private func launch(_ vault: URL?, _ defaults: UserDefaults, folder: URL) async throws -> (NotesExtension, TestHost) {
        let notes = notes(vault: vault, defaults: defaults)
        let host = try TestHost([notes])
        host.databaseFolder = folder
        notes.start(host: host)
        await notes.importing?.value
        await notes.copying?.value
        await notes.checkingFolder?.value
        return (notes, host)
    }

    @Test func aLostDatabaseStaysUnavailableAtEveryLaunchAndIsNeverCopied() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-lost-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let defaults = UserDefaults(suiteName: "notes-lost-db-\(UUID())")!
        let (first, _) = try await launch(vault, defaults, folder: folder)
        #expect(first.store.notes.count == 9)
        let spec = try #require(first.databases.first)
        let files = DatabaseFiles(root: folder)
        let copies = files.backups(spec, of: first.id).count
        // The file goes (moved away, a disk restored without it).
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: files.url(spec, of: first.id).path + suffix) }

        for _ in 0..<2 {
            let (notes, host) = try await launch(vault, defaults, folder: folder)
            #expect(notes.store.notes.isEmpty && notes.store.database == nil)
            #expect(notes.notice?.contains("Restore a copy") == true && notes.canImportFolderAgain)
            #expect(throws: (any Error).self) { try notes.store.create(title: "Lost") }
            // Turned off and on again: still not taken for empty notes.
            notes.stop()
            notes.start(host: host)
            await notes.importing?.value
            #expect(notes.store.database == nil && notes.canImportFolderAgain)
            await notes.copyIfDue(now: .now.addingTimeInterval(3 * 86_400))
            #expect(files.backups(spec, of: notes.id).count == copies)
        }

        // An empty file in its place: the same.
        try Data().write(to: files.url(spec, of: first.id))
        let (empty, _) = try await launch(vault, defaults, folder: folder)
        #expect(empty.store.database == nil && empty.canImportFolderAgain)

        // The user chooses to bring the old folder in again: notes live there from now on.
        empty.importFolderAgain()
        await empty.importing?.value
        #expect(empty.store.notes.count == 9 && empty.notice == nil)
        let (again, _) = try await launch(vault, defaults, folder: folder)
        #expect(again.store.notes.count == 9 && again.notice == nil)
    }

    @Test func bringingTheFolderInAgainMarksTheDatabaseOnlyOnceItsIn() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-again-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let defaults = UserDefaults(suiteName: "notes-again-\(UUID())")!
        let (first, _) = try await launch(vault, defaults, folder: folder)
        let spec = try #require(first.databases.first)
        let files = DatabaseFiles(root: folder)
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: files.url(spec, of: first.id).path + suffix) }
        let (lost, _) = try await launch(vault, defaults, folder: folder)
        #expect(lost.canImportFolderAgain)
        // "Bring In the Notes Folder", and the import doesn't finish (it fails here; Dash could
        // as well have quit or crashed): the database isn't the notes' yet.
        try Data([0xFF, 0xFE]).write(to: vault.appending(path: "Binary.md"))
        lost.importFolderAgain()
        await lost.importing?.value
        #expect(try lost.database?.meta(NotesExtension.homeKey) == nil)
        // The folder gone by the next launch: still said, never shown as empty notes.
        try FileManager.default.removeItem(at: vault)
        let (next, _) = try await launch(vault, defaults, folder: folder)
        #expect(next.store.database == nil && next.canImportFolderAgain)
    }

    @Test func aDatabaseWithNotesButNoHomeMarkIsStillTheNotes() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-unmarked-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let defaults = UserDefaults(suiteName: "notes-unmarked-\(UUID())")!
        let (first, _) = try await launch(vault, defaults, folder: folder)
        #expect(first.store.notes.count == 9)
        // Imported by an earlier build, before the mark existed: neither side has it.
        try first.database?.sql.run("DELETE FROM meta WHERE key = ?", NotesExtension.homeKey)
        defaults.removeObject(forKey: NotesExtension.homeKey)
        let (upgraded, _) = try await launch(vault, defaults, folder: folder)
        #expect(upgraded.store.notes.count == 9 && upgraded.notice == nil)
        #expect(try upgraded.database?.meta(NotesExtension.homeKey) == defaults.string(forKey: NotesExtension.homeKey))
        // A copy made before the mark existed, restored: the preferences have it, the copy doesn't.
        try upgraded.database?.sql.run("DELETE FROM meta WHERE key = ?", NotesExtension.homeKey)
        let (restored, _) = try await launch(vault, defaults, folder: folder)
        #expect(restored.store.notes.count == 9 && restored.notice == nil)

        // Notes made in Dash, never imported: the same.
        let made = UserDefaults(suiteName: "notes-unmarked-made-\(UUID())")!
        let other = folder.appending(path: "made", directoryHint: .isDirectory)
        let (fresh, _) = try await launch(nil, made, folder: other)
        try fresh.store.create(title: "Made in Dash")
        try fresh.database?.sql.run("DELETE FROM meta WHERE key = ?", NotesExtension.homeKey)
        made.set(true, forKey: "notes.imported")
        let (again, _) = try await launch(nil, made, folder: other)
        #expect(again.store.notes.map(\.title) == ["Made in Dash"] && again.notice == nil)
    }

    @Test func anEraseFromSettingsStaysEmptyAtTheNextLaunches() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-erase-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let defaults = UserDefaults(suiteName: "notes-erase-\(UUID())")!
        let (notes, host) = try await launch(vault, defaults, folder: folder)
        #expect(notes.store.notes.count == 9)
        // As Settings › Erase does: the file emptied in place, then Notes stopped and started.
        let spec = try #require(notes.databases.first)
        try await DatabaseFiles(root: folder).erase(spec, of: notes.id, current: try host.database("notes", of: notes)) { _ in }
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.database != nil && notes.store.notes.isEmpty && notes.notice == nil)
        let (next, _) = try await launch(vault, defaults, folder: folder)
        #expect(next.store.database != nil && next.store.notes.isEmpty && next.notice == nil)
    }

    @Test func anEraseWhileNotesIsOffStaysEmptyWhenItsTurnedOn() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-erase-off-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let defaults = UserDefaults(suiteName: "notes-erase-off-\(UUID())")!
        let (first, _) = try await launch(vault, defaults, folder: folder)
        #expect(first.store.notes.count == 9)
        // A later launch with Notes turned off (never started, its database not open): Settings › Erase.
        let off = notes(vault: vault, defaults: defaults)
        try await DatabaseCenter(files: DatabaseFiles(root: folder)).erase(try #require(off.databases.first), of: off)
        // Turned on: empty, as the user chose, at this launch and the next.
        for _ in 0..<2 {
            let (on, _) = try await launch(vault, defaults, folder: folder)
            #expect(on.store.database != nil && on.store.notes.isEmpty && on.notice == nil)
        }
    }

    @Test func anImportThatFailsLeavesNotesInTheFolderUntilNextTime() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        try Data([0xFF, 0xFE, 0x00, 0xC3]).write(to: vault.appending(path: "Binary.md"))
        let defaults = UserDefaults(suiteName: "notes-import-\(UUID())")!
        let notes = notes(vault: vault, defaults: defaults)
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.database == nil && notes.store.notes.count == 10)
        #expect(notes.importError?.contains("Binary.md") == true)
        #expect(notes.notice?.contains("still in their folder") == true && notes.notice?.contains("Binary.md") == true)
        #expect(try notes.database?.allRecords().isEmpty == true)

        // Fixed by the next start: imported then.
        try FileManager.default.removeItem(at: vault.appending(path: "Binary.md"))
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.database != nil && notes.importError == nil && notes.store.notes.count == 9)
    }

    @Test func notesExtensionsWriteHaveADashAddress() async throws {
        let notes = notes()
        let host = try ExtensionHost(settings: AppSettings(defaults: UserDefaults(suiteName: "notes-address-\(UUID())")!),
                                     extensions: ExtensionHost.builtInExtensions().filter { !($0 is NotesExtension) } + [notes], inMemory: true)
        notes.start(host: host)
        await notes.importing?.value
        let url = try host.createNote(title: "Weekly report", markdown: "# Report\n", folder: "Reports")
        let note = try #require(notes.store.note(titled: "Weekly report"))
        #expect(url == NotesStore.url(of: note.id, title: "Weekly report") && url.scheme == "dash")
        #expect(url.lastPathComponent == "Weekly report.md")
        // Made again: the same note, rewritten.
        #expect(try host.createNote(title: "Weekly report", markdown: "# Report, again\n", folder: "Reports") == url)
        #expect(notes.store.read(note) == "# Report, again\n")
    }

    @Test func startingPurgesWhatWasDeletedMoreThanThirtyDaysAgo() async throws {
        let notes = notes()
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        let database = try #require(notes.database)
        let old = try database.insert(title: "Old")
        let recent = try database.insert(title: "Recent")
        try database.softDelete(old.id, at: .now.addingTimeInterval(-31 * 86_400))
        try database.softDelete(recent.id, at: .now.addingTimeInterval(-29 * 86_400))
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(try database.record(old.id) == nil && database.record(recent.id) != nil)
    }

    // MARK: Copies

    @Test func aCopyIsMadeRightAfterTheImportThenOnceADay() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-copies-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let notes = notes(vault: vault)
        let host = try TestHost([notes])
        host.databaseFolder = folder
        notes.start(host: host)
        await notes.importing?.value
        await notes.copying?.value
        let spec = try #require(notes.databases.first)
        let copies = { DatabaseFiles(root: folder).backups(spec, of: notes.id) }
        #expect(copies().count == 1 && copies().first?.url.lastPathComponent.contains("imported") == true)

        // Started again the same day: no new copy.
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        await notes.copying?.value
        #expect(copies().count == 1)
        // A day later: one more.
        await notes.copyIfDue(now: .now.addingTimeInterval(25 * 3600))
        #expect(copies().count == 2 && copies().contains { $0.url.lastPathComponent.contains("daily") })
        #expect(spec.copies >= 7)
    }

    // MARK: Before it starts, and while it's off

    @Test func beforeItStartsNotesNeitherReadsNorWrites() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let before = try NotesVaultImporterTests.snapshot(vault)
        let notes = notes(vault: vault)
        notes.store.reload()
        #expect(notes.store.notes.isEmpty)
        #expect(throws: (any Error).self) { try notes.store.create(title: "Too early") }
        #expect(try NotesVaultImporterTests.snapshot(vault) == before)
    }

    @Test func notesTurnedOffWriteNothingForOthers() async throws {
        let notes = notes()
        let host = try ExtensionHost(settings: AppSettings(defaults: UserDefaults(suiteName: "notes-off-\(UUID())")!),
                                     extensions: ExtensionHost.builtInExtensions().filter { !($0 is NotesExtension) } + [notes], inMemory: true)
        notes.start(host: host)
        await notes.importing?.value
        host.setEnabled(notes, false)
        // The turned-off list is Dash's own setting, shared by every test: put it back.
        defer { host.setEnabled(notes, true) }
        #expect(throws: (any Error).self) { try host.createNote(title: "Report", markdown: "x", folder: nil) }
        #expect(throws: (any Error).self) { try host.createNewNote(title: "Report", markdown: "x", folder: nil) }
        #expect(notes.store.note(titled: "Report") == nil)
    }

    @Test func whileTheImportRunsNotesSaysSoAndShowsNothing() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notes = notes(vault: vault)
        notes.start(host: try TestHost([notes]))
        #expect(notes.isImporting && notes.store.notes.isEmpty && notes.notice?.contains("Bringing your notes") == true)
        await notes.importing?.value
        #expect(!notes.isImporting && notes.notice == nil && notes.store.notes.count == 9)
    }

    // MARK: The old folder after the import

    @Test func changesInTheOldFolderAreFoundAndBroughtInWhenAsked() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notes = notes(vault: vault)
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        await notes.checkingFolder?.value
        #expect(notes.folderChanges.isEmpty && notes.notice == nil)

        try "# Inbox\n\nChanged in the folder.\n".write(to: vault.appending(path: "Inbox.md"), atomically: true, encoding: .utf8)
        try "New in the folder.\n".write(to: vault.appending(path: "Ideas.md"), atomically: true, encoding: .utf8)
        notes.stop()
        notes.start(host: host)
        await notes.checkingFolder?.value
        #expect(notes.folderChanges == ["Ideas.md", "Inbox.md"])
        #expect(notes.notice?.contains("changed after") == true)

        notes.bringFolderChanges()
        await notes.importing?.value
        #expect(notes.folderChanges.isEmpty && notes.notice == nil)
        #expect(notes.store.note(titled: "Ideas") != nil)
        #expect(notes.store.read(try #require(notes.store.note(titled: "Inbox"))) == "# Inbox\n\nChanged in the folder.\n")
    }

    @Test func aDashNoteLinkOpensItsNote() async throws {
        let notes = notes()
        let host = try ExtensionHost(settings: AppSettings(defaults: UserDefaults(suiteName: "notes-link-\(UUID())")!),
                                     extensions: ExtensionHost.builtInExtensions().filter { !($0 is NotesExtension) } + [notes], inMemory: true)
        notes.start(host: host)
        await notes.importing?.value
        let url = try host.createNote(title: "Weekly report", markdown: "# Report\n", folder: nil)
        let note = try #require(notes.store.note(titled: "Weekly report"))
        #expect(NotesStore.noteID(in: url) == note.id)
        // Renamed since: the id still finds it.
        try notes.store.rename(note, to: "Weekly report (old)")
        host.mainView = "page"
        #expect(host.openNoteLink(url) && host.mainView == "notes" && notes.openIDRequest == note.id)
        #expect(!host.openNoteLink(URL(string: "dash://note/\(NoteID())/Gone.md")!))
        #expect(!host.openNoteLink(URL(string: "https://example.com/note")!))
        #expect(NotesStore.noteID(in: URL(string: "dash://ask?q=hi")!) == nil)
    }

    @Test func whatTheImportLeftOutOrRenamedIsKeptToShow() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        try "Spaces.\n".write(to: vault.appending(path: "Plan .md"), atomically: true, encoding: .utf8)
        let notes = notes(vault: vault)
        notes.start(host: try TestHost([notes]))
        await notes.importing?.value
        #expect(notes.notImported == [".git/", "notes.txt"])
        #expect(notes.renamedAtImport == ["Plan .md → Plan"])
    }

    // MARK: Restored and damaged files

    @Test func afterARealRestoreNotesShowTheCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-restore-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let notes = notes()
        let host = try TestHost([notes])
        host.databaseFolder = folder
        notes.start(host: host)
        await notes.importing?.value
        try notes.store.create(title: "Kept")
        let spec = try #require(notes.databases.first)
        let files = DatabaseFiles(root: folder)
        let copy = try files.backUp(spec, of: notes.id)
        try notes.store.create(title: "Later")
        // As Settings › Restore does: the copy goes in, then Notes is stopped and started.
        let opened = try host.database("notes", of: notes)
        #expect(try files.restore(copy, spec, of: notes.id, current: opened))
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.database?.sql === opened.sql)
        #expect(notes.store.notes.map(\.title) == ["Kept"] && notes.notice == nil)
    }

    @Test func aDatabaseDamagedInsideIsSaidNotShownEmpty() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-pages-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let defaults = UserDefaults(suiteName: "notes-pages-\(UUID())")!
        let first = notes(vault: vault, defaults: defaults)
        let host = try TestHost([first])
        host.databaseFolder = folder
        first.start(host: host)
        await first.importing?.value
        #expect(first.store.notes.count == 9)
        try #require(first.database).sql.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        first.stop()
        // Pages after the first (the tables' rows) overwritten: the header still reads fine.
        let spec = try #require(first.databases.first)
        let file = try FileHandle(forWritingTo: DatabaseFiles(root: folder).url(spec, of: first.id))
        try file.seek(toOffset: 8192)
        try file.write(contentsOf: Data(repeating: 0x41, count: 16384))
        try file.close()
        let before = try NotesVaultImporterTests.snapshot(vault)

        let next = notes(vault: vault, defaults: defaults)
        let later = try TestHost([next])
        later.databaseFolder = folder
        next.start(host: later)
        await next.importing?.value
        #expect(next.store.notes.isEmpty && next.store.database == nil && next.notice != nil)
        #expect(throws: (any Error).self) { try next.store.create(title: "Lost") }
        // Not taken for a first start: nothing imported again.
        #expect(try defaults.bool(forKey: "notes.imported") && NotesVaultImporterTests.snapshot(vault) == before)
    }

    @Test func changesComeInAfterRenamesMovesAndPurgesInDash() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        try "Spaces.\n".write(to: vault.appending(path: "Plan .md"), atomically: true, encoding: .utf8)
        let notes = notes(vault: vault)
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        let store = notes.store
        // In Dash: a rename, a move, and a note deleted then purged.
        try store.rename(try #require(store.note(titled: "Roadmap")), to: "Plans")
        try store.move(try #require(store.note(titled: "Standup")), toFolder: "", at: 0)
        try store.delete(try #require(store.note(titled: "Old")))
        store.purgeDeleted(now: .now.addingTimeInterval(31 * 86_400))
        // In the folder: one note changed, one new; the purged one's file untouched.
        try "# Inbox\n\nChanged in the folder.\n".write(to: vault.appending(path: "Inbox.md"), atomically: true, encoding: .utf8)
        try "New.\n".write(to: vault.appending(path: "Meetings/Weekly.md"), atomically: true, encoding: .utf8)
        // And the renamed and the moved ones changed there too.
        try "# Roadmap\n\nEdited in the folder.\n".write(to: vault.appending(path: "Roadmap.md"), atomically: true, encoding: .utf8)
        try "Edited in the folder.\n".write(to: vault.appending(path: "Meetings/Standup.md"), atomically: true, encoding: .utf8)

        notes.stop()
        notes.start(host: host)
        await notes.checkingFolder?.value
        #expect(notes.folderChanges == ["Inbox.md", "Meetings/Standup.md", "Meetings/Weekly.md", "Roadmap.md"])
        notes.bringFolderChanges()
        await notes.importing?.value
        #expect(notes.notice == nil && notes.folderMessage == nil)
        #expect(store.read(try #require(store.note(titled: "Inbox"))) == "# Inbox\n\nChanged in the folder.\n")
        #expect(store.note(titled: "Weekly")?.folder == "Meetings")
        #expect(store.read(try #require(store.note(titled: "Plans"))) == "# Roadmap\n\nEdited in the folder.\n")
        #expect(store.read(try #require(store.note(titled: "Standup"))) == "Edited in the folder.\n")
        // What was purged stays gone; renamed and moved notes stay as Dash has them.
        #expect(store.note(titled: "Old") == nil && store.note(titled: "Plans") != nil && store.note(titled: "Standup")?.folder == "")
    }

    @Test func aPurgedNoteChangedInTheFolderIsSaidNotBroughtBack() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notes = notes(vault: vault)
        notes.start(host: try TestHost([notes]))
        await notes.importing?.value
        try notes.store.delete(try #require(notes.store.note(titled: "Old")))
        notes.store.purgeDeleted(now: .now.addingTimeInterval(31 * 86_400))
        try "Edited after.\n".write(to: vault.appending(path: "Meetings/Archive/Old.md"), atomically: true, encoding: .utf8)
        notes.bringFolderChanges()
        await notes.importing?.value
        #expect(notes.store.note(titled: "Old") == nil)
        #expect(notes.folderMessage?.contains("Meetings/Archive/Old.md") == true)
    }

    @Test func aCopyThatFailsIsSaid() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-copyfail-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (notes, host) = try await launch(nil, UserDefaults(suiteName: "notes-copyfail-\(UUID())")!, folder: folder)
        defer { _ = host }
        #expect(notes.copyError == nil)
        // Where the copies go is a file now: no copy can be made.
        let backups = DatabaseFiles(root: folder).folder(of: notes.id).appending(path: "Backups")
        try? FileManager.default.removeItem(at: backups)
        try Data("not a folder".utf8).write(to: backups)
        await notes.copyIfDue(now: .now.addingTimeInterval(2 * 86_400))
        #expect(notes.copyError != nil && notes.notice?.contains("copy") == true)
        // Mended: the next copy clears it.
        try FileManager.default.removeItem(at: backups)
        await notes.copyIfDue(now: .now.addingTimeInterval(4 * 86_400))
        #expect(notes.copyError == nil && notes.notice == nil)
    }

    @Test func aNewSubNoteOfADeletedNoteIsSaidOnce() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notes = notes(vault: vault)
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        try notes.store.delete(try #require(notes.store.note(titled: "Roadmap")))
        try "Q2 goals.\n".write(to: vault.appending(path: "Roadmap/Q2.md"), atomically: true, encoding: .utf8)
        notes.bringFolderChanges()
        await notes.importing?.value
        #expect(notes.folderMessage?.contains("Roadmap/Q2.md") == true)
        notes.stop()
        notes.start(host: host)
        await notes.checkingFolder?.value
        #expect(notes.folderChanges.isEmpty)
    }

    @Test func aSubNoteLeftOutUnderADeletedNoteIsListedAndComesInOnceItsBack() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notes = notes(vault: vault)
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        let roadmap = try #require(notes.store.note(titled: "Roadmap"))
        try notes.store.delete(roadmap)
        try "Q2 goals.\n".write(to: vault.appending(path: "Roadmap/Q2.md"), atomically: true, encoding: .utf8)
        notes.bringFolderChanges()
        await notes.importing?.value
        // Out while its note is deleted: listed with what wasn't brought in (the folder must stay).
        #expect(notes.notImported.contains("Roadmap/Q2.md"))

        // Roadmap restored: offered at the next start, and brought in under it when asked.
        #expect(try notes.store.restore(roadmap.id) != nil)
        notes.stop()
        notes.start(host: host)
        await notes.checkingFolder?.value
        #expect(notes.folderChanges == ["Roadmap/Q2.md"])
        notes.bringFolderChanges()
        await notes.importing?.value
        let q2 = try #require(notes.store.note(titled: "Q2"))
        #expect(notes.store.parent(of: q2)?.id == roadmap.id && notes.store.read(q2) == "Q2 goals.\n")
        #expect(!notes.notImported.contains("Roadmap/Q2.md") && notes.folderMessage == nil)
        notes.stop()
        notes.start(host: host)
        await notes.checkingFolder?.value
        #expect(notes.folderChanges.isEmpty)
    }

    @Test func aCopyIsMadeBeforeChangesComeIn() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-before-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let (notes, host) = try await launch(vault, UserDefaults(suiteName: "notes-before-\(UUID())")!, folder: folder)
        defer { _ = host }
        try "Changed.\n".write(to: vault.appending(path: "Inbox.md"), atomically: true, encoding: .utf8)
        notes.bringFolderChanges()
        await notes.importing?.value
        let spec = try #require(notes.databases.first)
        #expect(DatabaseFiles(root: folder).backups(spec, of: notes.id).contains { $0.url.lastPathComponent.contains("before-changes") })
    }

    @Test func aLateImportThatFailsKeepsTheNotesAlreadyInDash() async throws {
        let notes = notes()
        let host = try TestHost([notes])
        notes.start(host: host)
        await notes.importing?.value
        try notes.store.create(title: "Mine")
        // A folder shows up later, with a file that can't be read.
        try FileManager.default.createDirectory(at: notes.store.vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: notes.store.vault) }
        try "Good.\n".write(to: notes.store.vault.appending(path: "Good.md"), atomically: true, encoding: .utf8)
        try Data([0xFF, 0xFE, 0x00]).write(to: notes.store.vault.appending(path: "Binary.md"))
        notes.stop()
        notes.start(host: host)
        await notes.importing?.value
        #expect(notes.store.database != nil && notes.store.note(titled: "Mine") != nil)
        #expect(notes.notice?.contains("Binary.md") == true)
    }

    @Test func bringingInAMissingOrBlockedFolderSaysWhichAndStaysUnavailable() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "dash-notes-parent-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-again-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
            [parent, folder].forEach { try? FileManager.default.removeItem(at: $0) }
        }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let vault = parent.appending(path: "Notes", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: try NotesVaultImporterTests.makeVault(), to: vault)
        let defaults = UserDefaults(suiteName: "notes-again-\(UUID())")!
        let (first, _) = try await launch(vault, defaults, folder: folder)
        let spec = try #require(first.databases.first)
        let file = DatabaseFiles(root: folder).url(spec, of: first.id)
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
        let (notes, host) = try await launch(vault, defaults, folder: folder)
        defer { _ = host }
        #expect(notes.canImportFolderAgain)

        // Moved away: said, still unavailable.
        let away = parent.appending(path: "Elsewhere", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: vault, to: away)
        notes.importFolderAgain()
        await notes.importing?.value
        #expect(notes.store.database == nil && notes.canImportFolderAgain && notes.notice?.contains("isn't there") == true)

        // Back, but its folder can't be opened: said differently.
        try FileManager.default.moveItem(at: away, to: vault)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: parent.path)
        notes.importFolderAgain()
        await notes.importing?.value
        #expect(notes.store.database == nil && notes.notice?.contains("can't be opened") == true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        notes.importFolderAgain()
        await notes.importing?.value
        #expect(notes.store.notes.count == 9 && notes.notice == nil)
    }

    @Test func losingTheImportedPreferenceDoesNotImportAgain() async throws {
        let vault = try NotesVaultImporterTests.makeVault()
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-notes-pref-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { [vault, folder].forEach { try? FileManager.default.removeItem(at: $0) } }
        let defaults = UserDefaults(suiteName: "notes-pref-\(UUID())")!
        _ = try await launch(vault, defaults, folder: folder)
        defaults.removeObject(forKey: "notes.imported")
        try "New.\n".write(to: vault.appending(path: "New.md"), atomically: true, encoding: .utf8)
        let (notes, host) = try await launch(vault, defaults, folder: folder)
        defer { _ = host }
        #expect(notes.store.note(titled: "New") == nil && notes.folderChanges == ["New.md"])
        #expect(defaults.bool(forKey: "notes.imported"))
    }
}
