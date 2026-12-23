import ClaudeCodeKit
import DashKit
import Foundation
import Observation

/// Is Dashii working? Every chat turn, agent run and background request records whether Dash's
/// tools reached it and whether it finished; with the engine's version, the login and Dash's recent crashes, that
/// makes one status the chat header and Settings show. `test` checks the whole path on demand.
@MainActor
@Observable
final class DashiiHealth {
    static let shared = DashiiHealth()

    struct Run: Codable, Identifiable, Equatable {
        var id = UUID()
        let at: Date
        /// "chat", "agent.<id>", "health check", "extension.<id>/<task>"
        let source: String
        /// Whether Dash's tools (the in-process MCP server) connected; nil when not reported.
        let toolsConnected: Bool?
        let ok: Bool
        let error: String?
        let seconds: Double
        /// It failed and the Mac slept meanwhile: that says nothing about Dashii.
        var interrupted: Bool?

        var wasInterrupted: Bool { interrupted ?? (!ok && error?.contains("went to sleep") == true) }

        /// "Chat", "Agent sre.oncall", "Knowledge: understand".
        var name: String {
            let parts = source.split(separator: ".", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0] == "agent" { return "Agent " + parts[1] }
            let text = parts.count == 2 && parts[0] == "extension" ? parts[1].replacing("/", with: ": ") : source
            return text.prefix(1).uppercased() + text.dropFirst()
        }

        /// "5 minutes ago"; from the day before, the date, so an old run doesn't look current.
        var when: String {
            Date.now.timeIntervalSince(at) < 86_400 ? at.formatted(.relative(presentation: .named))
                : "on " + at.formatted(.dateTime.day().month(.wide).hour().minute())
        }
    }

    enum Level: Equatable { case healthy, degraded, down, unknown }

    struct Status: Equatable {
        let level: Level
        let title: String
        let detail: String
    }

