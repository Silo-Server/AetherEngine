import Darwin
import Foundation
import os

/// Opt-in storage bounds for a software live session, selected before its spool opens.
public struct SoftwareDVRRetentionOptions: Equatable, Sendable {
    public let startupMaximumBytes: Int, playbackCushionBytes: Int, playbackCushionSeconds: Double
    public init(startupMaximumBytes: Int, playbackCushionBytes: Int, playbackCushionSeconds: Double) {
        self.startupMaximumBytes = max(1, startupMaximumBytes)
        self.playbackCushionBytes = max(1, playbackCushionBytes)
        self.playbackCushionSeconds = playbackCushionSeconds.isFinite ? max(0, playbackCushionSeconds) : 0
    }
}

/// Caller-selected retention limits for native loopback and opted-in software live DVR.
public struct LiveDVRLimits: Equatable, Sendable {
    public let windowSeconds: Double?, maximumBytes: Int64, minimumFreeBytes: Int64, capacityValidUntil: Double?
    public init(windowSeconds: Double?, maximumBytes: Int64, minimumFreeBytes: Int64, capacityValidUntil: Double? = nil) {
        self.windowSeconds = windowSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.maximumBytes = max(0, maximumBytes)
        self.minimumFreeBytes = max(0, minimumFreeBytes)
        self.capacityValidUntil = capacityValidUntil
    }
    func retentionBytes(availableBytes: Int64?, residentBytes: Int) -> Int {
        guard windowSeconds != nil, let availableBytes, availableBytes >= minimumFreeBytes else { return 0 }
        let freeHeadroom = min(maximumBytes, availableBytes - minimumFreeBytes), resident = Int64(max(0, residentBytes))
        let reclaimable = min(maximumBytes - freeHeadroom, resident)
        let quarter = min(maximumBytes, availableBytes / 4 + min(maximumBytes, resident) / 4)
        return Int(min(freeHeadroom + reclaimable, quarter))
    }
}

/// Shared leaf lock for playlist sizing, producer cap, and finalized-segment retention leases.
final class LiveDVRRetentionPolicy: @unchecked Sendable {
    struct Snapshot { let windowSeconds: Double?; let retentionBytes: Int }
    private struct State { var value: Snapshot? = nil; var validUntil: Double = 0 }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let now: @Sendable () -> Double
    init(now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

    func update(_ limits: LiveDVRLimits, availableBytes: Int64?, residentBytes: Int) {
        let bytes = limits.retentionBytes(availableBytes: availableBytes, residentBytes: residentBytes), instant = now()
        state.withLockUnchecked { s -> Void in
            s.value = Snapshot(windowSeconds: bytes > 0 ? limits.windowSeconds : nil, retentionBytes: bytes)
            s.validUntil = limits.capacityValidUntil.flatMap { $0.isFinite && instant.isFinite ? $0 : nil } ?? -.infinity
        }
    }

    var snapshot: Snapshot? {
        let instant = now()
        return state.withLockUnchecked { s -> Snapshot? in
            guard let value = s.value else { return nil }
            guard instant.isFinite, instant <= s.validUntil else { return Snapshot(windowSeconds: nil, retentionBytes: 0) }
            return value
        }
    }
}

private protocol StillIndexItem { var pts: Double { get }; var isKeyframe: Bool { get }; var isVideo: Bool { get } }

/// Keyframe-indexed disk-spooled DVR ring buffer (PERF-101 / SEG-106 / VPERF-101 / SEG-105).
/// Lock order: `writeLock` (disk appends) -> `state` (in-memory index/chunks/read handles).
final class PacketRingBuffer: @unchecked Sendable {
    struct Packet {
        let pts: Double, isKeyframe: Bool, isVideo: Bool, bytes: Data
        var streamIndex: Int32 = -1, startsVideoSeam = false
    }
    typealias WriteAll = @Sendable (_ fd: Int32, _ bytes: UnsafeRawBufferPointer, _ offset: off_t) throws -> Void
    enum Failure: Error, Equatable { case closed, packetTooLarge, capacityExceeded }
    static let minimumLiveByteBudget = 64 << 20
    static func liveByteBudget(volumeAvailableBytes: Int64?, capRelaxed: Bool = false, requestedBytes: Int? = nil) -> Int {
        max(minimumLiveByteBudget, HLSVideoEngine.resolveSessionCacheBudget(requestedBytes: requestedBytes, volumeAvailableBytes: volumeAvailableBytes, capRelaxed: capRelaxed).baseEffectiveBytes)
    }
    /// Flat 24-byte index record (pinned by `MemoryLayout<Entry>.stride == 24` tests).
    struct Entry: StillIndexItem {
        let pts: Double, offset: UInt32, length: UInt32, chunk: UInt32, flags: UInt8, stream: Int16
        static let keyframeFlag: UInt8 = 1, videoFlag: UInt8 = 2, videoSeamFlag: UInt8 = 4
        var isKeyframe: Bool { flags & Self.keyframeFlag != 0 }
        var isVideo: Bool { flags & Self.videoFlag != 0 }
    }
    struct IndexEntry: Equatable, StillIndexItem { let pts: Double; let isKeyframe: Bool; let isVideo: Bool }
    private final class ChunkHandle: @unchecked Sendable {
        let id: UInt32, fd: Int32
        init(id: UInt32, fd: Int32) { self.id = id; self.fd = fd }
        deinit { Darwin.close(fd) }
    }
    private struct ChunkRecord { let id: UInt32; var bytes: Int }

