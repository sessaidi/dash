import Foundation
import Testing
@testable import DashKit
import DashKitTesting

/// The actions queue: who runs what at once, what waits for approval, retries, undo.
@MainActor
struct ActionQueueTests {
    /// A fake Jira: a status per key, comments posted, and errors to throw next.
    final class Service {
        var status = ["KAN-123": "To Do"]
        var comments: [String] = []
        var failures: [Error] = []
        var calls = 0

        func next() throws {
            calls += 1
            if !failures.isEmpty { throw failures.removeFirst() }
        }
    }

    func queue(_ service: Service, store: MemoryActionStore = MemoryActionStore(), activity: ActivityLog? = nil) -> ActionQueue {
        let transition = ActionExecutor(
            id: "acme.issue.transition", title: "Move to a status", summary: "Move an issue.",
            properties: ["key": JSONSchema.string("Key"), "status": JSONSchema.string("Status")], required: ["key", "status"],
            idempotent: true,
            target: { $0["key"]?.string ?? "" },
            describe: { "Move \($0["key"]?.string ?? "") to \($0["status"]?.string ?? "")" },
            snapshot: { input in ["status": .string(service.status[input["key"]?.string ?? ""] ?? "")] },
            undo: { input, before, _ in ActionUndo(action: "acme.issue.transition", input: ["key": input["key"] ?? nil, "status": before["status"] ?? nil]) }
        ) { input in
            try service.next()
            service.status[input["key"]?.string ?? ""] = input["status"]?.string
            return ["status": input["status"] ?? nil]
        }
        let comment = ActionExecutor(id: "acme.issue.comment.add", title: "Add a comment", summary: "Comment.", target: { $0["key"]?.string ?? "" }) { input in
            try service.next()
            service.comments.append(input["text"]?.string ?? "")
            return ["id": "10001"]
        }
        let note = ActionExecutor(id: "dash.note.create", title: "Create a note", summary: "A note.", effect: .local) { _ in
            try service.next()
            return ["note": "Blocked tickets"]
        }
        return ActionQueue(store: store, activity: activity, executors: { [transition, comment, note] }, sleep: { _ in })
    }

    @Test func theUsersOwnRequestRunsAtOnce() async throws {
        let service = Service()
        let queue = queue(service)
        let record = try await queue.submit(ActionRequest(action: "acme.issue.transition", input: ["key": "KAN-123", "status": "Done"], requester: .user))
        #expect(record.status == .done && record.attempts == 1)
        #expect(record.summary == "Move KAN-123 to Done" && record.target == "KAN-123")
        #expect(service.status["KAN-123"] == "Done")
    }

    @Test func remoteWritesFromAnyoneElseWaitForApproval() async throws {
        let service = Service()
        let activity = ActivityLog()
        let queue = queue(service, activity: activity)
        for requester in [ActionRequester.dashii, .agent("dev"), .flow("Ship ticket"), .rule("Assign new bugs"), .plugin("jira-board")] {
            let record = try await queue.submit(ActionRequest(action: "acme.issue.comment.add", input: ["key": "KAN-123", "text": "Hi"], requester: requester))
            #expect(record.status == .awaitingApproval, "\(requester)")
        }
        #expect(service.calls == 0 && queue.awaiting.count == 5)
        #expect(activity.events.filter { $0.kind == "action.awaiting" }.count == 5)

        let approved = await queue.approve(queue.awaiting[0].id)
        #expect(approved?.status == .done && service.comments == ["Hi"])
        queue.reject(queue.awaiting[0].id)
        #expect(queue.records.filter { $0.status == .rejected }.count == 1 && service.calls == 1)
        // Approving twice, or a rejected one, does nothing.
        #expect(await queue.approve(approved!.id) == nil)
    }

    @Test func localActionsRunAtOnceWhoeverAsks() async throws {
        let service = Service()
        let record = try await queue(service).submit(ActionRequest(action: "dash.note.create", requester: .flow("Blocked tickets digest")))
        #expect(record.status == .done && record.effect == .local)
    }

