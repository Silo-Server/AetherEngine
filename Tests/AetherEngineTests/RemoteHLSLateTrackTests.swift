import AVFoundation
import Testing
@testable import AetherEngine

@MainActor
@Suite(.timeLimit(.minutes(3)))
struct RemoteHLSLateTrackTests {
    @Test("A paused item can publish its tracks after readiness and keep them through an empty read",
          arguments: [true, false])
    func pausedReadback(late: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        try await BlockingWork.detached {
            try ProbeTestFixtures.combined(videoData: DASHFixture.nativeVideo, audioData: DASHFixture.audio1).write(to: url)
        }.value
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        let host = NativeAVPlayerHost()
        engine.nativeHost = host
        var visible = !late
        var reads = 0
        host.readbackTracksForTesting = { item in
            reads += 1
            return visible ? item.tracks : []
        }
        try await engine.loadRemoteHLS(url: url, options: LoadOptions(nativeRemoteHLS: true, autoplay: false))
        let item = try #require(host.currentPlayerItem)
        func setTracksVisible(_ value: Bool, notifying key: String) {
            item.willChangeValue(forKey: key)
            visible = value
            item.didChangeValue(forKey: key)
        }
        try await waitFor { reads >= 2 || host.failure != nil }
        try #require(host.isReady)
        if late {
            #expect(engine.audioTracks.isEmpty)
            #expect(host.detectedVideoFormat == nil)
            setTracksVisible(true, notifying: "tracks")
        }
        try await waitFor { host.detectedVideoFormat != nil && !engine.audioTracks.isEmpty }
        #expect(host.detectedVideoFormat == .sdr)
        #expect(engine.sourceVideoCodecName == "h264")
        let audio = engine.audioTracks.map(\.id)
        try #require(!audio.isEmpty)
        // Repeat the ordinary ready read while the item temporarily lists no tracks.
        let before = reads
        setTracksVisible(false, notifying: "status")
        try await waitFor { reads >= before + 2 }
        #expect(engine.audioTracks.map(\.id) == audio)
        #expect(!host.transportIntentIsPlaying)
    }
}
