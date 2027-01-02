import Foundation
import Testing
@testable import AetherEngine

@MainActor
@Suite(.timeLimit(.minutes(3)))
struct RemoteHLSDisplayResetTests {
    @Test("A channel request for the same mode belongs to the host")
    func replacementRequest() {
        let engine = NSMutableString(string: "HDR")
        let channel = NSMutableString(string: "HDR")
        #expect(DisplayCriteriaController.stillOwnsCriteria(engine, current: engine))
        #expect(!DisplayCriteriaController.stillOwnsCriteria(engine, current: channel))
        #expect(!DisplayCriteriaController.stillOwnsCriteria(engine, current: nil))
    }

    @Test("Handing display control to the host or opening audio clears a stale request at mount",
          arguments: [true, false])
    func nonVideoWriter(hostOwnsDisplay: Bool) async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        var resets = 0
        engine.displayResetRequestedForTesting = { resets += 1 }
        var options = LoadOptions(nativeRemoteHLS: true, autoplay: false)
        options.audioOnly = !hostOwnsDisplay
        if hostOwnsDisplay { options.displayCriteriaOwner = .host }
        engine.startDisplayPreparation(samplesCadence: true) { _ in
            Issue.record("The discarded preparation wrote display criteria")
            return .applied
        }
        engine.audioSessionCategoryWaitForTesting = { [weak engine] in await engine?.displayPreparation?.value }
        try await engine.load(url: URL(string: "http://127.0.0.1:9/master.m3u8")!, options: options)
        #expect(resets == 1)
    }

    @Test("An SDR quality change keeps a matching rate and releases a conflicting one",
          arguments: [24000.0 / 1001, nil, 30.0] as [Double?])
    func keepsRateOnly(rate: Double?) async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        var resets = 0
        engine.displayResetRequestedForTesting = { resets += 1 }
        engine.displayCriteria.apply(format: .sdr, frameRate: 23.976, codecTag: nil, omitColorExtensions: false)
        try await engine.load(url: URL(string: "http://127.0.0.1:9/master.m3u8")!,
                              options: LoadOptions(nativeRemoteHLS: true, autoplay: false))
        let host = try #require(engine.nativeHost)
        engine.playbackHost(host, didDetectVideoFormat: .sdr, frameRate: rate, codecName: "h264")
        #expect(resets == (rate == 30 ? 1 : 0))
    }

    @Test("An old item's late SDR reading leaves the next title's preparation alone", arguments: [true, false])
    func lateReading(samplesCadence: Bool) async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        try await engine.load(url: URL(string: "http://127.0.0.1:9/master.m3u8")!,
                              options: LoadOptions(nativeRemoteHLS: true, autoplay: false))
        let host = try #require(engine.nativeHost)
        var resets = 0
        engine.displayResetRequestedForTesting = { resets += 1 }
        engine.startDisplayPreparation(samplesCadence: samplesCadence) { _ in .willSwitch }
        engine.playbackHost(host, didDetectVideoFormat: .sdr, frameRate: 24, codecName: "h264")
        #expect(resets == 0)
        #expect(await engine.consumeDisplayPreparation(generation: engine.loadGeneration))
    }

    @Test("Server SDR releases the previous picture mode once, with or without preparation",
          arguments: [true, false])
    func remoteSDR(prepared: Bool) async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        var resets = 0
        engine.displayResetRequestedForTesting = { resets += 1 }
        if prepared { engine.startDisplayPreparation(samplesCadence: false) { _ in .willSwitch } }
        let url = URL(string: "http://127.0.0.1:9/master.m3u8")!
        try await engine.load(url: url, options: LoadOptions(nativeRemoteHLS: true, autoplay: false))
        let host = try #require(engine.nativeHost)
        #expect(!engine.displayPreparedAhead)
        #expect(resets == 0)
        for rate in [24.0, 30.0] {
            engine.playbackHost(host, didDetectVideoFormat: .sdr, frameRate: rate, codecName: "h264")
        }
        #expect(resets == 1)
    }
}
