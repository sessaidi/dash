import DashKitUI
import SwiftUI

/// A collection on screen: the header (where you are, Ask Dashii, New, ⋯), the view tabs, the
/// toolbar (filter chips, sort, group, search), then the Table or the Board.
struct NotesCollectionView<RowMenu: View, NewMenu: View, MoreMenu: View>: View {
    let model: NoteCollectionModel
    let open: (NoteFile) -> Void
    let askDashii: () -> Void
    @ViewBuilder let rowMenu: (NoteFile) -> RowMenu
    @ViewBuilder let newMenu: () -> NewMenu
    @ViewBuilder let moreMenu: () -> MoreMenu
    @State private var settings: NoteViewSettingsPane?

    var body: some View {
        VStack(spacing: 0) {
            header
            tabs
            Divider()
            toolbar
            Divider()
            if model.hasNoProperties { setUpBanner }
            Group {
                switch model.viewType {
                case .table: NotesTableView(model: model, open: open, menu: rowMenu)
                case .board: NotesBoardView(model: model, open: open, menu: rowMenu)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            footer
        }
        .sheet(item: $settings) { pane in
            NoteViewSettings(model: model, pane: pane, sample: model.visibleRows.first { !$0.matter.isEmpty } ?? model.visibleRows.first)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Text("Notes").foregroundStyle(.tint)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            Text(model.collection.name).font(.title3.weight(.semibold))
            Text("\(model.rows.count) \(model.rows.count == 1 ? "note" : "notes")").font(.callout).foregroundStyle(.secondary)
            Spacer()
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).lineLimit(1)
            }
            Button(action: askDashii) {
                Label("Ask Dashii", systemImage: "sparkle")
            }
            .buttonStyle(.bordered)
            .tint(.purple)
            .help("Ask Dashii about the notes in \(model.collection.name)")
            HStack(spacing: 0) {
                Button { newNote() } label: { Label("New", systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("n", modifiers: [.command, .option])
                    .help("New note in \(model.collection.name) (⌥⌘N)")
                Menu { newMenu() } label: { Image(systemName: "chevron.down") }
                    .menuStyle(.button)
                    .buttonStyle(.borderedProminent)
                    .menuIndicator(.hidden)
                    .fixedSize()
            }
            Menu {
                Button("View Settings…", systemImage: "slider.horizontal.3") { settings = .view }
                moreMenu()
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("View settings and more")
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(NoteViewType.allCases) { type in
                Button { model.viewType = type } label: {
                    Text(type.title)
                        .font(.callout.weight(model.viewType == type ? .semibold : .regular))
                        .foregroundStyle(model.viewType == type ? .primary : .secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .overlay(alignment: .bottom) {
                            if model.viewType == type { Rectangle().fill(.tint).frame(height: 2).offset(y: 7) }
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    /// For notes without front matter: one click adds the usual properties to fill in.
    private var setUpBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "list.bullet.rectangle")
                .font(.title3).foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(.tint.opacity(0.12), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text("These notes have no properties yet").font(.callout.weight(.semibold))
                Text("Add Status, Owner, Date and Tags to sort, group and plan with them. Click a cell to fill it in: the value goes into that note's front matter.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button("Choose…") { settings = .definitions }
            Button("Add Properties", systemImage: "plus") { model.addSuggestedProperties() }
                .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(.tint.opacity(0.06), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.tint.opacity(0.2)))
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        let config = model.view
        return HStack(spacing: 8) {
            ForEach(config.filter.rules) { rule in filterChip(rule) }
            Menu {
                ForEach(model.allProperties) { property in
                    Button(property.name) {
                        model.updateView { $0.filter.rules.append(NoteViewSettings.rule(for: property)) }
                        settings = .filters
                    }
                }
            } label: {
                Label("Filter", systemImage: "plus").font(.caption)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .overlay(Capsule().strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 2])).foregroundStyle(.separator))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            Divider().frame(height: 18)
            Menu {
                ForEach(model.allProperties) { property in
                    Button(property.name) { model.updateView { $0.sort = [NoteSort(property: property.key, direction: property.type == .date ? .desc : .asc)] } }
                }
                Divider()
                Button("Ascending") { model.updateView { if !$0.sort.isEmpty { $0.sort[0].direction = .asc } } }
                Button("Descending") { model.updateView { if !$0.sort.isEmpty { $0.sort[0].direction = .desc } } }
            } label: {
                toolbarLabel("arrow.up.arrow.down", "Sort: " + sortText(config))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            Menu {
                if model.viewType == .table { Button("None") { model.updateView { $0.groupBy = nil } } }
                ForEach(model.allProperties.filter { $0.type.groups && $0.key != NotePropertyDefinition.title.key }) { property in
                    Button(property.name) { model.updateView { $0.groupBy = property.key } }
                }
            } label: {
                toolbarLabel("rectangle.3.group", "Group by: " + (config.groupBy.flatMap(model.definition)?.name ?? "None"))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search these notes", text: Binding(get: { model.search }, set: { model.search = $0 })).textFieldStyle(.plain)
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.quinary, in: .rect(cornerRadius: 7))
            .frame(width: 220)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func toolbarLabel(_ icon: String, _ text: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
    }

    private func filterChip(_ rule: NoteFilterRule) -> some View {
        let name = model.definition(rule.property)?.name ?? rule.property
        let text = rule.op.needsValue ? "\(name) \(rule.op.symbol) \(rule.value)" : "\(name) \(rule.op.symbol)"
        return Menu {
            Button("Edit Filters…") { settings = .filters }
            Button("Remove", role: .destructive) { model.updateView { $0.filter.rules.removeAll { $0.id == rule.id } } }
        } label: {
            Text(text).font(.caption).lineLimit(1)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .overlay(Capsule().strokeBorder(.separator))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }

    private func sortText(_ config: NoteViewConfig) -> String {
        guard let sort = config.sort.first, let property = model.definition(sort.property) else { return "None" }
        if property.type == .date { return property.name + (sort.direction == .desc ? ", newest" : ", oldest") }
        return property.name + (sort.direction == .asc ? ", A–Z" : ", Z–A")
    }

    private var footer: some View {
        HStack {
            Text("Values live in each note's front matter. This view is saved in \(model.viewFilePath).")
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    /// A new note in the collection, with the values the filters ask for ("Owner = me" sets the owner).
    private func newNote() {
        var values: [String: NoteFrontMatter.Value] = [:]
        for rule in model.view.filter.rules where rule.op == .is && !rule.value.isEmpty && model.definition(rule.property)?.isBuiltIn == false {
            values[rule.property] = .text(rule.value)
        }
        if let note = try? model.newNote(values) { open(note) }
    }
}
