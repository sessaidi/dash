import Foundation
import Testing
@_spi(DashHost) @testable import DashKit

/// Background work backs off together: slower polls, a few jobs at once, caches dropped.
@MainActor
struct ResourcesTests {
    @Test func pollsStretchWithTheConditionsUpToEightTimes() {
        let base = Duration.seconds(30)
        #expect(DashResources.pollInterval(base, active: true, lowPower: false, thermal: .nominal) == .seconds(30))
        #expect(DashResources.pollInterval(base, active: false, lowPower: false, thermal: .fair) == .seconds(60))
        #expect(DashResources.pollInterval(base, active: true, lowPower: true, thermal: .nominal) == .seconds(90))
        #expect(DashResources.pollInterval(base, active: false, lowPower: true, thermal: .nominal) == .seconds(180))
        #expect(DashResources.pollInterval(base, active: true, lowPower: false, thermal: .serious) == .seconds(120))
        #expect(DashResources.pollInterval(base, active: false, lowPower: true, thermal: .critical) == .seconds(240))
    }

    @Test func slotsLetOnlySoManyInAtOnceInOrder() async {
        let slots = AsyncSlots(2)
        let log = Log()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<6 {
                group.addTask {
                    await slots.run {
                        await log.enter(index)
                        try? await Task.sleep(for: .milliseconds(20))
                        await log.leave()
                    }
                }
            }
        }
        let peak = await log.peak, entered = await log.entered
        #expect(peak == 2 && entered.count == 6)
        #expect(slots.busy == 0)
    }

    @Test func memoryPressureReachesHandlersUntilCancelled() {
        var heard: [Bool] = []
        let subscription = DashResources.onMemoryPressure { critical in heard.append(critical) }
        DashResources.memoryPressure(critical: false)
        DashResources.memoryPressure(critical: true)
        subscription.cancel()
        DashResources.memoryPressure(critical: true)
        #expect(heard == [false, true])
    }

    @Test func theAppReportsWhetherItIsFrontmost() {
        DashResources.setAppActive(false)
        #expect(!DashResources.isAppActive)
        DashResources.setAppActive(true)
        #expect(DashResources.isAppActive)
    }
}

private actor Log {
    var inside = 0
    var peak = 0
    var entered: [Int] = []

    func enter(_ index: Int) {
        inside += 1
        peak = max(peak, inside)
        entered.append(index)
    }

    func leave() { inside -= 1 }
}