    private struct State {
        var entries: [Entry] = [], head = 0, firstSeq = 0, keyframeSeqs: [Int] = [], keyframeHead = 0
        var edge: Double = -.infinity, closed = false, chunks: [ChunkRecord] = []
        var retainedDiskBytes = 0, residentBytes = 0, awaitingKeyframe = false, writesSuspended = false
        var readHandles: [ChunkHandle] = [], markerFD: Int32 = -1

        func index(_ seq: Int) -> Int? {
            let offset = seq - firstSeq
            return (!closed && offset >= 0 && offset < entries.count - head) ? head + offset : nil
        }
        func lastKeyframeIndex(atOrBefore target: Double) -> Int? {
            for k in stride(from: keyframeSeqs.count - 1, through: keyframeHead, by: -1) {
                if let idx = index(keyframeSeqs[k]), entries[idx].pts <= target { return idx }
            }
            return nil
        }
        func firstKeyframeIndex(where predicate: (Int) -> Bool) -> Int? {
            for k in keyframeHead..<keyframeSeqs.count { if let idx = index(keyframeSeqs[k]), predicate(idx) { return idx } }
            return nil
        }
        func keyframeInLaterChunk() -> Int? { head < entries.count ? firstKeyframeIndex { entries[$0].chunk > entries[head].chunk } : nil }
        func firstIndexInLaterChunk() -> Int? { head < entries.count ? ((head + 1)..<entries.count).first { entries[$0].chunk > entries[head].chunk } : nil }

        mutating func dropEntries(upTo idx: Int) {
            guard idx > head else { return }
            for e in entries[head..<idx] { residentBytes -= Int(e.length) }
            firstSeq += idx - head; head = idx
            while keyframeHead < keyframeSeqs.count, keyframeSeqs[keyframeHead] < firstSeq { keyframeHead += 1 }
            if head >= entries.count { awaitingKeyframe = true }
        }
        mutating func releaseUnreferencedChunks(includingTail: Bool) -> [UInt32] {
            let floorChunk: UInt32? = head < entries.count ? entries[head].chunk : nil
            var doomed: [UInt32] = []
            while let first = chunks.first, chunks.count > 1 || includingTail, floorChunk.map({ first.id < $0 }) ?? true {
                chunks.removeFirst(); retainedDiskBytes -= first.bytes
                if !readHandles.isEmpty { readHandles.removeAll { $0.id == first.id } }
                doomed.append(first.id)
            }
            return doomed
        }
        mutating func compactIfDue() {
            if head >= 1024, head * 8 >= entries.count - head { entries.removeSubrange(0..<head); head = 0 }
            if keyframeHead >= 256, keyframeHead * 8 >= keyframeSeqs.count - keyframeHead { keyframeSeqs.removeSubrange(0..<keyframeHead); keyframeHead = 0 }
        }
        mutating func cachedReadHandle(_ chunk: UInt32) -> ChunkHandle? {
            guard let i = readHandles.firstIndex(where: { $0.id == chunk }) else { return nil }
            let handle = readHandles[i]
            if i > 0 { readHandles.remove(at: i); readHandles.insert(handle, at: 0) }
            return handle
        }
        mutating func insertReadHandle(_ handle: ChunkHandle) {
            readHandles.removeAll { $0.id == handle.id }; readHandles.insert(handle, at: 0)
            if readHandles.count > PacketRingBuffer.readHandleCap { readHandles.removeLast() }
        }
    }

