import AppKit
import DashKit
import Foundation
import SwiftData

/// Runs the user's hooks: on activity events, on a schedule, when Dash starts, and around
/// Claude's tool calls. Every run is logged (Settings › Automation › Hooks) and shows up in the
/// activity Claude reads.
@MainActor
final class HookEngine {
    static let shared = HookEngine()

    private weak var host: ExtensionHost?
    private var timer: Timer?
    private var started = false

    enum ToolDecision: Equatable {
        case allow
        case deny(String)
    }

    func start(host: ExtensionHost) {
        self.host = host
        guard !started else { return }
        started = true
        host.activity.onEmit { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        // Schedules are checked every 30 seconds.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkSchedules()
                self?.checkWatchers()
            }
        }
        for hook in hooks() where hook.enabled {
            if case .launch = hook.trigger { Task { await run(hook, values: Self.baseValues()) } }
        }
        // Database events: integrations post this after storing what they fetched (Ingestor).
        NotificationCenter.default.addObserver(forName: Self.storedNotification, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            let kind = info["kind"] as? String ?? ""
            let scope = info["scope"] as? String ?? ""
            MainActor.assumeIsolated { self?.dataStored(kind: kind, scope: scope) }
        }
        checkSchedules()
    }

    /// Ingestor's `IngestNotification.name`: Dash doesn't link Ingestor, plugins do.
    static let storedNotification = Notification.Name("DashIngestorStored")

    func hooks() -> [AutomationHook] {
        (try? host?.context.fetch(FetchDescriptor<AutomationHook>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
    }

    // MARK: Triggers

    private func handle(_ event: ActivityEvent) {
        // Hooks' own runs don't trigger hooks (no loops).
        guard event.source != "hooks", event.source != "automation" else { return }
        for hook in hooks() where hook.enabled {
            guard case .event(let kind, let source, let contains, let criticalOnly) = hook.trigger,
                  Self.matches(event, kind: kind, source: source, contains: contains, criticalOnly: criticalOnly) else { continue }
            Task { await run(hook, values: Self.values(for: event)) }
        }
    }

    static func matches(_ event: ActivityEvent, kind: String, source: String?, contains: String?, criticalOnly: Bool) -> Bool {
        let kindMatches = kind == "*" || kind == event.kind || (kind.hasSuffix("*") && event.kind.hasPrefix(String(kind.dropLast())))
        guard kindMatches else { return false }
        if let source, !source.isEmpty, source != event.source { return false }
        if criticalOnly, event.importance != .critical { return false }
        if let contains, !contains.isEmpty {
            let text = event.title + " " + (event.detail ?? "")
            if !text.localizedCaseInsensitiveContains(contains) { return false }
        }
        return true
    }

    private func checkSchedules(now: Date = .now) {
        for hook in hooks() where hook.enabled {
            guard case .schedule(let time, let weekdays) = hook.trigger, Self.isDue(time: time, weekdays: weekdays, lastRun: hook.lastRun, now: now) else { continue }
            hook.lastRun = now  // claimed before running, so a slow run isn't started twice
            Task { await run(hook, values: Self.baseValues(now: now)) }
        }
    }

    // MARK: Watchers

    /// Runs the watchers that are due: each query, by Dash, no Claude; fires on rows not seen before.
    private func checkWatchers(now: Date = .now) {
        guard let host else { return }
        for hook in hooks() where hook.enabled {
            guard case .query(let query, let minutes, let key) = hook.trigger,
                  now.timeIntervalSince(lastChecked[hook.id] ?? .distantPast) >= Double(max(minutes, 1) * 60) - 5 else { continue }
            lastChecked[hook.id] = now
            Task {
                guard let rows = try? await DashQL.engine(host: host).run(DashQL.resolveSelections(query, host: host).text).rows else { return }
                let fresh = Self.newRows(rows, key: key, hookID: hook.id)
                guard !fresh.isEmpty else { return }
                await run(hook, values: Self.watcherValues(fresh))
            }
        }
    }

    @ObservationIgnored private var lastChecked: [UUID: Date] = [:]

    /// Runs the hooks waiting for `kind` to be stored: on every store, or on the new and changed
    /// rows of their query.
    func dataStored(kind: String, scope: String) {
        guard let host else { return }
        for hook in hooks() where hook.enabled {
            guard case .dataChanged(let wanted, let query, let key) = hook.trigger, Self.kindMatches(wanted, kind) else { continue }
            var values = Self.baseValues()
            values["kind"] = kind
            values["scope"] = scope
            guard let query, !query.isEmpty else {
                Task { await run(hook, values: values) }
                continue
            }
            Task {
                guard let rows = try? await DashQL.engine(host: host).run(DashQL.resolveSelections(query, host: host).text).rows else { return }
                // Whole rows unless a key is given: a changed row is new to the hook (an update).
                let fresh = Self.newRows(rows, key: key, hookID: hook.id)
                guard !fresh.isEmpty else { return }
                await run(hook, values: Self.watcherValues(fresh).merging(values) { current, _ in current })
            }
        }
    }

    static func kindMatches(_ wanted: String, _ kind: String) -> Bool {
        wanted == "*" || wanted == kind || (wanted.hasSuffix("*") && kind.hasPrefix(String(wanted.dropLast())))
    }

    /// The rows not seen on the previous check (none on the first: that check sets the baseline).
    /// What was seen is kept per hook, so a restart doesn't fire on everything again.
    static func newRows(_ rows: [JSONValue], key: String?, hookID: UUID, defaults: UserDefaults = DashDefaults.shared) -> [JSONValue] {
        let storeKey = "hooks.seen.\(hookID.uuidString)"
        let identity: (JSONValue) -> String = { row in key.flatMap { row.value(at: $0).map { $0.jsonString() } } ?? row.jsonString() }
        let current = rows.map(identity)
        defer { defaults.set(Array(current.suffix(2000)), forKey: storeKey) }
        guard let seen = defaults.stringArray(forKey: storeKey).map(Set.init) else { return [] }
        return zip(rows, current).filter { !seen.contains($0.1) }.map(\.0)
    }

    static func watcherValues(_ rows: [JSONValue], now: Date = .now) -> [String: String] {
        var values = baseValues(now: now)
        values["count"] = String(rows.count)
        values["rows"] = rows.prefix(20).map { row in
            guard case .object(let fields) = row else { return row.jsonString() }
            return fields.sorted { $0.key < $1.key }.prefix(6).map { "\($0.key): \($0.value.jsonString())" }.joined(separator: ", ")
        }.joined(separator: "\n")
        if case .object(let fields)? = rows.first {
            for (name, value) in fields { values["first.\(name)"] = value.string ?? value.jsonString() }
        }
        return values
    }

    /// Due when today is one of the weekdays, the time has passed, and it hasn't run since.
    static func isDue(time: String, weekdays: [Int], lastRun: Date?, now: Date) -> Bool {
        let calendar = Calendar.current
        let parts = time.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, weekdays.contains(calendar.component(.weekday, from: now)),
              let due = calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: now), now >= due else { return false }
        return (lastRun ?? .distantPast) < due
    }

    /// Before Claude runs a tool: the first matching hook can make it ask first or refuse.
    func beforeTool(_ name: String, input: JSONValue) async -> ToolDecision {
        guard let host else { return .allow }
        for hook in hooks() where hook.enabled {
            guard case .beforeTool(let tool) = hook.trigger, tool == name || tool == "*" else { continue }
            let values = Self.toolValues(name, input: input, result: nil)
            switch hook.action {
            case .block(let message):
                record(hook, succeeded: true, output: "Blocked \(name)")
                return .deny(HookTemplate.fill(message, values))
            case .requireApproval(let message):
                let allowed = await host.permissions.ask(
                    icon: "bolt.shield", title: "Hook “\(hook.name)”: allow \(name)?", message: HookTemplate.fill(message, values),
                    allowLabel: "Allow", denyLabel: "Refuse", input: input)
                record(hook, succeeded: true, output: allowed ? "Allowed \(name)" : "Refused \(name)")
                if !allowed { return .deny("The user's hook “\(hook.name)” refused this.") }
            default:
                await run(hook, values: values)
            }
        }
        return .allow
    }

    /// After Claude ran a tool.
    func afterTool(_ name: String, input: JSONValue, result: String) {
        for hook in hooks() where hook.enabled {
            guard case .afterTool(let tool) = hook.trigger, tool == name || tool == "*" else { continue }
            Task { await run(hook, values: Self.toolValues(name, input: input, result: result)) }
        }
    }

    // MARK: Running

    /// Runs a hook's action; `values` fill its `{{placeholders}}`.
    @discardableResult
    func run(_ hook: AutomationHook, values: [String: String]) async -> (succeeded: Bool, output: String) {
        guard let host else { return (false, "Dash isn't ready.") }
        let fill = { (text: String) in HookTemplate.fill(text, values) }
        do {
            let output: String
            switch hook.action {
            case .prompt(let prompt, let noteTitle, let notify):
                output = try await ask(fill(prompt), hook: hook, noteTitle: noteTitle.map(fill), notify: notify)
            case .command(let name, let arguments, let noteTitle, let notify):
                guard let prompt = AutomationStore.shared.expand("/\(name) \(fill(arguments))") else {
                    throw ToolError("There's no /\(name) command.")
                }
                output = try await ask(prompt, hook: hook, noteTitle: noteTitle.map(fill), notify: notify)
            case .note(let title, let folder, let body):
                let url = try host.createNote(title: fill(title), markdown: fill(body), folder: folder.map(fill))
                output = "Created \(url.lastPathComponent)"
            case .notify(let title, let body):
                Notifier.shared.notifyNow(title: fill(title), body: fill(body))
                output = "Notified: \(fill(title))"
            case .tool(let name, let input):
                guard let tool = host.availableTools.first(where: { $0.name == name }) else { throw ToolError("No available tool \(name).") }
                let json = try Self.parseInput(input, values)
                if tool.requiresApproval {
                    let allowed = await host.permissions.ask(icon: "bolt", title: "Hook “\(hook.name)” wants to run \(name)",
                                                             message: tool.description, input: json,
                                                             remember: PermissionCenter.rememberKey("hook.\(hook.name)", tool: tool))
                    guard allowed else { throw ToolError("You refused it.") }
                }
                output = try await tool.run(json).jsonString()
            case .shell(let command):
                output = try await shell(fill(command), hook: hook)
            case .queue(let action, let input):
                let json = try Self.parseInput(input, values)
                let requester: ActionRequester = hook.sharedBy.map { .rule("\($0), \(hook.name)") } ?? .flow(hook.name)
                let record = try await host.propose(action, json, by: requester, cause: "\(requester.label), woken by \(hook.trigger.summary.lowercased())")
                if record.status == .failed { throw ToolError(record.error ?? "\(record.summary) failed.") }
                output = "\(record.status.label): \(record.summary)"
            case .agent(let id, let context):
                guard !id.isEmpty, AgentHub.shared.entry(id) != nil else { throw ToolError("Pick the agent this hook wakes.") }
                let report = try await AgentHub.shared.run(id, reason: "Woken by “\(hook.name)”: \(fill(context))")
                output = "\(report.status.rawValue): \(report.summary)"
            case .requireApproval, .block:
                output = "Only applies before a tool runs."
            }
            record(hook, succeeded: true, output: output)
            return (true, output)
        } catch {
            record(hook, succeeded: false, output: error.localizedDescription)
            return (false, error.localizedDescription)
        }
    }

    /// A tool's or action's JSON input with its placeholders filled. Each value is escaped for a
    /// JSON string, so a title with quotes or a multi-line list stays one value and can't add keys.
    static func parseInput(_ template: String, _ values: [String: String]) throws -> JSONValue {
        let filled = HookTemplate.fill(template, values.mapValues(jsonEscaped))
        return try JSONValue.parse(filled.isEmpty ? "{}" : filled)
    }

    /// The text as it goes between a JSON string's quotes.
    static func jsonEscaped(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(text) else { return "" }
        return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
    }

    private func ask(_ prompt: String, hook: AutomationHook, noteTitle: String?, notify: Bool) async throws -> String {
        guard let host else { throw ToolError("Dash isn't ready.") }
        let system = "You're running the user's automation “\(hook.name)” in Dash. Answer directly in Markdown, no preamble."
            + (AutomationStore.shared.instructions(for: []).map { "\n\n" + $0 } ?? "")
        let answer = try await host.dashii.complete(system: system, prompt: prompt, outputSchema: nil, effort: nil, model: nil,
                                                    source: "hook.\(hook.name)")
        if let noteTitle, !noteTitle.trimmed.isEmpty {
            _ = try host.createNote(title: noteTitle, markdown: answer, folder: "Automations")
        }
        if notify { Notifier.shared.notifyNow(title: hook.name, body: String(answer.prefix(240))) }
        return answer
    }

    /// Asks every time, showing the exact command, then runs it with a 60-second limit.
    private func shell(_ command: String, hook: AutomationHook) async throws -> String {
        guard let host else { throw ToolError("Dash isn't ready.") }
        let allowed = await host.permissions.ask(
            icon: "terminal", title: "Hook “\(hook.name)” wants to run a command",
            message: "It runs in your shell with your permissions.", details: [.init(title: "Command", text: command)],
            allowLabel: "Run", denyLabel: "Don't Run")
        guard allowed else { throw ToolError("You refused the command.") }
        return try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", command]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let deadline = Date().addingTimeInterval(60)
            while process.isRunning, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
            if process.isRunning { process.terminate() }
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard process.terminationStatus == 0 else { throw ToolError("Exited \(process.terminationStatus): \(output.suffix(500))") }
            return output
        }.value
    }

    private func record(_ hook: AutomationHook, succeeded: Bool, output: String) {
        guard let host else { return }
        hook.lastRun = .now
        hook.lastStatus = succeeded ? "ok" : output
        host.context.insert(HookRun(hook: hook, succeeded: succeeded, output: output))
        try? host.context.save()
        host.activity.emit("hook.ran", source: "hooks", title: "Hook “\(hook.name)” \(succeeded ? "ran" : "failed")",
                           detail: String(output.prefix(200)), importance: succeeded ? .info : .notable)
    }

    // MARK: Values

    static func baseValues(now: Date = .now) -> [String: String] {
        ["date": now.formatted(.iso8601.year().month().day()), "time": now.formatted(date: .omitted, time: .shortened),
         "weekday": now.formatted(.dateTime.weekday(.wide))]
    }

    static func values(for event: ActivityEvent) -> [String: String] {
        baseValues().merging([
            "event.kind": event.kind, "event.source": event.source, "event.title": event.title,
            "event.detail": event.detail ?? "", "event.link": event.link ?? "", "event.importance": event.importance.rawValue,
        ]) { _, new in new }
    }

    static func toolValues(_ name: String, input: JSONValue, result: String?) -> [String: String] {
        baseValues().merging(["tool.name": name, "tool.input": input.jsonString(), "tool.result": result ?? ""]) { _, new in new }
    }

    /// Placeholders a trigger offers, for the editor.
    static func placeholders(for trigger: HookTrigger) -> [String] {
        var names = ["date", "time", "weekday"]
        switch trigger {
        case .event: names += ["event.title", "event.detail", "event.kind", "event.source", "event.link", "event.importance"]
        case .beforeTool: names += ["tool.name", "tool.input"]
        case .afterTool: names += ["tool.name", "tool.input", "tool.result"]
        case .query: names += ["count", "rows", "first.<field>"]
        case .dataChanged(_, let query, _): names += ["kind", "scope"] + (query == nil ? [] : ["count", "rows", "first.<field>"])
        default: break
        }
        return names
    }
}
