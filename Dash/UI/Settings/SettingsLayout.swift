import SwiftUI

/// Pages share a reading width and scroll independently of the Settings sidebar.
struct SettingsPage<Content: View, Accessory: View>: View {
    let title: String
    let subtitle: String
    let content: Content
    let accessory: Accessory

    init(_ title: String, _ subtitle: String, @ViewBuilder accessory: () -> Accessory = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
        self.accessory = accessory()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack(alignment: .bottom, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader)
                        Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    accessory.controlSize(.small)
                }
                content
            }
            .frame(maxWidth: 840, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 24)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.45))
    }
}

/// A card with one separator between visible rows, including rows supplied by ForEach.
struct SettingsGroup<Content: View, Accessory: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let spark: Bool
    let footer: String
    let content: Content
    let accessory: Accessory

    init(_ title: String, spark: Bool = false, footer: String = "",
         @ViewBuilder accessory: () -> Accessory = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title
        self.spark = spark
        self.footer = footer
        self.content = content()
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(title).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                if spark {
                    Image(systemName: "sparkle").font(.caption).foregroundStyle(.purple).accessibilityHidden(true)
                }
                Spacer(minLength: 6)
                accessory.controlSize(.small)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider().opacity(0.6) }
                        row.frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                    }
                }
            }
            .background(scheme == .dark ? Color.white.opacity(0.055) : Color.white, in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.1)))
            if !footer.isEmpty {
                Text(footer).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Title and optional explanation opposite a control, outside a system Form.
struct SettingsRow<Control: View>: View {
    @Environment(\.isEnabled) private var enabled
    let title: String
    let detail: String
    let control: Control

    init(_ title: String, _ detail: String = "", @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .opacity(enabled ? 1 : 0.55)
            Spacer(minLength: 0)
            control.controlSize(.small).toggleStyle(.switch)
        }
        .accessibilityElement(children: .contain)
    }
}

struct SettingsSwitch: View {
    let title: String
    let detail: String
    @Binding var value: Bool

    init(_ title: String, _ detail: String = "", isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _value = isOn
    }

    var body: some View {
        SettingsRow(title, detail) { Toggle(title, isOn: $value).labelsHidden() }
    }
}
