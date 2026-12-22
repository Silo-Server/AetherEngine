import Foundation
import Testing
@testable import AetherEngine

@Suite("Read-ahead limit")
struct ReadAheadLimitTests {
    /// The fixture has a keyframe every second, so one segment per second.
    @Test("The pump stops at the limit, follows the consumer and goes on without one", .timeLimit(.minutes(3)))
    func parksAtTheLimit() async throws {
        let data = try #require(Data(base64Encoded: Issue234SideReaderSeekAnchorTests.fixtureBase64,
                                     options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "matroska")
        defer { demuxer.close() }
        let videoIndex = demuxer.videoStreamIndex
        let stream = try #require(demuxer.stream(at: videoIndex))

        let cache = SegmentCache(forwardWindow: 64, backwardWindow: 4)
        defer { cache.close() }
        cache.declareTarget(0)
        let producer = HLSSegmentProducer(
            demuxer: demuxer, videoStreamIndex: videoIndex,
            video: .init(codecpar: UnsafePointer(stream.pointee.codecpar),
                         timeBase: stream.pointee.time_base, codecTagOverride: nil),
            cache: cache, targetSegmentDurationSeconds: 1, videoFallbackDurationPts: 200,
            desiredFirstVideoTfdtPts: 0, segmentBoundaries: (0..<15).map { Int64($0) * 1000 },
            bufferAheadSegments: 64)
        let limit = AtomicOptionalDouble(4), held = AtomicOptionalDouble(1)
        producer.readAheadLimitProvider = { limit.get() }
        producer.consumerBufferedSecondsProvider = { held.get() }
        producer.start()
        defer { producer.stop() }

        // Playing segment 0 with a second in hand, 1...3 make four seconds. The next one would be more.
        try await waitFor { cache.highestStoredIndex == 4 }
        try await Task.sleep(for: .seconds(1.5))
        #expect(cache.highestStoredIndex == 4)

        cache.declareTarget(2)
        try await waitFor { cache.highestStoredIndex == 6 }
        try await Task.sleep(for: .seconds(1.5))
        #expect(cache.highestStoredIndex == 6)

        limit.set(nil)
        cache.wakeWaiters()
        try await waitFor { cache.highestStoredIndex >= 12 }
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
