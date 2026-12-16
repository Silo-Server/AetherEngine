import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import os

struct StoredSubtitlePacket: Sendable {
    let ptsSeconds: Double, durationSeconds: Double, flags: Int32, payload: Data, webvttSettings: String?, sequence: UInt64
    init(ptsSeconds: Double, durationSeconds: Double, flags: Int32, payload: Data, webvttSettings: String? = nil, sequence: UInt64 = 0) {
        self.ptsSeconds = ptsSeconds; self.durationSeconds = durationSeconds; self.flags = flags
        self.payload = payload; self.webvttSettings = webvttSettings; self.sequence = sequence
    }
}

/// Lock-guarded store of compressed subtitle packets with per-stream and aggregate byte budgets (#112, #166).
final class SubtitlePacketStore: @unchecked Sendable {
    static let perStreamByteCap: Int = 32 * 1024 * 1024, aggregateByteCap: Int = 96 * 1024 * 1024
    static let maxPendingDisplaySetBytes: Int = 4 * 1024 * 1024
    private static let linearDedupeRun = 8, maxCachedRunsPerStream = 4096

    enum Writer: Hashable, Sendable { case pump, prefetch }
    struct ReadProof: Sendable {
        let from: Double, through: Double
        static let none = ReadProof(from: .infinity, through: -.infinity)
        func proves(from: Double, through: Double) -> Bool { from.isFinite && through.isFinite && from >= self.from && through <= self.through }
    }
    private struct PendingDisplaySet: Sendable { var ptsSeconds: Double, durationSeconds: Double, flags: Int32, payload: Data }
    private struct PendingKey: Hashable, Sendable { let streamIndex: Int32, writer: Writer }

    private struct State: Sendable {
        var entriesByStream: [Int32: [StoredSubtitlePacket]] = [:], bytesByStream: [Int32: Int] = [:]
        var pendingSetByStream: [PendingKey: PendingDisplaySet] = [:], payloadHashesByRun: [Int32: [UInt64: Set<Int>]] = [:]
        var totalBytes: Int = 0, appendCounter: UInt64 = 0, changeCounter: UInt64 = 0, coverage = SubtitleHarvestCoverage()
        var evictedThroughByStream: [Int32: Double] = [:], prefetchAnchor: Double?, prefetchReadFrom: Double?
        var prefetchDroppedStreams: Set<Int32> = [], protectedStreams: Set<Int32> = []
        var seededBytesByStream: [Int32: Int] = [:], lastTouchByStream: [Int32: UInt64] = [:], touchCounter: UInt64 = 0
        var nextObserverToken: UInt64 = 0, appendObservers: [UInt64: @Sendable () -> Void] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let perStreamCap: Int, aggregateCap: Int

    init(perStreamByteCap: Int = SubtitlePacketStore.perStreamByteCap, aggregateByteCap: Int = SubtitlePacketStore.aggregateByteCap) {
        perStreamCap = perStreamByteCap; aggregateCap = aggregateByteCap
    }

    var totalRetainedBytes: Int { lock.withLock { $0.totalBytes } }
    var currentChangeCounter: UInt64 { lock.withLock { $0.changeCounter } }
    func setProtectedStreams(_ indices: Set<Int32>) { lock.withLock { if $0.protectedStreams != indices { $0.protectedStreams = indices } } }
    func removeAppendObserver(_ token: UInt64) { _ = lock.withLock { $0.appendObservers.removeValue(forKey: token) } }
    private func notifyObservers(_ handlers: [@Sendable () -> Void]) { handlers.forEach { $0() } }

    func addAppendObserver(after counter: UInt64, _ handler: @escaping @Sendable () -> Void) -> UInt64? {
        let token = lock.withLock { s -> UInt64? in
            if s.changeCounter != counter { return nil }
            s.nextObserverToken &+= 1; s.appendObservers[s.nextObserverToken] = handler; return s.nextObserverToken
        }
        if token == nil { handler() }; return token
    }

    func seedHeaderEvents(from tracks: [TrackInfo]) {
        notifyObservers(lock.withLock { s -> [@Sendable () -> Void] in
            for track in tracks where !track.headerEvents.isEmpty {
                let idx = Int32(track.id), bytes = track.headerEvents.reduce(0) { $0 + $1.payload.count }
                if s.seededBytesByStream.filter({ $0.key != idx }).values.reduce(0, +) + bytes <= aggregateCap / 3 { s.seededBytesByStream[idx] = bytes }
                for ev in track.headerEvents { appendLocked(&s, streamIndex: idx, ptsSeconds: ev.startSeconds, durationSeconds: ev.durationSeconds, flags: 0, payload: ev.payload) }
            }
            return takeObserversLocked(&s)
        })
    }

