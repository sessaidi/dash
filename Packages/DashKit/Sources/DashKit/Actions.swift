import Foundation
import Observation

// MARK: - What an action is

/// What running an action changes: a remote system (as the user), or only Dash.
public enum ActionEffect: String, Codable, Sendable {
    case remoteWrite, local
}

/// How much an action can hurt if it was a mistake: shown next to it, never used to skip approval.
public enum ActionRisk: String, Codable, Sendable, CaseIterable {
    case low, medium, high
}

/// Who asked for an action. Only `.user` runs a remote write without approval: everyone else
/// proposes it, and the user's Approve click runs it.
public enum ActionRequester: Codable, Hashable, Sendable {
    /// The user's own click in Dash (a board move, a sheet button, Approve, Undo).
    case user
    /// A plugin acting on its own (a background job), by extension id.
    case plugin(String)
    case dashii
    /// A background agent, by name.
    case agent(String)
    /// A hook that queues actions ("When a PR merges, move its ticket to Done"), by name.
    case flow(String)
    /// A rule someone shared (a hook installed from a preset), by name.
    case rule(String)

    public var isUser: Bool { self == .user }

    /// "You", "Agent: dev", "Flow: Ship ticket"…
    public var label: String {
        switch self {
        case .user: "You"
        case .plugin(let id): "Plugin: \(id)"
        case .dashii: "Dashii"
        case .agent(let name): "Agent: \(name)"
        case .flow(let name): "Flow: \(name)"
        case .rule(let name): "Shared rule: \(name)"
        }
    }
}

/// The action that reverses one that ran, worked out from its input and the state before it.
public struct ActionUndo: Codable, Hashable, Sendable {
    public var action: String
    public var input: JSONValue

    public init(action: String, input: JSONValue) {
        self.action = action
        self.input = input
    }
}

/// One thing an integration can change for the user, run only through the actions queue.
///
/// Features and Dashii never write to a service themselves: they queue an action, and the
/// integration that owns the account runs it. Remote writes that anyone but the user asks for
/// wait for the user's approval; the queue keeps each one's cause, attempts and result.
@MainActor
public struct ActionExecutor {
    /// "<integration>.<object>.<verb>", e.g. "atlassian.issue.transition".
    public let id: String
    /// "Move to a status".
    public let title: String
    /// What it does, for Dashii and the catalog.
    public let summary: String
    public let inputSchema: JSONValue
    public let effect: ActionEffect
    public let risk: ActionRisk
    /// Running it twice has the same effect as once (a transition to a status, a label). Writes
    /// that aren't (a comment, a worklog) are never retried after an error that may mean the
    /// first try landed.
    public let idempotent: Bool
    /// What it acts on, short: "WEB-475".
    public let target: @MainActor (JSONValue) -> String
    /// One sentence for the approval card: "Move WEB-475 to Done".
    public let describe: @MainActor (JSONValue) -> String
    /// Reads the state the action changes, before it runs, so it can be undone.
    public let snapshot: (@MainActor (JSONValue) async throws -> JSONValue)?
    /// The action that reverses this one, from its input, the snapshot and what the run
    /// returned (a new comment's id); nil when it can't.
    public let undo: (@MainActor (_ input: JSONValue, _ before: JSONValue, _ result: JSONValue) -> ActionUndo?)?
    /// Runs it and returns what changed (an id, a URL…).
    public let run: @MainActor (JSONValue) async throws -> JSONValue
    /// Settles the input when the action is asked for (DashKit 2.9): see `resolving(_:)`.
    public private(set) var resolve: (@MainActor (JSONValue) throws -> JSONValue)?

