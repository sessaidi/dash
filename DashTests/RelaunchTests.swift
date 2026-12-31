import Foundation
import Testing
@testable import Dash

struct RelaunchTests {
    /// The new Dash opens after the old one has ended, never before, and without delay.
    @Test func dashOpensAgainOnceTheOldOneHasEnded() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "relaunch \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let old = Process()
        old.executableURL = URL(filePath: "/bin/sleep")
        old.arguments = ["60"]
        try old.run()
        let helper = try Relaunch.reopen(marker, after: old.processIdentifier, with: "/usr/bin/touch")
        try await Task.sleep(for: .milliseconds(500))
        #expect(helper.isRunning && !FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
        old.terminate()
        let ended = ContinuousClock.now
        while helper.isRunning, ended.duration(to: .now) < .seconds(5) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
        #expect(ended.duration(to: .now) < .seconds(5))
    }
}
