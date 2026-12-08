import AppKit
import Carbon.HIToolbox
@_spi(DashHost) import DashKit

extension Notification.Name {
    /// Open the mascot's ask bubble (global shortcut, menu bar).
    static let summonMascot = Notification.Name("DashSummonMascot")
    /// App-level commands from menus outside the main view (Dock menu, background menus).
    static let dashNewPage = Notification.Name("DashNewPage")
    static let dashNewSection = Notification.Name("DashNewSection")
    static let dashRenamePage = Notification.Name("DashRenamePage")
    static let dashAddWidget = Notification.Name("DashAddWidget")
}

/// A system-wide shortcut registered with Carbon's hot-key API (no Accessibility permission needed).
@MainActor
final class GlobalHotKey {
    static let shared = GlobalHotKey()

    /// ⌃⌥Space.
    static let description = "⌃⌥Space"
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func register() {
        guard reference == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { NotificationCenter.default.post(name: .summonMascot, object: nil) }
            return noErr
        }, 1, &type, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x4441_5348), id: 1) // "DASH"
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &reference)
    }

    func unregister() {
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
        reference = nil
        handler = nil
    }
}

/// Keeps Dash running (with the mascot on the desktop and in the menu bar) after its window closes.
final class DashAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Light or dark as chosen in Settings › Appearance, before the first window shows.
    func applicationWillFinishLaunching(_ notification: Notification) {
        // One Dash at a time: two would share (and fight over) the same database and windows.
        if let running = Self.otherInstance() {
            running.activate()
            exit(0)
        }
        MainActor.assumeIsolated {
            Appearance.shared.apply()
            DashResources.setAppActive(NSApp.isActive)
        }
        // An uncaught Objective-C exception can end Dash without a macOS crash report: keep it
        // for the crash notice at the next launch.
        NSSetUncaughtExceptionHandler { exception in CrashReports.saveException(exception) }
    }

    /// Another Dash already running (not when this one hosts the tests).
    nonisolated static func otherInstance(environment: [String: String] = ProcessInfo.processInfo.environment) -> NSRunningApplication? {
        guard environment["XCTestConfigurationFilePath"] == nil, let id = Bundle.main.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
    }

    /// Background polls slow down while another app is in front (`DashResources.pollInterval`).
    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated { DashResources.setAppActive(true) }
    }

    func applicationDidResignActive(_ notification: Notification) {
        MainActor.assumeIsolated { DashResources.setAppActive(false) }
    }

    /// Preferences are saved a moment after they change; save what's pending before quitting.
    func applicationWillTerminate(_ notification: Notification) {
        (DashDefaults.shared as? DatabaseDefaults)?.flush()
    }

    /// Right-click on the Dock icon.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let persona = DashDefaults.shared.string(forKey: "persona.name").flatMap { $0.isEmpty || $0 == "Dot" ? nil : $0 } ?? "Dashii"
        for (title, name) in [("Ask \(persona)…", Notification.Name.summonMascot), ("New Page…", .dashNewPage), ("Add Widget…", .dashAddWidget)] {
            let item = NSMenuItem(title: title, action: #selector(post(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = name
            menu.addItem(item)
        }
        return menu
    }

    @objc private func post(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? Notification.Name else { return }
        if name != .summonMascot { NSApp.activate() }
        NotificationCenter.default.post(name: name, object: nil)
    }
}
