import Foundation

/// Serves a `DASHVirtualLayout` as one seekable fragmented-MP4 byte stream (#859, #1212, #1219).
/// Stores subsegments as zero-copy `Data` blocks in `SubsegmentCache` and rewrites `moof` boxes inline.
final class DASHVirtualMP4Reader: IOReader, SourceTransferCounting, @unchecked Sendable {
    private let layout: DASHVirtualLayout, sources: [IOReader], caches: [SubsegmentCache], lock = NSLock()
    private var position: Int64 = 0, scans: [Int: (next: Int64, patches: [DASHFragmentPatcher.Patch])] = [:]
    private static let moofCeiling: Int64 = 32 * 1024 * 1024

    init(layout: DASHVirtualLayout, sources: [IOReader], fetchesAhead: Bool = true, budgetParents: [URL] = []) {
        precondition(sources.count == layout.trackIDMaps.count)
        self.layout = layout; self.sources = sources
        caches = sources.indices.map { s in
            SubsegmentCache(reader: sources[s],
                            spans: layout.pieces.filter { $0.source == s }.map { ($0.sourceOffset, $0.sourceOffset + $0.size) },
                            label: "source \(s)", fetchesAhead: fetchesAhead, budgetParents: budgetParents)
        }
    }

    var totalSize: Int64 { layout.totalSize }
    var randomAccessStartsSeconds: [Double] { layout.randomAccessStartsSeconds }
    var interleaveLeadSeconds: Double { layout.interleaveLeadSeconds }
    var videoSubsegmentSeconds: Double { layout.videoSubsegmentSeconds }
    var discImageProbeEnabled: Bool { false }
    var sourceBytesFetched: Int64 { sources.reduce(0) { $0 + (($1 as? SourceTransferCounting)?.sourceBytesFetched ?? 0) } }

