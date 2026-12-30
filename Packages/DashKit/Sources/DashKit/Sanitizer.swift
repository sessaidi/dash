import Foundation

/// Removes secrets from text and JSON before they reach Dashii, the knowledge graph or logs:
/// tokens and keys by their well-known shapes, credentials in URLs and auth headers, and the
/// values of fields whose name says they're secret ("password", "API_KEY", "client_secret"…).
/// What it can't recognise passes through, so it's a safety net, not a guarantee.
public enum Sanitizer {
    public static let mask = "[REDACTED]"

    /// Field names whose values are secret, in JSON and in `NAME=value` / `name: value` text.
    nonisolated(unsafe) static let secretName = /(?i)^(.*[_\-.])?(password|passwd|pwd|secret|token|api[_\-]?key|apikey|private[_\-]?key|access[_\-]?key|client[_\-]?secret|auth|authorization|credentials?|session[_\-]?key|signing[_\-]?key|dsn)([_\-.].*)?$/

    private struct Pattern: @unchecked Sendable {
        let regex: Regex<AnyRegexOutput>
        /// Cheap test the text must pass before the regex runs: what every match contains.
        let applies: (Haystack) -> Bool
        /// Keep this many leading characters of the match (a prefix that says what it was).
        let keep: (Substring) -> String
    }

    /// The text being redacted, searched as UTF-8 bytes: Foundation's `contains` costs far more
    /// than the search itself on the many short strings of an API answer.
    private struct Haystack {
        var text: String

        init(_ text: String) {
            self.text = text
            self.text.makeContiguousUTF8()
        }

        /// Any of `needles`; `foldingCase`: ASCII capitals in the text match lowercase needles.
        func has(_ needles: [[UInt8]], foldingCase: Bool = false) -> Bool {
            var text = text
            return text.withUTF8 { hay in needles.contains { Self.find($0, in: hay, foldingCase: foldingCase) } }
        }

        func has(byte: UInt8) -> Bool { text.utf8.contains(byte) }

        private static func find(_ needle: [UInt8], in hay: UnsafeBufferPointer<UInt8>, foldingCase: Bool) -> Bool {
            guard let first = needle.first, hay.count >= needle.count else { return false }
            func fold(_ byte: UInt8) -> UInt8 { foldingCase && byte >= 65 && byte <= 90 ? byte | 0x20 : byte }
            for index in 0...(hay.count - needle.count) where fold(hay[index]) == first {
                var offset = 1
                while offset < needle.count, fold(hay[index + offset]) == needle[offset] { offset += 1 }
                if offset == needle.count { return true }
            }
            return false
        }
    }