    func noteHarvestAnchor(_ writer: Writer, at seconds: Double) {
        notifyObservers(lock.withLock { s -> [@Sendable () -> Void] in
            s.coverage.noteAnchor(writer, at: seconds)
            if writer == .prefetch, seconds.isFinite { s.prefetchAnchor = seconds; s.prefetchReadFrom = nil; s.prefetchDroppedStreams.removeAll(); s.evictedThroughByStream.removeAll() }
            s.changeCounter &+= 1; return takeObserversLocked(&s)
        })
    }
    func noteHarvestPositionLost(_ writer: Writer) {
        notifyObservers(lock.withLock { s -> [@Sendable () -> Void] in
            s.coverage.noteLostPosition(writer); if writer == .prefetch { s.prefetchAnchor = nil; s.prefetchReadFrom = nil }
            s.changeCounter &+= 1; return takeObserversLocked(&s)
        })
    }
    func noteHarvestProgress(_ writer: Writer, through seconds: Double) {
        notifyObservers(lock.withLock { s -> [@Sendable () -> Void] in
            noteFirstReadLocked(&s, writer, at: seconds); guard s.coverage.noteProgress(writer, through: seconds) else { return [] }
            s.changeCounter &+= 1; return takeObserversLocked(&s)
        })
    }
    func noteHarvestReach(_ writer: Writer, through seconds: Double) {
        notifyObservers(lock.withLock { s -> [@Sendable () -> Void] in
            noteFirstReadLocked(&s, writer, at: seconds); guard s.coverage.noteReach(writer, through: seconds) else { return [] }
            s.changeCounter &+= 1; return takeObserversLocked(&s)
        })
    }
    private func noteFirstReadLocked(_ s: inout State, _ writer: Writer, at seconds: Double) {
        if writer == .prefetch, s.prefetchReadFrom == nil, seconds.isFinite { s.prefetchReadFrom = max(s.prefetchAnchor ?? seconds, seconds) }
    }

    func hasReadSpan(from: Double, through: Double) -> Bool { lock.withLock { $0.coverage.isEmpty || $0.coverage.covers(from: from, through: through) } }
    func provesReadSpan(streamIndex: Int32, from: Double, through: Double) -> Bool { lock.withLock { readProofLocked($0, streamIndex: streamIndex).proves(from: from, through: through) } }
    func entriesWithReadProof(streamIndex: Int32, from: Double, through: Double) -> (entries: [StoredSubtitlePacket], readProof: ReadProof) {
        lock.withLock { (entriesLocked($0, streamIndex: streamIndex, from: from, through: through), readProofLocked($0, streamIndex: streamIndex)) }
    }
    func notePrefetchDroppedPacket(streamIndex: Int32) { lock.withLock { noteUnstoredReadLocked(&$0, streamIndex, writer: .prefetch, at: nil) } }
    var harvestCoverageSpans: [SubtitleHarvestCoverage.Span] { lock.withLock { $0.coverage.sortedSpans() } }

    func harvestReadCheck() -> (@Sendable (Double, Double) -> Bool)? {
        lock.withLock { s -> (@Sendable (Double, Double) -> Bool)? in
            guard !s.coverage.isEmpty else { return nil }; let sp = s.coverage.sortedSpans()
            return { SubtitleHarvestCoverage.covers(sp, from: $0, through: $1) }
        }
    }