    func prefetchOpeningSubsegments() {
        for s in caches.indices { if let first = layout.pieces.first(where: { $0.source == s }) { caches[s].prefetch(at: first.sourceOffset) } }
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        return lock.withLock {
            guard position < layout.totalSize else { return 0 }
            let want = Int64(size), headerCount = Int64(layout.header.count)
            if position < headerCount {
                let n = min(want, headerCount - position)
                layout.header.withUnsafeBufferPointer { buffer.update(from: $0.baseAddress! + Int(position), count: Int(n)) }
                position += n; return Int32(n)
            }
            guard let index = layout.pieceIndex(containing: position) else { return 0 }
            let piece = layout.pieces[index], within = position - piece.virtualOffset, n = min(want, piece.size - within)
            let patches = scan(index, through: within + n)
            let got = caches[piece.source].copy(at: piece.sourceOffset + within, into: buffer, count: n)
            guard got > 0 else { return -1 }
            for patch in patches {
                let lo = max(patch.offset, within), hi = min(patch.offset + Int64(patch.bytes.count), within + got)
                if lo < hi { for k in lo..<hi { buffer[Int(k - within)] = patch.bytes[Int(k - patch.offset)] } }
            }
            position += got; return Int32(got)
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == 65536 { return layout.totalSize }
        return lock.withLock {
            let target: Int64
            switch whence {
            case SEEK_SET: target = offset; case SEEK_CUR: target = position + offset; case SEEK_END: target = layout.totalSize + offset
            default: return -1
            }
            guard target >= 0 else { return -1 }
            position = target; return target
        }
    }

    func close() {
        let running = caches.flatMap { $0.shutDown() }
        if !running.isEmpty {
            sources.forEach { $0.cancel() }
            for p in running { while !p.wait(timeout: 0.05) { sources.forEach { $0.cancel() } } }
        }
        sources.forEach { $0.close() }
    }

    func cancel() { sources.forEach { $0.cancel() } }

    func makeIndependentReader() -> IOReader? {
        var forks: [IOReader] = []
        for s in sources {
            guard let fork = s.makeIndependentReader() else { forks.forEach { $0.close() }; return nil }
            forks.append(fork)
        }
        return DASHVirtualMP4Reader(layout: layout, sources: forks)
    }

    private func readBytes(_ source: Int, at offset: Int64, count: Int64) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: Int(count))
        let got = bytes.withUnsafeMutableBufferPointer { caches[source].copy(at: offset, into: $0.baseAddress!, count: count) }
        return got == count ? bytes : nil
    }

    private func scan(_ index: Int, through end: Int64) -> [DASHFragmentPatcher.Patch] {
        let piece = layout.pieces[index]
        var state = scans[index] ?? (0, [])
        while state.next < end, state.next + 8 <= piece.size {
            let at = piece.sourceOffset + state.next
            guard let head = readBytes(piece.source, at: at, count: min(16, piece.size - state.next)) else { break }
            var size = Int64(MP4BoxReader.u32(head, at: 0))
            if size == 1, head.count >= 16 { size = Int64(bitPattern: MP4BoxReader.u64(head, at: 8)) }
            if size == 0 { size = piece.size - state.next }
            guard size >= 8, size <= piece.size - state.next else {
                EngineLog.emitLazy("[DASH] piece \(index): box at +\(state.next) runs past subsegment; serving unpatched", category: .demux)
                state.next = piece.size; break
            }
            let type = MP4BoxReader.fourCC(head, at: 4) ?? ""
            if type == "moof" {
                guard size <= Self.moofCeiling, let moof = readBytes(piece.source, at: at, count: size) else { break }
                state.patches += DASHFragmentPatcher.moofPatches(
                    moof, idMap: layout.trackIDMaps[piece.source], sourceToVirtualDelta: piece.virtualOffset - piece.sourceOffset
                ).map { .init(offset: $0.offset + state.next, bytes: $0.bytes) }
            } else if DASHFragmentPatcher.retypedTopLevelBoxes.contains(type) {
                state.patches.append(.init(offset: state.next + 4, bytes: Array("free".utf8)))
            }
            state.next += size
        }
        scans[index] = state; return state.patches
    }

    /// Whole-subsegment zero-copy `Data` block cache with single-block read-ahead (#1212, #1219).
    final class SubsegmentCache: @unchecked Sendable {
        static let maxBlock: Int64 = 4 * 1024 * 1024
        static let byteBudget: Int64 = 2 * maxBlock
        static let tracedFetches = 12

        private let reader: IOReader, fetcher: ByteRangeFetching?, fetchesAhead: Bool, budgetParents: [URL]
        private let label: String, spans: [(start: Int64, end: Int64)], fileSize: Int64, lock = NSLock()
        private var blocks: [Int64: Data] = [:], recency: [Int64] = [], inFlight: [Int64: Pending] = [:]
        private var fetchCount = 0, shutDownCalled = false

        final class Pending: @unchecked Sendable {
            let done = DispatchSemaphore(value: 0), stop = RangeFetchStop()
            var bytes: Data?
            func wait() { done.wait(); done.signal() }
            func wait(timeout: TimeInterval) -> Bool {
                guard done.wait(timeout: .now() + timeout) == .success else { return false }
                done.signal(); return true
            }
        }

        func shutDown() -> [Pending] { lock.withLock { shutDownCalled = true; return Array(inFlight.values) } }

        init(reader: IOReader, spans: [(start: Int64, end: Int64)], label: String, fetchesAhead: Bool = true, budgetParents: [URL] = []) {
            self.reader = reader; self.fetcher = reader as? ByteRangeFetching; self.fetchesAhead = fetchesAhead
            self.budgetParents = budgetParents; self.spans = spans.sorted { $0.start < $1.start }
            self.label = label; self.fileSize = reader.seek(offset: 0, whence: 65536)
        }

        func copy(at offset: Int64, into out: UnsafeMutablePointer<UInt8>, count: Int64) -> Int64 {
            var done: Int64 = 0
            while done < count {
                let at = offset + done
                guard let (start, block) = block(containing: at), at - start < Int64(block.count) else { break }
                let n = AVIOReader.copySlice(from: block, offset: Int(at - start), into: out + Int(done), maxLen: Int(count - done))
                guard n > 0 else { break }
                done += Int64(n)
            }
            return done > 0 ? done : -1
        }

        func range(containing offset: Int64) -> (start: Int64, end: Int64)? {
            guard offset >= 0, fileSize <= 0 || offset < fileSize else { return nil }
            let fileEnd = fileSize > 0 ? fileSize : Int64.max
            let (base, limit) = span(containing: offset).map { ($0.start, min($0.end, fileEnd)) } ?? (0, fileEnd)
            let start = base + (offset - base) / Self.maxBlock * Self.maxBlock
            return (start, min(limit, start + Self.maxBlock))
        }

        private func span(containing offset: Int64) -> (start: Int64, end: Int64)? {
            var lo = 0, hi = spans.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if spans[mid].end <= offset { lo = mid + 1 } else if spans[mid].start > offset { hi = mid - 1 } else { return spans[mid] }
            }
            return nil
        }

        private func block(containing offset: Int64) -> (Int64, Data)? {
            guard let range = range(containing: offset) else { return nil }
            let cached: (hit: Data?, pending: Pending?) = lock.withLock {
                if let hit = blocks[range.start] { touch(range.start); return (hit, nil) }
                return (nil, inFlight[range.start])
            }
            if let hit = cached.hit { prefetch(after: range); return (range.start, hit) }
            if cached.pending == nil {
                let next = fileSize <= 0 || range.end < fileSize ? self.range(containing: range.end)?.start : nil
                lock.withLock { inFlight.filter { $0.key != next }.map(\.value) }.forEach { $0.stop.stop() }
            }
            var data: Data?
            if let pending = cached.pending { pending.wait(); data = pending.bytes }
            if data == nil { data = fetch(range, prefetch: false) }
            guard let data else { return nil }
            lock.withLock { store(range.start, data) }
            prefetch(after: range); return (range.start, data)
        }

        private func prefetch(after range: (start: Int64, end: Int64)) { if fileSize <= 0 || range.end < fileSize { prefetch(at: range.end) } }

        func prefetch(at offset: Int64) {
            guard fetchesAhead, let fetcher, span(containing: offset) != nil, let next = self.range(containing: offset),
                  lock.withLock({ !shutDownCalled && blocks[next.start] == nil && inFlight[next.start] == nil }) else { return }
            var ticket: OriginRequestBudget.Ticket?
            if let url = fetcher.budgetURL {
                let budget = OriginRequestBudget.shared
                guard budget.limit(for: url) == nil, budgetParents.allSatisfy({ budget.limit(for: $0) == nil }),
                      let granted = budget.tryAcquire(for: url, label: "dash-ahead") else { return }
                ticket = granted
            }
            let pending: Pending? = lock.withLock {
                guard !shutDownCalled, blocks[next.start] == nil, inFlight[next.start] == nil else { return nil }
                let p = Pending(); inFlight[next.start] = p; return p
            }
            guard let pending else { OriginRequestBudget.shared.release(ticket); return }
            DispatchQueue.global(qos: .userInitiated).async { [self, ticket] in
                let data = fetch(next, prefetch: true, stop: pending.stop)
                OriginRequestBudget.shared.release(ticket)
                lock.withLock { inFlight[next.start] = nil; if let data, !pending.stop.isStopped { store(next.start, data) } }
                pending.bytes = data; pending.done.signal()
            }
        }

        private func fetch(_ range: (start: Int64, end: Int64), prefetch: Bool, stop: RangeFetchStop? = nil) -> Data? {
            let length = Int(range.end - range.start), began = DispatchTime.now().uptimeNanoseconds
            var data: Data?
            if let fetcher {
                data = fetcher.fetchRangeData(offset: range.start, length: length, stop: stop)
            } else if reader.seek(offset: range.start, whence: SEEK_SET) == range.start {
                var buf = Data(count: length), got = 0
                while got < length {
                    let r = buf.withUnsafeMutableBytes { raw -> Int32 in
                        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                        return autoreleasepool { reader.read(base + got, size: Int32(length - got)) }
                    }
                    if r <= 0 { break }; got += Int(r)
                }
                data = got == length ? buf : nil
            }
            if let got = data, got.count != length { data = nil }
            let ordinal: Int = lock.withLock { fetchCount += 1; return fetchCount }
            if ordinal <= Self.tracedFetches {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
                EngineLog.emitLazy("[DASH] fetch #\(ordinal) \(label) bytes \(range.start)-\(range.end - 1) (\(length / 1024) KiB\(prefetch ? ", ahead" : "")): \(data.map { "\($0.count) B" } ?? (stop?.isStopped == true ? "stopped" : "failed")) in \(String(format: "%.0f", ms)) ms", category: .demux)
            }
            return data
        }

        private func store(_ start: Int64, _ data: Data) {
            if blocks[start] == nil { recency.append(start) } else { touch(start) }
            blocks[start] = data
            var held = blocks.values.reduce(Int64(0)) { $0 + Int64($1.count) }
            while held > Self.byteBudget, recency.count > 2 { held -= Int64(blocks.removeValue(forKey: recency.removeFirst())?.count ?? 0) }
        }

        private func touch(_ start: Int64) {
            guard recency.last != start else { return }
            recency.removeAll { $0 == start }; recency.append(start)
        }
    }
}