    public init(id: String, title: String, summary: String, properties: [String: JSONValue] = [:], required: [String] = [],
                effect: ActionEffect = .remoteWrite, risk: ActionRisk = .low, idempotent: Bool = false,
                target: @escaping @MainActor (JSONValue) -> String = { _ in "" },
                describe: (@MainActor (JSONValue) -> String)? = nil,
                snapshot: (@MainActor (JSONValue) async throws -> JSONValue)? = nil,
                undo: (@MainActor (_ input: JSONValue, _ before: JSONValue, _ result: JSONValue) -> ActionUndo?)? = nil,
                run: @escaping @MainActor (JSONValue) async throws -> JSONValue) {
        self.id = id
        self.title = title
        self.summary = summary
        inputSchema = ["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) })]
        self.effect = effect
        self.risk = risk
        self.idempotent = idempotent
        self.target = target
        self.describe = describe ?? { input in "\(title) \(target(input))".trimmingCharacters(in: .whitespaces) }
        self.snapshot = snapshot
        self.undo = undo
        self.run = run
    }

    /// The integration that runs it: the id's first part ("atlassian").
    public var integration: String { String(id.split(separator: ".").first ?? "") }

    /// The same action, with its input settled once, when it's asked for: before the approval card
    /// is drawn, anything is stored or anything runs (DashKit 2.9).
    ///
    /// Use it to write down what would otherwise be looked up later (the cluster, account or
    /// folder in use now), so that what runs is what the card showed even if the user switches in
    /// between, and Undo goes back to the same place. Use it to check and normalize the input too:
    /// when it throws, nothing is queued. It can't call the service: nobody has approved anything yet.
    public func resolving(_ resolve: @escaping @MainActor (JSONValue) throws -> JSONValue) -> ActionExecutor {
        var copy = self
        copy.resolve = resolve
        return copy
    }
}

// MARK: - The queue's records

public enum ActionStatus: String, Codable, Sendable, CaseIterable {
    case awaitingApproval, queued, running, done, failed, rejected, cancelled

    /// Still waiting or running: not finished.
    public var isOpen: Bool { [.awaitingApproval, .queued, .running].contains(self) }

    /// "Awaiting approval", "Done"…
    public var label: String {
        switch self {
        case .awaitingApproval: "Awaiting approval"
        case .queued: "Queued"
        case .running: "Running"
        case .done: "Done"
        case .failed: "Failed"
        case .rejected: "Rejected"
        case .cancelled: "Cancelled"
        }
    }
}

/// Asking the queue to run an action.
public struct ActionRequest: Sendable {
    public var action: String
    public var input: JSONValue
    public var requester: ActionRequester
    /// Why it was asked for: "Flow Ship ticket, woken by github.pulls row update (merged)".
    public var cause: String?
    /// Overrides the executor's sentence (a proposed comment's text, a Flow's reason).
    public var summary: String?

    public init(action: String, input: JSONValue = [:], requester: ActionRequester, cause: String? = nil, summary: String? = nil) {
        self.action = action
        self.input = input
        self.requester = requester
        self.cause = cause
        self.summary = summary
    }
}

/// One queued action, from request to result.
public struct ActionRecord: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var action: String
    public var input: JSONValue
    public var target: String
    public var summary: String
    public var requester: ActionRequester
    public var cause: String?
    public var effect: ActionEffect
    public var risk: ActionRisk
    public var status: ActionStatus
    public var attempts: Int
    public var maxAttempts: Int
    public var createdAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var error: String?
    public var result: JSONValue?
    /// The state before it ran (the executor's snapshot), kept for undo.
    public var before: JSONValue?
    /// How to reverse it, once it's done.
    public var undo: ActionUndo?
    /// The record that undid this one.
    public var undoneBy: UUID?
    /// The record this one undoes, so a reversal that failed and is retried still marks it undone.
    public var undoes: UUID?
    /// Its input was settled when it was asked for (`ActionExecutor.resolving`). Records from
    /// before DashKit 2.9, or from a plugin that didn't settle its actions yet, don't say so.
    public internal(set) var settled: Bool?

    public init(id: UUID = UUID(), action: String, input: JSONValue, target: String, summary: String, requester: ActionRequester,
                cause: String?, effect: ActionEffect, risk: ActionRisk, status: ActionStatus, maxAttempts: Int, createdAt: Date = .now) {
        self.id = id
        self.action = action
        self.input = input
        self.target = target
        self.summary = summary
        self.requester = requester
        self.cause = cause
        self.effect = effect
        self.risk = risk
        self.status = status
        attempts = 0
        self.maxAttempts = maxAttempts
        self.createdAt = createdAt
    }

    /// How long its last run took.
    public var duration: TimeInterval? {
        guard let startedAt, let finishedAt else { return nil }
        return finishedAt.timeIntervalSince(startedAt)
    }

    public var canUndo: Bool { status == .done && undo != nil && undoneBy == nil }