    /// Zero-copy planning over a PTS window under one lock; copies only the `decodeCount` entries selected.
    func sliceDrainWindow<Meta>(
        streamIndex: Int32, from: Double, through: Double,
        select: (ArraySlice<StoredSubtitlePacket>, ReadProof, ((Double, Double) -> Bool)?, UInt64) -> (decodeCount: Int, meta: Meta)
    ) -> (entries: [StoredSubtitlePacket], totalInWindow: Int, appendCounter: UInt64, meta: Meta) {
        lock.withLockUnchecked { s in
            let all = s.entriesByStream[streamIndex] ?? [], lo = Self.lowerBound(all, from), hi = Self.upperBound(all, through)
            let window: ArraySlice<StoredSubtitlePacket> = lo < hi ? all[lo..<hi] : all[0..<0]
            let isRead: ((Double, Double) -> Bool)?
            if s.coverage.isEmpty { isRead = nil }
            else { let sp = s.coverage.sortedSpans(); isRead = { SubtitleHarvestCoverage.covers(sp, from: $0, through: $1) } }
            let (count, meta) = select(window, readProofLocked(s, streamIndex: streamIndex), isRead, s.changeCounter)
            return (count > 0 ? Array(window.prefix(min(count, window.count))) : [], window.count, s.changeCounter, meta)
        }
    }

    func withStreamFirstPTS<R>(streamIndex: Int32, _ body: ((Double) -> Double?) -> R) -> R {
        lock.withLockUnchecked { s in
            guard let entries = s.entriesByStream[streamIndex], !entries.isEmpty else { return body { _ in nil } }
            return body { after in let i = Self.upperBound(entries, after); return i < entries.count ? entries[i].ptsSeconds : nil }
        }
    }

    private func readProofLocked(_ s: State, streamIndex: Int32) -> ReadProof {
        guard !s.prefetchDroppedStreams.contains(streamIndex), let prefetchReadFrom = s.prefetchReadFrom,
              let run = s.coverage.currentRun(.prefetch) else { return .none }
        var from = max(prefetchReadFrom, run.from), through = run.through
        if let evicted = s.evictedThroughByStream[streamIndex] { from = max(from, evicted.nextUp) }
        if let pending = s.pendingSetByStream[PendingKey(streamIndex: streamIndex, writer: .prefetch)] { through = min(through, pending.ptsSeconds.nextDown) }
        return ReadProof(from: from, through: through)
    }

    func append(streamIndex: Int32, ptsSeconds: Double, durationSeconds: Double, flags: Int32 = 0, payload: Data, webvttSettings: String? = nil) {
        notifyObservers(lock.withLock { s in
            appendLocked(&s, streamIndex: streamIndex, ptsSeconds: ptsSeconds, durationSeconds: durationSeconds,
                         flags: flags, payload: payload, webvttSettings: webvttSettings)
            return takeObserversLocked(&s)
        })
    }

    private func takeObserversLocked(_ s: inout State) -> [@Sendable () -> Void] {
        guard !s.appendObservers.isEmpty else { return [] }
        let list = Array(s.appendObservers.values); s.appendObservers.removeAll(keepingCapacity: true); return list
    }

    private func appendLocked(_ s: inout State, streamIndex: Int32, ptsSeconds: Double, durationSeconds: Double,
                              flags: Int32, payload: Data, webvttSettings: String? = nil) {
        let before = s.bytesByStream[streamIndex] ?? 0
        var entries = s.entriesByStream.removeValue(forKey: streamIndex) ?? [], bytes = before; s.appendCounter &+= 1; s.changeCounter &+= 1
        let entry = StoredSubtitlePacket(ptsSeconds: ptsSeconds, durationSeconds: durationSeconds, flags: flags,
                                         payload: payload, webvttSettings: webvttSettings, sequence: s.appendCounter)
        let run = Self.lowerBound(entries, ptsSeconds)..<Self.upperBound(entries, ptsSeconds)
        if let dup = duplicateIndexLocked(&s, in: entries, run: run, payload: payload, streamIndex: streamIndex, ptsSeconds: ptsSeconds) {
            bytes -= entries[dup].payload.count; entries[dup] = entry
        } else { entries.insert(entry, at: run.upperBound) }
        bytes += payload.count
        if bytes > perStreamCap {
            let lowWater = perStreamCap - perStreamCap / 10; var dropped = 0
            while bytes > lowWater, dropped < entries.count - 1 { bytes -= entries[dropped].payload.count; dropped += 1 }
            if dropped > 0 { noteEvictedLocked(&s, streamIndex, through: entries[dropped - 1].ptsSeconds) }
            entries.removeFirst(dropped); s.payloadHashesByRun[streamIndex] = nil
        }
        s.entriesByStream[streamIndex] = entries; s.bytesByStream[streamIndex] = bytes
        s.totalBytes += bytes - before; s.touchCounter &+= 1; s.lastTouchByStream[streamIndex] = s.touchCounter
        enforceAggregateCapLocked(&s, justTouched: streamIndex)
    }

