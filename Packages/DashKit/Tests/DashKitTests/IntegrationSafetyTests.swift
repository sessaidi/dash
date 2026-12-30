import DashKit
import DashKitTesting
import Foundation
import Network
import Testing

/// What keeps an integration's credentials and actions where they belong (DashKit 2.9).
@MainActor
struct IntegrationSafetyTests {
    // MARK: Redirects

    /// Answers every request on 127.0.0.1 with `answer` and keeps what it received.
    private final class LocalServer: @unchecked Sendable {
        private let listener: NWListener
        private let lock = NSLock()
        private var received: [String] = []
        let port: UInt16

        init(answer: String) async throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let listener = listener
            nonisolated(unsafe) var keep: (String) -> Void = { _ in }
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                    keep(String(decoding: data ?? Data(), as: UTF8.self))
                    connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            port = try await withCheckedThrowingContinuation { continuation in
                nonisolated(unsafe) var resumed = false
                listener.stateUpdateHandler = { state in
                    guard !resumed else { return }
                    switch state {
                    case .ready: resumed = true; continuation.resume(returning: listener.port?.rawValue ?? 0)
                    case .failed(let error): resumed = true; continuation.resume(throwing: error)
                    default: break
                    }
                }
                listener.start(queue: .global())
            }
            keep = { [weak self] text in self?.lock.withLock { self?.received.append(text) } }
        }

        var requests: [String] { lock.withLock { received } }
        deinit { listener.cancel() }

