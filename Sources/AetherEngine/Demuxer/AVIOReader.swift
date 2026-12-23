import AetherLibavformat
import AetherLibavutil
import Foundation
import os

/// Dedupes `ReaderNetworkPhase` emissions per listener sink (#85, #410, #433).
struct NetworkPhaseGate {
    private var last: ReaderNetworkPhase?
    mutating func shouldEmit(_ next: ReaderNetworkPhase) -> Bool {
        guard next != last else { return false }
        last = next; return true
    }
    mutating func forgetForNewListener() { last = nil }
}

/// Custom AVIO context feeding FFmpeg via URLSession in three modes:
/// - **Persistent** (known size + prefetch=true, or live): sliding window over `Range: bytes=<pos>-`
///   with end-at-high-water / refill-at-low-water backpressure (#25, #220, #310) or pull-driven
///   `HeldSourceConnection` (#377).
/// - **Seekable chunked** (known size + prefetch=false): discrete Range chunks for stills/probes.
/// - **Streaming** (size=-1 or `sequentialOnly`): single sequential GET, no reconnect.
final class AVIOReader: AVIOProvider, @unchecked Sendable {
    let url: URL
    private let openedHeaders: [String: String]
    private let requestHeaderStore: RequestHeaderStore?
    private let liveReopenURL: (@Sendable (URL) -> URL?)?
    private var extraHeaders: [String: String] { requestHeaderStore?.current ?? openedHeaders }
    static let boundedConnectionsPerHost = 2
    /// Above any plausible reader count; actual concurrency is governed by `OriginRequestBudget` (#450).
    static let longLivedConnectionsPerHost = 64
    struct HopTiming {
        let host: String, port: Int, status: Int?, ttfbMs: Double, totalMs: Double
    }
    static func slowFirstByteLine(taskSeconds: TimeInterval, hops: [HopTiming]) -> String? {
        guard hops.reduce(0, { $0 + $1.ttfbMs }) > 1_000 else { return nil }
        let taskMs = Int((taskSeconds * 1_000).rounded())
        let summary = hops.map { hop in
            var f = ["\(hop.host):\(hop.port)"]
            if let s = hop.status { f.append("status=\(s)") }
            f += ["ttfb=\(Int(hop.ttfbMs.rounded()))ms", "total=\(Int(hop.totalMs.rounded()))ms"]
            return f.joined(separator: " ")
        }.joined(separator: " -> ")
        return "[AVIOReader] slow first byte: task=\(taskMs)ms over \(hops.count) hops: \(summary)"
    }
    static func hopTiming(_ tx: URLSessionTaskTransactionMetrics) -> HopTiming? {
        guard let url = tx.request.url, let host = url.host,
              let start = tx.fetchStartDate, let rStart = tx.responseStartDate, let rEnd = tx.responseEndDate else { return nil }
        let port: Int
        if let p = url.port { port = p }
        else if url.scheme?.lowercased() == "https" { port = 443 }
        else if url.scheme?.lowercased() == "http" { port = 80 }
        else { return nil }
        return HopTiming(host: host, port: port, status: (tx.response as? HTTPURLResponse)?.statusCode,
                         ttfbMs: rStart.timeIntervalSince(start) * 1_000, totalMs: rEnd.timeIntervalSince(start) * 1_000)
    }
    /// Short-lived pools get a 60s resource timeout; long-lived streams rely on `connStallTimeout`.
    /// `urlCache = nil` avoids URLCache invalidation races; follows `EngineNetwork` (#1196).
    static func makeSessionConfig(longLived: Bool = false) -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        if !longLived { c.timeoutIntervalForResource = 60 }
        c.httpMaximumConnectionsPerHost = longLived ? longLivedConnectionsPerHost : boundedConnectionsPerHost
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.urlCache = nil
        return EngineNetwork.configure(c)
    }
    @inline(__always)
    static func elapsedSec(since t: DispatchTime, now: DispatchTime = .now()) -> Double {
        Double(now.uptimeNanoseconds &- t.uptimeNanoseconds) / 1_000_000_000
    }
    @inline(__always)
    static func elapsedMs(since t: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- t.uptimeNanoseconds) / 1_000_000
    }
    @inline(__always)
    static func copySlice(from data: Data, offset: Int, into dst: UnsafeMutablePointer<UInt8>, maxLen: Int) -> Int {
        guard offset >= 0, offset < data.count, maxLen > 0 else { return 0 }
        let n = min(maxLen, data.count - offset)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                dst.update(from: base.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: n)
            }
        }
        return n
    }
    var position: Int64 = 0
    private var fileSize: Int64 = -1
    private let networkPhaseLock = NSLock()
    private var _onNetworkPhaseChanged: (@Sendable (ReaderNetworkPhase) -> Void)?
    private var networkPhaseGate = NetworkPhaseGate()
    var onNetworkPhaseChanged: (@Sendable (ReaderNetworkPhase) -> Void)? {
        get { networkPhaseLock.withLock { _onNetworkPhaseChanged } }
        set { networkPhaseLock.withLock { _onNetworkPhaseChanged = newValue; networkPhaseGate.forgetForNewListener() } }
    }
    private let playIntentLock = NSLock()
    private var _playIntentProvider: (@Sendable () -> Bool)?
    var playIntentProvider: (@Sendable () -> Bool)? {
        get { playIntentLock.withLock { _playIntentProvider } }
        set { playIntentLock.withLock { _playIntentProvider = newValue } }
    }
    private func emitNetworkPhase(_ phase: ReaderNetworkPhase) {
        let sink: (@Sendable (ReaderNetworkPhase) -> Void)? = networkPhaseLock.withLock {
            networkPhaseGate.shouldEmit(phase) ? _onNetworkPhaseChanged : nil
        }
        sink?(phase)
    }
    // Redirect pin (#12, #377, #380, #392) & delivery clock.
    private let resolvedURLLock = NSLock()
    private var _resolvedURL: URL?, _droppedResolvedURL: URL?
    private func connectionURL(generation: Int) -> URL {
        guard isLive, generation > 1, let fresh = liveReopenURL?(url) else { return requestURL() }
        EngineLog.emitLazy("[AVIOReader] \(label) AE#1100 live reconnect gen=\(generation) on the URL the host handed over", category: .demux)
        return fresh
    }
    private func requestURL() -> URL { resolvedURLLock.withLock { _resolvedURL ?? url } }
    private func cachedResolvedURL() -> URL? { resolvedURLLock.withLock { _resolvedURL } }
    private let deliveryClockLock = NSLock()
    private var _lastNetworkDeliveryAt = Date()
    private func noteNetworkDelivery() { deliveryClockLock.withLock { _lastNetworkDeliveryAt = Date() } }
    private func secondsSinceNetworkDelivery() -> TimeInterval {
        max(0, Date().timeIntervalSince(deliveryClockLock.withLock { _lastNetworkDeliveryAt }))
    }
    private func recordResolvedURL(_ resolved: URL?) {
        guard let resolved else { return }
        OriginRequestBudget.shared.noteRedirect(from: url, to: resolved)
        OriginRequestBudget.shared.noteTargetHealthy(resolved)
        let changed: Bool = resolvedURLLock.withLock {
            guard resolved != url && resolved != _resolvedURL else { return false }
            _resolvedURL = resolved; return true
        }
        if changed { EngineLog.emitLazy("[AVIOReader] Cached resolved URL host=\(resolved.host ?? "?")", category: .demux) }
    }
    private func invalidateResolvedURL(reason: String = "expiry status") {
        let droppedNow: URL? = resolvedURLLock.withLock {
            guard let cur = _resolvedURL else { return nil }
            _droppedResolvedURL = cur; _resolvedURL = nil; return cur
        }
        if let droppedNow {
            EngineLog.emitLazy("[AVIOReader] Dropped resolved URL cache (\(reason))", category: .demux)
            OriginRequestBudget.shared.noteTargetDropped(droppedNow, from: url)
        }
    }
    private func reResolveNote() -> String {
        resolvedURLLock.withLock { (_resolvedURL == nil && _droppedResolvedURL != nil) ? " re-resolving through the source" : "" }
    }
    private func respondingTargetDescription(_ responded: URL?) -> String {
        let (pinned, dropped) = resolvedURLLock.withLock { (_resolvedURL, _droppedResolvedURL) }
        return Self.describeRespondingTarget(responded: responded, source: url, pinned: pinned, dropped: dropped,
                                             droppedEarlier: OriginRequestBudget.shared.droppedTargets(for: url))
    }
    static func describeRespondingTarget(
        responded: URL?, source: URL, pinned: URL?, dropped: URL?, droppedEarlier: Set<String> = []
    ) -> String {
        guard let responded, let host = responded.host, let key = OriginRequestBudget.originKey(for: responded) else { return "" }
        if key == OriginRequestBudget.originKey(for: source) { return " from the source itself (\(host)), not a redirect target" }
        if let pinned, key == OriginRequestBudget.originKey(for: pinned) { return " from the pinned target \(host)" }
        if let dropped, key == OriginRequestBudget.originKey(for: dropped) {
            return " from \(host), the target this session dropped and the source minted again"
        }
        if droppedEarlier.contains(key) {
            return " from \(host), a target an earlier window dropped and the source minted again"
                + (dropped == nil ? " (a drop this reader did not make)" : "")
        }
        return " from \(host), a target the source resolved freshly"
    }
    // Status & live-notice classifiers.
    static func isResolvedExpiryStatus(_ status: Int) -> Bool { [401, 402, 403, 404, 407, 410, 451].contains(status) }
    static func isRateLimitStatus(_ status: Int) -> Bool { status == 429 || status == 503 || status == 509 }
    static func isCredentialRefusalStatus(_ status: Int) -> Bool { status == 401 || status == 403 }
    static func isResolvedHardServerError(_ status: Int) -> Bool { status >= 500 && !isRateLimitStatus(status) }
    static let liveTextNoticeMaxBytes: Int64 = 64 * 1024
    static func isLiveTextNoticeCandidate(_ http: HTTPURLResponse) -> Bool {
        guard http.statusCode == 200 || http.statusCode == 206,
              (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().hasPrefix("text/") else { return false }
        return http.expectedContentLength > 0 && http.expectedContentLength <= liveTextNoticeMaxBytes
    }
    static func isConnectionRefusalNotice(_ body: [UInt8]) -> Bool {
        guard let first = body.first, first != 0x47 else { return false }
        return !bodyBeginsWithHLSPlaylistTag(body) && !DASHManifest.bodyBeginsWithManifest(body)
    }
    static func noticeExcerpt(_ body: [UInt8], limit: Int = 120) -> String {
        let printable = String(decoding: body.filter { (0x20...0x7E).contains($0) || $0 == 0x0A }, as: UTF8.self)
        let text = printable.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " / ")
        return text.count > limit ? text.prefix(limit).trimmingCharacters(in: CharacterSet(charactersIn: " /")) + "..." : text
    }
    private let counterLock = NSLock()
    private var _cumulativeBytesFetched: Int64 = 0
    var cumulativeBytesFetched: Int64 { counterLock.withLock { _cumulativeBytesFetched } }
    func noteOriginRefusal(status: Int, retryAfter: TimeInterval? = nil, respondedBy: URL? = nil) {
        let refusing = respondedBy ?? requestURL()
        let diff = OriginRequestBudget.originKey(for: refusing) != OriginRequestBudget.originKey(for: url)
        if isLive {
            OriginRequestBudget.shared.noteRefusalWitnessed(for: refusing)
            if diff { OriginRequestBudget.shared.noteRefusalWitnessed(for: url) }
            return
        }
        OriginRequestBudget.shared.noteRefusal(for: refusing, status: status, retryAfter: retryAfter)
        if diff { OriginRequestBudget.shared.noteRefusalWitnessed(for: url) }
    }
    private func noteRateLimitedResponse(_ response: HTTPURLResponse?) {
        guard let response, Self.isRateLimitStatus(response.statusCode) else { return }
        let retry = Self.parseRetryAfter(response)
        noteOriginRefusal(status: response.statusCode, retryAfter: retry > 0 ? retry : nil, respondedBy: response.url)
    }
    private var originRequiresSerialRequests: Bool { OriginRequestBudget.shared.requiresSerialRequests(requestURL()) }
    func addBytesFetched(_ n: Int) { counterLock.withLock { _cumulativeBytesFetched &+= Int64(n) }; noteNetworkDelivery() }
    private var isStreaming: Bool { fileSize <= 0 }
    var isSeekable: Bool { isLive || !isStreaming }
    private(set) var context: UnsafeMutablePointer<AVIOContext>?
    private var buffer: UnsafeMutablePointer<UInt8>?

    // MARK: - Mode, Constants & State
    private let chunkSize: Int, prefetchEnabled: Bool, boundedInitialFetch: Int64?
    private let rangeCapLock = NSLock()
    private var rangeCap: Int?
    private static let avioBufferSize: Int32 = 256 * 1024
    static let streamTrimThreshold = 1024 * 1024
    private static let streamHighWaterDefault = 64 * 1024 * 1024
    let streamHighWater: Int
    var streamLowWater: Int { streamHighWater / 2 }
    var streamHardCap: Int { 2 * streamHighWater }
    private let bufferLock = NSLock()
    private var currentBuffer = Data(), currentOffset: Int64 = 0
    private let prefetchQueue = DispatchQueue(label: "com.aetherengine.avio.prefetch", qos: .userInitiated)
    private static let maxRetries = 3
    // Forward-only streaming state (guarded by `streamLock`).
    private var streamBuffer = ChunkedByteWindow()
    private var streamBytesRead: Int64 = 0, streamPeakBytes = 0, streamExpectedBytes: Int64 = -1
    private var streamEnded = false, streamFailed = false, streamingTaskSuspended = false
    private var streamFailureCause: AVIOReaderError?, streamURLFailureCode: Int?
    private var streamRefusedStatus = 0, transportSecurityCode = 0
    private var streamingSession: URLSession?, streamingTask: URLSessionDataTask?
    private let streamLock = NSLock(), streamDataReady = DispatchSemaphore(value: 0)
    static let streamIdleTimeoutDefault: TimeInterval = 15
    let streamIdleTimeout: TimeInterval
    private let transportFailureLock = NSLock()
    private var recordedTransportFailure: Int?
    // Persistent sliding-window, held-connection, detour & probe constants.
    private static let winHighWaterDefault = 16 * 1024 * 1024, liveWinHighWaterDefault = 64 * 1024 * 1024
    private static let winLowWater = 8 * 1024 * 1024, winLookback = 2 * 1024 * 1024, winTrimBatch = 4 * 1024 * 1024
    static let persistentRangeBytes: Int64 = 32 * 1024 * 1024
    private static let heldPullSlack = 64 * 1024, heldMaxPullBytes = 1 * 1024 * 1024
    private static let heldPlayIntentPollSeconds: TimeInterval = 2
    static let heldPausedBudgetDefault: TimeInterval = 300
    nonisolated(unsafe) var heldPausedBudgetSeconds: TimeInterval = AVIOReader.heldPausedBudgetDefault
    static let pumpSlotWaitSeconds: TimeInterval = 10
    private static let shortFetchSlotWaitSeconds: TimeInterval = 4, seekKeepForwardLimit = 8 * 1024 * 1024
    private static let connStallTimeoutDefault: TimeInterval = 20
    static let trickleFloorBytesDefault: Int64 = 2 * 1024 * 1024
    private static let firstByteWitnessFraction = 0.25, firstByteWitnessMaxSeconds: TimeInterval = 5
    private static let minReconnectProgress: Int64 = 512 * 1024
    private static let reconnectMaxUnproductive = 12, reconnectMaxUnproductiveNeverProductive = 4
    static let headSpanMaxBytes = 4 * 1024 * 1024, tailPrefetchBytes = 64 * 1024
    static let mkvTrailingPrefetchMaxBytes: Int64 = 4 * 1024 * 1024
    private static let mkvSeekHeadInspectMinBytes = 4 * 1024, mkvSeekHeadInspectMaxBytes = 64 * 1024
    private static let detourBlockSize = 4 * 1024 * 1024, detourMaxBlocks = 8, detourCeilingBlocks = 24
    private static let detourBlockIdleSecondsDefault: TimeInterval = 30, detourReanchorBytes: Int64 = 8 * 1024 * 1024
    static let detourFetchBudgetSeconds: TimeInterval = 4, hostDetourBlockBudgetFloorSeconds: TimeInterval = 0.05
    private static let rateLimitMaxStreak = 6
    static let liveRefusalRetryInterval: TimeInterval = 1, liveRefusalMaximumRetryWait: TimeInterval = 5
    static let liveRefusalRetryBudget: TimeInterval = 60, rateLimitRepinStreak = 3
    static let pinIdleRepinSecondsDefault: TimeInterval = 60, credentialRefusalMaxStreak = 2
    static let rangeCheckBytes = 4096, openSniffBytes = 1024, discSignatureWait: TimeInterval = 2
    static let mpegtsPacketStride = 188, m2tsPacketStride = 192, m2tsSyncOffset = 4
    static let mpegtsSyncByte: UInt8 = 0x47, mpegtsMinimumSyncMarkers = 3
    static let fragmentHeaderConnections = 8
    private static let fragmentHeaderLead = 256, fragmentHeaderWholeBelow: Int64 = 64 * 1024, lazyProbeBytes = 8192
    private static let fragmentHeadersDisabled = ProcessInfo.processInfo.environment["AETHER_NO_FRAGMENT_HEADERS"] == "1"
    static let sizeProbeStaggerSeconds: TimeInterval = 0.75, maxBodyReserve = 8 * 1024 * 1024
    static func hostDetourBlockBudget(requested seconds: TimeInterval?) -> TimeInterval? {
        guard let seconds, seconds.isFinite else { return nil }
        return max(hostDetourBlockBudgetFloorSeconds, seconds)
    }
    static func detourBlockBudget(chunkRequestTimeout: TimeInterval, cap: TimeInterval, host: TimeInterval?) -> TimeInterval {
        effectiveDetourBudget(chunkRequestTimeout: chunkRequestTimeout, cap: host.map { min(cap, $0) } ?? cap)
    }
    static func effectiveDetourBudget(chunkRequestTimeout: TimeInterval, cap: TimeInterval = detourFetchBudgetSeconds) -> TimeInterval {
        min(cap, chunkRequestTimeout)
    }
    static func liveRefusalWait(retryAfter: TimeInterval) -> TimeInterval {
        min(max(liveRefusalRetryInterval, retryAfter), liveRefusalMaximumRetryWait)
    }
    // Persistent-mode mutable state (guarded by `winCond`).
    private let winCond = NSCondition()
    private var window = ChunkedByteWindow()
    private var winStart: Int64 = 0, connRequestedOffset: Int64 = 0, postEndDeliveryBytes: Int64 = 0
    private var genDeliveredBytes: Int64 = 0, forwardWaitOffset: Int64 = 0, staleGenDroppedBytes: Int64 = 0
    private var connTextNoticeLength: Int64 = 0
    private var connStatus = 0, connGeneration = 0, trickleEnds = 0, deliveryGapEnds = 0
    private var connHeaderRevision: UInt64 = 0, connRetryAfter: TimeInterval = 0, connTextNoticeRetryAfter: TimeInterval = 0
    private var connURLFailureCode: Int?, connRangeEnd: Int64?, rangeIgnoredAtOpenLength: Int64?, openAwaitedGeneration: Int?
    private var connEnded = false, connEndedByBackpressure = false, postEndOvershootLogged = false, leavesLink = false
    private var deliveryGapWatchdogParked = false, forwardWaitActive = false, rangeVerdictPending = false
    private var heldPullParkedGeneration: Int?
    private(set) var originIgnoresRange = false
    private var connEndedAtRangeEnd = false, rangeAnswersFabricated = false, liveOffsetsUnsatisfiable = false
    private var connFirstDataSeen = false, connEndedByTextNotice = false, connCompletedBySource = false
    private var lastDeliveringConnCut = false
    private var activeTransfer: (any PersistentTransfer)?
    private var lastDeliveryAt = DispatchTime.now(), connStartedAt = DispatchTime.now(), forwardWaitSince: DispatchTime?
    private var trickleSamples: [(at: DispatchTime, bytes: Int64)] = [], watchdogEndLifetimes: [Double] = []
    private var nextFaultedRefillAt = Date.distantPast, connStartLogGate = ConnStartLogGate()
    private var rangeProbe: RangeHonestyProbe?, connTextNotice: (generation: Int, body: Data)?
    // Demux-thread-only reconnect streaks & detour state.
    private var unproductiveReconnects = 0, rateLimitStreak = 0, credentialRefusalStreak = 0
    private var bytesAtLastReconnect: Int64 = 0, detourRunNextExpected: Int64 = -1, detourRunBytes: Int64 = 0
    private var credentialStreakRevision: UInt64?, rateLimitStreakStartedAt: DispatchTime?, lastDetourIdleSweepNs: UInt64 = 0
    private let detourCache = DetourBlockCache(blockSize: AVIOReader.detourBlockSize, maxBlocks: AVIOReader.detourMaxBlocks,
                                               ceilingBlocks: AVIOReader.detourCeilingBlocks)
    private let detourBlockIdleSeconds: TimeInterval, detourFetchBudget: TimeInterval, detourBlockCap: TimeInterval?
    // Cold-start spans & fragment headers (guarded by `winCond`).
    private var headSpan = Data(), headSpanCheckTail: ResidentSpan?, tailSpan: ResidentSpan?
    private var tailPrefetchTask: URLSessionDataTask?, tailPrefetchLease: OriginRequestBudget.Lease?
    private var tailPrefetchInFlight = false, mkvTrailingPrefetchChecked = false
    private var tailPrefetchStartedAt = DispatchTime.now(), tailPrefetchRangeStart: Int64?, tailPrefetchGeneration: UInt64 = 0
    private var adoptedWarmSize: Int64?, openContentType: String?
    private var openSuggestsDisc = false, openLiveMPEGTSPrefix = false
    private var headSpanServeLogged = false, headSpanPlaybackServeLogged = false, tailSpanServeLogged = false
    private var lastFirstDataMs: Double = 0, openPhaseActive = false, indexPassActive = false, playbackRepositionPending = false
    var tailPrefetchWaitBudgetForTesting: TimeInterval?
    private final class FragmentHeaders: @unchecked Sendable {
        let starts: [Int64], lengths: [Int]
        var blocks: [Data?], failed: [Bool], inFlight: [Bool]
        var next: Int, workers = 0, consecutiveFailures = 0, requests = 0, bytes = 0, served = 0
        var startedAt = DispatchTime.now(), finishedLogged = false, onDemand = false
        init(starts: [Int64], lengths: [Int], from first: Int) {
            self.starts = starts; self.lengths = lengths; next = first
            blocks = Array(repeating: nil, count: starts.count)
            failed = Array(repeating: false, count: starts.count)
            inFlight = Array(repeating: false, count: starts.count)
        }
        func index(holding offset: Int64) -> Int? {
            var lo = 0, hi = starts.count
            while lo < hi { let mid = (lo + hi) / 2; if starts[mid] <= offset { lo = mid + 1 } else { hi = mid } }
            guard lo > 0 else { return nil }
            let i = lo - 1
            return offset < starts[i] + Int64(max(lengths[i], blocks[i]?.count ?? 0)) ? i : nil
        }
    }
    private var fragmentHeaders: FragmentHeaders?
    private var fragmentHeadersOnDemand = false, fragmentHeadersPlanned = false, fragmentHeadersPublished = false
    private var fragmentHeadersMissingIndex: Range<Int64>?, fragmentHeadersIndexPrefix = Data()
    private var fragmentHeaderShareKey: String { "\(url.absoluteString)#\(fileSize)" }
    private var usePersistentReader: Bool { isLive ? prefetchEnabled : (!isStreaming && prefetchEnabled) }
    let isLive: Bool, routesDiscMediaType: Bool, prefetchesTrailingIndex: Bool, sequentialOnly: Bool
    /// Suffix asked for at open. Larger than the default only when the host names an index at the end of the file.
    let tailPrefetchLength: Int
    private let sourceIdentity: String?
    private static let sourceIndexDisabled = ProcessInfo.processInfo.environment["AETHER_NO_SOURCE_INDEX"] == "1"
    private static let preconnectDisabled = ProcessInfo.processInfo.environment["AETHER_NO_PRECONNECT"] == "1"
    private var detourEligible: Bool { !isLive && fileSize > 0 && !originRequiresSerialRequests }
    private(set) var lastUnplannedReconnectAt: Date?
    private let chunkRequestTimeout: TimeInterval, chunkMaxRetries: Int, throttleKbps: Int, backoffScale: Double
    private let pinIdleSeconds: TimeInterval, liveRefusalRetryBudgetSeconds: TimeInterval
    private let connStallTimeout: TimeInterval, trickleFloorBytes: Int64, winHighWater: Int, heldConnectionEnabled: Bool
    private var firstByteWitnessDelay: TimeInterval { min(Self.firstByteWitnessMaxSeconds, connStallTimeout * Self.firstByteWitnessFraction) }
    private let throttleLock = NSLock()
    private var throttleVClockNs: UInt64 = 0
    let label: String, diagnosticContext: SourceNetworkDiagnostics.Context?
    private let sourceOpenPolicy: SourceOpenPolicy, openDiagnosticID = String(UUID().uuidString.prefix(8))
    private let probeControl: ProbeControl?, probeRequestSession: URLSession?, persistentRequestSession: URLSession?
    private let probeDrainLock = NSLock()
    private var drainingProbeRequest = false, probeRangeGrowth: ProbeRangeGrowth?
    private let isClosedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    var isClosed: Bool { get { isClosedLock.withLock { $0 } } set { isClosedLock.withLock { $0 = newValue } } }
    private let isFullyClosedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private var isFullyClosed: Bool { get { isFullyClosedLock.withLock { $0 } } set { isFullyClosedLock.withLock { $0 = newValue } } }
    private var readDeadline = Date.distantFuture, readByteBudget = ReadByteBudget()
    private var isPastReadDeadline: Bool { Date() >= readDeadline }
    private(set) var readDeadlineFired = false
    var readByteBudgetExhausted: Bool { readByteBudget.exhausted }
    private var readDeadlinePassedOrAborted: Bool { isPastReadDeadline }
    private let peakBodyReserveLock = NSLock()
    private var peakBodyReserve = 0
    // Testing & diagnostics snapshots.
    private func windowAheadLocked() -> Int { window.count - max(0, Int(position - winStart)) }
    var unproductiveReconnectsForTesting: Int { winCond.withLock { unproductiveReconnects } }
    var rateLimitStreakForTesting: Int { winCond.withLock { rateLimitStreak } }
    var trickleEndCountForTesting: Int { winCond.withLock { trickleEnds } }
    var deliveryGapEndCountForTesting: Int { winCond.withLock { deliveryGapEnds } }
    var watchdogEndLifetimesForTesting: [Double] { winCond.withLock { watchdogEndLifetimes } }
    var hasLiveConnectionForTesting: Bool { winCond.withLock { activeTransfer != nil } }
    var isHeldPullParkedForTesting: Bool { winCond.withLock { heldPullParkedGeneration == connGeneration } }
    var lastTransportFailureCode: Int? { transportFailureLock.withLock { recordedTransportFailure } }
    var lastReadFailure: AVIOReaderError? { streamLock.withLock { streamFailureCause } }
    var detourResidentBlocksForTesting: Int { detourCache.residentCount }
    var streamPeakBufferBytesForTesting: Int { streamLock.withLock { streamPeakBytes } }
    var windowBytesForTesting: Int { winCond.withLock { window.count } }
    var peakBodyReserveForTesting: Int { peakBodyReserveLock.withLock { peakBodyReserve } }
    var isDrainingProbeRequestForTesting: Bool { probeDrainLock.withLock { drainingProbeRequest } }
    var resolvedByteSize: Int64? { winCond.withLock { fileSize > 0 ? fileSize : nil } }
    var openResponseContentType: String? { winCond.withLock { openContentType } }
    var openSuggestsDiscImage: Bool { winCond.withLock { openSuggestsDisc } }
    var openedLiveMPEGTSPrefix: Bool { winCond.withLock { openLiveMPEGTSPrefix } }
    var deliveryGapSecondsForTesting: Double {
        winCond.withLock {
            if heldConnectionEnabled, heldRoomLocked() < Self.heldPullSlack { return 0 }
            return Self.elapsedSec(since: lastDeliveryAt)
        }
    }
    /// Nobody reads for a while, and others want the link: the open request ends at its next bytes instead of
    /// filling the window. Reading on asks for the rest, as after any backpressure end. A held connection is there
    /// to ask once, so it stays open and pulls nothing.
    func leaveLink(_ leaves: Bool) { winCond.withLock { leavesLink = leaves; winCond.broadcast() } }
    /// How much more a held connection may pull.
    private func heldRoomLocked() -> Int { leavesLink ? 0 : winHighWater - windowAheadLocked() }
    var windowDiagnostics: (windowBytes: Int, aheadBytes: Int, parked: Bool) {
        winCond.withLock { (window.count, windowAheadLocked(), connEndedByBackpressure) }
    }
    #if DEBUG
    var streamChunkAddressesForTesting: [UnsafeRawPointer?] { streamLock.withLock { streamBuffer.chunkStorageAddresses() } }
    #endif
    func recordTransportFailure(_ error: Error?) {
        guard let code = SourceNetworkDiagnostics.urlErrorCode(error), code != NSURLErrorCancelled else { return }
        transportFailureLock.withLock { recordedTransportFailure = code }
    }
    func clearRecordedTransportFailure() { transportFailureLock.withLock { recordedTransportFailure = nil } }
    func detourFetchIsRateLimitedForTesting(from offset: Int64, size: Int) -> Bool {
        if case .rateLimited = detourFetchBlock(from: offset, size: size) { return true }
        return false
    }
    private func recordWatchdogEndLocked() {
        if watchdogEndLifetimes.count >= 64 { watchdogEndLifetimes.removeFirst() }
        watchdogEndLifetimes.append(Self.elapsedSec(since: connStartedAt))
    }
    private func takeTextNoticeLocked(generation: Int) -> Data? {
        guard let held = connTextNotice, held.generation == generation else { return nil }
        connTextNotice = nil; return held.body
    }
    private func teardownTransfer(_ transfer: (any PersistentTransfer)?) {
        transfer?.cancelTransfer()
        transfer?.releaseOriginTicket()
    }
    private func cancelTailPrefetchLocked() -> URLSessionDataTask? {
        let t = tailPrefetchTask
        tailPrefetchTask = nil; tailPrefetchLease = nil
        tailPrefetchInFlight = false; tailPrefetchRangeStart = nil
        tailPrefetchGeneration &+= 1
        return t
    }

    // MARK: - Init
    init(
        url: URL, extraHeaders: [String: String] = [:], label: String = "source",
        chunkSize: Int = 4 * 1024 * 1024, prefetchEnabled: Bool = true, isLive: Bool = false,
        chunkRequestTimeout: TimeInterval = 35, chunkMaxRetries: Int = 3,
        boundedInitialFetch: Int64? = nil, sequentialOnly: Bool = false,
        connStallTimeout: TimeInterval = AVIOReader.connStallTimeoutDefault,
        trickleFloorBytes: Int64? = nil, windowHighWater: Int? = nil, streamHighWater: Int? = nil,
        detourIdleSeconds: TimeInterval? = nil, detourFetchBudget: TimeInterval? = nil,
        detourBlockCap: TimeInterval? = nil, heldConnection: Bool = false,
        probeControl: ProbeControl? = nil, probeRequestSession: URLSession? = nil,
        probeRangeCeiling: Int? = nil, sourceOpenPolicy: SourceOpenPolicy = .init(),
        requestHeaderStore: RequestHeaderStore? = nil, backoffScale: Double = 1,
        pinIdleSeconds: TimeInterval = AVIOReader.pinIdleRepinSecondsDefault,
        liveRefusalRetryBudget: TimeInterval = AVIOReader.liveRefusalRetryBudget,
        streamIdleTimeout: TimeInterval = AVIOReader.streamIdleTimeoutDefault,
        persistentRequestSession: URLSession? = nil,
        diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context,
        routesDiscMediaType: Bool = false, prefetchesTrailingIndex: Bool = false, tailPrefetchBytes: Int? = nil,
        sourceIdentity: String? = nil, liveReopenURL: (@Sendable (URL) -> URL?)? = nil
    ) {
        self.diagnosticContext = diagnosticContext; self.routesDiscMediaType = routesDiscMediaType
        self.prefetchesTrailingIndex = prefetchesTrailingIndex
        self.sourceIdentity = isLive || Self.sourceIndexDisabled ? nil : sourceIdentity
        self.tailPrefetchLength = Self.clampedTailPrefetchBytes(tailPrefetchBytes); self.sourceOpenPolicy = sourceOpenPolicy
        self.persistentRequestSession = persistentRequestSession; self.probeControl = probeControl
        self.probeRequestSession = probeControl == nil ? nil : probeRequestSession
        self.probeRangeGrowth = probeControl == nil ? nil : probeRangeCeiling.map { ProbeRangeGrowth(floor: chunkSize, ceiling: $0) }
        self.url = url; self.label = label; self.openedHeaders = extraHeaders
        self.requestHeaderStore = requestHeaderStore; self.liveReopenURL = liveReopenURL
        self.chunkSize = chunkSize; self.prefetchEnabled = prefetchEnabled; self.isLive = isLive
        self.sequentialOnly = sequentialOnly; self.chunkRequestTimeout = chunkRequestTimeout
        self.chunkMaxRetries = max(1, chunkMaxRetries); self.boundedInitialFetch = boundedInitialFetch.map { max(1, $0) }
        self.throttleKbps = AetherEngine.sourceThrottleKbpsForTesting; self.backoffScale = backoffScale
        self.pinIdleSeconds = pinIdleSeconds; self.liveRefusalRetryBudgetSeconds = liveRefusalRetryBudget
        self.streamIdleTimeout = max(0.05, streamIdleTimeout); self.connStallTimeout = max(0.05, connStallTimeout)
        self.trickleFloorBytes = max(1, trickleFloorBytes ?? Int64(Double(Self.trickleFloorBytesDefault) * self.connStallTimeout / Self.connStallTimeoutDefault))
        self.winHighWater = max(1, windowHighWater ?? (isLive ? Self.liveWinHighWaterDefault : Self.winHighWaterDefault))
        self.streamHighWater = max(1, streamHighWater ?? Self.streamHighWaterDefault)
        self.detourBlockIdleSeconds = detourIdleSeconds ?? Self.detourBlockIdleSecondsDefault
        self.detourFetchBudget = detourFetchBudget ?? Self.detourFetchBudgetSeconds
        self.detourBlockCap = Self.hostDetourBlockBudget(requested: detourBlockCap)
        self.heldConnectionEnabled = heldConnection
    }
    private func applyThrottle(deliveredBytes: Int) {
        guard throttleKbps > 0, deliveredBytes > 0 else { return }
        let sleepNs: UInt64 = throttleLock.withLock {
            SourceThrottle.advance(vclockNs: &throttleVClockNs, nowNs: DispatchTime.now().uptimeNanoseconds,
                                   deliveredBytes: deliveredBytes, kbps: throttleKbps)
        }
        if sleepNs > 0 { Thread.sleep(forTimeInterval: Double(sleepNs) / 1_000_000_000) }
    }
    func headers(for target: URL?) -> [String: String] {
        RedirectHeaderPolicy.headersToReplay(extraHeaders: extraHeaders, originalURL: url, redirectURL: target ?? url)
    }
    func applyExtraHeaders(_ request: inout URLRequest) {
        for (name, value) in headers(for: request.url) { request.setValue(value, forHTTPHeaderField: name) }
    }

    // MARK: - Open
    private func failOpen(_ error: AVIOReaderError, restoreWarm: PrewarmedSource? = nil) throws -> Never {
        markClosed(); close()
        if let restoreWarm { SourcePrewarmStore.shared.store(restoreWarm, for: url) }
        throw error
    }
    private func classifyOpenPrefix(_ prefix: [UInt8], forwardOnly: Bool) throws {
        if Self.bodyBeginsWithHLSPlaylistTag(prefix) {
            if forwardOnly {
                EngineLog.emitLazy("[AVIOReader] \(label) HLS playlist body on the forward-only open (AE#733); rerouting like AE#140/#154.", category: .demux)
            } else if isLive {
                EngineLog.emitLazy("[AVIOReader] HLS playlist body on the raw live path (AE#140); stopping here. A URL source is routed onto the live ingest by load() (AE#363); a custom reader keeps the typed rejection.", category: .demux)
            } else {
                EngineLog.emitLazy("[AVIOReader] HLS playlist body on the VOD loopback path (AE#154); rerouting to the native remote-HLS bypass.", category: .demux)
            }
            try failOpen(isLive ? .hlsPlaylistOnRawLivePath : .hlsPlaylistOnVODPath)
        }
        if DASHManifest.bodyBeginsWithManifest(prefix) {
            EngineLog.emitLazy("[AVIOReader] \(label) MPEG-DASH manifest body\(forwardOnly ? " on the forward-only open" : "") (AE#859); handing it to the DASH opener.", category: .demux)
            try failOpen(.dashManifest)
        }
        if isLive, Self.allowsMPEGTSPrefixFastPath(contentType: openResponseContentType), Self.bodyBeginsWithMPEGTS(prefix) {
            winCond.withLock { openLiveMPEGTSPrefix = true }
        }
    }
    private func openForwardOnly(fallbackStatus: Int) throws {
        startStreamingDownload()
        _ = streamDataReady.wait(timeout: .now() + .seconds(15))
        try failIfStreamingRefused(fallbackStatus: fallbackStatus)
    }
    func open() throws {
        try probeControl?.check()
        guard !isClosed else { throw CancellationError() }
        guard let buf = av_malloc(Int(Self.avioBufferSize)) else { throw AVIOReaderError.allocationFailed }
        buffer = buf.assumingMemoryBound(to: UInt8.self)
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        guard let ctx = avio_alloc_context(buffer, Self.avioBufferSize, 0, opaque, readCallback, nil, seekCallback) else {
            av_free(buf); buffer = nil; throw AVIOReaderError.allocationFailed
        }
        context = ctx
        if sequentialOnly { try openForwardOnly(fallbackStatus: 0) }
        else if prefetchEnabled { try openPersistent() }
        else { try openNonPrefetch() }
        if isStreaming { try classifyOpenPrefix(firstStreamPrefix(max: Self.openSniffBytes), forwardOnly: true) }
        // #126: mark forward-only VOD non-seekable so mov demuxer does not skip to tail moov.
        if !isLive, isStreaming, let ctx = context { ctx.pointee.seekable = 0 }
    }
    private func openPersistent() throws {
        winCond.withLock { openPhaseActive = true }
        let warm = adoptPrewarmedSource()
        if warm?.tail == nil, !(warm.map { $0.head.end >= $0.contentLength } ?? false) { startTailPrefetch() }
        let gotData: Bool, openPrefix: [UInt8]
        if let warm {
            if warm.head.end < warm.contentLength { startPersistentConnection(at: warm.head.end, boundedTo: boundedInitialFetch) }
            gotData = true; openPrefix = Array(warm.head.data.prefix(Self.openSniffBytes))
        } else {
            winCond.withLock { rangeVerdictPending = !isLive }
            startPersistentConnection(at: 0, boundedTo: boundedInitialFetch)
            var opened = awaitFirstPersistentData()
            if !opened, isLive, let refusal = refusalOfLiveOpenConnection(), Self.isResolvedHardServerError(refusal) {
                EngineLog.emitLazy("[AVIOReader] \(label) live open answered status=\(refusal); asking once more", category: .demux)
                backoffBeforeReconnect(streak: 1, retryAfter: 0)
                try probeControl?.check()
                guard !isClosed else { throw CancellationError() }
                startPersistentConnection(at: 0, boundedTo: boundedInitialFetch)
                opened = awaitFirstPersistentData()
            }
            if !opened, isLive, let refusal = refusalOfLiveOpenConnection() {
                EngineLog.emitLazy("[AVIOReader] \(label) live open refused status=\(refusal); failing the open typed", category: .demux)
                try failOpen(.httpStatus(refusal))
            }
            if !opened, !isLive, let refusal = refusalOfOpenConnection() {
                EngineLog.emitLazy("[AVIOReader] \(label) ranged open refused status=\(refusal) at offset 0; asking once more before settling the source forward-only (AE#693)", category: .demux)
                try probeControl?.check()
                winCond.withLock { rangeVerdictPending = true }
                startPersistentConnection(at: 0, boundedTo: boundedInitialFetch)
                opened = awaitFirstPersistentData()
            }
            gotData = try recoverUnansweredOpenIfNeeded(gotData: opened)
            openPrefix = firstWindowPrefix(max: Self.openSniffBytes)
        }
        if gotData { try classifyOpenPrefix(openPrefix, forwardOnly: false) }
        if !isLive, routesDiscMediaType, gotData {
            let contentType = openResponseContentType
            var discPrefix: [UInt8] = []
            if DiscImageMediaType.isGeneric(contentType: contentType) {
                discPrefix = warm.map { Array($0.head.data.prefix(DiscImageMediaType.volumeSignatureEnd)) }
                    ?? awaitWindowPrefix(count: DiscImageMediaType.volumeSignatureEnd)
                try probeControl?.check()
                guard !isClosed else { throw CancellationError() }
            }
            let suggests = DiscImageMediaType.suggestsDiscImage(contentType: contentType, prefix: discPrefix)
            winCond.withLock { openSuggestsDisc = suggests }
            if suggests {
                EngineLog.emitLazy("[AVIOReader] \(label) the source declares a disc image type or carries a volume signature (AE#860); handing it to the disc adapter.", category: .demux)
                try failOpen(.discImageMediaType, restoreWarm: warm)
            }
        }
        if isLive, !gotData { try failIfStreamingRefused(fallbackStatus: 0) }
        var tookFallback = false
        if !isLive {
            let (haveSize, abandoned, pumpStatus, caughtIgnoringRange) = resolveOptimisticOpen()
            teardownTransfer(abandoned)
            var ignoredRangeLength = caughtIgnoringRange
            if let length = caughtIgnoringRange {
                tookFallback = true
                try probeControl?.check()
                if confirmRangeIsIgnored(contentLength: length) == .honoured { ignoredRangeLength = nil }
                try probeControl?.check()
            }
            if let ignoredRangeLength {
                try openForwardOnlyBecauseRangeIsIgnored(contentLength: ignoredRangeLength)
            } else if !haveSize {
                tookFallback = true
                let pumpRefusal = (!gotData && Self.isResolvedExpiryStatus(pumpStatus)) ? pumpStatus : 0
                if pumpRefusal != 0 {
                    EngineLog.emitLazy("[AVIOReader] \(label) data connection refused status=\(pumpRefusal) at offset 0; skipping the size probes, trying one unranged GET", category: .demux)
                    winCond.withLock { fileSize = -1 }
                } else {
                    EngineLog.emitLazy("[AVIOReader] Data connection resolved no size, falling back to probe", category: .demux, level: .verbose)
                    let probedSize = resolveInitialFileSize()
                    winCond.withLock { fileSize = probedSize; dropTailSpanOffSizeLocked() }
                    try probeControl?.check()
                    guard !isClosed else { throw CancellationError() }
                }
                if isStreaming {
                    try openForwardOnly(fallbackStatus: pumpRefusal)
                } else {
                    winCond.withLock { rangeVerdictPending = true }
                    startPersistentConnection(at: 0)
                    var gotPostProbe = awaitFirstPersistentData()
                    if let caught = takeRangeVerdictAfterProbe() {
                        teardownTransfer(caught.abandoned)
                        try probeControl?.check()
                        let verdict = confirmRangeIsIgnored(contentLength: caught.contentLength)
                        try probeControl?.check()
                        if verdict == .ignored {
                            try openForwardOnlyBecauseRangeIsIgnored(contentLength: caught.contentLength)
                            gotPostProbe = true
                        } else {
                            startPersistentConnection(at: 0)
                            gotPostProbe = awaitFirstPersistentData()
                        }
                    }
                    if !gotPostProbe {
                        EngineLog.emitLazy("[AVIOReader] Persistent open (post-probe): no data within the open budget, proceeding to read-loop reconnect", category: .demux)
                    }
                }
            }
        }
        if warm != nil, let refusal = refusalOfOpenConnection() {
            EngineLog.emitLazy("[AVIOReader] \(label) the warm open found the source already refused: HTTP \(refusal); failing the open typed (#551)", category: .demux)
            try failOpen(.httpStatus(refusal))
        }
        if !tookFallback && !gotData {
            EngineLog.emitLazy("[AVIOReader] Persistent open: no first byte within the opening budget, proceeding to read-loop reconnect", category: .demux)
        }
    }
    private func openNonPrefetch() throws {
        fileSize = resolveInitialFileSize()
        try probeControl?.check()
        guard !isClosed else { throw CancellationError() }
        if isStreaming { try openForwardOnly(fallbackStatus: 0); return }
        guard let data = fetchChunk(from: 0, size: chunkSize) else { return }
        currentBuffer = data; currentOffset = 0
        if DASHManifest.bodyBeginsWithManifest([UInt8](data.prefix(Self.openSniffBytes))) {
            EngineLog.emitLazy("[AVIOReader] \(label) MPEG-DASH manifest body (AE#859); handing it to the DASH opener.", category: .demux)
            try failOpen(.dashManifest)
        }
        let suggests = DiscImageMediaType.suggestsDiscImage(
            contentType: openResponseContentType, prefix: [UInt8](data.prefix(DiscImageMediaType.volumeSignatureEnd)))
        winCond.withLock { openSuggestsDisc = suggests }
        if routesDiscMediaType, suggests {
            EngineLog.emitLazy("[AVIOReader] \(label) the source declares a disc image type or carries a volume signature (AE#860); handing it to the disc adapter.", category: .demux)
            try failOpen(.discImageMediaType)
        }
    }
    private func awaitFirstPersistentData(timeout: TimeInterval? = nil, phase: String = "first-data") -> Bool {
        let started = DispatchTime.now()
        let budget = timeout ?? (isLive ? 15 : sourceOpenPolicy.firstByteTimeout)
        let deadline = Date(timeIntervalSinceNow: budget)
        let (gotData, result, generation, status, knownSize): (Bool, String, Int, Int, Int64) = winCond.withLock {
            openAwaitedGeneration = connGeneration
            while window.isEmpty && !connEnded && !isClosed { if !winCond.wait(until: deadline) { break } }
            openAwaitedGeneration = nil
            let got = !window.isEmpty
            let res = got ? "data" : (isClosed ? "cancelled" : (connEnded ? "ended" : "timeout"))
            return (got, res, connGeneration, connStatus, fileSize)
        }
        EngineLog.emitLazy("[SourceOpen] reader=\(openDiagnosticID) phase=\(phase) gen=\(generation) result=\(result) elapsed_ms=\(Int(Self.elapsedMs(since: started))) budget=\(budget)s status=\(status) size=\(knownSize)", category: .demux)
        return gotData
    }
    private func recoverUnansweredOpenIfNeeded(gotData: Bool) throws -> Bool {
        guard !isLive, !gotData else { return gotData }
        try probeControl?.check()
        guard !isClosed else { throw CancellationError() }
        guard winCond.withLock({ fileSize <= 0 && connStatus == 0 && window.isEmpty }) else { return gotData }
        try failIfStreamingRefused(fallbackStatus: 0)
        EngineLog.emitLazy("[SourceOpen] reader=\(openDiagnosticID) phase=data-retry reason=no-response budget=\(sourceOpenPolicy.sizeProbeTimeout)s", category: .demux)
        startPersistentConnection(at: 0, openEnded: true)
        let recovered = awaitFirstPersistentData(timeout: sourceOpenPolicy.sizeProbeTimeout, phase: "data-retry")
        try probeControl?.check()
        guard !isClosed else { throw CancellationError() }
        try failIfStreamingRefused(fallbackStatus: 0)
        let (unresolved, ended) = winCond.withLock { (fileSize <= 0 && connStatus == 0 && window.isEmpty, connEnded) }
        if unresolved {
            EngineLog.emitLazy("[SourceOpen] reader=\(openDiagnosticID) phase=failed reason=no-response seekability=unknown not downgrading to sequential", category: .demux)
            try failOpen(ended ? .noResponse : .requestTimeout)
        }
        return recovered
    }
    private func refusalOfOpenConnection() -> Int? {
        winCond.withLock { (connEnded && Self.isResolvedExpiryStatus(connStatus)) ? connStatus : nil }
    }
    private func refusalOfLiveOpenConnection() -> Int? {
        winCond.withLock { (connEnded && window.isEmpty && connStatus >= 400) ? connStatus : nil }
    }
    func noteTransportSecurityFailure(_ error: Error?) {
        guard let code = TransportSecurityFailure.code(in: error) else { return }
        let first: Bool = streamLock.withLock { let f = transportSecurityCode == 0; transportSecurityCode = code; return f }
        if first {
            EngineLog.emitLazy("[AVIOReader] \(label) TLS refused (NSURLError \(code)): \(TransportSecurityFailure.sentence(for: code))", category: .demux)
        }
    }
    private func failIfStreamingRefused(fallbackStatus: Int) throws {
        let (refused, ended, empty, streamCode, tlsCode) = streamLock.withLock { () -> (Int, Bool, Bool, Int?, Int) in
            let isEmpty = streamBuffer.isEmpty && streamBytesRead == 0
            return (streamRefusedStatus, streamEnded, isEmpty, (streamEnded && isEmpty) ? streamURLFailureCode : nil, transportSecurityCode)
        }
        let (persistentCode, persistentStatus) = winCond.withLock { () -> (Int?, Int) in
            let pEmpty = connEnded && window.isEmpty
            return (pEmpty ? connURLFailureCode : nil, (pEmpty && connStatus >= 400) ? connStatus : 0)
        }
        let status = refused != 0 ? refused : ((ended && empty) ? fallbackStatus : (isLive ? persistentStatus : 0))
        if tlsCode != 0 {
            EngineLog.emitLazy("[AVIOReader] \(label) source unreachable: \(TransportSecurityFailure.sentence(for: tlsCode)); failing the open typed", category: .demux)
            try failOpen(.transportSecurityFailed(code: tlsCode))
        }
        if let code = streamCode ?? persistentCode, (-1206 ... -1200).contains(code), status == 0 {
            try failOpen(.transportSecurityFailed(code: code))
        }
        guard status != 0 else { return }
        EngineLog.emitLazy("[AVIOReader] \(label) source refused: HTTP \(status); failing the open typed", category: .demux)
        try failOpen(.httpStatus(status))
    }
    func noteOpenResponseContentType(_ value: String?) {
        guard let value else { return }
        winCond.withLock { if openContentType == nil { openContentType = value } }
    }
    private func awaitWindowPrefix(count: Int) -> [UInt8] {
        winCond.withLock {
            let deadline = Date(timeIntervalSinceNow: Self.discSignatureWait)
            while window.count < count && !connEnded && !isClosed { if !winCond.wait(until: deadline) { break } }
            return window.prefix(Swift.min(count, window.count))
        }
    }
    private func firstWindowPrefix(max: Int = 16) -> [UInt8] { winCond.withLock { window.prefix(Swift.min(max, window.count)) } }
    private func firstStreamPrefix(max: Int = 16) -> [UInt8] { streamLock.withLock { streamBytesRead == 0 ? streamBuffer.prefix(max) : [] } }
    static func bodyBeginsWithHLSPlaylistTag(_ bytes: [UInt8]) -> Bool {
        var i = (bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) ? 3 : 0
        while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
        let tag = Array("#EXTM3U".utf8)
        return bytes.count - i >= tag.count && Array(bytes[i..<(i + tag.count)]) == tag
    }
    static func allowsMPEGTSPrefixFastPath(contentType: String?) -> Bool {
        guard let raw = contentType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return true }
        if raw == "audio/mp2t" || raw == "audio/mp2ts" { return true }
        if raw.hasPrefix("audio/") || raw.hasPrefix("text/") { return false }
        return !["application/json", "application/xml", "application/dash+xml",
                 "application/vnd.apple.mpegurl", "application/x-mpegurl", "video/mp4"].contains(raw)
    }
    static func bodyBeginsWithMPEGTS(_ bytes: [UInt8]) -> Bool {
        guard !beginsWithKnownNonMPEGTSPayload(bytes) else { return false }
        return matchesMPEGTSSync(bytes, syncOffset: 0, packetStride: mpegtsPacketStride)
            || matchesMPEGTSSync(bytes, syncOffset: m2tsSyncOffset, packetStride: m2tsPacketStride)
    }
    private static func beginsWithKnownNonMPEGTSPayload(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return true }
        if bytes.count >= 2, bytes[0] == 0xFF, (bytes[1] & 0xE0) == 0xE0 { return true }
        if bytes.count >= 3, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 { return true }
        if bytes.count >= 4,
           (bytes[0] == 0x66 && bytes[1] == 0x4C && bytes[2] == 0x61 && bytes[3] == 0x43)
            || (bytes[0] == 0x4F && bytes[1] == 0x67 && bytes[2] == 0x67 && bytes[3] == 0x53) { return true }
        var i = (bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) ? 3 : 0
        while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
        return i < bytes.count && [0x23, 0x7B, 0x5B, 0x3C].contains(bytes[i])
    }
    private static func matchesMPEGTSSync(_ bytes: [UInt8], syncOffset: Int, packetStride: Int) -> Bool {
        guard bytes.count > syncOffset + (mpegtsMinimumSyncMarkers - 1) * packetStride else { return false }
        var offset = syncOffset
        while offset < bytes.count {
            guard bytes[offset] == mpegtsSyncByte else { return false }
            if offset + 1 < bytes.count, (bytes[offset + 1] & 0x80) != 0 { return false }
            if offset + 3 < bytes.count, (bytes[offset + 3] & 0x30) == 0 { return false }
            offset += packetStride
        }
        return true
    }
    private func abandonPersistentWindowLocked() -> (any PersistentTransfer)? {
        connGeneration &+= 1
        let transfer = activeTransfer; activeTransfer = nil
        window.removeAll(); connEnded = true; connURLFailureCode = nil; winCond.broadcast()
        return transfer
    }
    private func resolveOptimisticOpen() -> (haveSize: Bool, abandoned: (any PersistentTransfer)?, pumpStatus: Int, caughtIgnoringRange: Int64?) {
        winCond.withLock {
            rangeVerdictPending = false
            let ignoredLength = rangeIgnoredAtOpenLength; rangeIgnoredAtOpenLength = nil
            if fileSize > 0 { return (true, nil, connStatus, nil) }
            return (false, abandonPersistentWindowLocked(), connStatus, ignoredLength)
        }
    }
    private func takeRangeVerdictAfterProbe() -> (contentLength: Int64, abandoned: (any PersistentTransfer)?)? {
        winCond.withLock {
            rangeVerdictPending = false
            guard let len = rangeIgnoredAtOpenLength else { return nil }
            rangeIgnoredAtOpenLength = nil
            return (len, abandonPersistentWindowLocked())
        }
    }
    private enum RangeConfirmation { case honoured, ignored }
    private func confirmRangeIsIgnored(contentLength: Int64) -> RangeConfirmation {
        var req = URLRequest(engineURL: requestURL())
        req.setValue("bytes=1-1", forHTTPHeaderField: "Range")
        let budget = min(10, chunkRequestTimeout)
        req.timeoutInterval = budget
        applyExtraHeaders(&req)
        guard let (_, response) = try? syncRequest(req, budget: budget),
              let http = response as? HTTPURLResponse else { return .ignored }
        switch Self.rangeAnswer(http, requestedStart: 1, requestedEnd: 1) {
        case .honoured:
            EngineLog.emitLazy("[AVIOReader] \(label) the origin answered the ranged open with a 200 (Content-Length \(contentLength)) but honours a one byte range; keeping the seekable path (audit DMX-101)", category: .demux)
            return .honoured
        case .overWide: return .honoured
        default: return .ignored
        }
    }
    private func openForwardOnlyBecauseRangeIsIgnored(contentLength: Int64) throws {
        EngineLog.emitLazy("[AVIOReader] \(label) origin does not honour Range (Content-Length \(contentLength)); playing forward-only from one unranged GET (audit DMX-101)", category: .demux)
        originIgnoresRange = true
        let tailTask: URLSessionDataTask? = winCond.withLock { fileSize = -1; return cancelTailPrefetchLocked() }
        streamLock.withLock { streamExpectedBytes = contentLength > 0 ? contentLength : -1 }
        tailTask?.cancel()
        try openForwardOnly(fallbackStatus: 0)
    }

    // MARK: - Lifecycle & Deadlines
    func beginReadDeadline(secondsFromNow seconds: TimeInterval) {
        readDeadlineFired = false; readDeadline = Date(timeIntervalSinceNow: seconds)
        winCond.withLock { winCond.broadcast() }
    }
    func endReadDeadline() { readDeadline = .distantFuture }
    func beginReadByteBudget(_ bytes: Int64) { readByteBudget.begin(bytes) }
    func endReadByteBudget() { readByteBudget.end() }
    func markClosed() {
        isClosed = true
        streamDataReady.signal()
        let (sTask, wasSuspended): (URLSessionDataTask?, Bool) = streamLock.withLock {
            let pair = (streamingTask, streamingTaskSuspended); streamingTaskSuspended = false; return pair
        }
        if wasSuspended { sTask?.resume() }
        sTask?.cancel()
        let (transfer, tailTask): ((any PersistentTransfer)?, URLSessionDataTask?) = winCond.withLock {
            connGeneration &+= 1
            let xfer = activeTransfer; activeTransfer = nil; connEnded = true; openPhaseActive = false
            let tail = cancelTailPrefetchLocked()
            winCond.broadcast()
            return (xfer, tail)
        }
        teardownTransfer(transfer); tailTask?.cancel()
    }
    func close() {
        guard !isFullyClosed else { return }
        isFullyClosed = true; isClosed = true
        if let ctx = context { av_free(ctx.pointee.buffer); avio_context_free(&context) }
        context = nil; buffer = nil
        bufferLock.withLock { currentBuffer = Data() }
        detourCache.clear()
        let (published, shareKey) = winCond.withLock { (fragmentHeadersPublished, fragmentHeaderShareKey) }
        if published { FragmentHeaderShare.shared.drop(key: shareKey) }
        let (sTask, sSession, wasSuspended): (URLSessionDataTask?, URLSession?, Bool) = streamLock.withLock {
            streamEnded = true; streamBuffer.removeAll()
            let res = (streamingTask, streamingSession, streamingTaskSuspended)
            streamingTaskSuspended = false; streamingTask = nil; streamingSession = nil
            return res
        }
        if wasSuspended { sTask?.resume() }
        streamDataReady.signal()
        sTask?.cancel(); sSession?.invalidateAndCancel()
        let (transfer, tailTask): ((any PersistentTransfer)?, URLSessionDataTask?) = winCond.withLock {
            connGeneration &+= 1; connEnded = true
            let xfer = activeTransfer; activeTransfer = nil
            window.removeAll(); headSpan = Data(); headSpanCheckTail = nil; tailSpan = nil
            fragmentHeaders = nil; fragmentHeadersIndexPrefix = Data()
            openPhaseActive = false; mkvTrailingPrefetchChecked = false
            let tail = cancelTailPrefetchLocked()
            winCond.broadcast()
            return (xfer, tail)
        }
        tailTask?.cancel(); teardownTransfer(transfer)
    }

    // MARK: - Read Entry & Seekable Read
    func read(into buf: UnsafeMutablePointer<UInt8>, size: Int32) -> Int32 {
        guard !isClosed else { return -1 }
        if readDeadlinePassedOrAborted { readDeadlineFired = true; return -1 }
        guard let allowed = readByteBudget.allowance(size) else { return -1 }
        let n = usePersistentReader ? readPersistent(into: buf, size: allowed)
            : isStreaming ? readStreaming(into: buf, size: allowed) : readSeekable(into: buf, size: allowed)
        if n > 0 { applyThrottle(deliveredBytes: Int(n)) }
        readByteBudget.consumed(n)
        return n
    }
    private func readSeekable(into buf: UnsafeMutablePointer<UInt8>, size: Int32) -> Int32 {
        let requestSize = Int(size)
        var totalRead = 0
        while totalRead < requestSize {
            if isClosed { return totalRead > 0 ? Int32(totalRead) : -1 }
            if readDeadlinePassedOrAborted { readDeadlineFired = true; return totalRead > 0 ? Int32(totalRead) : -1 }
            let copied: Int? = bufferLock.withLock {
                guard position >= currentOffset, position < currentOffset + Int64(currentBuffer.count) else { return nil }
                let n = Self.copySlice(from: currentBuffer, offset: Int(position - currentOffset),
                                       into: buf.advanced(by: totalRead), maxLen: requestSize - totalRead)
                position += Int64(n); return n
            }
            if let copied { totalRead += copied; continue }
            if fileSize > 0, !Self.fragmentHeadersDisabled,
               let n = FragmentHeaderShare.shared.serve(key: fragmentHeaderShareKey, into: buf.advanced(by: totalRead),
                                                        maxLen: requestSize - totalRead, at: position) {
                position += Int64(n); totalRead += n; return Int32(totalRead)
            }
            let rangeSize = probeRangeGrowth?.size(at: position, remainingInput: probeControl?.remainingInputBytes) ?? seekableRangeSize
            let fetchSize = fileSize > 0 ? min(rangeSize, Int(fileSize - position)) : rangeSize
            if fetchSize <= 0 { break }
            let fetched = fetchChunk(from: position, size: fetchSize)
            probeRangeGrowth?.record(offset: position, requested: fetchSize, received: fetched?.count ?? 0)
            guard let data = fetched, !data.isEmpty else {
                if isClosed || readDeadlinePassedOrAborted {
                    if readDeadlinePassedOrAborted { readDeadlineFired = true }
                    return totalRead > 0 ? Int32(totalRead) : -1
                }
                if fetched == nil, fileSize > 0 { return totalRead > 0 ? Int32(totalRead) : FFmpegErr.eio }
                break
            }
            bufferLock.withLock { currentBuffer = data; currentOffset = position }
        }
        return totalRead > 0 ? Int32(totalRead) : FFmpegErr.eof
    }

    // MARK: - Persistent Read
    private func remainingTailWaitDeadlineLocked(_ existing: Date?) -> Date {
        existing ?? Date(timeIntervalSinceNow: max(0, tailPrefetchWaitBudget() - Self.elapsedSec(since: tailPrefetchStartedAt)))
    }
    private func readPersistent(into buf: UnsafeMutablePointer<UInt8>, size: Int32) -> Int32 {
        let requestSize = Int(size)
        var totalRead = 0
        sweepIdleDetourBlocks()
        let readStart = DispatchTime.now()
        var diag = SlowReadDiagnostics(), tailWaitDeadline: Date?, fragmentWaitDeadline: Date?
        func timedReconnect(seek: Bool, at offset: Int64) {
            diag.recordReconnect(); let t0 = DispatchTime.now()
            if seek { seekReconnect(at: offset) } else { startPersistentConnection(at: offset) }
            diag.recordConnect(ms: Self.elapsedMs(since: t0))
        }
        func timedBackoff(streak: Int, retryAfter: TimeInterval, isRateLimited: Bool = false) {
            let t0 = DispatchTime.now()
            backoffBeforeReconnect(streak: streak, retryAfter: retryAfter, isRateLimited: isRateLimited)
            diag.recordBackoff(ms: Self.elapsedMs(since: t0))
        }
        func waitTailLocked(until deadline: Date) {
            let t0 = DispatchTime.now()
            _ = winCond.wait(until: min(deadline, readDeadline)); winCond.unlock()
            diag.recordTailWait(ms: Self.elapsedMs(since: t0))
        }
        func acceptDetour(_ n: Int, at pos: Int64, fetched: Bool, ms: Double) {
            diag.recordDetourServe(ms: ms, fetched: fetched)
            winCond.withLock { position = pos + Int64(n); winCond.broadcast() }
            totalRead += n
        }
        func reanchorDetour(at pos: Int64) {
            detourResetRun(); sweepIdleDetourBlocks(force: true); timedReconnect(seek: true, at: pos)
        }
        func exhaustedResult() -> Int32 { totalRead > 0 ? Int32(totalRead) : (isLive ? FFmpegErr.eio : -1) }
        let (diagEntryPosition, diagGenAtStart, diagDropsAtStart) = winCond.withLock {
            (position, connGeneration, staleGenDroppedBytes)
        }
        var enteredForwardWait = false
        defer {
            winCond.withLock { forwardWaitActive = false; if !enteredForwardWait { forwardWaitSince = nil } }
        }
        defer {
            let elapsedMs = Self.elapsedMs(since: readStart)
            if elapsedMs >= diag.thresholdMs {
                let (genAtEnd, dropped) = winCond.withLock { (connGeneration, staleGenDroppedBytes - diagDropsAtStart) }
                diag.recordStaleGenerationDrop(bytes: dropped)
                let budget = OriginRequestBudget.shared.snapshot(for: requestURL()).map {
                    SlowReadDiagnostics.OriginBudgetLine(inflight: $0.inflight, peak: $0.peakInflight, limit: $0.limit, refusals: $0.refusals)
                }
                if let line = diag.line(elapsedMs: elapsedMs, offset: diagEntryPosition,
                                        generationSpan: (diagGenAtStart, genAtEnd), origin: budget) {
                    EngineLog.emitLazy(line, category: .demux)
                }
            }
        }
        while totalRead < requestSize {
            diag.recordIteration()
            if isClosed { return totalRead > 0 ? Int32(totalRead) : -1 }
            if readDeadlinePassedOrAborted { readDeadlineFired = true; return totalRead > 0 ? Int32(totalRead) : -1 }
            let lockWaitStart = DispatchTime.now()
            winCond.lock()
            diag.recordLockWait(ms: Self.elapsedMs(since: lockWaitStart))
            if rangeAnswersFabricated { winCond.unlock(); return totalRead > 0 ? Int32(totalRead) : FFmpegErr.eio }
            let spanPos = position
            let windowCanServe = spanPos >= winStart && spanPos < winStart + Int64(window.count)
            if !openPhaseActive, !indexPassActive, !headSpan.isEmpty, spanPos < 0 || spanPos >= Int64(headSpan.count) {
                let n = min(Self.rangeCheckBytes, headSpan.count)
                headSpanCheckTail = ResidentSpan(start: Int64(headSpan.count - n), data: Data(headSpan.suffix(n)))
                headSpan = Data()
            }
            if !windowCanServe, !headSpan.isEmpty || tailSpan != nil,
               let served = serveFromResidentSpansLocked(into: buf.advanced(by: totalRead), maxLen: requestSize - totalRead, at: spanPos) {
                var spanLine: String?
                switch served {
                case .head where !openPhaseActive && !headSpanPlaybackServeLogged:
                    headSpanPlaybackServeLogged = true
                    spanLine = "[AVIOReader] \(label) retained file head served playback's first read at \(spanPos); no reconnect for it"
                case .head where !headSpanServeLogged:
                    headSpanServeLogged = true
                    spanLine = "[AVIOReader] \(label) retained file head served the return to \(spanPos); no reconnect for it"
                case .tail where !tailSpanServeLogged:
                    tailSpanServeLogged = true
                    spanLine = "[AVIOReader] \(label) tail prefetch served the read at \(spanPos); no reconnect for it"
                default: break
                }
                position = spanPos + Int64(served.bytes); winCond.broadcast(); winCond.unlock()
                if let spanLine { EngineLog.emitLazy(spanLine, category: .demux) }
                totalRead += served.bytes; diag.recordDetourServe(ms: 0, fetched: false)
                continue
            }
            if !windowCanServe {
                switch fragmentHeaderServeLocked(into: buf.advanced(by: totalRead), maxLen: requestSize - totalRead, at: spanPos) {
                case .served(let n):
                    position = spanPos + Int64(n); winCond.broadcast(); winCond.unlock()
                    totalRead += n; diag.recordDetourServe(ms: 0, fetched: false)
                    return Int32(totalRead)
                case .wait(let start):
                    let deadline = fragmentWaitDeadline ?? Date(timeIntervalSinceNow: 12)
                    fragmentWaitDeadline = deadline
                    if Date() < deadline {
                        if start { startFragmentHeaderWorkersLocked() }
                        waitTailLocked(until: deadline); continue
                    }
                    abandonFragmentHeadersLocked(reason: "a range did not arrive in 12 s")
                case .waitForIndex:
                    let deadline = remainingTailWaitDeadlineLocked(tailWaitDeadline)
                    tailWaitDeadline = deadline
                    if Date() < deadline { waitTailLocked(until: deadline); continue }
                    fragmentHeadersPlanned = true
                case .needsIndex(let missing):
                    winCond.unlock()
                    let prefix = fragmentHeaderFetch(from: missing.lowerBound, size: Int(missing.upperBound - missing.lowerBound))
                    winCond.withLock {
                        fragmentHeadersMissingIndex = nil
                        if let prefix { fragmentHeadersIndexPrefix = prefix } else { fragmentHeadersPlanned = true }
                    }
                    continue
                case .none: break
                }
            }
            if !windowCanServe, tailPrefetchInFlight, isInTailPrefetchRangeLocked(spanPos) {
                let deadline = remainingTailWaitDeadlineLocked(tailWaitDeadline)
                tailWaitDeadline = deadline
                if Date() < deadline { waitTailLocked(until: deadline); continue }
            }
            if !isLive, fileSize > 0, position >= fileSize {
                winCond.unlock(); return totalRead > 0 ? Int32(totalRead) : FFmpegErr.eof
            }
            let endedUnplanned = connEnded && !connEndedAtRangeEnd && !connEndedByBackpressure
            let endedInError = endedUnplanned && (!connFirstDataSeen || (isLive && genDeliveredBytes <= Self.liveTextNoticeMaxBytes))
            if activeTransfer == nil, !connEndedByBackpressure, !windowCanServe, !endedInError {
                let target = position, liveDropped = isLive && endedUnplanned && !connCompletedBySource
                let droppedStatus = connStatus, droppedKB = genDeliveredBytes / 1024
                winCond.unlock()
                if liveDropped {
                    lastUnplannedReconnectAt = Date()
                    EngineLog.emitLazy("[AVIOReader] \(label) live connection dropped at offset \(target) after \(droppedKB)KB (status=\(droppedStatus)), reconnecting at once", category: .demux)
                }
                timedReconnect(seek: true, at: target); continue
            }
            let curPosition = position, repositionedForPlayback = playbackRepositionPending
            if curPosition >= winStart { playbackRepositionPending = false }
            if curPosition < winStart {
                winCond.unlock()
                if repositionedForPlayback, detourEligible {
                    if case .served(let n, _) = serveFromDetour(into: buf.advanced(by: totalRead), maxLen: requestSize - totalRead, at: curPosition, allowFetch: false) {
                        acceptDetour(n, at: curPosition, fetched: false, ms: 0); continue
                    }
                    winCond.withLock { playbackRepositionPending = false }
                    reanchorDetour(at: curPosition); continue
                }
                if detourEligible {
                    if curPosition == detourRunNextExpected && detourRunBytes >= Self.detourReanchorBytes {
                        reanchorDetour(at: curPosition); continue
                    }
                    let t0 = DispatchTime.now()
                    switch serveFromDetour(into: buf.advanced(by: totalRead), maxLen: requestSize - totalRead, at: curPosition, allowFetch: true) {
                    case .served(let n, let fetched):
                        acceptDetour(n, at: curPosition, fetched: fetched, ms: Self.elapsedMs(since: t0))
                        if fetched { unproductiveReconnects = 0; rateLimitStreak = 0; rateLimitStreakStartedAt = nil; emitNetworkPhase(.flowing) }
                        detourTrackSequential(at: curPosition, length: n); continue
                    case .rateLimited(let retryAfter):
                        diag.recordDetourFetchAttempt(ms: Self.elapsedMs(since: t0))
                        if recordRateLimitAndShouldGiveUp() {
                            EngineLog.emitLazy("[AVIOReader] Detour rate-limit gave up at offset \(curPosition) (\(rateLimitStreak) consecutive rate-limited)", category: .demux)
                            emitNetworkPhase(.exhausted); return totalRead > 0 ? Int32(totalRead) : -1
                        }
                        emitNetworkPhase(.reconnecting)
                        let repinned = dropPinIfTheRefusalCallsForIt(isRateLimited: true)
                        timedBackoff(streak: repinned ? 0 : rateLimitStreak, retryAfter: retryAfter); continue
                    case .miss:
                        diag.recordDetourFetchAttempt(ms: Self.elapsedMs(since: t0))
                        if isClosed { return totalRead > 0 ? Int32(totalRead) : -1 }
                        if readDeadlinePassedOrAborted { readDeadlineFired = true; return totalRead > 0 ? Int32(totalRead) : -1 }
                        timedReconnect(seek: true, at: curPosition); continue
                    }
                }
                timedReconnect(seek: true, at: curPosition); continue
            }
            let posInWindow = Int(curPosition - winStart), available = window.count - posInWindow
            if available > 0 {
                let copyNow = min(available, requestSize - totalRead)
                window.copyBytes(to: buf.advanced(by: totalRead), from: posInWindow, count: copyNow)
                position = curPosition + Int64(copyNow); totalRead += copyNow
                trimWindowLocked()
                if connFirstDataSeen {
                    if !isLive || genDeliveredBytes > Self.liveTextNoticeMaxBytes { unproductiveReconnects = 0 }
                    rateLimitStreak = 0; credentialRefusalStreak = 0; rateLimitStreakStartedAt = nil
                    emitNetworkPhase(.flowing)
                }
                var refillFrom: Int64?, refillFaulted = false, refillStatus = 0, refillRetryAfter: TimeInterval = 0
                let undrained = windowAheadLocked(), frontier = winStart + Int64(window.count)
                if activeTransfer == nil, undrained <= Self.winLowWater, isLive || fileSize <= 0 || frontier < fileSize {
                    let liveHealthy = isLive && connEnded && connCompletedBySource && connFirstDataSeen && genDeliveredBytes > Self.liveTextNoticeMaxBytes
                    if connEndedAtRangeEnd || connEndedByBackpressure || liveHealthy { refillFrom = frontier }
                    else if connEnded, Date() >= nextFaultedRefillAt {
                        refillFrom = frontier; refillFaulted = true; refillStatus = connStatus; refillRetryAfter = connRetryAfter
                    }
                }
                winCond.broadcast(); winCond.unlock()
                if let refillFrom, !refillFaulted || chargeFaultedRunwayRefill(at: refillFrom, ahead: undrained, status: refillStatus, retryAfter: refillRetryAfter) {
                    timedReconnect(seek: false, at: refillFrom)
                }
                if isLive { break }
                continue
            }
            let frontier = winStart + Int64(window.count)
            let (ended, endedByBP, endedByRangeEnd, status, retryAfter) = (connEnded, connEndedByBackpressure, connEndedAtRangeEnd, connStatus, connRetryAfter)
            if curPosition > frontier + Int64(Self.seekKeepForwardLimit) {
                winCond.unlock()
                if detourEligible,
                   case .served(let n, _) = serveFromDetour(into: buf.advanced(by: totalRead), maxLen: requestSize - totalRead, at: curPosition, allowFetch: false) {
                    acceptDetour(n, at: curPosition, fetched: false, ms: 0); detourTrackSequential(at: curPosition, length: n); continue
                }
                timedReconnect(seek: true, at: curPosition); continue
            }
            if !ended {
                let waitStart = DispatchTime.now()
                if forwardWaitSince == nil {
                    forwardWaitSince = waitStart; forwardWaitOffset = curPosition; trickleSamples = [(waitStart, genDeliveredBytes)]
                }
                enteredForwardWait = true; forwardWaitActive = true
                let signaled = winCond.wait(until: min(Date(timeIntervalSinceNow: connStallTimeout), readDeadline))
                winCond.unlock()
                diag.recordStallWait(ms: Self.elapsedMs(since: waitStart), signaled: signaled)
                if isPastReadDeadline { continue }
                if !signaled {
                    if recordReconnectAndShouldGiveUp() {
                        EngineLog.emitLazy("[AVIOReader] \(label) stall gave up at offset \(frontier) (\(unproductiveReconnects) unproductive)\(isLive ? " [live source lost]" : "")", category: .demux)
                        emitNetworkPhase(.exhausted); return exhaustedResult()
                    }
                    EngineLog.emitLazy("[AVIOReader] \(label) stall at offset \(frontier), reconnecting", category: .demux)
                    lastUnplannedReconnectAt = Date(); emitNetworkPhase(.reconnecting)
                    timedBackoff(streak: unproductiveReconnects, retryAfter: 0)
                    timedReconnect(seek: false, at: frontier)
                }
                continue
            }
            winCond.unlock()
            if endedByBP {
                EngineLog.emitLazy("[AVIOReader] \(label) window drained after backpressure end; re-requesting at \(frontier)", category: .demux)
                timedReconnect(seek: false, at: frontier); continue
            }
            if endedByRangeEnd { timedReconnect(seek: false, at: frontier); continue }
            let refusal = chargeRefusal(status: status)
            if refusal.giveUp {
                EngineLog.emitLazy("[AVIOReader] \(label) reconnect exhausted at offset \(frontier) status=\(status) (\(refusal.streakDescription))\(isLive ? " [live source lost]" : "")", category: .demux)
                emitNetworkPhase(.exhausted); return exhaustedResult()
            }
            EngineLog.emitLazy("[AVIOReader] \(label) conn ended at offset \(frontier) status=\(status), reconnecting (streak=\(refusal.streak) retryAfter=\(retryAfter)s)", category: .demux)
            lastUnplannedReconnectAt = Date(); emitNetworkPhase(.reconnecting)
            let repinned = refusal.isCredentialRefusal ? false : dropPinIfTheRefusalCallsForIt(isRateLimited: refusal.isRateLimited)
            timedBackoff(streak: repinned ? 0 : refusal.streak, retryAfter: retryAfter, isRateLimited: refusal.isRateLimited)
            timedReconnect(seek: false, at: frontier)
        }
        return Int32(totalRead)
    }

    // MARK: - Window Trim, Reconnect Ladder & Detour Cache (#69)
    private func trimWindowLocked() {
        let behind = Int(position - winStart)
        if behind > Self.winLookback + Self.winTrimBatch {
            let drop = behind - Self.winLookback
            window.dropFirst(drop); winStart += Int64(drop)
        }
    }
    private func seekReconnect(at offset: Int64) {
        unproductiveReconnects = 0; bytesAtLastReconnect = cumulativeBytesFetched
        winCond.withLock { nextFaultedRefillAt = .distantPast }
        startPersistentConnection(at: offset)
    }
    private func recordReconnectAndShouldGiveUp(status: Int = 0) -> Bool {
        let now = cumulativeBytesFetched
        unproductiveReconnects = (now - bytesAtLastReconnect >= Self.minReconnectProgress) ? 0 : unproductiveReconnects + 1
        bytesAtLastReconnect = now
        if now == 0 && status >= 400 && !Self.isRateLimitStatus(status) { return unproductiveReconnects > 1 }
        return unproductiveReconnects > (now < Self.minReconnectProgress ? Self.reconnectMaxUnproductiveNeverProductive : Self.reconnectMaxUnproductive)
    }
    @discardableResult
    private func dropPinIfTheRefusalCallsForIt(isRateLimited: Bool) -> Bool {
        guard isRateLimited else {
            if unproductiveReconnects >= 2 { invalidateResolvedURL(reason: "unproductive reconnect streak") }
            return false
        }
        let idle = secondsSinceNetworkDelivery()
        if idle >= pinIdleSeconds, cachedResolvedURL() != nil {
            invalidateResolvedURL(reason: "rate-limited after \(Int(idle))s idle through pinned URL"); return true
        }
        let cut: Bool = winCond.withLock { defer { lastDeliveringConnCut = false }; return lastDeliveringConnCut }
        if cut, cachedResolvedURL() != nil {
            invalidateResolvedURL(reason: "rate-limited after the pinned connection was cut mid-range"); return true
        }
        if rateLimitStreak >= Self.rateLimitRepinStreak { invalidateResolvedURL(reason: "rate-limited x\(rateLimitStreak) through pinned URL") }
        return false
    }
    private func backoffDelay(streak: Int, retryAfter: TimeInterval, isRateLimited: Bool = false) -> TimeInterval {
        if isLive, isRateLimited { return Self.liveRefusalWait(retryAfter: retryAfter) * backoffScale }
        let expo = streak <= 0 ? 0.0 : min(Double(1 << min(streak, 4)) * 0.5, 8.0)
        return min(max(expo, retryAfter), 15.0) * backoffScale
    }
    struct RefusalCharge {
        let isRateLimited: Bool, isCredentialRefusal: Bool, giveUp: Bool, streak: Int, streakDescription: String
    }
    private func chargeRefusal(status: Int) -> RefusalCharge {
        let rl = Self.isRateLimitStatus(status), cred = Self.isCredentialRefusalStatus(status)
        let giveUp = rl ? recordRateLimitAndShouldGiveUp() : cred ? recordCredentialRefusalAndShouldGiveUp() : recordReconnectAndShouldGiveUp(status: status)
        let streak = rl ? rateLimitStreak : cred ? credentialRefusalStreak : unproductiveReconnects
        let desc = rl ? "\(rateLimitStreak) consecutive rate-limited" : cred ? "\(credentialRefusalStreak) consecutive credential refusals" : "\(unproductiveReconnects) unproductive"
        return RefusalCharge(isRateLimited: rl, isCredentialRefusal: cred, giveUp: giveUp, streak: streak, streakDescription: desc)
    }
    private func chargeFaultedRunwayRefill(at frontier: Int64, ahead: Int, status: Int, retryAfter: TimeInterval) -> Bool {
        let refusal = chargeRefusal(status: status)
        if refusal.giveUp {
            winCond.withLock { nextFaultedRefillAt = .distantFuture }
            EngineLog.emitLazy("[AVIOReader] \(label) faulted refill exhausted at offset \(frontier) status=\(status); serving the remaining \(ahead / 1024)KB, then the read will fail", category: .demux)
            return false
        }
        let repinned = refusal.isCredentialRefusal ? false : dropPinIfTheRefusalCallsForIt(isRateLimited: refusal.isRateLimited)
        lastUnplannedReconnectAt = Date()
        let delay = backoffDelay(streak: repinned ? 0 : refusal.streak, retryAfter: retryAfter, isRateLimited: refusal.isRateLimited)
        winCond.withLock { nextFaultedRefillAt = Date().addingTimeInterval(delay) }
        EngineLog.emitLazy("[AVIOReader] \(label) replacing a faulted connection at offset \(frontier) with \(ahead / 1024)KB of read-ahead left (streak=\(refusal.streak) status=\(status), next attempt in \(String(format: "%.1f", delay))s)", category: .demux)
        return true
    }
    /// Condition-backed wait so `markClosed()` wakes immediately without 10 Hz `Thread.sleep` polling.
    private func backoffBeforeReconnect(streak: Int, retryAfter: TimeInterval, isRateLimited: Bool = false) {
        let total = backoffDelay(streak: streak, retryAfter: retryAfter, isRateLimited: isRateLimited)
        guard total > 0 else { return }
        let started = DispatchTime.now()
        winCond.withLock {
            while !isClosed {
                let remaining = total - Self.elapsedSec(since: started, now: .now())
                guard remaining > 0 else { break }
                _ = winCond.wait(until: Date(timeIntervalSinceNow: remaining))
            }
        }
    }
    func recordRateLimitAndShouldGiveUp() -> Bool {
        rateLimitStreak += 1
        if isLive {
            let now = DispatchTime.now(), started = rateLimitStreakStartedAt ?? now
            rateLimitStreakStartedAt = started
            return Self.elapsedSec(since: started, now: now) > liveRefusalRetryBudgetSeconds
        }
        return rateLimitStreak > Self.rateLimitMaxStreak
    }
    func recordCredentialRefusalAndShouldGiveUp() -> Bool {
        let revision = requestHeaderStore?.revision
        if revision != credentialStreakRevision { credentialRefusalStreak = 0; credentialStreakRevision = revision }
        credentialRefusalStreak += 1
        return credentialRefusalStreak > Self.credentialRefusalMaxStreak
    }
    private enum DetourServe { case served(Int, fetched: Bool), rateLimited(TimeInterval), miss }
    private enum DetourFetch { case ok(Data), rateLimited(TimeInterval), failed }
    private func serveFromDetour(into dst: UnsafeMutablePointer<UInt8>, maxLen: Int, at offset: Int64, allowFetch: Bool) -> DetourServe {
        guard fileSize > 0, offset < fileSize, maxLen > 0 else { return .miss }
        if let n = detourCache.serveCached(into: dst, maxLen: maxLen, at: offset) { return .served(n, fetched: false) }
        guard allowFetch, readDeadline == .distantFuture else { return .miss }
        let blockStart = (offset / Int64(Self.detourBlockSize)) * Int64(Self.detourBlockSize)
        let blockLen = Int(min(Int64(Self.detourBlockSize), fileSize - blockStart))
        let block: Data
        switch detourFetchBlock(from: blockStart, size: blockLen) {
        case .ok(let fetched):
            if fetched.count == blockLen, !isFullyClosed {
                detourCache.insert(blockStart / Int64(Self.detourBlockSize), fetched)
                #if DEBUG
                EngineLog.emitLazy("[AVIOReader] detour fill block=\(blockStart / Int64(Self.detourBlockSize)) offset=\(blockStart) size=\(fetched.count) (resident=\(detourCache.residentCount) cap=\(detourCache.capacity))", category: .demux)
                #endif
            }
            block = fetched
        case .rateLimited(let retryAfter): return .rateLimited(retryAfter)
        case .failed: return .miss
        }
        let n = Self.copySlice(from: block, offset: Int(offset - blockStart), into: dst, maxLen: maxLen)
        return n > 0 ? .served(n, fetched: true) : .miss
    }
    var blockFetchBudget: TimeInterval { Self.detourBlockBudget(chunkRequestTimeout: chunkRequestTimeout, cap: detourFetchBudget, host: detourBlockCap) }
    var tailPrefetchBudget: TimeInterval { Self.effectiveDetourBudget(chunkRequestTimeout: chunkRequestTimeout, cap: detourFetchBudget) }
    private func detourFetchBlock(from offset: Int64, size: Int) -> DetourFetch {
        let budget = blockFetchBudget
        var req = URLRequest(engineURL: requestURL())
        req.setValue("bytes=\(offset)-\(offset + Int64(size) - 1)", forHTTPHeaderField: "Range")
        req.timeoutInterval = budget
        applyExtraHeaders(&req)
        guard let (data, response) = try? syncRequest(req, budget: budget, slotLabel: "detour",
                                                      slotWait: min(budget, Self.shortFetchSlotWaitSeconds)) else { return .failed }
        if let http = response as? HTTPURLResponse {
            let status = http.statusCode
            if Self.isRateLimitStatus(status) { return .rateLimited(Self.parseRetryAfter(http)) }
            if status != 200 && status != 206 { if Self.isResolvedExpiryStatus(status) { invalidateResolvedURL() }; return .failed }
            if status == 200 && offset > 0 && !isLive {
                EngineLog.emitLazy("[AVIOReader] detour: server ignored Range (200 for offset \(offset)); rejecting", category: .demux, level: .verbose)
                return .failed
            }
            if !isLive, let served = Self.misplacedRangeStart(http, requestedOffset: offset) {
                EngineLog.emitLazy("[AVIOReader] detour: 206 starts at \(served), not \(offset); rejecting (audit DMX-5)", category: .demux)
                return .failed
            }
        }
        addBytesFetched(data.count)
        return .ok(data)
    }
    private func sweepIdleDetourBlocks(force: Bool = false) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard force || now &- lastDetourIdleSweepNs >= 1_000_000_000 else { return }
        lastDetourIdleSweepNs = now
        let evicted = detourCache.evictIdle(olderThan: detourBlockIdleSeconds)
        if evicted > 0 {
            EngineLog.emitLazy("[AVIOReader] \(label) released \(evicted) idle detour block(s) (\(detourCache.residentCount) resident)", category: .demux, level: .verbose)
        }
    }
    private func detourTrackSequential(at offset: Int64, length: Int) {
        detourRunBytes = (offset == detourRunNextExpected) ? detourRunBytes + Int64(length) : Int64(length)
        detourRunNextExpected = offset + Int64(length)
    }
    private func detourResetRun() { detourRunNextExpected = -1; detourRunBytes = 0 }

    // MARK: - Cold-Start Spans & Fragment Headers (#281, #551)
    private func adoptPrewarmedSource() -> PrewarmedSource? {
        guard !isLive, let warm = SourcePrewarmStore.shared.take(for: url)
                ?? sourceIdentity.flatMap({ SourceIndexCache.shared.source(for: $0, requestHeaders: extraHeaders) }),
              warm.head.start == 0, !warm.head.isEmpty, warm.contentLength > 0 else { return nil }
        guard warm.requestHeaders == extraHeaders else {
            EngineLog.emitLazy("[AVIOReader] \(label) a warm exists for this URL but was fetched with different headers; opening cold (#551)", category: .demux)
            return nil
        }
        winCond.withLock {
            headSpan = warm.head.data
            if let tail = warm.tail { tailSpan = tail; mkvTrailingPrefetchChecked = true }
            fileSize = warm.contentLength; adoptedWarmSize = warm.contentLength
            if openContentType == nil { openContentType = warm.contentType }
        }
        SourceContentLengthCache.store(warm.contentLength, for: url)
        recordResolvedURL(warm.resolvedURL)
        EngineLog.emitLazy("[AVIOReader] \(label) adopted a prewarmed source: head=\(warm.head.data.count)B tail=\(warm.tail?.data.count ?? 0)B of \(warm.contentLength)B; the data connection starts at \(warm.head.end) (#551)", category: .demux)
        return warm
    }
    private enum TailPrefetchVerdict { case declinedByOrigin, transportFailure, unrelated }
    private func startTailPrefetch() { launchTailPrefetch(explicitStart: nil, length: tailPrefetchLength) }
    private func startTrailingRangePrefetch(start: Int64, length: Int) { launchTailPrefetch(explicitStart: start, length: length) }
    /// Unified speculative tail fetcher for suffix (`bytes=-65536`) and Matroska SeekHead trailing ranges.
    private func launchTailPrefetch(explicitStart: Int64?, length: Int) {
        guard !isLive, !isClosed, length > 0 else { return }
        let targetURL = requestURL(), isExplicit = explicitStart != nil
        let tag = isExplicit ? "mkv trailing prefetch" : "tail prefetch"
        if originRequiresSerialRequests {
            if !isExplicit { EngineLog.emitLazy("[AVIOReader] \(label) tail prefetch skipped: this origin is down to one request at a time (#377)", category: .demux) }
            return
        }
        if !isExplicit, let reason = SuffixRangeSupport.shared.denialReason(for: targetURL) {
            EngineLog.emitLazy("[AVIOReader] \(label) tail prefetch skipped: this origin declined suffix ranges earlier this session (\(reason))", category: .demux)
            return
        }
        let generation: UInt64, ticket: OriginRequestBudget.Ticket
        if isExplicit {
            let superseded: (UInt64, URLSessionDataTask?, OriginRequestBudget.Lease?)? = winCond.withLock {
                guard !isClosed, !isFullyClosed else { return nil }
                tailPrefetchGeneration &+= 1
                let out = (tailPrefetchGeneration, tailPrefetchTask, tailPrefetchLease)
                tailPrefetchTask = nil; tailPrefetchLease = nil; return out
            }
            guard let (gen, oldTask, oldLease) = superseded else { return }
            generation = gen
            let handed = oldLease?.take()
            oldTask?.cancel()
            guard let acquired = handed ?? OriginRequestBudget.shared.tryAcquire(for: targetURL, label: "\(label) \(tag)") else {
                winCond.withLock { if tailPrefetchGeneration == generation { tailPrefetchInFlight = false; winCond.broadcast() } }
                return
            }
            ticket = acquired
        } else {
            guard let acquired = OriginRequestBudget.shared.tryAcquire(for: targetURL, label: "\(label) \(tag)") else {
                EngineLog.emitLazy("[AVIOReader] \(label) tail prefetch skipped: no origin request slot free (#377)", category: .demux)
                return
            }
            ticket = acquired; generation = 0
        }
        let rangeHeader = explicitStart.map { "bytes=\($0)-\($0 + Int64(length) - 1)" } ?? "bytes=-\(length)"
        var request = URLRequest(engineURL: targetURL)
        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        request.timeoutInterval = tailPrefetchBudget
        applyExtraHeaders(&request)
        final class TailState: @unchecked Sendable { var spanStart: Int64?; var rejection: (String, TailPrefetchVerdict)? }
        let state = TailState(), lease = OriginRequestBudget.Lease(ticket), startedAt = DispatchTime.now()
        let fetch = BoundedHTTPFetch(
            limitPolicy: .clamp(length, cancelOnOvershoot: false), role: .tailPrefetch,
            diagnosticContext: diagnosticContext, extraHeaders: headers(for: request.url),
            onResponse: { _, response in
                guard let http = response as? HTTPURLResponse else { state.rejection = ("no HTTP response", .declinedByOrigin); return .cancel() }
                guard http.statusCode == 206 else {
                    let s = http.statusCode
                    state.rejection = AVIOReader.suffixRangeStatusDeclinesTheForm(s)
                        ? ("status=\(s) (no suffix range support)", .declinedByOrigin)
                        : ("status=\(s) (about the resource, not the range form)", .unrelated)
                    return .cancel()
                }
                guard let start = AVIOReader.suffixRangeStart(http, expectedLength: length) else {
                    let cr = http.value(forHTTPHeaderField: "Content-Range") ?? "absent"
                    state.rejection = ("Content-Range: \(cr) does not describe the \(length)B asked for", .declinedByOrigin)
                    return .cancel()
                }
                state.spanStart = start; return .allow()
            })
        let task = sharedSessions.chunk.session.dataTask(with: request)
        task.delegate = fetch
        let install: (gen: UInt64, old: URLSessionDataTask?)? = winCond.withLock {
            guard !isClosed, !isFullyClosed else { return nil }
            let old: URLSessionDataTask?
            if isExplicit {
                guard tailPrefetchGeneration == generation else { return nil }
                old = nil
            } else {
                tailPrefetchGeneration &+= 1; old = tailPrefetchTask
            }
            tailPrefetchTask = task; tailPrefetchLease = lease; tailPrefetchRangeStart = explicitStart
            tailPrefetchInFlight = true; tailPrefetchStartedAt = startedAt
            return (isExplicit ? generation : tailPrefetchGeneration, old)
        }
        guard let install else { task.cancel(); lease.release(); return }
        install.old?.cancel()
        let effectiveGen = install.gen
        fetch.installCompletion { [weak self] result in
            lease.release()
            guard let self else { return }
            let elapsedMs = Self.elapsedMs(since: startedAt)
            let rejection: (String, TailPrefetchVerdict)? = state.rejection
                ?? result.error.map { ("transport: \($0.localizedDescription)", .transportFailure) }
                ?? (state.spanStart == nil ? ("no usable response header", .declinedByOrigin)
                    : result.data.count != length ? ("short body: \(result.data.count)B of \(length)B", .declinedByOrigin) : nil)
            let (isCurrent, installed): (Bool, Bool) = self.winCond.withLock {
                let current = self.tailPrefetchGeneration == effectiveGen
                if current { self.tailPrefetchInFlight = false }
                var didInstall = false
                if rejection == nil, let spanStart = state.spanStart, current, !self.isFullyClosed {
                    let existing = self.tailSpan?.data.count ?? 0
                    let fits = explicitStart.map {
                        spanStart == $0 && spanStart + Int64(result.data.count) == self.fileSize && result.data.count >= existing
                    } ?? ((self.fileSize <= 0 || spanStart + Int64(result.data.count) == self.fileSize) && (self.tailSpan == nil || result.data.count > existing))
                    if fits { self.tailSpan = ResidentSpan(start: spanStart, data: result.data); didInstall = true }
                }
                self.winCond.broadcast()
                return (current, didInstall)
            }
            if rejection == nil, let spanStart = state.spanStart {
                if !isExplicit { SuffixRangeSupport.shared.noteServed(targetURL) }
                self.addBytesFetched(result.data.count)
                EngineLog.emitLazy("[AVIOReader] \(self.label) \(tag) \(installed ? "installed" : "dropped") \(result.data.count)B at \(spanStart) after \(Int(elapsedMs))ms", category: .demux)
            } else if let (reason, verdict) = rejection, isCurrent {
                var learned = false
                if !isExplicit {
                    switch verdict {
                    case .declinedByOrigin: SuffixRangeSupport.shared.noteDeclined(targetURL, reason: reason); learned = true
                    case .transportFailure: learned = SuffixRangeSupport.shared.noteTransportFailure(targetURL, reason: reason)
                    case .unrelated: break
                    }
                }
                EngineLog.emitLazy("[AVIOReader] \(self.label) \(tag) rejected after \(Int(elapsedMs))ms: \(reason)\(learned ? "; not asking this origin again this session" : "")", category: .demux)
            }
        }
        task.resume()
        EngineLog.emitLazy("[AVIOReader] \(label) \(tag) issued \(rangeHeader)\(isExplicit ? " (\(length)B)" : "")", category: .demux)
    }
    private func dropTailSpanOffSizeLocked() {
        guard let tail = tailSpan, fileSize > 0, tail.end != fileSize else { return }
        tailSpan = nil
        EngineLog.emitLazy("[AVIOReader] \(label) tail span ends at \(tail.end), the source is \(fileSize)B; dropping it", category: .demux)
    }
    private enum FragmentHeaderServe { case served(Int), wait(start: Bool), waitForIndex, needsIndex(Range<Int64>), none }
    func setFragmentHeadersOnDemand(_ onDemand: Bool) {
        winCond.withLock { fragmentHeadersOnDemand = onDemand; fragmentHeaders?.onDemand = onDemand }
    }
    private func fragmentHeaderServeLocked(into dst: UnsafeMutablePointer<UInt8>, maxLen: Int, at offset: Int64) -> FragmentHeaderServe {
        if fragmentHeaders == nil, fileSize > 0, !Self.fragmentHeadersDisabled,
           let n = FragmentHeaderShare.shared.serve(key: fragmentHeaderShareKey, into: dst, maxLen: maxLen, at: offset) {
            return .served(n)
        }
        if fragmentHeaders == nil, !fragmentHeadersPlanned {
            guard !Self.fragmentHeadersDisabled, openPhaseActive, detourEligible, maxLen > 0,
                  offset > winStart + Int64(window.count), Self.headIsFragmentedMP4(headSpan) else { return .none }
            if let missing = fragmentHeadersMissingIndex { return .needsIndex(missing) }
            guard let tail = tailSpan else { return tailPrefetchInFlight ? .waitForIndex : .none }
            switch Self.fragmentOffsets(tail: tail, prefix: fragmentHeadersIndexPrefix, fileSize: fileSize) {
            case .missing(let range): fragmentHeadersMissingIndex = range; return .needsIndex(range)
            case .none: fragmentHeadersPlanned = true; return .none
            case .offsets(let offsets, let end):
                fragmentHeadersPlanned = true; fragmentHeadersIndexPrefix = Data()
                fragmentHeaders = planFragmentHeadersLocked(offsets: offsets, end: end, from: offset)
            }
        }
        guard let plan = fragmentHeaders, let i = plan.index(holding: offset) else { return .none }
        if let block = plan.blocks[i] {
            let n = Self.copySlice(from: block, offset: Int(offset - plan.starts[i]), into: dst, maxLen: maxLen)
            guard n > 0 else { return .none }
            plan.served += 1; return .served(n)
        }
        if plan.failed[i] || !openPhaseActive { return .none }
        if plan.inFlight[i] { return .wait(start: false) }
        plan.next = i; return .wait(start: true)
    }
    private func planFragmentHeadersLocked(offsets: [Int64], end: Int64, from offset: Int64) -> FragmentHeaders? {
        var estimate = 8 * 1024
        if let first = offsets.first, first + 8 <= Int64(headSpan.count) {
            let at = headSpan.startIndex + Int(first)
            let size = headSpan[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
            if headSpan[(at + 4)..<(at + 8)].elementsEqual("moof".utf8), size >= 16, size < 4 * 1024 * 1024 {
                estimate = min(max((2 * size + 64 + 1023) / 1024 * 1024, 2 * 1024), 64 * 1024)
            }
        }
        if fragmentHeadersOnDemand { estimate = max(estimate + Self.lazyProbeBytes, 32 * 1024) }
        var starts: [Int64] = [], lengths: [Int] = [], previousEnd: Int64 = 0
        for (i, moof) in offsets.enumerated() {
            let next = i + 1 < offsets.count ? offsets[i + 1] : end
            let start = max(moof - Int64(Self.fragmentHeaderLead), previousEnd)
            let wanted = next - moof <= Self.fragmentHeaderWholeBelow ? next : moof + Int64(estimate)
            let stop = min(max(wanted, start + 16), next, end)
            guard stop > start else { continue }
            starts.append(start); lengths.append(Int(stop - start)); previousEnd = stop
        }
        guard starts.count >= 2 else { return nil }
        let plan = FragmentHeaders(starts: starts, lengths: lengths, from: 0)
        plan.next = starts.firstIndex { $0 + Int64(Self.fragmentHeaderLead) >= offset } ?? starts.count
        plan.onDemand = fragmentHeadersOnDemand
        if plan.onDemand {
            EngineLog.emitLazy("[AVIOReader] \(label) fragment headers: lazy index, \(offsets.count) moof offsets from the mfra; a fragment the demuxer reads is fetched on its own, on the side", category: .demux)
        } else {
            EngineLog.emitLazy("[AVIOReader] \(label) fragment headers: the mfra lists \(offsets.count) moof offsets; fetching \(starts.count - plan.next) ranges of about \(estimate) B, up to \(Self.fragmentHeaderConnections) at a time within the origin's request budget, for the index walk", category: .demux)
        }
        return plan
    }
    private func startFragmentHeaderWorkersLocked() {
        guard let plan = fragmentHeaders else { return }
        if plan.workers == 0 { plan.startedAt = DispatchTime.now() }
        let limit = OriginRequestBudget.shared.snapshot(for: requestURL())?.limit
        let wanted = plan.onDemand ? 1 : min(Self.fragmentHeaderConnections, max(1, (limit ?? Int.max) - 1))
        while plan.workers < wanted {
            plan.workers += 1
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.runFragmentHeaderWorker(plan) }
        }
    }
    private func runFragmentHeaderWorker(_ plan: FragmentHeaders) {
        while true {
            enum Work { case fetch(Int, Int64, Int, Int64), skip, exit(String?) }
            let work: Work = winCond.withLock {
                guard fragmentHeaders === plan, openPhaseActive, !isClosed, plan.next < plan.starts.count else {
                    plan.workers -= 1
                    let done = plan.workers == 0 && !plan.finishedLogged
                    if done { plan.finishedLogged = true }
                    let line = done ? "[AVIOReader] \(label) fragment headers: \(plan.requests) requests, \(plan.bytes) B in \(Int(Self.elapsedMs(since: plan.startedAt))) ms" : nil
                    winCond.broadcast()
                    return .exit(line)
                }
                let i = plan.next; plan.next = plan.onDemand ? plan.starts.count : i + 1
                if plan.blocks[i] != nil || plan.failed[i] || plan.inFlight[i] { return .skip }
                plan.inFlight[i] = true
                let start = plan.starts[i]
                return .fetch(i, start, plan.lengths[i], (i + 1 < plan.starts.count ? plan.starts[i + 1] : fileSize) - start)
            }
            switch work {
            case .exit(let line): if let line { EngineLog.emitLazy(line, category: .demux) }; return
            case .skip: continue
            case .fetch(let i, let start, let length, let ceiling):
                var block = fragmentHeaderFetch(from: start, size: length), requests = 1
                if let got = block, got.count == length,
                   let missing = Self.fragmentHeaderShortfall(got, ceiling: Int(min(ceiling, Int64(Int.max))),
                                                              trailing: plan.onDemand ? Self.lazyProbeBytes + 16 : 16) {
                    requests += 1
                    if let rest = fragmentHeaderFetch(from: start + Int64(got.count), size: missing) { block = got + rest }
                }
                winCond.withLock {
                    plan.inFlight[i] = false; plan.requests += requests
                    if let block {
                        plan.blocks[i] = block; plan.bytes += block.count; plan.consecutiveFailures = 0
                        if let core = Self.fragmentHeaderCore(block) {
                            fragmentHeadersPublished = true
                            FragmentHeaderShare.shared.publish(
                                key: fragmentHeaderShareKey, start: start + Int64(core.lowerBound),
                                block: Data(block[(block.startIndex + core.lowerBound)..<(block.startIndex + core.upperBound)]))
                        }
                    } else {
                        plan.failed[i] = true; plan.consecutiveFailures += 1
                        if plan.consecutiveFailures >= 3, fragmentHeaders === plan {
                            abandonFragmentHeadersLocked(reason: "the origin refused three ranges in a row")
                        }
                    }
                    winCond.broadcast()
                }
            }
        }
    }
    private func abandonFragmentHeadersLocked(reason: String) {
        guard let plan = fragmentHeaders else { return }
        for i in plan.failed.indices where plan.blocks[i] == nil { plan.failed[i] = true }
        plan.next = plan.starts.count
        EngineLog.emitLazy("[AVIOReader] \(label) fragment headers: stopped (\(reason)); the index walk continues through the data connection", category: .demux)
    }
    private func fragmentHeaderFetch(from offset: Int64, size: Int) -> Data? {
        guard size > 0 else { return nil }
        let budget = min(10, chunkRequestTimeout)
        var req = URLRequest(engineURL: requestURL())
        req.setValue("bytes=\(offset)-\(offset + Int64(size) - 1)", forHTTPHeaderField: "Range")
        req.timeoutInterval = budget
        applyExtraHeaders(&req)
        guard let (data, response) = try? syncRequest(req, budget: budget, slotLabel: "fragment headers",
                                                      slotWait: budget, session: sharedSessions.fragmentHeader.session),
              let http = response as? HTTPURLResponse, http.statusCode == 206,
              Self.misplacedRangeStart(http, requestedOffset: offset) == nil, data.count == size else { return nil }
        addBytesFetched(data.count)
        return data
    }
    nonisolated static func headIsFragmentedMP4(_ head: Data) -> Bool {
        head.count >= 16 && head[(head.startIndex + 4)..<(head.startIndex + 8)].elementsEqual("ftyp".utf8)
            && head.prefix(64 * 1024).range(of: Data("mvex".utf8)) != nil
    }
    enum FragmentOffsets: Equatable { case offsets([Int64], end: Int64), missing(Range<Int64>), none }
    nonisolated static func fragmentOffsets(tail: ResidentSpan, prefix: Data, fileSize: Int64) -> FragmentOffsets {
        func be32(_ d: Data, _ at: Int) -> Int64 { d[(d.startIndex + at)..<(d.startIndex + at + 4)].reduce(0) { $0 << 8 | Int64($1) } }
        func be64(_ d: Data, _ at: Int) -> Int64 { Int64(bitPattern: d[(d.startIndex + at)..<(d.startIndex + at + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) }
        let t = tail.data
        guard fileSize > 0, tail.end == fileSize, t.count >= 16,
              t[(t.startIndex + t.count - 12)..<(t.startIndex + t.count - 8)].elementsEqual("mfro".utf8),
              be32(t, t.count - 16) == 16 else { return .none }
        let size = be32(t, t.count - 4)
        guard size >= 40, size <= min(fileSize, 16 * 1024 * 1024) else { return .none }
        let start = fileSize - size
        let box: Data
        if start < tail.start {
            guard Int64(prefix.count) == tail.start - start else { return .missing(start..<tail.start) }
            box = Data(prefix + t)
        } else {
            box = Data(t.suffix(Int(size)))
        }
        guard Int64(box.count) == size, be32(box, 0) == size, box[4..<8].elementsEqual("mfra".utf8) else { return .none }
        var offsets = Set<Int64>(), p = 8
        while p + 8 <= box.count {
            let boxSize = Int(be32(box, p))
            guard boxSize >= 8, p + boxSize <= box.count else { break }
            if box[(p + 4)..<(p + 8)].elementsEqual("tfra".utf8), boxSize >= 24 {
                let version = box[p + 8], fields = be32(box, p + 16), count = Int(be32(box, p + 20))
                let entry = (version == 1 ? 16 : 8) + Int((fields >> 4) & 3) + Int((fields >> 2) & 3) + Int(fields & 3) + 3
                guard count <= (boxSize - 24) / entry else { return .none }
                var e = p + 24
                for _ in 0..<count {
                    let offset = version == 1 ? be64(box, e + 8) : be32(box, e + 4)
                    if offset > 0, offset < start { offsets.insert(offset) }
                    e += entry
                }
            }
            p += boxSize
        }
        return offsets.count >= 2 ? .offsets(offsets.sorted(), end: start) : .none
    }
    private nonisolated static func findMoofBox(in raw: UnsafeRawBufferPointer) -> (offset: Int, size: Int)? {
        var p = 0
        while p + 8 <= raw.count {
            if raw[p + 4] == 0x6D, raw[p + 5] == 0x6F, raw[p + 6] == 0x6F, raw[p + 7] == 0x66 {
                return (p, Int(raw[p]) << 24 | Int(raw[p + 1]) << 16 | Int(raw[p + 2]) << 8 | Int(raw[p + 3]))
            }
            p += 1
        }
        return nil
    }
    /// Zero-copy scan for a `moof` box and its 16-byte trailing `mdat` header.
    nonisolated static func fragmentHeaderCore(_ block: Data) -> Range<Int>? {
        block.withUnsafeBytes { raw in
            guard let (p, size) = findMoofBox(in: raw), size >= 16, p + size <= raw.count else { return nil }
            return p..<min(p + size + 16, raw.count)
        }
    }
    /// Zero-copy shortfall calculation for an incomplete `moof` fetch.
    nonisolated static func fragmentHeaderShortfall(_ block: Data, ceiling: Int, trailing: Int = 16) -> Int? {
        block.withUnsafeBytes { raw in
            guard let (p, size) = findMoofBox(in: raw), size >= 16, size <= 32 * 1024 * 1024 else { return nil }
            let need = min(p + size + trailing, ceiling)
            return need > raw.count ? need - raw.count : nil
        }
    }
    private func isInTailPrefetchRangeLocked(_ offset: Int64) -> Bool {
        fileSize > 0 && offset >= (tailPrefetchRangeStart ?? (fileSize - Int64(tailPrefetchLength))) && offset < fileSize
    }
    private func tailPrefetchWaitBudget() -> TimeInterval {
        if let testing = tailPrefetchWaitBudgetForTesting { return testing }
        let base = Self.tailPrefetchWaitBudget(firstDataMs: lastFirstDataMs)
        return tailPrefetchRangeStart != nil || tailPrefetchLength > Self.tailPrefetchBytes ? max(base, min(5.0, max(1.0, (lastFirstDataMs / 1000) * 4))) : base
    }
    nonisolated static func tailPrefetchWaitBudget(firstDataMs: Double) -> TimeInterval { min(5.0, max(0.25, (firstDataMs / 1000) * 2)) }
    static func clampedTailPrefetchBytes(_ requested: Int?) -> Int {
        min(max(requested ?? tailPrefetchBytes, tailPrefetchBytes), Int(mkvTrailingPrefetchMaxBytes))
    }
    static func suffixRangeStatusDeclinesTheForm(_ status: Int) -> Bool { status == 200 || status == 416 }
    static func suffixRangeStart(_ http: HTTPURLResponse, expectedLength: Int) -> Int64? {
        guard let value = http.value(forHTTPHeaderField: "Content-Range"), let r = ContentRange(value),
              let total = r.total, r.end == total - 1, r.length == Int64(expectedLength) else { return nil }
        return r.start
    }
    /// A Matroska header and the whole trailing index this open fetched, nil when either is missing or came from the cache.
    private func cacheableIndexLocked() -> PrewarmedSource? {
        guard adoptedWarmSize == nil, fileSize > 0, SourcePrewarmPlan.isMatroska(headSpan), let tail = tailSpan,
              tail.end == fileSize,
              let trailingStart = SourcePrewarmPlan.firstTrailingObject(head: headSpan, headEnd: Int64(headSpan.count)),
              tail.start <= trailingStart else { return nil }
        let index = ResidentSpan(start: trailingStart, data: Data(tail.data.suffix(Int(fileSize - trailingStart))))
        return PrewarmedSource(
            head: ResidentSpan(start: 0, data: Data(headSpan.prefix(SourceIndexCache.headBytes))), tail: index,
            contentLength: fileSize, requestHeaders: [:], resolvedURL: nil, contentType: openContentType)
    }
    func markOpenPhaseFinished() {
        if let sourceIdentity, let index = winCond.withLock({ cacheableIndexLocked() }) {
            SourceIndexCache.shared.store(index, for: sourceIdentity)
        }
        let served: Int = winCond.withLock {
            openPhaseActive = false
            let s = fragmentHeaders?.served ?? 0
            fragmentHeaders = nil; fragmentHeadersIndexPrefix = Data(); winCond.broadcast()
            return s
        }
        if served > 0 { EngineLog.emitLazy("[AVIOReader] \(label) fragment headers: answered \(served) reads of the index walk", category: .demux) }
    }
    func beginIndexPass() { winCond.withLock { indexPassActive = true } }
    func endIndexPass() { winCond.withLock { indexPassActive = false } }
    func notePlaybackRepositioned() { winCond.withLock { playbackRepositionPending = true } }
    enum SpanServe {
        case head(Int), tail(Int)
        var bytes: Int { switch self { case .head(let n), .tail(let n): return n } }
    }
    private func serveFromResidentSpansLocked(into dst: UnsafeMutablePointer<UInt8>, maxLen: Int, at offset: Int64) -> SpanServe? {
        if !headSpan.isEmpty, let n = ResidentSpan(start: 0, data: headSpan).serve(into: dst, maxLen: maxLen, at: offset) { return .head(n) }
        return tailSpan?.serve(into: dst, maxLen: maxLen, at: offset).map { .tail($0) }
    }
    private func fabricatedBodyNoteLocked(_ received: Data) -> String {
        let needle = received.prefix(256)
        guard needle.count == 256, let hit = headSpan.range(of: needle) else { return "" }
        return " (the body is byte \(hit.lowerBound - headSpan.startIndex) of the source)"
    }
    private func heldBytesLocked(from start: Int64, count: Int) -> Data? {
        guard count > 0, start >= 0 else { return nil }
        let end = start + Int64(count)
        if start >= winStart, end <= winStart + Int64(window.count) {
            var bytes = Data(count: count)
            bytes.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    window.copyBytes(to: base, from: Int(start - winStart), count: count)
                }
            }
            return bytes
        }
        func slice(_ span: ResidentSpan) -> Data? {
            guard start >= span.start, end <= span.end else { return nil }
            let from = span.data.startIndex + Int(start - span.start)
            return span.data.subdata(in: from..<(from + count))
        }
        if end <= Int64(headSpan.count) { let from = headSpan.startIndex + Int(start); return headSpan.subdata(in: from..<(from + count)) }
        return headSpanCheckTail.flatMap(slice) ?? tailSpan.flatMap(slice)
    }

    // MARK: - Persistent Connection Lifecycle
    private func startPersistentConnection(at target: Int64, boundedTo: Int64? = nil, openEnded: Bool = false) {
        let (generation, offset, resolvedBound, askAsJoin, skippedConnStarts, oldTransfer):
            (Int, Int64, Int64?, Bool, Int?, (any PersistentTransfer)?) = winCond.withLock {
            connGeneration &+= 1
            let gen = connGeneration
            connHeaderRevision = requestHeaderStore?.revision ?? 0
            var off = target
            rangeProbe = nil
            if !isLive, target > Int64(Self.rangeCheckBytes), !rangeAnswersFabricated,
               let held = heldBytesLocked(from: target - Int64(Self.rangeCheckBytes), count: Self.rangeCheckBytes) {
                off = target - Int64(Self.rangeCheckBytes)
                rangeProbe = RangeHonestyProbe(generation: gen, start: off, expected: held)
            }
            let bound: Int64? = boundedTo ?? {
                guard !openEnded, !heldConnectionEnabled, !isLive else { return nil }
                if fileSize > off { return min(Self.persistentRangeBytes, fileSize - off) }
                return fileSize <= 0 ? Self.persistentRangeBytes : nil
            }()
            if target >= winStart, target <= winStart + Int64(window.count) {
                let keep = Int(target - winStart)
                if keep < window.count { window.truncate(to: keep) }
            } else {
                winStart = target; window.removeAll()
            }
            connRequestedOffset = off
            let join = isLive && liveOffsetsUnsatisfiable
            connEnded = false; connEndedByBackpressure = false; connEndedAtRangeEnd = false
            postEndDeliveryBytes = 0; postEndOvershootLogged = false
            let skipped = connStartLogGate.admit(
                continuesPrevious: connRangeEnd.map { target == $0 + 1 } ?? false,
                now: TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000)
            connRangeEnd = bound.map { off + $0 - 1 }
            connStatus = 0; connURLFailureCode = nil; connRetryAfter = 0
            connTextNotice = nil; connEndedByTextNotice = false; connCompletedBySource = false
            connStartedAt = DispatchTime.now(); connFirstDataSeen = false
            lastDeliveryAt = connStartedAt; deliveryGapWatchdogParked = false; heldPullParkedGeneration = nil
            genDeliveredBytes = 0; trickleSamples = [(connStartedAt, 0)]; forwardWaitSince = nil
            let old = activeTransfer; activeTransfer = nil
            winCond.broadcast()
            return (gen, off, bound, join, skipped, old)
        }
        teardownTransfer(oldTransfer)
        if isClosed { return }
        var request = URLRequest(engineURL: connectionURL(generation: generation))
        request.setValue(
            resolvedBound.map { "bytes=\(offset)-\(offset + $0 - 1)" } ?? "bytes=\(askAsJoin ? 0 : offset)-",
            forHTTPHeaderField: "Range")
        request.timeoutInterval = 0
        applyExtraHeaders(&request)
        let budgetURL = request.url ?? url
        let ticket = OriginRequestBudget.shared.acquire(
            for: budgetURL, label: "\(label)#\(openDiagnosticID) pump", timeout: Self.pumpSlotWaitSeconds,
            shouldAbort: { [weak self] in self?.isClosed ?? true })
        if ticket == nil, isClosed { return }
        let transfer: any PersistentTransfer
        if heldConnectionEnabled {
            transfer = HeldSourceConnection(
                url: request.url ?? budgetURL, offset: offset, extraHeaders: headers(for: request.url ?? budgetURL),
                userAgent: nil, label: label, generation: generation, ticket: ticket, delegate: self)
        } else {
            let xfer = StreamingHTTPTransfer(
                role: .persistentRead, diagnosticContext: diagnosticContext, extraHeaders: headers(for: request.url), ticket: ticket,
                onResponse: { [weak self] task, response in
                    guard let http = response as? HTTPURLResponse, let self else { return .cancel }
                    return self.persistentReceivedResponse(http, respondedBy: task.currentRequest?.url ?? http.url, generation: generation) ? .allow : .cancel
                },
                onData: { [weak self] _, data in self?.appendPersistentData(data, generation: generation) },
                onComplete: { [weak self] _, error in self?.persistentConnectionEnded(error: error, generation: generation) },
                onMetrics: { _, metrics in
                    ReaderTransportLog.note(metrics, for: budgetURL)
                    let hops = metrics.transactionMetrics.compactMap(AVIOReader.hopTiming)
                    if let line = AVIOReader.slowFirstByteLine(taskSeconds: metrics.taskInterval.duration, hops: hops) {
                        EngineLog.emitLazy(line, category: .engine)
                    }
                })
            xfer.attach(to: (persistentRequestSession ?? sharedSessions.persistent.session).dataTask(with: request))
            transfer = xfer
        }
        let installed: Bool = winCond.withLock {
            guard generation == connGeneration, !isClosed else { return false }
            activeTransfer = transfer; return true
        }
        guard installed else { teardownTransfer(transfer); return }
        transfer.startTransfer()
        armDeliveryGapWatchdog(generation: generation, after: connStallTimeout)
        Self.deliveryGapQueue.asyncAfter(deadline: .now() + firstByteWitnessDelay) { [weak self] in
            self?.reportMissingFirstByte(generation: generation, originURL: budgetURL)
        }
        guard let skippedConnStarts else { return }
        EngineLog.emitLazy(
            "[AVIOReader] \(label) conn start gen=\(generation) offset=\(target)"
            + (offset < target ? " check=\(target - offset)B" : "")
            + (resolvedBound.map { " len=\($0 / 1024 / 1024)MB" } ?? " open-ended")
            + " reader=\(openDiagnosticID) slot_ms=\(Int(ticket?.waitedMs ?? 0))"
            + (heldConnectionEnabled ? " held" : "")
            + (skippedConnStarts > 0 ? " (+\(skippedConnStarts) contiguous ranges since the last line)" : "")
            + reResolveNote(), category: .demux)
    }
    private static let deliveryGapQueue = DispatchQueue(label: "aether.avio.delivery-gap")
    private func reportMissingFirstByte(generation: Int, originURL: URL) {
        if isClosed { return }
        let state: (Double, Int64)? = winCond.withLock {
            guard generation == connGeneration, !connEnded, activeTransfer != nil, !connFirstDataSeen else { return nil }
            return (Self.elapsedSec(since: connStartedAt), connRequestedOffset)
        }
        guard let (waited, offset) = state else { return }
        let inflight = OriginRequestBudget.shared.snapshot(for: originURL)?.inflight
        EngineLog.emitLazy(
            "[AVIOReader] \(label) gen=\(generation) no first byte after \(String(format: "%.1f", waited))s at offset \(offset); "
            + (inflight.map { "\($0) request(s) open to this origin" } ?? "origin not in the budget's books")
            + ", transport pool allows \(Self.longLivedConnectionsPerHost) connections per host", category: .demux)
    }
    private func armDeliveryGapWatchdog(generation: Int, after delay: TimeInterval) {
        Self.deliveryGapQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.checkDeliveryGap(generation: generation)
        }
    }
    private func checkDeliveryGap(generation: Int) {
        if isClosed { return }
        enum Action {
            case noop, rearm(TimeInterval)
            case killGap(any PersistentTransfer, Double, Int64, Int, Bool)
            case killTrickle(any PersistentTransfer, TrickleVerdict)
        }
        let action: Action = winCond.withLock {
            guard generation == connGeneration, !connEnded, let transfer = activeTransfer else { return .noop }
            if openAwaitedGeneration == generation, !connFirstDataSeen { return .rearm(connStallTimeout) }
            let gap = Self.elapsedSec(since: lastDeliveryAt)
            if heldConnectionEnabled && heldRoomLocked() < Self.heldPullSlack {
                // Only pause watchdog when heldConnectionPullBudget is actively parked waiting for room.
                lastDeliveryAt = DispatchTime.now()
                trickleSamples = [(lastDeliveryAt, genDeliveredBytes)]
                forwardWaitSince = nil
                if heldPullParkedGeneration == generation { deliveryGapWatchdogParked = true; return .noop }
                return .rearm(connStallTimeout)
            }
            if gap < connStallTimeout {
                if !isLive, let verdict = trickleVerdictLocked() {
                    connEnded = true; activeTransfer = nil; trickleEnds += 1; recordWatchdogEndLocked(); winCond.broadcast()
                    return .killTrickle(transfer, verdict)
                }
                return .rearm(max(0.02, connStallTimeout - gap))
            }
            connEnded = true; activeTransfer = nil; deliveryGapEnds += 1; recordWatchdogEndLocked()
            let frontier = winStart + Int64(window.count), ahead = windowAheadLocked(), sawData = connFirstDataSeen
            winCond.broadcast()
            return .killGap(transfer, gap, frontier, ahead, sawData)
        }
        switch action {
        case .noop: break
        case .rearm(let delay): armDeliveryGapWatchdog(generation: generation, after: delay)
        case .killGap(let transfer, let gap, let frontier, let ahead, let sawData):
            teardownTransfer(transfer)
            EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) no delivery for \(String(format: "%.1f", gap))s at offset \(frontier) (\(ahead / 1024)KB read-ahead held, \(sawData ? "had delivered" : "never delivered") data); ending it", category: .demux)
        case .killTrickle(let transfer, let v):
            teardownTransfer(transfer)
            EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) trickle: \(v.bytes / 1024) KB in \(String(format: "%.1f", v.span))s while a read waited \(String(format: "%.1f", v.waited))s at offset \(v.offset); ending it", category: .demux)
        }
    }
    private struct TrickleVerdict { let bytes: Int64, span: Double, waited: Double, offset: Int64 }
    private func trickleVerdictLocked() -> TrickleVerdict? {
        let now = DispatchTime.now(), bytes = genDeliveredBytes
        trickleSamples.append((now, bytes))
        if let keep = trickleSamples.lastIndex(where: { Self.elapsedSec(since: $0.at, now: now) >= connStallTimeout }), keep > 0 {
            trickleSamples.removeFirst(keep)
        }
        guard forwardWaitActive, let since = forwardWaitSince, Self.elapsedSec(since: since, now: now) >= connStallTimeout,
              let mark = trickleSamples.first, mark.at.uptimeNanoseconds >= since.uptimeNanoseconds,
              Self.elapsedSec(since: mark.at, now: now) >= connStallTimeout else { return nil }
        let span = Self.elapsedSec(since: mark.at, now: now), delivered = bytes - mark.bytes
        guard Double(delivered) * connStallTimeout / span < Double(trickleFloorBytes) else { return nil }
        return TrickleVerdict(bytes: delivered, span: span, waited: Self.elapsedSec(since: since, now: now), offset: forwardWaitOffset)
    }
    fileprivate func appendPersistentData(_ delivered: Data, generation: Int) {
        winCond.lock()
        guard generation == connGeneration, !isFullyClosed else {
            staleGenDroppedBytes += Int64(delivered.count); winCond.unlock(); return
        }
        if var held = takeTextNoticeLocked(generation: generation) {
            held.append(delivered)
            if Int64(held.count) < connTextNoticeLength { connTextNotice = (generation, held); winCond.unlock(); return }
            winCond.unlock(); settleTextNotice(held, generation: generation); return
        }
        var data = delivered
        if var probe = rangeProbe, probe.generation == generation {
            switch probe.absorb(delivered) {
            case .pending:
                rangeProbe = probe; lastDeliveryAt = DispatchTime.now(); winCond.unlock(); return
            case .honoured(let released):
                rangeProbe = nil; data = released
            case .fabricated(let received):
                rangeProbe = nil; rangeAnswersFabricated = true; connEnded = true
                let transfer = activeTransfer; activeTransfer = nil
                let note = fabricatedBodyNoteLocked(received)
                FabricatedRangeOrigins.record(url)
                winCond.broadcast(); winCond.unlock()
                teardownTransfer(transfer)
                EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) the 206 for bytes=\(probe.start)- carries other bytes than the \(probe.expected.count) B already held there\(note); this origin fabricates ranges, only byte 0 is addressable. Failing reads; the host should load it with LoadOptions.sequentialOrigin (AE#958)", category: .demux)
                return
            }
        }
        var overDelivered = false
        if let end = connRangeEnd {
            let room = end + 1 - (winStart + Int64(window.count))
            if Int64(data.count) > room { data = data.prefix(Int(max(0, room))); overDelivered = true }
        }
        lastDeliveryAt = DispatchTime.now()
        genDeliveredBytes += Int64(data.count)
        var firstDataMs: Double?
        if !connFirstDataSeen {
            connFirstDataSeen = true; lastDeliveringConnCut = false; clearRecordedTransportFailure()
            firstDataMs = Self.elapsedMs(since: connStartedAt); lastFirstDataMs = firstDataMs ?? 0
            nextFaultedRefillAt = .distantPast
        }
        let count = data.count
        var overshootToLog: Int64?
        if connEndedByBackpressure {
            postEndDeliveryBytes += Int64(count)
            if postEndDeliveryBytes > Int64(winHighWater), !postEndOvershootLogged {
                postEndOvershootLogged = true; overshootToLog = postEndDeliveryBytes
            }
        }
        let base = window.count
        window.append(data)
        if openPhaseActive, winStart == 0, base == headSpan.count, headSpan.count < Self.headSpanMaxBytes {
            headSpan.append(data.prefix(Self.headSpanMaxBytes - headSpan.count))
        }
        var mkvTrailing: (start: Int64, length: Int)?
        if prefetchesTrailingIndex, openPhaseActive, !isLive, !mkvTrailingPrefetchChecked, fileSize > 0,
           winStart == 0, headSpan.count >= 4 {
            if !SourcePrewarmPlan.isMatroska(headSpan) {
                mkvTrailingPrefetchChecked = true
            } else if headSpan.count >= Self.mkvSeekHeadInspectMinBytes || Int64(headSpan.count) >= fileSize || connEnded || connEndedAtRangeEnd {
                if let trailingStart = SourcePrewarmPlan.firstTrailingObject(head: headSpan, headEnd: Int64(Self.headSpanMaxBytes)) {
                    mkvTrailingPrefetchChecked = true
                    let trailingLen = fileSize - trailingStart
                    if trailingStart > 0, trailingLen > Int64(max(tailPrefetchInFlight ? tailPrefetchLength : Self.tailPrefetchBytes, tailSpan?.data.count ?? 0)),
                       trailingLen <= Self.mkvTrailingPrefetchMaxBytes {
                        mkvTrailing = (trailingStart, Int(trailingLen))
                    }
                } else if headSpan.count >= Self.mkvSeekHeadInspectMaxBytes || Int64(headSpan.count) >= fileSize || connEnded || connEndedAtRangeEnd {
                    mkvTrailingPrefetchChecked = true
                }
            }
        }
        addBytesFetched(count)
        var overDeliveredTransfer: (any PersistentTransfer)?
        if let end = connRangeEnd, winStart + Int64(window.count) > end {
            connEndedAtRangeEnd = true; connEnded = true
            if overDelivered { overDeliveredTransfer = activeTransfer; activeTransfer = nil }
        }
        winCond.broadcast()
        var toCancel: (any PersistentTransfer)?
        let ahead = windowAheadLocked()
        if ahead > (leavesLink ? 0 : winHighWater), !connEnded, !isClosed, let installed = activeTransfer, !installed.isDemandDriven {
            connEndedByBackpressure = true; connEnded = true
            toCancel = activeTransfer; activeTransfer = nil; winCond.broadcast()
        }
        winCond.unlock()
        if let trailing = mkvTrailing { startTrailingRangePrefetch(start: trailing.start, length: trailing.length) }
        if let overDeliveredTransfer {
            EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) origin delivered past the requested range end; ending the connection (audit DMX-1)", category: .demux)
            teardownTransfer(overDeliveredTransfer)
        }
        if let toCancel {
            EngineLog.emitLazy("[AVIOReader] \(label) window high water: \(ahead / 1024 / 1024)MB ahead; ending the connection, will re-request at the frontier once the consumer drains", category: .demux)
            teardownTransfer(toCancel)
        }
        if let overshootToLog {
            EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) \(overshootToLog / 1024 / 1024)MB delivered AFTER the backpressure end; the cancel is not stopping this transport", category: .demux)
        }
        if let firstDataMs {
            if firstDataMs > 2000 { EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) first data after \(Int(firstDataMs))ms", category: .demux) }
            else {
                #if DEBUG
                EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) first data after \(Int(firstDataMs))ms", category: .demux)
                #endif
            }
        }
    }
    fileprivate func persistentReceivedResponse(_ http: HTTPURLResponse, respondedBy: URL?, generation: Int) -> Bool {
        let status = http.statusCode
        var isOK = status == 200 || status == 206, retryAfter: TimeInterval = 0
        if Self.isRateLimitStatus(status) {
            retryAfter = Self.parseRetryAfter(http)
            noteOriginRefusal(status: status, retryAfter: retryAfter > 0 ? retryAfter : nil, respondedBy: respondedBy)
        }
        let (headerMs, sentRevision, rangeIgnoredAtOpen, latchedJoinShape, requestedOffset, isCurrent):
            (Double?, UInt64?, Bool, Bool, Int64, Bool) = winCond.withLock {
            guard generation == connGeneration else { return (nil, nil, false, false, 0, false) }
            connStatus = status; connRetryAfter = retryAfter
            let rev = connHeaderRevision, hMs = Self.elapsedMs(since: connStartedAt), reqOff = connRequestedOffset
            if isLive, Self.isLiveTextNoticeCandidate(http) {
                connTextNotice = (generation, Data()); connTextNoticeLength = http.expectedContentLength
                connTextNoticeRetryAfter = Self.parseRetryAfter(http)
            }
            var ignored = false
            if !isLive, rangeVerdictPending,
               Self.rangeAnswer(http, requestedStart: reqOff, requestedEnd: connRangeEnd) == .ignored {
                ignored = true; rangeIgnoredAtOpenLength = http.expectedContentLength
            }
            var joined = false
            if isLive, status == 416, reqOff > 0, !liveOffsetsUnsatisfiable { liveOffsetsUnsatisfiable = true; joined = true }
            if !isLive, let adopted = adoptedWarmSize, let total = Self.sizeFromResponse(http, requestedOffset: reqOff), total != adopted {
                EngineLog.emitLazy("[AVIOReader] \(label) the warm said \(adopted)B, this connection says \(total)B; dropping the prewarmed bytes (#551)", category: .demux)
                headSpan = Data(); headSpanCheckTail = nil; tailSpan = nil; fileSize = 0; adoptedWarmSize = nil
                if let sourceIdentity { SourceIndexCache.shared.remove(sourceIdentity) }
            }
            if isOK, openContentType == nil { openContentType = http.value(forHTTPHeaderField: "Content-Type") }
            if !isLive, fileSize <= 0, !ignored, let total = Self.sizeFromResponse(http, requestedOffset: reqOff) {
                fileSize = total; dropTailSpanOffSizeLocked()
                SourceContentLengthCache.store(total, for: url)
                #if DEBUG
                EngineLog.emitLazy("[AVIOReader] File size: \(total) bytes (data connection)", category: .demux)
                #endif
            }
            return (hMs, rev, ignored, joined, reqOff, true)
        }
        if let headerMs, headerMs > 2000 { EngineLog.emitLazy("[AVIOReader] gen=\(generation) response headers after \(Int(headerMs))ms status=\(status)", category: .demux) }
        if let sentRevision, Self.isCredentialRefusalStatus(status) { requestHeaderStore?.noteCredentialRefusal(status: status, revision: sentRevision) }
        if latchedJoinShape { EngineLog.emitLazy("[AVIOReader] \(label) live origin rejected offset \(requestedOffset) (416); requesting the stream as a join from here", category: .demux) }
        if status == 200 && requestedOffset > 0 && !isLive {
            EngineLog.emitLazy("[AVIOReader] server ignored Range (200 for offset \(requestedOffset)); rejecting body", category: .demux)
            isOK = false
        }
        if rangeIgnoredAtOpen {
            EngineLog.emitLazy("[AVIOReader] \(label) origin answered the ranged open with a 200 (Content-Length \(http.expectedContentLength)); hanging up at the head (audit DMX-101)", category: .demux)
            isOK = false
        }
        if isOK, !isLive, isCurrent, let served = Self.misplacedRangeStart(http, requestedOffset: requestedOffset) {
            EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) 206 starts at \(served), not the requested \(requestedOffset); rejecting body (audit DMX-5)", category: .demux)
            isOK = false
        }
        if isOK { recordResolvedURL(respondedBy); return true }
        if status != 200 {
            EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) rejected response status=\(status) at offset \(requestedOffset)\(respondingTargetDescription(respondedBy))\(retryAfter > 0 ? " retryAfter=\(Int(retryAfter))s" : "")", category: .demux)
        }
        if Self.isResolvedExpiryStatus(status) { invalidateResolvedURL() }
        else if Self.isResolvedHardServerError(status) { invalidateResolvedURL(reason: "hard \(status) from pinned URL") }
        return false
    }
    private func settleTextNotice(_ body: Data, generation: Int) {
        let bytes = [UInt8](body)
        guard Self.isConnectionRefusalNotice(bytes) else {
            if !body.isEmpty { appendPersistentData(body, generation: generation) }
            return
        }
        let settled: (TimeInterval, (any PersistentTransfer)?)? = winCond.withLock {
            guard generation == connGeneration, !isFullyClosed else { return nil }
            let retry = connTextNoticeRetryAfter
            connStatus = 509; connRetryAfter = retry; connEndedByTextNotice = true; connEnded = true
            let xfer = activeTransfer; activeTransfer = nil; winCond.broadcast()
            return (retry, xfer)
        }
        guard let (retryAfter, transfer) = settled else { return }
        EngineLog.emitLazy("[AVIOReader] \(label) gen=\(generation) live origin answered 2xx with a \(bytes.count) B text notice (\"\(Self.noticeExcerpt(bytes))\"); taking it as a connection-cap refusal, status=509 (AE#925)", category: .demux)
        noteOriginRefusal(status: 509, retryAfter: retryAfter > 0 ? retryAfter : nil)
        teardownTransfer(transfer)
    }
    fileprivate func persistentConnectionEnded(error: Error?, generation: Int) {
        if let held = winCond.withLock({ takeTextNoticeLocked(generation: generation) }), !held.isEmpty {
            settleTextNotice(held, generation: generation)
        }
        let (isCurrentGen, deliberateEnd, windowAhead) = winCond.withLock { () -> (Bool, Bool, Int) in
            let current = generation == connGeneration
            if current {
                connURLFailureCode = SourceNetworkDiagnostics.urlErrorCode(error)
                recordTransportFailure(error)
                if error == nil, !connEnded { connCompletedBySource = true }
                connEnded = true; activeTransfer = nil
            }
            let deliberate = current && (connEndedByBackpressure || connEndedAtRangeEnd || connEndedByTextNotice)
            if current, connFirstDataSeen, !deliberate, let error, (error as? URLError)?.code != .cancelled {
                lastDeliveringConnCut = true
            }
            let ahead = current ? windowAheadLocked() : 0
            winCond.broadcast()
            return (current, deliberate, ahead)
        }
        if let error, !(deliberateEnd && (error as? URLError)?.code == .cancelled) {
            EngineLog.emitLazy("[AVIOReader] \(label) conn gen=\(generation) ended with error: \(error.localizedDescription)", category: .demux)
            noteTransportSecurityFailure(error)
        }
        if isCurrentGen && isLive {
            EngineLog.emitLazy("[AVIOReader] \(label) live source: connection ended gen=\(generation) buffered=\(windowAhead / 1024)KB; reconnect will fire when buffer drains", category: .demux)
        }
    }
    private static func parseRetryAfter(_ http: HTTPURLResponse) -> TimeInterval {
        guard let raw = http.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)) else { return 0 }
        return min(max(seconds, 0), 15)
    }

    // MARK: - Seek & Forward-Only Streaming
    func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence == AVSEEK_SIZE {
            return (fileSize <= 0 && originIgnoresRange) ? streamLock.withLock { streamExpectedBytes } : fileSize
        }
        let newPos: Int64
        switch whence {
        case SEEK_SET: newPos = offset
        case SEEK_CUR: newPos = (usePersistentReader ? winCond.withLock { position } : position) + offset
        case SEEK_END: guard fileSize >= 0 else { return -1 }; newPos = fileSize + offset
        default: return -1
        }
        if usePersistentReader {
            winCond.withLock { position = newPos; winCond.broadcast() }
        } else if !isStreaming {
            position = newPos
            bufferLock.withLock {
                if position < currentOffset || position >= currentOffset + Int64(currentBuffer.count) {
                    currentBuffer = Data(); currentOffset = position
                }
            }
        } else {
            if newPos < streamLock.withLock({ streamBytesRead }) { return -1 }
            position = newPos
        }
        return newPos
    }
    private func resumeSuspendedStreamTask() {
        let toResume: URLSessionDataTask? = streamLock.withLock {
            guard streamingTaskSuspended else { return nil }
            streamingTaskSuspended = false; return streamingTask
        }
        toResume?.resume()
    }
    private func readStreaming(into buf: UnsafeMutablePointer<UInt8>, size: Int32) -> Int32 {
        let requestSize = Int(size)
        var totalRead = 0
        while totalRead < requestSize {
            let (posInBuf, avail, ended) = streamLock.withLock { () -> (Int, Int, Bool) in
                let p = Int(position - streamBytesRead); return (p, streamBuffer.count - p, streamEnded)
            }
            if avail > 0 && posInBuf >= 0 {
                let toCopy = min(avail, requestSize - totalRead)
                let toResume: URLSessionDataTask? = streamLock.withLock {
                    streamBuffer.copyBytes(to: buf.advanced(by: totalRead), from: posInBuf, count: toCopy)
                    let consumed = Int(position + Int64(toCopy) - streamBytesRead)
                    if consumed > Self.streamTrimThreshold {
                        let trim = consumed - Self.streamTrimThreshold
                        streamBuffer.dropFirst(trim); streamBytesRead += Int64(trim)
                    }
                    guard streamingTaskSuspended, streamBuffer.count < streamLowWater else { return nil }
                    streamingTaskSuspended = false; return streamingTask
                }
                position += Int64(toCopy); totalRead += toCopy
                toResume?.resume()
                if isLive { break }
            } else if ended {
                break
            } else {
                resumeSuspendedStreamTask()
                if streamDataReady.wait(timeout: .now() + streamIdleTimeout) == .timedOut { break }
            }
        }
        if totalRead > 0 { return Int32(totalRead) }
        let (refused, ended, failed, cause, received, expected) = streamLock.withLock {
            (streamRefusedStatus, streamEnded, streamFailed, streamFailureCause,
             streamBytesRead + Int64(streamBuffer.count), streamExpectedBytes)
        }
        if refused != 0 {
            EngineLog.emitLazy("[AVIOReader] \(label) streaming GET refused status=\(refused) after open; reporting EIO", category: .demux)
            return FFmpegErr.eio
        }
        if !ended || failed || (expected > 0 && received < expected) {
            EngineLog.emitLazy("[AVIOReader] \(label) stream \(!ended ? "stalled out" : failed ? "failed" : "ended short") at \(received)\(expected > 0 ? "/\(expected)" : "") bytes\(cause.map { " (\($0))" } ?? ""); reporting EIO", category: .demux)
            return FFmpegErr.eio
        }
        return FFmpegErr.eof
    }
    private func startStreamingDownload() { prefetchQueue.async { [weak self] in self?.streamDownloadSync() } }
    private func streamDownloadSync() {
        var request = URLRequest(engineURL: url)
        request.timeoutInterval = 0
        applyExtraHeaders(&request)
        let streamTicket: OriginRequestBudget.Ticket?
        do { streamTicket = try requestTicket(for: request.url ?? url, label: "\(label) stream", timeout: Self.pumpSlotWaitSeconds) }
        catch { streamLock.withLock { streamEnded = true }; streamDataReady.signal(); return }
        let lease = OriginRequestBudget.Lease(streamTicket)
        defer { lease.release() }
        let semaphore = DispatchSemaphore(value: 0)
        let xfer = StreamingHTTPTransfer(
            role: .streaming, diagnosticContext: diagnosticContext, extraHeaders: headers(for: request.url),
            onResponse: { [weak self] dataTask, response in
                guard let self else { return .cancel }
                if let http = response as? HTTPURLResponse, http.statusCode != 200, http.statusCode != 206 {
                    let s = http.statusCode
                    self.streamLock.withLock { self.streamRefusedStatus = s }
                    if Self.isRateLimitStatus(s) { self.noteOriginRefusal(status: s, respondedBy: dataTask.currentRequest?.url ?? http.url) }
                    EngineLog.emitLazy("[AVIOReader] \(self.label) streaming GET refused status=\(s); hanging up at the header", category: .demux)
                    return .cancel
                }
                if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    self.noteOpenResponseContentType(http.value(forHTTPHeaderField: "Content-Type"))
                }
                if response.expectedContentLength > 0 { self.streamLock.withLock { self.streamExpectedBytes = response.expectedContentLength } }
                return .allow
            },
            onData: { [weak self] _, data in
                guard let self, !self.isClosed else { return }
                let (toCancel, toSuspend): (URLSessionDataTask?, URLSessionDataTask?) = self.streamLock.withLock {
                    if self.streamFailed { return (nil, nil) }
                    if self.streamBuffer.isEmpty && self.streamBytesRead == 0 { self.clearRecordedTransportFailure() }
                    self.streamBuffer.append(data.withUnsafeBytes { Data($0) })
                    self.streamPeakBytes = max(self.streamPeakBytes, self.streamBuffer.count)
                    if self.streamBuffer.count > self.streamHardCap {
                        self.streamFailed = true; self.streamFailureCause = .originIgnoresFlowControl
                        return (self.streamingTask, nil)
                    }
                    if !self.streamingTaskSuspended, self.streamBuffer.count > self.streamHighWater {
                        self.streamingTaskSuspended = true; return (nil, self.streamingTask)
                    }
                    return (nil, nil)
                }
                if let toCancel {
                    EngineLog.emitLazy("[AVIOReader] \(self.label) streaming buffer passed \(self.streamHardCap / 1024)KB with the transfer suspended: the origin ignores flow control, so the source is ended here to keep memory bounded and the read will fail (audit DMX-7, DMX-107)", category: .demux)
                    toCancel.cancel()
                } else {
                    toSuspend?.suspend()
                }
                self.addBytesFetched(data.count)
                self.streamDataReady.signal()
            },
            onComplete: { [weak self] _, error in
                lease.release()
                guard let self else { semaphore.signal(); return }
                #if DEBUG
                if let error { EngineLog.emitLazy("[AVIOReader] Stream error: \(error.localizedDescription)", category: .demux) }
                #endif
                self.streamLock.withLock {
                    self.streamURLFailureCode = SourceNetworkDiagnostics.urlErrorCode(error)
                    self.recordTransportFailure(error)
                    if error != nil, !self.isClosed { self.streamFailed = true }
                    self.streamEnded = true
                }
                self.streamDataReady.signal(); semaphore.signal()
            })
        let streamSession = URLSession(configuration: Self.makeSessionConfig(longLived: true),
                                       delegate: EngineTLS.sessionDelegate, delegateQueue: Self.makePlaybackDelegateQueue())
        let task = xfer.attach(to: streamSession.dataTask(with: request))
        streamLock.withLock { streamingSession = streamSession; streamingTask = task }
        task.resume()
        if isClosed { task.cancel() }
        semaphore.wait()
        streamLock.withLock { streamingSession = nil; streamingTask = nil }
        streamSession.invalidateAndCancel()
    }

    // MARK: - Sessions, Probes & Seekable Network
    static func makePlaybackDelegateQueue() -> OperationQueue {
        let q = OperationQueue()
        q.name = "aether.avio.callbacks"; q.qualityOfService = .userInitiated; q.maxConcurrentOperationCount = 1
        return q
    }
    private static let probeSession = EngineNetwork.SharedSession {
        let c = URLSessionConfiguration.default; c.urlCache = nil; c.timeoutIntervalForRequest = 20
        return URLSession(configuration: EngineNetwork.configure(c), delegate: EngineTLS.sessionDelegate, delegateQueue: makePlaybackDelegateQueue())
    }
    private static let chunkSession = EngineNetwork.SharedSession {
        URLSession(configuration: makeSessionConfig(), delegate: EngineTLS.sessionDelegate, delegateQueue: makePlaybackDelegateQueue())
    }
    private static let persistentSession = EngineNetwork.SharedSession {
        URLSession(configuration: makeSessionConfig(longLived: true), delegate: EngineTLS.sessionDelegate, delegateQueue: makePlaybackDelegateQueue())
    }
    private static let fragmentHeaderSession = EngineNetwork.SharedSession {
        let c = makeSessionConfig(); c.httpMaximumConnectionsPerHost = fragmentHeaderConnections
        return URLSession(configuration: c, delegate: EngineTLS.sessionDelegate, delegateQueue: makePlaybackDelegateQueue())
    }
    struct SharedSessions {
        let probe: EngineNetwork.Lease, chunk: EngineNetwork.Lease
        let persistent: EngineNetwork.Lease, fragmentHeader: EngineNetwork.Lease
        static func current() -> SharedSessions {
            SharedSessions(probe: AVIOReader.probeSession.lease(), chunk: AVIOReader.chunkSession.lease(),
                           persistent: AVIOReader.persistentSession.lease(), fragmentHeader: AVIOReader.fragmentHeaderSession.lease())
        }
    }
    private let sharedSessions = SharedSessions.current()
    /// How long opened connections are held for the load that will use them.
    private static let preconnectHoldSeconds: TimeInterval = 15
    /// Opens the connections a cold open uses at once: the pump's, its reposition's and the tail prefetch's.
    static func preconnect(to url: URL) {
        guard !preconnectDisabled else { return }
        let sessions = SharedSessions.current()
        for session in [sessions.persistent.session, sessions.persistent.session, sessions.chunk.session] {
            var request = URLRequest(engineURL: url)
            request.httpMethod = "HEAD"; request.timeoutInterval = 5
            session.dataTask(with: request) { _, _, _ in }.resume()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + preconnectHoldSeconds) {
            withExtendedLifetime(sessions) {}
        }
    }
    static func misplacedRangeStart(_ http: HTTPURLResponse, requestedOffset: Int64) -> Int64? {
        guard let served = contentRangeSpan(http) else { return nil }
        return served.start == requestedOffset ? nil : served.start
    }
    static func contentRangeSpan(_ http: HTTPURLResponse) -> (start: Int64, end: Int64?)? {
        guard http.statusCode == 206, let value = http.value(forHTTPHeaderField: "Content-Range"),
              let r = ContentRange(value) else { return nil }
        return (r.start, r.end)
    }
    enum RangeAnswer: Equatable { case honoured, overWide, misplaced(start: Int64), ignored, wholeFile, unjudged }
    static func rangeAnswer(_ http: HTTPURLResponse, requestedStart: Int64, requestedEnd: Int64?) -> RangeAnswer {
        switch http.statusCode {
        case 206:
            if let served = misplacedRangeStart(http, requestedOffset: requestedStart) { return .misplaced(start: served) }
            if let end = requestedEnd {
                if let servedEnd = contentRangeSpan(http)?.end, servedEnd > end { return .overWide }
                if http.expectedContentLength > end - requestedStart + 1 { return .overWide }
            }
            return .honoured
        case 200:
            guard requestedStart == 0, http.expectedContentLength > 0 else { return .ignored }
            return (requestedEnd.map { http.expectedContentLength > $0 + 1 } ?? false) ? .ignored : .wholeFile
        default: return .unjudged
        }
    }
    static func sizeFromResponse(_ http: HTTPURLResponse, requestedOffset: Int64) -> Int64? {
        if http.statusCode == 206 {
            guard let cr = http.value(forHTTPHeaderField: "Content-Range"),
                  let total = HTTPDiscIOReader.parseContentRangeTotal(cr), total > 0 else { return nil }
            return total
        }
        return ((200...299).contains(http.statusCode) && requestedOffset == 0 && http.expectedContentLength > 0)
            ? http.expectedContentLength : nil
    }
    private func resolveInitialFileSize() -> Int64 {
        let probed = probeFileSize()
        if probed > 0 { SourceContentLengthCache.store(probed, for: url); return probed }
        if let cached = SourceContentLengthCache.lookup(url), cached > 0 {
            EngineLog.emitLazy("[AVIOReader] size probe empty; reusing cached \(cached) bytes to keep seekability (#112)", category: .demux)
            return cached
        }
        return probed
    }
    private func probeFileSize() -> Int64 {
        let forms: [(method: String, range: String?)] = [("GET", "bytes=0-"), ("HEAD", nil), ("GET", "bytes=0-1")]
        if let probeControl {
            for f in forms {
                guard !probeControl.isStopped else { return -1 }
                if let size = runHeaderSizeProbe(targetURL: url, method: f.method, range: f.range,
                                                 budget: f.method == "HEAD" ? chunkRequestTimeout : min(25, chunkRequestTimeout),
                                                 scope: nil, requestTimeout: f.method == "HEAD" ? 5 : 20), size > 0 { return size }
            }
            return -1
        }
        let scope = SourceSizeProbeScope(timeout: min(sourceOpenPolicy.sizeProbeTimeout, chunkRequestTimeout))
        let serial = OriginRequestBudget.shared.requiresSerialRequests(url)
        EngineLog.emitLazy("[SourceOpen] reader=\(openDiagnosticID) phase=size-probes mode=\(serial ? "serial" : "staggered") budget=\(sourceOpenPolicy.sizeProbeTimeout)s", category: .demux)
        func spawn(_ body: @escaping @Sendable () -> Void) {
            scope.addWorker()
            Thread.detachNewThread { defer { scope.finishWorker() }; body() }
        }
        if serial {
            spawn { [self] in
                for (i, f) in forms.enumerated() where !scope.isStopped && !isClosed {
                    if let s = runHeaderSizeProbe(targetURL: requestURL(), method: f.method, range: f.range,
                                                  budget: scope.remaining / Double(forms.count - i), scope: scope), s > 0 {
                        scope.resolve(s); return
                    }
                }
            }
        } else {
            for (i, f) in forms.enumerated() {
                spawn { [self] in
                    guard scope.waitToStart(after: i == 0 ? 0 : Self.sizeProbeStaggerSeconds), !isClosed else { return }
                    if let s = runHeaderSizeProbe(targetURL: requestURL(), method: f.method, range: f.range, budget: scope.remaining, scope: scope) {
                        scope.resolve(s)
                    }
                }
            }
        }
        let size = scope.join { [weak self] in self?.isClosed ?? true }
        if size <= 0, !isClosed { EngineLog.emitLazy("[SourceOpen] reader=\(openDiagnosticID) phase=size-probes result=unresolved", category: .demux) }
        return size
    }
    private func runHeaderSizeProbe(
        targetURL: URL, method: String, range: String?, budget: TimeInterval,
        scope: SourceSizeProbeScope?, requestTimeout: TimeInterval = 20
    ) -> Int64? {
        let started = DispatchTime.now(), deadline = started + max(0, budget)
        func remaining() -> TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            let left = deadline.uptimeNanoseconds > now ? Double(deadline.uptimeNanoseconds - now) / 1_000_000_000 : 0
            return scope.map { min($0.remaining, left) } ?? left
        }
        var request = URLRequest(engineURL: targetURL)
        request.httpMethod = method
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        request.timeoutInterval = scope != nil ? max(0.001, remaining()) : requestTimeout
        applyExtraHeaders(&request)
        if scope != nil {
            EngineLog.emitLazy("[SourceOpen] reader=\(openDiagnosticID) phase=size-probe-start method=\(method) range=\(range ?? "none") budget=\(budget)s", category: .demux)
        }
        let ticket: OriginRequestBudget.Ticket?
        do {
            ticket = try requestTicket(
                for: request.url ?? url,
                label: scope != nil ? "\(label)#\(openDiagnosticID) size-\(method)-\(range ?? "none")" : "\(label) size probe",
                timeout: scope != nil ? min(Self.shortFetchSlotWaitSeconds, remaining()) : Self.shortFetchSlotWaitSeconds,
                shouldAbort: scope.map { s in { s.isStopped || remaining() <= 0 } }, requireGranted: scope != nil)
        } catch {
            if scope != nil { EngineLog.emitLazy("[SourceOpen] reader=\(openDiagnosticID) phase=size-probe-stop method=\(method) range=\(range ?? "none") reason=slot-unavailable-or-cancelled", category: .demux) }
            return nil
        }
        let lease = OriginRequestBudget.Lease(ticket)
        defer { lease.release() }
        if let scope {
            guard !scope.isStopped, !isClosed, remaining() > 0 else { return nil }
            request.timeoutInterval = max(0.001, remaining())
        }
        final class ProbeState: @unchecked Sendable { var totalSize: Int64?; var statusCode = 0; var result: BoundedHTTPFetch.Result? }
        let state = ProbeState(), sem = DispatchSemaphore(value: 0)
        let fetch = BoundedHTTPFetch(
            limitPolicy: .headerOnly, role: .probe, diagnosticContext: diagnosticContext, extraHeaders: headers(for: request.url),
            onResponse: { [weak self] dataTask, response in
                guard let http = response as? HTTPURLResponse else { return .cancel() }
                state.statusCode = http.statusCode
                if (200...299).contains(http.statusCode), let resolved = dataTask.currentRequest?.url, scope?.isStopped != true {
                    self?.recordResolvedURL(resolved)
                }
                state.totalSize = Self.sizeFromResponse(http, requestedOffset: 0)
                return .allow()
            })
        let session = scope != nil ? sharedSessions.probe.session : (probeRequestSession ?? sharedSessions.probe.session)
        let task = fetch.attach(request: request, session: session) { [weak self] result in
            state.result = result; self?.noteRateLimitedResponse(result.httpResponse); lease.release(); sem.signal()
        }
        if let scope { guard scope.resume(task) else { task.cancel(); return nil } } else { task.resume() }
        defer { scope?.remove(task) }
        let outcome = Self.awaitSignal(sem, budget: scope != nil ? remaining() : budget, pollInterval: scope != nil ? 0.05 : 0.1) {
            [weak self] in (scope?.isStopped ?? false) || (self?.isClosed ?? true)
        }
        let size: Int64?, status: Int
        if outcome == .signaled {
            size = state.totalSize; status = state.statusCode
            noteTransportSecurityFailure(state.result?.error)
            if scope == nil, size == nil { EngineLog.emitLazy("[AVIOReader] Range probe (\(range ?? method)) didn't yield a size", category: .demux, level: .verbose) }
        } else {
            task.cancel()
            if scope == nil {
                finishCancelledProbeRequest(sem)
                EngineLog.emitLazy("[AVIOReader] Range probe (\(range ?? method)) timed out", category: .demux, level: .verbose)
            }
            size = nil; status = 0
        }
        if scope != nil {
            EngineLog.emitLazy("[SourceOpen] reader=\(openDiagnosticID) phase=size-probe method=\(method) range=\(range ?? "none") slot_ms=\(Int(ticket?.waitedMs ?? 0)) total_ms=\(Int(Self.elapsedMs(since: started))) status=\(status) size=\(size ?? -1) outcome=\(outcome)", category: .demux)
        }
        return size
    }
    func setRangeSizeCap(_ bytes: Int?) { rangeCapLock.withLock { rangeCap = bytes } }
    var seekableRangeSize: Int {
        rangeCapLock.withLock { rangeCap.map { min(chunkSize, max(Int(Self.avioBufferSize), $0)) } ?? chunkSize }
    }
    private func fetchChunk(from offset: Int64, size: Int) -> Data? {
        fetchChunkAttempt(from: offset, size: size, forceSource: false)
            ?? (cachedResolvedURL() != nil ? fetchChunkAttempt(from: offset, size: size, forceSource: true) : nil)
    }
    private func fetchChunkAttempt(from offset: Int64, size: Int, forceSource: Bool) -> Data? {
        let usingCachedURL = !forceSource && cachedResolvedURL() != nil
        var request = URLRequest(engineURL: forceSource ? url : requestURL())
        request.setValue("bytes=\(offset)-\(offset + Int64(size) - 1)", forHTTPHeaderField: "Range")
        request.timeoutInterval = min(15, chunkRequestTimeout)
        applyExtraHeaders(&request)
        var lastError: Error?
        for attempt in 0..<chunkMaxRetries {
            do {
                let budget = probeRangeGrowth?.budget(for: size, base: chunkRequestTimeout) ?? chunkRequestTimeout
                let (data, response) = try syncRequest(request, budget: budget)
                if let http = response as? HTTPURLResponse {
                    let s = http.statusCode
                    if s != 200 && s != 206 {
                        if usingCachedURL && Self.isResolvedExpiryStatus(s) { invalidateResolvedURL() }
                        EngineLog.emitLazy("[AVIOReader] chunk fetch got HTTP \(s) at offset \(offset)\(usingCachedURL ? " (cached URL, will retry source)" : "")", category: .demux, level: .verbose)
                        return nil
                    }
                    if s == 200 && offset > 0 && !isLive {
                        EngineLog.emitLazy("[AVIOReader] server ignored Range (200 for offset \(offset)); rejecting chunk", category: .demux)
                        return nil
                    }
                    if !isLive, let served = Self.misplacedRangeStart(http, requestedOffset: offset) {
                        EngineLog.emitLazy("[AVIOReader] chunk fetch: 206 starts at \(served), not \(offset); rejecting (audit DMX-5)", category: .demux)
                        return nil
                    }
                    if !isLive { noteOpenResponseContentType(http.value(forHTTPHeaderField: "Content-Type")) }
                }
                addBytesFetched(data.count); return data
            } catch {
                if isClosed || isPastReadDeadline { return nil }
                lastError = error
                if attempt < chunkMaxRetries - 1 { Thread.sleep(forTimeInterval: Double(1 << attempt) * 0.5) }
            }
        }
        EngineLog.emitLazy("[AVIOReader] Fetch failed after \(chunkMaxRetries) retries at offset \(offset): \(lastError?.localizedDescription ?? "?")", category: .demux, level: .verbose)
        return nil
    }
    enum WaitOutcome: Equatable { case signaled, timedOut, aborted }
    static func awaitSignal(_ sem: DispatchSemaphore, budget: TimeInterval, pollInterval: TimeInterval = 0.1, shouldAbort: () -> Bool) -> WaitOutcome {
        let deadline = Date(timeIntervalSinceNow: budget)
        while true {
            if shouldAbort() { return .aborted }
            let now = Date()
            if now >= deadline { return .timedOut }
            if sem.wait(timeout: .now() + max(0.001, min(pollInterval, deadline.timeIntervalSince(now)))) == .success { return .signaled }
        }
    }
    static func expectedBodyBytes(for request: URLRequest) -> Int? {
        if request.httpMethod?.uppercased() == "HEAD" { return 0 }
        return request.value(forHTTPHeaderField: "Range").flatMap(boundedRangeSpan)
    }
    static func boundedRangeSpan(_ headerValue: String) -> Int? {
        let spec = headerValue.trimmingCharacters(in: .whitespaces)
        guard spec.lowercased().hasPrefix("bytes=") else { return nil }
        let set = spec.dropFirst("bytes=".count)
        guard !set.contains(",") else { return nil }
        let parts = set.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let lo = Int64(parts[0]), let hi = Int64(parts[1]), lo >= 0, hi >= lo else { return nil }
        let span = hi - lo + 1
        return span <= Int64(Int.max) ? Int(span) : nil
    }
    static func bodyReservation(declaredLength: Int64, limit: Int?) -> Int {
        guard declaredLength > 0 else { return 0 }
        let ceiling = Int64(limit ?? maxBodyReserve)
        return ceiling > 0 ? Int(min(declaredLength, ceiling)) : 0
    }
    func requestTicket(
        for url: URL, label: String, timeout: TimeInterval, shouldAbort: (() -> Bool)? = nil, requireGranted: Bool = false
    ) throws -> OriginRequestBudget.Ticket? {
        guard let probeControl else {
            let ticket = OriginRequestBudget.shared.acquire(
                for: url, label: label, timeout: timeout, allowOvercommit: !requireGranted,
                shouldAbort: { [weak self] in (self?.isClosed ?? true) || (shouldAbort?() ?? false) })
            if isClosed || (shouldAbort?() ?? false) || (requireGranted && ticket?.granted != true) {
                OriginRequestBudget.shared.release(ticket); throw CancellationError()
            }
            return ticket
        }
        guard !isClosed else { throw CancellationError() }
        try probeControl.check()
        let slotWait = probeControl.remainingTime.map { min(timeout, $0) } ?? timeout
        guard let ticket = OriginRequestBudget.shared.acquire(for: url, label: label, timeout: slotWait) else {
            probeControl.stop(ProbeError.sourceBusy); throw ProbeError.sourceBusy
        }
        do { try probeControl.check() } catch { OriginRequestBudget.shared.release(ticket); throw error }
        return ticket
    }
    func finishProbeTransfers() { precondition(probeControl != nil); prefetchQueue.sync {} }
    private func finishCancelledProbeRequest(_ completion: DispatchSemaphore) {
        guard probeControl != nil else { return }
        probeDrainLock.withLock { drainingProbeRequest = true }
        defer { probeDrainLock.withLock { drainingProbeRequest = false } }
        completion.wait()
    }
    private func syncRequest(
        _ request: URLRequest, budget: TimeInterval = 35, slotLabel: String = "fetch",
        slotWait: TimeInterval = AVIOReader.shortFetchSlotWaitSeconds, session: URLSession? = nil
    ) throws -> (Data, URLResponse) {
        let ticket = try requestTicket(for: request.url ?? url, label: "\(label) \(slotLabel)", timeout: slotWait)
        let lease = OriginRequestBudget.Lease(ticket)
        defer { lease.release() }
        let bodyLimit = Self.expectedBodyBytes(for: request)
        let fetch = BoundedHTTPFetch(
            limitPolicy: bodyLimit.map { .clamp($0, cancelOnOvershoot: true) } ?? .unbounded,
            role: .chunkFetch, diagnosticContext: diagnosticContext, extraHeaders: headers(for: request.url),
            forceCopyChunks: true,
            onResponse: { [weak self] dataTask, response in
                guard let http = response as? HTTPURLResponse else { return .allow() }
                let reserve = AVIOReader.bodyReservation(declaredLength: http.expectedContentLength, limit: bodyLimit)
                if let self {
                    self.peakBodyReserveLock.withLock { self.peakBodyReserve = max(self.peakBodyReserve, reserve) }
                    if (http.statusCode == 200 || http.statusCode == 206), let resolved = dataTask.currentRequest?.url {
                        self.recordResolvedURL(resolved)
                    }
                }
                return .allow(reserve: reserve)
            })
        guard let result = fetch.runBlocking(
            request: request, session: probeRequestSession ?? session ?? sharedSessions.chunk.session,
            timeout: budget,
            shouldAbort: { [weak self] in self?.isClosed == true || self?.readDeadlinePassedOrAborted == true },
            onResult: { [weak self] r in self?.noteRateLimitedResponse(r.httpResponse); lease.release() },
            onCancelDrain: { [weak self] sem in self?.finishCancelledProbeRequest(sem) })
        else { throw AVIOReaderError.requestTimeout }
        if let err = result.error, !result.truncated { noteTransportSecurityFailure(err); throw err }
        guard let response = result.response else { throw AVIOReaderError.noResponse }
        if result.truncated {
            EngineLog.emitLazy("[AVIOReader] response body ran past the requested range; kept \(result.data.count) bytes and hung up (origin ignored Range?)", category: .demux, level: .verbose)
        }
        return (result.data, response)
    }
}

