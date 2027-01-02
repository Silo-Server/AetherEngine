import AetherLibavcodec
import AetherLibavutil
import Foundation
import os
import Testing
@testable import AetherEngine

/// AE#1494: the provider decides from its restart anchor and the cache's write front whether a missing segment is on
/// its way. A revive after an outage moved neither, so a gap in the stored film counted as covered by a producer that
/// was parked far below it, and playback froze there.
@Suite("The producer that runs decides what is on its way", .timeLimit(.minutes(3)))
struct EngineRestartCoverageTests {

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var fired: [Int] = []
        func record(_ index: Int) { lock.withLock { fired.append(index) } }
        var all: [Int] { lock.withLock { fired } }
    }

    private static let plan = (0..<200).map { (index: Int) -> HLSVideoEngine.Segment in
        .init(startPts: Int64(index) * 4_000, endPts: Int64(index + 1) * 4_000,
              startSeconds: Double(index) * 4, durationSeconds: 4)
    }

    /// A session whose producers die at once, since nothing is behind its demuxer. They stay installed, and `write(_:)`
    /// stands for what the current one has written. The waits are long enough that a request which waits before it
    /// restarts is told apart from one that restarts at once.
    private final class Session: @unchecked Sendable {
        let engine = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/witness.mkv"), dvModeAvailable: false)
        let cache: SegmentCache
        let recorder = Recorder()
        private let written = OSAllocatedUnfairLock<(producer: UInt64, front: Int)?>(initialState: nil)
        private var codecpar = avcodec_parameters_alloc()
        var provider: VideoSegmentProvider { engine.provider! }

        init(anchor: Int, slice: TimeInterval = 120, forwardWait: TimeInterval = 120,
             cache: SegmentCache = SegmentCache(forwardWindow: 60, backwardWindow: 60, retentionBudgetBytes: 512 * 1024 * 1024)) {
            self.cache = cache
            codecpar!.pointee.codec_id = AV_CODEC_ID_H264
            codecpar!.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            engine.readErrorReviveGate = ReviveBudget(maxAttempts: 0)
            engine.segmentPlan = plan
            engine.cache = cache
            engine.demuxer = Demuxer()
            engine.savedVideoConfig = .init(codecpar: UnsafePointer(codecpar!), timeBase: AVRational(num: 1, den: 1000),
                                            codecTagOverride: nil)
            engine.provider = VideoSegmentProvider(
                cache: cache, segments: plan, codecsString: "avc1", supplementalCodecs: nil,
                resolution: (1280, 720), videoRange: .sdr, frameRate: 24, hdcpLevel: nil, sourceBitrate: 4_000_000,
                restartHandler: { [recorder] in recorder.record($0) },
                restartActivity: { [weak engine] in engine?.restartInFlight ?? false },
                activeProducerBase: { [weak engine] in engine?.currentProducerBaseIndex },
                activeWriteFront: { [weak engine, written] in
                    let last = written.withLock { $0 }
                    return last?.producer == engine?.producer?.epoch ? last?.front ?? .min : .min
                },
                initialRestartIndex: anchor, repositionWaitSlice: slice, sparseHoleWaitSlice: slice,
                forwardBackpressureWaitSeconds: forwardWait)
        }
        func store(_ indexes: some Sequence<Int>) { for index in indexes { cache.store(index: index, data: Data([1])) } }
        func write(_ indexes: ClosedRange<Int>) {
            store(indexes)
            let epoch = engine.producer?.epoch ?? 0
            written.withLock { $0 = (epoch, indexes.upperBound) }
        }
        func revive(at index: Int, writing indexes: ClosedRange<Int>) {
            engine.requestRestart(at: index, authoritative: true, keepsPlaying: true)
            write(indexes)
        }
        /// The serve blocks, so it gets a thread of its own. False when it ended empty.
        func request(_ index: Int) async -> Bool {
            await withCheckedContinuation { done in
                Thread.detachNewThread { done.resume(returning: self.provider.mediaSegment(at: index) != nil) }
            }
        }
        deinit {
            cache.close(); engine.stop()
            avcodec_parameters_free(&codecpar)
        }
    }

    /// The lost producer opened at `anchor` and left everything through seg90 but seg75.
    @Test("AE#1494: a gap above a revived producer restarts at once", arguments: [0, 75, 80])
    func gapAboveTheRevivedProducerRestarts(anchor: Int) async throws {
        let session = Session(anchor: anchor)
        session.store((40...90).filter { $0 != 75 })
        session.revive(at: 52, writing: 52...60)
        Thread.detachNewThread { _ = session.provider.mediaSegment(at: 75) }
        #expect(try await waitFor(upTo: .seconds(10)) { session.recorder.all == [75] }, "waits for a producer that parks at seg61")
        session.cache.close()
    }

    /// The film after the picture is all that plays while the source is down.
    @Test("A revive keeps the film stored ahead of it")
    func reviveKeepsStoredFilm() {
        let cache = SegmentCache(forwardWindow: 2, backwardWindow: 20), session = Session(anchor: 0, cache: cache)
        for index in 0...10 { cache.declareTarget(index); session.store([index]) }
        cache.declareTarget(2)
        session.revive(at: 2, writing: 2...2)
        cache.declareTarget(2)
        #expect(cache.indexRange()! == (0, 10))
    }

    @Test("A wait that ran out before the revive does not condemn the revived producer")
    func oldMissDoesNotCondemnTheRevivedProducer() async {
        let session = Session(anchor: 52, slice: 0.05, forwardWait: 0.05)
        session.revive(at: 52, writing: 52...60)
        #expect(await !session.request(61))
        session.revive(at: 52, writing: 52...60)
        #expect(await !session.request(61))
        #expect(session.recorder.all.isEmpty, "the revived producer is about to write seg61")
    }

    @Test("Nor does a wait that began before the revive and runs out after it")
    func waitAcrossTheReviveDoesNotCondemnIt() async throws {
        let session = Session(anchor: 52, slice: 0.05, forwardWait: 1)
        session.revive(at: 52, writing: 52...60)
        async let served = session.request(61)
        try await waitFor { session.cache.targetIndex == 61 }
        session.revive(at: 52, writing: 52...60)
        #expect(await !served)
        #expect(await !session.request(61))
        #expect(session.recorder.all.isEmpty)
    }

    @Test("A request that gave up on one producer leaves its replacement alone")
    func verdictDoesNotOutliveItsProducer() async throws {
        let session = Session(anchor: 52, slice: 0.5, forwardWait: 0.05)
        session.revive(at: 52, writing: 52...60)
        #expect(await !session.request(61))
        async let served = session.request(61)
        try await waitFor { session.recorder.all == [61] }
        session.revive(at: 52, writing: 52...60)
        #expect(await !served)
        #expect(session.recorder.all == [61])
    }

    /// The handler returns at once when another restart is running, and that one's producer goes on writing.
    @Test("A restart that is only queued does not move the coverage")
    func queuedRestartDoesNotMoveTheCoverage() {
        let session = Session(anchor: 52)
        session.revive(at: 52, writing: 52...60)
        session.cache.declareTarget(60)
        #expect(session.provider.mediaSegmentURL(at: 20) == nil)
        #expect(session.recorder.all == [20])
        #expect(!session.provider.activeMarchCovers(20))
        #expect(session.provider.activeMarchCovers(61))
    }
}