    private func duplicateIndexLocked(_ s: inout State, in entries: [StoredSubtitlePacket], run: Range<Int>,
                                      payload: Data, streamIndex: Int32, ptsSeconds: Double) -> Int? {
        guard !run.isEmpty else { return nil }
        func scan() -> Int? { run.first { entries[$0].payload.count == payload.count && entries[$0].payload == payload } }
        guard run.count > Self.linearDedupeRun else { return scan() }
        let key = (ptsSeconds + 0.0).bitPattern
        var runs = s.payloadHashesByRun.removeValue(forKey: streamIndex) ?? [:]
        var hashes = runs.removeValue(forKey: key) ?? Set(run.map { entries[$0].payload.hashValue })
        let seenBefore = !hashes.insert(payload.hashValue).inserted
        if runs.count >= Self.maxCachedRunsPerStream { runs.removeAll() }
        runs[key] = hashes; s.payloadHashesByRun[streamIndex] = runs; return seenBefore ? scan() : nil
    }

    static func lowerBound(_ entries: [StoredSubtitlePacket], _ ptsSeconds: Double) -> Int {
        var lo = 0, hi = entries.count; while lo < hi { let m = lo + (hi - lo) / 2; if entries[m].ptsSeconds < ptsSeconds { lo = m + 1 } else { hi = m } }; return lo
    }
    static func upperBound(_ entries: [StoredSubtitlePacket], _ ptsSeconds: Double) -> Int {
        var lo = 0, hi = entries.count; while lo < hi { let m = lo + (hi - lo) / 2; if entries[m].ptsSeconds <= ptsSeconds { lo = m + 1 } else { hi = m } }; return lo
    }

    private func isSparedSeedLocked(_ s: State, _ idx: Int32) -> Bool { s.seededBytesByStream[idx].map { (s.bytesByStream[idx] ?? 0) <= $0 } ?? false }

    private func enforceAggregateCapLocked(_ s: inout State, justTouched: Int32) {
        guard s.totalBytes > aggregateCap else { return }
        let lowWater = aggregateCap - aggregateCap / 10
        var streams = Set(s.bytesByStream.keys); for k in s.pendingSetByStream.keys { streams.insert(k.streamIndex) }
        let candidates = streams.filter { !s.protectedStreams.contains($0) && !isSparedSeedLocked(s, $0) && $0 != justTouched }
            .sorted { (s.lastTouchByStream[$0] ?? 0) < (s.lastTouchByStream[$1] ?? 0) }
        for idx in candidates {
            guard s.totalBytes > lowWater else { break }
            for w in [Writer.pump, Writer.prefetch] {
                if let dropped = takePendingLocked(&s, PendingKey(streamIndex: idx, writer: w)) { noteDroppedSetLocked(&s, dropped, streamIndex: idx, writer: w) }
            }
            guard s.totalBytes > lowWater, var entries = s.entriesByStream.removeValue(forKey: idx) else {
                if s.entriesByStream[idx] == nil { s.lastTouchByStream[idx] = nil }; continue
            }
            var bytes = s.bytesByStream[idx] ?? 0, dropped = 0
            while s.totalBytes > lowWater, dropped < entries.count { let r = entries[dropped].payload.count; bytes -= r; s.totalBytes -= r; dropped += 1 }
            if dropped > 0 { noteEvictedLocked(&s, idx, through: entries[dropped - 1].ptsSeconds) }
            entries.removeFirst(dropped); s.payloadHashesByRun[idx] = nil
            if entries.isEmpty { s.bytesByStream[idx] = nil; s.lastTouchByStream[idx] = nil } else { s.entriesByStream[idx] = entries; s.bytesByStream[idx] = bytes }
        }
    }

    private func takePendingLocked(_ s: inout State, _ key: PendingKey) -> PendingDisplaySet? {
        guard let p = s.pendingSetByStream.removeValue(forKey: key) else { return nil }; s.totalBytes -= p.payload.count; return p
    }
    private func putPendingLocked(_ s: inout State, _ pending: PendingDisplaySet, _ key: PendingKey) {
        s.pendingSetByStream[key] = pending; s.totalBytes += pending.payload.count; s.touchCounter &+= 1; s.lastTouchByStream[key.streamIndex] = s.touchCounter
    }