// MARK: - HeldSourceConnectionDelegate (#377)

extension AVIOReader: HeldSourceConnectionDelegate {
    func heldConnection(_ connection: HeldSourceConnection, didReceive response: HTTPURLResponse, from url: URL) -> Bool {
        persistentReceivedResponse(response, respondedBy: url, generation: connection.generation)
    }
    func heldConnection(_ connection: HeldSourceConnection, didReceive data: Data) {
        appendPersistentData(data, generation: connection.generation)
    }
    func heldConnectionPullBudget(_ connection: HeldSourceConnection) -> Int {
        var budget = 0, pausedEndAhead: Int?, pauseDeadline: Date?, rearmWatchdog = false
        winCond.withLock {
            defer { if heldPullParkedGeneration == connection.generation { heldPullParkedGeneration = nil } }
            while connection.generation == connGeneration && !connEnded && !isClosed {
                let ahead = windowAheadLocked(), room = heldRoomLocked()
                if room >= Self.heldPullSlack {
                    budget = min(room, Self.heldMaxPullBytes)
                    lastDeliveryAt = DispatchTime.now()
                    trickleSamples = [(lastDeliveryAt, genDeliveredBytes)]
                    forwardWaitSince = nil
                    if deliveryGapWatchdogParked { deliveryGapWatchdogParked = false; rearmWatchdog = true }
                    break
                }
                if playIntentProvider?() == true {
                    pauseDeadline = nil
                    let poll = min(Self.heldPlayIntentPollSeconds, max(0.5, heldPausedBudgetSeconds * 0.25))
                    heldPullParkedGeneration = connection.generation
                    _ = winCond.wait(until: Date().addingTimeInterval(poll))
                    if heldPullParkedGeneration == connection.generation { heldPullParkedGeneration = nil }
                    continue
                }
                let deadline = pauseDeadline ?? Date().addingTimeInterval(heldPausedBudgetSeconds)
                pauseDeadline = deadline
                if Date() >= deadline {
                    connEndedByBackpressure = true; connEnded = true; activeTransfer = nil
                    pausedEndAhead = ahead; winCond.broadcast(); break
                }
                heldPullParkedGeneration = connection.generation
                _ = winCond.wait(until: deadline)
                if heldPullParkedGeneration == connection.generation { heldPullParkedGeneration = nil }
            }
        }
        if rearmWatchdog { armDeliveryGapWatchdog(generation: connection.generation, after: connStallTimeout) }
        if let pausedEndAhead {
            EngineLog.emitLazy("[AVIOReader] \(label) held connection paused for \(Int(heldPausedBudgetSeconds))s with \(pausedEndAhead / 1024 / 1024)MB ahead; ending it, will re-request at the frontier when playback resumes", category: .demux)
        }
        return budget
    }
    func heldConnection(_ connection: HeldSourceConnection, didEndWith error: Error?) {
        connection.releaseOriginTicket()
        persistentConnectionEnded(error: error, generation: connection.generation)
    }
}

