import AetherLibavcodec
import AetherLibavutil
import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// AE#1457: a restarted producer begins at the keyframe of the target's segment, and AVPlayer has nothing at the target
/// before the first fragment is complete. On a slow link the seek deadline took that for a dead producer and restarted
/// it, which started the segment over.
@Suite("A seek whose segment is still arriving keeps its producer", .timeLimit(.minutes(3)))
struct SlowSeekProgressTests {

    /// Segments of 2 s, 7 s and 3 s, over and over. `install(at:)` puts in a producer that has not finished, and
    /// `receive(_:)` lets a producer's own reader hear from the source.
    private final class Session {
        let engine = HLSVideoEngine(url: URL(fileURLWithPath: "/nonexistent/slow.mkv"), dvModeAvailable: false)
        let cache = SegmentCache(forwardWindow: 60, backwardWindow: 60)
        private let origin: RangeFilesOrigin
        private var codecpar = avcodec_parameters_alloc()

        init() throws {
            origin = try #require(RangeFilesOrigin())
            origin.serve("/film.mp4", try ProbeTestFixtures.hdr10Plus())
            codecpar!.pointee.codec_id = AV_CODEC_ID_H264
            codecpar!.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            var start = 0.0
            engine.segmentPlan = (0..<21).map { index in
                let duration = [2.0, 7, 3][index % 3]
                defer { start += duration }
                return .init(startPts: Int64(start * 1_000), endPts: Int64((start + duration) * 1_000), startSeconds: start, durationSeconds: duration)
            }
            engine.cache = cache
            engine.demuxer = Demuxer()
            engine.savedVideoConfig = .init(codecpar: UnsafePointer(codecpar!), timeBase: AVRational(num: 1, den: 1000),
                                            codecTagOverride: nil)
        }
        func install(at index: Int) throws -> HLSSegmentProducer {
            let producer = try engine.makeProducer(baseIndex: index, demuxerOverride: Demuxer())
            engine.producer = producer
            return producer
        }
        func receive(_ producer: HLSSegmentProducer) throws {
            try producer.demuxer.open(url: try #require(URL(string: origin.baseURL + "/film.mp4")))
        }
        deinit {
            engine.producer = nil; engine.stop(); cache.close(); origin.stop()
            avcodec_parameters_free(&codecpar)
        }
    }

    /// 15 s is in segment 4, which runs from 14 to 21 s.
    @Test("New bytes of the producer at the target's segment are progress, until the segment is stored")
    func whatCountsAsProgress() throws {
        let session = try Session(), engine = session.engine
        let producer = try session.install(at: 4)
        #expect(!engine.segmentProgress(atPlaylistTime: 15, since: nil).isArriving)
        try session.receive(producer)
        let heard = engine.segmentProgress(atPlaylistTime: 15, since: nil)
        #expect(heard.isArriving)
        #expect(!engine.segmentProgress(atPlaylistTime: 22, since: nil).isArriving, "the producer opened elsewhere")
        #expect(!engine.segmentProgress(atPlaylistTime: 15, since: heard.reading).isArriving, "nothing since the last look")

        session.cache.store(index: 4, data: Data([1]))
        #expect(!engine.segmentProgress(atPlaylistTime: 15, since: nil).isArriving)
    }

    @Test("What another reader or an earlier producer received is no progress")
    func othersBytesAreNoProgress() throws {
        let session = try Session(), engine = session.engine
        let earlier = try session.install(at: 4)
        try session.receive(earlier)
        let reading = engine.segmentProgress(atPlaylistTime: 15, since: nil).reading
        engine.retireDemuxer(earlier.demuxer)
        _ = try session.install(at: 4)
        #expect(!engine.segmentProgress(atPlaylistTime: 15, since: nil).isArriving)
        #expect(!engine.segmentProgress(atPlaylistTime: 15, since: reading).isArriving)

        let onTheSameReader = try engine.makeProducer(baseIndex: 4, demuxerOverride: earlier.demuxer)
        engine.producer = onTheSameReader
        #expect(!engine.segmentProgress(atPlaylistTime: 15, since: nil).isArriving, "read before this producer was made")
    }

    @Test("A segment that the producer has written and the cache dropped again is not arriving")
    func passedSegmentIsNoProgress() throws {
        let session = try Session()
        let producer = try session.install(at: 4)
        try session.receive(producer)
        producer.epochHighestCapturedBox.withLock { $0 = 6 }
        #expect(!session.engine.segmentProgress(atPlaylistTime: 15, since: nil).isArriving)
    }

