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
}