// MARK: - FragmentHeaderShare, DetourBlockCache & SuffixRangeSupport

final class FragmentHeaderShare: @unchecked Sendable {
    static let shared = FragmentHeaderShare()
    static let byteCap = 8 * 1024 * 1024
    static let retentionSeconds: Double = 60
    private let lock = NSLock()
    private var key: String?, generation = 0, starts: [Int64] = [], blocks: [Data] = [], bytes = 0
    func publish(key: String, start: Int64, block: Data) {
        lock.withLock {
            if self.key != key {
                self.key = key; starts = []; blocks = []; bytes = 0; generation &+= 1
                let expiring = generation
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.retentionSeconds) { [weak self] in
                    self?.drop(generation: expiring)
                }
            }
            guard bytes + block.count <= Self.byteCap else { return }
            var lo = 0, hi = starts.count
            while lo < hi { let mid = (lo + hi) / 2; if starts[mid] < start { lo = mid + 1 } else { hi = mid } }
            if lo < starts.count, starts[lo] == start { return }
            starts.insert(start, at: lo); blocks.insert(block, at: lo); bytes += block.count
        }
    }
    func serve(key: String, into dst: UnsafeMutablePointer<UInt8>, maxLen: Int, at offset: Int64) -> Int? {
        lock.withLock {
            guard self.key == key, maxLen > 0 else { return nil }
            var lo = 0, hi = starts.count
            while lo < hi { let mid = (lo + hi) / 2; if starts[mid] <= offset { lo = mid + 1 } else { hi = mid } }
            guard lo > 0 else { return nil }
            let n = AVIOReader.copySlice(from: blocks[lo - 1], offset: Int(offset - starts[lo - 1]), into: dst, maxLen: maxLen)
            return n > 0 ? n : nil
        }
    }
    func drop(key: String) { lock.withLock { guard self.key == key else { return }; clearLocked() } }
    func drop(generation expiring: Int) { lock.withLock { guard generation == expiring, key != nil else { return }; clearLocked() } }
    private func clearLocked() { key = nil; starts = []; blocks = []; bytes = 0 }
    var heldBytes: Int { lock.withLock { bytes } }
    var currentGeneration: Int { lock.withLock { generation } }
}

