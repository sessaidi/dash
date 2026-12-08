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
