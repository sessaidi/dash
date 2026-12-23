import DashKit
import DashKitUI
import AppKit
import CryptoKit
import Foundation
import Observation
import SwiftUI

/// `registry.json` at the root of a registry repository: the plugins it offers.
struct RegistryIndex: Codable, Equatable {
    var format: Int
    var name: String
    /// Who publishes the registry ("Community", a company name): shown as a badge on its plugins.
    var label: String?
    var extensions: [Entry]

    /// An entry's badge: its own label, else the registry's.
    func label(of entry: Entry) -> String? { entry.label ?? label }

    struct Entry: Codable, Equatable, Identifiable {
        var id: String
        var name: String
        var kind: ExtensionLayer?
        var version: String
        var description: String?
        var icon: String?
        var author: ExtensionAuthor?
        /// Overrides the registry's label for this plugin.
        var label: String?
        var requires: [String]?
        var optional: [String]?
        /// Path of its README in the registry.
        var readme: String?
        /// The `.dashplugin`, zipped in the repository.
        var plugin: Plugin?
        /// Swift extensions compiled into Dash are listed for discovery but can't be installed.
        var builtIn: Bool?
    }

    struct Plugin: Codable, Equatable {
        /// The zip's path inside the repository, e.g. "dist/github-1.0.0.dashplugin.zip".
        var download: String
        /// SHA-256 of the zip; the download is refused if it doesn't match.
        var sha256: String?
        var minimumDashKit: String?
        /// The extension ids (integrations and features) the plugin adds.
        var provides: [String]?
    }
}

/// Written when something is installed: where it came from.
struct InstallRecord: Codable, Equatable {
    var registry: String
    var commit: String
    var version: String
    var installedAt: Date
    /// The registry's label for it when it was installed (nil for installs before labels).
    var label: String?
}

/// Installs `.dashplugin` bundles from git repositories used as registries ("marketplaces"):
/// each download is checked against the registry's SHA-256, approved, and loaded right away
/// (hot install). Updates and removals of a loaded plugin take effect at the next launch, since
/// code can't be unloaded. Reads go through the GitHub integration when one is connected
/// (private repos), anonymously otherwise; a registry can also be a local folder.
@MainActor
@Observable
final class MarketplaceFeature: DashExtension {
    let id = "marketplace"
    let name = "Marketplace"
    let systemImage = "bag"
    let metadata = ExtensionMetadata(version: "1.1.0", summary: "Install integrations and features from git registries.", category: .other, homepage: "https://github.com/sessaidi/dash")
    let optional = ["github"]

    /// "owner/name", "owner/name@ref", or a local folder path, one per line.
    var registriesText: String { didSet { DashDefaults.shared.set(registriesText, forKey: "marketplace.registries") } }
    private(set) var catalogs: [String: (index: RegistryIndex, commit: String)] = [:]

    /// Tests put a registry index in place without fetching one.
    func setCatalog(_ index: RegistryIndex, label: String) { catalogs[label] = (index, "test") }
    private(set) var errors: [String: String] = [:]
    private(set) var isLoading = false
    /// When every source was last read.
    @ObservationIgnored private var refreshedAt: Date?
    /// A loaded plugin was updated or removed: that takes effect after a relaunch.
    private(set) var needsRelaunch = false

    @ObservationIgnored private weak var host: (any ExtensionContext)?

    /// The official registry, added on first launch (with your local clone of it, when there is one).
    static let defaultRegistry = "sessaidi/dash-registry"

