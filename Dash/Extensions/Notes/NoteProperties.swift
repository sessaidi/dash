import Foundation

/// A note's front matter: the `---` block at the top of its Markdown, read and written in place.
/// Keys keep their order, unknown keys and the body stay as they are, so a note edited from a
/// view is still the same file in any other editor.
struct NoteFrontMatter: Equatable {
    enum Value: Equatable {
        case text(String)
        case list([String])

        var text: String {
            switch self {
            case .text(let value): value
            case .list(let values): values.joined(separator: ", ")
            }
        }

        var items: [String] {
            switch self {
            case .text(let value): value.isEmpty ? [] : [value]
            case .list(let values): values
            }
        }
    }

    private(set) var entries: [(key: String, value: Value)] = []

    static func == (a: NoteFrontMatter, b: NoteFrontMatter) -> Bool {
        a.entries.map(\.key) == b.entries.map(\.key) && a.entries.map(\.value) == b.entries.map(\.value)
    }

    var isEmpty: Bool { entries.isEmpty }

    subscript(key: String) -> Value? {
        entries.first { $0.key == key }?.value
    }

    /// Sets a value (appended when the key is new); nil, an empty text or an empty list removes it.
    mutating func set(_ key: String, _ value: Value?) {
        let empty = value.map { $0.items.isEmpty } ?? true
        if let index = entries.firstIndex(where: { $0.key == key }) {
            if empty { entries.remove(at: index) } else { entries[index].value = value! }
        } else if !empty {
            entries.append((key, value!))
        }
    }

    /// The front matter and the body after it. A file without front matter has an empty one.
    /// Windows line endings are read as plain ones, so a CRLF file's block is still found.
    static func parse(_ source: String) -> (frontMatter: NoteFrontMatter, body: String) {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let end = closingLine(lines) else { return (NoteFrontMatter(), source) }
        var matter = NoteFrontMatter()
        var index = 1
        while index < end {
            let line = lines[index]
            index += 1
            guard let key = keyName(line), let colon = line.firstIndex(of: ":") else { continue }
            let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // `[[Link]]` is a link, not a list.
            if raw.hasPrefix("[") && raw.hasSuffix("]") && !raw.hasPrefix("[[") {
                matter.entries.append((key, .list(Self.items(String(raw.dropFirst().dropLast())))))
            } else if raw.isEmpty {
                // A YAML block list on the next lines: "  - value".
                var items: [String] = []
                while index < end, let item = lines[index].trimmingCharacters(in: .whitespaces).firstMatch(of: /^-\s+(.*)$/) {
                    items.append(Self.unquoted(String(item.output.1)))
                    index += 1
                }
                matter.entries.append((key, items.isEmpty ? .text("") : .list(items)))
            } else {
                matter.entries.append((key, .text(Self.unquoted(raw))))
            }
        }
        return (matter, lines[(end + 1)...].joined(separator: "\n"))
    }

    /// The source with this front matter in front of `body` (none at all when it's empty).
    func render(body: String) -> String {
        guard !entries.isEmpty else { return body }
        return "---\n" + entries.map { Self.line($0.key, $0.value) }.joined(separator: "\n") + "\n---\n" + body
    }