    func harvest(streamIndex: Int32, packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational, assembleSplitDisplaySets: Bool = false, writer: Writer = .pump) {
        let pts = packet.pointee.pts; guard let data = packet.pointee.data, packet.pointee.size > 0, timeBase.den != 0 else { return }
        let tbSeconds = Double(timeBase.num) / Double(timeBase.den)
        harvestChunk(streamIndex: streamIndex, ptsSeconds: pts == Int64.min ? nil : Double(pts) * tbSeconds,
                     durationSeconds: max(0, Double(packet.pointee.duration) * tbSeconds), flags: packet.pointee.flags,
                     payload: Data(bytes: data, count: Int(packet.pointee.size)), assembleSplitDisplaySets: assembleSplitDisplaySets,
                     writer: writer, webvttSettings: WebVTTCueSettings.settings(onPacket: packet))
    }

    func harvestChunk(streamIndex: Int32, ptsSeconds: Double?, durationSeconds: Double, flags: Int32, payload: Data,
                      assembleSplitDisplaySets: Bool, writer: Writer = .pump, webvttSettings: String? = nil) {
        let bound = SourceTimestampBounds.maxPlausibleSeconds
        let ptsSeconds = ptsSeconds.flatMap { $0.isFinite && abs($0) < bound ? $0 : nil }
        let durationSeconds = durationSeconds.isFinite && durationSeconds < bound ? max(0, durationSeconds) : 0
        notifyObservers(lock.withLock { s -> [@Sendable () -> Void] in
            if let ptsSeconds { noteFirstReadLocked(&s, writer, at: ptsSeconds); if s.coverage.noteReach(writer, through: ptsSeconds) { s.changeCounter &+= 1 } }
            guard assembleSplitDisplaySets else {
                guard let ptsSeconds else { noteUnstoredReadLocked(&s, streamIndex, writer: writer, at: nil); return [] }
                appendLocked(&s, streamIndex: streamIndex, ptsSeconds: ptsSeconds, durationSeconds: durationSeconds, flags: flags, payload: payload, webvttSettings: webvttSettings)
                return takeObserversLocked(&s)
            }
            var chunk = (payload.count > 10 && payload[payload.startIndex] == 0x50 && payload[payload.startIndex + 1] == 0x47) ? payload.dropFirst(10) : payload
            let key = PendingKey(streamIndex: streamIndex, writer: writer)
            while !chunk.isEmpty {
                var pending = takePendingLocked(&s, key)
                if let pts = ptsSeconds, let open = pending, pts < open.ptsSeconds - 1.0 { pending = nil }
                if Self.pgsFirstSegmentType(in: chunk) == 0x16 {
                    if let unfinished = pending { noteDroppedSetLocked(&s, unfinished, streamIndex: streamIndex, writer: writer) }
                    guard let pts = ptsSeconds else { noteUnstoredReadLocked(&s, streamIndex, writer: writer, at: nil); break }
                    pending = PendingDisplaySet(ptsSeconds: pts, durationSeconds: durationSeconds, flags: flags, payload: Data())
                }
                guard var open = pending else {
                    if ptsSeconds != nil || s.prefetchReadFrom != nil { noteUnstoredReadLocked(&s, streamIndex, writer: writer, at: ptsSeconds) }
                    break
                }
                let endBoundary = Self.pgsEndBoundary(in: chunk)
                open.payload.append(endBoundary.map { chunk.prefix($0) } ?? chunk); open.flags |= flags
                chunk = endBoundary.map { chunk.dropFirst($0) } ?? Data()
                if open.payload.count > Self.maxPendingDisplaySetBytes { noteDroppedSetLocked(&s, open, streamIndex: streamIndex, writer: writer, through: ptsSeconds); break }
                if endBoundary != nil {
                    appendLocked(&s, streamIndex: streamIndex, ptsSeconds: open.ptsSeconds, durationSeconds: open.durationSeconds, flags: open.flags, payload: open.payload)
                } else { putPendingLocked(&s, open, key); enforceAggregateCapLocked(&s, justTouched: streamIndex) }
            }
            return takeObserversLocked(&s)
        })
    }

    static func pgsFirstSegmentType(in payload: Data) -> UInt8? { payload.count >= 3 ? payload[payload.startIndex] : nil }

