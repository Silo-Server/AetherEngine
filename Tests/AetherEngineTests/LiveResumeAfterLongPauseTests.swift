import Foundation
import Testing
@testable import AetherEngine

@Suite("Live resume after a pause longer than the stored minute", .serialized, .timeLimit(.minutes(3)))
struct LiveResumeAfterLongPauseTests {
    /// The stored minute is always full, so its oldest keyframe goes with the next group of pictures.
    @Test("playback goes on inside the stored media, and stays there")
    @MainActor func resumesInsideTheStoredMedia() async throws {
        let answer = LiveReconnectFixture.answer(programme: 1, clock: 5_000, span: 0..<100)
        func bytes(_ seconds: Int) -> Int { answer.count / 100 * seconds }
        let reader = LiveReconnectReader([answer], limit: bytes(8))
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(isLive: true, autoplay: false, preferredDecodePath: .software)
        options.liveSourcePlacesStart = true
        try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
        let host = try #require(engine.softwareHost)
        engine.play()
        try await waitFor { host.currentTime > 1 }
        engine.pause()

        reader.release(upTo: bytes(90))
        try await waitFor { host.bufferedSessionTime > 88 }
        let before = host.seekGenerationForTesting
        engine.play()
        try await waitFor { host.currentTime > 20 }
        let behind = host.bufferedSessionTime - host.currentTime
        #expect(behind > 25 && behind < 35, "half the ring behind the newest media, not \(behind) s")

        // Three more groups of pictures at once.
        let landed = host.currentTime
        reader.release(upTo: bytes(93))
        try await waitFor { host.bufferedSessionTime > 91.5 }
        try await waitFor { host.currentTime > landed + 1 }
        #expect(host.seekGenerationForTesting == before + 1, "one jump")
        #expect(engine.errorInfo == nil)
    }
}