    private static let readHandleCap = 4
    private let state: OSAllocatedUnfairLock<State>, writeLock = NSLock()
    private let windowSeconds: Double, byteBudget: Int, strictRetention: Bool
    private let startupMaximumBytes: Int, playbackCushionBytes: Int, playbackCushionSeconds: Double
    private let retentionPolicy = LiveDVRRetentionPolicy(), chunkTargetBytes: Int
    private let scratch: URL, chunkPathPrefix: String, writeAll: WriteAll
    private var tail: ChunkHandle? = nil, tailOffset = 0, nextChunkID: UInt32 = 0, loggedOtherWriteFailure = false

    init(windowSeconds: Double, scratch: URL, byteBudget: Int = .max, retention: SoftwareDVRRetentionOptions? = nil,
         chunkTargetBytes: Int = 4 << 20, writeAll: WriteAll? = nil) throws {
        self.windowSeconds = windowSeconds; self.scratch = scratch
        let base = scratch.path; self.chunkPathPrefix = base.hasSuffix("/") ? "\(base)chunk-" : "\(base)/chunk-"
        self.byteBudget = max(0, byteBudget); self.strictRetention = retention != nil
        self.startupMaximumBytes = max(1, min(retention?.startupMaximumBytes ?? .max, self.byteBudget))
        self.playbackCushionBytes = retention?.playbackCushionBytes ?? 0; self.playbackCushionSeconds = retention?.playbackCushionSeconds ?? 0
        let target = retention == nil ? min(chunkTargetBytes, max(64 << 10, self.byteBudget / 16)) : min(chunkTargetBytes, max(1, self.startupMaximumBytes / 16))
        self.chunkTargetBytes = max(1, min(target, Int(UInt32.max / 2))); self.writeAll = writeAll ?? Self.pwriteAll
        var initial = State()
        initial.markerFD = SessionDirectoryLiveness.acquire(sessionDir: scratch, logPrefix: "[PacketRingBuffer]")
        self.state = OSAllocatedUnfairLock(uncheckedState: initial)
    }
    deinit {
        let fd = state.withLockUnchecked { s -> Int32 in let f = s.markerFD; s.markerFD = -1; return f }
        if fd >= 0 { Darwin.close(fd) }
    }
    func close() {
        let marker: Int32? = state.withLockUnchecked { s -> Int32? in
            guard !s.closed else { return nil }
            let fd = s.markerFD; s = State(); s.closed = true; return fd
        }
        guard let marker else { return }
        writeLock.lock(); tail = nil; tailOffset = 0; writeLock.unlock()
        DispatchQueue.global(qos: .userInitiated).async { [scratch] in
            try? FileManager.default.removeItem(at: scratch)
            if marker >= 0 { Darwin.close(marker) }
        }
    }
    func append(pts: Double, isKeyframe: Bool, isVideo: Bool, streamIndex: Int32 = -1, startsVideoSeam: Bool = false, bytes: Data) throws {
        try bytes.withUnsafeBytes { try append(pts: pts, isKeyframe: isKeyframe, isVideo: isVideo, streamIndex: streamIndex, startsVideoSeam: startsVideoSeam, bytes: $0) }
    }

