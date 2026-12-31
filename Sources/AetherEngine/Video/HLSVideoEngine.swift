import AVFoundation
import Foundation
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// HLS-fMP4 loopback session: `MP4SegmentMuxer` fed by `Demuxer`, fragments stored in `SegmentCache`,
/// served to AVPlayer by `HLSLocalServer`.
public final class HLSVideoEngine: @unchecked Sendable {

    // MARK: - Errors & Nested Value Types

    public enum HLSVideoEngineError: Error, CustomStringConvertible, LocalizedError {
        case openFailed(reason: String), noVideoStream, unsupportedCodec(rawCodecID: UInt32), zeroDuration
        case unsupportedDVProfile(profile: Int, compatID: Int), muxerInit(underlying: Error), alreadyStarted, notStarted

        public var description: String {
            switch self {
            case .openFailed(let r): return "HLSVideoEngine: open failed (\(r))"
            case .noVideoStream: return "HLSVideoEngine: source has no video stream"
            case .unsupportedCodec(let id): return "HLSVideoEngine: unsupported codec id \(id) (only HEVC and H.264 supported)"
            case .zeroDuration: return "HLSVideoEngine: source has zero duration (cannot build segment plan)"
            case .unsupportedDVProfile(let p, let c): return "HLSVideoEngine: unsupported Dolby Vision profile \(p).\(c)"
            case .muxerInit(let e): return "HLSVideoEngine: muxer init failed (\(e))"
            case .alreadyStarted: return "HLSVideoEngine: session already started"
            case .notStarted: return "HLSVideoEngine: session not started"
            }
        }
        public var errorDescription: String? { description }
    }

