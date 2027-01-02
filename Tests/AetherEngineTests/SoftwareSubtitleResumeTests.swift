import Combine
import Foundation
import Testing
@testable import AetherEngine

@Suite("Subtitle coverage on software resume", .timeLimit(.minutes(3)))
@MainActor struct SoftwareSubtitleResumeTests {
    @Test("AE#1480 a subtitle tick at zero cannot claim the part before a resume")
    func resumedLoad() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        // Published emits before the clock changes. Drain once while it still reads zero.
        let tick = engine.clock.$sourceTime.first(where: { $0 > 0 }).sink { _ in
            engine.subtitleDrainTargets[.primary] = 1
            engine.subtitleDrainTick()
        }
        defer { tick.cancel() }
        let data = try #require(Data(base64Encoded: Issue587PreserveASSMarkupCodecGateTests.base64.joined()))
        try await engine.load(source: .custom(DataIOReader(data: data), formatHint: "matroska"),
                              startPosition: 2, options: LoadOptions(preferredDecodePath: .software))
        let store = try #require(engine.softwareSubtitlePacketStore)
        store.noteHarvestReach(.pump, through: 3)
        #expect(store.hasReadSpan(from: 2, through: 3))
        #expect(!store.hasReadSpan(from: 0, through: 2))
    }
}
