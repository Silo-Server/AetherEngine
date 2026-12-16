import Foundation

/// Seekable `IOReader` over HTTP(S) byte ranges (remote ISO/UDF/BDMV disc images & DASH virtual
/// MP4 streams, #64 / #647 / #1007). Uses a native `Data` adaptive window and transitions to
/// `ProgressiveRangeStream` for sequential playback.
final class HTTPDiscIOReader: IOReader, SourceTransferCounting, @unchecked Sendable {
    private let url: URL, extraHeaders: [String: String], session: URLSession
    private let requestTimeout: TimeInterval
    private let baseChunkSize: Int, maxChunkSize: Int, streamRangeSize: Int, maxRetries: Int
    private let totalSize: Int64, residentSpans: [ResidentSpan]
    private let lock = NSLock()
    private var position: Int64 = 0, bufferStart: Int64 = -1, buffer = Data()
    private var lastFetchEnd: Int64 = -1, currentChunkSize: Int
    private let cancelLock = NSLock()
    private var cancelled = false, playbackStreaming = false
    private var stream: ProgressiveRangeStream?, cancellableStream: ProgressiveRangeStream?
    private let transferLock = NSLock()
    private var transferredBytes: Int64 = 0
    var sourceBytesFetched: Int64 { transferLock.withLock { transferredBytes } }
    convenience init?(
        url: URL, extraHeaders: [String: String] = [:],
        baseChunkSize: Int = 256 * 1024, maxChunkSize: Int = 8 * 1024 * 1024,
        streamRangeSize: Int = 64 * 1024 * 1024, maxRetries: Int = 3,
        requestTimeout: TimeInterval = 30, sessionConfiguration: URLSessionConfiguration? = nil,
        prewarmed: PrewarmedSource? = nil, knownSize: Int64? = nil
    ) {
        let session = Self.makeSession(sessionConfiguration)
        guard case .size(let size) = Self.resolveSize(
            url: url, extraHeaders: extraHeaders, session: session, requestTimeout: requestTimeout,
            maxRetries: maxRetries, knownSize: knownSize ?? prewarmed?.contentLength)
        else { session.invalidateAndCancel(); return nil }
        self.init(url: url, extraHeaders: extraHeaders, baseChunkSize: baseChunkSize, maxChunkSize: maxChunkSize,
                  streamRangeSize: streamRangeSize, maxRetries: maxRetries, requestTimeout: requestTimeout,
                  session: session, totalSize: size, residentSpans: Self.spans(from: prewarmed))
    }
    /// Audit DMX-201: lets a stopped open cancel the size probe before a reader exists.
    final class OpenHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false, session: URLSession?
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() {
            let s: URLSession? = lock.withLock { cancelled = true; defer { session = nil }; return session }
            s?.invalidateAndCancel()
        }
        fileprivate func attach(_ s: URLSession) {
            if lock.withLock({ if cancelled { return true }; session = s; return false }) { s.invalidateAndCancel() }
        }
        fileprivate func detach() { lock.withLock { session = nil } }
    }
    static func open(
        url: URL, extraHeaders: [String: String] = [:],
        baseChunkSize: Int = 256 * 1024, maxChunkSize: Int = 8 * 1024 * 1024,
        streamRangeSize: Int = 64 * 1024 * 1024, maxRetries: Int = 3,
        requestTimeout: TimeInterval = 30, sessionConfiguration: URLSessionConfiguration? = nil,
        prewarmed: PrewarmedSource? = nil, handle: OpenHandle? = nil
    ) throws -> HTTPDiscIOReader? {
        let session = makeSession(sessionConfiguration)
        handle?.attach(session)
        defer { handle?.detach() }
        switch resolveSize(url: url, extraHeaders: extraHeaders, session: session, requestTimeout: requestTimeout,
                           maxRetries: maxRetries, knownSize: prewarmed?.contentLength,
                           shouldAbort: handle.map { h in { h.isCancelled } }) {
        case .size(let size):
            return HTTPDiscIOReader(url: url, extraHeaders: extraHeaders, baseChunkSize: baseChunkSize,
                                    maxChunkSize: maxChunkSize, streamRangeSize: streamRangeSize, maxRetries: maxRetries,
                                    requestTimeout: requestTimeout, session: session, totalSize: size,
                                    residentSpans: spans(from: prewarmed))
        case .ignoresRange: session.invalidateAndCancel(); throw AVIOReaderError.originIgnoresRange
        case .unreachable: session.invalidateAndCancel(); return nil
        }
    }
    private static func spans(from prewarmed: PrewarmedSource?) -> [ResidentSpan] {
        prewarmed.map { [$0.head] + ($0.tail.map { [$0] } ?? []) } ?? []
    }
    private init(
        url: URL, extraHeaders: [String: String], baseChunkSize: Int, maxChunkSize: Int,
        streamRangeSize: Int, maxRetries: Int, requestTimeout: TimeInterval,
        session: URLSession, totalSize: Int64, residentSpans: [ResidentSpan]
    ) {
        let base = max(64 * 1024, baseChunkSize)
        self.url = url; self.extraHeaders = extraHeaders; self.baseChunkSize = base
        self.maxChunkSize = max(base, maxChunkSize); self.currentChunkSize = base
        self.streamRangeSize = streamRangeSize; self.maxRetries = max(0, maxRetries)
        self.requestTimeout = requestTimeout; self.session = session
        self.residentSpans = residentSpans.filter { !$0.isEmpty }; self.totalSize = totalSize
    }
    private static func makeSession(_ cfg: URLSessionConfiguration?) -> URLSession {
        let config = cfg ?? {
            let c = URLSessionConfiguration.ephemeral; c.requestCachePolicy = .reloadIgnoringLocalCacheData
            return EngineNetwork.configure(c)
        }()
        return URLSession(configuration: config, delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
    }
    private static func resolveSize(
        url: URL, extraHeaders: [String: String], session: URLSession,
        requestTimeout: TimeInterval, maxRetries: Int, knownSize: Int64?, shouldAbort: (() -> Bool)? = nil
    ) -> SizeProbe {
        if let knownSize, knownSize > 0 { return .size(knownSize) }
        return probeSize(url: url, extraHeaders: extraHeaders, session: session, timeout: requestTimeout,
                         maxRetries: max(0, maxRetries), shouldAbort: shouldAbort)
    }
    static func takePrewarm(for url: URL, extraHeaders: [String: String], store: SourcePrewarmStore = .shared) -> PrewarmedSource? {
        guard let warm = store.take(for: url), warm.head.start == 0, !warm.head.isEmpty, warm.contentLength > 0 else { return nil }
        guard warm.requestHeaders == extraHeaders else {
            EngineLog.emitLazy("[HTTPDiscIOReader] \(url.lastPathComponent): a warm exists for this URL but was fetched with different headers; opening cold (#647)", category: .demux)
            return nil
        }
        EngineLog.emitLazy("[HTTPDiscIOReader] \(url.lastPathComponent): adopted a prewarmed source: head=\(warm.head.data.count)B tail=\(warm.tail?.data.count ?? 0)B of \(warm.contentLength)B (#647)", category: .demux)
        return warm
    }
    static func rangeHeader(offset: Int64, length: Int) -> String { "bytes=\(offset)-\(offset + Int64(length) - 1)" }
    static func parseContentRangeTotal(_ value: String) -> Int64? { ContentRange(value)?.total }
    static func parseContentRangeStart(_ value: String) -> Int64? { ContentRange(value)?.start }
    static func nextChunkSize(position: Int64, lastFetchEnd: Int64, current: Int, base: Int, maxChunk: Int) -> Int {
        (position == lastFetchEnd && lastFetchEnd >= 0) ? min(current * 2, maxChunk) : base
    }
    static func streams(position: Int64, lastFetchEnd: Int64, nextChunk: Int, maxChunk: Int, streamRange: Int, playback: Bool = false) -> Bool {
        streamRange > maxChunk && position == lastFetchEnd && lastFetchEnd >= 0 && (nextChunk >= maxChunk || playback)
    }
    func read(_ outBuffer: UnsafeMutablePointer<UInt8>?, size n: Int32) -> Int32 {
        guard let out = outBuffer, n > 0 else { return -1 }
        return lock.withLock { read(locked: out, size: n) }
    }
    private func read(locked out: UnsafeMutablePointer<UInt8>, size n: Int32) -> Int32 {
        if position >= totalSize { return 0 }
        if let span = residentSpans.first(where: { $0.covers(position) }),
           let copied = span.serve(into: out, maxLen: min(Int(n), Int(totalSize - position)), at: position) {
            position += Int64(copied); lastFetchEnd = position; return Int32(copied)
        }
        if let s = stream {
            if s.skip(to: position), position < s.end {
                let got = s.read(into: out, size: min(Int(n), Int(totalSize - position)))
                guard got > 0 else { dropStreamLocked(); return -1 }
                position += Int64(got); lastFetchEnd = position; return Int32(got)
            }
            if s.position != position { lastFetchEnd = -1 }
            dropStreamLocked()
        }
        if position < bufferStart || position >= bufferStart + Int64(buffer.count) {
            currentChunkSize = Self.nextChunkSize(position: position, lastFetchEnd: lastFetchEnd,
                                                  current: currentChunkSize, base: baseChunkSize, maxChunk: maxChunkSize)
            let limit = residentSpans.lazy.map(\.start).filter { $0 > self.position }.min() ?? totalSize
            if Self.streams(position: position, lastFetchEnd: lastFetchEnd, nextChunk: currentChunkSize,
                            maxChunk: maxChunkSize, streamRange: streamRangeSize, playback: playbackStreaming),
               limit - position > Int64(maxChunkSize) {
                guard startStreamLocked(end: limit) else { return -1 }
                buffer = Data(); bufferStart = -1; return read(locked: out, size: n)
            }
            let want = Int(min(Int64(currentChunkSize), limit - position))
            guard want > 0, let data = fetchWithRetry(offset: position, length: want), !data.isEmpty else { return -1 }
            bufferStart = position; buffer = data; lastFetchEnd = position + Int64(buffer.count)
        }
        let toCopy = AVIOReader.copySlice(from: buffer, offset: Int(position - bufferStart),
                                          into: out, maxLen: min(Int(n), Int(totalSize - position)))
        position += Int64(toCopy)
        return Int32(toCopy)
    }
    func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == 65536 { return totalSize }
        return lock.withLock {
            let target: Int64
            switch whence {
            case SEEK_SET: target = offset
            case SEEK_CUR: target = position + offset
            case SEEK_END: target = totalSize + offset
            default: return -1
            }
            guard target >= 0 else { return -1 }
            position = target; return target
        }
    }
    func close() {
        let s: ProgressiveRangeStream? = cancelLock.withLock { defer { cancellableStream = nil }; return cancellableStream }
        s?.close(); session.invalidateAndCancel()
    }
    func cancel() {
        let s: ProgressiveRangeStream? = cancelLock.withLock { cancelled = true; return cancellableStream }
        s?.close(); session.getAllTasks { $0.forEach { $0.cancel() } }
    }
    private func startStreamLocked(end: Int64) -> Bool {
        let s = ProgressiveRangeStream(
            url: url, extraHeaders: extraHeaders, session: session, timeout: requestTimeout,
            start: position, end: end, rangeSize: streamRangeSize, watermark: maxChunkSize, maxRetries: maxRetries
        ) { [weak self] bytes in
            guard let self, bytes > 0 else { return }
            self.transferLock.withLock { self.transferredBytes &+= Int64(bytes) }
            Self.recordFetched(bytes: bytes)
        }
        let stopped: Bool = cancelLock.withLock { if !cancelled { cancellableStream = s }; return cancelled }
        if stopped { s.close(); return false }
        stream = s; playbackStreaming = true; return true
    }
    private func dropStreamLocked() {
        guard let s = stream else { return }
        stream = nil
        cancelLock.withLock { if cancellableStream === s { cancellableStream = nil } }
        s.close()
    }
    func makeIndependentReader() -> IOReader? {
        HTTPDiscIOReader(url: url, extraHeaders: extraHeaders, baseChunkSize: baseChunkSize,
                         maxChunkSize: maxChunkSize, streamRangeSize: streamRangeSize, maxRetries: maxRetries,
                         requestTimeout: requestTimeout, session: Self.makeSession(nil),
                         totalSize: totalSize, residentSpans: residentSpans)
    }
    private func fetchWithRetry(offset: Int64, length: Int, stop: RangeFetchStop? = nil) -> Data? {
        var attempt = 0
        while true {
            if cancelLock.withLock({ cancelled }) || stop?.isStopped == true { return nil }
            let response = Self.rangeGet(url: url, extraHeaders: extraHeaders, session: session,
                                         timeout: requestTimeout, offset: offset, length: length, stop: stop)
            if let response, !response.body.isEmpty { transferLock.withLock { transferredBytes &+= Int64(response.body.count) } }
            if stop?.isStopped == true { return nil }
            if let r = response, r.status == 206, !r.body.isEmpty, let cr = r.contentRange, Self.parseContentRangeStart(cr) == offset {
                return r.body.count > length ? Data(r.body.prefix(length)) : r.body
            }
            if let status = response?.status, [429, 503, 509].contains(status) { OriginRequestBudget.shared.noteRefusal(for: url, status: status) }
            attempt += 1
            if attempt > maxRetries || cancelLock.withLock({ cancelled }) || stop?.isStopped == true { return nil }
            let backoff = min(0.25 * Double(attempt), 1.0)
            if let stop { stop.sleep(for: backoff) } else { Thread.sleep(forTimeInterval: backoff) }
        }
    }
    private enum SizeProbe { case size(Int64), ignoresRange, unreachable }
    private static func probeSize(
        url: URL, extraHeaders: [String: String], session: URLSession,
        timeout: TimeInterval, maxRetries: Int, shouldAbort: (() -> Bool)? = nil
    ) -> SizeProbe {
        var attempt = 0
        while true {
            if shouldAbort?() == true { return .unreachable }
            let ticket = OriginRequestBudget.shared.acquire(for: url, label: "disc-probe", timeout: timeout, shouldAbort: shouldAbort)
            defer { OriginRequestBudget.shared.release(ticket) }
            if shouldAbort?() == true { return .unreachable }
            let r = rangeGet(url: url, extraHeaders: extraHeaders, session: session, timeout: timeout, offset: 0, length: 1)
            if shouldAbort?() == true { return .unreachable }
            if let r, r.status == 206, let cr = r.contentRange, let total = parseContentRangeTotal(cr) { return .size(total) }
            if let r, r.status == 200 {
                EngineLog.emitLazy("[HTTPDiscIOReader] \(url.lastPathComponent): server answered 200 to a range probe (hung up at the head); remote disc images need HTTP byte-range support.", category: .demux)
                return r.answer == .ignored ? .ignoresRange : .unreachable
            }
            attempt += 1
            if attempt > maxRetries {
                EngineLog.emitLazy("[HTTPDiscIOReader] \(url.lastPathComponent): range probe failed after \(attempt) attempt(s) (status=\(r.map { String($0.status) } ?? "no response")). Falling back to the streaming path.", category: .demux)
                return .unreachable
            }
            Thread.sleep(forTimeInterval: min(0.25 * Double(attempt), 1.0))
        }
    }
    struct RangeResponse { let status: Int, contentRange: String?, body: Data, answer: AVIOReader.RangeAnswer }
    /// Bounded range GET inside an `autoreleasepool` (#243; audit NET-102).
    static func rangeGet(
        url: URL, extraHeaders: [String: String], session: URLSession,
        timeout: TimeInterval, offset: Int64, length: Int, stop: RangeFetchStop? = nil
    ) -> RangeResponse? {
        if stop?.isStopped == true { return nil }
        return autoreleasepool {
            final class State: @unchecked Sendable { var answer: AVIOReader.RangeAnswer = .unjudged; var result: BoundedHTTPFetch.Result? }
            var req = URLRequest(engineURL: url, timeoutInterval: timeout)
            req.httpMethod = "GET"
            req.setValue(rangeHeader(offset: offset, length: length), forHTTPHeaderField: "Range")
            for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
            let state = State(), sem = DispatchSemaphore(value: 0)
            let fetch = BoundedHTTPFetch(
                limitPolicy: .clamp(length, cancelOnOvershoot: true), extraHeaders: extraHeaders,
                onResponse: { _, response in
                    guard let http = response as? HTTPURLResponse else { return .cancel() }
                    let ans = AVIOReader.rangeAnswer(http, requestedStart: offset, requestedEnd: offset + Int64(length) - 1)
                    state.answer = ans
                    switch ans {
                    case .honoured, .overWide:
                        return .allow(reserve: Int(max(0, min(http.expectedContentLength, Int64(length)))), cancelAtLimit: ans == .overWide)
                    default: return .cancel()
                    }
                })
            let task = fetch.attach(request: req, session: session) { state.result = $0; sem.signal() }
            guard stop?.attach({ task.cancel() }) ?? true else { task.cancel(); return nil }
            defer { stop?.detach() }
            task.resume()
            if sem.wait(timeout: .now() + timeout + 5) == .timedOut { task.cancel(); return nil }
            guard let result = state.result, let http = result.httpResponse else { return nil }
            Self.recordFetched(bytes: result.data.count)
            return RangeResponse(status: http.statusCode, contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                                 body: result.data, answer: state.answer)
        }
    }
    private static let fetchedLock = NSLock()
    nonisolated(unsafe) private static var fetchedBytesTotal: Int64 = 0, fetchedResetCount = 0
    private static func recordFetched(bytes: Int) { if bytes > 0 { fetchedLock.withLock { fetchedBytesTotal &+= Int64(bytes) } } }
    static var lifetimeFetchedBytes: Int64 { fetchedLock.withLock { fetchedBytesTotal } }
    static var lifetimeFetchedResetCount: Int { fetchedLock.withLock { fetchedResetCount } }
    static func resetLifetimeFetchedBytes() { fetchedLock.withLock { fetchedBytesTotal = 0; fetchedResetCount &+= 1 } }
}

