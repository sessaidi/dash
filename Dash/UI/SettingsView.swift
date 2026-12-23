import DashKit
import SwiftData
import SwiftUI

/// Stable names for Settings links. Search also finds controls by name, not just page titles.
enum SettingsDestination: String, CaseIterable {
    case general, dashii, appearance, home, persona
    case integrations, features, marketplace
    case automation, agents, access, usage
    case knowledge, notes, privacy
    case updates, advanced, debug

    static let groups: [(title: String, pages: [Self])] = [
        ("App", [.general, .dashii, .appearance, .home, .persona]),
        ("Connect", [.integrations, .features, .marketplace]),
        ("Automate", [.automation, .agents, .access, .usage]),
        ("Data", [.knowledge, .notes, .privacy]),
        ("System", [.updates, .advanced, .debug]),
    ]

    var title: String {
        switch self {
        case .privacy: "Privacy & data"
        default: rawValue.capitalized
        }
    }

    var icon: String {
        switch self {
        case .general: "sun.max"
        case .dashii: "sparkle"
        case .appearance: "circle.lefthalf.filled"
        case .home: "house"
        case .persona: "face.smiling"
        case .integrations: "link"
        case .features: "puzzlepiece.extension"
        case .marketplace: "bag"
        case .automation: "bolt"
        case .agents: "person.2"
        case .access: "lock"
        case .usage: "chart.bar"
        case .knowledge: "point.3.connected.trianglepath.dotted"
        case .notes: "doc.text"
        case .privacy: "shield"
        case .updates: "arrow.down.circle"
        case .advanced: "slider.horizontal.3"
        case .debug: "ladybug"
        }
    }

    private var keywords: String {
        switch self {
        case .general: "setup defaults"
        case .dashii: "engine location setup account login model effort chat behaviour compact tools results health DashQL"
        case .appearance: "light dark mode theme accent color colour widgets cards page strength reset"
        case .home: "suggestions daily brief name focus role"
        case .persona: "name voice mascot desktop notifications hot key shortcut tips position"
        case .integrations: "accounts plugins approval bundles connection"
        case .features: "plugins widgets"
        case .marketplace: "install plugins updates sources registry registries"
        case .automation: "rules commands hooks actions skills queue"
        case .agents: "background schedule reports AI defaults model effort"
        case .access: "agents tools permissions grants always allowed revoke approval"
        case .usage: "spend cost plan limits tokens requests"
        case .knowledge: "repositories git indexing graph history study"
        case .notes: "storage vault folder markdown writing help prompt templates export pdf"
        case .privacy: "sanitizer storage secrets tokens keychain database"
        case .updates: "version check automatically release source install"
        case .advanced: "performance background low power fetches per minute limits files"
        case .debug: "logs health diagnostics inspect tokens"
        }
    }

    func matches(_ query: String) -> Bool {
        let text = title + " " + keywords
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
    }

    /// “Updates” also occurs in Marketplace's keywords. Return prefers a page name.
    static func bestMatch(_ query: String) -> Self? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return allCases.first { $0.title.localizedCaseInsensitiveContains(trimmed) } ?? allCases.first { $0.matches(trimmed) }
    }
}

struct SettingsView: View {
    @Environment(ExtensionHost.self) private var host
    @Environment(\.colorScheme) private var scheme
    @State private var search = ""
    @FocusState private var searching: Bool

    private var matchingExtensions: [any DashExtension] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return host.extensions.filter {
            !["home", "marketplace", "notes", "knowledge", "agents-studio"].contains($0.id)
                && ($0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 220)
                .background(scheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 0.96))
            Rectangle().fill(.primary.opacity(0.10)).frame(width: 1)
            detail.id(host.settingsPage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(scheme == .dark ? Color(white: 0.115) : Color(white: 0.985))
        }
        .frame(minWidth: 900, idealWidth: 1000, minHeight: 600, idealHeight: 750)
        .navigationTitle("Settings")
        .onCommand(#selector(NSTextView.performFindPanelAction(_:))) { searching = true }
        .onChange(of: host.settingsPage) { search = "" }
    }