    // MARK: - The deadline's steps

    private func step(_ recovery: inout SeekDeadlineRecovery, arriving: Bool, starved: Bool = true, beyond: Bool = false) -> SeekDeadlineRecovery.Step {
        recovery.next(targetIsland: 0, isStarved: starved, isBeyondCoverage: beyond, isArriving: arriving)
    }

    @Test("A source that stops after the last extension still gets its one restart")
    func lateSilenceStillRestarts() {
        var recovery = SeekDeadlineRecovery()
        for _ in 0..<4 { #expect(step(&recovery, arriving: true) == .extend) }
        #expect(step(&recovery, arriving: true) == .seekAgain(restarts: false))
        #expect(step(&recovery, arriving: false) == .wait(restarts: true))
        for _ in 0..<3 { #expect(step(&recovery, arriving: false) == .wait(restarts: false)) }
        #expect(step(&recovery, arriving: false) == .giveUp)
    }

    @Test("A source that never stops sending does not stretch the wait")
    func steadyProgressStaysBounded() {
        var recovery = SeekDeadlineRecovery(), steps = [SeekDeadlineRecovery.Step]()
        while steps.last != .giveUp, steps.count < 20 { steps.append(step(&recovery, arriving: true)) }
        #expect(steps == Array(repeating: .extend, count: 4) + [.seekAgain(restarts: false)]
                + Array(repeating: .wait(restarts: false), count: 4) + [.giveUp])
    }

    @Test("A seek that nothing arrives for restarts at the first deadline")
    func silentSourceRestartsAtOnce() {
        for beyond in [false, true] {
            var recovery = SeekDeadlineRecovery()
            #expect(step(&recovery, arriving: false, beyond: beyond) == .seekAgain(restarts: true))
            #expect(step(&recovery, arriving: false) == .wait(restarts: false))
        }
    }

    @Test("A producer that took over at the target while the deadline looked is not restarted")
    func freshProducerAtTheTargetIsKept() {
        var recovery = SeekDeadlineRecovery()
        #expect(step(&recovery, arriving: true, beyond: true) == .extend)
    }

    // MARK: - What the deadline reads from AVPlayer

    /// AE#1459: on macOS `currentTime()` is the target already, and the range there made the old picture look buffered.
    @Test("The buffer is measured from the picture, not from the target")
    func bufferIsMeasuredFromThePicture() {
        let forward = NativeAVPlayerHost.seekBufferSnapshot(ranges: [(300, 305)], target: 301.5, rendered: 18, excludeAtOrAbove: nil)
        #expect(seekIsWedged(renderedTime: 18, bufferedEnd: forward.bufferedEnd))
        #expect(forward.targetIsland == 4.5)
        let back = NativeAVPlayerHost.seekBufferSnapshot(ranges: [(300, 305)], target: 101.5, rendered: 300, excludeAtOrAbove: 300)
        #expect(!seekIsWedged(renderedTime: 300, bufferedEnd: back.bufferedEnd))
        #expect(back.targetIsland == 0)
    }

    /// The read leaves the main actor, and a stalled media server can hold it for seconds (AE#422).
    @Test("A seek that was replaced during its read of AVPlayer leaves the new one alone")
    @MainActor
    func replacedSeekLeavesTheClock() async throws {
        let engine = try AetherEngine(), host = NativeAVPlayerHost()
        defer { engine.stop() }
        host.avPlayer.replaceCurrentItem(with: AVPlayerItem(url: URL(string: "http://127.0.0.1:9/slow.mp4")!))
        engine.nativeHost = host
        let gate = DispatchSemaphore(value: 0)
        NativeAVPlayerHost.offMainReadQueue.async { gate.wait() }
        var isOpen = false
        defer { if !isOpen { gate.signal() } }

        let seekGen = engine.advanceSeekGeneration()
        engine.setSeekSlot(\.programmatic, inFlight: true, target: 100)
        let seek = Task { @MainActor in
            // An idle player reports any target as reached at once. No landing is within a tolerance below zero.
            await engine.awaitNativeSeekWithRecovery(
                target: 100, clockTarget: 100, tolerance: -1, gen: engine.loadGeneration, seekGen: seekGen)
        }
        // Set right before the read, with no suspension in between.
        try await waitFor { engine.pendingRecoverySeekDeadlineExpired }
        _ = engine.advanceSeekGeneration()
        engine.clock.currentTime = 42
        gate.signal(); isOpen = true
        #expect(await !seek.value)
        #expect(engine.clock.currentTime == 42)
    }
}