        static func ok() async throws -> LocalServer {
            try await LocalServer(answer: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        }

        static func redirect(to url: String, status: Int = 302) async throws -> LocalServer {
            try await LocalServer(answer: "HTTP/1.1 \(status) Moved\r\nLocation: \(url)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
    }

    private func connection(_ port: UInt16) throws -> IntegrationConnection {
        IntegrationConnection(baseURL: try #require(URL(string: "http://127.0.0.1:\(port)")),
                              headers: ["PRIVATE-TOKEN": "not-a-real-token", "Authorization": "Bearer not-a-real-token"],
                              session: URLSession(configuration: .ephemeral))
    }

    @Test func aRedirectToAnotherHostCarriesNoCredentials() async throws {
        let other = try await LocalServer.ok()
        let first = try await LocalServer.redirect(to: "http://127.0.0.1:\(other.port)/asset")
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(first.port)/start")))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        _ = try await connection(first.port).send(request, service: "Test")
        #expect(first.requests.first?.lowercased().contains("private-token: not-a-real-token") == true)
        let followed = try #require(other.requests.first?.lowercased())
        #expect(!followed.contains("not-a-real-token"))
        #expect(followed.contains("accept: application/json"))
    }

    @Test func aWriteIsNeverRepeatedOnAnotherHost() async throws {
        let other = try await LocalServer.ok()
        let first = try await LocalServer.redirect(to: "http://127.0.0.1:\(other.port)/", status: 307)
        let request = try HTTP.request(try #require(URL(string: "http://127.0.0.1:\(first.port)/start")), method: "POST", body: ["a": "b"])
        await #expect(throws: HTTPError.self) { _ = try await connection(first.port).send(request, service: "Test") }
        #expect(other.requests.isEmpty)
    }

    @Test func onlyTheSameServerKeepsTheHeaders() throws {
        func same(_ a: String, _ b: String) throws -> Bool { HTTP.sameServer(try #require(URL(string: a)), try #require(URL(string: b))) }
        #expect(try same("https://git.example.com/a", "https://git.example.com:443/b"))
        #expect(try same("https://Git.example.com/a", "https://git.example.com/b"))
        #expect(try same("http://git.example.com/a", "https://git.example.com/a"))
        #expect(try !same("https://git.example.com/a", "http://git.example.com/a"))
        #expect(try !same("https://git.example.com/a", "https://git.example.com:8443/a"))
        #expect(try !same("https://git.example.com/a", "https://git.example.com.evil.test/a"))
    }

    // MARK: Request paths

    @Test func aPathIsReadTheWayAServerCouldReadIt() throws {
        #expect(try RequestTarget("/api/v1/pods?limit=5&watch=true").segments == ["api", "v1", "pods"])
        #expect(try RequestTarget("/api/v1/pods?limit=5&w%61tch=true").query.map(\.name) == ["limit", "watch"])
        #expect(try RequestTarget("/pods/web%2Fproxy").segments == ["pods", "web", "proxy"])
        #expect(try RequestTarget("/pods/web%252Fproxy").segments == ["pods", "web", "proxy"])
        #expect(try RequestTarget("/projects/acme%2Fapi/tags").segments == ["projects", "acme", "api", "tags"])
        #expect(try RequestTarget("/a/100%25").segments == ["a", "100%"])
        #expect(try RequestTarget("/branches/fix%2F%23123/").segments == ["branches", "fix", "#123"])
    }

    @Test(arguments: ["pods", "//evil.test/x", "https://evil.test/x", "/a/../b", "/a/%2e%2e/b", "/a/%252e%252e/b", "/a/.", "/a#b", "/namespaces//secrets", "/namespaces/%2Fsecrets", "/a%5Cb", "/a%0Ab", "/a%23b/%3Fc=d/..%2f"])
    func anAmbiguousPathIsRefused(_ path: String) {
        #expect(throws: ToolError.self) { try RequestTarget(path) }
    }

    // MARK: Actions settled when they're asked for

    private func queue(_ ran: @escaping @MainActor (JSONValue) -> Void, current: @escaping @MainActor () -> String) -> ActionQueue {
        let executor = executor(ran, current: current)
        return ActionQueue(executors: { [executor] }, sleep: { _ in })
    }

    private func executor(_ ran: @escaping @MainActor (JSONValue) -> Void, current: @escaping @MainActor () -> String) -> ActionExecutor {
        ActionExecutor(
            id: "acme.app.restart", title: "Restart", summary: "Restart an app.", idempotent: true,
            target: { "\($0["cluster"]?.string ?? "?")/\($0["name"]?.string ?? "?")" },
            undo: { input, _, _ in ActionUndo(action: "acme.app.restart", input: input) }
        ) { input in ran(input); return [:] }
            .resolving { input in
                guard input["name"]?.string?.isEmpty == false else { throw ToolError("Name an app.") }
                return input["cluster"] == nil ? input.merging(["cluster": .string(current())]) : input
            }
    }

    @Test func anActionRunsOnWhatItWasProposedFor() async throws {
        var cluster = "staging", ran: [JSONValue] = []
        let queue = queue({ ran.append($0) }, current: { cluster })
        let proposed = try await queue.submit(ActionRequest(action: "acme.app.restart", input: ["name": "api"], requester: .dashii))
        #expect(proposed.summary == "Restart staging/api" && proposed.target == "staging/api")
        #expect(proposed.input["cluster"] == "staging")
        cluster = "production"
        await queue.approve(proposed.id)
        _ = try await queue.undo(proposed.id)
        #expect(ran.map { $0["cluster"]?.string } == ["staging", "staging"])
    }

    @Test func anActionThatCannotBeSettledIsNeverQueued() async throws {
        let queue = queue({ _ in }, current: { "staging" })
        await #expect(throws: ToolError.self) {
            try await queue.submit(ActionRequest(action: "acme.app.restart", input: [:], requester: .dashii))
        }
        #expect(queue.records.isEmpty)
    }

    /// Records from before inputs were settled: they say nothing about where they were for.
    @Test func anOldRecordNeverRunsOnWhatIsInUseNow() async throws {
        let store = MemoryActionStore()
        func old(_ status: ActionStatus, _ input: JSONValue) -> ActionRecord {
            ActionRecord(action: "acme.app.restart", input: input, target: "api", summary: "Restart api", requester: .dashii, cause: nil,
                         effect: .remoteWrite, risk: .low, status: status, maxAttempts: 3)
        }
        let waiting = old(.awaitingApproval, ["name": "api"]), failed = old(.failed, ["name": "api"])
        var done = old(.done, ["name": "api"])
        done.undo = ActionUndo(action: "acme.app.restart", input: ["name": "api"])
        let complete = old(.awaitingApproval, ["name": "api", "cluster": "staging"])
        for record in [waiting, failed, done, complete] { store.save(record) }

        var ran: [JSONValue] = []
        let queue = ActionQueue(store: store, executors: { [self.executor({ ran.append($0) }, current: { "production" })] }, sleep: { _ in })
        #expect(await queue.approve(waiting.id)?.status == .failed)
        #expect(await queue.retry(failed.id)?.status == .failed)
        await #expect(throws: ToolError.self) { try await queue.undo(done.id) }
        #expect(ran.isEmpty)
        #expect(await queue.approve(complete.id)?.status == .done)
        #expect(ran.map { $0["cluster"]?.string } == ["staging"])
        // The mark survives being saved.
        let settled = try await queue.submit(ActionRequest(action: "acme.app.restart", input: ["name": "api"], requester: .dashii))
        #expect(try JSONDecoder().decode(ActionRecord.self, from: JSONEncoder().encode(settled)).settled == true)
    }

    @Test func anEscapedHostIsNeverAllowed() throws {
        let google = IntegrationConnection(baseURL: try #require(URL(string: "https://www.googleapis.com")), hosts: [".googleapis.com"])
        #expect(google.allows(try #require(URL(string: "https://run.googleapis.com/x"))))
        for host in ["evil.test%2F.googleapis.com", "evil.test%23.googleapis.com", "evil.test%40x.googleapis.com"] {
            #expect(!google.allows(try #require(URL(string: "https://\(host)/x"))), "\(host)")
        }
    }

    // MARK: Turned off

    @Test func anIntegrationTurnedOffGivesNothing() throws {
        let github = TestIntegration(id: "github", baseURL: try #require(URL(string: "https://safety-off.test")))
        let host = try TestHost([github])
        #expect(host.integration("github") != nil && host.integration(TestIntegration.self) != nil)
        host.disabled.insert("github")
        #expect(host.integration("github") == nil && host.integration(TestIntegration.self) == nil)
    }

    // MARK: Secrets named beside their value

    @Test func aValueNamedAsASecretIsMasked() {
        let cleaned = Sanitizer.clean([
            ["name": "DB_PASSWORD", "value": "hunter2"], ["key": "DEPLOY_TOKEN", "value": "abc"], ["Name": "/prod/db/password", "Value": "abc"],
            ["name": "LOG_LEVEL", "value": "debug"], ["name": "DB_PASSWORD", "valueFrom": ["secretKeyRef": ["name": "db", "key": "url"]]],
        ])
        #expect(cleaned[0]?["value"]?.string == Sanitizer.mask)
        #expect(cleaned[1]?["value"]?.string == Sanitizer.mask)
        #expect(cleaned[2]?["Value"]?.string == Sanitizer.mask)
        #expect(cleaned[3]?["value"] == "debug")
        #expect(Sanitizer.clean(["secretName": "db", "TOKEN_TTL": "3600", "name": "TokenType", "value": "bearer"])
            == ["secretName": "db", "TOKEN_TTL": "3600", "name": "TokenType", "value": "bearer"])
        #expect(cleaned[4]?["valueFrom"]?["secretKeyRef"]?["key"] == "url")
    }
}
