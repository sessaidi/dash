import DashKit
import Foundation

/// The pure work on an answer (parsing, cleaning secrets, capping, comparing with the stored
/// copy), off the main thread: a big list takes tens of milliseconds, and the ingestor's callers
/// are on the main actor. Runs at the caller's priority, so background syncs stay background.
enum IngestWork {
    /// Bodies under this many bytes are handled in place: the hop would cost more.
    static let inlineLimit = 32_768

    /// The JSON of a body, and its cleaned copy when `clean` (what the ETag store keeps).
    static func parse(_ data: Data, clean: Bool) async throws -> (json: JSONValue, cleaned: JSONValue?) {
        guard !data.isEmpty else { return (.null, clean ? .null : nil) }
        let work: @Sendable () throws -> (JSONValue, JSONValue?) = {
            let json = try JSONValue.parse(data)
            return (json, clean ? Sanitizer.clean(json) : nil)
        }
        if data.count < inlineLimit { return try work() }
        return try await Task.detached(priority: Task.currentPriority, operation: work).value
    }

    /// The answer as it's stored: cleaned of secrets, then capped (cleaning first, so a cut
    /// never leaves part of a secret its pattern no longer recognises); and whether it equals
    /// `previous`.
    static func prepare(_ answer: JSONValue, cap: Int, previous: JSONValue?) async -> (data: JSONValue, unchanged: Bool) {
        await Task.detached(priority: Task.currentPriority) {
            let data = Sanitizer.clean(answer).capped(toBytes: cap)
            return (data, previous == data)
        }.value
    }
}