    static func pgsEndBoundary(in payload: Data) -> Int? {
        payload.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var i = 0
            while i + 3 <= raw.count {
                let next = i + 3 + ((Int(base[i + 1]) << 8) | Int(base[i + 2]))
                if base[i] == 0x80 { return min(next, raw.count) }
                if next <= i { break }; i = next
            }
            return nil
        }
    }

    func entries(streamIndex: Int32, from: Double, through: Double) -> [StoredSubtitlePacket] { lock.withLock { entriesLocked($0, streamIndex: streamIndex, from: from, through: through) } }
    func entryCount(streamIndex: Int32, from: Double, through: Double) -> Int {
        lock.withLock { s -> Int in guard let e = s.entriesByStream[streamIndex], !e.isEmpty else { return 0 }; return max(0, Self.upperBound(e, through) - Self.lowerBound(e, from)) }
    }
    private func entriesLocked(_ s: State, streamIndex: Int32, from: Double, through: Double) -> [StoredSubtitlePacket] {
        guard let e = s.entriesByStream[streamIndex], !e.isEmpty else { return [] }
        let lo = Self.lowerBound(e, from), hi = Self.upperBound(e, through); return lo < hi ? Array(e[lo..<hi]) : []
    }
    func firstPTS(streamIndex: Int32, after ptsSeconds: Double) -> Double? {
        lock.withLock { s -> Double? in guard let e = s.entriesByStream[streamIndex] else { return nil }; let i = Self.upperBound(e, ptsSeconds); return i < e.count ? e[i].ptsSeconds : nil }
    }
    func frontier(streamIndex: Int32) -> Double? { lock.withLock { $0.entriesByStream[streamIndex]?.last?.ptsSeconds } }

    func prune(before cutoff: Double) {
        lock.withLock { s in
            for (idx, entries) in s.entriesByStream {
                let drop = Self.lowerBound(entries, cutoff); guard drop > 0 else { continue }
                noteEvictedLocked(&s, idx, through: entries[drop - 1].ptsSeconds)
                let kept = Array(entries[drop...]), newBytes = kept.reduce(0) { $0 + $1.payload.count }
                s.totalBytes += newBytes - (s.bytesByStream[idx] ?? 0)
                s.entriesByStream[idx] = kept; s.bytesByStream[idx] = newBytes; s.payloadHashesByRun[idx] = nil
            }
        }
    }

    func adoptContents(of other: SubtitlePacketStore) {
        guard other !== self else { return }
        let snap = other.lock.withLock { ($0.entriesByStream, $0.bytesByStream, $0.payloadHashesByRun, $0.lastTouchByStream, $0.touchCounter, $0.appendCounter, $0.coverage, $0.seededBytesByStream) }
        notifyObservers(lock.withLock { s -> [@Sendable () -> Void] in
            s.entriesByStream = snap.0; s.bytesByStream = snap.1; s.pendingSetByStream.removeAll(); s.payloadHashesByRun = snap.2
            s.lastTouchByStream = snap.3; s.touchCounter = snap.4; s.appendCounter = snap.5; s.coverage = snap.6
            s.seededBytesByStream = snap.7; s.totalBytes = snap.1.values.reduce(0, +); s.changeCounter &+= 1
            return takeObserversLocked(&s)
        })
    }

    func clear() {
        notifyObservers(lock.withLock { s -> [@Sendable () -> Void] in
            let obs = takeObserversLocked(&s), nextChange = s.changeCounter &+ 1, nextToken = s.nextObserverToken
            s = State(); s.changeCounter = nextChange; s.nextObserverToken = nextToken; return obs
        })
    }

    private func noteDroppedSetLocked(_ s: inout State, _ set: PendingDisplaySet, streamIndex: Int32, writer: Writer, through pts: Double? = nil) {
        noteUnstoredReadLocked(&s, streamIndex, writer: writer, at: max(set.ptsSeconds, pts ?? set.ptsSeconds))
    }
    private func noteUnstoredReadLocked(_ s: inout State, _ streamIndex: Int32, writer: Writer, at pts: Double?) {
        guard writer == .prefetch else { return }
        if let pts { noteEvictedLocked(&s, streamIndex, through: pts) } else { s.prefetchDroppedStreams.insert(streamIndex) }
    }
    private func noteEvictedLocked(_ s: inout State, _ streamIndex: Int32, through pts: Double) {
        s.evictedThroughByStream[streamIndex] = max(s.evictedThroughByStream[streamIndex] ?? -.infinity, pts)
    }
}

