import Foundation

/// A note as the database keeps it: its properties (the front matter Dash models), the other
/// front matter lines as written, and the Markdown body.
struct NoteMarkdownParts: Equatable, Sendable {
    var properties: [NoteProperty]
    var extraFrontMatter: String
    var body: String
}

/// Between a note's Markdown (a `.md` file, an export) and its database parts. Line endings
/// are read as `\n`. A front matter block opens on the first line with `---` and closes at the
/// next `---`; without a closing line it's all body. In the block, a key with a plain value,
/// a `[flow, list]` or a block list of `- items` becomes a property, in order; everything else
/// (comments, nested maps, `|` and `>` text, a key repeated) is kept line for line and written
/// back after the properties. So `decode(encode(parts)) == parts`, and a file Dash wrote
/// encodes back to the same bytes.
enum NoteMarkdownCodec {
    static func decode(_ markdown: String) -> NoteMarkdownParts {
        let text = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = text.components(separatedBy: "\n")
        guard let end = NoteFrontMatter.closingLine(lines) else { return NoteMarkdownParts(properties: [], extraFrontMatter: "", body: text) }
        var modelled: [String] = []
        var extra: [String] = []
        var keys = Set<String>()
        var index = 1
        while index < end {
            let line = lines[index]
            guard let key = NoteFrontMatter.keyName(line) else {
                // Comments and stray lines stay; blank lines between keys mean nothing.
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { extra.append(line) }
                index += 1
                continue
            }
            // The key's own lines: indented or "- " ones, with blank lines between them.
            var stop = index + 1
            var scan = index + 1
            while scan < end {
                let next = lines[scan]
                scan += 1
                if next.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                guard next.hasPrefix(" ") || next.hasPrefix("\t") || next.hasPrefix("-") else { break }
                stop = scan
            }
            let own = Array(lines[index..<stop])
            index = stop
            if !keys.contains(key), isModelled(own) {
                keys.insert(key)
                // A blank line would end a block list early when its value is read.
                modelled += own.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            } else {
                extra += own
            }
        }
        let parsed = NoteFrontMatter.parse("---\n" + modelled.joined(separator: "\n") + "\n---\n").frontMatter
        return NoteMarkdownParts(properties: parsed.entries.map { NoteProperty($0.key, $0.value) },
                                 extraFrontMatter: extra.joined(separator: "\n"),
                                 body: lines[(end + 1)...].joined(separator: "\n"))
    }

    static func encode(_ parts: NoteMarkdownParts) -> String {
        var lines = parts.properties.map { property in
            property.value == .text("") ? "\(property.key):" : NoteFrontMatter.line(property.key, property.value)
        }
        if !parts.extraFrontMatter.isEmpty { lines += parts.extraFrontMatter.components(separatedBy: "\n") }
        guard !lines.isEmpty else { return parts.body }
        return "---\n" + lines.joined(separator: "\n") + "\n---\n" + parts.body
    }

    /// A key Dash reads as a property: a plain value or flow list on its line, or nothing on its
    /// line and only `- item` lines under it.
    private static func isModelled(_ lines: [String]) -> Bool {
        guard let first = lines.first, let colon = first.firstIndex(of: ":") else { return false }
        let raw = first[first.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        let rest = lines.dropFirst().filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if raw.isEmpty { return rest.allSatisfy { $0.trimmingCharacters(in: .whitespaces).firstMatch(of: /^-\s+\S/) != nil } }
        guard rest.isEmpty else { return false }
        // Block text, anchors, aliases, tags and flow maps aren't plain values.
        return !["|", ">", "&", "*", "!", "{"].contains { raw.hasPrefix($0) }
    }
}
