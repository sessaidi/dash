import DashKit
import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import Dash

/// An integration with one remote write, counting what it posted.
@MainActor
private final class AcmeIntegration: DashExtension {
    let id = "acme"
    let name = "Acme"
    let systemImage = "bolt"
    var comments: [String] = []
    func settingsView() -> AnyView { AnyView(EmptyView()) }
    func start(host: any ExtensionContext) {}
    var executors: [ActionExecutor] {
        [ActionExecutor(id: "acme.issue.comment.add", title: "Add a comment", summary: "Comment on an issue.",
                        properties: ["key": JSONSchema.string("Key"), "text": JSONSchema.string("Text")], required: ["key", "text"],
                        target: { $0["key"]?.string ?? "" }) { [weak self] input in
            self?.comments.append(input["text"]?.string ?? "")
            return ["id": "10001"]
        }]
    }
}

/// The actions queue inside Dash: kept in the database, proposed by Dashii and Flows, run on approval.
@MainActor
@Suite(.serialized)
struct ActionsQueueTests {
    private func host(_ acme: AcmeIntegration) throws -> ExtensionHost {
        try ExtensionHost(settings: AppSettings(defaults: UserDefaults(suiteName: "actions-\(UUID())")!),
                          extensions: ExtensionHost.builtInExtensions() + [acme], inMemory: true)
    }

    @Test func recordsAreKeptInTheDatabase() async throws {
        let acme = AcmeIntegration()
        let host = try host(acme)
        let record = try await host.propose("acme.issue.comment.add", ["key": "KAN-123", "text": "Ready for review"], by: .agent("dev"), cause: "Agent run on KAN-123")
        #expect(record.status == .awaitingApproval && acme.comments.isEmpty)

        let rows = try host.context.fetch(FetchDescriptor<QueuedAction>())
        #expect(rows.count == 1 && rows[0].record?.cause == "Agent run on KAN-123" && rows[0].status == "awaitingApproval")
        // A new queue over the same database sees it, still waiting.
        let reopened = ActionQueue(store: SwiftDataActionStore { host.context }, executors: { host.executors })
        #expect(reopened.awaiting.map(\.id) == [record.id])

        let approved = await host.actionQueue.approve(record.id)
        #expect(approved?.status == .done && acme.comments == ["Ready for review"])
        #expect(try host.context.fetch(FetchDescriptor<QueuedAction>()).first?.status == "done")
    }

    @Test func dashiiProposesButNeverRunsARemoteWrite() async throws {
        let acme = AcmeIntegration()
        let host = try host(acme)
        let tools = ActionTools.tools(host: host)
        let propose = try #require(tools.first { $0.name == "action_propose" })
        let answer = try await propose.run(["action": "acme.issue.comment.add", "input": ["key": "KAN-123", "text": "Hi"], "reason": "The user asked to ping the reviewer."])
        #expect(answer["status"] == "awaitingApproval" && answer["requested_by"] == "Dashii" && acme.comments.isEmpty)
        #expect(answer["note"]?.string?.contains("Don't say it's done") == true)

        let list = try #require(tools.first { $0.name == "actions_list" })
        let listed = try await list.run(["status": "awaitingApproval"])
        #expect(listed.array?.count == 1 && listed.array?.first?["cause"] == "The user asked to ping the reviewer.")
        // The tool's catalog names the built-in local actions too.
        #expect(propose.description.contains("dash.note.create (local)") && propose.description.contains("acme.issue.comment.add (remote write, needs approval)"))
    }

    @Test func localActionsRunAtOnce() async throws {
        let host = try host(AcmeIntegration())
        let record = try await host.propose("dash.notification.send", ["title": "KAN-123 is blocked"], by: .flow("Blocked tickets digest"))
        #expect(record.status == .done && record.summary == "Notify “KAN-123 is blocked”")
    }

