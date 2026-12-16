import AetherLibavformat
import Foundation

/// AE#619: sliding byte window held as delivered chunks with O(1) head drops.
struct ChunkedByteWindow {
    private var chunks: [Data] = [], ends: [Int] = []
    private var first = 0, head = 0, tail = 0
    var count: Int { tail - head }
    var isEmpty: Bool { tail == head }
    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        chunks.append(data); tail += data.count; ends.append(tail)
    }
    mutating func dropFirst(_ n: Int) {
        head += min(max(0, n), count)
        while first < chunks.count, ends[first] <= head { chunks[first] = Data(); first += 1 }
        if first == chunks.count { removeAll() }
        else if first >= 64, first * 2 >= chunks.count { chunks.removeFirst(first); ends.removeFirst(first); first = 0 }
    }
    mutating func truncate(to keep: Int) {
        let newTail = head + min(max(0, keep), count)
        guard newTail < tail else { return }
        if newTail == head { removeAll(); return }
        let i = chunkIndex(containing: newTail - 1), c = chunks[i]
        chunks[i] = c[c.startIndex..<(c.startIndex + (newTail - (ends[i] - c.count)))]
        ends[i] = newTail; chunks.removeSubrange((i + 1)..<chunks.count); ends.removeSubrange((i + 1)..<ends.count)
        tail = newTail
    }
    mutating func removeAll() { chunks = []; ends = []; first = 0; head = 0; tail = 0 }
    func copyBytes(to destination: UnsafeMutablePointer<UInt8>, from offset: Int, count n: Int) {
        precondition(offset >= 0 && n >= 0 && offset + n <= count, "ChunkedByteWindow read out of range")
        guard n > 0 else { return }
        var position = head + offset, written = 0, i = chunkIndex(containing: position)
        while written < n {
            let c = chunks[i], local = position - (ends[i] - c.count)
            let take = min(c.count - local, n - written), from = c.startIndex + local
            c.copyBytes(to: UnsafeMutableBufferPointer(start: destination + written, count: take), from: from..<(from + take))
            written += take; position += take; i += 1
        }
    }
    func prefix(_ n: Int) -> [UInt8] {
        let take = min(max(0, n), count)
        var out = [UInt8](repeating: 0, count: take)
        out.withUnsafeMutableBufferPointer { if let base = $0.baseAddress { copyBytes(to: base, from: 0, count: take) } }
        return out
    }
    private func chunkIndex(containing position: Int) -> Int {
        var lo = first, hi = ends.count - 1
        while lo < hi { let mid = lo + (hi - lo) / 2; if ends[mid] <= position { lo = mid + 1 } else { hi = mid } }
        return lo
    }
    #if DEBUG
    func chunkStorageAddresses() -> [UnsafeRawPointer?] { chunks[first...].map { $0.withUnsafeBytes { UnsafeRawPointer($0.baseAddress) } } }
    #endif
}

/// `Content-Range: bytes first-last/total` parser (audit DMX-R202, RFC 9110 14.1).
struct ContentRange: Equatable, Sendable {
    let start: Int64, end: Int64, total: Int64?
    var length: Int64 { end - start + 1 }
    init?(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 6, trimmed.prefix(5).lowercased() == "bytes",
              trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5)] == " " else { return nil }
        let parts = trimmed.dropFirst(6).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let span = parts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard span.count == 2,
              let start = Int64(span[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(span[1].trimmingCharacters(in: .whitespaces)),
              start >= 0, end >= start, end - start < Int64.max else { return nil }
        let totalText = parts[1].trimmingCharacters(in: .whitespaces)
        if totalText == "*" { total = nil }
        else { guard let parsed = Int64(totalText), parsed > end else { return nil }; total = parsed }
        self.start = start; self.end = end
    }
}

/// Contiguous run of resident bytes served without a network round trip (#281 head/tail cache).
struct ResidentSpan: Sendable, Equatable {
    let start: Int64, data: Data
    var end: Int64 { start + Int64(data.count) }
    var isEmpty: Bool { data.isEmpty }
    init(start: Int64, data: Data) { self.start = start; self.data = data }
    func covers(_ offset: Int64) -> Bool { offset >= start && offset < end }
    func serve(into dst: UnsafeMutablePointer<UInt8>, maxLen: Int, at offset: Int64) -> Int? {
        guard covers(offset) else { return nil }
        let n = AVIOReader.copySlice(from: data, offset: Int(offset - start), into: dst, maxLen: maxLen)
        return n > 0 ? n : nil
    }
}

