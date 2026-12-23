@_spi(DashHost) import DashKit
import DashKitUI
import SwiftUI
import UniformTypeIdentifiers

/// Settings › an extension › Storage: one of its databases. What it holds, its copies, and what
/// the user can do with them.
struct DatabaseSection: View {
    let spec: DatabaseSpec
    let item: any DashExtension
    @Environment(ExtensionHost.self) private var host
    @State private var confirmDelete = false
    @State private var restoring: DatabaseFiles.Backup?
    @State private var working = false
    @State private var message: String?
    @State private var tables: [(table: String, rows: Int)] = []

    var body: some View {
        if let status = host.databases.status(of: item, counting: false).first(where: { $0.spec.name == spec.name }) {
            Section {
                if let failure = status.failure {
                    Label("This database needs attention. \(failure)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
                if status.restoresAtRestart {
                    Label("Restart Dash to finish restoring the copy. Changes made until then are lost.", systemImage: "arrow.clockwise")
                        .foregroundStyle(.orange)
                }
                LabeledContent("Size", value: Int64(status.bytes).formatted(.byteCount(style: .file)))
                ForEach(tables, id: \.table) { LabeledContent($0.table, value: $0.rows == 1 ? "1 row" : "\($0.rows.formatted()) rows") }
                if spec.kind == .owned, host.databases.files != nil { copies(status) }
                if let message { Text(message).foregroundStyle(.secondary) }
                // On one row: on the section, each row would get them.
                actions(status)
                    .task(id: host.databases.revision) { tables = await host.databases.tables(spec, of: item) }
                    .confirmationDialog("Delete everything in “\(spec.name)”?", isPresented: $confirmDelete) {
                        Button("Delete", role: .destructive) { change("Deleted.") { try await host.databases.erase(spec, of: item) } }
                    } message: {
                        Text(spec.kind == .owned ? "\(item.name) starts over with an empty database. A copy goes to the Trash."
                                                 : "It's filled again as \(item.name) fetches.")
                    }
                    .confirmationDialog("Restore this copy?", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }), presenting: restoring) { backup in
                        Button("Restore") { change("Restored.") { try await host.databases.restore(backup, spec, of: item) } }
                    } message: { backup in
                        Text("\(item.name) goes back to \(backup.date.formatted(date: .long, time: .shortened)). What it holds now is kept as another copy.")
                    }
            } header: {
                HStack {
                    Text("Database “\(spec.name)”")
                    Badge(spec.kind == .owned ? "Only copy" : "Fetched data", tone: spec.kind == .owned ? .accent : .neutral)
                    Badge("version \(spec.version)", tone: .neutral)
                }
            } footer: {
                Text([spec.summary, explanation].filter { !$0.isEmpty }.joined(separator: " "))
            }
        }
    }

    private var explanation: String {
        spec.kind == .owned
            ? "Only \(item.name) writes it. Dash copies it before its tables change and keeps \(spec.copies == 1 ? "the last copy" : "the last \(spec.copies) copies")."
            : "A copy of data that lives elsewhere: Dash can make it again."
    }

    @ViewBuilder private func copies(_ status: DatabaseCenter.Status) -> some View {
        if status.backups.isEmpty {
            LabeledContent("Copies", value: "None yet")
        } else {
            DisclosureGroup("Copies (\(status.backups.count))") {
                ForEach(status.backups) { backup in
                    LabeledContent(backup.date.formatted(date: .abbreviated, time: .shortened)) {
                        HStack {
                            Text(Int64(backup.bytes).formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                            Button("Restore…") { restoring = backup }.disabled(working)
                        }
                    }
                }
            }
        }
    }

    private func actions(_ status: DatabaseCenter.Status) -> some View {
        HStack {
            if let url = status.url, status.bytes > 0 {
                if status.failure == nil {
                    if spec.kind == .owned {
                        Button("Back Up Now") { run("Copied.") { try await host.databases.backUp(spec, of: item) } }
                    }
                    Button("Export…") { export() }
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            Spacer()
            Button("Delete Data…", role: .destructive) { confirmDelete = true }
                .disabled(status.failure == nil && tables.allSatisfy { $0.rows == 0 })
        }
        .disabled(working)
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(item.name) \(spec.name).sqlite"
        panel.allowedContentTypes = [UTType(filenameExtension: "sqlite") ?? .data]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        run("Exported to \(destination.lastPathComponent).") { try await host.databases.export(spec, of: item, to: destination) }
    }

    /// Restores or empties the database. The extension starts again when it was running without
    /// it, or on what a SQL one held: what it made of its tables (indexes, caches) is gone.
    private func change(_ done: String, _ action: @escaping () async throws -> Void) {
        let failed = host.databases.failures[DatabaseCenter.key(spec.name, item)] != nil
        run(done) {
            try await action()
            let opens = host.databases.failures[DatabaseCenter.key(spec.name, item)] == nil
            if opens, failed || spec.models.isEmpty { host.restart(item) }
        }
    }

    /// Copying a large database takes a moment: the buttons wait for it.
    private func run(_ done: String, _ action: @escaping () async throws -> Void) {
        working = true
        Task {
            do {
                try await action()
                message = done
            } catch {
                message = "That didn't work: \(error.localizedDescription)"
            }
            working = false
        }
    }
}

/// A button showing an extension's databases in a sheet, for the settings pages of what's built in.
struct DatabasesButton: View {
    let item: any DashExtension
    @State private var isShown = false

    var body: some View {
        Button("Show…") { isShown = true }
            .sheet(isPresented: $isShown) {
                VStack(spacing: 0) {
                    Form { ForEach(item.databases, id: \.name) { DatabaseSection(spec: $0, item: item) } }
                        .formStyle(.grouped)
                    Divider()
                    HStack {
                        Spacer()
                        Button("Done") { isShown = false }.keyboardShortcut(.defaultAction)
                    }
                    .padding(12)
                }
                .frame(width: 560, height: 520)
            }
    }
}
