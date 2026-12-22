import Foundation
import Testing
@testable import AetherEngine

@Suite("Read-ahead limit")
struct ReadAheadLimitTests {
    /// A pump over a fixture with a keyframe every second, so one segment per second.
    private func makePump(cache: SegmentCache, limit: AtomicOptionalDouble, held: AtomicOptionalDouble) throws -> (HLSSegmentProducer, Demuxer) {
        let data = try #require(Data(base64Encoded: Issue234SideReaderSeekAnchorTests.fixtureBase64,
                                     options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "matroska")
        let videoIndex = demuxer.videoStreamIndex
        let stream = try #require(demuxer.stream(at: videoIndex))
        let producer = HLSSegmentProducer(
            demuxer: demuxer, videoStreamIndex: videoIndex,
            video: .init(codecpar: UnsafePointer(stream.pointee.codecpar),
                         timeBase: stream.pointee.time_base, codecTagOverride: nil),
            cache: cache, targetSegmentDurationSeconds: 1, videoFallbackDurationPts: 200,
            desiredFirstVideoTfdtPts: 0, segmentBoundaries: (0..<15).map { Int64($0) * 1000 },
            bufferAheadSegments: 64)
        producer.readAheadLimitProvider = { limit.get() }
        producer.consumerBufferedSecondsProvider = { held.get() }
        return (producer, demuxer)
    }

    @Test("The pump stops at the limit, follows the consumer and goes on without one", .timeLimit(.minutes(3)))
    func parksAtTheLimit() async throws {
        let cache = SegmentCache(forwardWindow: 64, backwardWindow: 4)
        defer { cache.close() }
        cache.declareTarget(0)
        let limit = AtomicOptionalDouble(4)
        let (producer, demuxer) = try makePump(cache: cache, limit: limit, held: AtomicOptionalDouble(1))
        defer { demuxer.close() }
        producer.start()
        defer { producer.stop() }

        // Playing segment 0 with a second in hand, 1...3 make four seconds. The next one would be more.
        try await waitFor { cache.highestStoredIndex == 4 }
        try await Task.sleep(for: .seconds(1.5))
        #expect(cache.highestStoredIndex == 4)
        #expect(cache.parkedSinceLastStore, "its next segment would count as a slow source")

        cache.declareTarget(2)
        try await waitFor { cache.highestStoredIndex == 6 }
        try await Task.sleep(for: .seconds(1.5))
        #expect(cache.highestStoredIndex == 6)

        limit.set(nil)
        cache.wakeWaiters()
        try await waitFor { cache.highestStoredIndex >= 12 }
    }

    /// AVPlayer may hold a minute and ask for more. Left alone, that request ends empty after 30 seconds, and
    /// its retry restarts the pump.
    @Test("A segment the consumer asked for is not held back, however much it holds", .timeLimit(.minutes(3)))
    func answersAWaitingRequest() async throws {
        let cache = SegmentCache(forwardWindow: 64, backwardWindow: 4)
        defer { cache.close() }
        cache.declareTarget(0)
        let (producer, demuxer) = try makePump(cache: cache, limit: AtomicOptionalDouble(4), held: AtomicOptionalDouble(60))
        defer { demuxer.close() }
        producer.start()
        defer { producer.stop() }

        for asked in 1...3 {
            cache.declareTarget(asked)
            try await waitFor { cache.highestStoredIndex == asked }
            try await Task.sleep(for: .seconds(0.7))
            #expect(cache.highestStoredIndex == asked, "nobody asked for the next one yet")
        }
    }

    /// The origin sends 50 MB a second, so a third of one fills the window.
    @Test("The open request ends at once and reading on asks for the rest", .timeLimit(.minutes(3)))
    func leavesTheLink() async throws {
        let server = try #require(ThrottledOriginServer(totalSize: 256 * 1024 * 1024))
        defer { server.stop() }
        let reader = AVIOReader(url: URL(string: "http://127.0.0.1:\(server.port)/movie.bin")!)
        defer { reader.markClosed(); reader.close() }
        try reader.open()
        reader.leaveLink(true)
        try await waitFor { reader.windowDiagnostics.parked && !reader.hasLiveConnectionForTesting }
        #expect(reader.windowDiagnostics.aheadBytes < 12 * 1024 * 1024, "the window filled up first")

        reader.leaveLink(false)
        let size = 256 * 1024, buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        var got = 0
        while got < 20 * 1024 * 1024 {
            let count = reader.read(into: buffer, size: Int32(size))
            guard count > 0 else { break }
            got += Int(count)
        }
        #expect(got >= 20 * 1024 * 1024)
    }
}
