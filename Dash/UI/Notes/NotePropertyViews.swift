import DashKitUI
import SwiftUI

/// Colours for property values: words with a known meaning (done, open, in review, draft,
/// blocked) get theirs, other options a colour by their place in the list.
enum NoteValueColor {
    static let palette: [Color] = [.blue, .orange, .purple, .red, .green, .teal, .pink, .indigo, .brown, .mint]

    static func color(_ value: String, options: [String]) -> Color {
        switch value.lowercased() {
        case "done", "closed", "shipped", "resolved": return .green
        case "open", "in progress", "active": return .blue
        case "in review", "review", "waiting": return .orange
        case "draft", "todo", "to do", "planned", "proposed": return .gray
        case "blocked", "failed", "cancelled": return .red
        default: break
        }
        let index = options.firstIndex(of: value) ?? abs(value.hashValue)
        return palette[index % palette.count]
    }
}

/// A select value: a coloured capsule with a dot, as in the design's status column.
struct NoteStatusChip: View {
    let value: String
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(value).lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(color.opacity(0.12), in: .capsule)
    }
}

/// A group or type label: a tinted rounded badge.
struct NoteGroupBadge: View {
    let value: String
    let color: Color

    var body: some View {
        Text(value)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: .rect(cornerRadius: 5))
    }
}

/// A tag (multi-select value): a quiet grey capsule.
struct NoteTagChip: View {
    let value: String

    var body: some View {
        Text(value)
            .font(.caption)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(.quaternary, in: .rect(cornerRadius: 4))
    }
}

/// A Dash link (ticket, service, PR): its key in monospace with a dot. Live status comes with
/// the links phase.
struct NoteLinkChip: View {
    let value: String
    let type: NotePropertyType

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(type == .service ? Color.green : .blue).frame(width: 6, height: 6)
            Text(value).font(.caption.monospaced()).lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.separator))
    }
}

/// A person: initials in a tinted circle, then the name ("maya-chen" → MC, Maya Chen).
struct NotePersonLabel: View {
    let value: String
    var showsName = true

