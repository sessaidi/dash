import DashKit
import DashKitUI
import SwiftData
import SwiftUI

extension ExtensionHost {
    /// Settings can be opened before the scheduler starts. Use the same enabled extensions on
    /// both the agent list and its access matrix, even while the scheduler is starting up.
    var settingsAgents: [AgentHub.Entry] {
        extensions.filter { isEnabled($0) }.flatMap { owner in
            owner.agents.map { AgentHub.Entry(owner: owner, agent: $0) }
        }
    }
}

/// Settings › Agents: every background agent (yours and plugins'), one row each with its
/// schedule, latest run, today's cost and on/off; a row opens its page (role, tools, Run Now,
/// reports). Create and edit your own.
struct AgentsSettings: View {
    @Environment(ExtensionHost.self) private var host
    @Environment(\.modelContext) private var context
    @State private var hub = AgentHub.shared
    @State private var editing: CustomAgent?
    @State private var selected: String?
    /// The template "Create…" starts from; empty for a blank agent.
    @State private var template = ""
    /// Today's runs, for each agent's cost today.
    @Query private var todayRuns: [AgentRunRecord]

    init() {
        let start = Calendar.current.startOfDay(for: .now)
        _todayRuns = Query(filter: #Predicate<AgentRunRecord> { $0.startedAt >= start })
    }

    var body: some View {
        Group {
            if let id = selected, let entry = host.settingsAgents.first(where: { $0.id == id }) {
                AgentDetail(entry: entry, custom: custom(id), onBack: { selected = nil }, onEdit: { editing = $0 }, onDelete: delete)
                    .id(id)
            } else {
                list
            }
        }
        .sheet(item: $editing) { AgentEditor(agent: $0) }
    }

    private var list: some View {
        let entries = host.settingsAgents
        let costs = Dictionary(grouping: todayRuns, by: \.agentID).mapValues { runs in runs.reduce(0.0) { $0 + $1.costUSD } }
        let on = entries.filter { hub.isEnabled($0) }.count
        return SettingsPage("Agents", "Who works in the background: your agents and the ones plugins bring, when they run, what they found and what they cost.") {
            SettingsGroup("Background agents", spark: true,
                          footer: "Select an agent for its role, tools, scope, events, Run Now and reports.", accessory: {
                HStack(spacing: 8) {
                    Text("\(on) on · \(costs.values.reduce(0, +).formatted(.currency(code: "USD"))) today")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("New agent", selection: $template) {
                        Text("Blank").tag("")
                        Divider()
                        ForEach(CustomAgent.templates, id: \.name) { Text($0.name).tag($0.name) }
                    }
                    .fixedSize()
                    Button("Create…") { create(template.isEmpty ? nil : template) }
                        .buttonStyle(.borderedProminent)
                }
            }) {
                if entries.isEmpty {
                    Text("Agents work in the background with a role, the integrations you allow and a scope. Create one, or install plugins that bring theirs.")
                        .foregroundStyle(.secondary)
                } else {
                    AgentColumns()
                    ForEach(entries, id: \.id) { entry in
                        AgentRow(entry: entry, isCustom: entry.owner.id == "agents-studio", costToday: costs[entry.id] ?? 0) { selected = entry.id }
                    }
                }
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Data access: database only").font(.callout.weight(.semibold))
                        Text("Agents read the datasets integrations keep in Dash's database and never call a service themselves. Anything that would write to another service is queued and waits for your approval.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Badge("Always on")
                }
            }
            SettingsGroup("AI defaults per task", spark: true, footer: "Edit prompts and reset individual tasks in the extension’s AI tab.") {
                ForEach(host.extensions.filter { host.isEnabled($0) }, id: \.id) { item in
                    let tasks = item.aiTasks + item.agents.map(\.task).filter { agent in !item.aiTasks.contains { $0.id == agent.id } }
                    ForEach(tasks) { task in
                        TaskDefaultsRow(owner: item.id, task: task)
                    }
                }
            }
        }
    }

    private func custom(_ id: String) -> CustomAgent? {
        guard id.hasPrefix("agents-studio.") else { return nil }
        let uuid = UUID(uuidString: String(id.dropFirst("agents-studio.".count)))
        return (try? context.fetch(FetchDescriptor<CustomAgent>()))?.first { $0.id == uuid }
    }

    private func create(_ template: String?) {
        let agent = CustomAgent()
        if let template = CustomAgent.templates.first(where: { $0.name == template }) {
            agent.name = template.name
            agent.role = template.role
            agent.specialities = template.specialities
            agent.systemImage = template.icon
            agent.instructions = template.instructions
            agent.integrations = template.integrations
            agent.everyMinutes = template.every
        }
        context.insert(agent)
        try? context.save()
        editing = agent
        selected = "agents-studio.\(agent.id.uuidString)"
    }

    private func delete(_ agent: CustomAgent) {
        context.delete(agent)
        try? context.save()
        selected = nil
    }
}

/// Column widths shared by the agents table's header and rows.
private enum AgentColumn {
    static let schedule: CGFloat = 130
    static let lastRun: CGFloat = 120
    static let today: CGFloat = 64
    static let toggle: CGFloat = 40
    static let chevron: CGFloat = 16
}

private struct AgentColumns: View {
    var body: some View {
        HStack(spacing: 12) {
            Text("Agent").frame(maxWidth: .infinity, alignment: .leading)
            Text("Schedule").frame(width: AgentColumn.schedule, alignment: .leading)
            Text("Last run").frame(width: AgentColumn.lastRun, alignment: .leading)
            Text("Today").frame(width: AgentColumn.today, alignment: .trailing)
            Text("On").frame(width: AgentColumn.toggle, alignment: .leading)
            Color.clear.frame(width: AgentColumn.chevron, height: 1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }
}

/// One agent in the table: who it is, when it runs, its latest run, what it cost today, on/off.
private struct AgentRow: View {
    let entry: AgentHub.Entry
    let isCustom: Bool
    let costToday: Double
    let open: () -> Void
    @State private var hub = AgentHub.shared

    var body: some View {
        let enabled = hub.isEnabled(entry)
        let report = hub.reports(entry.id, limit: 1).first
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 10) {
                    AgentAvatar(name: entry.agent.name, seed: entry.id)
                    VStack(alignment: .leading, spacing: 2) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                Text(entry.agent.name).fontWeight(.medium)
                                Badge(isCustom ? "Yours" : entry.owner.name)
                            }.fixedSize()
                            Text(entry.agent.name).fontWeight(.medium).lineLimit(2)
                        }
                        Text(entry.agent.role.isEmpty ? entry.agent.summary : entry.agent.role)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .opacity(enabled ? 1 : 0.55)
            SchedulePicker(entry: entry)
                .frame(width: AgentColumn.schedule)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if hub.running.contains(entry.id) {
                        ProgressView().controlSize(.mini)
                        Text("Running…")
                    } else {
                        Circle().fill(AgentRowsView.color(report)).frame(width: 7, height: 7)
                        if let report {
                            RelativeTime(report.startedAt).foregroundStyle(AgentRowsView.color(report))
                        } else {
                            Text("Never").foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.callout)
                Text(enabled ? report.map(Self.outcome) ?? "Not run yet" : "Turned off")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(width: AgentColumn.lastRun, alignment: .leading)
            .help(report?.summary ?? "")
            Text(costToday.formatted(.currency(code: "USD")))
                .font(.callout.monospacedDigit())
                .frame(width: AgentColumn.today, alignment: .trailing)
            Toggle("On", isOn: Binding(get: { hub.isEnabled(entry) }, set: { hub.setEnabled(entry, $0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .frame(width: AgentColumn.toggle, alignment: .leading)
            Button(action: open) { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                .buttonStyle(.borderless)
                .frame(width: AgentColumn.chevron)
                .help("Role, tools, scope, Run Now and reports")
        }
    }

    /// The latest run in a few words: findings, nothing found, or why it failed.
    static func outcome(_ report: AgentReport) -> String {
        switch report.status {
        case .findings: report.findings.count == 1 ? "1 finding" : "\(report.findings.count) findings"
        case .ok: "No findings"
        case .skipped: "Nothing to look at"
        case .failed: "Failed: \(report.summary)"
        @unknown default: report.summary
        }
    }
}

/// The agent's initials on a tinted square; the tint stays the same for an agent across launches.
private struct AgentAvatar: View {
    let name: String
    let seed: String
    private static let tones: [Color] = [.orange, .blue, .purple, .red, .teal, .green, .pink, .indigo]

    var body: some View {
        let tone = Self.tones[seed.unicodeScalars.reduce(0) { $0 &+ Int($1.value) } % Self.tones.count]
        Text(initials)
            .font(.caption.weight(.bold))
            .foregroundStyle(tone)
            .frame(width: 30, height: 30)
            .background(tone.opacity(0.14), in: .rect(cornerRadius: 7))
    }

    private var initials: String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first) : Array(words.first?.prefix(2) ?? "")
        return String(letters).uppercased()
    }
}

/// Every how many minutes an agent runs, from common choices (plus its current one when it's
/// something else). Its page's stepper sets any multiple of five.
private struct SchedulePicker: View {
    let entry: AgentHub.Entry
    @State private var hub = AgentHub.shared
    /// Bumped on change: the interval lives in defaults, which the view doesn't observe.
    @State private var revision = 0
    private static let presets = [5, 15, 30, 60, 120, 240, 480, 720, 1440]

    var body: some View {
        let _ = revision
        let current = hub.interval(entry) ?? 0
        Picker("Schedule", selection: Binding(get: { current }, set: { hub.setInterval(entry, $0); revision += 1 })) {
            if entry.agent.schedule.everyMinutes == nil {
                Text(entry.agent.schedule.events.isEmpty ? "Not scheduled" : "On events only").tag(0)
            } else {
                Text("Use default").tag(0)
            }
            ForEach(Self.presets, id: \.self) { Text(Self.label($0)).tag($0) }
            if current != 0, !Self.presets.contains(current) { Text(Self.label(current)).tag(current) }
        }
        .labelsHidden()
    }

    static func label(_ minutes: Int) -> String {
        switch minutes {
        case 60: "Every hour"
        case 1440: "Every day"
        case let hours where hours % 60 == 0: "Every \(hours / 60) hours"
        default: "Every \(minutes) min"
        }
    }
}

/// One agent's page: what it is, when it runs, Run Now, and its reports.
private struct AgentDetail: View {
    let entry: AgentHub.Entry
    let custom: CustomAgent?
    let onBack: () -> Void
    let onEdit: (CustomAgent) -> Void
    let onDelete: (CustomAgent) -> Void
    @Environment(ExtensionHost.self) private var host
    @State private var hub = AgentHub.shared
    @State private var error: String?
    /// Bumped when the interval changes: it lives in defaults, which the view doesn't observe.
    @State private var revision = 0

    var body: some View {
        let _ = revision
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onBack) { Label("Agents", systemImage: "chevron.left") }
                .buttonStyle(.borderless)
                .padding(.horizontal, 32)
                .padding(.top, 12)
            SettingsPage(entry.agent.name, entry.agent.role.isEmpty ? entry.owner.name : entry.agent.role) {
                SettingsGroup("About") {
                    SettingsRow("Role") { Text(entry.agent.role.isEmpty ? "—" : entry.agent.role).foregroundStyle(.secondary) }
                    if !entry.agent.specialities.isEmpty {
                        SettingsRow("Specialities", entry.agent.specialities.joined(separator: ", ")) { EmptyView() }
                    }
                    SettingsRow("Access") {
                        Text(entry.agent.access == .readOnly ? "Read-only" : "Can act (asks you each time)").foregroundStyle(.secondary)
                    }
                    SettingsRow("Tools", AgentHub.tools(for: entry.agent, in: host).map(\.name).joined(separator: ", ").nonEmpty ?? "None — check its integrations are installed") {
                        EmptyView()
                    }
                    if !entry.agent.scope.isEmpty { SettingsRow("Scope", entry.agent.scope) { EmptyView() } }
                    SettingsRow("From") { Text(custom == nil ? entry.owner.name : "You").foregroundStyle(.secondary) }
                    if let custom {
                        HStack {
                            Spacer()
                            Button("Delete", systemImage: "trash", role: .destructive) { onDelete(custom) }
                            Button("Edit…") { onEdit(custom) }
                        }
                    }
                }
                SettingsGroup("When") {
                    SettingsRow("Enabled") {
                        Toggle("Enabled", isOn: Binding(get: { hub.isEnabled(entry) }, set: { hub.setEnabled(entry, $0) }))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                    }
                    SettingsRow("Schedule") {
                        Stepper(value: Binding(get: { hub.interval(entry) ?? 0 }, set: { hub.setInterval(entry, $0); revision += 1 }), in: 0...1440, step: 5) {
                            Text(hub.interval(entry).map(SchedulePicker.label) ?? "Not scheduled")
                        }
                    }
                    if !entry.agent.schedule.events.isEmpty {
                        SettingsRow("Also on", entry.agent.schedule.events.joined(separator: ", ")) { EmptyView() }
                    }
                    HStack {
                        if let error { Text(error).foregroundStyle(.red).font(.caption) }
                        Spacer()
                        Button {
                            Task {
                                do { _ = try await hub.run(entry.id, reason: "manual"); error = nil }
                                catch { self.error = error.localizedDescription }
                            }
                        } label: {
                            if hub.running.contains(entry.id) { ProgressView().controlSize(.small) } else { Text("Run Now") }
                        }
                        .disabled(hub.running.contains(entry.id))
                    }
                }
                SettingsGroup("Reports") {
                    let reports = hub.reports(entry.id, limit: 20)
                    if reports.isEmpty { Text("No runs yet.").foregroundStyle(.secondary) }
                    ForEach(reports) { report in
                        DisclosureGroup {
                            ForEach(report.findings) { finding in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(finding.severity.rawValue.uppercased()) · \(finding.title)").font(.callout.bold())
                                    if !finding.target.isEmpty { Text(finding.target).font(.caption.monospaced()).foregroundStyle(.secondary) }
                                    if !finding.detail.isEmpty { Text(finding.detail).font(.callout) }
                                    if !finding.suggestion.isEmpty { Text("→ \(finding.suggestion)").font(.callout).foregroundStyle(.secondary) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                            }
                        } label: {
                            HStack {
                                Circle().fill(AgentRowsView.color(report)).frame(width: 8, height: 8)
                                Text(report.summary).lineLimit(1)
                                Spacer()
                                Text(report.startedAt, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Creates or edits a custom agent.
private struct AgentEditor: View {
    @Bindable var agent: CustomAgent
    @Environment(ExtensionHost.self) private var host
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    private static let icons = ["person.badge.shield.checkmark", "server.rack", "shippingbox", "arrow.triangle.pull", "checklist",
                                "ladybug", "flame", "chart.line.uptrend.xyaxis", "lock.shield", "bolt.heart", "doc.text.magnifyingglass", "cloud"]

    var body: some View {
        VStack(spacing: 0) {
        Form {
            Section("Who") {
                TextField("Name", text: $agent.name)
                TextField("Role", text: $agent.role, prompt: Text("e.g. Site reliability engineer"))
                TextField("Specialities", text: Binding(get: { agent.specialities.joined(separator: ", ") },
                                                        set: { agent.specialities = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }),
                          prompt: Text("Kubernetes, PostgreSQL, incident response"))
                Picker("Icon", selection: $agent.systemImage) {
                    ForEach(Self.icons, id: \.self) { Image(systemName: $0).tag($0) }
                }
                .pickerStyle(.menu)
            }
            Section {
                TextField("What it does", text: $agent.instructions, prompt: Text("What to check, what counts as a problem, what to report."), axis: .vertical)
                    .lineLimit(4...10)
                TextField("Scope", text: $agent.scope, prompt: Text("e.g. only the prod namespace; only repos under acme/"), axis: .vertical)
                    .lineLimit(1...3)
            } header: {
                Text("Instructions")
            }
            Section {
                ForEach(host.extensions.filter { host.isEnabled($0) && !$0.tools.isEmpty && $0.id != "agents-studio" }, id: \.id) { item in
                    Toggle(isOn: Binding(get: { agent.integrations.contains(item.id) },
                                         set: { on in if on { agent.integrations.append(item.id) } else { agent.integrations.removeAll { $0 == item.id } } })) {
                        VStack(alignment: .leading) {
                            Text(item.name)
                            Text(item.tools.filter { $0.isForDashii && (agent.canAct || !$0.requiresApproval) }.map(\.name).joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                Picker("Access", selection: $agent.canAct) {
                    Text("Read-only: observe and report").tag(false)
                    Text("Can act: may change things, asks you each time").tag(true)
                }
            } header: {
                Text("Integrations it may use")
            }
            Section("When") {
                Stepper(value: $agent.everyMinutes, in: 0...1440, step: 5) {
                    Text(agent.everyMinutes == 0 ? "Not scheduled (on demand or on events)" : "Every \(agent.everyMinutes) min")
                }
                let declared = host.extensions.flatMap(\.events).map(\.kind).sorted()
                Menu("On events: \(agent.events.isEmpty ? "none" : agent.events.joined(separator: ", "))") {
                    ForEach(declared, id: \.self) { kind in
                        Toggle(kind, isOn: Binding(get: { agent.events.contains(kind) },
                                                   set: { on in if on { agent.events.append(kind) } else { agent.events.removeAll { $0 == kind } } }))
                    }
                }
                Picker("Model", selection: $agent.model) {
                    ForEach([DashiiModel.balanced, .fast, .strong]) { Text($0.displayName).tag($0.rawValue) }
                }
            }
        }
        .formStyle(.grouped)
        Divider()
        // Outside the form so they stay visible however tall the form is.
        HStack {
            if agent.name.trimmingCharacters(in: .whitespaces).isEmpty || agent.instructions.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("A name and what it does are needed.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") {
                context.rollback()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            Button("Done") {
                try? context.save()
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(agent.name.trimmingCharacters(in: .whitespaces).isEmpty || agent.instructions.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(12)
        }
        .frame(width: 560)
        .frame(minHeight: 360, idealHeight: 560, maxHeight: 620)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