    private var sidebar: some View {
        let items = matchingExtensions
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search settings", text: $search)
                    .textFieldStyle(.plain).focused($searching)
                    .onSubmit {
                        if let page = SettingsDestination.bestMatch(search) { select(page) }
                        else if let item = items.first { show(item) }
                    }
                if !search.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { search = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .font(.callout).padding(.horizontal, 8).frame(height: 27)
            .background(.primary.opacity(0.055), in: .rect(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(searching ? Color.accentColor.opacity(0.6) : .clear))
            .padding(.horizontal, 3).padding(.top, 10)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(SettingsDestination.groups, id: \.title) { group in
                            let pages = group.pages.filter { $0.matches(search) }
                            if !pages.isEmpty {
                                caption(group.title)
                                ForEach(pages, id: \.self) { page in
                                    entry(page.title, icon: page.icon, selected: page == host.settingsPage, count: count(page)) {
                                        select(page)
                                    }.id(page)
                                }
                            }
                        }
                        if !items.isEmpty {
                            caption("Plugins")
                            ForEach(items, id: \.id) { item in
                                entry(item.name, icon: item.systemImage, selected: host.managerSelection == item.id) { show(item) }
                            }
                        } else if !SettingsDestination.allCases.contains(where: { $0.matches(search) }) {
                            Text("No matching settings").foregroundStyle(.secondary).padding()
                        }
                    }
                }
                .onAppear { proxy.scrollTo(host.settingsPage) }
                .onChange(of: host.settingsPage) { proxy.scrollTo(host.settingsPage) }
            }
            Text("Dash \(Updater.shared.currentVersion)").font(.caption).foregroundStyle(.secondary)
                .padding(.leading, 9).padding(.bottom, 15)
        }
        .padding(.horizontal, 10)
    }

    private func caption(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 9).padding(.top, 12).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
    }

    private func entry(_ title: String, icon: String, selected: Bool, count: Int? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 12)).frame(width: 15).opacity(selected ? 1 : 0.7)
                Text(title).fontWeight(selected ? .semibold : .regular).lineLimit(1)
                Spacer(minLength: 2)
                if let count { Text(count.formatted()).font(.callout).foregroundStyle(.secondary) }
            }
            .foregroundStyle(selected ? Color.accentColor : .primary)
            .padding(.horizontal, 9).frame(height: 27)
            .background(selected ? Color.accentColor.opacity(0.13) : .clear, in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func count(_ page: SettingsDestination) -> Int? {
        guard page == .features || page == .integrations else { return nil }
        return host.settingsItems(page == .features ? .feature : .integration).count
    }

    private func select(_ page: SettingsDestination) {
        searching = false
        if page == .automation {
            host.automationSection = AutomationSettings.sections.first { !search.isEmpty && $0.1.localizedCaseInsensitiveContains(search) }?.0 ?? "rules"
        }
        host.settingsPage = page
        search = ""
    }

    private func show(_ item: any DashExtension) {
        searching = false
        search = ""
        host.showExtension(item)
    }

    @ViewBuilder private var detail: some View {
        @Bindable var host = host
        switch host.settingsPage {
        case .general, .dashii, .appearance, .persona: AppPreferences(page: host.settingsPage)
        case .integrations, .features: ExtensionList(layer: host.settingsPage == .integrations ? .integration : .feature)
        case .automation: AutomationSettings(section: $host.automationSection)
        case .agents: AgentsSettings()
        case .usage: UsageView()
        case .access: AccessSettings()
        case .updates: UpdateSettings()
        case .debug: DebugSettings()
        case .advanced: AdvancedSettings()
        case .privacy: PrivacySettings()
        case .marketplace, .knowledge, .notes, .home:
            if let item = host.extensions.first(where: { $0.id == host.settingsPage.rawValue }) {
                item.settingsView()
                    .modelContainer(host.container(for: item))
            } else {
                ContentUnavailableView("Not installed", systemImage: host.settingsPage.icon)
            }
        }
    }
}