extension HTTPDiscIOReader: ByteRangeFetching {
    static let fetchRangeContinuations = 8
    var budgetURL: URL? { url }
    /// Zero-copy `Data` range fetch (returns single-response chunk directly without copying).
    func fetchRangeData(offset: Int64, length: Int, stop: RangeFetchStop?) -> Data? {
        guard length > 0, offset >= 0 else { return nil }
        var combined = Data(), received = 0, continuations = 0
        while received < length {
            if received > 0 { continuations += 1; if continuations > Self.fetchRangeContinuations { return nil } }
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
}

/// Sequential delivery stream for `HTTPDiscIOReader` (#1007). Uses `StreamingHTTPTransfer`,
/// `ChunkedByteWindow`, and end-and-refill at `watermark` instead of forbidden `task.suspend()` (#220/#310).
final class ProgressiveRangeStream: @unchecked Sendable {
    private let url: URL, extraHeaders: [String: String], session: URLSession
    private let timeout: TimeInterval, rangeSize: Int, watermark: Int, maxRetries: Int
    private let onReceived: (Int) -> Void
    let end: Int64
    private let cond = NSCondition()
    private var window = ChunkedByteWindow()
    private var readOffset: Int64, frontier: Int64, requestEnd: Int64 = 0
    private var transfer: StreamingHTTPTransfer?, generation = 0
    private var validator: (field: String, value: String)?
    private var parked = false, failures = 0, failed = false, closed = false
    private let startOffset: Int64, openedAt = ProcessInfo.processInfo.systemUptime
    private var ranges = 0, requestStartedAt: TimeInterval = 0, awaitingFirstByte = false
    private var firstByteMax: TimeInterval = 0, holds = 0, parkedAt: TimeInterval = 0
    private var heldTime: TimeInterval = 0, readWaits = 0, readWaitTime: TimeInterval = 0
    init(
        url: URL, extraHeaders: [String: String], session: URLSession, timeout: TimeInterval,
        start: Int64, end: Int64, rangeSize: Int, watermark: Int, maxRetries: Int, onReceived: @escaping (Int) -> Void
    ) {
        self.url = url; self.extraHeaders = extraHeaders; self.session = session; self.timeout = timeout
        self.rangeSize = max(64 * 1024, rangeSize); self.watermark = max(64 * 1024, watermark)
        self.maxRetries = max(0, maxRetries); self.onReceived = onReceived; self.end = end
        self.readOffset = start; self.frontier = start; self.startOffset = start
        cond.withLock { startRequestLocked() }
    }
    var position: Int64 { cond.withLock { readOffset } }
    func skip(to target: Int64) -> Bool {
        cond.withLock {
            guard target >= readOffset, target < readOffset + Int64(window.count) else { return target == readOffset }
            consumeLocked(Int(target - readOffset), into: nil); return true
        }
    }
    func read(into out: UnsafeMutablePointer<UInt8>, size: Int) -> Int {
        cond.withLock {
            let waitStart: TimeInterval? = window.isEmpty && !closed && !failed && readOffset < end ? ProcessInfo.processInfo.systemUptime : nil
            defer { if let waitStart { readWaits += 1; readWaitTime += ProcessInfo.processInfo.systemUptime - waitStart } }
            while window.isEmpty {
                if closed || failed { return -1 }
                if readOffset >= end { return 0 }
                if !cond.wait(until: Date().addingTimeInterval(timeout + 5)), window.isEmpty, !closed, !failed { failLocked() }
            }
            let n = min(size, window.count)
            consumeLocked(n, into: out); return n
        }
    }
    func close() {
        let (toCancel, summary): (StreamingHTTPTransfer?, String?) = cond.withLock {
            let line = closed ? nil : summaryLocked()
            closed = true
            let current = transfer; transfer = nil; generation += 1
            window.removeAll(); cond.broadcast(); return (current, line)
        }
        toCancel?.cancelTransfer()
        if let summary { EngineLog.emitLazy(summary, category: .demux) }
    }
    private func summaryLocked() -> String {
        let now = ProcessInfo.processInfo.systemUptime, held = heldTime + (parked ? now - parkedAt : 0)
        let life = now - openedAt, bytes = frontier - startOffset, active = max(life - held, 0.001)
        func s(_ t: TimeInterval) -> String { String(format: "%.2fs", t) }
        return "[HTTPDiscIOReader] \(url.lastPathComponent): stream at \(startOffset) closed after \(s(life)): \(bytes / 1_048_576) MiB, \(String(format: "%.1f", Double(bytes) * 8 / active / 1_000_000)) Mb/s while not held, \(ranges) range(s), first byte max \(Int(firstByteMax * 1000)) ms, \(holds) hold(s) for \(s(held)), \(readWaits) read wait(s) for \(s(readWaitTime)) (#1007)"
    }
    private func consumeLocked(_ count: Int, into out: UnsafeMutablePointer<UInt8>?) {
        if let out, count > 0 { window.copyBytes(to: out, from: 0, count: count) }
        window.dropFirst(count); readOffset += Int64(count)
        if parked, window.count <= watermark / 2, !closed, !failed, frontier < end { endHoldLocked(); startRequestLocked() }
    }
    private func startRequestLocked() {
        guard !closed, !failed, frontier < end else { return }
        generation += 1
        let gen = generation, start = frontier
        requestEnd = min(frontier + Int64(rangeSize), end)
        let reqEnd = requestEnd
        var req = URLRequest(engineURL: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue(HTTPDiscIOReader.rangeHeader(offset: start, length: Int(reqEnd - start)), forHTTPHeaderField: "Range")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if let validator { req.setValue(validator.value, forHTTPHeaderField: "If-Range") }
        final class RefusalBox: @unchecked Sendable { var reason: String? }
        let refusal = RefusalBox()
        let xfer = StreamingHTTPTransfer(
            extraHeaders: extraHeaders,
            onResponse: { [weak self] _, response in
                guard let self, let http = response as? HTTPURLResponse else { refusal.reason = "not HTTP"; return .cancel }
                switch AVIOReader.rangeAnswer(http, requestedStart: start, requestedEnd: reqEnd - 1) {
                case .honoured, .overWide:
                    // Some servers ignore If-Range. Reject a different image even
                    // when the server sends a correctly positioned partial response.
                    let matches = self.cond.withLock {
                        guard gen == self.generation, !self.closed else { return false }
                        if let previous = self.validator {
                            if let current = http.value(forHTTPHeaderField: previous.field), current != previous.value {
                                self.failed = true
                                self.cond.broadcast()
                                return false
                            }
                        } else if let tag = http.value(forHTTPHeaderField: "ETag"), tag.hasPrefix("\"") {
                            self.validator = ("ETag", tag)
                        } else if let date = http.value(forHTTPHeaderField: "Last-Modified") {
                            self.validator = ("Last-Modified", date)
                        }
                        return true
                    }
                    return matches ? .allow : .cancel
                case .misplaced(let served): refusal.reason = "206 starts at \(served)"; return .cancel
                case .ignored, .wholeFile: refusal.reason = "status \(http.statusCode) without the range"; return .cancel
                case .unjudged: refusal.reason = "status \(http.statusCode)"; return .cancel
                }
            },
            onData: { [weak self] task, data in self?.received(data, generation: gen, task: task) },
            onComplete: { [weak self] _, _ in self?.completed(generation: gen, refused: refusal.reason) })
        xfer.attach(to: session.dataTask(with: req))
        transfer = xfer; endHoldLocked(); ranges += 1
        requestStartedAt = ProcessInfo.processInfo.systemUptime; awaitingFirstByte = true
        xfer.startTransfer()
    }
    private func endHoldLocked() { if parked { heldTime += ProcessInfo.processInfo.systemUptime - parkedAt }; parked = false }
    private func failLocked() { failed = true; let c = transfer; transfer = nil; generation += 1; cond.broadcast(); c?.cancelTransfer() }
    private func received(_ data: Data, generation g: Int, task t: URLSessionDataTask) {
        let (accepted, shouldCancel): (Bool, Bool) = cond.withLock {
            guard g == generation, !closed else { return (false, false) }
            let room = Int(requestEnd - frontier), take = min(room, data.count)
            if awaitingFirstByte { awaitingFirstByte = false; firstByteMax = max(firstByteMax, ProcessInfo.processInfo.systemUptime - requestStartedAt) }
            if take > 0 { window.append(take < data.count ? data.prefix(take) : data); frontier += Int64(take); failures = 0; cond.broadcast() }
            if data.count > room { return (true, true) }
            if frontier < requestEnd, window.count >= watermark {
                // AE#220/#310: end the transfer at high water instead of calling task.suspend().
                parked = true; holds += 1; parkedAt = ProcessInfo.processInfo.systemUptime; transfer = nil; generation += 1
                return (true, true)
            }
            return (true, false)
        }
        if accepted { onReceived(data.count) }
        if shouldCancel { t.cancel() }
    }
    private func completed(generation g: Int, refused: String?) {
        cond.withLock {
            guard g == generation, !closed, !failed else { return }
            transfer = nil; endHoldLocked()
            if frontier >= requestEnd {
                if frontier < end {
                    if window.count >= watermark { parked = true; holds += 1; parkedAt = ProcessInfo.processInfo.systemUptime }
                    else { startRequestLocked() }
                }
                return
            }
            failures += 1
            if let refused { EngineLog.emitLazy("[HTTPDiscIOReader] \(url.lastPathComponent): streamed range at \(frontier) refused (\(refused)) (#1007)", category: .demux) }
            if failures > maxRetries {
                EngineLog.emitLazy("[HTTPDiscIOReader] \(url.lastPathComponent): streamed range at \(frontier) failed \(failures) time(s), giving up (#1007)", category: .demux)
                failLocked(); return
            }
            let delay = min(0.25 * Double(failures), 1.0), retryGen = generation
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.cond.withLock {
                    guard retryGen == self.generation, self.transfer == nil, !self.parked else { return }
                    self.startRequestLocked()
                }
            }
        }
    }
}
