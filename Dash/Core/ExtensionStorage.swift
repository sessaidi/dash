import DashKitUI
import DashKit
import Foundation
import SwiftData

extension ExtensionHost {
    func preferences(for item: any DashExtension) -> PreferenceStore { PreferenceStore(prefix: item.storagePrefix) }

    /// Rows an extension keeps in Dash's own store, per model.
    func dataSummary(for item: any DashExtension) -> [(model: String, count: Int)] {
        item.models.map { model in (String(describing: model), count(model)) }
    }

    /// The container an extension's views query with `@Query`: its own database's (an empty one
    /// while it isn't open), or Dash's store when it has none.
    func container(for item: (any DashExtension)?) -> ModelContainer {
        item.flatMap { databases.container(for: $0) ?? databases.emptyContainer(for: $0) } ?? container
    }

    private func count<T: PersistentModel>(_ type: T.Type) -> Int {
        (try? context.fetchCount(FetchDescriptor<T>())) ?? 0
    }

    private func deleteAll<T: PersistentModel>(_ type: T.Type) {
        try? context.delete(model: T.self)
    }

    /// Deletes every row of the extension's models in Dash's own store. Its databases are emptied
    /// one by one (`DatabaseCenter.erase`).
    func deleteData(for item: any DashExtension) {
        for model in item.models { deleteAll(model) }
        try? context.save()
    }

    /// Removes the extension's secrets and preferences, as if it had never been set up.
    func resetStorage(for item: any DashExtension) {
        item.secrets?.removeAll(item.secretKeys)
        preferences(for: item).removeAll()
    }
}