    func append(pts: Double, isKeyframe: Bool, isVideo: Bool, streamIndex: Int32 = -1, startsVideoSeam: Bool = false, bytes: UnsafeRawBufferPointer) throws {
        guard bytes.count <= Int(UInt32.max / 2) else { throw Failure.packetTooLarge }
        writeLock.lock(); defer { writeLock.unlock() }
        let limits = strictRetention ? retentionPolicy.snapshot : nil
        let cap = strictRetention ? min(byteBudget, limits.map { max(playbackCushionBytes, $0.retentionBytes) } ?? startupMaximumBytes) : byteBudget

        enum PreCheck { case proceed, closed, skip, oversized([UInt32]) }
        let pre: PreCheck = state.withLockUnchecked { s -> PreCheck in
            if s.closed { return .closed }
            guard strictRetention else { return .proceed }
            if s.writesSuspended || (s.awaitingKeyframe && !(isVideo && isKeyframe)) { return .skip }
            if bytes.count > cap {
                s.dropEntries(upTo: s.entries.count); let doomed = s.releaseUnreferencedChunks(includingTail: true)
                s.awaitingKeyframe = true; s.compactIfDue(); return .oversized(doomed)
            }
            return .proceed
        }
        switch pre {
        case .closed: tail = nil; if strictRetention { return }; throw Failure.closed
        case .skip: return
        case .oversized(let doomed): tail = nil; tailOffset = 0; try deleteEvictedChunks(doomed); return
        case .proceed: break
        }

        let placement: (chunk: UInt32, offset: Int)
        do { placement = try writeLocked(bytes) }
        catch {
            guard Self.isOutOfSpace(error) else { noteWriteFailureOnce(error); throw error }
            guard try makeRoomAfterFailedWrite(incomingKeyframe: isVideo && isKeyframe) else { throw error }
            placement = try writeLocked(bytes)
        }
        tailOffset = placement.offset + bytes.count
        let flags: UInt8 = (isKeyframe ? Entry.keyframeFlag : 0) | (isVideo ? Entry.videoFlag : 0)
            | (isVideo && startsVideoSeam ? Entry.videoSeamFlag : 0)
        let entry = Entry(pts: pts, offset: UInt32(placement.offset), length: UInt32(bytes.count),
                          chunk: placement.chunk, flags: flags, stream: Int16(clamping: streamIndex < 0 ? -1 : streamIndex))
        let evictWindow = limits?.windowSeconds ?? (strictRetention && limits != nil ? playbackCushionSeconds : windowSeconds)

        let outcome = state.withLockUnchecked { s -> (closed: Bool, doomed: [UInt32], tailReleased: Bool) in
            guard !s.closed else { return (true, [], false) }
            if isKeyframe { s.keyframeSeqs.append(s.firstSeq + (s.entries.count - s.head)) }
            s.entries.append(entry); s.residentBytes += bytes.count; s.awaitingKeyframe = false
            if pts > s.edge { s.edge = pts }
            if let last = s.chunks.indices.last, s.chunks[last].id == placement.chunk {
                s.retainedDiskBytes += tailOffset - s.chunks[last].bytes; s.chunks[last].bytes = tailOffset
            }
            let doomed = evict(&s, window: evictWindow, maximumBytes: cap)
            return (false, doomed, strictRetention && s.chunks.isEmpty)
        }
        if outcome.closed { tail = nil; throw Failure.closed }
        if outcome.tailReleased { tail = nil; tailOffset = 0 }
        try deleteEvictedChunks(outcome.doomed)
    }

    @discardableResult
    func setLimits(_ limits: LiveDVRLimits, availableBytes: Int64?) -> Bool {
        guard strictRetention else { return false }
        retentionPolicy.update(limits, availableBytes: availableBytes, residentBytes: state.withLockUnchecked { $0.residentBytes })
        return true
    }

    var retainedBytes: Int { state.withLockUnchecked { $0.residentBytes } }
    var retainedWindowSeconds: Double? {
        guard oldestKeyframePts != nil else { return nil }
        if let limits = retentionPolicy.snapshot { return limits.windowSeconds }
        return windowSeconds
    }
    var seqBounds: (first: Int, end: Int) { state.withLockUnchecked { ($0.firstSeq, $0.firstSeq + ($0.entries.count - $0.head)) } }
    var oldestPts: Double? { state.withLockUnchecked { $0.head < $0.entries.count ? $0.entries[$0.head].pts : nil } }
    var oldestKeyframePts: Double? {
        state.withLockUnchecked { s -> Double? in
            guard s.keyframeHead < s.keyframeSeqs.count, let idx = s.index(s.keyframeSeqs[s.keyframeHead]) else { return nil }
            return s.entries[idx].pts
        }
    }
    var diskBytes: Int { state.withLockUnchecked { $0.retainedDiskBytes } }
    var indexFootprintBytes: Int {
        state.withLockUnchecked { $0.entries.capacity * MemoryLayout<Entry>.stride + $0.keyframeSeqs.capacity * MemoryLayout<Int>.stride }
    }
    func keyframePts(atOrBefore target: Double) throws -> Double? {
        state.withLockUnchecked { s -> Double? in guard let i = s.lastKeyframeIndex(atOrBefore: target) else { return nil }; return s.entries[i].pts }
    }
    func isVideo(atSeq seq: Int) -> Bool? {
        state.withLockUnchecked { s -> Bool? in guard let i = s.index(seq) else { return nil }; return s.entries[i].isVideo }
    }
    func kind(atSeq seq: Int) -> (isVideo: Bool, streamIndex: Int32)? {
        state.withLockUnchecked { s -> (isVideo: Bool, streamIndex: Int32)? in
            guard let i = s.index(seq) else { return nil }
            return (s.entries[i].isVideo, Int32(s.entries[i].stream))
        }
    }
    nonisolated static func audioPacket(ofStream stream: Int32, feeds active: Int32) -> Bool { stream < 0 || stream == active }
    func pts(atSeq seq: Int) -> Double? {
        state.withLockUnchecked { s -> Double? in guard let i = s.index(seq) else { return nil }; return s.entries[i].pts }
    }
    func firstKeyframeSeq() -> Int? { state.withLockUnchecked { $0.keyframeHead < $0.keyframeSeqs.count ? $0.keyframeSeqs[$0.keyframeHead] : nil } }
    func seq(forKeyframeAtOrBefore target: Double) -> Int? {
        state.withLockUnchecked { s -> Int? in guard let i = s.lastKeyframeIndex(atOrBefore: target) else { return nil }; return s.firstSeq + (i - s.head) }
    }

