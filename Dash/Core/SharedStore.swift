@_spi(DashHost) import DashKit
import Foundation
import SwiftData

/// Dash.store, as far as extensions are concerned. Until DashKit 2.8 it held every plugin's rows,
/// and SwiftData drops the tables of models it isn't given: a plugin that failed to load once
/// lost its rows. So the store is copied before any change to its tables, and it keeps the rows
/// of extensions that now have a database until they have moved there (`sources`).
struct SharedStore: Sendable {
    /// Copies of Dash.store kept.
    static let keptBackups = 5

    let store: URL
    let files: DatabaseFiles

    var backupsFolder: URL { store.deletingLastPathComponent().appending(path: "Backups", directoryHint: .isDirectory) }
    var backups: [DatabaseFiles.Backup] { DatabaseFiles.copies(of: "Dash", in: backupsFolder, extension: "store") }
    /// Where a new database's rows may be: the store or, when it lost them, its copies.
    var sources: [URL] { [store] + backups.map(\.url) }

    /// Opening the store would drop rows Dash couldn't copy first.
    struct NotCopied: LocalizedError {
        let reason: String
        var errorDescription: String? {
            "Dash couldn't make a copy of its database before updating it, so it left it alone. Free some disk space, then open Dash again. (\(reason))"
        }
    }

    /// Opens the store with `models` (Dash's and the extensions'), after a copy when that changes
    /// its tables. Extensions that declare a database keep their rows in it too until their own
    /// has opened with all of them (`DatabaseFiles.hasSettled`). `atLaunch` false: the store is
    /// open already, and nothing is dropped from it.
    @MainActor
    func open(models: [any PersistentModel.Type], extensions: [any DashExtension], atLaunch: Bool = true) throws -> ModelContainer {
        let stored = Set(DatabaseFiles.storedEntities(store))
        var kept: [any PersistentModel.Type] = [], settled: [any PersistentModel.Type] = []
        for item in extensions {
            for spec in item.databases where spec.kind == .owned && !spec.models.isEmpty {
                let there = spec.models.filter { stored.contains(Schema.entityName(for: $0)) }
                if atLaunch, files.hasSettled(spec, of: item.id, from: store) { settled += there } else { kept += there }
            }
        }
        var wanted = Self.unique(models + kept), copied = false
        do {
            copied = try copyBeforeChange(to: wanted)
        } catch {
            // What moved can stay another launch. Tables nobody declares any more can't.
            wanted = Self.unique(wanted + settled)
            guard stored.isSubset(of: wanted.map { Schema.entityName(for: $0) }) else { throw NotCopied(reason: error.localizedDescription) }
        }
        do {
            return try container(wanted)
        } catch where copied && !kept.isEmpty {
            // A plugin's new models can't take its old rows: they stay in the copy just made, and
            // its database says so, rather than keep Dash from opening.
            DashLog.error("Dash.store opened without \(kept.map { Schema.entityName(for: $0) }.joined(separator: ", ")): \(error.localizedDescription)", category: "database")
            return try container(Self.unique(models))
        }
    }

    private func container(_ models: [any PersistentModel.Type]) throws -> ModelContainer {
        let schema = Schema(models)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: store))
    }

    private static func unique(_ models: [any PersistentModel.Type]) -> [any PersistentModel.Type] {
        var seen = Set<String>()
        return models.filter { seen.insert(Schema.entityName(for: $0)).inserted }
    }

    /// True when a copy was needed, and made.
    private func copyBeforeChange(to models: [any PersistentModel.Type]) throws -> Bool {
        guard FileManager.default.fileExists(atPath: store.path(percentEncoded: false)), try !DatabaseFiles.matches(models, store) else { return false }
        let copy = try DatabaseFiles.backUp(store, named: "Dash", into: backupsFolder, reason: "before-update", keep: Self.keptBackups)
        DashLog.notice("Dash.store's tables change; copied to \(copy.lastPathComponent)", category: "database")
        return true
    }
}