    @Test func passingErrorsAreTriedAgainOnlyWhenRetryingIsSafe() async throws {
        let service = Service()
        let queue = queue(service)
        // Idempotent: a timeout is tried again.
        service.failures = [URLError(.timedOut), HTTPError(service: "Acme", status: 503, message: "busy")]
        let moved = try await queue.submit(ActionRequest(action: "acme.issue.transition", input: ["key": "KAN-123", "status": "Done"], requester: .user))
        #expect(moved.status == .done && moved.attempts == 3)

        // Not idempotent: a 503 (the request wasn't taken) is retried, a timeout (it may have landed) isn't.
        service.failures = [HTTPError(service: "Acme", status: 503, message: "busy"), URLError(.timedOut)]
        let comment = try await queue.submit(ActionRequest(action: "acme.issue.comment.add", input: ["key": "KAN-123", "text": "Hi"], requester: .user))
        #expect(comment.status == .failed && comment.attempts == 2)
        #expect(comment.error?.contains("may have gone through") == true && service.comments.isEmpty)

        // A client error is never retried; three passing errors use up the attempts.
        service.failures = [HTTPError(service: "Acme", status: 400, message: "bad")]
        #expect(try await queue.submit(ActionRequest(action: "acme.issue.comment.add", input: ["text": "x"], requester: .user)).attempts == 1)
        service.failures = Array(repeating: HTTPError(service: "Acme", status: 502, message: "down"), count: 3)
        let failed = try await queue.submit(ActionRequest(action: "acme.issue.transition", input: ["key": "KAN-123", "status": "Done"], requester: .user))
        #expect(failed.status == .failed && failed.attempts == 3)

        let retried = await queue.retry(failed.id)
        #expect(retried?.status == .done && retried?.attempts == 1)
    }

    @Test func aDoneActionIsUndoneFromItsSnapshot() async throws {
        let service = Service()
        let queue = queue(service)
        let moved = try await queue.submit(ActionRequest(action: "acme.issue.transition", input: ["key": "KAN-123", "status": "Done"], requester: .user))
        #expect(moved.before == ["status": "To Do"] && moved.canUndo)

        let undone = try await queue.undo(moved.id)
        #expect(undone.status == .done && undone.cause == "Undo of Move KAN-123 to Done")
        #expect(service.status["KAN-123"] == "To Do")
        #expect(queue.record(moved.id)?.undoneBy == undone.id && queue.record(moved.id)?.canUndo == false)
        // An action without undo can't be undone.
        let comment = try await queue.submit(ActionRequest(action: "acme.issue.comment.add", input: ["text": "x"], requester: .user))
        await #expect(throws: ToolError.self) { try await queue.undo(comment.id) }
    }

    @Test func aNonIdempotentWriteIsNotRetriedAfterABadGateway() async throws {
        let service = Service()
        let queue = queue(service)
        // A proxy's 502 can come after the service posted the comment: trying again could post it twice.
        service.failures = [HTTPError(service: "Acme", status: 502, message: "bad gateway")]
        let comment = try await queue.submit(ActionRequest(action: "acme.issue.comment.add", input: ["key": "KAN-123", "text": "Hi"], requester: .user))
        #expect(comment.status == .failed && comment.attempts == 1 && service.calls == 1)
        #expect(comment.error?.contains("may have gone through") == true)
    }

    @Test func aRetryTakesAFreshSnapshotForUndo() async throws {
        let service = Service()
        let queue = queue(service)
        service.failures = [HTTPError(service: "Acme", status: 400, message: "bad")]
        let failed = try await queue.submit(ActionRequest(action: "acme.issue.transition", input: ["key": "KAN-123", "status": "Done"], requester: .user))
        #expect(failed.status == .failed && failed.before == ["status": "To Do"])
        // Someone moves the issue before the retry: undo must go back there, not to the first snapshot.
        service.status["KAN-123"] = "Doing"
        let retried = await queue.retry(failed.id)
        #expect(retried?.status == .done && retried?.before == ["status": "Doing"] && retried?.undo?.input["status"] == "Doing")
    }

    @Test func undoIsWorkedOutFromTheResultBeforeItIsCleaned() async throws {
        let issue = ActionExecutor(id: "acme.share.create", title: "Share", summary: "Share an issue.",
                                   undo: { _, _, result in ActionUndo(action: "acme.share.revoke", input: ["token": result["token"] ?? nil]) }) { _ in
            ["token": "share-4821-xyz", "url": "https://acme.test/s/1"]
        }
        let queue = ActionQueue(executors: { [issue] }, sleep: { _ in })
        let shared = try await queue.submit(ActionRequest(action: "acme.share.create", requester: .user))
        #expect(shared.result?["token"] == .string(Sanitizer.mask))
        #expect(shared.undo?.input["token"] == "share-4821-xyz")
    }