// MARK: - ByteRangeFetching, RangeFetchStop & Shared Warm URLSession

protocol ByteRangeFetching: AnyObject {
    func fetchRange(offset: Int64, length: Int, stop: RangeFetchStop?) -> [UInt8]?
    func fetchRangeData(offset: Int64, length: Int, stop: RangeFetchStop?) -> Data?
    var budgetURL: URL? { get }
}

extension ByteRangeFetching {
    var budgetURL: URL? { nil }
    func fetchRangeData(offset: Int64, length: Int, stop: RangeFetchStop?) -> Data? { fetchRange(offset: offset, length: length, stop: stop).map(Data.init) }
}

final class RangeFetchStop: @unchecked Sendable {
    private let lock = NSCondition()
    private var stopped = false, cancelInFlight: (@Sendable () -> Void)?
    var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        let cancel: (@Sendable () -> Void)? = lock.withLock { stopped = true; lock.broadcast(); defer { cancelInFlight = nil }; return cancelInFlight }
        cancel?()
    }
    func sleep(for seconds: TimeInterval) { let d = Date(timeIntervalSinceNow: seconds); lock.withLock { while !stopped, lock.wait(until: d) {} } }
    func attach(_ cancel: @escaping @Sendable () -> Void) -> Bool { lock.withLock { guard !stopped else { return false }; cancelInFlight = cancel; return true } }
    func detach() { lock.withLock { cancelInFlight = nil } }
}