    init() {
        if let saved = DashDefaults.shared.string(forKey: "marketplace.registries"), !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            registriesText = saved
        } else {
            let local = ("~/code/dash-registry" as NSString).expandingTildeInPath
            let lines = [Self.defaultRegistry] + (FileManager.default.fileExists(atPath: local + "/registry.json") ? ["~/code/dash-registry"] : [])
            registriesText = lines.joined(separator: "\n")
        }
    }

    func add(_ registry: Registry) {
        guard !registries.contains(registry) else { return }
        registriesText = (registriesText.isEmpty ? "" : registriesText + "\n") + registry.line
        Task { await refresh() }
    }

    func remove(_ registry: Registry) {
        registriesText = registries.filter { $0 != registry }.map(\.line).joined(separator: "\n")
        catalogs[registry.label] = nil
        errors[registry.label] = nil
    }

    func settingsView() -> AnyView { AnyView(MarketplaceView(marketplace: self)) }

    func start(host: any ExtensionContext) {
        self.host = host
        Task { await refresh() }
    }

    enum Registry: Hashable {
        case github(repo: String, ref: String)
        /// A GitLab project (gitlab.com or self-managed): `group/subgroup/project`.
        case gitlab(host: String, project: String, ref: String)
        case local(URL)
        /// A registry.json anywhere over HTTPS; plugin zips are next to it.
        case url(URL)

        /// Whether a registry.json URL may be read: HTTPS only, since its index, checksums and
        /// plugin zips would otherwise travel in cleartext and could be swapped on the way.
        static func isSecure(_ url: URL) -> Bool {
            url.scheme?.lowercased() == "https" && url.host() != nil
        }

        var label: String {
            switch self {
            case .github(let repo, let ref): ref == "HEAD" ? repo : "\(repo)@\(ref)"
            case .gitlab(let host, let project, let ref): "\(host)/\(project)" + (ref == "HEAD" ? "" : "@\(ref)")
            case .local(let url): url.path(percentEncoded: false)
            case .url(let url): url.absoluteString
            }
        }

        /// How it's saved (one per line).
        var line: String {
            switch self {
            case .github: label
            case .gitlab(let host, let project, let ref): "gitlab:\(host)/\(project)" + (ref == "HEAD" ? "" : "@\(ref)")
            case .local(let url): (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
            case .url(let url): url.absoluteString
            }
        }

        var kind: String {
            switch self {
            case .github: "GitHub"
            case .gitlab: "GitLab"
            case .local: "Local folder"
            case .url: "URL"
            }
        }

        var systemImage: String {
            switch self {
            case .github, .gitlab: "chevron.left.forwardslash.chevron.right"
            case .local: "folder"
            case .url: "link"
            }
        }

        /// Parses a saved line, or anything pasted: owner/name[@ref], a github.com or GitLab
        /// URL (…/tree/<branch>), gitlab:host/group/project[@ref], a registry.json URL, a path.
        static func parse(_ text: String) -> Registry? {
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return nil }
            if line.hasPrefix("/") || line.hasPrefix("~") {
                return .local(URL(fileURLWithPath: (line as NSString).expandingTildeInPath, isDirectory: true))
            }
            func split(_ value: String) -> (String, String) {
                let parts = value.split(separator: "@", maxSplits: 1).map(String.init)
                return (parts[0], parts.count > 1 ? parts[1] : "HEAD")
            }
            if line.hasPrefix("gitlab:") {
                let (path, ref) = split(String(line.dropFirst(7)))
                let segments = path.split(separator: "/").map(String.init)
                guard segments.count >= 3 else { return nil }
                return .gitlab(host: segments[0], project: segments.dropFirst().joined(separator: "/"), ref: ref)
            }
            if let url = URL(string: line), let scheme = url.scheme, ["http", "https"].contains(scheme), let host = url.host() {
                // A registry.json and the zips next to it are native code: never over plain HTTP.
                if url.lastPathComponent.hasSuffix(".json") { return isSecure(url) ? .url(url) : nil }
                var segments = url.pathComponents.filter { $0 != "/" }
                var ref = "HEAD"
                // …/tree/<branch> (GitHub) or …/-/tree/<branch> (GitLab)
                if let tree = segments.firstIndex(of: "tree"), tree + 1 < segments.count {
                    ref = segments[(tree + 1)...].joined(separator: "/")
                    segments = Array(segments[..<tree])
                }
                if segments.last == "-" { segments.removeLast() }
                if host == "github.com", segments.count >= 2 { return .github(repo: "\(segments[0])/\(segments[1])".replacingOccurrences(of: ".git", with: ""), ref: ref) }
                if segments.count >= 2 { return .gitlab(host: host, project: segments.joined(separator: "/").replacingOccurrences(of: ".git", with: ""), ref: ref) }
                return nil
            }
            let (repo, ref) = split(line)
            guard repo.split(separator: "/").count == 2 else { return nil }
            return .github(repo: repo, ref: ref)
        }
    }

    var registries: [Registry] {
        registriesText.split(whereSeparator: \.isNewline).compactMap { Registry.parse(String($0)) }
    }

    /// GitLab: the GitLab integration's connection for its own instance (private projects), else anonymous.
    private func gitlab(_ host: String) -> GitLabRegistryClient {
        let connection = self.host?.integration("gitlab")?.connection
        let mine = connection.map { $0.baseURL.host() == host } ?? false
        return GitLabRegistryClient(host: host, connection: mine ? connection : nil)
    }

    private var client: RegistryClient {
        RegistryClient(connection: host?.integration("github")?.connection
            ?? IntegrationConnection(baseURL: URL(string: "https://api.github.com")!))
    }

    /// Reads a file from a registry at a pinned commit (local folders: the file as it is now).
    private func read(_ path: String, from registry: Registry, commit: String) async throws -> Data {
        switch registry {
        case .github(let repo, _): return try await client.file(repo, path: path, ref: commit)
        case .gitlab(let host, let project, _): return try await gitlab(host).file(project, path: path, ref: commit)
        case .url(let index):
            guard Registry.isSecure(index) else { throw ToolError("\(index.absoluteString) isn't HTTPS: registries are read over HTTPS only.") }
            let url = index.deletingLastPathComponent().appending(path: path)
            guard path == "registry.json" || url.absoluteString.hasPrefix(index.deletingLastPathComponent().absoluteString) else { throw ToolError("\(path) is outside the registry.") }
            let (data, _) = try await HTTP.send(URLRequest(url: path == "registry.json" ? index : url), service: "Registry")
            return data
        case .local(let folder):
            let url = folder.appending(path: path)
            guard url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path) else { throw ToolError("\(path) is outside the registry.") }
            return try Data(contentsOf: url)
        }
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        for registry in registries {
            do {
                let commit: String
                switch registry {
                case .github(let repo, let ref): commit = try await client.resolve(repo, ref: ref)
                case .gitlab(let host, let project, let ref): commit = try await gitlab(host).resolve(project, ref: ref)
                case .local: commit = "local"
                case .url: commit = "url"
                }
                let index = try JSONDecoder().decode(RegistryIndex.self, from: try await read("registry.json", from: registry, commit: commit))
                guard index.format >= 1 else { throw ToolError("registry format \(index.format) is not supported") }
                catalogs[registry.label] = (index, commit)
                errors[registry.label] = nil
            } catch {
                errors[registry.label] = error.localizedDescription
            }
        }
        for label in catalogs.keys where !registries.map(\.label).contains(label) { catalogs[label] = nil }
        // One that couldn't be read is tried again the next time.
        refreshedAt = registries.allSatisfy { errors[$0.label] == nil } ? .now : nil
    }

    /// Reads the sources again unless that was done within the last minute. The Marketplace asks
    /// when it's shown: Dash can run for days, and an old list would offer, and install, old versions.
    func refreshIfStale(now: Date = .now) async {
        if isLoading { return }
        if let refreshedAt, now.timeIntervalSince(refreshedAt) < 60 { return }
        await refresh()
    }

    // MARK: Install state

    /// Where a plugin is installed. The id comes from a registry, which isn't trusted: one like
    /// `../../Desktop/x` would point outside the Plugins folder.
    static func pluginURL(for id: String) throws -> URL {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !id.isEmpty, !id.hasPrefix("."), id.unicodeScalars.allSatisfy(allowed.contains) else {
            throw ToolError("“\(id)” isn't a valid plugin id (letters, digits, “.”, “_” and “-” only).")
        }
        return PluginLoader.userFolder.appending(path: "\(id).dashplugin")
    }
    private static let pluginInstallsKey = "marketplace.pluginInstalls"

    private static var pluginInstalls: [String: InstallRecord] {
        get {
            guard let data = DashDefaults.shared.data(forKey: pluginInstallsKey) else { return [:] }
            return (try? JSONDecoder().decode([String: InstallRecord].self, from: data)) ?? [:]
        }
        set { DashDefaults.shared.set(try? JSONEncoder().encode(newValue), forKey: pluginInstallsKey) }
    }

    func installed(_ id: String) -> InstallRecord? {
        guard let record = Self.pluginInstalls[id], let url = try? Self.pluginURL(for: id), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return record
    }

    /// The badge of an installed plugin: the label saved at install, else its registry's current
    /// one (installs from before labels), else "Local" for a bundle dropped in by hand.
    func sourceLabel(ofPlugin id: String) -> String {
        guard let record = installed(id) else { return "Local" }
        if let label = record.label { return label }
        guard let index = catalogs[record.registry]?.index, let entry = index.extensions.first(where: { $0.id == id }) else { return "Local" }
        return index.label(of: entry) ?? "Local"
    }

    /// "integration" or "feature", each in its own colour.
    static func kindBadge(_ kind: ExtensionLayer?) -> Badge {
        let kind = kind ?? .feature
        return Badge(kind.rawValue, tone: kind == .integration ? .info : .warning,
                     systemImage: kind == .integration ? "link" : "square.grid.2x2")
    }

    /// A label's colour: the same label always looks the same.
    static func tone(ofLabel label: String) -> Tone {
        switch label.lowercased() {
        case "official", "dash": .info
        case "community": .success
        case "local": .neutral
        default: .accent
        }
    }

    /// Installs (or updates) a plugin from the registry's pinned commit.
    /// An entry's README from its registry (nil when it has none).
    func readme(_ entry: RegistryIndex.Entry, from registryLabel: String) async -> String? {
        guard let path = entry.readme, let registry = registries.first(where: { $0.label == registryLabel }),
              let catalog = catalogs[registryLabel], let data = try? await read(path, from: registry, commit: catalog.commit) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// A dependency a feature needs that isn't installed, and where to get it.
    struct MissingDependency: Identifiable {
        let id: String
        let entry: RegistryIndex.Entry?
        let registry: String?
    }

    /// What an entry requires that isn't installed (nor built in), with its registry entry if one has it.
    /// What counts as present: built into Dash, or a plugin still installed. A removed plugin's code
    /// stays loaded (switched off) until Dash restarts, so loaded extensions alone don't count.
    func isPresent(_ id: String) -> Bool {
        ExtensionHost.builtInIDs.contains(id) || installed(id) != nil
    }

    /// Everything missing for `entry`, requirements of requirements included, in install order
    /// (each one after what it needs).
    func missingDependencies(of entry: RegistryIndex.Entry) -> [MissingDependency] {
        var ordered: [MissingDependency] = []
        var visiting: Set<String> = [entry.id]
        func visit(_ requires: [String]) {
            for id in requires where !isPresent(id) && !ordered.contains(where: { $0.id == id }) && !visiting.contains(id) {
                visiting.insert(id)
                let found = catalogs.lazy.compactMap { label, catalog in catalog.index.extensions.first { $0.id == id }.map { ($0, label) } }.first
                visit(found?.0.requires ?? [])
                ordered.append(MissingDependency(id: id, entry: found?.0, registry: found?.1))
            }
        }
        visit(entry.requires ?? [])
        return ordered
    }

    func install(_ entry: RegistryIndex.Entry, from registryLabel: String) async throws {
        guard entry.builtIn != true else { throw ToolError("\(entry.name) is built into Dash; nothing to install.") }
        // Every path (buttons, Claude, Install All) ends here: never install something whose requirements are missing.
        let missing = missingDependencies(of: entry)
        guard missing.isEmpty else {
            throw ToolError("\(entry.name) needs \(missing.map { $0.entry?.name ?? $0.id }.joined(separator: ", ")) first.")
        }
        guard let registry = registries.first(where: { $0.label == registryLabel }), let catalog = catalogs[registryLabel] else {
            throw ToolError("Unknown registry \(registryLabel).")
        }
        // A local folder changes under us (rebuilt zips): read its index again first.
        if case .local = registry { await refresh() }
        let current = catalogs[registryLabel]?.index.extensions.first { $0.id == entry.id } ?? entry
        guard let plugin = current.plugin else { throw ToolError("\(entry.name) has no plugin to install.") }

        do {
            try await installPlugin(current, plugin, from: registry, commit: catalogs[registryLabel]?.commit ?? catalog.commit)
        } catch {
            // The index may be stale (a newer version replaced the zip): refresh and try once more.
            await refresh()
            guard let fresh = catalogs[registryLabel], let latest = fresh.index.extensions.first(where: { $0.id == entry.id }),
                  let latestPlugin = latest.plugin, latest.version != current.version || fresh.commit != catalog.commit else { throw error }
            try await installPlugin(latest, latestPlugin, from: registry, commit: fresh.commit)
        }
    }

    /// Downloads the plugin zip, checks its SHA-256 against the registry, unpacks it into the
    /// user's Plugins folder and approves that exact build (installing is the user's consent).
    private func installPlugin(_ entry: RegistryIndex.Entry, _ plugin: RegistryIndex.Plugin, from registry: Registry, commit: String) async throws {
        guard let expected = plugin.sha256?.lowercased(), !expected.isEmpty else {
            throw ToolError("\(entry.name) has no SHA-256 in the registry; refusing to install an unverified plugin.")
        }
        if let reason = DashKitInfo.incompatibility(minimum: plugin.minimumDashKit) {
            throw ToolError("\(entry.name): \(reason)")
        }
        let zip = try await read(plugin.download, from: registry, commit: commit)
        let actual = SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else {
            throw ToolError("\(entry.name): the download's SHA-256 (\(actual.prefix(12))…) doesn't match the registry (\(expected.prefix(12))…). Not installed.")
        }
        let bundle = try PluginArchive.unpack(zip)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        let record = PluginLoader.inspect(bundle, bundled: false)
        guard record.id == entry.id else { throw ToolError("The archive holds plugin \(record.id), not \(entry.id).") }
        if case .failed(let reason) = record.state { throw ToolError("\(entry.name): \(reason)") }

        let destination = try Self.pluginURL(for: entry.id)
        let wasLoaded = (host as? ExtensionHost)?.plugins.contains { $0.id == entry.id && $0.isLoaded } == true
        try FileManager.default.createDirectory(at: PluginLoader.userFolder, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: bundle, to: destination)
        PluginLoader.approve(PluginLoader.inspect(destination, bundled: false))
        Self.pluginInstalls[entry.id] = InstallRecord(registry: registry.label, commit: commit, version: entry.version, installedAt: .now,
                                                      label: catalogs[registry.label]?.index.label(of: entry))
        if wasLoaded {
            // The old build stays in memory until Dash relaunches.
            needsRelaunch = true
            host?.activity.emit("marketplace.updated", source: id, title: "Updated \(entry.name) to \(entry.version)",
                                detail: "Relaunch Dash to switch to it.", importance: .notable)
        } else {
            HotPlugins.shared.load(destination)
            host?.activity.emit("marketplace.installed", source: id, title: "Installed \(entry.name) \(entry.version)", importance: .notable)
        }
    }

    /// Removes a plugin. A loaded one stops now (background work, tools, widgets go quiet);
    /// its code leaves memory at the next launch.
    /// Installed plugins that require `id`.
    func dependents(of id: String) -> [String] {
        catalogs.values.flatMap(\.index.extensions)
            .filter { installed($0.id) != nil && ($0.requires ?? []).contains(id) }
            .map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    /// Removes a plugin, unless an installed plugin requires it.
    func uninstall(_ id: String) throws {
        let needing = dependents(of: id)
        guard needing.isEmpty else {
            throw ToolError("\(needing.joined(separator: ", ")) \(needing.count == 1 ? "needs" : "need") it. Remove \(needing.count == 1 ? "that" : "those") first.")
        }
        let host = host as? ExtensionHost
        if let record = host?.plugins.first(where: { $0.id == id }), case .loaded(let ids) = record.state {
            for item in host?.extensions ?? [] where ids.contains(item.id) { host?.setEnabled(item, false) }
            needsRelaunch = true
        }
        if let url = try? Self.pluginURL(for: id) { try? FileManager.default.removeItem(at: url) }
        PluginLoader.revoke(id)
        Self.pluginInstalls[id] = nil
    }

    /// Starts a fresh Dash and quits this one, so installed plugins load.
    func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: Claude tools

    private func describe(_ entry: RegistryIndex.Entry, registry: String) -> JSONValue {
        let label: JSONValue = catalogs[registry]?.index.label(of: entry).map { .string($0) } ?? .null
        let requires: [JSONValue] = (entry.requires ?? []).map { .string($0) }
        let installedVersion: JSONValue = installed(entry.id).map { .string($0.version) } ?? .null
        return [
            "id": .string(entry.id), "name": .string(entry.name), "kind": .string((entry.kind ?? .feature).rawValue),
            "version": .string(entry.version), "description": .string(entry.description ?? ""), "registry": .string(registry),
            "author": .string(entry.author?.name ?? ""), "label": label, "requires": .array(requires), "built_in": .bool(entry.builtIn == true), "installed_version": installedVersion,
        ]
    }

    private struct InstallInput: Decodable {
        let id: String
        let registry: String?
    }

    /// The registry an install comes from: the one asked for, else the one the extension is
    /// installed from (an update), else the only one listing it. When several list it and none
    /// was named it's an error, so a look-alike in another registry is never picked by chance.
    static func installSource(of id: String, listedBy labels: [String], asked: String?, installedFrom: String?) throws -> String {
        let sorted = labels.sorted()
        if let asked = asked?.trimmingCharacters(in: .whitespacesAndNewlines), !asked.isEmpty {
            guard sorted.contains(asked) else {
                throw ToolError(sorted.isEmpty ? "No extension \(id) in the registries." : "\(asked) doesn't list \(id); it's in \(sorted.joined(separator: ", ")).")
            }
            return asked
        }
        if let installedFrom, sorted.contains(installedFrom) { return installedFrom }
        guard let first = sorted.first else { throw ToolError("No extension \(id) in the registries.") }
        guard sorted.count == 1 else {
            throw ToolError("Several registries list \(id): \(sorted.joined(separator: ", ")). Say which one with registry.")
        }
        return first
    }

    var tools: [DashiiTool] {
        [
            DashiiTool(name: "marketplace_list", description: "List extensions (integrations and features) available in the configured registries, and which are installed.") { [weak self] _ in
                guard let self else { return [] }
                var items: [JSONValue] = []
                for (label, catalog) in catalogs {
                    for entry in catalog.index.extensions { items.append(describe(entry, registry: label)) }
                }
                return .array(items)
            },
            DashiiTool(
                name: "marketplace_install",
                description: "Install or update an extension from a registry. Always pass registry (the \"registry\" of the marketplace_list item) so the user approves where it comes from; it's required when several registries list the id.",
                properties: ["id": JSONSchema.string("Extension id from marketplace_list."),
                             "registry": JSONSchema.string("The registry to install from, as marketplace_list gives it. Default: the one it's installed from, else the only one listing it.")],
                required: ["id"], requiresApproval: true
            ) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(InstallInput.self)
                let listing = catalogs.compactMap { label, catalog in catalog.index.extensions.contains { $0.id == request.id } ? label : nil }
                let label = try Self.installSource(of: request.id, listedBy: listing, asked: request.registry, installedFrom: installed(request.id)?.registry)
                guard let entry = catalogs[label]?.index.extensions.first(where: { $0.id == request.id }) else {
                    throw ToolError("No extension \(request.id) in \(label).")
                }
                try await install(entry, from: label)
                return .string("installed \(entry.name) \(entry.version) from \(label)")
            },
        ]
    }
}