/// Virtual-clock leaky-bucket rate limiter for slow-CDN simulation on source IO reads.
enum SourceThrottle {
    static func costNs(bytes: Int, kbps: Int) -> UInt64 {
        (kbps > 0 && bytes > 0) ? UInt64((Double(bytes) / (Double(kbps) * 125.0)) * 1_000_000_000) : 0
    }
    static func advance(vclockNs: inout UInt64, nowNs: UInt64, deliveredBytes: Int, kbps: Int) -> UInt64 {
        guard kbps > 0, deliveredBytes > 0 else { return 0 }
        let deadline = max(vclockNs, nowNs) &+ costNs(bytes: deliveredBytes, kbps: kbps)
        vclockNs = deadline
        return deadline > nowNs ? deadline - nowNs : 0
    }
}

/// Throttles repetitive contiguous `conn start` log lines to at most one per interval (Sodalite#117).
struct ConnStartLogGate {
    static let contiguousInterval: TimeInterval = 10
    private var lastEmitAt: TimeInterval?, suppressed = 0
    mutating func admit(continuesPrevious: Bool, now: TimeInterval) -> Int? {
        if continuesPrevious, let lastEmitAt, now - lastEmitAt < Self.contiguousInterval { suppressed += 1; return nil }
        let skipped = suppressed; suppressed = 0; lastEmitAt = now; return skipped
    }
}

/// AE#958: verifies a ranged reconnect against an already-resident overlap before releasing bytes.
struct RangeHonestyProbe {
    enum Outcome: Equatable { case pending, honoured(released: Data), fabricated(received: Data) }
    let generation: Int, start: Int64, expected: Data
    private var held = Data()
    init(generation: Int, start: Int64, expected: Data) { self.generation = generation; self.start = start; self.expected = expected }
    mutating func absorb(_ data: Data) -> Outcome {
        held.append(data)
        guard held.count >= expected.count else { return .pending }
        if held.prefix(expected.count) == expected { defer { held = Data() }; return .honoured(released: Data(held.dropFirst(expected.count))) }
        return .fabricated(received: held)
    }
}

/// Process-wide recent record of origins caught fabricating range bodies (AE#958).
enum FabricatedRangeOrigins {
    private static let lock = NSLock(), capacity = 8
    nonisolated(unsafe) private static var caughtAt: [String: Date] = [:]
    static func record(_ url: URL, now: Date = Date()) {
        lock.withLock {
            if caughtAt[url.absoluteString] == nil, caughtAt.count >= capacity,
               let oldest = caughtAt.min(by: { $0.value < $1.value })?.key { caughtAt[oldest] = nil }
            caughtAt[url.absoluteString] = now
        }
    }
    static func caughtRecently(_ url: URL, within seconds: TimeInterval, now: Date = Date()) -> Bool {
        lock.withLock { caughtAt[url.absoluteString].map { now.timeIntervalSince($0) <= seconds } ?? false }
    }
    static func clear() { lock.withLock { caughtAt.removeAll() } }
}

protocol FragmentedSegmentBoundarySource: AnyObject { var deliveredUpToSegmentBoundary: Bool { get } }

/// Resets `AVIOContext.pos` to 0 at clean fMP4 segment boundaries so FFmpeg drops accumulated
/// per-sample index entries (~21 MB/hr on 50 fps live) while keeping `moov` state.
enum FragmentedLiveIndexTrim {
    static func isAtTrimPoint(bufferedBytes: Int, position: Int64, deliveredUpToSegmentBoundary: @autoclosure () -> Bool) -> Bool {
        bufferedBytes == 0 && position > 0 && deliveredUpToSegmentBoundary()
    }
    static func trimIfAtSegmentBoundary(_ pb: UnsafeMutablePointer<AVIOContext>, source: FragmentedSegmentBoundarySource) -> Bool {
        let buffered = pb.pointee.buf_ptr.map { ptr in pb.pointee.buf_end.map { $0 - ptr } ?? 0 } ?? 0
        guard isAtTrimPoint(bufferedBytes: buffered, position: pb.pointee.pos,
                            deliveredUpToSegmentBoundary: source.deliveredUpToSegmentBoundary) else { return false }
        pb.pointee.buf_ptr = pb.pointee.buffer; pb.pointee.buf_end = pb.pointee.buffer
        pb.pointee.pos = 0; pb.pointee.eof_reached = 0
        return true
    }
}

