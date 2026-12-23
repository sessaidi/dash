@testable @_spi(DashHost) import DashKit
import Foundation
import SwiftData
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

/// Opening, updating, backing up and restoring the extensions' databases.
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
        for day in 0..<DatabaseFiles.keptBackups {
            try sql.run("INSERT INTO notes VALUES (?)", "day \(day)")
            try files.backUp(spec, of: "acme", now: start.addingTimeInterval(Double(day) * 86_400))
        }
        let oldest = try #require(files.backups(spec, of: "acme").last)
        #expect(try files.restore(oldest.url, spec, of: "acme", current: database))
        #expect(try sql.count("notes") == 1)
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

    @Test func erasingAnOwnedDatabaseLeavesACopyInTheTrash() throws {
        defer { cleanUp() }
        var trashed: [Int] = []
        let models = DatabaseSpec.owned("a", models: [Author.self, Book.self])
        let database = ExtensionDatabase(try files.open(models, of: "acme"))
        let author = Author("Ada"), book = Book("Notes")
        database.context.insert(author)
        database.context.insert(book)
        book.author = author
        try database.context.save()
        try files.erase(models, of: "acme", current: database) { trashed.append(try SQLDatabase(url: $0, readOnly: true).count("ZBOOK")) }
        #expect(database.counts().map(\.rows) == [0, 0])

        let sql = DatabaseSpec.owned("b", migrations: Self.notes)
        let notes = ExtensionDatabase(try files.open(sql, of: "acme"))
        try notes.sql?.run("INSERT INTO notes VALUES ('a')")
        try files.erase(sql, of: "acme", current: notes) { trashed.append(try SQLDatabase(url: $0, readOnly: true).count("notes")) }
        #expect(trashed == [1, 1])
        // Empty, and usable at once.
        try notes.sql?.run("INSERT INTO notes VALUES ('b')")
        #expect(notes.counts().map(\.rows) == [1])
    }

    @Test func nothingIsErasedWhenTheCopyFails() throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes)
        let database = ExtensionDatabase(try files.open(spec, of: "acme"))
        try database.sql?.run("INSERT INTO notes VALUES ('a')")
        #expect(throws: CancellationError.self) { try files.erase(spec, of: "acme", current: database) { _ in throw CancellationError() } }
        #expect(database.counts().map(\.rows) == [1])
    }
}
