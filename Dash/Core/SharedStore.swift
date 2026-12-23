@_spi(DashHost) import DashKit
import Foundation
import SwiftData

/// What has to happen before Dash.store is opened. Until DashKit 2.8 it held every plugin's rows,
/// and SwiftData drops the tables of models it isn't given: a plugin that failed to load once
/// lost its rows. So the store is copied before any change to its tables, and rows of extensions
/// that now declare a database move there first.
@MainActor
struct SharedStore {
    /// Copies of Dash.store kept.
    static let keptBackups = 5

    let store: URL
    let files: DatabaseFiles

    var backupsFolder: URL { store.deletingLastPathComponent().appending(path: "Backups", directoryHint: .isDirectory) }
    var backups: [DatabaseFiles.Backup] { DatabaseFiles.copies(of: "Dash", in: backupsFolder, extension: "store") }

    /// Gets the store ready to open with `models` (Dash's and the extensions') and returns the
    /// models to open it with. Rows of extensions that declare a database are moved first; the
    /// store keeps them one more launch, until the new database has opened and still holds
    /// everything (`DatabaseFiles.hasSettled`). Nothing moved is dropped without a copy.
    /// `atLaunch` false: the store is open already, and nothing is dropped from it.
    func prepare(models: [any PersistentModel.Type], extensions: [any DashExtension], atLaunch: Bool = true) -> [any PersistentModel.Type] {
        guard FileManager.default.fileExists(atPath: store.path(percentEncoded: false)) else { return models }
        let stored = Set(DatabaseFiles.storedEntities(store))
        var kept: [any PersistentModel.Type] = [], settledModels: [any PersistentModel.Type] = []
        for item in extensions {
            for spec in item.databases where spec.kind == .owned && !spec.models.isEmpty {
                // Read before moving: rows that move now stay in the store until the next launch.
                let settled = files.hasSettled(spec, of: item.id, from: store)
                move(spec, of: item)
                let there = spec.models.filter { stored.contains(Schema.entityName(for: $0)) }
                if settled { settledModels += there } else { kept += there }
            }
        }
        let wanted = Self.unique(models + kept + (atLaunch ? [] : settledModels))
        return backUpBeforeChange(models: wanted) ? wanted : Self.unique(wanted + settledModels)
    }

    private static func unique(_ models: [any PersistentModel.Type]) -> [any PersistentModel.Type] {
        var seen = Set<String>()
        return models.filter { seen.insert(Schema.entityName(for: $0)).inserted }
    }

    /// Gives a new database its rows from the store or, when the store lost them, its copies.
    func move(_ spec: DatabaseSpec, of item: any DashExtension) {
        do {
            try files.adopt(spec, of: item.id, from: [store] + backups.map(\.url))
        } catch {
            DashLog.error("\(item.id): its rows stay in Dash.store: \(error.localizedDescription)", category: "database")
        }
    }

    /// Copies the store when opening it with these models would change its tables. False when the
    /// copy failed.
    private func backUpBeforeChange(models: [any PersistentModel.Type]) -> Bool {
        do {
            guard try !DatabaseFiles.matches(models, store) else { return true }
            let copy = try DatabaseFiles.backUp(store, named: "Dash", into: backupsFolder, reason: "before-update", keep: Self.keptBackups)
            DashLog.notice("Dash.store's tables change; copied to \(copy.lastPathComponent)", category: "database")
            return true
        } catch {
            DashLog.error("Dash.store couldn't be copied before its tables change: \(error.localizedDescription)", category: "database")
            return false
        }
    }
}
