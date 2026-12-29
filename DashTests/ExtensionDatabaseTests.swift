@testable import Dash
@_spi(DashHost) import DashKit
import Foundation
import SwiftData
import SwiftUI
import Testing

@Model final class ShelfBook {
    var title = ""
    init(_ title: String) { self.title = title }
}

@Model final class LedgerLine {
    var amount = 0
    init(_ amount: Int) { self.amount = amount }
}

/// `ShelfBook` with a property its old rows have no value for: SwiftData can't add it by itself.
enum Changed {
    @Model final class ShelfBook {
        var title = ""
        var pages: Int
        init(pages: Int) { self.pages = pages }
    }
}

/// The databases extensions declare, as Dash runs them: rows moving out of Dash.store at launch,
/// databases that can't be opened, and features reading what an extension shares.
@MainActor
struct ExtensionDatabaseTests {
    /// A plugin before (`models`) and after (`databases`) it keeps its own database.
    final class Shelf: DashExtension {
        let id = "shelf", name = "Shelf", systemImage = "books.vertical"
        let models: [any PersistentModel.Type]
        let databases: [DatabaseSpec]
        init(models: [any PersistentModel.Type] = [], databases: [DatabaseSpec] = []) {
            self.models = models
            self.databases = databases
        }
        func settingsView() -> AnyView { AnyView(EmptyView()) }
        func start(host: any ExtensionContext) {}
        func stop() {}
    }

    let folder = FileManager.default.temporaryDirectory.appending(path: "dash databases \(UUID().uuidString)", directoryHint: .isDirectory)
    var store: URL { folder.appending(path: "Dash.store") }
    var files: DatabaseFiles { DatabaseFiles(root: folder.appending(path: "Data", directoryHint: .isDirectory)) }
    var shared: SharedStore { SharedStore(store: store, files: files) }

    static let owned = DatabaseSpec.owned(models: [ShelfBook.self])

