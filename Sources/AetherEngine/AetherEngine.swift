import Foundation
import Darwin.Mach
import os
import QuartzCore
import CoreMedia
import CoreVideo
import AVFoundation
import Combine
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

#if canImport(UIKit)
import UIKit
#endif
import MediaPlayer

/// Format-agnostic LGPL 3.0 media engine: demuxes with FFmpeg and presents via Apple's native AVPlayer
/// loopback HLS-fMP4 pipeline or `SoftwarePlaybackHost` (`AVSampleBufferDisplayLayer`).
@MainActor
public final class AetherEngine: ObservableObject {

    // MARK: - Session & Seek Internal State

    /// Per-channel seek state behind `isSeeking` and `seekTarget` (programmatic, native scrub, deferred).
    private struct SeekSlot { var inFlight = false; var target: Double? = nil; var ticket: SeekTicket? = nil }
    private struct SeekState {
        var eventCounter: UInt64 = 0, generation: UInt64 = 0
        var programmatic = SeekSlot(), nativeScrub = SeekSlot(), deferred = SeekSlot()
        var pendingScrubLanding: PendingScrubLanding? = nil
        var scrubLandingWatchdog: Task<Void, Never>? = nil
        var scrubRestartOwnedByProgrammaticSeek = false
    }

    /// Local-only transient state cleared together on session teardown.
    private struct SessionTransientState {
        var clockHoldGeneration = -1
        var displaySwitchGateGeneration: UInt64? = nil
        var airPlayItemSwapSettling = false, airPlayLocalItemForfeited = false
        var airPlayItemSwapSettle: Task<Void, Never>? = nil, airPlayProgressWatchdog: Task<Void, Never>? = nil
        var displayModeDiagnostic: Task<Void, Never>? = nil, playbackPanelProbe: Task<Void, Never>? = nil
        var airPlayLocalItem: (url: URL, servedMaster: Bool)? = nil

        mutating func resetForStop() {
            airPlayProgressWatchdog?.cancel(); airPlayProgressWatchdog = nil
            airPlayItemSwapSettle?.cancel(); airPlayItemSwapSettle = nil; airPlayItemSwapSettling = false
            airPlayLocalItem = nil; airPlayLocalItemForfeited = false
            displayModeDiagnostic?.cancel(); displayModeDiagnostic = nil
            playbackPanelProbe?.cancel(); playbackPanelProbe = nil
        }
    }

    private var seekState = SeekState(), sessionTransient = SessionTransientState()
    private func cancelTask(_ task: inout Task<Void, Never>?) { task?.cancel(); task = nil }

    // MARK: - Public State

    @Published public internal(set) var state: PlaybackState = .idle {
        didSet {
            if case .error = state {} else { errorInfo = nil }
            recomputePlaybackPhase()
            resolveLoadingStashedSeek(from: oldValue)
            if upscaleNativeReturnOwed != nil { settleOwedUpscaleNativeReturn() }
            if Self.backgroundPolicyIsOwedOnResume(
                isBackgrounded: isBackgrounded, retainsPausedPipeline: retainsVideoPipelineWhenBackgrounded,
                from: oldValue, to: state
            ) {
                backgroundActionOwed = true
            }
            settleOwedBackgroundAction()
            if Self.stateChangeRequestsBackgroundDecision(from: oldValue, to: state) {
                requestBackgroundDecision(.paused)
            }
            atmosOutputActivator?.refresh()
            if let logTag { EngineLog.emitLazy("[AetherEngine:\(logTag)] state=\(state)", category: .engine) }
        }
    }

    /// Machine-readable companion to `state`'s `.error` (#376); nil whenever `state` is not `.error`.
    @Published public internal(set) var errorInfo: PlaybackErrorInfo? = nil
    /// Mid-playback rebuffer flag (`state` stays `.playing` across rebuffers; false during initial `.loading`).
    @Published public internal(set) var isBuffering: Bool = false { didSet { recomputePlaybackPhase() } }
    /// Mid-playback rebuffer progress (AE#1168); non-nil exactly while `playbackPhase == .rebuffering`.
    @Published public internal(set) var rebufferProgress: RebufferProgress? = nil
    /// Resident picture ranges in the loopback segment cache or software VOD packet cache on the display axis.
    @Published public internal(set) var residentRanges: [ClosedRange<Double>] = []
    /// Byte-source seekability learned during this load; nil when unprobed or AVFoundation-owned.
    @Published public internal(set) var isSourceSeekable: Bool? = nil {
        didSet {
            guard oldValue != isSourceSeekable, let isSourceSeekable else { return }
            EngineLog.emitLazy("[SourceOpen] phase=capability seekability=\(isSourceSeekable ? "seekable" : "forward-only")", category: .demux)
        }
    }
    var sourceIsForwardOnly: Bool { loadedOptions.sequentialOrigin || isSourceSeekable == false }

    /// Whether the active session accepts a seek (DVR required for live; forward-only VOD refuses arbitrary seeks).
    public var canSeek: Bool {
        guard isSessionReady else { return false }
        switch state {
        case .idle, .loading, .ended, .error: return false
        default: break
        }
        if isLive { return seekableLiveRange != nil }
        guard !sourceIsForwardOnly, duration.isFinite, duration > 0 else { return false }
        if videoRoute == .remoteBypass {
            guard let nativeHost else { return false }
            return nativeHost.seekableEnd > nativeHost.seekableStart
        }
        return isSourceSeekable == true
    }

    /// Unfolded resident ranges on the producer playlist axis, re-folded when `playlistShiftSeconds` moves.
    var residentPlaylistRanges: [ClosedRange<Double>] = []
    /// True from seek entry until physical landing (programmatic, native scrub, or deferred stash; #38).
    @Published public internal(set) var isSeeking: Bool = false { didSet { recomputePlaybackPhase() } }
    /// Display-axis seek destination while a seek is in flight; nil when idle.
    @Published public internal(set) var seekTarget: Double? = nil
    /// Seek-lifecycle transitions carrying outcome and target (including late `.landed` after `.stalled`).
    public var seekEvents: AnyPublisher<SeekEvent, Never> { seekEventSubject.eraseToAnyPublisher() }
    private let seekEventSubject = PassthroughSubject<SeekEvent, Never>()
    /// True while the software host holds the clock at rate 0 waiting for decoder preroll (#800).
    @Published public internal(set) var isClockHeld = false
    /// Clock hold/release transitions for software preroll (#800).
    public var clockHoldEvents: AnyPublisher<ClockHoldEvent, Never> { clockHoldSubject.eraseToAnyPublisher() }
    private let clockHoldSubject = PassthroughSubject<ClockHoldEvent, Never>()

    func applyClockHoldTransition(_ transition: AudioOutput.PrerollTransition) {
        guard transition.generation >= sessionTransient.clockHoldGeneration else { return }
        if transition.generation == sessionTransient.clockHoldGeneration, transition.event == .began { return }
        sessionTransient.clockHoldGeneration = transition.generation
        let held = transition.event == .began
        guard held != isClockHeld else { return }
        isClockHeld = held
        clockHoldSubject.send(transition.event)
    }

    func endClockHold() {
        sessionTransient.clockHoldGeneration = -1
        guard isClockHeld else { return }
        isClockHeld = false
        clockHoldSubject.send(.released(.cancelled))
    }

    /// Fires once per header set with the HTTP status (401/403) when the origin refuses credentials mid-session (AE#792).
    public var sourceAuthorizationRefused: AnyPublisher<Int, Never> {
        sourceAuthorizationRefusedSubject.eraseToAnyPublisher()
    }

    func relayCredentialRefusals(of store: RequestHeaderStore) {
        store.onCredentialRefusal = { [weak self, weak store] status in
            Task { @MainActor [weak self, weak store] in
                guard let self, let store, self.sessionRequestHeaders === store else { return }
                EngineLog.emitLazy("[AetherEngine] AE#792: source refused the request headers (HTTP \(status))", category: .engine)
                self.sourceAuthorizationRefusedSubject.send(status)
            }
        }
    }

    let sourceAuthorizationRefusedSubject = PassthroughSubject<Int, Never>()

    /// Derived single source of truth for playback activity (#85); recomputed on state/buffer/seek/stall changes.
    @Published public internal(set) var playbackPhase: PlaybackPhase = .idle
    /// True once transport has actually rolled in this load; holds `.loading` until motion begins (AE#440).
    var hasTransportRolled = false { didSet { recomputePlaybackPhase() } }
    private var readerStall: ReaderNetworkPhase = .flowing { didSet { recomputePlaybackPhase() } }
    nonisolated static func publishesTransportPause(hasTransportRolled: Bool, transportIntentIsPlaying: Bool) -> Bool { hasTransportRolled || !transportIntentIsPlaying }
    /// Excludes brief `evaluatingBufferingRate` resume checks from rebuffer state (Sodalite#168).
    nonisolated static func nativeWaitIsRebuffer(status: AVPlayer.TimeControlStatus, reason: AVPlayer.WaitingReason?) -> Bool { status == .waitingToPlayAtSpecifiedRate && reason != .evaluatingBufferingRate }

    private func recomputePlaybackPhase() {
        let next = PlaybackPhase.derive(state: state, isBuffering: isBuffering, isSeeking: isSeeking,
                                        stall: readerStall, transportHasRolled: hasTransportRolled)
        refreshRebufferProgress(phase: next)
        if playbackPhase != next { playbackPhase = next }
    }

    func setReaderNetworkPhase(_ phase: ReaderNetworkPhase) {
        guard readerStall != phase else { return }
        EngineLog.emitLazy("[AetherEngine] source network axis \(readerStall) -> \(phase)", category: .session)
        readerStall = phase
    }

    var currentSeekGeneration: UInt64 { seekState.generation }
    func advanceSeekGeneration() -> UInt64 { seekState.generation &+= 1; return seekState.generation }

    struct SeekTicket { let id: UInt64; let target: Double; let origin: SeekEvent.Origin; var departure: Double? = nil }
    struct PendingScrubLanding { let displayTarget: Double; let playlistTarget: Double; let frozenRendered: Double }
    static let nativeScrubLandingBudgetSeconds: Double = 8.0

    var programmaticSeekTicket: SeekTicket? { get { seekState.programmatic.ticket } set { seekState.programmatic.ticket = newValue } }
    var nativeScrubSeekTicket: SeekTicket? { get { seekState.nativeScrub.ticket } set { seekState.nativeScrub.ticket = newValue } }
    var pendingScrubLanding: PendingScrubLanding? { get { seekState.pendingScrubLanding } set { seekState.pendingScrubLanding = newValue } }
    var scrubLandingWatchdog: Task<Void, Never>? { get { seekState.scrubLandingWatchdog } set { seekState.scrubLandingWatchdog = newValue } }
    var scrubRestartOwnedByProgrammaticSeek: Bool { get { seekState.scrubRestartOwnedByProgrammaticSeek } set { seekState.scrubRestartOwnedByProgrammaticSeek = newValue } }
    private func nextSeekEventID() -> UInt64 { seekState.eventCounter &+= 1; return seekState.eventCounter }

    func emitSeekEvent(id: UInt64, origin: SeekEvent.Origin, outcome: SeekEvent.Outcome, target: Double, departure: Double? = nil) {
        let event = SeekEvent(id: id, origin: origin, outcome: outcome, target: target, departure: departure)
        EngineLog.emitLazy("[AetherEngine] \(event)", category: .engine)
        seekEventSubject.send(event)
    }

    private func beginSeekTicket(origin: SeekEvent.Origin, target: Double, departure: Double? = nil) -> SeekTicket {
        let ticket = SeekTicket(id: nextSeekEventID(), target: target, origin: origin, departure: departure)
        emitSeekEvent(id: ticket.id, origin: origin, outcome: .began, target: target, departure: departure)
        return ticket
    }

    func closeSeekTicket(_ ticket: inout SeekTicket?, with outcome: SeekEvent.Outcome) {
        guard let open = ticket else { return }
        emitSeekEvent(id: open.id, origin: open.origin, outcome: outcome, target: open.target, departure: open.departure)
        ticket = nil
    }

    /// Emits `.stalled` while keeping the ticket open so a late recovery landing reuses the same id (#38).
    func reportSeekStalled() {
        guard let open = seekState.programmatic.ticket else { return }
        emitSeekEvent(id: open.id, origin: open.origin, outcome: .stalled, target: open.target, departure: open.departure)
    }

    private func recomputeSeekSignal() {
        let seeking = seekState.programmatic.inFlight || seekState.nativeScrub.inFlight || seekState.deferred.inFlight
        sideReaderLinkGate.setSeeking(seeking)
        if isSeeking != seeking { isSeeking = seeking }
        let target = seekState.programmatic.target ?? seekState.nativeScrub.target ?? seekState.deferred.target
        if seekTarget != target { seekTarget = target }
    }

    private func setSeekSlot(_ path: WritableKeyPath<SeekState, SeekSlot>, inFlight: Bool, target: Double?) {
        seekState[keyPath: path].inFlight = inFlight
        seekState[keyPath: path].target = inFlight ? target : nil
        recomputeSeekSignal()
    }

    var hostSeekStashedDuringLoad: Bool { seekState.deferred.ticket != nil }

    func beginDeferredSeek(target: Double, departure: Double? = nil) {
        closeSeekTicket(&seekState.deferred.ticket, with: .superseded)
        seekState.deferred.ticket = beginSeekTicket(origin: .deferred, target: target, departure: departure)
        setSeekSlot(\.deferred, inFlight: true, target: target)
    }

    func endDeferredSeek(_ outcome: SeekEvent.Outcome) {
        guard seekState.deferred.inFlight || seekState.deferred.ticket != nil else { return }
        closeSeekTicket(&seekState.deferred.ticket, with: outcome)
        setSeekSlot(\.deferred, inFlight: false, target: nil)
    }

    nonisolated static let rebuildReopenEndMarginSeconds: Double = 2.0
    nonisolated static func rebuildKeepsStashedSeek(
        _ stashed: PendingPreReadySeek?, hostSeekOpen: Bool, isLive: Bool, resumeOverride: Double?, discTitleIDOverride: Int?
    ) -> Bool {
        guard let stashed, hostSeekOpen, !isLive else { return false }
        return resumeOverride == nil && discTitleIDOverride == nil && stashed.origin.followsHostContract
    }
    nonisolated static func rebuildResumePosition(planned: Double, stashed: PendingPreReadySeek?, isLive: Bool, duration: Double) -> Double {
        guard let stashed, !isLive, stashed.seconds.isFinite else { return planned }
        return (duration > 0 && stashed.seconds > duration - rebuildReopenEndMarginSeconds) ? planned : max(0, stashed.seconds)
    }

    private static func prepareSeekLanding(session: HLSVideoEngine?, itemSeconds: Double) async -> Double {
        guard let session else { return itemSeconds }
        return await BlockingWork.detached(priority: .userInitiated) { () -> Double in
            session.preparedSeekLanding(itemSeconds: itemSeconds)
        }.value
    }

    func emitSeekRejected(_ reason: SeekEvent.Rejection, target: Double, origin: SeekEvent.Origin = .programmatic, departure: Double? = nil) {
        emitSeekEvent(id: nextSeekEventID(), origin: origin, outcome: .rejected(reason), target: target, departure: departure)
    }

    func finalizeLateRecoverySeekLanding(rendered: Double) {
        closeSeekTicket(&seekState.programmatic.ticket, with: .landed(renderedTime: rendered))
        guard seekState.programmatic.inFlight else { return }
        setSeekSlot(\.programmatic, inFlight: false, target: nil)
        if let nativeHost { reconcileNativeSeekTransport(host: nativeHost, isStarved: false) }
    }

    /// Wired to `HLSVideoEngine.onSeekStateChanged`; holds `isSeeking` across WAN fetch/decode (measured 1.4 s) via landing watch.
    func setNativeScrubSeek(inFlight: Bool, target: Double?) {
        if inFlight {
            seekState.scrubRestartOwnedByProgrammaticSeek = seekState.programmatic.inFlight
            guard let target else {
                setSeekSlot(\.nativeScrub, inFlight: true, target: nil)
                return
            }
            if let open = seekState.nativeScrub.ticket, open.target != target {
                closeSeekTicket(&seekState.nativeScrub.ticket, with: .superseded)
            }
            if seekState.nativeScrub.ticket == nil, !seekState.scrubRestartOwnedByProgrammaticSeek {
                seekState.nativeScrub.ticket = beginSeekTicket(origin: .nativeScrub, target: target)
            }
            seekState.pendingScrubLanding = nil
            cancelTask(&seekState.scrubLandingWatchdog)
            setSeekSlot(\.nativeScrub, inFlight: true, target: target)
            return
        }
        guard !seekState.scrubRestartOwnedByProgrammaticSeek,
              let watchTarget = seekState.nativeScrub.target,
              let host = nativeHost else {
            let renderedTime = isLive && videoRoute == .loopback
                ? (nativeHost?.renderedTime ?? nativeClockSeconds) + liveSessionShiftSeconds + liveItemAxisOffsetSeconds
                : PresentationAxis.display(sourcePTS: clock.sourceTime, origin: sourcePresentationOrigin)
            finishNativeScrubSeek(.landed(renderedTime: renderedTime))
            return
        }
        seekState.pendingScrubLanding = PendingScrubLanding(
            displayTarget: watchTarget,
            playlistTarget: isLive && videoRoute == .loopback
                ? watchTarget - liveSessionShiftSeconds - liveItemAxisOffsetSeconds
                : PresentationAxis.source(displayTime: watchTarget, origin: sourcePresentationOrigin) - playlistShiftSeconds,
            frozenRendered: host.renderedTime
        )
        cancelTask(&seekState.scrubLandingWatchdog)
        let budget = Self.nativeScrubLandingBudgetSeconds
        seekState.scrubLandingWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
            guard !Task.isCancelled, let self, self.seekState.pendingScrubLanding != nil else { return }
            EngineLog.emitLazy("[AetherEngine] scrub landing watch expired after \(String(format: "%.0f", budget))s; reporting stalled", category: .engine)
            self.finishNativeScrubSeek(.stalled)
        }
        checkPendingScrubLanding(rendered: host.renderedTime)
    }

    func finishNativeScrubSeek(_ outcome: SeekEvent.Outcome) {
        seekState.pendingScrubLanding = nil
        cancelTask(&seekState.scrubLandingWatchdog)
        closeSeekTicket(&seekState.nativeScrub.ticket, with: outcome)
        setSeekSlot(\.nativeScrub, inFlight: false, target: nil)
    }

    func checkPendingScrubLanding(rendered: Double) {
        guard let watch = seekState.pendingScrubLanding,
              Self.nativeScrubLanded(rendered: rendered, target: watch.playlistTarget, frozen: watch.frozenRendered) else { return }
        let renderedTime = isLive && videoRoute == .loopback
            ? rendered + liveSessionShiftSeconds + liveItemAxisOffsetSeconds
            : PresentationAxis.display(sourcePTS: rendered + playlistShiftSeconds, origin: sourcePresentationOrigin)
        finishNativeScrubSeek(.landed(renderedTime: renderedTime))
    }

    /// High-frequency playback clock split out so ~10 Hz ticks do not invalidate engine observers (#29).
    public let clock = PlaybackClock()
    /// Forwarder for `clock.currentTime` (subscribe to `clock.$currentTime` for push updates).
    public var currentTime: Double { clock.currentTime }
    /// Deactivate the shared `AVAudioSession` on final teardown (default `false`; opt in to close HDMI Atmos MAT ring).
    public var deactivatesAudioSessionOnStop: Bool = false
    /// Short instance tag carried in shared-output and state-transition logs (Sodalite#175).
    public var logTag: String?
    @Published public internal(set) var duration: Double = 0 {
        didSet { if duration != oldValue, containerChapterSource != nil { republishMediaChapters() } }
    }
    /// Forwarder for `clock.progress`.
    public var progress: Float { clock.progress }
    @Published public internal(set) var audioTracks: [TrackInfo] = []
    @Published public internal(set) var subtitleTracks: [TrackInfo] = []
    /// Container metadata (tags + cover), populated from the probe before dispatch; nil while idle.
    @Published public private(set) var metadata: MediaMetadata?
    /// Active audio stream index matching `TrackInfo.id`, or nil when no audio is wired.
    @Published public internal(set) var activeAudioTrackIndex: Int?
    @Published public internal(set) var videoFormat: VideoFormat = .sdr { didSet { recomputeDynamicRangeState() } }
    /// Dynamic range presented by the mounted video route and its display-confirmation state.
    @Published public internal(set) var dynamicRangeState: VideoDynamicRangeState = .confirmed(.sdr)

    var routeVideoFormat: VideoFormat = .sdr { didSet { if routeVideoFormat != oldValue { recomputeDynamicRangeState() } } }
    var routeLeftPrimaryMaster = false, nextLoadKeepsDynamicRange = false, loadKeepsDynamicRange = false
    var sessionClampedVideoFormat: VideoFormat = .sdr
    var sessionVideoBaseTransfer: AVColorTransferCharacteristic = AVCOL_TRC_UNSPECIFIED

    /// Source video format before panel clamping (for Stats for Nerds); `videoFormat` reflects panel output.
    @Published public internal(set) var sourceVideoFormat: VideoFormat = .sdr
    /// Dolby Vision profile number (5, 7, 8, 10) from the dvcC/dvvC record, or nil when not DV.
    @Published public internal(set) var sourceDVProfile: Int? = nil
    /// Dolby Vision profile rewrite applied to the served stream (`.profile7ToProfile81` or nil).
    @Published public internal(set) var dolbyVisionConversion: DolbyVisionConversion? = nil
    /// FEL curve fold state for this session (AE#1158); nil without a Profile 7 conversion or before first packet.
    @Published public internal(set) var dolbyVisionFoldState: DolbyVisionFoldState? = nil
    /// Base-layer signal compatibility ID from the dvcC/dvvC record (AE#461); nil when unavailable.
    public internal(set) var sourceDVBLCompatID: Int? = nil
    /// `LoadOptions.dolbyVisionHandling` resolved against the loaded source (`.automatic` or `.baseLayerOnly`; AE#1157).
    public var sessionDolbyVisionHandling: DolbyVisionHandling {
        loadedOptions.dolbyVisionHandling.resolved(forDolbyVisionProfile: routedDVProfile)
    }
    var routedDVProfile: Int? { DolbyVisionRecordAudit.correctedProfile(record: sourceDVProfile, rpu: sourceDolbyVisionRPUProfile) ?? sourceDVProfile }
    var sessionDisplayEligibleForHDR: Bool { sessionObservedDisplayCaps?.supportsHDR ?? false }
    var sourceCarriesHDR10PlusMetadata = false, sourceSoftwareOnlyForUpscale = false, sourceSoftwareOnlyForVideoProcessing = false
    var sourceDolbyVisionRPUProfile: Int? = nil, sourceMeasuredFrameRate: AVRational? = nil
    var sessionPanelHDRReadout: Bool? = nil, sessionObservedDisplayCaps: DisplayCapabilities? = nil
    var sourceElType: String? = nil, upscaleNativeReturnOwed: UInt64? = nil, nativeReturnOwedBy = "[Upscale] stage"
    var sourceUpscalePlan: UpscalePlan? = nil, sourceUpscaleDisabled: UpscaleStatus? = nil, sourceUpscaleFrameRate: Double? = nil
    var sourceVideoProcessingPlan: VideoProcessingPlan? = nil, sourceVideoProcessingDisabled: VideoProcessingStatus? = nil, sourceVideoProcessingFrameRate: Double? = nil

    /// Whether the loaded Dolby Vision source has a base layer `.baseLayerOnly` can present.
    public internal(set) var sourceDolbyVisionBaseLayerPresentable: Bool = false
    /// Nominal source frame rate (fps) from container `avg_frame_rate` / `r_frame_rate`, or nil.
    @Published public internal(set) var sourceVideoFrameRate: Double? = nil
    /// Resolved progressive/interlaced scan mode (AE#983); `.unknown` before load or on remote-HLS bypass.
    @Published public internal(set) var sourceVideoScan: VideoScan = .unknown
    /// Declared 3D stereo layout from `AV_PKT_DATA_STEREO3D` / multilayer disposition, or nil.
    @Published public internal(set) var sourceVideoStereoLayout: VideoStereoLayout? = nil
    /// Declared source video bitrate in bits/second (0 when undeclared).
    @Published public internal(set) var sourceVideoBitrate: Int64 = 0
    /// Source video codec in libavcodec vocabulary ("hevc", "h264", "av1", ...), or nil.
    @Published public internal(set) var sourceVideoCodecName: String? = nil
    /// Source video pixel format, bit depth, color description, and profile (AE#658).
    @Published public internal(set) var sourceVideoStreamFormat: VideoStreamFormat? = nil
    /// Software decoder output format and display buffer description (AE#658); nil on native path.
    @Published public internal(set) var decodedVideoFormat: DecodedVideoFormat? = nil
    /// Container opened by libavformat, or nil before load / on remote-HLS bypass.
    @Published public internal(set) var sourceContainerFormat: String? = nil

    // MARK: - Disc titles / chapters (#67)

    /// Selectable titles on the loaded disc image (Blu-ray playlists / DVD titles), longest first.
    @Published public internal(set) var discTitles: [TitleInfo] = []
    /// Currently playing disc title, or nil for non-disc sources.
    @Published public internal(set) var selectedDiscTitle: TitleInfo?
    /// Chapters of the selected disc title.
    @Published public internal(set) var discChapters: [ChapterInfo] = []
    /// Container (Matroska/MP4) chapters on the 0-based playback axis; empty for disc sources.
    @Published public internal(set) var mediaChapters: [ChapterInfo] = []
    var containerChapterSource: Demuxer.ContainerChapterSource? = nil, softwareClockSessionZero: Double? = nil, activeDiscTitleID: Int? = nil
    var sourceStartSeconds: Double = 0

    /// Active playback backend (`.native`, `.software`, `.audio`, `.none`); hosts should branch on `videoRoute`.
    @Published public internal(set) var playbackBackend: PlaybackBackend = .none {
        didSet {
            recomputeVideoRoute()
            recomputeAudioDelivery()
            recomputeAirPlayPictureStaysLocal()
            if playbackBackend != .none { republishMediaChapters() }
        }
    }

    /// True on iOS while a wireless AirPlay receiver holds audio and the software layer stays local.
    @Published public internal(set) var airPlayPictureStaysLocal = false
    /// True on iOS while `airPlayPictureStaysLocal` holds and `setAirPlayReceiverShowsVideo(true)` can move picture (AE#1070).
    @Published public internal(set) var airPlayPictureCanMoveToReceiver = false
    /// True on iOS while `airPlayPictureStaysLocal` holds only because no video receiver was reported at load.
    @Published public internal(set) var airPlayPictureFollowsReceiver = false

    nonisolated static func airPlayPictureFollowsReceiver(
        staysLocal: Bool, receiverAtLoad: Bool?, reopensAtPosition: Bool, customSourceIsSeekable: Bool
    ) -> Bool {
        staysLocal && receiverAtLoad == false && (reopensAtPosition || customSourceIsSeekable)
    }

    /// True on iOS when a custom source's AirPlay receiver answer changed and awaits a host reload.
    @Published public internal(set) var airPlayRouteAwaitsLoad = false
    /// Active video transcode status for the AirPlay transcode route, or nil when passing source video through.
    @Published public internal(set) var videoTranscode: VideoTranscodeStatus?

    nonisolated static func airPlayPictureStaysLocal(
        backend: PlaybackBackend, wirelessAirPlayRoute: Bool, screenMirrored: Bool = false
    ) -> Bool {
        wirelessAirPlayRoute && backend == .software && !screenMirrored
    }

    private(set) var screenMirrored = false

    /// Tell the engine whether the screen is being mirrored so `airPlayPictureStaysLocal` reads false (iOS only).
    public func setScreenMirrored(_ mirrored: Bool) {
        guard screenMirrored != mirrored else { return }
        screenMirrored = mirrored
        recomputeAirPlayPictureStaysLocal()
    }

    private(set) var airPlayReceiverShowsVideo = false

    /// Tell the engine whether the active AirPlay receiver shows video (routes FEL / interlaced H.264 native on iOS; AE#1070).
    public func setAirPlayReceiverShowsVideo(_ shows: Bool) {
        guard airPlayReceiverShowsVideo != shows else { return }
        airPlayReceiverShowsVideo = shows
        let effect = shows
            ? "a FEL source or interlaced H.264 takes the native route"
            : "a FEL source keeps the dual-layer route, interlaced H.264 the software deinterlacer"
        EngineLog.emitLazy("[AirPlay] host reports the receiver \(shows ? "shows" : "does not show") video: \(effect)", category: .engine)
        recheckInterlaceRouteForAirPlayReceiver()
        recomputeAirPlayRouteAwaitsLoad()
    }

    nonisolated static func airPlayVideoReceiverHoldsRoute(wirelessAirPlayRoute: Bool, receiverShowsVideo: Bool) -> Bool {
        wirelessAirPlayRoute && receiverShowsVideo
    }

    nonisolated static func airPlayRouteAwaitsLoad(
        receiverAtLoad: Bool?, receiverNow: Bool, reopensAtPosition: Bool, customSourceIsSeekable: Bool
    ) -> Bool {
        guard let receiverAtLoad, !reopensAtPosition, customSourceIsSeekable else { return false }
        return receiverAtLoad != receiverNow
    }

    func recomputeAirPlayRouteAwaitsLoad() {
        let awaits = playbackBackend != .none && isCustomSource && (Self.airPlayRouteAwaitsLoad(
            receiverAtLoad: airPlayRouteReceiverAtLoad,
            receiverNow: Self.airPlayVideoReceiverHoldsRoute(
                wirelessAirPlayRoute: Self.isWirelessAirPlayRoute(), receiverShowsVideo: airPlayReceiverShowsVideo),
            reopensAtPosition: interlaceRouteReopensAtPosition,
            customSourceIsSeekable: customSourceIsSeekable
        ) || (airPlayTranscodeRefusalAwaitsLoad && customSourceIsSeekable))
        guard airPlayRouteAwaitsLoad != awaits else { return }
        airPlayRouteAwaitsLoad = awaits
        if awaits {
            EngineLog.emitLazy("[AirPlay] a custom source: the receiver answer its route was decided with changed; the route follows at the host's next load", category: .engine)
        }
    }

    func recomputeAirPlayPictureStaysLocal() {
        recomputeAirPlayRouteAwaitsLoad()
        let next = Self.airPlayPictureStaysLocal(
            backend: playbackBackend, wirelessAirPlayRoute: Self.isWirelessAirPlayRoute(), screenMirrored: screenMirrored)
        let canMove = Self.airPlayPictureCanMoveToReceiver(
            staysLocal: next, interlaceReceiverAtLoad: airPlayRouteReceiverAtLoad,
            reopensAtPosition: interlaceRouteReopensAtPosition)
        if airPlayPictureCanMoveToReceiver != canMove { airPlayPictureCanMoveToReceiver = canMove }
        let follows = Self.airPlayPictureFollowsReceiver(
            staysLocal: next, receiverAtLoad: airPlayRouteReceiverAtLoad,
            reopensAtPosition: interlaceRouteReopensAtPosition,
            customSourceIsSeekable: isCustomSource && customSourceIsSeekable)
        if airPlayPictureFollowsReceiver != follows { airPlayPictureFollowsReceiver = follows }
        guard airPlayPictureStaysLocal != next else { return }
        airPlayPictureStaysLocal = next
        EngineLog.emitLazy(
            next
                ? "[AirPlay] wireless receiver holds the audio route, but the software path draws the picture on this device: the receiver plays sound only"
                : "[AirPlay] picture and audio route agree again",
            category: .engine)
    }

    /// Pipeline serving this session (#321), derived from `playbackBackend` and `loadedOptions.nativeRemoteHLS`.
    @Published public internal(set) var videoRoute: VideoRoute = .none

    private func recomputeVideoRoute() {
        let next = VideoRoute.derive(backend: playbackBackend, nativeRemoteHLS: loadedOptions.nativeRemoteHLS)
        guard videoRoute != next else { return }
        videoRoute = next
        recomputeDynamicRangeState()
        if next != .none {
            EngineLog.emitLazy("[AetherEngine] #321: effective video route = \(next.rawValue)", category: .engine)
        }
    }

    /// How this session's audio reaches the renderer (AE#462), derived from backend, options, and active pipeline.
    @Published public internal(set) var audioDelivery: AudioDelivery = .none

    private var livePipelineAudioDelivery: (loopback: AudioDelivery?, software: AudioDelivery?, audioOnly: AudioDelivery?) {
        (loopback: nativeVideoSession?.audioDelivery,
         software: softwareHost?.audioDelivery,
         audioOnly: audioAVPlayerActive ? .playerManaged : (audioHost != nil ? .decoded : nil))
    }

    func recomputeAudioDelivery() {
        let pipeline = livePipelineAudioDelivery
        let next = AudioDelivery.derive(
            backend: playbackBackend, nativeRemoteHLS: loadedOptions.nativeRemoteHLS,
            loopbackSession: pipeline.loopback, softwareHost: pipeline.software, audioOnlyHost: pipeline.audioOnly)
        recomputeAudioShapingState()
        guard audioDelivery != next else { return }
        audioDelivery = next
        if next != .none {
            EngineLog.emitLazy("[AetherEngine] AE#462: audio delivery = \(next.rawValue)", category: .engine)
        }
    }

    /// Whether this session's audio is shaped as requested by `audioShaping` (AE#923).
    @Published public internal(set) var audioShapingState: AudioShapingState = .off

    private var livePipelineAppliesShaping: Bool? {
        func engineOwned(applied: Bool?, delivery: AudioDelivery?) -> Bool? {
            guard let applied, let delivery else { return nil }
            if applied { return true }
            return delivery == .noAudioInSource || delivery == .droppedNoPipeline ? false : nil
        }
        switch playbackBackend {
        case .none, .aether: return nil
        case .native:
            if loadedOptions.nativeRemoteHLS { return false }
            return engineOwned(applied: nativeVideoSession?.audioShapingApplied, delivery: nativeVideoSession?.audioDelivery)
        case .software:
            return engineOwned(applied: softwareHost?.audioShapingApplied, delivery: softwareHost?.audioDelivery)
        case .audio:
            if audioAVPlayerActive { return false }
            return audioHost.flatMap { $0.audioShaping.isActive ? true : nil }
        }
    }

    func recomputeAudioShapingState() {
        let next = AudioShapingState.derive(shaping: loadedOptions.audioShaping, pipelineApplies: livePipelineAppliesShaping)
        guard audioShapingState != next else { return }
        audioShapingState = next
        EngineLog.emitLazy("[AetherEngine] AE#923: audio shaping \(next.rawValue) (\(loadedOptions.audioShaping.summary))", category: .engine)
    }

    /// Timing adjustment for subtitles composited into software PiP frames (media seconds); persists across loads.
    public private(set) var softwareSubtitleDelaySeconds: Double = 0

    /// Updates software PiP subtitle composition delay without reopening media.
    public func setSoftwareSubtitleDelay(_ seconds: Double) {
        guard seconds.isFinite, seconds != softwareSubtitleDelaySeconds else { return }
        softwareSubtitleDelaySeconds = seconds
        softwareHost?.updateSubtitleCompositor(
            cues: softwarePiPSubtitleCues(primary: subtitleCues, secondary: secondarySubtitleCues),
            enabled: pictureInPictureActive, delaySeconds: seconds)
        EngineLog.emitLazy("[AetherEngine] software subtitle delay=\(seconds)s", category: .engine)
        syncSubtitleForwardPrefetchWithAdvanceReach()
    }

    /// Master enable for background playback (iOS: PiP + background audio; tvOS: PiP keepalive; AE#1080).
    public var backgroundPlaybackEnabled = true {
        didSet { nativeHost?.backgroundAudioAllowed = backgroundPlaybackEnabled }
    }
    /// Whether renderer paths activate the shared `AVAudioSession` during load and interruption recovery.
    public var rendererAudioSessionActivationEnabled = true
    /// Activate the shared `AVAudioSession` on the native path after the play gate (for bare `AVPlayerLayer` hosts; AE#1110).
    public var nativeAudioSessionActivationEnabled = false
    /// Keep a paused video session through background suspension instead of releasing its pipeline.
    public var retainsVideoPipelineWhenBackgrounded = false

    /// Set by the host from its PiP delegate; drives keepalive, software compositor, and layer fit.
    public var pictureInPictureActive = false {
        didSet {
            #if os(macOS)
            updatePictureInPictureTracking()
            #endif
            updatePictureFit()
            nativeHost?.pictureInPictureActive = pictureInPictureActive
            softwareHost?.updateSubtitleCompositor(
                cues: softwarePiPSubtitleCues(primary: subtitleCues, secondary: secondarySubtitleCues),
                enabled: pictureInPictureActive, delaySeconds: softwareSubtitleDelaySeconds)
            refreshInjectedASSSubtitleRendering()
            noteVideoPresentationToHost()
            #if os(tvOS)
            if closingPictureInPictureOwesBackgroundDecision(wasActive: oldValue) {
                settleBackgroundDecisionAfterPictureInPictureClosed()
            }
            #endif
        }
    }
    var isResettingPictureInPictureForStop = false

    func closingPictureInPictureOwesBackgroundDecision(wasActive: Bool) -> Bool {
        wasActive && !pictureInPictureActive && !isResettingPictureInPictureForStop
    }

    /// Seconds a paused session survives iOS backgrounding under a background-task assertion before teardown (#127).
    public var backgroundTeardownGraceSeconds: Double = 15
    /// Max seconds a native audio-track switch waits for the outgoing frame before swapping unheld (AE#711; capped at 3 s).
    public var heldPictureFrameWaitSeconds: Double = AetherEngine.defaultHeldPictureFrameWaitSeconds
    /// True once the active session's transport is ready to accept seeks and report real time (#127).
    @Published public internal(set) var isSessionReady = false
    /// Latched true per load once the active video path has a first frame ready for display (#315).
    @Published public internal(set) var hasFirstFrameReadyForDisplay = false
    var sessionPublishesVideoDisplaySignal = false
    /// Determinate startup checkpoint progress (#361); nil before first load and after `stop()`.
    @Published public internal(set) var startupProgress: StartupProgress?
    /// True while the post-load play gate waits for a display mode switch to settle (AE#1000).
    @Published public internal(set) var isAwaitingDisplaySwitch = false

    func awaitingDisplaySwitch(generation: UInt64, _ gate: () async -> Void) async {
        sessionTransient.displaySwitchGateGeneration = generation
        isAwaitingDisplaySwitch = true
        await gate()
        if sessionTransient.displaySwitchGateGeneration == generation { clearDisplaySwitchGate() }
    }

    func clearDisplaySwitchGate() {
        sessionTransient.displaySwitchGateGeneration = nil
        if isAwaitingDisplaySwitch { isAwaitingDisplaySwitch = false }
    }

    struct PendingPreReadySeek: Equatable { var seconds: Double; var origin: SeekOrigin; var exact = false; var departure: Double? = nil }
    var pendingPreReadySeek: PendingPreReadySeek? = nil, liveRejoinAuditUntil: Date? = nil, liveRejoinAuditLastEmit: Date? = nil
    var liveItemAxisOffsetSeconds: Double = 0
    var liveItemAxisArmedGeneration = -1, liveItemAxisOffsetGeneration = -1, liveItemAxisStatedGeneration = -1
    var liveRejoinPlacementGeneration = -1, liveAcceptedItemGeneration = -1
    private var nextLoadRequestsInPlaceItemHandover = false
    var pendingInPlaceItemHandover = false

    /// Software-path PiP bridge (`AVSampleBufferDisplayLayer`); nil when idle or on native route.
    @Published public internal(set) var softwarePiPSource: SoftwarePiPSource?
    /// Presented pixel size (with PAR applied) on the software path (#353); nil on native/audio paths.
    @Published public internal(set) var softwareDisplaySize: CGSize? {
        didSet {
            updatePictureFit()
            #if os(macOS)
            updatePictureInPictureAspect()
            #endif
            if oldValue != softwareDisplaySize { refreshFillTransform() }
        }
    }
    #if os(macOS)
    var pictureInPictureArea: CGSize? {
        didSet { if oldValue != pictureInPictureArea { updatePictureFit() } }
    }
    var pictureInPictureAreaTracker: PictureInPictureAreaTracker?
    #endif

    /// Low-resolution upscale stage status (#846); published on first upscaled frame, nil when inactive.
    @Published public internal(set) var activeUpscale: UpscaleStatus?
    /// Picture-processing stage status (#957); published on first processed frame, nil when inactive.
    @Published public internal(set) var activeVideoProcessing: VideoProcessingStatus?

    /// Native `AVPlayerLayer` for host-managed PiP (#288); nil when no native session or on `.avPlayerOutput` FEL.
    public var nativePlayerLayer: AVPlayerLayer? {
        #if DualLayerDolbyVision
        if dualLayerOutputRoute != nil { return nil }
        #endif
        return nativeHost?.playerLayer
    }

    var isBackgrounded = false, backgroundActionOwed = false, playRequestedDuringLoad = false
    var resumeAfterInterruption = false, audioInterruptionActive = false, playDeferredByInterruption = false, userPauseCount = 0
    var loadInFlightGeneration: UInt64? { didSet { if loadInFlightGeneration != oldValue { resumeLoadSettleWaiters() } } }
    var loadSettleWaiters: [CheckedContinuation<Void, Never>] = []
    var backgroundPolicyForTesting: (@MainActor (AetherEngine) async -> Void)? = nil
    var backgroundDecisionObserverForTesting: (@MainActor (BackgroundTrigger, BackgroundDecision) -> Void)? = nil
    #if os(iOS)
    var backgroundGraceTask: Task<Void, Never>? = nil
    var backgroundGraceAssertion: UIBackgroundTaskIdentifier = .invalid
    #endif

    nonisolated static func shouldKeepVideoAlive(enabled: Bool, pipActive: Bool, state: PlaybackState) -> Bool { enabled && (pipActive || state == .playing) }
    nonisolated static func shouldKeepVideoAliveTV(enabled: Bool, pipActive: Bool) -> Bool { enabled && pipActive }
    nonisolated static func shouldHandOverItemInPlace(pipActive: Bool, hostRequested: Bool = false, playingInBackground: Bool = false, priorBackendWasNative: Bool) -> Bool { priorBackendWasNative && (pipActive || hostRequested || playingInBackground) }
    nonisolated static func shouldReleaseSubtitleProxyForBackground(hasProxy: Bool, isCustomSource: Bool) -> Bool { hasProxy && !isCustomSource }
    nonisolated static func shouldPreserveNativeHostAcrossLoad(backend: PlaybackBackend, nativeHostSurvives: Bool, mediaServicesWereReset: Bool = false) -> Bool { !mediaServicesWereReset && (backend == .native || nativeHostSurvives) }

    private var mediaServicesResetPending = false

    func noteMediaServicesReset(lost: Bool) {
        mediaServicesResetPending = true
        dropAtmosOutputActivator()
        EngineLog.emitLazy("[AetherEngine] #597 media services were \(lost ? "lost" : "reset"): every audio and video object this process holds is invalid, so the next load builds fresh native and audio-only players", category: .engine)
    }

    func consumeMediaServicesReset() -> Bool { let p = mediaServicesResetPending; mediaServicesResetPending = false; return p }

    func dropAudioPlayerHostAfterMediaServicesReset() {
        guard let host = audioAVPlayerHost else { return }
        host.stop(); audioAVPlayerHost = nil; audioAVPlayerActive = false
        EngineLog.emitLazy("[AetherEngine] #597 audio-only AVPlayer dropped after the media services reset; the next audio load builds a fresh one", category: .engine)
    }

    func consumeInPlaceItemHandoverRequest(priorBackendWasNative: Bool) -> Bool {
        let hostRequested = nextLoadRequestsInPlaceItemHandover; nextLoadRequestsInPlaceItemHandover = false
        return Self.shouldHandOverItemInPlace(
            pipActive: pictureInPictureActive, hostRequested: hostRequested,
            playingInBackground: isBackgrounded && backgroundPlaybackEnabled && state == .playing,
            priorBackendWasNative: priorBackendWasNative)
    }

    nonisolated static func softwarePiPTimeRange(isLive: Bool, sourceTime: Double, currentTime: Double, duration: Double) -> CMTimeRange {
        guard !isLive, duration.isFinite, duration > 0 else { return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
        return CMTimeRange(start: CMTime(seconds: sourceTime - currentTime, preferredTimescale: 600),
                           duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    enum BackgroundAction: Equatable { case doNothing, enterSoftwareAudioOnly, teardownVideo }
    enum BackgroundStep: Equatable { case perform(BackgroundAction), deferTeardown(afterSeconds: Double) }
    enum LoadingStashResolution { case replay, discard, hold }

    nonisolated static func backgroundAction(
        isAudioBackend: Bool, hasSoftwareHost: Bool, softwareHostHasAudio: Bool,
        keepVideoAlive: Bool, pipActive: Bool, state: PlaybackState, retainPausedVideoPipeline: Bool = false
    ) -> BackgroundAction {
        if (retainPausedVideoPipeline && state == .paused) || isAudioBackend { return .doNothing }
        if keepVideoAlive {
            if !hasSoftwareHost || pipActive { return .doNothing }
            if softwareHostHasAudio { return .enterSoftwareAudioOnly }
        }
        return (state == .playing || state == .paused) ? .teardownVideo : .doNothing
    }
    nonisolated static func backgroundActionIsOwed(state: PlaybackState) -> Bool { state == .loading || state == .seeking }
    nonisolated static func backgroundPolicyIsOwedOnResume(isBackgrounded: Bool, retainsPausedPipeline: Bool, from: PlaybackState, to: PlaybackState) -> Bool {
        isBackgrounded && retainsPausedPipeline && from == .paused && (to == .playing || to == .seeking || to == .loading)
    }
    nonisolated static func backgroundStep(action: BackgroundAction, state: PlaybackState, supportsGraceWindow: Bool, graceSeconds: Double) -> BackgroundStep {
        (action == .teardownVideo && state == .paused && supportsGraceWindow && graceSeconds > 0) ? .deferTeardown(afterSeconds: graceSeconds) : .perform(action)
    }
    nonisolated static func shouldDeferHostSeek(nativeSessionActive: Bool, isLive: Bool, nativeHostReady: Bool) -> Bool { nativeSessionActive && !isLive && !nativeHostReady }
    nonisolated static func loadingStashResolution(oldState: PlaybackState, newState: PlaybackState) -> LoadingStashResolution {
        guard oldState == .loading else { return .hold }
        switch newState {
        case .playing, .paused: return .replay
        case .idle, .ended, .error: return .discard
        case .loading, .seeking: return .hold
        }
    }

    private func resolveLoadingStashedSeek(from oldState: PlaybackState) {
        guard let pending = pendingPreReadySeek else { return }
        switch Self.loadingStashResolution(oldState: oldState, newState: state) {
        case .hold: return
        case .discard:
            pendingPreReadySeek = nil; endDeferredSeek(.rejected(.noActiveSession))
        case .replay:
            pendingPreReadySeek = nil
            EngineLog.emitLazy("[AetherEngine] replaying seek stashed during load to \(String(format: "%.2f", pending.seconds))s (#178)", category: .engine)
            Task { @MainActor [weak self] in
                await self?.seek(to: pending.seconds, origin: pending.origin, exact: pending.exact, departure: pending.departure)
            }
        }
    }

    /// 1 Hz diagnostics sampler split out so telemetry ticks do not invalidate unrelated views (#29).
    public let diagnostics = EngineDiagnostics()
    /// Forwarder for `diagnostics.liveTelemetry`.
    public var liveTelemetry: LiveTelemetry? { diagnostics.liveTelemetry }

    /// Human-readable active video decoder label for stats UI; nil while idle.
    @Published public internal(set) var activeVideoDecoder: String?
    /// Human-readable active audio pipeline label; nil when no audio or no session.
    @Published public internal(set) var activeAudioDecoder: String?

    /// Decoded cues for the primary subtitle source.
    @Published public internal(set) var subtitleCues: [SubtitleCue] = [] {
        didSet { scheduleBitmapTextRecognition() }
    }
    var pgsStaleArrivalGates: [SubtitleChannel: PGSStaleArrivalGate] = [:], subtitleLandingAwaitingGround: [SubtitleChannel: Double] = [:]
    var subtitleDrainTargets: [SubtitleChannel: Int32] = [:], sidecarBitmapSources: [SubtitleChannel: SidecarBitmapSource] = [:]
    var subtitleDrainDecoders: [SubtitleChannel: EmbeddedSubtitleDecoder] = [:], subtitleDrainCursors: [SubtitleChannel: SubtitleDrainCursor] = [:]
    var subtitleResolutionLastFrontier: [SubtitleChannel: SubtitleResolutionStatement.Frontier] = [:], subtitleResolutionCoverageStated: Set<SubtitleChannel> = []
    var subtitleDeliveryLastOutcome: [SubtitleChannel: SubtitleDeliveryStatement.Outcome] = [:], sidecarBitmapSourceEpochs: [SubtitleChannel: UInt64] = [:]
    var subtitleDrainerTask: Task<Void, Never>? = nil, subtitleDrainTickInFlight: Task<Void, Never>? = nil
    var subtitleForwardPrefetchTask: Task<Void, Never>? = nil, bitmapTextRecognitionTask: Task<Void, Never>? = nil
    var subtitleDrainTickRequested = false, subtitleDrainTickSerial: UInt64 = 0, bitmapTextFirstReadLogged = false
    var nextRetainedSubtitleCueID = 0, bitmapTextRecognitionGeneration: UInt64 = 0
    var softwareSubtitlePacketStore: SubtitlePacketStore? = nil, subtitleForwardPrefetchDemuxer: Demuxer? = nil
    var subtitleDrainLastTickUptime: Double? = nil, subtitleOCRLastTickUptime: Double? = nil, subtitleForwardPrefetchActiveLead: Double? = nil
    var subtitleForwardPrefetchReanchor: SubtitleForwardPrefetcher.SideReaderReanchor? = nil
    var subtitleForwardPrefetchActiveRole: SubtitleForwardPrefetchRole? = nil
    var subtitlePrefetchLandingRequestedAt: (seconds: Double, seekGeneration: UInt64)? = nil
    var subtitleDepartureClosedSeekGeneration: UInt64? = nil, lastSubtitleDrainStopReason: SubtitleDrainStopReason? = nil
    nonisolated let sideReaderLinkGate = SideReaderLinkGate()
    #if DEBUG
    var softwareHostLoadedForTesting: (@MainActor (SoftwarePlaybackHost) -> Void)? = nil
    var rendererAudioActivationForTesting: (@MainActor () -> Void)? = nil, nativeAudioActivationForTesting: (@MainActor () -> Void)? = nil
    var subtitleDrainDecoderFactoryForTesting: ((Int32) -> EmbeddedSubtitleDecoder?)? = nil, hiddenRenditionIgnoresPlaybackForTesting = false
    var bitmapTextRecognizerForTesting: (@Sendable (CGImage, String?) -> SubtitleRecognizedText)? = nil
    #endif

    nonisolated static let subtitleDrainLeadSeconds: Double = 60, subtitleForwardPrefetchLeadMarginSeconds: Double = 15
    nonisolated static let subtitleDrainHarvestGapReleaseLeadSeconds: Double = 2, subtitleDrainBackscanSeconds: Double = 15
    nonisolated static let subtitleLandingWindow = SubtitleForwardPrefetcher.LandingWindow(behindSeconds: subtitleDrainBackscanSeconds, aheadSeconds: 2)
    nonisolated static let subtitleReadAheadWindow = SubtitleForwardPrefetcher.LandingWindow(behindSeconds: subtitleDrainBackscanSeconds, aheadSeconds: nil)
    nonisolated static let subtitleDrainJumpThresholdSeconds: Double = 2.5, subtitleDrainTickNanoseconds: UInt64 = 500_000_000
    nonisolated static let subtitleDrainMaxPacketsPerTick: Int = 256, subtitleDrainUrgentLeadSeconds: Double = 12
    nonisolated static let subtitleDrainMaxCatchUpPacketsPerTick: Int = 16_384, subtitleDrainCatchUpHorizonSeconds: Double = 10
    nonisolated static let subtitleOCRLeadSeconds: Double = 240, subtitleOCRPrefetchLeadSeconds: Double = 270
    nonisolated static let subtitleOCRPrefillReportSeconds: Double = 60, subtitleOCRMaxPacketsPerTick: Int = 48
    nonisolated static let subtitleForwardPrefetchParkPollNanoseconds: UInt64 = 500_000_000
    nonisolated static let subtitleLandingWindowParkPollNanoseconds: UInt64 = 100_000_000
    nonisolated static let subtitleForwardPrefetchMaxConsecutiveFailures: Int = 3, subtitleForwardPrefetchMaxRestarts: Int = 8
    nonisolated static let subtitleForwardPrefetchRestartBackoffNanoseconds: UInt64 = 1_000_000_000

    @Published public internal(set) var isLoadingSubtitles: Bool = false
    /// True while the primary sidecar download ended early and is retrying or incomplete.
    @Published public internal(set) var isSubtitleTrackIncomplete: Bool = false
    @Published public internal(set) var isSubtitleActive: Bool = false
    /// Active primary embedded subtitle stream index (`TrackInfo.id`), or nil when off / sidecar active.
    @Published public internal(set) var activeSubtitleTrackIndex: Int?
    /// ASS script header for the primary sidecar when `preserveASSMarkup` is enabled (#48).
    @Published public internal(set) var sidecarASSHeader: String? = nil
    /// ASS script header for the secondary sidecar when `preserveASSMarkup` is enabled.
    @Published public internal(set) var secondarySidecarASSHeader: String? = nil
    /// Decoded cues for the secondary subtitle track (#47).
    @Published public internal(set) var secondarySubtitleCues: [SubtitleCue] = [] {
        didSet { scheduleBitmapTextRecognition() }
    }
    @Published public internal(set) var isLoadingSecondarySubtitles: Bool = false
    /// `isSubtitleTrackIncomplete` for the secondary sidecar.
    @Published public internal(set) var isSecondarySubtitleTrackIncomplete: Bool = false
    @Published public internal(set) var isSecondarySubtitleActive: Bool = false
    /// Selected secondary `TrackInfo.id` (embedded or registered external); nil when off or one-shot URL.
    @Published public private(set) var activeSecondarySubtitleTrackIndex: Int?
    private var publishingSecondarySubtitleIdentity = false

    func setSecondarySubtitleIdentity(embedded: Int32 = -1, external: Int? = nil) {
        activeSecondaryEmbeddedSubtitleStreamIndex = external == nil ? embedded : -1
        activeSecondaryExternalSubtitleTrackID = external
        guard !publishingSecondarySubtitleIdentity else { return }
        publishingSecondarySubtitleIdentity = true
        defer { publishingSecondarySubtitleIdentity = false }
        while true {
            let selected = secondarySubtitleSelectionIdentity
            guard activeSecondarySubtitleTrackIndex != selected else { return }
            activeSecondarySubtitleTrackIndex = selected
        }
    }

    var secondarySubtitleSelectionIdentity: Int? {
        activeSecondaryExternalSubtitleTrackID
            ?? (activeSecondaryEmbeddedSubtitleStreamIndex >= 0 ? Int(activeSecondaryEmbeddedSubtitleStreamIndex) : nil)
    }

    /// True once `NativeSubtitleCueStore` holds at least one cue for native mov_text/WebVTT renditions (#55).
    @Published public internal(set) var nativeSubtitleRenditionAvailable: Bool = false
    /// True when the served loopback playlist is the master playlist (false on media playlist / fallback).
    @Published public internal(set) var nativeSubtitleRenditionsServed: Bool = false
    /// Ordered native subtitle tracks for the session when `prepareNativeSubtitles` is enabled (#55).
    @Published public internal(set) var nativeSubtitleTracks: [NativeSubtitleTrack] = []
    /// Native subtitle selection state for synchronizing with AVKit's subtitle menu (AE#1141).
    @Published public internal(set) var nativeSubtitleSelectionState: NativeSubtitleSelectionState = .idle
    /// Ordinal of the master's DEFAULT=YES native subtitle rendition (Sodalite#32).
    @Published public internal(set) var nativeSubtitleDefaultOrdinal: Int = 0
    /// True for a live session (`LoadOptions.isLive`).
    @Published public internal(set) var isLive: Bool = false
    /// True while a VOD session is served sequentially (declared or promoted after range refusal; AE#693).
    @Published public internal(set) var isSequentialOrigin: Bool = false
    /// Active live recording status (AE#560).
    @Published public internal(set) var recordingState: RecordingState = .idle

    var activeRecording: LiveRecordingWriter? = nil, recordingFinish: Task<Void, Never>? = nil, recordingProgressTimer: Timer? = nil
    weak var activeRecordingHost: AnyObject?
    var recordingGeneration: UInt64 = 0, recordingStopSerial: UInt64 = 0

    /// Forwarders for live-edge fields on `clock`.
    public var liveEdgeTime: Double { clock.liveEdgeTime }
    public var seekableLiveRange: ClosedRange<Double>? { clock.seekableLiveRange }
    public var isAtLiveEdge: Bool { clock.isAtLiveEdge }
    public var behindLiveSeconds: Double { clock.behindLiveSeconds }

    /// Fires when a live session exhausts bounded recovery and requires the host to retune via `load`.
    public let liveSourceReset = PassthroughSubject<Void, Never>()
    /// Fires when bounded live replay recovery is exhausted under `hostRetriesExhaustedLiveReplay`.
    public let liveSourceReplayExhausted = PassthroughSubject<Void, Never>()
    /// Fires on seeks before `LoadOptions.timelineOrigin`, requesting the host to reopen at the target.
    public let timelineGapSeek = PassthroughSubject<Double, Never>()

    /// Resume a parked live source without replacing the consumer item or DVR cache.
    @discardableResult
    public func retryLiveSourceRecovery() -> Bool {
        guard isLive, nativeVideoSession?.retryLiveSourceRecovery() == true else { return false }
        liveOutageSourceGivenUp = false
        if nativeHost?.didReachEnd == true { handleLiveOutageWindowExhausted() }
        return true
    }

    /// Fires when a live resume clamps a playhead that slid behind the DVR window (AE#444 / Sodalite#104).
    public let liveResumeClamped = PassthroughSubject<LiveResumeClamp, Never>()
    /// Fires when the system turns captions on automatically (e.g. iOS Automatic Subtitles).
    public let systemCaptionRequest = PassthroughSubject<SystemCaptionRequest, Never>()
    /// Fires when a refused native session rebuilds onto the software path (AE#561 / AE#629).
    public let softwarePathEscalations = PassthroughSubject<SoftwarePathEscalationEvent, Never>()

    // MARK: - Scrub thumbnails

    var scrubThumbnailExtractors: [(segmentIndex: Int, extractor: FrameExtractor)] = []
    nonisolated let scrubToneMapper = HDRToneMapper()

    // MARK: - Output

    /// Fill mode of the active `AVPlayerLayer` or software `displayLayer` in the bound `AetherPlayerView`.
    public var videoGravity: AVLayerVideoGravity {
        get { _videoGravity }
        set { _videoGravity = newValue; applyEffectiveVideoGravity() }
    }
    var _videoGravity: AVLayerVideoGravity = .resizeAspect

    /// Normalized picture area to zoom into on the bound view (Sodalite#118), or nil for plain `videoGravity`.
    public private(set) var fillPictureArea: CGRect?
    /// How `fillPictureArea` meets the view: `.cover` or `.fit` (Sodalite#271).
    public private(set) var fillPictureScaling: PictureScaling = .cover

    /// Set the normalized zoom area and scaling mode (`.cover` when `area` is nil).
    public func setFillPictureArea(_ area: CGRect?, scaling: PictureScaling = .cover, animated: Bool = false) {
        let scaling = area == nil ? .cover : scaling
        guard area != fillPictureArea || scaling != fillPictureScaling else { return }
        fillPictureArea = area
        fillPictureScaling = scaling
        applyEffectiveVideoGravity()
        refreshFillTransform(animated: animated)
    }

    var effectiveVideoGravity: AVLayerVideoGravity { fillPictureArea == nil ? _videoGravity : .resizeAspect }

    private func applyEffectiveVideoGravity() {
        let gravity = effectiveVideoGravity
        nativeHost?.playerLayer.videoGravity = gravity
        softwareHost?.displayLayer.videoGravity = gravity
        #if DualLayerDolbyVision
        dualLayerOutputRoute?.setVideoGravity(gravity)
        #endif
        if softwareHost != nil { boundView?.refreshHostedLayerFrame() }
    }

    func refreshFillTransform(animated: Bool = false) {
        boundView?.setFill(
            area: fillPictureArea, scaling: fillPictureScaling,
            softwarePresentationSize: softwareDisplaySize, animated: animated)
    }

    // MARK: - Capabilities

    nonisolated(unsafe) static var forceSoftwarePathForTesting = false
    /// TEST-ONLY. Force every source through `SoftwarePlaybackHost` (`aetherctl live --sw`).
    public nonisolated static func setForceSoftwarePathForTesting(_ on: Bool) { forceSoftwarePathForTesting = on }
    nonisolated(unsafe) static var forceAudioPipelineFailureForTesting = false
    /// TEST-ONLY. Force every audio pipeline to fail (`aetherctl play --drop-audio`).
    public nonisolated static func setForceAudioPipelineFailureForTesting(_ on: Bool) { forceAudioPipelineFailureForTesting = on }
    /// Process-wide tvOS HDR master refusal latch (AE#459); cleared on real foreground return (#588) or HDR playback reading (#887).
    nonisolated(unsafe) static var panelRefusedHDRMaster = false
    /// Clears `panelRefusedHDRMaster` on foreground return (AE#588; measured re-ask cost: 223 ms immediate / 3.2 s withheld i-frame).
    nonisolated static func clearPanelRefusalOnForegroundReturn() {
        guard panelRefusedHDRMaster else { return }
        panelRefusedHDRMaster = false
        EngineLog.emitLazy("[DisplayCriteria] return from the background clears the panel's HDR-master refusal (#588); the next HDR load asks the display again", category: .engine)
    }
    /// Withdraws `panelRefusedHDRMaster` when playback headroom proves HDR presentation (AE#887).
    nonisolated static func withdrawPanelRefusalOnHDRReading() {
        guard panelRefusedHDRMaster else { return }
        panelRefusedHDRMaster = false
        EngineLog.emitLazy("[DisplayCriteria] the panel reports HDR during playback, so the earlier HDR-master refusal was not the panel's; withdrawn, the next HDR load offers the master again (#887)", category: .engine)
    }
    nonisolated(unsafe) static var forceMasterPlaylistForTesting = false
    /// TEST-ONLY. Force master-playlist serving (`aetherctl live --force-master`).
    public nonisolated static func setForceMasterPlaylistForTesting(_ on: Bool) { forceMasterPlaylistForTesting = on }
    /// TEST-ONLY. Trigger stage-2 recovery item swap on demand (`aetherctl live --force-recovery-reload-at`).
    public func forceStalledConsumerReloadForTesting() { reloadStalledConsumerItem(position: currentTime, allowPausedConsumer: true) }
    nonisolated(unsafe) static var sourceThrottleKbpsForTesting = 0
    /// TEST-ONLY. Throttle source I/O in kbit/s (`aetherctl --throttle-kbps`; 0 = unlimited).
    public nonisolated static func setSourceThrottleKbpsForTesting(_ kbps: Int) { sourceThrottleKbpsForTesting = max(0, kbps) }

    /// Current display HDR/DV capabilities from `AVPlayer.eligibleForHDRPlayback` and `availableHDRModes` (AE#459, AE#493).
    public static var displayCapabilities: DisplayCapabilities {
        #if os(tvOS) || os(iOS)
        let hdrEligible = AVPlayer.eligibleForHDRPlayback
        let modes = AVPlayer.availableHDRModes
        return DisplayCapabilities.observedPerModeTable(
            hdrEligible: hdrEligible,
            hdr10: modes.contains(.hdr10),
            hlg: modes.contains(.hlg),
            dolbyVision: modes.contains(.dolbyVision)
        )
        #elseif os(macOS)
        return DisplayCapabilities.onDemandEDRDisplay(hdrEligible: AVPlayer.eligibleForHDRPlayback)
        #else
        return DisplayCapabilities(
            supportsHDR: AVPlayer.eligibleForHDRPlayback,
            supportsDolbyVision: false, supportsHDR10: false, supportsHLG: false
        )
        #endif
    }

    nonisolated static let perModeDisplayCapabilitiesObservable: Bool = {
        #if os(tvOS) || os(iOS)
        return true
        #else
        return false
        #endif
    }()

    // MARK: - View binding

    /// Weak stack of bound surfaces so an outgoing SwiftUI view's rebind/dismantle falls back to the incoming view (AE#536).
    private var boundSurfaces: [BoundSurface] = []
    private struct BoundSurface { weak var view: AetherPlayerView? }

    var boundView: AetherPlayerView? { boundSurfaces.last { $0.view != nil }?.view }

    /// Bind a render surface; attaches the active layer immediately and re-attaches on session swaps.
    public func bind(view: AetherPlayerView) {
        if let previousEngine = view.bindingEngine, previousEngine !== self {
            previousEngine.surfaceWasTakenOver(view)
        }
        view.bindingEngine = self
        if let existing = boundView, existing !== view { existing.detach() }
        boundSurfaces.removeAll { $0.view == nil || $0.view === view }
        boundSurfaces.append(BoundSurface(view: view))
        presentCurrentLayer()
    }

    /// Bind the still-hold surface for AVKit hosts across audio-track swap seams.
    public func bindStillView(_ view: AetherStillView) {
        if let previous = boundStillView, previous !== view, heldPictureView === previous {
            releaseHeldPicture(reason: "still view replaced")
        }
        boundStillView = view
    }

    /// Unbind a still-hold surface; idempotent.
    public func unbindStillView(_ view: AetherStillView) {
        guard boundStillView === view else { return }
        if heldPictureView === view { releaseHeldPicture(reason: "still view unbound") }
        boundStillView = nil
    }

    /// Unbind a render surface; idempotent and falls back to the most recent surviving bound surface.
    public func unbind(view: AetherPlayerView) {
        guard boundSurfaces.contains(where: { $0.view === view }) else { return }
        let wasPresenting = boundView === view
        boundSurfaces.removeAll { $0.view == nil || $0.view === view }
        if view.bindingEngine === self { view.bindingEngine = nil }
        guard wasPresenting else { return }
        view.detach()
        presentCurrentLayer()
    }

    private func surfaceWasTakenOver(_ view: AetherPlayerView) {
        let wasPresenting = boundView === view
        boundSurfaces.removeAll { $0.view == nil || $0.view === view }
        guard wasPresenting else { return }
        view.detach()
        presentCurrentLayer()
    }

    func updatePictureFit() {
        boundView?.setPictureFit(pictureInPictureActive && softwareHost != nil ? softwareDisplaySize : nil)
        #if os(macOS)
        boundView?.setPictureArea(pictureInPictureActive && softwareHost != nil ? pictureInPictureArea : nil)
        #endif
    }

    #if os(macOS)
    func updatePictureInPictureAspect() {
        guard pictureInPictureActive, softwareHost != nil,
              let size = softwareDisplaySize, size.width > 0, size.height > 0 else { return }
        pictureInPictureAreaTracker?.updateAspect(size.width / size.height)
    }

    func updatePictureInPictureTracking() {
        if pictureInPictureActive && softwareHost != nil {
            if pictureInPictureAreaTracker == nil {
                pictureInPictureAreaTracker = PictureInPictureAreaTracker { [weak self] in self?.pictureInPictureArea = $0 }
            }
            let aspect = softwareDisplaySize.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil }
            pictureInPictureAreaTracker?.start(
                known: softwarePiPSource?.windowsBeforeController ?? .weakObjects(),
                host: boundView?.window, aspect: aspect)
        } else {
            pictureInPictureAreaTracker?.stop()
        }
    }
    #endif

    func presentCurrentLayer() {
        guard let view = boundView else { return }
        defer { updatePictureFit(); refreshFillTransform() }
        if let host = nativeHost {
            view.attach(host.playerLayer)
            view.attachOverlay(dualLayerOutputLayer)
        } else if let host = softwareHost {
            view.attachOverlay(nil)
            view.attach(host.displayLayer)
        }
    }

    // MARK: - Display + native state

    let displayCriteria = DisplayCriteriaController()
    /// `prepareDisplay(for:)`: the write still being made, and whether the next load inherits one.
    var displayPreparation: Task<Void, Never>?
    var displayPreparedAhead = false, displayPreparationID: UInt64 = 0
    var preparedSwitchWatch: Task<Void, Never>?
    /// The remote HLS route learns its format from AVPlayer, long after the load took this switch over.
    var remoteHLSInheritsPreparedDisplay = false

    var nativeVideoSession: HLSVideoEngine? {
        didSet {
            oldValue?.setResidentRangesObserver(nil)
            residentPlaylistRanges = []
            residentRanges = []
            guard let session = nativeVideoSession else { return }
            session.setResidentRangesObserver { [weak self, weak session] ranges in
                Task { @MainActor in
                    guard let self, let session, self.nativeVideoSession === session else { return }
                    self.residentPlaylistRanges = ranges
                    self.republishResidentRanges()
                }
            }
            // Asynchronous snapshot request avoids taking restart/cache locks on MainActor right after start() (AE#422).
            session.noteResidentSetChanged()
        }
    }

    func republishResidentRanges() {
        residentRanges = residentPlaylistRanges.compactMap { range -> ClosedRange<Double>? in
            let lower = displaySeconds(forPlaylistSeconds: range.lowerBound)
            let upper = displaySeconds(forPlaylistSeconds: range.upperBound)
            return lower <= upper ? lower...upper : nil
        }
    }

    func displaySeconds(forPlaylistSeconds seconds: Double) -> Double {
        if isLive && videoRoute == .loopback { return seconds + liveSessionShiftSeconds }
        let shift = presentationAxis.shiftSeconds(atItemSeconds: seconds) ?? playlistShiftSeconds
        return PresentationAxis.display(sourcePTS: seconds + shift, origin: displayOrigin(forShift: shift))
    }

    var liveOutageResumeWatcher: Task<Void, Never>? = nil, liveOutageSourceGivenUp = false
    let extractorYieldState = ExtractorYieldState(), renderedPositionMirror = AtomicDouble(0)
    let consumerContiguousBufferMirror = AtomicOptionalDouble(nil), playIntentMirror = AtomicBool(true)
    let readAheadLimitMirror = AtomicOptionalDouble(nil)

    /// While set, a VOD session on the native loopback route reads no further once this many seconds of media are
    /// ready past the playhead, and leaves the link to others. It reads on as soon as playback has used some, so it
    /// never drains below that. Can change at any time, holds across loads, and nil reads as far ahead as
    /// `LoadOptions.forwardBufferSegments` allows. Live sessions and the other routes ignore it.
    public var readAheadLimitSeconds: Double? {
        get { readAheadLimitMirror.get() }
        set {
            let limit = newValue.flatMap { $0.isFinite ? max(0, $0) : nil }
            guard limit != readAheadLimitMirror.get() else { return }
            readAheadLimitMirror.set(limit)
            nativeVideoSession?.notifyReadAheadLimitChanged()
        }
    }
    let hasRenderedFirstFrameMirror = AtomicBool(false)

    func setPlayIntentMirror(_ playing: Bool) {
        let changed = playIntentMirror.get() != playing
        playIntentMirror.set(playing)
        if changed { nativeVideoSession?.notifyPlayIntentChanged() }
    }

    static let nativeSeekReconcileBudgetSeconds: Double = 8.0, nativeSeekMaxDeadlineExtensions = 4
    static let nativeSeekExtensionBudgetSeconds: Double = 4.0, nativeSeekProgressIslandFloorSeconds: Double = 1.0

    var nativeHost: NativeAVPlayerHost? = nil, nativeSeekableEndReading: (() -> Double)? = nil
    var nativeItemSeekableEnd: Double { nativeSeekableEndReading?() ?? nativeHost?.seekableEnd ?? 0 }
    var nativeCancellables: Set<AnyCancellable> = [], softwareCancellables: Set<AnyCancellable> = []
    var nowPlayingCancellables = Set<AnyCancellable>(), audioCancellables = Set<AnyCancellable>(), audioNativeCancellables = Set<AnyCancellable>()
    var softwareHost: SoftwarePlaybackHost? = nil, nowPlayingController: SoftwareNowPlayingController? = nil
    var nowPlayingRoute: (kind: NowPlayingRouteKind, plan: NowPlayingPublisherPlan)? = nil
    var retainedNowPlayingSink: SoftwareNowPlayingSink? = nil, nowPlayingArbiter: NowPlayingArbiter = .shared
    var nowPlayingNextTrackHandler: (@MainActor () -> Void)? = nil, nowPlayingPreviousTrackHandler: (@MainActor () -> Void)? = nil
    var makeNowPlayingSink: @MainActor (NowPlayingPublisherPlan, MPRemoteCommandCenter?) -> SoftwareNowPlayingSink = { plan, sessionCenter in
        switch plan {
        case .sessionCommands: return SystemNowPlayingSink(infoCenter: nil, commands: SharedRemoteCommandSurface(center: sessionCenter))
        case .sharedCenter(let commands): return SystemNowPlayingSink(commands: commands ? SharedRemoteCommandSurface() : nil)
        case .none: return SystemNowPlayingSink(infoCenter: nil, commands: nil)
        }
    }

    var audioHost: AudioPlaybackHost? = nil, audioAVPlayerHost: AudioAVPlayerHost? = nil, audioAVPlayerActive = false
    var lastNormalizationGainReport: NormalizationGainReport? = nil
    var memoryProbeTask: Task<Void, Never>? = nil, liveReloadWatchdogTask: Task<Void, Never>? = nil
    var placementVerificationTask: Task<Void, Never>? = nil, landingAxisTask: Task<Void, Never>? = nil
    var liveTelemetrySampler: LiveTelemetrySampler? = nil, liveWindow: LiveWindow? = nil
    var liveBehindWhenLastAdvancing: Double = 0, liveThinRunwayNoted = false
    var lastPublishedLivePlayhead: Double? = nil, lastLiveCadenceSamplePlayhead: Double? = nil
    var lastLiveCushionLogAt: Date? = nil, liveRunwayHealthyGeneration: Int? = nil
    var loadedURL: URL? = nil, ledgerDiscTitleID: Int? = nil
    private(set) var isCustomSource = false, customSourceIsSeekable = false
    private(set) var customReader: IOReader? = nil, customFormatHint: String? = nil, customSourceIdentity: String? = nil
    var trackLedgerSource: String? { isCustomSource ? customSourceIdentity : loadedURL?.absoluteString }

    /// Seconds subtracted from source PTS for AVPlayer's raw clock (`source_pts - playlistShiftSeconds`).
    @Published public internal(set) var playlistShiftSeconds: Double = 0
    var liveDisplayShiftSeconds: Double? = nil, latchedPresentationOrigin: Double? = nil
    var nativeClockSeconds: Double = 0, sourcePresentationOrigin: Double = 0, displayAxisIsItemAxis = false
    var liveSessionShiftSeconds: Double { isLive && videoRoute == .loopback ? (liveDisplayShiftSeconds ?? playlistShiftSeconds) : playlistShiftSeconds }
    var liveSessionSeekAxis: PresentationAxisMap { isLive && videoRoute == .loopback ? .anchored(shiftSeconds: liveSessionShiftSeconds) : presentationAxis }
    func displayOrigin(forShift shift: Double) -> Double { displayAxisIsItemAxis ? shift : sourcePresentationOrigin }
    func nativeEndJudgeSeconds(raw: Double) -> Double { (!isLive && raw.isFinite) ? displaySeconds(forPlaylistSeconds: raw) : raw }

    /// Diagnostics only: synchronous read of `HLSVideoEngine.playlistShiftSeconds`.
    public var activeProducerShiftSeconds: Double { nativeVideoSession?.playlistShiftSeconds ?? 0 }
    /// Diagnostics only: `activeProducerShiftSeconds - playlistShiftSeconds` (tracks #49 drift).
    public var frameAhead: Double { activeProducerShiftSeconds - playlistShiftSeconds }
    /// Seek target ahead of the rendered position on the display axis.
    public var clockLeadSeconds: Double {
        if isLive && videoRoute == .loopback {
            return clock.currentTime - (renderedPositionMirror.get() + liveSessionShiftSeconds + liveItemAxisOffsetSeconds)
        }
        return clock.currentTime - clock.sourceTime
    }

    var loadGeneration: UInt64 = 0 {
        didSet { let current = loadGeneration; loadGenerationMirror.withLock { $0 = current }; resumeLoadSettleWaiters() }
    }
    private nonisolated let loadGenerationMirror = OSAllocatedUnfairLock(initialState: UInt64(0))
    var sessionCacheStatusToken: UInt64 = 0, externalSubtitleIntentGeneration: UInt64 = 0
    /// Distinct across engine instances and refreshed whenever teardown invalidates preview work.
    public private(set) var scrubPreviewSourceGeneration = UUID()
    private(set) var startupGeneration: UInt64 = 0
    private var startupContinuesAcrossReroute = false
    var waitingLoadGenerations: Set<UInt64> = []

    func beginStartupProgress() -> UInt64 {
        if startupContinuesAcrossReroute {
            startupContinuesAcrossReroute = false
            return startupGeneration
        }
        startupGeneration &+= 1
        startupProgress = StartupProgress(generation: startupGeneration, checkpoint: .dispatched)
        EngineLog.emitLazy("[AetherEngine] #361 startup 0/\(StartupCheckpoint.total) dispatched (gen \(startupGeneration))", category: .engine)
        return startupGeneration
    }

    func continueStartupAcrossReroute() {
        startupContinuesAcrossReroute = true
        nextLoadKeepsDynamicRange = loadKeepsDynamicRange
    }

    func abandonStartupContinuation() {
        startupContinuesAcrossReroute = false
        nextLoadKeepsDynamicRange = false
    }

    func recordStartupCheckpoint(_ checkpoint: StartupCheckpoint, generation: UInt64? = nil) {
        guard let next = StartupProgress.advanced(
            from: startupProgress, to: checkpoint, generation: generation ?? startupGeneration
        ) else { return }
        startupProgress = next
        EngineLog.emitLazy("[AetherEngine] #361 startup \(next.completed)/\(next.total) \(next.checkpoint) (gen \(next.generation))", category: .engine)
    }

    func checkLoadCurrent(_ gen: UInt64) throws {
        guard loadGeneration == gen else {
            EngineLog.emitLazy("[AetherEngine] load superseded (gen \(gen) -> \(loadGeneration)); unwinding", category: .engine)
            throw CancellationError()
        }
    }

    nonisolated func hop(for generation: UInt64, _ body: @escaping @Sendable @MainActor () async -> Void) {
        Task { @MainActor [weak self] in
            guard let self, self.loadGeneration == generation else { return }
            await body()
        }
    }

    private(set) var presentationAxis = PresentationAxisMap()
    let presentationAxisMirror = AtomicPresentationAxisMap()
    /// Off-main-readable conversion between source-PTS and native item axes (#260).
    public nonisolated var presentationAxisMap: PresentationAxisMap { presentationAxisMirror.get() }
    var nativeVideoFrameTimeObserver: NativeVideoFrameTimeObserver? = nil, videoPacketMetadataObserver: VideoPacketMetadataObserver? = nil
    var softwareVideoFrameTimeObserver: SoftwareVideoFrameTimeObserver? = nil, outputRouteFrameRate: Double? = nil
    var liveWindowTimerTask: Task<Void, Never>? = nil
    #if DualLayerDolbyVision
    var dualLayerOutputRoute: DualLayerOutputRoute? = nil
    #endif
    func setPresentationAxis(_ map: PresentationAxisMap) { presentationAxis = map; presentationAxisMirror.set(map) }

    /// Forwarders for `clock.sourceTime`, `clock.sourceTimeFollowsPicture`, and `clock.bufferedPosition`.
    public var sourceTime: Double { clock.sourceTime }
    public var sourceTimeFollowsPicture: Bool { clock.sourceTimeFollowsPicture }
    public var bufferedPosition: Double { clock.bufferedPosition }

    private(set) var loadedOptions: LoadOptions = .init() { didSet { recomputeVideoRoute(); recomputeAudioDelivery() } }
    func setLoadedTeletextPage(_ page: Int?) { loadedOptions.teletextPage = page }
    func setLoadedAudioDelay(_ seconds: Double) { loadedOptions.audioDelaySeconds = seconds }
    func setLoadedInverseTelecine(_ mode: InverseTelecineMode) { loadedOptions.inverseTelecine = mode }
    func setLoadedDolbyVisionHandling(_ handling: DolbyVisionHandling) { loadedOptions.dolbyVisionHandling = handling }
    func setLoadedAudioShaping(_ shaping: AudioShaping) { loadedOptions.audioShaping = shaping }
    func setLoadedNormalizationGain(_ gainDB: Double?) { loadedOptions.normalizationGainDB = gainDB }
    func setLoadedAutoplay(_ autoplay: Bool) { loadedOptions.autoplay = autoplay }
    func setLoadedHTTPHeaders(_ headers: [String: String]) { loadedOptions.httpHeaders = headers }
    func applySessionOptionCorrection(_ options: LoadOptions) { loadedOptions = options }
    var sessionRequestHeaders = RequestHeaderStore([:]), audioSessionRequestsOwnedByAVFoundation = false
    #if DEBUG
    func setLoadedOptionsForTesting(_ options: LoadOptions) { loadedOptions = options }
    var secondarySidecarDecoderFactoryForTesting: (@Sendable (SidecarBitmapSource) -> EmbeddedSubtitleDecoder?)? = nil
    #endif

    var sidecarTask: Task<Void, Never>? = nil, liveSubtitleFetchTask: Task<Void, Never>? = nil, secondarySidecarTask: Task<Void, Never>? = nil
    var activeEmbeddedSubtitleStreamIndex: Int32 = -1, ccLastSnapshotSeq = 0, liveSubtitleCueID = 0
    var audioTapController: AudioTapController? = nil, closedCaptionTap: ClosedCaptionTap? = nil
    var ccCueSnapshot: [SubtitleCue] = [], liveSubtitleRenditions: [LiveSubtitleRenditionInfo] = []
    private(set) var activeSecondaryEmbeddedSubtitleStreamIndex: Int32 = -1

    /// Source video dimensions from the probe (or AVPlayer item on remote-HLS bypass); 0 when idle or audio-only (#28).
    @Published public private(set) var sourceVideoWidth: Int32 = 0
    @Published public private(set) var sourceVideoHeight: Int32 = 0

    func publishRemoteHLSVideoDescription(_ video: RemoteHLSStreamDescription.Video) {
        if video.width > 0, video.height > 0 { sourceVideoWidth = video.width; sourceVideoHeight = video.height }
        if let codec = video.codecName { sourceVideoCodecName = codec }
        sourceVideoStreamFormat = video.format
    }

    /// Display-width multiplier for non-square source pixels (`PixelAspectPolicy`; 1 before load / square pixels).
    public private(set) var sourceVideoPixelAspectRatio: Double = 1
    /// Matroska font attachments for host ASS renderers (#30); arrives after first frame by default (AE#1129).
    @Published public private(set) var fontAttachments: [FontAttachment] = []
    /// Status of this load's Matroska attachment read (AE#1226).
    @Published public internal(set) var attachmentReadState: AttachmentReadState = .notApplicable

    var attachmentReadPlan: AttachmentReadPlan = .skip
    var deferredAttachmentTask: Task<Void, Never>? = nil, deferredAttachmentDemuxer: Demuxer? = nil
    var deferredAttachmentToken: UUID? = nil, attachmentReadLoadID: UUID? = nil
    var deferredAttachmentReadDelayNanosForTesting: UInt64 = 0, deferredAttachmentCushionWaitNanos: UInt64 = 10_000_000_000
    var lastDeferredAttachmentCushionWaitNanos: UInt64? = nil

    func publishDeferredAttachments(fonts: [FontAttachment], artwork: Data?) {
        if !fonts.isEmpty { fontAttachments = fonts }
        if let artwork, let current = metadata, current.artworkData == nil {
            metadata = MediaMetadata(title: current.title, artist: current.artist, album: current.album, artworkData: artwork)
        }
    }

    var lastDetectedVideoCodec: AVCodecID = AV_CODEC_ID_NONE, lastRequiresDeinterlaceWarmup = false, lastInverseTelecine = false
    var lastInverseTelecineVerdict: TelecineCadenceProbe.Verdict? = nil, lastRequestedDisplayRate: Double? = nil
    var interlaceRouteReceiverAtLoad: Bool? = nil, transcodeRouteReceiverAtLoad: Bool? = nil
    var sessionVideoTranscodeCodec: VideoTranscodeCodec? = nil, airPlayTranscodeWatchdog: Task<Void, Never>? = nil
    var airPlayReceiversRefusingTranscode: [String: AirPlayTranscodeDecision.RefusalBook] = [:], airPlayTranscodeRefusalAwaitsLoad = false
    nonisolated(unsafe) static var forceAirPlayTranscodeRouteForTesting = false

    private(set) var inFlightProbeDemuxer: Demuxer? = nil
    var audioSessionCategoryWaitForTesting: (@MainActor () async -> Void)? = nil
    var probeTaskCompletedForTesting: (@Sendable () -> Void)? = nil, earlySupersededProbeCloseObserverForTesting: (@Sendable () -> Void)? = nil
    var probeCreatedForTesting: (@Sendable (Demuxer) -> Void)? = nil
    var beforeSoftwareHostBuildForTesting: (@MainActor () async -> Void)? = nil, beforeAudioHostBuildForTesting: (@MainActor () async -> Void)? = nil

    private func closeFailedLoadLiveIngest() {
        (customReader as? LiveIngestSourceInfo)?.companionAudioReader?.close()
        (customReader as? HLSLiveIngestReader)?.invalidateTransport()
    }

    struct NativeSubtitleTrackEntry: Sendable {
        let sourceStreamIndex: Int?; var externalID: Int? = nil; let language: String?
        var isForced = false, needsOCR = false; var title: String? = nil; var isHearingImpaired = false
    }
    var nativeSubtitleTrackTable: [NativeSubtitleTrackEntry] = []

    struct ExternalSubtitleFillJob: Sendable {
        struct Target: Sendable { let streamIndex: Int32?; let store: NativeSubtitleCueStore; var externalID: Int? = nil; var language: String? = nil }
        let url: URL; let headers: [String: String]; var httpRequestAuthorization: HTTPRequestAuthorization? = nil
        let targets: [Target]; var preserveASSMarkup = false, sequentialSource = false; var formatHint: String? = nil
        func markPending() { targets.forEach { $0.store.markExternalFillPending() } }
    }
    struct ExternalSubtitleFillOutcome: Sendable { let externalID: Int; let complete: Bool; let styled: SidecarDecodeResult? }

    var ccNativeStore: NativeSubtitleCueStore? = nil, subtitleOCRArmedStore: NativeSubtitleCueStore? = nil
    var nativeSubtitleReapplyOrdinal: Int? = nil, nativeSubtitleMarkerOrdinal: Int? = nil, nativeSubtitleSelectionCarry: Int? = nil
    var primaryAwaitingExternalStoreFillID: Int? = nil, subtitleOCRArmedOrdinal: Int? = nil
    var nativeSubtitleSelectGeneration: UInt64 = 0, externalStoreFillGeneration: UInt64 = 0, injectedRenditionSelectGeneration: UInt64 = 0
    let externalNativeStoreFillQueue = ExternalSubtitleFillQueue()
    var runningExternalStoreFillIDs: Set<Int> = [], completedExternalStoreFillIDs: Set<Int> = []
    var externalStoreFillStyledResults: [Int: SidecarDecodeResult] = [:], injectedSubtitleRenditionNames: [Int: String] = [:]
    var subtitleOCRCursors: [Int: SubtitleDrainCursor] = [:], subtitleOCRPendingStates: [Int: SubtitleOCRPendingState] = [:]
    var subtitleOCRWorkerTask: Task<Void, Never>? = nil, subtitleOCRSidecarFillTask: Task<Void, Never>? = nil
    var subtitleOCRDecoder: EmbeddedSubtitleDecoder? = nil, subtitleOCRBatchInFlight = false
    var atmosConfirmationTask: Task<Void, Never>? = nil, atmosConfirmationDemuxer: Demuxer? = nil
    var atmosLedger = ConfirmedTrackLedger(), dtsxLedger = ConfirmedTrackLedger()
    var remoteHLSSubtitleDiscoveryTask: Task<Void, Never>? = nil, audibleReadbackTask: Task<Void, Never>? = nil
    var audioMenuPickTask: Task<Void, Never>? = nil, nativeLegibleDeselectPinTask: Task<Void, Never>? = nil
    var injectedSubtitleSelectionTask: Task<Void, Never>? = nil, nativeSubtitleReaderDeferralTask: Task<Void, Never>? = nil
    var audioMenuPickObserver: NSObjectProtocol? = nil, nativeLegibleDeselectPinObserver: NSObjectProtocol? = nil
    var nativeLegibleDeselectPinItem: AVPlayerItem? = nil, nativeLegibleDeselectPinGroup: AVMediaSelectionGroup? = nil
    var nativeLegibleDeselectPinBurst = NativeLegibleDeselectPin()
    var remoteHLSSubtitleProxy: RemoteHLSSubtitleProxy.Prepared? = nil
    var remoteHLSPreparationTask: Task<RemoteHLSSubtitleProxy.Prepared?, Never>? = nil
    var remoteHLSCueClock: RemoteHLSCueClockObserver? = nil, timelineGapObserver: TimelineGapObserver? = nil
    var timelineGapSettleSeconds: Double = TimelineGapObserver.settleSeconds, remoteHLSItemOffset: Double = 0
    var injectedRenditionSuppression: InjectedRenditionSuppression? = nil, injectedRenditionSelection: InjectedRenditionSelection? = nil
    var stallRecoveryWindowUntil: Date = .distantPast, stallRecoveryReasserts = 0, stallReengageTask: Task<Void, Never>? = nil
    nonisolated static let stallRecoveryWindowSeconds: TimeInterval = 30, maxStallRecoveryReasserts = 3
    nonisolated static let stallReengageGraceSeconds: TimeInterval = 6.0, maxStallWatchPasses = 10
    nonisolated static let stallHoldCapSeconds: TimeInterval = 30, stallHoldPollSeconds: TimeInterval = 1

    enum StallWatchVerdict: Equatable { case escalate, rewatch, disarm }
    enum StallHoldOutcome: Equatable { case proceed, proceedAfterHold, consumerMoved, stop }

    nonisolated static func stallWatchVerdict(
        fetchesNow: UInt64, baseline: UInt64, isWaitingToPlay: Bool, itemFailed: Bool, passesSoFar: Int, cap: Int
    ) -> StallWatchVerdict {
        guard isWaitingToPlay, !itemFailed else { return .disarm }
        return fetchesNow == baseline ? .escalate : (passesSoFar + 1 < cap ? .rewatch : .disarm)
    }
    nonisolated static func shouldPublishLiveSourceReset(
        isLive: Bool, clockAtReload: Double, clockNow: Double, isWaitingToPlay: Bool, progressEpsilon: Double = 0.5
    ) -> Bool { isLive && clockNow <= clockAtReload + progressEpsilon && isWaitingToPlay }
    nonisolated static func liveProducerIsStarved(isLive: Bool, segmentsAtStall: Int?, segmentsNow: Int?) -> Bool {
        guard isLive, let atStall = segmentsAtStall, let now = segmentsNow else { return false }
        return now <= atStall
    }
    nonisolated static func stallEscalationIsHeld(
        isLive: Bool, waitingServeOpen: Bool, secondsSinceStall: TimeInterval, cap: TimeInterval = stallHoldCapSeconds
    ) -> Bool { !isLive && waitingServeOpen && secondsSinceStall < cap }

    func waitOutStallHold(
        since stallStartedAt: Date, fetchesBaseline: UInt64, rung: String, stillCurrent: () -> Bool
    ) async -> StallHoldOutcome {
        var held = false
        while Self.stallEscalationIsHeld(
            isLive: isLive, waitingServeOpen: nativeVideoSession?.hasWaitingMediaServe ?? false,
            secondsSinceStall: Date().timeIntervalSince(stallStartedAt)
        ) {
            if !held {
                held = true
                EngineLog.emitLazy("[AetherEngine] #65 \(rung) held: AVPlayer is waiting on an open loopback request (up to \(Int(Self.stallHoldCapSeconds))s after the stall)", category: .engine)
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.stallHoldPollSeconds * 1_000_000_000))
            guard !Task.isCancelled, stillCurrent() else { return .stop }
            if (nativeVideoSession?.mediaFetchCountSnapshot ?? 0) != fetchesBaseline {
                EngineLog.emitLazy("[AetherEngine] #65 \(rung) released: the held request was answered", category: .engine)
                return .consumerMoved
            }
        }
        guard held else { return .proceed }
        if Date().timeIntervalSince(stallStartedAt) < Self.stallHoldCapSeconds {
            EngineLog.emitLazy("[AetherEngine] #65 \(rung) released: the held request ended", category: .engine)
            return .consumerMoved
        }
        EngineLog.emitLazy("[AetherEngine] #65 \(rung) hold ended after \(String(format: "%.1f", Date().timeIntervalSince(stallStartedAt)))s; escalating", category: .engine)
        return .proceedAfterHold
    }

    func stage2HoldAllowsReload(
        player: AVPlayer, since startedAt: Date, fetchesBaseline: UInt64, rung: String, stillCurrent: () -> Bool
    ) async -> Bool {
        var baseline = fetchesBaseline
        var passes = 0
        while true {
            switch await waitOutStallHold(since: startedAt, fetchesBaseline: baseline, rung: rung, stillCurrent: stillCurrent) {
            case .proceed:
                return true
            case .proceedAfterHold:
                return currentAVPlayer === player
                    && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    && player.currentItem?.status != .failed
            case .stop:
                return false
            case .consumerMoved:
                baseline = nativeVideoSession?.mediaFetchCountSnapshot ?? 0
                watch: while true {
                    try? await Task.sleep(nanoseconds: UInt64(Self.stallReengageGraceSeconds * 1_000_000_000))
                    guard !Task.isCancelled, stillCurrent(), currentAVPlayer === player else { return false }
                    let fetchesNow = nativeVideoSession?.mediaFetchCountSnapshot ?? 0
                    switch Self.stallWatchVerdict(
                        fetchesNow: fetchesNow, baseline: baseline,
                        isWaitingToPlay: player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                        itemFailed: player.currentItem?.status == .failed,
                        passesSoFar: passes, cap: Self.maxStallWatchPasses
                    ) {
                    case .disarm: return false
                    case .rewatch: passes += 1; baseline = fetchesNow
                    case .escalate: break watch
                    }
                }
            }
        }
    }

    var itemDeathConfirmTask: Task<Void, Never>? = nil, nativeSubtitleReanchorTask: Task<Void, Never>? = nil
    var itemDeathReviveGate = ItemDeathReviveGate(maxAttempts: 3), stallReloadReviveGate = ItemDeathReviveGate(maxAttempts: 2)
    var refusedAddressGate = ItemDeathReviveGate(maxAttempts: 5)
    var softwarePathEscalationBudget = SoftwarePathEscalation.Budget()
    var softwarePathTakeover: SoftwarePathEscalation.Takeover? = nil, softwarePathRebuild: Task<Void, Error>? = nil
    var softwarePathTakeoverArm: UInt64? = nil, undecodableLiveAudioStreamIndices: Set<Int32> = []
    var rerouteVerdictMemory = RerouteVerdictMemory(), ingestRerouteFailures = RerouteVerdictMemory(ttl: 30 * 60)
    var masterFallbackUsed = false, masterRefusedByDisplay = false, masterRefusalCode = 0
    var masterReoffer = MasterReoffer.unused
    var nativeSubtitleReaderCoverageStart: Double? = nil, pendingRecoverySeekClockTarget: Double? = nil
    var damagedStretches: [DamagedStretch] = [], pendingRecoverySeekDeadlineExpired = false, pendingRecoverySeekSubtitlesReanchored = false
    var pendingSeekInitialRenderedPosition: Double = 0, pendingSeekProgressAccum: Double = 0, lastRenderedForPendingSeek: Double = 0
    let recoverySeekTargetMirror = AtomicOptionalDouble()
    nonisolated static let itemDeathConfirmSeconds: TimeInterval = 3.0, pendingSeekLandedEpsilon: Double = 5.0
    nonisolated static let pendingSeekStaleProgressSeconds: Double = 3.0
    nonisolated static let subtitleReanchorJumpSeconds: Double = 60, subtitleReanchorSettleNanos: UInt64 = 2_500_000_000
    nonisolated static let subtitleReanchorBackwardSlack: Double = 5, subtitleReanchorForwardSlack: Double = 90

    func setPendingRecoverySeekTarget(_ target: Double?) {
        pendingRecoverySeekDeadlineExpired = false; pendingRecoverySeekSubtitlesReanchored = false
        pendingRecoverySeekClockTarget = target
        if target == nil { pendingSeekInitialRenderedPosition = 0 }
        recoverySeekTargetMirror.set(target)
    }

    nonisolated static func recoveryAnchorPosition(frozenPosition: Double, pendingSeekTarget: Double?, currentRendered: Double) -> Double {
        pendingSeekTarget ?? max(frozenPosition, currentRendered)
    }
    nonisolated static func recoveryAnchorLogSuffix(anchor: Double, position: Double, pendingSeekTarget: Double?) -> String {
        guard anchor != position else { return "" }
        let capture = String(format: "%.2f", position)
        return pendingSeekTarget != nil ? " (requested seek target; frozen clock \(capture)s)" : " (rendered frame; stale capture \(capture)s)"
    }
    nonisolated static func pendingSeekLanded(rendered: Double, target: Double) -> Bool { abs(rendered - target) < pendingSeekLandedEpsilon }
    nonisolated static func pendingSeekHasRenderedLandingEvidence(
        rendered: Double, target: Double, initialRendered: Double, completionRenderedTimePublished: Bool
    ) -> Bool {
        guard pendingSeekLanded(rendered: rendered, target: target) else { return false }
        if completionRenderedTimePublished { return true }
        guard abs(rendered - initialRendered) > 0.1 else { return false }
        return abs(initialRendered - target) < pendingSeekLandedEpsilon ? abs(rendered - target) <= 0.5 : true
    }
    nonisolated static func shouldReanchorSubtitlesOnLateSeekLanding(alreadyReanchored: Bool) -> Bool { !alreadyReanchored }
    nonisolated static func isPendingSeekStale(progressWhilePending: Double) -> Bool { progressWhilePending >= pendingSeekStaleProgressSeconds }

    /// Re-engages a stalled AVPlayer using the off-main rendered mirror (avoids 13.3 s sync XPC block; AE#422).
    func reengageStalledConsumer(position: Double, trigger: String) {
        guard let host = nativeHost, let player = currentAVPlayer,
              let item = player.currentItem, player.timeControlStatus != .paused else { return }
        let anchor = Self.recoveryAnchorPosition(
            frozenPosition: position, pendingSeekTarget: pendingRecoverySeekClockTarget,
            currentRendered: renderedPositionMirror.get())
        stallRecoveryWindowUntil = Date().addingTimeInterval(Self.stallRecoveryWindowSeconds)
        EngineLog.emitLazy(
            "[AetherEngine] #65 re-engaging stalled AVPlayer (\(trigger)): nudge seek to \(String(format: "%.2f", anchor))s"
            + Self.recoveryAnchorLogSuffix(anchor: anchor, position: position, pendingSeekTarget: pendingRecoverySeekClockTarget),
            category: .engine)
        item.cancelPendingSeeks()
        player.seek(to: CMTime(seconds: anchor, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        host.play()
    }

    /// Single latch site for process-wide tvOS HDR master refusal (AE#459, AE#535, AE#1143).
    @MainActor
    func latchPanelRefusalIfDue(
        code: Int, session: HLSVideoEngine, eligibleAtRefusal: Bool? = nil, switchingAtRefusal: Bool? = nil
    ) {
        if MasterFallbackDecision.isDisplayRejectionCode(code), !Self.panelRefusedHDRMaster {
            let eligibleNow = eligibleAtRefusal ?? AVPlayer.eligibleForHDRPlayback
            let switching = switchingAtRefusal ?? displayCriteria.displayModeSwitchInProgress
            if !session.servedSourceIsHDR {
                EngineLog.emitLazy("[DisplayCriteria] SDR master refused (code=\(code)); this item falls back, an SDR refusal does not latch the HDR route (#535)", category: .engine)
            } else if MasterFallbackDecision.shouldLatchPanelRefusal(
                code: code, servedMasterIsHDR: true, displayEligibleForHDRNow: eligibleNow,
                displaySwitchInProgress: switching,
                panelEngagesHDROnDemand: HLSVideoEngine.builtInPanelEngagesOnDemand,
                hostAssertsPanelHDR: loadedOptions.panelIsInHDRMode
            ) {
                Self.panelRefusedHDRMaster = true
                DisplayCriteriaController.forgetPanelProof("a refused HDR master")
                EngineLog.emitLazy("[DisplayCriteria] panel refused an HDR master (code=\(code)); this process routes HDR sources media-direct until it returns from the background (#588)", category: .engine)
            } else if loadedOptions.panelIsInHDRMode {
                EngineLog.emitLazy("[DisplayCriteria] HDR master refused (code=\(code)) while the host asserts the panel presents HDR; this item falls back, the process does not latch the refusal (#887)", category: .engine)
            } else if HLSVideoEngine.builtInPanelEngagesOnDemand {
                EngineLog.emitLazy("[DisplayCriteria] HDR master refused (code=\(code)) on a panel that engages HDR on demand; this item falls back, later titles still offer the master (#849)", category: .engine)
            } else {
                EngineLog.emitLazy("[DisplayCriteria] HDR master refused (code=\(code)) while the display reads hdrEligible=\(eligibleNow ? "yes" : "no") switching=\(switching ? "yes" : "no") (#535, #667); this item falls back, the process does not latch the refusal; \(displayCriteria.criteriaHoldingDescription)", category: .engine)
            }
        }
    }

    @MainActor
    func fallBackToMediaPlaylist(_ rejection: DisplayRejection, expectedGeneration: UInt64) {
        guard loadGeneration == expectedGeneration else { return }
        if let session = nativeVideoSession, MasterFallbackDecision.reoffersMasterAfterSwitch(
            code: rejection.code, servedMasterIsHDR: session.servingMasterPlaylist && session.servedSourceIsHDR,
            loadInFlight: loadInFlight, switchRunning: displayCriteria.observedSwitchIsRunning(), reoffer: masterReoffer) {
            masterReoffer = .due
            EngineLog.emitLazy("[DisplayCriteria] HDR master refused (code=\(rejection.code)) while the display was still switching; offering it once more when the switch ends", category: .engine)
            return
        }
        guard let host = nativeHost, let session = nativeVideoSession,
              MasterFallbackDecision.shouldFallBackToMediaPlaylist(
                  errorCode: rejection.code, servingMasterPlaylist: session.servingMasterPlaylist,
                  alreadyFellBack: masterFallbackUsed),
              let mediaURL = session.mediaPlaylistURL else {
            publishError(PlaybackErrorInfo(kind: .masterPlaylistRejected, message: rejection.message, underlyingDomain: rejection.domain, underlyingCode: rejection.code))
            return
        }
        masterFallbackUsed = true
        session.notePanelPresentsHDR(false)
        masterRefusedByDisplay = MasterFallbackDecision.isDisplayRejectionCode(rejection.code) && session.servedSourceIsHDR
        masterRefusalCode = masterRefusedByDisplay ? rejection.code : 0
        latchPanelRefusalIfDue(code: rejection.code, session: session)
        session.markServingMediaAfterFallback()
        noteSessionLeftPrimaryMaster(session)
        nativeSubtitleRenditionsServed = false
        let fallbackURL = airPlayActive ? (airPlayPlaybackURL(base: mediaURL) ?? mediaURL) : mediaURL
        let position = host.mountedStartPosition ?? 0
        EngineLog.emitLazy(
            "[AetherEngine] AVPlayer rejected the master (code=\(rejection.code)); falling back to media playlist (no CC/subtitle renditions) at "
            + (isLive ? "the live edge" : "\(String(format: "%.2f", position))s"),
            category: .session)
        host.swapItem(url: fallbackURL, startPosition: isLive ? nil : position,
                      skipInitialSeek: LiveReloadPolicy.skipInitialSeek(isLive: isLive, isRejoin: true))
        if host.transportIntentIsPlaying { host.play() }
        escalateH264HDRMediaPlaylistIfDue(code: rejection.code, expectedGeneration: expectedGeneration)
    }

    static let startupGateInitialSeconds: Double = 3.0, startupGateReloadSeconds: Double = 3.0
    static let startupGateMediaSeconds: Double = 2.5, airPlayGateInitialSeconds: Double = 6.0

    nonisolated static func loadPerformsAutostart(_ options: LoadOptions) -> Bool { options.autoplay }
    nonisolated static func heldPlayIsOwedAtLoadExit(autostarted: Bool, state: PlaybackState) -> Bool { !autostarted && (state == .paused || state == .loading) }
    nonisolated static func playWaitsForLoad(state: PlaybackState, loadInFlight: Bool, sessionPreservingReload: Bool) -> Bool {
        loadInFlight && !sessionPreservingReload && (state == .loading || state == .paused)
    }
    nonisolated static func readinessSettlesPaused(autostarts: Bool) -> Bool { !autostarts }
    nonisolated static func rebuildOwnsHeldExternalPlaybackEdge(wasAlreadyRebuilding: Bool) -> Bool { !wasAlreadyRebuilding }
    nonisolated static func rebuildResumesPlaying(state: PlaybackState, nativeTransportIntent: Bool?, underReconstruction: Bool?) -> Bool {
        if state == .loading, let parked = underReconstruction { return parked }
        if let nativeTransportIntent { return nativeTransportIntent }
        switch state {
        case .playing, .seeking: return true
        case .idle, .loading, .paused, .ended, .error: return false
        }
    }
    nonisolated static func rebuildPosition(state: PlaybackState, clock: Double, underReconstruction: Double?, pendingSeek: Double? = nil) -> Double {
        if let pendingSeek, pendingSeek.isFinite, pendingSeek >= 0 { return pendingSeek }
        guard let parked = underReconstruction else { return clock }
        switch state {
        case .loading: return parked
        case .playing, .paused: return clock == 0 ? parked : clock
        case .idle, .seeking, .ended, .error: return clock
        }
    }

    /// Cold-DV-master and wireless-AirPlay startup-readiness gate (#35, #227, AE#1143).
    @MainActor
    private func runStartupReadinessGate(session: HLSVideoEngine, position: Double, gen: UInt64) async throws {
        guard let host = nativeHost else { return }
        host.startupReadinessGateActive = true
        defer { host.startupReadinessGateActive = false }

        let initialSettle = airPlayActive ? Self.airPlayGateInitialSeconds : Self.startupGateInitialSeconds
        var attempt = 1
        var dataWaitRounds = 0
        var refusal: (code: Int, eligible: Bool, switching: Bool)? = nil
        func noteRefusal() {
            if let code = host.startupDisplayRejectionCode {
                refusal = (code, AVPlayer.eligibleForHDRPlayback, displayCriteria.displayModeSwitchInProgress)
            }
        }
        while true {
            host.play()
            let timeout = attempt == 1 ? initialSettle : Self.startupGateReloadSeconds
            let outcome = await host.awaitStartupReadiness(timeoutSeconds: timeout)
            try checkLoadCurrent(gen)
            noteRefusal()

            let productionFinished = session.currentProducerFinished && !session.restartInFlight
            if outcome == .awaitingData, productionFinished {
                EngineLog.emitLazy("[AetherEngine] #169 readiness gate: production already finished with no data served; skipping the data-wait (not a slow link)", category: .session)
            }

            switch StartupReadinessGate.nextAction(
                outcome: outcome, attempt: attempt, masterAlreadyFellBack: masterFallbackUsed,
                hasMediaFallbackURL: session.mediaPlaylistURL != nil, dataWaitRounds: dataWaitRounds,
                productionFinished: productionFinished, refusedByDisplay: refusal != nil
            ) {
            case .proceed:
                return
            case .keepAwaitingData:
                dataWaitRounds += 1
                EngineLog.emitLazy("[AetherEngine] #35/#169 readiness gate: master's first segment not served yet (still producing over a slow link); keeping the DV master and waiting (data-wait \(dataWaitRounds)/\(StartupReadinessGate.maxDataWaitRounds)) at \(String(format: "%.2f", position))s", category: .session)
                continue
            case .reloadMaster:
                guard let masterURL = session.masterPlaylistURL else {
                    attempt = StartupReadinessGate.masterAttempts
                    continue
                }
                EngineLog.emitLazy("[AetherEngine] #35 readiness gate: master did not start (\(outcome)) after a panel switch; reloading the master (attempt \(attempt + 1)/\(StartupReadinessGate.masterAttempts), link may still be warming) at \(String(format: "%.2f", position))s", category: .session)
                host.swapItem(url: gateItemURL(masterURL), startPosition: position)
                attempt += 1
            case .fallBackToMedia:
                let masterVerdict = refusal.map { "the display refused the master (code=\($0.code))" } ?? "master never produced tracks"
                if let reducedURL = session.reducedHDRMasterPlaylistURL,
                   refusal == nil || session.masterCarriesSupplementalCodecs {
                    EngineLog.emitLazy("[AetherEngine] #35 readiness gate: \(masterVerdict); trying the HDR-preserving reduced master (subtitles preserved, DV dropped) at \(String(format: "%.2f", position))s", category: .session)
                    host.swapItem(url: gateItemURL(reducedURL), startPosition: position)
                    host.play()
                    let reducedOutcome = await host.awaitStartupReadiness(timeoutSeconds: Self.startupGateReloadSeconds)
                    try checkLoadCurrent(gen)
                    if reducedOutcome == .ready {
                        noteSessionLeftPrimaryMaster(session)
                        EngineLog.emitLazy("[AetherEngine] #35 readiness gate: reduced master started; HDR10 base and subtitles preserved (DV upgrade dropped this session)", category: .session)
                        return
                    }
                }
                guard let mediaURL = session.mediaPlaylistURL else {
                    throw StartupGateFailure(message: startupGateFailureMessage(host))
                }
                masterFallbackUsed = true
                session.notePanelPresentsHDR(false)
                masterRefusedByDisplay = refusal != nil && session.servedSourceIsHDR
                masterRefusalCode = masterRefusedByDisplay ? (refusal?.code ?? 0) : 0
                if let refusal {
                    latchPanelRefusalIfDue(code: refusal.code, session: session,
                                           eligibleAtRefusal: refusal.eligible, switchingAtRefusal: refusal.switching)
                }
                session.markServingMediaAfterFallback()
                noteSessionLeftPrimaryMaster(session)
                nativeSubtitleRenditionsServed = false
                EngineLog.emitLazy("[AetherEngine] #35 readiness gate: \(masterVerdict) after \(attempt) attempt\(attempt == 1 ? "" : "s"); falling back to the media playlist at \(String(format: "%.2f", position))s (\(StartupReadinessGate.mediaFallbackLoss(masterCarriesSupplementalCodecs: session.masterCarriesSupplementalCodecs)))", category: .session)
                host.swapItem(url: gateItemURL(mediaURL), startPosition: position)
                host.play()
                let mediaOutcome = await host.awaitStartupReadiness(timeoutSeconds: Self.startupGateMediaSeconds)
                try checkLoadCurrent(gen)
                if mediaOutcome == .dead {
                    throw StartupGateFailure(message: startupGateFailureMessage(host))
                }
                return
            case .giveUp:
                throw StartupGateFailure(message: startupGateFailureMessage(host))
            }
        }
    }

    @MainActor
    private func startupGateFailureMessage(_ host: NativeAVPlayerHost) -> String {
        host.lastSuppressedStartupFailure ?? "The video could not start (no playable tracks after the display handshake)."
    }

    @MainActor
    @discardableResult
    func handleLiveOutageWindowExhausted() -> Bool {
        guard isLive, let session = nativeVideoSession, session.liveOutageEndlistActive else { return false }
        guard !liveOutageSourceGivenUp else {
            cancelTask(&liveOutageResumeWatcher)
            EngineLog.emitLazy("[AetherEngine] #446 the window ran out and the source read is already given up; holding the last frame, and the session is the host's to retune", category: .engine)
            return true
        }
        if session.liveOutageProductionResumed {
            let heldPosition = currentTime
            EngineLog.emitLazy("[AetherEngine] #446 the window ran out and the source is delivering again; swapping the item so the session is live once more, at \(String(format: "%.2f", heldPosition))s, the place it held", category: .engine)
            session.clearLiveOutageEndlist()
            liveRejoinAuditUntil = Date().addingTimeInterval(20)
            liveRejoinAuditLastEmit = nil
            reloadStalledConsumerItem(position: heldPosition, allowPausedConsumer: true,
                                      liveRejoinOverride: heldPosition > 0 ? heldPosition : nil)
            return true
        }
        guard liveOutageResumeWatcher == nil else { return true }
        EngineLog.emitLazy("[AetherEngine] #446 the window ran out with the source still down; holding the session live and watching for the source to cut again, for as long as the source read lasts (this is not an end)", category: .engine)
        liveOutageResumeWatcher = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.liveOutageResumePollSeconds * 1_000_000_000))
                guard let self, let session = self.nativeVideoSession, session.liveOutageEndlistActive else { return }
                if session.liveOutageProductionResumed {
                    self.liveOutageResumeWatcher = nil
                    self.handleLiveOutageWindowExhausted()
                    return
                }
            }
        }
        return true
    }

    @MainActor
    func noteLiveSourceGivenUp() {
        liveOutageSourceGivenUp = true
        guard liveOutageResumeWatcher != nil else { return }
        cancelTask(&liveOutageResumeWatcher)
        EngineLog.emitLazy("[AetherEngine] #446 the outage wait ends here: the source read was given up, so nothing can observe the source cutting again; the session is the host's to retune", category: .engine)
    }

    nonisolated static let liveOutageResumePollSeconds: Double = 3.0

    func reloadStalledConsumerItem(
        position: Double, allowPausedConsumer: Bool = false, liveRejoinOverride: Double? = nil,
        preserveLivePosition: Double? = nil, replacementURL: URL? = nil
    ) {
        guard let host = nativeHost, let player = currentAVPlayer,
              let oldURL = (player.currentItem?.asset as? AVURLAsset)?.url else { return }
        let url = replacementURL ?? nativeVideoSession?.freshAddress(for: oldURL) ?? oldURL
        guard Self.stalledConsumerRecoveryAllowed(
            consumerIsPaused: player.timeControlStatus == .paused, allowPausedConsumer: allowPausedConsumer
        ) else { return }
        // Until an item reaches its start, the rendered position is that of the one before it.
        let pendingTarget = pendingRecoverySeekClockTarget ?? host.pendingMountPosition
        let anchor = Self.recoveryAnchorPosition(
            frozenPosition: position, pendingSeekTarget: pendingTarget,
            currentRendered: renderedPositionMirror.get())
        stallRecoveryWindowUntil = Date().addingTimeInterval(Self.stallRecoveryWindowSeconds)
        let policyRejoin = LiveReloadPolicy.recoveryRejoinPosition(
            isLive: isLive, playhead: currentTime, behindWhenLastAdvancing: liveBehindWhenLastAdvancing,
            residentRange: liveWindow?.seekableRange, targetDurationSeconds: liveTargetDurationSeconds)
        let rejoinPosition = preserveLivePosition
            ?? (replacementURL == nil ? (policyRejoin ?? liveRejoinOverride) : liveRejoinOverride)
        let liveTarget: String = rejoinPosition.map { pos -> String in
            let provenance = preserveLivePosition != nil
                ? "(video presentation repair at the current playhead)"
                : replacementURL != nil
                ? "(preserving the current position across playlist renewal)"
                : policyRejoin != nil
                ? "(\(String(format: "%.1f", liveBehindWhenLastAdvancing))s behind live when the picture last moved, still resident)"
                : "(carried across the swap: the window it played out under was closed, so its own distance behind live reads zero)"
            return "\(String(format: "%.2f", pos))s, the place it held \(provenance)"
        } ?? "the live edge (rejoin)"
        EngineLog.emitLazy(
            (replacementURL == nil ? "[AetherEngine] #65 reloading the consumer's item at "
                                   : "[AetherEngine] live playlist timing changed; replacing item at ")
            + (isLive ? liveTarget : "\(String(format: "%.2f", anchor))s")
            + Self.recoveryAnchorLogSuffix(anchor: anchor, position: position, pendingSeekTarget: pendingTarget)
            + (replacementURL == nil ? (url == oldURL ? " (same URL, same host)" : " (new address, same source and cache)") : " (new playlist URL, same source and cache)"),
            category: .engine)
        var didArmPlacement = false
        if isLive, let rejoinPosition, let session = nativeVideoSession {
            let outputSeconds = liveSessionSeekAxis.itemSeconds(forSourceSeconds: rejoinPosition)
                ?? (rejoinPosition - liveSessionShiftSeconds)
            if let armed = session.armLiveRejoinStart(atOutputSeconds: outputSeconds) {
                didArmPlacement = true
                EngineLog.emitLazy("[AetherEngine] #454 placing the fresh item at \(String(format: "%.2f", rejoinPosition))s in its own playlist: segment \(armed.segmentIndex) + \(String(format: "%.2f", armed.secondsIntoSegment))s (output \(String(format: "%.2f", outputSeconds))s), so it never joins the edge to be corrected off it", category: .engine)
            } else {
                if preserveLivePosition != nil {
                    EngineLog.emitLazy("[AetherEngine] video presentation repair deferred: current position is not resident; preserving playback", category: .engine)
                    return
                }
                EngineLog.emitLazy("[AetherEngine] #454 the place it held is not in a segment the producer still holds, so the fresh item joins as before and the stashed seek decides", category: .engine)
            }
        }
        host.swapItem(url: url, startPosition: isLive ? nil : anchor,
                      skipInitialSeek: LiveReloadPolicy.skipInitialSeek(isLive: isLive, isRejoin: true))
        if didArmPlacement { liveRejoinPlacementGeneration = host.itemGeneration }
        if host.transportIntentIsPlaying { host.play() }
        if let rejoinPosition {
            pendingPreReadySeek = PendingPreReadySeek(seconds: rejoinPosition, origin: .liveRejoin)
        }
        if let ordinal = nativeSubtitleReapplyOrdinal {
            EngineLog.emitLazy("[AetherEngine] #65 re-applying native subtitle ordinal=\(ordinal) after item reload", category: .engine)
            applyNativeSubtitleSelection(track: ordinal)
        }
    }

    nonisolated static func isSubtitleReanchorJump(from: Double, to: Double) -> Bool { abs(to - from) >= subtitleReanchorJumpSeconds }
    nonisolated static func nativeSubtitleReadersCover(position: Double, coverageStart: Double?, readMax: Double) -> Bool {
        guard let start = coverageStart else { return false }
        return position >= start - subtitleReanchorBackwardSlack && position <= readMax + subtitleReanchorForwardSlack
    }
    nonisolated static func shouldReassertPlayDuringRecovery(
        statusIsPaused: Bool, engineStateIsPlaying: Bool, now: Date, windowUntil: Date, reasserts: Int
    ) -> Bool { statusIsPaused && engineStateIsPlaying && now < windowUntil && reasserts < maxStallRecoveryReasserts }
    nonisolated static func seekRecoveredState(transportIntentIsPlaying: Bool, statusIsPaused: Bool, shouldReassertPausedStatus: Bool) -> PlaybackState {
        (statusIsPaused && !(transportIntentIsPlaying && shouldReassertPausedStatus)) ? .paused : .playing
    }

    private func reconcileNativeSeekTransport(host: NativeAVPlayerHost, isStarved: Bool) {
        let now = Date()
        if isStarved, now >= stallRecoveryWindowUntil {
            stallRecoveryWindowUntil = now.addingTimeInterval(Self.stallRecoveryWindowSeconds)
            stallRecoveryReasserts = 0
        }
        let liveStatus = host.liveTimeControlStatus, statusIsPaused = liveStatus == .paused, intent = host.transportIntentIsPlaying
        let reassert = Self.shouldReassertPlayDuringRecovery(
            statusIsPaused: statusIsPaused, engineStateIsPlaying: intent, now: now,
            windowUntil: stallRecoveryWindowUntil, reasserts: stallRecoveryReasserts)
        let recovered = Self.seekRecoveredState(transportIntentIsPlaying: intent, statusIsPaused: statusIsPaused, shouldReassertPausedStatus: reassert)
        state = recovered
        isBuffering = recovered == .playing && liveStatus == .waitingToPlayAtSpecifiedRate
        if reassert { stallRecoveryReasserts += 1; setPlayIntentMirror(true); host.play() }
    }

    nonisolated static let endOfMediaEpsilonSeconds: Double = 0.5, endOfMediaParkGraceTicks = 3
    nonisolated static let prematureEndShortfallSeconds: Double = 1.0, prematureEndSeekableLeadSeconds: Double = 1.0
    nonisolated static let prematureEndRecoveryMaxAttempts = 3, prematureEndRecoveryMinProgressSeconds: Double = 0.5
    nonisolated static let prematureEndRecoverySeekDeadlineSeconds: Double = 20, prematureEndPeakMaxAgeSeconds: Double = 1.0
    enum PrematureEndRecoveryOutcome: Equatable { case resume, yield, acceptEnd }

    nonisolated static func seekLandingSettlesToTarget(bufferingTowardTarget: Bool) -> Bool { !bufferingTowardTarget }
    nonisolated static func isAtEndOfMedia(currentTime: Double, duration: Double, isLive: Bool) -> Bool { !isLive && duration > 0 && currentTime >= duration - endOfMediaEpsilonSeconds }
    nonisolated static func endOfMediaParkTickQualifies(
        isLive: Bool, duration: Double, playhead: Double, loadedEnd: Double, waitingToPlay: Bool, minimizingStalls: Bool
    ) -> Bool {
        !isLive && duration > 0 && waitingToPlay && minimizingStalls
            && isAtEndOfMedia(currentTime: playhead, duration: duration, isLive: isLive)
            && loadedEnd >= duration - endOfMediaEpsilonSeconds
    }
    nonisolated static func endOfMediaParkFrozenTicks(previous: Int, tickQualifies: Bool, playheadFrozen: Bool) -> Int { (tickQualifies && playheadFrozen) ? previous + 1 : 0 }
    nonisolated static func shouldSynthesizeEndOfMediaFromPark(frozenTicks: Int) -> Bool { frozenTicks >= endOfMediaParkGraceTicks }
    nonisolated static func prematureEndRecoveryQualifies(
        isLive: Bool, duration: Double, playhead: Double, seekableEnd: Double?, attemptsUsed: Int, lastAttemptPlayhead: Double?
    ) -> Bool {
        guard !isLive, duration > 0, playhead.isFinite, attemptsUsed < prematureEndRecoveryMaxAttempts,
              duration - playhead > prematureEndShortfallSeconds, let seekableEnd, seekableEnd.isFinite,
              seekableEnd - playhead >= prematureEndSeekableLeadSeconds else { return false }
        return lastAttemptPlayhead.map { playhead - $0 >= prematureEndRecoveryMinProgressSeconds } ?? true
    }
    nonisolated static func prematureEndRecoveryOutcome(landed: Bool, superseded: Bool) -> PrematureEndRecoveryOutcome { superseded ? .yield : (landed ? .resume : .acceptEnd) }
    nonisolated static func prematureEndPlayhead(read: Double, peak: Double?, peakAgeSeconds: Double?) -> Double {
        guard let peak, let peakAgeSeconds, peak.isFinite, peak > read, peakAgeSeconds <= prematureEndPeakMaxAgeSeconds else { return read }
        return peak
    }
    @MainActor func synthesizeEndOfMediaFromTailPark(playhead: Double, loadedEnd: Double) {
        EngineLog.emitLazy("[AetherEngine] #169 tail park: playhead=\(String(format: "%.3f", playhead))s duration=\(String(format: "%.3f", duration))s loadedEnd=\(String(format: "%.3f", loadedEnd))s; final-segment video exhausted within \(String(format: "%.2f", Self.endOfMediaEpsilonSeconds))s of duration, synthesizing end-of-media", category: .engine)
        nativeHost?.markEndOfMediaReached()
    }
    nonisolated static func seekEndParkState(target: Double, duration: Double, isLive: Bool) -> PlaybackState? { isAtEndOfMedia(currentTime: target, duration: duration, isLive: isLive) ? .paused : nil }
    nonisolated static func shouldRewindBeforePlay(state: PlaybackState, currentTime: Double, duration: Double, isLive: Bool, sourceIsForwardOnly: Bool) -> Bool {
        state != .ended && !sourceIsForwardOnly && isAtEndOfMedia(currentTime: currentTime, duration: duration, isLive: isLive)
    }

    #if DEBUG
    var testHookRestartInFlightOverride: Bool? = nil, testHookNativeStores: [NativeSubtitleCueStore]? = nil
    func testHookInstallNativeStores(_ stores: [NativeSubtitleCueStore]) { testHookNativeStores = stores }
    #endif

    var externalSubtitleRegistry: [Int: ExternalSubtitleTrack] = [:], nextExternalSubtitleOrdinal = 0, hostExplicitSubtitleAction = false
    private(set) var activeSecondaryExternalSubtitleTrackID: Int? = nil
    var pendingSecondaryExternalSubtitleTrackID: Int? = nil
    /// Base for synthetic external-subtitle `TrackInfo` ids (#88).
    public static let externalSubtitleTrackIDBase = 100_000
    var sessionPreservingReloadInFlight = false
    var pendingNativeRenderingRequest: Bool? = nil, nativeSubtitleRenderingRequested = false, nativeRenderingImpliedByAirPlay = false
    var positionUnderReconstruction: Double? = nil, transportIntentUnderReconstruction: Bool? = nil
    private(set) var audioSelectionTask: Task<Void, Never>? = nil
    var heldPictureRelease: AnyCancellable? = nil, heldPictureLastSkip: String? = nil, heldPictureLastRelease: String? = nil
    var heldPictureLastRoute: String? = nil, heldPictureShownAt: ContinuousClock.Instant? = nil
    var heldPictureToken = 0, heldPictureAwaitsSoftwareHost = false, heldPictureNativeReadMissed = false
    weak var heldPictureView: (any HeldStillSurface)?
    weak var boundStillView: AetherStillView?
    weak var outgoingPictureView: AetherStillView?
    var outgoingPictureWatches: Set<AnyCancellable> = [], outgoingPictureTimers: [Task<Void, Never>] = []
    var outgoingPictureToken = 0, outgoingPictureSawNextFrame = false
    var outgoingPictureShownAt: ContinuousClock.Instant? = nil, outgoingPictureLastRoute: String? = nil, outgoingPictureLastRelease: String? = nil
    var outgoingPictureGraceSeconds: Double = AetherEngine.heldPictureTimeoutSeconds, outgoingPictureCapSeconds: Double = AetherEngine.outgoingPictureCapSecondsDefault
    var remoteHLSStandInBudgetSeconds: TimeInterval = RemoteHLSSubtitleProxy.budgetSeconds
    var pendingAudioSelection: Int? = nil, audioSwitchInFlight: Int? = nil
    private var audioSelectionEpoch = UUID(), titleSelectionToken: UInt64 = 0

    private func cancelPendingAudioSelection() {
        audioSelectionEpoch = UUID(); cancelTask(&audioSelectionTask)
        pendingAudioSelection = nil; audioSwitchInFlight = nil
    }

    var audioDelayReanchorInFlight = false, audioShapingReanchorInFlight = false
    var backgroundTeardownSelection: BackgroundTeardownSelection? = nil
    /// True when background teardown released the video item while retaining source/selection; foreground host must rebuild.
    public var needsForegroundVideoRestore: Bool { backgroundTeardownSelection != nil }

    var positionForSessionRebuild: Double {
        let pending = !isLive && nativeHost != nil ? pendingRecoverySeekClockTarget.map { displaySeconds(forPlaylistSeconds: $0) } : nil
        return Self.rebuildPosition(state: state, clock: currentTime, underReconstruction: positionUnderReconstruction, pendingSeek: pending)
    }
    func recordTransportDuringRebuild(playing: Bool) { if sessionPreservingReloadInFlight { transportIntentUnderReconstruction = playing } }
    var sessionRebuildResumesPlaying: Bool {
        let nativeIntent = (nativeHost != nil && !audioAVPlayerActive && audioHost == nil && softwareHost == nil) ? nativeHost?.transportIntentIsPlaying : nil
        return Self.rebuildResumesPlaying(state: state, nativeTransportIntent: nativeIntent, underReconstruction: transportIntentUnderReconstruction)
    }

    var nativeSubtitleReadersTask: Task<Void, Never>? = nil, nativeSubtitleReadersDemuxer: Demuxer? = nil
    var nativeSubtitleReaderParams: (url: URL, stores: [NativeSubtitleCueStore])? = nil, nativeSubtitleReadersRunToEOF = false
    var subtitleCueDiagnosticBudget = SubtitleDeliveryStatement.EventBudget()
    let subtitleCueRetentionSeconds: Double = 300
    nonisolated static let subtitleCueBitmapByteBudget = 64 * 1024 * 1024, subtitleCueBitmapFloorSeconds: Double = 60
    nonisolated static let subtitleBitmapMinimumReachSeconds: Double = 15, subtitleOpenEndedWindowSeconds: Double = 3600
    nonisolated static let nativeSubtitleReadAheadSeconds: Double = 300, embeddedSubtitleFlushWindowSeconds: Double = 0.5
    nonisolated static let embeddedSubtitleFlushCountCap = 128

    /// Largest subtitle offset (seconds) of either sign applied by the host overlay (AE#929, AE#1031).
    public var maximumSubtitleOffsetSeconds: Double {
        get { max(maximumSubtitleDelaySeconds, maximumSubtitleAdvanceSeconds) }
        set {
            guard newValue.isFinite, newValue >= 0 else { return }
            maximumSubtitleAdvanceSeconds = newValue
            maximumSubtitleDelaySeconds = newValue
        }
    }

    /// Largest later subtitle offset (seconds) applied by the host; sets bitmap history floor behind playhead (AE#1031).
    public var maximumSubtitleDelaySeconds: Double = AetherEngine.subtitleCueBitmapFloorSeconds {
        didSet {
            if !maximumSubtitleDelaySeconds.isFinite || maximumSubtitleDelaySeconds < 0 {
                maximumSubtitleDelaySeconds = oldValue
            } else {
                subtitleOffsetReachDeclared = true
            }
        }
    }

    /// Largest earlier subtitle offset (seconds) applied by the host; controls bitmap lead and forward prefetch (AE#1015, AE#1031).
    public var maximumSubtitleAdvanceSeconds: Double = AetherEngine.subtitleCueBitmapFloorSeconds {
        didSet {
            if !maximumSubtitleAdvanceSeconds.isFinite || maximumSubtitleAdvanceSeconds < 0 {
                maximumSubtitleAdvanceSeconds = oldValue
            } else {
                subtitleOffsetReachDeclared = true
                syncSubtitleForwardPrefetchWithAdvanceReach()
            }
        }
    }

    private(set) var subtitleOffsetReachDeclared = false
    var bitmapCueHistoryByteBudget: Int { subtitleOffsetReachDeclared ? 0 : Self.subtitleCueBitmapByteBudget }
    var bitmapSubtitleHistoryReach: Double { max(maximumSubtitleDelaySeconds, softwareSubtitleDelaySeconds) }
    nonisolated static func bitmapCueFloorSeconds(offsetReach: Double) -> Double { max(offsetReach, subtitleBitmapMinimumReachSeconds) }
    nonisolated static func subtitleDrainLead(isBitmap: Bool, offsetReach: Double) -> Double {
        isBitmap ? min(max(offsetReach, subtitleBitmapMinimumReachSeconds), subtitleDrainLeadSeconds) : subtitleDrainLeadSeconds
    }
    func subtitleDrainChannelIsBitmap(_ channel: SubtitleChannel, streamIndex: Int32) -> Bool {
        if sidecarBitmapSources[channel] != nil { return true }
        return subtitleTracks.first(where: { $0.id == Int(streamIndex) }).map { Self.isBitmapSubtitleCodec($0.codec) } ?? false
    }
    func subtitleDrainLead(for channel: SubtitleChannel, streamIndex: Int32) -> Double {
        Self.subtitleDrainLead(isBitmap: subtitleDrainChannelIsBitmap(channel, streamIndex: streamIndex), offsetReach: subtitleAdvanceReach)
    }
    nonisolated static func shouldFlushSubtitleBatch(
        pendingCount: Int, batchSpanSeconds: Double?,
        windowSeconds: Double = AetherEngine.embeddedSubtitleFlushWindowSeconds,
        countCap: Int = AetherEngine.embeddedSubtitleFlushCountCap
    ) -> Bool {
        pendingCount > 0 && (pendingCount >= countCap || (batchSpanSeconds.map { $0 >= windowSeconds } ?? false))
    }

    // MARK: - Init

    private let lifecycleObservers = LifecycleObserverBag()
    func retainLifecycleObserver(_ observer: NSObjectProtocol) { lifecycleObservers.append(observer) }

    private final class LifecycleObserverBag: @unchecked Sendable {
        private let tokens = OSAllocatedUnfairLock(uncheckedState: [Any]())
        func append(_ token: Any) { tokens.withLockUnchecked { $0.append(token) } }
        deinit {
            for token in tokens.withLockUnchecked({ $0 }) {
                NotificationCenter.default.removeObserver(token)
            }
        }
    }

    #if os(iOS) || os(tvOS)
    private var audioSessionDeactivationTask: Task<Void, Never>?
    #endif

    func enqueueAudioSessionTransition(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        SharedOutputCoordinator.shared.enqueueTransition(body)
    }

    #if os(iOS) || os(tvOS)
    #if os(tvOS)
    nonisolated static let audioSessionRouteSharingPolicy: AVAudioSession.RouteSharingPolicy = .longFormAudio
    #else
    nonisolated static let audioSessionRouteSharingPolicy: AVAudioSession.RouteSharingPolicy = .default
    #endif
    #endif

    var sweepAtLoad: () -> Void = { SessionDirectoryLiveness.scheduleSweepAtLoad() }

    public init() throws {
        FFmpegLogBridge.install()
        FFmpegRuntimeCheck.logOnce()
        setupLifecycleObservers()
        SessionDirectoryLiveness.scheduleSweepAtLoad()
    }

    func awaitAudioSessionCategoryConfigured() async {
        if let wait = audioSessionCategoryWaitForTesting {
            await wait()
            return
        }
        #if os(iOS) || os(tvOS)
        await SharedOutputCoordinator.shared.configureAudioSessionCategory {
            Self.configureAudioSessionCategory()
        }
        #endif
    }

    #if os(iOS) || os(tvOS)
    nonisolated private static func configureAudioSessionCategory() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback {
                try session.setCategory(.playback, mode: .moviePlayback, policy: audioSessionRouteSharingPolicy)
            }
            if !session.supportsMultichannelContent {
                try session.setSupportsMultichannelContent(true)
            }
            EngineLog.emitLazy("[AetherEngine] AVAudioSession: category set off-main, not activated (AVKit drives activation) category=\(session.category.rawValue) mode=\(session.mode.rawValue) policy=\(session.routeSharingPolicy.rawValue) maxChannels=\(session.maximumOutputNumberOfChannels) output=\(session.outputNumberOfChannels)", category: .engine)
            return true
        } catch {
            EngineLog.emitLazy("[AetherEngine] AVAudioSession setup error: \(error)", category: .engine)
            return false
        }
    }
    #endif

    // MARK: - Public load

    /// Load media from a URL. Convenience wrapper over `load(source:)`.
    @discardableResult
    public func load(
        url: URL,
        startPosition: Double? = nil,
        options: LoadOptions = .init(),
        audioSourceStreamIndex: Int32? = nil,
        discTitleID: Int? = nil,
        discPlaylist: String? = nil
    ) async throws -> SourceProbe? {
        try await load(
            source: .url(url), startPosition: startPosition, options: options,
            audioSourceStreamIndex: audioSourceStreamIndex, discTitleID: discTitleID, discPlaylist: discPlaylist
        )
    }

    enum HLSVODIngestReroute {
        case notTaken
        case taken(SourceProbe?)
    }

    /// Reroutes finite HEVC-in-MPEG-TS (AE#268) or software-requested MPEG-TS (AE#990, AE#1249) HLS VOD onto seekable ingest.
    private func rerouteOntoMPEGTSIngest(
        playlistURL: URL, options: LoadOptions, startPosition: Double?,
        audioSourceStreamIndex: Int32?, discTitleID: Int?, generation: UInt64, evidence: String
    ) async throws -> HLSVODIngestReroute {
        guard options.allowsMPEGTSVODIngest else { return .notTaken }
        let acceptance: HLSVODIngestReader.Acceptance =
            options.preferredDecodePath == .software ? .anyMPEGTS : .hevcInMPEGTS
        guard let reader = try await HLSVODIngestReader.makeIfMPEGTS(
            playlistURL: playlistURL, httpHeaders: options.httpHeaders,
            persistentHTTP1: options.heldSourceConnection, accepting: acceptance,
            diagnosticContext: options.sourceDiagnosticsContext
        ) else { return .notTaken }
        try checkLoadCurrent(generation)
        EngineLog.emitLazy(
            acceptance == .hevcInMPEGTS
                ? "[AetherEngine] AE#268: \(evidence); routing through the seekable TS -> fMP4 ingest"
                : reader.sourceIsGrowing
                    ? "[AetherEngine] AE#1249: growing EVENT MPEG-TS HLS (a running recording) with preferredDecodePath=.software; routing through the seekable TS ingest so the engine decodes it"
                    : "[AetherEngine] AE#990: finite MPEG-TS HLS with preferredDecodePath=.software; routing through the seekable TS ingest so the engine decodes it",
            category: .engine)
        var remuxOptions = options
        remuxOptions.nativeRemoteHLS = false
        continueStartupAcrossReroute()
        return .taken(try await load(
            source: .custom(reader, formatHint: "mpegts"), startPosition: startPosition,
            options: remuxOptions, audioSourceStreamIndex: audioSourceStreamIndex, discTitleID: discTitleID
        ))
    }

    /// Load media from a URL or custom `IOReader` (`MediaSource`). Returns the assembled `SourceProbe`, or nil on remote-HLS bypass / failed probe fallback.
    @discardableResult
    public func load(
        source: MediaSource,
        startPosition: Double? = nil,
        options: LoadOptions = .init(),
        audioSourceStreamIndex: Int32? = nil,
        discTitleID: Int? = nil,
        discPlaylist: String? = nil
    ) async throws -> SourceProbe? {
        let enteredAsRebuild = rebuildEnteringLoad
        rebuildEnteringLoad = false
        let keepsDynamicRange = enteredAsRebuild || nextLoadKeepsDynamicRange
        nextLoadKeepsDynamicRange = false
        if Task.isCancelled {
            abandonStartupContinuation()
            throw CancellationError()
        }
        if case .custom = source {
            try Self.validateTimelineOrigin(options, isCustomSource: true)
        } else {
            try Self.validateTimelineOrigin(options, isCustomSource: false)
        }
        settleHeldExternalPlaybackEdgeBeforeFreshLoad(enteredAsRebuild: enteredAsRebuild)
        loadKeepsDynamicRange = keepsDynamicRange
        let attempt = LoadAttempt()
        defer { if let gen = attempt.generation { waitingLoadGenerations.remove(gen) } }
        do {
            let probe = try await withTaskCancellationHandler { () async throws -> SourceProbe? in
                try await SourceNetworkDiagnostics.$context.withValue(options.sourceDiagnosticsContext) { () async throws -> SourceProbe? in
                    try await loadSession(
                        source: source, startPosition: startPosition, options: options,
                        audioSourceStreamIndex: audioSourceStreamIndex, discTitleID: discTitleID,
                        discPlaylist: discPlaylist, attempt: attempt)
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.abandonCancelledLoad(attempt) }
            }
            if Task.isCancelled, abandonCancelledLoad(attempt) { throw CancellationError() }
            return probe
        } catch is CancellationError {
            guard let generation = attempt.generation,
                  let takeover = softwarePathTakeover,
                  takeover.supersededGeneration == generation else {
                if Task.isCancelled { abandonCancelledLoad(attempt) }
                throw CancellationError()
            }
            EngineLog.emitLazy("[AetherEngine] #629 load (gen \(generation)) follows the engine's own rebuild instead of unwinding", category: .engine)
            do {
                try await withTaskCancellationHandler {
                    try await takeover.rebuild.value
                } onCancel: {
                    takeover.rebuild.cancel()
                    Task { @MainActor [weak self] in self?.abandonFollowedRebuild(takeover, follower: attempt) }
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
            if Task.isCancelled {
                abandonFollowedRebuild(takeover, follower: attempt)
                throw CancellationError()
            }
            return attempt.probe
        } catch {
            guard Task.isCancelled else { throw error }
            abandonCancelledLoad(attempt)
            throw CancellationError()
        }
    }

    @MainActor
    final class LoadAttempt {
        var generation: UInt64?
        var probe: SourceProbe?
    }

    @discardableResult
    func abandonCancelledLoad(_ attempt: LoadAttempt) -> Bool {
        guard let gen = attempt.generation, loadGeneration == gen,
              waitingLoadGenerations.contains(gen) else { return false }
        endCancelledGeneration(gen)
        return true
    }

    func abandonFollowedRebuild(_ takeover: SoftwarePathEscalation.Takeover, follower: LoadAttempt) {
        guard let followed = follower.generation, waitingLoadGenerations.contains(followed),
              loadGeneration == takeover.rebuildGeneration else { return }
        endCancelledGeneration(takeover.rebuildGeneration)
    }

    func endCancelledGeneration(_ gen: UInt64) {
        EngineLog.emitLazy("[AetherEngine] Sodalite#173: load (gen \(gen)) cancelled by its caller; ending it", category: .engine)
        let keepNativeHost = Self.shouldPreserveNativeHostAcrossLoad(
            backend: playbackBackend, nativeHostSurvives: nativeHost != nil,
            mediaServicesWereReset: mediaServicesResetPending)
        stopInternal(resetDisplayCriteria: false, keepNativeHost: keepNativeHost,
                     keepCurrentItem: keepNativeHost && pendingInPlaceItemHandover)
        pendingInPlaceItemHandover = false
        publishNoDynamicRange()
        state = .idle
        startupProgress = nil
        resetItemScopedState()
        attachmentReadState = .notApplicable
        loadedURL = nil
        isCustomSource = false
        customSourceIsSeekable = false
    }

    // MARK: - TTFF Probe & Head Inspection Helpers

    private struct StartupProbeOutput: Sendable {
        let video: SourceProbeBuilder.VideoInspection?
        let audioTracks: [TrackInfo]
        let subtitleTracks: [TrackInfo]
        let defaultAudioIndex: Int32
        let videoStreamIndex: Int32
        let spsIndicatesInterlaced: Bool
        let containerStereoType: AVStereo3DType?
        let h264AheadOfProbe: Bool
        let packetsAreHVCCFramed: Bool
        let configNeedsInBandRebuild: Bool
        let declaredRate: AVRational
        let measuredFrameRate: AVRational?
        let vtKeepsNativeRoute: Bool?
        let vtOpensHardwareDecoder: Bool?
        let av1HardwareUsable: Bool?
        let selectedStreamIsEAC3JOC: Bool
    }

    private func closeProbeDetached(_ probe: Demuxer) {
        probe.markClosed()
        BlockingWork.detached { [probe] in probe.close() }
    }

    /// Unified probe-supersession cleanup: detaches blocking `probe.close()` off-main before throwing `CancellationError`.
    private func cleanupSupersededProbe(_ probe: Demuxer, gen: UInt64) throws {
        guard loadGeneration != gen else { return }
        closeProbeDetached(probe)
        try checkLoadCurrent(gen)
    }

    private nonisolated static func streamIsEAC3JOC(
        probe: Demuxer, index: Int32, tracks: [TrackInfo]
    ) -> Bool {
        if index >= 0, let stream = probe.stream(at: index), let cp = stream.pointee.codecpar,
           cp.pointee.codec_id == AV_CODEC_ID_EAC3 && cp.pointee.profile == 30 {
            return true
        }
        return index >= 0 && tracks.contains(where: { $0.id == Int(index) && $0.codec == "eac3" && $0.isAtmos })
    }

    /// Bounded non-consuming head scan via `Demuxer.peekPackets` (shares buffered head packets across probes and playback, zero rewind).
    private nonisolated static func peekVideoHead<T>(
        demuxer: Demuxer, streamIndex: Int32, packetBudget: Int,
        byteBudget: Int64 = Int64(DolbyVisionRecordAudit.walkByteBudget),
        _ inspect: (UnsafePointer<AVPacket>) -> T?
    ) -> T? {
        demuxer.beginInputByteBudget(byteBudget)
        defer { demuxer.endInputByteBudget() }
        let (maxReads, overflow) = packetBudget.multipliedReportingOverflow(
            by: DolbyVisionRecordAudit.foreignPacketFuseMultiplier)
        let readLimit = overflow ? Int.max : maxReads
        var walked = 0, packetsRead = 0, bytesRead = 0
        var found: T? = nil
        try? demuxer.peekPackets(maxPackets: readLimit) { packet -> Bool in
            if DolbyVisionRecordAudit.walkExhausted(
                packetsRead: packetsRead, bytesRead: bytesRead, packetBudget: packetBudget
            ) || Int64(bytesRead) >= byteBudget { return true }
            packetsRead += 1
            bytesRead += Int(max(packet.pointee.size, 0))
            guard packet.pointee.stream_index == streamIndex else { return false }
            walked += 1
            if let hit = inspect(UnsafePointer(packet)) { found = hit; return true }
            return walked >= packetBudget || Int64(bytesRead) >= byteBudget
        }
        return found
    }

    private nonisolated static func probeVTVerdict(codecpar: UnsafePointer<AVCodecParameters>) -> (keepsNative: Bool, opensHW: Bool) {
        if codecpar.pointee.codec_id == AV_CODEC_ID_AV1 {
            return (keepsNative: VTCapabilityProbe.canHardwareDecode(codecpar: codecpar), opensHW: false)
        }
        let verdict = VTCapabilityProbe.routingVerdict(codecpar: codecpar)
        return (keepsNative: verdict.keepsNativeRoute, opensHW: verdict.opensHardwareDecoder)
    }

    private static func probeVTRoutingVerdictOffMain(probe: Demuxer, videoIndex: Int32) async -> (keepsNative: Bool, opensHW: Bool)? {
        guard videoIndex >= 0 else { return nil }
        return await BlockingWork.detached(priority: .userInitiated) { [probe] () -> (keepsNative: Bool, opensHW: Bool)? in
            guard let stream = probe.stream(at: videoIndex), let cp = stream.pointee.codecpar else { return nil }
            return Self.probeVTVerdict(codecpar: UnsafePointer(cp))
        }.value
    }

    private func loadRemoteHLSPath(
        url: URL, options: LoadOptions, startPosition: Double?, gen: UInt64, startupGen: UInt64
    ) async throws {
        registerDeclaredExternalSubtitles(options)
        recordStartupCheckpoint(.routed, generation: startupGen)
        do {
            try await loadRemoteHLS(url: url, options: options, startPosition: startPosition, generation: gen)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if loadGeneration != gen { throw CancellationError() }
            publishError(.sourceOpenFailed, "Failed to load: \(error.localizedDescription)", underlying: error)
            throw error
        }
    }

    private func rerouteLivePlaylistToIngest(
        _ livePlaylistURL: URL, options: LoadOptions, startPosition: Double?,
        audioSourceStreamIndex: Int32?, discTitleID: Int?
    ) async throws -> SourceProbe? {
        continueStartupAcrossReroute()
        return try await load(
            source: .custom(
                HLSLiveIngestReader.engineIngest(
                    playlistURL: livePlaylistURL, httpHeaders: options.httpHeaders,
                    diagnosticContext: options.sourceDiagnosticsContext),
                formatHint: "mpegts"
            ),
            startPosition: startPosition, options: options,
            audioSourceStreamIndex: audioSourceStreamIndex, discTitleID: discTitleID
        )
    }

    private func finishStartedSession(
        gen: UInt64, backend: String, contentRate: Double?, requestedRate: Double?,
        effectiveFormat: VideoFormat, panelPresentedHDRAtLoad: Bool, autostarts: Bool
    ) {
        recheckInterlaceRouteForAirPlayReceiver()
        startMemoryProbe()
        startLiveTelemetrySampler()
        armDisplayModeDiagnostic(gen: gen, backend: backend, contentRate: contentRate, requestedRate: requestedRate)
        armPlaybackPanelProbe(gen: gen, effectiveFormat: effectiveFormat,
                              panelPresentedHDRAtLoad: panelPresentedHDRAtLoad, sessionIsPlaying: autostarts)
    }

    private func rerouteVODHLS(
        url: URL, startPosition: Double?, audioSourceStreamIndex: Int32?, discTitleID: Int?,
        gen: UInt64, startupGen: UInt64, evidence: String, viaLoad: Bool
    ) async throws -> SourceProbe? {
        if case .taken(let probe) = try await rerouteOntoMPEGTSIngest(
            playlistURL: url, options: loadedOptions, startPosition: startPosition,
            audioSourceStreamIndex: audioSourceStreamIndex, discTitleID: discTitleID,
            generation: gen, evidence: evidence
        ) {
            return probe
        }
        if viaLoad {
            EngineLog.emitLazy("[AetherEngine] AE#246: the loopback session's own open classified the source as HLS; taking the AE#154 reroute onto the native remote-HLS bypass", category: .engine)
            var rerouted = loadedOptions
            rerouted.nativeRemoteHLS = true
            rerouted.hlsPlaylistProvenByBody = true
            continueStartupAcrossReroute()
            _ = try await load(source: .url(url), startPosition: startPosition, options: rerouted)
            return nil
        }
        EngineLog.emitLazy("[AetherEngine] AE#154: HLS playlist on the VOD loopback path; rerouting to the native remote-HLS bypass", category: .engine)
        loadedOptions.nativeRemoteHLS = true
        loadedOptions.hlsPlaylistProvenByBody = true
        let preparedAhead = await consumeDisplayPreparation(generation: gen)
        try checkLoadCurrent(gen)
        remoteHLSInheritsPreparedDisplay = preparedAhead
        try await loadRemoteHLSPath(url: url, options: loadedOptions, startPosition: startPosition, gen: gen, startupGen: startupGen)
        return nil
    }

    private func loadAudioOnlyPath(
        url: URL, options: LoadOptions, startPosition: Double?,
        probe: Demuxer, probeOpened: Bool, probedAudioTracks: [TrackInfo],
        resolvedInitialAudio: Int32, gen: UInt64, startupGen: UInt64
    ) async throws {
        (customReader as? LiveIngestSourceInfo)?.companionAudioReader?.close()
        recordStartupCheckpoint(.routed, generation: startupGen)
        if Self.loadDisplayCriteriaAction(engineWritesCriteria: options.engineWritesDisplayCriteria, audioOnlyPath: true) == .clearStale {
            discardDisplayPreparation()
            resetDisplayCriteriaRespectingOthers()
        }
        let audioStream = (probeOpened && resolvedInitialAudio >= 0) ? probe.stream(at: resolvedInitialAudio) : nil
        let audioCodecID = audioStream?.pointee.codecpar.pointee.codec_id ?? AV_CODEC_ID_NONE
        let flacBlocksTooSmall = audioStream.map { FLACStreamInfo.coreMediaRejectsSource(UnsafePointer($0.pointee.codecpar)) } ?? false
        let flacSeeksMisplaced = Self.coreMediaMisplacesSeeks(
            codecID: audioCodecID, containerFormatName: probeOpened ? probe.containerFormatName : nil)
        let aacLayoutInPCE = audioStream.map { AACAudioSpecificConfig.coreMediaRejects(UnsafePointer($0.pointee.codecpar)) } ?? false
        let containerUnreadable = !Self.avPlayerReadsAudioContainer(probeOpened ? probe.containerFormatName : nil)
        let proxied = !isCustomSource && EngineNetwork.keepsFromAVPlayer(url)
        let flacFrameBlockSize: UInt16? = audioCodecID == AV_CODEC_ID_FLAC
            && Self.audioOnlyUsesAVPlayer(
                codecID: audioCodecID, isCustomSource: isCustomSource, flacBlocksTooSmall: flacBlocksTooSmall,
                flacFramesMistimed: false, flacSeeksMisplaced: flacSeeksMisplaced,
                containerUnreadable: containerUnreadable, proxied: proxied, preferred: options.preferredDecodePath)
            ? Self.firstFLACFrameBlockSize(demuxer: probe, streamIndex: resolvedInitialAudio) : nil
        let flacDeclaredMax = audioStream.flatMap { FLACStreamInfo.blockSizes(UnsafePointer($0.pointee.codecpar))?.max }
        let flacFramesMistimed = flacFrameBlockSize.flatMap { size -> Bool? in
            audioStream.map { FLACStreamInfo.coreMediaMistimesFrames(UnsafePointer($0.pointee.codecpar), frameBlockSize: size) }
        } ?? false
        let useNativeAudio = Self.audioOnlyUsesAVPlayer(
            codecID: audioCodecID, isCustomSource: isCustomSource, flacBlocksTooSmall: flacBlocksTooSmall,
            flacFramesMistimed: flacFramesMistimed, flacSeeksMisplaced: flacSeeksMisplaced,
            aacLayoutInPCE: aacLayoutInPCE, containerUnreadable: containerUnreadable, proxied: proxied,
            preferred: options.preferredDecodePath)
        let hostAskedSoftware = !useNativeAudio && Self.audioOnlyUsesAVPlayer(
            codecID: audioCodecID, isCustomSource: isCustomSource, flacBlocksTooSmall: flacBlocksTooSmall,
            flacFramesMistimed: flacFramesMistimed, flacSeeksMisplaced: flacSeeksMisplaced,
            aacLayoutInPCE: aacLayoutInPCE, containerUnreadable: containerUnreadable, proxied: proxied,
            preferred: .automatic)
        let mistimedNote = flacFramesMistimed
            ? " (FLAC frames carry \(flacFrameBlockSize ?? 0) samples, STREAMINFO declares \(flacDeclaredMax ?? 0), AE#946)" : ""
        EngineLog.emitLazy("[AetherEngine] audio dispatch: codec=\(audioCodecID.rawValue) -> \(useNativeAudio ? "AVPlayer" : "FFmpeg")\(flacBlocksTooSmall ? " (FLAC min_blocksize below CoreMedia's floor)" : "")\(mistimedNote)\(flacSeeksMisplaced ? " (raw FLAC, CoreMedia misplaces its seeks, AE#946)" : "")\(aacLayoutInPCE ? " (AAC layout in a PCE, CoreMedia refuses it, AE#1047)" : "")\(containerUnreadable && Self.avPlayerCanDecodeAudio(audioCodecID) ? " (container \(probe.containerFormatName ?? "?") is not one AVPlayer opens)" : "")\(proxied && Self.avPlayerCanDecodeAudio(audioCodecID) ? " (host behind EngineNetwork.proxyConfigurations, AE#1196)" : "")\(hostAskedSoftware ? " (host asked for the software path, #461)" : "")", category: .engine)
        if nativeHost != nil {
            nativeHost?.tearDown()
            nativeHost = nil
            currentAVPlayer = nil
        }
        do {
            if useNativeAudio {
                if probeOpened { closeProbeDetached(probe) }
                try await loadAudioNative(url: url, startPosition: startPosition, httpHeaders: options.httpHeaders, generation: gen)
                try checkLoadCurrent(gen)
                audioSessionRequestsOwnedByAVFoundation = true
                activeAudioDecoder = "AVPlayer"
            } else {
                try await loadAudio(
                    url: url, sourceHTTPHeaders: options.httpHeaders, startPosition: startPosition,
                    audioSourceStreamIndex: resolvedInitialAudio >= 0 ? resolvedInitialAudio : nil,
                    preopenedDemuxer: probeOpened ? probe : nil, generation: gen)
                try checkLoadCurrent(gen)
                activeAudioDecoder = Self.softwareAudioDecoderLabel(audioTracks: probedAudioTracks, activeIndex: resolvedInitialAudio)
            }
            playbackBackend = .audio
            activeVideoDecoder = nil
            videoFormat = .sdr
            if Self.loadPerformsAutostart(options) {
                if useNativeAudio { audioAVPlayerHost?.play() } else { audioHost?.play() }
                state = .playing
            }
            startMemoryProbe()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if loadGeneration != gen { throw CancellationError() }
            closeFailedLoadLiveIngest()
            publishLoadFailure(error)
            throw error
        }
        startAtmosConfirmation()
        startDeferredAttachmentRead()
    }

    private func loadSession(
        source: MediaSource,
        startPosition: Double?,
        options: LoadOptions,
        audioSourceStreamIndex: Int32?,
        discTitleID: Int?,
        discPlaylist: String? = nil,
        attempt: LoadAttempt
    ) async throws -> SourceProbe? {
        var source = source
        if let discPlaylist, case .custom(let reader, let hint) = source,
           let folder = reader as? DiscDirectoryReader, let preferred = folder.preferredPlaylist,
           !DiscPlaylistName.matches(preferred, discPlaylist) {
            source = .custom(DiscFolderPlaylistOverride(base: folder, preferredPlaylist: nil), formatHint: hint)
        }
        var startPosition = startPosition
        var options = Self.applyingSharedOutputRole(options)
        sweepAtLoad()
        SharedOutputCoordinator.shared.join(ObjectIdentifier(self), role: options.sharedOutputRole, tag: logTag, owner: self)
        let preWriteCadenceToken = options.engineWritesDisplayCriteria ? displayCriteria.beginPreWriteCadence() : nil
        defer { if let preWriteCadenceToken { displayCriteria.endPreWriteCadence(token: preWriteCadenceToken) } }
        if !Self.rateSurvivesLoad(of: source, loadedURL: loadedURL) { desiredRate = nil }

        if case .url(let candidate) = source, options.nativeRemoteHLS, options.isLive,
           options.nativeRemoteHLSIngestFallback, ingestRerouteFailures.remembers(candidate, now: Date()) {
            EngineLog.emitLazy("[AetherEngine] AE#1221: the ingest reroute of this master could not play it earlier; keeping the native mount without the #168 watchdog", category: .engine)
            options.nativeRemoteHLSIngestFallback = false
        }
        if case .url(let candidate) = source, options.nativeRemoteHLS,
           RemoteHLSIngestFallback.shouldRouteDirectlyToIngest(
               isLive: options.isLive, fallbackEnabled: options.nativeRemoteHLSIngestFallback,
               verdictRemembered: rerouteVerdictMemory.remembers(candidate, now: Date())
           ) {
            EngineLog.emitLazy("[AetherEngine] #199: master is a remembered no-video-track carriage case; routing directly onto the live-ingest loopback path", category: .engine)
            options.nativeRemoteHLS = false
            source = .custom(
                HLSLiveIngestReader.engineIngest(playlistURL: candidate, httpHeaders: options.httpHeaders,
                                                 diagnosticContext: options.sourceDiagnosticsContext),
                formatHint: "mpegts")
        }

        let priorBackendWasNative = (playbackBackend == .native)
        let mediaServicesWereReset = consumeMediaServicesReset()
        let preserveNativeHost = Self.shouldPreserveNativeHostAcrossLoad(
            backend: playbackBackend, nativeHostSurvives: nativeHost != nil,
            mediaServicesWereReset: mediaServicesWereReset)
        let handOverInPlace = consumeInPlaceItemHandoverRequest(priorBackendWasNative: priorBackendWasNative)
        cancelPendingAudioSelection()
        releaseHeldPicture(reason: "new load")
        pendingInPlaceItemHandover = handOverInPlace
        claimSoftwarePathTakeover()
        stopInternal(resetDisplayCriteria: false, keepNativeHost: preserveNativeHost, keepCurrentItem: handOverInPlace)
        if case .url(let candidate) = source, options.retainsSessionCacheAfterStop, !options.isLive {
            ParkedSegmentSessionStore.shared.discard(unlessParkedFor: candidate, reason: "a load of another source")
        } else {
            ParkedSegmentSessionStore.shared.discard(reason: "a load without the option")
        }
        sessionCacheStatusToken &+= 1
        diagnostics.sessionCacheStatus = .inactive
        if mediaServicesWereReset { dropAudioPlayerHostAfterMediaServicesReset() }
        hasRenderedFirstFrameMirror.set(false)
        DiscReader.clearCache()

        let gen = loadGeneration
        attempt.generation = gen
        waitingLoadGenerations.insert(gen)
        if !startupContinuesAcrossReroute { playRequestedDuringLoad = false }
        beginLoadInFlight(gen)
        defer { endLoadInFlight(gen) }
        let startupGen = beginStartupProgress()

        let url: URL
        switch source {
        case .url(let u):
            url = u
            isCustomSource = false
            customReader = nil
            customFormatHint = nil
            customSourceIdentity = nil
        case .custom(let reader, let hint):
            url = URL(string: "aether-custom://source")!
            isCustomSource = true
            customReader = reader
            customFormatHint = hint
            customSourceIdentity = "aether-custom://source/\(UUID().uuidString)"
        }
        loadedURL = url
        loadedOptions = options
        sessionRequestHeaders = RequestHeaderStore(options.httpHeaders)
        relayCredentialRefusals(of: sessionRequestHeaders)
        (customReader as? HLSLiveIngestReader)?.adoptSessionHeaderStore(sessionRequestHeaders)
        audioSessionRequestsOwnedByAVFoundation = false
        if !isCustomSource {
            OriginRequestBudget.shared.setHostLimit(options.maxConcurrentSourceRequests, for: url)
        } else if let ingest = customReader as? HLSLiveIngestReader {
            OriginRequestBudget.shared.setHostLimit(options.maxConcurrentSourceRequests, for: ingest.budgetOriginURL)
            if options.isLive {
                ingest.setJoinCushion(LiveEdgePolicy.edgeCushion(options.liveEdgeCushionSeconds))
                ingest.setJoinsAtPlaylistStart(options.liveJoinsAtPlaylistStart)
            }
        }
        attachmentReadPlan = resolveAttachmentReadPlan(options: options, url: url)
        loadedOptions.subtitleSessionCarryover = nil
        loadedOptions.inverseTelecineCarryover = nil
        adoptSessionLiveness(from: options)

        state = .loading
        positionUnderReconstruction = startPosition ?? 0
        transportIntentUnderReconstruction = options.autoplay
        resetItemScopedState(keepsPublishedDynamicRange: loadKeepsDynamicRange)
        attachmentReadState = attachmentReadPlan == .skip || options.nativeRemoteHLS ? .notApplicable : .pending
        let attachmentReadLoad = UUID()
        attachmentReadLoadID = attachmentReadLoad
        defer { settleAttachmentReadState(afterLoad: attachmentReadLoad) }
        // Fields intentionally preserved across stopInternal reloads reset here for a fresh load.
        stallRecoveryWindowUntil = .distantPast
        stallRecoveryReasserts = 0
        itemDeathReviveGate = ItemDeathReviveGate(maxAttempts: 3)
        stallReloadReviveGate = ItemDeathReviveGate(maxAttempts: 2)
        refusedAddressGate = ItemDeathReviveGate(maxAttempts: 5)
        softwarePathEscalationBudget = SoftwarePathEscalation.Budget()
        undecodableLiveAudioStreamIndices = Self.undecodableAudioStreamIndicesAcrossLoad(
            undecodableLiveAudioStreamIndices, sessionPreservingReload: sessionPreservingReloadInFlight)
        cancelTask(&nativeSubtitleReanchorTask)
        subtitleCueDiagnosticBudget = .init()

        remoteHLSInheritsPreparedDisplay = false
        if options.nativeRemoteHLS {
            await awaitAudioSessionCategoryConfigured()
            try checkLoadCurrent(gen)
            if options.preferredDecodePath == .software, case .url(let playlistURL) = source,
               case .taken(let probe) = try await rerouteOntoMPEGTSIngest(
                   playlistURL: playlistURL, options: options, startPosition: startPosition,
                   audioSourceStreamIndex: audioSourceStreamIndex, discTitleID: discTitleID,
                   generation: gen, evidence: "finite MPEG-TS HLS"
               ) {
                return probe
            }
            if options.preferredDecodePath == .software {
                EngineLog.emitLazy("[AetherEngine] #461: preferredDecodePath=.software ignored on the nativeRemoteHLS bypass; AVPlayer plays the remote playlist and the engine decodes nothing. Only an unencrypted MPEG-TS playlist, finite or a growing EVENT one, reaches a decode path the engine owns.", category: .engine)
            }
            let preparedAhead = await consumeDisplayPreparation(generation: gen)
            try checkLoadCurrent(gen)
            remoteHLSInheritsPreparedDisplay = preparedAhead
            try await loadRemoteHLSPath(url: url, options: options, startPosition: options.isLive ? nil : startPosition,
                                        gen: gen, startupGen: startupGen)
            return nil
        }

        if options.isLive, !options.nativeRemoteHLS, case .url(let livePlaylistURL) = source,
           RemoteHLSMediaSelection.isKnownLivePlaylist(livePlaylistURL) {
            EngineLog.emitLazy("[AetherEngine] AE#678: known HLS playlist URL on the live path; straight onto the live-ingest reader, no raw probe", category: .engine)
            return try await rerouteLivePlaylistToIngest(
                livePlaylistURL, options: loadedOptions, startPosition: startPosition,
                audioSourceStreamIndex: audioSourceStreamIndex, discTitleID: discTitleID)
        }

        // 1. Background probe: overlaps open, stream inspection (SourceProbeBuilder), rate measurement,
        //    off-MainActor VTCapabilityProbe, and early AtmosDecoderPrimer trigger with category/display setup.
        let probe = Demuxer()
        inFlightProbeDemuxer = probe
        defer { if inFlightProbeDemuxer === probe { inFlightProbeDemuxer = nil } }
        probe.onOpenProgress = { [weak self] stage in
            Task { @MainActor in self?.recordStartupCheckpoint(StartupCheckpoint(openStage: stage), generation: startupGen) }
        }
        probeCreatedForTesting?(probe)
        let probeProfile = playbackOpenProfile(options: options).prefetchingTrailingIndex()
        let onProbeTaskCompleted = probeTaskCompletedForTesting
        let genMirror = loadGenerationMirror
        let probeTask = BlockingWork.detached(priority: .userInitiated) { [weak self, probe, source, options, probeProfile, audioSourceStreamIndex, discTitleID, discPlaylist, gen, genMirror, onProbeTaskCompleted] () throws -> StartupProbeOutput in
            defer { onProbeTaskCompleted?() }
            switch source {
            case .url(let u):
                try probe.open(url: u, extraHeaders: options.httpHeaders, profile: probeProfile, isLive: options.isLive,
                               selectTitleID: discTitleID, selectPlaylist: discPlaylist)
            case .custom(let reader, let formatHint):
                try probe.open(reader: reader, formatHint: formatHint, profile: probeProfile, isLive: options.isLive,
                               selectTitleID: discTitleID, selectPlaylist: discPlaylist)
            }
            guard genMirror.withLock({ $0 }) == gen else { throw CancellationError() }
            let audioTracks = probe.audioTrackInfos()
            let subtitleTracks = probe.subtitleTrackInfos()
            let defaultAudio = probe.audioStreamIndex
            let selectedAudioCandidate = Self.selectAudioIndex(
                tracks: audioTracks, override: audioSourceStreamIndex,
                preferredLanguages: options.preferredAudioLanguages,
                prefersObjectAudio: options.objectAudioRendering != .off && ObjectAudioRendering.isAvailable
                    && !options.isLive && !options.audioOnly,
                rendersDTSX: options.rendersDTSXObjectAudio, defaultIndex: defaultAudio
            ) ?? defaultAudio
            let selectedIsJOC = Self.streamIsEAC3JOC(probe: probe, index: selectedAudioCandidate, tracks: audioTracks)
            if !options.audioOnly, selectedIsJOC {
                Task { @MainActor [weak self] in
                    guard self?.loadGeneration == gen else { return }
                    await AtmosDecoderPrimer.shared.ensurePrimed()
                }
            }
            let videoIdx = probe.videoStreamIndex
            guard videoIdx >= 0, let stream = probe.stream(at: videoIdx), let cp = stream.pointee.codecpar else {
                return StartupProbeOutput(
                    video: nil, audioTracks: audioTracks, subtitleTracks: subtitleTracks,
                    defaultAudioIndex: defaultAudio, videoStreamIndex: videoIdx,
                    spsIndicatesInterlaced: false, containerStereoType: nil, h264AheadOfProbe: false,
                    packetsAreHVCCFramed: false, configNeedsInBandRebuild: false,
                    declaredRate: AVRational(num: 0, den: 1), measuredFrameRate: nil,
                    vtKeepsNativeRoute: nil, vtOpensHardwareDecoder: nil, av1HardwareUsable: nil,
                    selectedStreamIsEAC3JOC: selectedIsJOC)
            }
            let video = SourceProbeBuilder.inspectVideoStream(stream, demuxer: probe)
            let spsInterlaced = video.codecID == AV_CODEC_ID_H264 && video.fieldOrder == AV_FIELD_UNKNOWN
                && VideoRoutingPolicy.spsIndicatesInterlaced(codecParameters: cp)
            let stereoType = Self.stereo3DType(stream: stream)
            let h264Ahead = video.codecID == AV_CODEC_ID_H264 && VideoRoutingPolicy.routesH264AheadOfProbe(
                profile: cp.pointee.profile, pixelFormat: cp.pointee.format)
            let hvccFramed = cp.pointee.extradata_size > 23 && cp.pointee.extradata?[0] == 1
            let needsInBand = video.codecID == AV_CODEC_ID_HEVC && cp.pointee.extradata.map { ptr -> Bool in
                HLSVideoEngine.configRecordNeedsInBandRebuild(ptr, size: Int(cp.pointee.extradata_size))
            } ?? false
            let declaredRate = stream.pointee.avg_frame_rate.num > 0 ? stream.pointee.avg_frame_rate : stream.pointee.r_frame_rate
            let measuredRate: AVRational? = (!options.isLive && declaredRate.num > 0 && declaredRate.den > 0
                && !SourceFrameRateMeasurement.isStandard(declaredRate))
                ? SourceFrameRateMeasurement.measure(
                    demuxer: probe, videoStreamIndex: stream.pointee.index, declared: declaredRate,
                    timeBase: stream.pointee.time_base)
                : nil
            var vtKeepsNative: Bool? = nil, vtOpensHW: Bool? = nil, av1Usable: Bool? = nil
            if !options.audioOnly {
                if video.codecID == AV_CODEC_ID_AV1 {
                    av1Usable = VTCapabilityProbe.av1HardwareUsable
                    vtKeepsNative = VTCapabilityProbe.canHardwareDecode(codecpar: UnsafePointer(cp))
                } else if video.codecID == AV_CODEC_ID_H264 || video.codecID == AV_CODEC_ID_HEVC {
                    let prelimHandling = options.dolbyVisionHandling.resolved(forDolbyVisionProfile: video.dvProfile)
                    let prelimBase = prelimHandling == .baseLayerOnly && video.dvBaseLayerPresentable
                    let dualWanted = VideoRoutingPolicy.dualLayerRouteIsWanted(
                        codecID: video.codecID, dvProfile: video.dvProfile, dolbyVisionHandling: prelimHandling,
                        preferDualLayerDolbyVision: options.preferDualLayerDolbyVision, canHardwareDecode: nil)
                    let consultsGate = VideoRoutingPolicy.consultsUndecodableFormatGate(codecID: video.codecID, isLive: options.isLive)
                        && !h264Ahead
                        && !(video.codecID == AV_CODEC_ID_HEVC && !prelimBase && VideoRoutingPolicy.hevcDolbyVisionHasIPTBase(video.dvProfile))
                    if (dualWanted || consultsGate), !needsInBand, !probe.canJoinDolbyVisionEnhancementLayer {
                        let res = Self.probeVTVerdict(codecpar: UnsafePointer(cp))
                        vtKeepsNative = res.keepsNative
                        vtOpensHW = res.opensHW
                    }
                }
            }
            return StartupProbeOutput(
                video: video, audioTracks: audioTracks, subtitleTracks: subtitleTracks,
                defaultAudioIndex: defaultAudio, videoStreamIndex: videoIdx,
                spsIndicatesInterlaced: spsInterlaced, containerStereoType: stereoType, h264AheadOfProbe: h264Ahead,
                packetsAreHVCCFramed: hvccFramed, configNeedsInBandRebuild: needsInBand,
                declaredRate: declaredRate, measuredFrameRate: measuredRate,
                vtKeepsNativeRoute: vtKeepsNative, vtOpensHardwareDecoder: vtOpensHW, av1HardwareUsable: av1Usable,
                selectedStreamIsEAC3JOC: selectedIsJOC)
        }

        await awaitAudioSessionCategoryConfigured()
        do {
            try checkLoadCurrent(gen)
        } catch {
            probe.markClosed()
            let onProbeClose = earlySupersededProbeCloseObserverForTesting
            BlockingWork.detached { [probe, probeTask, onProbeClose] in
                _ = try? await probeTask.value
                probe.close()
                onProbeClose?()
            }
            throw error
        }
        // AE#493 / AE#535: observed once per load while probeTask is in flight.
        let observedDisplayCaps = Self.displayCapabilities
        let sessionDisplayCaps = observedDisplayCaps.assertingDolbyVision(options.panelPresentsDolbyVision)
        EngineLog.emitLazy("[DisplayCapabilities] observed: hdr=\(observedDisplayCaps.supportsHDR) hdr10=\(observedDisplayCaps.supportsHDR10) hlg=\(observedDisplayCaps.supportsHLG) dv=\(observedDisplayCaps.supportsDolbyVision)\(options.panelPresentsDolbyVision ? " (session dv asserted true)" : "")", category: .session)

        var probeOutput: StartupProbeOutput? = nil
        var probeFailure: Error? = nil
        do {
            probeOutput = try await probeTask.value
        } catch {
            probeFailure = error
            EngineLog.emitLazy("[AetherEngine] probe failed (\(error)); proceeding without criteria", category: .engine)
        }
        try cleanupSupersededProbe(probe, gen: gen)
        let probeOpened = probeOutput != nil
        let video = probeOutput?.video
        let detectedFormat = video?.format ?? .sdr
        let detectedDVProfileNum = video?.dvProfile
        let detectedDVBLCompatIDNum = video?.dvBLCompatID
        let detectedCodecID = video?.codecID ?? AV_CODEC_ID_NONE
        let detectedBaseTransfer = video?.colorTransfer ?? AVCOL_TRC_UNSPECIFIED
        let detectedFieldOrder = video?.fieldOrder ?? AV_FIELD_UNKNOWN
        let detectedDVBaseLayerPresentable = video?.dvBaseLayerPresentable ?? false
        let measuredFrameRate = probeOutput?.measuredFrameRate
        let detectedRate = measuredFrameRate.map { Double($0.num) / Double($0.den) } ?? video?.rawFrameRate
        if let probeOutput, !options.isLive, probeOutput.declaredRate.num > 0, probeOutput.declaredRate.den > 0,
           !SourceFrameRateMeasurement.isStandard(probeOutput.declaredRate) {
            EngineLog.emitLazy("[AetherEngine] Sodalite#236 declared frame rate \(probeOutput.declaredRate.num)/\(probeOutput.declaredRate.den) is not a standard rate; "
                + (measuredFrameRate.map { "the packets run at \($0.num)/\($0.den), which this session uses" }
                   ?? "the packets did not settle on a standard rate, so it stands"), category: .engine)
        }

        // AE#532: Profile 5 record contradicted by a BT.2020 YCbCr HDR VUI runs after probeTask completes.
        var detectedDVRPUProfile: Int? = nil
        var correctedDVProfile: Int? = nil
        if probeOpened, let video, case .url(let auditURL) = source, !options.isLive,
           DolbyVisionRecordAudit.recordIsContradicted(
               codecID: video.codecID, dvProfile: video.dvProfile,
               colorTransfer: video.colorTransfer, colorMatrix: video.colorSpace
           ) {
            let auditHeaders = options.httpHeaders
            let auditKeys = options.decryption
            detectedDVRPUProfile = await BlockingWork.detached(priority: .userInitiated) { () -> Int? in
                DolbyVisionRecordAudit.rpuProfileOfSource(url: auditURL, extraHeaders: auditHeaders, decryption: auditKeys)
            }.value
            correctedDVProfile = DolbyVisionRecordAudit.correctedProfile(record: video.dvProfile, rpu: detectedDVRPUProfile)
            EngineLog.emitLazy(
                correctedDVProfile.map { profile -> String in
                    "[AetherEngine] AE#532: DV Profile 5 record contradicted by its own RPU (RPU reads profile \(profile)); this session routes it as Profile \(profile)"
                } ?? "[AetherEngine] AE#532: DV Profile 5 record over a BT.2020 YCbCr VUI, but the RPU \(detectedDVRPUProfile.map { "reads profile \($0)" } ?? "could not be read"); the record stands",
                category: .engine)
        }

        try cleanupSupersededProbe(probe, gen: gen)

        if let video {
            sourceVideoWidth = video.width
            sourceVideoHeight = video.height
            if let pixelAspect = video.pixelAspectRatio { sourceVideoPixelAspectRatio = pixelAspect }
            lastDetectedVideoCodec = video.codecID
        }

        if case .encryptedWithoutKey? = probeFailure as? DemuxerError {
            publishError(.encryptedWithoutKey, AetherEngineError.encryptedWithoutKey.errorDescription ?? "")
            throw AetherEngineError.encryptedWithoutKey
        }
        if case .decryptionFailed? = probeFailure as? DemuxerError {
            publishError(.decryptionFailed, AetherEngineError.decryptionFailed.errorDescription ?? "")
            throw AetherEngineError.decryptionFailed
        }
        if case .custom(let reader, _) = source, !probeOpened {
            closeFailedLoadLiveIngest()
            if let ingest = reader as? HLSLiveIngestReader, let failure = ingest.terminalFailure {
                publishLoadFailure(failure, isLiveStart: true)
                throw failure
            }
            publishError(.customSourceProbeFailed, "Failed to load: custom source probe failed", underlying: probeFailure)
            throw probeFailure ?? DemuxerError.openFailed(code: -1)
        }
        if !options.isLive, let failure = probeFailure as? AVIOReaderError,
           failure == .requestTimeout || failure == .noResponse {
            let transport = URLError(failure == .requestTimeout ? .timedOut : .cannotConnectToHost)
            publishError(.sourceOpenFailed, "Source did not respond within the opening budget", underlying: transport)
            throw failure
        }
        if RemoteHLSMediaSelection.shouldRouteLiveOntoIngest(failure: probeFailure, isCustomSource: isCustomSource),
           case .url(let livePlaylistURL) = source {
            EngineLog.emitLazy("[AetherEngine] AE#363: HLS playlist on the raw live path; routing through the live-ingest reader (headers ride every fetch)", category: .engine)
            RemoteHLSMediaSelection.noteLivePlaylist(livePlaylistURL)
            return try await rerouteLivePlaylistToIngest(
                livePlaylistURL, options: loadedOptions, startPosition: startPosition,
                audioSourceStreamIndex: audioSourceStreamIndex, discTitleID: discTitleID)
        }
        if let readerError = probeFailure as? AVIOReaderError, case .hlsPlaylistOnRawLivePath = readerError {
            publishError(.hlsPlaylistOnRawLivePath, "HLS playlist supplied to the raw live path. Use LoadOptions.nativeRemoteHLS or HLSLiveIngestReader for m3u8 sources.")
            throw AetherEngineError.hlsPlaylistOnRawLivePath
        }
        if RemoteHLSMediaSelection.shouldReroute(failure: probeFailure, isCustomSource: isCustomSource),
           case .url(let hlsURL) = source {
            return try await rerouteVODHLS(
                url: hlsURL, startPosition: startPosition, audioSourceStreamIndex: audioSourceStreamIndex,
                discTitleID: discTitleID, gen: gen, startupGen: startupGen,
                evidence: "finite HEVC-in-MPEG-TS HLS", viaLoad: false)
        }
        if options.isLive, !probeOpened {
            let failure = probeFailure ?? DemuxerError.openFailed(code: -5)
            publishLoadFailure(failure, isLiveStart: true, transportFailureCode: probe.openTransportFailureCode)
            throw failure
        }

        let sessionDVHandling = options.dolbyVisionHandling.resolved(
            forDolbyVisionProfile: correctedDVProfile ?? detectedDVProfileNum)
        let presentsDolbyVisionBaseLayer = sessionDVHandling == .baseLayerOnly && detectedDVBaseLayerPresentable
        if detectedFormat == .dolbyVision,
           let line = VideoRoutingPolicy.dolbyVisionHandlingLogLine(
               option: options.dolbyVisionHandling, routedProfile: correctedDVProfile ?? detectedDVProfileNum,
               blCompatID: detectedDVBLCompatIDNum, presentsBaseLayer: presentsDolbyVisionBaseLayer
           ) {
            EngineLog.emitLazy(line, category: .engine)
        }
        let effectiveFormat = probeOpened && video != nil
            ? Self.rebuildClampedVideoFormat(
                sourceFormat: detectedFormat, baseTransfer: detectedBaseTransfer,
                dolbyVisionHandling: sessionDVHandling, baseLayerPresentable: detectedDVBaseLayerPresentable,
                capabilities: sessionDisplayCaps)
            : .sdr
        let detectedDVProfile = (detectedFormat == .dolbyVision) && !presentsDolbyVisionBaseLayer

        customSourceIsSeekable = isCustomSource ? probe.isSourceSeekable : false
        isSourceSeekable = probeOpened ? probe.isSourceSeekable : nil
        if !options.isLive, isSourceSeekable == false {
            startPosition = nil
            positionUnderReconstruction = nil
            clock.currentTime = 0
        }

        sourceDVBLCompatID = detectedDVBLCompatIDNum
        sourceDolbyVisionBaseLayerPresentable = detectedDVBaseLayerPresentable
        sourceDolbyVisionRPUProfile = detectedDVRPUProfile
        sourceVideoFormat = detectedFormat
        sessionClampedVideoFormat = effectiveFormat
        sessionVideoBaseTransfer = detectedBaseTransfer
        sourceDVProfile = detectedDVProfileNum
        sourceMeasuredFrameRate = measuredFrameRate
        sourceVideoFrameRate = detectedRate
        sourceVideoBitrate = video?.declaredBitrate ?? 0
        sourceVideoStreamFormat = video?.streamFormat
        sourceVideoStereoLayout = video?.stereoLayout
        sourceVideoCodecName = video?.codecName
        sourceContainerFormat = probeOpened ? probe.containerFormatName : nil
        if !Self.isMatroska(containerFormat: sourceContainerFormat) { attachmentReadState = .notApplicable }
        let probedAudioTracks = probeOutput?.audioTracks ?? []
        let probedSubtitleTracks = probeOutput?.subtitleTracks ?? []
        let probedDefaultAudioIndex = probeOutput?.defaultAudioIndex ?? -1
        audioTracks = probedAudioTracks
        ledgerDiscTitleID = probeOpened ? probe.selectedDiscTitleID : nil
        applyConfirmedTrackFlags()
        subtitleTracks = probedSubtitleTracks
        registerDeclaredExternalSubtitles(options)
        metadata = probeOpened ? probe.mediaMetadata() : nil
        fontAttachments = probeOpened ? probe.fontAttachmentInfos() : []
        discTitles = probeOpened ? probe.discTitleInfos() : []
        discChapters = probeOpened ? probe.discChapterInfos() : []
        containerChapterSource = (probeOpened && discTitles.isEmpty) ? probe.containerChapterSource() : nil
        republishMediaChapters()
        activeDiscTitleID = probeOpened ? probe.selectedDiscTitleID : nil
        selectedDiscTitle = activeDiscTitleID.flatMap { id in discTitles.first { $0.id == id } }
        sourceStartSeconds = probeOpened ? probe.resolvedSourceStartOrigin : 0
        let sourceProbe: SourceProbe? = probeOpened ? SourceProbeBuilder.build(demuxer: probe, displayURL: url) : nil
        attempt.probe = sourceProbe

        let selectedAudio = Self.selectAudioIndex(
            tracks: probedAudioTracks, override: audioSourceStreamIndex,
            preferredLanguages: options.preferredAudioLanguages,
            prefersObjectAudio: options.objectAudioRendering != .off && ObjectAudioRendering.isAvailable
                && !options.isLive && !options.audioOnly,
            rendersDTSX: options.rendersDTSXObjectAudio, defaultIndex: probedDefaultAudioIndex
        ) ?? (probeOpened ? nil : audioSourceStreamIndex)
        let resolvedInitialAudio = selectedAudio ?? probedDefaultAudioIndex
        activeAudioTrackIndex = resolvedInitialAudio >= 0 ? Int(resolvedInitialAudio) : nil
        // Early AtmosDecoderPrimer start on E-AC-3 JOC / Atmos tracks (overlaps criteria, routing, and prepare).
        if !options.audioOnly {
            let selectedIsJOC = (probeOutput?.selectedStreamIsEAC3JOC ?? false)
                || (probeOpened && Self.streamIsEAC3JOC(probe: probe, index: resolvedInitialAudio, tracks: audioTracks))
            #if !os(tvOS)
            let primesForShaping = needsAtmosDecoderBeforeLoad(audioStreamIndex: nil, isLive: options.isLive)
            #else
            let primesForShaping = false
            #endif
            if selectedIsJOC || primesForShaping {
                AtmosDecoderPrimer.shared.begin()
                Task { @MainActor in await AtmosDecoderPrimer.shared.ensurePrimed() }
            }
        }

        let inverseTelecine = try await decideInverseTelecine(
            options: options, probe: probe, probeOpened: probeOpened, codecID: detectedCodecID,
            fieldOrder: detectedFieldOrder, frameRate: detectedRate,
            codedHeight: video?.height ?? 0, startPosition: startPosition, generation: gen)
        let presentationRate = Self.presentationFrameRate(source: detectedRate, inverseTelecine: inverseTelecine)
        let snappedRate = FrameRateSnap.snap(presentationRate ?? 0)
        lastRequestedDisplayRate = snappedRate
        EngineLog.emitLazy("[AetherEngine] load url=\(url.absoluteString) source-format=\(detectedFormat) effective-format=\(effectiveFormat) rate=\(snappedRate.map { String(format: "%.3f", $0) } ?? "n/a")", category: .engine)

        // 1.5 Audio-only fast path.
        let hasVideoStream = probeOpened && (probeOutput?.videoStreamIndex ?? -1) >= 0
        if Self.shouldUseAudioOnlyPath(audioOnlyRequested: options.audioOnly, probeOpened: probeOpened, hasVideoStream: hasVideoStream) {
            try await loadAudioOnlyPath(
                url: url, options: options, startPosition: startPosition, probe: probe, probeOpened: probeOpened,
                probedAudioTracks: probedAudioTracks, resolvedInitialAudio: resolvedInitialAudio,
                gen: gen, startupGen: startupGen)
            return sourceProbe
        }

        if !probeOpened {
            EngineLog.emitLazy("[AetherEngine] probe failed; falling through to the native video path (HLSVideoEngine will reopen and discover the stream) rather than degrading to audio-only", category: .engine)
        }

        // 2. Display-criteria handshake.
        var didSwitchPanel = false, criteriaUnchanged = false
        var preflightGate: Task<Void, Never>? = nil
        defer { preflightGate?.cancel() }
        switch Self.loadDisplayCriteriaAction(engineWritesCriteria: options.engineWritesDisplayCriteria, audioOnlyPath: false) {
        case .applyFresh:
            let codecTag: FourCharCode? = detectedDVProfile ? 0x64766831 : nil
            let preparedAhead = await consumeDisplayPreparation(generation: gen)
            try cleanupSupersededProbe(probe, gen: gen)
            let applied = displayCriteria.apply(
                format: effectiveFormat, frameRate: snappedRate, codecTag: codecTag,
                omitColorExtensions: options.omitCriteriaColorExtensions)
            switch Self.loadCriteriaOutcome(applied, preparedAhead: preparedAhead, isHDR: effectiveFormat != .sdr) {
            case .willSwitch:
                didSwitchPanel = true
                if Self.preflightGateRunsBesideLoad(isLive: options.isLive) {
                    preflightGate = Task { [weak self, displayCriteria] in
                        await displayCriteria.waitForSwitch(
                            consumesRecord: false, creditsRunningSwitch: preparedAhead, isCurrent: { self?.loadGeneration == gen })
                    }
                    break
                }
                await displayCriteria.waitForSwitch(consumesRecord: false, isCurrent: { self.loadGeneration == gen })
                try cleanupSupersededProbe(probe, gen: gen)
            case .applied: break
            case .unchanged: criteriaUnchanged = true
            }
        case .clearStale:
            discardDisplayPreparation()
            resetDisplayCriteriaRespectingOthers()
            if !options.engineWritesDisplayCriteria { displayCriteria.armSwitchObservation() }
        }

        // 2.5 Post-handshake panel-mode snapshot (AE#348, AE#459, AE#667).
        var criteriaPanelReadout: Bool? = nil
        var panelHDRAfterHandshake = false
        var routingPanelHDR = false
        var panelRoutingSettled = false
        func settlePanelRouting(ownsProbe: Bool) async throws {
            panelRoutingSettled = true
            if let gate = preflightGate {
                preflightGate = nil
                await gate.value
                if ownsProbe { try cleanupSupersededProbe(probe, gen: gen) } else { try checkLoadCurrent(gen) }
            }
            criteriaPanelReadout = options.awaitsInboundCriteriaWrite ? nil : displayCriteria.currentPanelIsHDR()
            panelHDRAfterHandshake = Self.sessionPanelPresentsHDR(
                hostAsserts: options.panelIsInHDRMode, criteriaReadout: criteriaPanelReadout)
            routingPanelHDR = Self.sessionRoutesAsHDRPanel(
                panelPresentsHDR: panelHDRAfterHandshake,
                attemptWhenUnproven: options.attemptsHDRMasterOnUnprovenPanel,
                displayEligibleForHDR: observedDisplayCaps.supportsHDR,
                panelRefusedHDRMaster: Self.panelRefusedHDRMaster)
            if Self.unprovenMasterAwaitsSwitchEnd(
                servesHDR: effectiveFormat != .sdr,
                routesAsHDR: routingPanelHDR, panelPresentsHDR: panelHDRAfterHandshake,
                switchRunning: displayCriteria.observedSwitchIsRunning(),
                panelArrived: displayCriteria.panelArrivedInRunningSwitch
            ) {
                EngineLog.emitLazy("[DisplayCriteria] unproven HDR master waits for the running switch to end before it is served (#667)", category: .session)
                await displayCriteria.waitForSwitch(consumesRecord: false, settleCap: .awaitObservedEnd,
                                                    isCurrent: { self.loadGeneration == gen })
                if ownsProbe { try cleanupSupersededProbe(probe, gen: gen) } else { try checkLoadCurrent(gen) }
                criteriaPanelReadout = options.awaitsInboundCriteriaWrite ? nil : displayCriteria.currentPanelIsHDR()
                panelHDRAfterHandshake = Self.sessionPanelPresentsHDR(
                    hostAsserts: options.panelIsInHDRMode, criteriaReadout: criteriaPanelReadout)
                routingPanelHDR = Self.sessionRoutesAsHDRPanel(
                    panelPresentsHDR: panelHDRAfterHandshake,
                    attemptWhenUnproven: options.attemptsHDRMasterOnUnprovenPanel,
                    displayEligibleForHDR: observedDisplayCaps.supportsHDR,
                    panelRefusedHDRMaster: Self.panelRefusedHDRMaster)
            }
            sessionPanelHDRReadout = criteriaPanelReadout
            sessionObservedDisplayCaps = observedDisplayCaps
            if routingPanelHDR != panelHDRAfterHandshake {
                EngineLog.emitLazy("[DisplayCriteria] panel unproven but HDR-eligible: serving the master and letting AVPlayer answer (refusal costs one in-place media fallback)", category: .session)
            }
            if options.panelIsInHDRMode || options.panelPresentsDolbyVision {
                EngineLog.emitLazy("[DisplayCriteria] host assertion in force: panelIsInHDRMode=\(options.panelIsInHDRMode) panelPresentsDolbyVision=\(options.panelPresentsDolbyVision) (observed: panelReadout=\(criteriaPanelReadout.map { "\($0)" } ?? "suppressed") supportsDolbyVision=\(observedDisplayCaps.supportsDolbyVision))", category: .session)
            }
            #if os(iOS) || os(macOS)
            videoFormat = effectiveFormat
            #else
            videoFormat = Self.presentedVideoFormat(
                effectiveFormat: effectiveFormat, panelPresentsHDR: panelHDRAfterHandshake,
                sourceCarriesHDR10Plus: sourceCarriesHDR10PlusMetadata)
            #endif
            recordStartupCheckpoint(.displayPrepared, generation: startupGen)
        }
        if preflightGate == nil { try await settlePanelRouting(ownsProbe: true) }

        // 3. Video codec & feature routing (all VideoToolbox / head probes off MainActor).
        let spsIndicatesInterlaced = probeOutput?.spsIndicatesInterlaced ?? false
        if spsIndicatesInterlaced {
            EngineLog.emitLazy("[AetherEngine] fieldOrder=UNKNOWN but SPS frame_mbs_only_flag=0; treating as interlaced for routing (#150)", category: .engine)
        }
        let containerStereoType = probeOutput?.containerStereoType
        let multiviewCarriage = VideoRoutingPolicy.routesSoftwareForMultiviewCarriage(
            codecID: detectedCodecID, stereo3DType: containerStereoType)
        if multiviewCarriage {
            EngineLog.emitLazy("[AetherEngine] H.264 carries both stereo views in one track (container stereo3d=frame sequence, MVC 3D remux); VideoToolbox has no base-view-only mode, routing to the software path so the left eye plays as 2D (#435)", category: .engine)
        }
        let dualLayerWanted = VideoRoutingPolicy.dualLayerRouteIsWanted(
            codecID: detectedCodecID, dvProfile: detectedDVProfileNum, dolbyVisionHandling: sessionDVHandling,
            preferDualLayerDolbyVision: options.preferDualLayerDolbyVision, canHardwareDecode: nil)
        if probeOpened, !options.isLive, probe.canJoinDolbyVisionEnhancementLayer, dualLayerWanted {
            probe.enableDolbyVisionEnhancementLayerJoin()
        }
        if !panelRoutingSettled, dualLayerWanted { try await settlePanelRouting(ownsProbe: true) }
        var vtKeepsNativeAnswer = probeOutput?.vtKeepsNativeRoute
        var vtOpensHWAnswer = probeOutput?.vtOpensHardwareDecoder
        var dualLayerPacketsAreHVCCFramed = probeOutput?.packetsAreHVCCFramed ?? false
        let videoIdx = probeOutput?.videoStreamIndex ?? -1
        if probeOpened, videoIdx >= 0, !options.isLive, probe.isSourceSeekable, dualLayerWanted,
           probeOutput?.configNeedsInBandRebuild == true {
            let rebuilt = await BlockingWork.detached(priority: .userInitiated) { [probe] () -> (keepsNative: Bool, opensHW: Bool, hvccFramed: Bool)? in
                _ = VideoConfigRecord.completeHEVCRecordFromInBandParameterSets(demuxer: probe, streamIndex: videoIdx)
                guard let s = probe.stream(at: videoIdx), let cp = s.pointee.codecpar else { return nil }
                let verdict = Self.probeVTVerdict(codecpar: UnsafePointer(cp))
                let hvccFramed = cp.pointee.extradata_size > 23 && cp.pointee.extradata?[0] == 1
                return (verdict.keepsNative, verdict.opensHW, hvccFramed)
            }.value
            try cleanupSupersededProbe(probe, gen: gen)
            if let rebuilt {
                vtKeepsNativeAnswer = rebuilt.keepsNative
                vtOpensHWAnswer = rebuilt.opensHW
                dualLayerPacketsAreHVCCFramed = rebuilt.hvccFramed
            }
        }
        if probeOpened, videoIdx >= 0, dualLayerWanted, vtOpensHWAnswer == nil {
            if let verdict = await Self.probeVTRoutingVerdictOffMain(probe: probe, videoIndex: videoIdx) {
                vtKeepsNativeAnswer = verdict.keepsNative
                vtOpensHWAnswer = verdict.opensHW
            }
            try cleanupSupersededProbe(probe, gen: gen)
        }
        let opensHardwareHEVCValue = vtOpensHWAnswer ?? false
        let opensHardwareHEVC: () -> Bool = { opensHardwareHEVCValue }

        var elType: String? = nil
        let dualLayerGeometry = DualLayerRouteDecision.Geometry(
            width: Int(video?.width ?? 0), height: Int(video?.height ?? 0), frameRate: video?.rawFrameRate)
        let dualLayerSeekable = probeOpened && videoIdx >= 0 && probe.isSourceSeekable
        let wirelessAirPlayRoute = Self.isWirelessAirPlayRoute()
        let airPlayVideoReceiver = Self.airPlayVideoReceiverHoldsRoute(
            wirelessAirPlayRoute: wirelessAirPlayRoute, receiverShowsVideo: airPlayReceiverShowsVideo)
        if DualLayerRouteDecision.blockingReasonBeforeProbe(
            codecID: detectedCodecID, dvProfile: detectedDVProfileNum, dolbyVisionHandling: sessionDVHandling,
            preferDualLayerDolbyVision: options.preferDualLayerDolbyVision, isLive: options.isLive,
            isSourceSeekable: dualLayerSeekable, canHardwareDecode: opensHardwareHEVC,
            enhancementLayerInPackets: !probe.foldsBluRayDolbyVisionLayers || probe.joinsDolbyVisionEnhancementLayer,
            airPlayVideoReceiver: airPlayVideoReceiver
        ) == nil {
            let isSplitJoined = probe.joinsDolbyVisionEnhancementLayer
            elType = await BlockingWork.detached(priority: .userInitiated) { [probe] () -> String? in
                if !isSplitJoined, let stream = probe.stream(at: videoIdx) {
                    let cp = stream.pointee.codecpar
                    let framing = A53SEIParser.nalFraming(
                        codec: .hevc, extradata: cp?.pointee.extradata, size: Int(cp?.pointee.extradata_size ?? 0))
                    return Self.peekVideoHead(
                        demuxer: probe, streamIndex: videoIdx, packetBudget: DolbyVisionRecordAudit.auditPacketBudget
                    ) { DoviRpuConverter.enhancementLayerType($0, framing: framing) }
                }
                let result = DolbyVisionRecordAudit.probeEnhancementLayerType(demuxer: probe, streamIndex: videoIdx)
                guard probe.seekBounded(to: 0, timeout: Self.probeRewindSeekTimeout) else {
                    EngineLog.emitLazy("[AetherEngine] el_type probe could not rewind the source within \(Int(Self.probeRewindSeekTimeout)) s; enhancement layer type unknown", category: .engine)
                    return nil
                }
                return result
            }.value
            try cleanupSupersededProbe(probe, gen: gen)
        }
        let dualLayerDecision = DualLayerRouteDecision.decide(
            codecID: detectedCodecID, dvProfile: detectedDVProfileNum, dolbyVisionHandling: sessionDVHandling,
            preferDualLayerDolbyVision: options.preferDualLayerDolbyVision, isLive: options.isLive,
            isSourceSeekable: dualLayerSeekable, canHardwareDecode: opensHardwareHEVC, elType: elType,
            geometry: dualLayerGeometry,
            enhancementLayerInPackets: !probe.foldsBluRayDolbyVisionLayers || probe.joinsDolbyVisionEnhancementLayer,
            airPlayVideoReceiver: airPlayVideoReceiver)
        if let line = dualLayerDecision.logLine { EngineLog.emitLazy(line, category: .engine) }
        if !dualLayerDecision.isTaken {
            elType = nil
            if probe.joinsDolbyVisionEnhancementLayer { probe.disableDolbyVisionEnhancementLayerJoin() }
        }
        sourceElType = elType
        let runsOnAVPlayerOutput = DualLayerRouteDecision.runsOnAVPlayerOutput(
            dualLayerDecision, route: options.dualLayerRoute,
            packetsAreHVCCFramed: dualLayerPacketsAreHVCCFramed, frameRate: dualLayerGeometry.frameRate)
        if options.dualLayerRoute == .avPlayerOutput, dualLayerDecision.isTaken, !runsOnAVPlayerOutput {
            EngineLog.emitLazy("[AetherEngine] DV P7 dual-layer: the AVPlayer-output route is not available here (it needs the DualLayerDolbyVision trait, hvcC-framed packets and a known frame rate); taking the software host", category: .engine)
        }
        outputRouteFrameRate = runsOnAVPlayerOutput ? dualLayerGeometry.frameRate : nil

        var useSoftwarePath = VideoRoutingPolicy.requiresSoftwarePath(
            codecID: detectedCodecID, fieldOrder: detectedFieldOrder,
            av1Available: probeOutput?.av1HardwareUsable ?? VTCapabilityProbe.av1HardwareUsable,
            spsIndicatesInterlaced: spsIndicatesInterlaced, stereo3DType: containerStereoType,
            dvProfile: detectedDVProfileNum, dolbyVisionHandling: sessionDVHandling,
            preferDualLayerDolbyVision: options.preferDualLayerDolbyVision,
            canHardwareDecode: opensHardwareHEVC, elType: runsOnAVPlayerOutput ? nil : elType)
        var requiresDeinterlaceWarmup = VideoRoutingPolicy.requiresDeinterlaceWarmup(
            codecID: detectedCodecID, fieldOrder: detectedFieldOrder, spsIndicatesInterlaced: spsIndicatesInterlaced)
        var frameSampleRefutesInterlace = false
        let declaredInterlaceRoutesSoftware = useSoftwarePath && !multiviewCarriage
            && VideoRoutingPolicy.routesSoftwareForDeclaredInterlace(
                codecID: detectedCodecID, fieldOrder: detectedFieldOrder, spsIndicatesInterlaced: spsIndicatesInterlaced)
        interlaceRouteReceiverAtLoad = declaredInterlaceRoutesSoftware ? airPlayVideoReceiver : nil
        if !options.transcodesVideoForAirPlayReceiver,
           VideoRoutingPolicy.declaredInterlaceYieldsToAirPlayReceiver(
               declaredInterlaceRoutesSoftware: declaredInterlaceRoutesSoftware,
               airPlayVideoReceiver: airPlayVideoReceiver
           ) {
            useSoftwarePath = false
            requiresDeinterlaceWarmup = false
            EngineLog.emitLazy("[AirPlay] AE#1070 interlaced H.264 with a video receiver on the wireless route: taking the native route so the receiver gets the picture, without this device's deinterlacer", category: .engine)
        }
        if useSoftwarePath, probeOpened, !options.isLive, probe.isSourceSeekable,
           videoIdx >= 0, !multiviewCarriage,
           VideoRoutingPolicy.routesSoftwareForDeclaredInterlace(
               codecID: detectedCodecID, fieldOrder: detectedFieldOrder, spsIndicatesInterlaced: spsIndicatesInterlaced
           ) {
            let verdict = await BlockingWork.detached(priority: .userInitiated) { [probe] () -> InterlaceProbe.Verdict in
                let verdict = InterlaceProbe.run(demuxer: probe, streamIndex: videoIdx)
                guard probe.seekBounded(to: 0, timeout: Self.probeRewindSeekTimeout) else {
                    return InterlaceProbe.Verdict.inconclusive(reason: "source did not rewind")
                }
                return verdict
            }.value
            try cleanupSupersededProbe(probe, gen: gen)
            if InterlaceProbe.refutesDeclaredInterlace(verdict) {
                useSoftwarePath = false
                requiresDeinterlaceWarmup = false
                frameSampleRefutesInterlace = true
                interlaceRouteReceiverAtLoad = nil
                EngineLog.emitLazy("[AetherEngine] declared interlaced (fieldOrder=\(detectedFieldOrder.rawValue)) but \(verdict); the deinterlacer would never engage, routing native for HW decode (#232)", category: .engine)
            } else {
                EngineLog.emitLazy("[AetherEngine] declared interlaced and the frame sample agrees (\(verdict)); keeping the software deinterlace path (#232)", category: .engine)
            }
        }
        sourceVideoScan = VideoScan.resolve(
            codecID: detectedCodecID, fieldOrder: detectedFieldOrder,
            spsIndicatesInterlaced: spsIndicatesInterlaced, frameSampleRefutesInterlace: frameSampleRefutesInterlace)

        // Undecodable-format gate (#2, #176): uses off-MainActor VTCapabilityProbe result computed in probeTask.
        if !useSoftwarePath, probeOpened,
           VideoRoutingPolicy.consultsUndecodableFormatGate(codecID: detectedCodecID, isLive: options.isLive),
           let vStream = probe.stream(at: videoIdx), let codecpar = vStream.pointee.codecpar {
            let dvProfile = detectedDVProfileNum
            let gateDVProfile = presentsDolbyVisionBaseLayer ? nil : (correctedDVProfile ?? dvProfile)
            let h264AheadOfProbe = probeOutput?.h264AheadOfProbe ?? false
            let exemptProfile5 = detectedCodecID == AV_CODEC_ID_HEVC
                && VideoRoutingPolicy.hevcDolbyVisionHasIPTBase(gateDVProfile)
            if vtKeepsNativeAnswer == nil, !h264AheadOfProbe, !exemptProfile5 {
                vtKeepsNativeAnswer = (await Self.probeVTRoutingVerdictOffMain(probe: probe, videoIndex: videoIdx))?.keepsNative
                try cleanupSupersededProbe(probe, gen: gen)
            }
            var keepsNative = vtKeepsNativeAnswer ?? true
            var routesSoftware = VideoRoutingPolicy.forcesSoftwareForUndecodableFormat(
                codecID: detectedCodecID, dvProfile: gateDVProfile, h264Profile: codecpar.pointee.profile,
                pixelFormat: codecpar.pointee.format, canHardwareDecode: { keepsNative })
            // AE#348: re-ask off-main after panel settles if a refusal happened mid-switch.
            if routesSoftware, !h264AheadOfProbe, !panelRoutingSettled {
                try await settlePanelRouting(ownsProbe: true)
                keepsNative = (await Self.probeVTRoutingVerdictOffMain(probe: probe, videoIndex: videoIdx))?.keepsNative ?? true
                try cleanupSupersededProbe(probe, gen: gen)
                routesSoftware = VideoRoutingPolicy.forcesSoftwareForUndecodableFormat(
                    codecID: detectedCodecID, dvProfile: gateDVProfile, h264Profile: codecpar.pointee.profile,
                    pixelFormat: codecpar.pointee.format, canHardwareDecode: { keepsNative })
            }
            if routesSoftware, h264AheadOfProbe {
                useSoftwarePath = true
                EngineLog.emitLazy("[AetherEngine] H.264 profile=\(codecpar.pointee.profile) is 4:2:2 or 4:4:4, which the native path on tvOS shows only after a long wait; routing to the software path", category: .engine)
            } else if routesSoftware {
                useSoftwarePath = true
                EngineLog.emitLazy("[AetherEngine] codec=\(detectedCodecID.rawValue) not hardware-decodable by VideoToolbox; routing to the software path so it plays instead of a black screen (#2)", category: .engine)
            } else if detectedCodecID == AV_CODEC_ID_HEVC, VideoRoutingPolicy.hevcDolbyVisionHasIPTBase(dvProfile) {
                EngineLog.emitLazy("[AetherEngine] DV Profile \(dvProfile ?? 5): VT probe skipped, native dvh1 path is the only correct decode (#176)", category: .engine)
            }
        }

        if probeOpened, VideoRoutingPolicy.promotesForwardOnlySourceToSequential(
            isSourceSeekable: probe.isSourceSeekable, isLive: options.isLive,
            declaredSequential: options.sequentialOrigin, isCustomSource: isCustomSource,
            routedSoftware: useSoftwarePath, preferred: options.preferredDecodePath,
            containerDurationSeconds: probe.duration
        ) {
            options.sequentialOrigin = true
            options.declaredDurationSeconds = probe.duration
            loadedOptions.sequentialOrigin = true
            loadedOptions.declaredDurationSeconds = probe.duration
            isSequentialOrigin = true
            EngineLog.emitLazy("[AetherEngine] forward-only source with a container duration of \(String(format: "%.1f", probe.duration))s: serving it as a sequential origin", category: .engine)
        }
        if !probe.isSourceSeekable && !options.isLive {
            if options.sequentialOrigin {
                if !useSoftwarePath {
                    EngineLog.emitLazy("[AetherEngine] sequential origin keeps the native path (linear read, declared duration, seeks only inside the resident tail)", category: .engine)
                }
            } else {
                useSoftwarePath = true
                EngineLog.emitLazy("[AetherEngine] source is forward-only, forcing software path", category: .engine)
            }
        }
        if options.preferredDecodePath == .software {
            EngineLog.emitLazy(
                useSoftwarePath
                    ? "[AetherEngine] #461: host asked for the software path; the routing had already chosen it"
                    : "[AetherEngine] #461: host asked for the software path, overriding the native route",
                category: .engine)
        }
        useSoftwarePath = VideoRoutingPolicy.usesSoftwarePath(
            routedSoftware: useSoftwarePath, preferred: options.preferredDecodePath)

        let demuxedAudioLive = SessionOptionCorrection.isDemuxedAudioLive(
            isLive: options.isLive,
            hasCompanionAudioReader: (customReader as? LiveIngestSourceInfo)?.companionAudioReader != nil)
        let upscaleDecision = !options.upscalesLowResolutionVideo && !options.upscalesFullHDVideo
            ? UpscaleRouteDecision.notTaken(.preferenceOff)
            : upscaleRouteDecision(
                options: options, videoStream: probeOpened ? probe.stream(at: videoIdx) : nil,
                dvProfile: detectedDVProfileNum, wirelessAirPlayRoute: wirelessAirPlayRoute,
                demuxedAudioLive: demuxedAudioLive, outputFrameRate: inverseTelecine ? presentationRate : nil)
        if let line = upscaleDecision.logLine { EngineLog.emitLazy(line, category: .engine) }
        sourceUpscalePlan = upscaleDecision.plan
        sourceSoftwareOnlyForUpscale = sourceUpscalePlan != nil && !useSoftwarePath
        if sourceUpscalePlan != nil { useSoftwarePath = true }

        if !panelRoutingSettled, Self.videoProcessingSettlesPanelFirst(
            processingOn: options.videoProcessing != nil, effectiveFormat: effectiveFormat
        ) {
            try await settlePanelRouting(ownsProbe: true)
        }
        let processingDecision = options.videoProcessing == nil
            ? VideoProcessingRouteDecision.notTaken(.preferenceOff)
            : videoProcessingRouteDecision(
                options: options, videoStream: probeOpened ? probe.stream(at: videoIdx) : nil,
                dvProfile: detectedDVProfileNum,
                displayTakesHDR10: Self.videoProcessingDisplayTakesHDR10(
                    effectiveFormat: effectiveFormat, panelRoutingSettled: panelRoutingSettled,
                    routingPanelHDR: routingPanelHDR),
                wirelessAirPlayRoute: wirelessAirPlayRoute, demuxedAudioLive: demuxedAudioLive)
        if let line = processingDecision.logLine { EngineLog.emitLazy(line, category: .engine) }
        sourceVideoProcessingPlan = processingDecision.plan
        sourceSoftwareOnlyForVideoProcessing = sourceVideoProcessingPlan != nil && !useSoftwarePath
        if sourceVideoProcessingPlan != nil { useSoftwarePath = true }

        var videoTranscodeCodec: VideoTranscodeCodec? = nil
        transcodeRouteReceiverAtLoad = nil
        if options.transcodesVideoForAirPlayReceiver, probeOpened,
           let vStream = probe.stream(at: videoIdx), let cp = vStream.pointee.codecpar {
            let receiverHoldsRoute = airPlayVideoReceiver || Self.forceAirPlayTranscodeRouteForTesting
            let receiverUID = Self.currentAirPlayReceiverUID()
            let cannotRepresent = detectedDVProfileNum.flatMap { profile -> Bool? in
                detectedDVBLCompatIDNum.map { compat -> Bool in
                    VideoRoutingPolicy.softwarePathCannotRepresent(
                        codecID: detectedCodecID, dvProfile: correctedDVProfile ?? profile,
                        dvBlCompatID: compat, presentsDolbyVisionBaseLayer: presentsDolbyVisionBaseLayer)
                }
            } ?? false
            let transcodeSource = AirPlayTranscodeDecision.Source(
                codecpar: cp, routedSoftware: useSoftwarePath, isLive: options.isLive,
                isSeekable: probe.isSourceSeekable, hostAskedForSoftware: options.preferredDecodePath == .software,
                softwareOnlyStage: dualLayerDecision.isTaken || multiviewCarriage || containerStereoType != nil
                    || sourceUpscalePlan != nil || sourceVideoProcessingPlan != nil,
                softwareCannotRepresent: cannotRepresent)
            let decision = AirPlayTranscodeDecision.decide(
                enabled: true, source: transcodeSource,
                refusals: receiverUID.flatMap { airPlayReceiversRefusingTranscode[$0] }?.refusals(at: Self.monotonicSeconds()) ?? .init(),
                hardwareEncoder: { codec -> Bool in
                    guard receiverHoldsRoute else { return true }
                    return VideoTranscoder.hardwareEncoderAccepts(VideoTranscoder.Configuration(
                        codec: codec, source: cp, frameRate: detectedRate,
                        deinterlace: DeinterlaceConfig(mode: options.deinterlaceMode, fieldRate: options.deinterlaceFieldRate)))
                })
            if decision.codec != nil { transcodeRouteReceiverAtLoad = receiverHoldsRoute }
            if receiverHoldsRoute {
                if let line = decision.logLine { EngineLog.emitLazy(line, category: .engine) }
                if let codec = decision.codec {
                    videoTranscodeCodec = codec
                    useSoftwarePath = false
                    requiresDeinterlaceWarmup = false
                }
            }
        }
        if options.transcodesVideoForAirPlayReceiver, videoTranscodeCodec == nil, useSoftwarePath,
           options.preferredDecodePath != .software, sourceUpscalePlan == nil, sourceVideoProcessingPlan == nil,
           VideoRoutingPolicy.declaredInterlaceYieldsToAirPlayReceiver(
               declaredInterlaceRoutesSoftware: declaredInterlaceRoutesSoftware && !frameSampleRefutesInterlace,
               airPlayVideoReceiver: airPlayVideoReceiver
           ) {
            useSoftwarePath = false
            requiresDeinterlaceWarmup = false
            EngineLog.emitLazy("[AirPlay] AE#1070 interlaced H.264 with a video receiver on the wireless route: taking the native route so the receiver gets the picture, without this device's deinterlacer", category: .engine)
        }
        sessionVideoTranscodeCodec = videoTranscodeCodec
        if Self.forceSoftwarePathForTesting {
            useSoftwarePath = true
            EngineLog.emitLazy("[AetherEngine] TEST override: forcing software path", category: .engine)
        }
        EngineLog.emitLazy("[AetherEngine] dispatch: codec=\(detectedCodecID.rawValue) → \(useSoftwarePath ? "software" : "native")\(videoTranscodeCodec.map { " (transcoded to \($0.rawValue))" } ?? "")", category: .engine)
        recordStartupCheckpoint(.routed, generation: startupGen)

        if useSoftwarePath, probeOpened, let dvProfile = detectedDVProfileNum, let dvBLCompat = detectedDVBLCompatIDNum,
           VideoRoutingPolicy.softwarePathCannotRepresent(
               codecID: detectedCodecID, dvProfile: correctedDVProfile ?? dvProfile,
               dvBlCompatID: dvBLCompat, presentsDolbyVisionBaseLayer: presentsDolbyVisionBaseLayer
           ) {
            closeFailedLoadLiveIngest()
            closeProbeDetached(probe)
            let profileLabel = detectedCodecID == AV_CODEC_ID_AV1 ? "10.0" : "5"
            EngineLog.emitLazy("[AetherEngine] DV Profile \(profileLabel) routed to the software path; IPT-PQ-c2 has no compatible base layer and would render green/purple, failing fast (#176)", category: .engine)
            publishError(.dolbyVisionRequiresHardware, "Dolby Vision Profile \(profileLabel) requires a hardware playback path on this device")
            throw AetherEngineError.dolbyVisionUnplayableOnSoftwarePath(profile: profileLabel)
        }
        if useSoftwarePath, options.isLive,
           (customReader as? LiveIngestSourceInfo)?.companionAudioReader != nil,
           probe.audioStreamIndex < 0, probe.firstAudioStreamIndexByType < 0 {
            closeFailedLoadLiveIngest()
            closeProbeDetached(probe)
            EngineLog.emitLazy("[AetherEngine] demuxed-audio live source routed to the software path (codec=\(detectedCodecID.rawValue)); side-audio merge is native-only, failing fast", category: .engine)
            publishError(.demuxedAudioLiveUnsupported, "Demuxed-audio live source not supported on this codec path")
            throw HLSIngestError.demuxedAudioNotSupported
        }

        do {
            if useSoftwarePath {
                (customReader as? LiveIngestSourceInfo)?.companionAudioReader?.close()
                if !panelRoutingSettled { try await settlePanelRouting(ownsProbe: true) }
                if nativeHost != nil {
                    nativeHost?.tearDown()
                    nativeHost = nil
                    currentAVPlayer = nil
                }
                try await loadSoftware(
                    url: url, sourceHTTPHeaders: options.httpHeaders, startPosition: startPosition,
                    audioSourceStreamIndex: selectedAudio, isLive: options.isLive,
                    dvrWindowSeconds: options.dvrWindowSeconds, preopenedDemuxer: probeOpened ? probe : nil,
                    requiresDeinterlaceWarmup: requiresDeinterlaceWarmup, inverseTelecine: inverseTelecine,
                    autostarts: Self.loadPerformsAutostart(options), generation: gen, elType: elType,
                    audioOutputWaitsForPlayGate: true)
                playbackBackend = .software
                lastRequiresDeinterlaceWarmup = requiresDeinterlaceWarmup
                lastInverseTelecine = inverseTelecine
                if Self.isWirelessAirPlayRoute() {
                    EngineLog.emitLazy("[AetherEngine] AE#550: software path with a wireless receiver on the audio route; the sound goes to the receiver and the picture stays on this device (screen mirroring is what carries it)", category: .engine)
                }
                activeVideoDecoder = Self.videoDecoderLabel(
                    codecID: detectedCodecID, isSoftware: !(softwareHost?.usesHardwareVideoDecoder ?? false))
                activeAudioDecoder = Self.softwareAudioDecoderLabel(
                    audioTracks: probedAudioTracks, activeIndex: softwareHost?.audioStreamIndex ?? -1,
                    route: softwareHost?.audioRoute ?? .pcm)
                presentCurrentLayer()
                let playGateEntry = DispatchTime.now()
                await awaitingDisplaySwitch(generation: gen) {
                    await displayCriteria.waitForSwitch(
                        startGrace: Self.playGateGrace(
                            criteriaUnchanged: criteriaUnchanged,
                            criteriaWrittenBeforeLoad: !options.awaitsInboundCriteriaWrite,
                            formatKnown: probeOpened, effectiveFormat: effectiveFormat,
                            noWriterExpected: options.sharedOutputRole == .secondary || options.awaitsInboundCriteriaWrite),
                        settleCap: options.isLive ? .standard : .awaitObservedEnd,
                        creditElapsedSinceWrite: options.creditsElapsedLoadTimeAgainstBriefPlayGate,
                        isCurrent: { self.loadGeneration == gen })
                }
                try checkLoadCurrent(gen)
                await startSoftwareAudioOutputAfterPlayGate(
                    audioSourceStreamIndex: selectedAudio,
                    gateHeldMs: Int((DispatchTime.now().uptimeNanoseconds - playGateEntry.uptimeNanoseconds) / 1_000_000))
                try checkLoadCurrent(gen)
                followAtmosOutput()
                if Self.loadPerformsAutostart(options) {
                    softwareHost?.play()
                    state = .playing
                } else {
                    softwareHost?.pause()
                }
                finishStartedSession(gen: gen, backend: "software", contentRate: presentationRate, requestedRate: snappedRate,
                                     effectiveFormat: effectiveFormat, panelPresentedHDRAtLoad: panelHDRAfterHandshake,
                                     autostarts: Self.loadPerformsAutostart(options))
            } else {
                // Sodalite#245: non-consuming head peek shares buffered head packets (zero rewind).
                var forcedDVYieldsToHDR10Plus = false
                if probeOpened, videoIdx >= 0,
                   ForcedDolbyVisionHDR10Plus.scansHead(
                       forceDolbyVisionOnNonDVDisplay: options.forceDolbyVisionOnNonDVDisplay,
                       preferHDR10Plus: options.preferHDR10PlusOverForcedDolbyVision,
                       displayTakesDolbyVision: sessionDisplayCaps.supportsDolbyVision,
                       dolbyVisionHandling: sessionDVHandling, codecID: detectedCodecID,
                       dvProfile: detectedDVProfileNum, dvBLCompatID: detectedDVBLCompatIDNum,
                       isLive: options.isLive, isSourceSeekable: probe.isSourceSeekable,
                       hdr10PlusHandling: options.hdr10PlusHandling
                   ) {
                    let found = await BlockingWork.detached(priority: .userInitiated) { [probe] () -> Bool in
                        guard let stream = probe.stream(at: videoIdx), let cp = stream.pointee.codecpar else { return false }
                        let cpPtr = UnsafePointer(cp)
                        return Self.peekVideoHead(
                            demuxer: probe, streamIndex: videoIdx, packetBudget: ForcedDolbyVisionHDR10Plus.headPacketBudget
                        ) { HDR10PlusMetadataScan.packetCarriesHDR10Plus($0, codecParameters: cpPtr) ? true : nil } ?? false
                    }.value
                    try cleanupSupersededProbe(probe, gen: gen)
                    EngineLog.emitLazy("[AetherEngine] Sodalite#245 HDR10+ head scan: \(found ? "found, the forced Dolby Vision route yields" : "none, forced route stands")", category: .engine)
                    if found { sourceCarriesHDR10PlusMetadata = true }
                    forcedDVYieldsToHDR10Plus = ForcedDolbyVisionHDR10Plus.yieldsToHDR10Plus(
                        preferHDR10Plus: options.preferHDR10PlusOverForcedDolbyVision,
                        sourceCarriesHDR10Plus: found, hdr10PlusHandling: options.hdr10PlusHandling)
                }
                try await loadNative(
                    url: url, sourceHTTPHeaders: options.httpHeaders, startPosition: startPosition,
                    audioSourceStreamIndex: selectedAudio, keepDvh1TagWithoutDV: options.keepDvh1TagWithoutDV,
                    forceDolbyVisionOnNonDVDisplay: options.forceDolbyVisionOnNonDVDisplay,
                    forcedDolbyVisionYieldsToHDR10Plus: forcedDVYieldsToHDR10Plus,
                    dolbyVisionHandling: sessionDVHandling, dolbyVisionRPUProfile: detectedDVRPUProfile,
                    measuredFrameRate: measuredFrameRate, matchContentEnabled: options.matchContentEnabled,
                    panelIsInHDRMode: routingPanelHDR, sessionDisplayCaps: sessionDisplayCaps,
                    audioBridgeMode: options.audioBridgeMode, isLive: options.isLive,
                    dvrWindowSeconds: options.dvrWindowSeconds, liveRejoin: options.isLiveRejoin,
                    preopenedDemuxer: probeOpened ? probe : nil, videoTranscode: videoTranscodeCodec,
                    autostarts: Self.loadPerformsAutostart(options), generation: gen,
                    resolvePanelRouting: panelRoutingSettled ? nil : { () async throws -> Bool in
                        try await settlePanelRouting(ownsProbe: false)
                        return routingPanelHDR
                    },
                    panelPresentsHDR: Self.felGatePanelPresentsHDR(
                        labelPresentsHDR: panelRoutingSettled && panelHDRAfterHandshake,
                        hdrWriteEngagesPanel: displayCriteria.hdrWriteExpectedToEngagePanel(),
                        engineWritesHDRCriteria: options.engineWritesDisplayCriteria && effectiveFormat != .sdr,
                        panelRefusedHDRMaster: Self.panelRefusedHDRMaster))
                playbackBackend = .native
                lastRequiresDeinterlaceWarmup = requiresDeinterlaceWarmup
                lastInverseTelecine = false
                activeVideoDecoder = Self.videoDecoderLabel(codecID: detectedCodecID, isSoftware: false)
                activeAudioDecoder = nativeVideoSession?.servedAudioPipelineDescription
                syncPublishedAudioStateFromNativeSession()
                presentCurrentLayer()
                let playGateEntry = DispatchTime.now()
                await awaitingDisplaySwitch(generation: gen) {
                    await displayCriteria.waitForSwitch(
                        startGrace: Self.playGateGrace(
                            criteriaUnchanged: criteriaUnchanged,
                            criteriaWrittenBeforeLoad: !options.awaitsInboundCriteriaWrite,
                            formatKnown: probeOpened, effectiveFormat: effectiveFormat,
                            noWriterExpected: options.sharedOutputRole == .secondary),
                        settleCap: options.isLive ? .standard : .awaitObservedEnd,
                        creditElapsedSinceWrite: options.creditsElapsedLoadTimeAgainstBriefPlayGate,
                        isCurrent: { self.loadGeneration == gen })
                }
                try checkLoadCurrent(gen)
                await activateNativeAudioSession(
                    "after the play gate, held \(Int((DispatchTime.now().uptimeNanoseconds - playGateEntry.uptimeNanoseconds) / 1_000_000))ms")
                try checkLoadCurrent(gen)
                if masterReoffer == .due {
                    masterReoffer = .spent
                    if let host = nativeHost, let masterURL = nativeVideoSession?.masterPlaylistURL {
                        host.swapItem(url: gateItemURL(masterURL), startPosition: host.mountedStartPosition,
                                      skipInitialSeek: host.mountedStartPosition == nil)
                    }
                }
                if Self.loadPerformsAutostart(options) {
                    if didSwitchPanel || airPlayServedMasterToReceiver, let session = nativeVideoSession,
                       session.servingMasterPlaylist, !options.isLive {
                        try await runStartupReadinessGate(session: session, position: startPosition ?? 0, gen: gen)
                    } else {
                        nativeHost?.play()
                    }
                    state = .playing
                    armAirPlayProgressWatchdog(gen: gen, position: startPosition ?? 0)
                }
                armAirPlayTranscodeWatchdog(gen: gen)
                finishStartedSession(gen: gen, backend: "native", contentRate: presentationRate, requestedRate: snappedRate,
                                     effectiveFormat: effectiveFormat, panelPresentedHDRAtLoad: panelHDRAfterHandshake,
                                     autostarts: Self.loadPerformsAutostart(options))
                escalateH264HDRMediaPlaylistIfDue(code: masterRefusalCode, expectedGeneration: gen)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if loadGeneration != gen { throw CancellationError() }
            if RemoteHLSMediaSelection.shouldReroute(failure: error, isCustomSource: isCustomSource),
               case .url(let hlsURL) = source, loadGeneration == gen {
                return try await rerouteVODHLS(
                    url: hlsURL, startPosition: startPosition, audioSourceStreamIndex: audioSourceStreamIndex,
                    discTitleID: discTitleID, gen: gen, startupGen: startupGen,
                    evidence: "second open confirmed finite HEVC-in-MPEG-TS HLS", viaLoad: true)
            }
            closeFailedLoadLiveIngest()
            publishLoadFailure(error)
            throw error
        }

        applyPreferredSubtitleSelection(startAnchor: startPosition, sourceDuration: sourceProbe?.durationSeconds)
        startAtmosConfirmation()
        startDeferredAttachmentRead()
        return sourceProbe
    }

    // MARK: - Transport

    private var activeTransportHost: (any TransportControllable)? {
        if audioAVPlayerActive, let host = audioAVPlayerHost { return host }
        if let host = audioHost { return host }
        if let host = softwareHost { return host }
        return nativeHost
    }

    public func play() {
        recordTransportDuringRebuild(playing: true)
        if deferPlayForInterruption() { return }
        if Self.playWaitsForLoad(state: state, loadInFlight: loadInFlight,
                                 sessionPreservingReload: sessionPreservingReloadInFlight) {
            if !playRequestedDuringLoad {
                playRequestedDuringLoad = true
                EngineLog.emitLazy("[AetherEngine] play() during the load (state=\(state)): held until the load returns (AE#1117)", category: .engine)
            }
            return
        }
        if Self.shouldRewindBeforePlay(state: state, currentTime: currentTime, duration: duration,
                                       isLive: isLive, sourceIsForwardOnly: sourceIsForwardOnly) {
            let generation = loadGeneration
            Task { @MainActor [weak self] in
                await self?.seek(to: 0)
                guard let self, self.loadGeneration == generation else { return }
                self.resumeTransport()
            }
            return
        }
        resumeTransport()
    }

    private func resumeTransport() {
        activeTransportHost?.play()
        setPlayIntentMirror(true)
        if state == .paused || state == .loading { state = .playing }
        if let softwareHost { isBuffering = state == .playing && softwareHost.isRebuffering }
        atmosOutputActivator?.refresh()
        clampLiveResumeIfBehindWindow()
    }

    public func pause() {
        recordTransportDuringRebuild(playing: false)
        resumeAfterInterruption = false
        playDeferredByInterruption = false
        playRequestedDuringLoad = false
        userPauseCount &+= 1
        activeTransportHost?.pause()
        setPlayIntentMirror(false)
        isBuffering = false
        if state == .playing { state = .paused } else { requestBackgroundDecision(.paused) }
    }

    public func togglePlayPause() {
        switch state {
        case .playing, .paused, .loading: break
        default: return
        }
        let isPlaying: Bool
        if let nativeHost, !audioAVPlayerActive && audioHost == nil && softwareHost == nil {
            isPlaying = nativeHost.isEffectivelyPlaying
        } else {
            isPlaying = (state == .playing)
        }
        if playRequestedDuringLoad,
           Self.playWaitsForLoad(state: state, loadInFlight: loadInFlight,
                                 sessionPreservingReload: sessionPreservingReloadInFlight) {
            pause()
            return
        }
        if isPlaying { pause() } else { play() }
    }

    /// Tear down and reload from the current position (e.g. after background return on tvOS).
    public func reloadAtCurrentPosition() async throws {
        endRecordingIfRunning(reason: .sourceReset)
        let resumesTornDownSession = backgroundTeardownSelection != nil
        let selection = consumeReloadSelection()
        if !resumesTornDownSession { setLoadedAutoplay(sessionRebuildResumesPlaying) }
        if isCustomSource {
            guard customSourceIsSeekable, let placeholderURL = loadedURL else {
                let refusal: SessionReloadRefusal = loadedURL == nil ? .noActiveSession : .customSourceNotSeekable
                EngineLog.emitLazy("[AetherEngine] #526 reload at current position refused: \(refusal). A session on a forward-only custom source has no position to reopen at; a live host's answer to this is to tune again, not to wait for a rebuild that cannot come", category: .session)
                throw AetherEngineError.sessionNotReloadable(refusal)
            }
            let reloadGeneration = loadGeneration &+ 1
            let failure = await reloadWithAudioOverride(
                url: placeholderURL, audioStreamIndex: selection.audioTrackIndex.map { Int32($0) },
                expectedGeneration: loadGeneration, discTitleIDOverride: selection.discTitleID,
                resumePlaying: loadedOptions.autoplay,
                restoredDeinterlaceWarmupDecision: selection.requiresDeinterlaceWarmup,
                restoredInverseTelecine: selection.inverseTelecine)
            if let failure { throw failure }
            if loadGeneration != reloadGeneration { throw CancellationError() }
            if resumesTornDownSession {
                restoreSubtitleSelection(from: selection.subtitles, resumeAnchor: nil)
            }
            return
        }
        guard let url = loadedURL else { return }
        let pos = positionForSessionRebuild
        let titleID = selection.discTitleID
        let audioToRestore = selection.audioTrackIndex
        let carryover = selection.subtitles
        let previousSelectionCarry = beginNativeSubtitleSelectionCarry(carryover.nativeReapplyOrdinal)
        defer { endNativeSubtitleSelectionCarry(restoring: previousSelectionCarry) }
        let wasPreservingSession = sessionPreservingReloadInFlight
        sessionPreservingReloadInFlight = true
        defer {
            sessionPreservingReloadInFlight = wasPreservingSession
            nextLoadKeepsDynamicRange = false
            if AetherEngine.rebuildOwnsHeldExternalPlaybackEdge(wasAlreadyRebuilding: wasPreservingSession) {
                reconcileExternalPlaybackAfterReload()
            }
        }
        let resume: Double? = LiveReloadPolicy.resumePosition(isLive: loadedOptions.isLive, currentTime: pos)
        var options = loadedOptions
        options.isLiveRejoin = options.isLive
        options.subtitleSessionCarryover = carryover
        options.inverseTelecineCarryover = selection.inverseTelecine
        let reopenURL = urlForLiveReopen(of: url, site: "reload at current position")
        rebuildEnteringLoad = true
        defer { rebuildEnteringLoad = false }
        try await load(url: reopenURL, startPosition: resume, options: options,
                       audioSourceStreamIndex: audioToRestore.map { Int32($0) }, discTitleID: titleID)
        if let intent = transportIntentUnderReconstruction, intent != options.autoplay {
            if intent { play() } else { pause() }
        }
        restoreSubtitleSelection(from: carryover, resumeAnchor: resume)
        if options.isLive, !options.nativeRemoteHLS, playbackBackend == .native {
            armLiveReloadWatchdog(generation: loadGeneration)
        }
    }

    public func seek(to seconds: Double) async { await seek(to: seconds, exact: false) }

    /// Seek to `seconds`; `exact: true` decodes up to the exact target even on keyframe-snapped software AV1.
    public func seek(to seconds: Double, exact: Bool) async {
        guard seconds.isFinite else {
            EngineLog.emitLazy("[AetherEngine] seek(to:\(seconds)) ignored: not a finite position", category: .engine)
            return
        }
        await seek(to: seconds, origin: .host, exact: exact)
    }

    /// Seek near `seconds`: the native route may land on a picture up to `tolerance` seconds away that needs
    /// no decode run-up. The clock publishes where it landed. Other routes and live sessions seek as usual.
    public func seek(to seconds: Double, tolerance: Double) async {
        guard seconds.isFinite else {
            EngineLog.emitLazy("[AetherEngine] seek(to:\(seconds)) ignored: not a finite position", category: .engine)
            return
        }
        await seek(to: seconds, origin: .host, tolerance: Self.clampedSeekTolerance(tolerance))
    }

    nonisolated static let maximumSeekToleranceSeconds = 2.0
    nonisolated static func clampedSeekTolerance(_ value: Double) -> Double {
        value.isFinite ? min(max(0, value), maximumSeekToleranceSeconds) : 0
    }

    nonisolated static func validateTimelineOrigin(_ options: LoadOptions, isCustomSource: Bool) throws {
        guard options.effectiveTimelineOrigin != nil else { return }
        if isCustomSource || !options.nativeRemoteHLS || options.isLive { throw AetherEngineError.timelineOriginNeedsRemoteHLS }
    }
    nonisolated static func timelineGapTarget(seekTo target: Double, origin: Double?) -> Double? {
        guard let origin, target < origin - 0.05 else { return nil }
        return target
    }
    nonisolated static func timelineSeekLanding(_ target: Double, origin: Double, duration: Double) -> Double {
        let start = max(target, origin)
        return duration > 0 ? min(start, duration) : start
    }
    nonisolated static func timelineMountStart(_ startPosition: Double?, origin: Double?) -> Double? {
        origin.map { max(startPosition ?? 0, $0) } ?? startPosition
    }
    nonisolated static func vodItemSeekTarget(sourceSeconds: Double, playlistShift: Double) -> Double { max(0, sourceSeconds - playlistShift) }
    nonisolated static func sequentialSeekStaysResident(
        target: Double, sequentialOrigin: Bool, loopbackSession: Bool, residentRanges: [ClosedRange<Double>]
    ) -> Bool {
        guard sequentialOrigin, loopbackSession, target.isFinite,
              let frontier = residentRanges.max(by: { $0.upperBound < $1.upperBound }) else { return false }
        return frontier.contains(target)
    }

    private func stashDeferredSeek(
        seconds: Double, origin: SeekOrigin, exact: Bool, departure: Double?, clampUpper: Bool, logReason: String
    ) {
        pendingPreReadySeek = PendingPreReadySeek(seconds: seconds, origin: origin, exact: exact, departure: departure)
        clock.currentTime = (clampUpper || duration > 0) ? max(0, min(seconds, duration)) : max(0, seconds)
        EngineLog.emitLazy("[AetherEngine] seek(to:\(String(format: "%.2f", seconds))) \(logReason)", category: .engine)
        beginDeferredSeek(target: clock.currentTime, departure: departure)
    }

    private func relinquishDeferredSeekClock(fallbackSourceTime: Bool) {
        let wasDeferred = seekState.deferred.inFlight
        endDeferredSeek(.superseded)
        guard wasDeferred else { return }
        if let host = nativeHost {
            clock.currentTime = displaySeconds(forPlaylistSeconds: host.currentTime)
        } else if fallbackSourceTime {
            clock.currentTime = PresentationAxis.display(sourcePTS: clock.sourceTime, origin: sourcePresentationOrigin)
        }
    }

    func seek(
        to seconds: Double, origin: SeekOrigin, exact: Bool = false, departure: Double? = nil, tolerance: Double = 0
    ) async {
        let asked = departure ?? currentTime
        let departure: Double? = origin == .liveRejoin || !asked.isFinite ? nil : asked
        let eventOrigin = origin.eventOrigin
        // .ended is terminal by contract: seek is a no-op there; replay is a reload.
        switch state {
        case .idle, .ended, .error:
            EngineLog.emitLazy("[AetherEngine] seek(to:\(seconds)) ignored: no active session (state=\(state))", category: .engine)
            emitSeekRejected(.noActiveSession, target: seconds, origin: eventOrigin, departure: departure)
            return
        case .loading:
            if let gap = Self.timelineGapTarget(seekTo: seconds, origin: loadedOptions.effectiveTimelineOrigin) {
                EngineLog.emitLazy("[AetherEngine] seek(to:\(String(format: "%.2f", gap))) is before the timeline origin; reported, not performed (during load)", category: .engine)
                if let stashed = pendingPreReadySeek {
                    pendingPreReadySeek = nil
                    if let back = positionUnderReconstruction ?? stashed.departure { clock.currentTime = back }
                }
                endDeferredSeek(.superseded)
                emitSeekRejected(.beforeTimelineOrigin, target: seconds, origin: eventOrigin, departure: departure)
                timelineGapSeek.send(gap)
                return
            }
            stashDeferredSeek(seconds: seconds, origin: origin, exact: exact, departure: departure,
                              clampUpper: false, logReason: "stashed during load; will replay when the session settles (#178)")
            return
        default:
            break
        }
        if let gap = Self.timelineGapTarget(seekTo: seconds, origin: loadedOptions.effectiveTimelineOrigin) {
            EngineLog.emitLazy("[AetherEngine] seek(to:\(String(format: "%.2f", gap))) is before the timeline origin; reported, not performed", category: .engine)
            relinquishDeferredSeekClock(fallbackSourceTime: false)
            emitSeekRejected(.beforeTimelineOrigin, target: seconds, origin: eventOrigin, departure: departure)
            timelineGapSeek.send(gap)
            return
        }
        if isLive {
            guard let w = liveWindow, !Self.liveSeekRefusedWithoutDVR(origin: origin, windowSeconds: w.windowSeconds) else {
                EngineLog.emitLazy("[AetherEngine] seek(to:\(seconds)) ignored: live, DVR disabled", category: .engine)
                emitSeekRejected(.liveWithoutDVR, target: seconds, origin: eventOrigin, departure: departure)
                return
            }
        }
        if !isLive, sourceIsForwardOnly,
           !Self.sequentialSeekStaysResident(
               target: seconds, sequentialOrigin: loadedOptions.sequentialOrigin,
               loopbackSession: nativeVideoSession != nil && softwareHost == nil, residentRanges: residentRanges
           ) {
            EngineLog.emitLazy("[AetherEngine] seek(to:\(seconds)) rejected: source is forward-only", category: .engine)
            relinquishDeferredSeekClock(fallbackSourceTime: true)
            emitSeekRejected(.sourceNotSeekable, target: seconds, origin: eventOrigin, departure: departure)
            return
        }
        if Self.shouldDeferHostSeek(
            nativeSessionActive: nativeHost != nil && softwareHost == nil && audioHost == nil && !audioAVPlayerActive,
            isLive: isLive, nativeHostReady: nativeHost?.isReady ?? true
        ) {
            stashDeferredSeek(seconds: seconds, origin: origin, exact: exact, departure: departure,
                              clampUpper: true, logReason: "deferred until item ready (#127)")
            return
        }

        let liveLanding: (sessionTarget: Double, clockTarget: Double)? = isLive
            ? liveWindow.map { window -> (sessionTarget: Double, clockTarget: Double) in
                Self.liveSeekLanding(
                    requested: seconds, window: window, itemEnd: nativeItemSeekableEnd,
                    shift: liveSessionShiftSeconds, axis: liveSessionSeekAxis, origin: origin,
                    residentRange: origin == .liveRejoin || videoRoute == .loopback ? residentLiveRangeSessionSeconds() : nil,
                    itemAxisOffset: liveItemAxisOffsetSeconds,
                    nativePlayedTime: videoRoute == .loopback && window.windowSeconds != nil ? currentTime : nil)
            } : nil
        var target: Double = isLive
            ? (liveLanding?.sessionTarget ?? seconds)
            : loadedOptions.effectiveTimelineOrigin.map { Self.timelineSeekLanding(seconds, origin: $0, duration: duration) }
                ?? max(0, min(seconds, duration))
        if isLive, softwareHost != nil, nativeHost == nil, let window = liveWindow {
            let landing = Self.softwareLiveLanding(
                requested: target, window: window,
                holdbackSeconds: softwareHost?.liveHoldback.landingHoldbackSeconds ?? AudioLookaheadPolicy.rebufferResumeLeadSeconds)
            if landing < target {
                EngineLog.emitLazy("[AetherEngine] #104 SW live landing held \(String(format: "%.2f", target - landing))s back: requested=\(String(format: "%.2f", target))s landing=\(String(format: "%.2f", landing))s edge=\(String(format: "%.2f", window.edgeTime))s, so the ring holds the rebuffer lead instead of the clock waiting for it", category: .engine)
            }
            target = landing
        }
        if isLive, origin == .liveRejoin {
            let resident = residentLiveRangeSessionSeconds()
            let held = abs(target - seconds) < 0.5
            let itemRange = nativeHost.map { host -> String in
                "\(String(format: "%.2f", host.seekableStart + liveSessionShiftSeconds + liveItemAxisOffsetSeconds))..\(String(format: "%.2f", host.seekableEnd + liveSessionShiftSeconds + liveItemAxisOffsetSeconds))s"
            } ?? "no range"
            EngineLog.emitLazy("[AetherEngine] #446 rejoin to \(String(format: "%.2f", seconds))s\(liveWindow?.windowSeconds == nil ? " on a session that advertises no rewind" : ""); the producer holds \(resident.map { "\(String(format: "%.2f", $0.lowerBound))..\(String(format: "%.2f", $0.upperBound))s" } ?? "a range it cannot state") and the item reports \(itemRange), landing at \(String(format: "%.2f", target))s\(held ? ", the place it held" : ", which is as close to it as the cache still reaches")", category: .engine)
        }

        positionUnderReconstruction = nil
        state = .seeking
        let seekGen = advanceSeekGeneration()
        closeSeekTicket(&seekState.deferred.ticket, with: .superseded)
        seekState.deferred.inFlight = false
        seekState.deferred.target = nil
        closeSeekTicket(&seekState.programmatic.ticket, with: .superseded)
        seekState.programmatic.ticket = beginSeekTicket(origin: eventOrigin, target: target, departure: departure)
        setSeekSlot(\.programmatic, inFlight: true, target: target)
        let loadGen = loadGeneration

        if isLive {
            await performLiveSeek(target: target, liveLanding: liveLanding, loadGen: loadGen, seekGen: seekGen)
            return
        }

        nativeVideoSession?.releaseSupersededAuthoritativeRestart()
        var clockTarget = Self.vodItemSeekTarget(
            sourceSeconds: PresentationAxis.source(displayTime: target, origin: sourcePresentationOrigin),
            playlistShift: playlistShiftSeconds)
        let landingIsPlaced = nativeVideoSession != nil && nativeHost != nil
            ? await avPlayerLoadedRanges().contains { clockTarget >= $0.0 && clockTarget <= $0.1 }
            : false
        guard loadGeneration == loadGen, seekState.generation == seekGen else { return }
        nativeVideoSession?.snapAxisAfterSeek(landingItemSeconds: clockTarget, landingIsPlaced: landingIsPlaced)
        if let session = nativeVideoSession, nativeHost != nil {
            verifyAxisAtSeekLanding(session: session, landingItemSeconds: clockTarget)
        }
        clockTarget = await Self.prepareSeekLanding(session: nativeVideoSession, itemSeconds: clockTarget)
        guard loadGeneration == loadGen, seekState.generation == seekGen else { return }

        let nativeOnly = !audioAVPlayerActive && audioHost == nil && softwareHost == nil && nativeHost != nil
        if nativeOnly {
            nativeClockSeconds = clockTarget
            clock.currentTime = target
        }
        if !exact, let host = softwareHost, let landing = host.keyframeLanding(forSession: clockTarget) {
            target += landing - clockTarget
            clockTarget = landing
        }
        var hostReposition: Demuxer.RepositionOutcome = .landed
        if audioAVPlayerActive, let host = audioAVPlayerHost {
            await host.seek(to: clockTarget)
        } else if let host = audioHost {
            hostReposition = await host.seek(to: clockTarget)
        } else if let host = softwareHost {
            let landingSource = host.sourceSeconds(forSession: clockTarget)
            softwareSubtitlePacketStore?.noteHarvestAnchor(.pump, at: landingSource)
            closeOpenEndedSubtitleCues(atSeekFrom: clock.sourceTime, to: landingSource)
            requestSubtitlePrefetchLanding(at: landingSource)
            hostReposition = await host.seek(to: clockTarget)
        } else {
            let shouldFinalize = await awaitNativeSeekWithRecovery(
                target: target, clockTarget: clockTarget, tolerance: tolerance, gen: loadGen, seekGen: seekGen)
            guard shouldFinalize else { return }
        }
        guard loadGeneration == loadGen, seekState.generation == seekGen else { return }
        finalizeSeek(target: target, clockTarget: clockTarget, nativeOnly: nativeOnly, hostReposition: hostReposition)
    }

    private func performLiveSeek(
        target: Double, liveLanding: (sessionTarget: Double, clockTarget: Double)?, loadGen: UInt64, seekGen: UInt64
    ) async {
        if let host = softwareHost, nativeHost == nil {
            EngineLog.emitLazy("[AetherEngine] SW live seek target=\(target)", category: .engine)
            let targetSource = host.sourceSeconds(forSession: target)
            softwareSubtitlePacketStore?.noteHarvestAnchor(.pump, at: targetSource)
            await host.seek(to: target)
            guard loadGeneration == loadGen, seekState.generation == seekGen else { return }
            clock.update(currentTime: target, sourceTime: targetSource)
            state = (softwareHost?.isPlaying ?? true) ? .playing : .paused
            setSeekSlot(\.programmatic, inFlight: false, target: nil)
            closeSeekTicket(&seekState.programmatic.ticket, with: .landed(renderedTime: target))
            return
        }
        let clockTarget = liveLanding?.clockTarget ?? max(0, target - liveSessionShiftSeconds)
        EngineLog.emitLazy("[AetherEngine] live seek target=\(target) clockTarget=\(clockTarget) seekableEnd=\(nativeItemSeekableEnd) sessionShift=\(liveSessionShiftSeconds) sourceShift=\(playlistShiftSeconds) publishedEdge=\(liveWindow?.edgeTime ?? 0)", category: .engine)
        nativeClockSeconds = clockTarget
        clock.currentTime = target
        await nativeHost?.seek(to: clockTarget)
        guard loadGeneration == loadGen, seekState.generation == seekGen else { return }
        nativeClockSeconds = clockTarget
        clock.currentTime = target
        if let nativeHost { reconcileNativeSeekTransport(host: nativeHost, isStarved: false) } else { state = .playing }
        setSeekSlot(\.programmatic, inFlight: false, target: nil)
        closeSeekTicket(&seekState.programmatic.ticket, with: .landed(renderedTime: target))
    }

    /// Bounded native VOD seek wait with progress-island extensions and single producer re-anchor (worst case ~44 s).
    private func awaitNativeSeekWithRecovery(
        target: Double, clockTarget: Double, tolerance: Double = 0, gen: UInt64, seekGen: UInt64
    ) async -> Bool {
        setPendingRecoverySeekTarget(clockTarget)
        refreshNativeBufferedPosition()
        pendingSeekProgressAccum = 0
        let renderedAtSeekStart = nativeHost?.renderedTime ?? 0
        pendingSeekInitialRenderedPosition = renderedAtSeekStart
        lastRenderedForPendingSeek = renderedAtSeekStart
        let seekIsForward = clockTarget >= renderedAtSeekStart
        var deadlineExtensionsUsed = 0
        var lastTargetIslandSeconds: Double? = nil
        var reanchored = false
        var postReanchorWaits = 0
        var landed = await nativeHost?.seek(
            to: clockTarget, deadlineSeconds: Self.nativeSeekReconcileBudgetSeconds, tolerance: tolerance) ?? true
        while !landed {
            guard loadGeneration == gen, seekState.generation == seekGen else { return false }
            guard let host = nativeHost else {
                EngineLog.emitLazy("[AetherEngine] seek deadline expired after native host teardown", category: .engine)
                return false
            }
            guard seekState.programmatic.inFlight else {
                EngineLog.emitLazy("[AetherEngine] seek finalized elsewhere while the deadline loop waited (late landing settled through the rendered-time sink); leaving recovery to it", category: .engine)
                return false
            }
            guard !Task.isCancelled else {
                setSeekSlot(\.programmatic, inFlight: false, target: nil)
                reportSeekStalled()
                reconcileNativeSeekTransport(host: host, isStarved: true)
                EngineLog.emitLazy("[AetherEngine] seek deadline recovery cancelled; holding clock at target \(String(format: "%.2f", target))s without re-anchoring", category: .engine)
                return false
            }
            pendingRecoverySeekDeadlineExpired = true
            let avpReal = host.renderedTime
            if Self.shouldCatchUpDeadlineLanding(renderedTimePublished: host.latestSeekRenderedTimePublished),
               settleRecoveryClockIfRenderedTargetLanded(
                   rendered: avpReal, shift: playlistShiftSeconds, completionRenderedTimePublished: true
               ) {
                nativeClockSeconds = avpReal
                clock.sourceTime = avpReal + playlistShiftSeconds
                setSeekSlot(\.programmatic, inFlight: false, target: nil)
                closeSeekTicket(&seekState.programmatic.ticket, with: .landed(
                    renderedTime: PresentationAxis.display(sourcePTS: avpReal + playlistShiftSeconds, origin: sourcePresentationOrigin)))
                reconcileNativeSeekTransport(host: host, isStarved: false)
                EngineLog.emitLazy("[AetherEngine] seek landed while deadline ownership transferred; reconciled from rendered \(String(format: "%.2f", avpReal))s", category: .engine)
                return false
            }
            if Self.seekLandedAtTarget(rendered: avpReal, target: clockTarget, forward: seekIsForward) {
                EngineLog.emitLazy("[AetherEngine] seek landed at deadline (rendered=\(String(format: "%.2f", avpReal))s target=\(String(format: "%.2f", clockTarget))s \(seekIsForward ? "fwd" : "back")); finalizing without re-seek", category: .engine)
                return true
            }
            let targetBeyondCoverage = nativeVideoSession.map { !$0.producerCoversPlaylistTime(clockTarget) } ?? false
            let bufferSnapshot = await host.seekBufferSnapshot(
                target: clockTarget, excludeAtOrAbove: seekIsForward ? nil : avpReal)
            let targetIsland = bufferSnapshot.targetIsland
            if Self.shouldExtendSeekDeadlineForProgress(
                targetIslandSeconds: targetIsland, previousIslandSeconds: lastTargetIslandSeconds,
                extensionsUsed: deadlineExtensionsUsed, maxExtensions: Self.nativeSeekMaxDeadlineExtensions,
                islandFloor: Self.nativeSeekProgressIslandFloorSeconds, targetBeyondProducerCoverage: targetBeyondCoverage
            ) {
                deadlineExtensionsUsed += 1
                lastTargetIslandSeconds = targetIsland
                nativeClockSeconds = clockTarget
                clock.currentTime = target
                EngineLog.emitLazy("[AetherEngine] seek slow but producer serving target (island=\(String(format: "%.2f", targetIsland))s at target, rendered=\(String(format: "%.2f", avpReal))s buffered=\(String(format: "%.2f", bufferSnapshot.bufferedEnd))s); extending budget \(deadlineExtensionsUsed)/\(Self.nativeSeekMaxDeadlineExtensions)", category: .engine)
                landed = await host.awaitPendingSeekLanding(
                    target: clockTarget, deadlineSeconds: Self.nativeSeekExtensionBudgetSeconds, forward: seekIsForward)
                continue
            }
            lastTargetIslandSeconds = targetIsland
            let wasStarved = seekIsWedged(renderedTime: avpReal, bufferedEnd: bufferSnapshot.bufferedEnd)
            let reason = wasStarved ? "starved"
                : (targetBeyondCoverage ? "old position still buffered, target beyond producer coverage" : "old position still buffered")
            nativeClockSeconds = clockTarget
            clock.currentTime = target
            if !reanchored {
                reanchored = true
                postReanchorWaits = 0
                let recoveryAnchor = Self.recoveryAnchorPosition(
                    frozenPosition: avpReal, pendingSeekTarget: clockTarget, currentRendered: avpReal)
                let didReanchor = Self.shouldReanchorProducerAfterSeekDeadline(
                    isStarved: wasStarved, targetBeyondProducerCoverage: targetBeyondCoverage)
                if didReanchor {
                    reanchorProducerToPlaylistTime(recoveryAnchor)
                    reanchorSubtitleOverlays()
                    pendingRecoverySeekSubtitlesReanchored = true
                }
                EngineLog.emitLazy("[AetherEngine] seek did not land within budget (\(deadlineExtensionsUsed) extension\(deadlineExtensionsUsed == 1 ? "" : "s"); \(reason), island=\(String(format: "%.2f", targetIsland))s at target, rendered=\(String(format: "%.2f", avpReal))s buffered=\(String(format: "%.2f", bufferSnapshot.bufferedEnd))s); holding clock at target \(String(format: "%.2f", target))s\(didReanchor ? " and re-anchored producer at \(String(format: "%.2f", recoveryAnchor))s, re-seeking" : ", re-seeking without restarting the progressing producer")", category: .engine)
                landed = await host.seek(to: clockTarget, deadlineSeconds: Self.nativeSeekExtensionBudgetSeconds)
                continue
            }
            if postReanchorWaits < Self.nativeSeekMaxDeadlineExtensions {
                postReanchorWaits += 1
                EngineLog.emitLazy("[AetherEngine] holding clock at target \(String(format: "%.2f", target))s while re-anchored producer serves it (wait \(postReanchorWaits)/\(Self.nativeSeekMaxDeadlineExtensions))", category: .engine)
                landed = await host.awaitPendingSeekLanding(
                    target: clockTarget, deadlineSeconds: Self.nativeSeekExtensionBudgetSeconds, forward: seekIsForward)
                continue
            }
            setSeekSlot(\.programmatic, inFlight: false, target: nil)
            reportSeekStalled()
            reconcileNativeSeekTransport(host: host, isStarved: true)
            EngineLog.emitLazy("[AetherEngine] seek still buffering after re-anchor + full budget (\(Self.nativeSeekMaxDeadlineExtensions) waits); holding clock at target \(String(format: "%.2f", target))s (no revert), reported as stalled", category: .engine)
            return false
        }
        return true
    }

    private func finalizeSeek(
        target: Double, clockTarget: Double, nativeOnly: Bool, hostReposition: Demuxer.RepositionOutcome
    ) {
        setPendingRecoverySeekTarget(nil)
        if softwareHost != nil, hostReposition != .landed {
            setSeekSlot(\.programmatic, inFlight: false, target: nil)
            closeSeekTicket(&seekState.programmatic.ticket, with: hostReposition == .superseded ? .superseded : .stalled)
            if hostReposition == .stalled {
                if case .error = state {} else {
                    publishError(.softwarePipelineFailed, "Playback source could not reposition.")
                }
            }
            return
        }
        let landedClock = nativeOnly ? (nativeHost?.currentTime ?? clockTarget) : clockTarget
        let landedDisplay = nativeOnly ? displaySeconds(forPlaylistSeconds: landedClock) : target
        nativeClockSeconds = landedClock
        clock.currentTime = landedDisplay
        let landedSourcePTS = PresentationAxis.source(displayTime: landedDisplay, origin: sourcePresentationOrigin)
        applySeekFinalizeSourceTime(target: landedSourcePTS,
                                    bufferingTowardTarget: nativeHost?.isBufferingTowardSeekTarget ?? false)
        reanchorSubtitleOverlays()
        if let nativeHost {
            reconcileNativeSeekTransport(host: nativeHost, isStarved: false)
        } else if !audioAVPlayerActive, let hostIsPlaying = softwareHost?.isPlaying ?? audioHost?.isPlaying {
            state = hostIsPlaying ? .playing : .paused
        } else {
            state = .playing
        }
        if let parked = Self.seekEndParkState(target: target, duration: duration, isLive: isLive) { state = parked }
        if audioAVPlayerActive, let host = audioAVPlayerHost {
            isBuffering = state == .playing && host.isRebuffering
        }
        setSeekSlot(\.programmatic, inFlight: false, target: nil)
        closeSeekTicket(&seekState.programmatic.ticket, with: Self.seekTicketOutcome(
            hostReposition: hostReposition,
            renderedTime: PresentationAxis.display(sourcePTS: clock.sourceTime, origin: sourcePresentationOrigin)))
    }

    nonisolated static func seekTicketOutcome(hostReposition: Demuxer.RepositionOutcome, renderedTime: Double) -> SeekEvent.Outcome {
        hostReposition == .stalled ? .stalled : .landed(renderedTime: renderedTime)
    }

    func reanchorSubtitleOverlays() {
        pgsStaleArrivalGates = [:]
        if activeEmbeddedSubtitleStreamIndex >= 0, activeSubtitleStreamIsClosedCaption(activeEmbeddedSubtitleStreamIndex) {
            subtitleCues = []; ccCueSnapshot = []; closedCaptionTap?.requestReset()
        }
    }

    private func reanchorProducerToPlaylistTime(_ seconds: Double) {
        guard let session = nativeVideoSession else { return }
        BlockingWork.detached { session.requestRestart(at: session.segmentIndexForPlaylistTime(seconds), authoritative: true) }
    }

    nonisolated static func shouldReanchorProducerAfterSeekDeadline(isStarved: Bool, targetBeyondProducerCoverage: Bool) -> Bool { isStarved || targetBeyondProducerCoverage }
    nonisolated static func shouldExtendSeekDeadlineForProgress(
        targetIslandSeconds: Double, previousIslandSeconds: Double?, extensionsUsed: Int,
        maxExtensions: Int, islandFloor: Double, targetBeyondProducerCoverage: Bool, growthEpsilon: Double = 0.25
    ) -> Bool {
        guard extensionsUsed < maxExtensions, !targetBeyondProducerCoverage, targetIslandSeconds >= islandFloor else { return false }
        return previousIslandSeconds.map { targetIslandSeconds > $0 + growthEpsilon } ?? true
    }
    nonisolated static func shouldCatchUpDeadlineLanding(renderedTimePublished: Bool) -> Bool { renderedTimePublished }
    nonisolated static func seekLandedAtTarget(rendered: Double, target: Double, forward: Bool, tolerance: Double = 0.75) -> Bool {
        rendered.isFinite && (forward ? rendered >= target - tolerance : rendered <= target + tolerance)
    }

    /// Deprecated alias for `seek(to:)`.
    @available(*, deprecated, renamed: "seek(to:)")
    public func seek(toSourceTime seconds: Double) async { await seek(to: seconds) }

    /// Keep the current native `AVPlayerItem` attached until the next `load()` replaces it atomically (AE#158).
    public func prepareForItemReplacement() { nextLoadRequestsInPlaceItemHandover = true }

    func resetItemScopedState(keepsPublishedDynamicRange: Bool = false) {
        clock.update(currentTime: 0, progress: 0, bufferedPosition: 0)
        duration = 0; metadata = nil; audioTracks = []; subtitleTracks = []
        teardownLiveSubtitleRenditions()
        externalSubtitleRegistry = [:]; nextExternalSubtitleOrdinal = 0; hostExplicitSubtitleAction = false
        setSecondarySubtitleIdentity()
        backgroundTeardownSelection = nil; pendingNativeRenderingRequest = nil
        resetExternalStoreFillState(); resetSubtitleOCRState(); resetBitmapTextRecognition()
        cancelTask(&remoteHLSSubtitleDiscoveryTask); cancelTask(&audibleReadbackTask)
        cancelAudioMenuPicks(); cancelNativeLegibleDeselectPin()
        remoteHLSSubtitleProxy?.tearDown(); remoteHLSSubtitleProxy = nil
        injectedSubtitleRenditionNames = [:]; nativeSubtitleRenderingRequested = false
        cancelTask(&injectedSubtitleSelectionTask); releaseInjectedRenditionSuppression(); injectedRenditionSelection = nil
        detachRemoteHLSCueClock(); detachTimelineGapObserver(); cancelDeferredAttachmentRead()
        fontAttachments = []; containerChapterSource = nil; mediaChapters = []
        resetDynamicRangeState(publishing: !keepsPublishedDynamicRange)
        videoFormat = .sdr; sourceVideoFormat = .sdr; sourceDVBLCompatID = nil; sourceDolbyVisionBaseLayerPresentable = false
        sourceDVProfile = nil; dolbyVisionConversion = nil; dolbyVisionFoldState = nil; sourceCarriesHDR10PlusMetadata = false
        sourceElType = nil; outputRouteFrameRate = nil; sourceDolbyVisionRPUProfile = nil; sourceMeasuredFrameRate = nil
        sourceUpscalePlan = nil; sourceUpscaleDisabled = nil; sourceSoftwareOnlyForUpscale = false; sourceUpscaleFrameRate = nil
        sourceVideoProcessingPlan = nil; sourceVideoProcessingDisabled = nil; sourceSoftwareOnlyForVideoProcessing = false; sourceVideoProcessingFrameRate = nil
        sessionPanelHDRReadout = nil; sessionObservedDisplayCaps = nil; sourceVideoFrameRate = nil; sourceVideoScan = .unknown
        sourceVideoBitrate = 0; sourceVideoStreamFormat = nil; sourceVideoStereoLayout = nil; decodedVideoFormat = nil
        sourceVideoCodecName = nil; sourceContainerFormat = nil; sourceVideoWidth = 0; sourceVideoHeight = 0; sourceVideoPixelAspectRatio = 1
    }

    /// Stops playback and clears the current item and its pending metadata.
    /// Pass `resetDisplayCriteria: false` between items to keep the current display mode.
    /// `finalTeardown` defaults to `resetDisplayCriteria`. On final teardown,
    /// `deactivatesAudioSessionOnStop` controls whether the engine releases the audio session.
    public func stop(resetDisplayCriteria: Bool = true, finalTeardown: Bool? = nil) {
        cancelPendingAudioSelection()
        releaseHeldPicture(reason: "stop"); releaseOutgoingPicture(reason: "stop")
        nextLoadRequestsInPlaceItemHandover = false; playRequestedDuringLoad = false
        stopInternal(resetDisplayCriteria: resetDisplayCriteria, finalTeardown: finalTeardown ?? resetDisplayCriteria, cacheCleanupReason: .sessionStopped)
        state = .idle; startupProgress = nil
        resetItemScopedState()
        attachmentReadState = .notApplicable; pendingExternalMetadata = []; pendingVideoNowPlayingInfo = [:]
        finishNowPlaying()
        desiredRate = nil; loadedURL = nil; isCustomSource = false; customSourceIsSeekable = false
    }

    /// Active `AVPlayer` on the native path; nil on software path or when idle.
    @Published public internal(set) var currentAVPlayer: AVPlayer? {
        didSet {
            observeExternalPlayback()
            observeCurrentItem()
            followAtmosOutput()
        }
    }

    var atmosOutputActivator: AtmosOutputActivator?
    /// Current `AVPlayerItem` loaded into `currentAVPlayer` (#260).
    @Published public internal(set) var currentAVPlayerItem: AVPlayerItem?
    private var currentItemObservation: NSKeyValueObservation?

    private func observeCurrentItem() {
        currentItemObservation?.invalidate()
        currentItemObservation = nil
        guard let player = currentAVPlayer else {
            currentAVPlayerItem = nil
            return
        }
        currentAVPlayerItem = player.currentItem
        // AE#998: options: [] avoids 0.4-0.6 s Swift runtime cast inside replaceCurrentItem.
        currentItemObservation = player.observe(\.currentItem, options: []) { [weak self] player, _ in
            let item = player.currentItem
            Task { @MainActor in self?.currentAVPlayerItem = item }
        }
    }

    private(set) var airPlayActive = false {
        didSet {
            #if os(macOS)
            guard airPlayActive != oldValue else { return }
            airPlayRoutedPlayer = airPlayActive ? (currentAVPlayer ?? nativeHost?.avPlayer) : nil
            #endif
        }
    }
    private var externalPlaybackObservation: NSKeyValueObservation?
    #if os(macOS)
    private weak var airPlayRoutedPlayer: AVPlayer?
    var playerExternalOverrideForTesting: Bool?
    #endif

    var wirelessAirPlayRouteHolds: Bool {
        #if os(iOS)
        return Self.isWirelessAirPlayRoute()
        #elseif os(macOS)
        return Self.playerRouteHolds(
            airPlayActive: airPlayActive, routedPlayer: airPlayRoutedPlayer.map(ObjectIdentifier.init),
            hostPlayer: nativeHost.map { ObjectIdentifier($0.avPlayer) })
        #else
        return false
        #endif
    }

    nonisolated static func playerRouteHolds(
        airPlayActive: Bool, routedPlayer: ObjectIdentifier?, hostPlayer: ObjectIdentifier?
    ) -> Bool {
        guard airPlayActive, let routedPlayer else { return false }
        return routedPlayer == hostPlayer
    }

    var wirelessAirPlayRouteSettled: Bool {
        #if os(iOS)
        return Self.isWirelessAirPlayRoute()
        #elseif os(macOS)
        return playerExternalOverrideForTesting ?? (nativeHost?.avPlayer.isExternalPlaybackActive ?? false)
        #else
        return false
        #endif
    }

    var externalPlaybackHoldsThePicture: Bool {
        guard Self.externalPlaybackCanCarryThePicture(backend: playbackBackend) else { return false }
        return isExternalPlaybackActiveNow || wirelessAirPlayRouteHolds
    }

    nonisolated static func externalPlaybackCanCarryThePicture(backend: PlaybackBackend) -> Bool {
        backend == .native
    }

    private var isExternalPlaybackActiveNow: Bool {
        #if os(visionOS) || os(tvOS)
        return false
        #else
        return currentAVPlayer?.isExternalPlaybackActive ?? false
        #endif
    }

    private func observeExternalPlayback() {
        externalPlaybackObservation?.invalidate()
        externalPlaybackObservation = nil
        #if !os(visionOS) && !os(tvOS)
        guard let player = currentAVPlayer else { return }
        externalPlaybackObservation = player.observe(\.isExternalPlaybackActive, options: []) { [weak self] player, _ in
            let active = player.isExternalPlaybackActive
            Task { @MainActor in self?.handleExternalPlaybackChange(active: active) }
        }
        #endif
    }

    private var externalPlaybackEdgeHeld = false
    static let airPlayProgressWatchdogSeconds: Double = 5.0
    static let airPlayProgressPollSeconds: Double = 0.25
    static let airPlayItemSwapSettleSeconds: Double = 2.0
    private var rebuildEnteringLoad = false
    static let airPlayMasterAttempts = 2

    @MainActor
    func armDisplayModeDiagnostic(gen: UInt64, backend: String, contentRate: Double?, requestedRate: Double?) {
        #if os(tvOS)
        cancelTask(&sessionTransient.displayModeDiagnostic)
        sessionTransient.displayModeDiagnostic = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, !Task.isCancelled, self.loadGeneration == gen else { return }
            let sample = await self.displayCriteria.measureRefreshRate()
            guard !Task.isCancelled, self.loadGeneration == gen else { return }
            let playerRate = await self.displayModeDiagnosticPlayerRate(gen: gen)
            guard !Task.isCancelled, self.loadGeneration == gen else { return }
            func fmt(_ value: Double?) -> String { value.map { String(format: "%.3f", $0) } ?? "n/a" }
            EngineLog.emitLazy("[DisplayCriteria] mode check (\(backend)): content=\(fmt(contentRate)) requested=\(fmt(requestedRate)) panel=\(fmt(sample?.measured))Hz (nominal \(fmt(sample?.nominal))) player=\(fmt(playerRate.map(Double.init)))fps", category: .engine)
        }
        #endif
    }

    @MainActor
    func displayModeDiagnosticPlayerRate(
        gen: UInt64,
        playWait: Duration = displayModeDiagnosticPlayWait,
        settle: Duration = displayModeDiagnosticSettle,
        isPlaying: (AVPlayer) -> Bool = { $0.timeControlStatus == .playing },
        read: @escaping @Sendable (UncheckedSendable<AVPlayerItem>) -> Float? = readFirstVideoFrameRate
    ) async -> Float? {
        let clock = ContinuousClock()
        let deadline = clock.now + playWait
        var playingSince: ContinuousClock.Instant? = nil
        while true {
            guard !Task.isCancelled, loadGeneration == gen, let player = currentAVPlayer else { return nil }
            if isPlaying(player) {
                let since = playingSince ?? clock.now
                playingSince = since
                if clock.now - since >= settle, let item = player.currentItem {
                    return await Self.readFrameRateOnce(UncheckedSendable(item), read: read)
                }
            } else {
                playingSince = nil
            }
            guard clock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    static let displayModeDiagnosticPlayWait: Duration = .seconds(10)
    static let displayModeDiagnosticSettle: Duration = .seconds(1)
    private nonisolated static let frameRateReadInFlight = OSAllocatedUnfairLock(initialState: false)

    nonisolated static func readFrameRateOnce(
        _ item: UncheckedSendable<AVPlayerItem>,
        read: @escaping @Sendable (UncheckedSendable<AVPlayerItem>) -> Float?
    ) async -> Float? {
        let admitted = frameRateReadInFlight.withLock { busy -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard admitted else { return nil }
        return await BlockingWork.detached(priority: .utility) { () -> Float? in
            defer { frameRateReadInFlight.withLock { $0 = false } }
            return read(item)
        }.value
    }

    nonisolated static func readFirstVideoFrameRate(_ item: UncheckedSendable<AVPlayerItem>) -> Float? {
        item.value.tracks.lazy.map(\.currentVideoFrameRate).first { $0 > 0 }
    }

    @MainActor
    func armPlaybackPanelProbe(
        gen: UInt64, effectiveFormat: VideoFormat, panelPresentedHDRAtLoad: Bool, sessionIsPlaying: Bool
    ) {
        #if os(tvOS)
        cancelTask(&sessionTransient.playbackPanelProbe)
        guard DisplayCriteriaController.shouldProbePanelDuringPlayback(
            effectiveFormat: effectiveFormat, panelPresentedHDRAtLoad: panelPresentedHDRAtLoad,
            sessionIsPlaying: sessionIsPlaying
        ) else { return }
        sessionTransient.playbackPanelProbe = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(DisplayCriteriaController.masterAcceptanceSettleMs))
            guard let self, !Task.isCancelled, self.loadGeneration == gen else { return }
            if DisplayCriteriaController.masterAcceptanceProvesPanel(
                servingHDRMaster: self.nativeVideoSession?.servingMasterPlaylist == true
                    && self.nativeVideoSession?.servedSourceIsHDR == true,
                fellBackToMedia: self.masterFallbackUsed, sessionIsPlaying: self.state == .playing
            ) {
                self.displayCriteria.notePanelEngagedHDR("AVFoundation accepted the HDR master")
                self.republishPanelPresentsHDR(
                    effectiveFormat: effectiveFormat,
                    because: "AVFoundation accepted the HDR master, which a display presenting SDR refuses with -11868/-11848")
                return
            }
            let presentsHDR = await self.displayCriteria.probePanelDuringPlayback()
            guard !Task.isCancelled, self.loadGeneration == gen, presentsHDR else { return }
            Self.withdrawPanelRefusalOnHDRReading()
            self.republishPanelPresentsHDR(
                effectiveFormat: effectiveFormat,
                because: "the panel answered HDR during playback and the load-time read could not see it")
        }
        #endif
    }

    @MainActor
    func republishPanelPresentsHDR(effectiveFormat: VideoFormat, because reason: String) {
        nativeVideoSession?.notePanelPresentsHDR(true)
        let corrected = Self.presentedVideoFormat(
            effectiveFormat: effectiveFormat, panelPresentsHDR: true,
            sourceCarriesHDR10Plus: sourceCarriesHDR10PlusMetadata)
        guard corrected != videoFormat else { return }
        EngineLog.emitLazy("[AetherEngine] republishing videoFormat \(videoFormat) -> \(corrected): \(reason) (#459)", category: .engine)
        videoFormat = corrected
    }

    private var airPlayReceiversRefusingHDRMaster: Set<String> = []
    private var airPlayReceiversAcceptingHDRMaster: Set<String> = []
    private var airPlayReceiversOnReducedMaster: Set<String> = []
    private var airPlayPlaylistServed = AirPlayPlaylistDecision.ReceiverPlaylist.media

    nonisolated static func currentAirPlayReceiverUID() -> String? {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }?.uid
        #else
        return nil
        #endif
    }

    @MainActor
    func armAirPlayProgressWatchdog(gen: UInt64, position: Double) {
        cancelTask(&sessionTransient.airPlayProgressWatchdog)
        guard airPlayActive, airPlayServedMasterToReceiver else { return }
        // The item's own clock: `currentTime` also moves when a timeline shift is published, which happens
        // shortly after a swap onto a fresh session and would pass for a receiver that started.
        let baseline = nativeClockSeconds
        let receiverRequestsAtArm = nativeVideoSession?.receiverMediaRequestCount ?? 0
        sessionTransient.airPlayProgressWatchdog = Task { @MainActor [weak self] in
            let armedAt = DispatchTime.now().uptimeNanoseconds
            var pausedSince: UInt64? = nil
            while true {
                try? await Task.sleep(nanoseconds: UInt64(AetherEngine.airPlayProgressPollSeconds * 1_000_000_000))
                guard let self, !Task.isCancelled, self.loadGeneration == gen,
                      self.airPlayActive, self.airPlayServedMasterToReceiver,
                      let host = self.nativeHost, host.transportIntentIsPlaying else { return }
                guard self.airPlayReceiverStartIsJudgeable(host: host) else {
                    EngineLog.emitLazy("[AirPlay] the item failed on this side; no verdict on the playlist the receiver was handed", category: .engine)
                    return
                }
                let now = DispatchTime.now().uptimeNanoseconds
                let pausedAgainstIntent = host.timeControlStatus == .paused
                pausedSince = pausedAgainstIntent ? (pausedSince ?? now) : nil
                let receiverRequests = self.nativeVideoSession?.receiverMediaRequestCount ?? 0
                switch AirPlayPlaylistDecision.receiverStart(
                    elapsed: Double(now - armedAt) / 1e9,
                    clockAdvanced: self.nativeClockSeconds - baseline,
                    receiverFetchedSegment: receiverRequests > receiverRequestsAtArm,
                    pausedAgainstIntentFor: pausedSince.map { Double(now - $0) / 1e9 } ?? 0,
                    deadline: AetherEngine.airPlayProgressWatchdogSeconds
                ) {
                case .keepWatching: continue
                case .started:
                    if self.nativeVideoSession?.servedSourceIsHDR == true,
                       let receiverUID = Self.currentAirPlayReceiverUID() {
                        if self.airPlayPlaylistServed == .reducedMaster {
                            self.airPlayReceiversOnReducedMaster.insert(receiverUID)
                        } else {
                            self.airPlayReceiversAcceptingHDRMaster.insert(receiverUID)
                        }
                    }
                    return
                case .refused:
                    self.handleRefusedAirPlayMaster(baseline: baseline, position: position, elapsed: Double(now - armedAt) / 1e9)
                    return
                }
            }
        }
    }

    @MainActor
    func airPlayReceiverStartIsJudgeable(host: NativeAVPlayerHost) -> Bool {
        let sessionErrored: Bool
        if case .error = state { sessionErrored = true } else { sessionErrored = false }
        return AirPlayPlaylistDecision.receiverStartIsJudgeable(
            itemFailed: host.avPlayer.currentItem?.status == .failed, sessionErrored: sessionErrored)
    }

    @MainActor
    private func handleRefusedAirPlayMaster(baseline: Double, position: Double, elapsed: Double) {
        guard airPlayActive, airPlayServedMasterToReceiver,
              let host = nativeHost, host.transportIntentIsPlaying,
              let session = nativeVideoSession, let mediaURL = session.mediaPlaylistURL else { return }
        let advanced = nativeClockSeconds - baseline
        let receiverUID = Self.currentAirPlayReceiverUID()
        if AirPlayPlaylistDecision.playlistAfterRefusal(
            of: airPlayPlaylistServed, masterCarriesSupplementalCodecs: session.masterCarriesSupplementalCodecs,
            appInBackground: isBackgrounded) == .reducedMaster,
           let reducedURL = airPlayPlaybackURL(base: mediaURL, playlist: .reducedMaster) {
            EngineLog.emitLazy("[AirPlay] receiver did not start in \(String(format: "%.1f", elapsed))s (clock advanced \(String(format: "%.2f", advanced))s, no segment fetched); offering the master without its Dolby Vision brand (HDR10 base, subtitle renditions kept)", category: .session)
            noteSessionLeftPrimaryMaster(session)
            airPlayPlaylistServed = .reducedMaster
            holdExternalPlaybackEdgesForItemSwap()
            host.swapItem(url: reducedURL, startPosition: loadedOptions.isLive ? nil : position,
                          skipInitialSeek: LiveReloadPolicy.skipInitialSeek(isLive: loadedOptions.isLive, isRejoin: true))
            if let ordinal = nativeSubtitleReapplyOrdinal { applyNativeSubtitleSelection(track: ordinal) }
            host.play()
            armAirPlayProgressWatchdog(gen: loadGeneration, position: position)
            return
        }
        if let receiverUID, session.servedSourceIsHDR {
            airPlayReceiversRefusingHDRMaster.insert(receiverUID)
            airPlayReceiversAcceptingHDRMaster.remove(receiverUID)
            airPlayReceiversOnReducedMaster.remove(receiverUID)
        }
        EngineLog.emitLazy("[AirPlay] receiver did not start in \(String(format: "%.1f", elapsed))s (clock advanced \(String(format: "%.2f", advanced))s, no segment fetched); the playlist it was handed is refused, falling back to the LAN media playlist (subtitle renditions dropped\(receiverUID != nil && session.servedSourceIsHDR ? ", and this receiver is remembered as refusing HDR masters" : ""))", category: .session)
        session.markServingMediaAfterFallback()
        noteSessionLeftPrimaryMaster(session)
        nativeSubtitleRenditionsServed = false
        airPlayServedMasterToReceiver = false
        holdExternalPlaybackEdgesForItemSwap()
        host.swapItem(url: airPlayHostSwapped(mediaURL), startPosition: loadedOptions.isLive ? nil : position,
                      skipInitialSeek: LiveReloadPolicy.skipInitialSeek(isLive: loadedOptions.isLive, isRejoin: true))
        host.play()
    }

    @MainActor
    private func holdExternalPlaybackEdgesForItemSwap() {
        cancelTask(&sessionTransient.airPlayItemSwapSettle)
        sessionTransient.airPlayItemSwapSettling = true
        let gen = loadGeneration
        sessionTransient.airPlayItemSwapSettle = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(AetherEngine.airPlayItemSwapSettleSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.sessionTransient.airPlayItemSwapSettling = false
            self.sessionTransient.airPlayItemSwapSettle = nil
            guard !self.sessionPreservingReloadInFlight else { return }
            guard self.loadGeneration == gen else {
                self.externalPlaybackEdgeHeld = false
                return
            }
            self.reconcileExternalPlaybackAfterReload()
        }
    }

    private func endAirPlayItemSwapHold() {
        cancelTask(&sessionTransient.airPlayItemSwapSettle)
        sessionTransient.airPlayItemSwapSettling = false
    }

    func handleExternalPlaybackChange(active: Bool) {
        if active, handDualLayerOutputRouteToPlayer() { sessionTransient.airPlayLocalItemForfeited = true }
        if sessionPreservingReloadInFlight {
            externalPlaybackEdgeHeld = true
            EngineLog.emitLazy("[AirPlay] external playback \(active) during a session-preserving reload; holding the edge until the rebuilt item settles", category: .engine)
            return
        }
        refreshInjectedASSSubtitleRendering()
        if sessionTransient.airPlayItemSwapSettling {
            externalPlaybackEdgeHeld = true
            EngineLog.emitLazy("[AirPlay] external playback \(active) during an item swap; holding the edge until the swapped item settles", category: .engine)
            return
        }
        if active { latchFirstFrameForExternalPlaybackIfNeeded() }
        let wired = active && Self.isWiredHDMIExternalDisplay()
        if wired {
            EngineLog.emitLazy("[AirPlay] external playback active on wired HDMI -> keep loopback + master (DV/HDR passthrough)", category: .engine)
        }
        let wantAirPlay = active && !wired
        guard wantAirPlay != airPlayActive else { return }
        if Self.externalPlaybackEdgeIsTeardown(
            active: active, sessionMounted: playbackBackend != .none, wirelessRouteHolds: wirelessAirPlayRouteHolds
        ) {
            EngineLog.emitLazy("[AirPlay] external playback false from a player being torn down while the wireless route holds; the next session is served to the receiver", category: .engine)
            return
        }
        EngineLog.emitLazy("[AirPlay] airPlayActive \(airPlayActive) -> \(wantAirPlay)", category: .engine)
        airPlayActive = wantAirPlay
        applyAirPlayImpliedNativeRendering(wirelessActive: wantAirPlay)
        guard playbackBackend == .native, loadedURL != nil,
              AirPlayPlaylistDecision.routeChangeNeedsReload(
                  isRemoteHLSBypass: loadedOptions.nativeRemoteHLS,
                  bypassServesLoopbackOrigin: remoteHLSSubtitleProxy != nil
              ) else { return }
        if swapsItemForAirPlayEdge() { return }
        EngineLog.emitLazy("[AirPlay] external playback \(wantAirPlay ? "active (wireless) -> LAN reload" : "ended -> loopback reload")\(loadedOptions.nativeRemoteHLS ? " (remote-HLS bypass on its #316 subtitle origin)" : "")", category: .engine)
        Task { @MainActor [weak self] in try? await self?.reloadAtCurrentPosition() }
    }

    nonisolated static func externalPlaybackEdgeIsTeardown(
        active: Bool, sessionMounted: Bool, wirelessRouteHolds: Bool
    ) -> Bool {
        !active && !sessionMounted && wirelessRouteHolds
    }

    private func applyAirPlayImpliedNativeRendering(wirelessActive: Bool) {
        let servesOwnRenditions = !loadedOptions.nativeRemoteHLS && !nativeSubtitleTrackTable.isEmpty
        switch Self.airPlayImpliedRenderingAction(
            wirelessActive: wirelessActive, servesOwnRenditions: servesOwnRenditions,
            hostRequested: nativeSubtitleRenderingRequested, impliedByEngine: nativeRenderingImpliedByAirPlay
        ) {
        case true?:
            EngineLog.emitLazy("[AirPlay] AE#955 wireless receiver is the display and the host has not asked for the native rendition; requesting it on the host's behalf", category: .engine)
            setNativeSubtitleRendering(true)
            nativeRenderingImpliedByAirPlay = true
        case false?:
            guard servesOwnRenditions else {
                nativeSubtitleRenderingRequested = false
                nativeRenderingImpliedByAirPlay = false
                return
            }
            EngineLog.emitLazy("[AirPlay] AE#955 receiver let go; withdrawing the native rendition the engine requested", category: .engine)
            setNativeSubtitleRendering(false)
        case nil:
            break
        }
    }

    nonisolated static func airPlayImpliedRenderingAction(
        wirelessActive: Bool, servesOwnRenditions: Bool = true, hostRequested: Bool, impliedByEngine: Bool
    ) -> Bool? {
        if wirelessActive { return hostRequested || !servesOwnRenditions ? nil : true }
        return impliedByEngine ? false : nil
    }

    @MainActor
    private func swapsItemForAirPlayEdge() -> Bool {
        let localItem = sessionTransient.airPlayLocalItem.flatMap { item -> (url: URL, servedMaster: Bool)? in
            AirPlayPlaylistDecision.localItemStillServed(
                rememberedMaster: item.servedMaster, servingMasterNow: nativeVideoSession?.servingMasterPlaylist) ? item : nil
        }
        let hop = AirPlayPlaylistDecision.routeChangeHop(
            sequentialOrigin: loadedOptions.sequentialOrigin, isLive: loadedOptions.isLive,
            isCustomSource: isCustomSource, customSourceIsSeekable: customSourceIsSeekable,
            toWirelessReceiver: airPlayActive, hasLocalItem: localItem != nil)
        guard hop == .swapItem, !loadedOptions.nativeRemoteHLS,
              let host = nativeHost, let session = nativeVideoSession,
              let loopback = session.servingMasterPlaylist ? session.masterPlaylistURL : session.mediaPlaylistURL else { return false }
        guard session.ensureServerListening() else {
            EngineLog.emitLazy("[AirPlay] the session's server lost its port; reloading instead of an item swap", category: .engine)
            return false
        }
        let position: Double? = loadedOptions.isLive ? nil : currentTime
        let served: (url: URL, subtitleRenditionsServed: Bool)
        if airPlayActive {
            if !loadedOptions.isLive, sessionTransient.airPlayLocalItem == nil, !sessionTransient.airPlayLocalItemForfeited {
                sessionTransient.airPlayLocalItem = (loopback, session.servingMasterPlaylist)
            }
            served = airPlayAdjustedPlayback(url: loopback, session: session)
        } else if let localItem, !loadedOptions.isLive {
            airPlayServedMasterToReceiver = false
            served = (localItem.url, localItem.servedMaster)
            sessionTransient.airPlayLocalItem = nil
        } else {
            served = airPlayAdjustedPlayback(url: loopback, session: session)
        }
        nativeSubtitleRenditionsServed = served.subtitleRenditionsServed
        routeVideoFormat = mountedLoopbackRouteVideoFormat(session: session, primaryMasterMounted: served.subtitleRenditionsServed)
        let reason = loadedOptions.sequentialOrigin && !loadedOptions.isLive
            ? "the source cannot be reopened past byte 0"
            : loadedOptions.isLive ? "a forward-only custom source cannot be rebuilt, #526"
            : airPlayActive ? "only the address changes on the way to a receiver, AE#1150"
            : "back to the item this device played before the receiver, AE#1213"
        EngineLog.emitLazy("[AirPlay] external playback \(airPlayActive ? "active (wireless)" : "ended") -> item swap to \(served.url.absoluteString) \(position.map { "at \(String(format: "%.2f", $0))s" } ?? "at the player's live join point") (\(reason))", category: .engine)
        holdExternalPlaybackEdgesForItemSwap()
        host.swapItem(url: served.url, startPosition: position,
                      skipInitialSeek: LiveReloadPolicy.skipInitialSeek(isLive: loadedOptions.isLive, isRejoin: true))
        if served.subtitleRenditionsServed, let ordinal = nativeSubtitleReapplyOrdinal {
            applyNativeSubtitleSelection(track: ordinal)
        }
        armAirPlayProgressWatchdog(gen: loadGeneration, position: position ?? 0)
        armAirPlayTranscodeWatchdog(gen: loadGeneration)
        return true
    }

    func reconcileExternalPlaybackAfterReload() {
        guard externalPlaybackEdgeHeld else { return }
        guard playbackBackend != .none else {
            EngineLog.emitLazy("[AirPlay] the reload has no backend (superseded or failed); keeping the held edge for the next session to settle (route=\(wirelessAirPlayRouteSettled))", category: .engine)
            return
        }
        externalPlaybackEdgeHeld = false
        let route = wirelessAirPlayRouteSettled
        let active = Self.externalPlaybackCanCarryThePicture(backend: playbackBackend)
            && (isExternalPlaybackActiveNow || route)
        EngineLog.emitLazy("[AirPlay] reconciling the held edge after the reload: active=\(active) (player=\(isExternalPlaybackActiveNow) route=\(route))", category: .engine)
        handleExternalPlaybackChange(active: active)
    }

    private func settleHeldExternalPlaybackEdgeBeforeFreshLoad(enteredAsRebuild: Bool) {
        guard !enteredAsRebuild, externalPlaybackEdgeHeld else { return }
        externalPlaybackEdgeHeld = false
        let route = wirelessAirPlayRouteSettled
        EngineLog.emitLazy("[AirPlay] a new load settles the held edge: route=\(route), airPlayActive \(airPlayActive) -> \(route)", category: .engine)
        guard route != airPlayActive else { return }
        airPlayActive = route
        applyAirPlayImpliedNativeRendering(wirelessActive: route)
    }

    nonisolated static func isWirelessAirPlayRoute() -> Bool {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #else
        return false
        #endif
    }

    nonisolated private static func isWiredHDMIExternalDisplay() -> Bool {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .HDMI }
        #else
        return false
        #endif
    }

    func airPlayAdjustedPlayback(url: URL, session: HLSVideoEngine) -> (url: URL, subtitleRenditionsServed: Bool) {
        airPlayServedMasterToReceiver = false
        #if os(iOS) || os(macOS)
        guard airPlayActive else { return (url, session.servingMasterPlaylist) }
        guard wirelessAirPlayRouteHolds else {
            EngineLog.emitLazy("[AirPlay] airPlayActive true -> false at load: the route left the receiver", category: .engine)
            airPlayActive = false
            applyAirPlayImpliedNativeRendering(wirelessActive: false)
            return (url, session.servingMasterPlaylist)
        }
        let receiverUID = Self.currentAirPlayReceiverUID()
        let refusedBefore = receiverUID.map { airPlayReceiversRefusingHDRMaster.contains($0) } ?? false
        let playlist = AirPlayPlaylistDecision.playlistForReceiver(
            servingMasterPlaylist: session.servingMasterPlaylist, sourceIsHDR: session.servedSourceIsHDR,
            receiverRefusedHDRMaster: refusedBefore, appInBackground: isBackgrounded,
            receiverAcceptedHDRMaster: receiverUID.map { airPlayReceiversAcceptingHDRMaster.contains($0) } ?? false,
            receiverTookReducedMaster: session.masterCarriesSupplementalCodecs
                && receiverUID.map { airPlayReceiversOnReducedMaster.contains($0) } ?? false)
        let carriesRenditions = AirPlayPlaylistDecision.carriesSubtitleRenditions(playlist)
        guard let lanURL = airPlayPlaybackURL(base: url, playlist: playlist) else {
            EngineLog.emitLazy("[AirPlay] no LAN IP; keeping \(url.absoluteString)", category: .engine)
            return (url, session.servingMasterPlaylist)
        }
        airPlayServedMasterToReceiver = carriesRenditions
        airPlayPlaylistServed = playlist
        EngineLog.emitLazy("[AirPlay] loadNative serving via \(lanURL.absoluteString) (playlist=\(playlist) sourceIsHDR=\(session.servedSourceIsHDR) refusedBefore=\(refusedBefore) background=\(isBackgrounded) subtitle renditions \(carriesRenditions ? "carried" : "dropped"))", category: .engine)
        return (lanURL, carriesRenditions)
        #else
        return (url, session.servingMasterPlaylist)
        #endif
    }

    private(set) var airPlayServedMasterToReceiver = false

    func airPlayHostSwapped(_ url: URL) -> URL {
        airPlayPlaybackURL(base: url, playlist: .master) ?? url
    }

    func gateItemURL(_ url: URL) -> URL {
        airPlayActive || airPlayServedMasterToReceiver ? airPlayHostSwapped(url) : url
    }

    func airPlayPlaybackURL(base: URL, playlist: AirPlayPlaylistDecision.ReceiverPlaylist = .media) -> URL? {
        guard let lanIP = HLSLocalServer.localActiveIPAddress() else { return nil }
        return AirPlayPlaylistDecision.receiverURL(base: base, lanIP: lanIP, playlist: playlist)
    }

    #if os(iOS) || os(tvOS) || os(visionOS)
    /// `MPNowPlayingSession` for the active AVPlayer audio path, or nil.
    public var audioNowPlayingSession: MPNowPlayingSession? {
        audioAVPlayerActive ? audioAVPlayerHost?.nowPlayingSession : nil
    }
    #endif

    var pendingExternalMetadata: [AVMetadataItem] = []

    /// Stage AVKit `externalMetadata` for the on-screen info pane; safe before `load()` and replayed across reloads.
    public func setExternalMetadata(_ items: [AVMetadataItem]) {
        pendingExternalMetadata = items
        refreshNowPlayingIdentity()
        nativeHost?.setExternalMetadata(items)
        audioAVPlayerHost?.setExternalMetadata(items)
    }

    // MARK: - Now Playing

    /// Opt in to engine-owned system Now-Playing for audio-only sessions (card + transport commands).
    public var ownsAudioNowPlaying: Bool = false
    /// Opt in to owning system Now-Playing on the native video path (for custom UI hosts without AVKit).
    public var ownsVideoNowPlayingSession: Bool = false
    /// With `ownsVideoNowPlayingSession`, also let the engine answer remote transport commands.
    public var ownsVideoNowPlayingCommands: Bool = false

    #if os(iOS) || os(tvOS) || os(visionOS)
    /// `MPNowPlayingSession` for the native video path; nil unless `ownsVideoNowPlayingSession` was set before load.
    public var videoNowPlayingSession: MPNowPlayingSession? { nativeHost?.nowPlayingSession }
    #endif

    /// Opt in to engine-owned Now-Playing card and remote commands on the software host.
    public var ownsSoftwareNowPlaying: Bool = false
    /// Skip distance (seconds) advertised to and used by remote skip buttons.
    public var remoteSkipInterval: Double = 10
    /// True while the engine is actively publishing Now-Playing for a software-host session.
    @Published public internal(set) var softwareNowPlayingActive: Bool = false

    var pendingVideoNowPlayingInfo: [String: Any] = [:]
    var pendingAudioNowPlayingInfo: [String: Any] = [:]

    /// Stage Now-Playing identity (`MPMediaItemProperty` / `MPNowPlayingInfoProperty` keys + artwork) for all routes.
    public func setNowPlayingInfo(_ info: [String: Any]) {
        pendingVideoNowPlayingInfo = info
        pendingAudioNowPlayingInfo = info
        nativeHost?.setNowPlayingInfo(info)
        #if os(iOS) || os(tvOS) || os(visionOS)
        audioAVPlayerHost?.setNowPlayingInfo(info)
        #endif
        refreshNowPlayingIdentity()
    }

    /// `setNowPlayingInfo` for video routes only.
    public func setVideoNowPlayingInfo(_ info: [String: Any]) {
        pendingVideoNowPlayingInfo = info
        refreshNowPlayingIdentity()
        nativeHost?.setNowPlayingInfo(info)
    }

    /// `setNowPlayingInfo` for audio routes only.
    public func setAudioNowPlayingInfo(_ info: [String: Any]) {
        pendingAudioNowPlayingInfo = info
        #if os(iOS) || os(tvOS) || os(visionOS)
        audioAVPlayerHost?.setNowPlayingInfo(info)
        #endif
        refreshNowPlayingIdentity()
    }

    /// Set next/previous track handlers for routes where the engine answers remote commands.
    public func setNowPlayingTrackCommands(next: (@MainActor () -> Void)?, previous: (@MainActor () -> Void)?) {
        nowPlayingNextTrackHandler = next
        nowPlayingPreviousTrackHandler = previous
        nowPlayingController?.setTracks(nowPlayingTrackAvailability)
    }

    /// Host interceptor for remote Now-Playing commands; return true to handle instead of the engine.
    public var nowPlayingCommandInterceptor: (@MainActor (NowPlayingRemoteCommand) -> Bool)?
    /// Returns a fresh URL when reopening a live URL source (e.g. one-shot tuner `SessionID`; AE#1100).
    public var liveReopenURL: (@Sendable (_ loadedURL: URL) -> URL?)?

    /// Claim the shared Now-Playing surface for this engine when multiple engines run in-process.
    public func claimNowPlaying() {
        guard nowPlayingRoute?.plan.usesSharedSurface == true else { return }
        nowPlayingArbiter.claim(self)
    }

    /// Playback volume (0.0-1.0); routed to the active host and remembered across loads.
    public var volume: Float {
        get { activeTransportHost?.volume ?? desiredVolume ?? 1.0 }
        set { desiredVolume = newValue; activeTransportHost?.volume = newValue }
    }
    var desiredVolume: Float?

    func applyDesiredVolume(to host: any TransportControllable) {
        if let v = desiredVolume { host.volume = v }
    }

    var desiredRate: Float?

    func applyDesiredRate(to host: any TransportControllable) {
        host.setResumeRate(min(desiredRate ?? 1.0, maxSupportedRate))
    }

    static func rateSurvivesLoad(of source: MediaSource, loadedURL: URL?) -> Bool {
        guard let loaded = loadedURL else { return false }
        switch source {
        case .url(let url): return url == loaded
        case .custom: return true
        }
    }

    nonisolated static func rateWaitsForPlay(
        state: PlaybackState, rebuildResumesPlaying: Bool?, freshLoadInFlight: Bool,
        nativeTransportIntent: Bool?, mountAutostarts: Bool, seekTransportIntent: Bool? = nil
    ) -> Bool {
        switch state {
        case .paused: return true
        case .loading:
            if let rebuildResumesPlaying { return !rebuildResumesPlaying }
            if freshLoadInFlight { return true }
            return !(nativeTransportIntent ?? mountAutostarts)
        case .seeking: return seekTransportIntent.map { !$0 } ?? false
        case .idle, .playing, .ended, .error: return false
        }
    }

    private var rateWaitsForPlay: Bool {
        let nativeIsTransport = nativeHost != nil && !audioAVPlayerActive && audioHost == nil && softwareHost == nil
        return Self.rateWaitsForPlay(
            state: state,
            rebuildResumesPlaying: sessionPreservingReloadInFlight
                ? (transportIntentUnderReconstruction ?? Self.loadPerformsAutostart(loadedOptions)) : nil,
            freshLoadInFlight: loadInFlight && !sessionPreservingReloadInFlight,
            nativeTransportIntent: nativeIsTransport ? nativeHost?.transportIntentIsPlaying : nil,
            mountAutostarts: Self.loadPerformsAutostart(loadedOptions),
            seekTransportIntent: state == .seeking ? activeTransportHost?.seekLandsPlaying : nil)
    }

    /// Maximum reliable forward playback rate: 3.0 for audio-only sessions, 2.0 for video (#39).
    public var maxSupportedRate: Float { (audioAVPlayerActive || audioHost != nil) ? 3.0 : 2.0 }

    /// Set playback speed, clamped to `maxSupportedRate` (#39). 0 pauses; while paused a non-zero rate is kept for the next `play()` (#730).
    /// Both paths are pitch-preserving: `audioTimePitchAlgorithm` is pinned to TimeDomain on both native and software routes (#434).
    public func setRate(_ rate: Float) {
        let clamped = min(rate, maxSupportedRate)
        if clamped != rate {
            EngineLog.emitLazy("[AetherEngine] setRate(\(rate)) clamped to \(clamped) (max supported on this path)", category: .engine)
        }
        if clamped != 0 { desiredRate = clamped }
        defer { refreshSoftwareNowPlaying() }
        if clamped == 0 {
            playDeferredByInterruption = false
            resumeAfterInterruption = false
            userPauseCount &+= 1
        }
        if clamped != 0, rateWaitsForPlay {
            activeTransportHost?.setResumeRate(clamped)
            return
        }
        if clamped != 0, Self.interruptionHoldsTransport(
            interrupted: audioInterruptionActive, rendererPath: softwareHost != nil || audioHost != nil
        ) {
            EngineLog.emitLazy("[AetherEngine] setRate(\(clamped)) held: an audio interruption is active; the speed applies when playback resumes", category: .engine)
            activeTransportHost?.setResumeRate(clamped)
            return
        }
        activeTransportHost?.setRate(clamped)
        setPlayIntentMirror(clamped != 0)
        atmosOutputActivator?.refresh()
    }

    // MARK: - Audio / subtitle track selection

    nonisolated static func audioSwitchNeedsFreshLoad(isLive: Bool, sequentialOrigin: Bool) -> Bool {
        !isLive && sequentialOrigin
    }

    /// Switch the active audio track mid-playback (`index` matches `TrackInfo.id`; no-op on remote bypass / sequential / invalid index).
    public func selectAudioTrack(index: Int) {
        if videoRoute == .remoteBypass {
            EngineLog.emitLazy("[AetherEngine] selectAudioTrack(\(index)) ignored: AVPlayer owns the audio selection on the remote-HLS bypass; audioTracks is informational there", category: .engine)
            return
        }
        let switchesInPlace = softwareHost?.canSwitchLiveAudioInPlace(to: Int32(index)) ?? false
        if !switchesInPlace, isCustomSource && !customSourceIsSeekable {
            EngineLog.emitLazy("[AetherEngine] selectAudioTrack(\(index)) ignored: forward-only custom source cannot rebuild its pipeline (live ingest / demuxed-audio sessions switch tracks only via a fresh load)", category: .engine)
            return
        }
        if Self.audioSwitchNeedsFreshLoad(isLive: isLive, sequentialOrigin: loadedOptions.sequentialOrigin) {
            EngineLog.emitLazy("[AetherEngine] selectAudioTrack(\(index)) ignored: a sequential origin can only reopen at byte 0; load the source again at the position with audioSourceStreamIndex", category: .engine)
            return
        }
        guard let url = loadedURL else { return }
        guard audioTracks.contains(where: { $0.id == index }) else {
            EngineLog.emitLazy("[AetherEngine] selectAudioTrack: index=\(index) not in audioTracks (\(audioTracks.map { $0.id })), ignored", category: .engine)
            return
        }
        if activeAudioTrackIndex == index && audioSelectionTask == nil { return }
        EngineLog.emitLazy("[AetherEngine] selectAudioTrack: scheduling switch to stream \(index)", category: .engine)
        pendingAudioSelection = index
        guard audioSelectionTask == nil else { return }
        let epoch = audioSelectionEpoch
        audioSelectionTask = Task { @MainActor [weak self] in
            defer { if let self, self.audioSelectionEpoch == epoch { self.audioSelectionTask = nil } }
            while let pending = self?.pendingAudioSelection {
                guard let self, !Task.isCancelled, self.audioSelectionEpoch == epoch else { return }
                await self.awaitLoadInFlightSettled(pick: "selectAudioTrack(\(pending))")
                guard !Task.isCancelled, self.audioSelectionEpoch == epoch,
                      let selected = self.pendingAudioSelection else { return }
                self.pendingAudioSelection = nil
                if case .error = self.state { return }
                if self.activeAudioTrackIndex == selected { continue }
                self.audioSwitchInFlight = selected
                defer { if self.audioSelectionEpoch == epoch { self.audioSwitchInFlight = nil } }
                if let host = self.softwareHost, host.canSwitchLiveAudioInPlace(to: Int32(selected)) {
                    let outcome = await host.switchLiveAudioInPlace(to: Int32(selected))
                    guard !Task.isCancelled, self.audioSelectionEpoch == epoch, self.softwareHost === host else { return }
                    switch outcome {
                    case .switched:
                        self.noteLiveAudioSwitchedInPlace(host: host)
                        continue
                    case .superseded:
                        return
                    case .unavailable(let reason):
                        EngineLog.emitLazy("[AetherEngine] AE#1100 selectAudioTrack(\(selected)): no in-place switch (\(reason)); rebuilding the session instead", category: .engine)
                    }
                }
                if self.isCustomSource && !self.customSourceIsSeekable { return }
                let beforeReload = self.loadGeneration
                let failure = await self.reloadWithAudioOverride(
                    url: url, audioStreamIndex: Int32(selected), expectedGeneration: beforeReload,
                    keepsDisplayRefusedMediaRoute: true)
                guard !Task.isCancelled, self.audioSelectionEpoch == epoch, failure == nil,
                      self.loadGeneration == beforeReload &+ 1 else { return }
            }
        }
    }

    /// Switch the active disc title (`id` matches `TitleInfo.id` from `discTitles`; #67).
    public func selectTitle(id: Int) {
        if isCustomSource && !customSourceIsSeekable {
            EngineLog.emitLazy("[AetherEngine] selectTitle(\(id)) ignored: forward-only custom source cannot rebuild its pipeline", category: .engine)
            return
        }
        guard let url = loadedURL else { return }
        guard discTitles.contains(where: { $0.id == id }) else {
            EngineLog.emitLazy("[AetherEngine] selectTitle: id=\(id) not in discTitles (\(discTitles.map { $0.id })), ignored", category: .engine)
            return
        }
        titleSelectionToken &+= 1
        if activeDiscTitleID == id { return }
        EngineLog.emitLazy("[AetherEngine] selectTitle: scheduling switch to title \(id)", category: .engine)
        let token = titleSelectionToken
        let gen = loadGeneration
        loadedOptions.initialSubtitleTrackID = nil
        let options = loadedOptions
        let custom = isCustomSource
        Task { @MainActor [weak self] in
            await self?.awaitLoadInFlightSettled(pick: "selectTitle(\(id))")
            guard let self else { return }
            guard self.titleSelectionToken == token else {
                EngineLog.emitLazy("[AetherEngine] selectTitle(\(id)) replaced by a newer pick; dropped", category: .engine)
                return
            }
            if case .error = self.state { return }
            EngineLog.emitLazy("[AetherEngine] selectTitle: switching to title \(id)", category: .engine)
            if custom {
                await self.reloadWithAudioOverride(
                    url: url, audioStreamIndex: nil, expectedGeneration: gen, discTitleIDOverride: id, resumeOverride: 0)
            } else {
                guard self.loadGeneration == gen else {
                    EngineLog.emitLazy("[AetherEngine] selectTitle reload superseded before start; ignored", category: .engine)
                    return
                }
                do { try await self.load(url: url, startPosition: 0, options: options, discTitleID: id) }
                catch is CancellationError {}
                catch { EngineLog.emitLazy("[AetherEngine] selectTitle reload failed: \(error)", category: .engine) }
            }
        }
    }

    /// Switch to the Blu-ray title identified by its playlist file name (e.g. `00800.mpls`; AE#1171).
    public func selectTitle(playlist: String) {
        if isCustomSource && !customSourceIsSeekable {
            EngineLog.emitLazy("[AetherEngine] selectTitle(playlist: \(playlist)) ignored: forward-only custom source cannot rebuild its pipeline", category: .engine)
            return
        }
        guard loadedURL != nil else { return }
        titleSelectionToken &+= 1
        let token = titleSelectionToken
        let gen = loadGeneration
        Task { @MainActor [weak self] in
            await self?.awaitLoadInFlightSettled(pick: "selectTitle(playlist: \(playlist))")
            guard let self else { return }
            guard self.titleSelectionToken == token else {
                EngineLog.emitLazy("[AetherEngine] selectTitle(playlist: \(playlist)) replaced by a newer pick; dropped", category: .engine)
                return
            }
            if case .error = self.state { return }
            guard self.loadGeneration == gen else {
                EngineLog.emitLazy("[AetherEngine] selectTitle(playlist: \(playlist)) superseded before start; ignored", category: .engine)
                return
            }
            if let hit = self.discTitles.first(where: { $0.playlist.map { DiscPlaylistName.matches($0, playlist) } ?? false }) {
                if self.activeDiscTitleID != hit.id { self.selectTitle(id: hit.id) }
                return
            }
            await self.switchFolderPlaylist(to: playlist)
        }
    }

    private func switchFolderPlaylist(to playlist: String) async {
        guard let url = loadedURL,
              let folder = customReader as? DiscDirectoryReader, folder.preferredPlaylist != nil,
              let listed = DiscPlaylistName.listed(playlist, in: folder) else {
            EngineLog.emitLazy("[AetherEngine] selectTitle(playlist: \(playlist)) ignored: not a title of this disc (\(discTitles.compactMap(\.playlist)))", category: .engine)
            return
        }
        EngineLog.emitLazy("[AetherEngine] selectTitle: switching the folder to playlist \(listed)", category: .engine)
        loadedOptions.initialSubtitleTrackID = nil
        let previousIdentity = customSourceIdentity
        let moved = DiscFolderPlaylistOverride(base: folder, preferredPlaylist: listed)
        customReader = moved
        customSourceIdentity = "aether-custom://source/\(UUID().uuidString)"
        let failure = await reloadWithAudioOverride(
            url: url, audioStreamIndex: nil, expectedGeneration: loadGeneration,
            discTitleIDOverride: 0, forcesTitleChange: true, resumeOverride: 0)
        if failure != nil, (customReader as AnyObject?) === moved {
            customReader = folder
            customSourceIdentity = previousIdentity
        }
    }

    func republishMediaChapters() {
        guard var source = containerChapterSource, playbackBackend != .none else {
            if !mediaChapters.isEmpty { mediaChapters = [] }
            return
        }
        if !isLive, duration > 0, source.containerDuration != duration {
            source = source.withContainerDuration(duration)
        }
        let origin = PresentationAxis.containerChapterOrigin(
            backend: playbackBackend, formatStartSeconds: source.formatStartSeconds,
            sourceStartOrigin: source.sourceStartOrigin, softwareClockZero: softwareClockSessionZero, isLive: isLive)
        let rebased = Demuxer.chapterInfos(source, origin: origin)
        if rebased != mediaChapters { mediaChapters = rebased }
    }

    /// Seek to a disc chapter (`id` matches `ChapterInfo.id` from `discChapters`; #67).
    public func selectChapter(id: Int) {
        guard let chapter = discChapters.first(where: { $0.id == id }) else {
            EngineLog.emitLazy("[AetherEngine] selectChapter: id=\(id) not in discChapters (\(discChapters.map { $0.id })), ignored", category: .engine)
            return
        }
        let target = PresentationAxis.discChapterSeekTarget(
            chapterStart: chapter.startSeconds, backend: playbackBackend,
            sourceStartSeconds: sourceStartSeconds, playlistShiftSeconds: playlistShiftSeconds,
            softwareClockZero: softwareClockSessionZero)
        EngineLog.emitLazy("[AetherEngine] selectChapter: seeking to chapter \(id) @ title-relative \(String(format: "%.2f", chapter.startSeconds))s -> seek target \(String(format: "%.2f", target))s (base \(String(format: "%.2f", target - chapter.startSeconds))s, backend \(playbackBackend))", category: .engine)
        Task { @MainActor [weak self] in await self?.seek(to: target, exact: true) }
    }

    var loadedSidecarURL: URL? = nil, loadedSidecarHeaders: [String: String]? = nil
    var loadedSecondarySidecarURL: URL? = nil, loadedSecondarySidecarHeaders: [String: String]? = nil

    // MARK: - Internal teardown

    nonisolated static func shouldDeactivateAudioSessionOnTeardown(finalTeardown: Bool, keepNativeHost: Bool, hostOptedIn: Bool) -> Bool { finalTeardown && !keepNativeHost && hostOptedIn }
    nonisolated static func shouldDeactivateAudioSession(after outcome: SharedOutputCoordinator.LeaveOutcome) -> Bool { outcome == .lastOut(releaseSession: true) }
    nonisolated static func releaseStillWanted(coordinatorIsEmpty: Bool) -> Bool { coordinatorIsEmpty }

    #if os(iOS) || os(tvOS)
    /// Releases the shared `AVAudioSession` on final teardown off-main (measured ~0.5 s on Atmos MAT passthrough; #215).
    nonisolated static func deactivateSharedAudioSession() {
        let started = DispatchTime.now()
        func elapsedMs() -> Int { Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000) }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            EngineLog.emitLazy("[AetherEngine] AVAudioSession deactivated on final teardown in \(elapsedMs())ms (release passthrough render ring)", category: .engine)
        } catch {
            let nsError = error as NSError
            if nsError.code == AVAudioSession.ErrorCode.isBusy.rawValue {
                EngineLog.emitLazy("[AetherEngine] AVAudioSession deactivated on final teardown in \(elapsedMs())ms (session released; I/O was still running)", category: .engine)
            } else {
                EngineLog.emitLazy("[AetherEngine] AVAudioSession deactivate on teardown failed after \(elapsedMs())ms: \(error) (passthrough ring may keep looping)", category: .engine)
            }
        }
    }

    private func scheduleAudioSessionDeactivation() {
        let generation = loadGeneration
        audioSessionDeactivationTask = enqueueAudioSessionTransition { [weak self] in
            guard let self, !Task.isCancelled, await self.loadGeneration == generation else { return }
            guard await Self.releaseStillWanted(coordinatorIsEmpty: SharedOutputCoordinator.shared.isEmpty) else {
                EngineLog.emitLazy("[SharedOutput] release dropped: another engine joined before it ran", category: .engine)
                return
            }
            AetherEngine.deactivateSharedAudioSession()
        }
    }
    #endif

    func resetDisplayCriteriaRespectingOthers() {
        let id = ObjectIdentifier(self)
        if SharedOutputCoordinator.shared.othersActive(besides: id) {
            let controller = displayCriteria
            SharedOutputCoordinator.shared.deferCriteriaReset(for: id) { controller.reset() }
        } else {
            displayCriteria.reset()
        }
    }

    func adoptSessionLiveness(from options: LoadOptions) {
        isLive = options.isLive; isSequentialOrigin = !options.isLive && options.sequentialOrigin
        liveWindow = options.isLive ? LiveWindow(windowSeconds: options.nativeRemoteHLS ? .greatestFiniteMagnitude : options.dvrWindowSeconds) : nil
    }

    private func resetSeekStateOnStop(keepsStashedSeek: Bool) {
        closeSeekTicket(&seekState.programmatic.ticket, with: .rejected(.noActiveSession))
        closeSeekTicket(&seekState.nativeScrub.ticket, with: .rejected(.noActiveSession))
        if !keepsStashedSeek { closeSeekTicket(&seekState.deferred.ticket, with: .rejected(.noActiveSession)) }
        seekState.pendingScrubLanding = nil; cancelTask(&seekState.scrubLandingWatchdog)
        seekState.programmatic = SeekSlot(); seekState.nativeScrub = SeekSlot()
        if !keepsStashedSeek { seekState.deferred = SeekSlot() }
        recomputeSeekSignal()
    }

    /// Unified session-pipeline state reset shared by `stopInternal` (preserves `clock.currentTime`/`progress` across reloads).
    private func resetSessionPipelineState(keepsStashedSeek: Bool) {
        playbackBackend = .none; activeVideoDecoder = nil; activeAudioDecoder = nil
        lastDetectedVideoCodec = AV_CODEC_ID_NONE; lastRequiresDeinterlaceWarmup = false; lastInverseTelecine = false
        interlaceRouteReceiverAtLoad = nil; transcodeRouteReceiverAtLoad = nil; sessionVideoTranscodeCodec = nil
        airPlayTranscodeRefusalAwaitsLoad = false; cancelTask(&airPlayTranscodeWatchdog)
        if videoTranscode != nil { videoTranscode = nil }
        playlistShiftSeconds = 0; liveDisplayShiftSeconds = nil; sourcePresentationOrigin = 0
        latchedPresentationOrigin = nil; displayAxisIsItemAxis = false; setPresentationAxis(PresentationAxisMap())
        nativeClockSeconds = 0; isBuffering = false; residentPlaylistRanges = []; residentRanges = []; readerStall = .flowing
        resetSeekStateOnStop(keepsStashedSeek: keepsStashedSeek)
        cancelTask(&liveWindowTimerTask); cancelSidecarTask(); stopSubtitleDrainer(reason: .sessionStopped)
        resetSubtitleOCRState(); resetExternalStoreFillState(); resetBitmapTextRecognition()
        subtitleDrainTargets.removeAll(); softwareSubtitlePacketStore = nil
        activeEmbeddedSubtitleStreamIndex = -1; activeSubtitleTrackIndex = nil; loadedSidecarURL = nil; loadedSidecarHeaders = nil
        isSubtitleActive = false; subtitleCues = []; pgsStaleArrivalGates = [:]; sidecarASSHeader = nil
        secondarySidecarASSHeader = nil; isLoadingSubtitles = false; nativeSubtitleTrackTable = []
        nativeSubtitleReapplyOrdinal = nil; nativeSubtitleMarkerOrdinal = nil; resetNativeSubtitleSelectionState()
        nativeSubtitleTracks = []; nativeSubtitleReaderParams = nil; cancelNativeSubtitleReaders()
        nativeSubtitleRenditionAvailable = false; cancelSidecarTask(channel: .secondary); setSecondarySubtitleIdentity()
        loadedSecondarySidecarURL = nil; loadedSecondarySidecarHeaders = nil; isSecondarySubtitleActive = false
        secondarySubtitleCues = []; isLoadingSecondarySubtitles = false; activeAudioTrackIndex = nil
        discTitles = []; selectedDiscTitle = nil; discChapters = []; activeDiscTitleID = nil; sourceStartSeconds = 0
        isLive = false; isSequentialOrigin = false; liveWindow = nil; liveBehindWhenLastAdvancing = 0
        lastPublishedLivePlayhead = nil; lastLiveCadenceSamplePlayhead = nil; lastLiveCushionLogAt = nil
        liveThinRunwayNoted = false; liveRunwayHealthyGeneration = nil
        clock.update(sourceTime: 0, liveEdgeTime: 0, seekableLiveRange: .some(nil),
                     isAtLiveEdge: false, behindLiveSeconds: 0, bufferedPosition: 0)
    }

    func stopInternal(
        resetDisplayCriteria: Bool = true, keepNativeHost: Bool = false, keepCustomReader: Bool = false,
        keepCurrentItem: Bool = false, finalTeardown: Bool = false,
        cacheCleanupReason: SessionCacheCleanupReason = .sourceChanged, keepsStashedSeek: Bool = false
    ) {
        endRecordingIfRunning(reason: .sessionEnded); cancelAudioMenuPicks(); damagedStretches.removeAll()
        loadGeneration &+= 1
        remoteHLSPreparationTask?.cancel(); remoteHLSPreparationTask = nil
        remoteHLSSubtitleProxy?.server.relay?.stop(); clearDisplaySwitchGate()
        scrubPreviewSourceGeneration = UUID()
        resumeAfterInterruption = false; playDeferredByInterruption = false; audioInterruptionActive = false
        #if os(iOS) || os(tvOS)
        cancelTask(&audioSessionDeactivationTask)
        #endif
        cancelTask(&memoryProbeTask); cancelTask(&placementVerificationTask); cancelTask(&landingAxisTask)
        cancelTask(&liveOutageResumeWatcher); liveOutageSourceGivenUp = false
        cancelTask(&liveReloadWatchdogTask); cancelTask(&stallReengageTask); cancelTask(&itemDeathConfirmTask)
        masterFallbackUsed = false; masterRefusedByDisplay = false; masterRefusalCode = 0; masterReoffer = .unused
        if audioTapController != nil {
            EngineLog.emitLazy("[AetherEngine] audio tap torn down with the session (a reload finishes the stream; re-install to follow the new one)", category: .engine)
        }
        audioTapController?.teardown(); audioTapController = nil
        cancelAtmosConfirmation(); inFlightProbeDemuxer?.markClosed()
        liveTelemetrySampler?.stop(); liveTelemetrySampler = nil; diagnostics.liveTelemetry = nil

        endAirPlayItemSwapHold()
        nativeCancellables.removeAll()
        if keepCurrentItem && keepNativeHost { nativeHost?.prepareForItemHandover() } else { nativeHost?.tearDown() }
        if !keepNativeHost { nativeHost = nil; currentAVPlayer = nil }
        nativeVideoSession?.setNativeVideoFrameTimeObserver(nil); nativeVideoSession?.setVideoPacketMetadataObserver(nil)
        if diagnostics.sessionCacheStatus.route == .nativeRemoteHLS { diagnostics.sessionCacheStatus = .inactive }
        stopDualLayerOutputRoute()
        if case .error = state { nativeVideoSession?.parksSegmentsAtStop = false }
        else { nativeVideoSession?.parksSegmentsAtStop = cacheCleanupReason == .sessionStopped }
        nativeVideoSession?.stop(reason: cacheCleanupReason); nativeVideoSession = nil
        nativeSubtitleRenditionsServed = false; dolbyVisionConversion = nil; dolbyVisionFoldState = nil
        sessionTransient.resetForStop(); airPlayServedMasterToReceiver = false
        extractorYieldState.deactivate(); setPendingRecoverySeekTarget(nil)
        isSessionReady = false; isSourceSeekable = nil; hasFirstFrameReadyForDisplay = false
        hasTransportRolled = false; sessionPublishesVideoDisplaySignal = false
        if !keepsStashedSeek { pendingPreReadySeek = nil }
        liveItemAxisOffsetSeconds = 0; liveItemAxisOffsetGeneration = -1; liveRejoinPlacementGeneration = -1
        liveItemAxisStatedGeneration = -1; liveItemAxisArmedGeneration = -1; liveAcceptedItemGeneration = -1

        let scrubThumbs = scrubThumbnailExtractors; scrubThumbnailExtractors.removeAll()
        for entry in scrubThumbs { Task { await entry.extractor.shutdown() } }
        scrubToneMapper.reset()

        softwareCancellables.removeAll(); stopNowPlayingPublisher(clearCard: false)
        softwareClockSessionZero = nil; endClockHold(); softwareDisplaySize = nil
        activeUpscale = nil; activeVideoProcessing = nil; decodedVideoFormat = nil
        if let pipSource = softwarePiPSource {
            pipSource.endPictureInPicture()
            isResettingPictureInPictureForStop = true; pictureInPictureActive = false; isResettingPictureInPictureForStop = false
        }
        softwareHost?.setVideoFrameTimeObserver(nil); softwareHost?.stop(); softwarePiPSource = nil; softwareHost = nil

        captureNormalizationGainReport()
        audioCancellables.removeAll(); audioHost?.stop(); audioHost = nil
        audioNativeCancellables.removeAll(); audioAVPlayerActive = false; audioAVPlayerHost?.stop()

        if finalTeardown { releaseRendererChannelPreference(reason: "final teardown") }
        if finalTeardown && !keepNativeHost {
            let coordinator = SharedOutputCoordinator.shared
            let label = coordinator.label(for: ObjectIdentifier(self))
            let outcome = coordinator.leave(ObjectIdentifier(self), releasesSession: deactivatesAudioSessionOnStop)
            switch outcome {
            case .othersRemain(let count):
                EngineLog.emitLazy("[SharedOutput] \(label) left, \(count) still active, session kept", category: .engine)
            case .lastOut(let release):
                EngineLog.emitLazy("[SharedOutput] \(label) left last, release=\(release)", category: .engine)
            case .notMember: break
            }
            #if os(iOS) || os(tvOS)
            if Self.shouldDeactivateAudioSession(after: outcome) { scheduleAudioSessionDeactivation() }
            #endif
        }

        if !keepCustomReader {
            if let ingest = customReader as? HLSLiveIngestReader { ingest.invalidateTransport() } else { customReader?.close() }
            customReader = nil; customFormatHint = nil; customSourceIsSeekable = false
        }
        if resetDisplayCriteria {
            discardDisplayPreparation()
            resetDisplayCriteriaRespectingOthers()
        }
        resetSessionPipelineState(keepsStashedSeek: keepsStashedSeek)
    }
}

/// Forward clamp reported when a live resume finds its paused playhead evicted from the DVR window (AE#444 / Sodalite#104).
public struct LiveResumeClamp: Sendable, Equatable {
    public let skippedSeconds: Double
    public let behindLiveSeconds: Double

    public init(skippedSeconds: Double, behindLiveSeconds: Double) {
        self.skippedSeconds = skippedSeconds
        self.behindLiveSeconds = behindLiveSeconds
    }
}

// MARK: - Errors

public enum AetherEngineError: Error, LocalizedError {
    case noVideoStream
    case noAudioStream
    case hlsPlaylistOnRawLivePath
    case dolbyVisionUnplayableOnSoftwarePath(profile: String)
    case loadIdentityNotCorrectable(fields: [String])
    case sessionNotReloadable(SessionReloadRefusal)
    case timelineOriginNeedsRemoteHLS
    case timelineOriginRelayUnavailable
    case proxiedOriginRelayUnavailable
    case encryptedWithoutKey
    case decryptionFailed

    public var errorDescription: String? {
        switch self {
        case .noVideoStream:
            return "No video stream in source"
        case .noAudioStream:
            return "No audio stream in source"
        case .hlsPlaylistOnRawLivePath:
            return "HLS playlist supplied to the raw live path. Use LoadOptions.nativeRemoteHLS or HLSLiveIngestReader for m3u8 sources."
        case .dolbyVisionUnplayableOnSoftwarePath(let profile):
            return "Dolby Vision Profile \(profile) has no compatible base layer and cannot be color-correctly decoded on the software playback path"
        case .loadIdentityNotCorrectable(let fields):
            let named = "LoadOptions." + fields.joined(separator: ", LoadOptions.")
            return fields.count == 1
                ? "\(named) names the session and cannot be changed by a session-preserving reload; load the source again to change it"
                : "\(named) name the session and cannot be changed by a session-preserving reload; load the source again to change them"
        case .sessionNotReloadable(let refusal):
            return "The session cannot be rebuilt at its current position: \(refusal)"
        case .timelineOriginNeedsRemoteHLS:
            return "timelineOrigin needs LoadOptions.nativeRemoteHLS and a URL source"
        case .timelineOriginRelayUnavailable:
            return "The local relay for timelineOrigin could not start"
        case .proxiedOriginRelayUnavailable:
            return "The local relay for a source behind EngineNetwork.proxyConfigurations could not start"
        case .encryptedWithoutKey:
            return "The source is encrypted and LoadOptions.decryption holds no key for it"
        case .decryptionFailed:
            return "The key in LoadOptions.decryption does not decrypt the source"
        }
    }
}
