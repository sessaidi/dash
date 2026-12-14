import DashKit
import SwiftUI
import Testing
@testable import Dash

/// The sidebar and deep links from widgets, Home and Dashii all select the same page.
@MainActor
@Suite(.serialized)
struct SettingsTests {
    private func makeHost() throws -> ExtensionHost {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "settings-\(UUID())")!)
        return try ExtensionHost(settings: settings, extensions: ExtensionHost.builtInExtensions(), inMemory: true)
    }

    @Test func sidebarCoversAllPagesAndSearchesControls() {
        #expect(SettingsDestination.groups.flatMap(\.pages) == SettingsDestination.allCases)
        #expect(SettingsDestination.allCases.filter { $0.matches("  ACCENT   color ") } == [.appearance])
        #expect(SettingsDestination.automation.matches("hooks"))
        #expect(SettingsDestination.privacy.matches("keychain"))
        #expect(SettingsDestination.bestMatch("  updates ") == .updates)
        #expect(SettingsDestination.bestMatch("rules") == .automation)
        #expect(SettingsDestination.bestMatch(" ") == nil)
        #expect(SettingsDestination.allCases.allSatisfy { $0.matches("") && $0.matches($0.title) })
        #expect(!SettingsDestination.allCases.contains { $0.matches("nonexistent-setting") })
    }

    @Test func pluginSelectionFollowsTheLayerAndClearsOnNavigation() throws {
        let host = try makeHost()
        #expect(host.settingsPage == .general)
        host.openManager("git")
        #expect(host.settingsPage == .integrations && host.managerSelection == "git")
        host.openManager("basics")
        #expect(host.settingsPage == .features && host.managerSelection == "basics")
        host.settingsPage = .features
        #expect(host.managerSelection == nil)
        host.openManager("notes")
        #expect(host.settingsPage == .notes && host.managerSelection == nil)
        host.openManager("claude")
        #expect(host.settingsPage == .dashii)
        host.openManager("marketplace")
        #expect(host.settingsPage == .marketplace)
        #expect(!host.settingsItems(.feature).contains { $0.id == "marketplace" })
    }

    @Test func openScreenRoutesToPagesAndAutomationCards() async throws {
        let host = try makeHost()
        let open = try #require(AppTools.tools(host: host).first { $0.name == "open_screen" })
        for page in SettingsDestination.allCases {
            _ = try await open.run(["screen": .string(page.rawValue)])
            #expect(host.settingsPage == page)
        }
        for (section, _) in AutomationSettings.sections {
            _ = try await open.run(["screen": .string(section)])
            #expect(host.settingsPage == .automation && host.automationSection == section)
        }
    }

    /// Optional visual check. Use only built-in extensions and don't start background tasks.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DASH_SETTINGS_RENDER_DIR"] != nil))
    func renderSettings() throws {
        let directory = URL(filePath: try #require(ProcessInfo.processInfo.environment["DASH_SETTINGS_RENDER_DIR"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let host = try makeHost()
        let catalog = RegistryIndex(format: 2, name: "Acme", label: "Community", extensions: [
            .init(id: "billing-api", name: "Billing API", kind: .integration, version: "1.2.0",
                  description: "Invoices and monthly totals.", plugin: .init(download: "billing.zip")),
            .init(id: "notes", name: "Notes", kind: .feature, version: "1.0.0", description: "Markdown notes.", builtIn: true)
        ])
        host.ext(MarketplaceFeature.self)?.setCatalog(catalog, label: "Acme")
        host.ext(AgentsStudio.self)?.start(host: host)
        let agent = CustomAgent(name: "Release watcher")
        agent.integrations = ["git"]
        agent.role = "Release manager"
        host.context.insert(agent)
        for day in 0..<7 {
            host.context.insert(ClaudeCall(date: Date.now.addingTimeInterval(-Double(day) * 86400),
                                           source: "chat", model: DashiiModel.balanced.rawValue, effort: "medium",
                                           inputTokens: 1000, outputTokens: 500, cacheReadTokens: 0, cacheWriteTokens: 0,
                                           costUSD: Double(day + 1) / 10, durationMS: 1500, turns: 1, isError: false))
        }
        try host.context.save()
        for page in SettingsDestination.allCases {
            host.settingsPage = page
            for dark in [false, true] {
                let size = NSSize(width: dark ? 900 : 1000, height: 750)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let root = SettingsView().environment(host).environment(host.settings).modelContainer(host.container)
                let view = NSHostingView(rootView: root)
                window.contentView = view
                view.frame.size = size
                view.layoutSubtreeIfNeeded()
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appending(path: page.rawValue + (dark ? "-dark" : "") + ".png"))
                window.contentView = nil
            }
        }
    }
}
