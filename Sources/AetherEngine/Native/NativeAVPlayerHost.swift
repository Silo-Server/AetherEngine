import Foundation
import AVFoundation
import AVKit
import Combine
#if os(iOS) || os(tvOS) || os(visionOS)
import MediaPlayer
import UIKit
#endif

struct PrematureEndReading: Sendable { let playhead: Double; let seekableEnd: Double?; let loadedEnd: Double? }
struct SeekBufferSnapshot: Sendable { let bufferedEnd: Double; let targetIsland: Double }

/// AVPlayer + AVPlayerLayer host for loopback HLS-fMP4 and `nativeRemoteHLS` playback.
/// Wire `hostDelegate` (`PlaybackHostDelegate`) for zero-Combine callbacks; internal `@Published` mirrors stay until Wave 4.
@MainActor
final class NativeAVPlayerHost {

    // MARK: - Delegate & published mirrors

    weak var hostDelegate: (any PlaybackHostDelegate)?

    @Published private(set) var isReady: Bool = false
    private(set) var currentTime: Double = 0
    private(set) var renderedTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var rate: Float = 0
    private(set) var failure: PlaybackErrorInfo?
    private(set) var didReachEnd: Bool = false
    @Published private(set) var isVideoReadyForDisplay: Bool = false
    private(set) var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    private(set) var waitingReason: AVPlayer.WaitingReason?
    @Published private(set) var stallCount: Int = 0
    private(set) var endFailureCount: Int = 0
    private(set) var seekableEnd: Double = 0
    private(set) var seekableStart: Double = 0
    @Published private(set) var pendingDisplayRejection: DisplayRejection?
    private(set) var pendingSoftwarePathEscalation: SoftwarePathEscalation.Request?
    private(set) var pendingStereoRefusal: String?
    private(set) var detectedVideoFormat: VideoFormat?
    private(set) var detectedVideoFrameRate: Double?
    private(set) var detectedVideoCodecName: String?
    private(set) var detectedVideoDescription: RemoteHLSStreamDescription.Video?
    private(set) var detectedAudioTracks: [RemoteHLSStreamDescription.AudioReading] = []
    private(set) var remoteHLSVideoCarriageRejected = false
    private(set) var remoteHLSOriginRefused = false
    private(set) var loadedVideoRanges: [(Double, Double)] = []

    // MARK: - Output, hooks & session state

    let playerLayer: AVPlayerLayer
    let avPlayer: AVPlayer
    let ownsNowPlayingSession: Bool
    #if os(iOS) || os(tvOS) || os(visionOS)
    private(set) var nowPlayingSession: MPNowPlayingSession?
    #endif

    private(set) var sessionContract = SessionLoadContract()
    private(set) var mountedStartPosition: Double?
    private(set) var liveRebufferResumeTarget: Double?
    private(set) var retiredItemTransferredBytes: Int64 = 0
    private(set) var retiredItemDroppedFrames: Int = 0
    private(set) var stereoRefusalFallbackArmed = false
    private(set) var lastSuppressedStartupFailure: String?
    private(set) var seekInFlight: Bool = false
    private(set) var latestSeekRenderedTimePublished = false
    private(set) var lastSeekItemSeconds: Double?
    private(set) var sessionID: Int = 0
    var itemGeneration: Int { sessionID }
    var currentPlayerItem: AVPlayerItem? { playerItem }

    var upstreamTrustRefusal: (@Sendable () -> Int?)?
    var iFramePlaylistWithheld: (@Sendable () -> Bool)?
    var softwarePathAvailability: (@MainActor () -> SoftwarePathEscalation.Availability?)?
    var endJudgeSeconds: ((Double) -> Double)?
    var onVideoPresentationRecovery: ((VideoPresentationProgress.Action, Double) -> Void)?
    var onWillAttachItem: (@MainActor () -> Void)?
    var startupReadinessGateActive: Bool = false

    var pictureInPictureActive = false {
        didSet {
            if pictureInPictureActive, let output = videoHealth.output {
                playerItem?.remove(output); videoHealth.output = nil; videoHealth.frameProgress.reset()
            }
        }
    }

    var backgroundAudioAllowed = false {
        didSet {
            #if os(iOS)
            avPlayer.audiovisualBackgroundPlaybackPolicy = Self.backgroundPlaybackPolicy(allowed: backgroundAudioAllowed)
            #endif
        }
    }

    nonisolated static func backgroundPlaybackPolicy(allowed: Bool) -> AVPlayerAudiovisualBackgroundPlaybackPolicy {
        allowed ? .continuesIfPossible : .automatic
    }

    // MARK: - Private state & constants

    private struct LiveJoinState {
        var armed = false, spent = false, probeInFlight = false, thinLogged = false, noDecisionLogged = false
        var notReadyLogged = false, notReadyAskedAgain = false, witnessStarted = false, cutShort = false
    }

    private struct VideoHealthState {
        var output: AVPlayerItemVideoOutput? = nil, frameProgress = VideoFrameProgress()
        var frameSampleAt: Double? = nil, frameSummaryAt: Double? = nil, healthSummaryAt: Double? = nil
        var presentation = VideoPresentationProgress(), hasPresented = false
    }

    private struct ActiveTasks {
        var videoFrame: Task<Void, Never>? = nil, carriageWatchdog: Task<Void, Never>? = nil
        var carriageProbe: Task<Void, Never>? = nil, readinessDeadline: Task<Void, Never>? = nil, assetProbe: Task<Void, Never>? = nil
        mutating func cancelAll() {
            videoFrame?.cancel(); videoFrame = nil; carriageWatchdog?.cancel(); carriageWatchdog = nil
            carriageProbe?.cancel(); carriageProbe = nil; readinessDeadline?.cancel(); readinessDeadline = nil
            assetProbe?.cancel(); assetProbe = nil
        }
    }

    private static var nextSessionID: Int = 0
    private var playerItem: AVPlayerItem? = nil, sourceDiagnosticContext: SourceNetworkDiagnostics.Context? = nil
    private var failureConfirmToken: Int = 0, startupEndConfirmItem: ObjectIdentifier? = nil
    private var routedFailures: [ItemFailureEvent: (item: ObjectIdentifier, framed: Bool, route: ItemFailureRoute)] = [:]
    /// The first play waiting for ready, with the timer that ends the wait.
    private var heldPlay: (session: Int, cap: Task<Void, Never>)? { didSet { oldValue?.cap.cancel() } }
    private var firstPlayAsked = false
    private var hasEverPlayed = false, isLiveSession = false, liveRebufferResumeIssued = false
    private var surfaceEndFailures = false, ingestFallbackArmed = false, didSampleSettledRoute = false, playIntent = false
    private var prematureEndRecoveryAttempts: Int = 0, lastPrematureEndRecoveryPlayhead: Double? = nil
    private var prematureEndRecoveryInFlight = false, publishedClockPeak: (seconds: Double, uptimeNanos: UInt64)? = nil
    private var carriageProbeEvidence: RemoteHLSIngestFallback.CarriageEvidence = .pending
    private var seekGeneration: UInt64 = 0, mountSeekPending = false
    private var pendingExternalMetadata: [AVMetadataItem] = [], pendingNowPlayingInfo: [String: Any] = [:]
    private var timeObserver: Any? = nil, timeControlObservation: NSKeyValueObservation? = nil
    private var observations: [NSKeyValueObservation] = [], notificationObservers: [NSObjectProtocol] = []
    private var liveJoin = LiveJoinState(), videoHealth = VideoHealthState(), tasks = ActiveTasks()
    nonisolated(unsafe) private var loadStartTime = DispatchTime.now()
    private var itemDiagnostics: AVPlayerItemDiagnostics? = nil, retiringDiagnostics: [ObjectIdentifier: AVPlayerItemDiagnostics] = [:]
    private var counterGeneration = 0, reportedIncompleteRetirement = false
    private let diagnosticPool: ItemDiagnosticReadPool, diagnosticRead: AVPlayerItemDiagnostics.Read

    static let carriageWatchdogTickSeconds = 0.5
    static let carriageProbeReadinessTickSeconds = 0.05
    static let carriageProbeReadinessTicks = 400
    static let deferredFailureConfirmSeconds: Double = 5
    nonisolated static let hlsPlaylistMIMEType = "application/vnd.apple.mpegurl"
    nonisolated static let offMainReadQueue = DispatchQueue(label: "engine.avplayerhost.avfread", qos: .userInitiated)
    nonisolated static let minimumLiveJoinBufferAhead: Double = 1.5
    nonisolated static let maximumLiveRebufferTargetMargin: Double = 1.0
    nonisolated static let liveJoinHoldWitnessInterval: Double = 0.25
    nonisolated static let liveJoinHoldWitnessSamples: Int = 20

    #if DEBUG
    var readinessDeadlineForTesting: Task<Void, Never>? { tasks.readinessDeadline }
    var readbackTracksForTesting: ((AVPlayerItem) -> [AVPlayerItemTrack])?
    var prematureEndReadForTesting: (@MainActor () async -> PrematureEndReading)?
    var prematureEndUptimeForTesting: UInt64?
    var prematureEndAttemptsForTesting: Int { prematureEndRecoveryAttempts }
    func preparePrematureEndForTesting(duration: Double, playhead: Double, peak: (seconds: Double, uptimeNanos: UInt64)?) {
        sessionID += 1; self.duration = duration; currentTime = playhead; publishedClockPeak = peak
        playIntent = true; didReachEnd = false; prematureEndRecoveryAttempts = 0; lastPrematureEndRecoveryPlayhead = nil
    }
    func recoverFromPrematureEndForTesting() async -> Bool { await recoverFromPrematureEnd() }
    func adoptItemForTesting(_ item: AVPlayerItem) { playerItem = item; routedFailures = [:]; startupEndConfirmItem = nil }
    func markPlayedForTesting() { hasEverPlayed = true }
    func setSeekableRangeForTesting(start: Double, end: Double) { seekableStart = start; seekableEnd = end }
    #endif

    private var prematureEndUptimeNanos: UInt64 {
        #if DEBUG
        if let prematureEndUptimeForTesting { return prematureEndUptimeForTesting }
        #endif
        return DispatchTime.now().uptimeNanoseconds
    }

