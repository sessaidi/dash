import Foundation
import os

/// How much background work Dash does right now, shared by Dash and every plugin so they back
/// off together: polls slow down while Dash isn't the frontmost app, in Low Power Mode or when
/// the Mac is hot; optional heavy work (indexing, a second transcription pass) waits while it's
/// constrained; at most a few background jobs run at once; caches go when memory runs short.
///
///     while !Task.isCancelled {
///         await refresh()
///         try? await Task.sleep(for: DashResources.pollInterval(.seconds(30)))
///     }
///
/// Added in DashKit 2.6.
@MainActor
public enum DashResources {
    /// Dash is the frontmost app (Dash reports it).
    public private(set) static var isAppActive = true
    /// Background jobs (scheduled fetches, indexing) running at once, across Dash and plugins.
    public nonisolated static let backgroundSlots = AsyncSlots(2)

    @_spi(DashHost) public static func setAppActive(_ active: Bool) { isAppActive = active }

    /// Low Power Mode is on.
    public static var isLowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    public static var thermalState: ProcessInfo.ThermalState { ProcessInfo.processInfo.thermalState }

    /// Low Power Mode or a hot Mac: work that can wait (indexing, re-transcribing) should.
    public static var isConstrained: Bool { isLowPower || thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue }

    /// `base` stretched for the current conditions: what a poll loop sleeps.
    public static func pollInterval(_ base: Duration) -> Duration {
        pollInterval(base, active: isAppActive, lowPower: isLowPower, thermal: thermalState)
    }

    /// ×2 while Dash isn't frontmost, ×3 in Low Power Mode, ×4 when the Mac is hot (×8 when
    /// critical); the factors multiply, up to ×8.
    public nonisolated static func pollInterval(_ base: Duration, active: Bool, lowPower: Bool, thermal: ProcessInfo.ThermalState) -> Duration {
        var factor = 1
        if !active { factor *= 2 }
        if lowPower { factor *= 3 }
        switch thermal {
        case .serious: factor *= 4
        case .critical: factor *= 8
        default: break
        }
        return base * min(factor, 8)
    }

    // MARK: Memory pressure

    private static var pressureHandlers: [UUID: @MainActor (_ critical: Bool) -> Void] = [:]
    private static var pressureSource: DispatchSourceMemoryPressure?

    /// Calls `handler` when macOS says memory is short (`critical`: very short): drop caches,
    /// unload models. Until the returned subscription is cancelled.
    @discardableResult
    public static func onMemoryPressure(_ handler: @escaping @MainActor (_ critical: Bool) -> Void) -> ActivitySubscription {
        let id = UUID()
        pressureHandlers[id] = handler
        if pressureSource == nil {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler {
                let critical = source.data.contains(.critical)
                MainActor.assumeIsolated { memoryPressure(critical: critical) }
            }
            source.resume()
            pressureSource = source
        }
        return ActivitySubscription { pressureHandlers[id] = nil }
    }

    /// Tells every handler (tests and Dash's own memory warnings call it too).
    @_spi(DashHost) public static func memoryPressure(critical: Bool) {
        for handler in pressureHandlers.values { handler(critical) }
    }
}

/// At most `count` holders at a time; the others wait their turn in order. The body runs in
/// the caller's isolation.
///
///     try await DashResources.backgroundSlots.run { try await sync() }
public final class AsyncSlots: Sendable {
    private struct State {
        var free: Int
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    public let count: Int

    public init(_ count: Int) {
        self.count = max(1, count)
        state = OSAllocatedUnfairLock(initialState: State(free: max(1, count)))
    }

    /// Holders now.
    public var busy: Int { count - state.withLock { $0.free } }

    public func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.free > 0 {
                    state.free -= 1
                    return true
                }
                state.waiting.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    public func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiting.isEmpty {
                state.free = min(state.free + 1, count)
                return nil
            }
            return state.waiting.removeFirst()
        }
        next?.resume()
    }

    public func run<T>(isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }
}