final class DetourBlockCache: @unchecked Sendable {
    private let lock = NSLock()
    private var blocks: [Int64: Data] = [:], lru: [Int64] = [], lastHit: [Int64: TimeInterval] = [:], evictedForCapacity: [Int64] = []
    private let maxBlocks: Int, ceilingBlocks: Int, now: @Sendable () -> TimeInterval
    private var currentCapacity: Int
    let blockSize: Int
    init(blockSize: Int, maxBlocks: Int, ceilingBlocks: Int? = nil,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.blockSize = blockSize; self.maxBlocks = maxBlocks
        self.ceilingBlocks = max(maxBlocks, ceilingBlocks ?? maxBlocks)
        self.currentCapacity = maxBlocks; self.now = now
    }
    var capacity: Int { lock.withLock { currentCapacity } }
    var residentCount: Int { lock.withLock { blocks.count } }
    func block(_ idx: Int64) -> Data? {
        lock.withLock {
            guard let data = blocks[idx] else { return nil }
            if let i = lru.firstIndex(of: idx) { lru.remove(at: i); lru.append(idx) }
            lastHit[idx] = now()
            return data
        }
    }
    func insert(_ idx: Int64, _ data: Data) {
        lock.withLock {
            if blocks[idx] == nil {
                if let i = evictedForCapacity.firstIndex(of: idx) {
                    let outrun = evictedForCapacity.count - i
                    evictedForCapacity.remove(at: i)
                    if currentCapacity + outrun <= ceilingBlocks { currentCapacity += 1 }
                }
                lru.append(idx)
            }
            blocks[idx] = data; lastHit[idx] = now()
            while lru.count > currentCapacity {
                let evicted = lru.removeFirst()
                blocks.removeValue(forKey: evicted); lastHit[evicted] = nil
                evictedForCapacity.append(evicted)
                if evictedForCapacity.count > ceilingBlocks { evictedForCapacity.removeFirst() }
            }
        }
    }
    @discardableResult
    func evictIdle(olderThan seconds: TimeInterval) -> Int {
        lock.withLock {
            let cutoff = now() - seconds, idle = lru.filter { (lastHit[$0] ?? 0) < cutoff }
            guard !idle.isEmpty else { return 0 }
            let gone = Set(idle)
            lru.removeAll { gone.contains($0) }
            for idx in idle { blocks.removeValue(forKey: idx); lastHit[idx] = nil }
            currentCapacity = max(maxBlocks, min(currentCapacity, lru.count))
            return idle.count
        }
    }
    func clear() {
        lock.withLock {
            blocks.removeAll(); lru.removeAll(); lastHit.removeAll(); evictedForCapacity.removeAll()
            currentCapacity = maxBlocks
        }
    }
    func serveCached(into dst: UnsafeMutablePointer<UInt8>, maxLen: Int, at offset: Int64) -> Int? {
        guard maxLen > 0, offset >= 0 else { return nil }
        let idx = offset / Int64(blockSize)
        guard let blk = block(idx) else { return nil }
        let n = AVIOReader.copySlice(from: blk, offset: Int(offset - idx * Int64(blockSize)), into: dst, maxLen: maxLen)
        return n > 0 ? n : nil
    }
}