    /// What a launch does: prepares Dash.store for these extensions, opens it, then their databases.
    func launch(_ extensions: [any DashExtension], _ body: (ModelContext, DatabaseCenter) throws -> Void = { _, _ in }) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let container = try shared.open(models: [LedgerLine.self] + extensions.flatMap(\.models), extensions: extensions)
        let center = DatabaseCenter(files: files, shared: shared)
        await center.openAll(of: extensions)
        try body(container.mainContext, center)
        try container.mainContext.save()
    }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    func titles(_ center: DatabaseCenter, _ item: any DashExtension) throws -> [String] {
        try center.database("main", of: item).context.fetch(FetchDescriptor<ShelfBook>()).map(\.title).sorted()
    }

    // MARK: Leaving Dash.store

    @Test func aPluginsRowsMoveAndLeaveTheStoreOneLaunchLater() async throws {
        defer { cleanUp() }
        try await launch([Shelf(models: [ShelfBook.self])]) { context, _ in
            context.insert(ShelfBook("one"))
            context.insert(ShelfBook("two"))
            context.insert(LedgerLine(5))
        }
        #expect(shared.backups.isEmpty)

        // The update that declares a database: its rows are in it, and still in the store.
        let updated = Shelf(databases: [Self.owned])
        try await launch([updated]) { _, center in
            try #expect(titles(center, updated) == ["one", "two"])
            try center.database("main", of: updated).context.insert(ShelfBook("three"))
            try center.database("main", of: updated).context.save()
        }
        #expect(DatabaseFiles.storedEntities(store) == ["LedgerLine", "ShelfBook"])

        // The next launch drops them from the store, after copying it.
        try await launch([updated]) { context, center in
            try #expect(titles(center, updated) == ["one", "three", "two"])
            try #expect(context.fetch(FetchDescriptor<LedgerLine>()).map(\.amount) == [5])
        }
        #expect(DatabaseFiles.storedEntities(store) == ["LedgerLine"])
        let copy = try #require(shared.backups.first)
        try #expect(SQLDatabase(url: copy.url, readOnly: true).count("ZSHELFBOOK") == 2)

        // Nothing more to do from then on.
        try await launch([updated]) { _, center in try #expect(titles(center, updated).count == 3) }
        #expect(shared.backups.count == 1)
    }

    @Test func aPluginThatFailsToLoadDoesntLoseItsRows() async throws {
        defer { cleanUp() }
        try await launch([Shelf(models: [ShelfBook.self])]) { context, _ in context.insert(ShelfBook("one")) }
        // Launched without it: SwiftData drops its table, but the store was copied first.
        try await launch([])
        #expect(DatabaseFiles.storedEntities(store) == ["LedgerLine"])
        #expect(shared.backups.count == 1)
        // Back, with a database of its own: its rows come from the copy.
        let updated = Shelf(databases: [Self.owned])
        try await launch([updated]) { _, center in try #expect(titles(center, updated) == ["one"]) }
    }

    @Test func rowsStayInTheStoreWhileTheirDatabaseCantBeOpened() async throws {
        defer { cleanUp() }
        try await launch([Shelf(models: [ShelfBook.self])]) { context, _ in context.insert(ShelfBook("one")) }
        let updated = Shelf(databases: [Self.owned])
        try FileManager.default.createDirectory(at: files.folder(of: "shelf"), withIntermediateDirectories: true)
        try Data(String(repeating: "damaged ", count: 200).utf8).write(to: files.url(Self.owned, of: "shelf"))
        for _ in 0..<3 {
            try await launch([updated]) { _, center in
                #expect(center.failures["shelf/main"] != nil)
                #expect(throws: (any Error).self) { try center.database("main", of: updated) }
            }
        }
        try #expect(SQLDatabase(url: store, readOnly: true).count("ZSHELFBOOK") == 1)
    }

    @Test func aMoveThatFailsIsTriedAgain() async throws {
        defer { cleanUp() }
        try await launch([Shelf(models: [ShelfBook.self])]) { context, _ in context.insert(ShelfBook("one")) }
        let updated = Shelf(databases: [Self.owned])
        // Nowhere to write its database: as on a full disk.
        let place = files.folder(of: "shelf")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: place.path(percentEncoded: false))
        try await launch([updated]) { _, center in
            #expect(center.failures["shelf/main"] != nil)
            // Asking again doesn't make an empty one either.
            center.retry(updated)
            #expect(throws: (any Error).self) { try center.database("main", of: updated) }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: place.path(percentEncoded: false))
        try await launch([updated]) { _, center in try #expect(titles(center, updated) == ["one"]) }
    }

    @Test func nothingIsDroppedWhenTheStoreCantBeCopied() async throws {
        defer { cleanUp() }
        try await launch([Shelf(models: [ShelfBook.self])]) { context, _ in context.insert(ShelfBook("one")) }
        // A file where the copies go.
        try Data().write(to: URL(filePath: String(shared.backupsFolder.path(percentEncoded: false).dropLast())))
        #expect(throws: SharedStore.NotCopied.self) { try shared.open(models: [LedgerLine.self], extensions: []) }
        #expect(try SQLDatabase(url: store, readOnly: true).count("ZSHELFBOOK") == 1)
        // With rows that moved, it opens and keeps them another launch.
        let updated = Shelf(databases: [Self.owned])
        try await launch([updated])
        try await launch([updated])
        #expect(try SQLDatabase(url: store, readOnly: true).count("ZSHELFBOOK") == 1)
    }

    @Test func modelsThatCantTakeTheirOldRowsDontStopDash() async throws {
        defer { cleanUp() }
        try await launch([Shelf(models: [ShelfBook.self])]) { context, _ in context.insert(ShelfBook("one")) }
        let updated = Shelf(databases: [.owned(models: [Changed.ShelfBook.self])])
        try await launch([updated]) { _, center in #expect(center.failures["shelf/main"] != nil) }
        let copy = try #require(shared.backups.first)
        #expect(try SQLDatabase(url: copy.url, readOnly: true).count("ZSHELFBOOK") == 1)
        // The update that can read them gets them back.
        let fixed = Shelf(databases: [Self.owned])
        try await launch([fixed]) { _, center in try #expect(titles(center, fixed) == ["one"]) }
    }

    @Test func viewsTakeADatabaseThatOpensAfterThem() throws {
        defer { cleanUp() }
        let item = Shelf(databases: [Self.owned]), center = DatabaseCenter(files: files)
        nonisolated(unsafe) var changed = false
        let before = withObservationTracking { center.container(for: item) } onChange: { changed = true }
        #expect(before == nil)
        _ = try center.database("main", of: item)
        #expect(changed)
        #expect(center.container(for: item) != nil)
    }

    /// `@Query` on a store without the view's tables closes Dash at that store's next save, so an
    /// extension's views never get Dash's store in place of its database.
    func queriesShelves(_ host: ExtensionHost, _ item: any DashExtension) -> Bool {
        host.container(for: item).schema.entities.contains { $0.name == "ShelfBook" }
    }

    func makeHost(_ extensions: [any DashExtension] = []) throws -> ExtensionHost {
        try ExtensionHost(settings: AppSettings(defaults: UserDefaults(suiteName: "dash-tests-\(UUID())")!), extensions: extensions, inMemory: true)
    }

    @Test func aPluginLoadedWhileDashRunsHasItsDatabase() throws {
        let host = try makeHost(), item = Shelf(databases: [Self.owned])
        try host.addHotLoaded([item])
        // New, it arrives turned off: its views only need tables to query.
        #expect(queriesShelves(host, item))
        host.setEnabled(item, true)
        #expect(host.databases.container(for: item) != nil && queriesShelves(host, item))

        // A new build of one that was on, approved while Dash runs.
        let again = try makeHost(), rebuilt = Shelf(databases: [Self.owned])
        try again.addHotLoaded([rebuilt])
        #expect(again.isEnabled(rebuilt) && again.databases.container(for: rebuilt) != nil && queriesShelves(again, rebuilt))
    }

    @Test func anExtensionTurnedOnLaterHasItsDatabase() throws {
        let item = Shelf(databases: [Self.owned]), host = try makeHost([item])
        host.setEnabled(item, false)
        #expect(host.databases.container(for: item) == nil && queriesShelves(host, item))
        host.setEnabled(item, true)
        #expect(host.databases.container(for: item) != nil && queriesShelves(host, item))
    }

    @Test func viewsOfADatabaseThatCantOpenQueryAnEmptyOne() throws {
        let host = try makeHost(), item = Shelf(databases: [Self.owned])
        // Without a database of its own, an extension's rows are in Dash's store.
        #expect(host.container(for: Shelf()) === host.container)
        let empty = host.container(for: item)
        #expect(empty !== host.container && queriesShelves(host, item))
        // One store for every redraw.
        #expect(host.container(for: item) === empty)
        try #expect(empty.mainContext.fetchCount(FetchDescriptor<ShelfBook>()) == 0)
    }

    @Test func aModelStillInTheStoreIsNotDeclaredTwice() async throws {
        defer { cleanUp() }
        let both = Shelf(models: [ShelfBook.self], databases: [Self.owned])
        try await launch([Shelf(models: [ShelfBook.self])]) { context, _ in context.insert(ShelfBook("one")) }
        try await launch([both]) { _, center in try #expect(titles(center, both) == ["one"]) }
    }

    @Test func aStoreThatIsOpenLosesNothing() async throws {
        defer { cleanUp() }
        try await launch([Shelf(models: [ShelfBook.self])]) { context, _ in context.insert(ShelfBook("one")) }
        let updated = Shelf(databases: [Self.owned])
        try await launch([updated])
        // A plugin installed while Dash runs: the rows that moved leave at the next launch, not now.
        #expect(try shared.open(models: [LedgerLine.self], extensions: [updated], atLaunch: false).schema.entities.map(\.name).sorted() == ["LedgerLine", "ShelfBook"])
        #expect(try shared.open(models: [LedgerLine.self], extensions: [updated]).schema.entities.map(\.name) == ["LedgerLine"])
    }

    // MARK: The center

    static let notes = [SQLMigration(1, "CREATE TABLE notes(title TEXT)")]

    @Test func aRestoredCopyOpensADatabaseThatFailed() async throws {
        defer { cleanUp() }
        let spec = DatabaseSpec.owned(migrations: Self.notes), item = Shelf(databases: [spec])
        let first = DatabaseCenter(files: files)
        try first.database("main", of: item).sql?.run("INSERT INTO notes VALUES ('kept')")
        try await first.backUp(spec, of: item)
        #expect(first.status(of: item).first?.backups.count == 1)

        let damaged = Shelf(databases: [.owned("other", migrations: Self.notes)])
        let other = damaged.databases[0]
        try FileManager.default.copyItem(at: files.backups(spec, of: "shelf")[0].url,
                                         to: files.folder(of: "shelf").appending(path: "Backups/other-2026-01-02-030405Z-manual.sqlite"))
        try Data(String(repeating: "damaged ", count: 200).utf8).write(to: files.url(other, of: "shelf"))
        let center = DatabaseCenter(files: files)
        await center.openAll(of: [damaged])
        let status = try #require(center.status(of: damaged).first)
        #expect(status.failure != nil)
        try await center.restore(try #require(status.backups.first), other, of: damaged)
        #expect(center.failures.isEmpty)
        #expect(center.status(of: damaged).first?.rows == 1)
    }

    @Test func unsavedChangesAreInAnExport() async throws {
        defer { cleanUp() }
        let item = Shelf(databases: [Self.owned]), center = DatabaseCenter(files: files)
        try center.database("main", of: item).context.insert(ShelfBook("just typed"))
        let destination = folder.appending(path: "export.sqlite")
        try await center.export(Self.owned, of: item, to: destination)
        try #expect(SQLDatabase(url: destination, readOnly: true).count("ZSHELFBOOK") == 1)
    }

    @Test func aHostHandsOutDatabasesAndReaders() async throws {
        let item = Shelf(databases: [Self.owned])
        let host = try ExtensionHost(settings: AppSettings(defaults: UserDefaults(suiteName: "dash-tests-\(UUID())")!), extensions: [item], inMemory: true)
        let database = try host.database(of: item)
        #expect(database.url == nil)
        try #expect(host.database("main", of: item) === database)
        // Its views query its own database; others query Dash's.
        #expect(host.container(for: item) === database.container)
        #expect(host.container(for: nil) === host.container)
        #expect(throws: ToolError.self) { try host.database("nothing", of: item) }
        #expect(host.reading("shelf", versions: 1...1) == nil)
        database.context.insert(ShelfBook("one"))
        #expect(host.databases.status(of: item).first?.rows == 1)
        try await host.databases.erase(Self.owned, of: item)
        #expect(host.databases.status(of: item).first?.rows == 0)
    }

    @Test func readersShareOneConnectionPerDatabase() throws {
        defer { cleanUp() }
        let item = Shelf(databases: [.owned(migrations: Self.notes, exports: ["notes"])]), center = DatabaseCenter(files: files)
        try center.database("main", of: item).sql?.run("INSERT INTO notes VALUES ('a')")
        let reader = try #require(center.reading(item.databases[0], of: item, models: [], versions: 1...1))
        #expect(center.reading(item.databases[0], of: item, models: [], versions: 1...1) === reader)
        try center.database("main", of: item).sql?.run("INSERT INTO notes VALUES ('b')")
        try #expect(reader.sql?.count("notes") == 2)
        #expect(center.reading(item.databases[0], of: item, models: [], versions: 2...2) == nil)
    }

    @Test func anIntegrationsOldTablesGoOnceItsMirrorIsOpen() throws {
        defer { cleanUp() }
        let ingest = folder.appending(path: "Ingest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: ingest, withIntermediateDirectories: true)
        for name in ["shelf.store", "shelf.store-wal", "other.store"] { try Data("x".utf8).write(to: ingest.appending(path: name)) }
        let center = DatabaseCenter(files: files, formerMirrors: ingest)
        let owned = Shelf(databases: [Self.owned]), mirrored = Shelf(databases: [.mirror(models: [ShelfBook.self])])
        _ = try center.database("main", of: owned)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ingest.path(percentEncoded: false)).count == 3)
        _ = try center.database("mirror", of: mirrored)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ingest.path(percentEncoded: false)) == ["other.store"])
    }

    // MARK: DashQL

    @Test func sharedSQLTablesCanBeQueried() async throws {
        let item = Shelf(databases: [.owned(migrations: [SQLMigration(1, """
            CREATE TABLE loans(book TEXT, days INTEGER); CREATE TABLE private(note TEXT);
            INSERT INTO loans VALUES ('one', 3), ('two', 12);
            """)], exports: ["loans"])])
        let host = try ExtensionHost(settings: AppSettings(defaults: UserDefaults(suiteName: "dash-tests-\(UUID())")!), extensions: [item], inMemory: true)
        #expect(DashQL.datasets(of: item, host: host).map(\.name) == ["shelf_loans"])
        let result = try await DashQL.engine(host: host).run("from shelf_loans | where days > 5 | select book")
        #expect(result.json["rows"]?.array?.first?["book"]?.string == "two" || result.json.jsonString().contains("two"))
        #expect(!result.json.jsonString().contains("one"))
    }

    // MARK: Knowledge

    @Test func theGraphMovesToItsPlaceWithItsContent() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let former = folder.appending(path: "knowledge.sqlite")
        do {
            let store = try KnowledgeStore(url: former)
            try await store.upsert([KnowledgeNode(id: "repo:/r", kind: "repo", name: "r")])
            try await store.setSummary("repo:/r", "Understood.")
            // As before DashKit 2.8: no version of its tables.
            try await store.exec("PRAGMA user_version = 0")
        }
        let knowledge = KnowledgeExtension(), center = DatabaseCenter(files: files, formerFiles: ["knowledge/graph": former])
        await center.openAll(of: [knowledge])
        #expect(center.failures.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: former.path(percentEncoded: false)))
        let store = try KnowledgeStore(try #require(center.database("graph", of: knowledge).sql))
        try await store.prepare()
        #expect(try await store.node("repo:/r")?.summary == "Understood.")
        #expect(try await store.search("understood").map(\.id) == ["repo:/r"])
        #expect(files.backups(knowledge.databases[0], of: "knowledge").count == 1)
        // Emptied, then started again: everything it searches with is made again.
        try await files.erase(knowledge.databases[0], of: "knowledge", current: center.database("graph", of: knowledge)) { _ in }
        try await store.prepare()
        try await store.upsert([KnowledgeNode(id: "repo:/new", kind: "repo", name: "fresh")])
        #expect(try await store.search("fresh").map(\.id) == ["repo:/new"])
    }
}