    /// For Dashii: the record without the snapshot.
    public var json: JSONValue {
        var fields: [String: JSONValue] = [
            "id": .string(id.uuidString), "action": .string(action), "input": input, "target": .string(target),
            "summary": .string(summary), "requested_by": .string(requester.label), "status": .string(status.rawValue),
            "attempts": .number(Double(attempts)), "created_at": .string(createdAt.formatted(.iso8601)),
            "effect": .string(effect.rawValue), "risk": .string(risk.rawValue),
        ]
        if let cause { fields["cause"] = .string(cause) }
        if let error { fields["error"] = .string(error) }
        if let result { fields["result"] = result }
        if let finishedAt { fields["finished_at"] = .string(finishedAt.formatted(.iso8601)) }
        if canUndo { fields["can_undo"] = true }
        return .object(fields)
    }
}

/// Where the queue keeps its records: Dash's database in the app, memory in tests.
@MainActor
public protocol ActionStore: AnyObject {
    func load() -> [ActionRecord]
    func save(_ record: ActionRecord)
    func delete(_ ids: [UUID])
}

@MainActor
public final class MemoryActionStore: ActionStore {
    public private(set) var saved: [UUID: ActionRecord] = [:]
    public init() {}
    public func load() -> [ActionRecord] { Array(saved.values) }
    public func save(_ record: ActionRecord) { saved[record.id] = record }
    public func delete(_ ids: [UUID]) { for id in ids { saved[id] = nil } }
}

// MARK: - The queue

/// Runs actions through their integration's executor, holding remote writes for approval.
///
/// - The user's own requests run at once (their click is the approval).
/// - Local actions (a note, a notification) run at once, whoever asked.
/// - Remote writes from Dashii, agents, Flows, rules or plugins wait as "awaiting approval"
///   until the user approves (then they run) or rejects them.
///
/// A run is tried up to `maxAttempts` times on passing errors (network, 5xx, rate limits), with
/// growing waits. A write that isn't idempotent stops after an error that may mean it landed
/// (a timeout, a dropped connection, 500, 502, 504) rather than risk doing it twice.
@MainActor
@Observable
public final class ActionQueue {
    /// Newest first.
    public private(set) var records: [ActionRecord] = []

    @ObservationIgnored private let store: any ActionStore
    @ObservationIgnored private weak var activity: ActivityLog?
    @ObservationIgnored private let executors: @MainActor () -> [ActionExecutor]
    @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void
    @ObservationIgnored public var maxAttempts = 3
    /// Finished records kept; older ones are deleted.
    @ObservationIgnored public var keep = 500

    public init(store: any ActionStore = MemoryActionStore(), activity: ActivityLog? = nil,
                executors: @escaping @MainActor () -> [ActionExecutor],
                sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.store = store
        self.activity = activity
        self.executors = executors
        self.sleep = sleep
        var loaded = store.load().sorted { $0.createdAt > $1.createdAt }
        // A run cut short by Dash quitting: whether it landed is unknown, so say so.
        for index in loaded.indices where loaded[index].status == .running || loaded[index].status == .queued {
            loaded[index].status = .failed
            loaded[index].error = "Dash quit while it ran: check the result before retrying."
            loaded[index].finishedAt = loaded[index].finishedAt ?? .now
            store.save(loaded[index])
        }
        records = loaded
    }

    /// Every action enabled extensions can run.
    public var catalog: [ActionExecutor] { executors() }

    public func executor(_ id: String) -> ActionExecutor? { executors().first { $0.id == id } }

    public var awaiting: [ActionRecord] { records.filter { $0.status == .awaitingApproval } }

    public func record(_ id: UUID) -> ActionRecord? { records.first { $0.id == id } }

    /// Queues an action. A user's or local action runs now and comes back finished; a remote
    /// write anyone else asks for comes back awaiting approval.
    @discardableResult
    public func submit(_ request: ActionRequest) async throws -> ActionRecord {
        guard let executor = executor(request.action) else {
            throw ToolError("Nothing runs “\(request.action)”. Available: \(executors().map(\.id).joined(separator: ", ")).")
        }
        let held = executor.effect == .remoteWrite && !request.requester.isUser
        let input = try executor.resolve?(request.input) ?? request.input
        var record = ActionRecord(action: executor.id, input: input, target: executor.target(input),
                                  summary: request.summary ?? executor.describe(input), requester: request.requester,
                                  cause: request.cause, effect: executor.effect, risk: executor.risk,
                                  status: held ? .awaitingApproval : .queued, maxAttempts: maxAttempts)
        record.settled = executor.resolve == nil ? nil : true
        insert(record)
        if held {
            activity?.emit("action.awaiting", source: executor.integration, title: "\(request.requester.label) proposes: \(record.summary)",
                           detail: request.cause, importance: .notable)
            return record
        }
        record = await run(record, with: executor)
        return record
    }

