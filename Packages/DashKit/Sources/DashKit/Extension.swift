import DashKitUI
import Foundation
import SwiftData
import SwiftUI

/// A module of Dash: built in, declared in a `.dashext` manifest, or loaded from a `.dashplugin`.
/// An extension contributes any mix of dashboard widgets, Dashii tools, SwiftData models,
/// background work and a settings pane.
@MainActor
public protocol DashExtension: AnyObject {
    var id: String { get }
    var name: String { get }
    var systemImage: String { get }
    var layer: ExtensionLayer { get }
    /// Version, owner, summary, category, links.
    var metadata: ExtensionMetadata { get }
    /// Integration ids this extension needs. Its tools are hidden from Dashii until all are connected.
    var requires: [String] { get }
    /// Integrations that add capabilities when connected but aren't needed.
    var optional: [String] { get }

    /// SwiftData models kept in Dash's own store. Before DashKit 2.8 it was the only place; new
    /// code declares `databases` instead, where the extension's tables are its own.
    var models: [any PersistentModel.Type] { get }
    /// The databases it owns (DashKit 2.8): Dash creates, updates and backs them up, and the
    /// extension reads and writes them through `host.database(of: self)`. See `DatabaseSpec`.
    var databases: [DatabaseSpec] { get }
    /// Keychain items it keeps (shown, and removable, in Settings).
    var secretKeys: [SecretKey] { get }
    var secrets: SecretStore? { get }
    /// Prefix of its UserDefaults keys ("<prefix>.<name>").
    var storagePrefix: String { get }
    var widgets: [WidgetType] { get }
    var tools: [DashiiTool] { get }
    /// What DashQL can read from this extension (pods, tickets, PRs…). Read-only.
    var datasets: [QueryDataset] { get }
    /// Ready-made hooks for this extension's data: watchers, notifications, agent wake-ups.
    var hookPresets: [HookPresetSpec] { get }
    /// Statements this extension adds to DashQL (`ticket follow KAN-123`), each mapped to one of its tools.
    var verbs: [DashQLVerb] { get }
    /// Dashii jobs this extension offers to other extensions, Dashii and agents (`DashiiFunction.erased`).
    var functions: [AnyDashiiFunction] { get }
    /// What its background work asks Dashii to do (e.g. automatic PR reviews), configurable in
    /// the extension's AI settings (`host.aiSettings(.extension(id), tasks: aiTasks)`).
    var aiTasks: [AITask] { get }
    /// What it proposes on the Home page right now (things waiting for the user). Keep it cheap:
    /// read from state the extension already has; Dash asks often.
    var suggestions: [Suggestion] { get }
    /// Components notes can use (`@JiraIssue(key: "PROJ-12")`).
    var components: [MarkdownComponentType] { get }
    /// Instructions Dashii follows whenever this extension's tools or AI tasks are used; the
    /// user can edit them (Settings › Automation › Rules).
    var defaultRules: String? { get }
    /// The same as a list (what users toggle and edit): declare it with `RuleSet { Rule.never(…) }`,
    /// or leave the default, which reads `defaultRules` (Rules/<id>.md).
    var rules: RuleSet { get }
    /// `/commands` it offers; the user can customize them.
    var defaultCommands: [CommandDefinition] { get }
    /// The activity events it emits, for the user's hooks.
    var events: [EventDefinition] { get }
    /// What it knows (tickets, PRs, sessions…) for Dash's knowledge graph. Read from stored data;
    /// Dash asks after each sync cycle.
    var knowledge: [KnowledgeEntity] { get }
    /// What it can fetch from its service into Dash's database when Dashii or an agent asks
    /// (`data_fetch`): they read the database, never the service. See `DataFetcher`.
    var fetchers: [DataFetcher] { get }
    /// What it can change for the user, run only through the actions queue (DashKit 2.5): an
    /// integration's writes to its service, or Dash-local actions. See `ActionExecutor`.
    var executors: [ActionExecutor] { get }
    /// Background agents it offers (an SRE watching clusters, a triager…). See `AgentDefinition`.
    var agents: [AgentDefinition] { get }
    /// Counts per day it can chart (the Activity Heatmap widget). See `ActivitySeries`.
    var activitySeries: [ActivitySeries] { get }

