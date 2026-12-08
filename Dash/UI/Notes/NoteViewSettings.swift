import DashKitUI
import SwiftUI

/// The sections of View settings.
enum NoteViewSettingsPane: String, CaseIterable, Identifiable {
    case view = "View", filters = "Filters", sortGroup = "Sort and group", visible = "Visible properties"
    case definitions = "Property definitions", saved = "Where it is saved"

    var id: String { rawValue }
}

/// View settings (from the ⋯ button): how the collection is shown, its filters, sort and
/// groups, which properties show, what each property is, and the file it's all saved in.
/// Changes save as you go; nothing is written to the notes themselves.
struct NoteViewSettings: View {
    let model: NoteCollectionModel
    @State var pane: NoteViewSettingsPane
    /// The note whose front matter "Where it is saved" shows.
    let sample: NoteRow?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "slider.horizontal.3")
                    .font(.title3).foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    .frame(width: 36, height: 36)
                    .background(Color(nsColor: .labelColor), in: .rect(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text("View settings").font(.headline)
                    Text("\(model.collection.name) · \(model.viewType.title) · saved to \(model.viewFilePath)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).lineLimit(1)
                } else {
                    Label("Saved", systemImage: "circle.fill").font(.caption).foregroundStyle(.secondary).labelStyle(SavedLabelStyle())
                }
            }
            .padding(16)
            Divider()
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(NoteViewSettingsPane.allCases) { item in
                        Button { pane = item } label: {
                            Text(item.rawValue)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(pane == item ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
                                .foregroundStyle(pane == item ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(10)
                .frame(width: 190)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(pane.rawValue).font(.title3.weight(.semibold))
                        content
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
            HStack {
                Text("Changes save as you go. Nothing is written to the notes themselves.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 780, height: 600)
    }

    @ViewBuilder
    private var content: some View {
        switch pane {
        case .view: viewPane
        case .filters: filtersPane
        case .sortGroup: sortGroupPane
        case .visible: visiblePane
        case .definitions: definitionsPane
        case .saved: savedPane
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: View

    private var viewPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            note("How the collection \(model.collection.name) is shown. The same notes appear in every view.")
            Text("View type").font(.callout.weight(.semibold))
            Picker("View type", selection: Binding(get: { model.viewType }, set: { model.viewType = $0 })) {
                ForEach(NoteViewType.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Text("View name").font(.callout.weight(.semibold))
            TextField("Name", text: Binding(get: { model.view.name }, set: { name in model.updateView { $0.name = name } }))
                .textFieldStyle(.roundedBorder)
            Text("\(model.viewType.title) options").font(.callout.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                switch model.viewType {
                case .table:
                    GridRow {
                        option("Row height", "rowHeight", ["compact": "Compact", "tall": "Tall"], fallback: "compact", hint: "Tall shows two lines of preview.")
                        option("Long text", "longText", ["cut": "Cut off", "wrap": "Wrap"], fallback: "cut", hint: "Wrap makes rows grow to fit titles.")
                    }
                    GridRow {
                        option("Row numbers", "rowNumbers", ["hidden": "Hidden", "shown": "Shown"], fallback: "hidden", hint: "Handy when you talk about rows in a meeting.")
                        Color.clear.frame(height: 1)
                    }
                case .board:
                    GridRow {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Columns by").font(.caption)
                            Picker("Columns by", selection: Binding(get: { model.view.groupBy ?? "" }, set: { key in model.updateView { $0.groupBy = key.isEmpty ? nil : key } })) {
                                ForEach(model.definitions.filter { $0.type == .select || $0.type == .person }) { Text($0.name).tag($0.key) }
                            }
                            .labelsHidden()
                            Text("Dragging a card between columns changes this property.").font(.caption2).foregroundStyle(.secondary)
                        }
                        option("Card size", "cardSize", ["small": "Small", "large": "Large"], fallback: "small", hint: "Large cards show the preview and all tags.")
                    }
                    GridRow {
                        option("Card shows", "cardShows", ["preview": "Preview text", "properties": "Properties only"], fallback: "preview", hint: "Visible properties decide which properties.")
                        option("Empty columns", "emptyColumns", ["shown": "Shown", "hidden": "Hidden"], fallback: "shown", hint: "Hidden columns come back when a card lands in them.")
                    }
                }
            }
            .padding(12)
            .background(.quinary, in: .rect(cornerRadius: 8))
        }
    }

    private func option(_ title: String, _ key: String, _ choices: [String: String], fallback: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption)
            Picker(title, selection: Binding(get: { model.view.option(key, fallback) }, set: { value in model.updateView { $0.options[key] = value } })) {
                ForEach(choices.keys.sorted(), id: \.self) { Text(choices[$0] ?? $0).tag($0) }
            }
            .labelsHidden()
            Text(hint).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Filters

    private var filtersPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            note("Only notes that match are shown. Filters are saved with the view, not in the notes.")
            HStack {
                Text("Match")
                Picker("Match", selection: Binding(get: { model.view.filter.match }, set: { match in model.updateView { $0.filter.match = match } })) {
                    Text("all").tag(NoteFilter.Match.all)
                    Text("any").tag(NoteFilter.Match.any)
                }
                .labelsHidden().fixedSize()
                Text("of these rules")
            }
            ForEach(Array(model.view.filter.rules.enumerated()), id: \.element.id) { index, rule in
                HStack(spacing: 8) {
                    Text("\(index + 1)").font(.caption).foregroundStyle(.secondary).frame(width: 16)
                    Picker("Property", selection: ruleBinding(rule.id, \.property)) {
                        ForEach(model.allProperties) { Text($0.name).tag($0.key) }
                    }
                    .labelsHidden()
                    Picker("Operator", selection: ruleBinding(rule.id, \.op)) {
                        ForEach(NoteFilterOp.available(for: model.definition(rule.property)?.type ?? .text)) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    if rule.op.needsValue { valueField(rule) }
                    Button("Remove", systemImage: "xmark") { model.updateView { $0.filter.rules.removeAll { $0.id == rule.id } } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            HStack {
                Menu("Add filter", systemImage: "plus") {
                    ForEach(model.allProperties) { property in
                        Button(property.name) { model.updateView { $0.filter.rules.append(Self.rule(for: property)) } }
                    }
                }
                .fixedSize()
                Text("\(NoteQuery.filtered(model.rows, model.view.filter, definitions: model.allProperties).count) of \(model.rows.count) notes match")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    /// A first rule for a property: "is" its first option, "contains" for text.
    static func rule(for property: NotePropertyDefinition) -> NoteFilterRule {
        let op = NoteFilterOp.available(for: property.type).first ?? .is
        return NoteFilterRule(property: property.key, op: op, value: property.options.first ?? "")
    }

    @ViewBuilder
    private func valueField(_ rule: NoteFilterRule) -> some View {
        let definition = model.definition(rule.property)
        if let definition, [.select, .multiSelect].contains(definition.type), !definition.options.isEmpty {
            Picker("Value", selection: ruleBinding(rule.id, \.value)) {
                ForEach(definition.options, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
        } else {
            TextField(definition?.type == .date ? "YYYY-MM-DD" : "Value", text: ruleBinding(rule.id, \.value)).textFieldStyle(.roundedBorder)
        }
    }

    private func ruleBinding<Value>(_ id: UUID, _ path: WritableKeyPath<NoteFilterRule, Value>) -> Binding<Value> {
        Binding {
            model.view.filter.rules.first { $0.id == id }![keyPath: path]
        } set: { value in
            model.updateView { view in
                guard let index = view.filter.rules.firstIndex(where: { $0.id == id }) else { return }
                view.filter.rules[index][keyPath: path] = value
                // A new property may not support the operator: take its first one.
                let type = model.definition(view.filter.rules[index].property)?.type ?? .text
                if !NoteFilterOp.available(for: type).contains(view.filter.rules[index].op) {
                    view.filter.rules[index].op = NoteFilterOp.available(for: type).first ?? .is
                }
            }
        }
    }

    // MARK: Sort and group

    private var sortGroupPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            note("Sort orders notes inside each group. Groups follow the order of the property options.")
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sort by").font(.callout.weight(.semibold))
                    Picker("Sort by", selection: Binding(get: { model.view.sort.first?.property ?? "edited" },
                                                         set: { key in model.updateView { $0.sort = [NoteSort(property: key, direction: $0.sort.first?.direction ?? .desc)] } })) {
                        ForEach(model.allProperties) { Text($0.name).tag($0.key) }
                    }
                    .labelsHidden()
                }
                Picker("Direction", selection: Binding(get: { model.view.sort.first?.direction ?? .desc },
                                                       set: { direction in model.updateView { $0.sort = [NoteSort(property: $0.sort.first?.property ?? "edited", direction: direction)] } })) {
                    Text("Ascending").tag(NoteSort.Direction.asc)
                    Text("Descending").tag(NoteSort.Direction.desc)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.viewType == .board ? "Columns by" : "Group by").font(.callout.weight(.semibold))
                    Picker("Group by", selection: Binding(get: { model.view.groupBy ?? "" }, set: { key in model.updateView { $0.groupBy = key.isEmpty ? nil : key } })) {
                        if model.viewType == .table { Text("None").tag("") }
                        ForEach(model.allProperties.filter { $0.type.groups && $0.key != NotePropertyDefinition.title.key }) { Text($0.name).tag($0.key) }
                    }
                    .labelsHidden()
                }
            }
            HStack(spacing: 20) {
                Toggle("Show empty groups", isOn: Binding(get: { model.view.showEmptyGroups }, set: { on in model.updateView { $0.showEmptyGroups = on } }))
                Toggle("Collapse groups on open", isOn: Binding(get: { model.view.collapseGroups }, set: { on in model.updateView { $0.collapseGroups = on } }))
                Toggle("Show a summary row", isOn: Binding(get: { model.view.summaryRow }, set: { on in model.updateView { $0.summaryRow = on } }))
            }
            .toggleStyle(.checkbox)
        }
    }

    // MARK: Visible properties

    private var visiblePane: some View {
        let shown = model.view.properties
        let ordered = shown.compactMap(model.definition) + model.allProperties.filter { !shown.contains($0.key) && $0.key != NotePropertyDefinition.title.key }
        return VStack(alignment: .leading, spacing: 12) {
            note("Choose which properties appear and in what order. Title is always shown.")
            VStack(spacing: 0) {
                row(NotePropertyDefinition.title, shown: true, index: nil, count: 0)
                ForEach(Array(ordered.enumerated()), id: \.element.id) { index, property in
                    Divider()
                    row(property, shown: shown.contains(property.key), index: shown.firstIndex(of: property.key), count: shown.count)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
        }
    }

    private func row(_ property: NotePropertyDefinition, shown: Bool, index: Int?, count: Int) -> some View {
        HStack {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
            Text(property.name)
            Spacer()
            Text(property.isBuiltIn && property.key != "title" ? "Built in" : property.type.title).font(.caption).foregroundStyle(.secondary).frame(width: 120, alignment: .leading)
            if let index {
                Button("Up", systemImage: "arrow.up") { model.updateView { $0.properties.swapAt(index, index - 1) } }.disabled(index == 0)
                Button("Down", systemImage: "arrow.down") { model.updateView { $0.properties.swapAt(index, index + 1) } }.disabled(index >= count - 1)
            } else {
                Color.clear.frame(width: 56, height: 1)
            }
            Toggle(shown ? "Shown" : "Hidden", isOn: Binding(get: { shown }, set: { on in
                model.updateView { view in
                    if on { view.properties.append(property.key) } else { view.properties.removeAll { $0 == property.key } }
                }
            }))
            .toggleStyle(.switch).controlSize(.small)
            .disabled(property.key == NotePropertyDefinition.title.key)
            .frame(width: 110, alignment: .trailing)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    // MARK: Property definitions

    private var definitionsPane: some View {
        let counts = Dictionary(model.definitions.map { definition in (definition.key, model.rows.filter { $0.value(definition.key) != nil }.count) },
                                uniquingKeysWith: { first, _ in first })
        return VStack(alignment: .leading, spacing: 12) {
            note("Properties belong to the collection. Values are typed in each note's front matter, so renaming a property only changes how it is read.")
            VStack(spacing: 0) {
                HStack {
                    Text("Name").frame(width: 170, alignment: .leading)
                    Text("Type").frame(width: 170, alignment: .leading)
                    Text("Options").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Notes").frame(width: 44, alignment: .trailing)
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.vertical, 8)
                ForEach(model.definitions) { definition in
                    Divider()
                    definitionRow(definition, count: counts[definition.key] ?? 0)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            HStack {
                Button("Add property", systemImage: "plus") {
                    model.updateDefinitions { list in
                        var key = "property", n = 2
                        while list.contains(where: { $0.key == key }) { key = "property_\(n)"; n += 1 }
                        list.append(NotePropertyDefinition(key: key, name: NotePropertyDefinition.displayName(key), type: .text))
                    }
                }
                Text("Types: text, select, multi-select, date, person, checkbox and Dash links.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func definitionRow(_ definition: NotePropertyDefinition, count: Int) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                TextField("Name", text: Binding(get: { definition.name }, set: { name in edit(definition.key) { $0.name = name } }))
                    .textFieldStyle(.roundedBorder)
                Text("\(definition.key):").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            .frame(width: 170, alignment: .leading)
            Picker("Type", selection: Binding(get: { definition.type }, set: { type in edit(definition.key) { $0.type = type } })) {
                ForEach(NotePropertyType.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 170)
            Group {
                if definition.type == .select || definition.type == .multiSelect {
                    TextField("Options, comma-separated", text: Binding(get: { definition.options.joined(separator: ", ") }, set: { text in
                        edit(definition.key) { $0.options = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
                    }), axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                } else {
                    Text(Self.optionsHint(definition.type)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(count)").font(.callout.monospacedDigit()).frame(width: 44, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func edit(_ key: String, _ change: @escaping (inout NotePropertyDefinition) -> Void) {
        model.updateDefinitions { list in
            if let index = list.firstIndex(where: { $0.key == key }) { change(&list[index]) }
        }
    }

    static func optionsHint(_ type: NotePropertyType) -> String {
        switch type {
        case .date: "YYYY-MM-DD"
        case .person: "A name or handle, e.g. maya-chen"
        case .checkbox: "true or false"
        case .ticket, .service, .pr: "Stored as keys; live status comes from Dash's links"
        default: "Free text"
        }
    }

    // MARK: Where it is saved

    private var savedPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            note("The view lives in a small JSON file. Property values live in each note's front matter, so the Markdown files stay the source of truth.")
            HStack {
                Text("View file").font(.callout.weight(.semibold))
                Text(model.viewFilePath).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.viewFileJSON, forType: .string)
                }
            }
            code(model.viewFileJSON)
            if let sample {
                Text("Front matter of \(sample.note.title)").font(.callout.weight(.semibold))
                code(sample.matter.isEmpty ? "(none yet: set a property and it's added)" : sample.matter.render(body: ""))
            }
            note("Tickets, services and PRs are stored as keys. The view file is written only when you change something here.")
        }
    }

    private func code(_ text: String) -> some View {
        Text(text)
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.quinary, in: .rect(cornerRadius: 8))
    }
}

/// "● Saved" with a green dot.
private struct SavedLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 7)).foregroundStyle(.green)
            configuration.title
        }
    }
}