    /// Runs an action that was awaiting approval: only the user's click calls this.
    @discardableResult
    public func approve(_ id: UUID) async -> ActionRecord? {
        guard var record = record(id), record.status == .awaitingApproval else { return nil }
        guard let executor = executor(record.action) else {
            record.status = .failed
            record.error = "The integration that runs \(record.action) isn't installed or is turned off."
            record.finishedAt = .now
            update(record)
            return record
        }
        guard record.settled == true || Self.isSettled(record.input, for: executor) else {
            record.status = .failed
            record.error = Self.askAgain
            record.finishedAt = .now
            update(record)
            return record
        }
        record.status = .queued
        update(record)
        return await run(record, with: executor)
    }

    /// Whether an input kept from before an executor settled them would run as it was shown:
    /// settling it now changes nothing. Otherwise it would be the cluster in use today that's
    /// filled in, not the one it was for.
    private static func isSettled(_ input: JSONValue, for executor: ActionExecutor) -> Bool {
        guard let resolve = executor.resolve else { return true }
        return (try? resolve(input)) == input
    }

    private static let askAgain = "This was asked for before Dash recorded everything it needs to run exactly what was shown. Ask for it again."

    public func reject(_ id: UUID) {
        guard var record = record(id), record.status == .awaitingApproval else { return }
        record.status = .rejected
        record.finishedAt = .now
        update(record)
        activity?.emit("action.rejected", source: integration(of: record), title: "Rejected: \(record.summary)")
    }

    public func cancel(_ id: UUID) {
        guard var record = record(id), record.status == .awaitingApproval || record.status == .queued else { return }
        record.status = .cancelled
        record.finishedAt = .now
        update(record)
    }

    /// Runs a failed action again, with fresh attempts.
    @discardableResult
    public func retry(_ id: UUID) async -> ActionRecord? {
        guard var record = record(id), record.status == .failed, let executor = executor(record.action) else { return nil }
        guard record.settled == true || Self.isSettled(record.input, for: executor) else {
            record.error = Self.askAgain
            update(record)
            return record
        }
        record.attempts = 0
        record.error = nil
        // The state may have changed since the first try: undo must restore what this run changes.
        record.before = nil
        record.undo = nil
        record.status = .queued
        update(record)
        let retried = await run(record, with: executor)
        if retried.status == .done, let undone = retried.undoes, var original = self.record(undone), original.undoneBy == nil {
            original.undoneBy = retried.id
            update(original)
        }
        return retried
    }

    /// Reverses a done action by queuing its undo as the user's own request.
    @discardableResult
    public func undo(_ id: UUID) async throws -> ActionRecord {
        guard var record = record(id), record.canUndo, let undo = record.undo else { throw ToolError("This action can't be undone.") }
        if record.settled != true, let executor = executor(undo.action), !Self.isSettled(undo.input, for: executor) {
            throw ToolError("This was done before Dash recorded everything Undo needs to go back to the same place. Reverse it by hand.")
        }
        var reversed = try await submit(ActionRequest(action: undo.action, input: undo.input, requester: .user,
                                                      cause: "Undo of \(record.summary)"))
        reversed.undoes = record.id
        update(reversed)
        if reversed.status == .done {
            record.undoneBy = reversed.id
            update(record)
        }
        return reversed
    }

    /// Deletes finished records (all, or those matching).
    public func clearFinished(where matches: (ActionRecord) -> Bool = { _ in true }) {
        let gone = records.filter { !$0.status.isOpen && matches($0) }.map(\.id)
        records.removeAll { gone.contains($0.id) }
        store.delete(gone)
    }

    // MARK: Running