    private static let patterns: [Pattern] = {
        func bytes(_ words: [String]) -> [[UInt8]] { words.map { Array($0.utf8) } }
        func p(_ source: String, markers: [String], keep: @escaping (Substring) -> String = { _ in "" }) -> Pattern {
            let markers = bytes(markers)
            return p(source, applies: { $0.has(markers) }, keep: keep)
        }
        let authWords = bytes(["bearer", "basic", "token"])
        let urlMarker = bytes(["://"])
        let secretWords = bytes(["passw", "secret", "token", "key"])
        func p(_ source: String, applies: @escaping (Haystack) -> Bool, keep: @escaping (Substring) -> String = { _ in "" }) -> Pattern {
            // The sources are literals checked by the tests.
            Pattern(regex: try! Regex(source), applies: applies, keep: keep)
        }
        func prefix(_ length: Int) -> (Substring) -> String { { String($0.prefix(length)) } }
        return [
            p(#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#, markers: ["-----BEGIN"]),
            p(#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, markers: ["AKIA", "ASIA"], keep: prefix(4)),
            p(#"\bgh[pousr]_[A-Za-z0-9]{30,}\b"#, markers: ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"], keep: prefix(4)),
            p(#"\bgithub_pat_[A-Za-z0-9_]{40,}\b"#, markers: ["github_pat_"], keep: prefix(11)),
            p(#"\bglpat-[A-Za-z0-9_\-]{20,}"#, markers: ["glpat-"], keep: prefix(6)),
            p(#"\bxox[abposr]-[A-Za-z0-9\-]{10,}"#, markers: ["xox"], keep: prefix(5)),
            p(#"\bAIza[0-9A-Za-z_\-]{35}\b"#, markers: ["AIza"], keep: prefix(4)),
            p(#"\bsk-ant-[A-Za-z0-9_\-]{20,}"#, markers: ["sk-ant-"], keep: prefix(7)),
            p(#"\bsk-[A-Za-z0-9]{32,}\b"#, markers: ["sk-"], keep: prefix(3)),
            p(#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, markers: ["eyJ"]),
            p(#"(?i)\b(?:bearer|basic|token)\s+[A-Za-z0-9_\-.=+/]{16,}"#,
              applies: { $0.has(authWords, foldingCase: true) && $0.text.contains { $0.isWhitespace } },
              keep: { match in String(match.prefix { !$0.isWhitespace }) + " " }),
            // user:password@host in URLs keeps the user.
            p(#"://[^/\s:@]+:[^/\s@]+(?=@)"#, applies: { $0.has(byte: UInt8(ascii: "@")) && $0.has(urlMarker) },
              keep: { match in "://" + String(match.dropFirst(3).prefix { $0 != ":" }) + ":" }),
            // NAME=value, name: value, "name": "value" in plain text.
            p(#"(?i)\b[A-Z0-9_.\-]*(?:password|passwd|secret|token|api[_\-]?key|apikey|private[_\-]?key|access[_\-]?key|client[_\-]?secret)[A-Z0-9_.\-]*["']?\s*[=:]\s*["']?[^\s"',;}]{4,}"#,
              applies: { ($0.has(byte: UInt8(ascii: "=")) || $0.has(byte: UInt8(ascii: ":"))) && $0.has(secretWords, foldingCase: true) },
              keep: { match in
                  let separator = match.firstIndex { $0 == "=" || $0 == ":" } ?? match.endIndex
                  let head = match[..<separator]
                  let rest = match[separator...].prefix { $0 == "=" || $0 == ":" || $0 == " " || $0 == "\"" || $0 == "'" }
                  return String(head) + String(rest)
              }),
        ]
    }()

    /// The text with secrets replaced by `[REDACTED]`, and how many were found.
    public static func redact(_ text: String) -> (text: String, count: Int) {
        // Most text holds no secret: a pattern only runs when what it matches could be there.
        let haystack = Haystack(text)
        var result = text
        var count = 0
        for pattern in patterns where pattern.applies(haystack) {
            result = result.replacing(pattern.regex) { match in
                count += 1
                return pattern.keep(match.output[0].substring ?? "") + mask
            }
        }
        return (result, count)
    }

    public static func clean(_ text: String) -> String { redact(text).text }

    /// Cheap check before running the patterns: some pattern could match.
    static func mayHoldSecret(_ text: String) -> Bool {
        let haystack = Haystack(text)
        return patterns.contains { $0.applies(haystack) }
    }

    /// The JSON with secret-named fields masked and secrets in strings redacted.
    public static func clean(_ value: JSONValue) -> JSONValue {
        var secretNames: [String: Bool] = [:]
        return clean(value, secretNames: &secretNames)
    }

    /// `secretNames` remembers each key's verdict: lists repeat the same keys in every item.
    private static func clean(_ value: JSONValue, secretNames: inout [String: Bool]) -> JSONValue {
        switch value {
        case .string(let text): return .string(clean(text))
        case .array(let items):
            var cleaned: [JSONValue] = []
            cleaned.reserveCapacity(items.count)
            for item in items { cleaned.append(clean(item, secretNames: &secretNames)) }
            return .array(cleaned)
        case .object(let fields):
            var cleaned = [String: JSONValue](minimumCapacity: fields.count)
            let namedSecret = namesSecret(fields)
            for (key, field) in fields {
                let secret: Bool
                if namedSecret, key == "value" || key == "Value" {
                    secret = true
                } else if let known = secretNames[key] {
                    secret = known
                } else {
                    secret = isSecretName(key)
                    secretNames[key] = secret
                }
                if secret, case .string(let text) = field, !text.isEmpty {
                    cleaned[key] = .string(mask)
                } else {
                    cleaned[key] = clean(field, secretNames: &secretNames)
                }
            }
            return .object(cleaned)
        default: return value
        }
    }

    /// A name kept beside its value says whether the value is secret: a container's
    /// `{"name": "DB_PASSWORD", "value": …}`, a CI variable's `{"key": "DEPLOY_TOKEN", "value": …}`.
    private static func namesSecret(_ fields: [String: JSONValue]) -> Bool {
        guard fields["value"]?.string != nil || fields["Value"]?.string != nil else { return false }
        return ["name", "key", "Name", "Key"].contains { field in
            fields[field]?.string?.split(separator: "/").contains { isSecretName(String($0)) } == true
        }
    }

    public static func isSecretName(_ name: String) -> Bool {
        // Judged on whole name parts: "token_count", "max_tokens", "author" aren't secrets;
        // "account_password", "service_account_token", "refresh_tokens" are; "next_page_token" isn't.
        let parts = nameParts(name)
        let lower = parts.joined(separator: "_")
        if ["author", "authors", "authored", "authored_at", "auth_type", "authorization_url"].contains(lower) { return false }
        if parts.contains(where: { ["count", "counts", "limit", "budget", "usage", "used"].contains($0) }) { return false }
        // About a secret, not one: "secretName", "TOKEN_TTL", "TokenType", "SecretScanning".
        if parts.count > 1, ["name", "names", "ttl", "type", "expiry", "expiration", "scanning"].contains(parts.last) { return false }
        if parts.last == "tokens", parts.contains(where: { ["max", "input", "output", "total", "prompt", "completion", "cache"].contains($0) }) { return false }
        // A paging cursor ("nextPageToken", "page_token", "continuationToken") must reach the
        // next request as sent: masked, the next page is asked for with "[REDACTED]".
        let paging = ["page", "next", "continuation", "cursor", "pagination"]
        if let index = parts.firstIndex(where: { $0 == "token" || $0 == "tokens" }), index > 0, paging.contains(parts[index - 1]),
           !parts.contains(where: { ["access", "refresh", "auth", "session", "id", "bearer", "api", "secret", "password"].contains($0) }) { return false }
        let secretParts = ["password", "passwd", "pwd", "secret", "token", "tokens", "apikey", "credential", "credentials", "dsn", "authorization"]
        if parts.contains(where: secretParts.contains) { return true }
        if lower.contains("api_key") || lower.contains("api-key") || lower.contains("private_key") || lower.contains("access_key")
            || lower.contains("client_secret") || lower.contains("session_key") || lower.contains("signing_key") { return true }
        return lower == "auth"
    }

    /// The lowercase words of a key name, which `isSecretName` judges one by one:
    /// "refresh_token", "refresh-token" and "refreshToken" are ["refresh", "token"]. Case is
    /// read before lowercasing: a word starts at an uppercase letter after a lowercase letter or
    /// a digit ("sha256Hash"), or at the last capital of an acronym followed by lowercase
    /// ("AWSSecret" is "aws", "secret"), so "API_KEY" stays ["api", "key"].
    static func nameParts(_ name: String) -> [String] {
        let characters = Array(name)
        var parts: [String] = []
        var current = ""
        for (index, character) in characters.enumerated() {
            if character == "_" || character == "-" || character == "." || character == " " {
                if !current.isEmpty { parts.append(current) }
                current = ""
                continue
            }
            if !current.isEmpty, character.isUppercase {
                let previous = characters[index - 1]
                let nextIsLower = index + 1 < characters.count && characters[index + 1].isLowercase
                if previous.isLowercase || previous.isNumber || (previous.isUppercase && nextIsLower) {
                    parts.append(current)
                    current = ""
                }
            }
            current.append(character)
        }
        if !current.isEmpty { parts.append(current) }
        return parts.map { $0.lowercased() }
    }
}
