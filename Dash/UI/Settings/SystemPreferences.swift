@_spi(DashHost) import DashKit
import SwiftData
import SwiftUI

/// A navigation row that stays in the same Settings window.
struct SettingsPageLink: View {
    @Environment(ExtensionHost.self) private var host
    let page: SettingsDestination
    let detail: String

    init(_ page: SettingsDestination, _ detail: String) {
        self.page = page
        self.detail = detail
    }

    var body: some View {
        Button {
            host.settingsPage = page
        } label: {
            HStack(spacing: 12) {
                Image(systemName: page.icon).frame(width: 26, height: 26).background(.quaternary, in: .rect(cornerRadius: 6))
                SettingsRow(page.title, detail) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
            }.contentShape(.rect)
        }.buttonStyle(.plain)
    }
}

struct UpdateControls: View {
    let title: String
    @State private var updater = Updater.shared

    var body: some View {
        @Bindable var updater = updater
        SettingsGroup(title, footer: updater.canInstall ? "" : "This debug build can check for releases but can’t replace itself.") {
            SettingsRow("Installed \(updater.currentVersion)", status) {
                if updater.state == .checking || updater.isInstalling {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Check Now") { Task { await updater.check() } }
                }
            }
            if case .available(let release) = updater.state {
                SettingsRow("\(release.version) is ready") {
                    Button("Install and Relaunch") { Task { await updater.install(release) } }
                        .buttonStyle(.borderedProminent).disabled(!updater.canInstall)
                }
                if let url = release.page {
                    Link("What’s new in \(release.version)", destination: url)
                }
                if !release.notes.isEmpty {
                    DisclosureGroup("Release notes") {
                        Text(LocalizedStringKey(release.notes)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            let last = updater.lastCheck.map { " · Last checked " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
            SettingsSwitch("Check automatically", "At launch and every six hours\(last)", isOn: $updater.automaticChecks)
        }
    }

    private var status: String {
        switch updater.state {
        case .idle: "Not checked yet"
        case .checking: "Checking for updates…"
        case .upToDate: "Dash is up to date"
        case .available: ""
        case .installing(let step): step
        case .failed(let message): message
        }
    }
}

struct UpdateSettings: View {
    @State private var updater = Updater.shared

    var body: some View {
        @Bindable var updater = updater
        SettingsPage("Updates", "Dash, its integrations and features, how they update, and what changed.") {
            UpdateControls(title: "Dash")
            SettingsGroup("Integrations and features") {
                SettingsPageLink(.marketplace, "Review plugin updates and manage your sources.")
            }
            SettingsGroup("Release source", footer: "Private repositories use the GitHub CLI’s login.") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Source")
                    TextField("Source", text: $updater.source, prompt: Text("owner/name or a local folder"))
                        .labelsHidden().textFieldStyle(.roundedBorder).font(.body.monospaced())
                        .onSubmit { Task { await updater.check() } }
                    Text("A GitHub repository (owner/name) or a local Dash checkout with releases in dist/.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                SettingsRow("Signature", "Dash checks the app’s signature before installing an update.") {
                    Image(systemName: "checkmark.shield").foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct AdvancedSettings: View {
    @Environment(ExtensionHost.self) private var host
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        SettingsPage("Advanced", "Performance, files and the limits that keep Dash light.") {
            SettingsGroup("Performance") {
                SettingsRow("Background jobs at once", "Shared by scheduled syncs and Knowledge indexing.") {
                    Text(DashResources.backgroundSlots.count.formatted())
                }
                SettingsRow("Low Power Mode", "Follows macOS. Background work slows down to save energy.") {
                    Text(DashResources.isLowPower ? "On" : "Off").foregroundStyle(.secondary)
                }
                SettingsPageLink(.knowledge, "Set how often Dash re-indexes your repositories.")
            }
            SettingsGroup("Limits") {
                SettingsRow("Fetches per minute", "How often Dashii and agents may request fresh data from the same fetcher.") {
                    Stepper(settings.fetchesPerMinute.formatted(), value: $settings.fetchesPerMinute, in: 1...60)
                        .fixedSize()
                }
            }
            SettingsGroup("Files") {
                if let url = host.container.configurations.first?.url {
                    reveal("Data", url)
                }
                if let files = host.databases.files { reveal("Extension databases", files.root) }
                reveal("Plugins", PluginLoader.userFolder)
            }
        }
    }

    private func reveal(_ name: String, _ url: URL) -> some View {
        SettingsRow(name) {
            Button((url.path as NSString).abbreviatingWithTildeInPath) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }.font(.callout.monospaced()).buttonStyle(.link).lineLimit(1).truncationMode(.middle).help("Show in Finder")
        }
    }
}

struct DebugSettings: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.openWindow) private var openWindow
    @State private var tokens = false

    var body: some View {
        @Bindable var settings = settings
        SettingsPage("Debug", "Check Dashii’s health, inspect recent activity and troubleshoot problems.") {
            SettingsGroup("Health") { HealthPanel() }
            SettingsGroup("Logging") {
                SettingsSwitch("Debug mode", "Log HTTP requests and Dashii turns. Adds the Debug menu and sidebar shortcut.", isOn: $settings.debugMode)
                SettingsRow("In-app buffer") { Text("\(DashLog.entries.count) entries") }
                SettingsRow("Console.app") { Text(DashLog.subsystem).font(.body.monospaced()) }
            }
            SettingsGroup("Inspect") {
                SettingsRow("Debug window", "Logs, network, database browser, extensions and diagnostics export.") {
                    Button("Open Debug Window") { openWindow(id: "debug") }.disabled(!settings.debugMode)
                }
                SettingsRow("Tokens", "Choose where your integrations store their credentials.") {
                    Button("Manage…") { tokens = true }
                }
            }
        }
        .sheet(isPresented: $tokens) { TokenStorageSheet() }
    }
}

/// Only load the storage-management controls when the user opens them.
private struct TokenStorageSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack {
            Form { SecretsSection() }.formStyle(.grouped)
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).padding()
        }.frame(width: 560, height: 340)
    }
}

struct PrivacySettings: View {
    @Environment(ExtensionHost.self) private var host
    @State private var tokens = false
    @State private var tester = false

    var body: some View {
        SettingsPage("Privacy & data", "What Dash keeps on this Mac and how it masks sensitive text.") {
            SettingsGroup("Sanitizer", spark: true) {
                SettingsRow("Mask known secrets", "Dash looks for common token formats, passwords and credentials in URLs.") {
                    Label("Always on", systemImage: "lock").foregroundStyle(.secondary)
                }
                SettingsRow("Test the Sanitizer", "Try sample text to see which parts are masked.") {
                    Button("Open Tester…") { tester = true }
                }
            }
            SettingsGroup("What Dash keeps") {
                if let url = host.container.configurations.first?.url {
                    storage("Database", "Fetched data, actions, runs and conversations.", url: url)
                }
                if host.databases.files != nil {
                    SettingsRow("Extension databases", "Each extension's own data, Knowledge's graph and their copies. See an extension's Storage tab.") {
                        Text(Int64(host.databases.totalBytes).formatted(.byteCount(style: .file)))
                    }
                }
                SettingsPageLink(.notes, "Markdown files in your notes folder.")
                SettingsRow("Tokens", "Manage storage for your integrations.") {
                    Button("Manage…") { tokens = true }
                }
            }
            SettingsGroup("Permissions") {
                SettingsPageLink(.access, "Review agent access and revoke permissions.")
                SettingsPageLink(.integrations, "Review installed integrations, connections and plugin approvals.")
            }
        }
        .sheet(isPresented: $tokens) { TokenStorageSheet() }
        .sheet(isPresented: $tester) { SanitizerPreview() }
    }

    private func storage(_ name: String, _ detail: String, url: URL) -> some View {
        SettingsRow(name, detail) {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                Text(size.formatted(.byteCount(style: .file))).help("Size of the main database file")
            }
        }
    }
}

private struct SanitizerPreview: View {
    @Environment(\.dismiss) private var dismiss
    @State private var sample = ""
    @State private var preview = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Test the Sanitizer").font(.title2.bold())
            Text("Use sample text, not real credentials. Some formats may not be recognised.").foregroundStyle(.secondary)
            TextEditor(text: $sample).font(.body.monospaced()).accessibilityLabel("Sample text")
            Button("Preview") { preview = Sanitizer.clean(sample) }.disabled(sample.isEmpty)
            ScrollView { Text(preview).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width: 540, height: 400)
    }
}