    /// Deep copy of `AVCodecParameters` decoupled from `Demuxer` lifetime across live reopens.
    final class OwnedCodecParameters: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<AVCodecParameters>
        init?(copying src: UnsafePointer<AVCodecParameters>) {
            guard let copy = avcodec_parameters_alloc() else { return nil }
            guard avcodec_parameters_copy(copy, src) >= 0 else {
                var c: UnsafeMutablePointer<AVCodecParameters>? = copy
                avcodec_parameters_free(&c); return nil
            }
            self.ptr = copy
        }
        deinit { var p: UnsafeMutablePointer<AVCodecParameters>? = ptr; avcodec_parameters_free(&p) }
    }

    struct VODSourceFailure: Error, LocalizedError {
        let code: Int32; let reason: String; let kind: PlaybackErrorKind
        var errorDescription: String? { "\(reason) (code \(code))" }
        var errorInfo: PlaybackErrorInfo {
            PlaybackErrorInfo(kind: kind, message: "\(reason) (code \(code))", underlyingCode: Int(code))
        }
    }

    struct SessionCacheBudgetResolution: Sendable, Equatable {
        let requestedBytes: Int?; let volumeSafetyLimitBytes: Int, baseEffectiveBytes: Int
        var enforcedBytes: Int { requestedBytes == nil ? baseEffectiveBytes : max(1, baseEffectiveBytes) }
    }

    struct ParkingOutputConfiguration: Equatable, Sendable {
        let dvModeAvailable: Bool, displaySupportsHDR: Bool, keepDvh1TagWithoutDV: Bool, forceDolbyVisionOnNonDVDisplay: Bool
        let forcedDolbyVisionYieldsToHDR10Plus: Bool
        let dolbyVisionHandling: DolbyVisionHandling
        let dolbyVisionRPUProfile: Int?
        let measuredFrameRate: [Int32]?
        let matchContentEnabled: Bool, panelIsInHDRMode: Bool, panelPresentsHDR: Bool
        let audioSourceStreamIndexOverride: Int32?
        let audioBridgeMode: AudioBridgeMode
        let objectAudioRendering: ObjectAudioRendering
        let rendersDTSXObjectAudio: Bool, foldsDolbyVisionFEL: Bool
        let stereoPresentation: StereoPresentation
        let stereoOnAnySystem: Bool
        let audioDelaySeconds: Double
        let audioShaping: AudioShaping
        let servesSegmentsProgressively: Bool
    }

    public struct DiagnosticStats {
        public let segmentCacheCount: Int, segmentCacheBytes: Int, producerPacketsWritten: Int
        public let avioBytesFetched: Int64
        public let audioFifoSamples: Int, audioBridgeFifoBytes: Int, audioBridgeSwrBytes: Int
        public var audioBridgeTotalBytes: Int { audioBridgeFifoBytes + audioBridgeSwrBytes }
        public let muxerLifetimeFragmentBytes: Int, muxerFragmentCuts: Int, serverConnectionCount: Int
        public let serverLifetimeBytesSent: Int, serverSendfileBytesSent: Int, packetsAlive: Int, packetsTotalAllocs: Int, producerRestartCount: Int
        public let lastAVGapMs: Double
        public let serverRequestCount: Int
    }

    struct ScrubThumbnailSource: Sendable {
        let segmentIndex: Int; let startSeconds: Double, durationSeconds: Double
        let carriedOffset: Double?; let identity: String; let initData: Data; let segmentURL: URL
        /// Where the segment is held in memory. `segmentURL` is then only its name.
        var buffer: SegmentBuffer?
        func segmentData() -> Data? {
            if let buffer { return buffer.read() }
            return try? Data(contentsOf: segmentURL, options: .alwaysMapped)
        }
        func makeReader() -> DataIOReader? { segmentData().map { DataIOReader(parts: [initData, $0]) } }
    }

    struct CompositorPreviewFile: Sendable { let url: URL; let startSeconds: Double, durationSeconds: Double }

    struct StillLadderFrame: Sendable {
        let segmentIndex: Int; let startSeconds: Double, durationSeconds: Double; let initData: Data, fragment: Data
        func makeReader() -> DataIOReader { DataIOReader(parts: [initData, fragment]) }
    }

    struct PublishedPlacement: Sendable {
        let index: Int; let advertisedStart: Double; let epoch: EpochAxis
        var worth: Double { epoch.openingSourceAxis }
        let assumedBase: Double, offsetInForce: Double; let deliverySerialAtCompose: Int
    }

    struct PlacementReading: Equatable { let base: Double, axis: Double, seam: Double, residual: Double }

    enum DisplacementTeaching: Equatable {
        case taught(sample: Double, moved: Bool)
        case notTaught(standing: Double)

        var clause: String {
            switch self {
            case .taught(let sample, let moved):
                return moved
                    ? "taught the distance \(String(format: "%.3f", sample))s"
                    : "taught the standing distance \(String(format: "%.3f", sample))s again"
            case .notTaught(let standing):
                return "taught nothing, read off a rebuilt timeline; the distance stays \(String(format: "%.3f", standing))s"
            }
        }
    }

    enum ReadingSource: Sendable { case ownRun, rebuiltTimeline }

    struct RecutMark: Equatable, Sendable {
        let index: Int
        private(set) var producerEpoch: UInt64? = nil
        init(index: Int) { self.index = index }

        func installing(producerEpoch epoch: UInt64, at restartIndex: Int) -> RecutMark? {
            guard restartIndex == index else { return producerEpoch == nil ? self : nil }
            var bound = self; bound.producerEpoch = epoch; return bound
        }
        func isOpened(byProducerEpoch epoch: UInt64, at gateIndex: Int) -> Bool {
            producerEpoch == epoch && gateIndex == index
        }
    }

    struct ParkingSnapshot: Sendable {
        let key: ParkedSegmentSession.Key; let plan: [Segment]; let epochAxis: EpochAxisTable
        let playlistShiftSeconds: Double; let subtitles: SubtitlePacketStore
        let unindexedSource: ParkedSegmentSession.UnindexedSource?
        let store: ParkedSegmentSessionStore; let storeLook: UInt64
    }

    public typealias CustomSourceReopenFactory = @Sendable () -> (reader: IOReader, formatHint: String?)?

    // MARK: - Cohesive Locked State Structs
    // Lock order: restartGate (NSLock) -> sessionLock -> leaf locks (axisState, observerState,
    // residentRangesState, previewState, stillLadderState, panelPresentsHDRFlag, gateOpenCondition,
    // iFrameLinkCondition). subtitleTapLock (NSLock) serializes subtitle decoder calls independently.

    struct SessionState {
        // A snapshot borrows codec pointers and the audio bridge. Stop interrupts I/O
        // immediately, but releases those resources only when all borrowers return.
        var producerOperations = DispatchGroup()
        var demuxer: Demuxer? = nil, cache: SegmentCache? = nil, producer: HLSSegmentProducer? = nil
        var server: HLSLocalServer? = nil, provider: VideoSegmentProvider? = nil
        var savedVideoConfig: HLSSegmentProducer.StreamConfig? = nil, savedAudioConfig: HLSSegmentProducer.AudioConfig? = nil
        var audioBridge: (any AudioTranscodingBridge)? = nil
        var sideAudioDemuxer: Demuxer? = nil, preopenedDemuxer: Demuxer? = nil, videoTranscoder: VideoTranscoder? = nil
        var ownedCodecParams: [OwnedCodecParameters] = [], segmentPlan: [Segment] = []
        var pumpRunStartIndex: Int? = nil
        var reopenDemuxer: Demuxer? = nil, restartReopenDemuxer: Demuxer? = nil, reopenCustomReader: IOReader? = nil
        var iFrameRendition: IFrameRendition? = nil, previewKeyframes: IFrameRendition? = nil
        var previewKeyframeBuilder: PreviewKeyframeBuilder? = nil
        var stillLadderEligible = false, iFramePrefetchActive = false
        var stillLadderSource: (keyframes: IFrameRendition, builder: PreviewKeyframeBuilder)? = nil
        var nativeSubtitleCueStoresForSession: [NativeSubtitleCueStore] = []
        var nativeSubtitleLanguagesForSession: [String?] = []
        var nativeSubtitleRenditionInfosForSession: [NativeSubtitleRenditionInfo] = []
        var nativeSubtitleSourceStreamIndicesForSession: [Int32?] = []
        var readAheadRestartTargets: Set<Int> = []
        /// A lost source waiting for the stored media to run low: its session, and the segments stored when it was lost.
        var lostSourceWait: (epoch: UInt64, stored: Int)? = nil
        /// `totalStoredCount` when the source last failed. Until more is stored, what is held cannot be loaded again.
        var storedAtSourceFailure: Int? = nil
        var liveRetentionScheduled = false; var liveRetentionRevision: UInt64 = 0
        var vodVideoConfigurationMismatch: (epoch: UInt64, summary: String)? = nil
        var vodSourceFailure: VODSourceFailure? = nil
        var retentionBudgetBytes = 0, sessionCacheBaseEffectiveBytes = 0
        var sessionCacheVolumeSafetyLimitBytes: Int? = nil
        var retentionClaim: RetentionClaims.Claim? = nil
        var restartCoalescer = RestartCoalescer(); var sessionEpoch: UInt64 = 0
        var consecutiveWedgeReanchors = 0; var lastWedgeReanchorPosition = -Double.greatestFiniteMagnitude
        var muxerFailureReviveGate = ReviveBudget(maxAttempts: 2)
        var readErrorReviveGate = ReviveBudget(maxAttempts: 2, reset: .onProgress, ceiling: HLSVideoEngine.readErrorReviveCeiling)
        var rateLimitReviveGate = RefusingSourceReviveBudget()
        var credentialReviveGate = ReviveBudget(maxAttempts: 3, reset: .onProgress)
        var mainDemuxerSuspectDead = false, sessionAudioMoovPrimeUnobtainable = false
        var sessionAudioMoovPrimeFrame: [UInt8]? = nil
        var audioSampleEntryPrimeGate = ReviveBudget(maxAttempts: 1)
        var gateStarvationReviveGate = ReviveBudget(maxAttempts: 2)
        var barrenReopenCycles = 0, lastReopenSegmentCount = -1, liveMuxerRebuildCycles = 0, lastMuxerRebuildSegmentCount = -1
        var liveRecoveryHasVerifiedReplay = false, liveSourceRequiresNegotiation = false
        var liveRecoveryProducer: HLSSegmentProducer? = nil
    }

    private struct SegmentDelivery: Sendable { let serial: Int; let delivered: Bool; let audioLeadIn: Double? }

    private struct AxisState: Sendable {
        var playlistShiftSeconds: Double = 0, placementOffsetSeconds: Double = 0, lastPlacementDisplacement: Double = 0
        var epochAxisByIndex = EpochAxisTable()
        var segmentDeliveryByIndex: [Int: SegmentDelivery] = [:]
        var segmentDeliverySerial = 0, lastPlacedIndex: Int = .min
        var lastPublishedPlacement: PublishedPlacement? = nil
        var firstDeliveredIndexSinceSeek: Int? = nil, recutMark: RecutMark? = nil, installedProducerEpoch: UInt64? = nil
    }

    private struct ObserverState {
        var nativeVideoFrameTimeObserver: NativeVideoFrameTimeObserver? = nil
        var videoPacketTap: VideoPacketTap? = nil
        var videoPacketMetadataObserver: VideoPacketMetadataObserver? = nil
        var hasReportedHDR10Plus = false, silentBridgeFailureSurfaced = false
        var retiredDemuxerBytes: Int64 = 0; var retiredMuxedBytes = 0, retiredProducerRestarts = 0
    }

    private struct ResidentRangesState {
        var timer: DispatchSourceTimer? = nil; var pending = false
        var observer: (@Sendable ([ClosedRange<Double>]) -> Void)? = nil
    }
    private struct PreviewState {
        var files: [(identity: String, file: CompositorPreviewFile)] = []
        var serial = 0, request = 0; var holdURL: URL? = nil
    }
    private struct StillLadderState: Sendable {
        var cached: Set<Int> = []; var failures: [Int: Int] = [:]
        var readInFlight = false, complete = false
        var startedAt: DispatchTime? = nil, lastRungAt: DispatchTime? = nil, playhead: Double? = nil
    }
    private struct PreparedServe {
        let codecpar: UnsafeMutablePointer<AVCodecParameters>; let demuxer: Demuxer; let plan: [Segment]
        let segmentCache: SegmentCache; let server: HLSLocalServer; let provider: VideoSegmentProvider
        let frameRate: Double?; let servedAudioLanguage: String?; let servedAudioIsAtmosStreamCopy: Bool
        let videoRange: HLSVideoRange; let dvVariant: DVVariant; let convertP7ToProfile81: Bool
    }
    private struct CleanupBundle: @unchecked Sendable {
        let producerOperations: DispatchGroup
        let p: HLSSegmentProducer?, s: HLSLocalServer?, c: SegmentCache?, ab: (any AudioTranscodingBridge)?
        let d: Demuxer?, sd: Demuxer?, preopened: Demuxer?, prov: VideoSegmentProvider?
        let iFrames: IFrameRendition?, previewFrames: IFrameRendition?, previewBuilder: PreviewKeyframeBuilder?
        let ladder: (keyframes: IFrameRendition, builder: PreviewKeyframeBuilder)?
        let transcoder: VideoTranscoder?; let ownedParams: [OwnedCodecParameters]
        let reopening: Demuxer?, restartReopening: Demuxer?, reopenReader: IOReader?
        let cacheEffectiveBudget: Int; let cacheVolumeSafetyLimit: Int?
    }

    private let sessionLock = OSAllocatedUnfairLock<SessionState>(uncheckedState: SessionState())
    private let axisState = OSAllocatedUnfairLock(initialState: AxisState())
    private let observerState = OSAllocatedUnfairLock<ObserverState>(uncheckedState: ObserverState())
    private let subtitleTapLock = NSLock()
    private var subtitleTapRoutes: [Int32: (decoder: EmbeddedSubtitleDecoder, store: NativeSubtitleCueStore)] = [:]
    private let residentRangesState = OSAllocatedUnfairLock<ResidentRangesState>(uncheckedState: ResidentRangesState())
    private let previewState = OSAllocatedUnfairLock<PreviewState>(uncheckedState: PreviewState())
    private let stillLadderState = OSAllocatedUnfairLock(initialState: StillLadderState())
    private let panelPresentsHDRFlag: OSAllocatedUnfairLock<Bool>
    private let restartGate = NSLock()
    // Competing lazy readers would share one directory. Closing the losing
    // candidate could otherwise delete the installed reader's payloads.
    private let previewSetupLock = NSLock()
    private let gateOpenCondition = NSCondition()
    private var lastGateOpen: (index: Int, axis: EpochAxis)? = nil
    private let iFrameLinkCondition = NSCondition()
    private var iFrameLinkGeneration: UInt64 = 0

    @inline(__always) func withSession<R>(_ body: (inout SessionState) throws -> R) rethrows -> R {
        try sessionLock.withLockUnchecked(body)
    }
    func installProducerLocked(_ prod: HLSSegmentProducer?, in s: inout SessionState) {
        s.producer = prod; axisState.withLock { $0.installedProducerEpoch = prod?.epoch }
    }
    private func signalIFrameLinkWaiters() {
        iFrameLinkCondition.lock(); iFrameLinkGeneration &+= 1; iFrameLinkCondition.broadcast(); iFrameLinkCondition.unlock()
    }

    // MARK: - Constants

    static let jocCoreOnlyPipelineDescription = "Stream-copy (EAC3 5.1 core; Atmos objects decode silent)"
    static let companionWithoutAudioReason = "demuxed-audio companion has no audio stream"
    nonisolated static let compositorPreviewFileLimit = 12
    static let maxConsecutiveWedgeReanchors = 5, foldsProvingUnrecoverableGap = 2, defaultRetentionCapWindowCeiling = 150
    static let liveReopenMaxAttempts = 6, maxBarrenReopenCycles = 3, maxLiveMuxerRebuildCycles = 3
    static let readErrorReviveCeiling = ReviveBudget.Ceiling(maxRevives: 5, windowSeconds: 600)
    static let consumerReengageGraceSeconds: TimeInterval = 6.0, cuePrewarmTimeout: TimeInterval = 10.0, recutGateWaitSeconds: TimeInterval = 2.0
    /// Segment length on a trusted keyframe index. AVPlayer fetches the whole segment a start or a seek lands in
    /// before its first picture: 13 MB on a 25 Mbit/s film with 4 s segments, half that with 2 s ones.
    static let keyframePlanSegmentDuration: Double = 2.0
    static let targetSegmentDuration: Double = 4.0, fastZapLiveCutTargetSeconds: Double = 0.5, cuePrewarmTargetSeconds: Double = 0.001
    static let maxPlacementDisplacementSeconds = 0.25, axisSnapsBelowSeconds = 1.0, axisRepublishEpsilonSeconds = 0.001
    static let seekLandingMatchSeconds = 0.002, placementSeamToleranceSeconds = 0.5, coldSeekLookbackSeconds: Double = 4.0
    private static let producerEpochs = FrameTimeSequence()
    static let builtInPanelEngagesOnDemand: Bool = {
        #if os(iOS) || os(macOS)
        return true
        #else
        return false
        #endif
    }()

    // MARK: - Configuration & Session Properties

    let sourceURL: URL, refusalBooksURL: URL
    var requestHeaders: RequestHeaderStore
    var sourceHTTPHeaders: [String: String] { requestHeaders.current }
    private let videoTranscodeCodec: VideoTranscodeCodec?
    var transcodeDeinterlace = DeinterlaceConfig()
    private let dvModeAvailable: Bool, keepDvh1TagWithoutDV: Bool, matchContentEnabled: Bool, displaySupportsHDR: Bool, panelIsInHDRMode: Bool
    let forceDolbyVisionOnNonDVDisplay: Bool, forcedDolbyVisionYieldsToHDR10Plus: Bool, stereoOnAnySystem: Bool
    let dolbyVisionHandling: DolbyVisionHandling; let stereoPresentation: StereoPresentation
    let dolbyVisionRPUProfile: Int?; let measuredFrameRate: AVRational?
    let pulldownLatch = PulldownCadenceLatch()
    var effectiveDvMode: Bool { dvModeAvailable || keepDvh1TagWithoutDV }
    private let audioSourceStreamIndexOverride: Int32?
    let undecodableAudioStreamIndices: Set<Int32>
    let forwardWindowSegments: Int
    /// The windows in this plan's segments (`plannedSegments(covering:plan:durationSeconds:)`).
    lazy var plannedForwardWindow = forwardWindowSegments
    var plannedBackwardWindow = SegmentCache.defaultBackwardWindow
    private let requestedSessionCacheBudgetBytes: Int?, sessionCacheHardLimitBytes: Int?, sessionCacheFreeReserveBytes: Int
    private let segmentMemoryLimits: SegmentMemoryLimits?
    let isLiveSession: Bool, sourceReopenableByURL: Bool, liveSourceAnnouncesDiscontinuities: Bool
    let heldSourceConnection: Bool, sequentialOrigin: Bool, rendersDTSXObjectAudio: Bool, foldsDolbyVisionFEL: Bool
    private let liveJoinProfile: LiveJoinProfile
    private let liveStartupGraceSeconds: TimeInterval?, liveStartupSingleSegmentMinimumSeconds: TimeInterval?
    private let liveEdgeCushionSeconds: Double?, dvrWindowSeconds: Double?, blockingReloadOverride: Bool?
    let liveCutTargetSeconds: Double
    let customSourceReopenFactory: CustomSourceReopenFactory?
    let liveReopenURL: (@Sendable (URL) -> URL?)?
    private let companionAudioReader: IOReader?; private let liveCadencePolicy: LiveCadencePolicy?
    let audioBridgeMode: AudioBridgeMode; let objectAudioRendering: ObjectAudioRendering
    let openProfile: DemuxerOpenProfile, companionOpenProfile: DemuxerOpenProfile
    let declaredDurationSeconds: Double?
    var sequentialOriginPinsProducerToZero: Bool { sequentialOrigin && !isLiveSession }

    let nativeLiveDVRPolicy = LiveDVRRetentionPolicy()
    private let liveRetentionQueue = DispatchQueue(label: "com.aetherengine.live-retention", qos: .utility)
    private let residentRangesPublishQueue = DispatchQueue(label: "aether.residentranges.publish", qos: .utility)
    private let stillLadderQueue = DispatchQueue(label: "aether.still-ladder", qos: .utility)
    let subtitlePacketStore = SubtitlePacketStore(), playedMediaLedger = PlayedMediaLedger()

    private var packedSideAudioStartPts: Int64? = nil
    private var packedSideAudioFallbackDurationPts: Int64 = 0, videoFallbackDurationPts: Int64 = 40
    private var audioFallbackDurationPts: Int64 = 0, firstKeyframePts: Int64 = 0
    private var sourceVideoTbSeconds: Double = 1.0 / 1000.0
    private var sourceBitrate: Int64 = 0; private var sourcePeakBitrate: Int64? = nil
    private var previewReadsSource = false
    private var parkedCandidate: ParkedSegmentSession? = nil, preparedServe: PreparedServe? = nil

    public private(set) var activeAudioSourceStreamIndex: Int32 = -1
    public private(set) var companionAudioTracks: [TrackInfo] = []
    public private(set) var firstKeyframeSeconds: Double = 0, sourceStartSeconds: Double = 0
    public private(set) var servingMasterPlaylist = false
    public internal(set) var audioPipelineDescription: String? = nil
    public internal(set) var audioDelivery: AudioDelivery = .none
    public internal(set) var audioShapingApplied = false, audioIsAtmosStreamCopy = false
    public var initialStartSeconds: Double? = nil, audioDelaySeconds: Double = 0, audioShaping = AudioShaping()
    private(set) var stereoSignal: StereoVideoSignal? = nil, servesComposableDolbyVisionRecord = false
    private(set) var openedSourceIsSeekable = false, yieldsStills = true, previewNeedsCompositor = false
    private(set) var iFrameRenditionVerdict: IFrameRenditionEligibility.Verdict = .absent(.notRequested)
    private(set) var initialProducerBaseIndex = 0, unindexedSource: ParkedSegmentSession.UnindexedSource? = nil
    private(set) var servedSourceIsHDR = false, servedVideoIsH264 = false
    private(set) var servedVideoRange: HLSVideoRange = .sdr, servedDolbyVisionNeedsMasterBrand = false
    private(set) var servedDolbyVisionConversion: DolbyVisionConversion? = nil
    var jocObjectsProbe: EAC3JOCObjectsProbe? = nil
    var audioIsRenderedBed = false, audioIsWidePCM = false, audioIsConfirmedDTSX = false
    var videoStreamIndex: Int32 = -1, closedCaptionStreamIndexForSession: Int32 = -1
    var enableNativeSubtitleTrackForSession = false, iFramePlaylistRequested = false
    var customIFrameReader: (reader: IOReader, formatHint: String?)? = nil
    var generatesBackgroundScrubPreviews = true, nativeSubtitleDefaultOrdinal = 0, nativeSubtitleWholeProgram = false
    var subtitleStreamStartSeconds: Double = 0, demuxerAtInitialProducerStart = false
    var audioTrackChoicesForSession: [AudioRenditionChoice] = []
    var closedCaptionObserverForSession: (@Sendable (UnsafePointer<AVPacket>, AVRational) -> Void)? = nil
    var a53CaptionObserverForSession: (@Sendable ([CCDataParser.CCTriplet], Int64, Int64, AVRational) -> Void)? = nil
    var stripsHDR10Plus = false, preserveASSMarkupForSubtitleTap = false
    var teletextPageForSubtitleTap: Int? = nil
    var planBoundariesClaimRandomAccess = false, planBoundaryAxis: PlanBoundaryAxis = .decode
    var planKeyframeReachTicks: [Int64] = [], planKeyframeAdvanceTicks: Int64 = 0
    var servesSegmentsProgressively = true, keepsMediaPlaylistRoute = false
    var parkingOptions: LoadOptions? = nil, parksSegmentsAtStop = false
    var parkingStore: ParkedSegmentSessionStore = .shared

    public var onSessionCacheStatusChanged: (@Sendable (SessionCacheStatus) -> Void)? = nil
    var onAudioPipelineDescriptionChanged: (@Sendable (String) -> Void)? = nil
    var onPlaylistShiftChanged: (@Sendable (Double, Double) -> Void)? = nil
    var sideReaderLinkGate: SideReaderLinkGate? = nil
    var onSeekStateChanged: (@Sendable (Bool, Double?) -> Void)? = nil
    var onNetworkPhaseChanged: (@Sendable (ReaderNetworkPhase) -> Void)? = nil
    var currentPlaybackPositionProvider: (@Sendable () -> Double?)? = nil
    var playIntentProvider: (@Sendable () -> Bool)? = nil {
        didSet {
            let (dem, prod) = withSession { ($0.demuxer, $0.producer) }
            dem?.playIntentProvider = playIntentProvider; prod?.wantsToPlayProvider = playIntentProvider
            prod?.notifyPlayIntentChanged()
        }
    }
    var consumerBufferedSecondsProvider: (@Sendable () -> Double?)? = nil, readAheadLimitProvider: (@Sendable () -> Double?)? = nil
    var hasStartedRenderingProvider: (@Sendable () -> Bool)? = nil
    var recoverySeekTargetProvider: (@Sendable () -> Double?)? = nil
    var onPlaylistShiftRebased: (@Sendable (Double, Double) -> Void)? = nil
    var onLivePlaylistRenewal: (@Sendable () -> Void)? = nil
    var onLiveSourceReset: (@Sendable () -> Void)? = nil
    var onLiveSourceReplayExhausted: (@Sendable () -> Void)? = nil
    var onLiveSourceReopening: (@Sendable () -> Void)? = nil
    var onLiveJoinWithoutEntryPoint: (@Sendable () -> Void)? = nil
    var onLiveAudioDecodesNothing: (@Sendable (Int32, String) -> Void)? = nil
    var onVODSourceFailed: (@Sendable (Int32, String, PlaybackErrorKind) -> Void)? = nil
    var onVODVideoConfigurationChanged: (@Sendable (UInt64, String) -> Void)? = nil
    var onConsumerReengageNeeded: (@Sendable (Double) -> Void)? = nil
    var onDamagedStretch: (@Sendable (_ fromSourceSeconds: Double, _ resumeSourceSeconds: Double) -> Void)? = nil
    var onSkipPastDamage: (@Sendable (_ sourceSeconds: Double) -> Void)? = nil
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)? = nil
    var onDolbyVisionFoldState: (@Sendable (DolbyVisionFoldState) -> Void)? = nil

    // MARK: - Locked Property Accessors

    var demuxer: Demuxer? { get { withSession { $0.demuxer } } set { withSession { $0.demuxer = newValue } } }
    var cache: SegmentCache? { get { withSession { $0.cache } } set { withSession { $0.cache = newValue } } }
    var producer: HLSSegmentProducer? {
        get { withSession { $0.producer } }
        set { withSession { installProducerLocked(newValue, in: &$0) } }
    }
    var provider: VideoSegmentProvider? { get { withSession { $0.provider } } set { withSession { $0.provider = newValue } } }
    var savedVideoConfig: HLSSegmentProducer.StreamConfig? { get { withSession { $0.savedVideoConfig } } set { withSession { $0.savedVideoConfig = newValue } } }
    var savedAudioConfig: HLSSegmentProducer.AudioConfig? { get { withSession { $0.savedAudioConfig } } set { withSession { $0.savedAudioConfig = newValue } } }
    var audioBridge: (any AudioTranscodingBridge)? { get { withSession { $0.audioBridge } } set { withSession { $0.audioBridge = newValue } } }
    var sideAudioDemuxer: Demuxer? { get { withSession { $0.sideAudioDemuxer } } set { withSession { $0.sideAudioDemuxer = newValue } } }
    var reopenDemuxer: Demuxer? { get { withSession { $0.reopenDemuxer } } set { withSession { $0.reopenDemuxer = newValue } } }
    var reopenCustomReader: IOReader? { get { withSession { $0.reopenCustomReader } } set { withSession { $0.reopenCustomReader = newValue } } }
    var segmentPlan: [Segment] { get { withSession { $0.segmentPlan } } set { withSession { $0.segmentPlan = newValue } } }
    var nativeSubtitleCueStoresForSession: [NativeSubtitleCueStore] { get { withSession { $0.nativeSubtitleCueStoresForSession } } set { withSession { $0.nativeSubtitleCueStoresForSession = newValue } } }
    var nativeSubtitleLanguagesForSession: [String?] { get { withSession { $0.nativeSubtitleLanguagesForSession } } set { withSession { $0.nativeSubtitleLanguagesForSession = newValue } } }
    var nativeSubtitleRenditionInfosForSession: [NativeSubtitleRenditionInfo] { get { withSession { $0.nativeSubtitleRenditionInfosForSession } } set { withSession { $0.nativeSubtitleRenditionInfosForSession = newValue } } }
    var nativeSubtitleSourceStreamIndicesForSession: [Int32?] { get { withSession { $0.nativeSubtitleSourceStreamIndicesForSession } } set { withSession { $0.nativeSubtitleSourceStreamIndicesForSession = newValue } } }
    var consecutiveWedgeReanchors: Int { get { withSession { $0.consecutiveWedgeReanchors } } set { withSession { $0.consecutiveWedgeReanchors = newValue } } }
    var lastWedgeReanchorPosition: Double { get { withSession { $0.lastWedgeReanchorPosition } } set { withSession { $0.lastWedgeReanchorPosition = newValue } } }
    var muxerFailureReviveGate: ReviveBudget { get { withSession { $0.muxerFailureReviveGate } } set { withSession { $0.muxerFailureReviveGate = newValue } } }
    var readErrorReviveGate: ReviveBudget { get { withSession { $0.readErrorReviveGate } } set { withSession { $0.readErrorReviveGate = newValue } } }
    var rateLimitReviveGate: RefusingSourceReviveBudget { get { withSession { $0.rateLimitReviveGate } } set { withSession { $0.rateLimitReviveGate = newValue } } }
    var credentialReviveGate: ReviveBudget { get { withSession { $0.credentialReviveGate } } set { withSession { $0.credentialReviveGate = newValue } } }
    var mainDemuxerSuspectDead: Bool { get { withSession { $0.mainDemuxerSuspectDead } } set { withSession { $0.mainDemuxerSuspectDead = newValue } } }
    var sessionAudioMoovPrimeFrame: [UInt8]? { get { withSession { $0.sessionAudioMoovPrimeFrame } } set { withSession { $0.sessionAudioMoovPrimeFrame = newValue } } }
    var sessionAudioMoovPrimeUnobtainable: Bool { get { withSession { $0.sessionAudioMoovPrimeUnobtainable } } set { withSession { $0.sessionAudioMoovPrimeUnobtainable = newValue } } }
    var audioSampleEntryPrimeGate: ReviveBudget { get { withSession { $0.audioSampleEntryPrimeGate } } set { withSession { $0.audioSampleEntryPrimeGate = newValue } } }
    var gateStarvationReviveGate: ReviveBudget { get { withSession { $0.gateStarvationReviveGate } } set { withSession { $0.gateStarvationReviveGate = newValue } } }
    var barrenReopenCycles: Int { get { withSession { $0.barrenReopenCycles } } set { withSession { $0.barrenReopenCycles = newValue } } }
    var liveRecoveryHasVerifiedReplay: Bool { get { withSession { $0.liveRecoveryHasVerifiedReplay } } set { withSession { $0.liveRecoveryHasVerifiedReplay = newValue } } }
    var liveSourceRequiresNegotiation: Bool { get { withSession { $0.liveSourceRequiresNegotiation } } set { withSession { $0.liveSourceRequiresNegotiation = newValue } } }
    var liveRecoveryProducer: HLSSegmentProducer? { get { withSession { $0.liveRecoveryProducer } } set { withSession { $0.liveRecoveryProducer = newValue } } }
    var lastReopenSegmentCount: Int { get { withSession { $0.lastReopenSegmentCount } } set { withSession { $0.lastReopenSegmentCount = newValue } } }
    var liveMuxerRebuildCycles: Int { get { withSession { $0.liveMuxerRebuildCycles } } set { withSession { $0.liveMuxerRebuildCycles = newValue } } }
    var lastMuxerRebuildSegmentCount: Int { get { withSession { $0.lastMuxerRebuildSegmentCount } } set { withSession { $0.lastMuxerRebuildSegmentCount = newValue } } }

    var videoTranscodeStatus: VideoTranscodeStatus? { withSession { $0.videoTranscoder }?.status }
    var iFrameRenditionWithheld: Bool { withSession { $0.server }?.iFrameRenditionWithheld ?? false }
    var servedAudioPipelineDescription: String? {
        jocObjectsProbe?.servesCoreOnly == true ? Self.jocCoreOnlyPipelineDescription : audioPipelineDescription
    }
    public var playlistShiftSeconds: Double { axisState.withLock { $0.playlistShiftSeconds } }
    var epochAxisByIndex: EpochAxisTable { axisState.withLock { $0.epochAxisByIndex } }
    var pendingVODVideoConfigurationMismatch: (epoch: UInt64, summary: String)? {
        withSession { s -> (epoch: UInt64, summary: String)? in
            guard let event = s.vodVideoConfigurationMismatch, s.producer?.epoch == event.epoch else { return nil }
            return event
        }
    }
    var pendingVODSourceFailure: VODSourceFailure? { withSession { $0.vodSourceFailure } }

    /// Wakes paused producer backpressure wait immediately when host play intent changes (#179).
    func notifyPlayIntentChanged() { subsystemSnapshot().producer?.notifyPlayIntentChanged() }

    /// Has a producer that waits at the host's read-ahead limit look at it again.
    func notifyReadAheadLimitChanged() { cache?.wakeWaiters() }

    /// Wakes parked WebVTT subtitle readiness waits when cues arrive or subtitle state updates (#179).
    func notifySubtitleUpdate() { withSession { $0.provider }?.notifySubtitleUpdate() }

    // MARK: - Init

    public init(
        url: URL, sourceHTTPHeaders: [String: String] = [:], dvModeAvailable: Bool = true,
        displaySupportsHDR: Bool = true, keepDvh1TagWithoutDV: Bool = false,
        forceDolbyVisionOnNonDVDisplay: Bool = false, forcedDolbyVisionYieldsToHDR10Plus: Bool = false,
        dolbyVisionHandling: DolbyVisionHandling = .automatic, dolbyVisionRPUProfile: Int? = nil,
        measuredFrameRate: AVRational? = nil, matchContentEnabled: Bool = true, panelIsInHDRMode: Bool = false,
        audioSourceStreamIndexOverride: Int32? = nil, undecodableAudioStreamIndices: Set<Int32> = [],
        audioBridgeMode: AudioBridgeMode = .surroundCompat, objectAudioRendering: ObjectAudioRendering = .off,
        rendersDTSXObjectAudio: Bool = true, foldsDolbyVisionFEL: Bool = true, panelPresentsHDR: Bool = false,
        stereoPresentation: StereoPresentation = .automatic, stereoOnAnySystem: Bool = false,
        isLiveSession: Bool = false, dvrWindowSeconds: Double? = nil, liveJoinProfile: LiveJoinProfile = .standard,
        sourceOpenPolicy: SourceOpenPolicy = .init(), detourBlockBudgetSeconds: TimeInterval? = nil,
        untaggedVideoColor: UntaggedVideoColor = .standard, decryption: ClearKeyDecryption? = nil,
        diagnosticContext: SourceNetworkDiagnostics.Context? = nil,
        liveStartupGraceSeconds: TimeInterval? = nil, liveStartupSingleSegmentMinimumSeconds: TimeInterval? = nil,
        liveEdgeCushionSeconds: Double? = nil, liveCutTargetSeconds: Double? = nil,
        blockingReloadOverride: Bool? = nil, liveCadenceObservation: (@Sendable () -> Double?)? = nil,
        liveClosedCadenceObservation: (@Sendable () -> Double?)? = nil,
        liveUpstreamSegmentDurationObservation: (@Sendable () -> Double?)? = nil,
        liveJoinBacklogObservation: (@Sendable () -> Double?)? = nil,
        liveJoinSpentObservation: (@Sendable () -> Bool?)? = nil,
        upstreamSelfReportedTargetDuration: Double? = nil, preopenedDemuxer: Demuxer? = nil,
        sourceReopenableByURL: Bool = true, customSourceReopenFactory: CustomSourceReopenFactory? = nil,
        liveReopenURL: (@Sendable (URL) -> URL?)? = nil, refusalBooksURL: URL? = nil,
        companionAudioReader: IOReader? = nil, liveSourceAnnouncesDiscontinuities: Bool = false,
        probesize: Int64? = nil, maxAnalyzeDuration: Int64? = nil, sequentialOrigin: Bool = false,
        heldSourceConnection: Bool = false, declaredDurationSeconds: Double? = nil,
        trailingIndexPrefetchBytes: Int? = nil, sourceIdentity: String? = nil,
        forwardBufferSegments: Int? = nil, sessionCacheByteBudget: Int? = nil,
        sessionCacheHardLimitBytes: Int? = nil, sessionCacheFreeReserveBytes: Int = 0,
        segmentMemoryLimits: SegmentMemoryLimits? = nil, videoTranscode: VideoTranscodeCodec? = nil
    ) {
        self.videoTranscodeCodec = videoTranscode; self.sourceURL = url; self.refusalBooksURL = refusalBooksURL ?? url
        self.requestHeaders = RequestHeaderStore(sourceHTTPHeaders)
        self.sequentialOrigin = sequentialOrigin; self.heldSourceConnection = heldSourceConnection
        self.declaredDurationSeconds = declaredDurationSeconds
        func configured(_ base: DemuxerOpenProfile, prefetchTrailingIndex: Bool) -> DemuxerOpenProfile {
            var p = base.withProbeBudget(probesize: probesize, maxAnalyzeDuration: maxAnalyzeDuration)
                .withSequentialOrigin(sequentialOrigin, declaredDuration: declaredDurationSeconds)
                .withHeldSourceConnection(heldSourceConnection).skippingAttachments()
            if prefetchTrailingIndex {
                p = p.prefetchingTrailingIndex().withTailPrefetchBytes(trailingIndexPrefetchBytes).withSourceIdentity(sourceIdentity)
            }
            return p.withSourceOpenPolicy(sourceOpenPolicy).withDetourBlockCap(detourBlockBudgetSeconds)
                .withUntaggedVideoColor(untaggedVideoColor).withDecryption(decryption)
                .withDiagnosticContext(diagnosticContext)
        }
        let baseProfile: DemuxerOpenProfile = isLiveSession ? .livePlayback : .playback
        self.openProfile = configured(baseProfile, prefetchTrailingIndex: true)
        self.companionOpenProfile = configured(companionAudioReader is HLSLiveIngestReader ? .liveHLSAudioIngest : baseProfile,
                                               prefetchTrailingIndex: false)
        self.dvModeAvailable = dvModeAvailable; self.displaySupportsHDR = displaySupportsHDR
        self.keepDvh1TagWithoutDV = keepDvh1TagWithoutDV
        self.forceDolbyVisionOnNonDVDisplay = forceDolbyVisionOnNonDVDisplay
        self.forcedDolbyVisionYieldsToHDR10Plus = forcedDolbyVisionYieldsToHDR10Plus
        self.dolbyVisionHandling = dolbyVisionHandling; self.dolbyVisionRPUProfile = dolbyVisionRPUProfile
        self.measuredFrameRate = measuredFrameRate; self.matchContentEnabled = matchContentEnabled
        self.panelIsInHDRMode = panelIsInHDRMode; self.audioSourceStreamIndexOverride = audioSourceStreamIndexOverride
        self.undecodableAudioStreamIndices = undecodableAudioStreamIndices; self.audioBridgeMode = audioBridgeMode
        self.objectAudioRendering = objectAudioRendering; self.rendersDTSXObjectAudio = rendersDTSXObjectAudio
        self.foldsDolbyVisionFEL = foldsDolbyVisionFEL
        self.panelPresentsHDRFlag = OSAllocatedUnfairLock(initialState: panelPresentsHDR)
        self.stereoPresentation = stereoPresentation; self.stereoOnAnySystem = stereoOnAnySystem
        self.isLiveSession = isLiveSession; self.dvrWindowSeconds = dvrWindowSeconds
        self.liveJoinProfile = liveJoinProfile; self.liveStartupGraceSeconds = liveStartupGraceSeconds
        self.liveStartupSingleSegmentMinimumSeconds = liveStartupSingleSegmentMinimumSeconds
        self.liveEdgeCushionSeconds = LiveEdgePolicy.edgeCushion(liveEdgeCushionSeconds)
        let resolvedLiveCutTarget = liveCutTargetSeconds ?? Self.liveCutTargetSeconds(for: liveJoinProfile)
        self.liveCutTargetSeconds = resolvedLiveCutTarget; self.blockingReloadOverride = blockingReloadOverride
        self.liveCadencePolicy = liveCadenceObservation.map { observe in
            LiveCadencePolicy(
                observe: observe, cutTargetSeconds: resolvedLiveCutTarget,
                observeSealEvidence: {
                    LiveCadenceEvidence(
                        closedCadenceSeconds: liveClosedCadenceObservation?(),
                        servedSegmentDurationSeconds: liveUpstreamSegmentDurationObservation?(),
                        joinBacklogSeconds: liveJoinBacklogObservation?(),
                        joinIsSpent: liveJoinSpentObservation?())
                },
                selfReportedTargetDurationSeconds: upstreamSelfReportedTargetDuration)
        }
        self.sourceReopenableByURL = sourceReopenableByURL; self.customSourceReopenFactory = customSourceReopenFactory
        self.liveReopenURL = liveReopenURL; self.companionAudioReader = companionAudioReader
        self.liveSourceAnnouncesDiscontinuities = liveSourceAnnouncesDiscontinuities
        self.forwardWindowSegments = Self.clampedForwardWindow(forwardBufferSegments)
        self.requestedSessionCacheBudgetBytes = sessionCacheByteBudget.map { max(0, $0) }
        self.sessionCacheHardLimitBytes = sessionCacheHardLimitBytes
        self.sessionCacheFreeReserveBytes = max(0, sessionCacheFreeReserveBytes)
        self.segmentMemoryLimits = segmentMemoryLimits
        if let preopenedDemuxer { withSession { $0.preopenedDemuxer = preopenedDemuxer } }
    }

    // MARK: - Static Policy Helpers

    nonisolated static func isKnownUndecodable(_ indices: Set<Int32>, sourceAudioStreamIndex: Int32) -> Bool {
        sourceAudioStreamIndex >= 0 && indices.contains(sourceAudioStreamIndex)
    }

    static func liveCutTargetSeconds(for profile: LiveJoinProfile) -> Double {
        switch profile {
        case .standard: return targetSegmentDuration
        case .fastZap: return fastZapLiveCutTargetSeconds
        }
    }

    static func cuePrewarmTarget(openKeyframes: [Int64], videoTimeBase: AVRational) -> Double {
        guard let firstPTS = openKeyframes.min(), videoTimeBase.num > 0, videoTimeBase.den > 0 else { return cuePrewarmTargetSeconds }
        let firstSeconds = Double(firstPTS) * Double(videoTimeBase.num) / Double(videoTimeBase.den)
        return firstSeconds.isFinite && firstSeconds >= 0 ? firstSeconds + cuePrewarmTargetSeconds : cuePrewarmTargetSeconds
    }

    static func resolveSessionCacheBudget(
        requestedBytes: Int?, volumeAvailableBytes: Int64?, capRelaxed: Bool = false
    ) -> SessionCacheBudgetResolution {
        let conservativeCap = 2 << 30
        let safetyLimit = volumeAvailableBytes.map { Int(min(max(Int64(0), $0 / 4), Int64(Int.max))) } ?? conservativeCap
        if let requestedBytes {
            let norm = max(0, requestedBytes)
            return SessionCacheBudgetResolution(requestedBytes: norm, volumeSafetyLimitBytes: safetyLimit, baseEffectiveBytes: min(norm, safetyLimit))
        }
        return SessionCacheBudgetResolution(requestedBytes: nil, volumeSafetyLimitBytes: safetyLimit,
                                            baseEffectiveBytes: capRelaxed ? safetyLimit : min(conservativeCap, safetyLimit))
    }

    static func sessionRetentionBudgetBytes(volumeAvailableBytes: Int64?, capRelaxed: Bool = false) -> Int {
        resolveSessionCacheBudget(requestedBytes: nil, volumeAvailableBytes: volumeAvailableBytes, capRelaxed: capRelaxed).baseEffectiveBytes
    }
    static func retentionCapRelaxed(forwardWindowSegments: Int) -> Bool { forwardWindowSegments > defaultRetentionCapWindowCeiling }
    static func clampedForwardWindow(_ requested: Int?) -> Int { min(max(requested ?? 10, 4), 2700) }
    nonisolated static func felFoldIsUnseen(isTVOS: Bool, effectiveDvMode: Bool, servesAsProfile5: Bool, panelPresentsHDR: Bool) -> Bool {
        isTVOS && !effectiveDvMode && !servesAsProfile5 && panelPresentsHDR
    }
    nonisolated static func servesComposableDolbyVisionRecord(doviConfig: MP4SegmentMuxer.DoviConfigPolicy, dvVariant: DVVariant) -> Bool {
        guard doviConfig != .strip else { return false }
        switch dvVariant {
        case .profile5, .profile20, .profile81, .profile84, .profile7: return true
        default: return false
        }
    }
    static func openFailure(from error: Error) -> Error {
        if let readerError = error as? AVIOReaderError {
            switch readerError {
            case .hlsPlaylistOnVODPath, .hlsPlaylistOnRawLivePath, .httpStatus, .transportSecurityFailed: return readerError
            default: break
            }
        }
        return HLSVideoEngineError.openFailed(reason: "\(error)")
    }
    static func resolveUseMasterPlaylist(
        videoRange: HLSVideoRange, effectiveDvMode: Bool, panelIsInHDRMode: Bool, displaySupportsHDR: Bool,
        hasNativeSubs: Bool, builtInPanelEngagesOnDemand: Bool, frameRateKnown: Bool,
        videoCodecNeedsMasterSignaling: Bool = false, hasAudioRendition: Bool = false, hasIFrameRendition: Bool = false
    ) -> Bool {
        guard videoRange == .sdr || frameRateKnown else { return false }
        let sourceIsHDR = videoRange != .sdr || effectiveDvMode
        let panelReadyForHDR = panelIsInHDRMode || (builtInPanelEngagesOnDemand && displaySupportsHDR)
        let routingSafeForMaster = videoRange == .sdr || panelReadyForHDR
        if (hasNativeSubs || videoCodecNeedsMasterSignaling || hasAudioRendition || hasIFrameRendition) && routingSafeForMaster { return true }
        return sourceIsHDR && panelReadyForHDR
    }
    nonisolated static func planIndex(containing seconds: Double, in plan: [Segment]) -> Int? {
        guard seconds.isFinite, let first = plan.first else { return nil }
        if seconds < first.startSeconds { return 0 }
        var low = 0, high = plan.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if plan[mid].startSeconds <= seconds { low = mid } else { high = mid - 1 }
        }
        let e = plan[low]
        return seconds < e.startSeconds + max(e.durationSeconds, 0) || low < plan.count - 1 ? low : nil
    }
    nonisolated static func abortsWedgedReadBeforeReopen(oldPumpExited: Bool, originSerial: Bool) -> Bool { !oldPumpExited && originSerial }
    static func resumeSourceSeconds(after sourceSeconds: Double, segmentStarts: [Double]) -> Double? { segmentStarts.first { $0 >= sourceSeconds } }
    static func skipTargetIndex(folded index: Int, segmentCount: Int, isFolded: (Int) -> Bool) -> Int? {
        var landed = index + 1
        while landed < segmentCount, isFolded(landed) { landed += 1 }
        return landed + 1 < segmentCount ? landed + 1 : nil
    }
    nonisolated static func restartContinuesHarvestRun(runStartIndex: Int?, runHighestCaptured: Int, restartIndex: Int) -> Bool {
        guard let runStartIndex, runHighestCaptured >= runStartIndex else { return false }
        return runStartIndex <= restartIndex && runHighestCaptured >= restartIndex - 1
    }
    nonisolated static func restartPhaseSummary(stopWaitMs: Double, reopenMs: Double?, seekMs: Double, buildMs: Double) -> String {
        var parts = ["stopWait=\(Int(stopWaitMs))ms"]
        if let reopenMs { parts.append("reopen=\(Int(reopenMs))ms") }
        parts.append("seek=\(Int(seekMs))ms"); parts.append("build=\(Int(buildMs))ms")
        return parts.joined(separator: " ")
    }
    private nonisolated static func seconds(from earlier: DispatchTime, to later: DispatchTime) -> Double {
        Double(later.uptimeNanoseconds &- earlier.uptimeNanoseconds) / 1_000_000_000
    }

    var restartReopenProfile: DemuxerOpenProfile {
        DemuxerOpenProfile.restartReopen
            .withSourceOpenPolicy(openProfile.sourceOpenPolicy).withDetourBlockCap(openProfile.avioDetourBlockCap)
            .withUntaggedVideoColor(openProfile.untaggedVideoColor).withDecryption(openProfile.decryption)
            .withDiagnosticContext(openProfile.diagnosticContext)
            .withSequentialOrigin(sequentialOrigin, declaredDuration: declaredDurationSeconds)
            .withHeldSourceConnection(heldSourceConnection).withRequestHeaders(requestHeaders)
    }

    var parkingKey: ParkedSegmentSession.Key? {
        guard let options = parkingOptions, !isLiveSession, sourceReopenableByURL, !sequentialOrigin, companionAudioReader == nil else { return nil }
        return ParkedSegmentSession.Key(
            url: sourceURL, options: options,
            output: ParkingOutputConfiguration(
                dvModeAvailable: dvModeAvailable, displaySupportsHDR: displaySupportsHDR,
                keepDvh1TagWithoutDV: keepDvh1TagWithoutDV, forceDolbyVisionOnNonDVDisplay: forceDolbyVisionOnNonDVDisplay,
                forcedDolbyVisionYieldsToHDR10Plus: forcedDolbyVisionYieldsToHDR10Plus,
                dolbyVisionHandling: dolbyVisionHandling, dolbyVisionRPUProfile: dolbyVisionRPUProfile,
                measuredFrameRate: measuredFrameRate.map { [$0.num, $0.den] },
                matchContentEnabled: matchContentEnabled, panelIsInHDRMode: panelIsInHDRMode,
                panelPresentsHDR: panelPresentsHDRFlag.withLock { $0 },
                audioSourceStreamIndexOverride: audioSourceStreamIndexOverride, audioBridgeMode: audioBridgeMode,
                objectAudioRendering: objectAudioRendering, rendersDTSXObjectAudio: rendersDTSXObjectAudio,
                foldsDolbyVisionFEL: foldsDolbyVisionFEL, stereoPresentation: stereoPresentation,
                stereoOnAnySystem: stereoOnAnySystem, audioDelaySeconds: audioDelaySeconds,
                audioShaping: audioShaping, servesSegmentsProgressively: servesSegmentsProgressively))
    }

    // MARK: - Live DVR Retention & Resident Ranges

    var nativeLiveDVRWindow: LiveDVRRetentionPolicy.Snapshot? { nativeLiveDVRPolicy.snapshot }
    var nativeLiveDVRMandatoryBytes: Int { subsystemSnapshot().cache?.nativeLiveMandatoryBytes ?? 0 }

    func setNativeLiveDVRLimits(_ limits: LiveDVRLimits, availableCapacityBytes: Int64?) -> Bool {
        let (currentCache, hasProvider) = withSession { ($0.cache, $0.provider != nil) }
        guard isLiveSession, let currentCache, hasProvider else { return false }
        nativeLiveDVRPolicy.update(limits, availableBytes: availableCapacityBytes, residentBytes: currentCache.totalBytes)
        currentCache.startNativeLiveDVRExpiryChecks()
        let schedule = withSession { s -> Bool in
            s.liveRetentionRevision &+= 1
            let should = !s.liveRetentionScheduled; s.liveRetentionScheduled = true; return should
        }
        if schedule { liveRetentionQueue.async { [weak self] in self?.drainNativeLiveRetentionUpdates() } }
        return true
    }

    private func drainNativeLiveRetentionUpdates() {
        while true {
            let (rev, prov) = withSession { ($0.liveRetentionRevision, $0.provider) }
            prov?.applyNativeLiveDVRRetention()
            if withSession({ s -> Bool in guard s.liveRetentionRevision == rev else { return false }; s.liveRetentionScheduled = false; return true }) { return }
        }
    }

    func setResidentRangesObserver(_ observer: (@Sendable ([ClosedRange<Double>]) -> Void)?) {
        residentRangesState.withLockUnchecked { $0.observer = observer }
    }

    func noteResidentSetChanged() {
        let timer = residentRangesState.withLockUnchecked { s -> DispatchSourceTimer? in
            s.pending = true
            guard s.timer == nil else { return nil }
            let t = DispatchSource.makeTimerSource(queue: residentRangesPublishQueue)
            t.schedule(deadline: .now() + .milliseconds(250), repeating: .never, leeway: .milliseconds(10))
            t.setEventHandler { [weak self] in self?.publishResidentRanges() }
            s.timer = t; return t
        }
        timer?.resume()
    }

    private func cancelResidentRangesPublish() {
        residentRangesState.withLockUnchecked { s -> DispatchSourceTimer? in
            let t = s.timer; s.timer = nil; s.pending = false; return t
        }?.cancel()
    }

    private func publishResidentRanges() {
        let observer = residentRangesState.withLockUnchecked { s -> (@Sendable ([ClosedRange<Double>]) -> Void)? in s.pending = false; return s.observer }
        observer?(residentPlaylistRanges())
        let (fired, again) = residentRangesState.withLockUnchecked { s -> (DispatchSourceTimer?, Bool) in let t = s.timer; s.timer = nil; return (t, s.pending) }
        fired?.cancel()
        if again { noteResidentSetChanged() }
    }

    // MARK: - Observers, Subtitles & Failure Surface

    func setNativeVideoFrameTimeObserver(_ observer: NativeVideoFrameTimeObserver?) { observerState.withLockUnchecked { $0.nativeVideoFrameTimeObserver = observer } }
    func setVideoPacketTap(_ tap: VideoPacketTap?) { observerState.withLockUnchecked { $0.videoPacketTap = tap } }
    func setVideoPacketMetadataObserver(_ observer: VideoPacketMetadataObserver?) { observerState.withLockUnchecked { $0.videoPacketMetadataObserver = observer } }
    private func nativeVideoFrameTimeObserverSnapshot() -> NativeVideoFrameTimeObserver? { observerState.withLockUnchecked { $0.nativeVideoFrameTimeObserver } }
    private func videoPacketTapSnapshot() -> VideoPacketTap? { observerState.withLockUnchecked { $0.videoPacketTap } }
    private func videoPacketMetadataObserverSnapshot() -> VideoPacketMetadataObserver? { observerState.withLockUnchecked { $0.videoPacketMetadataObserver } }
    private func nextProducerEpoch() -> UInt64 { Self.producerEpochs.next() }

    var allEmbeddedSubtitleStreamIndices: Set<Int32> { Set((demuxer?.subtitleTrackInfos() ?? []).map { Int32($0.id) }) }
    var subtitleTapActive: Bool { subtitleTapLock.lock(); defer { subtitleTapLock.unlock() }; return !subtitleTapRoutes.isEmpty }
    func subtitleTapCoversStream(_ idx: Int32) -> Bool { subtitleTapLock.lock(); defer { subtitleTapLock.unlock() }; return subtitleTapRoutes[idx] != nil }
    public func requestNativeSubtitleTrack() { enableNativeSubtitleTrackForSession = true }
    public func requestIFramePlaylist() { iFramePlaylistRequested = true }

    func makeOverlayDecoder(streamIndex: Int32, preserveASSMarkup: Bool) -> EmbeddedSubtitleDecoder? {
        let (dem, videoCfg) = withSession { ($0.demuxer, $0.savedVideoConfig) }
        guard let dem else { return nil }
        let w = videoCfg.map { Int32($0.codecpar.pointee.width) } ?? 1920
        let h = videoCfg.map { Int32($0.codecpar.pointee.height) } ?? 1080
        let pq = videoCfg?.codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084
        return dem.withStream(at: streamIndex) {
            EmbeddedSubtitleDecoder(stream: $0, sourceVideoWidth: w > 0 ? w : 1920, sourceVideoHeight: h > 0 ? h : 1080,
                                    sourceIsPQ: pq, preserveASSMarkup: preserveASSMarkup, teletextPage: teletextPageForSubtitleTap)
        } ?? nil
    }

    public func attachNativeSubtitleStores(count: Int, languages: [String?] = [], sourceStreamIndices: [Int32?] = []) {
        guard count > 0 else { return }
        let stores = (0..<count).map { _ in NativeSubtitleCueStore() }
        let langs = (0..<count).map { $0 < languages.count ? languages[$0] : nil }
        let indices = (0..<count).map { $0 < sourceStreamIndices.count ? sourceStreamIndices[$0] : nil }
        let (dem, videoCfg, prod) = withSession { s -> (Demuxer?, HLSSegmentProducer.StreamConfig?, HLSSegmentProducer?) in
            s.nativeSubtitleCueStoresForSession = stores; s.nativeSubtitleLanguagesForSession = langs
            s.nativeSubtitleSourceStreamIndicesForSession = indices
            return (s.demuxer, s.savedVideoConfig, s.producer)
        }
        rebuildSubtitleTapRoutes(demuxer: dem, videoConfig: videoCfg, stores: stores, sourceIndices: indices)
        armSubtitleTap(on: prod, demuxer: dem)
        notifySubtitleUpdate()
    }

    @discardableResult
    public func attachAllNativeSubtitleStores() -> [String?] {
        let text = (demuxer?.subtitleTrackInfos() ?? []).filter { !AetherEngine.isBitmapSubtitleCodec($0.codec) }
        let languages = text.map(\.language)
        attachNativeSubtitleStores(count: text.count, languages: languages, sourceStreamIndices: text.map { Int32($0.id) })
        return languages
    }

    func refreshSubtitleTapDecoders() {
        let snap = withSession { ($0.demuxer, $0.savedVideoConfig, $0.nativeSubtitleCueStoresForSession, $0.nativeSubtitleSourceStreamIndicesForSession, $0.producer) }
        guard !snap.3.isEmpty else { return }
        rebuildSubtitleTapRoutes(demuxer: snap.0, videoConfig: snap.1, stores: snap.2, sourceIndices: snap.3)
        armSubtitleTap(on: snap.4, demuxer: snap.0)
    }

    private func rebuildSubtitleTapRoutes(demuxer dem: Demuxer?, videoConfig cfg: HLSSegmentProducer.StreamConfig?,
                                          stores: [NativeSubtitleCueStore], sourceIndices: [Int32?]) {
        rebuildSubtitleTapRoutesLocked(demuxer: dem, videoConfig: cfg, stores: stores, sourceIndices: sourceIndices)
        fillNativeStoresWithHeaderEvents(demuxer: dem, stores: stores, sourceIndices: sourceIndices)
    }

    private func rebuildSubtitleTapRoutesLocked(demuxer dem: Demuxer?, videoConfig cfg: HLSSegmentProducer.StreamConfig?,
                                                stores: [NativeSubtitleCueStore], sourceIndices: [Int32?]) {
        var built: [Int32: (decoder: EmbeddedSubtitleDecoder, store: NativeSubtitleCueStore)] = [:]
        if let dem {
            let w = cfg.map { Int32($0.codecpar.pointee.width) } ?? 1920, h = cfg.map { Int32($0.codecpar.pointee.height) } ?? 1080
            let pq = cfg?.codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084
            for (ordinal, sidx) in sourceIndices.enumerated() {
                guard let sidx, ordinal < stores.count else { continue }
                let made = dem.withStream(at: sidx) {
                    EmbeddedSubtitleDecoder(stream: $0, sourceVideoWidth: w > 0 ? w : 1920, sourceVideoHeight: h > 0 ? h : 1080,
                                            sourceIsPQ: pq, preserveASSMarkup: preserveASSMarkupForSubtitleTap,
                                            teletextPage: teletextPageForSubtitleTap)
                }
                if let decoder = made ?? nil { built[sidx] = (decoder, stores[ordinal]) }
            }
        }
        subtitleTapLock.lock()
        subtitleTapRoutes = built
        let armedKeys = subtitleTapRoutes.keys.sorted()
        subtitleTapLock.unlock()
        if !armedKeys.isEmpty { EngineLog.emitLazy("[HLSVideoEngine] subtitle pump tap armed for streams \(armedKeys)", category: .session) }
    }

    private func fillNativeStoresWithHeaderEvents(demuxer dem: Demuxer?, stores: [NativeSubtitleCueStore], sourceIndices: [Int32?]) {
        guard let dem else { return }
        let tracks = dem.subtitleTrackInfos().filter { !$0.headerEvents.isEmpty }
        guard !tracks.isEmpty else { return }
        var appendedAny = false
        for (store, sidx) in zip(stores, sourceIndices) {
            guard let sidx, let track = tracks.first(where: { Int32($0.id) == sidx }), store.claimHeaderEventFill(),
                  let made = dem.withStream(at: sidx, {
                      EmbeddedSubtitleDecoder(stream: $0, sourceVideoWidth: 1920, sourceVideoHeight: 1080, preserveASSMarkup: preserveASSMarkupForSubtitleTap)
                  }), let decoder = made else { continue }
            var cues: [SubtitleCue] = []
            for event in track.headerEvents {
                let pkt = StoredSubtitlePacket(ptsSeconds: event.startSeconds, durationSeconds: event.durationSeconds, flags: 0, payload: event.payload)
                if let decoded = AetherEngine.decodeStoredSubtitlePacket(pkt, with: decoder) { cues.append(contentsOf: decoded.cues) }
            }
            if !cues.isEmpty { store.appendCues(cues); appendedAny = true }
        }
        if appendedAny { notifySubtitleUpdate() }
    }

    private func armSubtitleTap(on prod: HLSSegmentProducer?, demuxer dem: Demuxer?) {
        guard let prod else { return }
        subtitleTapLock.lock(); let indices = Set(subtitleTapRoutes.keys); subtitleTapLock.unlock()
        prod.subtitleTapStreamIndices = indices
        if indices.isEmpty {
            prod.subtitleTapObserver = nil
        } else {
            prod.subtitleTapObserver = { [weak self] idx, pkt, tb in
                self?.handleSubtitleTapPacket(streamIndex: idx, packet: pkt, timeBase: tb)
            }
        }
        let assemblyIndices = dem?.splitDisplaySetSubtitleStreamIndices() ?? []
        prod.subtitlePacketSink = { [subtitlePacketStore] idx, pkt, tb in
            subtitlePacketStore.harvest(streamIndex: idx, packet: pkt, timeBase: tb, assembleSplitDisplaySets: assemblyIndices.contains(idx))
        }
    }

    private func handleSubtitleTapPacket(streamIndex: Int32, packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational) {
        let decoded: (store: NativeSubtitleCueStore, cues: [SubtitleCue])? = {
            subtitleTapLock.lock(); defer { subtitleTapLock.unlock() }
            guard let route = subtitleTapRoutes[streamIndex],
                  let event = route.decoder.decode(packet: packet, streamTimeBase: timeBase),
                  !event.cues.isEmpty else { return nil }
            return (route.store, event.cues)
        }()
        guard let decoded else { return }
        decoded.store.appendCues(decoded.cues)
        notifySubtitleUpdate()
    }

    func recordVODVideoConfigurationMismatch(_ prod: HLSSegmentProducer, summary: String) {
        let recorded = withSession { s -> Bool in
            guard !isLiveSession, s.producer === prod else { return false }
            s.vodVideoConfigurationMismatch = (prod.epoch, summary); return true
        }
        if recorded { onVODVideoConfigurationChanged?(prod.epoch, summary) }
    }

    func surfaceVODSourceFailure(_ code: Int32, _ reason: String, kind: PlaybackErrorKind = .vodSourceFailed) {
        if kind == .audioBridgeProducedNoOutput {
            let first = observerState.withLockUnchecked { s -> Bool in
                let isFirst = !s.silentBridgeFailureSurfaced; s.silentBridgeFailureSurfaced = true; return isFirst
            }
            guard first else { return }
        }
        let prov = withSession { s -> VideoSegmentProvider? in
            if s.vodSourceFailure == nil { s.vodSourceFailure = VODSourceFailure(code: code, reason: reason, kind: kind) }
            return s.provider
        }
        prov?.abortSequentialStartupWait()
        onVODSourceFailed?(code, reason, kind)
    }

    private func notifyHDR10PlusOnce() {
        let first = observerState.withLockUnchecked { s -> Bool in
            let isFirst = !s.hasReportedHDR10Plus; s.hasReportedHDR10Plus = true; return isFirst
        }
        if first { onFirstHDR10PlusDetected?() }
    }

    func notePanelPresentsHDR(_ presents: Bool) {
        let changed = panelPresentsHDRFlag.withLock { flag -> Bool in defer { flag = presents }; return flag != presents }
        if changed, savedVideoConfig?.convertP7ToProfile81 == true { EngineLog.emitLazy("[FelCurves] panel presents HDR: \(presents)", category: .session) }
    }

    func sessionEpochSnapshot() -> UInt64 { withSession { $0.sessionEpoch } }
    func isSessionEpochCurrent(_ epoch: UInt64) -> Bool { withSession { $0.sessionEpoch == epoch } }

    // MARK: - Start, Prepare & Serve

    public func start() throws -> URL { try prepare(); return try serve(panelIsInHDRMode: panelIsInHDRMode) }

    public func prepare() throws {
        guard demuxer == nil else { throw HLSVideoEngineError.alreadyStarted }
        let dem = try openSessionDemuxer()
        let videoIndex = dem.videoStreamIndex
        guard videoIndex >= 0, let videoStream = dem.stream(at: videoIndex) else { throw HLSVideoEngineError.noVideoStream }
        let sourceCodecpar = videoStream.pointee.codecpar!
        let transcoder = try configureVideoTranscoder(sourceCodecpar: sourceCodecpar, videoStream: videoStream)
        let codecpar = transcoder?.outputParameters ?? sourceCodecpar
        let cid = codecpar.pointee.codec_id
        servedVideoIsH264 = cid == AV_CODEC_ID_H264
        logVideoCodecpar(codecpar)
        guard cid == AV_CODEC_ID_HEVC || cid == AV_CODEC_ID_H264 || (cid == AV_CODEC_ID_AV1 && VTCapabilityProbe.av1HardwareUsable) else {
            throw HLSVideoEngineError.unsupportedCodec(rawCodecID: cid.rawValue)
        }

        let videoTimeBase = videoStream.pointee.time_base
        if videoTimeBase.num > 0, videoTimeBase.den > 0 { sourceVideoTbSeconds = Double(videoTimeBase.num) / Double(videoTimeBase.den) }
        sourceStartSeconds = dem.formatStartTime == Int64.min ? 0 : max(0, Double(dem.formatStartTime) / Double(AV_TIME_BASE))
        planKeyframeAdvanceTicks = 0; unindexedSource = nil
        if let key = parkingKey { parkedCandidate = parkingStore.take(matching: key) }
        else { parkingStore.discard(reason: isLiveSession ? "a live session started" : "a session without the option started") }

        var durationSeconds = dem.duration, plan: [Segment] = [], keyframeBytePositions: [Int64: Int64] = [:]
        if isLiveSession {
            sourceBitrate = dem.bitRate; firstKeyframePts = 0; firstKeyframeSeconds = 0
            EngineLog.emitLazy("[HLSVideoEngine] LIVE session: skipping duration guard / prewarm / plan (dem.duration=\(String(format: "%.1f", durationSeconds))s, producer cuts segments forward)", category: .session)
        } else {
            (plan, durationSeconds, keyframeBytePositions) = try buildVODSegmentPlan(
                dem: dem, videoIndex: videoIndex, videoStream: videoStream, videoTimeBase: videoTimeBase, transcoder: transcoder)
        }
        if let transcoder { sourceBitrate = Int64(transcoder.configuration.bitRate) + 640_000 }

        let stereo = StereoVideoSignal.resolve(
            presentation: stereoPresentation, codecID: cid,
            multilayer: (videoStream.pointee.disposition & AV_DISPOSITION_MULTILAYER) != 0,
            containerStereo: StereoVideoSignal.containerStereo(codecpar),
            systemPresentsStereo: stereoOnAnySystem || StereoVideoSignal.systemPresentsStereo)
        let route = try resolveCodecRoute(codecpar: codecpar, stereoMultiview: stereo.signal == .multiview)
        let resolution = (Int(codecpar.pointee.width), Int(codecpar.pointee.height))
        let frameRate: Double? = transcoder.map { $0.configuration.frameRate }
            ?? measuredFrameRate.map { Double($0.num) / Double($0.den) } ?? AetherEngine.detectFrameRate(stream: videoStream)
        let (videoExtradataOverride, framingNorm) = resolveVideoExtradata(
            dem: dem, videoIndex: videoIndex, codecpar: codecpar, transcoder: transcoder, stereoMultiview: stereo.signal == .multiview)

        if !isLiveSession {
            if dem.isSourceSeekable { dem.seek(to: 0) }
            dem.endIndexPass()      // AE#585
            if dem.isSourceSeekable { dem.notePlaybackRepositioned() }
        }
        demuxerAtInitialProducerStart = false

        let (segmentCache, retentionBudget) = allocateSegmentCache(
            memoryLimits: memoryLimits(plan: plan, keyframeBytePositions: keyframeBytePositions, sourceBytes: dem.resolvedSourceByteSize))
        try installVideoConfig(
            codecpar: codecpar, sourceCodecpar: sourceCodecpar, videoStream: videoStream, videoIndex: videoIndex,
            videoTimeBase: videoTimeBase, route: route, stereo: stereo, videoExtradataOverride: videoExtradataOverride,
            framingNormalization: framingNorm, transcoder: transcoder)

        (plan, planKeyframeReachTicks) = Self.finalizedPlan(
            plan, minDurationSeconds: Self.minSegmentDurationSeconds,
            keyframeAdvance: planKeyframeAdvanceTicks, keyframes: Array(keyframeBytePositions.keys))
        segmentPlan = plan
        if !keyframeBytePositions.isEmpty {
            sourcePeakBitrate = Self.peakSegmentBitrate(plan: plan, keyframeBytePositions: keyframeBytePositions)
            EngineLog.emitLazy("[HLSVideoEngine] peak segment bitrate: "
                + (sourcePeakBitrate.map { "\($0) bps (source average \(sourceBitrate) bps)" } ?? "not measurable from the index byte positions"), category: .session)
        }
        if !isLiveSession, let startSeconds = initialStartSeconds, startSeconds > 0 {
            if sequentialOriginPinsProducerToZero {
                EngineLog.emitLazy("[HLSVideoEngine] sequential origin ignores startPosition=\(String(format: "%.2f", startSeconds))s: only byte 0 is addressable, producing from the beginning", category: .session)
            } else {
                initialProducerBaseIndex = segmentIndexForPlaylistTime(startSeconds)
                EngineLog.emitLazy("[HLSVideoEngine] initial producer anchored at idx=\(initialProducerBaseIndex) (startPosition=\(String(format: "%.2f", startSeconds))s)", category: .session)
            }
        }
        adoptParkedSegmentsIfPlanMatches(plan: plan, cache: segmentCache)
        subtitlePacketStore.seedHeaderEvents(from: dem.subtitleTrackInfos())
        let avgFR = videoStream.pointee.avg_frame_rate
        videoFallbackDurationPts = (avgFR.num > 0 && avgFR.den > 0 && videoTimeBase.num > 0 && videoTimeBase.den > 0)
            ? max(1, (Int64(avgFR.den) * Int64(videoTimeBase.den)) / (Int64(avgFR.num) * Int64(videoTimeBase.num))) : 40

        let (prod, audioStreamIndex, audioLanguage, audioHLSCodecs) = try prepareAudioAndBuildProducer(dem: dem)
        producer = prod
        activeAudioSourceStreamIndex = savedAudioConfig != nil ? audioStreamIndex : -1
        let servedAudioLanguage = savedAudioConfig != nil ? audioLanguage : nil
        let servedAudioChannels: Int? = savedAudioConfig.map { $0.bridge?.servedChannelCount ?? Int($0.codecpar.pointee.ch_layout.nb_channels) }
        let servedAudioIsAtmosStreamCopy = audioIsAtmosStreamCopy && audioDelivery == .streamCopy && savedAudioConfig != nil

        let (prov, srv) = try configureProviderAndServer(
            prod: prod, segmentCache: segmentCache, plan: plan, route: route, audioHLSCodecs: audioHLSCodecs,
            resolution: resolution, frameRate: frameRate, durationSeconds: durationSeconds, retentionBudget: retentionBudget,
            audioStreamIndex: audioStreamIndex, servedAudioLanguage: servedAudioLanguage,
            servedAudioChannels: servedAudioChannels, servedAudioIsAtmosStreamCopy: servedAudioIsAtmosStreamCopy)

        // Defer non-zero resume seeks onto the pump thread so remote seeks overlap AVPlayer's playlist fetches.
        if !demuxerAtInitialProducerStart, let seek = initialProducerSeek() { prod.positionBeforeFirstRead = { seek(dem) } }
        if !plan.isEmpty {
            let openIndex = max(0, min(initialProducerBaseIndex, plan.count - 1))
            let tb = savedVideoConfig?.timeBase ?? AVRational(num: 1, den: 1000)
            subtitlePacketStore.noteHarvestAnchor(.pump, at: Double(plan[openIndex].startPts) * Double(tb.num) / Double(tb.den))
            withSession { $0.pumpRunStartIndex = openIndex }
        }
        prod.start()
        preparedServe = PreparedServe(
            codecpar: codecpar, demuxer: dem, plan: plan, segmentCache: segmentCache, server: srv, provider: prov,
            frameRate: frameRate, servedAudioLanguage: servedAudioLanguage,
            servedAudioIsAtmosStreamCopy: servedAudioIsAtmosStreamCopy, videoRange: route.videoRange,
            dvVariant: route.dvVariant, convertP7ToProfile81: route.convertP7ToProfile81)
    }

    // MARK: - Prepare Helpers

    private func openSessionDemuxer() throws -> Demuxer {
        let dem: Demuxer
        if let preopened = withSession({ s -> Demuxer? in let d = s.preopenedDemuxer; s.preopenedDemuxer = nil; return d }) {
            dem = preopened
        } else {
            dem = Demuxer()
            do {
                try dem.open(url: sourceURL, extraHeaders: sourceHTTPHeaders,
                             profile: openProfile.withRequestHeaders(requestHeaders).withLiveReopenURL(isLiveSession ? liveReopenURL : nil), isLive: isLiveSession)
            } catch { throw Self.openFailure(from: error) }
        }
        demuxer = dem; openedSourceIsSeekable = dem.isSourceSeekable
        dem.onNetworkPhaseChanged = onNetworkPhaseChanged; dem.playIntentProvider = playIntentProvider
        return dem
    }

    private func configureVideoTranscoder(
        sourceCodecpar: UnsafeMutablePointer<AVCodecParameters>, videoStream: UnsafeMutablePointer<AVStream>
    ) throws -> VideoTranscoder? {
        guard let videoTranscodeCodec else { return nil }
        let cfg = VideoTranscoder.Configuration(
            codec: videoTranscodeCodec, source: sourceCodecpar,
            frameRate: measuredFrameRate.map { Double($0.num) / Double($0.den) } ?? AetherEngine.detectFrameRate(stream: videoStream),
            deinterlace: transcodeDeinterlace)
        let transcoder: VideoTranscoder
        do { transcoder = try VideoTranscoder(configuration: cfg); transcoder.deinterlace = transcodeDeinterlace }
        catch { throw HLSVideoEngineError.openFailed(reason: "transcode route: \(error)") }
        withSession { $0.videoTranscoder = transcoder }
        EngineLog.emitLazy("[HLSVideoEngine] transcode route: source codec=\(sourceCodecpar.pointee.codec_id.rawValue) \(sourceCodecpar.pointee.width)x\(sourceCodecpar.pointee.height) fieldOrder=\(sourceCodecpar.pointee.field_order.rawValue) → \(videoTranscodeCodec.rawValue) \(cfg.isTenBit ? "10-bit" : "8-bit")\(cfg.isHDR ? " HDR" : "") \(String(format: "%.2f", cfg.frameRate)) fps \(cfg.bitRate / 1000) kb/s on the hardware encoder", category: .session)
        return transcoder
    }

    private func logVideoCodecpar(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) {
        let extraSize = Int(codecpar.pointee.extradata_size)
        let extraHead = (extraSize > 0 ? codecpar.pointee.extradata : nil).map { extra in
            (0..<min(extraSize, 8)).map { String(format: "%02x", extra[$0]) }.joined()
        } ?? "none"
        EngineLog.emitLazy("[HLSVideoEngine] video codecpar: codec=\(codecpar.pointee.codec_id.rawValue) \(codecpar.pointee.width)x\(codecpar.pointee.height) profile=\(codecpar.pointee.profile) level=\(codecpar.pointee.level) fieldOrder=\(codecpar.pointee.field_order.rawValue) extradata=\(extraSize)B head=\(extraHead)", category: .session)
    }

    private func buildVODSegmentPlan(
        dem: Demuxer, videoIndex: Int32, videoStream: UnsafeMutablePointer<AVStream>,
        videoTimeBase: AVRational, transcoder: VideoTranscoder?
    ) throws -> (plan: [Segment], durationSeconds: Double, keyframeBytePositions: [Int64: Int64]) {
        var durationSeconds = dem.duration
        guard durationSeconds > 0 else { throw HLSVideoEngineError.zeroDuration }
        sourceBitrate = dem.bitRate
        dem.beginIndexPass(); dem.decideCompositionOffsetRepair()
        let lazyFragments = !dem.lazyFragmentRandomAccessStartsSeconds.isEmpty
        let prewarmFoundNoIndex = runCuePrewarmIfNeeded(dem: dem, videoIndex: videoIndex, videoTimeBase: videoTimeBase,
                                                        durationSeconds: durationSeconds, lazyFragments: lazyFragments)
        if dem.duration != durationSeconds {
            EngineLog.emitLazy("[HLSVideoEngine] duration after the index load: \(String(format: "%.3f", durationSeconds))s -> \(String(format: "%.3f", dem.duration))s (AE#1236)")
            durationSeconds = dem.duration
        }
        let lazyKeyframeEntries = lazyFragments ? dem.lazyFragmentKeyframeEntries(streamIndex: videoIndex) : nil
        if lazyFragments {
            EngineLog.emitLazy(lazyKeyframeEntries.map {
                "[HLSVideoEngine] lazy fragment index: the mfra's \($0.count) keyframes agree with the indexed fragments, keyframe-aligned plan from them"
            } ?? "[HLSVideoEngine] lazy fragment index: the mfra and the indexed fragments disagree, plan from its random access points as declared boundaries", category: .session)
        }
        let keyframeEntries = lazyKeyframeEntries ?? dem.indexedKeyframeEntries(streamIndex: videoIndex)
        let keyframes = keyframeEntries.map(\.pts), sortedKFs = keyframes.sorted()
        let streamStart = videoStream.pointee.start_time
        let anchorPts = sortedKFs.first ?? (streamStart != Int64.min ? max(0, streamStart) : 0)
        let tb = (videoTimeBase.num > 0 && videoTimeBase.den > 0) ? Double(videoTimeBase.num) / Double(videoTimeBase.den) : 0

        let dashStarts = dem.timeSeekableReader == nil
            ? Self.coalescedRandomAccessStarts(dem.dashRandomAccessStartsSeconds,
                                               minimumSeconds: Self.dashMinimumSegmentSeconds(interleaveLeadSeconds: dem.dashInterleaveLeadSeconds)) : []
        let fragmentStarts = dem.timeSeekableReader == nil && dashStarts.isEmpty && lazyFragments && lazyKeyframeEntries == nil
            ? Self.coalescedRandomAccessStarts(dem.lazyFragmentRandomAccessStartsSeconds,
                                               minimumSeconds: Self.dashMinimumSegmentSeconds(interleaveLeadSeconds: 0)) : []
        let declaredStarts = dem.timeSeekableReader?.segmentStartTimesSeconds ?? (dashStarts.isEmpty ? fragmentStarts : dashStarts)
        let segmentedPlan = Self.buildSegmentedSourcePlan(segmentStartsSeconds: declaredStarts, videoTimeBase: videoTimeBase,
                                                          sourceDurationSeconds: durationSeconds, startPts0: anchorPts)
        if !segmentedPlan.isEmpty, transcoder == nil {
            firstKeyframePts = anchorPts; firstKeyframeSeconds = Double(anchorPts) * tb
            let kind = !dashStarts.isEmpty ? " (DASH sidx SAPs, AE#1075), " : !fragmentStarts.isEmpty ? " (mfra random access points, lazy fragment index), " : ", "
            EngineLog.emitLazy("[HLSVideoEngine] segment plan: source-declared boundaries\(kind)\(segmentedPlan.count) segments [anchorPts=\(anchorPts) shortestSegment=\(String(format: "%.3f", segmentedPlan.map(\.durationSeconds).min() ?? 0))s]", category: .session)
            return (segmentedPlan, durationSeconds, [:])
        }
        if keyframes.count >= 2, transcoder == nil,
           Self.keyframeIndexIsTrustworthy(keyframes: keyframes, videoTimeBase: videoTimeBase, sourceDurationSeconds: durationSeconds) {
            let plan = Self.buildKeyframeSegmentPlan(
                keyframes: keyframes, videoTimeBase: videoTimeBase, sourceDurationSeconds: durationSeconds,
                target: Self.keyframePlanSegmentDuration)
            plannedForwardWindow = Self.plannedSegments(covering: forwardWindowSegments, plan: plan, durationSeconds: durationSeconds)
            plannedBackwardWindow = Self.plannedSegments(
                covering: SegmentCache.defaultBackwardWindow, plan: plan, durationSeconds: durationSeconds)
            planBoundariesClaimRandomAccess = true
            let positions = Dictionary(keyframeEntries.map { ($0.pts, $0.pos) }, uniquingKeysWith: { first, _ in first })
            planBoundaryAxis = PlanBoundaryAxis.forContainer(formatName: dem.containerFormatName)
            planKeyframeAdvanceTicks = dem.indexedKeyframeAdvanceTicks
            firstKeyframePts = sortedKFs.first ?? 0; firstKeyframeSeconds = Double(firstKeyframePts) * tb
            EngineLog.emitLazy("[HLSVideoEngine] segment plan: keyframe-aligned, \(keyframes.count) IRAPs → \(plan.count) segments [firstKeyframePts=\(firstKeyframePts) (\(String(format: "%.3f", firstKeyframeSeconds))s) videoStream.start_time=\(streamStart) format.start_time=\(dem.formatStartTime)us plan[0].startSeconds=\(String(format: "%.3f", plan.first?.startSeconds ?? -1))]", category: .session)
            return (plan, durationSeconds, positions)
        }

        let spacing: KeyframeSpacing = (transcoder != nil || sequentialOriginPinsProducerToZero)
            ? .unknown : measureKeyframeSpacing(demuxer: dem, videoStreamIndex: videoIndex, videoTimeBase: videoTimeBase, fromSeconds: Double(anchorPts) * tb)
        let stride = (transcoder != nil || sequentialOriginPinsProducerToZero) ? Self.targetSegmentDuration : Self.uniformStrideSeconds(spacing: spacing)
        let plan = Self.buildUniformSegmentPlan(videoTimeBase: videoTimeBase, sourceDurationSeconds: durationSeconds, startPts0: anchorPts, strideSeconds: stride)
        firstKeyframePts = anchorPts; firstKeyframeSeconds = Double(anchorPts) * tb
        if prewarmFoundNoIndex, let byteSize = dem.resolvedSourceByteSize { unindexedSource = .init(byteSize: byteSize, durationSeconds: durationSeconds) }
        var largestGap = 0.0
        if tb > 0, sortedKFs.count >= 2 { for i in 1..<sortedKFs.count { largestGap = max(largestGap, Double(sortedKFs[i] - sortedKFs[i - 1]) * tb) } }
        let coverage = (tb > 0 && sortedKFs.count >= 2) ? Double(sortedKFs[sortedKFs.count - 1] - sortedKFs[0]) * tb : 0
        let reason = transcoder != nil ? "transcode route"
            : keyframes.count < 2 ? "\(keyframes.count) IRAPs in index, need >=2"
            : "index unusable (\(keyframes.count) IRAPs, coverage=\(String(format: "%.1f", coverage))s, largestGap=\(String(format: "%.1f", largestGap))s)"
        let spacingText: String = transcoder != nil ? "transcode route: the encoder puts a keyframe on every boundary"
            : sequentialOriginPinsProducerToZero ? "spacing scan skipped (sequential origin: the scan would consume the non-replayable prefix)"
            : { switch spacing {
                case .measured(let s): return "measured IRAP spacing \(String(format: "%.3f", s))s"
                case .exceedsBudget(let s): return "IRAP spacing exceeds the \(String(format: "%.0f", s))s scan budget"
                case .singleKeyframeInSource: return "source holds one IRAP, no second to space against"
                case .unknown: return "IRAP spacing unknown (no keyframe scanned)"
              } }()
        EngineLog.emitLazy("[HLSVideoEngine] segment plan: uniform stride fallback (\(reason), anchorPts=\(anchorPts), \(spacingText) → stride=\(String(format: "%.3f", stride))s, \(plan.count) segments)", category: .session)
        return (plan, durationSeconds, [:])
    }

    private func runCuePrewarmIfNeeded(dem: Demuxer, videoIndex: Int32, videoTimeBase: AVRational,
                                       durationSeconds: Double, lazyFragments: Bool) -> Bool {
        if let parked = parkedCandidate?.unindexedSource,
           parked.describes(byteSize: dem.resolvedSourceByteSize, durationSeconds: durationSeconds) {
            EngineLog.emitLazy("[HLSVideoEngine] cue prewarm: skipped, the parked session of this file found no usable index and fell back to the uniform stride (\(parked.byteSize) bytes, AE#1095)")
            return true
        }
        guard Self.cuePrewarmMayRun(hasSegmentedReader: dem.timeSeekableReader != nil, isSourceSeekable: dem.isSourceSeekable,
                                    isDASHSource: dem.isDASHSource || lazyFragments) else {
            EngineLog.emitLazy(dem.timeSeekableReader != nil
                ? "[HLSVideoEngine] cue prewarm: skipped for a segmented source (no index to load, every reposition refetches a segment)"
                : lazyFragments ? "[HLSVideoEngine] cue prewarm: skipped for a lazily indexed fragmented MP4 (the plan comes from its mfra)"
                : dem.isDASHSource ? "[HLSVideoEngine] cue prewarm: skipped for a DASH source (fragmented, no stss to load, AE#1075)"
                : "[HLSVideoEngine] cue prewarm: skipped for a forward-only source (the seek would be a linear read, and the prefix it consumes is the producer's only pass)")
            return false
        }
        guard Self.cuePrewarmCanLoadIndex(containerFormatName: dem.containerFormatName, isDiscSource: dem.isDiscSource) else {
            EngineLog.emitLazy("[HLSVideoEngine] cue prewarm: skipped, a seek loads no index in "
                + (dem.isDiscSource ? "a disc title" : "\(dem.containerFormatName ?? "this container")") + " (it reads its index at open, or has none)")
            return false
        }
        let openKeyframes = dem.indexedKeyframeEntries(streamIndex: videoIndex).map(\.pts)
        if Self.keyframeIndexIsCompleteAtOpen(keyframes: openKeyframes, videoTimeBase: videoTimeBase, sourceDurationSeconds: durationSeconds) {
            EngineLog.emitLazy("[HLSVideoEngine] cue prewarm: skipped, the index read at open already covers the title"); return false
        }
        let prewarmStart = DispatchTime.now()
        let prewarmOK = dem.seekBounded(to: Self.cuePrewarmTarget(openKeyframes: openKeyframes, videoTimeBase: videoTimeBase), timeout: Self.cuePrewarmTimeout)
        let prewarmMs = Self.seconds(from: prewarmStart, to: .now()) * 1000
        let loadedIndex = prewarmOK && Self.keyframeIndexIsTrustworthy(
            keyframes: dem.indexedKeyframeEntries(streamIndex: videoIndex).map(\.pts), videoTimeBase: videoTimeBase, sourceDurationSeconds: dem.duration)
        EngineLog.emitLazy(prewarmOK
            ? "[HLSVideoEngine] cue prewarm: seek took \(String(format: "%.1f", prewarmMs))ms, " + (loadedIndex ? "index loaded" : "no usable index (no Cues, or they point past EOF)")
            : "[HLSVideoEngine] cue prewarm: capped at \(String(format: "%.1f", prewarmMs))ms (no usable Cues index, index points past EOF or is absent); building plan from whatever keyframes were scanned")
        return !loadedIndex
    }

    private func resolveVideoExtradata(dem: Demuxer, videoIndex: Int32, codecpar: UnsafeMutablePointer<AVCodecParameters>,
                                       transcoder: VideoTranscoder?, stereoMultiview: Bool) -> ([UInt8]?, VideoFramingNormalization) {
        let norm = transcoder != nil
            ? VideoFramingNormalization(extradataOverride: nil, measuredFraming: .lengthPrefixed(size: 4))
            : normalizeVideoFraming(demuxer: dem, videoStreamIndex: videoIndex, codecpar: codecpar, isLive: isLiveSession)
        if let normalized = norm.extradataOverride { return (normalized, norm) }
        if transcoder != nil { return (nil, norm) }
        if let rebuilt = rebuildHEVCExtradataWithInBandParameterSets(demuxer: dem, videoStreamIndex: videoIndex, codecpar: codecpar, rewindBeforeScan: !isLiveSession) {
            EngineLog.emitLazy("[HLSVideoEngine] rebuilt hvcC with in-band parameter sets: \(codecpar.pointee.extradata_size) B → \(rebuilt.count) B", category: .session)
            return (rebuilt, norm)
        }
        if let rebuilt = rebuildH264ExtradataWithInBandParameterSets(demuxer: dem, videoStreamIndex: videoIndex, codecpar: codecpar, rewindBeforeScan: !isLiveSession) {
            EngineLog.emitLazy("[HLSVideoEngine] rebuilt avcC with in-band parameter sets: \(codecpar.pointee.extradata_size) B → \(rebuilt.count) B (#938)", category: .session)
            return (rebuilt, norm)
        }
        if codecpar.pointee.codec_id == AV_CODEC_ID_HEVC, let ed = codecpar.pointee.extradata,
           case let source = Array(UnsafeBufferPointer(start: ed, count: Int(codecpar.pointee.extradata_size))),
           let canonical = Self.canonicalizeHEVCConfigRecord(source, keepingSEIPayloadTypes: stereoMultiview ? [Self.stereoReferenceDisplaysSEIPayloadType] : []) {
            EngineLog.emitLazy("[HLSVideoEngine] canonicalized hvcC (stripped non-parameter-set NAL arrays): \(source.count) B → \(canonical.count) B (AE#187)", category: .session)
            return (canonical, norm)
        }
        return (nil, norm)
    }

    /// The limits to keep this session's segments in memory with, or nil for files. An event playlist's producer can
    /// neither wait nor start again, and a title has to fit at its busiest stretch.
    private func memoryLimits(plan: [Segment], keyframeBytePositions: [Int64: Int64], sourceBytes: Int64?) -> SegmentMemoryLimits? {
        guard let limits = segmentMemoryLimits, !isLiveSession, !sequentialOrigin, !sequentialOriginPinsProducerToZero else { return nil }
        let busiest = Self.busiestStretchBytes(
            plan: Self.collapseShortSegments(plan, minDurationSeconds: Self.minSegmentDurationSeconds),
            seconds: limits.minimumAheadSeconds, keyframeBytePositions: keyframeBytePositions, sourceBytes: sourceBytes)
        let fits = busiest.map { $0 <= limits.aheadBytes } ?? false
        EngineLog.emitLazy("[HLSVideoEngine] segments in \(fits ? "memory" : "files"): ahead=\(limits.aheadBytes >> 20) MiB played=\(limits.playedBytes >> 20) MiB, busiest \(Int(limits.minimumAheadSeconds))s take \(busiest.map { "\($0 >> 10) KiB" } ?? "an unknown size")", category: .session)
        return fits ? limits : nil
    }

    /// Tells a cache that holds its segments in memory where the picture is and what a warning may drop.
    func connectMemory(_ segmentCache: SegmentCache) {
        guard segmentCache.memory != nil else { return }
        segmentCache.memoryState.pictureIndexProvider = { [weak self] in self?.pictureSegmentIndex }
        segmentCache.memoryState.mayShedOnWarningProvider = { [weak self] in self?.pausedMediaCanBeLoadedAgain ?? false }
        segmentCache.startWatchingMemoryPressure()
    }

    private func allocateSegmentCache(memoryLimits: SegmentMemoryLimits?) -> (SegmentCache, Int) {
        #if os(tvOS)
        let measuredAvail = (try? URL(fileURLWithPath: NSTemporaryDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        #else
        let measuredAvail = (try? URL(fileURLWithPath: NSTemporaryDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        #endif
        let availableBytes = measuredAvail.map { $0 + Int64(parkedCandidate?.totalBytes ?? 0) }
        let capRelaxed = Self.retentionCapRelaxed(forwardWindowSegments: forwardWindowSegments)
        var resolvedBudget: SessionCacheBudgetResolution? = nil
        let claim = RetentionClaims.shared.claim(volumeAvailableBytes: availableBytes) { remaining in
            let b = Self.resolveSessionCacheBudget(requestedBytes: isLiveSession ? nil : requestedSessionCacheBudgetBytes,
                                                   volumeAvailableBytes: remaining, capRelaxed: capRelaxed)
            resolvedBudget = b
            // In memory there is no disk budget to park at, and nothing to hold back from other sessions.
            return memoryLimits != nil ? 0 : b.enforcedBytes
        }
        let budget = resolvedBudget ?? Self.resolveSessionCacheBudget(requestedBytes: nil, volumeAvailableBytes: availableBytes, capRelaxed: capRelaxed)
        let retentionBudget = claim.bytes
        let segmentCache = SegmentCache(
            forwardWindow: plannedForwardWindow, backwardWindow: plannedBackwardWindow, retentionBudgetBytes: retentionBudget,
            hardDiskLimitBytes: isLiveSession || memoryLimits != nil ? nil : sessionCacheHardLimitBytes,
            freeDiskReserveBytes: memoryLimits != nil ? 0 : sessionCacheFreeReserveBytes,
            nativeLiveDVRPolicy: isLiveSession ? nativeLiveDVRPolicy : nil, memoryLimits: memoryLimits,
            onResidentSetChanged: { [weak self] in self?.noteResidentSetChanged() })
        connectMemory(segmentCache)
        claim.track { [weak segmentCache] in segmentCache?.totalBytes ?? 0 }
        withSession { s in
            s.retentionBudgetBytes = retentionBudget; s.sessionCacheVolumeSafetyLimitBytes = budget.volumeSafetyLimitBytes
            s.sessionCacheBaseEffectiveBytes = min(retentionBudget, budget.baseEffectiveBytes)
            s.retentionClaim = claim; s.cache = segmentCache
        }
        onSessionCacheStatusChanged?(sessionCacheStatus())
        EngineLog.emitLazy("[HLSVideoEngine] segment retention budget: requested=\(budget.requestedBytes.map { "\($0 / (1 << 20)) MiB" } ?? "automatic") effective=\(retentionBudget / (1 << 20)) MiB (volumeAvailable=\(availableBytes.map { "\($0 / (1 << 20)) MiB" } ?? "unknown"), forwardWindow=\(forwardWindowSegments) seg"
            + (capRelaxed ? ", opt-in prefetch: default cap relaxed" : "")
            + (claim.heldBackBytes > 0 ? ", \(claim.heldBackBytes / (1 << 20)) MiB held back for other sessions" : "") + ")", category: .session)
        return (segmentCache, retentionBudget)
    }

    private func installVideoConfig(
        codecpar: UnsafeMutablePointer<AVCodecParameters>, sourceCodecpar: UnsafeMutablePointer<AVCodecParameters>,
        videoStream: UnsafeMutablePointer<AVStream>, videoIndex: Int32, videoTimeBase: AVRational,
        route: CodecRoute, stereo: StereoVideoSignal.Resolution, videoExtradataOverride: [UInt8]?,
        framingNormalization: VideoFramingNormalization, transcoder: VideoTranscoder?
    ) throws {
        let p5ColorOverride: MP4SegmentMuxer.ColorOverride? = route.codecTagOverride == "dvh1"
            ? MP4SegmentMuxer.ColorOverride(primaries: AVCOL_PRI_BT2020, trc: AVCOL_TRC_SMPTE2084, space: AVCOL_SPC_BT2020_NCL,
                                            range: codecpar.pointee.color_range == AVCOL_RANGE_UNSPECIFIED ? AVCOL_RANGE_MPEG : codecpar.pointee.color_range)
            : nil
        guard let ownedVideoParams = OwnedCodecParameters(copying: codecpar) else { throw HLSVideoEngineError.openFailed(reason: "codecpar copy failed") }
        let declaredSAR = PixelAspectPolicy.declaredPixelAspect(
            bitstream: sourceCodecpar.pointee.sample_aspect_ratio, container: videoStream.pointee.sample_aspect_ratio,
            width: codecpar.pointee.width, height: codecpar.pointee.height)
        ownedVideoParams.ptr.pointee.sample_aspect_ratio = declaredSAR ?? AVRational(num: 0, den: 1)
        if let sar = declaredSAR {
            EngineLog.emitLazy("[HLSVideoEngine] SAR \(sar.num):\(sar.den) on \(codecpar.pointee.width)x\(codecpar.pointee.height) into the fMP4 sample entry (bitstream=\(codecpar.pointee.sample_aspect_ratio.num):\(codecpar.pointee.sample_aspect_ratio.den) container=\(videoStream.pointee.sample_aspect_ratio.num):\(videoStream.pointee.sample_aspect_ratio.den))", category: .session)
        }
        var framingMeasuredLP = false
        if case .lengthPrefixed? = framingNormalization.measuredFraming { framingMeasuredLP = true }
        stereoSignal = stereo.signal
        servesComposableDolbyVisionRecord = Self.servesComposableDolbyVisionRecord(doviConfig: route.doviConfig, dvVariant: route.dvVariant)
        if stereo.signal != nil || stereoPresentation != .automatic || StereoVideoSignal.containerStereo(codecpar) != nil
            || (videoStream.pointee.disposition & AV_DISPOSITION_MULTILAYER) != 0 {
            EngineLog.emitLazy("[HLSVideoEngine] stereo: \(stereo.reason)", category: .session)
        }
        let frameGrid: CFRFrameGrid? = isLiveSession ? nil : CFRFrameGrid.make(
            sourceTimeBase: videoTimeBase,
            frameRate: transcoder != nil && VideoTranscoder.Configuration.deinterlaceMayDoubleRate(transcodeDeinterlace)
                ? AVRational(num: 0, den: 1)
                : measuredFrameRate ?? (videoStream.pointee.avg_frame_rate.num > 0 ? videoStream.pointee.avg_frame_rate : videoStream.pointee.r_frame_rate),
            startPts: videoStream.pointee.start_time)
        if let fg = frameGrid {
            EngineLog.emitLazy("[HLSVideoEngine] AE#886 frame grid: source TB \(videoTimeBase.num)/\(videoTimeBase.den) is coarser than the frame, muxing on 1/\(fg.outputTimeBase.den) (\(fg.frameTicks) ticks a frame, origin \(fg.originPts))", category: .session)
        }
        let videoConfig = HLSSegmentProducer.StreamConfig(
            codecpar: UnsafePointer(ownedVideoParams.ptr), timeBase: videoTimeBase, codecTagOverride: route.codecTagOverride,
            doviConfig: route.doviConfig, convertP7ToProfile81: route.convertP7ToProfile81, colorOverride: p5ColorOverride,
            extradataOverride: videoExtradataOverride, nalFramingOverride: framingNormalization.measuredFraming,
            convertsAnnexBSamples: framingNormalization.convertsAnnexBSamples, nalFramingLatch: NALFramingLatch(confirmed: framingMeasuredLP),
            stereo: stereo.signal, frameGrid: frameGrid, pulldownLatch: transcoder != nil ? nil : pulldownLatch, transcoder: transcoder)
        videoStreamIndex = videoIndex
        withSession { s in s.ownedCodecParams.append(ownedVideoParams); s.savedVideoConfig = videoConfig }
    }

    private func openCompanionAudio(_ companion: IOReader) throws -> Demuxer {
        let formatHint: String
        if let info = companion as? LiveIngestSourceInfo {
            guard let resolved = info.resolveSegmentFormatHint() else {
                throw HLSVideoEngineError.openFailed(reason: "demuxed-audio companion produced no classifiable first segment")
            }
            formatHint = resolved
        } else { formatHint = "mpegts" }
        let side = Demuxer()
        do { try side.open(reader: companion, formatHint: formatHint, profile: companionOpenProfile, isLive: true) }
        catch { throw HLSVideoEngineError.openFailed(reason: "demuxed-audio companion open failed (\(error))") }
        guard side.audioStreamIndex >= 0, let sideAudioStream = side.stream(at: side.audioStreamIndex) else {
            side.close(); throw HLSVideoEngineError.openFailed(reason: Self.companionWithoutAudioReason)
        }
        if formatHint == "aac" {
            guard let offset90k = (companion as? LiveIngestSourceInfo)?.packedAudioTimestampOffset90k else {
                side.close(); throw HLSVideoEngineError.openFailed(reason: "packed-audio companion carries no program-clock timestamp")
            }
            packedSideAudioStartPts = av_rescale_q(offset90k, AVRational(num: 1, den: 90000), sideAudioStream.pointee.time_base)
        }
        sideAudioDemuxer = side; companionAudioTracks = side.audioTrackInfos()
        EngineLog.emitLazy("[HLSVideoEngine] demuxed-audio companion opened: format=\(formatHint) side demuxer audioStreamIndex=\(side.audioStreamIndex)"
            + (packedSideAudioStartPts.map { " packedStartPts=\($0) (side TB)" } ?? ""), category: .session)
        return side
    }

    private func prepareAudioAndBuildProducer(dem: Demuxer) throws -> (HLSSegmentProducer, Int32, String?, String?) {
        let audioDem: Demuxer
        if isLiveSession, let companion = companionAudioReader {
            let muxedFallback = (dem.audioStreamIndex >= 0 || dem.firstAudioStreamIndexByType >= 0) ? dem : nil
            do { audioDem = try openCompanionAudio(companion) }
            catch let error as HLSVideoEngineError {
                companion.close()
                guard let muxedFallback else { throw error }
                let fb = muxedFallback.audioStreamIndex >= 0 ? muxedFallback.audioStreamIndex : muxedFallback.firstAudioStreamIndexByType
                EngineLog.emitLazy("[HLSVideoEngine] demuxed-audio companion unusable (\(error)); keeping the audio muxed into the variant (stream \(fb))", category: .session)
                audioDem = muxedFallback
            }
        } else { audioDem = dem }

        var autoIdx = audioDem.audioStreamIndex
        if autoIdx < 0, isLiveSession, audioDem.firstAudioStreamIndexByType >= 0 {
            autoIdx = audioDem.firstAudioStreamIndexByType
            EngineLog.emitLazy("[HLSVideoEngine] audio: av_find_best_stream found no usable audio (live probe left empty codecpar?); falling back to first audio-type stream \(autoIdx)", category: .session)
        }
        let audioStreamIndex: Int32
        if let override = audioSourceStreamIndexOverride {
            if Self.isAudioStream(demuxer: audioDem, index: override) {
                audioStreamIndex = override
                EngineLog.emitLazy("[HLSVideoEngine] audio: override accepted, sourceStreamIndex=\(override) (auto would have picked \(autoIdx))", category: .session)
            } else {
                audioStreamIndex = autoIdx
                EngineLog.emitLazy("[HLSVideoEngine] audio: override sourceStreamIndex=\(override) invalid (not an audio stream), falling back to auto=\(autoIdx)", category: .session)
            }
        } else { audioStreamIndex = autoIdx }

        var streamCopyAudio: HLSSegmentProducer.AudioConfig? = nil, audioHLSCodecs: String? = nil, bridgePreferred = false
        let audioLanguage = AudioLanguageMap.iso639_2T(
            forSourceLanguage: audioStreamIndex >= 0 ? audioDem.audioTrackInfos().first(where: { $0.id == Int(audioStreamIndex) })?.language : nil)

        if audioStreamIndex >= 0, let audioStream = audioDem.stream(at: audioStreamIndex) {
            let codecID = audioStream.pointee.codecpar.pointee.codec_id
            applyLiveEmptyAACDefaultIfNeeded(audioDem, streamIndex: audioStreamIndex)
            resolveUnlabelledTrueHDAtmos(audioStream: audioStream, audioDemuxer: audioDem, streamIndex: audioStreamIndex)
            let compat = AudioCodecCompat.from(codecID), acp = audioStream.pointee.codecpar.pointee
            let isHEAAC = acp.codec_id == AV_CODEC_ID_AAC && Self.aacRequiresBridge(
                profile: acp.profile, frameSize: acp.frame_size, hasASC: acp.extradata != nil && acp.extradata_size > 0)
            if compat == .flac && FLACStreamInfo.coreMediaRejectsStreamCopy(UnsafePointer(audioStream.pointee.codecpar)) {
                bridgePreferred = true
                let sizes = FLACStreamInfo.blockSizes(UnsafePointer(audioStream.pointee.codecpar))
                EngineLog.emitLazy("[HLSVideoEngine] audio: FLAC STREAMINFO min_blocksize=\(sizes?.min ?? 0) max_blocksize=\(sizes?.max ?? 0) is below CoreMedia's floor of \(FLACStreamInfo.coreMediaMinimumBlockSize), bridging instead of stream-copy", category: .session)
            } else if Self.flacNeedsRelabel(audioStream.pointee.codecpar) {
                bridgePreferred = true
                EngineLog.emitLazy("[HLSVideoEngine] audio: FLAC layout \(Demuxer.channelLayoutDescription(&audioStream.pointee.codecpar.pointee.ch_layout) ?? "?") is not the default for \(acp.ch_layout.nb_channels) channels and an fMP4 FLAC track cannot label it; serving it as PCM instead of stream-copy", category: .session)
            } else if AACAudioSpecificConfig.coreMediaRejects(UnsafePointer(audioStream.pointee.codecpar)) {
                bridgePreferred = true
                EngineLog.emitLazy("[HLSVideoEngine] audio: AAC config declares channelConfiguration=0 (layout in a PCE), which CoreMedia refuses; bridging \(acp.ch_layout.nb_channels) ch instead of stream-copy", category: .session)
            } else if compat.requiresBridge || isHEAAC {
                bridgePreferred = true
                let detail = Self.spatialRenderingLayout(rendering: objectAudioRendering(for: acp.codec_id), codecID: acp.codec_id, profile: acp.profile, sampleRate: acp.sample_rate)
                    .map { l -> String in Self.objectAudioSource(codecID: acp.codec_id, profile: acp.profile) == .trueHDAtmos ? "Atmos object render into \(l.rawValue), APAC" : "DTS:X render into \(l.rawValue) if its first frame decodes as DTS:X, APAC" }
                    ?? Self.encoderLabel(AudioBridge.bridgeEncoder(for: audioBridgeMode, sourceChannels: acp.ch_layout.nb_channels,
                                                                   flacCarriesLayout: FLACChannelLabels.carries(&audioStream.pointee.codecpar.pointee.ch_layout))).uppercased()
                EngineLog.emitLazy(isHEAAC
                    ? "[HLSVideoEngine] audio: HE-AAC (profile=\(acp.profile) frameSize=\(acp.frame_size)), ADTS stream-copy would mis-signal SBR, bridging instead"
                    : "[HLSVideoEngine] audio: codec=\(compat) (bridge required), decoding + \(detail) re-encode", category: .session)
            } else if compat != .unsupported {
                let stripAdts = Self.prepareAACForFMP4(audioStream.pointee.codecpar)
                if stripAdts { EngineLog.emitLazy("[HLSVideoEngine] audio: AAC/ADTS from TS, synthesised ASC + stripping ADTS for fMP4 stream-copy (no FLAC bridge)", category: .session) }
                guard let ownedAudio = OwnedCodecParameters(copying: audioStream.pointee.codecpar) else {
                    throw HLSVideoEngineError.openFailed(reason: "audio codecpar copy failed")
                }
                withSession { $0.ownedCodecParams.append(ownedAudio) }
                streamCopyAudio = HLSSegmentProducer.AudioConfig(
                    codecpar: UnsafePointer(ownedAudio.ptr), timeBase: audioStream.pointee.time_base,
                    sourceStreamIndex: audioStreamIndex, inputTimeBase: audioStream.pointee.time_base,
                    sourceTimeBase: audioStream.pointee.time_base, bridge: nil, stripAacAdts: stripAdts,
                    language: audioLanguage, statesAACPriming: AACPrimingEditList.sourceStatesPriming(audioStream, containerFormatName: audioDem.containerFormatName))
                audioFallbackDurationPts = Self.computeAudioFallbackDuration(audioStream: audioStream)
                let isJOC = compat == .eac3 && audioStream.pointee.codecpar.pointee.profile == 30
                audioIsAtmosStreamCopy = isJOC; audioHLSCodecs = compat.hlsCodecsString
                let tb = audioStream.pointee.time_base
                EngineLog.emitLazy("[HLSVideoEngine] audio: codec=\(compat) → stream-copy as `\(audioHLSCodecs ?? "?")` \(isJOC ? "[JOC=Atmos] " : "")(fallback duration=\(audioFallbackDurationPts) in audioTb \(tb.num)/\(tb.den))", category: .session)
            } else {
                EngineLog.emitLazy("[HLSVideoEngine] audio: codec id=\(codecID.rawValue) is not in the routing table, no stream-copy decision to make; the bridge cascade decides whether it plays", category: .session)
            }
        }

        if packedSideAudioStartPts != nil, audioStreamIndex >= 0, let s = audioDem.stream(at: audioStreamIndex) {
            let acp = s.pointee.codecpar.pointee, tb = s.pointee.time_base
            packedSideAudioFallbackDurationPts = (tb.num > 0 && tb.den > 0)
                ? max(1, (acp.frame_size > 0 ? Int64(acp.frame_size) : 1024) * Int64(tb.den) / ((acp.sample_rate > 0 ? Int64(acp.sample_rate) : 48000) * Int64(tb.num))) : 1
        }
        if enableNativeSubtitleTrackForSession && nativeSubtitleCueStoresForSession.isEmpty {
            let textTracks = dem.subtitleTrackInfos().filter { !AetherEngine.isBitmapSubtitleCodec($0.codec) }
            if !textTracks.isEmpty {
                let langs = textTracks.map(\.language)
                withSession { s in
                    s.nativeSubtitleCueStoresForSession = textTracks.map { _ in NativeSubtitleCueStore() }
                    s.nativeSubtitleLanguagesForSession = langs; s.nativeSubtitleSourceStreamIndicesForSession = textTracks.map { Int32($0.id) }
                }
                EngineLog.emitLazy("[HLSVideoEngine] #15 auto-attached \(textTracks.count) native subtitle store(s) for the WebVTT rendition (langs=\(langs.map { $0 ?? "und" }))", category: .session)
            }
        }
        let prod = try buildProducerWithAudioCascade(
            preferBridge: bridgePreferred, streamCopyAudio: streamCopyAudio, sourceAudioStreamIndex: audioStreamIndex,
            sourceAudioStream: audioStreamIndex >= 0 ? audioDem.stream(at: audioStreamIndex) : nil,
            audioDemuxer: audioDem, sourceCarriesAudio: audioDem.firstAudioStreamIndexByType >= 0,
            audioHLSCodecs: &audioHLSCodecs, audioLanguage: audioLanguage)
        return (prod, audioStreamIndex, audioLanguage, audioHLSCodecs)
    }

    private static func computeAudioFallbackDuration(audioStream: UnsafeMutablePointer<AVStream>) -> Int64 {
        let acp = audioStream.pointee.codecpar.pointee, sr = Int64(acp.sample_rate), tb = audioStream.pointee.time_base
        guard sr > 0, tb.num > 0, tb.den > 0 else { return 1 }
        let frameSamples: Int64 = acp.frame_size > 0 ? Int64(acp.frame_size)
            : FLACStreamInfo.fixedBlockSize(UnsafePointer(audioStream.pointee.codecpar)) ?? {
                switch acp.codec_id {
                case AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3: return 1536
                case AV_CODEC_ID_MP3: return 1152
                case AV_CODEC_ID_FLAC, AV_CODEC_ID_ALAC: return 4096
                default: return 1024
                }
            }()
        return max(1, (frameSamples * Int64(tb.den)) / (sr * Int64(tb.num)))
    }

    private func configureProviderAndServer(
        prod: HLSSegmentProducer, segmentCache: SegmentCache, plan: [Segment], route: CodecRoute,
        audioHLSCodecs: String?, resolution: (Int, Int), frameRate: Double?, durationSeconds: Double,
        retentionBudget: Int, audioStreamIndex: Int32, servedAudioLanguage: String?,
        servedAudioChannels: Int?, servedAudioIsAtmosStreamCopy: Bool
    ) throws -> (VideoSegmentProvider, HLSLocalServer) {
        let manifestCodecs = audioHLSCodecs.map { "\(route.primaryCodecs),\($0)" } ?? route.primaryCodecs
        let (audioCfg, subStores, subLangs, subInfos) = withSession {
            ($0.savedAudioConfig, $0.nativeSubtitleCueStoresForSession, $0.nativeSubtitleLanguagesForSession, $0.nativeSubtitleRenditionInfosForSession)
        }
        let segmentPlacedHandler: (@Sendable (Int) -> Void)?
        let segmentServedHandler: (@Sendable (Int, Bool, Double?) -> Void)?
        if isLiveSession {
            segmentPlacedHandler = nil; segmentServedHandler = nil
        } else {
            segmentPlacedHandler = { [weak self] idx in self?.handleSegmentPlaced(at: idx) }
            segmentServedHandler = { [weak self] idx, delivered, leadIn in self?.recordSegmentDelivery(index: idx, delivered: delivered, audioLeadIn: leadIn) }
        }
        let prov = VideoSegmentProvider(
            cache: segmentCache, segments: plan, codecsString: manifestCodecs, supplementalCodecs: route.supplementalCodecs,
            resolution: resolution, videoRange: route.videoRange, frameRate: frameRate, hdcpLevel: nil,
            sourceBitrate: sourceBitrate, sourcePeakBitrate: sourcePeakBitrate,
            bridgedAudioPeakBitrate: audioCfg?.bridge?.peakOutputBitRate ?? 0,
            audioLanguage: servedAudioLanguage, audioChannelCount: servedAudioChannels,
            audioIsAtmosStreamCopy: servedAudioIsAtmosStreamCopy, jocObjectsProbe: servedAudioIsAtmosStreamCopy ? jocObjectsProbe : nil,
            audioMenuChoices: audioCfg == nil ? [] : audioTrackChoicesForSession, servedAudioTrackID: Int(audioStreamIndex),
            videoLayout: stereoSignal != nil ? StereoVideoSignal.videoLayout : nil,
            isLive: isLiveSession, servesSegmentsProgressively: servesSegmentsProgressively,
            sequentialAppendPlaylist: sequentialOrigin && !isLiveSession,
            liveWindowSizing: LiveWindowSizing(targetSegmentDurationSeconds: liveCutTargetSeconds, dvrWindowSeconds: dvrWindowSeconds,
                                               retentionBudgetBytes: retentionBudget, edgeCushionSeconds: isLiveSession ? liveEdgeCushionSeconds : nil),
            nativeLiveDVRPolicy: isLiveSession ? nativeLiveDVRPolicy : nil,
            allowsBoundedDegradedStart: liveJoinProfile == .fastZap, startupGraceSeconds: liveStartupGraceSeconds,
            singleSegmentStartupMinimumSeconds: liveStartupSingleSegmentMinimumSeconds,
            boundedStartFloorsAtHoldback: LiveEdgePolicy.boundedStartFloorArmed, firstServeLatchCoversEngineCut: LiveEdgePolicy.firstServeLatchAllArmed,
            blockingReloadOverride: blockingReloadOverride, liveCadencePolicy: liveCadencePolicy,
            restartHandler: isLiveSession ? nil : { [weak self] idx in self?.requestRestart(at: idx) },
            continuousFoldHandler: isLiveSession ? nil : { [weak self] idx in self?.skipPastFold(at: idx) },
            unrecoverableGapHandler: isLiveSession ? nil : { [weak self] _ in self?.surfaceVODSourceFailure(FFmpegErr.eio, "Source segment could not be produced") },
            restartActivity: isLiveSession ? nil : { [weak self] in self?.restartInFlight ?? false },
            activeProducerBase: isLiveSession ? nil : { [weak self] in self?.currentProducerBaseIndex },
            producerWritingIndex: isLiveSession ? nil : { [weak self] in self?.currentProducerWritingIndex },
            producerFinished: isLiveSession ? nil : { [weak self] in self?.currentProducerFinished ?? false },
            sourceBytesFetched: isLiveSession ? nil : { [weak self] in self?.demuxerBytesFetched ?? 0 },
            sourceFirstDataSeconds: isLiveSession ? nil : { [weak self] in self?.demuxerFirstDataSeconds },
            segmentsStartOnRandomAccess: planBoundariesClaimRandomAccess, initialRestartIndex: initialProducerBaseIndex,
            nativeSubtitleStores: subStores, nativeSubtitleLanguages: subLangs, nativeSubtitleRenditionInfos: subInfos,
            stripASSMarkupInVTT: preserveASSMarkupForSubtitleTap, nativeSubtitleDefaultOrdinal: nativeSubtitleDefaultOrdinal,
            nativeSubtitleWholeProgram: nativeSubtitleWholeProgram,
            currentShiftSeconds: { [weak self] in (self?.playlistShiftSeconds ?? 0) + (self?.subtitleStreamStartSeconds ?? 0) },
            segmentPlacedHandler: segmentPlacedHandler, segmentServedHandler: segmentServedHandler)
        prov.consumerBufferedSecondsProvider = consumerBufferedSecondsProvider
        wireProviderCallbacks(prod, to: prov)
        EngineLog.emitLazy("[HLSVideoEngine] prepared: codec=\(manifestCodecs)" + (route.supplementalCodecs.map { " supplemental=\($0)" } ?? "")
            + " resolution=\(resolution.0)x\(resolution.1) fps=\(frameRate.map { String(format: "%.3f", $0) } ?? "nil") range=\(route.videoRange.rawValue) DV=\(route.dvVariant) segments=\(plan.count) duration=\(String(format: "%.1f", durationSeconds))s")
        let srv = HLSLocalServer(provider: prov)
        try srv.start()
        withSession { s in s.provider = prov; s.server = srv }
        return (prov, srv)
    }

    public func serve(panelIsInHDRMode: Bool) throws -> URL {
        guard let prepared = preparedServe else { throw HLSVideoEngineError.openFailed(reason: "serve() without a prepared session") }
        preparedServe = nil
        let stillsAvailable = FrameDecodeContext.yieldsStill(dolbyVisionNoBaseLayer: FrameDecodeContext.isDVNoBaseLayer(codecpar: prepared.codecpar))
        yieldsStills = stillsAvailable; previewNeedsCompositor = !stillsAvailable
        if !stillsAvailable {
            EngineLog.emitLazy("[HLSVideoEngine] Dolby Vision Profile 5 / 10.0 stills are not built in (DolbyVisionStillReshaping trait off): no scrub thumbnails or I-frame stills; scrub previews and the held picture go through the system compositor", category: .session)
        }
        let originIsSerial = sourceReopenableByURL && OriginRequestBudget.shared.requiresSerialRequests(sourceURL)
        func elig(req: Bool, secondReader: Bool, noStills: Bool = false) -> IFrameRenditionEligibility.Verdict {
            IFrameRenditionEligibility.candidate(.init(
                requested: req, isLive: isLiveSession, planBoundariesClaimRandomAccess: planBoundariesClaimRandomAccess,
                sequentialOrigin: sequentialOrigin, heldSourceConnection: openProfile.avioHeldConnection,
                originIsSerial: originIsSerial, isDiscSource: prepared.demuxer.isDiscSource,
                secondReaderAvailable: secondReader, stillsUnavailable: noStills))
        }
        let iFrameCandidate = elig(req: iFramePlaylistRequested, secondReader: sourceReopenableByURL || customIFrameReader != nil, noStills: !stillsAvailable)
        let urlSideOK = elig(req: true, secondReader: sourceReopenableByURL) == .served
        previewReadsSource = previewNeedsCompositor && urlSideOK
        withSession { $0.stillLadderEligible = generatesBackgroundScrubPreviews && !previewNeedsCompositor && stillsAvailable && urlSideOK }
        stillLadderState.withLock { s in
            s.startedAt = .now(); s.lastRungAt = nil; s.playhead = nil; s.cached.removeAll(); s.failures.removeAll(); s.complete = false
        }
        #if os(tvOS)
        let videoCodecNeedsMasterSignaling = prepared.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
        #else
        let videoCodecNeedsMasterSignaling = false
        #endif
        let useMasterPlaylist = !keepsMediaPlaylistRoute && (AetherEngine.forceMasterPlaylistForTesting
            || Self.resolveUseMasterPlaylist(
                videoRange: prepared.videoRange, effectiveDvMode: effectiveDvMode, panelIsInHDRMode: panelIsInHDRMode,
                displaySupportsHDR: displaySupportsHDR, hasNativeSubs: enableNativeSubtitleTrackForSession && !nativeSubtitleCueStoresForSession.isEmpty,
                builtInPanelEngagesOnDemand: Self.builtInPanelEngagesOnDemand, frameRateKnown: prepared.frameRate != nil,
                videoCodecNeedsMasterSignaling: videoCodecNeedsMasterSignaling,
                hasAudioRendition: prepared.servedAudioLanguage != nil || prepared.servedAudioIsAtmosStreamCopy,
                hasIFrameRendition: iFrameCandidate == .served))
        guard let url = useMasterPlaylist ? prepared.server.playlistURL : prepared.server.mediaPlaylistURL else {
            stop(reason: .loadFailed); throw HLSVideoEngineError.openFailed(reason: "server URL not ready")
        }
        servingMasterPlaylist = useMasterPlaylist
        iFrameRenditionVerdict = IFrameRenditionEligibility.resolve(candidate: iFrameCandidate, servingMaster: useMasterPlaylist)
        if iFrameRenditionVerdict == .served,
           let rendition = makeIFrameRendition(plan: prepared.plan, cache: prepared.segmentCache, sourceIsHDR: prepared.videoRange != .sdr || prepared.dvVariant != .none) {
            withSession { s in s.iFrameRendition = rendition; s.iFramePrefetchActive = generatesBackgroundScrubPreviews }
            prepared.provider.setIFrameSource(rendition)
            EngineLog.emitLazy("[HLSVideoEngine] i-frame rendition: served segments=\(prepared.plan.count) format=\(rendition.format.logName)", category: .session)
        } else if iFramePlaylistRequested {
            closeUnusedCustomIFrameReader()
            if iFrameRenditionVerdict == .served { iFrameRenditionVerdict = .absent(.noSecondReader) }
            if case .absent(let reason) = iFrameRenditionVerdict {
                EngineLog.emitLazy("[HLSVideoEngine] i-frame rendition: absent reason=\(reason.rawValue)", category: .session)
            }
        }
        servedSourceIsHDR = prepared.videoRange != .sdr; servedVideoRange = prepared.videoRange
        servedDolbyVisionNeedsMasterBrand = prepared.provider.masterSupplementalCodecs != nil
        servedDolbyVisionConversion = prepared.convertP7ToProfile81 ? .profile7ToProfile81 : nil
        EngineLog.emitLazy("[HLSVideoEngine] serving on \(url.absoluteString) (dvModeAvailable=\(dvModeAvailable) effectiveDvMode=\(effectiveDvMode) panelIsHDR=\(panelIsInHDRMode) displaySupportsHDR=\(displaySupportsHDR) matchContent=\(matchContentEnabled) sourceIsHDR=\(prepared.videoRange != .sdr || effectiveDvMode) useMaster=\(useMasterPlaylist) videoRange=\(prepared.videoRange) dvVariant=\(prepared.dvVariant) audioLang=\(prepared.servedAudioLanguage ?? "none"))")
        EngineLog.emitLazy("[HLSVideoEngine] master audio: " + (useMasterPlaylist
            ? HLSLocalServer.masterAudioSummary(HLSLocalServer.buildMasterPlaylistText(provider: prepared.provider))
            : "not served (media playlist only)"), category: .session)
        return url
    }

    // MARK: - Server URLs, Telemetry & Counters

    public var mediaPlaylistURL: URL? { withSession { $0.server }?.mediaPlaylistURL }
    public var masterPlaylistURL: URL? { withSession { $0.server }?.playlistURL }
    public var reducedHDRMasterPlaylistURL: URL? { withSession { $0.server }?.reducedHDRMasterPlaylistURL }
    var masterCarriesSupplementalCodecs: Bool { withSession { $0.server }?.masterCarriesSupplementalCodecs ?? false }
    public var hasServedMediaSegment: Bool { withSession { $0.server }?.hasServedMediaSegment ?? false }
    var receiverMediaRequestCount: Int { withSession { $0.server }?.receiverMediaRequestCount ?? 0 }
    var hasWaitingMediaServe: Bool { withSession { $0.server }?.hasWaitingMediaServe ?? false }
    func ensureServerListening() -> Bool { withSession { $0.server }?.ensureListening() ?? true }
    func renewedLivePlaylistURL(replacing url: URL) -> URL? { withSession { $0.server }?.renewedLivePlaylistURL(replacing: url) }
    func freshAddress(for url: URL) -> URL? { withSession { $0.server }?.freshAddress(for: url) }
    func markServingMediaAfterFallback() { servingMasterPlaylist = false; tearDownIFrameRendition() }

    func retireProducer(_ old: HLSSegmentProducer?) {
        guard let old else { return }
        let bytes = old.muxerLifetimeFragmentBytes, restarts = old.restartCount
        observerState.withLockUnchecked { $0.retiredMuxedBytes &+= bytes; $0.retiredProducerRestarts &+= restarts }
    }
    func retireDemuxer(_ old: Demuxer?) {
        guard let old else { return }
        let bytes = old.avioBytesFetched
        observerState.withLockUnchecked { $0.retiredDemuxerBytes &+= bytes }
    }
    private func retiredTotals() -> (demuxerBytes: Int64, muxedBytes: Int, producerRestarts: Int) {
        observerState.withLockUnchecked { ($0.retiredDemuxerBytes, $0.retiredMuxedBytes, $0.retiredProducerRestarts) }
    }
    private func subsystemSnapshot() -> (producer: HLSSegmentProducer?, cache: SegmentCache?, server: HLSLocalServer?, demuxer: Demuxer?, audioBridge: (any AudioTranscodingBridge)?) {
        withSession { ($0.producer, $0.cache, $0.server, $0.demuxer, $0.audioBridge) }
    }

    var demuxerBytesFetched: Int64 { (subsystemSnapshot().demuxer?.avioBytesFetched ?? 0) + retiredTotals().demuxerBytes }
    var demuxerFirstDataSeconds: Double? { subsystemSnapshot().demuxer?.avioFirstDataSeconds }
    var segmentCacheTotalBytes: Int { subsystemSnapshot().cache?.totalBytes ?? 0 }
    var keepsSegmentsInMemory: Bool { subsystemSnapshot().cache?.memory != nil }
    var segmentMemoryBytes: Int64? { subsystemSnapshot().cache?.memory.map { Int64($0.heldBytes) } }
    var segmentFileBytesWritten: Int64 { subsystemSnapshot().cache?.fileBytesWritten ?? 0 }
    var bufferFullWaitSeconds: Double? { isLiveSession ? nil : subsystemSnapshot().cache?.bufferFullWaitSeconds }
    var segmentCacheDiskBytes: Int64 { subsystemSnapshot().cache?.diskBytes() ?? 0 }
    var producerRestartCount: Int { (subsystemSnapshot().producer?.restartCount ?? 0) + retiredTotals().producerRestarts }
    var muxedBytesLifetime: Int { (subsystemSnapshot().producer?.muxerLifetimeFragmentBytes ?? 0) + retiredTotals().muxedBytes }
    var serverLifetimeBytesSent: Int { subsystemSnapshot().server?.lifetimeBytesSent ?? 0 }
    var serverRequestCount: Int { subsystemSnapshot().server?.requestCount ?? 0 }
    var liveSegmentCount: Int { isLiveSession ? (withSession { $0.provider }?.segmentCount ?? 0) : 0 }
    var audioBridgeLiveBytes: Int { subsystemSnapshot().audioBridge?.liveBytes.totalBytes ?? 0 }
    var audioBridgeOutputBytesLifetime: Int64 { subsystemSnapshot().audioBridge?.outputBytesLifetime ?? 0 }
    var objectAudioActivity: ObjectAudioActivity? { subsystemSnapshot().audioBridge?.objectAudioActivity }
    var lastAVGapMs: Double { subsystemSnapshot().producer?.lastAVGapMs ?? 0 }
    var restartInFlight: Bool { withSession { $0.restartCoalescer.isInFlight } }
    var currentProducerBaseIndex: Int? { withSession { $0.producer }?.anchoredBaseIndex }
    var currentProducerWritingIndex: Int? { withSession { $0.producer }?.writingIndex }
    var currentProducerFinished: Bool { withSession { $0.producer }?.didFinish ?? false }
    var mediaFetchCountSnapshot: UInt64 { withSession { $0.provider }?.mediaFetchCount ?? 0 }
    var liveSegmentCountSnapshot: Int? { withSession { $0.provider }.map { $0.liveContinuationPoint().nextIndex } }
    var liveProducerParkedSnapshot: Bool? { subsystemSnapshot().producer?.isLiveHeadroomParked }
    var liveOutageEndlistActive: Bool { provider?.liveOutageEndlistLatched ?? false }
    var liveOutageProductionResumed: Bool { provider?.liveOutageProductionResumed ?? false }
    func clearLiveOutageEndlist() { provider?.clearLiveOutageEndlist() }
    @discardableResult func armLiveRejoinStart(atOutputSeconds seconds: Double) -> (segmentIndex: Int, secondsIntoSegment: Double)? { provider?.armLiveRejoinStart(atOutputSeconds: seconds) }
    func clearLiveRejoinStart() { provider?.clearLiveRejoinStart() }
    func liveSegmentHeads(atOutputSeconds seconds: Double) -> (index: Int, secondsIntoSegment: Double, pictureStart: Double, sound: (first: Double, last: Double)?)? { provider?.liveSegmentHeads(atOutputSeconds: seconds) }
    var servedLiveRejoinPlacement: (timeOffset: Double, playlistStartOutputSeconds: Double)? { provider?.servedLiveRejoinPlacement }
    func armLiveItemAxisStatement() { provider?.armLiveItemAxisStatement() }
    var servedLiveItemAxisOutputSeconds: Double? { provider?.servedLiveItemAxisOutputSeconds }
    func residentFloorOutputSeconds() -> Double? { withSession { $0.provider }?.residentFloorOutputSeconds() }
    func residentCeilingOutputSeconds() -> Double? { withSession { $0.provider }?.residentCeilingOutputSeconds() }
    func sealedLiveTargetDurationSeconds() -> Int? { withSession { $0.provider }?.sealedLiveTargetDurationSeconds }

    func residentPlaylistRanges() -> [ClosedRange<Double>] {
        let (cacheRef, plan, seqProv) = withSession { ($0.cache, $0.segmentPlan, sequentialOriginPinsProducerToZero ? $0.provider : nil) }
        guard !isLiveSession, let cacheRef, !plan.isEmpty else { return [] }
        if let ranges = seqProv?.sequentialResidentItemRanges(residentIndexes: cacheRef.residentIndexRanges()) { return ranges }
        return cacheRef.residentIndexRanges().compactMap { r in
            guard r.lowerBound >= 0, r.upperBound < plan.count else { return nil }
            let upper = r.upperBound + 1 < plan.count ? plan[r.upperBound + 1].startSeconds : plan[r.upperBound].startSeconds + plan[r.upperBound].durationSeconds
            return plan[r.lowerBound].startSeconds...upper
        }
    }

    func contiguousForwardReadAheadSeconds(playlistSeconds: Double) -> Double {
        guard let cache = subsystemSnapshot().cache else { return 0 }
        let playheadIdx = segmentIndexForPlaylistTime(playlistSeconds)
        let frontier = cache.contiguousForwardFrontier(fromPlayhead: playheadIdx)
        guard frontier >= playheadIdx else { return 0 }
        return withSession { s -> Double in
            guard frontier >= 0, frontier < s.segmentPlan.count else { return 0 }
            let seg = s.segmentPlan[frontier]; return max(0, (seg.startSeconds + seg.durationSeconds) - playlistSeconds)
        }
    }

    public func sessionCacheStatus() -> SessionCacheStatus {
        let (cache, budget, safetyLimit) = withSession { ($0.cache, $0.sessionCacheBaseEffectiveBytes, $0.sessionCacheVolumeSafetyLimitBytes) }
        let requested = requestedSessionCacheBudgetBytes.map { max(0, $0) }
        if let cache {
            return cache.status(route: .loopbackFMP4, requestedBudgetBytes: requested, baseEffectiveBudgetBytes: budget,
                                volumeSafetyLimitBytes: safetyLimit, capability: isLiveSession ? .unsupported : .active)
        }
        return SessionCacheStatus(
            route: .loopbackFMP4, capability: .inactive, requestedBudgetBytes: requested, volumeSafetyLimitBytes: safetyLimit,
            baseEffectiveBudgetBytes: budget, playbackSafeFloorBytes: 0, effectiveBudgetBytes: budget, currentResidentBytes: 0,
            currentForwardBytes: 0, forwardWindowSegments: plannedForwardWindow, backwardWindowSegments: plannedBackwardWindow,
            producerParked: false, evictionCount: 0, hardWindowFloorExceeded: false, cleanupReason: nil, cleanupResult: .notRun, lastFailure: nil)
    }

    public func diagnosticStats() -> DiagnosticStats {
        let s = subsystemSnapshot(), ab = s.audioBridge?.liveBytes
        return DiagnosticStats(
            segmentCacheCount: s.cache?.count ?? 0, segmentCacheBytes: s.cache?.totalBytes ?? 0,
            producerPacketsWritten: s.producer?.packetsWrittenCount ?? 0, avioBytesFetched: s.demuxer?.avioBytesFetched ?? 0,
            audioFifoSamples: s.audioBridge?.fifoSampleCount ?? 0, audioBridgeFifoBytes: ab?.fifoBytes ?? 0,
            audioBridgeSwrBytes: ab?.swrDelayBytes ?? 0, muxerLifetimeFragmentBytes: s.producer?.muxerLifetimeFragmentBytes ?? 0,
            muxerFragmentCuts: s.producer?.muxerFragmentCuts ?? 0, serverConnectionCount: s.server?.activeConnectionCount ?? 0,
            serverLifetimeBytesSent: s.server?.lifetimeBytesSent ?? 0, serverSendfileBytesSent: s.server?.lifetimeSendfileBytes ?? 0,
            packetsAlive: PacketBalanceTracker.alive, packetsTotalAllocs: PacketBalanceTracker.totalAllocs,
            producerRestartCount: s.producer?.restartCount ?? 0, lastAVGapMs: s.producer?.lastAVGapMs ?? 0,
            serverRequestCount: s.server?.requestCount ?? 0)
    }

    // MARK: - Scrub Thumbnails, Compositor Previews & Still Ladder

    func scrubThumbnailSource(atSeconds seconds: Double) -> ScrubThumbnailSource? {
        guard let prov = withSession({ $0.provider }), let seg = prov.thumbnailSegment(atSeconds: seconds),
              let initSeg = prov.peekInitSegmentWithGeneration() else { return nil }
        let carried = isLiveSession ? 0 : axisState.withLock { $0.epochAxisByIndex.carried(at: seg.index) }
        if keepsSegmentsInMemory {
            guard let buffer = withSession({ $0.cache })?.memory?.buffer(seg.fileURL) else { return nil }
            return ScrubThumbnailSource(segmentIndex: seg.index, startSeconds: seg.startSeconds, durationSeconds: seg.durationSeconds,
                                        carriedOffset: carried, identity: "\(seg.fileURL.path):init\(initSeg.generation)",
                                        initData: initSeg.data, segmentURL: seg.fileURL, buffer: buffer)
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: seg.fileURL.path),
              let vol = attrs[.systemNumber] as? NSNumber, let ino = attrs[.systemFileNumber] as? NSNumber,
              let sz = attrs[.size] as? NSNumber, let mod = attrs[.modificationDate] as? Date else { return nil }
        let identity = "\(vol.uint64Value):\(ino.uint64Value):\(sz.uint64Value):\(mod.timeIntervalSince1970):init\(initSeg.generation)"
        return ScrubThumbnailSource(segmentIndex: seg.index, startSeconds: seg.startSeconds, durationSeconds: seg.durationSeconds,
                                    carriedOffset: carried, identity: identity, initData: initSeg.data, segmentURL: seg.fileURL, buffer: nil)
    }

    private func previewSessionConfig() -> (dir: URL, tag: String?, color: MP4SegmentMuxer.ColorOverride?)? {
        let (dir, tag, color) = withSession { ($0.cache?.sessionDir.appendingPathComponent("preview", isDirectory: true), $0.savedVideoConfig?.codecTagOverride, $0.savedVideoConfig?.colorOverride) }
        return dir.map { ($0, tag, color) }
    }

    private func lookupOrBumpPreview(identity: String) -> CompositorPreviewFile? {
        previewState.withLockUnchecked { s -> CompositorPreviewFile? in
            guard let hit = s.files.firstIndex(where: { $0.identity == identity }) else { return nil }
            let entry = s.files.remove(at: hit); s.files.append(entry); return entry.file
        }
    }

    private func storePreview(identity: String, file: CompositorPreviewFile) {
        let evicted = previewState.withLockUnchecked { s -> [URL] in
            s.files.append((identity, file))
            var out: [URL] = []
            while s.files.count > Self.compositorPreviewFileLimit { out.append(s.files.removeFirst().file.url) }
            return out
        }
        for old in evicted { try? FileManager.default.removeItem(at: old) }
    }

    private static func iFrameEntries(from plan: [Segment]) -> [IFrameRendition.Entry] {
        plan.map { IFrameRendition.Entry(startPts: $0.startPts, startSeconds: $0.startSeconds, durationSeconds: $0.durationSeconds) }
    }

    private static func makeStagingBuilder(in dir: URL, subdir: String, cfg: HLSSegmentProducer.StreamConfig, includeStereo: Bool = false) -> IFrameFragmentBuilder? {
        let staging = dir.appendingPathComponent(subdir, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)) != nil else { return nil }
        return IFrameFragmentBuilder(video: muxerVideoConfig(from: cfg, includeStereo: includeStereo), stagingDir: staging)
    }

    func compositorPreviewFile(atSeconds seconds: Double) -> CompositorPreviewFile? {
        guard previewNeedsCompositor, !isLiveSession else { return nil }
        let request = previewState.withLockUnchecked { s -> Int in s.request &+= 1; return s.request }
        guard let source = scrubThumbnailSource(atSeconds: seconds) else { return sourceKeyframePreviewFile(atSeconds: seconds, request: request) }
        if let hit = lookupOrBumpPreview(identity: source.identity) { return hit }
        guard let cfg = previewSessionConfig() else { return nil }
        let staging = cfg.dir.appendingPathComponent("staging", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)) != nil,
              let built = CompositorPreviewBuilder.build(
                initData: source.initData, segment: source.segmentData(), durationSeconds: source.durationSeconds,
                codecTagOverride: cfg.tag, colorOverride: cfg.color, stagingDir: staging) else { return nil }
        let serial = previewState.withLockUnchecked { s -> Int in s.serial += 1; return s.serial }
        let url = cfg.dir.appendingPathComponent("seg\(source.segmentIndex)-\(serial).mp4")
        guard (try? built.file.write(to: url)) != nil else { return nil }
        let file = CompositorPreviewFile(url: url, startSeconds: source.startSeconds, durationSeconds: source.durationSeconds)
        storePreview(identity: source.identity, file: file)
        return file
    }

    private func sourceKeyframePreviewFile(atSeconds seconds: Double, request: Int) -> CompositorPreviewFile? {
        let (plan, dir) = withSession { ($0.segmentPlan, $0.cache?.sessionDir.appendingPathComponent("preview", isDirectory: true)) }
        guard previewReadsSource, let dir, let index = Self.planIndex(containing: seconds, in: plan) else { return nil }
        let identity = "plan:\(index)"
        if let hit = lookupOrBumpPreview(identity: identity) { return hit }
        guard let (keyframes, builder) = previewKeyframeSource(plan: plan, directory: dir),
              let payload = keyframes.keyframePayload(at: index, isStale: { [weak self] in self?.previewState.withLockUnchecked { $0.request != request } ?? true }),
              let built = builder.build(payload: payload, durationSeconds: plan[index].durationSeconds) else { return nil }
        let serial = previewState.withLockUnchecked { s -> Int in s.serial += 1; return s.serial }
        let url = dir.appendingPathComponent("plan\(index)-\(serial).mp4")
        guard (try? (built.initSegment + built.fragment).write(to: url)) != nil else { return nil }
        let file = CompositorPreviewFile(url: url, startSeconds: plan[index].startSeconds, durationSeconds: plan[index].durationSeconds)
        storePreview(identity: identity, file: file)
        return file
    }

    private func previewKeyframeSource(plan: [Segment], directory: URL) -> (IFrameRendition, PreviewKeyframeBuilder)? {
        previewSetupLock.lock()
        defer { previewSetupLock.unlock() }
        let snap = withSession { s -> ((IFrameRendition, PreviewKeyframeBuilder)?, HLSSegmentProducer.StreamConfig?, DispatchGroup) in
            s.producerOperations.enter()
            if let k = s.previewKeyframes, let b = s.previewKeyframeBuilder { return ((k, b), nil, s.producerOperations) }
            return (nil, s.savedVideoConfig, s.producerOperations)
        }
        defer { snap.2.leave() }
        if let existing = snap.0 { return existing }
        guard previewReadsSource, let cfg = snap.1, !plan.isEmpty,
              let fragBuilder = Self.makeStagingBuilder(in: directory, subdir: "source-staging", cfg: cfg) else { return nil }
        let builder = PreviewKeyframeBuilder(fragBuilder)
        let keyframes = makeKeyframeRendition(
            config: cfg, entries: Self.iFrameEntries(from: plan),
            cache: IFramePayloadCache(directory: directory.appendingPathComponent("payloads", isDirectory: true)),
            format: .keyframes, buildFragment: { _, _, _ in nil }, custom: nil)
        let installed = withSession { s -> (IFrameRendition, PreviewKeyframeBuilder)? in
            if let k = s.previewKeyframes, let b = s.previewKeyframeBuilder { return (k, b) }
            guard s.producerOperations === snap.2, s.savedVideoConfig != nil else { return nil }
            s.previewKeyframes = keyframes; s.previewKeyframeBuilder = builder; return (keyframes, builder)
        }
        guard let installed else { keyframes.shutdown(); builder.close(); return nil }
        if installed.0 !== keyframes { keyframes.shutdown(); builder.close(); return installed }
        EngineLog.emitLazy("[HLSVideoEngine] compositor preview: source keyframe reader ready (segments=\(plan.count))", category: .session)
        return installed
    }

    func compositorHoldFile(atSeconds seconds: Double) -> (url: URL, offsetSeconds: Double)? {
        guard previewNeedsCompositor, !isLiveSession, seconds.isFinite,
              let source = scrubThumbnailSource(atSeconds: seconds), let cfg = previewSessionConfig() else { return nil }
        let staging = cfg.dir.appendingPathComponent("hold-staging", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)) != nil,
              let built = CompositorPreviewBuilder.build(
                initData: source.initData, segment: source.segmentData(), durationSeconds: source.durationSeconds,
                codecTagOverride: cfg.tag, colorOverride: cfg.color, stagingDir: staging, content: .wholeSegment) else { return nil }
        let (serial, previous) = previewState.withLockUnchecked { s -> (Int, URL?) in s.serial += 1; return (s.serial, s.holdURL) }
        let url = cfg.dir.appendingPathComponent("hold\(source.segmentIndex)-\(serial).mp4")
        guard (try? built.file.write(to: url)) != nil else { return nil }
        previewState.withLockUnchecked { $0.holdURL = url }
        if let previous { try? FileManager.default.removeItem(at: previous) }
        return (url, min(max(0, seconds - source.startSeconds + built.compositionDelaySeconds), source.durationSeconds))
    }

    func stillLadderTick(playheadPlaylistSeconds playhead: Double, forwardBufferSeconds: Double) {
        guard playhead.isFinite else { return }
        stillLadderState.withLock { $0.playhead = playhead }
        stillLadderStep(playhead: playhead, forwardBufferSeconds: forwardBufferSeconds)
    }

    private func chainStillLadderRung() {
        guard let playhead = stillLadderState.withLock({ $0.playhead }) else { return }
        stillLadderStep(playhead: playhead, forwardBufferSeconds: contiguousForwardReadAheadSeconds(playlistSeconds: playhead))
    }

    private func stillLadderStep(playhead: Double, forwardBufferSeconds: Double) {
        guard !isLiveSession, playhead.isFinite, readAheadLimitProvider?() == nil else { return }
        let now = DispatchTime.now()
        let ls = stillLadderState.withLock { s -> (started: DispatchTime?, busy: Bool, sinceLast: Double?, skipped: Set<Int>) in
            (s.startedAt, s.readInFlight, s.lastRungAt.map { Self.seconds(from: $0, to: now) }, s.cached.union(s.failures.filter { $0.value >= 2 }.keys))
        }
        guard !ls.busy, let started = ls.started else { return }
        let ss = withSession { s -> (prefetch: Bool, eligible: Bool, jpeg: Bool, plan: [Segment], cache: SegmentCache?) in
            let p = s.iFramePrefetchActive
            let j: Bool = { if p, case .jpeg = s.iFrameRendition?.format { return true }; return false }()
            return (p, s.stillLadderEligible || p, j, s.segmentPlan, s.cache)
        }
        guard ss.eligible, let last = ss.plan.last else { return }
        let resident = ss.prefetch ? [] : ss.cache?.residentIndexRanges() ?? [], starts = ss.plan.map(\.startSeconds)
        let window = ss.prefetch ? KeyframeStillLadder.iFrameWindowSegments : 0
        guard let index = KeyframeStillLadder.nextRung(
            segmentStarts: starts, totalSeconds: last.startSeconds + last.durationSeconds, playheadSeconds: playhead,
            fineWindowSegments: window, isCached: { ls.skipped.contains($0) },
            isResident: { idx in resident.contains { $0.contains(idx) } }) else {
            let (firstTime, count) = stillLadderState.withLock { s -> (Bool, Int) in let f = !s.complete; s.complete = true; return (f, s.cached.count) }
            if firstTime { EngineLog.emitLazy("[StillLadder] complete: \(count) rungs cached", category: .session) }
            return
        }
        let inWindow = window > 0 && abs(index - (KeyframeStillLadder.planIndex(atOrBefore: playhead, in: starts) ?? 0)) <= window
        let origin = OriginRequestBudget.shared.snapshot(for: sourceURL)
        let link = KeyframeStillLadder.LinkState(
            restartInFlight: restartInFlight, seeking: sideReaderLinkGate?.state.seeking ?? false,
            forwardBufferSeconds: forwardBufferSeconds, originInflight: origin?.inflight ?? 0,
            originWaiting: origin?.waiting ?? 0, originPaced: origin?.paced ?? false,
            originSerial: OriginRequestBudget.shared.requiresSerialRequests(sourceURL),
            secondsSinceOriginRefusal: origin?.secondsSinceLastRefusal,
            secondsSinceSessionStart: Self.seconds(from: started, to: now), secondsSinceLastRung: ls.sinceLast,
            minimumSpacingSeconds: inWindow ? KeyframeStillLadder.fineWindowSpacingSeconds : KeyframeStillLadder.rungSpacingSeconds)
        guard KeyframeStillLadder.linkIsIdle(link), let source = makeStillLadderSource(plan: ss.plan),
              stillLadderState.withLock({ s -> Bool in guard !s.readInFlight else { return false }; s.readInFlight = true; s.complete = false; s.lastRungAt = now; return true })
        else { return }
        let buildsFragment = ss.jpeg && inWindow
        stillLadderQueue.async { [weak self] in
            let rungStart = DispatchTime.now()
            let payload = source.keyframes.prefetch(at: index, buildsFragment: buildsFragment)
            guard let self else { return }
            let ms = Self.seconds(from: rungStart, to: .now()) * 1000
            let count = self.stillLadderState.withLock { s -> Int in
                s.readInFlight = false
                if payload != nil { s.cached.insert(index) } else { s.failures[index, default: 0] += 1 }
                return s.cached.count
            }
            EngineLog.emitLazy("[StillLadder] rung idx=\(index) at \(String(format: "%.0f", starts[index]))s "
                + (payload.map { "read \($0.count) B" } ?? "not read") + " in \(String(format: "%.0f", ms))ms (\(count) cached)",
                category: .session, level: payload == nil || count == 1 || count % 25 == 0 ? .info : .verbose)
            if payload != nil, inWindow { self.chainStillLadderRung() }
        }
    }

    func stillLadderFrame(atSeconds seconds: Double) -> StillLadderFrame? {
        guard !isLiveSession, seconds.isFinite else { return nil }
        let cached = stillLadderState.withLock { Array($0.cached) }
        guard !cached.isEmpty else { return nil }
        let (plan, source) = withSession { ($0.segmentPlan, $0.stillLadderEligible ? $0.stillLadderSource : nil) }
        guard let source, let index = KeyframeStillLadder.answeringRung(for: seconds, segmentStarts: plan.map(\.startSeconds), cached: cached) else { return nil }
        guard let payload = source.keyframes.cachedKeyframePayload(at: index) else { stillLadderState.withLock { _ = $0.cached.remove(index) }; return nil }
        let seg = plan[index]
        guard let built = source.builder.build(payload: payload, durationSeconds: seg.durationSeconds) else { return nil }
        return StillLadderFrame(segmentIndex: index, startSeconds: seg.startSeconds, durationSeconds: seg.durationSeconds, initData: built.initSegment, fragment: built.fragment)
    }

    func makeStillLadderSource(plan: [Segment]) -> (keyframes: IFrameRendition, builder: PreviewKeyframeBuilder)? {
        previewSetupLock.lock()
        defer { previewSetupLock.unlock() }
        let snap = withSession { s in
            s.producerOperations.enter()
            return (s.stillLadderSource, s.stillLadderEligible, s.iFramePrefetchActive, s.iFrameRendition,
                    s.savedVideoConfig, s.cache?.sessionDir.appendingPathComponent("still-ladder", isDirectory: true),
                    operations: s.producerOperations)
        }
        defer { snap.operations.leave() }
        if let existing = snap.0 { return existing }
        guard (snap.1 || snap.2), let cfg = snap.4, !plan.isEmpty, let dir = snap.5,
              let fragBuilder = Self.makeStagingBuilder(in: dir, subdir: "staging", cfg: cfg) else { return nil }
        let builder = PreviewKeyframeBuilder(fragBuilder)
        if snap.2, let rendition = snap.3 {
            let installed = withSession { s -> (IFrameRendition, PreviewKeyframeBuilder)? in
                if let e = s.stillLadderSource { return e }
                guard s.iFramePrefetchActive, s.iFrameRendition === rendition else { return nil }
                let m = (rendition, builder); s.stillLadderSource = m; return m
            }
            guard let installed else { builder.close(); return nil }
            if installed.1 !== builder { builder.close(); return installed }
            EngineLog.emitLazy("[StillLadder] reading through the I-frame rendition (segments=\(plan.count), window=\(KeyframeStillLadder.iFrameWindowSegments), format=\(rendition.format.logName))", category: .session)
            return installed
        }
        guard snap.1 else { builder.close(); return nil }
        let url = sourceURL
        let keyframes = makeKeyframeRendition(
            config: cfg, entries: Self.iFrameEntries(from: plan),
            cache: IFramePayloadCache(directory: dir.appendingPathComponent("payloads", isDirectory: true), byteLimit: KeyframeStillLadder.payloadByteLimit),
            format: .keyframes, buildFragment: { _, _, _ in nil }, custom: nil,
            sourceReadsAllowed: {
                let o = OriginRequestBudget.shared.snapshot(for: url)
                return (o?.inflight ?? 0) == 0 && (o?.waiting ?? 0) == 0 && !(o?.paced ?? false) && !OriginRequestBudget.shared.requiresSerialRequests(url)
            })
        let installed = withSession { s -> (IFrameRendition, PreviewKeyframeBuilder)? in
            if let e = s.stillLadderSource { return e }
            guard s.producerOperations === snap.operations, s.stillLadderEligible, s.savedVideoConfig != nil else { return nil }
            let m = (keyframes, builder); s.stillLadderSource = m; return m
        }
        guard let installed else { keyframes.shutdown(); builder.close(); return nil }
        if installed.0 !== keyframes { keyframes.shutdown(); builder.close(); return installed }
        EngineLog.emitLazy("[StillLadder] side reader ready (segments=\(plan.count), serial origin=\(OriginRequestBudget.shared.requiresSerialRequests(url)))", category: .session)
        return installed
    }

    // MARK: - Stop & Teardown

    public func stop() { stop(reason: .sessionStopped) }

    public func stop(reason: SessionCacheCleanupReason) {
        preparedServe = nil; cancelResidentRangesPublish()
        subtitleTapLock.lock(); subtitleTapRoutes.removeAll(); subtitleTapLock.unlock()
        parkedCandidate?.discard(reason: "the session that matched it stopped before adopting"); parkedCandidate = nil
        let parking = reason == .sessionStopped && parksSegmentsAtStop ? parkingSnapshot() : nil
        parksSegmentsAtStop = false

        let (cleanup, retentionClaim) = withSession { s -> (CleanupBundle, RetentionClaims.Claim?) in
            s.sessionEpoch &+= 1; let claim = s.retentionClaim; s.retentionClaim = nil
            let b = CleanupBundle(
                producerOperations: s.producerOperations,
                p: s.producer, s: s.server, c: s.cache, ab: s.audioBridge, d: s.demuxer, sd: s.sideAudioDemuxer,
                preopened: s.preopenedDemuxer, prov: s.provider, iFrames: s.iFrameRendition,
                previewFrames: s.previewKeyframes, previewBuilder: s.previewKeyframeBuilder, ladder: s.stillLadderSource,
                transcoder: s.videoTranscoder, ownedParams: s.ownedCodecParams, reopening: s.reopenDemuxer,
                restartReopening: s.restartReopenDemuxer, reopenReader: s.reopenCustomReader,
                cacheEffectiveBudget: s.sessionCacheBaseEffectiveBytes, cacheVolumeSafetyLimit: s.sessionCacheVolumeSafetyLimitBytes)
            s.producerOperations = DispatchGroup()
            installProducerLocked(nil, in: &s)
            s.liveRecoveryProducer = nil; s.server = nil; s.cache = nil; s.audioBridge = nil; s.demuxer = nil
            s.sideAudioDemuxer = nil; s.preopenedDemuxer = nil; s.provider = nil; s.iFrameRendition = nil
            s.previewKeyframes = nil; s.previewKeyframeBuilder = nil; s.stillLadderSource = nil
            s.stillLadderEligible = false; s.iFramePrefetchActive = false; s.savedVideoConfig = nil; s.savedAudioConfig = nil
            s.videoTranscoder = nil; s.ownedCodecParams = []; s.reopenDemuxer = nil; s.restartReopenDemuxer = nil
            s.reopenCustomReader = nil; s.segmentPlan = []
            return (b, claim)
        }
        retentionClaim?.release()
        previewState.withLockUnchecked { $0.files.removeAll(); $0.holdURL = nil }
        closeUnusedCustomIFrameReader(); signalIFrameLinkWaiters()

        let cacheStatusCallback = onSessionCacheStatusChanged
        let cacheRequestedBudget = requestedSessionCacheBudgetBytes.map { max(0, $0) }
        let cacheCapability: SessionCacheCapability = isLiveSession ? .unsupported : .active

        cleanup.reopening?.markClosed(); cleanup.restartReopening?.markClosed()
        if let ingest = cleanup.reopenReader as? HLSLiveIngestReader { ingest.invalidateTransport() } else { cleanup.reopenReader?.close() }
        cleanup.p?.stop(); cleanup.prov?.cancelWaiters(); cleanup.prov?.setIFrameSource(nil)
        cleanup.c?.releaseMemory()
        cleanup.d?.markClosed(); cleanup.sd?.markClosed(); cleanup.preopened?.markClosed()

        cleanup.producerOperations.notify(queue: .global(qos: .utility)) {
            defer { withExtendedLifetime(cleanup.ownedParams) {} }
            cleanup.iFrames?.shutdown(); cleanup.previewFrames?.shutdown(); cleanup.previewBuilder?.close()
            cleanup.ladder?.keyframes.shutdown(); cleanup.ladder?.builder.close()
            let finished = cleanup.p?.waitForFinish(timeout: 3.0) ?? true
            cleanup.s?.stop()
            if let c = cleanup.c {
                if let parking, finished { Self.park(cache: c, snapshot: parking) }
                _ = c.close(reason: reason)
                cacheStatusCallback?(c.status(route: .loopbackFMP4, requestedBudgetBytes: cacheRequestedBudget,
                                              baseEffectiveBudgetBytes: cleanup.cacheEffectiveBudget,
                                              volumeSafetyLimitBytes: cleanup.cacheVolumeSafetyLimit, capability: cacheCapability))
            }
            cleanup.ab?.close(); cleanup.d?.close(); cleanup.sd?.close(); cleanup.preopened?.close()
            cleanup.transcoder?.invalidate()
        }
    }

    deinit { stop(reason: .sessionStopped) }

    // MARK: - I-Frame Rendition (AE#682)

    private static func muxerVideoConfig(from cfg: HLSSegmentProducer.StreamConfig, includeStereo: Bool) -> MP4SegmentMuxer.VideoConfig {
        MP4SegmentMuxer.VideoConfig(
            codecpar: cfg.codecpar, timeBase: cfg.timeBase, codecTagOverride: cfg.codecTagOverride, doviConfig: cfg.doviConfig,
            colorOverride: cfg.colorOverride, extradataOverride: cfg.extradataOverride,
            convertsAnnexBSamples: cfg.convertsAnnexBSamples, nalFramingLatch: cfg.nalFramingLatch, stereo: includeStereo ? cfg.stereo : nil)
    }

    private func makeIFrameRendition(plan: [Segment], cache segmentCache: SegmentCache, sourceIsHDR: Bool) -> IFrameRendition? {
        guard let cfg = savedVideoConfig, !plan.isEmpty else { return nil }
        let dir = segmentCache.sessionDir.appendingPathComponent("iframes", isDirectory: true)
        let staging = dir.appendingPathComponent("staging", isDirectory: true)
        do { try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true) }
        catch { EngineLog.emitLazy("[HLSVideoEngine] i-frame rendition: staging dir failed: \(error)", category: .session); return nil }
        let keyframeBuilder = IFrameFragmentBuilder(video: Self.muxerVideoConfig(from: cfg, includeStereo: true), stagingDir: staging)
        let format: IFrameRenditionFormat, buildFragment: (Data, Int, IFrameRendition.Entry) -> IFrameFragmentBuilder.Output?
        let par = cfg.codecpar.pointee
        if sourceIsHDR, let sz = IFrameJPEGBuilder.size(codedWidth: Int(par.width), codedHeight: Int(par.height), sarNum: par.sample_aspect_ratio.num, sarDen: par.sample_aspect_ratio.den) {
            let jpeg = IFrameJPEGBuilder(keyframe: keyframeBuilder, width: sz.width, height: sz.height)
            let shortest = plan.map(\.durationSeconds).filter { $0 > 0 }.min() ?? 1
            format = .jpeg(width: sz.width, height: sz.height, bandwidth: IFrameJPEGBuilder.bandwidth(shortestSegmentSeconds: shortest))
            buildFragment = { jpeg.build(payload: $0, index: $1, startSeconds: $2.startSeconds, durationSeconds: $2.durationSeconds) }
        } else {
            format = .keyframes
            buildFragment = { keyframeBuilder.build(payload: $0, index: $1, startSeconds: $2.startSeconds, durationSeconds: $2.durationSeconds) }
        }
        let custom = customIFrameReader; customIFrameReader = nil
        return makeKeyframeRendition(
            config: cfg, entries: Self.iFrameEntries(from: plan),
            cache: IFramePayloadCache(directory: dir.appendingPathComponent("payloads", isDirectory: true),
                                      byteLimit: generatesBackgroundScrubPreviews ? KeyframeStillLadder.payloadByteLimit : 64 * 1024 * 1024),
            format: format, buildFragment: buildFragment, custom: custom)
    }

    private func makeKeyframeRendition(
        config cfg: HLSSegmentProducer.StreamConfig, entries: [IFrameRendition.Entry], cache: IFramePayloadCache,
        format: IFrameRenditionFormat, buildFragment: @escaping (Data, Int, IFrameRendition.Entry) -> IFrameFragmentBuilder.Output?,
        custom: (reader: IOReader, formatHint: String?)?, sourceReadsAllowed readsAllowedOverride: (() -> Bool)? = nil
    ) -> IFrameRendition {
        let framing = cfg.nalFramingOverride ?? A53SEIParser.nalFraming(
            codec: cfg.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC ? .hevc : .h264,
            extradata: cfg.codecpar.pointee.extradata.map { UnsafePointer($0) }, size: Int(cfg.codecpar.pointee.extradata_size))
        let url = sourceURL, headers = sourceHTTPHeaders, headerStore = requestHeaders, decryption = openProfile.decryption
        let reader = IFrameSideReader(
            open: { dem in
                if let custom {
                    try dem.open(reader: custom.reader, formatHint: custom.formatHint, profile: DemuxerOpenProfile.iFrameSideDemuxer.withDecryption(decryption))
                } else {
                    try dem.open(url: url, extraHeaders: headers, profile: DemuxerOpenProfile.iFrameSideDemuxer.withRequestHeaders(headerStore).withDecryption(decryption), isLive: false)
                }
            },
            cleanup: { custom?.reader.close() }, convertP7ToProfile81: cfg.convertP7ToProfile81, nalFraming: framing,
            stripHDR10PlusCodec: stripsHDR10Plus ? cfg.codecpar.pointee.codec_id : nil)
        return IFrameRendition(
            entries: entries, cache: cache, format: format,
            readPayload: { reader.payload(startPts: $0.startPts) }, buildFragment: buildFragment,
            waitForLink: { [weak self] shouldStop in
                let deadline = Date().addingTimeInterval(2)
                while Date() < deadline, !shouldStop(), let self {
                    self.iFrameLinkCondition.lock(); let gen = self.iFrameLinkGeneration; self.iFrameLinkCondition.unlock()
                    let restartBusy = self.restartInFlight, seeking = self.sideReaderLinkGate?.state.seeking ?? false
                    guard restartBusy || seeking else { break }
                    let waitUntil = seeking ? min(deadline, Date().addingTimeInterval(0.05)) : deadline
                    self.iFrameLinkCondition.lock()
                    if self.iFrameLinkGeneration == gen, !shouldStop() { self.iFrameLinkCondition.wait(until: waitUntil) }
                    self.iFrameLinkCondition.unlock()
                }
            },
            sourceReadsAllowed: readsAllowedOverride ?? {
                custom != nil || !(OriginRequestBudget.shared.requiresSerialRequests(url) || OriginRequestBudget.shared.isPaced(url))
            },
            interruptReads: { [weak self] in reader.interrupt(); self?.signalIFrameLinkWaiters() },
            closeReader: { reader.close() })
    }

    private func tearDownIFrameRendition() {
        let (prov, rendition, shared) = withSession { s -> (VideoSegmentProvider?, IFrameRendition?, Bool) in
            let r = s.iFrameRendition; s.iFramePrefetchActive = false
            let sh = r != nil && s.stillLadderSource?.keyframes === r
            if sh { s.stillLadderSource = nil }
            return (s.provider, r, sh)
        }
        prov?.setIFrameSource(nil); signalIFrameLinkWaiters()
        guard let rendition else { return }
        if shared { stillLadderState.withLock { $0.cached.removeAll(); $0.failures.removeAll() } }
        DispatchQueue.global(qos: .utility).async { rendition.shutdown() }
    }

    private func closeUnusedCustomIFrameReader() { customIFrameReader?.reader.close(); customIFrameReader = nil }

    // MARK: - Producer Construction & Wiring

    func makeProducer(baseIndex: Int, liveReopenOutputEndSeconds: Double? = nil, demuxerOverride: Demuxer? = nil) throws -> HLSSegmentProducer {
        let snap = withSession { s -> (
            operations: DispatchGroup, dem: Demuxer?, cache: SegmentCache?, cfg: HLSSegmentProducer.StreamConfig?, audioCfg: HLSSegmentProducer.AudioConfig?,
            sideAudioDemuxer: Demuxer?, plan: [Segment], subIndices: [Int32?], subStores: [NativeSubtitleCueStore],
            retentionBudget: Int, moovPrime: [UInt8]?, moovUnobtainable: Bool, prov: VideoSegmentProvider?
        ) in
            s.producerOperations.enter()
            return (s.producerOperations, demuxerOverride ?? s.demuxer, s.cache, s.savedVideoConfig, s.savedAudioConfig,
             s.sideAudioDemuxer, s.segmentPlan, s.nativeSubtitleSourceStreamIndicesForSession, s.nativeSubtitleCueStoresForSession,
             s.retentionBudgetBytes, s.sessionAudioMoovPrimeFrame, s.sessionAudioMoovPrimeUnobtainable, s.provider)
        }
        defer { snap.operations.leave() }
        guard let dem = snap.dem, let cache = snap.cache, let cfg = snap.cfg else { throw HLSVideoEngineError.notStarted }
        let videoTarget: Int64, desiredVideoTfdt: Int64, desiredAudioTfdt: Int64
        if let endSeconds = liveReopenOutputEndSeconds {
            videoTarget = Int64.min
            desiredVideoTfdt = sourceVideoTbSeconds > 0 ? Int64(endSeconds / sourceVideoTbSeconds) : 0
            desiredAudioTfdt = snap.audioCfg.map { av_rescale_q(desiredVideoTfdt, cfg.timeBase, $0.sourceTimeBase) } ?? 0
        } else if baseIndex > 0, baseIndex < snap.plan.count {
            videoTarget = snap.plan[baseIndex].startPts
            desiredVideoTfdt = sourceVideoTbSeconds > 0 ? Int64((snap.plan[baseIndex].startSeconds / sourceVideoTbSeconds).rounded()) : snap.plan[baseIndex].startPts - firstKeyframePts
            desiredAudioTfdt = snap.audioCfg.map { av_rescale_q(desiredVideoTfdt, cfg.timeBase, $0.sourceTimeBase) } ?? 0
        } else { videoTarget = Int64.min; desiredVideoTfdt = 0; desiredAudioTfdt = 0 }

        let plannedSegs = snap.plan[min(baseIndex, snap.plan.count)..<snap.plan.count]
        var segmentBoundaries = plannedSegs.map(\.startPts)
        if let last = plannedSegs.last { segmentBoundaries.append(last.endPts) }
        let producerEpoch = nextProducerEpoch()
        let prod = HLSSegmentProducer(
            demuxer: dem, videoStreamIndex: videoStreamIndex, video: cfg, audio: snap.audioCfg,
            sideAudioDemuxer: snap.sideAudioDemuxer, cache: cache, baseIndex: baseIndex,
            targetSegmentDurationSeconds: liveCutTargetSeconds, videoFallbackDurationPts: videoFallbackDurationPts,
            audioFallbackDurationPts: audioFallbackDurationPts, restartTargetVideoPts: videoTarget,
            boundaryClaimsRandomAccess: planBoundariesClaimRandomAccess, planBoundaryAxis: planBoundaryAxis,
            keyframeReachTicks: Array(planKeyframeReachTicks.dropFirst(min(baseIndex, planKeyframeReachTicks.count))),
            closedCaptionStreamIndex: closedCaptionStreamIndexForSession,
            subtitleTapStreamIndices: Set(snap.subIndices.compactMap { $0 }),
            subtitlePacketStreamIndices: Set(dem.subtitleTrackInfos().map { Int32($0.id) }),
            desiredFirstVideoTfdtPts: desiredVideoTfdt, desiredFirstAudioTfdtPts: desiredAudioTfdt,
            segmentBoundaries: segmentBoundaries, planAnchorVideoPts: firstKeyframePts, isLive: isLiveSession,
            foldsSequentialTimeline: sequentialOriginPinsProducerToZero, packedSideAudioStartPts: packedSideAudioStartPts,
            packedSideAudioFallbackDurationPts: packedSideAudioFallbackDurationPts,
            bufferAheadSegments: plannedForwardWindow, prefetchDiskBudgetBytes: snap.retentionBudget,
            audioMoovPrimeFrame: snap.moovPrime, audioMoovPrimeKnownUnobtainable: snap.moovUnobtainable,
            audioDelaySeconds: audioDelaySeconds, servesSegmentsProgressively: servesSegmentsProgressively,
            foldsDolbyVisionFEL: foldsDolbyVisionFEL, epoch: producerEpoch)

        prod.sideReaderLinkGate = sideReaderLinkGate; prod.playedMediaLedger = playedMediaLedger
        prod.jocObjectsProbe = jocObjectsProbe; prod.sourceAnnouncesDiscontinuities = liveSourceAnnouncesDiscontinuities
        prod.onFirstHDR10PlusDetected = { [weak self] in self?.notifyHDR10PlusOnce() }
        prod.onFelFoldState = { [weak self] in guard let self, self.isInstalledProducer(producerEpoch) else { return }; self.onDolbyVisionFoldState?($0) }
        prod.onAudioHole = { [weak self] in guard let self, self.isInstalledProducer(producerEpoch) else { return }; self.noteDamagedStretch(fromItemSeconds: $0, toItemSeconds: $1) }
        prod.onVideoShiftKnown = { [weak self] in self?.handleVideoShiftKnown($0, firstItemTfdtPts: $1, normalizationShiftPts: $2, producerEpoch: producerEpoch) }
        prod.onLiveTimelineRebase = { [weak self] in self?.handleLiveTimelineRebase($0, seamOutputSeconds: $1, producerEpoch: producerEpoch) }
        prod.onPumpFinished = { [weak self, weak prod] in guard let self, let prod else { return }; self.handlePumpFinished(prod, reason: $0) }
        prod.wantsToPlayProvider = playIntentProvider
        #if os(tvOS)
        let isTVOS = true
        #else
        let isTVOS = false
        #endif
        let dvMode = effectiveDvMode, servesAsProfile5 = cfg.doviConfig == .rewriteToProfile5
        prod.felFoldUnseenProvider = { [panelPresentsHDRFlag] in
            Self.felFoldIsUnseen(isTVOS: isTVOS, effectiveDvMode: dvMode, servesAsProfile5: servesAsProfile5, panelPresentsHDR: panelPresentsHDRFlag.withLock { $0 })
        }
        prod.playbackPositionProvider = currentPlaybackPositionProvider
        prod.hasStartedRenderingProvider = hasStartedRenderingProvider
        prod.readAheadLimitProvider = readAheadLimitProvider; prod.consumerBufferedSecondsProvider = consumerBufferedSecondsProvider
        prod.outageRunwayProvider = { [weak self] in self?.provider?.outageRunwayAheadOfConsumer ?? false }
        prod.closedCaptionObserver = closedCaptionObserverForSession; prod.a53CaptionObserver = a53CaptionObserverForSession
        prod.nativeVideoFrameTimeObserverProvider = { [weak self] in self?.nativeVideoFrameTimeObserverSnapshot() }
        prod.videoPacketTapProvider = { [weak self] in self?.videoPacketTapSnapshot() }
        prod.stripsHDR10Plus = stripsHDR10Plus
        prod.videoPacketMetadataObserverProvider = { [weak self] in self?.videoPacketMetadataObserverSnapshot() }

        subtitleTapLock.lock(); let routesEmpty = subtitleTapRoutes.isEmpty; subtitleTapLock.unlock()
        if routesEmpty, !snap.subIndices.isEmpty, !snap.subStores.isEmpty {
            rebuildSubtitleTapRoutes(demuxer: dem, videoConfig: cfg, stores: snap.subStores, sourceIndices: snap.subIndices)
        } else if !snap.subStores.isEmpty {
            fillNativeStoresWithHeaderEvents(demuxer: dem, stores: snap.subStores, sourceIndices: snap.subIndices)
        }
        armSubtitleTap(on: prod, demuxer: dem)
        if let prov = snap.prov { wireProviderCallbacks(prod, to: prov) }
        return prod
    }

    func wireProviderCallbacks(_ prod: HLSSegmentProducer, to prov: VideoSegmentProvider) {
        if isLiveSession {
            prov.onLivePlaylistRenewal = { [weak self] in self?.onLivePlaylistRenewal?() }
            prod.onLiveSegmentFinalized = { [weak prov] in prov?.appendLiveSegment(index: $0, startSeconds: $2, durationSeconds: $1, discontinuous: $3) }
            prod.onLiveSegmentSound = { [weak prov] in prov?.noteLiveSegmentSound(index: $0, firstSeconds: $1, lastSeconds: $2) }
            prod.onLiveReadHead = { [weak prov] in prov?.noteLiveReadHead(ptsSeconds: $0) }
            prod.liveResidentCapProvider = { [weak prov] in prov?.liveResidentParkCap() ?? 0 }
        } else if sequentialOrigin {
            prod.onSequentialSegmentFinalized = { [weak prov] in prov?.appendSequentialSegmentDuration(index: $0, durationSeconds: $1) }
        }
    }

    // MARK: - Damaged Stretches, Placement, Axis Tracking & Re-cut

    private func planBoundarySeconds() -> [Double] {
        withSession { s -> [Double] in sourceVideoTbSeconds > 0 ? s.segmentPlan.map { Double($0.startPts) * sourceVideoTbSeconds } : [] }
    }

    func noteDamagedStretch(fromItemSeconds from: Double, toItemSeconds to: Double) {
        let shift = playlistShiftSeconds
        guard let resume = Self.resumeSourceSeconds(after: to + shift, segmentStarts: planBoundarySeconds()) else { return }
        EngineLog.emitLazy("[HLSVideoEngine] damaged stretch at source " + String(format: "%.3f-%.3f", from + shift, to + shift)
            + "s; playback will skip to " + String(format: "%.3f", resume) + "s when it gets there", category: .session)
        onDamagedStretch?(from + shift, resume)
    }

    func skipPastFold(at idx: Int) {
        let boundaries = planBoundarySeconds(), currentCache = cache
        guard let skip = onSkipPastDamage, idx < boundaries.count,
              let target = Self.skipTargetIndex(folded: idx, segmentCount: boundaries.count, isFolded: { (currentCache?.foldCount($0) ?? 0) > 0 }) else {
            EngineLog.emitLazy("[HLSVideoEngine] #358 seg\(idx): no skip past the damage; re-anchoring there", category: .session)
            requestRestart(at: idx); currentCache?.resetHighWaterForRestart(); return
        }
        EngineLog.emitLazy("[HLSVideoEngine] #358 seg\(idx): skipping the damage to seg\(target) at " + String(format: "%.3f", boundaries[target]) + "s", category: .session)
        skip(boundaries[target])
    }

    private func handleVideoShiftKnown(_ shiftPts: Int64, firstItemTfdtPts: Int64, normalizationShiftPts: Int64, producerEpoch: UInt64) {
        let seconds = shiftPts == Int64.min ? 0 : Double(shiftPts) * sourceVideoTbSeconds
        let seamItemSeconds = Double(firstItemTfdtPts) * sourceVideoTbSeconds
        guard !isLiveSession else {
            if isInstalledProducer(producerEpoch) { publishPlaylistShift(seconds, seamItemSeconds: seamItemSeconds) }
            return
        }
        let index = segmentIndexForPlaylistTime(seamItemSeconds)
        let recorded = axisState.withLock { s -> (axis: EpochAxis, alreadyPlaced: Bool)? in
            guard s.installedProducerEpoch == producerEpoch else { return nil }
            let isRecut = s.recutMark?.isOpened(byProducerEpoch: producerEpoch, at: index) == true
            if isRecut { s.recutMark = nil }
            let axis = EpochAxis(presented: seconds, carried: normalizationShiftPts == Int64.min ? 0 : Double(normalizationShiftPts) * sourceVideoTbSeconds, isRecut: isRecut)
            s.epochAxisByIndex.record(axis, at: index)
            return (axis, s.lastPlacedIndex == index)
        }
        guard let recorded else {
            EngineLog.emitLazy("[HLSVideoEngine] gate open at seg\(index) from a superseded producer, ignored", category: .session); return
        }
        gateOpenCondition.lock(); lastGateOpen = (index: index, axis: recorded.axis); gateOpenCondition.broadcast(); gateOpenCondition.unlock()
        if recorded.alreadyPlaced { handleSegmentPlaced(at: index) }
    }

    private func audioLeadIn(atSegment index: Int) -> Double {
        axisState.withLock { $0.segmentDeliveryByIndex[index]?.audioLeadIn }.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
    }

    func handleSegmentPlaced(at index: Int) {
        guard !isLiveSession else { return }
        let snap = axisState.withLock { s -> (epoch: EpochAxis?, disp: Double, off: Double, cur: Double) in
            s.lastPlacedIndex = index
            return (s.epochAxisByIndex.opening(at: index), s.lastPlacementDisplacement, s.placementOffsetSeconds, s.playlistShiftSeconds)
        }
        guard let epoch = snap.epoch, let plannedStart = advertisedStartSeconds(index) else { return }
        let base = Self.placementBase(offset: snap.off, displacement: snap.disp)
        let composedOffset = Self.placementOffset(after: snap.off, placing: epoch.placedOffset, displacement: snap.disp)
        let composed = epoch.carried + composedOffset, seam = Self.seamItemSeconds(advertisedStart: plannedStart, currentShift: base)
        let superseded = axisState.withLock { s -> PublishedPlacement? in
            let prev = s.lastPublishedPlacement
            s.lastPublishedPlacement = PublishedPlacement(index: index, advertisedStart: plannedStart, epoch: epoch, assumedBase: base,
                                                          offsetInForce: snap.off, deliverySerialAtCompose: s.segmentDeliverySerial)
            s.placementOffsetSeconds = composedOffset; return prev
        }
        if let superseded {
            EngineLog.emitLazy("[HLSVideoEngine] #418 seg\(superseded.index) superseded before it was measured; seg\(index) measures the axis it left behind", category: .session)
        }
        EngineLog.emitLazy("[HLSVideoEngine] #418 seg\(index) placed (advertised \(String(format: "%.3f", plannedStart))s, worth \(String(format: "%.3f", epoch.openingSourceAxis))s, sitting \(String(format: "%.3f", snap.disp))s below its axis): axis shift \(String(format: "%.3f", snap.cur))s -> \(String(format: "%.3f", composed))s from item \(String(format: "%.3f", seam))s", category: .session)
        publishPlaylistShift(composed, seamItemSeconds: seam, offset: composedOffset)
    }

    static func placementOffset(after currentOffset: Double, placing epochOffset: Double, displacement: Double) -> Double { placementBase(offset: currentOffset, displacement: displacement) + epochOffset }
    static func placementBase(offset: Double, displacement: Double) -> Double { offset - displacement }
    static func placementDisplacement(offset: Double, measuredBase: Double) -> Double {
        let raw = offset - measuredBase
        return raw.isFinite && abs(raw) > axisRepublishEpsilonSeconds ? min(max(raw, -maxPlacementDisplacementSeconds), maxPlacementDisplacementSeconds) : 0
    }
    static func seamItemSeconds(advertisedStart: Double, currentShift: Double) -> Double { advertisedStart - currentShift }
    static func axisShiftAfterSeek(_ shift: Double, landingIsPlaced: Bool) -> Double {
        landingIsPlaced ? shift : (abs(shift) < axisSnapsBelowSeconds ? 0 : shift)
    }

    func snapAxisAfterSeek(landingItemSeconds: Double, landingIsPlaced: Bool) {
        guard !isLiveSession else { return }
        let current = axisState.withLock { s -> Double in s.firstDeliveredIndexSinceSeek = nil; return s.playlistShiftSeconds }
        let snapped = Self.axisShiftAfterSeek(current, landingIsPlaced: landingIsPlaced)
        guard snapped != current else {
            if landingIsPlaced, current != 0, abs(current) < Self.axisSnapsBelowSeconds {
                EngineLog.emitLazy(String(format: "[HLSVideoEngine] #534 axis %.3fs kept at the seek landing %.3fs (AVPlayer already holds it, so nothing rebuilds)", current, landingItemSeconds), category: .session)
            }
            return
        }
        EngineLog.emitLazy("[HLSVideoEngine] #418 axis \(String(format: "%.3f", current))s discarded at the seek landing \(String(format: "%.3f", landingItemSeconds))s (AVPlayer snaps a sub-second axis)", category: .session)
        axisState.withLock { $0.lastPublishedPlacement = nil }
        publishPlaylistShift(snapped, seamItemSeconds: landingItemSeconds, offset: snapped - sourceStartSeconds)
    }

    static func landingAxisReading(
        landingItemSeconds: Double, ranges: [(Double, Double)], openingSegmentStart: Double,
        worth: Double, assumedBase: Double, standingAxis: Double, openingAudioLeadIn: Double = 0
    ) -> (axis: Double, runStart: Double)? {
        guard let held = ranges.first(where: { $0.0.isFinite && $0.1.isFinite && $0.0 <= landingItemSeconds && landingItemSeconds <= $0.1 }),
              !runOpensAtSeekLanding(held.0, seekLanding: landingItemSeconds, exemptSeam: nil) else { return nil }
        let start = held.0 - openingAudioLeadIn
        guard abs(start - seamItemSeconds(advertisedStart: openingSegmentStart, currentShift: assumedBase)) > placementSeamToleranceSeconds,
              abs(start - openingSegmentStart) <= placementSeamToleranceSeconds else { return nil }
        let axis = measuredPlacementBase(advertisedStart: openingSegmentStart, observedItemStart: start) + worth
        return abs(axis - standingAxis) > axisRepublishEpsilonSeconds ? (axis, start) : nil
    }

    func applyLandingAxisReading(landingItemSeconds: Double, ranges: [(Double, Double)]) -> Bool {
        guard !isLiveSession else { return false }
        let s = axisState.withLock { ($0.lastPublishedPlacement, $0.epochAxisByIndex, $0.lastPlacementDisplacement, $0.placementOffsetSeconds, $0.firstDeliveredIndexSinceSeek, $0.playlistShiftSeconds) }
        guard s.0 == nil, let opening = s.4, let worth = s.1.sourceAxis(at: opening), let adv = advertisedStartSeconds(opening),
              let reading = Self.landingAxisReading(
                landingItemSeconds: landingItemSeconds, ranges: ranges, openingSegmentStart: adv, worth: worth,
                assumedBase: Self.placementBase(offset: s.3, displacement: s.2), standingAxis: s.5, openingAudioLeadIn: audioLeadIn(atSegment: opening))
        else { return false }
        EngineLog.emitLazy("[HLSVideoEngine] #481 the run holding the landing at item \(String(format: "%.3f", landingItemSeconds))s opens at \(String(format: "%.3f", reading.runStart))s, which is seg\(opening)'s own playlist position \(String(format: "%.3f", adv))s, so it carries \(String(format: "%.3f", reading.axis))s and not the \(String(format: "%.3f", s.5))s this session was mapping with", category: .session)
        publishPlaylistShift(reading.axis, seamItemSeconds: reading.runStart, offset: reading.axis - (s.1.carried(at: opening) ?? 0))
        return true
    }

    static func measuredPlacementBase(advertisedStart: Double, observedItemStart: Double, audioLeadIn: Double = 0) -> Double {
        advertisedStart - (observedItemStart - audioLeadIn)
    }
    static func placementRunStart(ranges: [(Double, Double)], predictedSeam: Double, rawSeam: Double? = nil, seekLanding: Double? = nil) -> (start: Double, source: ReadingSource)? {
        if let own = runOpening(at: predictedSeam, in: ranges, seekLanding: seekLanding, landingOnSeamReads: true) { return (own, .ownRun) }
        if let raw = rawSeam, let rebuilt = runOpening(at: raw, in: ranges, seekLanding: seekLanding, landingOnSeamReads: false) { return (rebuilt, .rebuiltTimeline) }
        return nil
    }
    private static func runOpening(at seam: Double, in ranges: [(Double, Double)], seekLanding: Double?, landingOnSeamReads: Bool) -> Double? {
        ranges.filter {
            $0.0.isFinite && abs($0.0 - seam) <= placementSeamToleranceSeconds
                && !runOpensAtSeekLanding($0.0, seekLanding: seekLanding, exemptSeam: landingOnSeamReads ? seam : nil)
        }.min(by: { abs($0.0 - seam) < abs($1.0 - seam) })?.0
    }
    static func runOpensAtSeekLanding(_ runStart: Double, seekLanding: Double?, exemptSeam: Double?) -> Bool {
        guard let seekLanding, abs(runStart - seekLanding) <= seekLandingMatchSeconds else { return false }
        return exemptSeam.map { abs(seekLanding - $0) > seekLandingMatchSeconds } ?? true
    }
    static func placementIsHeld(ranges: [(Double, Double)], seam: Double, seekLanding: Double? = nil) -> Bool {
        ranges.contains {
            guard $0.0.isFinite, $0.1.isFinite else { return false }
            if $0.0 <= seam && seam <= $0.1 { return true }
            let above = $0.0 - seam
            return above > seekLandingMatchSeconds && above <= placementSeamToleranceSeconds && runOpensAtSeekLanding($0.0, seekLanding: seekLanding, exemptSeam: nil)
        }
    }
    static func placementReading(advertisedStart: Double, worth: Double, assumedBase: Double, observedItemStart: Double, audioLeadIn: Double = 0) -> PlacementReading? {
        let base = measuredPlacementBase(advertisedStart: advertisedStart, observedItemStart: observedItemStart, audioLeadIn: audioLeadIn)
        return base.isFinite ? PlacementReading(base: base, axis: base + worth, seam: advertisedStart - base, residual: base - assumedBase) : nil
    }

    func reconcileAxisWithObservedPlacement(observedItemStart: Double, itemClock: Double, source: ReadingSource = .ownRun) {
        guard !isLiveSession, let p = axisState.withLock({ s -> PublishedPlacement? in let v = s.lastPublishedPlacement; s.lastPublishedPlacement = nil; return v }) else { return }
        let leadIn = audioLeadIn(atSegment: p.index)
        guard let reading = Self.placementReading(advertisedStart: p.advertisedStart, worth: p.worth, assumedBase: p.assumedBase, observedItemStart: observedItemStart, audioLeadIn: leadIn) else { return }
        let teaching: DisplacementTeaching = source == .ownRun ? learnPlacementDisplacement(from: p, measuredBase: reading.base) : .notTaught(standing: axisState.withLock { $0.lastPlacementDisplacement })
        let composedAxis = p.assumedBase + p.worth
        let leadInClause = leadIn > 0 ? " (audio from \(String(format: "%.3f", leadIn))s after the picture)" : ""
        guard abs(reading.axis - composedAxis) > Self.axisRepublishEpsilonSeconds else {
            EngineLog.emitLazy("[HLSVideoEngine] #418 seg\(p.index) placement confirmed: AVPlayer holds it from item \(String(format: "%.3f", observedItemStart))s\(leadInClause), base \(String(format: "%.3f", reading.base))s as published; \(teaching.clause)", category: .session)
            return
        }
        EngineLog.emitLazy("[HLSVideoEngine] #418 seg\(p.index) placed on base \(String(format: "%.3f", reading.base))s, not \(String(format: "%.3f", p.assumedBase))s (AVPlayer holds it from item \(String(format: "%.3f", observedItemStart))s\(leadInClause), clock \(String(format: "%.3f", itemClock))s, residual \(String(format: "%+.3f", reading.residual))s): axis \(String(format: "%.3f", composedAxis))s -> \(String(format: "%.3f", reading.axis))s; \(teaching.clause)", category: .session)
        publishPlaylistShift(reading.axis, seamItemSeconds: reading.seam, offset: reading.base + p.epoch.placedOffset)
    }

    @discardableResult
    private func learnPlacementDisplacement(from placement: PublishedPlacement, measuredBase: Double) -> DisplacementTeaching {
        let sample = Self.placementDisplacement(offset: placement.offsetInForce, measuredBase: measuredBase)
        let prev = axisState.withLock { s -> Double in let old = s.lastPlacementDisplacement; s.lastPlacementDisplacement = sample; return old }
        guard abs(sample - prev) > Self.axisRepublishEpsilonSeconds else { return .taught(sample: sample, moved: false) }
        EngineLog.emitLazy("[HLSVideoEngine] #418 seg\(placement.index) sat \(String(format: "%.3f", sample))s below the axis it composed on, not \(String(format: "%.3f", prev))s; the next composition starts there (displacement \(String(format: "%.3f", placement.offsetInForce))s, base measured \(String(format: "%.3f", measuredBase))s)", category: .session)
        return .taught(sample: sample, moved: true)
    }

    func resolveUnreadablePlacement(heldInBuffer: Bool, answered: Bool) {
        guard let p = axisState.withLock({ s -> PublishedPlacement? in let v = s.lastPublishedPlacement; s.lastPublishedPlacement = nil; return v }) else { return }
        let composed = p.assumedBase + p.worth
        guard answered else {
            EngineLog.emitLazy("[HLSVideoEngine] #418 seg\(p.index) is still being served; nothing to read yet, keeping the composed axis \(String(format: "%.3f", composed))s", category: .session); return
        }
        guard !heldInBuffer else {
            EngineLog.emitLazy("[HLSVideoEngine] #418 seg\(p.index) opened no run of its own to measure, but AVPlayer holds those bytes; keeping the composed axis \(String(format: "%.3f", composed))s", category: .session); return
        }
        EngineLog.emitLazy("[HLSVideoEngine] #418 seg\(p.index) never reached AVPlayer's timeline (nothing held at item \(String(format: "%.3f", p.advertisedStart - p.assumedBase))s); rolling the composed axis \(String(format: "%.3f", composed))s back to \(String(format: "%.3f", p.epoch.carried + p.offsetInForce))s", category: .session)
        publishPlaylistShift(p.epoch.carried + p.offsetInForce, seamItemSeconds: Self.seamItemSeconds(advertisedStart: p.advertisedStart, currentShift: p.assumedBase), offset: p.offsetInForce)
    }

    func recordSegmentDelivery(index: Int, delivered: Bool, audioLeadIn: Double? = nil) {
        guard !isLiveSession else { return }
        axisState.withLock { s in
            s.segmentDeliverySerial += 1
            if s.segmentDeliveryByIndex.count > 128 { s.segmentDeliveryByIndex = s.segmentDeliveryByIndex.filter { abs($0.key - index) <= 64 } }
            s.segmentDeliveryByIndex[index] = SegmentDelivery(serial: s.segmentDeliverySerial, delivered: delivered, audioLeadIn: audioLeadIn)
            if delivered, s.firstDeliveredIndexSinceSeek == nil { s.firstDeliveredIndexSinceSeek = index }
        }
    }

    var pendingPlacementDelivery: Bool? {
        axisState.withLock { s -> Bool? in
            guard let p = s.lastPublishedPlacement, let a = s.segmentDeliveryByIndex[p.index], a.serial > p.deliverySerialAtCompose else { return nil }
            return a.delivered
        }
    }
    var pendingPlacement: (seam: Double, rawSeam: Double)? {
        axisState.withLock { s -> (seam: Double, rawSeam: Double)? in
            guard let p = s.lastPublishedPlacement else { return nil }
            let leadIn = s.segmentDeliveryByIndex[p.index]?.audioLeadIn.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
            return (p.advertisedStart - p.assumedBase + leadIn, p.advertisedStart + leadIn)
        }
    }
    var hasPlacementAwaitingMeasurement: Bool { axisState.withLock { $0.lastPublishedPlacement != nil } }

    func preparedSeekLanding(itemSeconds: Double) -> Double {
        guard Self.seekLandingMayRecut(isLiveSession: isLiveSession, sequentialOrigin: sequentialOriginPinsProducerToZero),
              let prov = provider else { return itemSeconds }
        dropUnstartedRecut()
        let index = segmentIndexForPlaylistTime(itemSeconds)
        guard let reach = prov.videoReach(at: index), let adv = advertisedStartSeconds(index),
              Self.needsRecut(landingReach: reach, offsetIntoSegment: itemSeconds - adv,
                              coveringSyncDistance: coveringSyncItemSeconds(atOrBelow: itemSeconds, from: index, provider: prov).map { itemSeconds - $0 })
        else { return itemSeconds }
        EngineLog.emitLazy("[HLSVideoEngine] #412 seek to item \(String(format: "%.3f", itemSeconds))s lands in seg\(index) (advertised \(String(format: "%.3f", adv))s), which cannot start a decode run there and no random-access point is within reach below it; re-cutting from the covering one", category: .session)
        markRecut(at: index)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.requestRestart(at: index, authoritative: true) }
        guard let opened = awaitGateOpen(forIndex: index, timeout: Self.recutGateWaitSeconds) else {
            EngineLog.emitLazy("[HLSVideoEngine] #412 seg\(index) re-cut did not open a gate within \(String(format: "%.1f", Self.recutGateWaitSeconds))s; seeking on the uncorrected position", category: .session)
            return itemSeconds
        }
        EngineLog.emitLazy("[HLSVideoEngine] #412 seg\(index) re-cut opened \(String(format: "%.3f", opened.gateBackoffSeconds))s below its boundary and now covers item \(String(format: "%.3f", itemSeconds))s", category: .session)
        return itemSeconds
    }

    func markRecut(at index: Int) {
        gateOpenCondition.lock(); lastGateOpen = nil; gateOpenCondition.unlock()
        axisState.withLock { $0.recutMark = RecutMark(index: index) }
    }
    private func dropUnstartedRecut() { axisState.withLock { if $0.recutMark?.producerEpoch == nil { $0.recutMark = nil } } }
    private func isInstalledProducer(_ epoch: UInt64) -> Bool { axisState.withLock { $0.installedProducerEpoch == epoch } }
    static func needsRecut(landingReach: SegmentCache.VideoReach, offsetIntoSegment: Double, coveringSyncDistance: Double?) -> Bool {
        if landingReach.serves(offsetSeconds: offsetIntoSegment) { return false }
        return coveringSyncDistance.map { $0 > coldSeekLookbackSeconds } ?? true
    }
    static func seekLandingMayRecut(isLiveSession: Bool, sequentialOrigin: Bool) -> Bool { !isLiveSession && !sequentialOrigin }
    private func advertisedStartSeconds(_ index: Int) -> Double? {
        withSession { index >= 0 && index < $0.segmentPlan.count ? $0.segmentPlan[index].startSeconds : nil }
    }

    private func coveringSyncItemSeconds(atOrBelow itemSeconds: Double, from index: Int, provider: VideoSegmentProvider) -> Double? {
        var best: Double? = nil, j = index
        while j >= 0 {
            guard let adv = advertisedStartSeconds(j) else { return best }
            guard let reach = provider.videoReach(at: j) else { return itemSeconds }
            if case .syncAt(let offset) = reach, adv + offset <= itemSeconds { best = max(best ?? (adv + offset), adv + offset) }
            if adv <= itemSeconds - Self.coldSeekLookbackSeconds { return best }
            j -= 1
        }
        return best
    }

    private func awaitGateOpen(forIndex index: Int, timeout: TimeInterval) -> EpochAxis? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            gateOpenCondition.lock()
            if let open = lastGateOpen, open.index == index { gateOpenCondition.unlock(); return open.axis }
            let signalled = gateOpenCondition.wait(until: deadline)
            gateOpenCondition.unlock()
            if !signalled, Date() >= deadline { return nil }
        }
    }

    private func publishPlaylistShift(_ seconds: Double, seamItemSeconds: Double, offset: Double) {
        axisState.withLock { $0.placementOffsetSeconds = offset; $0.playlistShiftSeconds = seconds }
        notifySubtitleStoresAndHost(shiftSeconds: seconds, seamItemSeconds: seamItemSeconds)
    }
    private func publishPlaylistShift(_ seconds: Double, seamItemSeconds: Double) {
        axisState.withLock { $0.playlistShiftSeconds = seconds }
        notifySubtitleStoresAndHost(shiftSeconds: seconds, seamItemSeconds: seamItemSeconds)
    }
    private func notifySubtitleStoresAndHost(shiftSeconds seconds: Double, seamItemSeconds: Double) {
        let (stores, prov) = withSession { ($0.nativeSubtitleCueStoresForSession, $0.provider) }
        if !stores.isEmpty { stores.forEach { $0.setShiftSeconds(seconds) }; prov?.notifySubtitleUpdate() }
        onPlaylistShiftChanged?(seconds, seamItemSeconds)
    }
    func handleLiveTimelineRebase(_ shiftPts: Int64, seamOutputSeconds: Double, producerEpoch: UInt64) {
        guard isInstalledProducer(producerEpoch) else { return }
        let seconds = shiftPts == Int64.min ? 0 : Double(shiftPts) * sourceVideoTbSeconds
        axisState.withLock { $0.playlistShiftSeconds = seconds }
        onPlaylistShiftRebased?(seconds, seamOutputSeconds)
    }

    // MARK: - Restart Coalescer & Producer Restart

    func releaseSupersededAuthoritativeRestart() { withSession { $0.restartCoalescer.clearSupersededAuthoritativePending() } }

    /// - Parameter keepsPlaying: AVPlayer plays on from stored media meanwhile, so the restart is no seek to report.
    func requestRestart(at idx: Int, authoritative: Bool = false, keepsPlaying: Bool = false,
                        reviving revive: (deadProducer: HLSSegmentProducer?, sessionEpoch: UInt64)? = nil) {
        if sequentialOriginPinsProducerToZero {
            EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(idx) refused: a sequential origin can only be read from byte 0, so the reposition would mislabel content; surfacing source failure", category: .session)
            surfaceVODSourceFailure(FFmpegErr.eio, "Source cannot be repositioned"); return
        }
        let readAhead = provider?.takeReadAheadRestart(idx) ?? false
        let admitted = withSession { s -> (run: Bool, seekTime: Double?, droppedRevive: Bool) in
            if let revive, !Self.meteredReviveStillOwed(
                sessionUnchanged: s.sessionEpoch == revive.sessionEpoch,
                deadProducerInstalled: s.producer === revive.deadProducer && !s.restartCoalescer.isInFlight) { return (false, nil, true) }
            if readAhead || keepsPlaying { s.readAheadRestartTargets.insert(idx) }
            let run = s.restartCoalescer.begin(idx, authoritative: authoritative)
            return (run, idx >= 0 && idx < s.segmentPlan.count ? s.segmentPlan[idx].startSeconds : nil, false)
        }
        if admitted.droppedRevive {
            EngineLog.emitLazy("[HLSVideoEngine] revive at idx=\(idx) dropped at admission: a restart began or the dead producer was replaced after it was scheduled", category: .session); return
        }
        guard admitted.run else {
            EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(idx) coalesced behind in-flight restart", category: .session); return
        }
        var published = false
        func publish(_ target: Int, _ time: Double?) {
            if withSession({ $0.readAheadRestartTargets.remove(target) != nil }), !published {
                EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(target) leaves the player where it is; not published as a seek", category: .session); return
            }
            published = true; onSeekStateChanged?(true, time)
        }
        publish(idx, admitted.seekTime)
        var target = idx
        while true {
            performRestart(at: target)
            let (nextTarget, nextSeekTime) = withSession { s -> (Int?, Double?) in
                let next = s.restartCoalescer.next(justRan: target)
                return (next, next.flatMap { $0 >= 0 && $0 < s.segmentPlan.count ? s.segmentPlan[$0].startSeconds : nil })
            }
            guard let nextTarget else { break }
            EngineLog.emitLazy("[HLSVideoEngine] coalesced restart advancing to settled target idx=\(nextTarget)", category: .session)
            publish(nextTarget, nextSeekTime); target = nextTarget
        }
        withSession { $0.readAheadRestartTargets.removeAll() }
        signalIFrameLinkWaiters()
        if published { onSeekStateChanged?(false, nil) }
    }

    func segmentIndexForPlaylistTime(_ seconds: Double) -> Int {
        if let index = withSession({ sequentialOriginPinsProducerToZero ? $0.provider : nil })?.sequentialSegmentIndex(forPlaylistTime: seconds) { return index }
        return withSession { s -> Int in
            guard !s.segmentPlan.isEmpty else { return 0 }
            var lo = 0, hi = s.segmentPlan.count
            while lo < hi { let mid = lo + (hi - lo) / 2; if s.segmentPlan[mid].startSeconds <= seconds { lo = mid + 1 } else { hi = mid } }
            return min(max(lo - 1, 0), s.segmentPlan.count - 1)
        }
    }

    func producerCoversPlaylistTime(_ seconds: Double) -> Bool { provider?.activeMarchCovers(segmentIndexForPlaylistTime(seconds)) ?? true }
    func registerRestartReopenDemuxer(epoch: UInt64) -> Demuxer? {
        withSession { s -> Demuxer? in guard s.sessionEpoch == epoch else { return nil }; let d = Demuxer(); s.restartReopenDemuxer = d; return d }
    }
    private func unregisterRestartReopenDemuxer(_ dem: Demuxer) {
        withSession { if $0.restartReopenDemuxer === dem { $0.restartReopenDemuxer = nil } }
    }

    private func performRestart(at idx: Int) {
        restartGate.lock(); defer { restartGate.unlock() }
        let prep = withSession { s -> (operations: DispatchGroup, epoch: UInt64, dem: Demuxer, old: HLSSegmentProducer?, ab: (any AudioTranscodingBridge)?, targetPts: Int64, videoTb: AVRational, transcodes: Bool, suspectDead: Bool, outgoingRunStart: Int?, hasSideAudio: Bool)? in
            guard idx >= 0, idx < s.segmentPlan.count, let dem = s.demuxer else { return nil }
            let old = s.producer; installProducerLocked(nil, in: &s)
            let suspect = s.mainDemuxerSuspectDead; s.mainDemuxerSuspectDead = false
            s.producerOperations.enter()
            return (s.producerOperations, s.sessionEpoch, dem, old, s.audioBridge, s.segmentPlan[idx].startPts,
                    s.savedVideoConfig?.timeBase ?? AVRational(num: 1, den: 1000),
                    s.savedVideoConfig?.transcoder != nil, suspect, s.pumpRunStartIndex, s.sideAudioDemuxer != nil)
        }
        guard let prep else { return }
        defer { prep.operations.leave() }
        retireProducer(prep.old)

        let restartStart = DispatchTime.now()
        var stopWaitMs: Double = 0, reopenMs: Double? = nil, activeDem = prep.dem, freshDemuxer: Demuxer? = nil, oldPumpExited = true
        if let old = prep.old {
            old.stop(); oldPumpExited = old.waitForFinish(timeout: 5.0); stopWaitMs = Self.seconds(from: restartStart, to: .now()) * 1000
        }
        if !oldPumpExited || prep.suspectDead {
            if !isLiveSession, !prep.hasSideAudio, let fresh = registerRestartReopenDemuxer(epoch: prep.epoch) {
                let reopenStart = DispatchTime.now()
                let abortedFirst = Self.abortsWedgedReadBeforeReopen(oldPumpExited: oldPumpExited, originSerial: OriginRequestBudget.shared.requiresSerialRequests(sourceURL))
                if abortedFirst { prep.dem.markClosed() }
                do {
                    try fresh.open(url: sourceURL, extraHeaders: sourceHTTPHeaders, profile: restartReopenProfile, isLive: false)
                    prep.dem.markClosed(); freshDemuxer = fresh; activeDem = fresh
                    EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(idx): " + (oldPumpExited ? "#169 demuxer suspect-dead after read error; " : "old producer wedged in a read past 5s; aborted it and ") + "reopened a fresh demuxer", category: .session)
                } catch {
                    unregisterRestartReopenDemuxer(fresh); fresh.close()
                    EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(idx): " + (oldPumpExited ? "#169 suspect-dead demuxer" : "old producer wedged") + "; reopen failed (\(error)), " + (abortedFirst ? "the aborted demuxer stays (one-request origin)" : "reusing the demuxer"), category: .session)
                }
                reopenMs = Self.seconds(from: reopenStart, to: .now()) * 1000
            } else if !oldPumpExited {
                EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(idx): old producer didn't exit within 5s, abandoning it (its in-flight read shares the demuxer and may consume the first post-seek packet; if the new session starts a GOP late, this is why)", category: .session)
            }
        }

        let seekStart = DispatchTime.now()
        if prep.transcodes, activeDem.seek(toKeyframeBefore: prep.targetPts, streamIndex: videoStreamIndex, timeBase: prep.videoTb) {
        } else if activeDem.isDiscSource || !activeDem.seek(to: prep.targetPts, streamIndex: videoStreamIndex) {
            activeDem.seek(to: Double(prep.targetPts) * Double(prep.videoTb.num) / Double(prep.videoTb.den))
        }
        activeDem.notePlaybackRepositioned(); prep.ab?.startSegment()
        let seekMs = Self.seconds(from: seekStart, to: .now()) * 1000

        guard isSessionEpochCurrent(prep.epoch) else {
            if let freshDemuxer { unregisterRestartReopenDemuxer(freshDemuxer); freshDemuxer.close() }
            EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(idx): superseded by stop(), unwinding", category: .session); return
        }
        let newProd: HLSSegmentProducer
        do { newProd = try makeProducer(baseIndex: idx, demuxerOverride: freshDemuxer) }
        catch {
            if let freshDemuxer { unregisterRestartReopenDemuxer(freshDemuxer); freshDemuxer.close() }
            EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(idx) failed: \(error)", category: .session); return
        }
        let installed = withSession { s -> Bool in
            if let freshDemuxer, s.restartReopenDemuxer === freshDemuxer { s.restartReopenDemuxer = nil }
            guard s.sessionEpoch == prep.epoch else { return false }
            if let freshDemuxer { s.demuxer = freshDemuxer }
            installProducerLocked(newProd, in: &s)
            axisState.withLock { $0.recutMark = $0.recutMark?.installing(producerEpoch: newProd.epoch, at: idx) }
            return true
        }
        guard installed else {
            freshDemuxer?.close()
            EngineLog.emitLazy("[HLSVideoEngine] restart at idx=\(idx): superseded by stop(), unwinding", category: .session); return
        }
        if let freshDemuxer {
            retireDemuxer(prep.dem)
            prep.dem.onNetworkPhaseChanged = nil
            freshDemuxer.onNetworkPhaseChanged = onNetworkPhaseChanged
            freshDemuxer.playIntentProvider = playIntentProvider
        }
        newProd.start()

        let elapsedMs = Self.seconds(from: restartStart, to: .now()) * 1000
        let absTargetSec = Double(prep.targetPts) * Double(prep.videoTb.num) / Double(prep.videoTb.den)
        let continuesRun = Self.restartContinuesHarvestRun(runStartIndex: prep.outgoingRunStart, runHighestCaptured: prep.old?.epochHighestCaptured ?? Int.min, restartIndex: idx)
        if continuesRun { subtitlePacketStore.noteHarvestReach(.pump, through: absTargetSec) }
        subtitlePacketStore.noteHarvestAnchor(.pump, at: absTargetSec)
        withSession { $0.pumpRunStartIndex = idx }
        let buildMs = max(0, elapsedMs - stopWaitMs - (reopenMs ?? 0) - seekMs)
        EngineLog.emitLazy("[HLSVideoEngine] producer restarted at idx=\(idx) (seek=\(String(format: "%.2f", absTargetSec))s [absolute source-PTS], restart took \(String(format: "%.0f", elapsedMs))ms; "
            + Self.restartPhaseSummary(stopWaitMs: stopWaitMs, reopenMs: reopenMs, seekMs: seekMs, buildMs: buildMs) + (continuesRun ? "; continues run" : "") + ")", category: .session)
    }

    // MARK: - Initial Seek & AE#1095 Parking

    func seekToInitialProducerStart(_ dem: Demuxer) { initialProducerSeek()?(dem) }

    func initialProducerSeek() -> (@Sendable (Demuxer) -> Void)? {
        let (plan, tb, transcodes) = withSession { ($0.segmentPlan, $0.savedVideoConfig?.timeBase ?? AVRational(num: 1, den: 1000), $0.savedVideoConfig?.transcoder != nil) }
        guard initialProducerBaseIndex > 0, initialProducerBaseIndex < plan.count else { return nil }
        let targetPts = plan[initialProducerBaseIndex].startPts, streamIndex = videoStreamIndex
        return { dem in
            defer { dem.notePlaybackRepositioned() }
            if transcodes, dem.seek(toKeyframeBefore: targetPts, streamIndex: streamIndex, timeBase: tb) { return }
            if dem.isDiscSource || !dem.seek(to: targetPts, streamIndex: streamIndex) {
                dem.seek(to: Double(targetPts) * Double(tb.num) / Double(tb.den))
            }
        }
    }

    func parkingSnapshot() -> ParkingSnapshot? {
        guard let key = parkingKey else { return nil }
        let plan = withSession { $0.segmentPlan }
        guard !plan.isEmpty else { return nil }
        let (axis, shift) = axisState.withLock { ($0.epochAxisByIndex, $0.playlistShiftSeconds) }
        return ParkingSnapshot(key: key, plan: plan, epochAxis: axis, playlistShiftSeconds: shift, subtitles: subtitlePacketStore,
                               unindexedSource: unindexedSource, store: parkingStore, storeLook: parkingStore.lookCount)
    }

    static func park(cache: SegmentCache, snapshot: ParkingSnapshot) {
        guard !cache.storageExhausted, let dir = ParkedSegmentSession.makeDirectory(besides: cache.sessionDir) else { return }
        guard let segments = cache.detachForParking(into: dir.url) else {
            if dir.markerFD >= 0 { Darwin.close(dir.markerFD) }
            try? FileManager.default.removeItem(at: dir.url); return
        }
        snapshot.store.park(ParkedSegmentSession(
            key: snapshot.key, plan: snapshot.plan, segments: segments, epochAxis: snapshot.epochAxis,
            playlistShiftSeconds: snapshot.playlistShiftSeconds, subtitles: snapshot.subtitles,
            unindexedSource: snapshot.unindexedSource, markerFD: dir.markerFD), ifNoLookSince: snapshot.storeLook)
    }

    func adoptParkedSegmentsIfPlanMatches(plan: [Segment], cache segmentCache: SegmentCache) {
        guard let parked = parkedCandidate else { return }
        parkedCandidate = nil
        guard parked.plan == plan else {
            parked.discard(reason: "the segment plan differs (\(parked.plan.count) parked against \(plan.count) segments)"); return
        }
        let start = initialProducerBaseIndex
        let frontier = SegmentCache.parkedAdoptionFrontier(start: start, stored: Set(parked.segments.files.keys),
                                                           folded: Set(parked.segments.foldCounts.keys), planCount: plan.count)
        let adopted = segmentCache.adoptParked(parked.segments, below: frontier)
        guard adopted.segments > 0 else { parked.discard(reason: "none of its segments lie below idx=\(frontier)"); return }
        var axis = parked.epochAxis.keeping(below: frontier)
        if frontier > start { axis.markAdoptedStart(at: start) }
        let adoptedAxis = axis
        axisState.withLock { $0.epochAxisByIndex = adoptedAxis; $0.playlistShiftSeconds = parked.playlistShiftSeconds }
        subtitlePacketStore.adoptContents(of: parked.subtitles)
        initialProducerBaseIndex = frontier
        parked.finishAdoption(segments: adopted.segments, bytes: adopted.bytes, frontier: frontier)
    }
}

/// Serialized builder for source-keyframe previews; keeps `NSLock` because `build` performs blocking fMP4 disk staging.
final class PreviewKeyframeBuilder: @unchecked Sendable {
    private let builder: IFrameFragmentBuilder
    private let lock = NSLock()
    private var closed = false
    init(_ builder: IFrameFragmentBuilder) { self.builder = builder }
    func build(payload: Data, durationSeconds: Double) -> IFrameFragmentBuilder.Output? {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return nil }
        return builder.build(payload: payload, index: 0, startSeconds: 0, durationSeconds: max(durationSeconds, 0.04))
    }
    func close() { lock.lock(); closed = true; lock.unlock() }
}
