import CommonCrypto
import Foundation
import os

/// Time-seekable MPEG-TS VOD (and growing EVENT, AE#1249) HLS ingest reader backed by `ByteFIFO`.
final class HLSVODIngestReader: TimeSeekableIOReader, @unchecked Sendable {
    private struct ResolvedMedia: Sendable {
        let url: URL, refreshURL: URL, segments: [HLSMediaSegment], starts: [Double]
        let duration: Double, mediaSequence: Int, targetDuration: Double, isGrowing: Bool
    }
    private struct PrimedSegment { let url: URL, head: Data, body: PersistentHTTP1Transport.Body }
    enum Acceptance: Equatable, Sendable {
        case hevcInMPEGTS, anyMPEGTS
        func accepts(_ verdict: MPEGTransportStreamCodecProbe.Verdict) -> Bool {
            switch verdict {
            case .hevcInMPEGTS: true
            case .transportStreamWithoutHEVC: self == .anyMPEGTS
            case .otherCarriage, .inconclusive: false
            }
        }
    }
    private static let maximumBufferedBytes = 16 * 1024 * 1024, maximumPlaylistBytes = 2 * 1024 * 1024
    private static let maxConcurrentSegmentFetches = 4, maximumInFlightBytes = 24 * 1024 * 1024
    static let maximumRefreshFailures = 5, maxSegmentAttempts = 3, refusalStatuses: Set<Int> = [429, 503, 509]
    private let diagnosticContext: SourceNetworkDiagnostics.Context?, playlistURL: URL, httpHeaders: [String: String]
    let session: URLSession
    private let ownsSession: Bool, transport: PersistentHTTP1Transport?
    private let fifo = ByteFIFO(capacity: maximumBufferedBytes), condition = NSCondition()
    private let keyCache = OSAllocatedUnfairLock(initialState: [String: Data]())
    private var primedSegment: PrimedSegment?, resolved: ResolvedMedia?, generation: UInt64 = 0
    private var started = false, failed = false, closed = false
    private var producer: Task<Void, Never>?, producerStartIndex: Int?, refresher: Task<Void, Never>?
    private var refreshFailures = 0
    var refreshDelayOverride: Double?
    var consecutiveRefreshFailures: Int { condition.withLock { refreshFailures } }
    var parkedReadsForTesting: Int { fifo.parkedReaderCount }
    var mediaDuration: Double { condition.withLock { resolved?.duration ?? 0 } }
    var sourceIsGrowing: Bool { condition.withLock { resolved?.isGrowing ?? false } }
    var segmentStartTimesSeconds: [Double] { condition.withLock { resolved?.starts ?? [] } }
    var budgetOriginURL: URL { playlistURL }
    init(
        playlistURL: URL, httpHeaders: [String: String], session: URLSession? = nil,
        persistentHTTP1: Bool = false, diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context
    ) {
        self.diagnosticContext = diagnosticContext; self.playlistURL = playlistURL; self.httpHeaders = httpHeaders
        self.transport = persistentHTTP1 ? PersistentHTTP1Transport(label: "vod") : nil
        if let session { self.session = session; self.ownsSession = false } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = .greatestFiniteMagnitude
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData; config.urlCache = nil
            self.session = URLSession(configuration: EngineNetwork.configure(config), delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
            self.ownsSession = true
        }
    }
    deinit { if ownsSession { session.invalidateAndCancel() } }
    static func makeIfHEVCMPEGTS(
        playlistURL: URL, httpHeaders: [String: String], session: URLSession? = nil,
        persistentHTTP1: Bool = false, diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context
    ) async throws -> HLSVODIngestReader? {
        try await makeIfMPEGTS(playlistURL: playlistURL, httpHeaders: httpHeaders, session: session,
                               persistentHTTP1: persistentHTTP1, accepting: .hevcInMPEGTS, diagnosticContext: diagnosticContext)
    }
    static func makeIfMPEGTS(
        playlistURL: URL, httpHeaders: [String: String], session: URLSession? = nil,
        persistentHTTP1: Bool = false, accepting acceptance: Acceptance,
        diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context
    ) async throws -> HLSVODIngestReader? {
        let reader = HLSVODIngestReader(playlistURL: playlistURL, httpHeaders: httpHeaders, session: session,
                                        persistentHTTP1: persistentHTTP1, diagnosticContext: diagnosticContext)
        var accepted = false; defer { if !accepted { reader.close() } }
        do {
            let media = try await reader.resolveMedia(allowsGrowth: acceptance == .anyMPEGTS)
            guard let first = media.segments.first, first.crypt == nil,
                  let segmentURL = HLSPlaylistParser.resolve(uri: first.uri, against: media.url),
                  try await reader.probeCarriage(segmentURL, duration: first.duration, byteRange: first.byteRange, acceptance: acceptance) else { return nil }
            reader.condition.withLock { reader.resolved = media }
            accepted = true; return reader
        } catch is CancellationError { throw CancellationError() } catch {
            if Task.isCancelled { throw CancellationError() }
            EngineLog.emitLazy("[HLSVODIngest] carriage probe inconclusive: \(EngineLog.summary(of: error))", category: .engine)
            return nil
        }
    }