/// Session-scoped 8-entry LRU memoizing resolved positive file sizes across concurrent opens (#112).
enum SourceContentLengthCache {
    private static let lock = NSLock(), capacity = 8
    nonisolated(unsafe) private static var entries: [String: Int64] = [:], order: [String] = []
    static func lookup(_ url: URL) -> Int64? {
        let key = url.absoluteString
        return lock.withLock {
            guard let hit = entries[key] else { return nil }
            if let i = order.firstIndex(of: key) { order.remove(at: i) }
            order.append(key); return hit
        }
    }
    static func store(_ size: Int64, for url: URL) {
        guard size > 0 else { return }
        let key = url.absoluteString
        lock.withLock {
            if entries[key] == nil, order.count >= capacity, let evict = order.first { order.removeFirst(); entries[evict] = nil }
            entries[key] = size
            if let i = order.firstIndex(of: key) { order.remove(at: i) }
            order.append(key)
        }
    }
    static func clear() { lock.withLock { entries.removeAll(); order.removeAll() } }
}

/// Coordinates concurrent Range/HEAD size-probe workers under one monotonic deadline.
final class SourceSizeProbeScope: @unchecked Sendable {
    private let condition = NSCondition(), deadline: DispatchTime
    private var stopped = false, size: Int64 = -1, workers = 0, tasks: [ObjectIdentifier: URLSessionTask] = [:]
    init(timeout: TimeInterval) { deadline = .now() + timeout }
    var remaining: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return deadline.uptimeNanoseconds > now ? Double(deadline.uptimeNanoseconds - now) / 1_000_000_000 : 0
    }
    var isStopped: Bool { condition.withLock { stopped } || remaining <= 0 }
    func addWorker() { condition.withLock { workers += 1 } }
    func finishWorker() { condition.withLock { workers -= 1; condition.broadcast() } }
    func remove(_ task: URLSessionTask) { _ = condition.withLock { tasks.removeValue(forKey: ObjectIdentifier(task)) } }
    func waitToStart(after delay: TimeInterval) -> Bool {
        let until = Date(timeIntervalSinceNow: min(delay, remaining))
        return condition.withLock {
            while !stopped && Date() < until { condition.wait(until: until) }
            return !stopped && remaining > 0
        }
    }
    func resume(_ task: URLSessionTask) -> Bool {
        condition.withLock {
            guard !stopped, remaining > 0 else { return false }
            tasks[ObjectIdentifier(task)] = task; task.resume(); return true
        }
    }
    func resolve(_ candidate: Int64) { if candidate > 0 { stop(size: candidate) } }
    func cancel() { stop(size: nil) }
    private func stop(size candidate: Int64?) {
        let pending: [URLSessionTask] = condition.withLock {
            if let candidate { guard !stopped, remaining > 0 else { return [] }; size = candidate }
            stopped = true; condition.broadcast(); return Array(tasks.values)
        }
        pending.forEach { $0.cancel() }
    }
    func join(shouldAbort: () -> Bool) -> Int64 {
        condition.lock()
        while workers > 0 {
            condition.unlock()
            if shouldAbort() || remaining <= 0 { cancel() }
            condition.lock()
            if workers > 0 { condition.wait(until: Date(timeIntervalSinceNow: 0.05)) }
        }
        let result = size
        condition.unlock()
        return shouldAbort() ? -1 : result
    }
}

/// AE#927: doubles consecutive seekable probe ranges from `floor` up to `ceiling`.
/// Fixed 64 KiB reads took about 800 round trips for 50 MiB and timed out
/// on a 100 ms origin. Short reads and seeks reset the next range to the floor.
struct ProbeRangeGrowth: Sendable {
    let floor: Int, ceiling: Int
    private var nextOffset: Int64 = -1, nextSize: Int
    init(floor: Int, ceiling: Int) { self.floor = max(1, floor); self.ceiling = max(self.floor, ceiling); nextSize = self.floor }
    func size(at offset: Int64, remainingInput: Int64?) -> Int {
        var size = offset == nextOffset ? nextSize : floor
        if let remainingInput { size = Int(min(Int64(size), max(Int64(floor), remainingInput))) }
        return size
    }
    mutating func record(offset: Int64, requested: Int, received: Int) {
        nextOffset = offset + Int64(received); nextSize = received >= requested ? min(ceiling, requested * 2) : floor
    }
    func budget(for size: Int, base: TimeInterval) -> TimeInterval { base * max(1, Double(size) / Double(floor)) }
}
