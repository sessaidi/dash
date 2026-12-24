import DashKitUI
import SwiftUI

/// The Table view: one row per note, grouped by a property, a column per visible property,
/// and a summary row. Clicking a header sorts by it; clicking a row opens the note; a select
/// cell changes the value in place.
struct NotesTableView<RowMenu: View>: View {
    let model: NoteCollectionModel
    let open: (NoteFile) -> Void
    @ViewBuilder let menu: (NoteFile) -> RowMenu
    @State private var collapsed: Set<String> = []
    @State private var hovered: NoteID?
    /// The width the table has; spare room goes to the title (up to 520) then to the other columns.
    @State private var available: CGFloat = 0

    private var config: NoteViewConfig { model.view }
    private var tall: Bool { config.option("rowHeight", "compact") == "tall" }
    private var wraps: Bool { config.option("longText", "cut") == "wrap" }
    private var numbered: Bool { config.option("rowNumbers", "hidden") == "shown" }

    var body: some View {
        let columns = model.columns
        let groups = model.groups
        let fixed = CGFloat(columns.count) * 8 + (numbered ? 36 : 0) + 32
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(groups) { group in
                        if model.view.groupBy != nil { groupHeader(group, columns: columns) }
                        if !collapsed.contains(group.id) {
                            ForEach(Array(group.rows.enumerated()), id: \.element.id) { index, row in
                                rowView(row, number: index + 1, columns: columns)
                            }
                        }
                    }
                    if config.summaryRow { summary(columns) }
                } header: {
                    header(columns)
                }
            }
            .frame(minWidth: columns.map(width).reduce(0, +) + fixed, alignment: .leading)
            .padding(.bottom, 12)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            available = width - fixed
        }
        .onAppear {
            if config.collapseGroups { collapsed = Set(groups.map(\.id)) }
        }
    }

    // MARK: Columns

    private func width(_ definition: NotePropertyDefinition) -> CGFloat {
        let columns = model.columns
        let base = columns.map(Self.width).reduce(0, +)
        let spare = max(0, available - base)
        let toTitle = min(spare, 240)
        if definition.key == NotePropertyDefinition.title.key { return Self.width(definition) + toTitle }
        return Self.width(definition) + (columns.count > 1 ? (spare - toTitle) / CGFloat(columns.count - 1) : 0)
    }

    private static func width(_ definition: NotePropertyDefinition) -> CGFloat {
        switch definition.type {
        case _ where definition.key == NotePropertyDefinition.title.key: 280
        case .select, .checkbox: 120
        case .date: 100
        case .person: 160
        case .multiSelect: 170
        case .ticket, .pr: 170
        case .service: 140
        case .text: 180
        }
    }

    private func header(_ columns: [NotePropertyDefinition]) -> some View {
        HStack(spacing: 0) {
            if numbered { Text("#").frame(width: 36, alignment: .leading) }
            ForEach(columns) { column in
                let sorted = config.sort.first?.property == column.key ? config.sort.first?.direction : nil
                Menu {
                    Button("Sort Ascending", systemImage: "arrow.up") { model.updateView { $0.sort = [NoteSort(property: column.key, direction: .asc)] } }
                    Button("Sort Descending", systemImage: "arrow.down") { model.updateView { $0.sort = [NoteSort(property: column.key, direction: .desc)] } }
                    if column.type.groups, column.key != NotePropertyDefinition.title.key {
                        Button("Group by \(column.name)", systemImage: "rectangle.3.group") { model.updateView { $0.groupBy = column.key } }
                    }
                    if column.key != NotePropertyDefinition.title.key {
                        Divider()
                        Button("Hide", systemImage: "eye.slash") { model.updateView { $0.properties.removeAll { $0 == column.key } } }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: column.key == NotePropertyDefinition.title.key ? "textformat" : column.type.systemImage)
                            .font(.caption2).foregroundStyle(.tertiary)
                        Text(column.name)
                        if let sorted { Image(systemName: sorted == .asc ? "arrow.up" : "arrow.down").font(.caption2).foregroundStyle(.tint) }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary).padding(.trailing, 6)
                    }
                    .contentShape(.rect)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .frame(width: width(column), alignment: .leading)
                .padding(.trailing, 8)
            }
            Spacer(minLength: 0)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func groupHeader(_ group: NoteGroup, columns: [NotePropertyDefinition]) -> some View {
        let definition = config.groupBy.flatMap(model.definition)
        let isCollapsed = collapsed.contains(group.id)
        return HStack(spacing: 8) {
            Button {
                withAnimation(.snappy) { if isCollapsed { collapsed.remove(group.id) } else { collapsed.insert(group.id) } }
            } label: {
                Image(systemName: "chevron.down").rotationEffect(.degrees(isCollapsed ? -90 : 0)).font(.caption2.weight(.bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            if let value = group.value {
                let color = NoteValueColor.color(value, options: definition?.options ?? [])
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
                NoteGroupBadge(value: value, color: color)
            } else {
                Text("No \(definition?.name.lowercased() ?? "value")").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text("\(group.rows.count)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let key = config.groupBy {
                Button("New note", systemImage: "plus") {
                    if let note = try? model.newNote(group.value.map { [key: .text($0)] } ?? [:]) { open(note) }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(group.value.map { "New note with \(definition?.name ?? key) \($0)" } ?? "New note")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.quinary)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func rowView(_ row: NoteRow, number: Int, columns: [NotePropertyDefinition]) -> some View {
        HStack(alignment: tall ? .top : .center, spacing: 0) {
            if numbered { Text("\(number)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 36, alignment: .leading) }
            ForEach(columns) { column in
                cell(row, column).frame(width: width(column), alignment: .leading).padding(.trailing, 8)
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, tall ? 9 : 6)
        .background(hovered == row.id ? AnyShapeStyle(.quinary) : AnyShapeStyle(.clear))
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
        .contentShape(.rect)
        .onHover { inside in hovered = inside ? row.id : (hovered == row.id ? nil : hovered) }
        .onTapGesture { open(row.note) }
        .contextMenu { menu(row.note) }
    }

    @ViewBuilder
    private func cell(_ row: NoteRow, _ column: NotePropertyDefinition) -> some View {
        if column.key == NotePropertyDefinition.title.key {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "doc.text").foregroundStyle(.secondary).font(.caption)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.note.title).lineLimit(wraps ? 3 : 1).fontWeight(.medium)
                    if tall, !row.preview.isEmpty { Text(row.preview).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
        } else {
            NoteEditableValue(definition: column, row: row) { value in model.set(column.key, value, on: row.note) }
        }
    }

    private func summary(_ columns: [NotePropertyDefinition]) -> some View {
        let rows = model.visibleRows
        return HStack(spacing: 0) {
            if numbered { Spacer().frame(width: 36) }
            ForEach(columns) { column in
                VStack(alignment: .leading, spacing: 3) {
                    Text(NoteQuery.summary(rows, column)).fontWeight(column.key == NotePropertyDefinition.title.key ? .semibold : .regular)
                    if let fraction = NoteQuery.doneFraction(rows, column) {
                        ProgressView(value: fraction).progressViewStyle(.linear).tint(.green).frame(width: 70)
                    }
                }
                .frame(width: width(column), alignment: .leading)
                .padding(.trailing, 8)
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.quinary)
    }
}
