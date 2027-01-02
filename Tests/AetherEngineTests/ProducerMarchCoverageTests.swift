import Testing
import Foundation
@testable import AetherEngine

/// AE#1217 device run: after a seek to 480 s and back to 60 s a retained band (seg120-135) stayed above
/// the active march. Every request inside the cache's min...max range took the interior-hole branch,
/// which waited only while `index - base <= forwardWaitWindow`. Nine segments into the march that was
/// false, so the request restarted the producer at the segment it was about to write: a `nativeScrub`
/// every ~8 s, `isSeeking` for each, and a stalled seek reported to the host.
@Suite(.timeLimit(.minutes(3)))
struct ProducerMarchCoverageTests {

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var fired: [Int] = []
        func record(_ idx: Int) { lock.lock(); fired.append(idx); lock.unlock() }
        var all: [Int] { lock.lock(); defer { lock.unlock() }; return fired }
    }

    private func segments(_ n: Int) -> [HLSVideoEngine.Segment] {
        (0..<n).map { i in
            HLSVideoEngine.Segment(startPts: Int64(i) * 4000, endPts: Int64(i + 1) * 4000,
                                   startSeconds: Double(i) * 4.0, durationSeconds: 4.0)
        }
    }

    /// `mediaSegment` blocks on the cache; it runs on a thread of its own, never the test's.
    private static func onOwnThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: body()) }
        }
    }

    private func makeProvider(cache: SegmentCache, recorder: Recorder, producerBase: Int) -> VideoSegmentProvider {
        VideoSegmentProvider(
            cache: cache, segments: segments(200), codecsString: "hvc1", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 24.0, hdcpLevel: nil,
            sourceBitrate: 6_000_000,
            restartHandler: { [weak cache] idx in
                recorder.record(idx)
                cache?.store(index: idx, data: Data(repeating: 0x41, count: 8))
            },
            restartActivity: { false },
            activeProducerBase: { producerBase },
            initialRestartIndex: producerBase,
            repositionWaitSlice: 0.05,
            repositionRideCapSeconds: 5.0,
            forwardBackpressureWaitSeconds: 0.3
        )
    }

    /// The band from the earlier seek, then a provider-fired restart at 15 that has written 15-23.
    private func deviceShapedCache() -> SegmentCache {
        let cache = SegmentCache(forwardWindow: 60, backwardWindow: 60,
                                 retentionBudgetBytes: 512 * 1024 * 1024)
        for i in 120...135 { cache.store(index: i, data: Data(repeating: 0xA1, count: 8)) }
        cache.resetHighWaterForRestart()
        for i in 15...23 { cache.store(index: i, data: Data(repeating: 0xA2, count: 8)) }
        return cache
    }

    @Test("AE#1217: the next segment of a march nine deep is waited for, not restarted")
    func nextSegmentOfALongMarchIsWaitedFor() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        // Kernel-scheduled thread, not a GCD timer: CI runners starve global-queue timers.
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.03)
            cache.store(index: 24, data: Data(repeating: 0xA3, count: 8))
        }
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 24) != nil })
        #expect(recorder.all.isEmpty)
    }

    @Test("AE#1217: an index past the front's forward window inside the band's range still restarts")
    func farIndexInsideTheBandRangeRestarts() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)

        // Front 23 + window 8 = 31; 40 is a scrub the march would take minutes to reach.
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 40) != nil })
        #expect(recorder.all == [40])
    }

    @Test("AE#1217: coverage runs from the base to the write front plus the forward window")
    func coverageFollowsTheFront() {
        #expect(VideoSegmentProvider.producerMarchCovers(index: 24, base: 15, front: 23))
        #expect(VideoSegmentProvider.producerMarchCovers(index: 31, base: 15, front: 23))
        #expect(!VideoSegmentProvider.producerMarchCovers(index: 32, base: 15, front: 23))
        #expect(!VideoSegmentProvider.producerMarchCovers(index: 14, base: 15, front: 23))
        // Before its first write the front reads below the base; the base's own window still counts.
        #expect(VideoSegmentProvider.producerMarchCovers(index: 23, base: 15, front: -1))
    }

    @Test("AE#1217: a restart for the segment after the previous request is traced to read-ahead")
    func restartAfterTheBandIsReadAhead() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)
        // The player reads the band to its end, then asks for the next segment: device run, seg137.
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 135) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 136) != nil })
        #expect(recorder.all == [136])
        #expect(provider.takeReadAheadRestart(136))
        #expect(!provider.takeReadAheadRestart(136), "answers once")
    }

    @Test("AE#1217: a restart for a jump is a scrub")
    func restartForAJumpIsAScrub() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 60) != nil })
        #expect(recorder.all == [60])
        #expect(!provider.takeReadAheadRestart(60))
    }

    @Test("AE#1217: one or two past the previous request continue the run, nothing else does")
    func whatContinuesARun() {
        #expect(VideoSegmentProvider.requestContinuesRun(index: 33, previous: 32))
        #expect(VideoSegmentProvider.requestContinuesRun(index: 34, previous: 32))
        #expect(!VideoSegmentProvider.requestContinuesRun(index: 35, previous: 32))
        #expect(!VideoSegmentProvider.requestContinuesRun(index: 32, previous: 32))
        #expect(!VideoSegmentProvider.requestContinuesRun(index: 15, previous: 136))
    }

    /// Nothing serves these requests, so each one fires a restart and runs out of time, as during an outage. Seg58 is
    /// stored, and a band from an earlier seek keeps the producer out of reach.
    private func outageProvider(_ restarts: RestartReasons) -> (VideoSegmentProvider, SegmentCache) {
        let cache = SegmentCache(forwardWindow: 120, backwardWindow: 120)
        for index in [58] + Array(150...160) { cache.store(index: index, data: Data([1])) }
        let provider = VideoSegmentProvider(
            cache: cache, segments: segments(200), codecsString: "hvc1", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 24.0, hdcpLevel: nil, sourceBitrate: 6_000_000,
            restartHandler: { restarts.record($0) }, restartActivity: { false }, activeProducerBase: { 150 },
            initialRestartIndex: 150, repositionWaitSlice: 0.01, sparseHoleWaitSlice: 0.01, forwardBackpressureWaitSeconds: 0.01)
        restarts.provider = provider
        return (provider, cache)
    }

    private final class RestartReasons: @unchecked Sendable {
        private let lock = NSLock()
        private var fired: [(index: Int, isReadAhead: Bool)] = []
        weak var provider: VideoSegmentProvider?
        func record(_ index: Int) {
            let isReadAhead = provider?.takeReadAheadRestart(index) ?? false
            lock.withLock { fired.append((index, isReadAhead)) }
        }
        var indexes: [Int] { lock.withLock { fired.map(\.index) } }
        var readAhead: [Int] { lock.withLock { fired.filter(\.isReadAhead).map(\.index) } }
    }

    private func request(_ indexes: [Int], of provider: VideoSegmentProvider) async {
        for index in indexes { #expect(await Self.onOwnThread { provider.mediaSegment(at: index) == nil }) }
    }

    @Test("AE#1494: a segment served straight from its file is part of the run")
    func fileServeContinuesTheRun() async {
        let restarts = RestartReasons(), (provider, cache) = outageProvider(restarts)
        defer { cache.close() }
        let run = provider.noteSegmentRequest(58)
        #expect(provider.mediaSegmentURL(at: 58) != nil)
        provider.didServeMediaSegment(index: 58, delivered: true, run: run)
        await request([59], of: provider)
        #expect(restarts.readAhead == [59])
    }

    @Test("AE#1496: with two requests out, a retry of either one is no jump")
    func retryOfAnUnfinishedRequestIsNoJump() async {
        let restarts = RestartReasons(), (provider, cache) = outageProvider(restarts)
        defer { cache.close() }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 58) != nil })
        await request([59, 60, 61, 60], of: provider)
        provider.didServeMediaSegment(index: 60, delivered: false, run: provider.noteSegmentRequest(60))
        await request([61, 60], of: provider)
        #expect(restarts.indexes == [59, 60, 61, 60, 61, 60])
        #expect(restarts.readAhead == restarts.indexes)
    }

    @Test("A jump back to a segment that arrived, or that a jump left behind, is still a jump")
    func jumpBackIsStillAJump() async {
        let restarts = RestartReasons(), (provider, cache) = outageProvider(restarts)
        defer { cache.close() }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 58) != nil })
        await request([59, 60, 61], of: provider)
        for index in 59...61 {
            provider.didServeMediaSegment(index: index, delivered: true, run: provider.noteSegmentRequest(index))
        }
        await request([60, 61, 100, 60], of: provider)
        #expect(Set(restarts.indexes) == [59, 60, 61, 100])
        #expect(restarts.readAhead == [59, 60, 61, 61], "neither later restart at 60 continued the run")
    }

    /// The send of a large segment can go on while the player has already jumped away and come back.
    @Test("A delivery from before a jump does not end the same segment's new request")
    func lateDeliveryLeavesTheNewRequestOpen() async {
        let restarts = RestartReasons(), (provider, cache) = outageProvider(restarts)
        defer { cache.close() }
        await request([59, 60], of: provider)
        let earlier = provider.noteSegmentRequest(60)
        await request([40, 59, 60], of: provider)
        provider.didServeMediaSegment(index: 60, delivered: true, run: earlier)
        await request([61, 60], of: provider)
        #expect(restarts.indexes.last == 60)
        #expect(restarts.readAhead == [60, 60, 61, 60])
    }
}
