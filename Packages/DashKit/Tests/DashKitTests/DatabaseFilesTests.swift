@testable @_spi(DashHost) import DashKit
import DashKitTesting
import Foundation
import SwiftData
import SwiftUI
import Synchronization
import Testing

/// One model, before and after a change, as two versions of an extension would declare it.
enum Before {
    @Model final class Entry {
        var title = ""
        init(_ title: String) { self.title = title }
    }
}

enum After {
    @Model final class Entry {
        var title = ""
        var pinned = false
        init(_ title: String) { self.title = title }
    }
}

/// A change SwiftData can't make on its own: rows without a value for a new required property.
enum Impossible {
    @Model final class Entry {
        var title = ""
        var number: Int
        init(_ number: Int) { self.number = number }
    }
}

@Model final class Author {
    @Attribute(.unique) var name: String
    @Relationship(deleteRule: .cascade, inverse: \Book.author) var books: [Book] = []
    init(_ name: String) { self.name = name }
}

@Model final class Book {
    var title = ""
    var author: Author?
    init(_ title: String) { self.title = title }
}

@Model final class Unrelated {
    var secret = ""
    init(_ secret: String) { self.secret = secret }
}

/// Opening, updating, backing up, restoring and moving the extensions' databases.
@MainActor
struct DatabaseFilesTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "dash-data-\(UUID().uuidString)", directoryHint: .isDirectory)
    var files: DatabaseFiles { DatabaseFiles(root: root) }

    static let notes = [SQLMigration(1, "CREATE TABLE notes(title TEXT NOT NULL)")]
    static let notesWithFolders = notes + [SQLMigration(2, "ALTER TABLE notes ADD COLUMN folder TEXT NOT NULL DEFAULT ''")]

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    /// Opens a SwiftData database for the length of `body`.
    func withDatabase(_ spec: DatabaseSpec, _ body: (ExtensionDatabase) throws -> Void) throws {
        try autoreleasepool {
            let database = ExtensionDatabase(try files.open(spec, of: "acme"))
            try body(database)
            if database.container != nil { try database.context.save() }
        }
    }

    // MARK: Opening

    @Test func whatIsWrittenIsThereNextTime() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(models: [Before.Entry.self])
        try withDatabase(spec) { #expect($0.isNew); $0.context.insert(Before.Entry("one")) }
        try withDatabase(spec) { #expect(!$0.isNew); #expect($0.counts().map(\.rows) == [1]) }
        let sql = DatabaseSpec.owned("notes", migrations: Self.notes)
        try withDatabase(sql) { try #require($0.sql).run("INSERT INTO notes VALUES ('a')") }
        try withDatabase(sql) { #expect($0.counts().map(\.rows) == [1]) }
        #expect(files.backups(spec, of: "acme").isEmpty)
        #expect(files.backups(sql, of: "acme").isEmpty)
    }

    @Test func aSwiftDataChangeIsBackedUpFirst() throws {
        defer { cleanUp() }
        try withDatabase(.owned(models: [Before.Entry.self])) { $0.context.insert(Before.Entry("one")) }
        // No version bump: the change itself is noticed.
        let changed = DatabaseSpec.owned(models: [After.Entry.self])
        try withDatabase(changed) { try #expect($0.context.fetch(FetchDescriptor<After.Entry>()).map(\.title) == ["one"]) }
        let copies = files.backups(changed, of: "acme")
        #expect(copies.count == 1)
        #expect(copies.first?.url.lastPathComponent.hasSuffix("-v1.store") == true)
        try withDatabase(changed) { _ in }
        #expect(files.backups(changed, of: "acme").count == 1)
    }

    @Test func aSQLChangeIsBackedUpFirst() throws {
        defer { cleanUp() }
        try withDatabase(.owned(migrations: Self.notes)) { try #require($0.sql).run("INSERT INTO notes VALUES ('a')") }
        let changed = DatabaseSpec.owned(migrations: Self.notesWithFolders)
        try withDatabase(changed) { try #expect($0.sql?.version == 2) }
        let copy = try #require(files.backups(changed, of: "acme").first)
        #expect(try SQLDatabase(url: copy.url, readOnly: true).version == 1)
    }

    @Test func anOwnedDatabaseThatCantBeUpdatedIsKept() throws {
        defer { cleanUp() }
        let original = DatabaseSpec.owned(models: [Before.Entry.self])
        try withDatabase(original) { $0.context.insert(Before.Entry("one")) }
        // Launch after launch: one copy, not one each time.
        for _ in 0..<3 {
            #expect(throws: (any Error).self) { try files.open(.owned(models: [Impossible.Entry.self]), of: "acme") }
        }
        #expect(files.backups(original, of: "acme").count == 1)
        try withDatabase(original) { #expect($0.counts().map(\.rows) == [1]) }
    }

    @Test func aDamagedOwnedFileIsNeverReplaced() throws {
        defer { cleanUp() }
        for spec in [DatabaseSpec.owned("a", models: [Before.Entry.self]), .owned("b", migrations: Self.notes)] {
            let url = files.url(spec, of: "acme"), text = Data(String(repeating: "damaged ", count: 200).utf8)
            try FileManager.default.createDirectory(at: files.folder(of: "acme"), withIntermediateDirectories: true)
            try text.write(to: url)
            #expect(throws: (any Error).self) { try files.open(spec, of: "acme") }
            #expect(try Data(contentsOf: url) == text)
        }
    }

    @Test func aMirrorThatCantBeOpenedIsMadeAgain() throws {
        defer { cleanUp() }
        for spec in [DatabaseSpec.mirror("a", models: [Before.Entry.self]), .mirror("b", migrations: Self.notes)] {
            try FileManager.default.createDirectory(at: files.folder(of: "acme"), withIntermediateDirectories: true)
            try Data(String(repeating: "damaged ", count: 200).utf8).write(to: files.url(spec, of: "acme"))
            let database = ExtensionDatabase(try files.open(spec, of: "acme"))
            #expect(database.isNew)
            #expect(database.replacedBecause != nil)
            #expect(database.counts().map(\.rows) == [0])
        }
    }

    @Test func anOlderExtensionDoesNotOpenANewerDatabase() throws {
        defer { cleanUp() }
        try withDatabase(.owned("a", version: 3, models: [Before.Entry.self])) { _ in }
        #expect(throws: DatabaseError.newer(stored: 3, supported: 2)) { try files.open(.owned("a", version: 2, models: [Before.Entry.self]), of: "acme") }
        try withDatabase(.owned("b", migrations: Self.notesWithFolders)) { _ in }
        #expect(throws: DatabaseError.newer(stored: 2, supported: 1)) { try files.open(.owned("b", migrations: Self.notes), of: "acme") }
    }

    @Test func onlyWhatCantBeFetchedAgainWaitsForTheDisk() throws {
        defer { cleanUp() }
        let owned = try #require(ExtensionDatabase(try files.open(.owned("a", migrations: Self.notes), of: "acme")).sql)
        #expect(try owned.value("PRAGMA synchronous") == .integer(2))
        #expect(try owned.value("PRAGMA fullfsync") == .integer(1))
        let mirror = try #require(ExtensionDatabase(try files.open(.mirror("b", migrations: Self.notes), of: "acme")).sql)
        #expect(try mirror.value("PRAGMA synchronous") == .integer(1))
    }

    @Test func namesThatLeaveTheFolderAreRefused() {
        for name in ["../other", "a/b", "", ".hidden"] {
            #expect(throws: DatabaseError.self) { try files.open(.owned(name, migrations: Self.notes), of: "acme") }
            #expect(throws: DatabaseError.self) { try files.open(.owned(migrations: Self.notes), of: name) }
        }
    }

    // MARK: Backups

    @Test func onlyTheNewestCopiesAreKept() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes), other = DatabaseSpec.owned("main-2", migrations: Self.notes)
        try withDatabase(spec) { _ in }
        try withDatabase(other) { _ in }
        try files.backUp(other, of: "acme")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for day in 0..<5 { try files.backUp(spec, of: "acme", now: start.addingTimeInterval(Double(day) * 86_400)) }
        #expect(files.backups(spec, of: "acme").map(\.date) == [4, 3, 2].map { start.addingTimeInterval($0 * 86_400) })
        #expect(files.backups(other, of: "acme").count == 1)
    }

    /// Overwrites a page in the middle of the file, as a failing disk would: it still opens.
    func damage(_ url: URL) throws {
        try SQLDatabase(url: url).execute("PRAGMA journal_mode = DELETE")
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let pages = try file.seekToEnd() / 4096
        try file.seek(toOffset: pages / 2 * 4096)
        try file.write(contentsOf: Data(repeating: 0xAB, count: 4096))
    }

    @Test func damagedCopiesNeverPushOutGoodOnes() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes), start = Date(timeIntervalSince1970: 1_700_000_000)
        try withDatabase(spec) { try #require($0.sql).run("INSERT INTO notes VALUES (?)", each: (0..<2000).map { [.text("note \($0)")] }) }
        for day in 0..<3 { try files.backUp(spec, of: "acme", now: start.addingTimeInterval(Double(day) * 86_400)) }
        let good = files.backups(spec, of: "acme").map(\.url)
        try damage(files.url(spec, of: "acme"))
        for day in 3..<8 {
            #expect(throws: DatabaseError.damaged) { try files.backUp(spec, of: "acme", now: start.addingTimeInterval(Double(day) * 86_400)) }
        }
        #expect(files.backups(spec, of: "acme").map(\.url) == good)
        // And one of them puts everything back.
        #expect(try files.restore(try #require(good.first), spec, of: "acme", current: nil))
        try withDatabase(spec) { #expect($0.counts().map(\.rows) == [2000]) }
    }

    @Test func aCopyBeforeAChangeIsKeptWithTheGoodOnesWhenDamaged() throws {
        defer { cleanUp() }
        let folder = root.appending(path: "Backups"), store = root.appending(path: "Dash.store"), start = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try autoreleasepool {
            let database = try SQLDatabase(url: store)
            try database.migrate(Self.notes)
            try database.run("INSERT INTO notes VALUES (?)", each: (0..<2000).map { [.text("note \($0)")] })
        }
        try DatabaseFiles.backUp(store, named: "Dash", into: folder, reason: "good", keep: 1, now: start)
        try damage(store)
        try DatabaseFiles.backUp(store, named: "Dash", into: folder, reason: "damaged", keep: 1, now: start.addingTimeInterval(60))
        #expect(DatabaseFiles.copies(of: "Dash", in: folder, extension: "store").count == 2)
    }

    @Test func aSpecCanKeepFewerCopies() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes).keeping(copies: 1)
        try withDatabase(spec) { _ in }
        for day in 0..<3 { try files.backUp(spec, of: "acme", now: Date(timeIntervalSince1970: 1_700_000_000 + Double(day) * 86_400)) }
        #expect(files.backups(spec, of: "acme").count == 1)
    }

    @Test func restoringASQLCopyIsImmediateAndCanBeUndone() throws {
        defer { cleanUp() }
        let old = DatabaseSpec.owned(migrations: Self.notes), spec = DatabaseSpec.owned(migrations: Self.notesWithFolders)
        try withDatabase(old) { try #require($0.sql).run("INSERT INTO notes VALUES ('old')") }
        let database = ExtensionDatabase(try files.open(spec, of: "acme")), sql = try #require(database.sql)
        let copy = try #require(files.backups(spec, of: "acme").first)
        try sql.run("UPDATE notes SET title = 'new'")
        #expect(try files.restore(copy.url, spec, of: "acme", current: database))
        // Back to the old rows, in today's tables.
        #expect(try sql.row("SELECT title, folder FROM notes")?.string("title") == "old")
        #expect(try sql.version == 2)
        let undo = try #require(files.backups(spec, of: "acme").first { $0.url.lastPathComponent.contains("before-restore") })
        #expect(try files.restore(undo.url, spec, of: "acme", current: database))
        #expect(try sql.row("SELECT title FROM notes")?.string("title") == "new")
    }

    @Test func restoringTheOldestCopyWorksWhenKeepingTheCurrentOneDropsIt() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes)
        let database = ExtensionDatabase(try files.open(spec, of: "acme")), sql = try #require(database.sql)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for day in 0..<spec.copies {
            try sql.run("INSERT INTO notes VALUES (?)", "day \(day)")
            try files.backUp(spec, of: "acme", now: start.addingTimeInterval(Double(day) * 86_400))
        }
        let oldest = try #require(files.backups(spec, of: "acme").last)
        #expect(try files.restore(oldest.url, spec, of: "acme", current: database))
        #expect(try sql.count("notes") == 1)
    }

    @Test func aRestoreThatFailsKeepsTheCopyAndTheContent() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes).keeping(copies: 1)
        let database = ExtensionDatabase(try files.open(spec, of: "acme")), sql = try #require(database.sql)
        try sql.run("INSERT INTO notes VALUES ('copied')")
        let copy = try files.backUp(spec, of: "acme")
        try sql.run("UPDATE notes SET title = 'current'")
        // Busy: a transaction made on the raw handle, which the restore can't wait for.
        try sql.execute("BEGIN IMMEDIATE")
        #expect(throws: (any Error).self) { try files.restore(copy, spec, of: "acme", current: database) }
        try sql.execute("COMMIT")
        #expect(try sql.row("SELECT title FROM notes")?.string("title") == "current")
        #expect(try SQLDatabase(url: copy, readOnly: true).row("SELECT title FROM notes")?.string("title") == "copied")
        #expect(try files.restore(copy, spec, of: "acme", current: database))
        #expect(try sql.row("SELECT title FROM notes")?.string("title") == "copied")
        #expect(files.backups(spec, of: "acme").count == 1)
    }

    @Test func aCopyFromANewerVersionIsRefusedBeforeAnythingChanges() throws {
        defer { cleanUp() }
        let newer = DatabaseSpec.owned(migrations: Self.notesWithFolders), older = DatabaseSpec.owned(migrations: Self.notes)
        try withDatabase(newer) { _ in }
        let copy = try files.backUp(newer, of: "acme")
        DatabaseFiles.remove(files.url(newer, of: "acme"))
        let database = ExtensionDatabase(try files.open(older, of: "acme"))
        try database.sql?.run("INSERT INTO notes VALUES ('current')")
        #expect(throws: DatabaseError.newer(stored: 2, supported: 1)) { try files.restore(copy, older, of: "acme", current: database) }
        #expect(database.counts().map(\.rows) == [1])
    }

    @Test func aRestoredCopyThatCantBeUpdatedIsUndone() throws {
        defer { cleanUp() }
        let old = DatabaseSpec.owned(migrations: Self.notes)
        try withDatabase(old) { try #require($0.sql).run("INSERT INTO notes VALUES ('old')") }
        let copy = try files.backUp(old, of: "acme")
        let spec = DatabaseSpec.owned(migrations: Self.notes + [SQLMigration(2) { db in
            if try db.count("notes") > 1 { throw CancellationError() }
        }])
        // The copy has two rows by now, which the second step refuses.
        try SQLDatabase(url: copy).run("INSERT INTO notes VALUES ('another')")
        let database = ExtensionDatabase(try files.open(spec, of: "acme"))
        #expect(throws: (any Error).self) { try files.restore(copy, spec, of: "acme", current: database) }
        #expect(database.counts().map(\.rows) == [1])
        #expect(try database.sql?.version == 2)
    }

    @Test func goingBackToAnOlderExtensionWorksWithItsCopy() throws {
        defer { cleanUp() }
        let old = DatabaseSpec.owned(version: 1, models: [Before.Entry.self]), new = DatabaseSpec.owned(version: 2, models: [After.Entry.self])
        try withDatabase(old) { $0.context.insert(Before.Entry("one")) }
        try withDatabase(new) { $0.context.insert(After.Entry("two")) }
        #expect(throws: DatabaseError.newer(stored: 2, supported: 1)) { try files.open(old, of: "acme") }
        let copy = try #require(files.backups(old, of: "acme").first)
        #expect(try files.restore(copy.url, old, of: "acme", current: nil))
        try withDatabase(old) { try #expect($0.context.fetch(FetchDescriptor<Before.Entry>()).map(\.title) == ["one"]) }
        // And the newer one's copy is still refused to it.
        let newer = try #require(files.backups(old, of: "acme").first { $0.url.lastPathComponent.contains("before-restore") })
        #expect(throws: DatabaseError.newer(stored: 2, supported: 1)) { try files.restore(newer.url, old, of: "acme", current: nil) }
    }

    @Test func restoringASwiftDataCopyWaitsForTheNextLaunch() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(models: [Before.Entry.self])
        try withDatabase(spec) { $0.context.insert(Before.Entry("old")) }
        let copy = try files.backUp(spec, of: "acme")
        try withDatabase(spec) { database in
            database.context.insert(Before.Entry("new"))
            try database.context.save()
            #expect(try !files.restore(copy, spec, of: "acme", current: database))
            #expect(database.counts().map(\.rows) == [2])
        }
        try withDatabase(spec) { try #expect($0.context.fetch(FetchDescriptor<Before.Entry>()).map(\.title) == ["old"]) }
    }

    @Test func aDamagedDatabaseCanBeRestoredAndIsSetAside() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes)
        try withDatabase(spec) { try #require($0.sql).run("INSERT INTO notes VALUES ('kept')") }
        let copy = try files.backUp(spec, of: "acme")
        DatabaseFiles.remove(files.url(spec, of: "acme"))
        try Data(String(repeating: "damaged ", count: 200).utf8).write(to: files.url(spec, of: "acme"))
        #expect(throws: (any Error).self) { try files.restore(files.url(spec, of: "acme"), spec, of: "acme", current: nil) }
        #expect(try files.restore(copy, spec, of: "acme", current: nil))
        try withDatabase(spec) { #expect($0.counts().map(\.rows) == [1]) }
        #expect(files.backups(spec, of: "acme").contains { $0.url.lastPathComponent.contains("damaged") })
    }

    // MARK: Emptying

    @Test func erasingAnOwnedDatabaseLeavesACopyInTheTrash() async throws {
        defer { cleanUp() }
        let trashed = Mutex<[Int]>([])
        let models = DatabaseSpec.owned("a", models: [Author.self, Book.self])
        let database = ExtensionDatabase(try files.open(models, of: "acme"))
        let author = Author("Ada"), book = Book("Notes")
        database.context.insert(author)
        database.context.insert(book)
        book.author = author
        try database.context.save()
        try await files.erase(models, of: "acme", current: database) { url in try trashed.withLock { $0.append(try SQLDatabase(url: url, readOnly: true).count("ZBOOK")) } }
        #expect(database.counts().map(\.rows) == [0, 0])

        let sql = DatabaseSpec.owned("b", migrations: Self.notes)
        let notes = ExtensionDatabase(try files.open(sql, of: "acme"))
        try notes.sql?.run("INSERT INTO notes VALUES ('a')")
        try await files.erase(sql, of: "acme", current: notes) { url in try trashed.withLock { $0.append(try SQLDatabase(url: url, readOnly: true).count("notes")) } }
        #expect(trashed.withLock { $0 } == [1, 1])
        // Empty, and usable at once.
        try notes.sql?.run("INSERT INTO notes VALUES ('b')")
        #expect(notes.counts().map(\.rows) == [1])
    }

    @Test func nothingIsErasedWhenTheCopyFails() async throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes)
        let database = ExtensionDatabase(try files.open(spec, of: "acme"))
        try database.sql?.run("INSERT INTO notes VALUES ('a')")
        await #expect(throws: CancellationError.self) { try await files.erase(spec, of: "acme", current: database) { _ in throw CancellationError() } }
        #expect(database.counts().map(\.rows) == [1])
    }

    // MARK: Moving files

    @Test func aFileFromElsewhereIsMovedWithItsLatestChanges() throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = root.appending(path: "old.sqlite"), spec = DatabaseSpec.owned(migrations: Self.notes)
        do {
            let database = try SQLDatabase(url: old)
            try database.execute("CREATE TABLE notes(title TEXT NOT NULL); INSERT INTO notes VALUES ('kept')")
            // Someone still has it open: left alone.
            #expect(throws: DatabaseError.self) { try files.relocate(spec, of: "acme", from: old) }
            #expect(DatabaseFiles.exists(old))
        }
        try files.relocate(spec, of: "acme", from: old)
        #expect(!DatabaseFiles.exists(old))
        #expect(try SQLDatabase(url: files.url(spec, of: "acme"), readOnly: true).count("notes") == 1)
        // Once there, another file never takes its place.
        _ = try SQLDatabase(url: old)
        try files.relocate(spec, of: "acme", from: old)
        #expect(DatabaseFiles.exists(old))
    }

    // MARK: Moving out of the shared store

    /// A store like Dash's: this extension's models beside someone else's.
    func sharedStore(authors: Int = 20) throws -> URL {
        let url = root.appending(path: "Dash.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try autoreleasepool {
            let schema = Schema([Author.self, Book.self, Unrelated.self])
            let context = ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url)))
            for index in 0..<authors {
                let author = Author("author \(index)"), book = Book("book \(index)")
                context.insert(author)
                context.insert(book)
                book.author = author
                context.insert(Unrelated("PRIVATE-\(index)"))
            }
            try context.save()
        }
        return url
    }

    @Test func rowsMoveOutOfTheSharedStoreWithTheirLinks() throws {
        defer { cleanUp() }
        let shared = try sharedStore(), spec = DatabaseSpec.owned(models: [Author.self, Book.self])
        #expect(try files.adopt(spec, of: "acme", from: [shared]) == ["Author": 20, "Book": 20])
        // Not before it has opened on its own.
        #expect(!files.hasSettled(spec, of: "acme", from: shared))
        try withDatabase(spec) { database in
            let books = try database.context.fetch(FetchDescriptor<Book>())
            #expect(books.count == 20)
            #expect(books.allSatisfy { $0.author?.name == $0.title.replacingOccurrences(of: "book", with: "author") })
        }
        #expect(files.hasSettled(spec, of: "acme", from: shared))
        // The other extension's rows didn't come along, not even in unused pages.
        let bytes = try Data(contentsOf: files.url(spec, of: "acme"))
        #expect(bytes.range(of: Data("PRIVATE-".utf8)) == nil)
        #expect(DatabaseFiles.storedEntities(files.url(spec, of: "acme")) == ["Author", "Book"])
        // The source still has everything.
        #expect(try SQLDatabase(url: shared, readOnly: true).count("ZUNRELATED") == 20)
        #expect(try SQLDatabase(url: shared, readOnly: true).count("ZBOOK") == 20)
        // Once only: later changes aren't overwritten.
        #expect(try files.adopt(spec, of: "acme", from: [shared]) == nil)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: files.folder(of: "acme").path(percentEncoded: false)).filter { $0.hasPrefix(".") }
        #expect(leftovers.isEmpty)
    }

    @Test func rowsAddedToTheSharedStoreSinceAreNotForgotten() throws {
        defer { cleanUp() }
        let shared = try sharedStore(), spec = DatabaseSpec.owned(models: [Author.self, Book.self])
        try files.adopt(spec, of: "acme", from: [shared])
        try withDatabase(spec) { _ in }
        try SQLDatabase(url: shared).run("DELETE FROM ZBOOK WHERE Z_PK = 1")
        #expect(!files.hasSettled(spec, of: "acme", from: shared))
    }

    @Test func anEditedRowInTheSharedStoreIsNotForgotten() throws {
        defer { cleanUp() }
        let shared = try sharedStore(), spec = DatabaseSpec.owned(models: [Author.self, Book.self])
        try files.adopt(spec, of: "acme", from: [shared])
        try withDatabase(spec) { _ in }
        #expect(files.hasSettled(spec, of: "acme", from: shared))
        try autoreleasepool {
            let schema = Schema([Author.self, Book.self, Unrelated.self])
            let context = ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: shared)))
            try context.fetch(FetchDescriptor<Book>()).first?.title = "edited by an older Dash"
            try context.save()
        }
        // As many rows as before, but not the same.
        #expect(!files.hasSettled(spec, of: "acme", from: shared))
    }

    /// Drops the tables of `Author` and `Book`, as a launch without their extension does, then
    /// makes them again, empty.
    func loseTables(of shared: URL) throws {
        for models in [[Unrelated.self], [Author.self, Book.self, Unrelated.self]] as [[any PersistentModel.Type]] {
            try autoreleasepool {
                let schema = Schema(models)
                _ = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: shared))
            }
        }
    }

    @Test func tablesMadeAgainEmptyDontHideTheCopy() throws {
        defer { cleanUp() }
        let shared = try sharedStore(authors: 4), copy = root.appending(path: "copy.store"), spec = DatabaseSpec.owned(models: [Author.self, Book.self])
        try SQLDatabase(url: shared, readOnly: true).copy(to: copy)
        try loseTables(of: shared)
        #expect(try files.adopt(spec, of: "acme", from: [shared, copy])?["Book"] == 4)
    }

    @Test func rowsTheUserDeletedDontComeBackFromACopy() throws {
        defer { cleanUp() }
        let shared = try sharedStore(authors: 4), copy = root.appending(path: "copy.store"), spec = DatabaseSpec.owned(models: [Author.self, Book.self])
        try SQLDatabase(url: shared, readOnly: true).copy(to: copy)
        try SQLDatabase(url: shared).execute("DELETE FROM ZBOOK; DELETE FROM ZAUTHOR")
        #expect(try files.adopt(spec, of: "acme", from: [shared, copy]) == nil)
    }

    @Test func aBackupStandsInWhenTheSharedStoreLostTheTables() throws {
        defer { cleanUp() }
        let backup = try sharedStore(authors: 3), spec = DatabaseSpec.owned(models: [Author.self, Book.self])
        let empty = root.appending(path: "none.store")
        #expect(try files.adopt(spec, of: "acme", from: [empty, backup])?["Book"] == 3)
    }

    @Test func aMoveWithChangedModelsKeepsTheRows() throws {
        defer { cleanUp() }
        let shared = root.appending(path: "Dash.store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try autoreleasepool {
            let schema = Schema([Before.Entry.self, Unrelated.self])
            let context = ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: shared)))
            context.insert(Before.Entry("one"))
            try context.save()
        }
        #expect(throws: (any Error).self) { try files.adopt(.owned(models: [Impossible.Entry.self]), of: "acme", from: [shared]) }
        #expect(!DatabaseFiles.exists(files.url(.owned(models: []), of: "acme")))
        let spec = DatabaseSpec.owned(models: [After.Entry.self])
        try files.adopt(spec, of: "acme", from: [shared])
        try withDatabase(spec) { try #expect($0.context.fetch(FetchDescriptor<After.Entry>()).map(\.title) == ["one"]) }
    }

    // MARK: Through a host

    final class Owner: DashExtension {
        let id = "acme", name = "Acme", systemImage = "shippingbox"
        var databases: [DatabaseSpec] {
            [.owned(migrations: DatabaseFilesTests.notes, exports: ["notes"]),
             .owned("private", migrations: DatabaseFilesTests.notes),
             .mirror(version: 2, models: [Before.Entry.self], shared: true)]
        }
        func settingsView() -> AnyView { AnyView(EmptyView()) }
        func start(host: any ExtensionContext) {}
        func stop() {}
    }

    @Test func readersGetWhatIsSharedAtAVersionTheyKnow() throws {
        defer { cleanUp() }
        let owner = Owner(), host = try TestHost([owner])
        host.databaseFolder = root
        #expect(host.reading("acme", versions: 1...1) == nil)
        try host.database(of: owner).sql?.run("INSERT INTO notes VALUES ('a')")
        let mirror = try host.database("mirror", of: owner)
        mirror.context.insert(Before.Entry("one"))
        try mirror.context.save()
        _ = try host.database("private", of: owner)

        let reader = try #require(host.reading("acme", versions: 1...1))
        #expect(reader.isReadOnly)
        #expect(try reader.sql?.count("notes") == 1)
        #expect(throws: SQLError.self) { try reader.sql?.run("DELETE FROM notes") }
        #expect(host.reading("acme", versions: 2...3) == nil)
        #expect(host.reading("acme", "private", versions: 1...1) == nil)
        #expect(host.reading("nobody", versions: 1...1) == nil)

        let rows = try #require(host.reading("acme", "mirror", models: [Before.Entry.self], versions: 2...2))
        #expect(rows.counts().map(\.rows) == [1])
        #expect(host.reading("acme", "mirror", models: [After.Entry.self], versions: 2...2) == nil)
        #expect(host.reading("acme", "mirror", models: [Before.Entry.self], versions: 1...1) == nil)
        #expect(throws: ToolError.self) { try host.database("other", of: owner) }
    }

    @Test func aTestHostKeepsDatabasesInMemory() throws {
        let owner = Owner(), host = try TestHost([owner]), other = try TestHost([owner])
        let database = try host.database("mirror", of: owner)
        database.context.insert(Before.Entry("one"))
        try database.context.save()
        #expect(database.url == nil)
        #expect(try host.database("mirror", of: owner) === database)
        #expect(try other.database("mirror", of: owner).counts().map(\.rows) == [0])
    }
}