    func keyframe(atOrAfterSeq seq: Int) -> (seq: Int, pts: Double)? {
        state.withLockUnchecked { s -> (seq: Int, pts: Double)? in
            var low = s.keyframeHead, high = s.keyframeSeqs.count
            while low < high { let mid = (low + high) / 2; if s.keyframeSeqs[mid] < seq { low = mid + 1 } else { high = mid } }
            guard low < s.keyframeSeqs.count, let idx = s.index(s.keyframeSeqs[low]) else { return nil }
            return (s.keyframeSeqs[low], s.entries[idx].pts)
        }
    }

    func packet(atSeq seq: Int) -> Packet? {
        guard let lookup = state.withLockUnchecked({ s -> (entry: Entry, handle: ChunkHandle?)? in
            guard let idx = s.index(seq) else { return nil }
            let e = s.entries[idx]; return (e, s.cachedReadHandle(e.chunk))
        }) else { return nil }
        var h = lookup.handle
        return readPacket(for: lookup.entry, handle: &h)
    }

    func packets(fromPts startPts: Double) throws -> [Packet] {
        let matched = state.withLockUnchecked { s -> [Entry] in s.entries[s.head...].filter { $0.pts >= startPts } }
        var packets: [Packet] = []; packets.reserveCapacity(matched.count)
        var handle: ChunkHandle? = nil
        for entry in matched { if let pkt = readPacket(for: entry, handle: &handle) { packets.append(pkt) } }
        if packets.contains(where: \.isVideo) {
            guard let kf = packets.firstIndex(where: { $0.isVideo && $0.isKeyframe }) else { return [] }
            if kf > 0 { packets.removeFirst(kf) }
        }
        return packets
    }

    static func stillRunSpan(target: Double, index: [IndexEntry], firstSeq: Int, maxPackets: Int,
                             maxSpanSeconds: Double, reorderTail: Int, indexReachesEnd: Bool) -> ClosedRange<Int>? {
        stillRunSpanOffsets(target: target, in: index, maxPackets: maxPackets, maxSpanSeconds: maxSpanSeconds,
                            reorderTail: reorderTail, indexReachesEnd: indexReachesEnd)
            .map { (firstSeq + $0.lowerBound)...(firstSeq + $0.upperBound) }
    }

    private static func stillRunSpanOffsets<C: RandomAccessCollection>(
        target: Double, in index: C, maxPackets: Int, maxSpanSeconds: Double, reorderTail: Int, indexReachesEnd: Bool
    ) -> ClosedRange<Int>? where C.Element: StillIndexItem, C.Index == Int {
        let allIndices = index.startIndex..<index.endIndex
        guard index.contains(where: \.isVideo),
              let start = allIndices.last(where: { index[$0].isKeyframe && index[$0].pts <= target }),
              target - index[start].pts <= maxSpanSeconds else { return nil }
        let reached = (start..<index.endIndex).first(where: { index[$0].isVideo && index[$0].pts >= target })
        guard reached != nil || indexReachesEnd, var end = reached ?? allIndices.last(where: { index[$0].isVideo }) else { return nil }
        if reached != nil, reorderTail > 0 {
            var remaining = reorderTail, i = end + 1
            while i < index.endIndex, remaining > 0 { if index[i].isVideo { remaining -= 1; end = i }; i += 1 }
        }
        guard end >= start, end - start + 1 <= maxPackets else { return nil }
        return (start - index.startIndex)...(end - index.startIndex)
    }

