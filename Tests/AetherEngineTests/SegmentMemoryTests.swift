import Foundation
import Testing
@testable import AetherEngine

/// `LoadOptions.segmentMemoryLimits`: a VOD session that keeps its segments in memory instead of in files.
@Suite("Segments held in memory", .timeLimit(.minutes(3)))
struct SegmentMemoryTests {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func get() -> Value { lock.withLock { value } }
        func set(_ new: Value) { lock.withLock { value = new } }
    }

    /// Segments of 100 bytes.
    private func makeCache(ahead: Int, played: Int, picture: Box<Int>? = nil) -> SegmentCache {
        let cache = SegmentCache(forwardWindow: 64, backwardWindow: 64,
                                 memoryLimits: SegmentMemoryLimits(aheadBytes: ahead, playedBytes: played))
        if let picture { cache.memoryState.pictureIndexProvider = { picture.get() } }
        return cache
    }
    private func bytes(_ index: Int, count: Int = 100) -> Data { Data(repeating: UInt8(truncatingIfNeeded: index), count: count) }
    private func fill(_ cache: SegmentCache, _ range: ClosedRange<Int>) {
        for index in range { _ = cache.memoryIsFull(head: index); cache.store(index: index, data: bytes(index)) }
        _ = cache.memoryIsFull(head: range.upperBound + 1)
    }
    private func filesWritten(by cache: SegmentCache) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: cache.sessionDir.path)) ?? []).filter { $0.contains("seg-") }
    }

    // MARK: - Buffer

    @Test("A buffer is read while it grows, survives its owner while read, and reports when the system took it")
    func bufferLifecycle() throws {
        let store = SegmentMemoryStore(limits: SegmentMemoryLimits(aheadBytes: 1 << 20, playedBytes: 0))
        let name = URL(fileURLWithPath: "/a"), buffer = try #require(store.create(name))
        #expect(bytes(1, count: 40_000).withUnsafeBytes { buffer.append($0.baseAddress!, count: 40_000) })
        #expect(buffer.read(from: 39_990) == bytes(1, count: 10))
        #expect(buffer.setReclaimable(true) && buffer.isIntact)
        buffer.reclaimForTesting()
        #expect(buffer.read()?.count == 40_000, "still being written, so never reclaimable")

        buffer.seal()
        #expect(!bytes(1).withUnsafeBytes { buffer.append($0.baseAddress!, count: 100) }, "sealed")
        var held = buffer.read()
        buffer.reclaimForTesting()
        #expect(buffer.isIntact && held == bytes(1, count: 40_000), "somebody reads it")
        held = nil
        buffer.reclaimForTesting()
        #expect(!buffer.isIntact && buffer.read() == nil && !buffer.setReclaimable(false))

        let other = try #require(store.create(URL(fileURLWithPath: "/b")))
        #expect(bytes(2).withUnsafeBytes { other.append($0.baseAddress!, count: 100) })
        let kept = try #require(other.read())
        store.removeAll()
        #expect(kept == bytes(2))
        #expect(!bytes(1, count: 2 << 20).withUnsafeBytes { other.append($0.baseAddress!, count: 2 << 20) }, "the region is the ceiling")
    }

    // MARK: - What is kept

    @Test("From the picture on nothing is evicted, played media is bounded, nearest first")
    func playedMediaIsBounded() {
        let picture = Box(0), cache = makeCache(ahead: 1000, played: 250, picture: picture)
        defer { cache.close() }
        cache.declareTarget(0)
        fill(cache, 0...8)
        #expect(cache.count == 9)
        // AVPlayer asks for 7 while 5 is on screen: 5 and 6 still count as ahead.
        picture.set(5)
        cache.declareTarget(7)
        #expect(cache.residentIndexRanges() == [3...8], "two of the five played ones fit")
        #expect(cache.hasEntry(5) && cache.peek(index: 8) == bytes(8))
        #expect(cache.memory?.heldBytes == 600)
        #expect(filesWritten(by: cache).isEmpty && cache.fileBytesWritten == 0 && cache.diskBytes() == 0)
    }

    @Test("Played media the system took back reads as a gap, also for a seek that asks before it goes there")
    func reclaimedMediaIsAGap() {
        let picture = Box(0), changes = Box(0)
        let cache = SegmentCache(memoryLimits: SegmentMemoryLimits(aheadBytes: 1000, playedBytes: 1000),
                                 onResidentSetChanged: { changes.set(changes.get() + 1) })
        cache.memoryState.pictureIndexProvider = { picture.get() }
        defer { cache.close() }
        cache.declareTarget(0)
        fill(cache, 0...8)
        picture.set(6); cache.declareTarget(6)
        cache.memory?.buffer(cache.peekURL(index: 3)!)?.reclaimForTesting()
        let before = cache.totalStoredCount
        #expect(cache.residentIndexRanges() == [0...2, 4...8])
        #expect(cache.contiguousForwardFrontier(from: 1) == 2)
        #expect(cache.totalStoredCount == before, "nothing new was stored: the source is not back")
        cache.memory?.buffer(cache.peekURL(index: 5)!)?.reclaimForTesting()
        let published = changes.get()
        #expect(cache.peek(index: 5) == nil && cache.peekURL(index: 5) == nil)
        #expect(changes.get() > published)
    }

    @Test("After a seek back the old run ahead counts as left behind, and joins when the producer reaches it")
    func islandAfterASeekBack() {
        let picture = Box(50), cache = makeCache(ahead: 1000, played: 300, picture: picture)
        defer { cache.close() }
        cache.declareTarget(50)
        fill(cache, 50...58)
        picture.set(40); cache.declareTarget(40)
        #expect(!cache.memoryIsFull(head: 40), "the old run does not keep the new one from loading")
        #expect(cache.residentIndexRanges() == [50...52], "the nearest three")
        fill(cache, 40...49)
        #expect(cache.residentIndexRanges() == [40...52])
        #expect(cache.memoryIsFull(head: 50), "13 segments in one run")
    }

    // MARK: - When to wait

    @Test("The producer waits at the limit, but never for the segment AVPlayer waits for")
    func waitsAtTheLimit() {
        let picture = Box(0), cache = makeCache(ahead: 400, played: 200, picture: picture)
        defer { cache.close() }
        cache.declareTarget(0)
        for index in 0...3 { #expect(!cache.memoryIsFull(head: index)); cache.store(index: index, data: bytes(index)) }
        #expect(cache.memoryIsFull(head: 4))
        // Requested, with the picture where it was. At the total limit AVPlayer's own copies make room.
        for index in 4...20 {
            cache.declareTarget(index)
            #expect(!cache.memoryIsFull(head: index))
            cache.store(index: index, data: bytes(index))
            #expect((cache.memory?.heldBytes ?? 0) <= 700)
        }
        #expect(cache.peek(index: 20) == bytes(20))
    }

    @Test("Memory somebody still reads counts until it is released")
    func heldMemoryCounts() {
        let picture = Box(0), cache = makeCache(ahead: 400, played: 0, picture: picture)
        defer { cache.close() }
        cache.declareTarget(0)
        fill(cache, 0...2)
        var still = cache.peek(index: 0)
        picture.set(1); cache.declareTarget(1)
        cache.store(index: 3, data: bytes(3))
        #expect(!cache.hasEntry(0) && still == bytes(0))
        #expect(cache.memoryIsFull(head: 4))
        still = nil
        #expect(!cache.memoryIsFull(head: 4))
    }

    /// AVPlayer reads segment 4 as it is written and asks for 3 again, which is stored. A paused session would leave
    /// the reader of 4 without bytes until it gives up.
    @Test("A segment somebody reads as it is written is finished, whatever was asked for since")
    func openReaderIsServed() throws {
        let picture = Box(0), cache = makeCache(ahead: 400, played: 200, picture: picture)
        defer { cache.close() }
        cache.declareTarget(0); fill(cache, 0...3)
        #expect(cache.memoryIsFull(head: 4))
        let name = cache.sessionDir.appendingPathComponent("staging-4")
        _ = try #require(cache.memory?.create(name))
        cache.beginInProgress(index: 4, stagingPath: name)
        cache.declareTarget(4)
        var reader = ProgressiveSegmentReader(cache: cache, index: 4, stagingPath: name)
        #expect(reader != nil && !cache.memoryIsFull(head: 4))
        cache.declareTarget(3)
        #expect(!cache.memoryIsFull(head: 4))
        #expect(cache.memoryIsFull(head: 5), "only that one")
        reader = nil
        #expect(cache.memoryIsFull(head: 4), "nobody waits for it any more")
    }

    // MARK: - Memory pressure

    @Test("A warning drops what was played and halves the limit, and leaves what is ahead")
    func warning() {
        let picture = Box(4), cache = makeCache(ahead: 800, played: 400, picture: picture)
        defer { cache.close() }
        cache.declareTarget(0); fill(cache, 0...9); cache.declareTarget(4)
        cache.noteMemoryPressure(.warning)
        #expect(cache.residentIndexRanges() == [4...9])
        #expect(cache.memoryIsFull(head: 10), "600 of now 400 bytes")
        #expect(!cache.memoryIsFull(head: 4), "a request is served all the same")
    }

    @Test("A critical warning, or a warning while paused, drops the far end, and the producer waits to be asked for it",
          arguments: [true, false])
    func shedding(critical: Bool) {
        let picture = Box(4), cache = makeCache(ahead: 800, played: 400, picture: picture)
        defer { cache.close() }
        cache.memoryState.mayShedOnWarningProvider = { !critical }
        cache.declareTarget(0); fill(cache, 0...11); cache.declareTarget(4)
        cache.noteMemoryPressure(critical ? .critical : .warning)
        #expect(cache.residentIndexRanges() == [critical ? 4...5 : 4...7])
        picture.set(5); cache.declareTarget(5)
        #expect(cache.memoryIsFull(head: 12), "reading on would leave a gap")
        #expect(!cache.memoryIsFull(head: critical ? 6 : 8), "a producer that starts at the gap goes on")
    }

    @Test("A seek past what was dropped ends the wait for it")
    func seekPastTheGap() {
        let picture = Box(4), cache = makeCache(ahead: 800, played: 0, picture: picture)
        defer { cache.close() }
        cache.declareTarget(4); fill(cache, 4...11)
        cache.noteMemoryPressure(.critical)
        #expect(cache.memoryIsFull(head: 12))
        picture.set(12); cache.declareTarget(12)
        #expect(!cache.memoryIsFull(head: 12))
        cache.store(index: 12, data: bytes(12))
        #expect(!cache.memoryIsFull(head: 13), "it reads ahead again")
    }

    @Test("A reader between two chunks keeps its segment, played or not, and finishes")
    func slowReader() throws {
        let picture = Box(0), cache = makeCache(ahead: 1000, played: 1000, picture: picture)
        defer { cache.close() }
        let name = cache.sessionDir.appendingPathComponent("staging-0"), buffer = try #require(cache.memory?.create(name))
        #expect(bytes(7, count: 300).withUnsafeBytes { buffer.append($0.baseAddress!, count: 300) })
        cache.declareTarget(0)
        cache.beginInProgress(index: 0, stagingPath: name)
        let reader = try #require(ProgressiveSegmentReader(cache: cache, index: 0, stagingPath: name))
        #expect(reader.next(maxBytes: 100) == .bytes(bytes(7)))
        buffer.seal()
        cache.adopt(index: 0, stagingPath: name, byteCount: 300)
        picture.set(5); cache.declareTarget(5)
        buffer.reclaimForTesting()
        #expect(reader.next(maxBytes: 200) == .bytes(bytes(7, count: 200)))
        #expect(reader.next() == .finished)
    }

    @Test("A stopped session gives its memory back before it is closed")
    func stopReleasesMemory() {
        let cache = makeCache(ahead: 1000, played: 0)
        defer { cache.close() }
        cache.declareTarget(0); fill(cache, 0...4)
        let read = cache.peek(index: 1)
        cache.releaseMemory()
        #expect(cache.memory?.heldBytes == 100 && read == bytes(1), "only what somebody reads")
        #expect(cache.count == 0)
    }

    @Test("Little memory left in the process shrinks the buffer before the system warns")
    func littleMemoryLeft() {
        let picture = Box(4), available = Box<Int?>(1 << 30), cache = makeCache(ahead: 800, played: 400, picture: picture)
        defer { cache.close() }
        cache.memoryState.availableBytes = { available.get() }
        cache.declareTarget(0); fill(cache, 0...6); cache.declareTarget(4)
        #expect(!cache.memoryIsFull(head: 7) && cache.count == 7)
        available.set(SegmentCache.memoryReserveBytes - 1)
        #expect(cache.memoryIsFull(head: 7))
        // A producer that is parked elsewhere, or done, asks nothing.
        cache.reconcileMemory()
        #expect(cache.residentIndexRanges() == [4...6], "the played ones went first")
        cache.memoryState.mayShedOnWarningProvider = { true }
        cache.reconcileMemory()
        #expect(cache.residentIndexRanges() == [4...5], "paused, so what is ahead would not play out")
    }

    // MARK: - The pump

    /// A pump over a fixture with a keyframe every second, so one segment per second.
    private func makePump(cache: SegmentCache, boundaries: [Int64] = (0..<15).map { Int64($0) * 1000 }, progressive: Bool = true) throws -> (HLSSegmentProducer, Demuxer) {
        let data = try #require(Data(base64Encoded: Issue234SideReaderSeekAnchorTests.fixtureBase64, options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "matroska")
        let videoIndex = demuxer.videoStreamIndex, stream = try #require(demuxer.stream(at: videoIndex))
        let producer = HLSSegmentProducer(
            demuxer: demuxer, videoStreamIndex: videoIndex,
            video: .init(codecpar: UnsafePointer(stream.pointee.codecpar), timeBase: stream.pointee.time_base, codecTagOverride: nil),
            cache: cache, targetSegmentDurationSeconds: 1, videoFallbackDurationPts: 200,
            desiredFirstVideoTfdtPts: 0, segmentBoundaries: boundaries, bufferAheadSegments: 64,
            servesSegmentsProgressively: progressive)
        return (producer, demuxer)
    }

    private func segmentsOfTheFixture(memory: SegmentMemoryLimits?) async throws -> (data: [Data], fileBytes: Int64, files: [String]) {
        let cache = SegmentCache(forwardWindow: 64, backwardWindow: 64, memoryLimits: memory)
        defer { cache.close() }
        cache.declareTarget(0)
        let (producer, demuxer) = try makePump(cache: cache)
        defer { demuxer.close() }
        producer.start()
        defer { producer.stop(); _ = producer.waitForFinish(timeout: 5) }
        try await waitFor { producer.didFinish }
        let ranges = cache.residentIndexRanges()
        #expect(ranges.count == 1)
        return ((ranges.first ?? 0...0).compactMap { cache.peek(index: $0) }, cache.fileBytesWritten, filesWritten(by: cache))
    }

    @Test("The same segments come out as from files, and none is written")
    func sameSegmentsAndNoFile() async throws {
        let files = try await segmentsOfTheFixture(memory: nil)
        let memory = try await segmentsOfTheFixture(memory: SegmentMemoryLimits(aheadBytes: 64 << 20, playedBytes: 0))
        #expect(files.data.count >= 12 && memory.data == files.data)
        #expect(files.fileBytes >= Int64(files.data.reduce(0) { $0 + $1.count }) && !files.files.isEmpty)
        #expect(memory.fileBytes == 0 && memory.files.isEmpty)
    }

    @Test("The pump stops at the limit, follows the picture, and says how long it waited")
    func pumpFollowsThePicture() async throws {
        let sizes = try await segmentsOfTheFixture(memory: SegmentMemoryLimits(aheadBytes: 64 << 20, playedBytes: 0)).data.map(\.count)
        let picture = Box(0), limit = sizes[0...3].reduce(0, +)
        let cache = makeCache(ahead: limit, played: 0, picture: picture)
        defer { cache.close() }
        cache.declareTarget(0)
        let (producer, demuxer) = try makePump(cache: cache)
        defer { demuxer.close() }
        producer.start()
        defer { producer.stop(); _ = producer.waitForFinish(timeout: 5) }
        try await waitFor { cache.parkedSinceLastStore && cache.highestStoredIndex >= 2 }
        let first = cache.highestStoredIndex, waited = cache.bufferFullWaitSeconds
        #expect(first <= 4 && (cache.memory?.heldBytes ?? 0) <= limit + 2 * sizes.max()!)
        try await waitFor { cache.bufferFullWaitSeconds > waited }

        picture.set(4); cache.declareTarget(4)
        try await waitFor { cache.highestStoredIndex > first && cache.parkedSinceLastStore }
        #expect(cache.residentIndexRanges().first?.lowerBound == 4)
        // Asked for one after another, each arrives, however much is held.
        for asked in (cache.highestStoredIndex + 1)...11 {
            cache.declareTarget(asked)
            try await waitFor { cache.highestStoredIndex >= asked }
        }
    }

    @Test("A full buffer and a consumer that stands still hands over to the repair; a pause does not", arguments: [true, false])
    func stuckConsumer(plays: Bool) async throws {
        let cache = makeCache(ahead: 1, played: 0, picture: Box(0)), reason = Box<HLSSegmentProducer.PumpExitReason?>(nil)
        defer { cache.close() }
        cache.declareTarget(0)
        let (producer, demuxer) = try makePump(cache: cache)
        defer { demuxer.close() }
        producer.playbackPositionProvider = { 0.5 }
        producer.hasStartedRenderingProvider = { true }
        producer.wantsToPlayProvider = { plays }
        producer.onPumpFinished = { reason.set($0) }
        producer.start()
        defer { producer.stop(); _ = producer.waitForFinish(timeout: 5) }
        if plays {
            try await waitFor { reason.get() != nil }
            guard case .backpressureWedge = reason.get() else { Issue.record("ended with \(String(describing: reason.get()))"); return }
        } else {
            #expect(try await waitFor(upTo: .seconds(8)) { reason.get() != nil } == false)
        }
    }

    @Test("The limit sees the bytes of a long segment soon, also where segments are not served while they are written")
    func longSegmentCountsAsItGrows() async throws {
        let whole = try await segmentsOfTheFixture(memory: SegmentMemoryLimits(aheadBytes: 64 << 20, playedBytes: 0)).data.reduce(0) { $0 + $1.count }
        let cache = makeCache(ahead: 1, played: 64 << 20, picture: Box(0))
        defer { cache.close() }
        let (producer, demuxer) = try makePump(cache: cache, boundaries: [0, 15_000], progressive: false)
        defer { demuxer.close() }
        producer.start()
        defer { producer.stop(); _ = producer.waitForFinish(timeout: 5) }
        try await waitFor { cache.parkedSinceLastStore }
        #expect((cache.memory?.heldBytes ?? 0) < whole / 4, "eight seconds of it would be more than half")
    }

    // MARK: - Which titles

    @Test("Limits of any size are taken")
    func limitsOfAnySize() {
        var limits = SegmentMemoryLimits(aheadBytes: .max, playedBytes: .max)
        limits.aheadBytes = .max
        let cache = SegmentCache(memoryLimits: limits)
        defer { cache.close() }
        cache.declareTarget(0)
        cache.store(index: 0, data: bytes(0))
        #expect(!cache.memoryIsFull(head: 1))
    }

    @Test("A title has to fit at its busiest stretch, and the index has to place every segment")
    func busiestStretch() {
        // 4 s, 4 s, 12 s, 4 s.
        let plan = [0, 4, 8, 20].map { (start: Int) -> HLSVideoEngine.Segment in
            let length = start == 8 ? 12 : 4
            return .init(startPts: Int64(start), endPts: Int64(start + length), startSeconds: Double(start), durationSeconds: Double(length))
        }
        func busiest(_ seconds: Double, _ positions: [Int64: Int64], source: Int64? = 3000) -> Int? {
            HLSVideoEngine.busiestStretchBytes(plan: plan, seconds: seconds, keyframeBytePositions: positions, sourceBytes: source)
        }
        let positions: [Int64: Int64] = [0: 0, 4: 500, 8: 2000, 20: 2600]   // 500, 1500, 600 and the rest
        #expect(busiest(0, positions) == 1500, "the largest segment")
        #expect(busiest(1, positions) == 2100, "the second and all of the third")
        #expect(busiest(13, positions) == 2600, "the first three")
        #expect(busiest(14, positions) == 2600 && busiest(100, positions) == 3000)
        #expect(busiest(0, positions, source: 9000) == 6400, "the last one runs to the end of the file")
        #expect(busiest(0, positions, source: nil) == nil, "nothing says how large the last one is")
        #expect(busiest(0, [0: 0, 4: 500, 20: 2600]) == nil && busiest(0, [:]) == nil, "an average hides a busy scene")
    }
}

private extension SegmentCache {
    func hasEntry(_ index: Int) -> Bool { peekURL(index: index) != nil }
}
