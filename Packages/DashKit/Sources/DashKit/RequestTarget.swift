import Foundation

/// A request path as a server could read it, for deciding whether a raw API call may run
/// (DashKit 2.9). "web%2Fproxy" is one segment to a check that reads the text and two to a server
/// that decodes it first; here every escape is undone, however deep, before anything is compared.
/// Paths that can be read in more than one way (`.` and `..`, empty parts, a bare `#`, control
/// characters, another host) are refused.
public struct RequestTarget: Sendable, Equatable {
    /// Fully decoded: "/projects/acme%2Fapi/tags" is projects, acme, api, tags.
    public let segments: [String]
    /// Fully decoded; a parameter without "=" has no value.
    public let query: [URLQueryItem]

    /// Throws unless `path` is one API path starting with "/", with or without a query.
    public init(_ path: String) throws {
        guard path.hasPrefix("/"), !path.hasPrefix("//") else { throw ToolError("Give an API path starting with /, not a full address.") }
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let decoded = try Self.decode(String(parts[0]))
        // An empty part is sent as it is, and what comes after it isn't where it seems to be.
        guard !path.contains("#"), !decoded.contains("//"), !decoded.contains("\\"), !decoded.contains(where: \.isNewline),
              !decoded.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw ToolError("“\(path)” isn't a plain API path.")
        }
        segments = decoded.split(separator: "/").map(String.init)
        guard !segments.contains("."), !segments.contains("..") else { throw ToolError("The path can't contain . or .. parts.") }
        query = parts.count == 2 ? try Self.items(String(parts[1])) : []
    }

    /// The fields of a query string or a form body, decoded.
    public static func items(_ text: String) throws -> [URLQueryItem] {
        try text.split(separator: "&").map { item in
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { $0.replacingOccurrences(of: "+", with: " ") }
            return URLQueryItem(name: try decode(pair[0]), value: pair.count == 2 ? try decode(pair[1]) : nil)
        }
    }

    /// Undoes percent-escapes until none is left.
    private static func decode(_ text: String) throws -> String {
        var text = text
        for _ in 0..<8 {
            guard text.contains("%"), let next = text.removingPercentEncoding, next != text else { return text }
            text = next
        }
        throw ToolError("“\(text.prefix(80))” is escaped too many times.")
    }
}
