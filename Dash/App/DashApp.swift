@_spi(DashHost) import DashKit
@_spi(DashHost) import DashKitUI
import SwiftData
import SwiftUI

@main
struct DashApp: App {
    @NSApplicationDelegateAdaptor(DashAppDelegate.self) private var appDelegate
    @State private var host: ExtensionHost
    @State private var chat: ChatSession
    @State private var boot = BootState()

    init() {
        // `Dash --list-plugins`: load plugins, print what loaded, and exit (diagnostics).
        if CommandLine.arguments.contains("--list-plugins") {
            let result = PluginLoader.loadAll(reserved: Set(ExtensionHost.builtInExtensions().map(\.id)))
            for record in result.records {
                print("\(record.id) \(record.version) [\(record.bundled ? "bundled" : "user")] \(record.signature): \(record.state)")
            }
            print("extensions:", result.extensions.map { "\($0.id)(\($0.layer.rawValue))" }.joined(separator: ", "))
            exit(0)
        }
        // Under XCTest the app is only a test host: no real store, no polling of real accounts.
        let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        // Relaunching opens this Dash before the old one has quit: its last changes come first.
        if !testing { Self.waitForOtherInstances() }
        // Preferences live in the database (in memory under tests): before any extension reads one.
        DashStorage.use(DashDefaults.shared)
        // Secrets: before any extension reads one. Tests use a throwaway file, never the real store.
        SecretStorage.apply()
        if testing {
            Keychain.backend = .file
            Keychain.fileURL = FileManager.default.temporaryDirectory.appending(path: "dash-test-secrets-\(UUID().uuidString).json")
        }
        let host: ExtensionHost
        do {
            // Plugins load before the store opens so their SwiftData models join the schema.
            let builtIn = ExtensionHost.builtInExtensions()
            let plugins = testing ? (records: [], extensions: []) : PluginLoader.loadAll(reserved: Set(builtIn.map(\.id)))
            host = try ExtensionHost(settings: AppSettings(), extensions: builtIn + plugins.extensions, inMemory: testing)
            host.plugins = plugins.records
        } catch {
            DashLog.log(.fault, "Could not open the Dash database: \(error)", category: "database")
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Dash can't open its database"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            exit(1)
        }
        _host = State(initialValue: host)
        _chat = State(initialValue: ChatSession(host: host))
        self.testing = testing
        if !testing, host.persona.hotKey { GlobalHotKey.shared.register() }
        // The token trusted dash://ask links carry (created once, readable by the user only).
        if !testing { _ = AskLink.token() }
        if !testing { Notifier.shared.start(activity: host.activity, persona: host.persona) }
        if !testing { Updater.shared.start() }
    }

    private let testing: Bool

    /// Waits for Dash's other processes to end, ten seconds at most.
    private static func waitForOtherInstances() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id).map(\.processIdentifier).filter { $0 != getpid() && $0 > 0 }
        let deadline = Date.now.addingTimeInterval(10)
        // Asked of the system: `isTerminated` only changes while the run loop turns.
        while others.contains(where: { kill($0, 0) == 0 }), Date.now < deadline { usleep(100_000) }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if boot.finished {
                    RootView()
                } else {
                    SplashView(state: boot)
                }
            }
                .frame(minWidth: 1180, minHeight: 720)
                .dashAccent()
                .task {
                    // The boot runs once per launch (the task restarts if the window is recreated).
                    guard !testing, boot.steps.isEmpty else { return }
                    await host.boot(boot)
                }
                .environment(host)
                .environment(host.settings)
                .environment(chat)
                .modelContainer(host.container)
                // dash://ask?q=… links: sent to Dashii once Dash has booted.
                .onOpenURL { url in
                    // dash://note/<id>/… : the note, wherever it is now.
                    if NotesStore.noteID(in: url) != nil {
                        Task {
                            while !boot.finished { try? await Task.sleep(for: .milliseconds(200)) }
                            host.openNoteLink(url)
                        }
                        return
                    }
                    guard let link = AskLink(url) else { return }
                    Task {
                        while !boot.finished { try? await Task.sleep(for: .milliseconds(200)) }
                        await chat.open(link)
                    }
                }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        // Links reuse the open window instead of opening another.
        .handlesExternalEvents(matching: ["*"])
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton(host: host)
            }
            // The Debug menu only exists while debug mode is on (Settings › Debug).
            if host.settings.debugMode {
                CommandMenu("Debug") {
                    OpenDebugWindowButton()
                }
            }
        }

        Window("Debug", id: "debug") {
            DebugWindow()
                .dashAccent()
                .environment(host)
                .environment(host.settings)
                .environment(chat)
                .modelContainer(host.container)
        }
        .defaultSize(width: 1000, height: 640)
        // Test runs host the tests in the app: no window (it would sit on the splash screen).
        .defaultLaunchBehavior(testing ? .suppressed : .automatic)

        MenuBarExtra(isInserted: .constant(!testing)) {
            DotMenu()
                .environment(host)
                .environment(chat)
        } label: {
            MenuBarIcon()
        }

        Settings {
            SettingsView()
                .dashAccent()
                .environment(host)
                .environment(host.settings)
                .modelContainer(host.container)
        }
        .defaultSize(width: 1000, height: 750)
        .windowResizability(.contentMinSize)
    }
}