final class SuffixRangeSupport: @unchecked Sendable {
    static let shared = SuffixRangeSupport()
    private static let transportFailuresBeforeDenying = 2
    private let lock = NSLock()
    private var denied: [String: String] = [:], transportFailures: [String: Int] = [:]
    static func originKey(for url: URL) -> String? {
        guard let rawHost = url.host, !rawHost.isEmpty else { return nil }
        let scheme = (url.scheme ?? "http").lowercased(), host = rawHost.lowercased()
        let port = url.port.flatMap { ((scheme == "http" && $0 == 80) || (scheme == "https" && $0 == 443)) ? nil : $0 }
        return "\(scheme)://\(host):\(port.map(String.init) ?? "-")"
    }
    func denialReason(for url: URL) -> String? { Self.originKey(for: url).flatMap { k in lock.withLock { denied[k] } } }
    func noteDeclined(_ url: URL, reason: String) { if let k = Self.originKey(for: url) { lock.withLock { denied[k] = reason } } }
    func noteServed(_ url: URL) { if let k = Self.originKey(for: url) { lock.withLock { transportFailures[k] = nil } } }
    func resetForTesting() { lock.withLock { denied.removeAll(); transportFailures.removeAll() } }
    @discardableResult
    func noteTransportFailure(_ url: URL, reason: String) -> Bool {
        guard let k = Self.originKey(for: url) else { return false }
        return lock.withLock {
            guard denied[k] == nil else { return false }
            let count = (transportFailures[k] ?? 0) + 1; transportFailures[k] = count
            guard count >= Self.transportFailuresBeforeDenying else { return false }
            denied[k] = reason; return true
        }
    }
}

