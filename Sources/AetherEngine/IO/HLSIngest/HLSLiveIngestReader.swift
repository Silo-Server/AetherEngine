import CommonCrypto
import Foundation
import os

/// Forward-only live HLS `IOReader`: resolves master/media playlists, prefetches up to
/// `maxConcurrentSegmentFetches` MPEG-TS or fMP4 (EXT-X-MAP) segments with inline AES-128 decryption,
/// optional demuxed companion audio, and a 16 MiB `ByteFIFO`.
public final class HLSLiveIngestReader: IOReader, LiveIngestSourceInfo, FragmentedSegmentBoundarySource,
    @unchecked Sendable {
    enum Role { case mainVideo, companionAudio }
    enum BatchOutcome: Equatable { case committed, closed, carriageSeam(index: Int) }
    struct Deadlines: Sendable, Equatable {
        var request: TimeInterval = 10, resource: TimeInterval = 30
        var admissionRetry: TimeInterval = HLSLiveIngestReader.refreshRetryBudget
        var slotWait: TimeInterval = HLSLiveIngestReader.budgetSlotWaitSeconds, stalledRefreshes: Int = 6
        static let shipped = Deadlines()
    }
    @TaskLocal static var deadlinesForTesting: Deadlines?
    static let maximumPlaylistBytes = 8 * 1024 * 1024, maximumCachedKeys = 16
    static let maxConcurrentSegmentFetches = 4, maxSilentLeadingSegments = 4
    static let formatResolveAbortPoll: TimeInterval = 0.05, sharedSessionConnectionsPerHost = 64
    static let refreshRetryBudget: TimeInterval = 60, unreachableRetryBudget: TimeInterval = 12
    static let midStreamNetworkLossRetryBudget: TimeInterval = 28, refusedRefreshRetryInterval: TimeInterval = 1
    static let maximumRetryWait: TimeInterval = 5, sessionURLRefusalsBeforeReresolve = 2
    static let budgetSlotWaitSeconds: TimeInterval = 10, refusalStatuses: Set<Int> = [429, 503, 509]
    private static let formatResolveTimeout: TimeInterval = 30, loggedRetries = 3, retryLogStride = 10
    private final class PartnerCoordination: @unchecked Sendable {
        private struct RoleState { var isStarted = false, isOpen = true, originsByKey: [String: URL] = [:] }
        private let state = OSAllocatedUnfairLock(uncheckedState: (main: RoleState(), comp: RoleState()))
        private func update(_ role: Role, _ fn: (inout RoleState) -> Void) {
            state.withLockUnchecked { if role == .mainVideo { fn(&$0.main) } else { fn(&$0.comp) } }
        }
        func markStarted(role: Role) { update(role) { $0.isStarted = true } }
        func markClosed(role: Role) { update(role) { $0.isOpen = false } }
        func record(_ urls: [URL], for role: Role) {
            let keyed = urls.compactMap { u in OriginRequestBudget.originKey(for: u).map { ($0, u) } }
            guard !keyed.isEmpty else { return }
            update(role) { s in for (k, u) in keyed where s.originsByKey[k] == nil { s.originsByKey[k] = u } }
        }
        func partnerOriginsIfOpen(for callerRole: Role) -> [URL] {
            state.withLockUnchecked {
                let p = callerRole == .mainVideo ? $0.comp : $0.main
                return (p.isStarted && p.isOpen) ? Array(p.originsByKey.values) : []
            }
        }
    }
    final class InFlightKeyFetch: @unchecked Sendable {
        private struct Waiter { let owner: ObjectIdentifier; weak var reader: HLSLiveIngestReader?; var continuation: CheckedContinuation<Data, Error>? }
        let id: UInt64; var task: Task<Void, Never>?
        private var result: Result<Data, Error>?, waiters: [UInt64: Waiter] = [:], nextWaiterID: UInt64 = 0
        init(id: UInt64) { self.id = id }
        var waiterCount: Int { waiters.count }
        func reserveWaiterID(owner: HLSLiveIngestReader) -> UInt64 {
            nextWaiterID &+= 1; waiters[nextWaiterID] = Waiter(owner: ObjectIdentifier(owner), reader: owner); return nextWaiterID
        }
        func attachWaiter(_ waiterID: UInt64, continuation: CheckedContinuation<Data, Error>) -> Result<Data, Error>? {
            guard waiters[waiterID] != nil else { return .failure(CancellationError()) }
            if let result { waiters.removeValue(forKey: waiterID); return result }
            waiters[waiterID]?.continuation = continuation; return nil
        }
        func cancelWaiter(_ waiterID: UInt64) -> (continuation: CheckedContinuation<Data, Error>?, shouldAbortTask: Bool) {
            guard result == nil, let waiter = waiters.removeValue(forKey: waiterID) else { return (nil, false) }
            return (waiter.continuation, waiters.isEmpty)
        }
        func cancelWaiters(forOwner owner: ObjectIdentifier) -> (continuations: [CheckedContinuation<Data, Error>], shouldAbortTask: Bool) {
            guard result == nil else { return ([], false) }
            let ids = waiters.compactMap { $0.value.owner == owner ? $0.key : nil }
            guard !ids.isEmpty else { return ([], false) }
            var cancelled: [CheckedContinuation<Data, Error>] = [], abortTask = false
            for id in ids { let o = cancelWaiter(id); if let c = o.continuation { cancelled.append(c) }; if o.shouldAbortTask { abortTask = true } }
            return (cancelled, abortTask)
        }
        func anyOpenReader() -> HLSLiveIngestReader? { waiters.values.first { $0.reader?.isClosed == false }?.reader }
        func finish(with result: Result<Data, Error>) -> [CheckedContinuation<Data, Error>] {
            guard self.result == nil else { return [] }
            self.result = result; let pending = waiters.values.compactMap(\.continuation)
            waiters = waiters.filter { $0.value.continuation == nil }; return pending
        }
    }
    private final class TuneTransport: @unchecked Sendable {
        let session: URLSession, cookieStorage: HTTPCookieStorage?, deadlines: Deadlines
        private let sessionDelegate = EngineTLS.SessionTrustDelegate(mergesIsolatedCookieJar: true)
        let keyLock = NSLock()
        private var invalidated = false, activeFetches = 0
        var keyCache: [String: Data] = [:], keyCacheOrder: [String] = []
        var inFlightKeyFetches: [String: InFlightKeyFetch] = [:], nextKeyFetchID: UInt64 = 0
        init(deadlines: Deadlines? = nil) {
            let resolved = deadlines ?? HLSLiveIngestReader.deadlinesForTesting ?? .shipped
            self.deadlines = resolved
            let config = HLSLiveIngestReader.makeSharedSessionConfiguration(deadlines: resolved)
            self.cookieStorage = (config.httpShouldSetCookies && config.httpCookieAcceptPolicy != .never
                && config.httpCookieStorage !== HTTPCookieStorage.shared) ? config.httpCookieStorage : nil
            self.session = URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
        }
        var isInvalidated: Bool { keyLock.withLock { invalidated } }
        func beginFetch() throws { try keyLock.withLock { if invalidated { throw CancellationError() }; activeFetches += 1 } }
        func endFetch() {
            if keyLock.withLock({ activeFetches = max(0, activeFetches - 1); return invalidated && activeFetches == 0 }) { session.invalidateAndCancel() }
        }
        func invalidate() {
            if keyLock.withLock({ guard !invalidated else { return false }; invalidated = true; return activeFetches == 0 }) { session.invalidateAndCancel() }
        }
        deinit { invalidate() }
    }
    private struct State {
        var ingestTask: Task<Void, Never>?, started = false, consumerAttached = false, closed = false
        var headerStore: RequestHeaderStore?, partnerCoordination: PartnerCoordination?
        var activeBudgetAborts: [UInt64: OriginRequestBudget.AbortSignal] = [:], nextBudgetAbortID: UInt64 = 0
        var budgetSlotWaitSecondsForTesting: TimeInterval?, terminalFailure: Error?
        var upstreamTargetDuration: Double?, cadenceMeter = LiveArrivalCadenceMeter()
        var upstreamSegmentDurationSeconds: Double?, joinBacklogSeconds: Double?
        var joinBatchCommitted = false, hasDeliveredSegment = false, joinSpent = false
        var companionAudioReader: HLSLiveIngestReader?, subtitleRenditions: [LiveSubtitleRenditionInfo] = []
        var joinWallClock: Date?, segmentFormatHint: String?, packedAudioTimestampOffset90k: Int64?
        var joinCushionSeconds: Double?, joinPoint: HLSPlaylistTracker.JoinPoint = .liveEdge
        var nextUndeliveredSequence: Int?, playlistRetryAfter: TimeInterval?
        var carriageSeamSequence: Int?, reopenJoinPoint: HLSPlaylistTracker.JoinPoint?
        init() {}
    }
    private let playlistURL: URL, httpHeaders: [String: String], role: Role, allowsCompanionAudio: Bool
    private let diagnosticContext: SourceNetworkDiagnostics.Context?, fifo = ByteFIFO(capacity: 16 * 1024 * 1024)
    private let transport: TuneTransport, state = OSAllocatedUnfairLock(uncheckedState: State())
    private let formatCondition = NSCondition()
    let followsSessionHeaders: Bool, credentialOrigin: URL
    private var formatResolved = false, keyCacheClosed = false, sniffedFirstSegment = false
    private var skippedSilentLeadingSegments = 0, streamInitSection: (section: HLSInitSection, bytes: Data)?
    var session: URLSession { transport.session }
    var budgetOriginURL: URL { playlistURL }

    // MARK: - Init & Factory
    public convenience init(playlistURL: URL) { self.init(playlistURL: playlistURL, httpHeaders: [:], role: .mainVideo) }
    public convenience init(playlistURL: URL, httpHeaders: [String: String], diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context) {
        self.init(playlistURL: playlistURL, httpHeaders: httpHeaders, role: .mainVideo, diagnosticContext: diagnosticContext)
    }
    convenience init(playlistURL: URL, httpHeaders: [String: String] = [:], role: Role, credentialOrigin: URL? = nil,
                     diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context,
                     followsSessionHeaders: Bool = false, allowsCompanionAudio: Bool = true) {
        self.init(playlistURL: playlistURL, httpHeaders: httpHeaders, role: role, credentialOrigin: credentialOrigin,
                  partnerCoordination: nil, allowsCompanionAudio: allowsCompanionAudio,
                  diagnosticContext: diagnosticContext, followsSessionHeaders: followsSessionHeaders)
    }
    private init(playlistURL: URL, httpHeaders: [String: String] = [:], role: Role, credentialOrigin: URL? = nil,
                 partnerCoordination: PartnerCoordination?, transport: TuneTransport = TuneTransport(),
                 allowsCompanionAudio: Bool = true, diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context,
                 followsSessionHeaders: Bool = false) {
        self.playlistURL = playlistURL; self.httpHeaders = httpHeaders; self.followsSessionHeaders = followsSessionHeaders
        self.credentialOrigin = credentialOrigin ?? playlistURL; self.role = role
        self.allowsCompanionAudio = allowsCompanionAudio; self.diagnosticContext = diagnosticContext; self.transport = transport
        if let partnerCoordination { state.withLockUnchecked { $0.partnerCoordination = partnerCoordination } }
    }
    static func engineIngest(playlistURL: URL, httpHeaders: [String: String], diagnosticContext: SourceNetworkDiagnostics.Context?) -> HLSLiveIngestReader {
        HLSLiveIngestReader(playlistURL: playlistURL, httpHeaders: httpHeaders, role: .mainVideo, diagnosticContext: diagnosticContext, followsSessionHeaders: true)
    }
    func makeFreshMainReader() -> HLSLiveIngestReader? {
        guard role == .mainVideo else { return nil }
        let activeTransport = transport.isInvalidated ? TuneTransport(deadlines: transport.deadlines) : transport
        let fresh = HLSLiveIngestReader(playlistURL: playlistURL, httpHeaders: currentHeaders, role: .mainVideo, partnerCoordination: nil,
                                        transport: activeTransport, allowsCompanionAudio: false, diagnosticContext: diagnosticContext,
                                        followsSessionHeaders: followsSessionHeaders)
        let snap = state.withLockUnchecked { s in
            (s.headerStore, s.budgetSlotWaitSecondsForTesting, s.joinCushionSeconds,
             s.reopenJoinPoint ?? s.joinPoint, s.nextUndeliveredSequence, s.carriageSeamSequence, s.joinPoint)
        }
        if let store = snap.0 { fresh.adoptSessionHeaderStore(store) }
        fresh.budgetSlotWaitSecondsForTesting = snap.1; fresh.setJoinCushion(snap.2)
        if let seam = snap.5 {
            fresh.setJoinPoint(.sequence(seam)); fresh.state.withLockUnchecked { $0.reopenJoinPoint = snap.3 }
        } else if snap.3 != .liveEdge {
            fresh.setJoinPoint(snap.4.map { .sequence($0) } ?? snap.6)
        }
        return fresh
    }
    func adoptSessionHeaderStore(_ store: RequestHeaderStore) { guard followsSessionHeaders else { return }; state.withLockUnchecked { $0.headerStore = store } }
    static func makeSharedSessionConfiguration(deadlines: Deadlines = .shipped) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = sharedSessionConnectionsPerHost
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData; config.urlCache = nil; config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = deadlines.request; config.timeoutIntervalForResource = deadlines.resource
        return EngineNetwork.configure(config)
    }

    // MARK: - State Accessors & LiveIngestSourceInfo
    public var terminalError: HLSIngestError? { terminalFailure.map { ($0 as? HLSIngestError) ?? .playlistUnreachable(status: -1) } }
    var terminalFailure: Error? { state.withLockUnchecked { $0.terminalFailure } }
    public var upstreamTargetDuration: Double? { state.withLockUnchecked { $0.upstreamTargetDuration } }
    public var observedLiveCadenceSeconds: Double? { let now = Self.monotonicNow(); return state.withLockUnchecked { $0.cadenceMeter.observedCadence(at: now) } }
    public var closedLiveCadenceSeconds: Double? { state.withLockUnchecked { $0.cadenceMeter.closedCadence } }
    public var upstreamSegmentDurationSeconds: Double? { state.withLockUnchecked { $0.upstreamSegmentDurationSeconds } }
    var joinBacklogSeconds: Double? { state.withLockUnchecked { $0.joinBacklogSeconds } }
    public var companionAudioReader: IOReader? { state.withLockUnchecked { $0.companionAudioReader } }
    var subtitleRenditions: [LiveSubtitleRenditionInfo] { state.withLockUnchecked { $0.subtitleRenditions } }
    var joinWallClock: Date? { state.withLockUnchecked { $0.joinWallClock } }
    public var packedAudioTimestampOffset90k: Int64? { state.withLockUnchecked { $0.packedAudioTimestampOffset90k } }
    var endedAtCarriageSeam: Bool { state.withLockUnchecked { $0.carriageSeamSequence != nil } }
    var deliveredUpToSegmentBoundary: Bool { fifo.lastReadEndedOnSegmentBoundary }
    var isIngestClosed: Bool { isClosed }
    var isTransportInvalidated: Bool { transport.isInvalidated }
    var bufferedByteCount: Int { fifo.queuedByteCount }
    var cachedKeyCount: Int { transport.keyLock.withLock { transport.keyCache.count } }
    var inFlightKeyFetchCount: Int { transport.keyLock.withLock { transport.inFlightKeyFetches.count } }
    var inFlightKeyWaiterCount: Int { transport.keyLock.withLock { transport.inFlightKeyFetches.values.reduce(0) { $0 + $1.waiterCount } } }
    var joinPoint: HLSPlaylistTracker.JoinPoint { state.withLockUnchecked { $0.joinPoint } }
    var budgetSlotWaitSecondsForTesting: TimeInterval? {
        get { state.withLockUnchecked { $0.budgetSlotWaitSecondsForTesting } }
        set { state.withLockUnchecked { $0.budgetSlotWaitSecondsForTesting = newValue } }
    }
    private var isClosed: Bool { state.withLockUnchecked { $0.closed } }
    private var hasStartedIngest: Bool { state.withLockUnchecked { $0.started && !$0.closed } }
    private var hasDeliveredSegment: Bool { state.withLockUnchecked { $0.hasDeliveredSegment } }
    private var currentHeaders: [String: String] { state.withLockUnchecked { $0.headerStore }?.current ?? httpHeaders }
    private var joinCushionSeconds: Double? { state.withLockUnchecked { $0.joinCushionSeconds } }
    private var partnerCoordination: PartnerCoordination? { state.withLockUnchecked { $0.partnerCoordination } }
    func setJoinCushion(_ seconds: Double?) { state.withLockUnchecked { $0.joinCushionSeconds = seconds } }
    func setJoinsAtPlaylistStart(_ joinsAtStart: Bool) { setJoinPoint(joinsAtStart ? .playlistStart : .liveEdge) }
    func setJoinPoint(_ point: HLSPlaylistTracker.JoinPoint) { state.withLockUnchecked { $0.joinPoint = point } }
    var joinIsSpent: Bool {
        let (spent, committed, companion) = state.withLockUnchecked { ($0.joinSpent, $0.joinBatchCommitted, $0.companionAudioReader) }
        if spent { return true }
        guard Self.pumpJoinIsSpent(main: (committed, fifo.isEmptyWithReaderParked), companion: companion?.pumpJoinState) else { return false }
        state.withLockUnchecked { $0.joinSpent = true }; return true
    }
    var pumpJoinState: (started: Bool, committed: Bool, parked: Bool) {
        let (active, committed) = state.withLockUnchecked { ($0.started && $0.consumerAttached && !$0.closed, $0.joinBatchCommitted) }
        return (active, committed, fifo.isEmptyWithReaderParked)
    }
    public func resolveSegmentFormatHint() -> String? { resolveSegmentFormatHint(abortingWhen: { false }) }
    func resolveSegmentFormatHint(abortingWhen shouldAbort: () -> Bool) -> String? {
        startIfNeeded(attachingConsumer: true)
        let deadline = Date().addingTimeInterval(Self.formatResolveTimeout)
        formatCondition.lock()
        while !formatResolved, Date() < deadline, !shouldAbort() {
            _ = formatCondition.wait(until: min(deadline, Date().addingTimeInterval(Self.formatResolveAbortPoll)))
        }
        formatCondition.unlock()
        return state.withLockUnchecked { $0.segmentFormatHint }
    }

    // MARK: - Static Policy Helpers
    static func pumpJoinIsSpent(main: (committed: Bool, parked: Bool), companion: (started: Bool, committed: Bool, parked: Bool)?) -> Bool {
        guard main.committed else { return false }
        guard let companion, companion.started else { return main.parked }
        return companion.committed && (main.parked || companion.parked)
    }
    static func segmentFetchConcurrency(budgetLimit: Int?, sharesOriginWithPartner: Bool = false, role: Role = .mainVideo) -> Int {
        guard let budgetLimit else { return maxConcurrentSegmentFetches }
        return max(1, min(maxConcurrentSegmentFetches, effectiveReaderSlotLimit(budgetLimit: budgetLimit, sharesOriginWithPartner: sharesOriginWithPartner, role: role) ?? maxConcurrentSegmentFetches))
    }
    static func effectiveReaderSlotLimit(budgetLimit: Int?, sharesOriginWithPartner: Bool, role: Role) -> Int? {
        guard let budgetLimit else { return nil }
        guard sharesOriginWithPartner, budgetLimit > 1 else { return max(1, budgetLimit) }
        let half = budgetLimit / 2; return role == .mainVideo ? half + budgetLimit % 2 : half
    }
    static func allowsSpeculativeOverlap(readerOriginURL: URL, targetURL: URL) -> Bool {
        let b = OriginRequestBudget.shared
        return !b.requiresSerialRequests(readerOriginURL) && !b.isPaced(readerOriginURL) && !b.requiresSerialRequests(targetURL) && !b.isPaced(targetURL)
    }
    static func allowsSpeculativeKeyOverlap(credentialOriginURL: URL? = nil, readerOriginURL: URL, segmentURL: URL, keyURL: URL) -> Bool {
        let b = OriginRequestBudget.shared
        if let cred = credentialOriginURL, b.limit(for: cred) != nil || b.isPaced(cred) { return false }
        guard b.limit(for: readerOriginURL) == nil, b.limit(for: segmentURL) == nil, b.limit(for: keyURL) == nil else { return false }
        return !b.isPaced(readerOriginURL) && !b.isPaced(segmentURL) && allowsSpeculativeOverlap(readerOriginURL: readerOriginURL, targetURL: keyURL)
    }
    static func distinctBatchOrigins(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        return urls.filter { OriginRequestBudget.originKey(for: $0).map { seen.insert($0).inserted } ?? false }
    }
    static func retryBudget(forStatus status: Int?) -> TimeInterval { (status.map(refusalStatuses.contains) == true) ? refreshRetryBudget : unreachableRetryBudget }
    static func isLinkOutageError(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        switch code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff: return true
        default: return false
        }
    }
    static func retryBudget(forStatus status: Int?, error: Error? = nil, afterDelivery: Bool) -> TimeInterval {
        (status == nil && afterDelivery && error.map(isLinkOutageError) == true) ? midStreamNetworkLossRetryBudget : retryBudget(forStatus: status)
    }
    static func nextRefreshURL(after failures: Int, current: URL, sessionURL: URL, loadedURL: URL, canReresolve: Bool) -> URL {
        guard canReresolve, current == sessionURL, failures >= sessionURLRefusalsBeforeReresolve else { return current }
        EngineLog.emitLazy("[HLSIngest] session URL refused \(failures) times; asking the loaded URL for a fresh one", category: .engine)
        return loadedURL
    }
    static func isGoneStatus(_ status: Int) -> Bool { (400..<500).contains(status) && status != 429 && status != 408 }
    static func retryWait(retryAfter: TimeInterval?) -> TimeInterval { min(max(retryAfter ?? refusedRefreshRetryInterval, refusedRefreshRetryInterval), maximumRetryWait) }
    private static func monotonicNow() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    // MARK: - IOReader
    public func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        startIfNeeded(attachingConsumer: true)
        return Int32(fifo.read(into: buffer, maxLength: Int(size)))
    }
    public func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
    public func close() {
        let (task, companion, coordination, aborts) = state.withLockUnchecked { s -> (Task<Void, Never>?, HLSLiveIngestReader?, PartnerCoordination?, [OriginRequestBudget.AbortSignal]) in
            s.closed = true; let t = s.ingestTask; s.ingestTask = nil
            let ab = Array(s.activeBudgetAborts.values); s.activeBudgetAborts.removeAll()
            return (t, s.companionAudioReader, s.partnerCoordination, ab)
        }
        task?.cancel(); for a in aborts { a.abort() }
        coordination?.markClosed(role: role); cancelInFlightKeyFetches(markClosed: true)
        companion?.close(); fifo.cancel(); wakeFormatResolveWaiters()
    }
    func invalidateTransport() { close(); transport.invalidate() }
    public func cancel() { close() }

    // MARK: - Ingest Loop
    private func startIfNeeded(attachingConsumer: Bool) {
        let coordination = state.withLockUnchecked { s -> PartnerCoordination? in
            guard !s.closed else { return nil }
            if attachingConsumer { s.consumerAttached = true }
            guard !s.started else { return nil }
            s.started = true
            s.ingestTask = BlockingWork.detached(priority: .userInitiated) { [self] in await runIngest() }
            return s.partnerCoordination
        }
        coordination?.markStarted(role: role)
    }
    private func runIngest() async {
        defer { partnerCoordination?.markClosed(role: role); cancelInFlightKeyFetches(markClosed: false); wakeFormatResolveWaiters() }
        do {
            let (resolvedURL, seedPlaylist) = try await resolveMediaPlaylistURL()
            partnerCoordination?.record([playlistURL, resolvedURL], for: role)
            var mediaURL = resolvedURL, pendingPlaylist = seedPlaylist
            let canReresolve = seedPlaylist != nil && mediaURL != playlistURL, joinPoint = self.joinPoint
            var tracker = HLSPlaylistTracker.joining(cushion: joinCushionSeconds, at: joinPoint)
            var pacer: LiveBacklogPacer?, loggedEncrypted = false, refreshInterval: Double = 2
            while !Task.isCancelled {
                let media: HLSMediaPlaylist
                if let seeded = pendingPlaylist { media = seeded; pendingPlaylist = nil } else {
                    let (fetched, refreshedURL) = try await refreshMediaPlaylist(mediaURL, canReresolve: canReresolve)
                    partnerCoordination?.record([refreshedURL], for: role); mediaURL = refreshedURL; media = fetched
                }
                state.withLockUnchecked { if $0.upstreamTargetDuration == nil { $0.upstreamTargetDuration = media.targetDuration } }
                if media.hasUnsupportedEncryption { throw HLSIngestError.encryptedNotSupported }
                if let invalidMap = media.invalidMap { throw invalidMap }
                if media.isEncrypted, !loggedEncrypted {
                    loggedEncrypted = true
                    EngineLog.emitLazy("[HLSIngest] AES-128 clear-key stream: decrypting segments inline (direct play)", category: .engine)
                }
                let servedSegment = media.segments.last?.duration ?? media.targetDuration
                refreshInterval = min(6, max(1, min(servedSegment, media.targetDuration) / 2))
                let isJoin = !sniffedFirstSegment, fresh = tracker.newSegments(in: media)
                if tracker.stallCount > transport.deadlines.stalledRefreshes { throw HLSIngestError.ingestStalled }
                if pacer != nil, !fresh.isEmpty, tracker.lastBatchRejoinedAtEdge {
                    pacer = nil
                    EngineLog.emitLazy("[HLSIngest] AE#1090: the playlist dropped the segments behind the delayed position; rejoined at the live edge, backlog pacing off", category: .engine)
                }
                var joinBurst: Int?
                if isJoin, !fresh.isEmpty, joinPoint != .liveEdge {
                    let burst = HLSPlaylistTracker.behindEdgeJoinBurstDepth(
                        durations: fresh.map(\.duration), coverage: tracker.joinCoverageSeconds(in: media), limit: tracker.edgeOffset)
                    pacer = LiveBacklogPacer(anchor: Self.monotonicNow(), leadSeconds: fresh.prefix(burst).reduce(0) { $0 + $1.duration })
                    joinBurst = burst
                }
                let arrivedNow = joinBurst.map { Array(fresh.prefix($0)) } ?? (pacer == nil ? fresh : [])
                if !arrivedNow.isEmpty {
                    let now = Self.monotonicNow(), longest = arrivedNow.reduce(0.0) { max($0, $1.duration) }
                    state.withLockUnchecked { s in
                        s.cadenceMeter.recordArrival(at: now)
                        if longest > 0 { s.upstreamSegmentDurationSeconds = max(s.upstreamSegmentDurationSeconds ?? 0, longest) }
                    }
                }
                if isJoin, !fresh.isEmpty {
                    if let joinDate = fresh.first?.programDateTime { state.withLockUnchecked { $0.joinWallClock = joinDate } }
                    let backlog = fresh.reduce(0.0) { $0 + $1.duration }, pdt = fresh.first?.programDateTime.map { "\($0)" } ?? "nil"
                    if let joinBurst, let pacer {
                        state.withLockUnchecked { $0.joinBacklogSeconds = pacer.leadSeconds }
                        EngineLog.emitLazy("[HLSIngest] AE#1090: joined at the \(joinPoint == .playlistStart ? "playlist start" : "resume point"): \(fresh.count) segment(s), ~\(String(format: "%.0f", backlog))s behind the live edge; first \(joinBurst) (~\(String(format: "%.0f", pacer.leadSeconds))s) at once, the rest at 1x pdt=\(pdt)", category: .engine)
                    } else {
                        state.withLockUnchecked { $0.joinBacklogSeconds = backlog }
                        EngineLog.emitLazy("[HLSIngest] joined \(fresh.count) segment(s), ~\(String(format: "%.0f", backlog))s behind the live edge pdt=\(pdt)", category: .engine)
                    }
                }
                if !fresh.isEmpty {
                    var dueTimes: [Double]?
                    if var schedule = pacer { dueTimes = fresh.map { schedule.dueTime(forNextSegmentOfDuration: $0.duration) }; pacer = schedule }
                    let firstSeq = tracker.lastBatchFirstSequence, pacedFrom = joinBurst ?? 0, durations = fresh.map(\.duration)
                    switch try await ingestSegmentBatch(fresh, mediaURL: mediaURL, dueTimes: dueTimes, onDelivered: { [self] index in
                        let now = Self.monotonicNow()
                        state.withLockUnchecked { s in
                            s.hasDeliveredSegment = true
                            if let firstSeq { s.nextUndeliveredSequence = firstSeq + index + 1 }
                            if dueTimes != nil, index >= pacedFrom {
                                s.cadenceMeter.recordArrival(at: now)
                                if durations[index] > 0 { s.upstreamSegmentDurationSeconds = max(s.upstreamSegmentDurationSeconds ?? 0, durations[index]) }
                            }
                            if isJoin, let joinBurst, index + 1 == joinBurst { s.joinBatchCommitted = true }
                        }
                    }) {
                    case .committed: break
                    case .closed: return
                    case .carriageSeam(let index):
                        let seam = firstSeq.map { $0 + index }; state.withLockUnchecked { $0.carriageSeamSequence = seam }
                        EngineLog.emitLazy("[HLSIngest] init section changed at segment \(fresh[index].uri) (sequence \(seam.map(String.init) ?? "unknown")); ending this stream there so a fresh demuxer opens on the new init" + (role == .companionAudio ? " (demuxed audio rendition)" : ""), category: .engine)
                        fifo.finish(); return
                    }
                    if isJoin { state.withLockUnchecked { $0.joinBatchCommitted = true } }
                }
                if media.hasEndList { fifo.finish(); return }
                if fresh.isEmpty { try await Task.sleep(nanoseconds: UInt64(refreshInterval * 1_000_000_000)) }
            }
        } catch is CancellationError {} catch let error as HLSIngestError {
            recordTerminalFailure(error, log: "[HLSIngest] terminal: \(error)")
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            recordTerminalFailure(error, log: "[HLSIngest] terminal (transport): \(error.localizedDescription)")
        }
    }
    private func recordTerminalFailure(_ error: Error, log: String) {
        let companion = state.withLockUnchecked { s -> HLSLiveIngestReader? in s.terminalFailure = error; return s.companionAudioReader }
        EngineLog.emitLazy(log, category: .engine); companion?.close(); fifo.cancel()
    }

    // MARK: - Batch Prefetch & First-Segment Classification
    private func ingestSegmentBatch(_ segments: [HLSMediaSegment], mediaURL: URL, dueTimes: [Double]? = nil,
                                    onDelivered: (Int) -> Void = { _ in }) async throws -> BatchOutcome {
        let resolved: [(segment: HLSMediaSegment, url: URL, keyURL: URL?)] = try segments.map { s in
            guard let url = HLSPlaylistParser.resolve(uri: s.uri, against: mediaURL) else { throw HLSIngestError.playlistInvalid(reason: "unresolvable segment URI") }
            return (s, url, s.crypt.flatMap { HLSPlaylistParser.resolve(uri: $0.keyURI, against: mediaURL) })
        }
        let origins = Self.distinctBatchOrigins([credentialOrigin, budgetOriginURL, mediaURL] + resolved.map(\.url) + resolved.compactMap(\.keyURL))
        partnerCoordination?.record(origins, for: role)
        let budget = OriginRequestBudget.shared
        func currentWindow() -> Int {
            var window = Self.maxConcurrentSegmentFetches
            for o in origins {
                if let limit = budget.limit(for: o) {
                    window = min(window, Self.segmentFetchConcurrency(budgetLimit: limit, sharesOriginWithPartner: hasActiveSharedOriginPartner(for: o), role: role))
                }
                if window == 1 { break }
            }
            return window
        }
        var pendingInits: [HLSInitSection] = []
        for item in resolved {
            guard let section = item.segment.initSection, section != streamInitSection?.section, !pendingInits.contains(section) else { continue }
            pendingInits.append(section)
        }
        let carried = streamInitSection
        return try await withThrowingTaskGroup(of: (Int, Data).self) { group -> BatchOutcome in
            var nextToSpawn = 0, nextToCommit = 0, ready: [Int: Data] = [:], initBytes: [HLSInitSection: Data] = [:]
            if let carried { initBytes[carried.section] = carried.bytes }
            func spawnDue() {
                while nextToSpawn < resolved.count, nextToSpawn < nextToCommit + currentWindow(),
                      dueTimes.map({ $0[nextToSpawn] <= Self.monotonicNow() }) ?? true {
                    spawnFetch(into: &group, index: nextToSpawn, item: resolved[nextToSpawn]); nextToSpawn += 1
                }
            }
            let initFailures = OSAllocatedUnfairLock(uncheckedState: [HLSInitSection: Error]())
            for (offset, section) in pendingInits.enumerated() {
                group.addTask {
                    do { return (-1 - offset, try await self.fetchInitSection(section, mediaURL: mediaURL)) } catch {
                        if Task.isCancelled || error is CancellationError { throw error }
                        initFailures.withLockUnchecked { $0[section] = error }; return (-1 - offset, Data())
                    }
                }
            }
            spawnDue()
            while nextToCommit < resolved.count {
                if nextToSpawn == nextToCommit, let dueTimes {
                    let wait = dueTimes[nextToSpawn] - Self.monotonicNow()
                    if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                    spawnDue(); continue
                }
                guard let (index, bytes) = try await group.next() else { break }
                if index < 0 { initBytes[pendingInits[-1 - index]] = bytes } else { ready[index] = bytes }
                while let head = ready[nextToCommit] {
                    let segment = resolved[nextToCommit].segment
                    if !head.isEmpty, let section = segment.initSection, initBytes[section] == nil { break }
                    ready[nextToCommit] = nil; nextToCommit += 1
                    if segment.discontinuityBefore { EngineLog.emitLazy("[HLSIngest] discontinuity seam before segment \(segment.uri)", category: .engine) }
                    if head.isEmpty { onDelivered(nextToCommit - 1); continue }
                    if !sniffedFirstSegment, role == .companionAudio, segment.initSection == nil,
                       skippedSilentLeadingSegments < Self.maxSilentLeadingSegments,
                       TransportStreamAudioPresence.classify(head) == .noAudio {
                        skippedSilentLeadingSegments += 1
                        EngineLog.emitLazy("[HLSIngest] demuxed audio rendition: leading segment \(segment.uri) declares no audio stream (a bumper?); skipping it (\(skippedSilentLeadingSegments)/\(Self.maxSilentLeadingSegments))", category: .engine)
                        onDelivered(nextToCommit - 1); continue
                    }
                    let initToWrite: Data?
                    if !sniffedFirstSegment {
                        sniffedFirstSegment = true
                        let section = segment.initSection, sectionBytes = section.flatMap { initBytes[$0] }
                        if let section, let failure = initFailures.withLockUnchecked({ $0[section] }) { throw failure }
                        try classifyFirstSegment(head, initSection: sectionBytes)
                        if let section, let sectionBytes { streamInitSection = (section, sectionBytes); initToWrite = sectionBytes } else { initToWrite = nil }
                    } else if segment.initSection != streamInitSection?.section {
                        guard let section = segment.initSection, let current = streamInitSection, initBytes[section] == current.bytes else {
                            if let section = segment.initSection, let failure = initFailures.withLockUnchecked({ $0[section] }) {
                                EngineLog.emitLazy("[HLSIngest] init section \(section.uri) failed (\(failure)); ending the stream at its segment for a fresh reader to retry", category: .engine)
                            }
                            group.cancelAll(); return .carriageSeam(index: nextToCommit - 1)
                        }
                        streamInitSection = (section, current.bytes); initToWrite = nil
                    } else { initToWrite = nil }
                    if let initToWrite, !fifo.write(initToWrite) { group.cancelAll(); return .closed }
                    guard fifo.write(head, endsSegment: streamInitSection != nil) else { group.cancelAll(); return .closed }
                    onDelivered(nextToCommit - 1)
                }
                spawnDue()
            }
            guard nextToCommit == resolved.count else {
                EngineLog.emitLazy("[HLSIngest] batch ended with \(resolved.count - nextToCommit) segment(s) not delivered", category: .engine)
                throw HLSIngestError.ingestStalled
            }
            return .committed
        }
    }
    private func hasActiveSharedOriginPartner(for url: URL) -> Bool {
        let budget = OriginRequestBudget.shared
        if let coordination = partnerCoordination { return coordination.partnerOriginsIfOpen(for: role).contains { budget.sharesBudget(between: url, and: $0) } }
        if role == .mainVideo, let companion = state.withLockUnchecked({ $0.companionAudioReader }), companion.hasStartedIngest {
            return budget.sharesBudget(between: url, and: companion.budgetOriginURL) || budget.sharesBudget(between: url, and: companion.credentialOrigin)
        }
        return false
    }
    private func spawnFetch(into group: inout ThrowingTaskGroup<(Int, Data), Error>, index: Int,
                            item: (segment: HLSMediaSegment, url: URL, keyURL: URL?)) {
        group.addTask {
            let prefetchedKey: Task<Data, Error>?
            if let keyURL = item.keyURL,
               Self.allowsSpeculativeKeyOverlap(credentialOriginURL: self.credentialOrigin, readerOriginURL: self.budgetOriginURL, segmentURL: item.url, keyURL: keyURL),
               !self.hasCachedKey(for: keyURL) {
                prefetchedKey = Task { try await self.fetchKeyInternal(keyURL, allowLeafOvercommit: false) }
            } else { prefetchedKey = nil }
            defer { prefetchedKey?.cancel() }
            let fetched = try await self.fetchSegment(item.url, duration: item.segment.duration, byteRange: item.segment.byteRange)
            guard !fetched.isEmpty, let crypt = item.segment.crypt else { return (index, fetched) }
            guard let keyURL = item.keyURL else { throw HLSIngestError.segmentDecryptFailed(reason: "unresolvable key URI") }
            let key = try await self.fetchKeyForSegment(keyURL, initialAttempt: prefetchedKey.map { task in
                { try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() } }
            })
            return (index, try self.decryptSegment(fetched, key: key, crypt: crypt))
        }
    }
    private func fetchInitSection(_ section: HLSInitSection, mediaURL: URL) async throws -> Data {
        guard let url = HLSPlaylistParser.resolve(uri: section.uri, against: mediaURL) else { throw HLSIngestError.playlistInvalid(reason: "unresolvable segment URI") }
        let fetched = try await fetchSegment(url, duration: 0, byteRange: section.byteRange)
        guard !fetched.isEmpty else { throw HLSIngestError.playlistUnreachable(status: 404) }
        if LiveSegmentFormat.isFragmentedMP4(fetched) { return fetched }
        if let crypt = section.crypt {
            guard crypt.iv.count == kCCBlockSizeAES128 else {
                EngineLog.emitLazy("[HLSIngest] EXT-X-MAP init section is encrypted and its key has no IV; failing fast for host fallback", category: .engine)
                throw HLSIngestError.encryptedNotSupported
            }
            guard let keyURL = HLSPlaylistParser.resolve(uri: crypt.keyURI, against: mediaURL) else { throw HLSIngestError.segmentDecryptFailed(reason: "unresolvable key URI") }
            let clear = try decryptSegment(fetched, key: try await fetchKeyForSegment(keyURL), crypt: crypt)
            if LiveSegmentFormat.isFragmentedMP4(clear) { return clear }
        }
        EngineLog.emitLazy("[HLSIngest] EXT-X-MAP init section is not fMP4 (\(fetched.count) B); failing fast for host fallback", category: .engine)
        throw HLSIngestError.unsupportedSegmentFormat
    }
    private func classifyFirstSegment(_ bytes: Data, initSection: Data?) throws {
        if initSection != nil {
            guard LiveSegmentFormat.isFragmentedMP4(bytes) else {
                EngineLog.emitLazy("[HLSIngest] EXT-X-MAP playlist whose first segment is not fMP4; failing fast for host fallback", category: .engine)
                throw HLSIngestError.unsupportedSegmentFormat
            }
            EngineLog.emitLazy("[HLSIngest] fMP4 segments (EXT-X-MAP): init section + fragments to the mp4 demuxer", category: .engine)
            publishSegmentFormat(hint: "mp4", packedOffset90k: nil); return
        }
        let format = LiveSegmentFormat.classify(bytes)
        switch role {
        case .mainVideo:
            guard format == .mpegts else { throw HLSIngestError.unsupportedSegmentFormat }
            publishSegmentFormat(hint: "mpegts", packedOffset90k: nil)
        case .companionAudio:
            switch format {
            case .mpegts: publishSegmentFormat(hint: "mpegts", packedOffset90k: nil)
            case .id3PackedAudio:
                guard let offset = PackedAudioID3.transportStreamTimestamp90k(in: bytes) else {
                    EngineLog.emitLazy("[HLSIngest] packed-audio companion: first segment has no parsable \"\(PackedAudioID3.appleTimestampOwner)\" PRIV timestamp; failing fast for host fallback", category: .engine)
                    throw HLSIngestError.demuxedAudioNotSupported
                }
                EngineLog.emitLazy("[HLSIngest] packed-audio companion: ADTS AAC with ID3 PRIV timestamp \(offset) (90 kHz, \(String(format: "%.3f", Double(offset) / 90000.0))s)", category: .engine)
                publishSegmentFormat(hint: "aac", packedOffset90k: offset)
            case .adtsAAC:
                EngineLog.emitLazy("[HLSIngest] packed-audio companion: raw ADTS first segment without leading ID3 tag; failing fast for host fallback", category: .engine)
                throw HLSIngestError.demuxedAudioNotSupported
            case nil: throw HLSIngestError.unsupportedSegmentFormat
            }
        }
    }
    private func publishSegmentFormat(hint: String, packedOffset90k: Int64?) {
        state.withLockUnchecked { $0.segmentFormatHint = hint; $0.packedAudioTimestampOffset90k = packedOffset90k }
        wakeFormatResolveWaiters()
    }
    private func wakeFormatResolveWaiters() { formatCondition.lock(); formatResolved = true; formatCondition.broadcast(); formatCondition.unlock() }

    // MARK: - Playlist Resolution & Companion Install
    private func resolveMediaPlaylistURL() async throws -> (URL, HLSMediaPlaylist?) {
        let (playlist, finalURL) = try await fetchInitialPlaylist(playlistURL)
        switch playlist {
        case .media(let media): return (finalURL, media)
        case .master(let master):
            guard role == .mainVideo else { throw HLSIngestError.demuxedAudioNotSupported }
            guard let best = master.variants.max(by: { $0.bandwidth < $1.bandwidth }),
                  let url = HLSPlaylistParser.resolve(uri: best.uri, against: finalURL) else { throw HLSIngestError.playlistInvalid(reason: "no usable variant") }
            if allowsCompanionAudio, let group = best.audioGroupID, master.demuxedAudioGroupIDs.contains(group) {
                let renditions = master.audioRenditions.filter { $0.groupID == group }
                guard let rendition = renditions.first(where: { $0.isDefault }) ?? renditions.first,
                      let audioURL = HLSPlaylistParser.resolve(uri: rendition.uri, against: finalURL) else {
                    EngineLog.emitLazy("[HLSIngest] variant audio is a separate rendition (group \"\(group)\") but its URI is unresolvable; failing fast for host fallback", category: .engine)
                    throw HLSIngestError.demuxedAudioNotSupported
                }
                EngineLog.emitLazy("[HLSIngest] demuxed audio rendition (group \"\(group)\", default=\(rendition.isDefault)): starting companion reader on \(audioURL.lastPathComponent)", category: .engine)
                let coordination = PartnerCoordination()
                coordination.markStarted(role: .mainVideo)
                coordination.record([credentialOrigin, playlistURL, finalURL, url], for: .mainVideo)
                coordination.record([credentialOrigin, audioURL], for: .companionAudio)
                if state.withLockUnchecked({ if $0.closed { return true }; $0.partnerCoordination = coordination; return false }) { coordination.markClosed(role: .mainVideo) }
                let companion = HLSLiveIngestReader(playlistURL: audioURL, httpHeaders: currentHeaders, role: .companionAudio,
                                                    credentialOrigin: credentialOrigin, partnerCoordination: coordination, transport: transport,
                                                    diagnosticContext: diagnosticContext, followsSessionHeaders: followsSessionHeaders)
                if let store = state.withLockUnchecked({ $0.headerStore }) { companion.adoptSessionHeaderStore(store) }
                companion.budgetSlotWaitSecondsForTesting = budgetSlotWaitSecondsForTesting
                installCompanion(companion, mainOrigins: [credentialOrigin, playlistURL, finalURL, url])
            }
            if let group = best.subtitleGroupID {
                let resolved = master.subtitleRenditions.filter { $0.groupID == group }.compactMap { r -> LiveSubtitleRenditionInfo? in
                    HLSPlaylistParser.resolve(uri: r.uri, against: finalURL).map {
                        LiveSubtitleRenditionInfo(name: r.name, language: r.language, isDefault: r.isDefault, isForced: r.isForced, playlistURL: $0)
                    }
                }
                state.withLockUnchecked { $0.subtitleRenditions = resolved }
                EngineLog.emitLazy("[HLSIngest] subtitle renditions in group \"\(group)\": \(resolved.count)"
                    + (resolved.isEmpty ? "" : " (" + resolved.map { $0.language ?? "und" }.joined(separator: ", ") + ")"), category: .engine)
            }
            EngineLog.emitLazy("[HLSIngest] master playlist: picked variant bandwidth=\(best.bandwidth)", category: .engine)
            return (url, nil)
        }
    }
    private func installCompanion(_ companion: HLSLiveIngestReader, mainOrigins: [URL]) {
        companion.setJoinCushion(joinCushionSeconds)
        if joinPoint != .liveEdge { companion.setJoinPoint(.playlistStart) }
        if state.withLockUnchecked({ if !$0.closed { $0.companionAudioReader = companion }; return $0.closed }) {
            companion.close()
        } else if mainOrigins.allSatisfy({ Self.allowsSpeculativeOverlap(readerOriginURL: $0, targetURL: companion.budgetOriginURL) }) {
            companion.startIfNeeded(attachingConsumer: false)
        }
    }

    // MARK: - Unified Retry Loops & Budgeted HTTP
    private func fetchInitialPlaylist(_ url: URL) async throws -> (HLSPlaylist, URL) {
        try await HLSIngestCore.retryLoop(
            admissionBudget: transport.deadlines.admissionRetry, initialNetworkBudget: Self.unreachableRetryBudget,
            quickBackoff: false, slotWaitOverride: { self.budgetSlotWaitSecondsForTesting }, afterDelivery: { false }
        ) { overcommit, pos, _, _ in
            try await self.fetchPlaylist(url, allowLeafOvercommit: overcommit, position: pos)
        }
    }
    private func refreshMediaPlaylist(_ mediaURL: URL, canReresolve: Bool) async throws -> (HLSMediaPlaylist, URL) {
        var url = mediaURL
        return try await HLSIngestCore.retryLoop(
            admissionBudget: transport.deadlines.admissionRetry, initialNetworkBudget: Self.unreachableRetryBudget,
            quickBackoff: false, slotWaitOverride: { self.budgetSlotWaitSecondsForTesting }, afterDelivery: { self.hasDeliveredSegment },
            onRetry: { attempts, delay, err in
                if attempts <= Self.loggedRetries || attempts % Self.retryLogStride == 0 {
                    EngineLog.emitLazy("[HLSIngest] playlist refresh failed (attempt \(attempts): \(EngineLog.summary(of: err))); retrying in \(String(format: "%.1f", delay))s", category: .engine)
                }
            }
        ) { overcommit, pos, attempts, elapsed in
            if attempts > 0 { url = Self.nextRefreshURL(after: attempts, current: url, sessionURL: mediaURL, loadedURL: self.playlistURL, canReresolve: canReresolve) }
            self.state.withLockUnchecked { $0.playlistRetryAfter = nil }
            do {
                let (playlist, finalURL) = try await self.fetchPlaylist(url, allowLeafOvercommit: overcommit, position: pos)
                guard case .media(let media) = playlist else { throw HLSIngestError.playlistInvalid(reason: "expected media playlist on refresh") }
                if attempts > 0 || url != mediaURL {
                    EngineLog.emitLazy("[HLSIngest] playlist refresh recovered after \(attempts) failed attempt(s) in \(String(format: "%.1f", elapsed))s" + (url != mediaURL ? " through the loaded URL" : ""), category: .engine)
                }
                return (media, finalURL)
            } catch let e as HLSIngestCore.BudgetAdmissionTimeoutError { throw e }
              catch is CancellationError { throw CancellationError() }
              catch let e as HLSIngestError {
                guard case .playlistUnreachable(let s) = e else { throw e }
                if Self.isGoneStatus(s) {
                    guard canReresolve, url == mediaURL else { throw e }
                    EngineLog.emitLazy("[HLSIngest] media playlist answered \(s); asking the loaded URL for a fresh one", category: .engine)
                    url = self.playlistURL; throw HLSIngestCore.RetryDirective.immediate
                }
                throw HLSIngestCore.RetryDirective.retry(.init(error: e, status: s, retryAfter: self.state.withLockUnchecked { $0.playlistRetryAfter }))
            } catch {
                if (error as? URLError)?.code == .cancelled { throw error }
                throw HLSIngestCore.RetryDirective.retry(.init(error: error, status: nil, retryAfter: self.state.withLockUnchecked { $0.playlistRetryAfter }))
            }
        }
    }
    private func fetchSegment(_ url: URL, duration: Double, byteRange: HLSByteRange?) async throws -> Data {
        let limit = BoundedFetch.segmentLimit(forDuration: duration)
        return try await HLSIngestCore.retryLoop(
            admissionBudget: transport.deadlines.admissionRetry, initialNetworkBudget: Self.unreachableRetryBudget,
            quickBackoff: true, slotWaitOverride: { self.budgetSlotWaitSecondsForTesting }, afterDelivery: { self.hasDeliveredSegment }
        ) { overcommit, pos, _, _ in
            do {
                let (data, response): (Data, URLResponse)
                do {
                    (data, response) = try await self.budgeted(url, label: "ingest-segment", allowLeafOvercommit: overcommit, position: pos) {
                        try await BoundedFetch.data(for: self.makeRequest(url, byteRange: byteRange), session: self.session,
                                                    limit: limit, role: .hlsSegment, mergesIsolatedCookieJar: true)
                    }
                } catch is BoundedFetch.Exceeded { throw HLSIngestError.playlistInvalid(reason: "segment exceeds \(limit) bytes") }
                let http = response as? HTTPURLResponse, code = http?.statusCode ?? -1
                if (200..<300).contains(code) {
                    guard let byteRange else { return data }
                    return try byteRange.segmentBytes(from: data, status: code, contentRange: http?.value(forHTTPHeaderField: "Content-Range"))
                }
                if code == 404 { return Data() }
                if (400..<500).contains(code) && code != 429 { throw HLSIngestError.playlistUnreachable(status: code) }
                throw HLSIngestCore.RetryDirective.retry(.init(
                    error: HLSIngestError.playlistUnreachable(status: code), status: code,
                    retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)))
            } catch let e as HLSIngestCore.BudgetAdmissionTimeoutError { throw e }
              catch let e as HLSIngestCore.RetryDirective { throw e }
              catch let e as HLSIngestError { throw e }
              catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw error }
                throw HLSIngestCore.RetryDirective.retry(.init(error: error, status: nil, retryAfter: nil))
            }
        }
    }
    private func fetchKeyForSegment(_ url: URL, initialAttempt: (() async throws -> Data)? = nil) async throws -> Data {
        var usedInitial = false
        return try await HLSIngestCore.retryLoop(
            admissionBudget: transport.deadlines.admissionRetry, initialNetworkBudget: Self.unreachableRetryBudget,
            quickBackoff: true, slotWaitOverride: { self.budgetSlotWaitSecondsForTesting }, afterDelivery: { self.hasDeliveredSegment }
        ) { overcommit, pos, _, _ in
            if self.isClosed { throw CancellationError() }
            do {
                if !usedInitial, let initialAttempt { usedInitial = true; return try await initialAttempt() }
                return try await self.fetchKeyInternal(url, allowLeafOvercommit: overcommit, position: pos)
            } catch let e as HLSIngestCore.BudgetAdmissionTimeoutError { throw e }
              catch is CancellationError { throw CancellationError() }
              catch let f as HLSIngestCore.KeyHTTPFailure {
                if Task.isCancelled || self.isClosed { throw f.error }
                guard case .playlistUnreachable(let c) = f.error, !Self.isGoneStatus(c) else { throw f.error }
                throw HLSIngestCore.RetryDirective.retry(.init(error: f.error, status: c, retryAfter: f.retryAfter))
            } catch let e as HLSIngestError {
                if Task.isCancelled || self.isClosed { throw e }
                guard case .playlistUnreachable(let c) = e, !Self.isGoneStatus(c) else { throw e }
                throw HLSIngestCore.RetryDirective.retry(.init(error: e, status: c, retryAfter: nil))
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled || self.isClosed { throw error }
                throw HLSIngestCore.RetryDirective.retry(.init(error: error, status: nil, retryAfter: nil))
            }
        }
    }
    private func budgeted(
        _ url: URL, label: String, allowLeafOvercommit: Bool = false, position: OriginRequestBudget.QueuePosition? = nil,
        _ fetch: () async throws -> (Data, URLResponse)
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation(); guard !isClosed else { throw CancellationError() }
        let budget = OriginRequestBudget.shared, parents = [budgetOriginURL, credentialOrigin]
        let tickets: [OriginRequestBudget.Ticket]?
        // O(1) synchronous fast path: skip AbortSignal + Thread.detachNewThread when uncontended and unpaced.
        if let fast = budget.tryAcquireAllUncontended(for: url, parents: parents, label: label) {
            tickets = fast
        } else {
            let abortSignal = OriginRequestBudget.AbortSignal()
            let abortID: UInt64 = try state.withLockUnchecked { s in
                if s.closed { throw CancellationError() }
                s.nextBudgetAbortID &+= 1; s.activeBudgetAborts[s.nextBudgetAbortID] = abortSignal; return s.nextBudgetAbortID
            }
            defer { state.withLockUnchecked { _ = $0.activeBudgetAborts.removeValue(forKey: abortID) } }
            let slotWait = budgetSlotWaitSecondsForTesting ?? transport.deadlines.slotWait
            let overcommit: OriginRequestBudget.OvercommitPolicy = allowLeafOvercommit ? .learnedOnly : .pacerOnly
            tickets = await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    Thread.detachNewThread { [weak self] in
                        let acquired = budget.acquireAll(
                            for: url, parents: parents, label: label, timeout: slotWait, overcommit: overcommit,
                            abortSignal: abortSignal, shouldAbort: { abortSignal.isAborted || (self?.isClosed ?? true) }, position: position)
                        if let acquired, abortSignal.isAborted || (self?.isClosed ?? true) {
                            for t in acquired { budget.release(t) }; cont.resume(returning: nil); return
                        }
                        cont.resume(returning: acquired)
                    }
                }
            } onCancel: { abortSignal.abort() }
            if abortSignal.isAborted { for t in tickets ?? [] { budget.release(t) }; throw CancellationError() }
        }
        defer { for t in tickets ?? [] { budget.release(t) } }
        try Task.checkCancellation(); guard !isClosed else { throw CancellationError() }
        if tickets == nil {
            throw HLSIngestCore.BudgetAdmissionTimeoutError(hasExplicitHostLimit: budget.isBlockedByExplicitHostLimit(for: url, parents: parents))
        }
        try transport.beginFetch(); defer { transport.endFetch() }
        let (data, response) = try await fetch()
        if let http = response as? HTTPURLResponse {
            if let respURL = http.url, let jar = transport.cookieStorage, let fields = http.allHeaderFields as? [String: String] {
                let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: respURL)
                if !cookies.isEmpty { jar.setCookies(cookies, for: respURL, mainDocumentURL: nil) }
            }
            if let finalURL = http.url, finalURL != url { budget.noteRedirect(from: url, to: finalURL) }
            if Self.refusalStatuses.contains(http.statusCode), label == "ingest-playlist" {
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                state.withLockUnchecked { $0.playlistRetryAfter = retryAfter }
            }
        }
        return (data, response)
    }
    func makeRequest(_ url: URL, byteRange: HLSByteRange? = nil) -> URLRequest {
        var request = URLRequest(engineURL: url)
        let allowed = RedirectHeaderPolicy.credentialsAllowed(from: credentialOrigin, to: url)
        if !RedirectHeaderPolicy.jarCookiesAllowed(from: credentialOrigin, to: url) { request.httpShouldHandleCookies = false }
        for (field, value) in RedirectHeaderPolicy.scoped(currentHeaders, grantedFor: credentialOrigin, sentTo: url) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if allowed, let callerCookie = request.value(forHTTPHeaderField: "Cookie"),
           let jarCookies = transport.cookieStorage?.cookies(for: url), !jarCookies.isEmpty {
            request.setValue(RedirectHeaderPolicy.mergeCookieHeader(callerCookieHeader: callerCookie, jarCookies: jarCookies), forHTTPHeaderField: "Cookie")
        }
        if let byteRange { request.setValue(byteRange.requestHeaderValue, forHTTPHeaderField: "Range") }
        return SourceNetworkDiagnostics.request(request, context: diagnosticContext)
    }
    private func fetchPlaylist(_ url: URL, allowLeafOvercommit: Bool = false, position: OriginRequestBudget.QueuePosition? = nil) async throws -> (HLSPlaylist, URL) {
        let (data, response) = try await budgeted(url, label: "ingest-playlist", allowLeafOvercommit: allowLeafOvercommit, position: position) {
            try await BoundedPlaylistFetch.data(for: self.makeRequest(url), session: self.session, limit: Self.maximumPlaylistBytes, mergesIsolatedCookieJar: true)
        }
        return try HLSIngestCore.parsePlaylistResponse(data: data, response: response, fallbackURL: url, nonUTF8Reason: "non-UTF8 playlist")
    }

    // MARK: - AES-128 Key Cache & Coalescing
    private func decryptSegment(_ ciphertext: Data, key: Data, crypt: HLSSegmentCrypt) throws -> Data {
        guard let pt = HLSSegmentDecryptor.decryptAES128CBC(ciphertext, key: key, iv: crypt.iv) else {
            EngineLog.emitLazy("[HLSIngest] AES-128-CBC decrypt failed (key=\(key.count)B iv=\(crypt.iv.count)B ct=\(ciphertext.count)B)", category: .engine)
            throw HLSIngestError.segmentDecryptFailed(reason: "AES-128-CBC failed")
        }
        return pt
    }
    private func hasCachedKey(for url: URL) -> Bool { transport.keyLock.withLock { transport.keyCache[url.absoluteString] != nil } }
    private func cancelInFlightKeyFetches(markClosed: Bool) {
        let owner = ObjectIdentifier(self)
        let (tasks, waiters): ([Task<Void, Never>], [CheckedContinuation<Data, Error>]) = transport.keyLock.withLock {
            if markClosed { keyCacheClosed = true }
            var tasks: [Task<Void, Never>] = [], waiters: [CheckedContinuation<Data, Error>] = []
            for (k, entry) in Array(transport.inFlightKeyFetches) {
                let o = entry.cancelWaiters(forOwner: owner); waiters.append(contentsOf: o.continuations)
                if o.shouldAbortTask {
                    if transport.inFlightKeyFetches[k]?.id == entry.id { transport.inFlightKeyFetches.removeValue(forKey: k) }
                    if let t = entry.task { tasks.append(t) }
                }
            }
            return (tasks, waiters)
        }
        for t in tasks { t.cancel() }; for c in waiters { c.resume(throwing: CancellationError()) }
    }
    private func awaitSharedKeyFetch(_ entry: InFlightKeyFetch, waiterID: UInt64, cacheKey: String) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if let imm = transport.keyLock.withLock({ entry.attachWaiter(waiterID, continuation: cont) }) { cont.resume(with: imm) }
            }
        } onCancel: {
            let (cancelled, abortTask): (CheckedContinuation<Data, Error>?, Task<Void, Never>?) = transport.keyLock.withLock {
                let o = entry.cancelWaiter(waiterID); guard o.shouldAbortTask else { return (o.continuation, nil) }
                if transport.inFlightKeyFetches[cacheKey]?.id == entry.id { transport.inFlightKeyFetches.removeValue(forKey: cacheKey) }
                return (o.continuation, entry.task)
            }
            abortTask?.cancel(); cancelled?.resume(throwing: CancellationError())
        }
    }
    func fetchKey(_ url: URL) async throws -> Data {
        do { return try await fetchKeyInternal(url, allowLeafOvercommit: false) }
        catch is HLSIngestCore.BudgetAdmissionTimeoutError { throw URLError(.timedOut) }
        catch let f as HLSIngestCore.KeyHTTPFailure { throw f.error }
    }
    private func fetchKeyInternal(_ url: URL, allowLeafOvercommit: Bool, position: OriginRequestBudget.QueuePosition? = nil) async throws -> Data {
        try Task.checkCancellation()
        let cacheKey = url.absoluteString
        enum Lookup { case cached(Data), inFlight(InFlightKeyFetch, UInt64) }
        let lookup: Lookup = try transport.keyLock.withLock {
            if let cached = transport.keyCache[cacheKey] { return .cached(cached) }
            if keyCacheClosed { throw CancellationError() }
            if !allowLeafOvercommit, let existing = transport.inFlightKeyFetches[cacheKey] {
                return .inFlight(existing, existing.reserveWaiterID(owner: self))
            }
            transport.nextKeyFetchID &+= 1
            let fetchID = transport.nextKeyFetchID, entry = InFlightKeyFetch(id: fetchID)
            let waiterID = entry.reserveWaiterID(owner: self); transport.inFlightKeyFetches[cacheKey] = entry
            let transportRef = self.transport
            entry.task = Task<Void, Never> { [weak self] in
                var currentReader = self; let result: Result<Data, Error>
                while true {
                    guard let active = currentReader else { result = .failure(CancellationError()); break }
                    do {
                        result = .success(try await active.fetchKeyUncached(url, cacheKey: cacheKey, allowLeafOvercommit: allowLeafOvercommit, position: position))
                        break
                    } catch is CancellationError where !Task.isCancelled && active.isClosed {
                        if let fb = transportRef.keyLock.withLock({ entry.anyOpenReader() }), fb !== active { currentReader = fb; continue }
                        result = .failure(CancellationError()); break
                    } catch { result = .failure(error); break }
                }
                let waiters: [CheckedContinuation<Data, Error>] = transportRef.keyLock.withLock {
                    if transportRef.inFlightKeyFetches[cacheKey]?.id == fetchID { transportRef.inFlightKeyFetches.removeValue(forKey: cacheKey) }
                    return entry.finish(with: result)
                }
                for cont in waiters { cont.resume(with: result) }
            }
            return .inFlight(entry, waiterID)
        }
        switch lookup {
        case .cached(let data): return data
        case .inFlight(let entry, let waiterID):
            let data = try await awaitSharedKeyFetch(entry, waiterID: waiterID, cacheKey: cacheKey)
            try Task.checkCancellation(); return data
        }
    }
    private func fetchKeyUncached(_ url: URL, cacheKey: String, allowLeafOvercommit: Bool, position: OriginRequestBudget.QueuePosition? = nil) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await budgeted(url, label: "ingest-key", allowLeafOvercommit: allowLeafOvercommit, position: position) {
                try await BoundedFetch.data(for: self.makeRequest(url), session: self.session, limit: BoundedFetch.keyLimit, role: .hlsKey, mergesIsolatedCookieJar: true)
            }
        } catch is BoundedFetch.Exceeded { throw HLSIngestError.segmentDecryptFailed(reason: "key exceeds \(BoundedFetch.keyLimit) bytes") }
        let http = response as? HTTPURLResponse, status = http?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw HLSIngestCore.KeyHTTPFailure(error: .playlistUnreachable(status: status),
                                               retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        }
        guard data.count == kCCKeySizeAES128 else { throw HLSIngestError.segmentDecryptFailed(reason: "key length \(data.count) != 16") }
        storeKey(data, for: cacheKey); return data
    }
    func storeKey(_ data: Data, for cacheKey: String) {
        transport.keyLock.withLock {
            if transport.keyCache.updateValue(data, forKey: cacheKey) == nil { transport.keyCacheOrder.append(cacheKey) }
            while transport.keyCacheOrder.count > Self.maximumCachedKeys { transport.keyCache[transport.keyCacheOrder.removeFirst()] = nil }
        }
    }
}
