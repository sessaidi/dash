import DashKit
import DashKitUI
import SwiftData
import SwiftUI

/// Settings › Automation: rules Dashii follows, `/commands`, hooks, the actions queue and skills,
/// one card each on a single page. `section` is the card the page scrolls to (Dashii's
/// `open_screen` and links set it); the links row under the title sets it too.
struct AutomationSettings: View {
    @Binding var section: String

    /// The page's cards in order; the ids are `ExtensionHost.automationSection` values.
    static let sections = [("rules", "Rules"), ("commands", "Commands"), ("hooks", "Hooks"), ("actions", "Actions"), ("skills", "Skills")]

    var body: some View {
        ScrollViewReader { proxy in
            SettingsPage("Automation", "Rules Dashii follows, /commands you type, hooks that run on their own, actions waiting for you, and skills Dashii loads when needed.") {
                HStack(spacing: 14) {
                    ForEach(Self.sections, id: \.0) { item in
                        Button(item.1) {
                            // A new section scrolls through onChange below; the current one scrolls back here.
                            if section == item.0 { withAnimation { proxy.scrollTo(item.0, anchor: .top) } } else { section = item.0 }
                        }
                        .buttonStyle(.link)
                    }
                }
                SettingsGroup("Rules", spark: true) {
                    RulesEditor()
                }
                .id("rules")
                SettingsGroup("Commands", spark: true) {
                    CommandsEditor()
                }
                .id("commands")
                SettingsGroup("Hooks", spark: true, footer: "Hooks run something when an event happens, on a schedule, when Dash starts, or around Dashii's tool calls.") {
                    HooksEditor()
                }
                .id("hooks")
                SettingsGroup("Actions", spark: true) {
                    // A form of its own (also on extension pages): scrolls inside the card.
                    ActionsView()
                        .scrollContentBackground(.hidden)
                        .frame(height: 520)
                }
                .id("actions")
                SettingsGroup("Skills", spark: true, footer: "Dashii sees each skill's name and “when to use it” with every message, and loads the rest only when a task matches. Agents use them too.") {
                    SkillsEditor()
                        .frame(height: 440)
                }
                .id("skills")
            }
            // Opening the page on a card (from Dashii or a link elsewhere) scrolls to it.
            .onAppear { if section != Self.sections[0].0 { proxy.scrollTo(section, anchor: .top) } }
            .onChange(of: section) { withAnimation { proxy.scrollTo(section, anchor: .top) } }
        }
    }
}

// MARK: - Layout pieces

/// Width of the label column in the hook form.
private let fieldLabelWidth: CGFloat = 120

/// A row of the list column in a list-and-detail card; the selected one is tinted.
private struct PickRow<Content: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        Button(action: action) {
            content
                .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(selected ? AnyShapeStyle(.tint.opacity(0.15)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A label on the left and its control filling the rest, for forms outside a `Form`.
private struct Field<Control: View>: View {
    let title: String
    var alignment: VerticalAlignment = .firstTextBaseline
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: alignment, spacing: 12) {
            Text(title).foregroundStyle(.secondary).frame(width: fieldLabelWidth, alignment: .leading)
            control.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A label above its control (the command form's Name, Summary, Prompt).
private struct Stacked<Control: View>: View {
    let title: String
    @ViewBuilder let control: Control

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout)
            control
        }
    }
}

/// A titled, outlined box grouping fields (the hook form's When and Then).
private struct Fieldset<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }
}

private extension View {
    /// A `TextEditor` outside a `Form`: monospaced, with a field's background and border.
    func editorBox(minHeight: CGFloat) -> some View {
        font(.body.monospaced())
            .scrollContentBackground(.hidden)
            .frame(minHeight: minHeight)
            .padding(4)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
    }
}

// MARK: - Rules

/// Global rules plus one entry per extension (its own rules shown until customized), edited as
/// a list: each rule a sentence with a kind (Always, Never, Prefer, Note) and an on/off switch.
struct RulesEditor: View {
    /// Shows just this scope (an extension's detail page); nil lists every scope.
    var only: String?
    @Environment(ExtensionHost.self) private var host
    @State private var selection = "global"
    @State private var rules: [Rule] = []
    @State private var enabled = true
    @State private var saved: [Rule] = []
    @State private var revision = 0
    /// The scope picked while there were unsaved changes: asks to save or discard first.
    @State private var pendingScope: String?
    @FocusState private var focused: UUID?

    private var scopes: [(id: String, name: String, icon: String)] {
        [("global", "Everything", "globe")] + host.extensions.filter { host.isEnabled($0) && $0.id != "marketplace" }
            .map { ($0.id, $0.name, $0.systemImage) }
    }