    func settingsView() -> AnyView
    /// Called once the store exists (and again when re-enabled). Start polling or observers here.
    func start(host: any ExtensionContext)
    /// Awaited during launch, after `start`, while the splash screen shows progress: verify
    /// credentials (integrations) or do the first sync (features). Keep it bounded; Dash times out.
    func prepare(host: any ExtensionContext) async throws
    func stop()
}

extension DashExtension {
    public var layer: ExtensionLayer { .feature }
    public var metadata: ExtensionMetadata { ExtensionMetadata() }
    public var requires: [String] { [] }
    public var optional: [String] { [] }
    public var models: [any PersistentModel.Type] { [] }
    public var databases: [DatabaseSpec] { [] }
    public var aiTasks: [AITask] { [] }
    public var suggestions: [Suggestion] { [] }
    public var components: [MarkdownComponentType] { [] }
    /// By default, the Markdown file `Rules/<id>.md` (or `<id>.rules.md`) shipped in the
    /// extension's bundle: rules are text, edited without touching code. nil when there's none.
    public var defaultRules: String? { RulesFile.load(id: id, bundle: Bundle(for: type(of: self))) }
    public var rules: RuleSet { RuleSet.parse(defaultRules ?? "") }
    public var defaultCommands: [CommandDefinition] { [] }
    public var events: [EventDefinition] { [] }
    public var knowledge: [KnowledgeEntity] { [] }
    public var fetchers: [DataFetcher] { [] }
    public var executors: [ActionExecutor] { [] }
    public var agents: [AgentDefinition] { [] }
    public var activitySeries: [ActivitySeries] { [] }
    public var secretKeys: [SecretKey] { [] }
    public var secrets: SecretStore? { secretKeys.isEmpty ? nil : SecretStore(extensionID: id) }
    public var storagePrefix: String { id }
    public var widgets: [WidgetType] { [] }
    public var datasets: [QueryDataset] { [] }
    public var hookPresets: [HookPresetSpec] { [] }
    public var verbs: [DashQLVerb] { [] }
    public var functions: [AnyDashiiFunction] { [] }
    public var tools: [DashiiTool] { [] }
    public func settingsView() -> AnyView { AnyView(EmptyView()) }
    public func start(host: any ExtensionContext) {}
    public func prepare(host: any ExtensionContext) async throws {}
    public func stop() {}

    public var author: ExtensionAuthor { metadata.author }
    public var summary: String { metadata.summary }
    public var preferences: PreferenceStore { PreferenceStore(prefix: storagePrefix) }
}

