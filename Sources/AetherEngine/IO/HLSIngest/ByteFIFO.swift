import Foundation

/// Bounded blocking byte queue between an HLS fetch loop (writer) and demux thread (reader).
/// Chunked FIFO with O(1) amortized head dequeue (audit NET-8), supporting live and generation-gated VOD streams.
final class ByteFIFO: @unchecked Sendable {
    enum OfferResult { case taken, full, superseded }

    private let capacity: Int, condition = NSCondition()
    private var queue: [Data] = [], chunkEndsSegment: [Bool] = [], queueHead = 0, headOffset = 0
    private var pendingCount = 0, bytesRead: Int64 = 0, generation: UInt64 = 0
    private var lastReadEndedOnSegment = false, finished = false, failed = false, cancelled = false
    private var repositionWake = false, parked = 0, parkedReaders = 0

    init(capacity: Int) { self.capacity = capacity }
    private var hasQueuedChunks: Bool { queueHead < queue.count }

    var parkedWaiterCount: Int { condition.withLock { parked } }
    var parkedReaderCount: Int { condition.withLock { parkedReaders } }
    var queuedByteCount: Int { condition.withLock { pendingCount } }
    var totalBytesRead: Int64 { condition.withLock { bytesRead } }
    var currentGeneration: UInt64 { condition.withLock { generation } }
    var isFinished: Bool { condition.withLock { finished } }
    var lastReadEndedOnSegmentBoundary: Bool { condition.withLock { lastReadEndedOnSegment } }
    var isEmptyWithReaderParked: Bool { condition.withLock { !hasQueuedChunks && parkedReaders > 0 && !finished && !cancelled && !failed } }

    func write(_ data: Data, endsSegment: Bool = false) -> Bool {
        condition.lock(); defer { condition.unlock() }
        if data.isEmpty { return !finished && !cancelled && !failed }
        while pendingCount >= capacity && !finished && !cancelled && !failed { parked += 1; condition.wait(); parked -= 1 }
        guard !finished && !cancelled && !failed else { return false }
        enqueueLocked(data, endsSegment: endsSegment); return true
    }

    func write(_ data: Data, endsSegment: Bool = false, generation: UInt64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        if data.isEmpty { return self.generation == generation && !finished && !cancelled && !failed }
        while self.generation == generation && !cancelled && !failed && pendingCount >= capacity { parked += 1; condition.wait(); parked -= 1 }
        guard self.generation == generation && !cancelled && !failed else { return false }
        enqueueLocked(data, endsSegment: endsSegment); return true
    }

    func tryWrite(_ data: Data, endsSegment: Bool = false, generation: UInt64) -> OfferResult {
        condition.withLock {
            guard self.generation == generation && !cancelled && !failed else { return .superseded }
            if data.isEmpty { return .taken }
            guard pendingCount < capacity else { return .full }
            enqueueLocked(data, endsSegment: endsSegment); return .taken
        }
    }

    func waitForRoom(generation: UInt64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        while self.generation == generation && !cancelled && !failed && pendingCount >= capacity { parked += 1; condition.wait(); parked -= 1 }
        return self.generation == generation && !cancelled && !failed
    }

    /// Blocking read: >0 bytes copied, 0 EOF (finished + drained), -1 cancelled/failed/reposition/invalid length.
    func read(into buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        guard maxLength > 0 else { return -1 }
        condition.lock(); defer { condition.unlock() }
        while !hasQueuedChunks && !finished && !cancelled && !failed && !repositionWake {
            parked += 1; parkedReaders += 1; condition.wait(); parkedReaders -= 1; parked -= 1
        }
        if cancelled || failed { return -1 }
        if !hasQueuedChunks && repositionWake { repositionWake = false; return -1 }
        guard hasQueuedChunks else { return 0 }
        var copied = 0; lastReadEndedOnSegment = false
        while copied < maxLength && hasQueuedChunks {
            let chunk = queue[queueHead], n = min(maxLength - copied, chunk.count - headOffset)
            chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                buffer.advanced(by: copied).update(from: base.assumingMemoryBound(to: UInt8.self).advanced(by: headOffset), count: n)
            }
            headOffset += n; copied += n; pendingCount -= n; bytesRead += Int64(n)
            if headOffset == chunk.count {
                let endsSegment = chunkEndsSegment[queueHead]
                queue[queueHead] = Data(); queueHead += 1; headOffset = 0
                if queueHead == queue.count {
                    queue.removeAll(keepingCapacity: true); chunkEndsSegment.removeAll(keepingCapacity: true); queueHead = 0
                } else if queueHead >= 64 && queueHead * 2 >= queue.count {
                    queue.removeFirst(queueHead); chunkEndsSegment.removeFirst(queueHead); queueHead = 0
                }
                if endsSegment { lastReadEndedOnSegment = true; break }
            }
        }
        condition.broadcast(); return copied
    }

    func finish() { condition.withLock { finished = true; condition.broadcast() } }
    func finish(generation: UInt64) { condition.withLock { guard self.generation == generation && !cancelled else { return }; finished = true; condition.broadcast() } }
    func fail() { condition.withLock { failed = true; condition.broadcast() } }
    func fail(generation: UInt64) { condition.withLock { guard self.generation == generation && !cancelled else { return }; failed = true; condition.broadcast() } }
    func cancel() { condition.withLock { cancelled = true; clearQueueLocked(keepingCapacity: false); condition.broadcast() } }
    func wakeParkedReaderOnce() { condition.withLock { guard parkedReaders > 0 else { return }; repositionWake = true; condition.broadcast() } }
    func clearRepositionWake() { condition.withLock { repositionWake = false } }

    @discardableResult
    func resetForSeek() -> UInt64 {
        condition.withLock {
            generation &+= 1; clearQueueLocked(keepingCapacity: true); bytesRead = 0
            finished = false; failed = false; repositionWake = false; lastReadEndedOnSegment = false
            condition.broadcast(); return generation
        }
    }

    private func enqueueLocked(_ data: Data, endsSegment: Bool) {
        queue.append(data); chunkEndsSegment.append(endsSegment); pendingCount += data.count; condition.broadcast()
    }
    private func clearQueueLocked(keepingCapacity: Bool) {
        queue.removeAll(keepingCapacity: keepingCapacity); chunkEndsSegment.removeAll(keepingCapacity: keepingCapacity)
        queueHead = 0; headOffset = 0; pendingCount = 0
    }
}

private extension NSCondition {
    func withLock<T>(_ body: () -> T) -> T { lock(); defer { unlock() }; return body() }
}
