@_spi(DashHost) import DashKit
@_spi(DashHost) import DashKitUI
import SwiftUI

extension ExtensionHost {
    /// Keep the counts in the sidebar and the installed lists in agreement.
    func settingsItems(_ layer: ExtensionLayer) -> [any DashExtension] {
        extensions.filter { $0.layer == layer && $0.id != "marketplace" }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// The extension detail retains its own settings, rules, AI, actions and storage tabs.
struct ExtensionList: View {
    let layer: ExtensionLayer
    @Environment(ExtensionHost.self) private var host

    private var integrations: Bool { layer == .integration }

    var body: some View {
        let items = host.settingsItems(layer)
        if let item = items.first(where: { $0.id == host.managerSelection }) {
            VStack(alignment: .leading, spacing: 0) {
                Button(integrations ? "Integrations" : "Features", systemImage: "chevron.left") { host.managerSelection = nil }
                    .buttonStyle(.link).padding(.horizontal, 24).padding(.top, 16)
                ExtensionDetail(item: item).id(item.id)
            }
        } else {
            SettingsPage(integrations ? "Extensions and integrations" : "Features",
                         integrations ? "What Dash connects to, and the accounts it reads from." : "Pages, widgets, agents and Dashii tools, and the integrations they use.",
                         accessory: { Button("Browse Marketplace", systemImage: "bag") { host.settingsPage = .marketplace } }) {
                SettingsGroup(integrations ? "Integrations" : "Installed",
                              footer: "Turning one off hides its tools and pauses its work. Its data and settings are kept.",
                              accessory: { Text("\(items.count) installed").font(.callout).foregroundStyle(.secondary) }) {
                    if items.isEmpty { Text("None installed.").foregroundStyle(.secondary) }
                    ForEach(items, id: \.id) { item in
                        extensionRow(item)
                    }
                }
                if !host.extensionErrors.isEmpty {
                    SettingsGroup("Problems") {
                        ForEach(host.extensionErrors, id: \.self) { Text($0).foregroundStyle(.red) }
                    }
                }
                if integrations {
                    PluginApprovals()
                    SettingsGroup("Registries") { SettingsPageLink(.marketplace, "Add a source, install a plugin or check for updates.") }
                }
            }
        }
    }

    private func extensionRow(_ item: any DashExtension) -> some View {
        let source = sourceLabel(item)
        let missing = host.unmetRequirements(of: item)
        let needs = item.requires.map { id in host.extensions.first { $0.id == id }?.name ?? id }
        return HStack(spacing: 12) {
            Button { host.showExtension(item) } label: {
                HStack(spacing: 12) {
                    PluginTile(id: item.id, name: item.name)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(item.name).fontWeight(.semibold)
                            Text(item.metadata.version).font(.callout).foregroundStyle(.secondary)
                            Badge(source, tone: MarketplaceFeature.tone(ofLabel: source))
                        }
                        if !item.summary.isEmpty { Text(item.summary).font(.callout).lineLimit(2) }
                        Text("by \(item.author.name)" + (needs.isEmpty ? "" : " · requires " + needs.joined(separator: ", ")))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if !host.isEnabled(item) {
                        Text("Turned off").font(.caption).foregroundStyle(.secondary)
                    } else if let integration = item as? any Integration, integrations {
                        ConnectionStatusLabel(integration.connectionState).font(.caption).lineLimit(2).frame(maxWidth: 150, alignment: .trailing)
                    } else if !missing.isEmpty {
                        Text("Needs " + missing.joined(separator: ", ")).font(.caption).foregroundStyle(.orange)
                    }
                }
                .contentShape(.rect)
            }.buttonStyle(.plain)
            Toggle("Enable \(item.name)", isOn: Binding(get: { host.isEnabled(item) }, set: { host.setEnabled(item, $0) }))
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
            Button("Open \(item.name)", systemImage: "chevron.right") { host.showExtension(item) }
                .labelStyle(.iconOnly).buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
    }

    private func sourceLabel(_ item: any DashExtension) -> String {
        guard let plugin = host.plugins.first(where: { record in
            if case .loaded(let ids) = record.state { return ids.contains(item.id) }
            return false
        }) else { return item.sourceLabel }
        return host.ext(MarketplaceFeature.self)?.sourceLabel(ofPlugin: plugin.id) ?? "Local"
    }
}

/// Approval is pinned to a specific build. Removing it takes effect at the next launch.
private struct PluginApprovals: View {
    @Environment(ExtensionHost.self) private var host
    @State private var revoked: Set<String> = []

    var body: some View {
        SettingsGroup("Plugin files and approvals", footer: "Plugins run native code with the same access as Dash. Approve only builds you trust.") {
            HStack {
                Button("Show Plugins Folder") { NSWorkspace.shared.open(PluginLoader.userFolder) }
                Spacer()
                if !revoked.isEmpty {
                    Button("Relaunch Dash") { relaunch() }.buttonStyle(.borderedProminent)
                }
            }.controlSize(.small)
            ForEach(host.plugins, id: \.url) { plugin in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(plugin.displayName).fontWeight(.semibold)
                            Text(plugin.version).font(.callout).foregroundStyle(.secondary)
                            if plugin.bundled { Badge("Bundled") }
                        }
                        Text("\(plugin.signature) · SHA-256 \(plugin.sha256.prefix(12))…").font(.caption.monospaced()).foregroundStyle(.secondary)
                        DisclosureGroup("Details") {
                            VStack(alignment: .leading) {
                                Text(plugin.id)
                                if let info = plugin.info {
                                    ForEach(info.details(installed: Set(host.extensions.map(\.id))), id: \.title) { detail in
                                        Text("\(detail.title): \(detail.text)")
                                    }
                                }
                                if case .loaded(let ids) = plugin.state { Text("Loaded: \(ids.joined(separator: ", "))") }
                                Text(plugin.url.path).textSelection(.enabled)
                            }.foregroundStyle(.secondary)
                        }.font(.caption)
                    }
                    Spacer()
                    state(plugin)
                }.controlSize(.small)
            }
        }
    }

    @ViewBuilder private func state(_ plugin: PluginRecord) -> some View {
        switch plugin.state {
        case .loaded:
            if revoked.contains(plugin.id) {
                Text("Revoked · relaunch to unload").foregroundStyle(.secondary)
            } else {
                Badge("Approved", tone: .success)
                if !plugin.bundled {
                    Button("Remove Approval", role: .destructive) { PluginLoader.revoke(plugin.id); revoked.insert(plugin.id) }
                }
            }
        case .needsApproval:
            Button("Approve and Load…") { Task { await approve(plugin) } }.buttonStyle(.borderedProminent)
        case .failed(let message):
            Text(message).foregroundStyle(.red).font(.callout)
        }
    }

    private func approve(_ plugin: PluginRecord) async {
        let allowed = await host.permissionCenter.ask(
            icon: plugin.info?.icon ?? "shippingbox", title: "Load “\(plugin.displayName)” \(plugin.version)?",
            message: "Plugins run native code inside Dash with the same access as the app. Only approve plugins you trust.",
            details: (plugin.info?.details(installed: Set(host.extensions.map(\.id))) ?? [])
                + [.init(title: "Signed by", text: plugin.signature), .init(title: "SHA-256", text: plugin.sha256),
                   .init(title: "Location", text: plugin.url.path)],
            allowLabel: "Approve", denyLabel: "Cancel")
        if allowed {
            PluginLoader.approve(plugin)
            HotPlugins.shared.load(plugin.url)
        }
    }

    private func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }
}