    private func run(_ start: ActionRecord, with executor: ActionExecutor) async -> ActionRecord {
        var record = start
        record.status = .running
        record.startedAt = .now
        update(record)
        if executor.undo != nil, let snapshot = executor.snapshot, record.before == nil {
            record.before = try? await snapshot(record.input)
        }
        while true {
            record.attempts += 1
            do {
                // Undo is worked out from what the service returned; only the cleaned copy is kept.
                let raw = try await executor.run(record.input)
                record.status = .done
                record.result = Sanitizer.clean(raw)
                record.error = nil
                record.undo = executor.undo?(record.input, record.before ?? .null, raw)
                record.finishedAt = .now
                update(record)
                activity?.emit("action.done", source: executor.integration, title: record.summary,
                               detail: record.requester.isUser ? nil : "Requested by \(record.requester.label)")
                return record
            } catch {
                let retry = record.attempts < record.maxAttempts && Self.isPassing(error)
                    && (executor.idempotent || executor.effect == .local || !Self.mayHaveLanded(error))
                if retry {
                    record.error = Sanitizer.clean(error.localizedDescription)
                    update(record)
                    await sleep(.milliseconds(500 * (1 << min(record.attempts - 1, 4))))
                    // Cancelled while waiting: stop.
                    if self.record(record.id)?.status == .cancelled { return self.record(record.id) ?? record }
                    continue
                }
                record.status = .failed
                record.error = Sanitizer.clean(error.localizedDescription)
                    + (Self.mayHaveLanded(error) && !executor.idempotent ? " It may have gone through: check before retrying." : "")
                record.finishedAt = .now
                update(record)
                activity?.emit("action.failed", source: executor.integration, title: "Failed: \(record.summary)", detail: record.error,
                               importance: .notable)
                return record
            }
        }
    }

    /// Errors worth another try: the network, rate limits, a server that's briefly down.
    public nonisolated static func isPassing(_ error: Error) -> Bool {
        if let http = error as? HTTPError { return [0, 408, 429, 500, 502, 503, 504].contains(http.status) }
        if let url = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .dnsLookupFailed,
                    .cannotFindHost].contains(url.code)
        }
        return false
    }

    /// Errors after which the request may have reached the service and done its work.
    public nonisolated static func mayHaveLanded(_ error: Error) -> Bool {
        // A 502 is a proxy that lost the service's answer, not proof the request never arrived.
        if let http = error as? HTTPError { return [0, 500, 502, 504].contains(http.status) }
        if let url = error as? URLError { return [.timedOut, .networkConnectionLost].contains(url.code) }
        return false
    }

    private func integration(of record: ActionRecord) -> String { String(record.action.split(separator: ".").first ?? "") }

    private func insert(_ record: ActionRecord) {
        records.insert(record, at: 0)
        store.save(record)
        trim()
    }

    private func update(_ record: ActionRecord) {
        if let index = records.firstIndex(where: { $0.id == record.id }) { records[index] = record } else { records.insert(record, at: 0) }
        store.save(record)
    }

    private func trim() {
        let finished = records.filter { !$0.status.isOpen }
        guard finished.count > keep else { return }
        let gone = finished.sorted { $0.createdAt > $1.createdAt }.dropFirst(keep).map(\.id)
        records.removeAll { gone.contains($0.id) }
        store.delete(Array(gone))
    }
}

// MARK: - Hosts

/// One in-memory queue per host, for hosts without their own (test fakes).
@MainActor
enum DefaultActionQueues {
    private final class Entry {
        weak var host: (any ExtensionContext)?
        let queue: ActionQueue
        init(host: any ExtensionContext, queue: ActionQueue) {
            self.host = host
            self.queue = queue
        }
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    static func queue(for host: any ExtensionContext) -> ActionQueue {
        let key = ObjectIdentifier(host)
        // A freed host's address can be reused by a new one: only its own entry counts.
        if let entry = entries[key], entry.host === host { return entry.queue }
        entries = entries.filter { $0.value.host != nil }
        let queue = ActionQueue(activity: host.activity) { [weak host] in host?.executors ?? [] }
        entries[key] = Entry(host: host, queue: queue)
        return queue
    }
}

extension ExtensionContext {
    /// Every enabled extension's executors.
    @MainActor
    public var executors: [ActionExecutor] {
        extensions.filter { isEnabled($0) }.flatMap(\.executors)
    }

    /// Runs an action because the user clicked something: no approval, it's theirs. Throws when
    /// it fails, with the executor's message.
    @MainActor
    @discardableResult
    public func perform(_ action: String, _ input: JSONValue = [:], cause: String? = nil) async throws -> ActionRecord {
        let record = try await actionQueue.submit(ActionRequest(action: action, input: input, requester: .user, cause: cause))
        if record.status == .failed { throw ToolError(record.error ?? "\(record.summary) failed.") }
        return record
    }

    /// Proposes an action on someone else's behalf: a remote write waits for the user's approval.
    @MainActor
    @discardableResult
    public func propose(_ action: String, _ input: JSONValue = [:], by requester: ActionRequester, cause: String? = nil,
                        summary: String? = nil) async throws -> ActionRecord {
        try await actionQueue.submit(ActionRequest(action: action, input: input, requester: requester, cause: cause, summary: summary))
    }
}