// MARK: - C Callbacks & Errors
private func readCallback(opaque: UnsafeMutableRawPointer?, buf: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
    guard let opaque, let buf else { return -1 }
    return Unmanaged<AVIOReader>.fromOpaque(opaque).takeUnretainedValue().read(into: buf, size: size)
}
private func seekCallback(opaque: UnsafeMutableRawPointer?, offset: Int64, whence: Int32) -> Int64 {
    guard let opaque else { return -1 }
    return Unmanaged<AVIOReader>.fromOpaque(opaque).takeUnretainedValue().seek(offset: offset, whence: whence)
}

enum AVIOReaderError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case allocationFailed, noResponse, requestTimeout
    case hlsPlaylistOnRawLivePath, hlsPlaylistOnVODPath, dashManifest, discImageMediaType
    case httpStatus(Int), transportSecurityFailed(code: Int)
    case originIgnoresRange, originIgnoresFlowControl
    var description: String {
        switch self {
        case .allocationFailed: return "Failed to allocate AVIO buffer"
        case .noResponse: return "No response from server"
        case .requestTimeout: return "Request timed out"
        case .hlsPlaylistOnRawLivePath: return "HLS playlist supplied to the raw live path"
        case .hlsPlaylistOnVODPath: return "HLS playlist supplied to the VOD loopback path"
        case .dashManifest: return "MPEG-DASH manifest supplied where container bytes belong"
        case .discImageMediaType: return "Disc image supplied where container bytes belong"
        case .httpStatus(let status): return "Origin answered HTTP \(status) for the source"
        case .transportSecurityFailed(let code): return TransportSecurityFailure.sentence(for: code)
        case .originIgnoresRange: return "The origin ignores HTTP Range requests, which a remote disc image needs"
        case .originIgnoresFlowControl:
            return "The origin kept sending after the reader paused it, past the streaming buffer's bound"
        }
    }
    var errorDescription: String? { description }
}