    private(set) var runs: [Run]
    private(set) var crashes: [CrashReport] = []
    private(set) var isTesting = false

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = DashDefaults.shared) {
        self.defaults = defaults
        runs = defaults.data(forKey: "health.runs").flatMap { try? JSONDecoder().decode([Run].self, from: $0) } ?? []
    }

    /// Records one run (newest first, the last 40 kept). `background`: one of many small requests
    /// extensions make, which replaces the last good one of its source, or they'd fill the list.
    /// `slept`: the Mac slept while it ran (`SleepMeter`).
    func record(source: String, toolsConnected: Bool?, ok: Bool, error: String?, started: Date, slept: Bool,
                background: Bool = false) {
        let failed = !ok || toolsConnected == false
        let run = Run(at: .now, source: source, toolsConnected: toolsConnected, ok: ok,
                      error: error.map { String($0.prefix(300)) }, seconds: Date.now.timeIntervalSince(started),
                      interrupted: failed && slept ? true : nil)
        if background, ok { runs.removeAll { $0.source == source && $0.ok } }
        runs.insert(run, at: 0)
        runs = Array(runs.prefix(40))
        defaults.set(try? JSONEncoder().encode(runs), forKey: "health.runs")
        if failed {
            DashLog.error("Dashii run \(run.wasInterrupted ? "interrupted by sleep" : "failed") (\(source)): \(error ?? "tools didn't connect")", category: "health")
        }
    }

    /// Dash's crashes of the last week.
    func refreshCrashes() {
        crashes = CrashReports.all(limit: 10).filter { $0.date > Date.now.addingTimeInterval(-7 * 86_400) }
    }

    /// The status from the engine, the login, the latest runs and recent crashes, worst first.
    func status(engine: String?, loggedIn: Bool?, engineError: String?) -> Status {
        if engine == nil, let engineError {
            return Status(level: .down, title: "Dashii's engine isn't working", detail: engineError)
        }
        if loggedIn == false {
            return Status(level: .down, title: "Not logged in", detail: "Run `claude /login` in a terminal, then Refresh.")
        }
        // What sleep cut short is listed, but isn't Dashii failing.
        let runs = runs.filter { !$0.wasInterrupted }
        // Background requests don't use Dash's tools: only the last run that did can tell.
        if let last = runs.first(where: { $0.toolsConnected != nil }), last.toolsConnected == false {
            return Status(level: .degraded, title: "Dashii's tools didn't connect", detail: "\(last.name), \(last.when). Test Dashii to check again.")
        }
        if runs.count >= 2, runs.prefix(2).allSatisfy({ !$0.ok }) {
            return Status(level: .down, title: "Dashii is failing", detail: Self.failure(runs[0]))
        }
        if let last = runs.first, !last.ok {
            return Status(level: .degraded, title: "The last run failed", detail: Self.failure(last))
        }
        if let crash = crashes.first, crash.date > Date.now.addingTimeInterval(-86_400) {
            return Status(level: .degraded, title: "Dash crashed \(crash.date.formatted(.relative(presentation: .named)))",
                          detail: crash.reason.isEmpty ? crash.exception : crash.reason)
        }
        guard let last = runs.first else {
            return Status(level: .unknown, title: "Not checked yet", detail: "Ask Dashii something, or Test Dashii.")
        }
        return Status(level: .healthy, title: "Dashii is working",
                      detail: "Last answer \(last.when), in \(String(format: "%.1f", last.seconds)) s (\(last.name)).")
    }

    private static func failure(_ run: Run) -> String { "\(run.name), \(run.when): \(run.error ?? "no answer.")" }

    /// One tiny run on the fast model: Dash's tools must connect and a `ping` tool must be called.
    /// Costs a little Dashii usage, so only on request.
    func test(settings: AppSettings) async {
        guard !isTesting else { return }
        isTesting = true
        defer { isTesting = false }
        let started = Date.now, sleep = SleepMeter()
        final class Ping: @unchecked Sendable { var called = false }
        let ping = Ping()
        var options = ClaudeCodeDefaults.options(settings: settings, system: "You are Dash's health check. Do exactly what you're asked.")
        options.model = DashiiModel.fast.rawValue
        options.effort = nil
        options.maxTurns = 3
        options.allowedTools = ["mcp__dash"]
        options.mcpServers = [DashMCPServer(tools: [["name": "ping", "description": "Answers pong.", "inputSchema": ["type": "object", "properties": [:]]]]) { _, _ in
            ping.called = true
            return MCPToolResult("pong")
        }]
        var connected: Bool?
        do {
            for try await message in query("Call the ping tool once, then answer with the single word OK.", options: options) {
                if case .system(let system) = message, system.subtype == "init" { connected = system.mcpServers["dash"].map { $0 == "connected" } }
                guard case .result(let result) = message else { continue }
                let ok = !result.isError && ping.called
                record(source: "health check", toolsConnected: connected, ok: ok,
                       error: ok ? nil : (result.isError ? (result.result ?? result.subtype) : "The ping tool wasn't called."), started: started, slept: sleep.slept)
                return
            }
            record(source: "health check", toolsConnected: connected, ok: false, error: "No answer.", started: started, slept: sleep.slept)
        } catch {
            record(source: "health check", toolsConnected: connected, ok: false, error: error.localizedDescription, started: started, slept: sleep.slept)
        }
    }
}

/// Whether the Mac slept since it was made, short maintenance wakes at night included: the
/// difference between a clock that runs during sleep and one that stops.
struct SleepMeter: Sendable {
    private let before = Self.asleepSinceBoot

    /// Two seconds: the clocks are read one after the other.
    var slept: Bool { Self.asleepSinceBoot - before > 2 }

    /// Seconds.
    static var asleepSinceBoot: Double {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let awake = mach_absolute_time(), all = mach_continuous_time()
        return Double(all - awake) * Double(base.numer) / Double(base.denom) / 1_000_000_000
    }
}
