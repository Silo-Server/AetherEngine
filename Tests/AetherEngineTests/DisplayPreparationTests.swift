import Foundation
import Testing
import AetherLibavutil
@testable import AetherEngine

@Suite("Display prepared ahead of a load")
struct DisplayPreparationTests {

    @Test("A load that finds its own HDR criteria already written waits for the switch they started")
    func inheritsHDRSwitch() {
        #expect(AetherEngine.loadCriteriaOutcome(.unchanged, preparedAhead: true, isHDR: true) == .willSwitch)
    }

    @Test("A prepared rate-only write is treated like one the load made")
    func inheritsRateOnlySwitch() {
        #expect(AetherEngine.loadCriteriaOutcome(.unchanged, preparedAhead: true, isHDR: false) == .applied)
    }

    @Test("Unchanged criteria from the previous title still skip the wait")
    func unchangedWithoutPreparationSkips() {
        #expect(AetherEngine.loadCriteriaOutcome(.unchanged, preparedAhead: false, isHDR: true) == .unchanged)
    }

    @Test("Preparing again before the load does not forget the switch already started", arguments: [true, false])
    @MainActor
    func secondPreparationKeepsTheFirst(samplesCadence: Bool) async throws {
        let engine = try AetherEngine()
        engine.startDisplayPreparation(samplesCadence: samplesCadence) { _ in .willSwitch }
        await engine.displayPreparation?.value
        #expect(engine.displayPreparedAhead)
        engine.startDisplayPreparation(samplesCadence: samplesCadence) { _ in .unchanged }
        #expect(await engine.consumeDisplayPreparation(generation: engine.loadGeneration))
        #expect(!engine.displayPreparedAhead)
        engine.stop()
    }

    @Test("A load that a newer preparation overtook leaves that switch to its own load", arguments: [true, false])
    @MainActor
    func overtakenLoadLeavesTheNewerSwitch(newerSamplesCadence: Bool) async throws {
        let engine = try AetherEngine()
        engine.startDisplayPreparation(samplesCadence: true) { _ in .applied }
        let overtaken = Task { @MainActor in await engine.consumeDisplayPreparation(generation: engine.loadGeneration) }
        await Task.yield()
        engine.startDisplayPreparation(samplesCadence: newerSamplesCadence) { _ in .willSwitch }
        #expect(await !overtaken.value)
        #expect(await engine.consumeDisplayPreparation(generation: engine.loadGeneration))
        engine.stop()
    }

    @Test("A load that a newer load replaced leaves the switch to that one")
    @MainActor
    func replacedLoadLeavesTheSwitch() async throws {
        let engine = try AetherEngine()
        engine.startDisplayPreparation(samplesCadence: true) { _ in .applied }
        let replacedGeneration = engine.loadGeneration
        let replaced = Task { @MainActor in await engine.consumeDisplayPreparation(generation: replacedGeneration) }
        await Task.yield()
        engine.loadGeneration &+= 1
        #expect(await !replaced.value)
        #expect(await engine.consumeDisplayPreparation(generation: engine.loadGeneration))
        engine.stop()
    }

    @Test("A load that clears the display takes a pending preparation with it")
    @MainActor
    func clearingLoadDropsThePreparation() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions()
        options.audioOnly = true
        options.preferredDecodePath = .software
        options.autoplay = false
        engine.startDisplayPreparation(samplesCadence: true) { _ in .applied }
        _ = try await engine.load(source: .custom(DataIOReader(data: Self.silentWAV), formatHint: "wav"), options: options)
        #expect(engine.displayPreparation == nil)
        #expect(!engine.displayPreparedAhead)
    }

    /// 0.1 s of 16-bit mono at 48 kHz.
    private static let silentWAV: Data = {
        let pcm = Data(count: 9600)
        var wav = Data("RIFF".utf8)
        func append(_ values: UInt32...) { for value in values { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } } }
        append(UInt32(36 + pcm.count))
        wav.append(Data("WAVEfmt ".utf8))
        // Chunk size, PCM with one channel, sample rate, byte rate, 2-byte frames of 16 bits.
        append(16, 1 | 1 << 16, 48_000, 96_000, 2 | 16 << 16)
        wav.append(Data("data".utf8))
        append(UInt32(pcm.count))
        return wav + pcm
    }()

    @Test("A wrong expectation keeps the outcome of the load's own write", arguments: [true, false])
    func wrongExpectationKeepsLoadOutcome(isHDR: Bool) {
        let outcome: DisplayCriteriaController.ApplyResult = isHDR ? .willSwitch : .applied
        #expect(AetherEngine.loadCriteriaOutcome(outcome, preparedAhead: true, isHDR: isHDR) == outcome)
    }

    @Test("A Dolby Vision title without a DV display is asked for by its base layer")
    func baseTransferFollowsCompatibility() {
        func transfer(_ profile: Int, _ compatibility: Int?) -> AVColorTransferCharacteristic {
            ExpectedVideoPresentation(format: .dolbyVision, frameRate: 23.976, dolbyVisionProfile: profile,
                                      dolbyVisionCompatibilityID: compatibility).baseTransfer
        }
        #expect(transfer(8, 1) == AVCOL_TRC_SMPTE2084)
        #expect(transfer(8, 4) == AVCOL_TRC_ARIB_STD_B67)
        #expect(transfer(7, nil) == AVCOL_TRC_SMPTE2084)
        #expect(transfer(5, 0) == AVCOL_TRC_UNSPECIFIED)
    }

    @Test("The host's index hint stays between the default suffix and the trailing object cap")
    func trailingIndexBytesAreClamped() {
        #expect(AVIOReader.clampedTailPrefetchBytes(nil) == 64 * 1024)
        #expect(AVIOReader.clampedTailPrefetchBytes(1) == 64 * 1024)
        #expect(AVIOReader.clampedTailPrefetchBytes(2 * 1024 * 1024) == 2 * 1024 * 1024)
        #expect(AVIOReader.clampedTailPrefetchBytes(.max) == 4 * 1024 * 1024)
    }

    @Test("A tolerant seek counts as landed anywhere inside its tolerance, an exact one does not")
    func tolerantLanding() {
        #expect(NativeAVPlayerHost.seekCompletionReachedTarget(finished: true, actual: 28.6, target: 30, tolerance: 1))
        #expect(!NativeAVPlayerHost.seekCompletionReachedTarget(finished: true, actual: 28.6, target: 30))
        #expect(AetherEngine.clampedSeekTolerance(.nan) == 0)
        #expect(AetherEngine.clampedSeekTolerance(9) == AetherEngine.maximumSeekToleranceSeconds)
    }
}
