@_spi(DashHost) import DashKit
import Foundation
import Testing
@testable import Dash

extension NotesDatabase {
    /// A notes database in memory, migrated as Dash would (tests).
    static func inMemory() throws -> NotesDatabase {
        let sql = try SQLDatabase(url: nil)
        try sql.migrate(NotesDatabase.migrations)
        return NotesDatabase(sql)
    }
}

/// The notes database (schema v1), in memory: the tree, positions, unique titles, bodies,
/// properties, links, deletion, views and import bookkeeping.
struct NotesDatabaseTests {
    private func database() throws -> NotesDatabase { try NotesDatabase.inMemory() }

    // MARK: Schema and tree

    @Test func aNewDatabaseIsAtSchemaVersionOne() throws {
        let db = try database()
        #expect(try db.sql.version == NotesDatabase.schemaVersion)
        let tables = try db.sql.rows("SELECT name FROM sqlite_master WHERE type IN ('table', 'view')").compactMap { $0.string("name") }
        for table in ["nodes", "properties", "links", "revisions", "collection_views", "import_sources", "meta", "nodes_fts"] {
            #expect(tables.contains(table), "missing \(table)")
        }
    }

    @Test func aNoteKeepsWhatItWasGiven() throws {
        let db = try database()
        let created = Date(timeIntervalSince1970: 1_700_000_000.25)
        let modified = Date(timeIntervalSince1970: 1_700_000_100.5)
        let id = NoteID()
        let note = try db.insert(title: "Plan", body: "# Plan\n\nShip the refund flow.\n", frontMatter: "---\n# owned by a script\nstatus: Open\n---\n",
                                 created: created, modified: modified, id: id)
        let read = try #require(try db.record(id))
        #expect(read == note)
        #expect(read.kind == .note && read.parentID == nil && read.title == "Plan" && read.version == 1 && read.deleted == nil)
        #expect(read.body == "# Plan\n\nShip the refund flow.\n" && read.frontMatter == "---\n# owned by a script\nstatus: Open\n---\n")
        #expect(try db.properties(of: id) == [NoteProperty("status", .text("Open"))])
        #expect(abs(read.created.timeIntervalSince(created)) < 0.001 && abs(read.modified.timeIntervalSince(modified)) < 0.001)
        #expect(read.preview == "Ship the refund flow.")
        #expect(try db.record(NoteID()) == nil)
    }

    @Test func titlesAreUniqueAmongSiblingsIgnoringCase() throws {
        let db = try database()
        #expect(try db.insert(title: "Plan").title == "Plan")
        #expect(try db.insert(title: "Plan").title == "Plan 2")
        #expect(try db.insert(title: "plan").title == "plan 3")
        #expect(try db.insert(title: "  ").title == "Untitled")
        let folder = try db.insert(.folder, title: "Projects")
        #expect(try db.insert(title: "Plan", in: folder.id).title == "Plan")
        #expect(throws: NotesDatabase.Failure.titleTaken("PLAN")) { try db.insert(title: "PLAN", uniquing: false) }
    }

    @Test func siblingsKeepTheirPositions() throws {
        let db = try database()
        for title in ["A", "B", "C"] { try db.insert(title: title) }
        try db.insert(title: "D", at: 1)
        try db.insert(title: "E", at: 0)
        try db.insert(title: "F", at: 99)
        let children = try db.children(of: nil)
        #expect(children.map(\.title) == ["E", "A", "D", "B", "C", "F"])
        #expect(children.map(\.position) == Array(0..<6))
    }

    @Test func aPathNamesTheAncestors() throws {
        let db = try database()
        let meetings = try db.insert(.folder, title: "Meetings")
        let plan = try db.insert(title: "Plan", in: meetings.id)
        let step = try db.insert(title: "Step", in: plan.id)
        #expect(try db.path(of: step.id) == ["Meetings", "Plan"])
        #expect(try db.path(of: meetings.id) == [])
        #expect(try db.children(of: plan.id).map(\.id) == [step.id])
        #expect(Set(try db.allRecords().map(\.id)) == [meetings.id, plan.id, step.id])
        #expect(throws: NotesDatabase.Failure.notFound) { try db.insert(title: "Orphan", in: NoteID()) }
    }

    // MARK: Rename and move

