import Foundation
import Testing
@testable import AetherEngine

/// silo-apple#1681: a source that is gone for good ended the session as soon as the revives were spent, and the
/// host's new load threw away minutes of media that were already stored.
@Suite("A lost source plays its stored media before it fails", .timeLimit(.minutes(3)))
struct LostSourcePlaysStoredMediaTests {

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _position = 0.0, _failures: [Int32] = [], _seeks: [Bool] = []
        var position: Double { get { lock.withLock { _position } } set { lock.withLock { _position = newValue } } }
        var failures: [Int32] { lock.withLock { _failures } }
        var seeks: [Bool] { lock.withLock { _seeks } }
        func fail(_ code: Int32) { lock.withLock { _failures.append(code) } }
        func seek(_ inFlight: Bool) { lock.withLock { _seeks.append(inFlight) } }
    }

    /// A session of twenty 4 s segments, the first ten stored unless told otherwise, whose playhead is `recorder.position`.
    private func session(_ recorder: Recorder, revives: Int, stored: Range<Int> = 0..<10, inMemory: Bool = false, aheadBytes: Int = 1 << 20) -> (HLSVideoEngine, SegmentCache) {
        let segments = (0..<20).map { (index: Int) -> HLSVideoEngine.Segment in
            let start = Int64(index) * 4_000
            return .init(startPts: start, endPts: start + 4_000, startSeconds: Double(index) * 4, durationSeconds: 4)
        }
        let cache = SegmentCache(forwardWindow: 60, backwardWindow: 60,
                                 memoryLimits: inMemory ? SegmentMemoryLimits(aheadBytes: aheadBytes, playedBytes: 1 << 20) : nil)
        for index in stored { cache.store(index: index, data: Data([1])) }
        let engine = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/witness.mkv"), dvModeAvailable: false)
        engine.readErrorReviveGate = ReviveBudget(maxAttempts: revives)
        engine.currentPlaybackPositionProvider = { recorder.position }
        engine.onVODSourceFailed = { code, _, _ in recorder.fail(code) }
        engine.onSeekStateChanged = { inFlight, _ in recorder.seek(inFlight) }
        engine.withSession {
            $0.cache = cache
            $0.segmentPlan = segments
            $0.provider = VideoSegmentProvider(
                cache: cache, segments: segments, codecsString: "hvc1", supplementalCodecs: nil,
                resolution: (1920, 1080), videoRange: .sdr, frameRate: 24, hdcpLevel: nil,
                sourceBitrate: 4_000_000, restartHandler: { _ in })
        }
        return (engine, cache)
    }

    @Test("The failure waits until little stored media is left, in files or in memory", arguments: [false, true])
    func failureWaitsForTheStoredMedia(inMemory: Bool) async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0, inMemory: inMemory)
        defer { cache.close() }
        engine.handleVODReadErrorExit(-5)
        engine.handleVODReadErrorExit(-5)
        #expect(try await waitFor(upTo: .seconds(3)) { !recorder.failures.isEmpty } == false, "40 s are stored")

        recorder.position = 31
        try await waitFor { !recorder.failures.isEmpty }
        #expect(recorder.failures == [-5], "published once")
    }

    @Test("Memory pressure in a pause keeps the media ahead until the source delivers again", arguments: [0, 3])
    func pressureKeepsWhatCannotBeLoadedAgain(revives: Int) {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: revives, inMemory: true)
        defer { cache.close() }
        #expect(!engine.pausedMediaCanBeLoadedAgain, "nobody said it is paused")
        engine.playIntentProvider = { false }
        #expect(engine.pausedMediaCanBeLoadedAgain)
        engine.handleVODReadErrorExit(-5)
        #expect(!engine.pausedMediaCanBeLoadedAgain)
        cache.store(index: 10, data: Data([1]))
        #expect(engine.pausedMediaCanBeLoadedAgain)
    }

    @Test("The cache asks the session before a warning drops what is ahead")
    func warningFollowsTheSource() {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0, inMemory: true, aheadBytes: 8)
        defer { cache.close() }
        engine.connectMemory(cache)
        engine.playIntentProvider = { false }
        cache.declareTarget(0)
        engine.handleVODReadErrorExit(-5)
        cache.noteMemoryPressure(.warning)
        #expect(cache.residentIndexRanges() == [0...9], "the source is lost")
        cache.store(index: 10, data: Data([1]))
        cache.noteMemoryPressure(.warning)
        #expect(cache.residentIndexRanges() == [0...3], "it is back, and half of the limit is left")
        recorder.position = 9
        cache.noteMemoryPressure(.warning)
        #expect(cache.residentIndexRanges() == [0...3], "AVPlayer's last request is earlier than the picture")
        cache.declareTarget(2)
        #expect(cache.residentIndexRanges() == [2...3], "played media goes")
    }

    @Test("A seek past the stored media does not wait")
    func seekPastTheStoredMediaFails() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        engine.recoverySeekTargetProvider = { 60 }
        engine.handleVODReadErrorExit(-5)
        #expect(recorder.failures == [-5])
    }

    /// The rendered position does not move until such a seek lands.
    @Test("A seek past the stored media ends a wait that has begun")
    func seekPastTheStoredMediaEndsTheWait() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        engine.handleVODReadErrorExit(-5)
        #expect(recorder.failures.isEmpty)
        cache.declareTarget(15)
        try await waitFor { !recorder.failures.isEmpty }
    }

    /// Picture in Picture skips on the AVPlayer itself, so the engine knows no target.
    @Test("A native seek into the segment after the stored media ends a wait")
    func nativeSeekToTheNextSegmentEndsTheWait() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        recorder.position = 20
        engine.handleVODReadErrorExit(-5)
        cache.declareTarget(10)
        try await waitFor { !recorder.failures.isEmpty }
    }

    /// AVPlayer may still ask for the segment after the stored ones when the viewer pauses.
    @Test("A pause does not use up the stored media")
    func pauseKeepsWaiting() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        engine.playIntentProvider = { false }
        recorder.position = 20
        engine.handleVODReadErrorExit(-5)
        cache.declareTarget(10)
        #expect(try await waitFor(upTo: .seconds(13)) { !recorder.failures.isEmpty } == false)
    }

    @Test("Reading ahead to the end of the stored media is no seek")
    func readAheadIsNoSeek() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        cache.declareTarget(10)
        engine.handleVODReadErrorExit(-5)
        #expect(recorder.failures.isEmpty)
    }

    @Test("New media ends the wait")
    func newMediaEndsTheWait() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        engine.handleVODReadErrorExit(-5)
        cache.store(index: 10, data: Data([1]))
        try await waitFor { engine.withSession { $0.lostSourceWait?.epoch } == nil }
        recorder.position = 39
        #expect(try await waitFor(upTo: .seconds(3)) { !recorder.failures.isEmpty } == false)
    }

    /// A source cut every few seconds delivers a little in between. The wait looks once a second, so it can miss that
    /// the source was back and lost again.
    @Test("A source lost again before the wait saw its new media still fails")
    func lostAgainStillFails() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        engine.handleVODReadErrorExit(-5)
        cache.store(index: 10, data: Data([1]))
        engine.handleVODReadErrorExit(-5)
        recorder.position = 35
        try await waitFor { !recorder.failures.isEmpty }
    }

    @Test("A second error that ends the session ends the wait too")
    func secondErrorPublishesOnce() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        engine.handleVODReadErrorExit(-5)
        recorder.position = 31
        engine.handleVODReadErrorExit(-5)
        #expect(recorder.failures == [-5])
        #expect(try await waitFor(upTo: .seconds(4)) { recorder.failures.count > 1 } == false)
    }

    @Test("A title stored to its end needs no source")
    func storedToTheEndDoesNotFail() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0)
        defer { cache.close() }
        for index in 10..<20 { cache.store(index: index, data: Data([1])) }
        recorder.position = 60
        engine.handleVODReadErrorExit(-5)
        for position in [78.0, 80] {
            recorder.position = position
            #expect(try await waitFor(upTo: .seconds(3)) { !recorder.failures.isEmpty } == false, "at \(position) of 80 s")
        }
    }

    @Test("A seek back to media that is no longer stored ends a wait")
    func seekToEvictedMediaEndsTheWait() async throws {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 0, stored: 5..<15)
        defer { cache.close() }
        recorder.position = 24
        engine.handleVODReadErrorExit(-5)
        #expect(recorder.failures.isEmpty)
        cache.declareTarget(1)
        try await waitFor { !recorder.failures.isEmpty }
    }

    @Test("Only a restart that serves a seek gets a moment, and not its whole retry ladder")
    func onlyASeekGetsAMoment() {
        func ends(_ ahead: Double, _ seek: Bool, _ finished: Bool, _ drained: Double) -> Bool {
            HLSVideoEngine.lostSourceEndsSession(aheadSeconds: ahead, seekWaits: seek, producerFinished: finished, secondsDrained: drained)
        }
        #expect(!ends(11, false, true, 0))
        #expect(ends(10, false, false, 1), "playback needs a replacement now, whatever a read-ahead restart does")
        #expect(!ends(0, true, true, 1))
        #expect(ends(0, true, true, 2))
        #expect(!ends(0, true, false, 9))
        #expect(ends(0, true, false, 10))
    }

    /// Playback goes on through such a revive, so the "seek" to the playhead could never land: it read as a seek
    /// that hangs for as long as the session lived.
    @Test("A revive is reported as a seek only when playback waits for it")
    func reviveOverStoredMediaIsNoSeek() {
        let recorder = Recorder(), (engine, cache) = session(recorder, revives: 2)
        defer { cache.close() }
        engine.handleVODReadErrorExit(-5)
        #expect(recorder.seeks.isEmpty)

        recorder.position = 60
        engine.handleVODReadErrorExit(-5)
        #expect(recorder.seeks == [true, false])
    }
}