    private var store: AutomationStore { AutomationStore.shared }
    private var customized: Bool { store.rule(selection) != nil }
    private var changed: Bool { rules != saved || enabled != (store.rule(selection)?.enabled ?? true) }
    private var scopeName: String { scopes.first { $0.id == selection }?.name ?? selection }

    var body: some View {
        if only == nil {
            content
        } else {
            // An extension's Rules tab has no page around it to scroll.
            ScrollView { content.padding(20) }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            if changed { unsavedBanner }
            HStack(alignment: .top, spacing: 0) {
                if only == nil {
                    scopeList.frame(width: 190)
                    Divider().padding(.horizontal, 12)
                }
                editor
            }
        }
        .onAppear { load(only ?? selection) }
        .confirmationDialog("Save the changes to the rules for \(scopeName)?", isPresented: Binding(get: { pendingScope != nil }, set: { if !$0 { pendingScope = nil } }),
                            titleVisibility: .visible, presenting: pendingScope) { next in
            Button("Save") {
                save()
                load(next)
            }
            Button("Discard Changes", role: .destructive) { load(next) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var unsavedBanner: some View {
        HStack(spacing: 10) {
            Circle().fill(.orange).frame(width: 8, height: 8)
            Text("\(Text("You have unsaved changes").bold()) to the rules for \(scopeName).\(only == nil ? " Switching scope asks first." : "")")
                .font(.callout)
            Spacer()
            Button("Discard") { load(selection) }
            Button("Save") { save() }.buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35)))
    }

    private var scopeList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(scopes, id: \.id) { scope in
                PickRow(selected: selection == scope.id, action: { request(scope.id) }) {
                    HStack {
                        Label(scope.name, systemImage: scope.icon).lineLimit(1)
                        Spacer()
                        if store.rule(scope.id) != nil { Circle().fill(.tint).frame(width: 6, height: 6).help("Customized") }
                    }
                }
            }
        }
        .id(revision)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(selection == "global" ? "Rules for every conversation" : "Rules for \(scopeName)").font(.headline)
                Spacer()
                Toggle("Use these rules", isOn: $enabled).toggleStyle(.switch).controlSize(.small)
            }
            VStack(spacing: 0) {
                if rules.isEmpty {
                    Text(selection == "global" ? "No rules yet. Add one: “Always answer in French”, “Never start agents without asking”…"
                                               : "This plugin has no rules. Add one to steer how Dashii uses it.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                ForEach($rules) { $rule in
                    RuleRow(rule: $rule, focused: $focused, move: { move(rule.id, by: $0) }) { rules.removeAll { $0.id == rule.id } }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .dropDestination(for: String.self) { items, _ in reorder(items.first, onto: rule.id) }
                    if rule.id != rules.last?.id { Divider() }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            HStack {
                Menu {
                    ForEach(Rule.Kind.allCases, id: \.self) { kind in
                        Button(kind.title, systemImage: kind.systemImage) { add(kind) }
                    }
                } label: {
                    Label("Add Rule", systemImage: "plus")
                } primaryAction: {
                    add(.always)
                }
                .fixedSize()
                Button("Ask Dashii to Improve", systemImage: "sparkles") {
                    host.draftForClaude("Review the rules for \(selection == "global" ? "everything" : selection) (rules_show) and propose better ones (automation_set_rules): ")
                }
                .buttonStyle(.borderless)
                Spacer()
                if customized, selection != "global" {
                    Button("Reset to Plugin Rules") {
                        store.resetRules(selection)
                        load(selection)
                        revision += 1
                    }
                }
                if changed { Button("Revert") { load(selection) } }
                Button("Save") { save() }
                    .keyboardShortcut(changed ? KeyboardShortcut("s", modifiers: .command) : nil)
                    .buttonStyle(.borderedProminent)
                    .disabled(!changed)
            }
            Text(selection == "global"
                 ? "Dashii follows these everywhere: the chat, plugin tasks, hooks. Turned-off rules stay here but aren't sent. Drag a rule's handle to reorder."
                 : "Dashii follows these whenever this plugin's tools or AI tasks are used. Turned-off rules stay here but aren't sent. Drag a rule's handle to reorder.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func request(_ scope: String) {
        guard scope != selection else { return }
        if changed { pendingScope = scope } else { load(scope) }
    }

    private func add(_ kind: Rule.Kind) {
        let rule = Rule(kind, "")
        rules.append(rule)
        focused = rule.id
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = rules.firstIndex(where: { $0.id == id }), rules.indices.contains(index + offset) else { return }
        rules.swapAt(index, index + offset)
    }

    /// A rule's handle dropped on another rule: it takes that rule's place.
    private func reorder(_ dragged: String?, onto target: UUID) {
        guard let dragged, let from = rules.firstIndex(where: { $0.id.uuidString == dragged }),
              let to = rules.firstIndex(where: { $0.id == target }), from != to else { return }
        rules.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    }

    private func save() {
        let set = RuleSet(rules.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty })
        store.setRules(selection, text: set.markdown, enabled: enabled)
        load(selection)
        revision += 1
    }

    private func load(_ scope: String) {
        selection = scope
        rules = store.ruleSet(scope).rules
        saved = rules
        enabled = store.rule(scope)?.enabled ?? true
    }
}

/// One rule: its kind, its sentence, a handle to reorder, on/off, delete.
private struct RuleRow: View {
    @Binding var rule: Rule
    var focused: FocusState<UUID?>.Binding
    let move: (Int) -> Void
    let delete: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Menu {
                ForEach(Rule.Kind.allCases, id: \.self) { kind in
                    Button(kind.title, systemImage: kind.systemImage) { rule.kind = kind }
                }
            } label: {
                Label(rule.kind.title, systemImage: rule.kind.systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
            .frame(width: 84, alignment: .leading)
            TextField("What Dashii should do", text: $rule.text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused(focused, equals: rule.id)
                .foregroundStyle(rule.enabled ? .primary : .secondary)
                .strikethrough(!rule.enabled, color: .secondary)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .draggable(rule.id.uuidString)
                .help("Drag to reorder")
            Toggle("", isOn: $rule.enabled).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                .help(rule.enabled ? "Turn off (kept, not sent to Dashii)" : "Turn on")
            Button(role: .destructive, action: delete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Delete this rule")
        }
        .contextMenu {
            Button("Move Up") { move(-1) }
            Button("Move Down") { move(1) }
            Divider()
            Button("Delete", role: .destructive, action: delete)
        }
    }

    private var tint: Color {
        switch rule.kind {
        case .always: .green
        case .never: .red
        case .prefer: .blue
        case .note: .secondary
        @unknown default: .secondary
        }
    }
}

// MARK: - Commands

struct CommandsEditor: View {
    @Environment(ExtensionHost.self) private var host
    @State private var selection: String?
    @State private var name = ""
    @State private var summary = ""
    @State private var prompt = ""
    /// Name, summary and prompt as loaded: Save's ⌘S only applies while they differ.
    @State private var loaded: [String] = []
    @State private var error: String?
    @State private var revision = 0

    private static let placeholders = ["{{args}}", "{{date}}"]

    var body: some View {
        let commands = AutomationStore.shared.commands
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(commands, id: \.name) { command in
                    PickRow(selected: selection == command.name, action: { load(command.name) }) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("/\(command.name)").font(.callout.monospaced())
                            Text(command.scope.flatMap { id in host.extensions.first { $0.id == id }?.name } ?? "Yours")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                Button("New Command", systemImage: "plus") { newCommand() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
            }
            .frame(width: 190)
            .id(revision)
            Divider().padding(.horizontal, 12)
            VStack(alignment: .leading, spacing: 10) {
                Text(selection.map { "/\($0)" } ?? "New command").font(.headline)
                HStack(alignment: .top, spacing: 12) {
                    Stacked(title: "Name") {
                        TextField("Name", text: $name, prompt: Text("standup")).font(.body.monospaced())
                    }
                    Stacked(title: "Summary") {
                        TextField("Description", text: $summary, prompt: Text("Write today's standup"))
                    }
                }
                Stacked(title: "Prompt") {
                    TextEditor(text: $prompt).editorBox(minHeight: 140)
                }
                HStack(spacing: 6) {
                    Text("Insert").font(.caption).foregroundStyle(.secondary)
                    ForEach(Self.placeholders, id: \.self) { token in
                        Button(token) { insert(token) }
                            .buttonStyle(.borderless)
                            .font(.caption.monospaced())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: .rect(cornerRadius: 4))
                    }
                }
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
                HStack(alignment: .firstTextBaseline) {
                    Text("Type /\(name.isEmpty ? "name" : AutomationStore.commandName(name)) in the chat or the Home ask bar. {{args}} is what you type after the name; {{date}} is today.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if selection != nil, AutomationStore.shared.savedCommand(selection ?? "") != nil {
                        Button(isPluginDefault ? "Reset to Plugin Default" : "Delete", role: .destructive) {
                            AutomationStore.shared.deleteCommand(selection ?? "")
                            revision += 1
                            selection = nil
                            newCommand()
                        }
                    }
                    Button("Save") { save() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(isDirty ? KeyboardShortcut("s", modifiers: .command) : nil)
                }
            }
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { if selection == nil { newCommand() } }
    }

    private var isDirty: Bool { loaded != [name, summary, prompt] }

    private var isPluginDefault: Bool {
        guard let selection else { return false }
        return host.extensions.contains { $0.defaultCommands.contains { $0.name == selection } }
    }

    private func insert(_ token: String) {
        let separator = prompt.isEmpty || prompt.hasSuffix(" ") || prompt.hasSuffix("\n") ? "" : " "
        prompt += separator + token
    }

    private func load(_ commandName: String) {
        guard let command = AutomationStore.shared.commands.first(where: { $0.name == commandName }) else { return }
        selection = command.name
        name = command.name
        summary = command.summary
        prompt = command.prompt
        loaded = [name, summary, prompt]
        error = nil
    }

    private func newCommand() {
        selection = nil
        name = ""
        summary = ""
        prompt = "Read my open PRs, my Jira tickets in progress and yesterday's notes, then write today's standup as a short note. {{args}}"
        loaded = [name, summary, prompt]
        error = nil
    }

    private func save() {
        do {
            let scope = AutomationStore.shared.commands.first { $0.name == selection }?.scope
            try AutomationStore.shared.saveCommand(name: name, summary: summary, prompt: prompt, scope: scope, replacing: selection)
            selection = AutomationStore.commandName(name)
            loaded = [name, summary, prompt]
            revision += 1
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Hooks

struct HooksEditor: View {
    @Environment(ExtensionHost.self) private var host
    @Query(sort: \AutomationHook.createdAt) private var hooks: [AutomationHook]
    @State private var selection: AutomationHook.ID?

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(hooks) { hook in
                    PickRow(selected: selection == hook.id, action: { selection = hook.id }) {
                        HStack {
                            StatusDot(hook.lastStatus == nil ? .neutral : hook.lastStatus == "ok" ? .success : .danger,
                                      help: hook.lastStatus ?? "Not run yet")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hook.name).lineLimit(1)
                                Text(hook.trigger.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if !hook.enabled { Text("off").font(.caption2).foregroundStyle(.tertiary) }
                        }
                    }
                }
                newHookMenu
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
                Text("Blank, or from a preset: watchers, digests, guards.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
            }
            .frame(width: 220)
            Divider().padding(.horizontal, 12)
            if let hook = hooks.first(where: { $0.id == selection }) {
                HookForm(hook: hook) { selection = nil }
                    .id(hook.id)
            } else {
                ContentUnavailableView("No hook selected", systemImage: "bolt",
                                       description: Text("Hooks run something when an event happens, on a schedule, when Dash starts, or around Dashii's tool calls."))
                    .frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        .onAppear { if selection == nil { selection = hooks.first?.id } }
    }

    /// A hook's action once its trigger changed: Block and Ask-me-first act only before a tool
    /// runs, so on any other trigger they become a notification instead of doing nothing.
    static func action(_ action: HookAction, beforeTool: Bool) -> HookAction {
        switch action {
        case .block where !beforeTool, .requireApproval where !beforeTool: .notify(title: "{{event.title}}", body: "{{event.detail}}")
        default: action
        }
    }

    private var newHookMenu: some View {
        Menu {
            Button("Blank Hook") { add(name: "New hook", trigger: .event(kind: "*", source: nil, contains: nil, criticalOnly: true),
                                       action: .notify(title: "{{event.title}}", body: "{{event.detail}}")) }
            Divider()
            let presets = HookPreset.all(host: host)
            ForEach(HookPreset.categories(host: host), id: \.self) { category in
                Menu(category) {
                    ForEach(presets.filter { $0.category == category }) { preset in
                        Button(preset.name + Self.missingNote(preset, host: host)) { add(name: preset.name, trigger: preset.trigger, action: preset.action, sharedBy: preset.sharedBy) }
                    }
                }
            }
        } label: {
            Label("New Hook…", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    /// " (needs Datadog)" when a watcher's dataset isn't available (its plugin missing or off).
    static func missingNote(_ preset: HookPreset, host: ExtensionHost) -> String {
        guard let dataset = preset.dataset else { return "" }
        let available = DashQL.engine(host: host).datasets.contains { $0.name == dataset }
        return available ? "" : " (needs its plugin)"
    }

    private func add(name: String, trigger: HookTrigger, action: HookAction, sharedBy: String? = nil) {
        let hook = AutomationHook(name: name, trigger: trigger, action: action)
        hook.sharedBy = sharedBy
        host.context.insert(hook)
        try? host.context.save()
        selection = hook.id
    }
}

/// Edits one hook: a trigger (event, schedule, launch, before/after a tool) and an action.
private struct HookForm: View {
    @Bindable var hook: AutomationHook
    let onDelete: () -> Void
    @Environment(ExtensionHost.self) private var host
    @Query(sort: \HookRun.date, order: .reverse) private var runs: [HookRun]
    @State private var testing = false
    @State private var testOutput: String?

    var body: some View {
        let mine = Array(runs.filter { $0.hookID == hook.id }.prefix(8))
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Field(title: "Name") { TextField("Name", text: $hook.name) }
                Toggle("Enabled", isOn: $hook.enabled).toggleStyle(.switch)
            }
            Fieldset(title: "When") { triggerEditor }
            Fieldset(title: "Then") {
                actionEditor
                Text("Placeholders: " + HookEngine.placeholders(for: hook.trigger).map { "{{\($0)}}" }.joined(separator: " "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if let last = mine.first {
                    StatusDot(last.succeeded ? .success : .danger)
                    Text("\(Text("Last run").bold()) · \(last.output)").font(.callout).lineLimit(2)
                    RelativeTime(last.date).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Not run yet.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Delete Hook", role: .destructive) {
                    host.context.delete(hook)
                    try? host.context.save()
                    onDelete()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                if testing { ProgressView().controlSize(.small) }
                Button("Run Now") {
                    testing = true
                    Task {
                        var values = HookEngine.baseValues()
                        values["event.title"] = "Test event"
                        values["event.detail"] = "Run from Settings"
                        testOutput = await HookEngine.shared.run(hook, values: values).output
                        testing = false
                    }
                }
                .disabled(testing)
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 8))
            if let testOutput { Text(testOutput).font(.caption.monospaced()).textSelection(.enabled).lineLimit(8) }
            if !mine.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("RECENT RUNS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(mine) { run in
                        HStack(alignment: .firstTextBaseline) {
                            StatusDot(run.succeeded ? .success : .danger)
                            Text(run.output).font(.caption).lineLimit(2)
                            Spacer()
                            RelativeTime(run.date).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear { try? host.context.save() }
    }

    // MARK: Trigger

    private enum TriggerKind: String, CaseIterable { case event, query, dataChanged, schedule, launch, beforeTool, afterTool }

    private var triggerKind: Binding<TriggerKind> {
        Binding(get: {
            switch hook.trigger {
            case .event: .event
            case .schedule: .schedule
            case .launch: .launch
            case .beforeTool: .beforeTool
            case .afterTool: .afterTool
            case .query: .query
            case .dataChanged: .dataChanged
            }
        }, set: { kind in
            switch kind {
            case .event: hook.trigger = .event(kind: "*", source: nil, contains: nil, criticalOnly: false)
            case .schedule: hook.trigger = .schedule(time: "09:00", weekdays: [2, 3, 4, 5, 6])
            case .launch: hook.trigger = .launch
            case .beforeTool: hook.trigger = .beforeTool(name: host.availableTools.first?.name ?? "*")
            case .afterTool: hook.trigger = .afterTool(name: host.availableTools.first?.name ?? "*")
            case .query: hook.trigger = .query(query: "from pods where status ~ crash", everyMinutes: 5, key: "name")
            case .dataChanged: hook.trigger = .dataChanged(kind: host.fetchers.first?.name ?? "*", query: nil, key: nil)
            }
            let action = HooksEditor.action(hook.action, beforeTool: kind == .beforeTool)
            if action != hook.action { hook.action = action }
        })
    }

    @ViewBuilder
    private var triggerEditor: some View {
        Field(title: "Trigger") {
            Picker("Trigger", selection: triggerKind) {
                Text("An event happens").tag(TriggerKind.event)
                Text("Watch: a query finds something new").tag(TriggerKind.query)
                Text("Data is stored (a database event)").tag(TriggerKind.dataChanged)
                Text("On a schedule").tag(TriggerKind.schedule)
                Text("Dash starts").tag(TriggerKind.launch)
                Text("Before Dashii runs a tool").tag(TriggerKind.beforeTool)
                Text("After Dashii ran a tool").tag(TriggerKind.afterTool)
            }
        }
        switch hook.trigger {
        case .event(let kind, let source, let contains, let criticalOnly):
            HStack {
                Field(title: "Event") {
                    TextField("Event", text: Binding(get: { kind }, set: { hook.trigger = .event(kind: $0, source: source, contains: contains, criticalOnly: criticalOnly) }),
                              prompt: Text("pr.* or meeting.ended"))
                }
                Menu("Known") {
                    Button("Any event (*)") { hook.trigger = .event(kind: "*", source: source, contains: contains, criticalOnly: criticalOnly) }
                    ForEach(knownEvents, id: \.0) { event in
                        Button("\(event.0)\(event.1.isEmpty ? "" : " — \(event.1)")") {
                            hook.trigger = .event(kind: event.0, source: source, contains: contains, criticalOnly: criticalOnly)
                        }
                    }
                }
                .fixedSize()
            }
            Field(title: "Only from") {
                TextField("Only from", text: Binding(get: { source ?? "" }, set: { hook.trigger = .event(kind: kind, source: $0.isEmpty ? nil : $0, contains: contains, criticalOnly: criticalOnly) }),
                          prompt: Text("any extension (e.g. pull-requests)"))
            }
            Field(title: "Only if it mentions") {
                TextField("Only if it mentions", text: Binding(get: { contains ?? "" }, set: { hook.trigger = .event(kind: kind, source: source, contains: $0.isEmpty ? nil : $0, criticalOnly: criticalOnly) }),
                          prompt: Text("e.g. acme/api"))
            }
            Toggle("Only critical events", isOn: Binding(get: { criticalOnly }, set: { hook.trigger = .event(kind: kind, source: source, contains: contains, criticalOnly: $0) }))
                .padding(.leading, fieldLabelWidth + 12)
        case .schedule(let time, let weekdays):
            Field(title: "Time") {
                DatePicker("Time", selection: Binding(get: { Self.date(time) }, set: { hook.trigger = .schedule(time: Self.time($0), weekdays: weekdays) }),
                           displayedComponents: .hourAndMinute)
            }
            // Not a Field: hiding labels would empty the day buttons.
            HStack(spacing: 12) {
                Text("Days").foregroundStyle(.secondary).frame(width: fieldLabelWidth, alignment: .leading)
                HStack {
                    ForEach(1...7, id: \.self) { day in
                        Toggle(Calendar.current.veryShortWeekdaySymbols[day - 1], isOn: Binding(
                            get: { weekdays.contains(day) },
                            set: { on in hook.trigger = .schedule(time: time, weekdays: on ? weekdays + [day] : weekdays.filter { $0 != day }) }))
                        .toggleStyle(.button)
                    }
                }
            }
        case .query(let query, let minutes, let key):
            Field(title: "Query") {
                TextField("Query", text: Binding(get: { query }, set: { hook.trigger = .query(query: $0, everyMinutes: minutes, key: key) }),
                          prompt: Text("from pods where restarts > 5"), axis: .vertical)
                    .font(.callout.monospaced()).lineLimit(1...4)
            }
            Field(title: "Every") {
                HStack {
                    Text("\(minutes) min").monospacedDigit()
                    Stepper("Every", value: Binding(get: { minutes }, set: { hook.trigger = .query(query: query, everyMinutes: $0, key: key) }), in: 1...240)
                }
            }
            Field(title: "Rows are the same when") {
                TextField("Rows are the same when", text: Binding(get: { key ?? "" }, set: { hook.trigger = .query(query: query, everyMinutes: minutes, key: $0.isEmpty ? nil : $0) }),
                          prompt: Text("a field, e.g. name or key (empty: the whole row)"))
            }
            Text("Dash runs the query itself, without Dashii, and fires only for rows it hasn't seen before; the first check just takes note of what's there. Easier: ask Dashii to set up a watcher.")
                .font(.caption).foregroundStyle(.secondary)
        case .dataChanged(let kind, let query, let key):
            Field(title: "When stored") {
                Picker("When stored", selection: Binding(get: { kind }, set: { hook.trigger = .dataChanged(kind: $0, query: query, key: key) })) {
                    Text("Anything").tag("*")
                    ForEach(host.fetchers.map(\.name).sorted(), id: \.self) { Text($0).tag($0) }
                    if kind != "*", !host.fetchers.contains(where: { $0.name == kind }) { Text(kind).tag(kind) }
                }
            }
            Field(title: "Only rows of") {
                TextField("Only rows of", text: Binding(get: { query ?? "" }, set: { hook.trigger = .dataChanged(kind: kind, query: $0.isEmpty ? nil : $0, key: key) }),
                          prompt: Text("optional DashQL, e.g. from prs where state = merged"), axis: .vertical)
                    .font(.callout.monospaced()).lineLimit(1...4)
            }
            Field(title: "Rows are the same when") {
                TextField("Rows are the same when", text: Binding(get: { key ?? "" }, set: { hook.trigger = .dataChanged(kind: kind, query: query, key: $0.isEmpty ? nil : $0) }),
                          prompt: Text("a field (empty: the whole row, so a changed row fires too)"))
            }
            Text("Fires when an integration stores what it fetched. With a query, only for its rows that are new or changed since last time; the first time just takes note of what's there.")
                .font(.caption).foregroundStyle(.secondary)
        case .launch:
            Text("Runs each time Dash opens.").foregroundStyle(.secondary)
        case .beforeTool(let name):
            Field(title: "Tool") { toolPicker(name) { hook.trigger = .beforeTool(name: $0) } }
        case .afterTool(let name):
            Field(title: "Tool") { toolPicker(name) { hook.trigger = .afterTool(name: $0) } }
        }
    }

    private func toolPicker(_ name: String, set: @escaping @MainActor @Sendable (String) -> Void) -> some View {
        Picker("Tool", selection: Binding(get: { name }, set: set)) {
            Text("Any tool").tag("*")
            ForEach(host.availableTools.map(\.name).sorted(), id: \.self) { Text($0).tag($0) }
            if name != "*", !host.availableTools.contains(where: { $0.name == name }) { Text(name).tag(name) }
        }
    }

    /// Declared by extensions, plus kinds already seen in the activity log.
    private var knownEvents: [(String, String)] {
        var events = host.extensions.flatMap(\.events).map { ($0.kind, $0.summary) }
        let declared = Set(events.map(\.0))
        for kind in Set(host.activity.events.map(\.kind)).sorted() where !declared.contains(kind) && !kind.hasPrefix("hook.") {
            events.append((kind, ""))
        }
        return events
    }

    // MARK: Action

    private enum ActionKind: String, CaseIterable { case prompt, command, note, notify, agent, tool, queue, shell, requireApproval, block }

    private var actionKind: Binding<ActionKind> {
        Binding(get: {
            switch hook.action {
            case .prompt: .prompt
            case .command: .command
            case .note: .note
            case .notify: .notify
            case .tool: .tool
            case .agent: .agent
            case .shell: .shell
            case .queue: .queue
            case .requireApproval: .requireApproval
            case .block: .block
            }
        }, set: { kind in
            switch kind {
            case .prompt: hook.action = .prompt(prompt: "", noteTitle: nil, notify: true)
            case .command: hook.action = .command(name: AutomationStore.shared.commands.first?.name ?? "", arguments: "", noteTitle: nil, notify: true)
            case .note: hook.action = .note(title: "{{date}} {{event.title}}", folder: nil, body: "{{event.detail}}")
            case .notify: hook.action = .notify(title: "{{event.title}}", body: "{{event.detail}}")
            case .tool: hook.action = .tool(name: host.availableTools.first?.name ?? "", input: "{}")
            case .shell: hook.action = .shell(command: "")
            case .queue: hook.action = .queue(action: host.executors.first?.id ?? "", input: "{}")
            case .agent: hook.action = .agent(id: AgentHub.shared.entries.first?.id ?? "", context: "{{count}} new: {{rows}}")
            case .requireApproval: hook.action = .requireApproval(message: "Dashii wants to run {{tool.name}}.")
            case .block: hook.action = .block(message: "Not allowed by the user's hook.")
            }
        })
    }

    @ViewBuilder
    private var actionEditor: some View {
        Field(title: "Action") {
            Picker("Action", selection: actionKind) {
                Text("Ask Dashii").tag(ActionKind.prompt)
                Text("Run a /command").tag(ActionKind.command)
                Text("Create a note").tag(ActionKind.note)
                Text("Notify me").tag(ActionKind.notify)
                Text("Wake an agent").tag(ActionKind.agent)
                Text("Run a tool").tag(ActionKind.tool)
                Text("Queue an action (a Flow)").tag(ActionKind.queue)
                Text("Run a shell command").tag(ActionKind.shell)
                if case .beforeTool = hook.trigger {
                    Text("Ask me first").tag(ActionKind.requireApproval)
                    Text("Block it").tag(ActionKind.block)
                }
            }
        }
        switch hook.action {
        case .prompt(let prompt, let noteTitle, let notify):
            Field(title: "Prompt", alignment: .top) {
                TextEditor(text: Binding(get: { prompt }, set: { hook.action = .prompt(prompt: $0, noteTitle: noteTitle, notify: notify) }))
                    .editorBox(minHeight: 90)
            }
            Field(title: "Save as note") {
                TextField("Save the answer as a note", text: Binding(get: { noteTitle ?? "" }, set: { hook.action = .prompt(prompt: prompt, noteTitle: $0.isEmpty ? nil : $0, notify: notify) }),
                          prompt: Text("Note title (empty: don't save)"))
            }
            Toggle("Notify me with the answer", isOn: Binding(get: { notify }, set: { hook.action = .prompt(prompt: prompt, noteTitle: noteTitle, notify: $0) }))
                .padding(.leading, fieldLabelWidth + 12)
        case .command(let name, let arguments, let noteTitle, let notify):
            Field(title: "Command") {
                Picker("Command", selection: Binding(get: { name }, set: { hook.action = .command(name: $0, arguments: arguments, noteTitle: noteTitle, notify: notify) })) {
                    ForEach(AutomationStore.shared.commands) { Text("/\($0.name)").tag($0.name) }
                    if !AutomationStore.shared.commands.contains(where: { $0.name == name }) { Text("/\(name)").tag(name) }
                }
            }
            Field(title: "Arguments") {
                TextField("Arguments", text: Binding(get: { arguments }, set: { hook.action = .command(name: name, arguments: $0, noteTitle: noteTitle, notify: notify) }))
            }
            Field(title: "Save as note") {
                TextField("Save the answer as a note", text: Binding(get: { noteTitle ?? "" }, set: { hook.action = .command(name: name, arguments: arguments, noteTitle: $0.isEmpty ? nil : $0, notify: notify) }),
                          prompt: Text("Note title (empty: don't save)"))
            }
            Toggle("Notify me with the answer", isOn: Binding(get: { notify }, set: { hook.action = .command(name: name, arguments: arguments, noteTitle: noteTitle, notify: $0) }))
                .padding(.leading, fieldLabelWidth + 12)
        case .note(let title, let folder, let body):
            Field(title: "Title") {
                TextField("Title", text: Binding(get: { title }, set: { hook.action = .note(title: $0, folder: folder, body: body) }))
            }
            Field(title: "Folder") {
                TextField("Folder", text: Binding(get: { folder ?? "" }, set: { hook.action = .note(title: title, folder: $0.isEmpty ? nil : $0, body: body) }),
                          prompt: Text("optional"))
            }
            Field(title: "Body", alignment: .top) {
                TextEditor(text: Binding(get: { body }, set: { hook.action = .note(title: title, folder: folder, body: $0) }))
                    .editorBox(minHeight: 90)
            }
        case .notify(let title, let body):
            Field(title: "Title") {
                TextField("Title", text: Binding(get: { title }, set: { hook.action = .notify(title: $0, body: body) }))
            }
            Field(title: "Message") {
                TextField("Message", text: Binding(get: { body }, set: { hook.action = .notify(title: title, body: $0) }))
            }
        case .tool(let name, let input):
            Field(title: "Tool") {
                Picker("Tool", selection: Binding(get: { name }, set: { hook.action = .tool(name: $0, input: input) })) {
                    ForEach(host.availableTools.map(\.name).sorted(), id: \.self) { Text($0).tag($0) }
                    if !host.availableTools.contains(where: { $0.name == name }) { Text(name).tag(name) }
                }
            }
            Field(title: "Input", alignment: .top) {
                TextEditor(text: Binding(get: { input }, set: { hook.action = .tool(name: name, input: $0) }))
                    .editorBox(minHeight: 70)
            }
        case .agent(let id, let context):
            Field(title: "Agent") {
                Picker("Agent", selection: Binding(get: { id }, set: { hook.action = .agent(id: $0, context: context) })) {
                    if id.isEmpty { Text("Pick an agent").tag("") }
                    ForEach(AgentHub.shared.entries, id: \.id) { Text($0.agent.name).tag($0.id) }
                }
            }
            Field(title: "What to tell it") {
                TextField("What to tell it", text: Binding(get: { context }, set: { hook.action = .agent(id: id, context: $0) }), axis: .vertical)
                    .lineLimit(1...4)
            }
            Text("The agent runs only when this hook fires, with what it found, then reports its findings like a scheduled run.")
                .font(.caption).foregroundStyle(.secondary)
        case .queue(let action, let input):
            Field(title: "Queued action") {
                Picker("Queued action", selection: Binding(get: { action }, set: { hook.action = .queue(action: $0, input: input) })) {
                    ForEach(host.executors, id: \.id) { Text("\($0.id) — \($0.title)").tag($0.id) }
                    if !host.executors.contains(where: { $0.id == action }) { Text(action).tag(action) }
                }
            }
            Field(title: "Input", alignment: .top) {
                TextEditor(text: Binding(get: { input }, set: { hook.action = .queue(action: action, input: $0) }))
                    .editorBox(minHeight: 70)
            }
            Label(host.actionQueue.executor(action)?.effect == .local
                  ? "Runs at once: it only changes this Mac."
                  : "Waits for your approval in the actions queue before anything is written.", systemImage: "checkmark.shield")
                .font(.caption).foregroundStyle(.secondary)
        case .shell(let command):
            Field(title: "Command") {
                TextField("Command", text: Binding(get: { command }, set: { hook.action = .shell(command: $0) }), prompt: Text("e.g. say {{event.title}}"))
                    .font(.body.monospaced())
            }
            Label("Dash asks you before every run.", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary)
        case .requireApproval(let message):
            Field(title: "Message") {
                TextField("Message", text: Binding(get: { message }, set: { hook.action = .requireApproval(message: $0) }))
            }
        case .block(let message):
            Field(title: "Reason told to Dashii") {
                TextField("Reason told to Dashii", text: Binding(get: { message }, set: { hook.action = .block(message: $0) }))
            }
        }
    }

    private static func date(_ time: String) -> Date {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        return Calendar.current.date(bySettingHour: parts.first ?? 9, minute: parts.count > 1 ? parts[1] : 0, second: 0, of: .now) ?? .now
    }

    private static func time(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
    }
}
