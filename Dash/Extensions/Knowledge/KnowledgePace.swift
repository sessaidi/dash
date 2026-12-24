import Foundation

/// Keeps long indexing out of the user's way: it rests as long as it worked, twice that in Low Power
/// Mode, and waits while the Mac is hot. A pass over a few changed files is too short to rest.
struct KnowledgePace: Sendable {
    /// Work done before a rest: short enough that the fans don't notice, long enough to get on.
    static let stretch: Duration = .milliseconds(200)

    private var resumed = ContinuousClock.now

    /// Call between two pieces of work (a file, a vector).
    mutating func breathe() async {
        let worked = resumed.duration(to: .now)
        guard worked >= Self.stretch else { return }
        let process = ProcessInfo.processInfo
        try? await Task.sleep(for: Self.rest(after: worked, lowPower: process.isLowPowerModeEnabled))
        while Self.isHot(process.thermalState), !Task.isCancelled { try? await Task.sleep(for: .seconds(15)) }
        resumed = .now
    }

    /// Never over two seconds: one slow file isn't a reason to stop for long.
    static func rest(after worked: Duration, lowPower: Bool) -> Duration { min(worked * (lowPower ? 2 : 1), .seconds(2)) }

    static func isHot(_ state: ProcessInfo.ThermalState) -> Bool { state == .serious || state == .critical }
}
