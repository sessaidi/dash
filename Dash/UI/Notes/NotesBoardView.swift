import DashKitUI
import SwiftUI

/// The Board view: a column per value of a select property (its options in order, then "No
/// value"), a card per note. Dragging a card to another column sets that property in the note's
/// front matter.
struct NotesBoardView<CardMenu: View>: View {
    let model: NoteCollectionModel
    let open: (NoteFile) -> Void
    @ViewBuilder let menu: (NoteFile) -> CardMenu
    @State private var target: String?

    private var config: NoteViewConfig { model.view }
    private var columnKey: String? { config.groupBy }
    private var large: Bool { config.option("cardSize", "small") == "large" }
    private var showsPreview: Bool { config.option("cardShows", "preview") == "preview" }

    var body: some View {
        if let key = columnKey, let definition = model.definition(key) {
            let groups = NoteQuery.grouped(model.visibleRows, by: key, definition: definition,
                                           showEmpty: config.option("emptyColumns", "shown") == "shown")
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(groups) { group in column(group, key: key, definition: definition) }
                }
                .padding(16)
            }
        } else {
            ContentUnavailableView {
                Label("Pick what the columns are", systemImage: "rectangle.split.3x1")
            } description: {
                Text("A board needs a select property, such as Status. Choose it in Group by.")
            }
        }
    }

    private func column(_ group: NoteGroup, key: String, definition: NotePropertyDefinition) -> some View {
        let color = group.value.map { NoteValueColor.color($0, options: definition.options) } ?? .gray
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(group.value ?? "No \(definition.name.lowercased())").font(.callout.weight(.semibold))
                Text("\(group.rows.count)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("New note", systemImage: "plus") { newNote(key: key, value: group.value) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 4)
            ForEach(group.rows) { row in card(row, columnKey: key, column: group.value) }
            Button { newNote(key: key, value: group.value) } label: {
                Label("New note", systemImage: "plus").font(.callout).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            .padding(.top, 2)
        }
        .padding(10)
        .frame(width: large ? 280 : 220, alignment: .top)
        .background(target == group.id ? AnyShapeStyle(color.opacity(0.12)) : AnyShapeStyle(.quinary), in: .rect(cornerRadius: 12))
        .dropDestination(for: String.self) { payloads, _ in
            guard let payload = payloads.first.map(Self.dragged), let row = model.rows.first(where: { $0.note.id == payload.id }) else { return false }
            model.move(row, key: key, from: payload.column, to: group.value)
            return true
        } isTargeted: { inside in
            target = inside ? group.id : (target == group.id ? nil : target)
        }
    }

    /// What a dragged card carries: the note's id, then the column it's dragged from.
    static func payload(_ note: NoteFile, column: String?) -> String {
        note.id.description + "\n" + (column.map { "=" + $0 } ?? "")
    }

    static func dragged(_ payload: String) -> (id: NoteID?, column: String?) {
        let parts = payload.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let column = parts.count > 1 && parts[1].hasPrefix("=") ? String(parts[1].dropFirst()) : nil
        return (parts.first.flatMap { NoteID(String($0)) }, column)
    }

    private func card(_ row: NoteRow, columnKey: String, column: String?) -> some View {
        let badgeKey = model.definitions.first { $0.type == .select && $0.key != columnKey }?.key
        let owner = model.definitions.first { $0.type == .person }.flatMap { row.value($0.key)?.items.first }
        let link = model.definitions.first { [.ticket, .pr].contains($0.type) }
        let date = model.definitions.first { $0.type == .date }.flatMap { row.date($0.key) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal").font(.caption2).foregroundStyle(.tertiary)
                if let badgeKey, let value = row.value(badgeKey)?.text {
                    NoteGroupBadge(value: value, color: NoteValueColor.color(value, options: model.definition(badgeKey)?.options ?? []))
                }
                Spacer()
                if let owner { NotePersonLabel(value: owner, showsName: false) }
            }
            Text(row.note.title).font(.callout.weight(.semibold)).lineLimit(large ? 3 : 2)
            if showsPreview, large, !row.preview.isEmpty {
                Text(row.preview).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            if let link {
                if let value = row.value(link.key)?.items.first {
                    NoteLinkChip(value: value, type: link.type)
                } else {
                    Text("No \(link.name.lowercased())").font(.caption).foregroundStyle(.secondary)
                }
            }
            if large, let tags = model.definitions.first(where: { $0.type == .multiSelect }).flatMap({ row.value($0.key)?.items }), !tags.isEmpty {
                HStack(spacing: 4) { ForEach(tags.prefix(4), id: \.self) { NoteTagChip(value: $0) } }
            }
            HStack {
                Text("Edited \(row.note.modified.formatted(.relative(presentation: .named)))")
                Spacer()
                Text(date.map(NotePropertyValue.short) ?? "No date")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.background, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator.opacity(0.6)))
        .contentShape(.rect)
        .onTapGesture { open(row.note) }
        .contextMenu { menu(row.note) }
        .draggable(Self.payload(row.note, column: column)) {
            Text(row.note.title).font(.callout.weight(.semibold)).padding(8).background(.background, in: .rect(cornerRadius: 8))
        }
    }

    private func newNote(key: String, value: String?) {
        if let note = try? model.newNote(value.map { [key: .text($0)] } ?? [:]) { open(note) }
    }
}