    // MARK: - TimeSeekableIOReader
    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        startIfNeeded()
        return Int32(fifo.read(into: buffer, maxLength: Int(size)))
    }
    func seek(offset: Int64, whence: Int32) -> Int64 {
        let pos = fifo.totalBytesRead
        if (whence == SEEK_SET && offset == pos) || (whence == SEEK_CUR && offset == 0) { return pos }
        return -1
    }
    func seek(to seconds: Double) -> Bool {
        guard seconds.isFinite, seconds >= 0 else { return false }
        startIfNeeded()
        condition.lock()
        while resolved == nil, !failed, !closed { condition.wait() }
        fifo.clearRepositionWake()
        guard let resolved, !failed, !closed else { condition.unlock(); return false }
        let startIndex = Self.restartSegmentIndex(forElapsed: seconds, starts: resolved.starts)
        if startIndex == producerStartIndex, fifo.totalBytesRead == 0, !fifo.isFinished { condition.unlock(); return true }
        let previous = producer, currentGeneration = fifo.resetForSeek()
        generation = currentGeneration; failed = false; producerStartIndex = startIndex
        producer = BlockingWork.detached(priority: .userInitiated) { [self] in
            await produce(resolved: resolved, startIndex: startIndex, generation: currentGeneration)
        }
        condition.broadcast(); condition.unlock(); previous?.cancel()
        EngineLog.emitLazy("[HLSVODIngest] seek elapsed=\(String(format: "%.2f", seconds))s segment=\(startIndex) segmentStart=\(String(format: "%.2f", resolved.starts[startIndex]))s", category: .engine)
        return true
    }
    func cancel() {
        let task: Task<Void, Never>? = condition.withLock { failed = true; let t = producer; producer = nil; fifo.fail(); condition.broadcast(); return t }
        task?.cancel()
    }
    func close() {
        let (task, refreshTask, primed): (Task<Void, Never>?, Task<Void, Never>?, PrimedSegment?) = condition.withLock {
            guard !closed else { return (nil, nil, nil) }
            closed = true; let t = producer; producer = nil; let r = refresher; refresher = nil; let p = primedSegment; primedSegment = nil
            fifo.cancel(); condition.broadcast(); return (t, r, p)
        }
        task?.cancel(); refreshTask?.cancel(); primed?.body.abandon(); transport?.close()
        if ownsSession { session.getAllTasks { $0.forEach { $0.cancel() } } }
    }
    func makeIndependentReader() -> IOReader? { nil }
    func wakeForReposition() { fifo.wakeParkedReaderOnce() }

    // MARK: - Static Policy Helpers
    static func refreshDelay(targetDuration: Double, addedSegments: Bool) -> Double {
        let raw = addedSegments ? targetDuration : targetDuration / 2
        return raw.isFinite ? min(6, max(1, raw)) : 6
    }
    static func extends(previousSequence: Int, previousSegments: [HLSMediaSegment], with next: HLSMediaPlaylist) -> Bool {
        guard next.mediaSequence == previousSequence, next.segments.count >= previousSegments.count else { return false }
        func path(_ uri: String) -> Substring { uri.prefix { $0 != "?" && $0 != "#" } }
        return zip(previousSegments, next.segments).allSatisfy { path($0.uri) == path($1.uri) && $0.duration == $1.duration && $0.byteRange == $1.byteRange }
    }
    static func restartSegmentIndex(forElapsed elapsed: Double, starts: [Double]) -> Int {
        guard !starts.isEmpty else { return 0 }
        var shortest = Double.greatestFiniteMagnitude
        for i in 1..<max(1, starts.count) where starts[i] > starts[i - 1] { shortest = min(shortest, starts[i] - starts[i - 1]) }
        let tolerance = shortest.isFinite ? min(0.5, shortest / 2) : 0
        return max(0, (starts.lastIndex(where: { $0 <= elapsed + tolerance }) ?? 0) - 1)
    }
    static func prefetchWindow(forSegmentBytes bytes: Int) -> Int {
        bytes > 0 ? max(1, min(maxConcurrentSegmentFetches, maximumInFlightBytes / bytes)) : maxConcurrentSegmentFetches
    }
    static func isTransientSegmentFailure(_ error: Error) -> Bool {
        if error is CancellationError || error is BoundedFetch.Exceeded { return false }
        if let ingest = error as? HLSIngestError {
            guard case .playlistUnreachable(let s) = ingest, !refusalStatuses.contains(s) else { return false }
            return s == -1 || s == 408 || s >= 500
        }
        if let url = error as? URLError { return url.code != .cancelled }
        if let conn = error as? PersistentHTTP1Connection.ConnectionError {
            switch conn { case .tooManyRedirects, .unsupportedURL: return false; case .malformed, .staleKeepAlive, .headDeadlineExceeded, .stalled: return true }
        }
        return false
    }
    static func retryingSegment<T>(attempts: Int = maxSegmentAttempts, delay: (Int) -> TimeInterval = { 0.5 * Double($0) }, _ operation: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do { return try await operation() } catch {
                guard attempt < attempts, isTransientSegmentFailure(error) else { throw error }
                EngineLog.emitLazy("[HLSVODIngest] segment request failed (\(EngineLog.summary(of: error))), attempt \(attempt)/\(attempts); retrying", category: .engine)
                let pause = delay(attempt); if pause > 0 { try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
                try Task.checkCancellation(); attempt += 1
            }
        }
    }
    static func segmentTimeline(_ segments: [HLSMediaSegment]) throws -> (starts: [Double], duration: Double) {
        var starts: [Double] = []; starts.reserveCapacity(segments.count); var duration = 0.0
        for s in segments {
            guard s.duration.isFinite, s.duration > 0 else { throw HLSIngestError.playlistInvalid(reason: "segment duration must be positive") }
            starts.append(duration); duration += s.duration
        }
        guard duration <= MediaDurationCeiling.seconds else {
            throw HLSIngestError.playlistInvalid(reason: "program duration exceeds \(MediaDurationCeiling.seconds)s")
        }
        return (starts, duration)
    }
    func makeRequest(_ url: URL, byteRange: HLSByteRange? = nil) -> URLRequest {
        HLSIngestCore.makeRequest(url, headers: scopedHeaders(url, byteRange: byteRange), diagnosticContext: diagnosticContext)
    }

    // MARK: - Producer & Growing EVENT Refresher
    private func startIfNeeded() {
        condition.withLock {
            guard !started, !closed, !failed else { return }
            started = true
            if resolved?.isGrowing == true, refresher == nil {
                refresher = BlockingWork.detached(priority: .utility) { [self] in await refreshUntilComplete() }
            }
            let currentGeneration = fifo.resetForSeek(); generation = currentGeneration; let preResolved = resolved; producerStartIndex = 0
            producer = BlockingWork.detached(priority: .userInitiated) { [self] in
                do {
                    let media: ResolvedMedia
                    if let preResolved { media = preResolved } else { media = try await resolveMedia(allowsGrowth: false) }
                    guard condition.withLock({ guard generation == currentGeneration, !closed else { return false }; resolved = media; condition.broadcast(); return true }) else { return }
                    EngineLog.emitLazy("[HLSVODIngest] resolved \(media.isGrowing ? "growing EVENT playlist" : "finite MPEG-TS VOD") segments=\(media.segments.count) duration=\(String(format: "%.2f", media.duration))s", category: .engine)
                    await produce(resolved: media, startIndex: 0, generation: currentGeneration)
                } catch is CancellationError {} catch { fail(error, generation: currentGeneration) }
            }
        }
    }
    private func produce(resolved: ResolvedMedia, startIndex: Int, generation: UInt64) async {
        do {
            var media = resolved, next = startIndex
            while true {
                if next < media.segments.count {
                    try await ingestSegmentBatch(Array(media.segments[next...]), mediaURL: media.url, generation: generation)
                    next = media.segments.count
                }
                guard let current = waitForSegments(after: next, generation: generation) else { return }
                if current.segments.count <= next { break }
                media = current
            }
            condition.withLock { if self.generation == generation, !closed { producer = nil; fifo.finish(generation: generation); condition.broadcast() } }
        } catch is CancellationError {} catch { fail(error, generation: generation) }
    }
    private func waitForSegments(after count: Int, generation: UInt64) -> ResolvedMedia? {
        condition.lock(); defer { condition.unlock() }
        while true {
            guard self.generation == generation, !closed, !failed, let current = resolved else { return nil }
            if current.segments.count > count || !current.isGrowing { return current }
            condition.wait()
        }
    }
    private func refreshUntilComplete() async {
        var added = true, misses = 0
        while !Task.isCancelled {
            let (known, override) = condition.withLock { (resolved, refreshDelayOverride) }
            guard let known, known.isGrowing else { return }
            let step = Self.refreshDelay(targetDuration: known.targetDuration, addedSegments: added || misses > 0)
            let delay = override ?? (misses > 0 ? step * Double(misses) : step)
            do { try await Task.sleep(nanoseconds: UInt64(max(0.01, delay) * 1_000_000_000)) } catch { return }
            let next: HLSMediaPlaylist, nextURL: URL
            do {
                let (playlist, url) = try await fetchPlaylist(known.refreshURL)
                guard case .media(let media) = playlist else { throw HLSIngestError.playlistInvalid(reason: "expected media playlist on refresh") }
                (next, nextURL) = (media, url)
            } catch {
                if Task.isCancelled { return }
                misses += 1; condition.withLock { refreshFailures = misses }
                if misses >= Self.maximumRefreshFailures { freezeRecording(because: EngineLog.summary(of: error)); return }
                EngineLog.emitLazy("[HLSVODIngest] EVENT refresh miss \(misses)/\(Self.maximumRefreshFailures): \(EngineLog.summary(of: error))", category: .engine)
                continue
            }
            misses = 0
            guard Self.extends(previousSequence: known.mediaSequence, previousSegments: known.segments, with: next),
                  !next.hasMap, !next.hasUnsupportedEncryption else {
                freezeRecording(because: "EVENT playlist did not extend the previous read"); return
            }
            added = next.segments.count > known.segments.count
            guard added || next.hasEndList else { condition.withLock { refreshFailures = 0 }; continue }
            let grown: ResolvedMedia
            do {
                let t = try Self.segmentTimeline(next.segments)
                grown = ResolvedMedia(url: nextURL, refreshURL: known.refreshURL, segments: next.segments, starts: t.starts,
                                      duration: t.duration, mediaSequence: next.mediaSequence, targetDuration: next.targetDuration, isGrowing: !next.hasEndList)
            } catch { freezeRecording(because: EngineLog.summary(of: error)); return }
            guard condition.withLock({ guard !closed else { return false }; resolved = grown; refreshFailures = 0; condition.broadcast(); return true }) else { return }
            let dur = String(format: "%.2f", grown.duration)
            if !grown.isGrowing { EngineLog.emitLazy("[HLSVODIngest] EVENT playlist complete segments=\(grown.segments.count) duration=\(dur)s", category: .engine); return }
            if added { EngineLog.emitLazy("[HLSVODIngest] EVENT grew segments=\(grown.segments.count) duration=\(dur)s", category: .engine) }
        }
    }
    private func freezeRecording(because reason: String) {
        let frozen = condition.withLock { () -> Bool in
            guard !closed, let c = resolved, c.isGrowing else { return false }
            resolved = ResolvedMedia(url: c.url, refreshURL: c.refreshURL, segments: c.segments, starts: c.starts,
                                     duration: c.duration, mediaSequence: c.mediaSequence, targetDuration: c.targetDuration, isGrowing: false)
            condition.broadcast(); return true
        }
        if frozen { EngineLog.emitLazy("[HLSVODIngest] EVENT growth ended, playing what is listed: \(reason)", category: .engine) }
    }

    // MARK: - Segment Ingest
    private func ingestSegmentBatch(_ segments: [HLSMediaSegment], mediaURL: URL, generation: UInt64) async throws {
        let resolvedSegments: [(HLSMediaSegment, URL)] = try segments.map { s in
            guard let url = HLSPlaylistParser.resolve(uri: s.uri, against: mediaURL) else { throw HLSIngestError.playlistInvalid(reason: "unresolvable segment URI") }
            return (s, url)
        }
        if transport != nil { try await ingestSequentially(resolvedSegments, mediaURL: mediaURL, generation: generation); return }
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var nextToSpawn = 0, nextToCommit = 0, ready: [Int: Data] = [:], window = Self.maxConcurrentSegmentFetches
            func spawn(_ index: Int) {
                let item = resolvedSegments[index]
                group.addTask {
                    let bytes = try await Self.retryingSegment { try await self.fetch(item.1, limit: BoundedFetch.segmentLimit(forDuration: item.0.duration), byteRange: item.0.byteRange) }
                    guard let crypt = item.0.crypt else { return (index, bytes) }
                    return (index, try await self.decrypt(bytes, crypt: crypt, baseURL: mediaURL))
                }
            }
            while nextToSpawn < resolvedSegments.count, nextToSpawn < window { spawn(nextToSpawn); nextToSpawn += 1 }
            while nextToCommit < resolvedSegments.count {
                try Task.checkCancellation(); guard let (index, bytes) = try await group.next() else { break }
                ready[index] = bytes
                while let head = ready.removeValue(forKey: nextToCommit) {
                    if nextToCommit == 0 {
                        guard LiveSegmentFormat.classify(head) == .mpegts else { throw HLSIngestError.unsupportedSegmentFormat }
                        window = Self.prefetchWindow(forSegmentBytes: head.count)
                    }
                    nextToCommit += 1
                    guard fifo.write(head, generation: generation) else { group.cancelAll(); return }
                    while nextToSpawn < resolvedSegments.count, nextToSpawn < nextToCommit + window { spawn(nextToSpawn); nextToSpawn += 1 }
                }
            }
        }
    }
    private func ingestSequentially(_ segments: [(HLSMediaSegment, URL)], mediaURL: URL, generation: UInt64) async throws {
        var primed = condition.withLock { () -> PrimedSegment? in defer { primedSegment = nil }; return primedSegment }
        if let r = primed, segments.first?.1 != r.url || segments.first?.0.crypt != nil || segments.first?.0.byteRange != nil { r.body.abandon(); primed = nil }
        defer { primed?.body.abandon() }
        for (offset, (segment, url)) in segments.enumerated() {
            try Task.checkCancellation(); guard fifo.waitForRoom(generation: generation) else { return }
            if segment.crypt != nil || segment.byteRange != nil {
                var bytes = try await Self.retryingSegment { try await self.fetch(url, limit: BoundedFetch.segmentLimit(forDuration: segment.duration), byteRange: segment.byteRange) }
                if let crypt = segment.crypt { bytes = try await decrypt(bytes, crypt: crypt, baseURL: mediaURL) }
                if offset == 0, LiveSegmentFormat.classify(bytes) != .mpegts { throw HLSIngestError.unsupportedSegmentFormat }
                guard fifo.write(bytes, generation: generation) else { return }
                continue
            }
            let head: Data, body: PersistentHTTP1Transport.Body
            if offset == 0, let r = primed, r.url == url { (head, body) = (r.head, r.body); primed = nil } else {
                primed?.body.abandon(); primed = nil
                body = try await Self.retryingSegment { try await self.openSegment(url, limit: BoundedFetch.segmentLimit(forDuration: segment.duration)) }
                head = Data()
            }
            guard try await stream(head: head, body: body, checkCarriage: offset == 0, generation: generation) else { return }
        }
    }
    private func stream(head: Data, body: PersistentHTTP1Transport.Body, checkCarriage: Bool, generation: UInt64) async throws -> Bool {
        var pending = head, checked = !checkCarriage, total = head.count
        do {
            while true {
                let chunk = try await body.next()
                if let chunk { if pending.isEmpty { pending = chunk } else { pending.append(chunk) }; total += chunk.count }
                if !checked, chunk == nil || !pending.isEmpty {
                    guard LiveSegmentFormat.classify(pending) == .mpegts else { body.abandon(); throw HLSIngestError.unsupportedSegmentFormat }
                    checked = true
                }
                if chunk == nil { break }
                guard !pending.isEmpty else { continue }
                switch fifo.tryWrite(pending, generation: generation) {
                case .taken: pending = Data()
                case .full: continue
                case .superseded: body.abandon(); return false
                }
            }
        } catch is BoundedFetch.Exceeded { throw HLSIngestError.playlistInvalid(reason: "segment body over its limit") }
        guard total > 0 else { throw HLSIngestError.playlistUnreachable(status: body.response.statusCode) }
        return pending.isEmpty || fifo.write(pending, generation: generation)
    }

    // MARK: - HTTP & Resolution Helpers
    private func openSegment(_ url: URL, limit: Int, byteRange: HLSByteRange? = nil) async throws -> PersistentHTTP1Transport.Body {
        guard let transport else { throw CancellationError() }
        let body: PersistentHTTP1Transport.Body
        do { body = try await transport.open(url, headers: scopedHeaders(url, byteRange: byteRange), limit: limit, diagnosticContext: diagnosticContext, role: .hlsSegment) }
        catch is BoundedFetch.Exceeded { throw HLSIngestError.playlistInvalid(reason: "body exceeds \(limit) bytes") }
        guard (200..<300).contains(body.response.statusCode) else {
            noteRefusalIfMetered(body.response, requested: url); throw HLSIngestError.playlistUnreachable(status: body.response.statusCode)
        }
        return body
    }
    private func noteRefusalIfMetered(_ response: URLResponse, requested url: URL) {
        guard let http = response as? HTTPURLResponse, Self.refusalStatuses.contains(http.statusCode) else { return }
        let refusing = http.url ?? url
        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0 > 0 ? min($0, 15) : nil }
        OriginRequestBudget.shared.noteRefusal(for: refusing, status: http.statusCode, retryAfter: retryAfter)
        if OriginRequestBudget.originKey(for: refusing) != OriginRequestBudget.originKey(for: playlistURL) {
            OriginRequestBudget.shared.noteRefusalWitnessed(for: playlistURL)
        }
    }
    private func fail(_ error: Error, generation: UInt64) {
        let log = condition.withLock { () -> Bool in
            guard self.generation == generation, !closed else { return false }
            failed = true; producer = nil; fifo.fail(generation: generation); condition.broadcast(); return true
        }
        if log { EngineLog.emitLazy("[HLSVODIngest] terminal: \(EngineLog.summary(of: error))", category: .engine) }
    }
    private func resolveMedia(allowsGrowth: Bool) async throws -> ResolvedMedia {
        let (root, rootURL) = try await fetchPlaylist(playlistURL)
        let media: HLSMediaPlaylist, mediaURL: URL, refreshURL: URL
        switch root {
        case .media(let v): (media, mediaURL, refreshURL) = (v, rootURL, playlistURL)
        case .master(let master):
            guard let best = master.variants.max(by: { $0.bandwidth < $1.bandwidth }), best.audioGroupID == nil,
                  let url = HLSPlaylistParser.resolve(uri: best.uri, against: rootURL) else { throw HLSIngestError.demuxedAudioNotSupported }
            let (selected, selectedURL) = try await fetchPlaylist(url)
            guard case .media(let v) = selected else { throw HLSIngestError.playlistInvalid(reason: "selected variant is not a media playlist") }
            (media, mediaURL, refreshURL) = (v, selectedURL, url)
        }
        guard media.hasEndList || (allowsGrowth && media.playlistType == .event) else { throw HLSIngestError.playlistInvalid(reason: "finite VOD requires EXT-X-ENDLIST") }
        guard !media.hasMap else { throw HLSIngestError.unsupportedSegmentFormat }
        guard !media.hasUnsupportedEncryption else { throw HLSIngestError.encryptedNotSupported }
        let t = try Self.segmentTimeline(media.segments)
        return ResolvedMedia(url: mediaURL, refreshURL: refreshURL, segments: media.segments, starts: t.starts,
                             duration: t.duration, mediaSequence: media.mediaSequence, targetDuration: media.targetDuration, isGrowing: !media.hasEndList)
    }
    private func scopedHeaders(_ url: URL, byteRange: HLSByteRange? = nil) -> [String: String] {
        var h = RedirectHeaderPolicy.scoped(httpHeaders, grantedFor: playlistURL, sentTo: url)
        if let byteRange { h["Range"] = byteRange.requestHeaderValue }
        return h
    }
    private func rawFetch(_ url: URL, limit: Int, role: SourceNetworkDiagnostics.Role, byteRange: HLSByteRange? = nil,
                          exceededReason: (Int) -> String) async throws -> (Data, URLResponse) {
        do {
            if let transport {
                let a = try await transport.get(url, headers: scopedHeaders(url, byteRange: byteRange), limit: limit, diagnosticContext: diagnosticContext, role: role)
                return (a.body, a.response)
            }
            return try await BoundedFetch.data(for: makeRequest(url, byteRange: byteRange), session: session, limit: limit, role: role)
        } catch let error as BoundedFetch.Exceeded {
            throw HLSIngestError.playlistInvalid(reason: exceededReason(error.limit))
        }
    }
    private func fetchPlaylist(_ url: URL) async throws -> (HLSPlaylist, URL) {
        let (data, response) = try await rawFetch(url, limit: Self.maximumPlaylistBytes, role: .hlsPlaylist) { "playlist exceeds \($0) bytes" }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else { noteRefusalIfMetered(response, requested: url); throw HLSIngestError.playlistUnreachable(status: status) }
        return try HLSIngestCore.parsePlaylistResponse(data: data, response: response, fallbackURL: url, nonUTF8Reason: "playlist is not bounded UTF-8")
    }
    private func fetch(_ url: URL, limit: Int, role: SourceNetworkDiagnostics.Role = .hlsSegment, byteRange: HLSByteRange? = nil) async throws -> Data {
        let (data, response) = try await rawFetch(url, limit: limit, role: role, byteRange: byteRange) { "body exceeds \($0) bytes" }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status), !data.isEmpty else { noteRefusalIfMetered(response, requested: url); throw HLSIngestError.playlistUnreachable(status: status) }
        guard let byteRange else { return data }
        return try byteRange.segmentBytes(from: data, status: status, contentRange: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"))
    }
    private func probeCarriage(_ url: URL, duration: Double, byteRange: HLSByteRange? = nil, acceptance: Acceptance) async throws -> Bool {
        if transport != nil {
            let body = try await openSegment(url, limit: BoundedFetch.segmentLimit(forDuration: duration), byteRange: byteRange)
            var head = Data(), verdict = MPEGTransportStreamCodecProbe.Verdict.inconclusive
            do {
                while head.count < HLSCarriageProbe.maximumSegmentHeadBytes, let chunk = try await body.next() {
                    head.append(chunk); verdict = MPEGTransportStreamCodecProbe.classify(head.prefix(HLSCarriageProbe.maximumSegmentHeadBytes))
                    if verdict != .inconclusive { break }
                }
            } catch { body.abandon(); throw error }
            guard !head.isEmpty else { throw HLSIngestError.unsupportedSegmentFormat }
            let accepted = acceptance.accepts(verdict)
            if accepted, byteRange == nil {
                let displaced = condition.withLock { () -> PrimedSegment? in defer { primedSegment = PrimedSegment(url: url, head: head, body: body) }; return primedSegment }
                displaced?.body.abandon()
            } else { body.abandon() }
            return accepted
        }
        return acceptance.accepts(try await HLSCarriageProbe.classifySegmentHead(
            url: url, httpHeaders: RedirectHeaderPolicy.scoped(httpHeaders, grantedFor: playlistURL, sentTo: url),
            session: session, diagnosticContext: diagnosticContext))
    }
    private func decrypt(_ ciphertext: Data, crypt: HLSSegmentCrypt, baseURL: URL) async throws -> Data {
        guard let keyURL = HLSPlaylistParser.resolve(uri: crypt.keyURI, against: baseURL) else {
            throw HLSIngestError.segmentDecryptFailed(reason: "unresolvable key URI")
        }
        let key: Data
        if let cached = keyCache.withLock({ $0[keyURL.absoluteString] }) { key = cached } else {
            let fetched = try await fetch(keyURL, limit: BoundedFetch.keyLimit, role: .hlsKey)
            guard fetched.count == kCCKeySizeAES128 else { throw HLSIngestError.segmentDecryptFailed(reason: "key length is not 16 bytes") }
            keyCache.withLock { $0[keyURL.absoluteString] = fetched }; key = fetched
        }
        guard let plaintext = HLSSegmentDecryptor.decryptAES128CBC(ciphertext, key: key, iv: crypt.iv) else {
            throw HLSIngestError.segmentDecryptFailed(reason: "AES-128-CBC failed")
        }
        return plaintext
    }
}

private extension NSCondition {
    func withLock<T>(_ body: () -> T) -> T { lock(); defer { unlock() }; return body() }
}
