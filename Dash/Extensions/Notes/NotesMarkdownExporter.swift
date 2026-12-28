import Foundation

/// Writes every note out as a folder of Markdown in the layout the notes folder had: a note is
/// `Title.md`, its sub-notes are in `Title/`, a folder is a folder, and `.dash/order.json` and
/// `.dash/views/*.json` keep the order and the views. The result imports again as the same notes,
/// and any editor can open it. Files keep the notes' dates.
struct NotesMarkdownExporter {
    let database: NotesDatabase

    struct Report: Equatable {
        var notes = 0
        var folders = 0
        var views = 0
    }

    enum Failure: LocalizedError, Equatable {
        case notEmpty
        case incomplete(written: Int, notes: Int)

        var errorDescription: String? {
            switch self {
            case .notEmpty: "Export into a new or empty folder: this one already has files."
            case .incomplete(let written, let notes): "Only \(written) of \(notes) notes were written; the export isn't complete."
            }
        }
    }

    /// A name every file system takes, and no other file's or folder's in the same folder:
    /// characters a path can't have become "-", leading dots "_" (no hidden files, no "." or
    /// ".."), at most 252 bytes (with ".md", what a file name can be), and "Name 2", "Name 3"…
    /// when another one here is the same as
    /// macOS compares them (ignoring case, as Unicode folds it, and Unicode form). A name takes
    /// both "Name" and "Name.md" (a note is the file, its sub-notes the folder).
    static func fileName(_ title: String, taken: inout Set<String>) -> String {
        // Control characters only: joiners and variation selectors are part of emoji.
        var base = NotesStore.fileName(title).unicodeScalars.map { $0.properties.generalCategory == .control ? "-" : String($0) }.joined()
        let dots = base.prefix { $0 == "." }.count
        base = String(repeating: "_", count: dots) + base.dropFirst(dots)
        func fitted(_ name: String, leaving room: Int) -> String {
            var name = name
            while name.utf8.count > 252 - room { name.removeLast() }
            return name.trimmingCharacters(in: .whitespaces)
        }
        base = fitted(base, leaving: 0)
        if base.isEmpty { base = "Untitled" }
        func key(_ name: String) -> String {
            name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
        }
        var name = base, number = 2
        while taken.contains(key(name)) || taken.contains(key(name + ".md")) {
            name = "\(fitted(base, leaving: " \(number)".utf8.count)) \(number)"
            number += 1
        }
        taken.insert(key(name))
        taken.insert(key(name + ".md"))
        return name
    }

    /// Writes into `folder`, which must not exist yet or be empty.
    @discardableResult
    func export(to folder: URL) throws -> Report {
        let manager = FileManager.default
        if manager.fileExists(atPath: folder.path(percentEncoded: false)),
           !(try manager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))).isEmpty {
            throw Failure.notEmpty
        }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var report = Report()
        var order: [String: [String]] = [:]
        let top = try write(parent: nil, into: folder, path: "", order: &order, report: &report)
        // Counted again on disk: a note that didn't make it is an error, not a smaller export.
        // Files only: a note's sub-notes folder can end in ".md" too.
        let written = (manager.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "md" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }.count
        guard written == report.notes else { throw Failure.incomplete(written: written, notes: report.notes) }

        let dash = folder.appending(path: ".dash", directoryHint: .isDirectory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if !order.isEmpty {
            try manager.createDirectory(at: dash, withIntermediateDirectories: true)
            try encoder.encode(order).write(to: dash.appending(path: "order.json"), options: .atomic)
        }
        // As Notes writes view files.
        let viewEncoder = JSONEncoder()
        viewEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        for (key, json) in try database.views() {
            guard var file = try? JSONDecoder().decode(NoteCollectionFile.self, from: Data(json.utf8)) else { continue }
            let collection: NoteCollection
            if key == NotesDatabase.collectionID(nil) {
                collection = .all
            } else if let name = top.first(where: { NotesDatabase.collectionID($0.key) == key })?.value {
                collection = .folder(name)
            } else {
                continue
            }
            file.collection = collection.id
            file.name = collection.name
            file.folder = collection.folder
            let views = dash.appending(path: "views", directoryHint: .isDirectory)
            try manager.createDirectory(at: views, withIntermediateDirectories: true)
            try viewEncoder.encode(file).write(to: views.appending(path: collection.fileName + ".json"), options: .atomic)
            report.views += 1
        }
        return report
    }

    /// One level: each note as `Name.md` (its sub-notes in `Name/`), each folder as `Name/`.
    /// Nothing is ever written over. Returns the names it gave, by id.
    @discardableResult
    private func write(parent: NoteID?, into directory: URL, path: String, order: inout [String: [String]], report: inout Report) throws -> [NoteID: String] {
        let children = try database.children(of: parent)
        guard !children.isEmpty else { return [:] }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var names: [String] = []
        var given: [NoteID: String] = [:]
        var taken: Set<String> = []
        for child in children {
            let name = Self.fileName(child.title, taken: &taken)
            names.append(name)
            given[child.id] = name
            let below = directory.appending(path: name, directoryHint: .isDirectory)
            if child.kind == .note {
                let file = directory.appending(path: "\(name).md")
                let text = child.frontMatter + child.body
                try Data(text.utf8).write(to: file, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.modificationDate: child.modified, .creationDate: child.created],
                                                      ofItemAtPath: file.path(percentEncoded: false))
                report.notes += 1
            } else {
                try FileManager.default.createDirectory(at: below, withIntermediateDirectories: true)
                report.folders += 1
            }
            try write(parent: child.id, into: below, path: path.isEmpty ? name : "\(path)/\(name)", order: &order, report: &report)
        }
        order[path] = names
        return given
    }
}