    @Test func aFlowWokenByStoredDataProposesItsAction() async throws {
        let acme = AcmeIntegration()
        let host = try host(acme)
        HookEngine.shared.start(host: host)
        let hook = AutomationHook(name: "Ship ticket", trigger: .dataChanged(kind: "github.*", query: nil, key: nil),
                                  action: .queue(action: "acme.issue.comment.add", input: #"{"key": "KAN-123", "text": "Merged ({{kind}})"}"#))
        host.context.insert(hook)
        try host.context.save()

        HookEngine.shared.dataStored(kind: "jira.board", scope: "acme")  // not its kind
        HookEngine.shared.dataStored(kind: "github.pulls", scope: "acme")
        for _ in 0..<100 where host.actionQueue.awaiting.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        let proposed = try #require(host.actionQueue.awaiting.first)
        #expect(host.actionQueue.awaiting.count == 1)
        #expect(proposed.requester == .flow("Ship ticket") && proposed.input["text"] == "Merged (github.pulls)")
        #expect(proposed.cause?.hasPrefix("Flow: Ship ticket, woken by when github.* data is stored") == true)
        #expect(acme.comments.isEmpty)

        // A hook someone shared proposes as a shared rule.
        hook.sharedBy = "Grace"
        try host.context.save()
        let run = await HookEngine.shared.run(hook, values: ["kind": "github.pulls"])
        #expect(run.succeeded && host.actionQueue.awaiting.first?.requester == .rule("Grace, Ship ticket"))
        host.context.delete(hook)
    }

    @Test func pluginPresetsQueueActionsAsSharedRules() throws {
        let spec = HookPresetSpec(id: "acme.assign-bugs", name: "Assign new bugs", trigger: .event(kind: "issue.appeared", criticalOnly: false),
                                  action: .queue(action: "acme.issue.comment.add", input: #"{"key": "{{event.title}}", "text": "Triaged"}"#))
        let preset = try #require(HookPreset.preset(from: spec, category: "Acme"))
        #expect(preset.action == .queue(action: "acme.issue.comment.add", input: #"{"key": "{{event.title}}", "text": "Triaged"}"#))
    }

    @Test func dataChangedTriggersRoundTripAndMatchKinds() throws {
        let trigger = HookTrigger.dataChanged(kind: "jira.board", query: "from issues where status = Blocked", key: "key")
        #expect(try JSONDecoder().decode(HookTrigger.self, from: JSONEncoder().encode(trigger)) == trigger)
        #expect(trigger.summary.hasPrefix("When jira.board data is stored, and `from issues"))
        #expect(HookEngine.kindMatches("*", "x") && HookEngine.kindMatches("github.*", "github.pulls") && !HookEngine.kindMatches("github.pull", "github.pulls"))
        #expect(HookEngine.placeholders(for: trigger).contains("first.<field>") && HookEngine.placeholders(for: .dataChanged(kind: "*", query: nil, key: nil)).contains("scope"))
        #expect(HookAction.queue(action: "acme.issue.comment.add", input: "{}").summary == "Queue acme.issue.comment.add")
    }

    @Test func theNoteActionNeverReplacesANote() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "dash-actions-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: vault) }
        let notes = NotesExtension(defaults: UserDefaults(suiteName: "actions-notes-\(UUID())")!, vault: vault)
        let host = try ExtensionHost(settings: AppSettings(defaults: UserDefaults(suiteName: "actions-\(UUID())")!),
                                     extensions: ExtensionHost.builtInExtensions().filter { !($0 is NotesExtension) } + [notes], inMemory: true)
        host.ext(BasicsExtension.self)?.start(host: host)
        notes.start(host: host)
        let mine = try notes.store.create(title: "Plan", markdown: "My plan\n")
        let record = try await host.propose("dash.note.create", ["title": "Plan", "markdown": "Overwritten?"], by: .flow("Digest"))
        #expect(record.status == .done && record.result?["note"] == "Plan 2")
        #expect(notes.store.read(mine) == "My plan\n")
        #expect(notes.store.note(titled: "Plan 2").map { notes.store.read($0) } == "Overwritten?")
    }

    @Test func hookInputsEscapeTheirPlaceholders() async throws {
        let acme = AcmeIntegration()
        let host = try host(acme)
        HookEngine.shared.start(host: host)
        let hook = AutomationHook(name: "Comment", trigger: .event(kind: "pr.*", source: nil, contains: nil, criticalOnly: false),
                                  action: .queue(action: "acme.issue.comment.add", input: #"{"key": "KAN-123", "text": "{{event.title}}"}"#))
        host.context.insert(hook)
        // A quote, a newline, and an attempt to set another key: all stay inside the one value.
        let title = #"Fix "login" bug"# + "\nsecond line" + #"", "key": "KAN-999"#
        let run = await HookEngine.shared.run(hook, values: ["event.title": title])
        #expect(run.succeeded)
        let proposed = try #require(host.actionQueue.awaiting.first)
        #expect(proposed.input == ["key": "KAN-123", "text": .string(title)])
        // A multi-line list in a tool's input stays one string too.
        #expect(try HookEngine.parseInput(#"{"rows": "{{rows}}"}"#, ["rows": "a: 1\nb: \"2\""]) == ["rows": "a: 1\nb: \"2\""])
        host.context.delete(hook)
    }

    @Test func undoHidesOnlyWhileAReversalStands() {
        var original = ActionRecord(action: "acme.issue.assign", input: ["key": "KAN-1"], target: "KAN-1", summary: "Assign KAN-1",
                                    requester: .user, cause: nil, effect: .remoteWrite, risk: .low, status: .done, maxAttempts: 1)
        original.finishedAt = .now
        original.undo = ActionUndo(action: "acme.issue.unassign", input: ["key": "KAN-1"])
        var reversal = ActionRecord(action: "acme.issue.unassign", input: ["key": "KAN-1"], target: "KAN-1", summary: "Unassign KAN-1",
                                    requester: .user, cause: "Undo of Assign KAN-1", effect: .remoteWrite, risk: .low, status: .failed,
                                    maxAttempts: 1, createdAt: .now.addingTimeInterval(1))
        reversal.undoes = original.id
        // A failed reversal leaves the original undoable; a retried one that worked doesn't.
        #expect(!ActionsView.hasReversal(original, in: [original, reversal]))
        reversal.status = .done
        #expect(ActionsView.hasReversal(original, in: [original, reversal]))
        reversal.status = .running
        #expect(ActionsView.hasReversal(original, in: [original, reversal]))
    }
}
