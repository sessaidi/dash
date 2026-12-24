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

        var errorDescription: String? { "Export into a new or empty folder: this one already has files." }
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
        try write(parent: nil, into: folder, path: "", order: &order, report: &report)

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
        let top = try database.children(of: nil)
        for (key, json) in try database.views() {
            guard var file = try? JSONDecoder().decode(NoteCollectionFile.self, from: Data(json.utf8)) else { continue }
            let collection: NoteCollection
            if key == NotesDatabase.collectionID(nil) {
                collection = .all
            } else if let node = top.first(where: { NotesDatabase.collectionID($0.id) == key }) {
                collection = .folder(NotesStore.fileName(node.title))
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
    private func write(parent: NoteID?, into directory: URL, path: String, order: inout [String: [String]], report: inout Report) throws {
        let children = try database.children(of: parent)
        guard !children.isEmpty else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var names: [String] = []
        for child in children {
            let name = NotesStore.fileName(child.title)
            names.append(name)
            let below = directory.appending(path: name, directoryHint: .isDirectory)
            if child.kind == .note {
                let file = directory.appending(path: "\(name).md")
                let text = NoteMarkdownCodec.encode(NoteMarkdownParts(properties: try database.properties(of: child.id),
                                                                      extraFrontMatter: child.extraFrontMatter, body: child.body))
                try Data(text.utf8).write(to: file, options: .atomic)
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
    }
}
