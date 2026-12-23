import DashKit
import DashKitUI
import SwiftData
import SwiftUI

/// The actions queue: what waits for the user's approval, what can be queued (by integration),
/// what ran, and the Flows that queue actions. Settings › Automation › Actions shows everything;
/// an extension's page shows only its integrations' actions.
struct ActionsView: View {
    /// Only actions run by these integrations (an extension's page); nil for all of them.
    var integrations: Set<String>?
    @Environment(ExtensionHost.self) private var host
    @Query(sort: \AutomationHook.createdAt) private var hooks: [AutomationHook]
    @State private var working: Set<UUID> = []
    @State private var error: String?

    private var queue: ActionQueue { host.actionQueue }

    private func shown(_ action: String) -> Bool {
        guard let integrations else { return true }
        return integrations.contains(String(action.split(separator: ".").first ?? ""))
    }

    private var records: [ActionRecord] { queue.records.filter { shown($0.action) } }
    private var catalog: [ActionExecutor] { queue.catalog.filter { shown($0.id) } }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 24) {
                    count("Awaiting approval", records.filter { $0.status == .awaitingApproval }.count, tone: .warning)
                    count("Running", records.filter { $0.status == .running }.count, tone: .info)
                    count("Failed", records.filter { $0.status == .failed }.count, tone: .danger)
                    count("Done today", records.filter { $0.status == .done && Calendar.current.isDateInToday($0.finishedAt ?? .distantPast) }.count, tone: .success)
                }
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            } footer: {
                Text("Anything that changes a service is queued here and run by the integration that owns the account. Remote writes Dashii, agents, Flows and shared rules propose wait for your click; only you approve.")
            }

            let waiting = records.filter { $0.status == .awaitingApproval }
            if !waiting.isEmpty {
                Section("Awaiting your approval") {
                    ForEach(waiting) { record in approvalCard(record) }
                }
            }

            Section("Requested actions") {
                if catalog.isEmpty {
                    Text("No installed integration offers actions yet.").foregroundStyle(.secondary)
                }
                ForEach(groupedCatalog, id: \.integration) { group in
                    DisclosureGroup {
                        ForEach(group.executors, id: \.id) { executor in catalogRow(executor) }
                    } label: {
                        Label(integrationName(group.integration), systemImage: integrationIcon(group.integration))
                            .badge(group.executors.count)
                    }
                }
            }

            Section {
                let recent = records.filter { $0.status != .awaitingApproval }.prefix(50)
                if recent.isEmpty { Text("Nothing has run yet.").foregroundStyle(.secondary) }
                ForEach(Array(recent)) { record in recentRow(record) }
            } header: {
                Text("Recent actions")
            } footer: {
                if records.contains(where: { !$0.status.isOpen }) {
                    Button("Clear Finished") { queue.clearFinished { shown($0.action) } }.buttonStyle(.link)
                }
            }

            let flows = hooks.filter { hook in if case .queue(let action, _) = hook.action { shown(action) } else { false } }
            Section {
                if flows.isEmpty {
                    Text("No Flow queues these actions. In Hooks, pick “Queue an action” as a hook's action.").foregroundStyle(.secondary)
                }
                ForEach(flows) { hook in flowRow(hook) }
            } header: {
                Text("Triggers")
            } footer: {
                Text("Hooks that queue actions (Flows). Each queued row records its cause.")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Rows

    private func count(_ title: String, _ value: Int, tone: Tone) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)").font(.title2.monospacedDigit().weight(.semibold)).foregroundStyle(value == 0 ? .secondary : tone.color)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func approvalCard(_ record: ActionRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(record.action).font(.callout.monospaced().weight(.medium))
                if !record.target.isEmpty { Text("on \(record.target)").font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Badge(record.effect == .remoteWrite ? "Writes to \(integrationName(String(record.action.split(separator: ".").first ?? "")))" : "Local",
                      tone: record.effect == .remoteWrite ? .warning : .neutral)
            }
            Text("Requested by \(record.requester.label)").font(.caption).foregroundStyle(.secondary)
            Text(record.summary)
            if let cause = record.cause { Text("Cause: \(cause)").font(.caption).foregroundStyle(.secondary) }
            if record.input != [:] {
                DisclosureGroup("Input") {
                    Text(record.input.jsonString()).font(.caption.monospaced()).textSelection(.enabled)
                }
                .font(.caption)
            }
            HStack {
                Spacer()
                Button("Reject") { queue.reject(record.id) }
                Button("Approve") { run(record.id) { await queue.approve($0) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(working.contains(record.id))
            }
        }
        .padding(.vertical, 4)
    }

    private func catalogRow(_ executor: ActionExecutor) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(executor.id).font(.callout.monospaced())
                Text(executor.title).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(executor.effect == .remoteWrite ? "Remote write · needs approval" : "Local").font(.caption).foregroundStyle(.secondary)
            Badge(executor.risk.rawValue.capitalized, tone: executor.risk == .high ? .danger : executor.risk == .medium ? .warning : .neutral)
            Text(executor.undo == nil ? "No undo" : "Undo").font(.caption).foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
        }
    }

    private func recentRow(_ record: ActionRecord) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StatusDot(tone(record.status))
            VStack(alignment: .leading, spacing: 2) {
                Text(record.summary).lineLimit(1)
                HStack(spacing: 6) {
                    Text(record.action).font(.caption.monospaced())
                    Text("· \(record.requester.label)")
                    Text("· \(record.attempts) of \(record.maxAttempts)")
                    if let duration = record.duration { Text("· \(Self.format(duration))") }
                }
                .font(.caption).foregroundStyle(.secondary)
                if let error = record.error, record.status == .failed { Text(error).font(.caption).foregroundStyle(.red).lineLimit(2) }
            }
            Spacer()
            Text(record.status.label).font(.caption).foregroundStyle(.secondary)
            if record.status == .failed {
                Button("Retry") { run(record.id) { await queue.retry($0) } }.disabled(working.contains(record.id))
            }
            if record.canUndo, !Self.hasReversal(record, in: queue.records) {
                Button("Undo") { undo(record.id) }.disabled(working.contains(record.id))
            }
            RelativeTime(record.finishedAt ?? record.createdAt).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func flowRow(_ hook: AutomationHook) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(hook.trigger.summary)
                Text("Queues \(hook.action.summary.replacingOccurrences(of: "Queue ", with: "")) · \(hook.sharedBy.map { "Shared rule by \($0)" } ?? "Flow"): \(hook.name)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(hook.enabled ? "On" : "Paused", isOn: Binding(get: { hook.enabled }, set: { hook.enabled = $0; try? host.context.save() }))
                .toggleStyle(.switch).controlSize(.small)
        }
    }

    // MARK: Helpers

    private func run(_ id: UUID, _ work: @escaping (UUID) async -> some Any) {
        working.insert(id)
        error = nil
        Task {
            _ = await work(id)
            working.remove(id)
            if let record = queue.record(id), record.status == .failed { error = record.error }
        }
    }

    /// Runs the reversal and shows why when it fails: the original stays undoable then.
    private func undo(_ id: UUID) {
        working.insert(id)
        error = nil
        Task {
            do {
                let reversal = try await queue.undo(id)
                if reversal.status == .failed { error = reversal.error ?? "The undo failed." }
            } catch {
                self.error = error.localizedDescription
            }
            working.remove(id)
        }
    }

    /// Whether a reversal of this record was queued after it and hasn't failed (it may be waiting,
    /// running, or a retried one that worked): undoing again would reverse it twice.
    static func hasReversal(_ record: ActionRecord, in records: [ActionRecord]) -> Bool {
        guard record.undo != nil else { return false }
        // The queue links a reversal to what it undoes (`undoes`, DashKit 2.7).
        return records.contains { $0.undoes == record.id && $0.status != .failed }
    }

    private var groupedCatalog: [(integration: String, executors: [ActionExecutor])] {
        Dictionary(grouping: catalog, by: \.integration).map { ($0.key, $0.value.sorted { $0.id < $1.id }) }.sorted { $0.integration < $1.integration }
    }

    private func integrationName(_ id: String) -> String {
        id == "dash" ? "Dash (local)" : host.extensions.first { $0.id == id }?.name ?? id
    }

    private func integrationIcon(_ id: String) -> String {
        id == "dash" ? "macwindow" : host.extensions.first { $0.id == id }?.systemImage ?? "puzzlepiece.extension"
    }

    private func tone(_ status: ActionStatus) -> Tone {
        switch status {
        case .done: .success
        case .failed: .danger
        case .awaitingApproval: .warning
        case .running, .queued: .info
        case .rejected, .cancelled: .neutral
        @unknown default: .neutral
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        seconds < 1 ? "\(Int(seconds * 1000)) ms" : seconds < 60 ? String(format: "%.1f s", seconds) : "\(Int(seconds / 60)) min"
    }
}
