import DashKit
import Foundation
import SwiftData

/// One record of the actions queue in Dash's database: the record as JSON, with the fields the
/// queue sorts and filters on kept alongside.
@Model
final class QueuedAction {
    @Attribute(.unique) var id: UUID
    var createdAt: Date
    var status: String
    var action: String
    var data: Data

    init(_ record: ActionRecord) {
        id = record.id
        createdAt = record.createdAt
        status = record.status.rawValue
        action = record.action
        data = (try? JSONEncoder().encode(record)) ?? Data()
    }

    var record: ActionRecord? { try? JSONDecoder().decode(ActionRecord.self, from: data) }

    func update(_ record: ActionRecord) {
        status = record.status.rawValue
        data = (try? JSONEncoder().encode(record)) ?? data
    }
}

/// Keeps the queue's records in Dash's database. `context` is read each time: the host replaces
/// its container when a hot-installed plugin brings models.
@MainActor
final class SwiftDataActionStore: ActionStore {
    private let context: @MainActor () -> ModelContext

    init(context: @escaping @MainActor () -> ModelContext) {
        self.context = context
    }

    func load() -> [ActionRecord] {
        ((try? context().fetch(FetchDescriptor<QueuedAction>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))) ?? []).compactMap(\.record)
    }

    func save(_ record: ActionRecord) {
        let id = record.id
        let context = context()
        if let existing = try? context.fetch(FetchDescriptor<QueuedAction>(predicate: #Predicate { $0.id == id })).first {
            existing.update(record)
        } else {
            context.insert(QueuedAction(record))
        }
        try? context.save()
    }

    func delete(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        let context = context()
        for row in (try? context.fetch(FetchDescriptor<QueuedAction>())) ?? [] where ids.contains(row.id) { context.delete(row) }
        try? context.save()
    }
}