struct SubtitleHarvestCoverage: Sendable, Equatable {
    struct Span: Sendable, Equatable { var from: Double, through: Double }
    static let seamSeconds: Double = 0.25, maxUnannouncedAdvanceSeconds: Double = 30, maxSpans: Int = 128

    private var closed: [Span] = [], open: [SubtitlePacketStore.Writer: Span] = [:]
    var isEmpty: Bool { closed.isEmpty && open.isEmpty }
    func currentRun(_ writer: SubtitlePacketStore.Writer) -> Span? { open[writer] }
    func sortedSpans() -> [Span] { (closed + open.values).sorted { $0.from < $1.from } }

    mutating func noteAnchor(_ writer: SubtitlePacketStore.Writer, at seconds: Double) {
        guard seconds.isFinite else { return }; closeRun(writer); open[writer] = Span(from: seconds, through: seconds)
    }
    mutating func noteLostPosition(_ writer: SubtitlePacketStore.Writer) { closeRun(writer) }
    @discardableResult
    mutating func noteProgress(_ writer: SubtitlePacketStore.Writer, through seconds: Double) -> Bool {
        guard seconds.isFinite else { return false }
        guard var run = open[writer] else { open[writer] = Span(from: seconds, through: seconds); return true }
        guard seconds > run.through else { return false }
        if seconds - run.through > Self.maxUnannouncedAdvanceSeconds { closeRun(writer); open[writer] = Span(from: seconds, through: seconds); return true }
        run.through = seconds; open[writer] = run; return true
    }
    @discardableResult
    mutating func noteReach(_ writer: SubtitlePacketStore.Writer, through seconds: Double) -> Bool {
        guard seconds.isFinite else { return false }
        guard var run = open[writer] else { open[writer] = Span(from: seconds, through: seconds); return true }
        guard seconds > run.through else { return false }; run.through = seconds; open[writer] = run; return true
    }
    func covers(from: Double, through: Double) -> Bool { Self.covers(sortedSpans(), from: from, through: through) }

    static func covers(_ spans: [Span], from: Double, through: Double) -> Bool {
        guard from.isFinite, through.isFinite, through > from else { return true }
        var cursor = from
        for span in spans {
            guard span.from <= cursor + Self.seamSeconds else { return false }
            cursor = max(cursor, span.through); if cursor >= through { return true }
        }
        return cursor >= through
    }

    private mutating func closeRun(_ writer: SubtitlePacketStore.Writer) {
        guard let run = open.removeValue(forKey: writer), run.through > run.from else { return }
        var merged = run, out: [Span] = [], inserted = false; out.reserveCapacity(closed.count + 1)
        for existing in closed {
            if existing.through + Self.seamSeconds < merged.from { out.append(existing) }
            else if existing.from > merged.through + Self.seamSeconds { if !inserted { out.append(merged); inserted = true }; out.append(existing) }
            else { merged.from = min(merged.from, existing.from); merged.through = max(merged.through, existing.through) }
        }
        if !inserted { out.append(merged) }
        closed = out.sorted { $0.from < $1.from }
        if closed.count > Self.maxSpans { closed.removeFirst(closed.count - Self.maxSpans) }
    }
}

final class SidecarBitmapSource: @unchecked Sendable {
    static let streamKey: Int32 = -2, byteCap = 256 * 1024 * 1024
    let store: SubtitlePacketStore, codecID: AVCodecID
    private var codecpar: UnsafeMutablePointer<AVCodecParameters>?

    init?(stream: UnsafeMutablePointer<AVStream>) {
        guard let source = stream.pointee.codecpar, EmbeddedSubtitleDecoder.isBitmapCodec(source.pointee.codec_id),
              let copy = avcodec_parameters_alloc() else { return nil }
        guard avcodec_parameters_copy(copy, source) >= 0 else {
            var local: UnsafeMutablePointer<AVCodecParameters>? = copy; avcodec_parameters_free(&local); return nil
        }
        codecpar = copy; codecID = source.pointee.codec_id
        store = SubtitlePacketStore(perStreamByteCap: Self.byteCap, aggregateByteCap: Self.byteCap)
        store.setProtectedStreams([Self.streamKey]); store.noteHarvestAnchor(.pump, at: -.greatestFiniteMagnitude)
    }