    @Test func aFailedUndoThatIsRetriedMarksTheOriginalUndone() async throws {
        let service = Service()
        let queue = queue(service)
        let moved = try await queue.submit(ActionRequest(action: "acme.issue.transition", input: ["key": "KAN-123", "status": "Done"], requester: .user))
        service.failures = [HTTPError(service: "Acme", status: 400, message: "bad")]
        let reversal = try await queue.undo(moved.id)
        #expect(reversal.status == .failed && reversal.undoes == moved.id && queue.record(moved.id)?.undoneBy == nil)

        let retried = await queue.retry(reversal.id)
        #expect(retried?.status == .done && service.status["KAN-123"] == "To Do")
        #expect(queue.record(moved.id)?.undoneBy == reversal.id && queue.record(moved.id)?.canUndo == false)
    }

    @Test func unknownActionsAreRefused() async {
        await #expect(throws: ToolError.self) {
            try await queue(Service()).submit(ActionRequest(action: "acme.issue.delete", requester: .user))
        }
    }

    @Test func aRunCutShortByQuittingIsReportedAsFailed() async throws {
        let store = MemoryActionStore()
        var running = ActionRecord(action: "acme.issue.comment.add", input: [:], target: "KAN-123", summary: "Comment", requester: .user,
                                   cause: nil, effect: .remoteWrite, risk: .low, status: .running, maxAttempts: 3)
        running.startedAt = .now
        store.save(running)
        let waiting = ActionRecord(action: "acme.issue.comment.add", input: [:], target: "KAN-123", summary: "Comment", requester: .dashii,
                                   cause: nil, effect: .remoteWrite, risk: .low, status: .awaitingApproval, maxAttempts: 3)
        store.save(waiting)

        let queue = queue(Service(), store: store)
        #expect(queue.record(running.id)?.status == .failed && queue.record(running.id)?.error?.contains("quit") == true)
        #expect(queue.record(waiting.id)?.status == .awaitingApproval)
        #expect(store.saved[running.id]?.status == .failed)
    }

    @Test func oldFinishedRecordsAreDropped() async throws {
        let service = Service()
        let store = MemoryActionStore()
        let queue = queue(service, store: store)
        queue.keep = 2
        _ = try await queue.submit(ActionRequest(action: "acme.issue.comment.add", input: ["text": "wait"], requester: .dashii))
        for text in ["a", "b", "c"] {
            _ = try await queue.submit(ActionRequest(action: "acme.issue.comment.add", input: ["text": .string(text)], requester: .user))
        }
        #expect(queue.records.filter { !$0.status.isOpen }.count <= 3 && queue.awaiting.count == 1)
        queue.clearFinished()
        #expect(queue.records.map(\.status) == [.awaitingApproval] && store.saved.count == 1)
    }

    @Test func hostsPerformForTheUserAndProposeForOthers() async throws {
        final class Acme: DashExtension {
            let id = "acme"
            let name = "Acme"
            let systemImage = "bolt"
            var moved: [String] = []
            var executors: [ActionExecutor] {
                [ActionExecutor(id: "acme.issue.transition", title: "Move", summary: "Move.", idempotent: true) { [weak self] input in
                    guard input["status"]?.string != "Nowhere" else { throw ToolError("No transition to Nowhere.") }
                    self?.moved.append(input["status"]?.string ?? "")
                    return [:]
                }]
            }
        }
        let acme = Acme()
        let host = try TestHost([acme])
        try await host.perform("acme.issue.transition", ["status": "Done"])
        #expect(acme.moved == ["Done"])
        await #expect(throws: ToolError.self) { try await host.perform("acme.issue.transition", ["status": "Nowhere"]) }
        let proposed = try await host.propose("acme.issue.transition", ["status": "Review"], by: .agent("dev"), cause: "Agent run")
        #expect(proposed.status == .awaitingApproval && proposed.cause == "Agent run" && acme.moved == ["Done"])
        #expect(host.actionQueue === host.actionQueue && host.executors.map(\.id) == ["acme.issue.transition"])
        host.disabled = ["acme"]
        #expect(host.executors.isEmpty)
    }

    @Test func eachTestHostGetsItsOwnQueue() async throws {
        final class Echo: DashExtension {
            let id = "echo"
            let name = "Echo"
            let systemImage = "bolt"
            var executors: [ActionExecutor] { [ActionExecutor(id: "echo.say", title: "Say", summary: "Say.", effect: .local) { _ in [:] }] }
        }
        // Hosts made and dropped one after another may share an address: none sees another's queue.
        for _ in 0..<20 {
            let host = try TestHost([Echo()])
            #expect(try await host.perform("echo.say").status == .done)
            #expect(host.actionQueue.records.count == 1)
        }
    }
}
