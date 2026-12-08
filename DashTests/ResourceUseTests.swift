@_spi(DashHost) import DashKit
import DashKitTesting
import Foundation
import Testing
@testable import Dash

/// What Dash lets go of when memory runs short.
@MainActor
@Suite(.serialized)
struct ResourceUseTests {
    @Test func knowledgeDropsItsSearchVectorsUnderMemoryPressure() throws {
        let knowledge = KnowledgeExtension(defaults: UserDefaults(suiteName: "pressure-\(UUID())")!, url: nil)
        let host = try TestHost([knowledge])
        defer { _ = host }
        knowledge.start(host: host)
        knowledge.vectorCache = (3, [("sym:a", [0.1, 0.2])])
        DashResources.memoryPressure(critical: false)
        #expect(knowledge.vectorCache.items.isEmpty && knowledge.vectorCache.revision == -1)

        knowledge.stop()
        knowledge.vectorCache = (3, [("sym:a", [0.1, 0.2])])
        DashResources.memoryPressure(critical: true)
        #expect(knowledge.vectorCache.items.count == 1)
    }
}