/// Checks for an update and shows the answer on Settings › Updates.
private struct CheckForUpdatesButton: View {
    let host: ExtensionHost
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Check for Updates…") {
            host.settingsPage = .updates
            NSApp.activate()
            openSettings()
            Task { await Updater.shared.check() }
        }
    }
}

private struct OpenDebugWindowButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open Debug Window") { openWindow(id: "debug") }
            .keyboardShortcut("d", modifiers: [.command, .option])
    }
}

/// The menu bar item's icon, with a dot while a newer Dash waits to be installed (even after its
/// toast was closed).
private struct MenuBarIcon: View {
    @State private var updater = Updater.shared

    var body: some View {
        Image(nsImage: updater.offered == nil ? Self.plain : Self.badged)
    }

    private static let plain = icon(badged: false)
    private static let badged = icon(badged: true)

    /// A template image, so the menu bar tints it: the symbol, and for an update a dot in its
    /// top-right corner, cut out from the symbol so it reads at that size.
    private static func icon(badged: Bool) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: "circle.circle.fill", accessibilityDescription: "Dash")?
            .withSymbolConfiguration(configuration) else { return NSImage() }
        let image = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            guard badged else { return true }
            let side = rect.width * 0.42
            let dot = NSRect(x: rect.maxX - side, y: rect.maxY - side, width: side, height: side)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = badged ? "Dash, update available" : "Dash"
        return image
    }
}

/// The menu bar item: Dot is reachable even with the Dash window closed.
private struct DotMenu: View {
    @Environment(ExtensionHost.self) private var host
    @Environment(ChatSession.self) private var chat
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var persona = host.persona
        Button("Ask \(persona.name)…  \(GlobalHotKey.description)") { summon() }
        Button("Open Dash") { DesktopMascot.shared.bringDashForward() }
        if let release = Updater.shared.offered, !Updater.shared.isInstalling {
            Button("Install Dash \(release.version) and Relaunch") { Task { await Updater.shared.install(release) } }
        }
        Divider()
        Toggle("Show \(persona.name) on the Desktop", isOn: Binding(
            get: { persona.mascotVisible && persona.place == .desktop },
            set: { show in
                persona.place = .desktop
                persona.mascotVisible = show
                DesktopMascot.shared.sync(host: host, chat: chat)
            }))
        Button("Settings…") { NSApp.activate(); openSettings() }
        Divider()
        Button("Quit Dash") { NSApp.terminate(nil) }
    }

    private func summon() {
        if !(persona.mascotVisible && persona.place == .desktop) {
            persona.place = .desktop
            persona.mascotVisible = true
            DesktopMascot.shared.sync(host: host, chat: chat)
        }
        NotificationCenter.default.post(name: .summonMascot, object: nil)
    }

    private var persona: Persona { host.persona }
}