    deinit { avcodec_parameters_free(&codecpar) }
    func harvest(packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational) {
        store.harvest(streamIndex: Self.streamKey, packet: packet, timeBase: timeBase, assembleSplitDisplaySets: codecID == AV_CODEC_ID_HDMV_PGS_SUBTITLE)
    }
    func finishReading() { store.noteHarvestReach(.pump, through: .greatestFiniteMagnitude) }
    var packets: [StoredSubtitlePacket] { store.entries(streamIndex: Self.streamKey, from: -.greatestFiniteMagnitude, through: .greatestFiniteMagnitude) }
    var packetCount: Int { store.entryCount(streamIndex: Self.streamKey, from: -.greatestFiniteMagnitude, through: .greatestFiniteMagnitude) }
    var retainedBytes: Int { store.totalRetainedBytes }

    func makeDecoder(sourceVideoWidth: Int32 = 1920, sourceVideoHeight: Int32 = 1080, sourceIsPQ: Bool = false) -> EmbeddedSubtitleDecoder? {
        codecpar.flatMap { EmbeddedSubtitleDecoder(codecpar: $0, sourceVideoWidth: sourceVideoWidth, sourceVideoHeight: sourceVideoHeight, sourceIsPQ: sourceIsPQ) }
    }

    func forEachDecodedBatch(batchSize: Int = 32, isCancelled: () -> Bool = { false }, _ body: ([SubtitleCue]) async -> Void) async {
        guard let decoder = makeDecoder(), let pkt = av_packet_alloc() else { return }
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        let entries = packets; var scratch: [UInt8] = [], batch: [SubtitleCue] = []
        for (index, entry) in entries.enumerated() {
            if isCancelled() { return }
            guard let event = AetherEngine.decodeStoredSubtitlePacket(entry, with: decoder, packet: pkt, scratch: &scratch) else { continue }
            let nextPTS = index + 1 < entries.count ? entries[index + 1].ptsSeconds : nil
            for cue in event.cues { batch.append((nextPTS.map { $0 > cue.startTime && $0 < cue.endTime } == true) ? cue.with(endTime: nextPTS!) : cue) }
            if batch.count >= batchSize { await body(batch); batch.removeAll(keepingCapacity: true) }
        }
        if !batch.isEmpty, !isCancelled() { await body(batch) }
    }
}

enum PQSubtitlePalette {
    static let graphicsWhiteNits = 203.0

    static func losesContrast(pixels: UnsafePointer<UInt8>, stride: Int, width: Int, height: Int, palette: UnsafePointer<UInt8>, converted: [UInt32]) -> Bool {
        var hasWhite = false, hasClippedColor = false
        for y in 0..<height {
            let row = pixels + y * stride
            for x in 0..<width {
                let idx = Int(row[x]), off = idx * 4; guard palette[off + 3] == 255 else { continue }
                guard converted[idx] == .max else { return false }
                if palette[off] == 255 && palette[off + 1] == 255 && palette[off + 2] == 255 { hasWhite = true } else { hasClippedColor = true }
            }
        }
        return hasWhite && hasClippedColor
    }

    static func sRGB(fromPQ r: UInt8, _ g: UInt8, _ b: UInt8) -> (r: UInt8, g: UInt8, b: UInt8) {
        let r709 = Double(r) / 255, g709 = Double(g) / 255, b709 = Double(b) / 255
        let y = 0.2126 * r709 + 0.7152 * g709 + 0.0722 * b709
        let r2020 = y + 1.4746 * ((r709 - y) / 1.5748), b2020 = y + 1.8814 * ((b709 - y) / 1.8556)
        let g2020 = (y - 0.2627 * r2020 - 0.0593 * b2020) / 0.6780
        let lr = nits(pq: r2020) / graphicsWhiteNits, lg = nits(pq: g2020) / graphicsWhiteNits, lb = nits(pq: b2020) / graphicsWhiteNits
        return (encode(1.6605 * lr - 0.5876 * lg - 0.0728 * lb), encode(-0.1246 * lr + 1.1329 * lg - 0.0083 * lb), encode(-0.0182 * lr - 0.1006 * lg + 1.1187 * lb))
    }

    static func nits(pq value: Double) -> Double {
        let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
        let p = pow(min(max(value, 0), 1), 1 / m2)
        return 10000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
    }

    private static func encode(_ linear: Double) -> UInt8 {
        let v = min(max(linear, 0), 1)
        return UInt8(((v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055) * 255).rounded())
    }
}