/// ARC-managed shared keep-alive `URLSession` pool reused across DASH tracks and HTTP disc folder scans.
final class SharedURLSession: @unchecked Sendable {
    let session: URLSession
    private let lock = NSLock()
    private var cancelGen: UInt64 = 0
    var cancelGeneration: UInt64 { lock.withLock { cancelGen } }

    init(timeoutIntervalForResource: TimeInterval? = nil, maxConnectionsPerHost: Int? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let timeoutIntervalForResource { config.timeoutIntervalForResource = timeoutIntervalForResource }
        if let maxConnectionsPerHost { config.httpMaximumConnectionsPerHost = maxConnectionsPerHost }
        session = URLSession(configuration: EngineNetwork.configure(config), delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }
    func cancelAllTasks() { lock.withLock { cancelGen &+= 1 }; session.getAllTasks { $0.forEach { $0.cancel() } } }
}

/// Zero-copy `Data` range reader sharing a warm `SharedURLSession` (DASH tracks and HTTP disc small files).
final class SharedSessionRangeReader: IOReader, ByteRangeFetching, SourceTransferCounting, @unchecked Sendable {
    private let url: URL, extraHeaders: [String: String], totalSize: Int64, requestTimeout: TimeInterval, maxRetries: Int
    private let cursorLock = NSLock(), stateLock = NSLock(), transferLock = NSLock()
    private var position: Int64 = 0, bufferStart: Int64 = -1, buffer = Data()
    private var sharedSession: SharedURLSession?, cancelled = false, activeStops: [ObjectIdentifier: RangeFetchStop] = [:], transferredBytes: Int64 = 0

    var budgetURL: URL? { url }
    var discImageProbeEnabled: Bool { false }
    var sourceBytesFetched: Int64 { transferLock.withLock { transferredBytes } }

    init(url: URL, extraHeaders: [String: String] = [:], session: SharedURLSession,
         totalSize: Int64, requestTimeout: TimeInterval = 30, maxRetries: Int = 3) {
        self.url = url; self.extraHeaders = extraHeaders; self.sharedSession = session
        self.totalSize = totalSize; self.requestTimeout = requestTimeout; self.maxRetries = max(0, maxRetries)
    }

    func fetchRangeData(offset: Int64, length: Int, stop: RangeFetchStop?) -> Data? {
        guard length > 0, offset >= 0 else { return nil }
        var combined = Data(), received = 0, continuations = 0
        while received < length {
            if received > 0 { continuations += 1; if continuations > HTTPDiscIOReader.fetchRangeContinuations { return nil } }
            guard let chunk = fetchWithRetry(offset: offset + Int64(received), length: length - received, stop: stop) else { return nil }
            if received == 0 && chunk.count == length { return chunk }
            if combined.isEmpty { combined.reserveCapacity(length) }
            combined.append(chunk); received = combined.count
        }
        return combined
    }