    var body: some View {
        HStack(spacing: 6) {
            Text(Self.initials(value))
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Self.color(value))
                .frame(width: 20, height: 20)
                .background(Self.color(value).opacity(0.18), in: .circle)
            if showsName { Text(Self.name(value)).lineLimit(1) }
        }
    }

    static func name(_ value: String) -> String {
        value.split { $0 == "-" || $0 == "_" || $0 == "." || $0 == " " }.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    static func initials(_ value: String) -> String {
        let parts = name(value).split(separator: " ")
        return parts.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    static func color(_ value: String) -> Color {
        NoteValueColor.palette[abs(value.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % NoteValueColor.palette.count]
    }
}

/// A property's value in a table cell or on a card, shown by its type.
struct NotePropertyValue: View {
    let definition: NotePropertyDefinition
    let value: NoteFrontMatter.Value?
    var date: Date?

    var body: some View {
        switch definition.type {
        case _ where value == nil && definition.type != .date:
            Text("—").foregroundStyle(.tertiary)
        case .select:
            let text = value?.text ?? ""
            NoteStatusChip(value: text, color: NoteValueColor.color(text, options: definition.options))
        case .multiSelect:
            HStack(spacing: 4) { ForEach(value?.items ?? [], id: \.self) { NoteTagChip(value: $0) } }
        case .person:
            HStack(spacing: 4) { ForEach(value?.items ?? [], id: \.self) { NotePersonLabel(value: $0) } }
        case .ticket, .service, .pr:
            HStack(spacing: 4) { ForEach(value?.items ?? [], id: \.self) { NoteLinkChip(value: $0, type: definition.type) } }
        case .date:
            if let date { Text(Self.short(date)).foregroundStyle(.primary) } else { Text("No date").foregroundStyle(.secondary) }
        case .checkbox:
            Image(systemName: ["true", "yes"].contains(value?.text.lowercased() ?? "") ? "checkmark.square.fill" : "square")
                .foregroundStyle(.secondary)
        case .text:
            Text(value?.text ?? "").lineLimit(1)
        }
    }

    /// "16 Nov", with the year when it isn't this one.
    static func short(_ date: Date) -> String {
        Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
            ? date.formatted(.dateTime.day().month(.abbreviated)) : date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

/// A cell that edits its property in place: a menu for options (select, folder), a popover for
/// the rest (a text field, comma-separated for lists; a date picker; a checkbox). Titles and the
/// file dates aren't editable here.
struct NoteEditableValue: View {
    let definition: NotePropertyDefinition
    let row: NoteRow
    let set: (NoteFrontMatter.Value?) -> Void
    @State private var editing = false

    private var editable: Bool {
        ![NotePropertyDefinition.title.key, NotePropertyDefinition.created.key, NotePropertyDefinition.edited.key].contains(definition.key)
    }

    var body: some View {
        let value = row.value(definition.key)
        let shown = NotePropertyValue(definition: definition, value: value, date: definition.type == .date ? row.date(definition.key) : nil)
        if !editable {
            shown
        } else if definition.type == .select, !definition.options.isEmpty {
            Menu {
                // Picking the value it already has does nothing (for Folder, it would take a sub-note out of its parent).
                ForEach(definition.options, id: \.self) { option in Button(option) { if value?.text != option { set(.text(option)) } } }
                Divider()
                Button(definition.key == NotePropertyDefinition.folder.key ? "Top Level" : "Clear") { set(nil) }
            } label: { shown }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help(definition.key == NotePropertyDefinition.folder.key ? "Move to another folder" : "Change \(definition.name)")
        } else {
            Button { editing = true } label: { shown.contentShape(.rect) }
                .buttonStyle(.plain)
                .help("Edit \(definition.name)")
                .popover(isPresented: $editing, arrowEdge: .bottom) {
                    NoteValueEditor(definition: definition, value: value, date: row.date(definition.key)) { newValue in
                        set(newValue)
                        editing = false
                    }
                }
        }
    }
}

/// The popover behind an editable cell.
private struct NoteValueEditor: View {
    let definition: NotePropertyDefinition
    let value: NoteFrontMatter.Value?
    let date: Date?
    let save: (NoteFrontMatter.Value?) -> Void
    @State private var text = ""
    @State private var day = Date.now
    @State private var checked = false

    private var isList: Bool { [.multiSelect, .person, .ticket, .service, .pr].contains(definition.type) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(definition.name).font(.headline)
            switch definition.type {
            case .date:
                DatePicker(definition.name, selection: $day, displayedComponents: .date).datePickerStyle(.graphical).labelsHidden()
            case .checkbox:
                Toggle(definition.name, isOn: $checked)
            default:
                TextField(placeholder, text: $text).textFieldStyle(.roundedBorder).frame(width: 260).onSubmit(commit)
                if isList { Text("Separate values with commas.").font(.caption).foregroundStyle(.secondary) }
            }
            HStack {
                Button("Clear", role: .destructive) { save(nil) }
                Spacer()
                Button("Done", action: commit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .onAppear {
            text = isList ? (value?.items ?? []).joined(separator: ", ") : value?.text ?? ""
            day = date ?? .now
            checked = ["true", "yes"].contains(value?.text.lowercased() ?? "")
        }
    }

    private var placeholder: String {
        switch definition.type {
        case .person: "e.g. maya-chen"
        case .ticket: "e.g. KAN-123"
        case .service: "e.g. billing-api"
        case .pr: "e.g. acme/billing-api#12"
        default: definition.name
        }
    }

    private func commit() {
        switch definition.type {
        case .date: save(.text(NoteDate.string(day)))
        case .checkbox: save(.text(checked ? "true" : "false"))
        default:
            if isList {
                let items = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                // One person or link stays a plain value; tags are always a list.
                save(items.isEmpty ? nil : items.count == 1 && definition.type != .multiSelect ? .text(items[0]) : .list(items))
            } else {
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                save(trimmed.isEmpty ? nil : .text(trimmed))
            }
        }
    }
}