    /// `source` with `key` set to `value` (nil removes it). Only that key's lines change: other
    /// lines (comments, nested maps, block text Dash doesn't model) and the line endings stay as
    /// they were, since another editor may own them.
    static func setting(_ key: String, _ value: Value?, in source: String) -> String {
        let crlf = source.contains("\r\n")
        let text = crlf ? source.replacingOccurrences(of: "\r\n", with: "\n") : source
        var lines = text.components(separatedBy: "\n")
        let replacement = value.flatMap { $0.items.isEmpty ? nil : [line(key, $0)] } ?? []
        let result: String
        if let end = closingLine(lines) {
            if let start = (1..<end).first(where: { keyName(lines[$0]) == key }) {
                // The key's line and what belongs to it: indented or "- " lines, and blank lines between them.
                var stop = start + 1
                var scan = start + 1
                while scan < end {
                    let line = lines[scan]
                    scan += 1
                    if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                    guard line.hasPrefix(" ") || line.hasPrefix("\t") || line.hasPrefix("-") else { break }
                    stop = scan
                }
                lines.replaceSubrange(start..<stop, with: replacement)
            } else if !replacement.isEmpty {
                lines.insert(contentsOf: replacement, at: end)
            } else {
                return source
            }
            // A block left with nothing in it goes away.
            if let end = closingLine(lines), lines[1..<end].allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                lines.removeSubrange(0...end)
            }
            result = lines.joined(separator: "\n")
        } else {
            guard !replacement.isEmpty else { return source }
            result = "---\n" + replacement.joined(separator: "\n") + "\n---\n" + text
        }
        return crlf ? result.replacingOccurrences(of: "\n", with: "\r\n") : result
    }

    /// The index of the line closing a front matter block that opens on the first line.
    static func closingLine(_ lines: [String]) -> Int? {
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        return lines.indices.dropFirst().first { lines[$0].trimmingCharacters(in: .whitespaces) == "---" }
    }

    /// The key a top-level `key: value` line sets; nil for comments, list items and indented lines.
    static func keyName(_ line: String) -> String? {
        guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t"), !line.hasPrefix("-"),
              !line.hasPrefix("#") else { return nil }
        let key = line[..<colon].trimmingCharacters(in: .whitespaces)
        return key.isEmpty ? nil : key
    }

    static func line(_ key: String, _ value: Value) -> String {
        switch value {
        case .text(let text): "\(key): \(quoted(text))"
        case .list(let values): "\(key): [\(values.map(quoted).joined(separator: ", "))]"
        }
    }

    /// A flow list's items. Commas inside a quoted item are part of it.
    private static func items(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for character in text {
            if escaped {
                escaped = false
            } else if let open = quote {
                if character == "\\" && open == "\"" { escaped = true } else if character == open { quote = nil }
            } else if character == "," {
                parts.append(current)
                current = ""
                continue
            } else if character == "\"" || character == "'", current.trimmingCharacters(in: .whitespaces).isEmpty {
                quote = character
            }
            current.append(character)
        }
        parts.append(current)
        return parts.map { unquoted($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
    }

    /// The value inside quotes; a double-quoted one has its `\"` and `\\` escapes undone, so
    /// what `quoted` wrote reads back the same instead of gaining backslashes on every save.
    private static func unquoted(_ text: String) -> String {
        guard text.count >= 2, let first = text.first, first == text.last, first == "\"" || first == "'" else { return text }
        let inner = text.dropFirst().dropLast()
        guard first == "\"" else { return String(inner) }
        var result = ""
        var escaped = false
        for character in inner {
            if escaped {
                if character != "\"" && character != "\\" { result.append("\\") }
                result.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        if escaped { result.append("\\") }
        return result
    }

    /// Quotes values YAML would read as something else (a colon, a comma in a list, leading
    /// symbols or quotes).
    private static func quoted(_ text: String) -> String {
        let special = text.contains(":") || text.contains(",") || text.contains("#") || text.hasPrefix("[") || text.hasPrefix("-")
            || text.hasPrefix("@") || text.hasPrefix("*") || text.hasPrefix("&") || text.hasPrefix("\"") || text.hasPrefix("'")
            || text != text.trimmingCharacters(in: .whitespaces)
        guard special else { return text }
        return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// What a property holds, which decides how views show it, filter it and group by it.
enum NotePropertyType: String, Codable, CaseIterable, Identifiable {
    case text, select, multiSelect, date, person, checkbox, ticket, service, pr

    var id: String { rawValue }

    var title: String {
        switch self {
        case .text: "Text"
        case .select: "Select"
        case .multiSelect: "Multi-select"
        case .date: "Date"
        case .person: "Person"
        case .checkbox: "Checkbox"
        case .ticket: "Dash link: ticket"
        case .service: "Dash link: service"
        case .pr: "Dash link: PR"
        }
    }

    var systemImage: String {
        switch self {
        case .text: "textformat"
        case .select: "chevron.down.circle"
        case .multiSelect: "number"
        case .date: "calendar"
        case .person: "at"
        case .checkbox: "checkmark.square"
        case .ticket, .service, .pr: "arrow.up.right"
        }
    }

    /// Notes can be grouped (and boards split into columns) by it.
    var groups: Bool { [.select, .person, .text, .checkbox, .ticket, .service].contains(self) }
}

/// One property of a collection: a front matter key, the name shown, its type and, for selects,
/// its options in order (groups and board columns follow that order).
struct NotePropertyDefinition: Codable, Equatable, Identifiable {
    var key: String
    var name: String
    var type: NotePropertyType
    var options: [String] = []

    var id: String { key }

    /// Built-in columns every note has, not stored in front matter: the file name, its top-level
    /// folder (what a note is: Meetings, Reports…), when it was made and last changed.
    static let title = NotePropertyDefinition(key: "title", name: "Title", type: .text)
    static let folder = NotePropertyDefinition(key: "folder", name: "Folder", type: .select)
    static let created = NotePropertyDefinition(key: "created", name: "Created", type: .date)
    static let edited = NotePropertyDefinition(key: "edited", name: "Edited", type: .date)
    static let builtIns = [title, folder, created, edited]

    /// What "Add properties" sets up for a collection whose notes have none yet.
    static let suggested = [
        NotePropertyDefinition(key: "status", name: "Status", type: .select, options: ["Draft", "Open", "In review", "Done"]),
        NotePropertyDefinition(key: "owner", name: "Owner", type: .person),
        NotePropertyDefinition(key: "date", name: "Date", type: .date),
        NotePropertyDefinition(key: "tags", name: "Tags", type: .multiSelect),
    ]

    var isBuiltIn: Bool { Self.builtIns.contains { $0.key == key } }

    /// Definitions guessed from the notes' front matter, for a collection that has none saved:
    /// keys in order of first appearance.
    static func inferred(from matters: [NoteFrontMatter]) -> [NotePropertyDefinition] {
        var keys: [String] = []
        var values: [String: [NoteFrontMatter.Value]] = [:]
        for matter in matters {
            for entry in matter.entries {
                if values[entry.key] == nil { keys.append(entry.key) }
                values[entry.key, default: []].append(entry.value)
            }
        }
        return keys.filter { !builtIns.map(\.key).contains($0) }.map { key in
            let seen = values[key] ?? []
            let type = inferredType(key: key, values: seen)
            var options: [String] = []
            if type == .select || type == .multiSelect {
                for item in seen.flatMap(\.items) where !options.contains(item) { options.append(item) }
                options = orderedOptions(options)
            }
            return NotePropertyDefinition(key: key, name: displayName(key), type: type, options: options)
        }
    }

    static func inferredType(key: String, values: [NoteFrontMatter.Value]) -> NotePropertyType {
        switch key.lowercased() {
        case "ticket", "tickets", "jira": return .ticket
        case "service", "services": return .service
        case "pr", "prs", "pull_request": return .pr
        case "owner", "assignee", "author", "person", "attendees": return .person
        case "tags", "labels": return .multiSelect
        default: break
        }
        if values.contains(where: { if case .list = $0 { true } else { false } }) { return .multiSelect }
        let texts = values.map(\.text).filter { !$0.isEmpty }
        guard !texts.isEmpty else { return .text }
        if texts.allSatisfy({ NoteDate.parse($0) != nil }) { return .date }
        if texts.allSatisfy({ ["true", "false", "yes", "no"].contains($0.lowercased()) }) { return .checkbox }
        let distinct = Set(texts)
        if distinct.count <= 12, texts.allSatisfy({ $0.count <= 30 }) { return .select }
        return .text
    }

    /// Guessed options in a stable order: workflow words in the order work moves (draft, open,
    /// in review, done), then the rest by name.
    static func orderedOptions(_ options: [String]) -> [String] {
        let workflow = ["backlog", "draft", "todo", "to do", "planned", "proposed", "open", "in progress", "active", "in review",
                        "review", "waiting", "blocked", "done", "closed", "shipped", "resolved", "cancelled"]
        return options.sorted { a, b in
            let (x, y) = (workflow.firstIndex(of: a.lowercased()) ?? Int.max, workflow.firstIndex(of: b.lowercased()) ?? Int.max)
            return x != y ? x < y : a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    /// "end_date" → "End date".
    static func displayName(_ key: String) -> String {
        let words = key.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

/// Dates in front matter: `YYYY-MM-DD`, optionally with a time.
enum NoteDate {
    static func parse(_ text: String) -> Date? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard text.firstMatch(of: /^\d{4}-\d{2}-\d{2}/) != nil else { return nil }
        if let day = day.date(from: String(text.prefix(10))), text.count == 10 { return day }
        return (try? Date(text, strategy: .iso8601)) ?? day.date(from: String(text.prefix(10)))
    }

    static func string(_ date: Date) -> String { day.string(from: date) }

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}