    func fetchRange(offset: Int64, length: Int, stop: RangeFetchStop?) -> [UInt8]? {
        fetchRangeData(offset: offset, length: length, stop: stop).map { [UInt8]($0) }
    }

    func read(_ outBuffer: UnsafeMutablePointer<UInt8>?, size n: Int32) -> Int32 {
        guard let out = outBuffer, n > 0 else { return -1 }
        return cursorLock.withLock {
            if position >= totalSize { return 0 }
            if position < bufferStart || position >= bufferStart + Int64(buffer.count) {
                let want = Int(min(max(Int64(256 * 1024), Int64(n)), totalSize - position))
                // A disc read can return a short 206 and resume at the next byte.
                // Only DASH cache fills need an entire range in one call.
                guard want > 0, let data = fetchWithRetry(offset: position, length: want, stop: nil) else { return -1 }
                bufferStart = position; buffer = data
            }
            let copied = AVIOReader.copySlice(from: buffer, offset: Int(position - bufferStart),
                                              into: out, maxLen: min(Int(n), Int(totalSize - position)))
            position += Int64(copied); return Int32(copied)
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == 65536 { return totalSize }
        return cursorLock.withLock {
            let target: Int64
            switch whence {
            case SEEK_SET: target = offset; case SEEK_CUR: target = position + offset; case SEEK_END: target = totalSize + offset
            default: return -1
            }
            guard target >= 0 else { return -1 }
            position = target; return target
        }
    }

    func cancel() { stateLock.withLock { () -> [RangeFetchStop] in cancelled = true; return Array(activeStops.values) }.forEach { $0.stop() } }
    func close() {
        stateLock.withLock { () -> [RangeFetchStop] in cancelled = true; sharedSession = nil; defer { activeStops.removeAll() }; return Array(activeStops.values) }.forEach { $0.stop() }
    }
    func makeIndependentReader() -> IOReader? {
        SharedSessionRangeReader(url: url, extraHeaders: extraHeaders,
                                 session: stateLock.withLock { sharedSession } ?? SharedURLSession(timeoutIntervalForResource: 120),
                                 totalSize: totalSize, requestTimeout: requestTimeout, maxRetries: maxRetries)
    }

    private func fetchWithRetry(offset: Int64, length: Int, stop: RangeFetchStop?) -> Data? {
        let effectiveStop = stop ?? RangeFetchStop(), key = ObjectIdentifier(effectiveStop)
        guard let pool = stateLock.withLock({ () -> SharedURLSession? in
            guard !cancelled, let s = sharedSession else { return nil }; activeStops[key] = effectiveStop; return s
        }) else { return nil }
        let startGen = pool.cancelGeneration
        defer { stateLock.withLock { _ = activeStops.removeValue(forKey: key) } }
        var attempt = 0
        while true {
            if stateLock.withLock({ cancelled }) || effectiveStop.isStopped || pool.cancelGeneration != startGen { return nil }
            let response = HTTPDiscIOReader.rangeGet(url: url, extraHeaders: extraHeaders, session: pool.session,
                                                     timeout: requestTimeout, offset: offset, length: length, stop: effectiveStop)
            if let body = response?.body, !body.isEmpty { transferLock.withLock { transferredBytes &+= Int64(body.count) } }
            if effectiveStop.isStopped || pool.cancelGeneration != startGen { return nil }
            if let r = response, r.status == 206, !r.body.isEmpty, let cr = r.contentRange,
               HTTPDiscIOReader.parseContentRangeStart(cr) == offset {
                return r.body.count > length ? Data(r.body.prefix(length)) : r.body
            }
            if let s = response?.status, [429, 503, 509].contains(s) { OriginRequestBudget.shared.noteRefusal(for: url, status: s) }
            attempt += 1
            if attempt > maxRetries || stateLock.withLock({ cancelled }) || effectiveStop.isStopped || pool.cancelGeneration != startGen { return nil }
            effectiveStop.sleep(for: min(0.25 * Double(attempt), 1.0))
        }
    }
}
