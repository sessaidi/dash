import Foundation

/// A note as the database keeps it: its front matter block exactly as written (delimiters and
/// line endings included, "" when there's none) and the Markdown after it. Its properties are
/// read from the block, never written back over it.
struct NoteMarkdownParts: Equatable, Sendable {
    var frontMatter: String
    var body: String

    init(frontMatter: String = "", body: String) {
        self.frontMatter = frontMatter
        self.body = body
    }

    /// What the block sets, in order (for views, filters and the database's index of them).
    var properties: [NoteProperty] {
        NoteFrontMatter.parse(frontMatter).frontMatter.entries.map { NoteProperty($0.key, $0.value) }
    }
}

/// Between a note's Markdown and its database parts, byte for byte: `encode(decode(text)) ==
/// text` for any text. A block opening on the first line with `---` and closing at the next
/// `---` is front matter only when every line in it reads as front matter (a `key: value`, a
/// list item, an indented line, a comment or a blank line) and at least one sets a key; else
/// (two horizontal rules around a paragraph, an unclosed block) it's all body.
enum NoteMarkdownCodec {
    static func decode(_ markdown: String) -> NoteMarkdownParts {
        let lines = markdown.components(separatedBy: "\n")
        func bare(_ line: String) -> String { line.hasSuffix("\r") ? String(line.dropLast()) : line }
        guard bare(lines[0]).trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.indices.dropFirst().first(where: { bare(lines[$0]).trimmingCharacters(in: .whitespaces) == "---" }) else {
            return NoteMarkdownParts(body: markdown)
        }
        let inside = lines[1..<end].map(bare)
        guard inside.allSatisfy(isFrontMatter), inside.contains(where: { NoteFrontMatter.keyName($0) != nil }) else {
            return NoteMarkdownParts(body: markdown)
        }
        let block = lines[...end].joined(separator: "\n") + (end < lines.count - 1 ? "\n" : "")
        return NoteMarkdownParts(frontMatter: block, body: lines[(end + 1)...].joined(separator: "\n"))
    }

    static func encode(_ parts: NoteMarkdownParts) -> String {
        parts.frontMatter + parts.body
    }

    /// `parts` with one property set (nil, an empty text or list removes it): only that key's
    /// lines change, the rest of the block and the body stay as written.
    static func setting(_ key: String, _ value: NoteFrontMatter.Value?, in parts: NoteMarkdownParts) -> NoteMarkdownParts {
        if parts.frontMatter.isEmpty, value.map({ $0.items.isEmpty }) ?? true { return parts }
        return NoteMarkdownParts(frontMatter: NoteFrontMatter.setting(key, value, in: parts.frontMatter), body: parts.body)
    }

    /// A line that can be part of front matter.
    private static func isFrontMatter(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix("#") || line.hasPrefix(" ") || line.hasPrefix("\t")
            || trimmed == "-" || trimmed.hasPrefix("- ") || NoteFrontMatter.keyName(line) != nil
    }
}