    func stillRun(target: Double, maxPackets: Int, maxSpanSeconds: Double, reorderTail: Int, isCancelled: (() -> Bool)? = nil) -> [Packet]? {
        guard target.isFinite, isCancelled?() != true else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        guard let videoEntries = state.withLockUnchecked({ s -> [Entry]? in
            guard let startIdx = s.lastKeyframeIndex(atOrBefore: target) else { return nil }
            let upper = min(s.entries.count, startIdx + maxPackets + reorderTail + 1)
            guard let rel = Self.stillRunSpanOffsets(
                target: target, in: s.entries[startIdx..<upper], maxPackets: maxPackets,
                maxSpanSeconds: maxSpanSeconds, reorderTail: reorderTail, indexReachesEnd: upper == s.entries.count
            ) else { return nil }
            return s.entries[(startIdx + rel.lowerBound)...(startIdx + rel.upperBound)].filter(\.isVideo)
        }) else { return nil }
        var run: [Packet] = []; run.reserveCapacity(videoEntries.count)
        var handle: ChunkHandle? = nil
        for entry in videoEntries {
            if isCancelled?() == true || (isCancelled != nil && ContinuousClock.now >= deadline) { return nil }
            if let pkt = readPacket(for: entry, handle: &handle) { run.append(pkt) }
        }
        return run.first?.isKeyframe == true ? run : nil
    }