/// How features reach a connected account. Features (including declarative and plugin ones)
/// send requests through it without ever seeing the secret.
public struct IntegrationConnection: Sendable {
    /// Requests by `path` are joined onto this URL.
    public let baseURL: URL
    /// Static auth headers (token-based accounts).
    public var headers: [String: String]
    /// Extra host suffixes full-`url` requests may target (".googleapis.com", ".amazonaws.com").
    public var hosts: [String]
    /// Per-request signing for credentials that change (fresh OAuth tokens, AWS SigV4).
    public var sign: (@Sendable (URLRequest) async throws -> URLRequest)?
    /// A session with custom trust (a cluster's own CA, client certificates). Default: shared.
    public var session: URLSession?
    /// A custom transport for endpoints URLSession can't reach (Docker's unix socket).
    public var transport: (@Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))?

    public init(
        baseURL: URL, headers: [String: String] = [:], hosts: [String] = [],
        sign: (@Sendable (URLRequest) async throws -> URLRequest)? = nil, session: URLSession? = nil,
        transport: (@Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))? = nil
    ) {
        self.baseURL = baseURL
        self.headers = headers
        self.hosts = hosts
        self.sign = sign
        self.session = session
        self.transport = transport
    }

    /// Authorizes and sends a request; non-2xx responses (except 304) throw `HTTPError`.
    public func send(_ request: URLRequest, service: String) async throws -> (Data, HTTPURLResponse) {
        try NetworkObserver.observe?(request)
        let authorized = try await authorize(request)
        if let transport {
            let (data, response) = try await transport(authorized)
            try HTTP.check(data, response, service: service)
            return (data, response)
        }
        return try await HTTP.send(authorized, service: service, session: session ?? .shared)
    }

    /// GET a path (with optional query) and parse JSON.
    public func get(_ path: String, service: String) async throws -> JSONValue {
        guard let url = url(path) else { throw ToolError("Bad path \(path)") }
        let (data, _) = try await send(URLRequest(url: url), service: service)
        return data.isEmpty ? .null : try JSONValue.parse(data)
    }

    /// Joins a path ("/repos/x/y") onto the base URL.
    public func url(_ path: String) -> URL? {
        URL(string: baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    /// True if a full URL stays on this account's hosts.
    public func allows(_ url: URL) -> Bool {
        // An escaped host ("evil.test%2F.googleapis.com") ends one way here and may lead elsewhere.
        guard url.scheme == "https", let host = url.host(), !host.contains("%") else { return false }
        // "googleapis.com" allows googleapis.com and its subdomains, never "evilgoogleapis.com".
        return host == baseURL.host() || hosts.contains { allowed in
            let domain = allowed.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
    }

    /// Adds headers and signs: what every request through this connection goes through.
    public func authorize(_ request: URLRequest) async throws -> URLRequest {
        var request = request
        for (name, value) in headers where request.value(forHTTPHeaderField: name) == nil { request.setValue(value, forHTTPHeaderField: name) }
        return try await sign?(request) ?? request
    }
}

/// Layer 1: an account and its connection.
@MainActor
public protocol Integration: DashExtension {
    /// Credentials present and accepted (as far as the integration knows).
    var isConnected: Bool { get }
    /// Status shown in Settings: account name, checking, or the last error.
    var connectionState: ConnectionState { get }
    var connection: IntegrationConnection? { get }
    /// Non-secret config features may read (watched repos, signed-in login, site URL…).
    var exports: JSONValue { get }
}

extension Integration {
    public var layer: ExtensionLayer { .integration }
    public var connectionState: ConnectionState { isConnected ? .connected(nil) : .notConfigured }
    public var exports: JSONValue { .object([:]) }

    /// The usual mapping: an error wins, then "no credentials", then the signed-in account.
    public func state(error: String?, configured: Bool, account: String?) -> ConnectionState {
        if let error { return .failed(error) }
        if !configured { return .notConfigured }
        return account.map { .connected("Signed in as \($0)") } ?? .connected(nil)
    }
}

// MARK: - What the host gives extensions

/// One line of a permission prompt.
public struct PermissionDetail: Hashable, Sendable {
    public let title: String
    public let text: String

    public init(title: String, text: String) {
        self.title = title
        self.text = text
    }
}

/// A permission prompt: what's asked, why, and the button labels.
public struct PermissionPrompt: Sendable, Equatable {
    public var icon: String
    public var title: String
    public var message: String
    public var details: [PermissionDetail]
    public var allowLabel: String
    public var denyLabel: String
    /// What will run with, shown field by field (a tool's input).
    public var input: JSONValue?
    /// When set, the user may answer "Always Allow" and the host remembers it under this key
    /// ("tool:notes_create"); later prompts with the same key are allowed without asking.
    public var remember: String?

    public init(icon: String = "hand.raised", title: String, message: String, details: [PermissionDetail] = [],
                allowLabel: String = "Allow", denyLabel: String = "Don't Allow", input: JSONValue? = nil, remember: String? = nil) {
        self.icon = icon
        self.title = title
        self.message = message
        self.details = details
        self.allowLabel = allowLabel
        self.denyLabel = denyLabel
        self.input = input
        self.remember = remember
    }
}

/// Shows a modal permission prompt and returns whether the user allowed it.
@MainActor
public protocol PermissionAsking: AnyObject {
    func ask(_ prompt: PermissionPrompt) async -> Bool
}

extension PermissionAsking {
    /// The same, with the prompt's parts as arguments.
    public func ask(icon: String = "hand.raised", title: String, message: String, details: [PermissionDetail] = [],
                    allowLabel: String = "Allow", denyLabel: String = "Don't Allow", input: JSONValue? = nil, remember: String? = nil) async -> Bool {
        await ask(PermissionPrompt(icon: icon, title: title, message: message, details: details, allowLabel: allowLabel, denyLabel: denyLabel,
                                   input: input, remember: remember))
    }
}

/// One request to Dashii.
public struct DashiiRequest: Sendable, Equatable {
    public var system: String
    public var prompt: String
    /// A JSON schema the answer must follow (the answer is then JSON text).
    public var outputSchema: JSONValue?
    /// A `DashiiEffort` raw value; nil uses the app's.
    public var effort: String?
    /// A `DashiiModel` raw value; nil uses the app's.
    public var model: String?
    /// Who's asking ("extension.pull-requests/review"), for usage analytics.
    public var source: String?

    public init(system: String, prompt: String, outputSchema: JSONValue? = nil, effort: String? = nil, model: String? = nil, source: String? = nil) {
        self.system = system
        self.prompt = prompt
        self.outputSchema = outputSchema
        self.effort = effort
        self.model = model
        self.source = source
    }
}

/// Dashii, the app's assistant, as the host has it set up. One requirement: new options arrive as
/// `DashiiRequest` fields, never as new requirements.
@MainActor
public protocol DashiiService {
    /// The model the app uses by default (a `DashiiModel` raw value).
    var model: String { get }
    /// Answers one request: the text, or JSON text matching `outputSchema` when given.
    func complete(_ request: DashiiRequest) async throws -> String
}

extension DashiiService {
    /// The same, with the request's parts as arguments.
    public func complete(system: String, prompt: String, outputSchema: JSONValue? = nil, effort: String? = nil,
                         model: String? = nil, source: String? = nil) async throws -> String {
        try await complete(DashiiRequest(system: system, prompt: prompt, outputSchema: outputSchema, effort: effort, model: model, source: source))
    }

    /// Structured output decoded into `T`.
    public func complete<T: Decodable>(_ type: T.Type, system: String, prompt: String, schema: JSONValue, effort: String? = nil) async throws -> T {
        try JSONValue.parse(try await complete(system: system, prompt: prompt, outputSchema: schema, effort: effort)).decode(T.self)
    }
}

/// The host an extension runs in: storage, other extensions, permissions, Dashii and activity.
@MainActor
public protocol ExtensionContext: AnyObject, Sendable {
    /// The shared SwiftData store (models from every extension).
    var context: ModelContext { get }
    var extensions: [any DashExtension] { get }
    var permissions: any PermissionAsking { get }
    var dashii: any DashiiService { get }
    /// Report what happens; Dashii sees it before its next turn.
    var activity: ActivityLog { get }

    func isEnabled(_ item: any DashExtension) -> Bool
    /// Sends a prompt to the chat panel and shows it.
    func askDashii(_ prompt: String)
    /// Opens Settings/Extensions on an extension.
    func openManager(_ extensionID: String?)
    /// Adds a widget of `kind` to the dashboard.
    func addWidget(kind: String) throws
    /// The user's AI choices (model, effort, templates) for a widget or an extension's tasks.
    func aiSettings(_ scope: AIScope, tasks: [AITask]) -> AISettings
    /// Saves the user's choice for one task (nil resets it to the task's defaults), so an
    /// extension's own settings page can offer the model and effort pickers too.
    func setAIChoice(_ choice: AITaskChoice?, task: String, scope: AIScope)
    /// Writes a Markdown note into the user's notes (e.g. a meeting's notes) and returns its
    /// address: `dash://note/<id>/<Title>.md` once notes are in Dash's database (opening it
    /// shows the note in Dash; its last path component is still the note's file name), a
    /// `file://` URL while they're still files in a folder. `folder` is a folder in the notes,
    /// created if needed.
    func createNote(title: String, markdown: String, folder: String?) throws -> URL
    /// Runs an agent now ("<extension id>.<agent id>") and returns its report.
    func runAgent(_ id: String, reason: String) async throws -> AgentReport
    /// An agent's latest reports, newest first: what widgets show.
    func agentReports(_ id: String, limit: Int) -> [AgentReport]
    /// The mirror of online data that integrations sync and features read.
    var synced: any SyncedStore { get }
    /// Markdown drawn the way Dash draws notes: headings, lists, task lists, tables, code,
    /// callouts (`> [!NOTE]`) and Mermaid diagrams, read-only. GitHub's HTML comments are left
    /// out. Hosts before DashKit 2.2 draw inline Markdown only.
    func markdown(_ text: String) -> AnyView
    /// The actions queue (DashKit 2.5): features, Dashii, agents and Flows queue what they want
    /// changed, the owning integration's executor runs it, and remote writes anyone but the
    /// user asks for wait for the user's approval. Use `perform` and `propose`.
    var actionQueue: ActionQueue { get }
    /// One of the databases `owner` declares, to read and write (DashKit 2.8). An extension asks
    /// for its own; for another's, use `reading`. Throws when it couldn't be opened: its file is
    /// kept, and Settings shows why.
    func database(_ name: String, of owner: any DashExtension) throws -> ExtensionDatabase
    /// Another extension's database, read-only: nil when there's none, it isn't shared, or it's at
    /// a version outside `versions`; read through the extension's tools then. `models` are the
    /// reader's own copies of its SwiftData models, compiled from the owner's schema file.
    func reading(_ extensionID: String, _ name: String, models: [any PersistentModel.Type], versions: ClosedRange<Int>) -> ExtensionDatabase?
}

extension ExtensionContext {
    /// Default for hosts before DashKit 2.8 (and test fakes).
    public func database(_ name: String, of owner: any DashExtension) throws -> ExtensionDatabase {
        throw ToolError("This host has no databases for extensions.")
    }
    public func reading(_ extensionID: String, _ name: String, models: [any PersistentModel.Type], versions: ClosedRange<Int>) -> ExtensionDatabase? { nil }

    /// The first (usually only) database `owner` declares.
    public func database(of owner: any DashExtension) throws -> ExtensionDatabase {
        guard let spec = owner.databases.first else { throw ToolError("\(owner.name) declares no database.") }
        return try database(spec.name, of: owner)
    }

    /// Another extension's SQL database, read-only.
    public func reading(_ extensionID: String, _ name: String = "main", versions: ClosedRange<Int>) -> ExtensionDatabase? {
        reading(extensionID, name, models: [], versions: versions)
    }

    /// Default for hosts without a notes vault (test fakes).
    public func createNote(title: String, markdown: String, folder: String?) throws -> URL {
        throw ToolError("This host has no notes vault.")
    }

    /// Default for hosts without saved choices (test fakes): every task's defaults.
    public func aiSettings(_ scope: AIScope, tasks: [AITask]) -> AISettings { AISettings(tasks: tasks, scope: scope) }

    /// Default for hosts that don't run agents (test fakes).
    public func runAgent(_ id: String, reason: String) async throws -> AgentReport {
        throw ToolError("This host doesn't run agents.")
    }

    public func agentReports(_ id: String, limit: Int) -> [AgentReport] { [] }

    /// Default for hosts without a persisted mirror (test fakes): one in memory per process.
    public var synced: any SyncedStore { DefaultSynced.store }

    public func markdown(_ text: String) -> AnyView {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return AnyView(Text((try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)).textSelection(.enabled))
    }

    /// Default for hosts without their own queue (test fakes): one in memory per host.
    public var actionQueue: ActionQueue { DefaultActionQueues.queue(for: self) }

    /// Default for hosts without saved choices (test fakes): ignored.
    public func setAIChoice(_ choice: AITaskChoice?, task: String, scope: AIScope) {}

    public func ext<T: DashExtension>(_ type: T.Type) -> T? {
        extensions.lazy.compactMap { $0 as? T }.first
    }

    /// An integration that's turned on. One the user turned off isn't given to anyone (DashKit
    /// 2.9): its account is out of use until it's back on. To name it or show its state, look it
    /// up in `extensions`.
    public func integration(_ id: String) -> (any Integration)? {
        extensions.lazy.compactMap { $0 as? any Integration }.first { $0.id == id && $0.layer == .integration && self.isEnabled($0) }
    }

    /// The same by type.
    public func integration<T: Integration>(_ type: T.Type) -> T? {
        extensions.lazy.compactMap { $0 as? T }.first { self.isEnabled($0) }
    }

    /// Shorthand for `activity.emit` with this extension as the source.
    @discardableResult
    public func emit(_ kind: String, from item: any DashExtension, title: String, detail: String? = nil, link: String? = nil,
                     importance: ActivityEvent.Importance = .info) -> ActivityEvent {
        activity.emit(kind, source: item.id, title: title, detail: detail, link: link, importance: importance)
    }
}

/// Rules shipped as Markdown in an extension's bundle.
public enum RulesFile {
    /// `Rules/<id>.md`, else `<id>.rules.md`, from `bundle`'s resources; nil when missing or empty.
    public static func load(id: String, bundle: Bundle) -> String? {
        let url = bundle.url(forResource: id, withExtension: "md", subdirectory: "Rules")
            ?? bundle.url(forResource: "\(id).rules", withExtension: "md")
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