    private func log(_ msg: @autoclosure () -> String, sid: Int? = nil) {
        EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid ?? sessionID) \(msg())", category: .engine)
    }

    // MARK: - Init & Now Playing

    init(ownsNowPlayingSession: Bool = false, diagnosticPool: ItemDiagnosticReadPool = .shared,
         diagnosticRead: @escaping AVPlayerItemDiagnostics.Read = ItemDiagnosticSnapshot.read) {
        self.diagnosticPool = diagnosticPool; self.diagnosticRead = diagnosticRead
        let player = AVPlayer()
        self.avPlayer = player; self.playerLayer = AVPlayerLayer(player: player)
        self.playerLayer.videoGravity = .resizeAspect; self.ownsNowPlayingSession = ownsNowPlayingSession
        #if os(iOS) || os(tvOS) || os(visionOS)
        if ownsNowPlayingSession {
            let session = MPNowPlayingSession(players: [player])
            session.automaticallyPublishesNowPlayingInfo = true
            session.becomeActiveIfPossible(completion: { _ in })
            nowPlayingSession = session
        }
        #endif
    }

    func becomeActiveNowPlaying() {
        #if os(iOS) || os(tvOS) || os(visionOS)
        nowPlayingSession?.becomeActiveIfPossible(completion: { _ in })
        #endif
    }

    func setNowPlayingInfo(_ info: [String: Any]) {
        pendingNowPlayingInfo = info
        #if os(iOS) || os(tvOS) || os(visionOS)
        guard ownsNowPlayingSession else { return }
        playerItem?.nowPlayingInfo = info.isEmpty ? nil : info
        #endif
    }

    func armStereoRefusalFallback(_ armed: Bool) { stereoRefusalFallbackArmed = armed; pendingStereoRefusal = nil }

    var startupDisplayRejectionCode: Int? {
        guard let item = playerItem, item.status == .failed else { return nil }
        return displayRejectionCode(of: item)
    }

    private func displayRejectionCode(of item: AVPlayerItem) -> Int? {
        guard let error = item.error as NSError? else { return nil }
        let withheld = iFramePlaylistWithheld?() ?? false
        guard MasterFallbackDecision.isMasterRejection(
            error, mediaErrorCodes: item.errorLog()?.events.map(\.errorStatusCode) ?? [],
            iFramePlaylistWithheld: withheld) else { return nil }
        let code = MasterFallbackDecision.rejectionCode(for: error, iFramePlaylistWithheld: withheld)
        return MasterFallbackDecision.isDisplayRejectionCode(code) ? code : nil
    }

    private func noteSeekLanding(_ seconds: Double?) {
        lastSeekItemSeconds = seconds.flatMap { $0.isFinite && $0 > 0.001 ? $0 : nil }
    }

    // MARK: - Session Contract & Lifecycle

    nonisolated static func assetCreationOptions(
        httpHeaders: [String: String], declaresHLSPlaylist: Bool = false
    ) -> [String: Any]? {
        var options: [String: Any] = [:]
        if !httpHeaders.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = httpHeaders }
        if declaresHLSPlaylist { options[AVURLAssetOverrideMIMETypeKey] = hlsPlaylistMIMEType }
        return options.isEmpty ? nil : options
    }

    nonisolated static func liveEdgeOffset(cushionSeconds: Double, recommendedSeconds: Double) -> Double {
        guard recommendedSeconds.isFinite, recommendedSeconds > 0 else { return cushionSeconds }
        return max(cushionSeconds, recommendedSeconds)
    }

    /// Skip the zero-tolerance mount seek at 0 ONLY on static `.vod` playlists when `startPosition == nil`.
    /// `.event` (including sequential append VOD) MUST still seek to 0 so AVPlayer does not anchor at the edge.
    nonisolated static func shouldSkipMountSeek(
        skipInitialSeek: Bool, startPosition: Double?, playlistType: HLSPlaylistType?
    ) -> Bool {
        skipInitialSeek || (startPosition == nil && playlistType == .vod)
    }

    struct SessionLoadContract: Sendable, Equatable {
        var isLive: Bool = false
        var liveJoinStartsImmediately: Bool = false
        /// The on-demand loopback route: its media comes from disk, so the item is ready within a moment.
        var holdsFirstPlayUntilReady: Bool = false
        var forwardBufferDuration: Double = 4.0
        var liveEdgeOffsetSeconds: Double?
        var surfaceEndFailures: Bool = false
        var httpHeaders: [String: String] = [:]
        var declaresHLSPlaylistMIMEType: Bool = false
        var armIngestFallback: Bool = false
        var readinessDeadline: Double?
        var audioIsAtmosStreamCopy: Bool = false
        var nativeVideoFrameDiagnostics: Bool = false
        var nativeVideoFrameRecovery: Bool = false
        var isRemoteHLS: Bool = false
        var liveRebufferResumeSeconds: Double?
        var playlistType: HLSPlaylistType? = nil
    }

    /// Where a film is still on its way to start.
    var pendingMountPosition: Double? { mountSeekPending && !isLiveSession ? mountedStartPosition : nil }

    func swapItem(url: URL, startPosition: Double?, skipInitialSeek: Bool = false) {
        load(url: url, startPosition: startPosition, skipInitialSeek: skipInitialSeek,
             inPlaceSwap: true, diagnosticContext: sourceDiagnosticContext, contract: sessionContract)
    }

    func load(url: URL, startPosition: Double?, perFrameHDR: Bool = true, skipInitialSeek: Bool = false,
              inPlaceSwap: Bool = false, diagnosticContext: SourceNetworkDiagnostics.Context? = nil,
              contract: SessionLoadContract) {
        let outgoingDiagnostics = inPlaceSwap ? itemDiagnostics : nil
        unloadCurrentItem(inPlaceSwap: inPlaceSwap)

        sessionContract = contract; sourceDiagnosticContext = diagnosticContext
        let skipMountSeek = Self.shouldSkipMountSeek(
            skipInitialSeek: skipInitialSeek, startPosition: startPosition, playlistType: contract.playlistType)
        mountedStartPosition = skipInitialSeek ? nil : (startPosition ?? 0)
        noteSeekLanding(mountedStartPosition)
        mountSeekPending = Self.mountHoldsClock(
            inPlaceSwap: inPlaceSwap, skipInitialSeek: skipMountSeek,
            startPosition: startPosition, isLive: contract.isLive)
        if mountSeekPending, !inPlaceSwap, let startPosition {
            currentTime = startPosition; renderedTime = startPosition
            hostDelegate?.playbackHost(self, didUpdateClock: startPosition, renderedTime: startPosition, bufferedPosition: nil)
        }
        surfaceEndFailures = contract.surfaceEndFailures; ingestFallbackArmed = contract.armIngestFallback
        isLiveSession = contract.isLive
        liveJoin = LiveJoinState(armed: contract.isLive && contract.liveJoinStartsImmediately)
        liveRebufferResumeTarget = Self.liveRebufferResumeTarget(
            isLive: contract.isLive, requested: contract.liveRebufferResumeSeconds,
            forwardBufferDuration: contract.forwardBufferDuration)
        liveRebufferResumeIssued = false
        if let requested = contract.liveRebufferResumeSeconds, let target = liveRebufferResumeTarget, target < requested {
            log("AE#1168 live rebuffer target \(String(format: "%.2f", requested))s lowered to \(String(format: "%.2f", target))s: AVPlayer buffers at most \(String(format: "%.1f", contract.forwardBufferDuration))s ahead on this route")
        }
        Self.nextSessionID += 1; sessionID = Self.nextSessionID
        let sid = sessionID
        onWillAttachItem?()
        let loadStart = DispatchTime.now(); loadStartTime = loadStart
        let urlStr = url.absoluteString
        log("load url=\(urlStr) startPos=\(startPosition.map { String(format: "%.2fs", $0) } ?? "nil") headers=\(contract.httpHeaders.isEmpty ? "none" : "\(contract.httpHeaders.count)")\(contract.declaresHLSPlaylistMIMEType ? " mime=hls(body)" : "")", sid: sid)
        log("layer.isReadyForDisplay=\(playerLayer.isReadyForDisplay) t+0.00s (carried in from the previous item when true)", sid: sid)

        observations.append(playerLayer.observe(\.isReadyForDisplay, options: []) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) layer.isReadyForDisplay=\(ready) t+\(String(format: "%.2f", Self.secondsSince(loadStart)))s", category: .engine)
            Task { @MainActor in
                guard let self, self.sessionID == sid else { return }
                self.isVideoReadyForDisplay = ready
                if ready { self.videoHealth.hasPresented = true; self.hostDelegate?.playbackHostDidBecomeReadyForDisplay(self) }
            }
        })

        let asset = AVURLAsset(url: url, options: Self.assetCreationOptions(
            httpHeaders: contract.httpHeaders, declaresHLSPlaylist: contract.declaresHLSPlaylistMIMEType))
        let item = AVPlayerItem(asset: asset)
        AudioRatePolicy.apply(to: item)
        item.preferredForwardBufferDuration = contract.forwardBufferDuration
        if contract.isLive, let offset = contract.liveEdgeOffsetSeconds {
            item.configuredTimeOffsetFromLive = CMTime(seconds: offset, preferredTimescale: 1000)
            item.automaticallyPreservesTimeOffsetFromLive = true
            observations.append(item.observe(\.recommendedTimeOffsetFromLive, options: [.initial]) { [weak self] item, _ in
                let recommended = item.recommendedTimeOffsetFromLive.seconds
                Task { @MainActor in
                    guard let self, self.sessionID == sid, let current = self.playerItem else { return }
                    let target = Self.liveEdgeOffset(cushionSeconds: offset, recommendedSeconds: recommended)
                    guard target > offset, current.configuredTimeOffsetFromLive.seconds < target else { return }
                    current.configuredTimeOffsetFromLive = CMTime(seconds: target, preferredTimescale: 1000)
                }
            })
        }
        item.appliesPerFrameHDRDisplayMetadata = perFrameHDR
        #if !os(macOS)
        if !pendingExternalMetadata.isEmpty { item.externalMetadata = pendingExternalMetadata }
        #endif
        #if os(iOS) || os(tvOS) || os(visionOS)
        if ownsNowPlayingSession { item.nowPlayingInfo = pendingNowPlayingInfo.isEmpty ? nil : pendingNowPlayingInfo }
        #endif
        if contract.armIngestFallback {
            startCarriageProbe(asset: asset, url: url, httpHeaders: contract.httpHeaders, diagnosticContext: diagnosticContext)
        }
        playerItem = item
        let diagnostics = AVPlayerItemDiagnostics(item: item, pool: diagnosticPool, read: diagnosticRead)
        itemDiagnostics = diagnostics
        diagnostics.onSnapshot = { [weak self, weak diagnostics] snapshot, request in
            guard let self, let diagnostics, self.sessionID == sid, self.itemDiagnostics === diagnostics else { return }
            self.consumeDiagnostics(snapshot, request: request, reader: diagnostics, sid: sid)
        }
        failure = nil; routedFailures = [:]; startupEndConfirmItem = nil
        pendingDisplayRejection = nil; pendingSoftwarePathEscalation = nil; pendingStereoRefusal = nil
        lastSuppressedStartupFailure = nil; isReady = false; seekableEnd = 0; seekableStart = 0
        if let budget = contract.readinessDeadline { startReadinessDeadline(item: item, budgetSeconds: budget) }

        installObservers(item: item, urlStr: urlStr, sid: sid, contract: contract)
        avPlayer.replaceCurrentItem(with: item)
        if contract.nativeVideoFrameDiagnostics || contract.nativeVideoFrameRecovery { startVideoFrameDiagnostics(item: item, session: sid) }
        if let outgoingDiagnostics { retireItemCounters(outgoingDiagnostics) }

        // Gate logging-only asset.load XPCs off healthy startup while preserving build-123 .unknown recovery.
        tasks.assetProbe = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !Task.isCancelled, self.sessionID == sid,
                  let current = self.playerItem, current.status == .unknown else { return }
            await self.probeAssetKeysForDiagnostics(asset: current.asset, urlStr: urlStr, sid: sid)
        }

        if !skipMountSeek {
            log("mount seek: item axis \(String(format: "%.2f", startPosition ?? 0))s (startPosition=\(startPosition.map { String(format: "%.2f", $0) } ?? "nil"), live=\(contract.isLive))", sid: sid)
            avPlayer.seek(to: CMTime(seconds: startPosition ?? 0, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                guard finished else { return }
                Task { @MainActor in
                    guard let self, self.sessionID == sid,
                          Self.mountSeekCompletionLands(itemIsReadyToPlay: self.playerItem?.status == .readyToPlay) else { return }
                    self.mountSeekPending = false
                }
            }
        }
    }

    private func observeNotification(_ name: Notification.Name, object: Any?, _ body: @escaping @Sendable (Notification) -> Void) {
        notificationObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main, using: body))
    }

    private func installObservers(item: AVPlayerItem, urlStr: String, sid: Int, contract: SessionLoadContract) {
        // AE#998: never pass .new or .old in KVO options; always read properties directly on the observed object.
        observations.append(item.observe(\.seekableTimeRanges, options: [.initial]) { [weak self] item, _ in
            let end = Self.seekableEnd(from: item.seekableTimeRanges), start = Self.seekableStart(from: item.seekableTimeRanges)
            Task { @MainActor in
                guard let self, self.sessionID == sid else { return }
                self.seekableEnd = end; self.seekableStart = start
                self.hostDelegate?.playbackHost(self, didUpdateLiveEdge: end)
            }
        })
        observations.append(item.observe(\.loadedTimeRanges, options: [.initial]) { [weak self] item, _ in
            let ranges = item.loadedTimeRanges.map { value -> (Double, Double) in
                let r = value.timeRangeValue; return (r.start.seconds, (r.start + r.duration).seconds)
            }
            Task { @MainActor in
                guard let self, self.sessionID == sid else { return }
                self.loadedVideoRanges = ranges
                self.hostDelegate?.playbackHost(self, didUpdateLoadedVideoRanges: ranges)
                self.resumeLiveRebufferIfDeepEnough()
            }
        })
        if contract.isRemoteHLS {
            // A paused start has no play callback to pick up tracks that appear after readiness.
            observations.append(item.observe(\.tracks, options: []) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, self.sessionID == sid, self.isReady, self.failure == nil,
                          let current = self.playerItem else { return }
                    if self.detectedVideoFormat == nil { await self.publishDetectedVideoFormat(from: current) }
                    if self.detectedAudioTracks.isEmpty { await self.publishDetectedAudioTracks(from: current) }
                }
            })
        }
        observations.append(item.observe(\.status, options: []) { [weak self] item, _ in
            let status = item.status, nsErr = item.error as NSError?
            let desc = item.error?.localizedDescription ?? "AVPlayerItem failed (no description)"
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) item.status=\(Self.statusName(status))\(nsErr.map { " err=\($0.domain)/\($0.code) '\($0.localizedDescription)'" } ?? "")", category: .engine)
            if status == .failed, let underlying = nsErr?.userInfo[NSUnderlyingErrorKey] as? NSError {
                EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) item.error.underlying=\(underlying.domain)/\(underlying.code) '\(underlying.localizedDescription)'", category: .engine)
            }
            Task { @MainActor in
                guard let self, self.sessionID == sid, let current = self.playerItem else { return }
                await self.handleItemStatusChange(status, desc: desc, item: current, urlStr: urlStr, sid: sid)
            }
        })
        observations.append(avPlayer.observe(\.rate, options: []) { [weak self] player, _ in
            let rate = player.rate
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) rate=\(rate)", category: .engine)
            Task { @MainActor in guard let self, self.sessionID == sid else { return }; self.rate = rate }
        })
        observations.append(avPlayer.observe(\.reasonForWaitingToPlay, options: []) { [weak self] player, _ in
            let reason = player.reasonForWaitingToPlay?.rawValue
            Task { @MainActor in
                guard let self, self.sessionID == sid else { return }
                let mapped = reason.map(AVPlayer.WaitingReason.init(rawValue:))
                self.waitingReason = mapped
                self.hostDelegate?.playbackHost(self, didChangeWaitingReason: mapped)
                if let reason { self.startLiveJoinImmediatelyIfHolding(waitingReason: reason) }
                self.resumeLiveRebufferIfDeepEnough()
            }
        })
        timeControlObservation = avPlayer.observe(\.timeControlStatus, options: []) { [weak self] player, _ in
            let status = player.timeControlStatus
            let statusStr: String
            switch status {
            case .paused: statusStr = "paused"
            case .waitingToPlayAtSpecifiedRate: statusStr = "waitingToPlay"
            case .playing: statusStr = "playing"
            @unknown default: statusStr = "@unknown"
            }
            let waitingReason = player.reasonForWaitingToPlay?.rawValue, reason = waitingReason ?? "-"
            let elapsed = Self.secondsSince(self?.loadStartTime ?? DispatchTime.now())
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) timeControlStatus=\(statusStr) reason=\(reason) t+\(String(format: "%.2f", elapsed))s", category: .engine)
            Task { @MainActor in
                guard let self, self.sessionID == sid else { return }
                if status == .paused, self.prematureEndRecoveryInFlight { return }
                let mappedReason = waitingReason.map(AVPlayer.WaitingReason.init(rawValue:))
                self.waitingReason = mappedReason; self.timeControlStatus = status
                self.hostDelegate?.playbackHost(self, didChangeTimeControlStatus: status, waitingReason: mappedReason)
                self.startLiveJoinImmediatelyIfHolding(waitingReason: reason)
                if status == .playing { self.liveRebufferResumeIssued = false }
                self.resumeLiveRebufferIfDeepEnough()
                if status == .playing,
                   Self.playingIsThisItemsRoll(itemIsReadyToPlay: self.playerItem?.status == .readyToPlay) {
                    self.hasEverPlayed = true
                    self.mountSeekPending = false
                }
                if status == .playing, !self.didSampleSettledRoute {
                    self.didSampleSettledRoute = true
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        guard let self, self.sessionID == sid, let current = self.playerItem else { return }
                        Self.dumpAudioRoute(sid: sid, phase: "settled")
                        await Self.warnIfSurroundExceedsRoute(current, sid: sid, isAtmosStreamCopy: contract.audioIsAtmosStreamCopy)
                        await self.publishDetectedVideoFormat(from: current)
                        await self.publishDetectedAudioTracks(from: current)
                    }
                }
            }
        }

        observeNotification(AVPlayerItem.newErrorLogEntryNotification, object: item) { [weak self] _ in
            MainActor.assumeIsolated { guard let self, self.sessionID == sid else { return }; self.itemDiagnostics?.request(.error) }
        }
        observeNotification(AVPlayerItem.newAccessLogEntryNotification, object: item) { [weak self] _ in
            MainActor.assumeIsolated { guard let self, self.sessionID == sid else { return }; self.itemDiagnostics?.request(.access) }
        }
        observeNotification(AVPlayerItem.failedToPlayToEndTimeNotification, object: item) { [weak self] notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) failedToPlayToEndTime\(err.map { " \($0.domain)/\($0.code) '\($0.localizedDescription)'" } ?? "")", category: .engine)
            let errorText = err?.localizedDescription
            MainActor.assumeIsolated {
                guard let self, self.sessionID == sid, let current = self.playerItem else { return }
                let desc = errorText ?? (self.surfaceEndFailures ? "The live stream stopped (the source could not continue)." : "Playback stopped (the source could not continue).")
                self.handleItemFailed(desc, item: current, event: .failedToPlayToEnd, error: err)
            }
        }
        observeNotification(AVPlayerItem.playbackStalledNotification, object: item) { [weak self] _ in
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) playbackStalled", category: .engine)
            MainActor.assumeIsolated {
                guard let self, self.sessionID == sid else { return }
                self.stallCount += 1; self.hostDelegate?.playbackHost(self, didStall: self.stallCount)
            }
        }
        observeNotification(AVPlayerItem.timeJumpedNotification, object: item) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.sessionID == sid, !self.seekInFlight, let current = self.playerItem else { return }
                self.noteSeekLanding(current.currentTime().seconds)
            }
        }
        observeNotification(AVPlayerItem.didPlayToEndTimeNotification, object: item) { [weak self] _ in
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) didPlayToEndTime", category: .engine)
            Task { @MainActor in
                guard let self, self.sessionID == sid else { return }
                if await self.recoverFromPrematureEnd() { return }
                guard self.sessionID == sid else { return }
                self.didReachEnd = true; self.hostDelegate?.playbackHostDidReachEnd(self)
            }
        }
        let reasonKey = AVPlayer.rateDidChangeReasonKey
        observeNotification(AVPlayer.rateDidChangeNotification, object: avPlayer) { [weak self] notification in
            let reason = (notification.userInfo?[reasonKey] as? String).map(AVPlayer.RateDidChangeReason.init(rawValue:))
            MainActor.assumeIsolated {
                guard let self, self.sessionID == sid else { return }
                let rate = self.avPlayer.rate, ready = self.playerItem?.status == .readyToPlay, old = self.playIntent
                let intent = (self.prematureEndRecoveryInFlight || !ready) ? old
                    : Self.playIntentAfterRateChange(reason: reason, rate: rate, current: old)
                self.log("rate change reason=\(reason?.rawValue ?? "nil") rate=\(rate) ready=\(ready) play intent \(old) -> \(intent)", sid: sid)
                self.playIntent = intent
            }
        }

        // 10 Hz periodic observer directly on main queue (MainActor.assumeIsolated avoids 10 heap Task allocs/sec).
        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            let value = time.seconds.isFinite ? time.seconds : 0
            MainActor.assumeIsolated {
                guard let self, self.sessionID == sid, !self.mountSeekPending else { return }
                self.renderedTime = value
                if !self.seekInFlight {
                    self.currentTime = value
                    if value >= (self.publishedClockPeak?.seconds ?? -.infinity) {
                        self.publishedClockPeak = (value, DispatchTime.now().uptimeNanoseconds)
                    }
                    self.observeVideoPresentation(clock: value)
                }
                self.hostDelegate?.playbackHost(self, didUpdateClock: self.currentTime, renderedTime: value, bufferedPosition: nil)
            }
        }
    }

    private func handleItemStatusChange(_ status: AVPlayerItem.Status, desc: String,
                                        item: AVPlayerItem, urlStr: String, sid: Int) async {
        switch status {
        case .readyToPlay:
            tasks.assetProbe?.cancel(); tasks.assetProbe = nil
            let dur = item.duration.seconds.isFinite ? item.duration.seconds : 0
            duration = dur; hostDelegate?.playbackHost(self, didUpdateDuration: dur)
            isReady = true; hostDelegate?.playbackHost(self, didChangeReady: true)
            if isHoldingFirstPlay { releaseHeldPlay() }
            if playIntent, avPlayer.timeControlStatus == .paused {
                log("readyToPlay with play intent but player parked (swallowed play() during item swap); re-issuing play()")
                avPlayer.play()
            }
            if timeControlStatus == .playing {
                hasEverPlayed = true; mountSeekPending = false; startLiveJoinImmediatelyIfHolding(waitingReason: "-")
            } else if timeControlStatus == .waitingToPlayAtSpecifiedRate {
                startLiveJoinImmediatelyIfHolding(waitingReason: avPlayer.reasonForWaitingToPlay?.rawValue ?? "-")
            }
            Task { @MainActor [weak self] in
                guard let self, self.sessionID == sid, let current = self.playerItem else { return }
                await Self.dumpPlayerItemTracks(current, sid: sid)
                Self.dumpAudioRoute(sid: sid, phase: "readyToPlay, route may still be negotiating")
            }
            await publishDetectedVideoFormat(from: item)
            await publishDetectedAudioTracks(from: item)
            guard sessionID == sid else { return }
            if ingestFallbackArmed, tasks.carriageWatchdog == nil { startVideoCarriageWatchdog(item: item) }
        case .failed:
            tasks.assetProbe?.cancel()
            itemDiagnostics?.request(.failure)
            tasks.assetProbe = Task { @MainActor [weak self] in
                guard let self, self.sessionID == sid, let current = self.playerItem else { return }
                await self.probeAssetKeysForDiagnostics(asset: current.asset, urlStr: urlStr, sid: sid)
            }
            handleItemFailed(desc, item: item)
        default: break
        }
    }

    private func probeAssetKeysForDiagnostics(asset: AVAsset, urlStr: String, sid: Int) async {
        for key in ["isPlayable", "tracks", "duration"] {
            guard !Task.isCancelled, sessionID == sid else { return }
            do {
                let detail: String
                switch key {
                case "isPlayable": detail = "value=\(try await asset.load(.isPlayable))"
                case "tracks": detail = "count=\(try await asset.load(.tracks).count)"
                case "duration": detail = "seconds=\(try await asset.load(.duration).seconds)"
                default: continue
                }
                log("asset.load(\(key)) ok url=\(urlStr) \(detail)", sid: sid)
            } catch {
                let nsErr = error as NSError
                log("asset.load(\(key)) failed: \(nsErr.domain)/\(nsErr.code) '\(nsErr.localizedDescription)' url=\(urlStr)", sid: sid)
                if let u = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError {
                    log("asset.load(\(key)) underlying=\(u.domain)/\(u.code) '\(u.localizedDescription)'", sid: sid)
                }
                await Self.dumpAssetTracks(asset, sid: sid, reason: "asset.load(\(key)).failed")
                return
            }
        }
    }

    nonisolated private static func statusName(_ status: AVPlayerItem.Status) -> String {
        switch status {
        case .unknown: return "unknown"
        case .readyToPlay: return "readyToPlay"
        case .failed: return "failed"
        @unknown default: return "@unknown"
        }
    }

    func tearDown() { unloadCurrentItem() }

    func prepareForItemHandover() {
        unloadCurrentItem(inPlaceSwap: true); resetDiagnosticCounters()
        currentTime = 0; renderedTime = 0; duration = 0; rate = 0
        waitingReason = nil; timeControlStatus = .paused; seekableEnd = 0
    }

    // MARK: - Failure handling & unified deferred confirmation

    nonisolated static func shouldSurfaceDeferredFailure(
        isPlaying: Bool, clockAtFailure: Double, clockNow: Double, threshold: Double = 0.5
    ) -> Bool { !isPlaying && !(clockNow > clockAtFailure + threshold) }

    nonisolated static func shouldCountEndFailureForRevive(
        surfaceEndFailures: Bool, hasEverPlayed: Bool, hasPresentedFrame: Bool
    ) -> Bool { !surfaceEndFailures && (hasEverPlayed || hasPresentedFrame) }

    nonisolated static func playIntentAfterRateChange(
        reason: AVPlayer.RateDidChangeReason?, rate: Float, current: Bool
    ) -> Bool { reason == .setRateCalled ? rate != 0 : current }

    private func offerToSoftwarePath(_ desc: String, item: AVPlayerItem, position: Double, error: NSError? = nil) -> Bool {
        let nsError = error ?? item.error as NSError?
        guard SoftwarePathEscalation.shouldEscalate(errorDomain: nsError?.domain, availability: softwarePathAvailability?()) else { return false }
        let at = position.isFinite ? String(format: "%.2f", position) + "s" : "an unreadable position"
        log("#561 AVPlayer refused the media (\(nsError?.domain ?? "?")/\(nsError?.code ?? 0)) at \(at); handing the session to the engine's own decoder instead of surfacing: \(desc)")
        let req = SoftwarePathEscalation.Request(
            domain: nsError?.domain ?? "", code: nsError?.code ?? 0,
            message: desc, positionSeconds: position.isFinite ? max(0, position) : 0)
        pendingSoftwarePathEscalation = req
        hostDelegate?.playbackHost(self, didRequestSoftwarePathEscalation: req)
        return true
    }

    func isCurrentItem(_ item: AVPlayerItem) -> Bool { playerItem === item }

    func failureRoute(for item: AVPlayerItem, event: ItemFailureEvent) -> ItemFailureRoute {
        let id = ObjectIdentifier(item), framed = hasEverPlayed || item.presentationSize != .zero
        if let routed = routedFailures[event], routed.item == id, event == .statusFailed || routed.framed == framed { return routed.route }
        let route = classifyFailure(of: item, event: event)
        routedFailures[event] = (id, framed, route)
        return route
    }

    private func classifyFailure(of item: AVPlayerItem, event: ItemFailureEvent) -> ItemFailureRoute {
        if event == .failedToPlayToEnd, !surfaceEndFailures {
            return Self.shouldCountEndFailureForRevive(surfaceEndFailures: false, hasEverPlayed: hasEverPlayed,
                                                       hasPresentedFrame: item.presentationSize != .zero)
                ? .reviveEndFailure : .confirmStartupEndFailure
        }
        return hasEverPlayed ? .confirmAfterPlayback : classifyStartupFailure(of: item)
    }

    private func classifyStartupFailure(of item: AVPlayerItem, error: NSError? = nil) -> ItemFailureRoute {
        if startupReadinessGateActive { return .readinessGate }
        let nsError = item.error as NSError? ?? error
        if let nsError, RemoteHLSIngestFallback.shouldRerouteOnOriginRefusal(
            domain: nsError.domain, code: nsError.code, armed: ingestFallbackArmed, alreadyRerouted: remoteHLSOriginRefused) {
            return .originRefusal
        }
        if let nsError {
            let withheld = iFramePlaylistWithheld?() ?? false
            if MasterFallbackDecision.isMasterRejection(
                nsError, mediaErrorCodes: item.errorLog()?.events.map(\.errorStatusCode) ?? [], iFramePlaylistWithheld: withheld) {
                if sessionContract.isRemoteHLS { return .remoteMasterRejection }
                return .displayRejection(code: MasterFallbackDecision.rejectionCode(for: nsError, iFramePlaylistWithheld: withheld))
            }
        }
        if stereoRefusalFallbackArmed { return .stereoRefusal }
        if SoftwarePathEscalation.shouldEscalate(errorDomain: nsError?.domain, availability: softwarePathAvailability?()) { return .softwarePath }
        return .surface
    }

    private func handleItemFailed(_ desc: String, item: AVPlayerItem,
                                  event: ItemFailureEvent = .statusFailed, error: NSError? = nil) {
        guard playerItem === item, !sessionContract.isRemoteHLS || failure == nil else { return }
        var route = failureRoute(for: item, event: event)
        // The notification can carry the refusal before item.error is set.
        if sessionContract.isRemoteHLS, route == .surface, let error, item.error == nil,
           classifyStartupFailure(of: item, error: error) == .remoteMasterRejection {
            route = .remoteMasterRejection
        }
        if route == .reviveEndFailure {
            endFailureCount += 1; hostDelegate?.playbackHost(self, didRecordEndFailure: endFailureCount); return
        }
        if route == .confirmStartupEndFailure, startupEndConfirmItem == ObjectIdentifier(item) {
            log("failedToPlayToEndTime again before the first frame; the running confirmation decides it"); return
        }
        failureConfirmToken &+= 1
        let token = failureConfirmToken
        switch route {
        case .confirmAfterPlayback: confirmFailureAfterPlayback(desc, item: item, token: token)
        case .confirmStartupEndFailure: confirmStartupEndFailure(desc, item: item, token: token, error: error)
        default: actOnStartupFailure(desc, item: item, route: route, error: error)
        }
    }

    private func actOnStartupFailure(_ desc: String, item: AVPlayerItem, route: ItemFailureRoute, error: NSError? = nil) {
        let failureError = item.error as NSError? ?? error, codeStr = failureError.map { String($0.code) } ?? "?"
        switch route {
        case .readinessGate:
            lastSuppressedStartupFailure = desc
            log("startup failure (code=\(codeStr)) held by the readiness gate\(displayRejectionCode(of: item).map { ", a display refusal (code=\($0))" } ?? ""): \(desc)")
        case .originRefusal:
            log("origin refused the native mount (\(failureError?.domain ?? "?")/\(failureError?.code ?? 0)); handing the session to the live ingest (AE#363)")
            remoteHLSOriginRefused = true; hostDelegate?.playbackHostDidRefuseRemoteHLSOrigin(self)
        case .remoteMasterRejection:
            tasks.carriageProbe?.cancel()
            tasks.carriageWatchdog?.cancel()
            ingestFallbackArmed = false
            let info = PlaybackErrorInfo(kind: .masterPlaylistRejected, message: desc, underlying: failureError)
            failure = info
            hostDelegate?.playbackHost(self, didFailWith: info)
        case .displayRejection(let rejection):
            log("startup .failed is a master rejection (code=\(rejection)); signalling engine for media fallback instead of surfacing")
            let info = DisplayRejection(code: rejection, message: desc, domain: failureError?.domain)
            pendingDisplayRejection = info; hostDelegate?.playbackHost(self, didRequestDisplayRejectionFallback: info)
        case .stereoRefusal:
            stereoRefusalFallbackArmed = false
            log("startup .failed on a 3D session (code=\(codeStr)); handing it to the engine to rebuild in 2D: \(desc)")
            pendingStereoRefusal = desc; hostDelegate?.playbackHost(self, didRequestStereoRefusalFallback: desc)
        case .softwarePath:
            if offerToSoftwarePath(desc, item: item, position: renderedTime, error: failureError) { return }
            surfaceStartupFailure(desc, error: failureError)
        case .surface, .confirmAfterPlayback, .reviveEndFailure, .confirmStartupEndFailure:
            surfaceStartupFailure(desc, error: failureError)
        }
    }

    private func surfaceStartupFailure(_ desc: String, error: NSError?) {
        let info = Self.itemFailureInfo(desc: desc, itemError: error, relayRefusalCode: upstreamTrustRefusal?())
        failure = info; hostDelegate?.playbackHost(self, didFailWith: info)
    }

    private func scheduleDeferredFailureConfirmation(
        token: Int, item: AVPlayerItem, waitForGate: Bool,
        onFinally: (@MainActor () -> Void)? = nil,
        onConfirm: @escaping @MainActor (NativeAVPlayerHost, AVPlayerItem) -> Void
    ) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.deferredFailureConfirmSeconds * 1_000_000_000))
            if waitForGate {
                while let self, self.startupReadinessGateActive, self.failureConfirmToken == token, self.playerItem === item {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            guard let self else { return }
            defer { onFinally?() }
            guard self.failureConfirmToken == token, self.playerItem === item else { return }
            onConfirm(self, item)
        }
    }

    private func confirmStartupEndFailure(_ desc: String, item: AVPlayerItem, token: Int, error: NSError?) {
        let id = ObjectIdentifier(item), countAtFailure = endFailureCount
        startupEndConfirmItem = id
        log("failedToPlayToEndTime before the first frame; confirming before it is treated as a startup failure: \(desc)")
        scheduleDeferredFailureConfirmation(
            token: token, item: item, waitForGate: true,
            onFinally: { [weak self] in if self?.startupEndConfirmItem == id { self?.startupEndConfirmItem = nil } }
        ) { host, item in
            if host.hasEverPlayed || host.avPlayer.timeControlStatus == .playing {
                host.log("startup end failure cleared: player recovered"); return
            }
            if item.presentationSize != .zero {
                guard host.endFailureCount == countAtFailure else { return }
                host.log("startup end failure reached a frame but no motion; counting it for the item revive")
                host.endFailureCount += 1; host.hostDelegate?.playbackHost(host, didRecordEndFailure: host.endFailureCount); return
            }
            let route = host.classifyStartupFailure(of: item, error: error)
            host.log("startup end failure confirmed without a frame; handled as a startup failure (\(route))")
            host.actOnStartupFailure(desc, item: item, route: route, error: error)
        }
    }

    private func confirmFailureAfterPlayback(_ desc: String, item: AVPlayerItem, token: Int) {
        let clockAtFailure = renderedTime
        log("item.status=.failed after playback established (tcs=\(avPlayer.timeControlStatus.rawValue) clock=\(String(format: "%.2f", clockAtFailure))); deferring possibly-spurious failure: \(desc)")
        scheduleDeferredFailureConfirmation(token: token, item: item, waitForGate: false) { host, item in
            let advanced = host.renderedTime > clockAtFailure + 0.5
            if Self.shouldSurfaceDeferredFailure(isPlaying: host.avPlayer.timeControlStatus == .playing,
                                                 clockAtFailure: clockAtFailure, clockNow: host.renderedTime) {
                host.log("deferred failure confirmed: player stopped (tcs=\(host.avPlayer.timeControlStatus.rawValue) clock=\(String(format: "%.2f", host.renderedTime)))")
                if host.offerToSoftwarePath(desc, item: item, position: host.renderedTime) { return }
                host.surfaceStartupFailure(desc, error: item.error as NSError?)
            } else {
                host.log("deferred failure cleared: player recovered (tcs=\(host.avPlayer.timeControlStatus.rawValue) clock=\(String(format: "%.2f", host.renderedTime)) advanced=\(advanced))")
            }
        }
    }

    func awaitStartupReadiness(timeoutSeconds: Double) async -> StartupReadiness {
        let tickMs: UInt64 = 100, ticks = max(1, Int((timeoutSeconds * 1000).rounded()) / Int(tickMs))
        for _ in 0..<ticks {
            guard let item = playerItem else { return .dead }
            if hasEverPlayed || item.presentationSize != .zero { return .ready }
            if item.status == .failed { return .dead }
            try? await Task.sleep(nanoseconds: tickMs * 1_000_000)
        }
        if let item = playerItem, hasEverPlayed || item.presentationSize != .zero { return .ready }
        if playerItem?.status == .failed { return .dead }
        return StartupReadinessGate.timeoutOutcome(hasLoadedMedia: playerItem.map { Self.hasLoadedMedia($0.loadedTimeRanges) } ?? false)
    }

    nonisolated static func hasLoadedMedia(_ loadedTimeRanges: [NSValue]) -> Bool {
        loadedTimeRanges.contains { let d = $0.timeRangeValue.duration.seconds; return d.isFinite && d > 0 }
    }

    // MARK: - Playback control, ranges & live join

    /// A start held until its item is ready counts as playing, so a toggle in that moment pauses.
    var isEffectivelyPlaying: Bool { avPlayer.timeControlStatus != .paused || isHoldingFirstPlay }
    var liveTimeControlStatus: AVPlayer.TimeControlStatus { avPlayer.timeControlStatus }
    var transportIntentIsPlaying: Bool { playIntent }
    var isBufferingTowardSeekTarget: Bool { avPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate }

    nonisolated static func seekableStart(from ranges: [NSValue]) -> Double {
        guard let r = ranges.first?.timeRangeValue else { return 0 }
        let s = CMTimeGetSeconds(r.start); return s.isFinite ? s : 0
    }
    nonisolated static func seekableEnd(from ranges: [NSValue]) -> Double {
        guard let r = ranges.last?.timeRangeValue else { return 0 }
        let e = CMTimeGetSeconds(r.start + r.duration); return e.isFinite ? e : 0
    }
    nonisolated static func contiguousBufferedEnd(ranges: [(Double, Double)], now: Double) -> Double {
        guard now.isFinite else { return 0 }
        var end = now
        for (s, e) in ranges where s.isFinite && e.isFinite && s <= now + 1.0 && e >= now { end = max(end, e) }
        return end
    }

    func seekBufferSnapshot(target: Double, excludeAtOrAbove: Double?) async -> SeekBufferSnapshot {
        guard let item = avPlayer.currentItem else { return SeekBufferSnapshot(bufferedEnd: 0, targetIsland: 0) }
        return await AVFoundationOffMain.read(item, on: Self.offMainReadQueue) { item in
            let now = item.currentTime().seconds
            let ranges = item.loadedTimeRanges.map { v -> (Double, Double) in
                let r = v.timeRangeValue; return (r.start.seconds, (r.start + r.duration).seconds)
            }
            return SeekBufferSnapshot(
                bufferedEnd: NativeAVPlayerHost.contiguousBufferedEnd(ranges: ranges, now: now),
                targetIsland: NativeAVPlayerHost.bufferedSecondsInWindow(
                    ranges: ranges, target: target, tolerance: 1.0, window: 30.0, excludeAtOrAbove: excludeAtOrAbove))
        }
    }

    nonisolated static func bufferedSecondsInWindow(
        ranges: [(start: Double, end: Double)], target: Double,
        tolerance: Double = 1.0, window: Double = 30.0, excludeAtOrAbove: Double? = nil
    ) -> Double {
        guard target.isFinite else { return 0 }
        let lower = target - tolerance
        var upper = target + window
        if let ex = excludeAtOrAbove, ex.isFinite { upper = Swift.min(upper, ex - tolerance) }
        guard upper > lower else { return 0 }
        let covHigh = Swift.min(target + tolerance, upper)
        var covered = false, total = 0.0
        for r in ranges where r.start.isFinite && r.end.isFinite && r.end > r.start {
            if r.start < covHigh, r.end > lower { covered = true }
            let lo = Swift.max(r.start, lower), hi = Swift.min(r.end, upper)
            if hi > lo { total += hi - lo }
        }
        return covered ? total : 0
    }

    nonisolated static func shouldStartLiveJoinImmediately(
        armed: Bool, alreadySpent: Bool, hostWantsToPlay: Bool, isWaitingToMinimizeStalls: Bool,
        playbackBufferEmpty: Bool, bufferedAheadSeconds: Double, itemIsReadyToPlay: Bool
    ) -> Bool {
        armed && !alreadySpent && hostWantsToPlay && isWaitingToMinimizeStalls && itemIsReadyToPlay
            && !playbackBufferEmpty && bufferedAheadSeconds.isFinite && bufferedAheadSeconds >= minimumLiveJoinBufferAhead
    }

    nonisolated static func liveRebufferResumeTarget(
        isLive: Bool, requested: Double?, forwardBufferDuration: Double = 0
    ) -> Double? {
        guard isLive, let requested, requested.isFinite, requested > 0 else { return nil }
        guard forwardBufferDuration.isFinite, forwardBufferDuration > 0 else { return requested }
        return min(requested, max(forwardBufferDuration - maximumLiveRebufferTargetMargin, minimumLiveJoinBufferAhead))
    }

    var liveRebufferResumeTargetNow: Double? {
        Self.liveRebufferLeverTarget(
            target: liveRebufferResumeTarget, hasEverPlayed: hasEverPlayed, hostWantsToPlay: playIntent,
            isWaitingToMinimizeStalls: waitingReason == .toMinimizeStalls,
            engineHoldInFlight: seekInFlight || mountSeekPending || prematureEndRecoveryInFlight)
    }

    var bufferedAheadOfPlayhead: Double { bufferedAhead(of: loadedVideoRanges) }
    func bufferedAhead(of ranges: [(Double, Double)]) -> Double {
        let now = renderedTime; return max(0, Self.contiguousBufferedEnd(ranges: ranges, now: now) - now)
    }

    nonisolated static func liveRebufferLeverTarget(
        target: Double?, hasEverPlayed: Bool, hostWantsToPlay: Bool, isWaitingToMinimizeStalls: Bool, engineHoldInFlight: Bool
    ) -> Double? {
        guard let target, hasEverPlayed, hostWantsToPlay, isWaitingToMinimizeStalls, !engineHoldInFlight else { return nil }
        return target
    }

    nonisolated static func shouldResumeLiveRebuffer(
        target: Double?, hasEverPlayed: Bool, hostWantsToPlay: Bool,
        isWaitingToMinimizeStalls: Bool, engineHoldInFlight: Bool, bufferedAheadSeconds: Double
    ) -> Bool {
        guard let t = liveRebufferLeverTarget(
            target: target, hasEverPlayed: hasEverPlayed, hostWantsToPlay: hostWantsToPlay,
            isWaitingToMinimizeStalls: isWaitingToMinimizeStalls, engineHoldInFlight: engineHoldInFlight) else { return false }
        return bufferedAheadSeconds.isFinite && bufferedAheadSeconds >= t
    }

    private func resumeLiveRebufferIfDeepEnough() {
        guard !liveRebufferResumeIssued, timeControlStatus == .waitingToPlayAtSpecifiedRate,
              let target = liveRebufferResumeTargetNow else { return }
        let ahead = bufferedAheadOfPlayhead
        guard ahead.isFinite, ahead >= target else { return }
        liveRebufferResumeIssued = true
        let rate = avPlayer.defaultRate != 0 ? avPlayer.defaultRate : 1.0
        log("AE#1168 live rebuffer: resuming at rate \(rate) (buffer ahead \(String(format: "%.2f", ahead))s, target \(String(format: "%.2f", target))s)")
        avPlayer.playImmediately(atRate: rate)
    }

    private func startLiveJoinImmediatelyIfHolding(waitingReason: String) {
        guard liveJoin.armed, !liveJoin.spent else { return }
        if timeControlStatus == .playing {
            if Self.playingIsThisItemsRoll(itemIsReadyToPlay: playerItem?.status == .readyToPlay) { liveJoin.spent = true }
            return
        }
        guard playIntent, timeControlStatus == .waitingToPlayAtSpecifiedRate,
              waitingReason == AVPlayer.WaitingReason.toMinimizeStalls.rawValue,
              !liveJoin.probeInFlight, let item = playerItem else { return }
        liveJoin.probeInFlight = true
        let probeStart = DispatchTime.now(), sid = sessionID
        Task { @MainActor [weak self] in
            guard let self else { return }
            let reading = await Self.liveJoinBufferReading(item)
            guard self.sessionID == sid else { return }
            self.liveJoin.probeInFlight = false
            guard self.playerItem === item else { return }
            guard !self.liveJoin.spent, self.playIntent, self.timeControlStatus == .waitingToPlayAtSpecifiedRate else {
                if !self.liveJoin.noDecisionLogged {
                    self.liveJoin.noDecisionLogged = true
                    self.log(Self.liveJoinDecisionAbandoned(afterSeconds: Self.secondsSince(probeStart),
                                                            rolled: self.timeControlStatus == .playing))
                }
                return
            }
            guard Self.shouldStartLiveJoinImmediately(
                armed: self.liveJoin.armed, alreadySpent: self.liveJoin.spent, hostWantsToPlay: self.playIntent,
                isWaitingToMinimizeStalls: true, playbackBufferEmpty: reading.bufferEmpty,
                bufferedAheadSeconds: reading.aheadSeconds, itemIsReadyToPlay: reading.itemStatus == .readyToPlay) else {
                if let line = Self.liveJoinNotReadyRefusal(reading: reading) {
                    if !self.liveJoin.notReadyLogged { self.liveJoin.notReadyLogged = true; self.log(line) }
                } else if !self.liveJoin.thinLogged {
                    self.liveJoin.thinLogged = true
                    self.log("AE#440 live join: leaving the stall-avoidance wait alone (buffer ahead \(String(format: "%.2f", reading.aheadSeconds))s, empty=\(reading.bufferEmpty), floor \(String(format: "%.2f", Self.minimumLiveJoinBufferAhead))s)\(Self.liveJoinPlacementClause(reading: reading).map { "; " + $0 } ?? "")")
                }
                self.startLiveJoinHoldWitness(item: item)
                if Self.liveJoinAsksAgainAfterNotReadyRefusal(
                    readingWasNotReady: reading.itemStatus != .readyToPlay,
                    itemIsReadyNow: item.status == .readyToPlay, alreadyAskedAgain: self.liveJoin.notReadyAskedAgain) {
                    self.liveJoin.notReadyAskedAgain = true
                    self.startLiveJoinImmediatelyIfHolding(waitingReason: self.avPlayer.reasonForWaitingToPlay?.rawValue ?? "-")
                }
                return
            }
            self.liveJoin.spent = true; self.liveJoin.cutShort = true
            let rate = self.avPlayer.defaultRate != 0 ? self.avPlayer.defaultRate : 1.0
            self.log("AE#440 live join: cutting the stall-avoidance wait short at rate \(rate) (buffer ahead \(String(format: "%.2f", reading.aheadSeconds))s)")
            self.avPlayer.playImmediately(atRate: rate)
        }
    }

    nonisolated static func playingIsThisItemsRoll(itemIsReadyToPlay: Bool) -> Bool { itemIsReadyToPlay }
    nonisolated static func mountSeekCompletionLands(itemIsReadyToPlay: Bool) -> Bool { itemIsReadyToPlay }
    nonisolated static func mountHoldsClock(inPlaceSwap: Bool, skipInitialSeek: Bool, startPosition: Double?, isLive: Bool) -> Bool {
        skipInitialSeek ? false : (inPlaceSwap || (!isLive && (startPosition ?? 0) > 0))
    }

    private func startLiveJoinHoldWitness(item: AVPlayerItem) {
        guard !liveJoin.witnessStarted else { return }
        liveJoin.witnessStarted = true
        let startedAt = DispatchTime.now(), sid = sessionID
        Task { @MainActor [weak self] in
            var last: LiveJoinBufferReading?
            func account(_ outcome: LiveJoinHoldOutcome) {
                EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) " + Self.liveJoinHoldAccount(
                    outcome: outcome, standingSeconds: Self.secondsSince(startedAt), reading: last), category: .engine)
            }
            for _ in 0..<Self.liveJoinHoldWitnessSamples {
                try? await Task.sleep(nanoseconds: UInt64(Self.liveJoinHoldWitnessInterval * 1_000_000_000))
                guard let self else { account(.hostGone); return }
                if let ending = Self.liveJoinHoldWitnessEnding(
                    itemIsCurrent: self.playerItem === item, waitWasCutShort: self.liveJoin.cutShort,
                    oneShotSpent: self.liveJoin.spent, hostWantsToPlay: self.playIntent,
                    isWaitingToPlay: self.timeControlStatus == .waitingToPlayAtSpecifiedRate) {
                    account(ending); return
                }
                let reading = await Self.liveJoinBufferReading(item); last = reading
                if Self.shouldStartLiveJoinImmediately(
                    armed: true, alreadySpent: false, hostWantsToPlay: true, isWaitingToMinimizeStalls: true,
                    playbackBufferEmpty: reading.bufferEmpty, bufferedAheadSeconds: reading.aheadSeconds,
                    itemIsReadyToPlay: reading.itemStatus == .readyToPlay) { account(.crossed); return }
            }
            account(.budgetSpent)
        }
    }

    nonisolated static func liveJoinHoldWitnessEnding(
        itemIsCurrent: Bool, waitWasCutShort: Bool, oneShotSpent: Bool, hostWantsToPlay: Bool, isWaitingToPlay: Bool
    ) -> LiveJoinHoldOutcome? {
        guard itemIsCurrent else { return .itemReplaced }
        if waitWasCutShort { return .cutShort }
        return (oneShotSpent || !hostWantsToPlay || !isWaitingToPlay) ? .holdEnded : nil
    }

    enum LiveJoinHoldOutcome: Sendable, Equatable { case crossed, holdEnded, cutShort, itemReplaced, hostGone, budgetSpent }

    nonisolated static func liveJoinHoldAccount(
        outcome: LiveJoinHoldOutcome, standingSeconds: Double, reading: LiveJoinBufferReading?
    ) -> String {
        let stood = String(format: "%.2f", standingSeconds), floor = String(format: "%.2f", minimumLiveJoinBufferAhead)
        let head = "AE#440 live join: "
        let seen = reading.map {
            "last reading ahead \(String(format: "%.2f", $0.aheadSeconds))s, empty=\($0.bufferEmpty), floor \(floor)s"
                + (liveJoinPlacementClause(reading: $0).map { "; " + $0 } ?? "")
        } ?? "no reading of its own was taken before it ended, so the cushion named at the refusal is the last one measured (floor \(floor)s)"
        let ahead = reading.map { String(format: "%.2f", $0.aheadSeconds) } ?? "n/a"
        switch outcome {
        case .crossed: return head + "the wait was still standing \(stood)s after the refusal when the buffer reached the floor (ahead \(ahead)s, floor \(floor)s); observed only, the decision is still taken at the edges"
        case .holdEnded: return head + "the wait ended \(stood)s after the refusal without the buffer reaching the floor (\(seen))"
        case .cutShort:
            let sample = reading.map { "last sample ahead \(String(format: "%.2f", $0.aheadSeconds))s" } ?? "this witness took no sample of its own"
            return head + "the wait was cut short at an edge \(stood)s after the refusal, so the cushion had crossed the floor by then (\(sample), floor \(floor)s)"
        case .itemReplaced: return head + "the wait was still standing \(stood)s after the refusal when the item was replaced, so this join was abandoned rather than resolved (\(seen))"
        case .hostGone: return head + "the wait was still standing \(stood)s after the refusal when the host went away (\(seen))"
        case .budgetSpent: return head + "the wait was still standing after \(stood)s of sampling and the buffer had not reached the floor (\(seen))"
        }
    }

    nonisolated static func liveJoinDecisionAbandoned(afterSeconds: Double, rolled: Bool) -> String {
        "AE#440 live join: the hold was over \(rolled ? "and the rate had rolled " : "")by the time the buffer reading came back \(String(format: "%.2f", afterSeconds))s later, so no decision was taken on it"
    }

    nonisolated static func secondsSince(_ start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000
    }

    nonisolated static func liveJoinBufferReading(_ item: AVPlayerItem) async -> LiveJoinBufferReading {
        await AVFoundationOffMain.read(item, on: Self.offMainReadQueue) { item in
            let now = item.currentTime().seconds
            let ranges = item.loadedTimeRanges.map { v -> (Double, Double) in
                let r = v.timeRangeValue; return (r.start.seconds, (r.start + r.duration).seconds)
            }
            let ahead = NativeAVPlayerHost.contiguousBufferedEnd(ranges: ranges, now: now) - now
            let placement = NativeAVPlayerHost.liveJoinPlacement(ranges: ranges, now: now)
            return LiveJoinBufferReading(
                bufferEmpty: item.isPlaybackBufferEmpty, aheadSeconds: ahead, playheadSeconds: now,
                loadedRangeCount: placement.count, nearestRangeOffsetSeconds: placement.nearestOffset, itemStatus: item.status)
        }
    }

    struct LiveJoinBufferReading: Sendable {
        let bufferEmpty: Bool, aheadSeconds: Double
        var playheadSeconds: Double = .nan, loadedRangeCount: Int = 0
        var nearestRangeOffsetSeconds: Double? = nil, itemStatus: AVPlayerItem.Status? = nil
    }

    nonisolated static func liveJoinPlacement(ranges: [(Double, Double)], now: Double) -> (count: Int, nearestOffset: Double?) {
        let usable = ranges.filter { $0.0.isFinite && $0.1.isFinite }
        guard now.isFinite, !usable.isEmpty else { return (usable.count, nil) }
        if usable.contains(where: { $0.0 <= now + 1.0 && $0.1 >= now }) { return (usable.count, nil) }
        return (usable.count, usable.map { $0.0 > now ? $0.0 - now : $0.1 - now }.min(by: { abs($0) < abs($1) }))
    }

    nonisolated static func liveJoinStatusClause(_ status: AVPlayerItem.Status?) -> String {
        switch status {
        case .unknown: return ", and the item's own status has not left unknown, so AVPlayer has not accepted the media at all"
        case .readyToPlay: return ", on an item AVPlayer has accepted (status readyToPlay)"
        case .failed: return ", on an item AVPlayer has failed (status failed)"
        case .none: return ""
        @unknown default: return ""
        }
    }

    nonisolated static func liveJoinAsksAgainAfterNotReadyRefusal(
        readingWasNotReady: Bool, itemIsReadyNow: Bool, alreadyAskedAgain: Bool
    ) -> Bool { readingWasNotReady && itemIsReadyNow && !alreadyAskedAgain }

    nonisolated static func liveJoinNotReadyRefusal(reading: LiveJoinBufferReading) -> String? {
        guard reading.itemStatus != .readyToPlay, !reading.bufferEmpty,
              reading.aheadSeconds.isFinite, reading.aheadSeconds >= minimumLiveJoinBufferAhead else { return nil }
        let head = reading.playheadSeconds.isFinite ? String(format: "%.2f", reading.playheadSeconds) + "s" : "an unreadable position"
        return "AE#440 live join: leaving the stall-avoidance wait alone on an item that cannot play yet (buffer ahead \(String(format: "%.2f", reading.aheadSeconds))s of playhead \(head), which until readiness is where the fetch began and not where playback will); asked again at readiness"
    }

    nonisolated static func liveJoinPlacementClause(reading: LiveJoinBufferReading) -> String? {
        guard reading.aheadSeconds <= 0 else { return nil }
        let head = reading.playheadSeconds.isFinite ? String(format: "%.2f", reading.playheadSeconds) + "s" : "an unreadable position"
        let status = liveJoinStatusClause(reading.itemStatus)
        if reading.loadedRangeCount == 0 {
            return "the item holds no loaded range at all, so nothing has been placed on its axis since it was mounted (playhead \(head))" + status
        }
        guard let offset = reading.nearestRangeOffsetSeconds else {
            return "the item holds \(reading.loadedRangeCount) loaded range(s) and the playhead sits inside one of them with nothing ahead of it (playhead \(head))" + status
        }
        let dir = offset > 0 ? "starts \(String(format: "%.2f", offset))s AHEAD of it" : "ended \(String(format: "%.2f", -offset))s BEHIND it"
        return "the item holds \(reading.loadedRangeCount) loaded range(s) but none at the playhead: the nearest \(dir) (playhead \(head))" + status
    }

    // MARK: - Transport, capture, premature-end & seeking

    func play() {
        playIntent = true
        firstPlayAsked = true
        guard sessionContract.holdsFirstPlayUntilReady, !hasEverPlayed, let item = playerItem, item.status == .unknown else {
            return releaseHeldPlay()
        }
        guard !isHoldingFirstPlay else { return }
        heldPlay = (sessionID, Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.heldPlayCapMs))
            guard !Task.isCancelled, let self, self.isHoldingFirstPlay else { return }
            self.releaseHeldPlay()
        })
    }

    /// An item asked to play before it is ready spends longer getting ready: 1.5 s against 0.2 s on an Apple TV, with
    /// all of its media on disk. So the first start waits for ready, and so does a rate set in the meantime.
    nonisolated static let heldPlayCapMs = 3000
    private var isHoldingFirstPlay: Bool { heldPlay?.session == sessionID }
    private func releaseHeldPlay() { heldPlay = nil; avPlayer.play() }

    func pause() { playIntent = false; heldPlay = nil; avPlayer.pause() }

    func captureDisplayedFrame(
        timeout: Duration = AetherEngine.heldPictureFrameWait(seconds: AetherEngine.defaultHeldPictureFrameWaitSeconds)
    ) async -> CVPixelBuffer? {
        guard let item = playerItem else { return nil }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()])
        item.add(output); defer { item.remove(output) }
        let clock = ContinuousClock(), deadline = clock.now + timeout
        var endPosition: CMTime?
        if didReachEnd, avPlayer.rate == 0 {
            let end = item.currentTime()
            let seekEnd = item.seekableTimeRanges.last?.timeRangeValue.end
            let pictureEnd = seekEnd.map {
                $0.isNumeric && $0 < end && CMTimeSubtract(end, $0) <= CMTime(value: 1, timescale: 1) ? $0 : end
            } ?? end
            let back = CMTimeSubtract(pictureEnd, CMTime(value: 1, timescale: 1000))
            if back.isNumeric, back > .zero {
                endPosition = end
                avPlayer.seek(to: back, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            }
        }
        defer {
            if let endPosition, playerItem === item {
                avPlayer.seek(to: endPosition, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            }
        }
        repeat {
            let itemTime = avPlayer.rate == 0 ? item.currentTime() : output.itemTime(forHostTime: CACurrentMediaTime())
            if itemTime.isNumeric, let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) { return buffer }
            try? await Task.sleep(for: .milliseconds(8))
        } while clock.now < deadline && playerItem === item
        return nil
    }

    func markEndOfMediaReached() {
        guard !didReachEnd else { return }
        log("synthesized end-of-media (tail park, #169)")
        didReachEnd = true; hostDelegate?.playbackHostDidReachEnd(self)
    }

    private func recoverFromPrematureEnd() async -> Bool {
        guard playIntent, !didReachEnd else { return false }
        let sid = sessionID, endSeekGeneration = seekGeneration, peak = publishedClockPeak
        let peakAgeSeconds = peak.map { Double(prematureEndUptimeNanos &- $0.uptimeNanos) / 1e9 }
        let reading = await prematureEndReading()
        guard sessionID == sid, seekGeneration == endSeekGeneration else { return true }
        let playhead = AetherEngine.prematureEndPlayhead(read: reading.playhead, peak: peak?.seconds, peakAgeSeconds: peakAgeSeconds)
        let seekEnd = reading.seekableEnd, judge = endJudgeSeconds ?? { $0 }, judgedPlayhead = judge(playhead)
        guard AetherEngine.prematureEndRecoveryQualifies(
            isLive: isLiveSession, duration: duration, playhead: judgedPlayhead, seekableEnd: seekEnd.map(judge),
            attemptsUsed: prematureEndRecoveryAttempts, lastAttemptPlayhead: lastPrematureEndRecoveryPlayhead) else {
            if playhead > reading.playhead {
                currentTime = playhead; hostDelegate?.playbackHost(self, didUpdateClock: currentTime, renderedTime: renderedTime, bufferedPosition: nil)
            }
            return false
        }
        prematureEndRecoveryAttempts += 1; lastPrematureEndRecoveryPlayhead = judgedPlayhead; prematureEndRecoveryInFlight = true
        log("AE#287 premature end: playhead=\(String(format: "%.3f", playhead))s duration=\(String(format: "%.3f", duration))s seekableEnd=\(String(format: "%.3f", seekEnd ?? -1))s loadedEnd=\(String(format: "%.3f", reading.loadedEnd ?? -1))s; judged=\(String(format: "%.3f", judgedPlayhead))s; \(String(format: "%.1f", duration - judgedPlayhead))s of the presentation lies past the end AVPlayer reported, re-seeking in place (attempt \(prematureEndRecoveryAttempts))")
        let recoveryGeneration = seekGeneration &+ 1
        let landed = await seek(to: playhead, deadlineSeconds: AetherEngine.prematureEndRecoverySeekDeadlineSeconds)
        guard sessionID == sid else { return true }
        let outcome = AetherEngine.prematureEndRecoveryOutcome(landed: landed, superseded: seekGeneration != recoveryGeneration)
        if outcome != .resume {
            prematureEndRecoveryInFlight = false
            let r = avPlayer.reasonForWaitingToPlay, s = avPlayer.timeControlStatus
            waitingReason = r; timeControlStatus = s; hostDelegate?.playbackHost(self, didChangeTimeControlStatus: s, waitingReason: r)
            log("AE#287 re-seek " + (outcome == .yield ? "superseded by a newer seek; leaving the transport to it" : "did not land within \(Int(AetherEngine.prematureEndRecoverySeekDeadlineSeconds))s; accepting the end"))
            if outcome == .acceptEnd { currentTime = playhead; hostDelegate?.playbackHost(self, didUpdateClock: currentTime, renderedTime: renderedTime, bufferedPosition: nil) }
            return outcome == .yield
        }
        guard playIntent else {
            prematureEndRecoveryInFlight = false
            let s = avPlayer.timeControlStatus; timeControlStatus = s
            hostDelegate?.playbackHost(self, didChangeTimeControlStatus: s, waitingReason: waitingReason)
            log("AE#287 re-seeked; staying paused for the viewer")
            return true
        }
        avPlayer.play()
        prematureEndRecoveryInFlight = false
        let r = avPlayer.reasonForWaitingToPlay, s = avPlayer.timeControlStatus
        waitingReason = r; timeControlStatus = s; hostDelegate?.playbackHost(self, didChangeTimeControlStatus: s, waitingReason: r)
        let resumedAt = await prematureEndReading().playhead
        log("AE#287 resumed: rate=\(avPlayer.rate) t=\(String(format: "%.3f", resumedAt))s")
        return true
    }

    private func prematureEndReading() async -> PrematureEndReading {
        #if DEBUG
        if let prematureEndReadForTesting { return await prematureEndReadForTesting() }
        #endif
        guard let item = playerItem else { return PrematureEndReading(playhead: 0, seekableEnd: nil, loadedEnd: nil) }
        return await AVFoundationOffMain.read(item, on: Self.offMainReadQueue) { item in
            func endOf(_ ranges: [NSValue]) -> Double? {
                guard let last = ranges.last?.timeRangeValue else { return nil }
                let end = CMTimeGetSeconds(CMTimeAdd(last.start, last.duration)); return end.isFinite ? end : nil
            }
            return PrematureEndReading(playhead: item.currentTime().seconds, seekableEnd: endOf(item.seekableTimeRanges), loadedEnd: endOf(item.loadedTimeRanges))
        }
    }

    func seek(to seconds: Double) async { _ = await seek(to: seconds, deadlineSeconds: nil) }

    @discardableResult
    func seek(to seconds: Double, deadlineSeconds: Double?, tolerance: Double = 0) async -> Bool {
        let slack = tolerance > 0 ? CMTime(seconds: tolerance, preferredTimescale: 600) : .zero
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        noteSeekLanding(seconds); seekGeneration &+= 1
        let gen = seekGeneration
        seekInFlight = true; publishedClockPeak = nil; mountSeekPending = false; latestSeekRenderedTimePublished = false
        let resumeGuard = SeekResumeGuard()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            if let deadlineSeconds, deadlineSeconds > 0 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(deadlineSeconds * 1_000_000_000))
                    guard resumeGuard.claim() else { return }
                    if let self, gen == self.seekGeneration { self.seekInFlight = false }
                    cont.resume(returning: false)
                }
            }
            avPlayer.seek(to: target, toleranceBefore: slack, toleranceAfter: slack) { [weak self, weak player = avPlayer] finished in
                let actual = player?.currentTime().seconds ?? .nan
                Task { @MainActor in
                    guard let self else { if resumeGuard.claim() { cont.resume(returning: false) }; return }
                    let landed = gen == self.seekGeneration && Self.seekCompletionReachedTarget(
                        finished: finished, actual: actual, target: seconds, tolerance: tolerance)
                    if gen == self.seekGeneration {
                        self.seekInFlight = false
                        if actual.isFinite {
                            self.currentTime = actual
                            if landed, AetherEngine.seekLandingSettlesToTarget(bufferingTowardTarget: self.isBufferingTowardSeekTarget) {
                                self.latestSeekRenderedTimePublished = true; self.renderedTime = actual
                            }
                            self.hostDelegate?.playbackHost(self, didUpdateClock: self.currentTime, renderedTime: self.renderedTime, bufferedPosition: nil)
                        }
                    }
                    EngineLog.emitLazy("[NativeAVPlayerHost] seek completion target=\(String(format: "%.2f", seconds)) actual=\(String(format: "%.2f", actual)) finished=\(finished) landed=\(landed) current=\(gen == self.seekGeneration)", category: .engine)
                    if resumeGuard.claim() { cont.resume(returning: landed) }
                }
            }
        }
    }

    nonisolated static func seekCompletionReachedTarget(
        finished: Bool, actual: Double, target: Double, tolerance: Double = 0
    ) -> Bool {
        finished && actual.isFinite && target.isFinite && abs(actual - target) <= 0.75 + tolerance
    }

    func awaitPendingSeekLanding(target seconds: Double, deadlineSeconds: Double, forward: Bool) async -> Bool {
        let gen = seekGeneration
        if !seekInFlight { seekInFlight = true }
        let deadline = DispatchTime.now() + .milliseconds(Int(deadlineSeconds * 1000))
        while DispatchTime.now() < deadline {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { seekInFlight = false; return false }
            guard gen == seekGeneration else { return false }
            let rendered = renderedTime
            if AetherEngine.seekLandedAtTarget(rendered: rendered, target: seconds, forward: forward) {
                seekInFlight = false
                if rendered.isFinite {
                    currentTime = rendered; hostDelegate?.playbackHost(self, didUpdateClock: rendered, renderedTime: rendered, bufferedPosition: nil)
                }
                return true
            }
        }
        seekInFlight = false; return false
    }

    func setRate(_ value: Float) {
        if value != 0 { avPlayer.defaultRate = value }
        // A rate set before the load's own first play, which waits for the display switch, only says how fast to start.
        if value != 0, sessionContract.holdsFirstPlayUntilReady, !firstPlayAsked, !hasEverPlayed { return }
        playIntent = (value != 0)
        if isHoldingFirstPlay, value != 0 { return }
        heldPlay = nil
        // A host sets its speed right after the first play. An unchanged one must not disturb that start.
        if avPlayer.rate != value { avPlayer.rate = value }
    }
    func setResumeRate(_ rate: Float) { guard rate != 0 else { return }; avPlayer.defaultRate = rate }
    var volume: Float { get { avPlayer.volume } set { avPlayer.volume = newValue } }
    func setExternalMetadata(_ items: [AVMetadataItem]) {
        pendingExternalMetadata = items
        #if !os(macOS)
        playerItem?.externalMetadata = items
        #endif
    }

    // MARK: - Diagnostics, video health & teardown

    func recordItemCounters(_ counters: ItemLogCounters, item: AVPlayerItem) {
        guard playerItem === item else { return }; itemDiagnostics?.recordCounters(counters)
    }

    private func retireItemCounters(_ reader: AVPlayerItemDiagnostics) {
        let id = ObjectIdentifier(reader), baseline = reader.counters, generation = counterGeneration
        retiredItemTransferredBytes &+= baseline.transferredBytes ?? 0; retiredItemDroppedFrames &+= baseline.droppedFrames ?? 0
        retiringDiagnostics[id] = reader
        reader.retire { [weak self] final, complete in
            guard let self, self.counterGeneration == generation else { return }
            self.retiredItemTransferredBytes &+= (final.transferredBytes ?? 0) - (baseline.transferredBytes ?? 0)
            self.retiredItemDroppedFrames &+= (final.droppedFrames ?? 0) - (baseline.droppedFrames ?? 0)
            self.retiringDiagnostics.removeValue(forKey: id)
            if !complete, !self.reportedIncompleteRetirement {
                self.reportedIncompleteRetirement = true
                EngineLog.emitLazy("[NativeAVPlayerHost] retirement diagnostics backlogged; retaining last observed counters (final totals incomplete)", category: .engine)
            }
        }
    }

    /// What a URL filter, such as a content blocker's, answers. The request never leaves the player.
    nonisolated static func isRefusedAddress(code: Int, domain: String) -> Bool {
        domain == NSURLErrorDomain && code == NSURLErrorResourceUnavailable
    }

    private func consumeDiagnostics(_ snapshot: ItemDiagnosticSnapshot, request: ItemDiagnosticRequest,
                                    reader: AVPlayerItemDiagnostics, sid: Int) {
        func isCurrent() -> Bool { sessionID == sid && itemDiagnostics === reader }
        func emit(_ line: String) -> Bool { guard isCurrent() else { return false }; EngineLog.emitLazy(line, category: .engine); return isCurrent() }
        for event in reader.newErrors(in: snapshot) {
            guard emit("[NativeAVPlayerHost] #\(sid) errorLog code=\(event.code) domain=\(event.domain) uri=\(event.uri ?? "-") '\(event.comment ?? "no comment")'") else { return }
            if Self.isRefusedAddress(code: event.code, domain: event.domain) {
                hostDelegate?.playbackHostWasRefusedAnAddress(self); guard isCurrent() else { return }
            }
            if event.code == -15628 {
                guard emit("[NativeAVPlayerHost] #\(sid) -15628 loader poison: surfacing as stall signal") else { return }
                stallCount += 1; guard isCurrent() else { return }
                hostDelegate?.playbackHost(self, didStall: stallCount); guard isCurrent() else { return }
            }
        }
        if request.contains(.access) {
            for event in reader.newAccessEntries(in: snapshot) {
                guard emit("[NativeAVPlayerHost] #\(sid) accessLog uri=\(event.uri ?? "-") server=\(event.server ?? "-") bytes=\(event.bytes) reqs=\(event.requests)") else { return }
            }
        }
        if request.contains(.failure) {
            guard emit("[NativeAVPlayerHost] #\(sid) errorLog dump: \(snapshot.errors.map { "\($0.count) events" } ?? "<nil>")") else { return }
            for (idx, event) in (snapshot.errors ?? []).enumerated() {
                guard emit("[NativeAVPlayerHost] #\(sid)   errorLog[\(idx)] code=\(event.code) domain=\(event.domain) uri=\(event.uri ?? "-") server=\(event.server ?? "-") '\(event.comment ?? "no comment")'") else { return }
            }
            guard emit("[NativeAVPlayerHost] #\(sid) accessLog dump: \(snapshot.access.map { "\($0.count) events" } ?? "<nil>")") else { return }
            for (idx, event) in (snapshot.access ?? []).enumerated() {
                guard emit("[NativeAVPlayerHost] #\(sid)   accessLog[\(idx)] uri=\(event.uri ?? "-") bytes=\(event.bytes) reqs=\(event.requests) downloadOverdue=\(event.stalls) dlSegments=\(event.droppedFrames)") else { return }
            }
            for detail in snapshot.failureDetails { guard emit("[NativeAVPlayerHost] #\(sid) \(detail)") else { return } }
            if let tracks = snapshot.failedTracks, playerItem != nil {
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == sid, let current = self.playerItem else { return }
                    await Self.dumpAssetTracks(current.asset, sid: sid, reason: "item.failed")
                    guard self.sessionID == sid else { return }
                    await Self.dumpFailedItemTracks(tracks, sid: sid)
                }
            }
        }
    }

    private func resetDiagnosticCounters() {
        counterGeneration &+= 1; itemDiagnostics?.cancel(); itemDiagnostics = nil
        retiringDiagnostics.values.forEach { $0.cancel() }; retiringDiagnostics.removeAll()
        reportedIncompleteRetirement = false; retiredItemTransferredBytes = 0; retiredItemDroppedFrames = 0
    }

    private func startVideoFrameDiagnostics(item: AVPlayerItem, session: Int) {
        tasks.videoFrame = Task { [weak self, weak item] in
            while !Task.isCancelled {
                guard let item, self?.sampleDiagnosticVideo(item: item, session: session) == true else { return }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private var appIsForeground: Bool {
        #if os(iOS) || os(tvOS) || os(visionOS)
        return UIApplication.shared.applicationState == .active
        #else
        return true
        #endif
    }

    private var externalPlaybackInactive: Bool {
        #if !os(visionOS)
        return !avPlayer.isExternalPlaybackActive
        #else
        return true
        #endif
    }

    private func observeVideoPresentation(clock: Double) {
        guard sessionContract.nativeVideoFrameRecovery || sessionContract.nativeVideoFrameDiagnostics else { return }
        let foreground = appIsForeground, ahead = Self.contiguousBufferedEnd(ranges: loadedVideoRanges, now: clock) - clock
        let eligible = foreground && !pictureInPictureActive && videoHealth.hasPresented && externalPlaybackInactive
            && playerLayer.superlayer != nil && !playerLayer.isHidden && playerLayer.opacity > 0 && !playerLayer.bounds.isEmpty
            && isReady && failure == nil && playIntent && !seekInFlight && !mountSeekPending
            && avPlayer.timeControlStatus == .playing && ahead >= 1
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        let frameDur = detectedVideoFrameRate.flatMap { $0 > 0 ? 1 / $0 : nil }
        let age = videoHealth.frameProgress.age(at: now), stallLimit = Swift.max(0.35, 3 * (frameDur ?? 0))
        let frozenOutput = videoHealth.frameProgress.samples >= 3 && (age ?? 0) >= stallLimit
        let stalled = sessionContract.nativeVideoFrameRecovery
            && videoHealth.frameProgress.isStalled(at: now, lastSampleAt: videoHealth.frameSampleAt, frameDuration: frameDur)
        let missing = !isVideoReadyForDisplay || stalled
        let healthy = !sessionContract.nativeVideoFrameRecovery || (videoHealth.frameProgress.samples >= 3 && (age ?? .infinity) < stallLimit)
        let prevAttempts = videoHealth.presentation.attempts
        let action = videoHealth.presentation.observe(clock: clock, now: now, eligible: eligible, missingVideo: missing, frameDuration: frameDur, hasHealthyVideo: healthy)
        let recovered = prevAttempts > 0 && videoHealth.presentation.attempts == 0
        let summarize = videoHealth.hasPresented && playIntent && (missing || frozenOutput) && now - (videoHealth.healthSummaryAt ?? -.infinity) >= 5
        if action != nil || recovered || summarize {
            videoHealth.healthSummaryAt = now
            let phase = action?.rawValue ?? (recovered ? "resumed" : "sample")
            let reason = !isVideoReadyForDisplay ? "layer_unready" : (frozenOutput || stalled ? "output_stalled" : "none")
            EngineLog.emitLazy("[NativeVideoHealth] action=\(phase) sid=\(sessionID) clock=\(String(format: "%.3f", clock)) buffer=\(String(format: "%.3f", ahead)) layerReady=\(isVideoReadyForDisplay) frameAge=\(String(format: "%.3f", age ?? -1)) samples=\(videoHealth.frameProgress.samples) attempt=\(videoHealth.presentation.attempts) pip=\(pictureInPictureActive) foreground=\(foreground) eligible=\(eligible) reason=\(reason) repairEnabled=\(sessionContract.nativeVideoFrameRecovery)", category: .engine)
        }
        if let action, sessionContract.nativeVideoFrameRecovery {
            if stalled { videoHealth.frameProgress.beginRecovery() }
            onVideoPresentationRecovery?(action, clock)
        }
    }

    private func sampleDiagnosticVideo(item: AVPlayerItem, session: Int) -> Bool {
        guard sessionID == session, playerItem === item, avPlayer.currentItem === item else { return false }
        let baseEligible = appIsForeground && !pictureInPictureActive && detectedVideoFormat == .sdr
            && isReady && !seekInFlight && !mountSeekPending && externalPlaybackInactive
        let eligible = baseEligible && avPlayer.timeControlStatus == .playing && avPlayer.rate > 0
        guard eligible else {
            videoHealth.frameProgress.reset(preservingRecovery: baseEligible && playIntent)
            videoHealth.frameSampleAt = nil; videoHealth.frameSummaryAt = nil
            if let output = videoHealth.output { item.remove(output); videoHealth.output = nil }
            return true
        }
        if videoHealth.output == nil {
            guard isVideoReadyForDisplay else { return true }
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()])
            output.suppressesPlayerRendering = false; item.add(output); videoHealth.output = output
            EngineLog.emitLazy("[NativeVideoFrames] event=attached sid=\(session) kind=decoded_output", category: .engine)
        }
        guard let output = videoHealth.output else { return true }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        var displayTime = CMTime.invalid, frame: Double? = nil
        if itemTime.isNumeric, output.hasNewPixelBuffer(forItemTime: itemTime),
           output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime) != nil,
           displayTime.isNumeric { frame = displayTime.seconds }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        if let prev = videoHealth.frameSampleAt, now - prev > 0.25 {
            EngineLog.emitLazy("[NativeVideoFrames] event=observer_delay sid=\(session) age=\(String(format: "%.3f", now - prev)) kind=sampling_delay", category: .engine)
            videoHealth.frameProgress.reset()
        }
        videoHealth.frameSampleAt = now
        let frameDur = detectedVideoFrameRate.flatMap { $0 > 0 ? 1 / $0 : nil }
        if let event = videoHealth.frameProgress.observe(frame: frame, clock: currentTime, now: now, eligible: eligible, frameDuration: frameDur) {
            let phase: String, age: Double, advance: Double
            switch event {
            case .began(let a, let c): phase = "gap"; age = a; advance = c
            case .ended(let a): phase = "resumed"; age = a; advance = 0
            }
            EngineLog.emitLazy("[NativeVideoFrames] event=\(phase) sid=\(session) clock=\(String(format: "%.3f", currentTime)) frame=\(String(format: "%.3f", videoHealth.frameProgress.frameTime ?? 0)) age=\(String(format: "%.3f", age)) clockAdvance=\(String(format: "%.3f", advance)) samples=\(videoHealth.frameProgress.samples) kind=decoded_output", category: .engine)
        }
        if videoHealth.frameSummaryAt == nil { videoHealth.frameSummaryAt = now }
        if now - (videoHealth.frameSummaryAt ?? now) >= 5 {
            videoHealth.frameSummaryAt = now
            if let f = videoHealth.frameProgress.frameTime, let a = videoHealth.frameProgress.age(at: now) {
                EngineLog.emitLazy("[NativeVideoFrames] event=sample sid=\(session) clock=\(String(format: "%.3f", currentTime)) frame=\(String(format: "%.3f", f)) age=\(String(format: "%.3f", a)) clockAdvance=0.000 samples=\(videoHealth.frameProgress.samples) kind=decoded_output", category: .engine)
            } else {
                EngineLog.emitLazy("[NativeVideoFrames] event=unavailable sid=\(session) kind=decoded_output", category: .engine)
            }
        }
        return true
    }

    private func unloadCurrentItem(inPlaceSwap: Bool = false) {
        tasks.cancelAll()
        if let output = videoHealth.output { playerItem?.remove(output) }
        videoHealth.output = nil; videoHealth.frameProgress.reset(preservingRecovery: inPlaceSwap)
        videoHealth.frameSampleAt = nil; videoHealth.frameSummaryAt = nil; videoHealth.healthSummaryAt = nil
        if !inPlaceSwap { videoHealth.presentation = VideoPresentationProgress(); videoHealth.hasPresented = false }
        sessionID = 0
        if !inPlaceSwap { resetDiagnosticCounters() }
        if let to = timeObserver { avPlayer.removeTimeObserver(to); timeObserver = nil }
        timeControlObservation?.invalidate(); timeControlObservation = nil
        observations.forEach { $0.invalidate() }; observations.removeAll()
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }; notificationObservers.removeAll()
        loadedVideoRanges = []; failure = nil; routedFailures = [:]; startupEndConfirmItem = nil
        pendingDisplayRejection = nil; pendingSoftwarePathEscalation = nil; didReachEnd = false; isVideoReadyForDisplay = false
        prematureEndRecoveryAttempts = 0; lastPrematureEndRecoveryPlayhead = nil; prematureEndRecoveryInFlight = false
        publishedClockPeak = nil; didSampleSettledRoute = false; detectedVideoFormat = nil; detectedVideoFrameRate = nil
        detectedVideoCodecName = nil; detectedVideoDescription = nil; detectedAudioTracks = []
        ingestFallbackArmed = false; remoteHLSVideoCarriageRejected = false; remoteHLSOriginRefused = false
        carriageProbeEvidence = .pending; hasEverPlayed = false
        if inPlaceSwap { isReady = false; return }
        firstPlayAsked = false; playIntent = false; avPlayer.pause(); avPlayer.replaceCurrentItem(with: nil)
        playerItem = nil; isReady = false; currentTime = 0; renderedTime = 0; duration = 0; rate = 0
        waitingReason = nil; timeControlStatus = .paused
    }

    // MARK: - Remote-HLS Carriage Probe, Readiness Deadline & Format Readback

    private func startCarriageProbe(asset: AVURLAsset, url: URL, httpHeaders: [String: String],
                                    diagnosticContext: SourceNetworkDiagnostics.Context?) {
        let sid = sessionID
        tasks.carriageProbe = Task { @MainActor [weak self] in
            let variants = (try? await asset.load(.variants)) ?? []
            guard self?.sessionID == sid, !Task.isCancelled else { return }
            let advertises = RemoteHLSIngestFallback.advertisesVideo(variantHasVideoAttributes: variants.map { $0.videoAttributes != nil })
            let codecs = variants.compactMap { $0.videoAttributes }.flatMap { $0.codecTypes }
            guard RemoteHLSIngestFallback.shouldProbeCarriage(advertisesVideo: advertises, advertisedVideoCodecs: codecs) else { return }
            let evidence = await SourceNetworkDiagnostics.$context.withValue(diagnosticContext) {
                await HLSCarriageProbe.classifyFromPlaylists(
                    playlistURL: url, httpHeaders: httpHeaders,
                    advertisesFragmentedMP4OnlyVideo: RemoteHLSIngestFallback.advertisesFragmentedMP4OnlyVideo(codecs))
            }
            guard let self, !Task.isCancelled, self.sessionID == sid else { return }
            switch evidence {
            case .settled(let verdict): self.publishCarriageProbeVerdict(verdict, sid: sid, from: "playlist")
            case .needsSegmentHead(let segmentURL, let segmentKey):
                self.log("carriage probe: the playlists cannot settle this one, so the segment head waits for readyToPlay rather than compete with the mount (#296)", sid: sid)
                switch await self.awaitReadyForDeferredProbe(sid: sid) {
                case .abandoned: return
                case .ceilingExpired: self.log("carriage probe: readyToPlay never arrived, reading the segment head anyway rather than leaving the source unjudged (#334)", sid: sid)
                case .ready: break
                }
                let verdict = await SourceNetworkDiagnostics.$context.withValue(diagnosticContext) {
                    await HLSCarriageProbe.classifyDeferredSegmentHead(
                        url: segmentURL, key: segmentKey, httpHeaders: httpHeaders, credentialOrigin: url)
                }
                guard !Task.isCancelled, self.sessionID == sid else { return }
                self.publishCarriageProbeVerdict(verdict, sid: sid, from: segmentKey == nil ? "segment PMT" : "decrypted segment PMT (#1089)")
            }
        }
    }

    private func publishCarriageProbeVerdict(_ verdict: MPEGTransportStreamCodecProbe.Verdict, sid: Int, from source: String) {
        carriageProbeEvidence = verdict == .hevcInMPEGTS ? .transportStreamHEVC : .nativeCapable
        if RemoteHLSIngestFallback.shouldRerouteOnSettledEvidence(
            carriageEvidence: carriageProbeEvidence, videoTrackCount: currentVideoTrackCount(),
            armed: ingestFallbackArmed, alreadyRejected: remoteHLSVideoCarriageRejected) {
            log("carriage probe: \(verdict) from \(source) evidence; rerouting without waiting for readyToPlay (#334)", sid: sid)
            tasks.carriageWatchdog?.cancel(); tasks.carriageWatchdog = nil
            remoteHLSVideoCarriageRejected = true; hostDelegate?.playbackHostDidRejectRemoteHLSVideoCarriage(self)
            return
        }
        log("carriage probe: \(verdict) from \(source) evidence (#293)", sid: sid)
    }

    private enum DeferredProbeWait { case ready, ceilingExpired, abandoned }

    private func awaitReadyForDeferredProbe(sid: Int) async -> DeferredProbeWait {
        var ticks = 0
        while !isReady {
            guard !Task.isCancelled, sessionID == sid else { return .abandoned }
            guard ticks < Self.carriageProbeReadinessTicks else { return .ceilingExpired }
            ticks += 1
            try? await Task.sleep(nanoseconds: UInt64(Self.carriageProbeReadinessTickSeconds * 1_000_000_000))
        }
        return (!Task.isCancelled && sessionID == sid) ? .ready : .abandoned
    }

    private func currentVideoTrackCount() -> Int {
        playerItem?.tracks.filter { $0.assetTrack?.mediaType == .video }.count ?? 0
    }

    var waitForReadinessTick: @MainActor (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    private func startReadinessDeadline(item: AVPlayerItem, budgetSeconds: Double) {
        let sid = sessionID, wait = waitForReadinessTick
        tasks.readinessDeadline = Task { @MainActor [weak self] in
            var deadline = RemoteHLSReadinessDeadline(budgetSeconds: budgetSeconds, tickSeconds: Self.carriageWatchdogTickSeconds)
            while !Task.isCancelled {
                await wait(Self.carriageWatchdogTickSeconds)
                guard let self, !Task.isCancelled, self.sessionID == sid, self.playerItem === item else { return }
                // The host can miss a refusal while committing the load. Keep its original deadline.
                let failed = self.failure.map { $0.kind != .masterPlaylistRejected } ?? false
                switch deadline.tick(isReady: self.isReady, carriageRerouted: self.remoteHLSVideoCarriageRejected, hasFailed: failed) {
                case .keepWaiting: continue
                case .disarm: return
                case .fail:
                    self.log("readiness deadline: item still not ready after \(Int(budgetSeconds.rounded()))s; surfacing a terminal state (#334)", sid: sid)
                    let info = PlaybackErrorInfo(kind: .noPlayableTrackWithinBudget, message: RemoteHLSReadinessDeadline.failureMessage(budgetSeconds: budgetSeconds))
                    self.failure = info; self.hostDelegate?.playbackHost(self, didFailWith: info); return
                }
            }
        }
    }

    private func startVideoCarriageWatchdog(item: AVPlayerItem) {
        let sid = sessionID
        tasks.carriageWatchdog = Task { @MainActor [weak self] in
            var watchdog = RemoteHLSIngestFallback.Watchdog()
            let loadedVariants: [AVAssetVariant]
            if let urlAsset = item.asset as? AVURLAsset { loadedVariants = (try? await urlAsset.load(.variants)) ?? [] } else { loadedVariants = [] }
            let advertises = RemoteHLSIngestFallback.advertisesVideo(variantHasVideoAttributes: loadedVariants.map { $0.videoAttributes != nil })
            while !Task.isCancelled {
                guard let self, self.playerItem === item else { return }
                let videoCount = self.currentVideoTrackCount(), sz = item.presentationSize, evidence = self.carriageProbeEvidence
                switch watchdog.tick(videoTrackCount: videoCount, presentsVideo: sz.width > 0 && sz.height > 0,
                                     variantsAdvertiseVideo: advertises, carriageEvidence: evidence) {
                case .keepWaiting: break
                case .disarm:
                    self.tasks.carriageProbe?.cancel()
                    self.log("carriage watchdog disarmed (videoTracks=\(videoCount) presentationSize=\(Int(sz.width))x\(Int(sz.height)) advertised=\(advertises.map { "\($0)" } ?? "unknown"))", sid: sid)
                    return
                case .fire:
                    if evidence == .transportStreamHEVC {
                        let saved = watchdog.remainingGraceSeconds(tickInterval: Self.carriageWatchdogTickSeconds)
                        self.log("the source's own PMT declares HEVC in MPEG-TS, so AVPlayer will build no video track; rerouting \(String(format: "%.1f", saved))s before the watchdog grace would have concluded the same (#293)", sid: sid)
                    } else {
                        self.log("master advertises video (\(loadedVariants.count) variant(s)) but AVPlayer built no video track and presents no picture after grace; HEVC-in-MPEG-TS carriage suspected (#168)", sid: sid)
                    }
                    self.remoteHLSVideoCarriageRejected = true; self.hostDelegate?.playbackHostDidRejectRemoteHLSVideoCarriage(self)
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(Self.carriageWatchdogTickSeconds * 1_000_000_000))
            }
        }
    }

    private func readbackTracks(_ item: AVPlayerItem) -> [AVPlayerItemTrack] {
        #if DEBUG
        if let readbackTracksForTesting { return readbackTracksForTesting(item) }
        #endif
        return item.tracks
    }

    private func publishDetectedVideoFormat(from item: AVPlayerItem) async {
        let sid = sessionID
        guard sid != 0, playerItem === item else { return }
        for itemTrack in readbackTracks(item) {
            guard let assetTrack = itemTrack.assetTrack, assetTrack.mediaType == .video,
                  let cm = await Self.formatDescriptions(of: assetTrack).first else { continue }
            let rate = (try? await assetTrack.load(.nominalFrameRate)).map(Double.init)
            guard sessionID == sid, playerItem === item else { return }
            let subType = CMFormatDescriptionGetMediaSubType(cm)
            let ext = CMFormatDescriptionGetExtensions(cm) as? [String: Any] ?? [:]
            let transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
            let fmt = RemoteHLSFormatDetection.videoFormat(transferFunction: transfer, videoSubType: subType)
            let codec = RemoteHLSFormatDetection.codecName(videoSubType: subType)
            let formatChanged = detectedVideoFormat != fmt
            let metaChanged = formatChanged || (rate.map { $0 > 0 && detectedVideoFrameRate != $0 } ?? false) || detectedVideoCodecName != codec
            if let rate, rate > 0 { detectedVideoFrameRate = rate }
            detectedVideoCodecName = codec
            let description = RemoteHLSStreamDescription.video(from: cm)
            if detectedVideoDescription != description {
                detectedVideoDescription = description
                if let description { hostDelegate?.playbackHost(self, didDetectVideoDescription: description) }
            }
            if formatChanged {
                detectedVideoFormat = fmt
                log("item videoFormat=\(fmt) subType='\(fourccString(subType))' transfer=\(transfer ?? "nil") rate=\(rate.map { String(format: "%.3f", $0) } ?? "nil")")
            }
            if metaChanged {
                hostDelegate?.playbackHost(self, didDetectVideoFormat: fmt, frameRate: detectedVideoFrameRate, codecName: detectedVideoCodecName)
            }
            return
        }
    }

    private func publishDetectedAudioTracks(from item: AVPlayerItem) async {
        let sid = sessionID
        guard sid != 0, playerItem === item, sessionContract.isRemoteHLS else { return }
        let audioTracks = readbackTracks(item).filter { $0.assetTrack?.mediaType == .audio }
        guard !audioTracks.isEmpty else { return }
        var selectedOptionLanguage: String?
        if let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
           let option = item.currentMediaSelection.selectedMediaOption(in: group) {
            selectedOptionLanguage = option.extendedLanguageTag
        }
        var readings: [RemoteHLSStreamDescription.AudioReading] = []
        for itemTrack in audioTracks {
            guard let assetTrack = itemTrack.assetTrack,
                  let cm = await Self.formatDescriptions(of: assetTrack).first else { continue }
            let extTag = try? await assetTrack.load(.extendedLanguageTag), langCode = try? await assetTrack.load(.languageCode)
            let lang = [extTag ?? nil, langCode ?? nil, selectedOptionLanguage].compactMap { $0 }.first { !$0.isEmpty && $0 != "und" }
            if let reading = RemoteHLSStreamDescription.audioReading(from: cm, isEnabled: itemTrack.isEnabled, language: lang) {
                readings.append(reading)
            }
        }
        guard sessionID == sid, playerItem === item else { return }
        if !readings.isEmpty, detectedAudioTracks != readings {
            detectedAudioTracks = readings; hostDelegate?.playbackHost(self, didDetectAudioTracks: readings)
        }
    }

    // MARK: - Unified track dumps & audio route diagnostics

    private static func describeTrack(_ assetTrack: AVAssetTrack, includeVideoDetails: Bool) async -> (fourcc: String, extra: String) {
        guard let cm = await Self.formatDescriptions(of: assetTrack).first else { return ("?", "") }
        let fourcc = fourccString(CMFormatDescriptionGetMediaSubType(cm))
        if assetTrack.mediaType == .audio { return (fourcc, " " + audioFormatDescription(cm)) }
        if includeVideoDetails, assetTrack.mediaType == .video { return (fourcc, " " + videoFormatDescription(cm)) }
        return (fourcc, "")
    }

    private static func dumpAssetTracks(_ asset: AVAsset, sid: Int, reason: String) async {
        if let urlAsset = asset as? AVURLAsset { EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) asset.url=\(urlAsset.url.absoluteString) (\(reason))", category: .engine) }
        let tracks = (try? await asset.load(.tracks)) ?? []
        guard !tracks.isEmpty else { EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) asset.tracks empty (\(reason))", category: .engine); return }
        for track in tracks {
            let (fourcc, extra) = await describeTrack(track, includeVideoDetails: false)
            let enabled = (try? await track.load(.isEnabled)) ?? false, playable = (try? await track.load(.isPlayable)) ?? false
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) asset.track type=\(track.mediaType.rawValue) codec='\(fourcc)' enabled=\(enabled) playable=\(playable)\(extra) (\(reason))", category: .engine)
        }
    }

    private static func dumpPlayerItemTracks(_ item: AVPlayerItem, sid: Int) async {
        EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) item.allowedAudioSpatializationFormats=\(spatializationFormatsName(item.allowedAudioSpatializationFormats)) (readyToPlay)", category: .engine)
        let tracks = item.tracks
        guard !tracks.isEmpty else { EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) item.tracks empty (readyToPlay)", category: .engine); return }
        for itemTrack in tracks {
            guard let assetTrack = itemTrack.assetTrack, assetTrack.mediaType == .audio || assetTrack.mediaType == .video else { continue }
            let (fourcc, extra) = await describeTrack(assetTrack, includeVideoDetails: true)
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) item.\(assetTrack.mediaType == .audio ? "audioTrack" : "videoTrack") codec='\(fourcc)' enabled=\(itemTrack.isEnabled)\(extra) (readyToPlay)", category: .engine)
        }
    }

    private static func dumpFailedItemTracks(_ tracks: [AVPlayerItemTrack], sid: Int) async {
        EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) item.tracks count=\(tracks.count)", category: .engine)
        for (idx, itrack) in tracks.enumerated() {
            var fdesc: CMFormatDescription?
            if let assetTrack = itrack.assetTrack { fdesc = await Self.formatDescriptions(of: assetTrack).first }
            let fourCC = fdesc.map { fourccString(CMFormatDescriptionGetMediaSubType($0)) } ?? "<no fdesc>"
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid)   item.tracks[\(idx)] mediaType=\(itrack.assetTrack?.mediaType.rawValue ?? "?") fourCC=\(fourCC) enabled=\(itrack.isEnabled)", category: .engine)
        }
    }

    static func formatDescriptions(of track: AVAssetTrack) async -> [CMFormatDescription] {
        let track = UncheckedAssetTrack(value: track)
        return await loadOffMainActor { try await track.value.load(.formatDescriptions) } ?? []
    }

    private struct UncheckedAssetTrack: @unchecked Sendable { let value: AVAssetTrack }

    nonisolated static func loadOffMainActor<Value: Sendable>(_ load: @escaping @Sendable () async throws -> Value) async -> Value? {
        await BlockingWork.detached(priority: .userInitiated) { try? await load() }.value
    }

    nonisolated private static func videoFormatDescription(_ fmt: CMFormatDescription) -> String {
        let dims = CMVideoFormatDescriptionGetDimensions(fmt), ext = CMFormatDescriptionGetExtensions(fmt) as? [String: Any] ?? [:]
        var parts = ["dim=\(dims.width)x\(dims.height)"]
        if let v = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String { parts.append("primaries=\(v)") }
        if let v = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String { parts.append("transfer=\(v)") }
        if let v = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String { parts.append("matrix=\(v)") }
        if let v = ext[kCMFormatDescriptionExtension_FullRangeVideo as String] as? Bool { parts.append("fullRange=\(v)") }
        return parts.joined(separator: " ")
    }

    private static func warnIfSurroundExceedsRoute(_ item: AVPlayerItem, sid: Int, isAtmosStreamCopy: Bool) async {
        #if os(iOS) || os(tvOS)
        var flacChannels = 0, ac3Channels = 0, ac3Codec = ""
        for itemTrack in item.tracks {
            guard let assetTrack = itemTrack.assetTrack, assetTrack.mediaType == .audio,
                  let cm = await Self.formatDescriptions(of: assetTrack).first else { continue }
            let codec = fourccString(CMFormatDescriptionGetMediaSubType(cm)), lower = codec.lowercased()
            let ch = CMAudioFormatDescriptionGetStreamBasicDescription(cm).map { Int($0.pointee.mChannelsPerFrame) } ?? 0
            if lower == "flac", flacChannels == 0 { flacChannels = ch }
            else if (lower == "ec-3" || lower == "ac-3"), ac3Codec.isEmpty { ac3Codec = codec; ac3Channels = ch }
        }
        let session = AVAudioSession.sharedInstance()
        let routeChannels = max(session.currentRoute.outputs.first?.channels?.count ?? 0, session.outputNumberOfChannels)
        if flacChannels > 2, routeChannels > 0, routeChannels < flacChannels {
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) WARNING: FLAC bridge produced \(flacChannels)-channel LPCM but active audio route carries only \(routeChannels) LPCM channels, tvOS will downmix. A 6-channel route is a 5.1 sink, a 2-channel route is stereo where audioBridgeMode .surroundCompat (EAC3 5.1) keeps surround.", category: .session)
        }
        if !isAtmosStreamCopy, !ac3Codec.isEmpty,
           surroundDownmixSuspected(trackChannels: ac3Channels, routeChannels: routeChannels, maximumRouteChannels: session.maximumOutputNumberOfChannels) {
            EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) WARNING: \(ac3Codec) \(ac3Channels)-channel track playing into a \(routeChannels)-channel route. tvOS will downmix to \(routeChannels) channels (HDMI sink capability advertisement; power cycle sink or toggle Apple TV audio format).", category: .session)
        }
        #endif
    }

    nonisolated static func surroundDownmixSuspected(trackChannels: Int, routeChannels: Int, maximumRouteChannels: Int) -> Bool {
        trackChannels > 2 && routeChannels > 0 && routeChannels < trackChannels && maximumRouteChannels < trackChannels
    }

    nonisolated private static func dumpAudioRoute(sid: Int, phase: String) {
        guard let route = AudioRouteDescription.current() else { return }
        EngineLog.emitLazy("[NativeAVPlayerHost] #\(sid) audioRoute \(route) (\(phase))", category: .engine)
    }

    nonisolated static func spatializationFormatsName(_ formats: AVAudioSpatializationFormats) -> String {
        switch formats {
        case []: return "none"
        case .monoAndStereo: return "monoAndStereo"
        case .multichannel: return "multichannel"
        case .monoStereoAndMultichannel: return "monoStereoAndMultichannel"
        default: return "raw\(formats.rawValue)"
        }
    }

    nonisolated private static func audioFormatDescription(_ fmt: CMFormatDescription) -> String {
        var parts: [String] = []
        if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
            parts.append("sr=\(RemoteHLSStreamDescription.wholeSampleRate(asbd.mSampleRate))")
            parts.append("ch=\(asbd.mChannelsPerFrame)")
            parts.append(String(format: "bits=%d", asbd.mBitsPerChannel))
            parts.append("fmt=\(fourccString(asbd.mFormatID))")
        }
        var layoutSize = 0
        if let layoutPtr = CMAudioFormatDescriptionGetChannelLayout(fmt, sizeOut: &layoutSize),
           layoutSize >= MemoryLayout<AudioChannelLayout>.size {
            let layout = layoutPtr.pointee
            parts.append("layoutTag=0x\(String(layout.mChannelLayoutTag, radix: 16))")
            if layout.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions { parts.append("descs=\(layout.mNumberChannelDescriptions)") }
        } else {
            parts.append("layoutTag=<missing>")
        }
        return parts.joined(separator: " ")
    }
}

extension NativeAVPlayerHost {
    nonisolated static func itemFailureInfo(desc: String, itemError: Error?, relayRefusalCode: Int? = nil) -> PlaybackErrorInfo {
        if let code = TransportSecurityFailure.code(in: itemError) ?? relayRefusalCode {
            return PlaybackErrorInfo(kind: .sourceCertificateRejected, message: TransportSecurityFailure.sentence(for: code),
                                     underlyingDomain: NSURLErrorDomain, underlyingCode: code)
        }
        return PlaybackErrorInfo(kind: .nativeItemFailed, message: desc, underlying: itemError)
    }
}