    private func chunkPath(_ id: UInt32) -> String { "\(chunkPathPrefix)\(id).bin" }
    private func readPacket(for entry: Entry, handle: inout ChunkHandle?) -> Packet? {
        if handle?.id != entry.chunk { handle = state.withLockUnchecked { $0.cachedReadHandle(entry.chunk) } ?? openReadHandle(entry.chunk) }
        guard let fd = handle?.fd, let bytes = Self.read(fd, offset: entry.offset, length: entry.length) else { return nil }
        return Packet(pts: entry.pts, isKeyframe: entry.isKeyframe, isVideo: entry.isVideo, bytes: bytes,
                      streamIndex: Int32(entry.stream), startsVideoSeam: entry.flags & Entry.videoSeamFlag != 0)
    }
    private func writeLocked(_ bytes: UnsafeRawBufferPointer) throws -> (chunk: UInt32, offset: Int) {
        if tail == nil || (tailOffset > 0 && tailOffset + bytes.count > chunkTargetBytes) { try rollChunkLocked() }
        guard let tail else { throw Failure.closed }
        try writeAll(tail.fd, bytes, off_t(tailOffset))
        return (tail.id, tailOffset)
    }
    private func rollChunkLocked() throws {
        guard nextChunkID < UInt32.max else { throw Failure.capacityExceeded }
        let id = nextChunkID, fd = open(chunkPath(id), O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        nextChunkID += 1
        let handle = ChunkHandle(id: id, fd: fd); tail = handle; tailOffset = 0
        guard let doomed = state.withLockUnchecked({ s -> [UInt32]? in
            guard !s.closed else { return nil }
            s.chunks.append(ChunkRecord(id: id, bytes: 0)); s.insertReadHandle(handle)
            return s.releaseUnreferencedChunks(includingTail: false)
        }) else { throw Failure.closed }
        try deleteEvictedChunks(doomed)
    }
    static func isOutOfSpace(_ error: Error) -> Bool {
        let e = error as NSError
        return e.domain == NSPOSIXErrorDomain && (e.code == Int(ENOSPC) || e.code == Int(EDQUOT))
    }
    private func noteWriteFailureOnce(_ error: Error) {
        guard !loggedOtherWriteFailure, error as? Failure != .closed else { return }
        loggedOtherWriteFailure = true
        EngineLog.emitLazy("[PacketRingBuffer] write failed (\(error)); packet dropped, history kept (logged once)", category: .swPlayback)
    }

    private func makeRoomAfterFailedWrite(incomingKeyframe: Bool) throws -> Bool {
        let (doomed, releasedTail) = state.withLockUnchecked { s -> ([UInt32], Bool) in
            var freed: [UInt32] = [], droppedTail = false
            if let pivot = s.keyframeInLaterChunk() {
                s.dropEntries(upTo: pivot); freed = s.releaseUnreferencedChunks(includingTail: false)
            } else if incomingKeyframe {
                s.dropEntries(upTo: s.entries.count); freed = s.releaseUnreferencedChunks(includingTail: true); droppedTail = s.chunks.isEmpty
            }
            s.compactIfDue(); return (freed, droppedTail)
        }
        if releasedTail { tail = nil; tailOffset = 0 }
        try deleteEvictedChunks(doomed)
        if !doomed.isEmpty {
            EngineLog.emitLazy("[PacketRingBuffer] write failed; freed \(doomed.count) chunk(s) and retrying (the rewind window shrinks instead of the live feed stopping)", category: .swPlayback)
        }
        return !doomed.isEmpty
    }

    private func evict(_ s: inout State, window: Double, maximumBytes: Int) -> [UInt32] {
        let cutoff = s.edge - window
        var pivot: Int? = nil, k = s.keyframeHead
        while k < s.keyframeSeqs.count, let idx = s.index(s.keyframeSeqs[k]), s.entries[idx].pts <= cutoff { pivot = idx; k += 1 }
        if let p = pivot, p > s.head { s.dropEntries(upTo: p) }
        var doomed = s.releaseUnreferencedChunks(includingTail: false)
        if strictRetention {
            while s.residentBytes > maximumBytes || s.retainedDiskBytes > maximumBytes {
                let h = s.head
                if let p = s.firstKeyframeIndex(where: { $0 > h }) {
                    s.dropEntries(upTo: p); doomed += s.releaseUnreferencedChunks(includingTail: false)
                } else {
                    s.dropEntries(upTo: s.entries.count); doomed += s.releaseUnreferencedChunks(includingTail: true); s.awaitingKeyframe = true; break
                }
            }
        } else {
            while s.retainedDiskBytes > byteBudget, s.chunks.count > 1 {
                if let p = s.keyframeInLaterChunk() { s.dropEntries(upTo: p) }
                else if s.retainedDiskBytes - byteBudget > byteBudget, let p = s.firstIndexInLaterChunk() { s.dropEntries(upTo: p) }
                else { break }
                let freed = s.releaseUnreferencedChunks(includingTail: false)
                if freed.isEmpty { break }; doomed += freed
            }
        }
        s.compactIfDue(); return doomed
    }

    private func openReadHandle(_ chunk: UInt32) -> ChunkHandle? {
        let fd = open(chunkPath(chunk), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = ChunkHandle(id: chunk, fd: fd)
        state.withLockUnchecked { s -> Void in
            if !s.closed, let first = s.chunks.first, let last = s.chunks.last, first.id <= chunk, chunk <= last.id { s.insertReadHandle(handle) }
        }
        return handle
    }

    private static func read(_ fd: Int32, offset: UInt32, length: UInt32) -> Data? {
        let count = Int(length)
        if count == 0 { return Data() }
        guard let buffer = malloc(count) else { return nil }
        var done = 0
        while done < count {
            let n = pread(fd, buffer + done, count - done, off_t(offset) + off_t(done))
            if n > 0 { done += n } else if n < 0, errno == EINTR { continue } else { free(buffer); return nil }
        }
        return Data(bytesNoCopy: buffer, count: count, deallocator: .free)
    }

    static let pwriteAll: WriteAll = { fd, bytes, offset in
        guard var base = bytes.baseAddress else { return }
        var remaining = bytes.count, at = offset
        while remaining > 0 {
            let n = pwrite(fd, base, remaining, at)
            if n > 0 { base += n; remaining -= n; at += off_t(n) }
            else if n < 0, errno == EINTR { continue }
            else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(n < 0 ? errno : EIO)) }
        }
    }

    private func deleteEvictedChunks(_ ids: [UInt32]) throws {
        guard !ids.isEmpty else { return }
        if !strictRetention { for id in ids { unlink(chunkPath(id)) }; return }
        for id in ids {
            if unlink(chunkPath(id)) == 0 || errno == ENOENT { continue }
            let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            state.withLockUnchecked { $0.writesSuspended = true }
            throw failure
        }
    }
}