/// Settings › Marketplace: what the sources offer, as updates, plugins not installed yet and
/// installed ones, with search and kind filters, then the sources themselves. A plugin listed
/// by several sources is one row (the source it was installed from, else the newest version);
/// the other sources' copies are offered from its context menu.
private struct MarketplaceView: View {
    @Bindable var marketplace: MarketplaceFeature
    @Environment(ExtensionHost.self) private var host
    @State private var error: String?
    /// The plugin id being installed, or "all" while Update All runs.
    @State private var working: String?
    @State private var adding: AddRegistrySheet.Kind?
    /// A plugin whose requirements are missing, waiting for the user's decision before installing.
    @State private var needs: PendingInstall?
    /// The entry whose page is open.
    @State private var details: PendingInstall?
    @State private var removal: RegistryIndex.Entry?
    @State private var search = ""
    @State private var filter = Filter.all
    @State private var newSource = ""

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", integrations = "Integrations", features = "Features", installed = "Installed", updates = "Updates"
        var id: String { rawValue }
    }

    private enum Style { case update, available, installed }

    /// The rows each group shows (search applied, kind filter not yet) and the chips' counts.
    private struct Groups {
        var updates: [PendingInstall] = []
        var available: [PendingInstall] = []
        var installed: [PendingInstall] = []
        var counts: [Filter: Int] = [:]
    }

    var body: some View {
        let all = listings
        let grouped = groups(all)
        SettingsPage("Marketplace", "Integrations and features you can add to Dash from your sources. Each download is checked against its source before it installs, and new plugins arrive turned off.") {
            VStack(alignment: .leading, spacing: 10) {
                searchField
                chips(grouped.counts)
            }
            if marketplace.needsRelaunch {
                SettingsGroup("Relaunch") {
                    SettingsRow("A loaded plugin was updated or removed", "Relaunch Dash to finish.") {
                        Button("Relaunch Now") { marketplace.relaunch() }.buttonStyle(.borderedProminent)
                    }
                }
            }
            if let error {
                SettingsGroup("Couldn't finish") {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(error).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        Button("Dismiss", systemImage: "xmark") { self.error = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
            }
            plugins(grouped, all: all)
            sources
        }
        // Not `.task`: leaving the page would cancel it halfway and show that as an error.
        .onAppear { if !DashDefaults.isTesting { Task { await marketplace.refreshIfStale() } } }
        .sheet(item: $adding) { kind in AddRegistrySheet(kind: kind) { marketplace.add($0) } }
        .sheet(item: $needs) { pending in DependenciesSheet(marketplace: marketplace, entry: pending.entry, registry: pending.registry) }
        .sheet(item: $details) { pending in
            PluginDetailSheet(marketplace: marketplace, entry: pending.entry, registry: pending.registry, onRemove: {
                details = nil
                removal = pending.entry
            }) {
                details = nil
                install(pending)
            }
        }
        .confirmationDialog("Remove \(removal?.name ?? "this plugin")?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { entry in
            Button("Remove", role: .destructive) { remove(entry) }
        } message: { _ in
            Text("Its tools, widgets and background work will stop. Relaunch Dash to finish removing the plugin.")
        }
    }

    // MARK: Data

    /// Every source's entries, sources in the order they're listed.
    private var listings: [PendingInstall] {
        let order = marketplace.registries.map(\.label)
        func rank(_ label: String) -> Int { order.firstIndex(of: label) ?? order.count }
        return marketplace.catalogs.keys.sorted { (rank($0), $0) < (rank($1), $1) }
            .flatMap { label in marketplace.catalogs[label]?.index.extensions.map { PendingInstall(entry: $0, registry: label) } ?? [] }
    }

    private static func isNewer(_ version: String, than other: String) -> Bool {
        version.compare(other, options: .numeric) == .orderedDescending
    }

    private func isPresent(_ entry: RegistryIndex.Entry) -> Bool {
        entry.builtIn == true || marketplace.isPresent(entry.id)
    }

    private func matches(_ listing: PendingInstall) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        let entry = listing.entry
        let label = marketplace.catalogs[listing.registry]?.index.label(of: entry) ?? ""
        return [entry.name, entry.id, entry.description ?? "", entry.author?.name ?? "", label].contains { $0.localizedCaseInsensitiveContains(query) }
    }

    /// One listing per plugin: the source it was installed from when that source lists it,
    /// otherwise the newest version (the first source on a tie).
    private func unique(_ listings: [PendingInstall]) -> [PendingInstall] {
        var chosen: [String: PendingInstall] = [:]
        var order: [String] = []
        for listing in listings {
            let id = listing.entry.id
            guard let current = chosen[id] else {
                chosen[id] = listing
                order.append(id)
                continue
            }
            let source = marketplace.installed(id)?.registry
            if current.registry == source { continue }
            if listing.registry == source || Self.isNewer(listing.entry.version, than: current.entry.version) { chosen[id] = listing }
        }
        return order.compactMap { chosen[$0] }
    }

    /// Updating must not silently switch registries when two publish the same plugin id.
    private func hasUpdate(_ listing: PendingInstall) -> Bool {
        let entry = listing.entry
        guard entry.builtIn != true, entry.plugin != nil, let installed = marketplace.installed(entry.id),
              installed.registry == listing.registry else { return false }
        return Self.isNewer(entry.version, than: installed.version)
    }

    private func groups(_ all: [PendingInstall]) -> Groups {
        let plugins = unique(all.filter(matches))
        var groups = Groups()
        groups.installed = plugins.filter { isPresent($0.entry) }
        groups.available = plugins.filter { !isPresent($0.entry) }
        groups.updates = groups.installed.filter(hasUpdate)
        groups.counts = [
            .all: plugins.count,
            .integrations: plugins.filter { $0.entry.kind == .integration }.count,
            .features: plugins.filter { $0.entry.kind != .integration }.count,
            .installed: groups.installed.count,
            .updates: groups.updates.count,
        ]
        return groups
    }

    /// A group's rows under the selected chip; empty when the chip hides that group.
    private func shown(_ items: [PendingInstall], under filters: Set<Filter>) -> [PendingInstall] {
        guard filters.contains(filter) else { return [] }
        switch filter {
        case .integrations: return items.filter { $0.entry.kind == .integration }
        case .features: return items.filter { $0.entry.kind != .integration }
        default: return items
        }
    }

    /// Other sources' copies of a plugin, each installable from the row's context menu.
    private func alternatives(to listing: PendingInstall, in all: [PendingInstall]) -> [PendingInstall] {
        all.filter { $0.entry.id == listing.entry.id && $0.registry != listing.registry && $0.entry.plugin != nil && $0.entry.builtIn != true }
    }

    /// The loaded integrations and features a plugin added (integrations first).
    private func extensions(of entry: RegistryIndex.Entry) -> [any DashExtension] {
        // Only act on what the running bundle actually provided, not a newer catalog's claims.
        if ExtensionHost.builtInIDs.contains(entry.id) {
            return host.extensions.filter { $0.id == entry.id }
        }
        guard let record = host.plugins.first(where: { $0.id == entry.id }), case .loaded(let ids) = record.state else { return [] }
        let items = host.extensions.filter { ids.contains($0.id) }
        return items.filter { $0.layer == .integration } + items.filter { $0.layer != .integration }
    }

    private func name(of id: String) -> String {
        host.extensions.first { $0.id == id }?.name
            ?? marketplace.catalogs.values.lazy.compactMap { $0.index.extensions.first { $0.id == id }?.name }.first
            ?? id
    }

    /// "by Dash · requires Atlassian", plus the source when there are several.
    private func meta(_ listing: PendingInstall) -> String {
        var parts: [String] = []
        if let author = listing.entry.author?.name, !author.isEmpty { parts.append("by \(author)") }
        let requires = (listing.entry.requires ?? []).map(name(of:))
        if !requires.isEmpty { parts.append("requires \(ListFormatter.localizedString(byJoining: requires))") }
        if marketplace.catalogs.count > 1 { parts.append("from \((listing.registry as NSString).abbreviatingWithTildeInPath)") }
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    private func install(_ listing: PendingInstall) {
        working = listing.entry.id
        error = nil
        Task {
            do {
                // Missing requirements: ask first, install nothing yet.
                if !marketplace.missingDependencies(of: listing.entry).isEmpty {
                    needs = listing
                } else {
                    try await marketplace.install(listing.entry, from: listing.registry)
                }
            } catch {
                self.error = error.localizedDescription
            }
            working = nil
        }
    }

    /// Installs each update in turn; one that fails (a new requirement, a bad download) doesn't stop the others.
    private func updateAll(_ updates: [PendingInstall]) {
        working = "all"
        error = nil
        Task {
            var problems: [String] = []
            for listing in updates {
                do { try await marketplace.install(listing.entry, from: listing.registry) } catch { problems.append(error.localizedDescription) }
            }
            error = problems.isEmpty ? nil : problems.joined(separator: "\n")
            working = nil
        }
    }

    private func remove(_ entry: RegistryIndex.Entry) {
        do { try marketplace.uninstall(entry.id) } catch { self.error = error.localizedDescription }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add"
        panel.message = "Choose a folder with a registry.json (e.g. your clone of the registry)."
        if panel.runModal() == .OK, let url = panel.url { marketplace.add(.local(url)) }
    }

    private var typedSource: MarketplaceFeature.Registry? { MarketplaceFeature.Registry.parse(newSource) }

    private func addTypedSource() {
        guard let registry = typedSource else { return }
        marketplace.add(registry)
        newSource = ""
    }

    // MARK: Search and filters

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search plugins", text: $search).textFieldStyle(.plain)
            if !search.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { search = "" }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.background, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }

    private func chips(_ counts: [Filter: Int]) -> some View {
        HStack(spacing: 6) {
            ForEach(Filter.allCases.filter { $0 != .updates || counts[.updates, default: 0] > 0 || filter == .updates }) { item in
                let selected = filter == item
                Button { filter = item } label: {
                    HStack(spacing: 4) {
                        Text(item.rawValue)
                        Text("\(counts[item, default: 0])").monospacedDigit().foregroundStyle(selected ? Color.accentColor : .secondary)
                    }
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: .capsule)
                    .overlay(Capsule().strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.3)))
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Plugins

    @ViewBuilder
    private func plugins(_ groups: Groups, all: [PendingInstall]) -> some View {
        let updates = shown(groups.updates, under: [.all, .integrations, .features, .installed, .updates])
        let available = shown(groups.available, under: [.all, .integrations, .features])
        let installed = shown(groups.installed, under: [.all, .integrations, .features, .installed])
        if marketplace.catalogs.isEmpty {
            SettingsGroup("Plugins") {
                if marketplace.isLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading your sources…").foregroundStyle(.secondary)
                    }
                } else {
                    Text("No plugins to show. Add a source below, or check its error.").foregroundStyle(.secondary)
                }
            }
        } else if updates.isEmpty && available.isEmpty && installed.isEmpty {
            SettingsGroup("Plugins") {
                Text(emptyMessage).foregroundStyle(.secondary)
            }
        }
        if !updates.isEmpty {
            SettingsGroup("Updates", accessory: {
                Text("\(updates.count) available").font(.callout).foregroundStyle(.secondary)
                if updates.count > 1 { Button("Update All") { updateAll(updates) }.disabled(working != nil) }
            }) {
                ForEach(updates) { row($0, .update, all: all) }
            }
        }
        if !available.isEmpty {
            SettingsGroup("Available") {
                ForEach(available) { row($0, .available, all: all) }
            }
        }
        if !installed.isEmpty {
            SettingsGroup("Installed", footer: "New plugins arrive turned off: turn them on here, then connect or set them up in Integrations and Features. Right-click one to remove it.") {
                ForEach(installed) { row($0, .installed, all: all) }
            }
        }
    }

    private var emptyMessage: String {
        if !search.trimmingCharacters(in: .whitespaces).isEmpty { return "No plugins match “\(search)”." }
        switch filter {
        case .updates: return "Everything installed is up to date."
        case .installed: return "Nothing from your sources is installed yet."
        default: return "Your sources don't list any \(filter == .all ? "plugins" : filter.rawValue.lowercased())."
        }
    }

    private func row(_ listing: PendingInstall, _ style: Style, all: [PendingInstall]) -> some View {
        let entry = listing.entry
        let record = marketplace.installed(entry.id)
        let label = marketplace.catalogs[listing.registry]?.index.label(of: entry)
        let version = switch style {
        case .update: "\(record?.version ?? "?") → \(entry.version)"
        case .installed: record?.version ?? entry.version
        case .available: entry.version
        }
        return HStack(spacing: 10) {
            PluginTile(id: entry.id, name: entry.name)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.name).fontWeight(.semibold).lineLimit(1)
                    Text(version).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                    // Every entry is a plugin; what matters is whether it connects an account or builds on one.
                    Badge(entry.kind == .integration ? "Integration" : "Feature", tone: entry.kind == .integration ? .info : .warning)
                    if let label { Badge(label, tone: MarketplaceFeature.tone(ofLabel: label)) }
                    if style == .update { Badge("Update", tone: .warning) }
                    if entry.builtIn == true { Badge("Built in") }
                }
                if let description = entry.description, !description.isEmpty {
                    Text(description).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                let line = meta(listing)
                if !line.isEmpty { Text(line).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .onTapGesture { details = listing }
            trailing(listing, style)
            Button("Show details for \(entry.name)", systemImage: "chevron.right") { details = listing }
                .buttonStyle(.plain).labelStyle(.iconOnly).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .contextMenu {
            Button("Details…") { details = listing }
            ForEach(alternatives(to: listing, in: all), id: \.registry) { other in
                Button("Install \(other.entry.version) from \((other.registry as NSString).abbreviatingWithTildeInPath)") { install(other) }
            }
            if record != nil, entry.builtIn != true {
                Divider()
                Button("Remove…", role: .destructive) { removal = entry }
            }
        }
    }

    @ViewBuilder
    private func trailing(_ listing: PendingInstall, _ style: Style) -> some View {
        let entry = listing.entry
        if working == entry.id || (working == "all" && style == .update) {
            ProgressView().controlSize(.small)
        } else {
            switch style {
            case .update:
                Button("Update") { install(listing) }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).disabled(working != nil)
            case .available:
                if entry.plugin != nil {
                    Button("Install") { install(listing) }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.small).disabled(working != nil)
                } else {
                    Text("No download").font(.caption).foregroundStyle(.secondary)
                }
            case .installed:
                installedControls(entry)
            }
        }
    }

    /// An installed plugin's state (its integration's connection, or what a feature still needs)
    /// and a switch turning everything it added on or off.
    @ViewBuilder
    private func installedControls(_ entry: RegistryIndex.Entry) -> some View {
        let items = extensions(of: entry)
        if items.isEmpty {
            Text(notLoadedReason(entry)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        } else {
            let on = items.allSatisfy { host.isEnabled($0) }
            if on, let state = status(of: items) {
                HStack(spacing: 4) {
                    StatusDot(state.tone)
                    Text(state.title).lineLimit(1).truncationMode(.tail)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 160, alignment: .trailing)
                .help(state.title)
            }
            if !items.contains(where: { $0.id == "marketplace" }) {
                Toggle("Turned on", isOn: Binding(get: { on }, set: { value in
                    for item in value ? items : Array(items.reversed()) { host.setEnabled(item, value) }
                }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help(on ? "Turn off" : "Turn on")
            }
        }
    }

    private func status(of items: [any DashExtension]) -> (tone: Tone, title: String)? {
        if let integration = items.lazy.compactMap({ $0 as? any Integration }).first(where: { $0.layer == .integration }) {
            return (integration.connectionState.tone, integration.connectionState.title)
        }
        let missing = items.flatMap { host.unmetRequirements(of: $0) }
        return missing.isEmpty ? nil : (.warning, "Needs \(ListFormatter.localizedString(byJoining: missing.map(name(of:))))")
    }

    private func notLoadedReason(_ entry: RegistryIndex.Entry) -> String {
        switch host.plugins.first(where: { $0.id == entry.id })?.state {
        case .needsApproval: "Waiting for approval"
        case .failed: "Couldn't load"
        default: "Loads after a relaunch"
        }
    }

    // MARK: Sources

    private var sources: some View {
        SettingsGroup("Sources", footer: "Private GitHub or GitLab sources use your GitHub or GitLab integration. Every download is checked against its source's SHA-256 before it installs.") {
            ForEach(marketplace.registries, id: \.self) { sourceRow($0) }
            addSource
            SettingsRow("Check sources", "Reads every source's plugin list again.") {
                HStack(spacing: 8) {
                    if marketplace.isLoading { ProgressView().controlSize(.small) }
                    Button("Refresh") { Task { await marketplace.refresh() } }.disabled(marketplace.isLoading)
                }
            }
        }
    }

    private func sourceRow(_ registry: MarketplaceFeature.Registry) -> some View {
        let catalog = marketplace.catalogs[registry.label]
        let commit = catalog.map { $0.commit }.flatMap { $0.count == 40 ? " @ \($0.prefix(7))" : nil } ?? ""
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(catalog?.index.name ?? registry.kind).fontWeight(.medium)
                    if registry.line == MarketplaceFeature.defaultRegistry { Badge("Default", tone: .info) }
                    if let source = catalog?.index.label { Badge(source, tone: MarketplaceFeature.tone(ofLabel: source)) }
                }
                if let error = marketplace.errors[registry.label] {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(2)
                } else if let catalog {
                    Text("\(registry.kind) · \(catalog.index.extensions.count) plugins").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(registry.kind).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            Text((registry.line as NSString).abbreviatingWithTildeInPath + commit)
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Button("Remove", systemImage: "minus.circle") { marketplace.remove(registry) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove this source")
        }
    }

    private var addSource: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Add a source")
            HStack(spacing: 6) {
                TextField("Source", text: $newSource, prompt: Text("owner/name, a GitHub or GitLab URL, or a folder"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit(addTypedSource)
                Button("Add", action: addTypedSource).disabled(typedSource == nil)
                Menu {
                    Button("GitHub Repository…", systemImage: "chevron.left.forwardslash.chevron.right") { adding = .github }
                    Button("GitLab Project…", systemImage: "chevron.left.forwardslash.chevron.right") { adding = .gitlab }
                    Button("Local Folder…", systemImage: "folder") { chooseFolder() }
                    Button("registry.json URL…", systemImage: "link") { adding = .url }
                    if !marketplace.registries.contains(where: { $0.line == MarketplaceFeature.defaultRegistry }) {
                        Divider()
                        Button("Dash Default Registry") { marketplace.add(.github(repo: MarketplaceFeature.defaultRegistry, ref: "HEAD")) }
                    }
                } label: {
                    Label("More Ways to Add", systemImage: "ellipsis.circle")
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More ways to add a source")
            }
            if let typed = typedSource {
                Text("Reads \(AddRegistrySheet.indexLocation(typed))")
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            } else {
                Text("A GitHub or GitLab repository, a registry.json URL, or a local folder with a registry.json and plugin zips.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// A plugin's initials on a tile whose colour follows its id, so a plugin always looks the same.
struct PluginTile: View {
    let id: String
    let name: String
    private static let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .green, .teal, .cyan, .brown]

    var body: some View {
        let seed = id.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        Text(Self.initials(name))
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(Self.palette[seed % Self.palette.count].gradient, in: .rect(cornerRadius: 7))
            .accessibilityHidden(true)
    }

    /// "Pull Requests" → PR, "GitHub" → GH, "Slack" → Sl.
    static func initials(_ name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        if words.count >= 2 { return words.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined() }
        guard let word = words.first else { return "?" }
        let capitals = word.filter(\.isUppercase)
        return capitals.count >= 2 ? String(capitals.prefix(2)) : String(word.prefix(2)).capitalized
    }
}

/// The two GitHub reads a registry needs: resolve a ref to a commit, read a file at it.
/// GitLab's files and commits API (gitlab.com or a self-managed instance).
struct GitLabRegistryClient: Sendable {
    let host: String
    let connection: IntegrationConnection?

    private func get(_ path: String) async throws -> Data {
        guard let url = URL(string: "https://\(host)/api/v4\(path)") else { throw ToolError("Bad GitLab path \(path)") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        if let connection { return try await connection.send(request, service: "GitLab").0 }
        return try await HTTP.send(request, service: "GitLab").0
    }

    static func encode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
    }

    func resolve(_ project: String, ref: String) async throws -> String {
        let path = ref == "HEAD" ? "/projects/\(Self.encode(project))" : "/projects/\(Self.encode(project))/repository/commits/\(Self.encode(ref))"
        let json = try JSONValue.parse(String(decoding: try await get(path), as: UTF8.self))
        if ref == "HEAD", let branch = json["default_branch"]?.string { return try await resolve(project, ref: branch) }
        guard let sha = json["id"]?.string else { throw ToolError("Unknown ref \(ref) in \(project).") }
        return sha
    }

    func file(_ project: String, path: String, ref: String) async throws -> Data {
        try await get("/projects/\(Self.encode(project))/repository/files/\(Self.encode(path))/raw?ref=\(ref)")
    }
}

struct RegistryClient: Sendable {
    let connection: IntegrationConnection

    private func get(_ path: String, accept: String) async throws -> Data {
        guard let url = connection.url(path) else { throw ToolError("Bad GitHub path \(path)") }
        var request = try HTTP.request(url, headers: ["Accept": accept, "X-GitHub-Api-Version": "2022-11-28"])
        request.timeoutInterval = 120
        return try await connection.send(request, service: "GitHub").0
    }

    /// A file's raw bytes (works for binaries up to 100 MB, unlike the JSON contents API).
    func file(_ repo: String, path: String, ref: String) async throws -> Data {
        let encoded = path.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        return try await get("/repos/\(repo)/contents/\(encoded)?ref=\(ref)", accept: "application/vnd.github.raw")
    }

    /// The commit SHA a branch, tag or SHA points to.
    func resolve(_ repo: String, ref: String) async throws -> String {
        let json = try JSONValue.parse(String(decoding: try await get("/repos/\(repo)/commits/\(ref)", accept: "application/vnd.github+json"), as: UTF8.self))
        guard let sha = json["sha"]?.string else { throw ToolError("Unknown ref \(ref) in \(repo).") }
        return sha
    }
}

/// Unzips a downloaded plugin archive with ditto (keeps the bundle's signature and symlinks).
enum PluginArchive {
    /// Returns the `.dashplugin` inside a fresh temporary folder (the caller removes the folder).
    static func unpack(_ zip: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-plugin-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let archive = folder.appending(path: "plugin.zip")
        try zip.write(to: archive)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, folder.appending(path: "out").path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ToolError("Couldn't unpack the plugin archive (ditto exited \(process.terminationStatus)).") }
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder.appending(path: "out"), includingPropertiesForKeys: nil)) ?? []
        guard let bundle = contents.first(where: { $0.pathExtension == "dashplugin" }) else { throw ToolError("The archive has no .dashplugin.") }
        return bundle
    }
}


/// Adds a GitHub repository, a GitLab project or a registry.json URL. Pasting a full URL works
/// too (github.com/owner/name/tree/branch, gitlab.example.com/group/project).
struct AddRegistrySheet: View {
    enum Kind: String, Identifiable { case github, gitlab, url; var id: String { rawValue } }

    let kind: Kind
    let onAdd: (MarketplaceFeature.Registry) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var host = "gitlab.com"
    @State private var branch = ""

    private var registry: MarketplaceFeature.Registry? {
        let ref = branch.trimmingCharacters(in: .whitespaces).isEmpty ? "HEAD" : branch.trimmingCharacters(in: .whitespaces)
        let text = repository.trimmingCharacters(in: .whitespaces)
        if text.contains("://") { return MarketplaceFeature.Registry.parse(text) }
        switch kind {
        case .github: return text.split(separator: "/").count == 2 ? .github(repo: text, ref: ref) : nil
        case .gitlab: return text.split(separator: "/").count >= 2 ? .gitlab(host: host.trimmingCharacters(in: .whitespaces), project: text, ref: ref) : nil
        case .url: return Self.urlRegistry(text)
        }
    }

    var body: some View {
        Form {
            switch kind {
            case .github:
                TextField("Repository", text: $repository, prompt: Text("owner/name, or its github.com URL"))
                TextField("Branch or tag", text: $branch, prompt: Text("default branch"))
            case .gitlab:
                TextField("Instance", text: $host, prompt: Text("gitlab.com"))
                TextField("Project", text: $repository, prompt: Text("group/subgroup/project, or its URL"))
                TextField("Branch or tag", text: $branch, prompt: Text("default branch"))
            case .url:
                TextField("registry.json URL", text: $repository, prompt: Text("https://example.com/dash/registry.json"))
            }
            if let registry {
                LabeledContent("Reads", value: Self.indexLocation(registry)).font(.caption.monospaced())
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    if let registry { onAdd(registry) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(registry == nil)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
    }

    /// A registry.json URL typed in the URL tab: HTTPS only (see `Registry.isSecure`).
    static func urlRegistry(_ text: String) -> MarketplaceFeature.Registry? {
        guard let url = URL(string: text), MarketplaceFeature.Registry.isSecure(url) else { return nil }
        return .url(url)
    }

    /// Where registry.json is fetched from, shown so the user can check it.
    static func indexLocation(_ registry: MarketplaceFeature.Registry) -> String {
        switch registry {
        case .github(let repo, let ref): "api.github.com/repos/\(repo)/contents/registry.json" + (ref == "HEAD" ? "" : "?ref=\(ref)")
        case .gitlab(let host, let project, let ref):
            "\(host)/api/v4/projects/\(GitLabRegistryClient.encode(project))/repository/files/registry.json/raw" + (ref == "HEAD" ? "" : "?ref=\(ref)")
        case .local(let url): url.appending(path: "registry.json").path
        case .url(let url): url.absoluteString
        }
    }
}


struct PendingInstall: Identifiable {
    let entry: RegistryIndex.Entry
    let registry: String
    var id: String { entry.id }
}

/// Before installing a plugin whose requirements are missing: what it needs, each installable
/// from here. Nothing is installed until the user chooses; Cancel installs nothing.
struct DependenciesSheet: View {
    let marketplace: MarketplaceFeature
    let entry: RegistryIndex.Entry
    let registry: String
    @Environment(\.dismiss) private var dismiss
    @State private var working: String?
    @State private var error: String?

    var body: some View {
        let missing = marketplace.missingDependencies(of: entry)
        let installable = missing.allSatisfy { $0.entry != nil }
        VStack(alignment: .leading, spacing: 14) {
            Label("\(entry.name) needs more", systemImage: "exclamationmark.triangle.fill")
                .font(.title3.bold()).foregroundStyle(.orange)
            Text(missing.isEmpty ? "Everything it needs is installed." : "It won't work without these. Install them first, or cancel.")
                .foregroundStyle(.secondary)
            ForEach(missing) { dependency in
                HStack {
                    Image(systemName: dependency.entry?.icon ?? "puzzlepiece.extension").frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(dependency.entry?.name ?? dependency.id).bold()
                        Text(dependency.entry?.description ?? "Not found in your registries.").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    if working == dependency.id {
                        ProgressView().controlSize(.small)
                    } else if let found = dependency.entry, let source = dependency.registry {
                        Button("Install") { run(dependency.id) { try await marketplace.install(found, from: source) } }
                            .disabled(working != nil)
                    }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            Text("Integrations need connecting once installed: Settings › Integrations.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working != nil)
                if missing.isEmpty {
                    Button("Install \(entry.name)") { run(entry.id) { try await marketplace.install(entry, from: registry); dismiss() } }
                        .keyboardShortcut(.defaultAction).disabled(working != nil)
                } else {
                    Button("Install All") {
                        run("all") {
                            for dependency in missing {
                                if let found = dependency.entry, let source = dependency.registry { try await marketplace.install(found, from: source) }
                            }
                            try await marketplace.install(entry, from: registry)
                            dismiss()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working != nil || !installable)
                    .help(installable ? "Installs the requirements, then \(entry.name)" : "Some requirements aren't in your registries")
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func run(_ id: String, _ action: @escaping @MainActor () async throws -> Void) {
        working = id
        error = nil
        Task {
            do { try await action() } catch { self.error = error.localizedDescription }
            working = nil
        }
    }
}

/// A Marketplace entry's page: what it is, what it needs, and its README.
struct PluginDetailSheet: View {
    let marketplace: MarketplaceFeature
    let entry: RegistryIndex.Entry
    let registry: String
    let onRemove: () -> Void
    let onInstall: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(ExtensionHost.self) private var host
    @State private var readme: String?
    @State private var loaded = false

    var body: some View {
        let installed = marketplace.installed(entry.id)
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: entry.icon ?? "puzzlepiece.extension").font(.system(size: 30)).foregroundStyle(.tint)
                    .frame(width: 56, height: 56).background(.tint.opacity(0.12), in: .rect(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(entry.name).font(.title2.bold())
                        MarketplaceFeature.kindBadge(entry.kind)
                        if let source = marketplace.catalogs[registry]?.index.label(of: entry) {
                            Badge(source, tone: MarketplaceFeature.tone(ofLabel: source))
                        }
                        Text(entry.version).font(.callout).foregroundStyle(.secondary)
                    }
                    if let author = entry.author { Text("by \(author.name)").font(.callout).foregroundStyle(.secondary) }
                    if let description = entry.description { Text(description) }
                    requirements("Requires", entry.requires ?? [])
                    requirements("Uses when installed", entry.optional ?? [])
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    if let installed {
                        Text("Installed \(installed.version)").font(.caption).foregroundStyle(.green)
                    }
                    if installed?.version != entry.version, entry.plugin != nil, entry.builtIn != true {
                        Button(installed == nil ? "Install" : "Update to \(entry.version)", action: onInstall).buttonStyle(.borderedProminent)
                    }
                    if installed != nil, entry.builtIn != true {
                        Button("Remove…", role: .destructive, action: onRemove)
                    }
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            .padding(20)
            .background(.background)
            .zIndex(1)
            Divider()
            ScrollView {
                Group {
                    if let readme {
                        NoteRenderer(source: readme, noteTitle: entry.name, depth: 1, allowedComponents: HostMarkdown.components)
                    } else if loaded {
                        Text("No README in the registry for this plugin.").foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            // Keep the README from scrolling up under the header.
            .clipped()
        }
        .frame(width: 760, height: 680)
        .task {
            readme = await marketplace.readme(entry, from: registry)
            loaded = true
        }
    }

    @ViewBuilder
    private func requirements(_ title: String, _ ids: [String]) -> some View {
        if !ids.isEmpty {
            HStack(spacing: 6) {
                Text(title + ":").font(.caption).foregroundStyle(.secondary)
                ForEach(ids, id: \.self) { id in
                    let present = host.extensions.contains { $0.id == id } || marketplace.installed(id) != nil
                    Label(id, systemImage: present ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.caption).foregroundStyle(present ? .green : .orange)
                }
            }
        }
    }
}