    @Test func aRenameKeepsTitlesUnique() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan", created: .distantPast)
        try db.insert(title: "Roadmap")
        #expect(throws: NotesDatabase.Failure.titleTaken("roadmap")) { try db.rename(plan.id, to: "roadmap") }
        #expect(try db.rename(plan.id, to: "plan").title == "plan")
        let renamed = try db.rename(plan.id, to: "  Ship  ")
        #expect(renamed.title == "Ship" && renamed.modified > plan.modified && renamed.position == plan.position)
        #expect(try db.rename(plan.id, to: " ").title == "Ship")
        #expect(throws: NotesDatabase.Failure.notFound) { try db.rename(NoteID(), to: "Other") }
    }

    @Test func aMoveRenumbersBothLevelsAndTakesTheSubNotes() throws {
        let db = try database()
        let a = try db.insert(title: "A")
        let b = try db.insert(title: "B")
        try db.insert(title: "C")
        let folder = try db.insert(.folder, title: "F")
        try db.insert(title: "X", in: folder.id)
        try db.insert(title: "Y", in: folder.id)
        let sub = try db.insert(title: "Sub", in: b.id)
        try db.move(b.id, to: folder.id, at: 1)
        #expect(try db.children(of: folder.id).map(\.title) == ["X", "B", "Y"])
        #expect(try db.children(of: nil).map(\.title) == ["A", "C", "F"])
        #expect(try db.children(of: nil).map(\.position) == [0, 1, 2])
        #expect(try db.path(of: sub.id) == ["F", "B"])
        // Within its own level.
        try db.move(a.id, to: nil, at: 2)
        #expect(try db.children(of: nil).map(\.title) == ["C", "F", "A"])
        try db.move(a.id, to: nil, at: -5)
        #expect(try db.children(of: nil).map(\.title) == ["A", "C", "F"])
    }

    @Test func aMoveRefusesItsOwnSubtreeAndATakenTitle() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan")
        let step = try db.insert(title: "Step", in: plan.id)
        #expect(throws: NotesDatabase.Failure.insideItself) { try db.move(plan.id, to: step.id, at: 0) }
        #expect(throws: NotesDatabase.Failure.insideItself) { try db.move(plan.id, to: plan.id, at: 0) }
        let other = try db.insert(.folder, title: "Other")
        try db.insert(title: "plan", in: other.id)
        #expect(throws: NotesDatabase.Failure.titleTaken("Plan")) { try db.move(plan.id, to: other.id, at: 0) }
        #expect(throws: NotesDatabase.Failure.notFound) { try db.move(plan.id, to: NoteID(), at: 0) }
        #expect(try db.record(plan.id)?.parentID == nil)
    }

    // MARK: Bodies and links

    @Test func savingABodyBumpsItsVersionPreviewAndLinks() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan", body: "See [[Roadmap]].\n", created: .distantPast)
        #expect(try db.links(from: plan.id) == ["Roadmap"])
        #expect(try db.backlinks(to: "roadmap") == [plan.id])
        let saved = try db.updateBody(plan.id, "# Plan\n\nNow [[Ship|ship it]] and [[Ship#Steps]].\n")
        #expect(saved.version == 2 && saved.modified > plan.modified)
        #expect(saved.body == "# Plan\n\nNow [[Ship|ship it]] and [[Ship#Steps]].\n")
        #expect(saved.preview == "Now [[Ship|ship it]] and [[Ship#Steps]].")
        #expect(try db.links(from: plan.id) == ["Ship"])
        #expect(try db.backlinks(to: "Roadmap").isEmpty)
        #expect(try db.backlinks(to: "SHIP") == [plan.id])
    }

    @Test func aSaveAgainstAnOlderVersionIsAConflict() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan", body: "v1")
        try db.updateBody(plan.id, "v2", expectedVersion: 1)
        #expect(throws: NotesDatabase.Failure.versionConflict(expected: 1, actual: 2)) {
            try db.updateBody(plan.id, "stale edit", expectedVersion: 1)
        }
        #expect(try db.record(plan.id)?.body == "v2")
        #expect(throws: NotesDatabase.Failure.notFound) { try db.updateBody(NoteID(), "x") }
    }

    @Test func fullTextSearchFollowsTitlesAndBodies() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan", body: "Ship the refund flow.")
        func matches(_ text: String) throws -> [String] {
            try db.sql.rows("SELECT id FROM nodes_fts WHERE nodes_fts MATCH ?", "\"\(text)\"").compactMap { $0.string("id") }
        }
        #expect(try matches("efun") == [plan.id.description])
        try db.updateBody(plan.id, "Nothing here.")
        #expect(try matches("efun").isEmpty)
        try db.rename(plan.id, to: "Quarterly roadmap")
        #expect(try matches("terly") == [plan.id.description])
    }

    // MARK: Properties

    @Test func propertiesAreReadFromTheFrontMatterInOrder() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan", frontMatter: "---\nstatus: Open\ntags: [api, \"b, c\"]\nnote:\n---\n")
        #expect(try db.properties(of: plan.id) == [NoteProperty("status", .text("Open")), NoteProperty("tags", .list(["api", "b, c"])),
                                                   NoteProperty("note", .text(""))])
        let other = try db.insert(title: "Other")
        #expect(try db.properties(of: other.id).isEmpty)
    }

    @Test func settingOnePropertyChangesOnlyItsLines() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan", body: "Body\n", frontMatter: "---\n# kept\nstatus: Open\nowner: Ada\ntags: [api]\n---\n")
        try db.setProperty("status", .text("Done"), of: plan.id)
        try db.setProperty("owner", nil, of: plan.id)
        try db.setProperty("tags", .list([]), of: plan.id)
        let saved = try db.setProperty("due", .text("2026-12-31"), of: plan.id)
        #expect(saved.frontMatter == "---\n# kept\nstatus: Done\ndue: 2026-12-31\n---\n" && saved.body == "Body\n")
        #expect(try db.properties(of: plan.id) == [NoteProperty("status", .text("Done")), NoteProperty("due", .text("2026-12-31"))])
        #expect(saved.version == 5)
        // A note without front matter gets a block; removing its last key takes it away.
        let bare = try db.insert(title: "Bare", body: "---\nA rule, not front matter.\n---\n")
        let set = try db.setProperty("status", .text("Open"), of: bare.id)
        #expect(set.frontMatter == "---\nstatus: Open\n---\n" && set.body == "---\nA rule, not front matter.\n---\n")
        #expect(try db.setProperty("status", nil, of: bare.id).frontMatter.isEmpty)
        #expect(throws: NotesDatabase.Failure.notFound) { try db.setProperty("status", .text("x"), of: NoteID()) }
    }

    // MARK: Deleting

    @Test func deletingANoteTakesItsSubNotesAndFreesItsTitle() throws {
        let db = try database()
        let a = try db.insert(title: "A")
        let plan = try db.insert(title: "Plan", body: "See [[A]]")
        let step = try db.insert(title: "Step", in: plan.id)
        let c = try db.insert(title: "C")
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        try db.softDelete(plan.id, at: when)
        #expect(try db.children(of: nil).map(\.id) == [a.id, c.id])
        #expect(try db.children(of: nil).map(\.position) == [0, 1])
        #expect(Set(try db.allRecords().map(\.id)) == [a.id, c.id])
        #expect(try db.record(plan.id)?.deleted == when && (try db.record(step.id)?.deleted) == when)
        #expect(try db.backlinks(to: "A").isEmpty)
        #expect(try db.insert(title: "Plan").title == "Plan")
        #expect(throws: NotesDatabase.Failure.notFound) { try db.softDelete(plan.id) }
        #expect(throws: NotesDatabase.Failure.notFound) { try db.updateBody(step.id, "x") }
    }

    // MARK: Views and bookkeeping

    @Test func collectionViewsAreKeptByCollection() throws {
        let db = try database()
        let folder = try db.insert(.folder, title: "Meetings")
        #expect(NotesDatabase.collectionID(nil) == "all-notes")
        #expect(NotesDatabase.collectionID(folder.id) == "node:\(folder.id)")
        #expect(try db.view(NotesDatabase.collectionID(folder.id)) == nil)
        try db.setView(#"{"current":"board"}"#, for: NotesDatabase.collectionID(folder.id))
        try db.setView(#"{"current":"table"}"#, for: "all-notes")
        try db.setView(#"{"current":"table","views":{}}"#, for: NotesDatabase.collectionID(folder.id))
        #expect(try db.view(NotesDatabase.collectionID(folder.id)) == #"{"current":"table","views":{}}"#)
        #expect(try db.views() == ["all-notes": #"{"current":"table"}"#, "node:\(folder.id)": #"{"current":"table","views":{}}"#])
    }

    @Test func importBookkeepingRemembersSourcesAndMeta() throws {
        let db = try database()
        #expect(try db.meta("import.manifest") == nil)
        try db.setMeta("import.manifest", "abc")
        try db.setMeta("import.manifest", "def")
        #expect(try db.meta("import.manifest") == "def")

        let plan = try db.insert(title: "Plan")
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        try db.recordImportSource(path: "Projects/Plan.md", sha256: "aa11", node: plan.id, version: 1, at: when)
        try db.recordImportSource(path: "A.md", sha256: "bb22", node: nil, version: 1, at: when)
        let source = NoteImportSource(path: "Projects/Plan.md", sha256: "aa11", nodeID: plan.id, version: 1, imported: when)
        #expect(try db.importSource("Projects/Plan.md") == source)
        #expect(try db.importSources().map(\.path) == ["A.md", "Projects/Plan.md"])
        try db.recordImportSource(path: "Projects/Plan.md", sha256: "cc33", node: plan.id, version: 2, at: when)
        #expect(try db.importSource("Projects/Plan.md")?.sha256 == "cc33")
        // A purged note leaves its source without a node.
        try db.sql.run("DELETE FROM nodes WHERE id = ?", plan.id)
        #expect(try db.importSource("Projects/Plan.md")?.nodeID == nil)
        #expect(try db.importSource("Missing.md") == nil)
    }

    @Test func replacingAllOfANotesContentIsOneVersion() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan", body: "v1 [[A]]", frontMatter: "---\nstatus: Open\n---\n")
        let parts = NoteMarkdownParts(frontMatter: "---\n# note\ntags: [x]\n---\n", body: "v2 [[B]]")
        let saved = try db.replaceContent(plan.id, with: parts, expectedVersion: 1)
        #expect(saved.version == 2 && saved.body == "v2 [[B]]" && saved.frontMatter == parts.frontMatter && saved.preview == "v2 [[B]]")
        #expect(try db.properties(of: plan.id) == parts.properties && db.links(from: plan.id) == ["B"])
        #expect(throws: NotesDatabase.Failure.versionConflict(expected: 1, actual: 2)) {
            try db.replaceContent(plan.id, with: parts, expectedVersion: 1)
        }
    }

    // MARK: Recently Deleted

    @Test func deletedNotesAreListedAndRestoredWithTheirSubNotes() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan")
        let step = try db.insert(title: "Step", in: plan.id)
        let detail = try db.insert(title: "Detail", in: step.id)
        let early = Date(timeIntervalSince1970: 1_800_000_000), late = early.addingTimeInterval(60)
        try db.softDelete(detail.id, at: early)
        try db.softDelete(plan.id, at: late)
        // Each deletion once, newest first: Plan (with Step), and Detail deleted before it.
        #expect(try db.recentlyDeleted().map(\.id) == [plan.id, detail.id])

        let restored = try db.restore(plan.id)
        #expect(try restored.deleted == nil && db.record(step.id)?.deleted == nil)
        #expect(try db.record(detail.id)?.deleted == early)
        #expect(try db.children(of: nil).map(\.title) == ["Plan"])
        // Its parent is back: it returns under it.
        try db.restore(detail.id)
        #expect(try db.record(detail.id)?.parentID == step.id)
        #expect(throws: NotesDatabase.Failure.notFound) { try db.restore(detail.id) }
    }

    @Test func aRestoredNoteWhoseParentIsGoneComesBackAtTheTopUnderAFreeTitle() throws {
        let db = try database()
        let plan = try db.insert(title: "Plan")
        let step = try db.insert(title: "Step", in: plan.id)
        try db.softDelete(step.id, at: Date(timeIntervalSince1970: 1_800_000_000))
        try db.softDelete(plan.id, at: Date(timeIntervalSince1970: 1_800_000_060))
        try db.insert(title: "Step")
        let back = try db.restore(step.id)
        #expect(back.parentID == nil && back.title == "Step 2" && back.position == 1)
    }

    @Test func deletedNotesArePurgedAfterTheirTime() throws {
        let db = try database()
        let old = try db.insert(title: "Old")
        let child = try db.insert(title: "Child", in: old.id)
        let recent = try db.insert(title: "Recent")
        try db.insert(title: "Live")
        try db.softDelete(old.id, at: Date(timeIntervalSince1970: 1_000))
        try db.softDelete(recent.id, at: Date(timeIntervalSince1970: 5_000))
        #expect(try db.purgeDeleted(before: Date(timeIntervalSince1970: 2_000)) == 2)
        #expect(try db.record(old.id) == nil && db.record(child.id) == nil && db.record(recent.id) != nil)
        #expect(try db.children(of: nil).map(\.title) == ["Live"])
    }

    @Test func aRestoredNoteGoesBackToItsPlace() throws {
        let db = try database()
        for title in ["A", "B", "C", "D"] { try db.insert(title: title) }
        let b = try #require(try db.children(of: nil).first { $0.title == "B" })
        try db.softDelete(b.id)
        #expect(try db.children(of: nil).map(\.title) == ["A", "C", "D"])
        try db.restore(b.id)
        #expect(try db.children(of: nil).map(\.title) == ["A", "B", "C", "D"])
    }
}
