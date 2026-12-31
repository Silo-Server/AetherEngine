import CoreMedia
import Foundation
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Drives one playback session's read-to-mux pipeline via `MP4SegmentMuxer` into `SegmentCache`.
/// Forward-only; backward scrubs restart with a new instance at a non-zero `baseIndex`.
final class HLSSegmentProducer: @unchecked Sendable {

    // MARK: - Config Types

    struct StreamConfig {
        let codecpar: UnsafePointer<AVCodecParameters>; let timeBase: AVRational; let codecTagOverride: String?
        let doviConfig: MP4SegmentMuxer.DoviConfigPolicy; let convertP7ToProfile81: Bool
        let colorOverride: MP4SegmentMuxer.ColorOverride?; let extradataOverride: [UInt8]?
        let nalFramingOverride: VideoNALFraming?; let convertsAnnexBSamples: Bool
        let nalFramingLatch: NALFramingLatch?; let stereo: StereoVideoSignal?
        let frameGrid: CFRFrameGrid?; let pulldownLatch: PulldownCadenceLatch?; let transcoder: VideoTranscoder?

        init(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, codecTagOverride: String?,
             doviConfig: MP4SegmentMuxer.DoviConfigPolicy = .keep, convertP7ToProfile81: Bool = false,
             colorOverride: MP4SegmentMuxer.ColorOverride? = nil, extradataOverride: [UInt8]? = nil,
             nalFramingOverride: VideoNALFraming? = nil, convertsAnnexBSamples: Bool = false,
             nalFramingLatch: NALFramingLatch? = nil, stereo: StereoVideoSignal? = nil,
             frameGrid: CFRFrameGrid? = nil, pulldownLatch: PulldownCadenceLatch? = nil,
             transcoder: VideoTranscoder? = nil) {
            self.codecpar = codecpar; self.timeBase = timeBase; self.codecTagOverride = codecTagOverride
            self.doviConfig = doviConfig; self.convertP7ToProfile81 = convertP7ToProfile81
            self.colorOverride = colorOverride; self.extradataOverride = extradataOverride
            self.nalFramingOverride = nalFramingOverride; self.convertsAnnexBSamples = convertsAnnexBSamples
            self.nalFramingLatch = nalFramingLatch; self.stereo = stereo
            self.frameGrid = frameGrid; self.pulldownLatch = pulldownLatch; self.transcoder = transcoder
        }
    }

    struct AudioConfig {
        let codecpar: UnsafePointer<AVCodecParameters>; let timeBase: AVRational; var sourceStreamIndex: Int32
        let inputTimeBase: AVRational; let sourceTimeBase: AVRational; let bridge: (any AudioTranscodingBridge)?
        let stripAacAdts: Bool; let language: String?; let statesAACPriming: Bool

        init(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational, sourceStreamIndex: Int32,
             inputTimeBase: AVRational, sourceTimeBase: AVRational, bridge: (any AudioTranscodingBridge)?,
             stripAacAdts: Bool = false, language: String? = nil, statesAACPriming: Bool = false) {
            self.codecpar = codecpar; self.timeBase = timeBase; self.sourceStreamIndex = sourceStreamIndex
            self.inputTimeBase = inputTimeBase; self.sourceTimeBase = sourceTimeBase
            self.bridge = bridge; self.stripAacAdts = stripAacAdts; self.language = language; self.statesAACPriming = statesAACPriming
        }
    }

    struct PackedAudioSynthClock {
        private(set) var nextPts: Int64; let fallbackDurationPts: Int64
        init(startPts: Int64, fallbackDurationPts: Int64) { self.nextPts = startPts; self.fallbackDurationPts = max(1, fallbackDurationPts) }
        mutating func stamp(packetDuration: Int64) -> Int64 {
            let pts = nextPts; nextPts += packetDuration > 0 ? packetDuration : fallbackDurationPts; return pts
        }
    }

    enum NoCutStallAction: Equatable { case keepReading, holdForSlowDelivery, exitForRetune }
    enum SourceRestartShape: Equatable { case rewind, axisReset }
    enum PacketOrigin { case main, side }
    enum DamagedPacketStream: String { case video, audio }
    enum DamagedPacketAction: String { case held, forwarded, discarded }
    struct DamagedPacketKey: Hashable { let stream: DamagedPacketStream; let action: DamagedPacketAction }
    enum AudioHoleVerdict: Equatable { case damage, intact, undecided }
    struct LiveReplaySample { let signature: LivePacketReplayGuard.Signature; let seconds: Double; let timeBaseSeconds: Double }
    struct ReplayBufferedPacket {
        let packet: UnsafeMutablePointer<AVPacket>; let origin: PacketOrigin
        let sample: LiveReplaySample?; let isDuplicate: Bool; var untimedBoundaryVideo = false
    }
    struct InterruptedSourceReplay: Error {}

    enum PumpExitReason: Sendable, CustomStringConvertible {
        case eof, stopRequested, readError(code: Int32), muxerFailed
        case videoConfigurationChanged(summary: String), needsAudioSampleEntryPrime
        case keyframeStarvation, sourceReplay, segmentStall, backpressureWedge
        case decryptionRefused(kind: PlaybackErrorKind)
        var description: String {
            switch self {
            case .eof: return "eof"
            case .stopRequested: return "stopRequested"
            case .readError(let code): return "readError(\(code))"
            case .muxerFailed: return "muxerFailed"
            case .videoConfigurationChanged: return "videoConfigurationChanged"
            case .needsAudioSampleEntryPrime: return "needsAudioSampleEntryPrime"
            case .keyframeStarvation: return "keyframeStarvation"
            case .sourceReplay: return "sourceReplay"
            case .segmentStall: return "segmentStall"
            case .backpressureWedge: return "backpressureWedge"
            case .decryptionRefused(let kind): return "decryptionRefused(\(kind.rawValue))"
            }
        }
    }

    // MARK: - Constants

    static let discontinuityThresholdSeconds: Double = 10.0, discontinuityBackwardThresholdSeconds: Double = 1.5
    static let mpegTSWrapTicks: Int64 = 8_589_934_592
    static let liveSourceStarvationTimeoutSeconds: TimeInterval = 35, liveWedgeProgressRateThreshold: Double = 40
    static let liveSlowDeliveryMaxHolds = 6, maxSynthesizedStrideSeconds: Double = 1.0
    static let moovPrimeScanByteCap = 128 * 1024 * 1024, moovPrimeScanTimeoutSeconds: TimeInterval = 30
    static let moovPrimeHuntProbeByteCap = 32 * 1024 * 1024, moovPrimeHuntTimeoutSeconds: TimeInterval = 20
    static let moovPrimeHuntFractions: [Double] = [0.5, 0.9, 0.25, 0.75]
    static let progressiveFragmentSeconds: Double = 0.5, gateBackoffStepsSeconds: [Double] = [4, 8, 12, 16, 20, 24, 28, 32]
    static let boundaryOpenToleranceSeconds: Double = 0.5, boundaryProbeGraceSeconds: Double = 1.0
    static let audioFollowSilenceSeconds = 1.0, audioFollowSeamPackets = 8
    static let residentRunMinimumDepth = VideoSegmentProvider.forwardWaitWindow, maxPregateAudioBufferEntries = 65_536
    static let videoSettleSeconds = 1.0, audioHoleThresholdSeconds = 0.25

    private static let rebasePairingWindowSeconds: TimeInterval = 5.0, sourceReplayReconnectWindowSeconds: TimeInterval = 30
    private static let maximumReplayPendingBytes = LivePacketReplayGuard.maximumPendingBytes
    private static let maximumReplayPendingPackets = LivePacketReplayGuard.maximumPendingPackets
    private static let sourceReplayStartWindowSeconds: Double = 10, liveKeyframeGateTimeoutSeconds: TimeInterval = 15
    private static let liveAudioGateTimeoutSeconds: TimeInterval = 5, maxPregateAudioBufferBytes = 8 * 1024 * 1024
    private static let noCutWatchdogTickSeconds: TimeInterval = 1, liveSegmentStallTimeoutSeconds: TimeInterval = 10
    private static let liveSlowDeliveryPtsAdvanceSeconds: Double = 2, pregateLogInterval = 200
    private static let backpressureWedgeLogThresholdSeconds = 12, backpressureWedgeBreakThresholdSeconds = 24
    private static let prefetchDiskParkLogThresholdSeconds = 10, backpressureWedgeFastBreakThresholdSeconds = 5
    private static let liveResidentSegmentCap = 180, pumpRelaxedLeadSeconds = 16.0

    // MARK: - State

    let demuxer: Demuxer; let sideAudioDemuxer: Demuxer?
    fileprivate let recordingSinkBox = OSAllocatedUnfairLock<LiveRecordingSink?>(uncheckedState: nil)
    private var mergeMainLookahead: UnsafeMutablePointer<AVPacket>? = nil, mergeSideLookahead: UnsafeMutablePointer<AVPacket>? = nil
    private var packedSideAudioClock: PackedAudioSynthClock? = nil, mergeMainEOF = false, mergeSideEOF = false
    private var mergeEpochs = DualSourceSeamEpochs()

    var videoStreamIndex: Int32; private let cache: SegmentCache; private let baseIndex: Int
    var anchoredBaseIndex: Int { baseIndex }
    private let sourceVideoTimeBase: AVRational; private let videoCodecparForTap: UnsafePointer<AVCodecParameters>
    private var startedVideoPacketTap = false, griddedVideoPackets = 0, retimedVideoPackets = 0, offGridVideoPackets = 0
    private let frameGrid: CFRFrameGrid?; private let pulldownRetimer: PulldownCadenceRetimer?
    private let videoConfig: StreamConfig; var audioConfig: AudioConfig?; private let shouldScanHDR10Plus: Bool

    private let segmentBoundaries: [Int64]; private let planAnchorVideoPts: Int64
    let isLive: Bool; private let foldsSequentialTimeline: Bool
    private var rebasesTimelineOnDiscontinuity: Bool { isLive || foldsSequentialTimeline }

    private var liveCurrentSegmentIndex: Int, liveSegmentStartPtsSeconds = 0.0, liveFirstSegmentOpened = false
    private var liveSegmentStartByIndex: [Int: Double] = [:], liveSegmentDiscontinuousByIndex: [Int: Bool] = [:]
    private var liveSegmentSoundByIndex: [Int: (first: Double, last: Double)?] = [:], mergedReadInFlight = false

    var onLiveSegmentFinalized: (@Sendable (Int, Double, Double, Bool) -> Void)?
    var onLiveSegmentSound: (@Sendable (Int, Double, Double) -> Void)?
    var onLiveReadHead: (@Sendable (Double) -> Void)?
    var liveResidentCapProvider: (@Sendable () -> Int)?
    var onSequentialSegmentFinalized: (@Sendable (Int, Double) -> Void)?
    var onSequentialSourceEnded: (@Sendable () -> Void)?

    private var vodSegmentStartByIndex: [Int: Double] = [:], seqCapturedAwaitingDuration: Set<Int> = []
    private var seqDurationAwaitingCapture: [Int: Double] = [:], lastSeqLedgerSeg = Int.min
    private var seqNextReportIndex: Int? = nil, seqReadyReports: [Int: Double] = [:], seqHighestAdvertisedIndex = Int.min
    private var loggedVideoWriteFailure = false, loggedSequentialParkSkip = false, loggedSequentialParkTrickle = false
    private var lastSequentialSegmentDuration: Double? = nil, lastMuxedItemAxisSeconds = 0.0

    private var lastRawVideoPts = Int64.min, pendingDiscontinuityFlag = false, pendingForceCutFlag = false
    private var pendingVideoProgramSwitch = false, pendingReinitIsAdCreative = false, samePIDReinitCount = 0
    private var pendingAdVideoConfig: (width: Int32, height: Int32, extradata: [UInt8])? = nil, activeMuxerVideoExtradata: [UInt8]? = nil
    private var vodH264Configuration: H264ConfigurationTracker?
    private var muxerAudioLayout: AC3FrameLayout? = nil, audioLayoutGate = AudioLayoutChangeGate()
    private var pendingAudioLayoutReinit = false, audioLayoutReinitCount = 0
    private var currentMuxerVideoSource: (reconstructed: (width: Int32, height: Int32, extradata: [UInt8])?, isAdCreative: Bool) = (nil, false)
    private var pendingJoinVideoConfig: (width: Int32, height: Int32, extradata: [UInt8])?
    private var pendingAudioInheritSeamOut: (seamOutAudioTb: Int64, at: Date)? = nil
    private var lastIndependentAudioRebase: (boundarySrcDts: Int64, at: Date)? = nil
    private var pendingAudioShiftOverride: (seamOutAudioTb: Int64, boundarySrcDts: Int64, at: Date)? = nil
    private var lastSeenVideoExtradata: Data? = nil, codecParamChangeCount = 0, loggedFirstDiscontinuity = false

    private let targetSegmentDurationSeconds: Double; private var audioMoovPrimeFrame: [UInt8]?
    var jocObjectsProbe: EAC3JOCObjectsProbe?; private let capturesAudioPrimeFrames: Bool
    private var cutDeferredAwaitingAudioSampleEntry = false, _capturedAudioMoovPrimeFrame: [UInt8]? = nil
    var capturedAudioMoovPrimeFrame: [UInt8]? { stateLock.lock(); defer { stateLock.unlock() }; return _capturedAudioMoovPrimeFrame }
    var _audioMoovPrimeUnobtainable = false
    var audioMoovPrimeUnobtainable: Bool { stateLock.lock(); defer { stateLock.unlock() }; return _audioMoovPrimeUnobtainable }
    let audioMoovPrimeKnownUnobtainable: Bool
    var audioBridgeFeedStats: AudioBridge.FeedStats? { audioConfig?.bridge?.feedStats }

    private var currentMuxer: MP4SegmentMuxer? = nil, retiredMuxerBytes = 0, retiredMuxerFragmentCuts = 0
    private var currentMuxerSegmentIndex = Int.min, initCaptured = false
    private var lastVideoSourceDts = Int64.min, lastAudioSourceDts = Int64.min
    var liveReplayGuard = LivePacketReplayGuard(), interruptedReplayHistory: LivePacketReplayGuard? = nil
    var replayPending: [ReplayBufferedPacket] = [], replayReady: [ReplayBufferedPacket] = []
    var replayReadyIndex = 0, replayPendingBytes = 0, replayDeferredError: Error? = nil
    private var damagedPacketCounts: [DamagedPacketKey: Int] = [:]

    private var lastGenuineVideoSourceDts = Int64.min, lastGenuineAudioSourceDts = Int64.min
    private var videoSourceStrideTicks: Int64 = 0, audioSourceStrideTicks: Int64 = 0
    private var videoPacketsSinceGenuineDts = 0, audioPacketsSinceGenuineDts = 0, loggedFirstSynthesizedTimestamp = false
    private var firstSeenVideoSourceDts = Int64.min, firstSeenAudioSourceDts = Int64.min
    private let videoFallbackDurationPts: Int64, audioFallbackDurationPts: Int64
    private var pendingVideoPkt: UnsafeMutablePointer<AVPacket>? = nil, pendingVideoPlacement: CFRFrameGrid.PacketPlacement? = nil
    private var pendingVideoMetadata: VideoPacketMetadata? = nil, pendingAudioPkt: UnsafeMutablePointer<AVPacket>? = nil
    private var pendingVideoSegIndex = 0, pendingAudioSegIndex = 0, firstSyncItemPtsBySegment: [Int: Int64] = [:]
    private var audioFollowsVideoCut: Bool { !isLive && onSequentialSegmentFinalized != nil }
    private var vodCutter: VODSegmentCutter

    private var loggedFirstVideoPktInfo = false, loggedFirstVideoNewExtradata = false, loggedP7ConversionFailure = false
    private var loggedEnhancementLayerType = false, convertP7Active = false, loggedRPUGapFill = false
    private var rpuGapFiller: DoviRpuGapFiller?; private let foldsDolbyVisionFEL: Bool
    #if DolbyVisionFelCurves
    private var felLookahead: FelCurveLookahead? = nil, felLookaheadDecided = false
    #endif
    private var loggedFirstDtsBump = false, loggedFirstDtsDrop = false, loggedFirstAudioDtsBump = false
    var fieldJoiner: H264FieldPairJoiner?; private var fieldJoinerDecided = false, transcodeStage: VideoTranscodeStage? = nil

    private let restartTargetVideoPts: Int64, boundaryClaimsRandomAccess: Bool, planBoundaryAxis: PlanBoundaryAxis
    private var restartGateReachTicks: Int64 { effectiveGateTargetPts == restartTargetVideoPts ? vodCutter.reach(at: 0) : 0 }
    private var effectiveGateTargetPts: Int64, gateBackoffAttempts = 0, gateProvenEmptyFromPts: Int64
    private var restartTargetAudioDts: Int64, audioWaitForVideo: Bool
    private var firstActualVideoDts = Int64.min, firstActualAudioDts = Int64.min
    var sideReaderLinkGate: SideReaderLinkGate? = nil, playedMediaLedger: PlayedMediaLedger? = nil, sourceAnnouncesDiscontinuities = false

    private var audioFollowVideoTicksSinceBound: Int64 = 0, audioFollowSeamSinceBound = false
    private var audioFollowCandidate: (index: Int32, packets: Int)? = nil, audioFollowPreviouslyBound: Set<Int32> = []
    private var audioFollowRefusalLogged: Set<Int32> = [], configuredAudioSourceStreamIndex: Int32? = nil

    private struct PacketCounters: Sendable {
        var restartCount = 0, lastAVGapMs = 0.0, packetsWrittenCount = 0
        var videoGateOpened = false, lastPregateDroppedKeyframePts = Int64.min, starvedVideoDrops = 0
    }
    private let packetCounters = OSAllocatedUnfairLock(initialState: PacketCounters())

    var restartCount: Int { packetCounters.withLock { $0.restartCount } }
    func bumpRestartCount() { packetCounters.withLock { $0.restartCount &+= 1 } }
    var lastAVGapMs: Double { packetCounters.withLock { $0.lastAVGapMs } }
    private func setLastAVGapMs(_ value: Double) { packetCounters.withLock { $0.lastAVGapMs = value } }
    var packetsWrittenCount: Int { packetCounters.withLock { $0.packetsWrittenCount } }
    private func bumpPacketsWritten() { packetCounters.withLock { $0.packetsWrittenCount &+= 1 } }
    var videoGateOpened: Bool { packetCounters.withLock { $0.videoGateOpened } }
    var lastPregateDroppedKeyframePts: Int64 { packetCounters.withLock { $0.lastPregateDroppedKeyframePts } }
    var starvedVideoDrops: Int { packetCounters.withLock { $0.starvedVideoDrops } }
    var hasRestartTarget: Bool { restartTargetVideoPts != Int64.min }
    private func markVideoGateOpened() { packetCounters.withLock { $0.videoGateOpened = true } }
    private func notePregateDroppedKeyframe(pts: Int64) {
        packetCounters.withLock { if pts > $0.lastPregateDroppedKeyframePts { $0.lastPregateDroppedKeyframePts = pts } }
    }

    private var firstActualVideoPts = Int64.min, loggedFirstLeadingDrop = false, droppedLeadingAudioCount = 0
    private var pregateVideoDropCount = 0, pregateKeyDropCount = 0, pregateAudioDropCount = 0
    private var pregateWaitStart: Date? = nil, audioGateWaitStart: Date? = nil
    private var pregateAudioBuffer: [(UnsafeMutablePointer<AVPacket>, PacketOrigin)] = [], pregateAudioBufferBytes = 0
    private var pregateAudioReplaySorted = false, pregateAudioReplayIndex = 0, pregateAudioOverflowLogged = false
    private var lastPregateVideoLog = 0, lastPregateAudioLog = 0

    private var lastLiveSegmentFinalizeAt: Date?; var noCutWatchdog: NoCutStallWatchdog?
    private var noCutWatchdogTimer: DispatchSourceTimer?
    private let noCutWatchdogQueue = DispatchQueue(label: "aether.nocut.watchdog", qos: .userInitiated)
    private let liveHeadroomParkedFlag = OSAllocatedUnfairLock(initialState: false)
    var isLiveHeadroomParked: Bool { liveHeadroomParkedFlag.withLock { $0 } }
    private func setLiveHeadroomParked(_ parked: Bool) { liveHeadroomParkedFlag.withLock { $0 = parked } }

    private let desiredFirstVideoTfdtPts: Int64; private var desiredFirstAudioTfdtPts: Int64
    private var videoShiftPts = Int64.min, audioShiftPts = Int64.min, adoptedFirstSegment = false
    private let bufferAheadSegments: Int, prefetchDiskBudgetBytes: Int, audioDelaySeconds: Double, servesSegmentsProgressively: Bool

    private var pumpQoSCurrent: qos_class_t = QOS_CLASS_USER_INITIATED, pumpQoSLastSeg = Int.min, pumpEpochHighestStored = Int.min
    private let epochHighestCapturedBox = OSAllocatedUnfairLock(initialState: Int.min)
    private let writingIndexBox: OSAllocatedUnfairLock<Int>
    /// The segment this producer writes next: it will not write one before it. `Int.max` while it waits on segments
    /// that are already stored.
    var writingIndex: Int { writingIndexBox.withLock { $0 } }
    private func noteWriting(_ index: Int) { writingIndexBox.withLock { $0 = index } }
    var epochHighestCaptured: Int { epochHighestCapturedBox.withLock { $0 } }
    private var pumpUnwinding = false, pumpQoSNextCheckNanos: UInt64 = 0
    private var pumpRelaxationRate = PumpRelaxationRateProbe(), pumpRelaxationRefused = false

    let stateLock = NSLock(); private var pumpStarted = false, shouldStop = false, _backpressureWedgeBroken = false
    private let finishCondition = NSCondition(); private var didFinishFlag = false
    var didFinish: Bool { finishCondition.lock(); defer { finishCondition.unlock() }; return didFinishFlag }

    var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    var nativeVideoFrameTimeObserverProvider: (@Sendable () -> NativeVideoFrameTimeObserver?)?
    var videoPacketTapProvider: (@Sendable () -> VideoPacketTap?)? = nil, stripsHDR10Plus = false
    var videoPacketMetadataObserverProvider: (@Sendable () -> VideoPacketMetadataObserver?)?
    let epoch: UInt64
    var onVideoShiftKnown: (@Sendable (_ shiftPts: Int64, _ firstItemTfdtPts: Int64, _ normalizationShiftPts: Int64) -> Void)?
    var onAudioHole: (@Sendable (_ fromItemSeconds: Double, _ toItemSeconds: Double) -> Void)?
    var onLiveTimelineRebase: (@Sendable (_ shiftPts: Int64, _ seamOutputSeconds: Double) -> Void)?
    var onPumpFinished: (@Sendable (PumpExitReason) -> Void)?
    var wantsToPlayProvider: (@Sendable () -> Bool)? = nil, felFoldUnseenProvider: (@Sendable () -> Bool)? = nil
    var onFelFoldState: (@Sendable (DolbyVisionFoldState) -> Void)?
    var playbackPositionProvider: (@Sendable () -> Double?)? = nil, outageRunwayProvider: (@Sendable () -> Bool)? = nil
    var hasStartedRenderingProvider: (@Sendable () -> Bool)?
    var readAheadLimitProvider: (@Sendable () -> Double?)? = nil, consumerBufferedSecondsProvider: (@Sendable () -> Double?)? = nil

    var closedCaptionStreamIndex: Int32 = -1
    var closedCaptionObserver: (@Sendable (UnsafePointer<AVPacket>, AVRational) -> Void)?
    var a53CaptionObserver: (@Sendable ([CCDataParser.CCTriplet], Int64, Int64, AVRational) -> Void)?
    private let a53CodecKind: A53SEIParser.CodecKind?, a53NALFraming: A53SEIParser.NALFraming, liveH264AnnexBJoin: Bool
    var subtitleTapStreamIndices: Set<Int32>, subtitlePacketStreamIndices: Set<Int32>
    var subtitleTapObserver: (@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational) -> Void)?
    var subtitlePacketSink: (@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational) -> Void)?
    private var subtitleTapTimeBases: [Int32: AVRational] = [:], closedCaptionStreamTimeBase = AVRational(num: 1, den: 1)

    var firstSegmentDiscontinuous = false
    private var hdr10PlusDetected = false, pumpFirstReadLogged = false, implausibleTimestampLogged = false
    private var admittedVideoProgress = VideoPacketProgress(), loggedUnfillableAudioHole = false
    private var unconfirmedAudioHoles: [(from: Double, to: Double)] = [], vodLedgerLastRoutedSeg = Int.min
    var positionBeforeFirstRead: (@Sendable () -> Void)?

    // MARK: - Init & Lifecycle

    init(demuxer: Demuxer, videoStreamIndex: Int32, video: StreamConfig, audio: AudioConfig? = nil,
         sideAudioDemuxer: Demuxer? = nil, cache: SegmentCache, baseIndex: Int = 0,
         targetSegmentDurationSeconds: Double = 6.0, videoFallbackDurationPts: Int64,
         audioFallbackDurationPts: Int64 = 0, restartTargetVideoPts: Int64 = Int64.min,
         boundaryClaimsRandomAccess: Bool = false, planBoundaryAxis: PlanBoundaryAxis = .decode,
         keyframeReachTicks: [Int64] = [], closedCaptionStreamIndex: Int32 = -1,
         subtitleTapStreamIndices: Set<Int32> = [], subtitlePacketStreamIndices: Set<Int32> = [],
         desiredFirstVideoTfdtPts: Int64, desiredFirstAudioTfdtPts: Int64 = 0,
         segmentBoundaries: [Int64], planAnchorVideoPts: Int64 = 0, isLive: Bool = false,
         foldsSequentialTimeline: Bool = false, packedSideAudioStartPts: Int64? = nil,
         packedSideAudioFallbackDurationPts: Int64 = 0, bufferAheadSegments: Int = 10,
         prefetchDiskBudgetBytes: Int = 0, audioMoovPrimeFrame: [UInt8]? = nil,
         audioMoovPrimeKnownUnobtainable: Bool = false, audioDelaySeconds: Double = 0,
         servesSegmentsProgressively: Bool = true, foldsDolbyVisionFEL: Bool = true, epoch: UInt64 = 0) {
        self.epoch = epoch; self.foldsDolbyVisionFEL = foldsDolbyVisionFEL
        self.servesSegmentsProgressively = servesSegmentsProgressively; self.audioDelaySeconds = audioDelaySeconds
        self.audioMoovPrimeFrame = audioMoovPrimeFrame; self.audioMoovPrimeKnownUnobtainable = audioMoovPrimeKnownUnobtainable
        self.capturesAudioPrimeFrames = audio.map { MP4SegmentMuxer.audioNeedsParsedPacketForMoov($0.codecpar.pointee.codec_id) } ?? false
        self.writingIndexBox = OSAllocatedUnfairLock(initialState: baseIndex)
        self.bufferAheadSegments = bufferAheadSegments; self.prefetchDiskBudgetBytes = prefetchDiskBudgetBytes
        self.demuxer = demuxer; self.sideAudioDemuxer = sideAudioDemuxer
        if let startPts = packedSideAudioStartPts {
            self.packedSideAudioClock = PackedAudioSynthClock(startPts: startPts, fallbackDurationPts: packedSideAudioFallbackDurationPts)
        }
        self.videoStreamIndex = videoStreamIndex; self.closedCaptionStreamIndex = closedCaptionStreamIndex
        self.subtitleTapStreamIndices = subtitleTapStreamIndices; self.subtitlePacketStreamIndices = subtitlePacketStreamIndices
        self.videoConfig = video
        // Latch transfer gate once per session (skips explicit non-PQ; always scans PQ and UNSPECIFIED).
        self.shouldScanHDR10Plus = HDR10PlusMetadataScan.shouldScanTransfer(video.colorOverride?.trc ?? video.codecpar.pointee.color_trc)
        switch video.codecpar.pointee.codec_id {
        case AV_CODEC_ID_H264: a53CodecKind = .h264
        case AV_CODEC_ID_HEVC: a53CodecKind = .hevc
        default: a53CodecKind = nil
        }
        a53NALFraming = video.nalFramingOverride ?? A53SEIParser.nalFraming(
            codec: a53CodecKind ?? .h264, extradata: video.codecpar.pointee.extradata.map { UnsafePointer($0) },
            size: Int(video.codecpar.pointee.extradata_size))
        self.liveH264AnnexBJoin = Self.liveH264JoinRequiresParameterSets(
            isLive: isLive, codecIsH264: a53CodecKind == .h264, framingIsAnnexB: a53NALFraming == .annexB)
        if !isLive, a53CodecKind == .h264, case .lengthPrefixed = a53NALFraming {
            let extra = video.extradataOverride ?? video.codecpar.pointee.extradata.map {
                Array(UnsafeBufferPointer(start: $0, count: Int(video.codecpar.pointee.extradata_size)))
            }
            if let extra { vodH264Configuration = H264ConfigurationTracker(avcC: extra) }
        }
        self.convertP7Active = video.convertP7ToProfile81
        if a53CodecKind == .hevc, video.doviConfig != .strip, Self.hasDolbyVisionRecord(video.codecpar) {
            rpuGapFiller = DoviRpuGapFiller(framing: a53NALFraming)
        }
        self.audioConfig = audio; self.configuredAudioSourceStreamIndex = audio?.sourceStreamIndex
        self.cache = cache; self.baseIndex = baseIndex; self.sourceVideoTimeBase = video.timeBase
        self.videoCodecparForTap = video.codecpar
        let trackingGrid = isLive ? nil : video.frameGrid?.trackingCopy()
        self.frameGrid = trackingGrid
        self.pulldownRetimer = trackingGrid.flatMap { PulldownCadenceRetimer(grid: $0, latch: video.pulldownLatch) }
        self.targetSegmentDurationSeconds = targetSegmentDurationSeconds
        self.segmentBoundaries = segmentBoundaries; self.planAnchorVideoPts = planAnchorVideoPts
        self.vodCutter = VODSegmentCutter(sourceBoundaries: segmentBoundaries, planAnchorPts: planAnchorVideoPts,
                                          baseIndex: baseIndex, reachTicks: keyframeReachTicks)
        self.isLive = isLive; self.foldsSequentialTimeline = foldsSequentialTimeline
        audio?.bridge?.setFillsSourceGaps(!isLive)
        self.liveCurrentSegmentIndex = baseIndex; self.videoFallbackDurationPts = videoFallbackDurationPts
        self.audioFallbackDurationPts = audioFallbackDurationPts; self.restartTargetVideoPts = restartTargetVideoPts
        self.boundaryClaimsRandomAccess = boundaryClaimsRandomAccess; self.planBoundaryAxis = planBoundaryAxis
        self.effectiveGateTargetPts = restartTargetVideoPts; self.gateProvenEmptyFromPts = restartTargetVideoPts
        self.restartTargetAudioDts = Int64.min; self.audioWaitForVideo = true
        self.desiredFirstVideoTfdtPts = desiredFirstVideoTfdtPts; self.desiredFirstAudioTfdtPts = desiredFirstAudioTfdtPts

        var keep: Set<Int32> = [videoStreamIndex]
        if closedCaptionStreamIndex >= 0 { keep.insert(closedCaptionStreamIndex) }
        keep.formUnion(subtitleTapStreamIndices); keep.formUnion(subtitlePacketStreamIndices)
        if let side = sideAudioDemuxer {
            demuxer.discardAllStreamsExcept(keep)
            if let audio { side.discardAllStreamsExcept([audio.sourceStreamIndex]) }
        } else {
            if let audio { keep.insert(audio.sourceStreamIndex) }
            demuxer.discardAllStreamsExcept(keep)
        }
        if closedCaptionStreamIndex >= 0 {
            closedCaptionStreamTimeBase = demuxer.stream(at: closedCaptionStreamIndex)?.pointee.time_base ?? AVRational(num: 1, den: 1)
        }
        for idx in subtitleTapStreamIndices.union(subtitlePacketStreamIndices) {
            subtitleTapTimeBases[idx] = demuxer.stream(at: idx)?.pointee.time_base ?? AVRational(num: 1, den: 1000)
        }
        let audioDesc = audio.map { a -> String in
            let mode = a.bridge != nil ? "bridge" : "stream-copy"
            let origin = packedSideAudioClock != nil
                ? " (side demuxer, packed synth clock start=\(packedSideAudioStartPts ?? 0))"
                : (sideAudioDemuxer != nil ? " (side demuxer)" : "")
            return " audio=\(mode)\(origin) inTb=\(a.inputTimeBase.num)/\(a.inputTimeBase.den)"
        } ?? ""
        EngineLog.emitLazy("[HLSSegmentProducer] init OK (baseIndex=\(baseIndex), segments=\(max(0, segmentBoundaries.count - 1)), targetDur=\(String(format: "%.3f", targetSegmentDurationSeconds))s, srcVideoTb=\(video.timeBase.num)/\(video.timeBase.den))" + audioDesc, category: .session)
    }

    deinit {
        if currentMuxer != nil {
            if isLive { finalizeSessionMuxerAndAdopt() } else { discardSessionMuxer() }
        }
    }

    func start() {
        assert(!isLive || onLiveSegmentFinalized != nil,
               "a live producer started without its provider reports cuts segments no playlist lists (audit HLS-101)")
        stateLock.lock()
        guard !pumpStarted else { stateLock.unlock(); return }
        pumpStarted = true
        stateLock.unlock()

        let thread = Thread { [weak self] in self?.runPumpLoop() }
        thread.name = "AetherEngine.HLSSegmentProducer.pump"
        thread.stackSize = 1 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() {
        stateLock.lock(); shouldStop = true; stateLock.unlock()
        cache.wakeWaiters()
    }

    /// Wakes a paused backpressure waiter immediately when host play intent changes.
    func notifyPlayIntentChanged() { cache.wakeWaiters() }

    func checkShouldStop() -> Bool { stateLock.lock(); defer { stateLock.unlock() }; return shouldStop }

    func waitForFinish(timeout: TimeInterval) -> Bool {
        finishCondition.lock(); defer { finishCondition.unlock() }
        if didFinishFlag { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while !didFinishFlag { if !finishCondition.wait(until: deadline) { return false } }
        return true
    }

    func continueLiveReplayHistory(from predecessor: HLSSegmentProducer) {
        guard isLive, predecessor.isLive,
              sourceVideoTimeBase.num == predecessor.sourceVideoTimeBase.num,
              sourceVideoTimeBase.den == predecessor.sourceVideoTimeBase.den,
              videoStreamIndex == predecessor.videoStreamIndex,
              configuredAudioSourceStreamIndex == predecessor.configuredAudioSourceStreamIndex,
              audioConfig?.sourceTimeBase.num == predecessor.audioConfig?.sourceTimeBase.num,
              audioConfig?.sourceTimeBase.den == predecessor.audioConfig?.sourceTimeBase.den else { return }
        liveReplayGuard = (predecessor.interruptedReplayHistory ?? predecessor.liveReplayGuard).sourceContinuation()
        lastVideoSourceDts = predecessor.lastVideoSourceDts
        lastAudioSourceDts = predecessor.lastAudioSourceDts
        EngineLog.emitLazy("[HLSSegmentProducer] live source replay history continued: entries=\(liveReplayGuard.historyEntryCount)", category: .session)
    }

    var muxerLifetimeFragmentBytes: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return retiredMuxerBytes + (currentMuxer?.lifetimeFragmentBytesEmitted ?? 0)
    }

    var muxerFragmentCuts: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return retiredMuxerFragmentCuts + (currentMuxer?.fragmentCutCount ?? 0)
    }

    private func installMuxer(_ new: MP4SegmentMuxer?) {
        stateLock.lock()
        if let outgoing = currentMuxer {
            retiredMuxerBytes &+= outgoing.lifetimeFragmentBytesEmitted
            retiredMuxerFragmentCuts &+= outgoing.fragmentCutCount
        }
        currentMuxer = new
        stateLock.unlock()
    }

    // MARK: - Pure Policy & Math Helpers

    static func sequentialParkWouldSelfDeadlock(target: Int, highestAdvertised: Int) -> Bool { target >= 0 && target > highestAdvertised }
    static func sequentialParkTrickleDue(parkedSeconds: Int, cadenceSeconds: Double, consumerRendering: Bool) -> Bool {
        consumerRendering && Double(parkedSeconds) >= max(1, cadenceSeconds)
    }
    static func rebasedVideoShift(srcDts: Int64, lastSrcDts: Int64, oldShift: Int64, fallbackDurationPts: Int64) -> (newShift: Int64, continuationDts: Int64) {
        let cont = SourceTimestampBounds.sum(SourceTimestampBounds.difference(lastSrcDts, oldShift), max(fallbackDurationPts, 1))
        return (SourceTimestampBounds.difference(srcDts, cont), cont)
    }
    static func seamDerivedAudioShift(audioBoundarySrcDts: Int64, seamOutAudioTb: Int64) -> Int64 {
        SourceTimestampBounds.difference(audioBoundarySrcDts, seamOutAudioTb)
    }
    static func reanchoredAudioShift(lastOutputDts: Int64, boundarySrcDts: Int64, packetDts: Int64, candidateShift: Int64, timeBase: AVRational)
        -> (shift: Int64, overlapTicks: Int64, maxOverlapTicks: Int64, reanchored: Bool) {
        let overlap = SourceTimestampBounds.difference(lastOutputDts, SourceTimestampBounds.difference(boundarySrcDts, candidateShift))
        let maxOverlap = timeBase.num > 0 ? Int64(0.5 * Double(timeBase.den) / Double(timeBase.num)) : Int64.max
        guard overlap > maxOverlap else { return (candidateShift, overlap, maxOverlap, false) }
        return (SourceTimestampBounds.difference(SourceTimestampBounds.difference(packetDts, lastOutputDts), 1), overlap, maxOverlap, true)
    }

    static func noCutStallAction(stalledFor: TimeInterval, readRate: Double, videoPtsAdvanceSeconds: Double,
                                 consecutiveHolds: Int, servingOutageRunway: Bool = false, hasEverProduced: Bool = true) -> NoCutStallAction {
        guard hasEverProduced else { return stalledFor > liveSourceStarvationTimeoutSeconds ? .exitForRetune : .keepReading }
        let isWedge = readRate >= liveWedgeProgressRateThreshold
        guard stalledFor > (isWedge ? liveSegmentStallTimeoutSeconds : liveSourceStarvationTimeoutSeconds) else { return .keepReading }
        if isWedge, videoPtsAdvanceSeconds >= liveSlowDeliveryPtsAdvanceSeconds, consecutiveHolds < liveSlowDeliveryMaxHolds { return .holdForSlowDelivery }
        if !isWedge, servingOutageRunway, consecutiveHolds < liveSlowDeliveryMaxHolds { return .holdForSlowDelivery }
        return .exitForRetune
    }

    static func repairStrideTicks(packetDuration: Int64, observedStride: Int64, fallbackDuration: Int64, maxStrideTicks: Int64 = .max) -> Int64 {
        let cap = Swift.max(maxStrideTicks, 1)
        if packetDuration > 0 { return Swift.min(packetDuration, cap) }
        if observedStride > 0 { return Swift.min(observedStride, cap) }
        return fallbackDuration > 0 ? Swift.min(fallbackDuration, cap) : 1
    }

    static func synthesizedDts(anchor: Int64, stride: Int64) -> Int64? {
        let (dts, overflow) = anchor.addingReportingOverflow(stride)
        return (!overflow && SourceTimestampBounds.plausible(dts) == dts) ? dts : nil
    }

    static func updatedStrideTicks(current: Int64, previousDts: Int64, dts: Int64, maxStrideTicks: Int64, packetsSincePrevious: Int = 1) -> Int64 {
        guard previousDts != Int64.min, dts != Int64.min, maxStrideTicks > 0 else { return current }
        let delta = dts &- previousDts
        guard delta > 0, delta <= maxStrideTicks else { return current }
        return Swift.max(delta / Int64(Swift.max(packetsSincePrevious, 1)), 1)
    }

    static func liveCutTimestamp(pts: Int64, dts: Int64) -> Int64? { pts != Int64.min ? pts : (dts != Int64.min ? dts : nil) }
    static func liveShouldCut(ptsSeconds: Double, segmentStartSeconds: Double, targetSeconds: Double, isKeyframe: Bool, forceCut: Bool) -> Bool {
        isKeyframe && (forceCut || ptsSeconds - segmentStartSeconds >= targetSeconds)
    }
    static func relaxedLeadSegments(targetSegmentDurationSeconds: Double) -> Int {
        max(2, Int((pumpRelaxedLeadSeconds / max(1.0, targetSegmentDurationSeconds)).rounded(.up)))
    }
    static func pumpMayRelax(hasStartedRendering: Bool, targetIndex: Int, epochHighestStored: Int, relaxedLeadSegments: Int) -> Bool {
        hasStartedRendering && targetIndex >= 0 && epochHighestStored >= 0 && (epochHighestStored - targetIndex >= relaxedLeadSegments)
    }
    static func videoGateTargetSatisfied(pts: Int64, dts: Int64, targetPts: Int64, reachTicks: Int64 = 0) -> Bool {
        if targetPts == Int64.min { return true }
        let ts = pts != Int64.min ? pts : dts
        return ts != Int64.min && SourceTimestampBounds.sum(ts, max(0, reachTicks)) >= targetPts
    }
    static func boundaryOpenToleranceTicks(reorderFrames: Int32, frameDurationPts: Int64, floorTicks: Int64, planAxis: PlanBoundaryAxis = .decode) -> Int64 {
        let frame = Swift.max(0, frameDurationPts)
        return Swift.max(floorTicks, (planAxis == .decode ? Int64(Swift.max(0, reorderFrames)) &* frame : 0) &+ frame)
    }
    static func boundaryProvenNotRandomAccess(droppedPts: Int64, targetPts: Int64, sawKeyframeBeforeTarget: Bool, graceTicks: Int64) -> Bool {
        guard targetPts != Int64.min, droppedPts != Int64.min, !sawKeyframeBeforeTarget else { return false }
        return droppedPts == targetPts || droppedPts >= targetPts &+ graceTicks
    }
    static func shouldReanchorBeforeOpening(keyframePts: Int64, boundaryPts: Int64, toleranceTicks: Int64, attemptsUsed: Int, maxAttempts: Int) -> Bool {
        boundaryPts != Int64.min && keyframePts != Int64.min && attemptsUsed < maxAttempts && keyframePts > boundaryPts &+ toleranceTicks
    }
    static func pinnedFirstTfdtPts(actualFirstDts: Int64, desiredTfdtPts: Int64, planAnchorPts: Int64) -> Int64 {
        guard actualFirstDts != Int64.min else { return desiredTfdtPts }
        return max(0, min(actualFirstDts &- planAnchorPts, desiredTfdtPts))
    }
    static func presentedShiftPts(actualFirstPts: Int64, desiredTfdtPts: Int64) -> Int64 {
        (actualFirstPts != Int64.min && desiredTfdtPts != Int64.min) ? (actualFirstPts &- desiredTfdtPts) : 0
    }
    static func presentationLeadPts(actualFirstPts: Int64, actualFirstDts: Int64) -> Int64 {
        (actualFirstPts != Int64.min && actualFirstDts != Int64.min) ? Swift.max(0, actualFirstPts &- actualFirstDts) : 0
    }
    static func shouldAdoptTeardownSegment(exitReason: PumpExitReason, isLive: Bool) -> Bool {
        if isLive { return true }; if case .eof = exitReason { return true }; return false
    }
    static func sourceRestartShape(newDts: Int64, jumpTicks: Int64, firstSeenDts: Int64, tbSeconds: Double,
                                   isLive: Bool, sourceAnnouncesDiscontinuities: Bool = false) -> SourceRestartShape? {
        guard firstSeenDts != Int64.min, tbSeconds > 0 else { return nil }
        let windowTicks = Int64(Self.sourceReplayStartWindowSeconds / tbSeconds)
        if jumpTicks < 0 { return newDts <= SourceTimestampBounds.sum(firstSeenDts, windowTicks) ? .rewind : nil }
        guard isLive, !sourceAnnouncesDiscontinuities, newDts >= Self.mpegTSWrapTicks else { return nil }
        return newDts % Self.mpegTSWrapTicks <= windowTicks ? .axisReset : nil
    }
    static func foldingShiftBack(_ value: Int64, shift: Int64) -> Int64 { (value != Int64.min && shift != Int64.min) ? (value &+ shift) : value }
    static func segmentOffset(forAbsolutePts absolute: Int64, boundaries: [Int64]) -> Int {
        let count = boundaries.count; guard count > 0 else { return 0 }
        var lo = 0, hi = count
        while lo < hi { let mid = lo + (hi - lo) / 2; if boundaries[mid] <= absolute { lo = mid + 1 } else { hi = mid } }
        return min(max(lo - 1, 0), max(0, count - 2))
    }
    static func audioFollowDecision(candidatePackets: Int, candidateWasBoundBefore: Bool, seamSinceBoundAudio: Bool, boundSilentSeconds: Double) -> Bool {
        guard candidatePackets > 0 else { return false }
        if seamSinceBoundAudio, candidateWasBoundBefore || candidatePackets >= audioFollowSeamPackets { return true }
        return boundSilentSeconds >= audioFollowSilenceSeconds
    }
    static func adtsFrameMatchesASC(_ frame: UnsafeRawBufferPointer, asc: UnsafeRawBufferPointer) -> Bool {
        guard frame.count >= 7, asc.count >= 2, frame[0] == 0xFF, frame[1] & 0xF6 == 0xF0 else { return false }
        let profile = Int(frame[2] >> 6), samplingIndex = Int((frame[2] >> 2) & 0x0F)
        let channels = Int(((frame[2] & 0x01) << 2) | (frame[3] >> 6)), objectType = Int(asc[0] >> 3)
        guard objectType != 31 else { return false }
        let ascSamplingIndex = Int(((asc[0] & 0x07) << 1) | (asc[1] >> 7)), ascChannels = Int((asc[1] >> 3) & 0x0F)
        return objectType == profile + 1 && samplingIndex == ascSamplingIndex && samplingIndex != 15 && channels == ascChannels
    }
    static func liveH264JoinRequiresParameterSets(isLive: Bool, codecIsH264: Bool, framingIsAnnexB: Bool) -> Bool { isLive && codecIsH264 && framingIsAnnexB }
    static func parameterSetsDiverged(active: [UInt8]?, incoming: [UInt8]) -> Bool { active.map { $0 != incoming } ?? false }
    static func residentRunHoldsPump(head: Int, frontier: Int, lastIndex: Int, minimumDepth: Int = residentRunMinimumDepth) -> Bool {
        frontier >= head && (frontier >= lastIndex || frontier - head >= minimumDepth)
    }
    static func residentRunParkReleases(consumerTarget: Int, firstGap: Int?) -> Bool { firstGap.map { $0 > consumerTarget } ?? false }
    static func shouldBufferPregateAudio(isAudioPkt: Bool, audioWaitForVideo: Bool, isHeadOfStream: Bool, isLive: Bool,
                                         bufferedBytes: Int, packetSize: Int, capBytes: Int, bufferedCount: Int = 0,
                                         maxEntries: Int = HLSSegmentProducer.maxPregateAudioBufferEntries) -> Bool {
        guard isAudioPkt, audioWaitForVideo, isHeadOfStream || !isLive else { return false }
        return bufferedCount < maxEntries && bufferedBytes + max(packetSize, 0) <= capBytes
    }
    static func audioHoleVerdict(from: Double, to: Double, videoGaps: [(Double, Double)], videoReached: Double?, settled: Bool) -> AudioHoleVerdict {
        let length = to - from
        if videoGaps.contains(where: { min($0.1, to) - max($0.0, from) >= length * 0.5 }) { return .damage }
        guard let reached = videoReached else { return .undecided }
        return reached > (settled ? to + videoSettleSeconds : from + audioHoleThresholdSeconds) ? .intact : .undecided
    }
    static func audioHoleSpan(writtenEnd: Int64, nextDts: Int64, timeBase: AVRational) -> (start: Int64, end: Int64)? {
        guard timeBase.den > 0, timeBase.num > 0, nextDts > writtenEnd else { return nil }
        let seconds = Double(nextDts - writtenEnd) * av_q2d(timeBase)
        return (seconds >= audioHoleThresholdSeconds && seconds <= AudioTailPadding.maxFillSeconds) ? (writtenEnd, nextDts) : nil
    }
    static func resolveVideoSampleDuration(existingDuration: Int64, dts: Int64, nextDts: Int64?, fallback: Int64, capTicks: Int64) -> Int64 {
        if let next = nextDts, dts != Int64.min, next != Int64.min {
            let inferred = SourceTimestampBounds.difference(next, dts)
            if inferred > 0, inferred <= capTicks { return inferred }
        }
        return existingDuration > 0 && existingDuration <= capTicks ? existingDuration : fallback
    }
    static func declaresHold(existingDuration: Int64, dts: Int64, nextDts: Int64?, timeBase: AVRational) -> Bool {
        guard existingDuration > 0, let next = nextDts, dts != Int64.min, next != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return false }
        return Double(SourceTimestampBounds.difference(next, dts) &- existingDuration) * av_q2d(timeBase) <= MP4SegmentMuxer.videoGapSeconds
    }
    static func cmTime(ticks: Int64, timeBase: AVRational) -> CMTime? {
        guard ticks != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return nil }
        return CMTime(value: CMTimeValue(ticks &* Int64(timeBase.num)), timescale: CMTimeScale(timeBase.den))
    }

    // MARK: - Segment & Muxer Management

    var sourceVideoTbSeconds: Double {
        (sourceVideoTimeBase.num > 0 && sourceVideoTimeBase.den > 0)
            ? Double(sourceVideoTimeBase.num) / Double(sourceVideoTimeBase.den) : 0
    }

    var audioSourceTbSeconds: Double {
        guard let tb = audioConfig?.sourceTimeBase, tb.num > 0, tb.den > 0 else { return 0 }
        return Double(tb.num) / Double(tb.den)
    }

    private var videoSampleDurationCapTicks: Int64 {
        sourceVideoTbSeconds > 0 ? Int64(Self.discontinuityThresholdSeconds / sourceVideoTbSeconds) : Int64.max
    }

    private var pumpRelaxedLeadSegments: Int { Self.relaxedLeadSegments(targetSegmentDurationSeconds: targetSegmentDurationSeconds) }
    private var servesProgressively: Bool { !isLive && servesSegmentsProgressively }
    private var hasPregateAudioToReplay: Bool { pregateAudioReplayIndex < pregateAudioBuffer.count }

    private func freeUnreplayedPregateAudio() {
        for entry in pregateAudioBuffer[pregateAudioReplayIndex...] { var pkt: UnsafeMutablePointer<AVPacket>? = entry.0; trackedPacketFree(&pkt) }
        pregateAudioBuffer.removeAll(); pregateAudioReplayIndex = 0; pregateAudioBufferBytes = 0
    }

    private func emitSequentialReport(index: Int, duration: Double) {
        let base = seqNextReportIndex ?? min(index, baseIndex)
        seqNextReportIndex = base; seqReadyReports[index] = duration
        var next = base
        while let d = seqReadyReports.removeValue(forKey: next) {
            onSequentialSegmentFinalized?(next, d)
            if d > 0 { seqHighestAdvertisedIndex = next }
            next += 1
        }
        seqNextReportIndex = next
    }

    private func liveVideoSegmentIndex(pts: Int64, dts: Int64, isKeyframe: Bool) -> Int {
        guard let stamp = Self.liveCutTimestamp(pts: pts, dts: dts) else {
            return liveFirstSegmentOpened ? liveCurrentSegmentIndex : baseIndex
        }
        let ptsSeconds = Double(stamp) * sourceVideoTbSeconds
        if !liveFirstSegmentOpened {
            liveFirstSegmentOpened = true; liveCurrentSegmentIndex = baseIndex; liveSegmentStartPtsSeconds = ptsSeconds
            liveSegmentStartByIndex[liveCurrentSegmentIndex] = ptsSeconds
            liveSegmentDiscontinuousByIndex[liveCurrentSegmentIndex] = firstSegmentDiscontinuous
            pendingForceCutFlag = false
            return liveCurrentSegmentIndex
        }
        if Self.liveShouldCut(ptsSeconds: ptsSeconds, segmentStartSeconds: liveSegmentStartPtsSeconds,
                              targetSeconds: targetSegmentDurationSeconds, isKeyframe: isKeyframe, forceCut: pendingForceCutFlag) {
            liveCurrentSegmentIndex += 1; liveSegmentStartPtsSeconds = ptsSeconds
            liveSegmentStartByIndex[liveCurrentSegmentIndex] = ptsSeconds; pendingForceCutFlag = false
            liveSegmentDiscontinuousByIndex[liveCurrentSegmentIndex] = pendingDiscontinuityFlag; pendingDiscontinuityFlag = false
        }
        onLiveReadHead?(ptsSeconds)
        return liveCurrentSegmentIndex
    }

    private func stampLiveSegmentFinalize() { let now = Date(); lastLiveSegmentFinalizeAt = now; noCutWatchdog?.noteFinalize(at: now) }
    private func segmentIndex(forSourcePts pts: Int64) -> Int {
        baseIndex + Self.segmentOffset(forAbsolutePts: pts &+ planAnchorVideoPts, boundaries: segmentBoundaries)
    }

    private func ensureMuxer(forSegmentIndex targetIdx: Int) -> MP4SegmentMuxer? {
        let effectiveIdx = max(targetIdx, currentMuxerSegmentIndex)
        if let m = currentMuxer, m.currentSegmentIndex == effectiveIdx { return m }
        if currentMuxer == nil {
            let joinConfig = pendingJoinVideoConfig; pendingJoinVideoConfig = nil
            return allocateMuxer(initialSegmentIndex: effectiveIdx, reconstructedVideoConfig: joinConfig)
        }
        if pendingVideoProgramSwitch, effectiveIdx > currentMuxerSegmentIndex { return rotateMuxerForProgramSwitch(to: effectiveIdx) }
        if pendingAudioLayoutReinit, effectiveIdx > currentMuxerSegmentIndex { return rotateMuxerForAudioLayoutChange(to: effectiveIdx) }
        return advanceMuxer(to: effectiveIdx)
    }

    private func rotateMuxerForAudioLayoutChange(to newIdx: Int) -> MP4SegmentMuxer? {
        if checkShouldStop() { return nil }
        let finishedIdx = currentMuxerSegmentIndex
        finalizeSessionMuxerAndAdopt()
        let video = currentMuxerVideoSource
        EngineLog.emitLazy("[HLSSegmentProducer] muxer rotation (audio layout change): seg-\(finishedIdx) finalized on old init, fresh versioned init for seg-\(newIdx)", category: .session)
        return allocateMuxer(initialSegmentIndex: newIdx, reconstructedVideoConfig: video.reconstructed,
                             versionedInit: true, isAdCreative: video.isAdCreative, reason: "audio layout change")
    }

    private func noteMuxedAudioLayout(_ frame: [UInt8], corrupt: Bool) {
        guard isLive, !corrupt, let layout = AC3FrameLayout(packet: frame) else { return }
        guard let current = muxerAudioLayout else { muxerAudioLayout = layout; return }
        guard !pendingAudioLayoutReinit, audioLayoutGate.confirmsChange(layout, from: current) else { return }
        audioLayoutReinitCount += 1
        EngineLog.emitLazy("[HLSSegmentProducer] audio layout change #\(audioLayoutReinitCount) on the same stream (\(current.channelLayoutLabel) -> \(layout.channelLayoutLabel)); forcing a discontinuity cut + versioned init so dac3/dec3 matches the frames", category: .session)
        pendingAudioLayoutReinit = true; pendingDiscontinuityFlag = true; pendingForceCutFlag = true
    }

    private func rotateMuxerForProgramSwitch(to newIdx: Int) -> MP4SegmentMuxer? {
        if checkShouldStop() { return nil }
        let finishedIdx = currentMuxerSegmentIndex
        finalizeSessionMuxerAndAdopt()
        pendingVideoProgramSwitch = false
        let isAdCreative = pendingReinitIsAdCreative; pendingReinitIsAdCreative = false
        guard let adConfig = pendingAdVideoConfig else {
            EngineLog.emitLazy("[HLSSegmentProducer] program switch: no parsed ad video config; cannot re-init muxer", category: .session)
            return nil
        }
        pendingAdVideoConfig = nil
        fieldJoiner?.rearm(videoStreamIndex: videoStreamIndex, extradata: adConfig.extradata)
        let label = isAdCreative ? "SSAI program switch" : "same-PID parameter-set change"
        EngineLog.emitLazy("[HLSSegmentProducer] muxer rotation (\(label)): seg-\(finishedIdx) finalized on old init, fresh versioned init for seg-\(newIdx) (\(adConfig.width)x\(adConfig.height))", category: .session)
        return allocateMuxer(initialSegmentIndex: newIdx, reconstructedVideoConfig: adConfig,
                             versionedInit: true, isAdCreative: isAdCreative, reason: label)
    }

    private func allocateMuxer(initialSegmentIndex: Int,
                               reconstructedVideoConfig: (width: Int32, height: Int32, extradata: [UInt8])? = nil,
                               versionedInit: Bool = false, isAdCreative: Bool = false, reason: String = "") -> MP4SegmentMuxer? {
        if initialSegmentIndex != baseIndex, !isLive {
            if !awaitBackpressureRelease(target: initialSegmentIndex - bufferAheadSegments, head: initialSegmentIndex, context: "alloc") { return nil }
        }
        if checkShouldStop() { return nil }

        var adPar: UnsafeMutablePointer<AVCodecParameters>?
        defer { if adPar != nil { avcodec_parameters_free(&adPar) } }
        let videoCodecpar: UnsafePointer<AVCodecParameters>
        if let rec = reconstructedVideoConfig {
            guard let par = avcodec_parameters_alloc() else { return nil }
            par.pointee.codec_type = AVMEDIA_TYPE_VIDEO; par.pointee.codec_id = AV_CODEC_ID_H264
            par.pointee.width = rec.width; par.pointee.height = rec.height
            let ed = rec.extradata, pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
            if let raw = av_malloc(ed.count + pad) {
                let bytes = raw.assumingMemoryBound(to: UInt8.self)
                ed.withUnsafeBytes { _ = memcpy(bytes, $0.baseAddress, ed.count) }
                memset(bytes + ed.count, 0, pad)
                par.pointee.extradata = bytes; par.pointee.extradata_size = Int32(ed.count)
            }
            adPar = par; videoCodecpar = UnsafePointer(par)
        } else {
            videoCodecpar = videoConfig.codecpar
        }

        let muxerVideo = MP4SegmentMuxer.VideoConfig(
            codecpar: videoCodecpar, timeBase: frameGrid?.outputTimeBase ?? videoConfig.timeBase,
            codecTagOverride: videoConfig.codecTagOverride,
            doviConfig: isAdCreative ? .keep : videoConfig.doviConfig,
            colorOverride: isAdCreative ? nil : videoConfig.colorOverride,
            extradataOverride: isAdCreative ? nil : videoConfig.extradataOverride,
            convertsAnnexBSamples: isAdCreative ? false : videoConfig.convertsAnnexBSamples,
            nalFramingLatch: isAdCreative ? nil : videoConfig.nalFramingLatch,
            stereo: isAdCreative ? nil : videoConfig.stereo)
        let muxerAudio: MP4SegmentMuxer.AudioConfig? = audioConfig.map { a in
            MP4SegmentMuxer.AudioConfig(codecpar: a.codecpar, timeBase: a.inputTimeBase,
                                        soundSampleEntryOverride: a.bridge?.soundSampleEntryOverride,
                                        language: a.language, statesAACPriming: a.bridge == nil && a.statesAACPriming)
        }
        let stagingGrowthReport: (@Sendable () -> Void)?
        if servesProgressively { stagingGrowthReport = { [cache] in cache.noteStagingGrew() } } else { stagingGrowthReport = nil }

        do {
            let muxer = try MP4SegmentMuxer(
                initialSegmentIndex: initialSegmentIndex, sessionDir: cache.sessionDir,
                video: muxerVideo, audio: muxerAudio,
                // In memory the limit has to see the bytes soon, whoever reads them.
                maxBufferedFragmentSeconds: servesProgressively || cache.memory != nil ? Self.progressiveFragmentSeconds : max(8.0, 2 * targetSegmentDurationSeconds),
                audioMoovPrimeFrame: audioMoovPrimeFrame, audioDelaySeconds: audioDelaySeconds,
                onStorageExhausted: { [cache] in cache.noteStorageExhausted() },
                admitStagingBytes: { [weak self, cache] path, bytes in
                    cache.stagingWriteAdmission(path: path, bytes: bytes, waitForConsumer: true,
                                                shouldStop: { [weak self] in self?.checkShouldStop() ?? true })
                },
                discardStaging: { [cache] path in cache.discardStagingReservation(path: path) },
                onStagingBytesWritten: stagingGrowthReport,
                onFileBytesWritten: { [cache] in cache.noteFileBytes($0) }, memory: cache.memory,
                onInitCaptured: { [weak self] initBytes in
                    guard let self else { return }
                    if versionedInit {
                        self.cache.addInitVersion(initBytes, fromSegment: initialSegmentIndex)
                        EngineLog.emitLazy("[HLSSegmentProducer] versioned init captured for seg-\(initialSegmentIndex) (\(initBytes.count) B, \(reason))", category: .session)
                    } else if !self.initCaptured {
                        self.initCaptured = true
                        self.cache.setInit(initBytes)
                        EngineLog.emitLazy("[HLSSegmentProducer] init.mp4 captured (\(initBytes.count) B)", category: .session)
                    }
                })
            installMuxer(muxer)
            currentMuxerSegmentIndex = initialSegmentIndex; noteWriting(initialSegmentIndex)
            noteSegmentInProgress(initialSegmentIndex, muxer: muxer)
            currentMuxerVideoSource = (reconstructedVideoConfig, isAdCreative)
            muxerAudioLayout = audioMoovPrimeFrame.flatMap { AC3FrameLayout(packet: $0) }
            audioLayoutGate.reset()
            pendingAudioLayoutReinit = false
            return muxer
        } catch {
            EngineLog.emitLazy("[HLSSegmentProducer] muxer alloc for seg-\(initialSegmentIndex) failed: \(error)", category: .session)
            return nil
        }
    }

    private func advanceMuxer(to newIdx: Int) -> MP4SegmentMuxer? {
        guard let muxer = currentMuxer, !checkShouldStop() else { return nil }
        if !isLive, let pending = pendingVideoPkt, pendingVideoSegIndex <= currentMuxerSegmentIndex {
            let meta = pendingVideoMetadata
            pendingVideoPkt = nil; pendingVideoMetadata = nil
            if (pending.pointee.flags & AV_PKT_FLAG_KEY) != 0, firstSyncItemPtsBySegment[currentMuxerSegmentIndex] == nil {
                firstSyncItemPtsBySegment[currentMuxerSegmentIndex] = planBoundaryAxis.timestamp(dts: pending.pointee.dts, pts: pending.pointee.pts)
            }
            finalizeAndWriteVideo(pending, nextDts: nil, muxer: muxer, sourceMetadata: meta)
            pendingVideoPlacement = nil
            bumpPacketsWritten()
        }
        switch muxer.cutFragmentForNextSegment(newIdx) {
        case .completed(let path, let bytesWritten):
            EngineLog.emitLazy("[HLSSegmentProducer] seg-\(currentMuxerSegmentIndex).m4s captured (\(bytesWritten) B)", category: .session, level: .verbose)
            cache.adopt(index: currentMuxerSegmentIndex, stagingPath: path, byteCount: bytesWritten,
                        videoReach: takeVideoReach(forSegmentIndex: currentMuxerSegmentIndex),
                        lineage: takeLineage(audioLeadIn: muxer.lastCutAudioLeadInSeconds))
            pumpEpochHighestStored = max(pumpEpochHighestStored, currentMuxerSegmentIndex)
            epochHighestCapturedBox.withLock { $0 = pumpEpochHighestStored }
            if isLive {
                let tb = muxer.muxerAudioTimeBase
                let tick = tb.den > 0 ? Double(tb.num) / Double(tb.den) : 0
                liveSegmentSoundByIndex.updateValue(
                    muxer.takeSegmentSoundSpan().map { (Double($0.first) * tick, Double($0.last) * tick) },
                    forKey: currentMuxerSegmentIndex)
                reportLiveSegmentFinalized(index: currentMuxerSegmentIndex, nextIndex: newIdx)
            } else if onSequentialSegmentFinalized != nil {
                reportSequentialSegmentFinalized(index: currentMuxerSegmentIndex, isFinal: false)
            }
            if muxer.isWedged {
                EngineLog.emitLazy("[HLSSegmentProducer] muxer wedged after seg-\(currentMuxerSegmentIndex) cut (next staging fd open failed), ending pump", category: .session)
                return nil
            }
        case .deferredAwaitingAudioSampleEntry:
            cutDeferredAwaitingAudioSampleEntry = true
            if let bridge = audioConfig?.bridge {
                EngineLog.emitLazy("[HLSSegmentProducer] AE#396 seg-\(currentMuxerSegmentIndex).m4s cut deferred: the audio sample entry is built from a BRIDGED packet and the bridge has muxed none. Bridge: \(bridge.feedStats.summary)", category: .session)
            } else {
                EngineLog.emitLazy("[HLSSegmentProducer] AE#222 seg-\(currentMuxerSegmentIndex).m4s cut deferred: audio sample entry needs a parsed packet and none has been muxed; scanning forward for a prime frame", category: .session)
            }
            return nil
        case .failed:
            abandonSegmentInProgress(currentMuxerSegmentIndex)
            EngineLog.emitLazy("[HLSSegmentProducer] seg-\(currentMuxerSegmentIndex).m4s cut FAILED; muxer is wedged, ending pump", category: .session)
            return nil
        }

        if !isLive, newIdx > currentMuxerSegmentIndex + 1 {
            let folded = (currentMuxerSegmentIndex + 1)..<newIdx
            cache.noteFolded(folded)
            if folded.count > SegmentCache.maxFoldRunLength {
                EngineLog.emitLazy("[HLSSegmentProducer] #369 cut leap of \(folded.count) plan indices (discontinuity-scale; a timeline jump escaped the rebase)", category: .session)
            }
            EngineLog.emitLazy("[HLSSegmentProducer] #358 plan indices \(folded.lowerBound)...\(folded.upperBound - 1) folded into seg-\(newIdx) (no IRAP reached their boundary)", category: .session)
        }
        currentMuxerSegmentIndex = newIdx; noteWriting(newIdx)
        noteSegmentInProgress(newIdx, muxer: muxer)
        if isLive {
            if !awaitLiveWindowHeadroom(head: newIdx) { return nil }
        } else {
            if onSequentialSegmentFinalized == nil, !awaitResidentRunHandover(head: newIdx) { return nil }
            let backpressureTarget = newIdx - bufferAheadSegments
            let parkSkipped = onSequentialSegmentFinalized != nil
                && Self.sequentialParkWouldSelfDeadlock(target: backpressureTarget, highestAdvertised: seqHighestAdvertisedIndex)
            if parkSkipped {
                if !loggedSequentialParkSkip {
                    loggedSequentialParkSkip = true
                    EngineLog.emitLazy("[HLSSegmentProducer] #369 backpressure park skipped: target=\(backpressureTarget) is beyond the advertisable frontier=\(seqHighestAdvertisedIndex); the frontier only advances while this pump runs", category: .session)
                }
            } else if !awaitBackpressureRelease(target: backpressureTarget, head: newIdx, context: "advance",
                                                trickleSequential: onSequentialSegmentFinalized != nil) {
                return nil
            }
            if !awaitPrefetchDiskBudgetRelease(head: newIdx, context: "advance", detectWedge: parkSkipped) { return nil }
        }
        return checkShouldStop() ? nil : muxer
    }

    // MARK: - Condition-Based Park Loops (Zero Polling Sleeps)

    private func awaitBackpressureRelease(target: Int, head: Int, context: String, trickleSequential: Bool = false) -> Bool {
        if pumpQoSCurrent == QOS_CLASS_UTILITY { pumpRelaxationRate.reset() }
        if isBackpressureWedgeBroken() { return false }
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }

        var parked = 0
        var nextLogAt = Self.backpressureWedgeLogThresholdSeconds
        var parkClock = ParkClock(nowNanos: DispatchTime.now().uptimeNanoseconds)
        var wedgeDetector = BackpressureWedgeDetector(
            breakThresholdSeconds: Self.backpressureWedgeBreakThresholdSeconds,
            fastBreakThresholdSeconds: Self.backpressureWedgeFastBreakThresholdSeconds,
            initialTarget: cache.targetIndex, initialRenderedPosition: playbackPositionProvider?())
        var observedSuspended = false

        while !checkShouldStop() {
            let gen = cache.changeGenerationMark()
            let wantsNow = wantsToPlayProvider?() ?? true
            let startedNow = hasStartedRenderingProvider?() ?? true
            let suspended = !wantsNow || !startedNow
            let timeout: TimeInterval = !suspended || !observedSuspended
                ? 1.0 : min(Double(max(1, nextLogAt - parked)), 5.0)
            if cache.awaitFetchHighWater(reaching: target, timeout: timeout,
                                         after: (suspended && observedSuspended) ? gen : nil,
                                         shouldWake: { self.checkShouldStop() }) {
                retunePumpQoS()
                if parked >= Self.backpressureWedgeLogThresholdSeconds {
                    EngineLog.emitLazy("[HLSSegmentProducer] #65 backpressure released (\(context)) head=\(head) target=\(target) after=\(parked)s cacheTarget=\(cache.targetIndex) highStored=\(cache.highestStoredIndex) cached=\(cache.count)", category: .session)
                }
                return true
            }
            guard let parkedSeconds = parkClock.advance(nowNanos: DispatchTime.now().uptimeNanoseconds) else { continue }
            parked = parkedSeconds
            let cacheTarget = cache.targetIndex
            let wantsToPlay = wantsToPlayProvider?() ?? true
            let hasStarted = hasStartedRenderingProvider?() ?? true
            observedSuspended = !wantsToPlay || !hasStarted
            let tripped = !isLive && wedgeDetector.observe(
                currentTarget: cacheTarget, wantsToPlay: wantsToPlay,
                renderedPosition: playbackPositionProvider?(), hasStartedRendering: hasStarted)
            if !isLive, parked >= nextLogAt {
                nextLogAt += 10
                let suspendReason = !wantsToPlay ? "(consumer paused; wedge detection suspended)"
                    : !hasStarted ? "(pre-first-frame; wedge detection suspended)"
                    : wedgeDetector.secondsSinceTargetMoved == 0 ? "(consumer still fetching)"
                    : wedgeDetector.lastPollRendered ? "(consumer quiet, still playing)"
                    : "(no playback progress)"
                EngineLog.emitLazy("[HLSSegmentProducer] #65 backpressure PARK (\(context)) head=\(head) target=\(target) cacheTarget=\(cacheTarget) highStored=\(cache.highestStoredIndex) cached=\(cache.count) parked=\(parked)s stuck=\(wedgeDetector.secondsSinceTargetMoved)s idle=\(wedgeDetector.secondsWithoutProgress)s \(suspendReason)", category: .session)
            }
            if tripped {
                markBackpressureWedgeBroken()
                EngineLog.emitLazy("[HLSSegmentProducer] #65 backpressure WEDGE BROKEN (\(context)) head=\(head) target=\(target) cacheTarget=\(cacheTarget) parked=\(parked)s consumerTargetStored=\(cache.peekURL(index: cacheTarget) != nil ? "y" : "n") highStored=\(cache.highestStoredIndex) cached=\(cache.count)\(wedgeDetector.lastTripFast ? " (fast path: fetch target + rendered clock both frozen)" : ""); exiting pump for host re-anchor on AVPlayer position", category: .session)
                return false
            }
            if trickleSequential, let cadence = lastSequentialSegmentDuration,
               Self.sequentialParkTrickleDue(parkedSeconds: parked, cadenceSeconds: cadence,
                                             consumerRendering: wantsToPlay && hasStarted && wedgeDetector.lastPollRendered) {
                if !loggedSequentialParkTrickle {
                    loggedSequentialParkTrickle = true
                    EngineLog.emitLazy("[HLSSegmentProducer] AE#958 sequential park trickling (\(context)) head=\(head) target=\(target) cacheTarget=\(cacheTarget): consumer is playing behind the release target, releasing one segment per \(String(format: "%.2f", cadence))s so the EVENT playlist keeps growing", category: .session)
                }
                retunePumpQoS()
                return true
            }
        }
        return false
    }

    private func liveResidentCap() -> Int { max(Self.liveResidentSegmentCap, liveResidentCapProvider?() ?? 0) }

    private func awaitLiveWindowHeadroom(head: Int) -> Bool {
        if cache.reconcileExpiredNativeLiveDVRRetention(headroomCap: liveResidentCap()) { return true }
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }
        noCutWatchdog?.setReading(false, at: Date())
        defer { noCutWatchdog?.setReading(true, at: Date()) }
        setLiveHeadroomParked(true)
        defer { setLiveHeadroomParked(false) }

        var parked = 0
        var nextLogAt = 0
        var parkClock = ParkClock(nowNanos: DispatchTime.now().uptimeNanoseconds)
        while !checkShouldStop() {
            let gen = cache.changeGenerationMark()
            let cap = liveResidentCap()
            if cache.reconcileExpiredNativeLiveDVRRetention(headroomCap: cap) {
                EngineLog.emitLazy("[HLSSegmentProducer] live headroom released head=\(head) after=\(parked)s resident=\(cache.count)", category: .session)
                return true
            }
            if parked >= nextLogAt {
                nextLogAt = parked + 10
                EngineLog.emitLazy("[HLSSegmentProducer] live headroom PARK head=\(head) resident=\(cache.count) cap=\(cap) parked=\(parked)s (playlist polls stopped?). AE#443: this pump is not reading while it is parked, so the origin is not being drained either; a single-connection live source dies behind a long park", category: .session)
            }
            cache.awaitChange(timeout: 1.0, after: gen, shouldWake: { self.checkShouldStop() })
            if let elapsed = parkClock.advance(nowNanos: DispatchTime.now().uptimeNanoseconds) { parked = elapsed }
        }
        return false
    }

    private func awaitPrefetchDiskBudgetRelease(head: Int, context: String, detectWedge: Bool = false) -> Bool {
        guard prefetchDiskBudgetBytes > 0 else { return true }
        if pumpQoSCurrent == QOS_CLASS_UTILITY { pumpRelaxationRate.reset() }
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }

        var parked = 0
        var nextLogAt = Self.prefetchDiskParkLogThresholdSeconds
        var parkClock = ParkClock(nowNanos: DispatchTime.now().uptimeNanoseconds)
        var wedgeDetector = detectWedge && !isLive
            ? BackpressureWedgeDetector(breakThresholdSeconds: Self.backpressureWedgeBreakThresholdSeconds,
                                        fastBreakThresholdSeconds: Self.backpressureWedgeFastBreakThresholdSeconds,
                                        initialTarget: cache.targetIndex, initialRenderedPosition: playbackPositionProvider?())
            : nil
        while !checkShouldStop() {
            let timeout: TimeInterval = wedgeDetector != nil ? 1.0 : min(Double(max(1, nextLogAt - parked)), 30.0)
            if cache.awaitPrefetchDiskHeadroom(head: head, budgetBytes: prefetchDiskBudgetBytes,
                                               timeout: timeout, shouldWake: { self.checkShouldStop() }) {
                if parked >= Self.prefetchDiskParkLogThresholdSeconds {
                    EngineLog.emitLazy("[HLSSegmentProducer] #207 prefetch disk park released (\(context)) head=\(head) after=\(parked)s cacheTarget=\(cache.targetIndex) forward=\(cache.forwardBytes / (1 << 20)) MiB", category: .session)
                }
                return true
            }
            guard let parkedSeconds = parkClock.advance(nowNanos: DispatchTime.now().uptimeNanoseconds) else { continue }
            parked = parkedSeconds
            if parked >= nextLogAt {
                nextLogAt += 30
                EngineLog.emitLazy("[HLSSegmentProducer] #207 prefetch disk PARK (\(context)) head=\(head) cacheTarget=\(cache.targetIndex) forward=\(cache.forwardBytes / (1 << 20)) MiB budget=\(prefetchDiskBudgetBytes / (1 << 20)) MiB parked=\(parked)s (opt-in prefetch full; resumes as playback advances)", category: .session)
            }
            if wedgeDetector != nil,
               wedgeDetector!.observe(currentTarget: cache.targetIndex, wantsToPlay: wantsToPlayProvider?() ?? true,
                                      renderedPosition: playbackPositionProvider?(), hasStartedRendering: hasStartedRenderingProvider?() ?? true) {
                markBackpressureWedgeBroken()
                EngineLog.emitLazy("[HLSSegmentProducer] #369 disk park WEDGE BROKEN (\(context)) head=\(head) cacheTarget=\(cache.targetIndex) parked=\(parked)s\(wedgeDetector!.lastTripFast ? " (fast path: fetch target + rendered clock both frozen)" : ""); the advance park was skipped, so this park was the last hold. Exiting pump for host re-anchor on AVPlayer position", category: .session)
                return false
            }
        }
        return false
    }

    /// Media the consumer has yet to play: what it holds, and the segments cut for it since its last fetch.
    /// A consumer that has reported nothing counts as holding nothing. Right after a seek back, its last report may
    /// be a second old and still count what it held before.
    private func mediaAheadOfPlayhead(head: Int) -> Double {
        guard head > baseIndex, head - baseIndex < segmentBoundaries.count else { return 0 }
        let next = max(baseIndex, min(head, cache.targetIndex + 1))
        let waiting = segmentBoundaries[head - baseIndex] - segmentBoundaries[next - baseIndex]
        return Double(waiting) * sourceVideoTbSeconds + max(0, consumerBufferedSecondsProvider?() ?? 0)
    }

    /// Parks before the next packet while the host caps reading ahead, since one segment of a large film can be
    /// 30 MB. The cap is a floor as well: with less media than that ahead, the pump reads on. An event playlist only
    /// grows while it reads, so it takes no cap. Nor does a segment the consumer has asked for, however much it
    /// holds: the request would end empty after `forwardBackpressureWaitSeconds`, and its retry restart the pump.
    private func awaitReadAheadLimitRelease(head: Int) -> Bool {
        guard onSequentialSegmentFinalized == nil else { return true }
        var isParked = false
        defer { if isParked { demuxer.leaveLink(false) } }
        while !checkShouldStop() {
            let gen = cache.changeGenerationMark()
            guard let limit = readAheadLimitProvider?(), cache.targetIndex < head,
                  mediaAheadOfPlayhead(head: head) > limit else {
                if isParked { EngineLog.emitLazy("[HLSSegmentProducer] read-ahead limit released at seg-\(head)", category: .session) }
                return true
            }
            if !isParked {
                isParked = true
                // The gate stays shut: the link is for others, not for this session's own side readers.
                demuxer.leaveLink(true)
                if pumpQoSCurrent == QOS_CLASS_UTILITY { pumpRelaxationRate.reset() }
                EngineLog.emitLazy("[HLSSegmentProducer] read-ahead limit \(limit)s: parking at seg-\(head)", category: .session)
            }
            cache.awaitChange(timeout: 0.5, after: gen, parksPump: true, isFull: true, shouldWake: { self.checkShouldStop() })
        }
        return false
    }

    /// Parks before the next packet while a session that keeps its segments in memory holds enough. Here and not
    /// where the muxer writes: FFmpeg would be held inside a write. It can overshoot by a packet and the half second
    /// the muxer keeps. This park comes before the one for segments, so it has to notice a stuck consumer itself.
    private func awaitMemoryRelease(head: Int) -> Bool {
        guard cache.memory != nil, onSequentialSegmentFinalized == nil, cache.memoryIsFull(head: head) else { return true }
        if pumpQoSCurrent == QOS_CLASS_UTILITY { pumpRelaxationRate.reset() }
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }
        var clock = ParkClock(nowNanos: DispatchTime.now().uptimeNanoseconds)
        var wedgeDetector = BackpressureWedgeDetector(
            breakThresholdSeconds: Self.backpressureWedgeBreakThresholdSeconds,
            fastBreakThresholdSeconds: Self.backpressureWedgeFastBreakThresholdSeconds,
            initialTarget: cache.targetIndex, initialRenderedPosition: playbackPositionProvider?())
        while !checkShouldStop() {
            let gen = cache.changeGenerationMark()
            guard cache.memoryIsFull(head: head) else { return true }
            cache.awaitChange(timeout: 0.5, after: gen, parksPump: true, isFull: true, shouldWake: { self.checkShouldStop() })
            guard let parked = clock.advance(nowNanos: DispatchTime.now().uptimeNanoseconds) else { continue }
            if parked == 10 {
                EngineLog.emitLazy("[HLSSegmentProducer] memory PARK head=\(head) cacheTarget=\(cache.targetIndex) held=\((cache.memory?.heldBytes ?? 0) >> 20) MiB", category: .session, level: .verbose)
            }
            if wedgeDetector.observe(currentTarget: cache.targetIndex, wantsToPlay: wantsToPlayProvider?() ?? true,
                                     renderedPosition: playbackPositionProvider?(), hasStartedRendering: hasStartedRenderingProvider?() ?? true) {
                markBackpressureWedgeBroken()
                EngineLog.emitLazy("[HLSSegmentProducer] memory park WEDGE BROKEN head=\(head) cacheTarget=\(cache.targetIndex) parked=\(parked)s; exiting pump for host re-anchor on AVPlayer position", category: .session)
                return false
            }
        }
        return false
    }

    private func awaitResidentRunHandover(head: Int) -> Bool {
        var gen = cache.changeGenerationMark()
        guard let axis = writtenAxis, let run = cache.keepableResidentRun(from: head, axis: axis) else { return true }
        let lastIndex = baseIndex + max(0, segmentBoundaries.count - 2)
        guard Self.residentRunHoldsPump(head: head, frontier: run.frontier, lastIndex: lastIndex) else { return true }
        let dropped = run.breaker.map { cache.dropForRecut(index: $0) } ?? false
        let parkedSince = DispatchTime.now().uptimeNanoseconds
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }
        if pumpQoSCurrent == QOS_CLASS_UTILITY { pumpRelaxationRate.reset() }
        EngineLog.emitLazy(
            "[HLSSegmentProducer] AE#1109 seg-\(head)...seg-\(run.frontier) are resident, written on this producer's axis by an earlier one; parking instead of cutting them again (last plan index \(lastIndex), cacheTarget=\(cache.targetIndex)"
            + (run.breaker.map { ", seg-\($0) after it was written another way and \(dropped ? "is evicted" : "was not evicted (already asked for, or gone)")" } ?? "")
            + ")", category: .session)
        let recheckLimit = head + Self.residentRunMinimumDepth
        noteWriting(.max)
        while !checkShouldStop() {
            cache.awaitChange(timeout: 30.0, after: gen, isFull: true, shouldWake: { self.checkShouldStop() })
            gen = cache.changeGenerationMark()
            let window = cache.keepableResidentRun(from: head, axis: axis, through: recheckLimit)
            let holds = window.map { Self.residentRunHoldsPump(head: head, frontier: $0.frontier, lastIndex: lastIndex) } ?? false
            let firstGap = holds ? nil : (window.map { $0.frontier + 1 } ?? head)
            let consumerTarget = cache.targetIndex
            if Self.residentRunParkReleases(consumerTarget: consumerTarget, firstGap: firstGap) {
                let seconds = Double(DispatchTime.now().uptimeNanoseconds - parkedSince) / 1e9
                EngineLog.emitLazy("[HLSSegmentProducer] AE#1109 resident run at seg-\(head) has a gap at seg-\(firstGap ?? head) after \(String(format: "%.1f", seconds))s, ahead of the consumer (cacheTarget=\(consumerTarget)); cutting from the head", category: .session)
                noteWriting(head)
                return true
            }
        }
        return false
    }

    private func markBackpressureWedgeBroken() { stateLock.lock(); _backpressureWedgeBroken = true; stateLock.unlock() }
    private func isBackpressureWedgeBroken() -> Bool { stateLock.lock(); defer { stateLock.unlock() }; return _backpressureWedgeBroken }

    // MARK: - Lineage, Reporting & Teardown Muxer Helpers

    private var writtenAxis: SegmentLineage.Axis? {
        guard videoShiftPts != Int64.min else { return nil }
        return SegmentLineage.Axis(videoShiftPts: videoShiftPts, audioShiftPts: audioShiftPts, audioDelaySeconds: audioDelaySeconds)
    }

    private func takeLineage(audioLeadIn: Double) -> SegmentLineage? {
        let opensEpoch = !adoptedFirstSegment
        adoptedFirstSegment = true
        return writtenAxis.map { SegmentLineage(axis: $0, opensEpoch: opensEpoch, audioLeadInSeconds: audioLeadIn) }
    }

    private func noteSequentialDurationKnown(index: Int, duration: Double) {
        if duration > 0 { lastSequentialSegmentDuration = duration }
        if seqCapturedAwaitingDuration.remove(index) != nil { emitSequentialReport(index: index, duration: duration) }
        else { seqDurationAwaitingCapture[index] = duration }
    }

    private func reportSequentialSegmentFinalized(index: Int, isFinal: Bool) {
        if let dur = seqDurationAwaitingCapture.removeValue(forKey: index) {
            emitSequentialReport(index: index, duration: dur)
        } else if isFinal {
            let dur = (vodSegmentStartByIndex[index].flatMap { lastMuxedItemAxisSeconds > $0 ? lastMuxedItemAxisSeconds - $0 : nil })
                ?? targetSegmentDurationSeconds
            emitSequentialReport(index: index, duration: dur)
        } else {
            seqCapturedAwaitingDuration.insert(index)
        }
    }

    private func reportLiveSegmentFinalized(index: Int, nextIndex: Int?) {
        guard let startSeconds = liveSegmentStartByIndex[index] else {
            liveSegmentSoundByIndex.removeValue(forKey: index)
            EngineLog.emitLazy("[HLSSegmentProducer] live finalize: no recorded start for seg-\(index); skipping append", category: .session)
            return
        }
        let duration: Double
        if let nextIndex, let nextStart = liveSegmentStartByIndex[nextIndex], nextStart - startSeconds > 0 {
            duration = nextStart - startSeconds
        } else {
            duration = targetSegmentDurationSeconds
        }
        let discontinuous = liveSegmentDiscontinuousByIndex[index] ?? false
        let sound = liveSegmentSoundByIndex.removeValue(forKey: index)
        liveSegmentStartByIndex.removeValue(forKey: index)
        liveSegmentDiscontinuousByIndex.removeValue(forKey: index)
        stampLiveSegmentFinalize()
        EngineLog.emitLazy(
            "[HLSSegmentProducer] live seg-\(index) finalized: start=\(String(format: "%.3f", startSeconds))s dur=\(String(format: "%.3f", duration))s"
            + (sound.map { $0.map { String(format: " sound=%.3f..%.3fs", $0.first, $0.last) } ?? " sound=none" } ?? "")
            + (discontinuous ? " [DISCONTINUITY]" : ""),
            category: .session)
        if let span = sound ?? nil { onLiveSegmentSound?(index, span.first, span.last) }
        onLiveSegmentFinalized?(index, duration, startSeconds, discontinuous)
    }

    private func takeVideoReach(forSegmentIndex index: Int) -> SegmentCache.VideoReach? {
        let syncPts = firstSyncItemPtsBySegment.removeValue(forKey: index)
        firstSyncItemPtsBySegment = firstSyncItemPtsBySegment.filter { $0.key > index }
        guard !isLive, sourceVideoTbSeconds > 0 else { return nil }
        let localI = index - baseIndex
        guard localI >= 0, localI < segmentBoundaries.count else { return nil }
        guard let syncPts, syncPts != Int64.min else {
            EngineLog.emitLazy("[HLSSegmentProducer] #412 seg-\(index) carries no random-access point (advertised \(String(format: "%.3f", Double(segmentBoundaries[localI]) * sourceVideoTbSeconds))s); a cold arrival cannot start a decode run in it", category: .session)
            return SegmentCache.VideoReach.none
        }
        let shiftTicks = videoShiftPts == Int64.min ? 0 : videoShiftPts
        let offset = Double((syncPts &+ shiftTicks) &- segmentBoundaries[localI]) * sourceVideoTbSeconds
        if offset > 0 {
            EngineLog.emitLazy("[HLSSegmentProducer] #412 seg-\(index) opens \(String(format: "%.3f", offset))s below its first random-access point; a cold arrival below that lands late", category: .session, level: .verbose)
        }
        return .syncAt(offsetSeconds: offset)
    }

    private func noteSegmentInProgress(_ index: Int, muxer: MP4SegmentMuxer) {
        if servesProgressively { cache.beginInProgress(index: index, stagingPath: muxer.stagingURL) }
    }

    private func abandonSegmentInProgress(_ index: Int) {
        if servesProgressively, index != .min { cache.abandonInProgress(index: index) }
    }

    private func finalizeSessionMuxerAndAdopt() {
        guard let muxer = currentMuxer else { return }
        let idx = currentMuxerSegmentIndex
        if let result = muxer.finalize() {
            EngineLog.emitLazy("[HLSSegmentProducer] seg-\(idx).m4s captured (\(result.bytesWritten) B)", category: .session, level: .verbose)
            cache.adopt(index: idx, stagingPath: result.path, byteCount: result.bytesWritten,
                        videoReach: takeVideoReach(forSegmentIndex: idx),
                        lineage: takeLineage(audioLeadIn: muxer.lastCutAudioLeadInSeconds))
            noteWriting(idx + 1)
            if isLive { reportLiveSegmentFinalized(index: idx, nextIndex: nil) }
            else if onSequentialSegmentFinalized != nil { reportSequentialSegmentFinalized(index: idx, isFinal: true) }
        } else {
            abandonSegmentInProgress(idx)
            EngineLog.emitLazy("[HLSSegmentProducer] seg-\(idx).m4s final finalize failed; not adopted", category: .session)
        }
        installMuxer(nil)
        currentMuxerSegmentIndex = .min
    }

    private func discardSessionMuxer() {
        guard let muxer = currentMuxer else { return }
        let idx = currentMuxerSegmentIndex
        abandonSegmentInProgress(idx)
        if let result = muxer.finalize() {
            cache.discard([result.path])
            EngineLog.emitLazy("[HLSSegmentProducer] seg-\(idx).m4s partial at teardown (\(result.bytesWritten) B) discarded, not adopted", category: .session)
        }
        installMuxer(nil)
        currentMuxerSegmentIndex = .min
    }

    // MARK: - Pump QoS & Watchdog

    private func retunePumpQoS() {
        guard !isLive, !pumpUnwinding else { return }
        let target = cache.targetIndex
        let lead = pumpEpochHighestStored >= 0 ? String(pumpEpochHighestStored - target) : "n/a"
        let relaxed = !pumpRelaxationRefused && Self.pumpMayRelax(
            hasStartedRendering: hasStartedRenderingProvider?() ?? true, targetIndex: target,
            epochHighestStored: pumpEpochHighestStored, relaxedLeadSegments: pumpRelaxedLeadSegments)
        let desired: qos_class_t = relaxed ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED
        guard desired != pumpQoSCurrent else { return }
        pumpQoSCurrent = desired
        pumpRelaxationRate.suspend()
        pthread_set_qos_class_self_np(desired, 0)
        EngineLog.emitLazy("[HLSSegmentProducer] pump qos -> \(QoSClass.name(desired)) (now=\(QoSClass.name(qos_class_self())) epochHead=\(pumpEpochHighestStored) target=\(target) lead=\(lead))", category: .session)
    }

    private func measurePumpRelaxationRate(nowNanos: UInt64, dts: Int64) {
        guard !isLive, !pumpRelaxationRefused, pumpQoSCurrent == QOS_CLASS_UTILITY,
              dts != Int64.min, sourceVideoTbSeconds > 0 else { return }
        guard let rate = pumpRelaxationRate.observe(wallSeconds: Double(nowNanos) / 1e9,
                                                    contentSeconds: Double(dts) * sourceVideoTbSeconds) else { return }
        pumpRelaxationRefused = true
        EngineLog.emitLazy("[HLSSegmentProducer] pump qos: utility produced at \(String(format: "%.2f", rate))x real time, below \(String(format: "%.2f", PumpRelaxationRateProbe.requiredRate))x, staying userInitiated for this session (AE#850)", category: .session)
    }

    private func restorePumpQoSForUnwind() {
        pumpUnwinding = true
        guard pumpQoSCurrent != QOS_CLASS_USER_INITIATED else { return }
        pumpQoSCurrent = QOS_CLASS_USER_INITIATED
        pumpRelaxationRate.suspend()
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
        EngineLog.emitLazy("[HLSSegmentProducer] pump qos -> userInitiated for unwind (now=\(QoSClass.name(qos_class_self())))", category: .session)
    }

    private func startNoCutWatchdog() {
        let watchdog = NoCutStallWatchdog(videoTimeBaseSeconds: sourceVideoTbSeconds)
        if let already = lastLiveSegmentFinalizeAt { watchdog.noteFinalize(at: already) }
        else { watchdog.armForJoin(at: Date()) }
        noCutWatchdog = watchdog
        let timer = DispatchSource.makeTimerSource(queue: noCutWatchdogQueue)
        timer.schedule(deadline: .now() + Self.noCutWatchdogTickSeconds, repeating: Self.noCutWatchdogTickSeconds, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.tickNoCutWatchdog(watchdog) }
        noCutWatchdogTimer = timer
        timer.resume()
    }

    private func stopNoCutWatchdog() {
        noCutWatchdogTimer?.cancel()
        noCutWatchdogTimer = nil
        noCutWatchdog?.retire()
    }

    private func tickNoCutWatchdog(_ watchdog: NoCutStallWatchdog) {
        guard let decision = watchdog.evaluate(now: Date(), servingOutageRunway: outageRunwayProvider?() ?? false) else { return }
        switch decision {
        case .holdForOutageRunway(let w):
            EngineLog.emitLazy("[HLSSegmentProducer] #446 outage hold \(w.consecutiveHolds)/\(Self.liveSlowDeliveryMaxHolds): nothing cut for \(Int(w.stalledFor))s (rate=\(String(format: "%.1f", w.readRate))pkt/s), and the closed window is still feeding the consumer; keeping the source read so the source coming back can still be seen", category: .session)
        case .holdForSlowDelivery(let w):
            EngineLog.emitLazy("[HLSSegmentProducer] slow live delivery hold \(w.consecutiveHolds)/\(Self.liveSlowDeliveryMaxHolds): video PTS +\(String(format: "%.1f", w.videoPtsAdvanceSeconds))s in \(Int(w.stalledFor))s (rate=\(String(format: "%.1f", w.readRate))pkt/s); not a wedge, re-arming watchdog instead of retuning", category: .session)
        case .exitForRetune(let w):
            watchdog.performExit {
                EngineLog.emitLazy(
                    (w.everProduced ? "[HLSSegmentProducer] no-cut stall: no segment finalized for "
                                    : "[HLSSegmentProducer] #446 the join never cut anything: nothing produced in ")
                    + "\(Int(w.stalledFor))s (packetsRead=\(w.packetsRead), sinceFinalize=\(w.progress), "
                    + "rate=\(String(format: "%.1f", w.readRate))pkt/s, "
                    + "\(w.everProduced ? (w.isWedge ? "cutter wedge" : "source starvation") : "the video gate never opened, so nothing was ever cut to serve")); "
                    + "window video=\(w.videoPackets) key=\(w.videoKeyframes) audio=\(w.audioPackets) foreign=\(w.foreignPackets)"
                    + (w.synthesizedVideoPackets > 0 ? " synthesizedTs=\(w.synthesizedVideoPackets)" : "")
                    + (w.lastForeignStreamIndex >= 0 ? " lastForeignIdx=\(w.lastForeignStreamIndex)" : "")
                    + (w.videoPtsAdvanceSeconds >= 0 ? " videoPtsAdvance=\(String(format: "%.1f", w.videoPtsAdvanceSeconds))s" : "")
                    + (w.consecutiveHolds > 0 ? " holdsExhausted=\(w.consecutiveHolds)" : "")
                    + "; aborting the source read and exiting for host retune",
                    category: .session)
                demuxer.markClosed()
                sideAudioDemuxer?.markClosed()
            }
        }
    }

    // MARK: - Source Reading, Pull-Merge & Replay Inspection

    private func readNextSourcePacket() throws -> (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin, replaySample: LiveReplaySample?)? {
        guard !pumpFirstReadLogged else { return try readNextSourcePacketMergedTapped() }
        pumpFirstReadLogged = true
        let t0 = DispatchTime.now()
        defer {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000
            EngineLog.emitLazy("[HLSSegmentProducer] first source read after start took \(Int(ms))ms",
                           category: .session, level: ms > 1000 ? .info : .verbose)
        }
        return try readNextSourcePacketMergedTapped()
    }

    private func readNextSourcePacketMergedTapped() throws -> (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin, replaySample: LiveReplaySample?)? {
        while true {
            if (!replayPending.isEmpty || !replayReady.isEmpty), checkShouldStop() {
                freeReplayPackets(); return nil
            }
            if replayReadyIndex < replayReady.count {
                let ready = replayReady[replayReadyIndex]
                replayReadyIndex += 1
                if replayReadyIndex == replayReady.count { replayReady.removeAll(keepingCapacity: true); replayReadyIndex = 0 }
                logDamagedLivePacket(ready.packet, origin: ready.origin, action: .forwarded)
                logVideoPacketProgress(ready.sample)
                tapForRecording(ready.packet)
                recordPlayedMedia(ready.packet, origin: ready.origin)
                return (ready.packet, ready.origin, ready.sample)
            }
            if let err = replayDeferredError { replayDeferredError = nil; throw err }
            let read: (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin)?
            do {
                read = try readNextSourcePacketMerged()
            } catch {
                if !replayPending.isEmpty {
                    replayDeferredError = error
                    try rollbackReplayCandidate(reason: "source read failed before overlap was confirmed")
                    continue
                }
                throw error
            }
            guard let read else {
                if !replayPending.isEmpty {
                    try rollbackReplayCandidate(reason: "source ended before overlap was confirmed")
                    continue
                }
                return nil
            }
            let sample = liveReplaySample(packet: read.packet, origin: read.origin)
            if let sample {
                let wasCheckingReplay = liveReplayGuard.isDroppingReplay
                let decision = liveReplayGuard.inspect(
                    sample.signature, sourceSeconds: sample.seconds, timeBaseSeconds: sample.timeBaseSeconds,
                    videoFrontier: lastVideoSourceDts, audioFrontier: lastAudioSourceDts,
                    hasAudio: audioConfig != nil, isCorrupt: damagedLivePacketStream(read.packet, origin: read.origin) != nil)
                if decision.drop, !liveReplayGuard.isDroppingReplay, decision.event == nil {
                    var duplicate: UnsafeMutablePointer<AVPacket>? = read.packet
                    trackedPacketFree(&duplicate)
                    continue
                }
                if case .some(.began) = decision.event {
                    noCutWatchdog?.setReplayChecking(true, at: Date())
                    EngineLog.emitLazy("[HLSSegmentProducer] live source overlap candidate: exact packet match after timestamp rollback; checking both tracks before output", category: .session)
                }
                if liveReplayGuard.isDroppingReplay || decision.holdDamagedBoundary || decision.event != nil {
                    if !wasCheckingReplay, liveReplayGuard.isDroppingReplay { noCutWatchdog?.setReplayChecking(true, at: Date()) }
                    logDamagedLivePacket(read.packet, origin: read.origin, action: .held)
                    noCutWatchdog?.noteReplayPacketRead(at: Date())
                    replayPending.append(ReplayBufferedPacket(packet: read.packet, origin: read.origin, sample: sample, isDuplicate: decision.drop))
                    replayPendingBytes += max(0, Int(read.packet.pointee.size))
                    switch decision.event {
                    case .some(.damagedBoundaryHeld):
                        EngineLog.emitLazy("[HLSSegmentProducer] live damaged boundary held: sourceSeconds=\(String(format: "%.3f", sample.seconds)); waiting for replay evidence before publishing video", category: .session)
                    case .some(.damagedBoundaryForwarded):
                        forwardUnverifiedDamagedBoundary()
                    case .some(.quarantined):
                        EngineLog.emitLazy("[HLSSegmentProducer] live overlap quarantined a changed packet; checking the bounded interval before output", category: .session)
                    case .some(.finished(let v, let a, let sec)):
                        commitReplayCandidate()
                        EngineLog.emitLazy("[HLSSegmentProducer] live source overlap resolved: removed \(v) video + \(a) audio packets across \(String(format: "%.2f", sec))s; first new packet continues the existing timeline", category: .session)
                    case .some(.mismatch(let v, let a)), .some(.interrupted(let v, let a)):
                        try rollbackReplayCandidate(reason: "track diverged after \(v) video + \(a) audio matches", divergentStream: sample.signature.stream)
                    default:
                        if replayPendingBytes > Self.maximumReplayPendingBytes || replayPending.count > Self.maximumReplayPendingPackets {
                            try rollbackReplayCandidate(reason: "bounded overlap check reached its limit")
                        }
                    }
                    continue
                }
            }
            let untimedBoundaryVideo = liveReplayGuard.isHoldingDamagedBoundary && sample == nil
                && read.origin == .main && read.packet.pointee.stream_index == videoStreamIndex
            if !replayPending.isEmpty, !liveReplayGuard.isHoldingDamagedBoundary || untimedBoundaryVideo {
                noCutWatchdog?.noteReplayPacketRead(at: Date())
                if damagedLivePacketStream(read.packet, origin: read.origin) != nil { liveReplayGuard.noteDamagedPacket() }
                logDamagedLivePacket(read.packet, origin: read.origin, action: .held)
                replayPending.append(ReplayBufferedPacket(packet: read.packet, origin: read.origin, sample: sample,
                                                          isDuplicate: false, untimedBoundaryVideo: untimedBoundaryVideo))
                replayPendingBytes += max(0, Int(read.packet.pointee.size))
                if replayPendingBytes > Self.maximumReplayPendingBytes || replayPending.count > Self.maximumReplayPendingPackets {
                    try rollbackReplayCandidate(reason: "bounded overlap check reached its limit")
                }
                continue
            }
            logDamagedLivePacket(read.packet, origin: read.origin, action: .forwarded)
            logVideoPacketProgress(sample)
            tapForRecording(read.packet)
            recordPlayedMedia(read.packet, origin: read.origin)
            return (read.packet, read.origin, sample)
        }
    }

    func damagedLivePacketStream(_ packet: UnsafePointer<AVPacket>, origin: PacketOrigin) -> DamagedPacketStream? {
        guard isLive, (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0 else { return nil }
        if origin == .main, packet.pointee.stream_index == videoStreamIndex { return .video }
        if packet.pointee.stream_index == audioConfig?.sourceStreamIndex, (origin == .side) == (sideAudioDemuxer != nil) { return .audio }
        return nil
    }

    func logDamagedLivePacket(_ packet: UnsafePointer<AVPacket>, origin: PacketOrigin, action: DamagedPacketAction) {
        guard let stream = damagedLivePacketStream(packet, origin: origin) else { return }
        let key = DamagedPacketKey(stream: stream, action: action)
        let count = (damagedPacketCounts[key] ?? 0) + 1
        damagedPacketCounts[key] = count
        guard count <= 3 || count.isMultiple(of: 64) else { return }
        let dts = packet.pointee.dts == Int64.min ? "missing" : String(packet.pointee.dts)
        let pts = packet.pointee.pts == Int64.min ? "missing" : String(packet.pointee.pts)
        EngineLog.emitLazy("[HLSSegmentProducer] live damaged packet: stream=\(stream.rawValue) action=\(action.rawValue) count=\(count) dts=\(dts) pts=\(pts) keyframe=\((packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)", category: .session)
    }

    func damagedPacketCount(_ stream: DamagedPacketStream, _ action: DamagedPacketAction) -> Int {
        finishCondition.lock(); defer { finishCondition.unlock() }
        precondition(didFinishFlag, "damagedPacketCount read while the pump is running")
        return damagedPacketCounts[DamagedPacketKey(stream: stream, action: action)] ?? 0
    }

    private func logVideoPacketProgress(_ sample: LiveReplaySample?) {
        guard let sample, sample.signature.stream == .video, let gap = admittedVideoProgress.observe(sample.seconds) else { return }
        EngineLog.emitLazy("[VideoPacketProgress] event=gap route=native previous=\(String(format: "%.3f", gap.previous)) dts=\(String(format: "%.3f", sample.seconds)) gap=\(String(format: "%.3f", gap.seconds)) cadence=\(String(format: "%.3f", gap.cadence))", category: .session)
    }

    private func recordPlayedMedia(_ packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin) {
        guard let ledger = playedMediaLedger, packet.pointee.size > 0 else { return }
        let index = packet.pointee.stream_index
        let track: PlayedMediaLedger.Track
        let timeBase: AVRational
        if origin == .main, index == videoStreamIndex {
            track = .video; timeBase = sourceVideoTimeBase
        } else if let audio = audioConfig, index == audio.sourceStreamIndex, (origin == .side) == (sideAudioDemuxer != nil) {
            track = .audio; timeBase = audio.sourceTimeBase
        } else { return }
        let ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        guard ticks != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return }
        ledger.record(track, pts: Double(ticks) * Double(timeBase.num) / Double(timeBase.den), bytes: Int(packet.pointee.size))
    }

    private func readNextSourcePacketMerged() throws -> (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin)? {
        assert(!mergedReadInFlight, "the main and side readers are read by one thread, one at a time")
        mergedReadInFlight = true
        defer { mergedReadInFlight = false }
        guard let side = sideAudioDemuxer else {
            #if DolbyVisionFelCurves
            if let lookahead = felLookaheadForRead() {
                let packet = try lookahead.next {
                    guard let packet = try demuxer.readPacket() else { return nil }
                    boundSourceTimestamps(packet)
                    if packet.pointee.stream_index == videoStreamIndex {
                        if videoPacketMetadataObserverProvider?() != nil {
                            VideoPacketMetadataExtract.tagSourceRPU(packet, codecID: videoConfig.codecpar.pointee.codec_id, framing: a53NALFraming)
                        } else {
                            VideoPacketMetadataExtract.markFoldedUnread(packet)
                        }
                    }
                    return packet
                }
                return packet.map { ($0, .main) }
            }
            #endif
            guard let packet = try readMainSourcePacket() else { return nil }
            boundSourceTimestamps(packet)
            return (packet, .main)
        }
        #if DolbyVisionFelCurves
        _ = felLookaheadForRead()
        #endif
        if mergeMainLookahead == nil, !mergeMainEOF {
            mergeMainLookahead = try readMainSourcePacket()
            if let pkt = mergeMainLookahead {
                boundSourceTimestamps(pkt)
                if demuxer.isVideoStream(pkt.pointee.stream_index) {
                    observeMergeRun(.main, micros: Self.mergeOrderingMicros(pkt, sourceVideoTimeBase))
                }
            } else { mergeMainEOF = true }
        }
        if mergeSideLookahead == nil, !mergeSideEOF {
            mergeSideLookahead = try side.readPacket()
            if let pkt = mergeSideLookahead { boundSourceTimestamps(pkt) }
            if mergeSideLookahead == nil { mergeSideEOF = true }
            else if packedSideAudioClock != nil, let pkt = mergeSideLookahead { stampPackedSideAudio(pkt) }
            if let pkt = mergeSideLookahead, pkt.pointee.stream_index == audioConfig?.sourceStreamIndex {
                observeMergeRun(.side, micros: Self.mergeOrderingMicros(pkt, audioConfig?.sourceTimeBase ?? sourceVideoTimeBase))
            }
        }
        guard !mergeMainEOF, !mergeSideEOF, let main = mergeMainLookahead, let sidePkt = mergeSideLookahead else { return nil }
        let sideTb = audioConfig?.sourceTimeBase ?? sourceVideoTimeBase
        let sideFirst = mergeEpochs.sideFirst(
            mainMicros: Self.mergeOrderingMicros(main, sourceVideoTimeBase),
            sideMicros: Self.mergeOrderingMicros(sidePkt, sideTb)
        ) ?? DualSourceMergeOrder.sideFirst(
            mainTicks: Self.mergeOrderingTicks(main), mainTimeBase: sourceVideoTimeBase,
            sideTicks: Self.mergeOrderingTicks(sidePkt), sideTimeBase: sideTb)
        if sideFirst { mergeSideLookahead = nil; return (sidePkt, .side) }
        mergeMainLookahead = nil
        return (main, .main)
    }

    private func readMainSourcePacket() throws -> UnsafeMutablePointer<AVPacket>? {
        if let transcoder = videoConfig.transcoder {
            if transcodeStage == nil {
                guard let stream = demuxer.stream(at: videoStreamIndex) else { throw VideoTranscoderError.sourceStreamMissing }
                let demuxer = self.demuxer
                transcodeStage = try VideoTranscodeStage(
                    transcoder: transcoder, stream: stream, videoStreamIndex: videoStreamIndex, timeBase: sourceVideoTimeBase,
                    cutter: vodCutter, desiredFirstTfdtPts: desiredFirstVideoTfdtPts, planAnchorPts: planAnchorVideoPts,
                    restartTargetPts: restartTargetVideoPts, fallbackDurationTicks: videoFallbackDurationPts,
                    timeBaseForStream: { demuxer.stream(at: $0)?.pointee.time_base },
                    isCancelled: { [weak self] in self?.checkShouldStop() ?? true })
            }
            return try transcodeStage?.next { try demuxer.readPacket() }
        }
        if !fieldJoinerDecided {
            fieldJoinerDecided = true
            if let stream = demuxer.stream(at: videoStreamIndex), let codecpar = stream.pointee.codecpar {
                fieldJoiner = H264FieldPairJoiner.make(videoStreamIndex: videoStreamIndex, codecpar: codecpar, framing: a53NALFraming)
            }
            if fieldJoiner != nil {
                EngineLog.emitLazy("[HLSSegmentProducer] AE#1070 H.264 SPS allows field pictures: joining field pairs into one sample each", category: .session)
            }
        }
        guard let joiner = fieldJoiner else { return try demuxer.readPacket() }
        return try joiner.next { try demuxer.readPacket() }
    }

    #if DolbyVisionFelCurves
    private func felLookaheadForRead() -> FelCurveLookahead? {
        if felLookaheadDecided { return felLookahead }
        felLookaheadDecided = true
        guard convertP7Active else { return nil }
        let skip: (reason: DolbyVisionFoldState.OffReason, text: String)? =
            !foldsDolbyVisionFEL ? (.loadOption, "switched off for this load (LoadOptions.foldsDolbyVisionFEL)")
            : isLive ? (.liveSource, "live source")
            : videoPacketTapProvider?() != nil ? (.enhancementRouteTap, "the enhancement-route tap needs the layer intact")
            : sideAudioDemuxer != nil ? (.separateAudioSource, "the audio comes from a separate source")
            : nil
        if let skip {
            EngineLog.emitLazy("[FelCurves] fold not armed: \(skip.text); a FEL source keeps the mode 2 mapping", category: .session)
            onFelFoldState?(.off(skip.reason))
            return nil
        }
        guard let stream = demuxer.stream(at: videoStreamIndex) else {
            EngineLog.emitLazy("[FelCurves] fold not armed: no video stream to read; a FEL source keeps the mode 2 mapping", category: .session)
            onFelFoldState?(.failed)
            return nil
        }
        let unseen = felFoldUnseenProvider
        felLookahead = FelCurveLookahead(videoStreamIndex: videoStreamIndex, stream: stream, framing: a53NALFraming,
                                         foldIsUnseen: { unseen?() ?? false }, onState: onFelFoldState)
        return felLookahead
    }

    private var felFoldConverted: Bool { felLookahead?.isFolding == true && sideAudioDemuxer == nil }
    #endif

    private var packetsArriveFolded: Bool {
        #if DolbyVisionFelCurves
        return felFoldConverted
        #else
        return false
        #endif
    }

    private func boundSourceTimestamps(_ packet: UnsafeMutablePointer<AVPacket>) {
        let pts = packet.pointee.pts, dts = packet.pointee.dts
        guard SourceTimestampBounds.sanitize(packet), !implausibleTimestampLogged else { return }
        implausibleTimestampLogged = true
        EngineLog.emitLazy("[HLSSegmentProducer] source packet on stream \(packet.pointee.stream_index) carries an out-of-range timestamp (pts=\(pts) dts=\(dts)), treated as unset", category: .session)
    }

    private static func mergeOrderingTicks(_ packet: UnsafeMutablePointer<AVPacket>) -> Int64 {
        packet.pointee.dts != Int64.min ? packet.pointee.dts : packet.pointee.pts
    }

    private func observeMergeRun(_ source: DualSourceSeamEpochs.Source, micros: Int64) {
        let before = (mergeEpochs.mainEpoch, mergeEpochs.sideEpoch, mergeEpochs.sideOffsetMicros)
        mergeEpochs.observe(source, micros: micros)
        let after = (mergeEpochs.mainEpoch, mergeEpochs.sideEpoch, mergeEpochs.sideOffsetMicros)
        guard before != after else { return }
        EngineLog.emitLazy("[HLSSegmentProducer] merge clock run: \(source == .main ? "video" : "audio") at \(String(format: "%.3f", Double(micros) / 1_000_000))s, runs video=\(after.0) audio=\(after.1), audio offset \(String(format: "%.3f", Double(after.2) / 1_000_000))s", category: .session)
    }

    private static func mergeOrderingMicros(_ packet: UnsafeMutablePointer<AVPacket>, _ timeBase: AVRational) -> Int64 {
        let ticks = mergeOrderingTicks(packet)
        guard ticks != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return Int64.min }
        return av_rescale_q(ticks, timeBase, AVRational(num: 1, den: 1_000_000))
    }

    private func stampPackedSideAudio(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard audioConfig.map({ packet.pointee.stream_index == $0.sourceStreamIndex }) ?? false,
              var clock = packedSideAudioClock else { return }
        let pts = clock.stamp(packetDuration: packet.pointee.duration)
        packedSideAudioClock = clock
        packet.pointee.pts = pts; packet.pointee.dts = pts
        if packet.pointee.duration <= 0 { packet.pointee.duration = clock.fallbackDurationPts }
    }

    private func freeMergeLookaheads() {
        trackedPacketFree(&mergeMainLookahead)
        trackedPacketFree(&mergeSideLookahead)
    }

    private func reanchorGateBelowBoundary(reason: String) -> Bool {
        guard boundaryClaimsRandomAccess, !isLive, restartTargetVideoPts > Int64.min, sourceVideoTbSeconds > 0,
              gateBackoffAttempts < Self.gateBackoffStepsSeconds.count, sideAudioDemuxer == nil else { return false }
        let step = Self.gateBackoffStepsSeconds[gateBackoffAttempts]
        let aim = Swift.max(planAnchorVideoPts, restartTargetVideoPts &- Int64(step / sourceVideoTbSeconds))
        guard aim < effectiveGateTargetPts else { return false }
        gateBackoffAttempts += 1
        gateProvenEmptyFromPts = effectiveGateTargetPts
        let seeked = demuxer.isDiscSource
            ? demuxer.seek(to: Double(aim) * sourceVideoTbSeconds)
            : demuxer.seek(to: aim, streamIndex: videoStreamIndex)
        guard seeked else {
            EngineLog.emitLazy("[HLSSegmentProducer] boundary re-aim to \(aim) failed to seek; opening at the next random-access point instead", category: .session)
            return false
        }
        discardPregateScanState()
        fieldJoiner?.reset(); rpuGapFiller?.reset(); transcodeStage?.reset()
        #if DolbyVisionFelCurves
        felLookahead?.reset()
        #endif
        effectiveGateTargetPts = aim
        EngineLog.emitLazy("[HLSSegmentProducer] boundary \(restartTargetVideoPts) is not a random-access point (\(reason)); re-aimed the gate \(String(format: "%.0f", step))s below it at \(aim) so the segment covers its own start (attempt \(gateBackoffAttempts)/\(Self.gateBackoffStepsSeconds.count))", category: .session)
        return true
    }

    private func discardPregateScanState() {
        freeUnreplayedPregateAudio()
        pregateAudioReplaySorted = false; pregateAudioOverflowLogged = false
        pregateVideoDropCount = 0; pregateKeyDropCount = 0; pregateAudioDropCount = 0
        lastPregateVideoLog = 0; lastPregateAudioLog = 0; pregateWaitStart = nil
        firstSeenVideoSourceDts = Int64.min; firstSeenAudioSourceDts = Int64.min
        lastVideoSourceDts = Int64.min; lastAudioSourceDts = Int64.min
        liveReplayGuard.reset()
        freeMergeLookaheads()
        packetCounters.withLock { $0.lastPregateDroppedKeyframePts = Int64.min }
    }

    private func isSourceReplay(newDts: Int64, jumpTicks: Int64, firstSeenDts: Int64, tbSeconds: Double, stream: String) -> Bool {
        guard let shape = Self.sourceRestartShape(
            newDts: newDts, jumpTicks: jumpTicks, firstSeenDts: firstSeenDts, tbSeconds: tbSeconds,
            isLive: isLive, sourceAnnouncesDiscontinuities: sourceAnnouncesDiscontinuities) else { return false }
        switch shape {
        case .rewind:
            guard let reconnectAt = demuxer.lastUnplannedSourceReconnectAt,
                  Date().timeIntervalSince(reconnectAt) < Self.sourceReplayReconnectWindowSeconds else { return false }
            EngineLog.emitLazy("[HLSSegmentProducer] live source REPLAY detected on \(stream): srcDts=\(newDts) firstSeenDts=\(firstSeenDts) jumpTicks=\(jumpTicks) reconnect \(String(format: "%.1f", Date().timeIntervalSince(reconnectAt)))s ago; server restarted the stream from its beginning, exiting pump for host retune", category: .session)
        case .axisReset:
            EngineLog.emitLazy("[HLSSegmentProducer] live source AXIS RESET detected on \(stream): srcDts=\(newDts) (wrap-corrected raw=\(newDts % Self.mpegTSWrapTicks)) firstSeenDts=\(firstSeenDts) jumpTicks=+\(jumpTicks); source renumbered its 33-bit clock from zero and is re-sending content already played, exiting pump for host retune", category: .session)
        }
        return true
    }

    private func noteSynthesizedTimestamp(strideTicks: Int64, isVideo: Bool) {
        guard !loggedFirstSynthesizedTimestamp else { return }
        loggedFirstSynthesizedTimestamp = true
        let tb = isVideo ? sourceVideoTbSeconds : audioSourceTbSeconds
        EngineLog.emitLazy("[HLSSegmentProducer] source stopped carrying timestamps on the \(isVideo ? "video" : "audio") stream; synthesizing at \(strideTicks) ticks/packet\(tb > 0 ? " (\(String(format: "%.4f", Double(strideTicks) * tb))s)" : ""). The live cutter reads this timestamp, so its segments are paced by it from here on", category: .session)
    }

    private func considerAudioFollow(_ packet: UnsafeMutablePointer<AVPacket>, candidate: Int32, audio: AudioConfig) {
        guard audio.bridge == nil, audio.stripAacAdts,
              let data = packet.pointee.data, packet.pointee.size > 0,
              let asc = audio.codecpar.pointee.extradata, audio.codecpar.pointee.extradata_size >= 2,
              Self.adtsFrameMatchesASC(UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)),
                                       asc: UnsafeRawBufferPointer(start: asc, count: Int(audio.codecpar.pointee.extradata_size)))
        else {
            if audioFollowRefusalLogged.insert(candidate).inserted {
                EngineLog.emitLazy("[HLSSegmentProducer] audio on stream \(candidate) not followed: the bound track (stream \(audio.sourceStreamIndex)) is \(audio.bridge == nil ? "stream-copy" : "bridged")\(audio.stripAacAdts ? "" : " non-ADTS") or the new stream's format differs", category: .session)
            }
            return
        }
        let packets = (audioFollowCandidate?.index == candidate ? audioFollowCandidate?.packets ?? 0 : 0) + 1
        audioFollowCandidate = (index: candidate, packets: packets)
        let silentSeconds = Double(audioFollowVideoTicksSinceBound) * sourceVideoTbSeconds
        let returning = audioFollowPreviouslyBound.contains(candidate)
        let seam = audioFollowSeamSinceBound
        guard Self.audioFollowDecision(candidatePackets: packets, candidateWasBoundBefore: returning,
                                       seamSinceBoundAudio: seam, boundSilentSeconds: silentSeconds) else { return }
        EngineLog.emitLazy("[HLSSegmentProducer] audio follows the source to stream \(candidate) (was \(audio.sourceStreamIndex)): bound stream silent for \(String(format: "%.2f", silentSeconds))s, seam=\(seam) packets=\(packets) returning=\(returning)", category: .session)
        audioFollowPreviouslyBound.insert(audio.sourceStreamIndex)
        audioConfig?.sourceStreamIndex = candidate
        lastGenuineAudioSourceDts = Int64.min
        audioPacketsSinceGenuineDts = 0
        audioFollowCandidate = nil
    }

    private func extractH264VideoConfig(_ packet: UnsafeMutablePointer<AVPacket>, requireEntryPoint: Bool = false) -> (width: Int32, height: Int32, extradata: [UInt8])? {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        let buf = UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))
        guard let (sps, pps) = H264SPS.extractSPSandPPS(fromAnnexB: buf),
              !requireEntryPoint || H264SPS.isRandomAccessEntry(fromAnnexB: buf),
              let dim = H264SPS.dimensions(fromNAL: sps),
              let width = Int32(exactly: dim.width), let height = Int32(exactly: dim.height) else { return nil }
        return (width, height, H264SPS.annexBExtradata(sps: sps, pps: pps))
    }

    private static func hasDolbyVisionRecord(_ codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        guard let side = codecpar.pointee.coded_side_data else { return false }
        return (0..<Int(codecpar.pointee.nb_coded_side_data)).contains { side[$0].type == AV_PKT_DATA_DOVI_CONF }
    }

    // MARK: - Pump Loop & Decomposed Pipeline Stages

    private enum StageAction { case proceed, drop, consumed, exit(PumpExitReason) }

    private func runPumpLoop() {
        pumpQoSCurrent = QOS_CLASS_USER_INITIATED; pumpQoSLastSeg = Int.min; pumpQoSNextCheckNanos = 0
        pumpEpochHighestStored = Int.min; epochHighestCapturedBox.withLock { $0 = Int.min }
        pumpUnwinding = false; pumpRelaxationRate.suspend(); pthread_set_qos_class_self_np(pumpQoSCurrent, 0)
        EngineLog.emitLazy("[HLSSegmentProducer] pump thread qos=\(QoSClass.name(qos_class_self()))", category: .session)
        if restartTargetVideoPts > Int64.min { bumpRestartCount() }
        rpuGapFiller?.reset()
        sideReaderLinkGate?.videoFetchBegan()
        defer { sideReaderLinkGate?.videoFetchEnded() }
        if let position = positionBeforeFirstRead {
            positionBeforeFirstRead = nil
            if !checkShouldStop() { position() }
        }
        let pumpStart = DispatchTime.now()
        var packetsRead = 0, lastError: Int32 = 0, exitReason: PumpExitReason = .eof
        if isLive { startNoCutWatchdog() }
        defer { stopNoCutWatchdog() }
        vodLedgerLastRoutedSeg = Int.min

        do {
            readLoop: while true {
                if checkShouldStop() { exitReason = .stopRequested; break readLoop }
                if noCutWatchdog?.hasLatchedExit == true { exitReason = .segmentStall; break readLoop }
                let packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin, replaySample: LiveReplaySample?
                if !audioWaitForVideo, hasPregateAudioToReplay {
                    if !pregateAudioReplaySorted {
                        pregateAudioBuffer.sort { Self.mergeOrderingTicks($0.0) < Self.mergeOrderingTicks($1.0) }
                        pregateAudioReplaySorted = true
                    }
                    let entry = pregateAudioBuffer[pregateAudioReplayIndex]; pregateAudioReplayIndex += 1
                    if pregateAudioReplayIndex == pregateAudioBuffer.count { pregateAudioBuffer.removeAll(); pregateAudioReplayIndex = 0 }
                    packet = entry.0; origin = entry.1; replaySample = nil; pregateAudioBufferBytes -= Int(packet.pointee.size)
                } else {
                    if !isLive, !awaitReadAheadLimitRelease(head: currentMuxerSegmentIndex) || !awaitMemoryRelease(head: currentMuxerSegmentIndex) {
                        exitReason = isBackpressureWedgeBroken() ? .backpressureWedge : .stopRequested; break readLoop
                    }
                    guard let read = try readNextSourcePacket() else { break readLoop }
                    if checkShouldStop() { var stale: UnsafeMutablePointer<AVPacket>? = read.packet; trackedPacketFree(&stale); exitReason = .stopRequested; break readLoop }
                    packet = read.packet; origin = read.origin; replaySample = read.replaySample
                    packetsRead += 1; noCutWatchdog?.notePacketRead()
                }
                var pktPtr: UnsafeMutablePointer<AVPacket>? = packet
                defer { trackedPacketFree(&pktPtr) }

                if case .exit(let reason) = inspectAndTapPacket(packet, origin: origin) { exitReason = reason; break readLoop }
                let pktStreamIdx = packet.pointee.stream_index
                let isVideoPkt = origin == .main && (pktStreamIdx == videoStreamIndex)
                let isAudioPkt = (sideAudioDemuxer == nil || origin == .side) && (audioConfig.map { pktStreamIdx == $0.sourceStreamIndex } ?? false)
                updateAudioFollowTracking(packet: packet, isVideo: isVideoPkt, isAudio: isAudioPkt)
                forwardForeignTaps(packet: packet, origin: origin, streamIndex: pktStreamIdx)

                var timestampsSynthesized = false
                guard repairSourceTimestamps(packet, isVideo: isVideoPkt, isAudio: isAudioPkt, synthesized: &timestampsSynthesized) else { continue }
                if bufferPregateAudioIfNeeded(packet, origin: origin, isAudio: isAudioPkt) { pktPtr = nil; continue }
                if case .exit(let reason) = handleDiscontinuityRebase(packet, isVideo: isVideoPkt, isAudio: isAudioPkt) { exitReason = reason; break readLoop }
                guard clampMonotonicSourceDts(packet, isVideo: isVideoPkt, isAudio: isAudioPkt) else { continue }

                if isVideoPkt {
                    noCutWatchdog?.noteVideoPacket(pts: packet.pointee.pts, isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0, synthesizedTimestamp: timestampsSynthesized)
                    if firstSeenVideoSourceDts == Int64.min { firstSeenVideoSourceDts = packet.pointee.dts }
                    lastVideoSourceDts = packet.pointee.dts
                } else if isAudioPkt {
                    noCutWatchdog?.noteAudioPacket()
                    if firstSeenAudioSourceDts == Int64.min { firstSeenAudioSourceDts = packet.pointee.dts }
                    lastAudioSourceDts = packet.pointee.dts
                } else { noCutWatchdog?.noteForeignPacket(streamIndex: pktStreamIdx); continue }

                if isVideoPkt {
                    switch processVideoGate(packet) {
                    case .proceed: break
                    case .drop, .consumed: continue
                    case .exit(let reason): exitReason = reason; break readLoop
                    }
                } else if !processAudioGate(packet) { continue }

                if !applyOutputShift(packet, isVideo: isVideoPkt) { continue }
                if let sample = replaySample { liveReplayGuard.record(sample.signature, sourceSeconds: sample.seconds) }

                if isVideoPkt {
                    switch routeAndQueueVideoPacket(packet) {
                    case .consumed: pktPtr = nil; continue
                    case .exit(let reason): exitReason = reason; break readLoop
                    case .proceed, .drop: continue
                    }
                } else if let audio = audioConfig {
                    switch routeAndQueueAudioPacket(packet, audio: audio, packetsRead: packetsRead) {
                    case .consumed: pktPtr = nil; continue
                    case .exit(let reason): exitReason = reason; break readLoop
                    case .proceed, .drop: continue
                    }
                }
            }
        } catch is InterruptedSourceReplay {
            exitReason = checkShouldStop() ? .stopRequested : .sourceReplay
        } catch {
            if case DemuxerError.readFailed(let code) = error { lastError = code; exitReason = .readError(code: code) }
            else if !isLive, let kind = PlaybackErrorKind.decryptionKind(of: error) { lastError = -1; exitReason = .decryptionRefused(kind: kind) }
            else { lastError = -1; exitReason = .readError(code: -1) }
            if checkShouldStop() { exitReason = .stopRequested }
            EngineLog.emitLazy("[HLSSegmentProducer] demuxer.readPacket threw: \(error)", category: .session)
        }
        unwindPumpLoop(exitReason: exitReason, packetsRead: packetsRead, lastError: lastError, pumpStart: pumpStart)
    }

    private func inspectAndTapPacket(_ packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin) -> StageAction {
        if isLive, origin == .main, packet.pointee.stream_index == videoStreamIndex {
            var sdSize: Int = 0
            if let sd = av_packet_get_side_data(packet, AV_PKT_DATA_NEW_EXTRADATA, &sdSize), sdSize > 0 {
                if !loggedFirstVideoNewExtradata {
                    loggedFirstVideoNewExtradata = true
                    EngineLog.emitLazy("[HLSSegmentProducer] diag: demuxer emitted AV_PKT_DATA_NEW_EXTRADATA (\(sdSize) B) on video PID stream=\(videoStreamIndex)", category: .session)
                }
                let newExtra = Data(bytes: sd, count: sdSize)
                if newExtra != lastSeenVideoExtradata {
                    lastSeenVideoExtradata = newExtra
                    codecParamChangeCount += 1
                    pendingDiscontinuityFlag = true
                    pendingForceCutFlag = true
                    EngineLog.emitLazy("[HLSSegmentProducer] in-band video extradata change #\(codecParamChangeCount) (\(sdSize) B) signaled via side data; forcing a discontinuity cut (rotation handled by the keyframe parameter-set compare)", category: .session)
                }
            }
        }
        if packet.pointee.stream_index == videoStreamIndex,
           case .lengthPrefixed(let size) = a53NALFraming,
           let data = packet.pointee.data, packet.pointee.size > 0,
           let mismatch = vodH264Configuration?.observe(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)), lengthSize: size) {
            EngineLog.emitLazy("[HLSSegmentProducer] \(mismatch.summary); stopping stale-init VOD epoch=\(epoch)", category: .session)
            return .exit(.videoConfigurationChanged(summary: mismatch.summary))
        }
        av_packet_free_side_data(packet)

        let pktStreamIdx = packet.pointee.stream_index
        if isLive, origin == .main, pktStreamIdx != videoStreamIndex,
           sideAudioDemuxer != nil || pktStreamIdx != (audioConfig?.sourceStreamIndex ?? -1),
           demuxer.isVideoStream(pktStreamIdx), let adConfig = extractH264VideoConfig(packet) {
            EngineLog.emitLazy("[HLSSegmentProducer] SSAI video program switch: videoStreamIndex \(videoStreamIndex) → \(pktStreamIdx) (ad/program \(adConfig.width)x\(adConfig.height) on a new video PID)", category: .session)
            videoStreamIndex = pktStreamIdx
            lastSeenVideoExtradata = nil
            pendingVideoProgramSwitch = true
            pendingReinitIsAdCreative = true
            pendingAdVideoConfig = adConfig
            activeMuxerVideoExtradata = adConfig.extradata
            convertP7Active = false
            rpuGapFiller = nil
            if lastLiveSegmentFinalizeAt != nil { stampLiveSegmentFinalize() }
            audioFollowSeamSinceBound = true
        }
        if isLive, origin == .main, sideAudioDemuxer == nil, let audio = audioConfig,
           pktStreamIdx != videoStreamIndex, pktStreamIdx != audio.sourceStreamIndex, demuxer.isAudioStream(pktStreamIdx) {
            considerAudioFollow(packet, candidate: pktStreamIdx, audio: audio)
        }
        return .proceed
    }

    private func updateAudioFollowTracking(packet: UnsafeMutablePointer<AVPacket>, isVideo: Bool, isAudio: Bool) {
        if isAudio {
            audioFollowVideoTicksSinceBound = 0; audioFollowSeamSinceBound = false; audioFollowCandidate = nil
        } else if isVideo {
            let ticks = packet.pointee.duration > 0 ? packet.pointee.duration : videoFallbackDurationPts
            audioFollowVideoTicksSinceBound = SourceTimestampBounds.sum(audioFollowVideoTicksSinceBound, max(ticks, 0))
        }
    }

    private func forwardForeignTaps(packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin, streamIndex: Int32) {
        if streamIndex == closedCaptionStreamIndex, let observe = closedCaptionObserver {
            observe(packet, closedCaptionStreamTimeBase)
        }
        if origin == .main, subtitleTapStreamIndices.contains(streamIndex), let observe = subtitleTapObserver {
            observe(streamIndex, packet, subtitleTapTimeBases[streamIndex] ?? AVRational(num: 1, den: 1000))
        }
        if origin == .main, subtitlePacketStreamIndices.contains(streamIndex), let sink = subtitlePacketSink {
            sink(streamIndex, packet, subtitleTapTimeBases[streamIndex] ?? AVRational(num: 1, den: 1000))
        }
    }

    private func repairSourceTimestamps(_ packet: UnsafeMutablePointer<AVPacket>, isVideo: Bool, isAudio: Bool,
                                        synthesized: inout Bool) -> Bool {
        if packet.pointee.dts != Int64.min, isVideo || isAudio {
            let tb = isVideo ? sourceVideoTbSeconds : audioSourceTbSeconds
            let cap = tb > 0 ? Int64(Self.maxSynthesizedStrideSeconds / tb) : 0
            if isVideo {
                videoSourceStrideTicks = Self.updatedStrideTicks(
                    current: videoSourceStrideTicks, previousDts: lastGenuineVideoSourceDts,
                    dts: packet.pointee.dts, maxStrideTicks: cap, packetsSincePrevious: videoPacketsSinceGenuineDts + 1)
                lastGenuineVideoSourceDts = packet.pointee.dts; videoPacketsSinceGenuineDts = 0
            } else {
                audioSourceStrideTicks = Self.updatedStrideTicks(
                    current: audioSourceStrideTicks, previousDts: lastGenuineAudioSourceDts,
                    dts: packet.pointee.dts, maxStrideTicks: cap, packetsSincePrevious: audioPacketsSinceGenuineDts + 1)
                lastGenuineAudioSourceDts = packet.pointee.dts; audioPacketsSinceGenuineDts = 0
            }
        } else if isVideo {
            videoPacketsSinceGenuineDts += 1
        } else if isAudio {
            audioPacketsSinceGenuineDts += 1
        }

        guard packet.pointee.dts == Int64.min else { return true }
        let anchor: Int64 = isVideo ? lastVideoSourceDts : (isAudio ? lastAudioSourceDts : Int64.min)
        if anchor == Int64.min {
            guard (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0, packet.pointee.pts != Int64.min else { return false }
            packet.pointee.dts = packet.pointee.pts
        } else if packet.pointee.pts != Int64.min {
            packet.pointee.dts = anchor &+ 1
        } else {
            let strideTb = isVideo ? sourceVideoTbSeconds : audioSourceTbSeconds
            let stride = Self.repairStrideTicks(
                packetDuration: packet.pointee.duration,
                observedStride: isVideo ? videoSourceStrideTicks : audioSourceStrideTicks,
                fallbackDuration: isVideo ? videoFallbackDurationPts : audioFallbackDurationPts,
                maxStrideTicks: strideTb > 0 ? Int64(Self.maxSynthesizedStrideSeconds / strideTb) : .max)
            guard let repaired = Self.synthesizedDts(anchor: anchor, stride: stride) else { return false }
            packet.pointee.dts = repaired; packet.pointee.pts = repaired
            synthesized = true
            noteSynthesizedTimestamp(strideTicks: stride, isVideo: isVideo)
        }
        return true
    }

    private func bufferPregateAudioIfNeeded(_ packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin, isAudio: Bool) -> Bool {
        if Self.shouldBufferPregateAudio(
            isAudioPkt: isAudio, audioWaitForVideo: audioWaitForVideo, isHeadOfStream: restartTargetVideoPts == Int64.min,
            isLive: isLive, bufferedBytes: pregateAudioBufferBytes, packetSize: Int(packet.pointee.size),
            capBytes: Self.maxPregateAudioBufferBytes, bufferedCount: pregateAudioBuffer.count) {
            pregateAudioBuffer.append((packet, origin))
            pregateAudioBufferBytes += Int(packet.pointee.size)
            return true
        }
        if isAudio, audioWaitForVideo, restartTargetVideoPts == Int64.min || !isLive, !pregateAudioOverflowLogged {
            pregateAudioOverflowLogged = true
            EngineLog.emitLazy("[HLSSegmentProducer] pre-gate audio buffer hit the \(Self.maxPregateAudioBufferBytes)-byte / \(Self.maxPregateAudioBufferEntries)-entry cap; dropping further leading audio (wide interleave beyond cap)", category: .session)
        }
        return false
    }

    private func handleDiscontinuityRebase(_ packet: UnsafeMutablePointer<AVPacket>, isVideo: Bool, isAudio: Bool) -> StageAction {
        guard rebasesTimelineOnDiscontinuity, packet.pointee.dts != Int64.min else { return .proceed }
        if isVideo, lastVideoSourceDts != Int64.min, videoShiftPts != Int64.min {
            let jumpTicks = SourceTimestampBounds.difference(packet.pointee.dts, lastVideoSourceDts)
            let thresholdSeconds = jumpTicks < 0 ? Self.discontinuityBackwardThresholdSeconds : Self.discontinuityThresholdSeconds
            let thresholdTicks = sourceVideoTbSeconds > 0 ? Int64(thresholdSeconds / sourceVideoTbSeconds) : Int64.max
            if abs(jumpTicks) >= thresholdTicks {
                if isSourceReplay(newDts: packet.pointee.dts, jumpTicks: jumpTicks, firstSeenDts: firstSeenVideoSourceDts,
                                  tbSeconds: sourceVideoTbSeconds, stream: "video") {
                    return .exit(.sourceReplay)
                }
                resetLiveReplayGuardAtSeam(isVideoSeam: true)
                let (newShift, continuationDts) = Self.rebasedVideoShift(
                    srcDts: packet.pointee.dts, lastSrcDts: lastVideoSourceDts,
                    oldShift: videoShiftPts, fallbackDurationPts: videoFallbackDurationPts)
                EngineLog.emitLazy("[HLSSegmentProducer] video timeline rebase (\(isLive ? "live" : "sequential")): jumpTicks=\(jumpTicks) srcDts=\(packet.pointee.dts) lastSrcDts=\(lastVideoSourceDts) oldShift=\(videoShiftPts) newShift=\(newShift) continuationDts=\(continuationDts)", category: .session)
                if packedSideAudioClock != nil {
                    EngineLog.emitLazy("[HLSSegmentProducer] WARNING: live video rebase with a packed-audio synth clock active; synthesized side-audio timestamps do NOT follow the jump, A/V sync is lost from this boundary on", category: .session)
                }
                videoShiftPts = newShift
                audioFollowSeamSinceBound = true
                lastVideoSourceDts = packet.pointee.dts - 1
                if packet.pointee.pts != Int64.min { firstActualVideoPts = packet.pointee.pts }
                lastRawVideoPts = Int64.min
                if isLive { pendingDiscontinuityFlag = true; pendingForceCutFlag = true }
                if let audio = audioConfig {
                    let seamOutAudioTb = av_rescale_q(continuationDts, sourceVideoTimeBase, audio.sourceTimeBase)
                    if let prior = lastIndependentAudioRebase, Date().timeIntervalSince(prior.at) < Self.rebasePairingWindowSeconds {
                        pendingAudioShiftOverride = (seamOutAudioTb, prior.boundarySrcDts, Date())
                        lastIndependentAudioRebase = nil
                    } else {
                        pendingAudioInheritSeamOut = (seamOutAudioTb, Date())
                    }
                }
                onLiveTimelineRebase?(newShift, Double(continuationDts) * sourceVideoTbSeconds)
            }
            return .proceed
        }
        guard isAudio, lastAudioSourceDts != Int64.min, audioShiftPts != Int64.min, let audio = audioConfig else { return .proceed }
        let jumpTicks = SourceTimestampBounds.difference(packet.pointee.dts, lastAudioSourceDts)
        let tb = audio.sourceTimeBase
        let thresholdSeconds = jumpTicks < 0 ? Self.discontinuityBackwardThresholdSeconds : Self.discontinuityThresholdSeconds
        let thresholdTicks = tb.num > 0 ? Int64(thresholdSeconds * Double(tb.den) / Double(tb.num)) : Int64.max
        if abs(jumpTicks) >= thresholdTicks {
            if isSourceReplay(newDts: packet.pointee.dts, jumpTicks: jumpTicks, firstSeenDts: firstSeenAudioSourceDts,
                              tbSeconds: tb.den > 0 ? Double(tb.num) / Double(tb.den) : 0, stream: "audio") {
                return .exit(.sourceReplay)
            }
            resetLiveReplayGuardAtSeam(isVideoSeam: false)
            if pendingAudioShiftOverride != nil {
                EngineLog.emitLazy("[HLSSegmentProducer] audio rebase: discarding stale shift override (new boundary)", category: .session)
                pendingAudioShiftOverride = nil
            }
            let lastOutputDts = SourceTimestampBounds.difference(lastAudioSourceDts, audioShiftPts)
            let measuredShift = SourceTimestampBounds.difference(packet.pointee.dts, SourceTimestampBounds.sum(lastOutputDts, max(audioFallbackDurationPts, 1)))
            var newShift = measuredShift
            var inherited = false
            if let p = pendingAudioInheritSeamOut, Date().timeIntervalSince(p.at) < Self.rebasePairingWindowSeconds {
                let candidate = Self.seamDerivedAudioShift(audioBoundarySrcDts: packet.pointee.dts, seamOutAudioTb: p.seamOutAudioTb)
                if let bridge = audio.bridge {
                    let driftTicks = SourceTimestampBounds.difference(measuredShift, candidate)
                    bridge.noteTimelineJump(deltaSeconds: Double(driftTicks) * (tb.den > 0 ? Double(tb.num) / Double(tb.den) : 0))
                    inherited = true
                } else {
                    let rebased = Self.reanchoredAudioShift(lastOutputDts: lastOutputDts, boundarySrcDts: packet.pointee.dts,
                                                            packetDts: packet.pointee.dts, candidateShift: candidate, timeBase: tb)
                    if rebased.reanchored {
                        newShift = rebased.shift
                        EngineLog.emitLazy("[HLSSegmentProducer] audio rebase inherit re-anchored: candidate=\(candidate) overlap=\(rebased.overlapTicks) ticks exceeds \(rebased.maxOverlapTicks) (implausible reset)", category: .session)
                    } else { newShift = candidate }
                    inherited = true
                }
            } else {
                lastIndependentAudioRebase = (packet.pointee.dts, Date())
            }
            pendingAudioInheritSeamOut = nil
            EngineLog.emitLazy("[HLSSegmentProducer] audio timeline rebase (\(isLive ? "live" : "sequential")): jumpTicks=\(jumpTicks) srcDts=\(packet.pointee.dts) lastSrcDts=\(lastAudioSourceDts) oldShift=\(audioShiftPts) newShift=\(newShift) (\(inherited ? "video-derived" : "independent"))", category: .session)
            audioShiftPts = newShift
            lastAudioSourceDts = packet.pointee.dts - 1
        } else if let ov = pendingAudioShiftOverride {
            pendingAudioShiftOverride = nil
            let derivedShift = Self.seamDerivedAudioShift(audioBoundarySrcDts: ov.boundarySrcDts, seamOutAudioTb: ov.seamOutAudioTb)
            if Date().timeIntervalSince(ov.at) < Self.rebasePairingWindowSeconds {
                if let bridge = audio.bridge {
                    let driftTicks = SourceTimestampBounds.difference(audioShiftPts, derivedShift)
                    bridge.noteTimelineJump(deltaSeconds: Double(driftTicks) * (tb.den > 0 ? Double(tb.num) / Double(tb.den) : 0))
                    EngineLog.emitLazy("[HLSSegmentProducer] audio rebase corrected via bridge jump (drift=\(driftTicks) ticks)", category: .session)
                } else {
                    let lastOutputDts = SourceTimestampBounds.difference(lastAudioSourceDts, audioShiftPts)
                    let rebased = Self.reanchoredAudioShift(lastOutputDts: lastOutputDts, boundarySrcDts: ov.boundarySrcDts,
                                                            packetDts: packet.pointee.dts, candidateShift: derivedShift, timeBase: tb)
                    EngineLog.emitLazy("[HLSSegmentProducer] audio rebase corrected to video-derived shift: old=\(audioShiftPts) new=\(rebased.shift)\(rebased.shift != derivedShift ? " (re-anchored, overlap \(rebased.overlapTicks) ticks)" : "")", category: .session)
                    audioShiftPts = rebased.shift
                    lastAudioSourceDts = packet.pointee.dts - 1
                }
            } else {
                EngineLog.emitLazy("[HLSSegmentProducer] audio rebase: shift override expired unapplied", category: .session)
            }
        }
        return .proceed
    }

    private func clampMonotonicSourceDts(_ packet: UnsafeMutablePointer<AVPacket>, isVideo: Bool, isAudio: Bool) -> Bool {
        let monoGlitchVideoTicks = sourceVideoTbSeconds > 0 ? Int64(0.5 / sourceVideoTbSeconds) : Int64.max
        if isVideo, lastVideoSourceDts != Int64.min, packet.pointee.dts != Int64.min,
           packet.pointee.dts <= lastVideoSourceDts,
           SourceTimestampBounds.difference(lastVideoSourceDts, packet.pointee.dts) <= monoGlitchVideoTicks {
            let original = packet.pointee.dts
            let bumped = SourceTimestampBounds.sum(lastVideoSourceDts, 1)
            if packet.pointee.pts == Int64.min || bumped <= packet.pointee.pts {
                packet.pointee.dts = bumped
                if !loggedFirstDtsBump {
                    loggedFirstDtsBump = true
                    EngineLog.emitLazy("[HLSSegmentProducer] video dts non-monotonic at source: orig=\(original) lastValid=\(lastVideoSourceDts) pts=\(packet.pointee.pts) → bumped to \(bumped)", category: .session)
                }
            } else {
                if !loggedFirstDtsDrop {
                    loggedFirstDtsDrop = true
                    EngineLog.emitLazy("[HLSSegmentProducer] video dts unrecoverable, dropping: orig=\(original) lastValid=\(lastVideoSourceDts) pts=\(packet.pointee.pts)", category: .session)
                }
                return false
            }
        }
        let monoGlitchAudioTicks: Int64 = {
            guard let tb = audioConfig?.sourceTimeBase, tb.num > 0, tb.den > 0 else { return monoGlitchVideoTicks }
            return Int64(0.5 * Double(tb.den) / Double(tb.num))
        }()
        if isAudio, lastAudioSourceDts != Int64.min, packet.pointee.dts != Int64.min,
           packet.pointee.dts <= lastAudioSourceDts,
           SourceTimestampBounds.difference(lastAudioSourceDts, packet.pointee.dts) <= monoGlitchAudioTicks {
            let original = packet.pointee.dts
            packet.pointee.dts = SourceTimestampBounds.sum(lastAudioSourceDts, 1)
            if !loggedFirstAudioDtsBump {
                loggedFirstAudioDtsBump = true
                EngineLog.emitLazy("[HLSSegmentProducer] audio dts non-monotonic at source: orig=\(original) lastValid=\(lastAudioSourceDts) → bumped to \(packet.pointee.dts)", category: .session)
            }
        }
        return true
    }

    private func processVideoGate(_ packet: UnsafeMutablePointer<AVPacket>) -> StageAction {
        if firstActualVideoDts == Int64.min {
            let isKey = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
            let targetSatisfied = Self.videoGateTargetSatisfied(
                pts: packet.pointee.pts, dts: packet.pointee.dts, targetPts: effectiveGateTargetPts,
                reachTicks: isKey && !isLive ? restartGateReachTicks : 0)
            let joinConfig = (liveH264AnnexBJoin && isKey && targetSatisfied) ? extractH264VideoConfig(packet, requireEntryPoint: true) : nil
            let joinGateSatisfied = !liveH264AnnexBJoin || joinConfig != nil
            guard isKey, targetSatisfied, joinGateSatisfied else {
                if isKey {
                    let ts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                    if ts != Int64.min { notePregateDroppedKeyframe(pts: ts) }
                    pregateKeyDropCount += 1
                }
                if !isKey, sourceVideoTbSeconds > 0,
                   Self.boundaryProvenNotRandomAccess(
                       droppedPts: packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts,
                       targetPts: gateProvenEmptyFromPts, sawKeyframeBeforeTarget: lastPregateDroppedKeyframePts != Int64.min,
                       graceTicks: Int64(Self.boundaryProbeGraceSeconds / sourceVideoTbSeconds)),
                   reanchorGateBelowBoundary(reason: "no sync sample covers it") {
                    return .drop
                }
                pregateVideoDropCount += 1
                if pregateVideoDropCount == 1 { pregateWaitStart = Date() }
                if pregateVideoDropCount - lastPregateVideoLog >= Self.pregateLogInterval {
                    lastPregateVideoLog = pregateVideoDropCount
                    let awaiting = (isKey && targetSatisfied && liveH264AnnexBJoin) ? "SPS/PPS + entry-point access unit" : "video keyframe"
                    EngineLog.emitLazy("[HLSSegmentProducer] still waiting for \(awaiting): dropped=\(pregateVideoDropCount) (keyframes=\(pregateKeyDropCount)) lastDts=\(packet.pointee.dts) lastPts=\(packet.pointee.pts) isKey=\(isKey) target=\(effectiveGateTargetPts)\(effectiveGateTargetPts != restartTargetVideoPts ? " (re-aimed from boundary \(restartTargetVideoPts))" : "") baseIndex=\(baseIndex)", category: .session)
                }
                if isLive, let started = pregateWaitStart, Date().timeIntervalSince(started) > Self.liveKeyframeGateTimeoutSeconds {
                    EngineLog.emitLazy("[HLSSegmentProducer] live keyframe gate timed out after \(Int(Self.liveKeyframeGateTimeoutSeconds))s (dropped=\(pregateVideoDropCount), keyframes=\(pregateKeyDropCount)); exiting pump for reopen", category: .session)
                    packetCounters.withLock { $0.starvedVideoDrops = pregateVideoDropCount }
                    return .exit(.keyframeStarvation)
                }
                return .drop
            }
            let kfPts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            if sourceVideoTbSeconds > 0,
               Self.shouldReanchorBeforeOpening(
                   keyframePts: kfPts, boundaryPts: restartTargetVideoPts,
                   toleranceTicks: Self.boundaryOpenToleranceTicks(
                       reorderFrames: videoConfig.codecpar.pointee.video_delay, frameDurationPts: videoFallbackDurationPts,
                       floorTicks: Int64(Self.boundaryOpenToleranceSeconds / sourceVideoTbSeconds), planAxis: planBoundaryAxis),
                   attemptsUsed: gateBackoffAttempts, maxAttempts: Self.gateBackoffStepsSeconds.count),
               reanchorGateBelowBoundary(reason: "its first sync sample presents \(String(format: "%.2f", Double(kfPts &- restartTargetVideoPts) * sourceVideoTbSeconds))s later") {
                return .drop
            }
            if let joinConfig, videoConfig.codecpar.pointee.width == 0 || videoConfig.codecpar.pointee.height == 0 {
                pendingJoinVideoConfig = joinConfig
                EngineLog.emitLazy("[HLSSegmentProducer] live join: reconstructed video config \(joinConfig.width)x\(joinConfig.height) from in-band SPS/PPS (probe codecpar was 0x0)", category: .session)
            }
            firstActualVideoDts = packet.pointee.dts
            markVideoGateOpened()
            firstActualVideoPts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            if isLive, lastLiveSegmentFinalizeAt == nil { stampLiveSegmentFinalize() }
            let pinnedTfdtPts = Self.pinnedFirstTfdtPts(actualFirstDts: firstActualVideoDts, desiredTfdtPts: desiredFirstVideoTfdtPts, planAnchorPts: planAnchorVideoPts)
            videoShiftPts = SourceTimestampBounds.difference(firstActualVideoDts, pinnedTfdtPts)
            if audioWaitForVideo, let audio = audioConfig {
                restartTargetAudioDts = av_rescale_q(firstActualVideoDts, sourceVideoTimeBase, audio.sourceTimeBase)
                audioWaitForVideo = false
            }
            let presShift = Self.presentedShiftPts(actualFirstPts: firstActualVideoPts, desiredTfdtPts: desiredFirstVideoTfdtPts)
            let lead = Self.presentationLeadPts(actualFirstPts: firstActualVideoPts, actualFirstDts: firstActualVideoDts)
            EngineLog.emitLazy(
                "[HLSSegmentProducer] video gate open: actual=\(firstActualVideoDts) anchorPts=\(firstActualVideoPts) target=\(restartTargetVideoPts) "
                + (effectiveGateTargetPts != restartTargetVideoPts ? "reaimedTo=\(effectiveGateTargetPts) " : "")
                + "desired=\(desiredFirstVideoTfdtPts) "
                + (pinnedTfdtPts != desiredFirstVideoTfdtPts ? "pinnedTo=\(pinnedTfdtPts) " : "")
                + "shift=\(videoShiftPts) "
                + (presShift != videoShiftPts ? "presentedShift=\(presShift) " : "")
                + (lead != 0 ? "lead=\(lead) " : "")
                + "videoPID=\(videoStreamIndex) reconstructed=\(pendingJoinVideoConfig != nil)",
                category: .session)
            onVideoShiftKnown?(presShift, desiredFirstVideoTfdtPts, videoShiftPts)
            if let joinConfig { activeMuxerVideoExtradata = joinConfig.extradata }
            return .proceed
        }

        if firstActualVideoPts != Int64.min, packet.pointee.pts != Int64.min, packet.pointee.pts < firstActualVideoPts {
            if !loggedFirstLeadingDrop {
                loggedFirstLeadingDrop = true
                EngineLog.emitLazy("[HLSSegmentProducer] drop pre-keyframe leading B-frame: pts=\(packet.pointee.pts) dts=\(packet.pointee.dts) anchor=\(firstActualVideoPts) (open-GOP RASL)", category: .session)
            }
            return .drop
        }
        if liveH264AnnexBJoin, (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0, !pendingVideoProgramSwitch,
           let incoming = extractH264VideoConfig(packet),
           Self.parameterSetsDiverged(active: activeMuxerVideoExtradata, incoming: incoming.extradata) {
            samePIDReinitCount += 1
            EngineLog.emitLazy("[HLSSegmentProducer] same-PID in-band parameter-set change #\(samePIDReinitCount) on video PID stream=\(videoStreamIndex) (\(incoming.width)x\(incoming.height), \(activeMuxerVideoExtradata?.count ?? 0)->\(incoming.extradata.count) B SPS/PPS); forcing a discontinuity cut + versioned init so the new avcC matches the slices", category: .session)
            pendingDiscontinuityFlag = true; pendingForceCutFlag = true
            pendingVideoProgramSwitch = true; pendingReinitIsAdCreative = false
            pendingAdVideoConfig = incoming; activeMuxerVideoExtradata = incoming.extradata
        }
        if isLive, packet.pointee.pts != Int64.min {
            let rawPts = packet.pointee.pts
            if lastRawVideoPts != Int64.min {
                let deltaSeconds = Double(SourceTimestampBounds.difference(rawPts, lastRawVideoPts)) * sourceVideoTbSeconds
                if abs(deltaSeconds) >= Self.discontinuityThresholdSeconds {
                    pendingDiscontinuityFlag = true; pendingForceCutFlag = true
                    if !loggedFirstDiscontinuity {
                        loggedFirstDiscontinuity = true
                        EngineLog.emitLazy("[HLSSegmentProducer] live PTS discontinuity detected: prevRawPts=\(lastRawVideoPts) rawPts=\(rawPts) delta=\(String(format: "%.2f", deltaSeconds))s (threshold=\(String(format: "%.1f", Self.discontinuityThresholdSeconds))s); next segment will carry #EXT-X-DISCONTINUITY", category: .session)
                    }
                }
            }
            lastRawVideoPts = rawPts
        }
        return .proceed
    }

    private func processAudioGate(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        if audioWaitForVideo {
            pregateAudioDropCount += 1
            if pregateAudioDropCount - lastPregateAudioLog >= Self.pregateLogInterval {
                lastPregateAudioLog = pregateAudioDropCount
                EngineLog.emitLazy("[HLSSegmentProducer] audio waiting for video gate: dropped=\(pregateAudioDropCount) lastDts=\(packet.pointee.dts) baseIndex=\(baseIndex)", category: .session)
            }
            return false
        }
        if restartTargetAudioDts != Int64.min && firstActualAudioDts == Int64.min {
            let meetsTarget = packet.pointee.dts != Int64.min && packet.pointee.dts >= restartTargetAudioDts
            var escape = false
            if isLive, !meetsTarget {
                if audioGateWaitStart == nil { audioGateWaitStart = Date() }
                if let started = audioGateWaitStart, Date().timeIntervalSince(started) > Self.liveAudioGateTimeoutSeconds {
                    EngineLog.emitLazy("[HLSSegmentProducer] live audio gate timed out after \(Int(Self.liveAudioGateTimeoutSeconds))s (dropped=\(pregateAudioDropCount) dts=\(packet.pointee.dts) target=\(restartTargetAudioDts)); accepting current packet", category: .session)
                    escape = packet.pointee.dts != Int64.min
                }
            }
            guard meetsTarget || escape else {
                pregateAudioDropCount += 1
                if pregateAudioDropCount - lastPregateAudioLog >= Self.pregateLogInterval {
                    lastPregateAudioLog = pregateAudioDropCount
                    EngineLog.emitLazy("[HLSSegmentProducer] audio waiting for target dts: dropped=\(pregateAudioDropCount) lastDts=\(packet.pointee.dts) target=\(restartTargetAudioDts) baseIndex=\(baseIndex)", category: .session)
                }
                return false
            }
        }
        if firstActualAudioDts == Int64.min {
            firstActualAudioDts = packet.pointee.dts
            let audioTb = audioConfig?.sourceTimeBase ?? AVRational(num: 1, den: 1000)
            audioShiftPts = av_rescale_q(videoShiftPts, sourceVideoTimeBase, audioTb)
            if restartTargetVideoPts == Int64.min { pendingAudioInheritSeamOut = nil }
            let gapInAudioTb: Int64 = (restartTargetVideoPts == Int64.min || restartTargetAudioDts == Int64.min)
                ? 0 : SourceTimestampBounds.difference(firstActualAudioDts, restartTargetAudioDts)
            let gapMs = audioTb.den > 0 ? Double(gapInAudioTb) * Double(audioTb.num) * 1000.0 / Double(audioTb.den) : 0
            setLastAVGapMs(gapMs)
            EngineLog.emitLazy("[HLSSegmentProducer] audio gate open: actual=\(firstActualAudioDts) target=\(restartTargetAudioDts) desired=\(desiredFirstAudioTfdtPts) shift=\(audioShiftPts) gapMs=\(String(format: "%.1f", gapMs))", category: .session)
            if abs(gapMs) > 50 {
                EngineLog.emitLazy("[HLSSegmentProducer] WARNING: audio gate opened \(String(format: "%.1f", gapMs)) ms after video gate (baseIndex=\(baseIndex)). Audio content for seg-\(baseIndex)'s first video frame is offset from the video by this much, expect A/V drift to be audible.", category: .session)
            }
        }
        return true
    }

    private func applyOutputShift(_ packet: UnsafeMutablePointer<AVPacket>, isVideo: Bool) -> Bool {
        let activeShift = isVideo ? videoShiftPts : audioShiftPts
        if activeShift != Int64.min && activeShift != 0 {
            if packet.pointee.dts != Int64.min { packet.pointee.dts = SourceTimestampBounds.difference(packet.pointee.dts, activeShift) }
            if packet.pointee.pts != Int64.min { packet.pointee.pts = SourceTimestampBounds.difference(packet.pointee.pts, activeShift) }
        }
        if !isVideo, packet.pointee.dts != Int64.min, packet.pointee.dts < 0 {
            droppedLeadingAudioCount += 1
            if droppedLeadingAudioCount == 1 {
                EngineLog.emitLazy("[HLSSegmentProducer] dropping leading audio before the video anchor (out dts=\(packet.pointee.dts)); the output timeline starts at 0", category: .session)
            }
            return false
        }
        return true
    }

    private func routeAndQueueVideoPacket(_ packet: UnsafeMutablePointer<AVPacket>) -> StageAction {
        let sourceMetadata = captureSourceMetadata(packet)
        if !loggedFirstVideoPktInfo {
            loggedFirstVideoPktInfo = true
            EngineLog.emitLazy("[HLSSegmentProducer] first video pkt: dts=\(packet.pointee.dts) pts=\(packet.pointee.pts) duration=\(packet.pointee.duration) size=\(packet.pointee.size) (fallback=\(videoFallbackDurationPts) in srcVideoTb)", category: .session)
        }
        if convertP7Active {
            if let tap = videoPacketTapProvider?() {
                if !startedVideoPacketTap {
                    startedVideoPacketTap = true
                    tap.begin(codecpar: videoCodecparForTap, timeBase: sourceVideoTimeBase, epoch: epoch)
                }
                tap.stash(sourceKey: packet.pointee.pts, packet: packet)
            }
            #if DolbyVisionFelCurves
            let alreadyConverted = felFoldConverted
            #else
            let alreadyConverted = false
            #endif
            if !loggedEnhancementLayerType, !alreadyConverted,
               let elType = DoviRpuConverter.enhancementLayerType(packet, framing: a53NALFraming) {
                loggedEnhancementLayerType = true
                if elType == "FEL" {
                    EngineLog.emitLazy("[HLSSegmentProducer] DV P7 source carries a Full Enhancement Layer (FEL); it is discarded in the P8.1 conversion, so some highlight/detail refinement is lost versus a native P7 player", category: .session)
                }
            }
            if !alreadyConverted, !DoviRpuConverter.convertPacketToProfile81(packet, framing: a53NALFraming), !loggedP7ConversionFailure {
                loggedP7ConversionFailure = true
                EngineLog.emitLazy("[HLSSegmentProducer] DV P7->8.1 conversion failed for a packet; dropped the RPU. Inside a Dolby Vision run the frame carries the previous RPU, else it degrades to the HDR10 base", category: .session)
            }
        }
        if rpuGapFiller?.process(packet, isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0) == .filled, !loggedRPUGapFill {
            loggedRPUGapFill = true
            EngineLog.emitLazy("[HLSSegmentProducer] Dolby Vision frame without an RPU (pts=\(packet.pointee.pts)); carrying the previous RPU onto it and every later gap, or AVPlayer drops the frame and all that reference it", category: .session)
        }

        let isVideoKeyframe = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        if !isLive, let audio = audioConfig, let bridge = audio.bridge {
            let advancesCutter = audioFollowsVideoCut && isVideoKeyframe
                && vodCutter.peekIndex(pts: planBoundaryAxis.timestamp(dts: packet.pointee.dts, pts: packet.pointee.pts), isKeyframe: true) != vodCutter.current
            let lookBehindCuts = pendingVideoPkt != nil && currentMuxer != nil && pendingVideoSegIndex > currentMuxerSegmentIndex
            if advancesCutter || lookBehindCuts, !writeBridgedAudio(bridge.settle(), audio: audio) {
                return .exit(.muxerFailed)
            }
        }
        let thisVideoSeg = isLive
            ? liveVideoSegmentIndex(pts: packet.pointee.pts, dts: packet.pointee.dts, isKeyframe: isVideoKeyframe)
            : vodCutter.index(pts: planBoundaryAxis.timestamp(dts: packet.pointee.dts, pts: packet.pointee.pts), isKeyframe: isVideoKeyframe)
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        if thisVideoSeg != pumpQoSLastSeg || nowNanos >= pumpQoSNextCheckNanos {
            pumpQoSLastSeg = thisVideoSeg
            pumpQoSNextCheckNanos = nowNanos + 1_000_000_000
            measurePumpRelaxationRate(nowNanos: nowNanos, dts: packet.pointee.dts)
            retunePumpQoS()
        }
        let placement = frameGrid?.placePacket(
            pts: packet.pointee.pts, dts: packet.pointee.dts, shift: videoShiftPts,
            segment: max(thisVideoSeg, currentMuxerSegmentIndex), retimer: pulldownRetimer)

        if let prev = pendingVideoPkt {
            let prevSeg = pendingVideoSegIndex
            if onSequentialSegmentFinalized != nil, prev.pointee.dts != Int64.min, sourceVideoTbSeconds > 0 {
                lastMuxedItemAxisSeconds = Double(prev.pointee.dts) * sourceVideoTbSeconds
            }
            recordVODSegmentLedger(prev: prev, prevSeg: prevSeg)
            if let muxer = ensureMuxer(forSegmentIndex: prevSeg) {
                if !isLive, (prev.pointee.flags & AV_PKT_FLAG_KEY) != 0 {
                    let openIdx = muxer.currentSegmentIndex
                    if firstSyncItemPtsBySegment[openIdx] == nil {
                        firstSyncItemPtsBySegment[openIdx] = planBoundaryAxis.timestamp(dts: prev.pointee.dts, pts: prev.pointee.pts)
                    }
                }
                finalizeAndWriteVideo(prev, nextDts: packet.pointee.dts, nextWrittenDts: placement?.dts,
                                      muxer: muxer, sourceMetadata: pendingVideoMetadata)
                bumpPacketsWritten()
            } else {
                var pkt: UnsafeMutablePointer<AVPacket>? = prev
                trackedPacketFree(&pkt)
                pendingVideoPkt = nil
                return .exit(.muxerFailed)
            }
        }
        pendingVideoPkt = packet
        pendingVideoPlacement = placement
        pendingVideoMetadata = sourceMetadata
        pendingVideoSegIndex = thisVideoSeg
        return .consumed
    }

    private func recordVODSegmentLedger(prev: UnsafeMutablePointer<AVPacket>, prevSeg: Int) {
        guard !isLive, prevSeg != vodLedgerLastRoutedSeg, prev.pointee.dts != Int64.min, sourceVideoTbSeconds > 0 else { return }
        vodLedgerLastRoutedSeg = prevSeg
        let shiftTicks = videoShiftPts == Int64.min ? 0 : videoShiftPts
        let outDts = prev.pointee.dts
        let tb = sourceVideoTbSeconds
        if onSequentialSegmentFinalized != nil {
            let startSec = Double(outDts) * tb
            vodSegmentStartByIndex[prevSeg] = startSec
            if lastSeqLedgerSeg != Int.min, lastSeqLedgerSeg < prevSeg,
               let priorStart = vodSegmentStartByIndex[lastSeqLedgerSeg], startSec > priorStart {
                vodSegmentStartByIndex.removeValue(forKey: lastSeqLedgerSeg)
                noteSequentialDurationKnown(index: lastSeqLedgerSeg, duration: startSec - priorStart)
                for hole in (lastSeqLedgerSeg + 1)..<prevSeg { emitSequentialReport(index: hole, duration: 0) }
            }
            lastSeqLedgerSeg = prevSeg
        }
        let srcDts = outDts &+ shiftTicks
        let localI = prevSeg - baseIndex
        let planSrc: Int64? = (localI >= 0 && localI < segmentBoundaries.count) ? segmentBoundaries[localI] : nil
        EngineLog.emitLazy(
            "[HLSSegmentProducer] #65 ledger seg-\(prevSeg) base=\(baseIndex) "
            + "itemAxis=\(String(format: "%.3f", Double(outDts) * tb))s "
            + "sourceStart=\(String(format: "%.3f", Double(srcDts) * tb))s "
            + (planSrc.map { "planSource=\(String(format: "%.3f", Double($0) * tb))s drift=\(String(format: "%.3f", Double(srcDts &- $0) * tb))s " }
               ?? "planSource=n/a drift=n/a ")
            + "shift=\(String(format: "%.3f", Double(shiftTicks) * tb))s",
            category: .session)
    }

    private func routeAndQueueAudioPacket(_ packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig, packetsRead: Int) -> StageAction {
        if let bridge = audio.bridge {
            let flacPackets: [UnsafeMutablePointer<AVPacket>]
            do { flacPackets = try bridge.feed(packet: packet) } catch {
                EngineLog.emitLazy("[HLSSegmentProducer] audio bridge.feed failed at pkt#\(packetsRead): \(error)", category: .session)
                return .drop
            }
            if !writeBridgedAudio(flacPackets, audio: audio) { return .exit(.muxerFailed) }
            if !isLive { noteBridgeFilledGaps(bridge) }
            return .drop
        }
        if audio.stripAacAdts { Self.stripADTSHeader(packet) }
        let thisAudioSeg: Int = isLive ? liveCurrentSegmentIndex : (audioFollowsVideoCut ? vodCutter.current : 0)
        if let prev = pendingAudioPkt {
            let prevSeg = streamCopyAudioSegmentIndex(prev, audio: audio)
            if let muxer = ensureMuxer(forSegmentIndex: prevSeg) {
                finalizeAndWriteAudio(prev, nextDts: packet.pointee.dts, audio: audio, muxer: muxer)
            } else {
                var pkt: UnsafeMutablePointer<AVPacket>? = prev
                trackedPacketFree(&pkt)
                pendingAudioPkt = nil
                return .exit(.muxerFailed)
            }
        }
        pendingAudioPkt = packet
        if isLive || audioFollowsVideoCut { pendingAudioSegIndex = thisAudioSeg }
        return .consumed
    }

    private func unwindPumpLoop(exitReason initialReason: PumpExitReason, packetsRead: Int, lastError: Int32, pumpStart: DispatchTime) {
        var exitReason = initialReason
        restorePumpQoSForUnwind()
        stopNoCutWatchdog()

        if noCutWatchdog?.hasLatchedExit == true {
            if case .stopRequested = exitReason {} else { exitReason = .segmentStall }
        }
        if case .eof = exitReason, checkShouldStop() { exitReason = .stopRequested }
        if case .muxerFailed = exitReason {
            stateLock.lock()
            let stopped = shouldStop, wedged = _backpressureWedgeBroken
            stateLock.unlock()
            if stopped { exitReason = .stopRequested }
            else if wedged { exitReason = .backpressureWedge }
        }
        if case .muxerFailed = exitReason, cutDeferredAwaitingAudioSampleEntry, let prime = scanForAudioMoovPrimeFrame() {
            stateLock.lock(); _capturedAudioMoovPrimeFrame = prime; stateLock.unlock()
            exitReason = .needsAudioSampleEntryPrime
        }

        freeReplayPackets()
        freeMergeLookaheads()
        transcodeStage?.close(); transcodeStage = nil
        if let joiner = fieldJoiner {
            if joiner.pairsJoined > 0 || joiner.unpairedFields > 0 {
                EngineLog.emitLazy("[HLSSegmentProducer] AE#1070 field pairs joined=\(joiner.pairsJoined) unpaired=\(joiner.unpairedFields)", category: .session)
            }
            joiner.reset()
        }
        #if DolbyVisionFelCurves
        felLookahead?.reset()
        #endif
        freeUnreplayedPregateAudio()

        if case .eof = exitReason, let audio = audioConfig, let bridge = audio.bridge {
            _ = writeBridgedAudio(bridge.settle(), audio: audio)
        }
        if let prev = pendingVideoPkt {
            if let muxer = ensureMuxer(forSegmentIndex: pendingVideoSegIndex) {
                finalizeAndWriteVideo(prev, nextDts: nil, muxer: muxer, sourceMetadata: pendingVideoMetadata)
                bumpPacketsWritten()
            } else {
                var pkt: UnsafeMutablePointer<AVPacket>? = prev; trackedPacketFree(&pkt)
            }
            pendingVideoPkt = nil
        }
        if let prev = pendingAudioPkt, let audio = audioConfig {
            if let muxer = ensureMuxer(forSegmentIndex: streamCopyAudioSegmentIndex(prev, audio: audio)) {
                finalizeAndWriteAudio(prev, nextDts: nil, audio: audio, muxer: muxer)
            } else {
                var pkt: UnsafeMutablePointer<AVPacket>? = prev; trackedPacketFree(&pkt)
            }
            pendingAudioPkt = nil
        }
        if case .eof = exitReason, let audio = audioConfig, let bridge = audio.bridge {
            for fp in bridge.flush() {
                if let muxer = ensureMuxer(forSegmentIndex: bridgedAudioSegmentIndex(fp, audio: audio)) {
                    fp.pointee.stream_index = muxer.audioOutputStreamIndex
                    av_packet_rescale_ts(fp, audio.inputTimeBase, muxer.muxerAudioTimeBase)
                    _ = muxer.writePacket(fp)
                }
                var fpVar: UnsafeMutablePointer<AVPacket>? = fp; trackedPacketFree(&fpVar)
            }
        }
        if case .eof = exitReason, !isLive, let audio = audioConfig { padAudioTailToVideoEnd(audio: audio) }
        if Self.shouldAdoptTeardownSegment(exitReason: exitReason, isLive: isLive) { finalizeSessionMuxerAndAdopt() }
        else { discardSessionMuxer() }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - pumpStart.uptimeNanoseconds) / 1_000_000
        EngineLog.emitLazy(
            "[HLSSegmentProducer] pump finished: reason=\(exitReason) packetsRead=\(packetsRead) packetsWritten=\(packetsWrittenCount) lastError=\(lastError) elapsed=\(String(format: "%.0f", elapsedMs))ms cacheCount=\(cache.count)"
            + ((rpuGapFiller?.filledCount ?? 0) > 0 ? " rpuGapFills=\(rpuGapFiller!.filledCount)" : "")
            + (frameGrid.map { " frameGrid=1/\($0.outputTimeBase.den)x\($0.frameTicks) onGrid=\(griddedVideoPackets) offGrid=\(offGridVideoPackets)\(pulldownRetimer == nil ? "" : " pulldownRetimed=\(retimedVideoPackets)")" } ?? ""),
            category: .session)

        finishCondition.lock(); didFinishFlag = true; finishCondition.broadcast(); finishCondition.unlock()
        stopNoCutWatchdog()
        onPumpFinished?(exitReason)
    }

    // MARK: - Audio Hole Filling, Tail Padding & Packet Writing

    private func writeBridgedAudio(_ packets: [UnsafeMutablePointer<AVPacket>], audio: AudioConfig) -> Bool {
        var muxerGone = false
        for fp in packets {
            var fpVar: UnsafeMutablePointer<AVPacket>? = fp
            defer { trackedPacketFree(&fpVar) }
            if muxerGone { continue }
            guard let muxer = ensureMuxer(forSegmentIndex: bridgedAudioSegmentIndex(fp, audio: audio)) else {
                muxerGone = true; continue
            }
            fp.pointee.stream_index = muxer.audioOutputStreamIndex
            av_packet_rescale_ts(fp, audio.inputTimeBase, muxer.muxerAudioTimeBase)
            let prime = copyAudioPrimeCandidate(fp)
            if muxer.writePacket(fp).rc >= 0, let prime { audioMoovPrimeFrame = prime }
        }
        return !muxerGone
    }

    private func padAudioTailToVideoEnd(audio: AudioConfig) {
        guard let muxer = currentMuxer, muxer.writtenVideoEndPts != Int64.min, muxer.segmentVideoStartPts != Int64.min else { return }
        let videoTb = muxer.muxerVideoTimeBase, audioTb = muxer.muxerAudioTimeBase
        guard videoTb.den > 0, audioTb.den > 0 else { return }
        let videoEnd = Double(muxer.writtenVideoEndPts) * av_q2d(videoTb)
        let segmentStart = Double(muxer.segmentVideoStartPts) * av_q2d(videoTb)
        let audioEnd = muxer.writtenAudioEndPts == Int64.min ? nil : Double(muxer.writtenAudioEndPts) * av_q2d(audioTb)
        guard let span = AudioTailPadding.span(videoEnd: videoEnd, audioEnd: audioEnd, segmentStart: segmentStart) else { return }
        let describe = "audio ends at \(audioEnd.map { String(format: "%.3f", $0) } ?? "-")s, video at \(String(format: "%.3f", videoEnd))s, segment from \(String(format: "%.3f", segmentStart))s"
        if audio.bridge?.soundSampleEntryOverride != nil {
            EngineLog.emitLazy("[HLSSegmentProducer] AE#847 audio tail not padded (\(describe)): the track is a stand-in for its real codec", category: .session)
            return
        }
        let startTicks = Int64((span.start / av_q2d(audioTb)).rounded(.up))
        let endTicks = Int64((span.end / av_q2d(audioTb)).rounded(.down))
        var written = 0
        switch AudioTailPadding.streamSilence(codecpar: audio.codecpar, startTicks: startTicks, endTicks: endTicks, timeBase: audioTb, write: { packet in
            packet.pointee.stream_index = muxer.audioOutputStreamIndex
            if muxer.writePacket(packet).rc >= 0 { written += 1 }
            var pkt: UnsafeMutablePointer<AVPacket>? = packet; trackedPacketFree(&pkt)
        }) {
        case .unavailable(let reason):
            EngineLog.emitLazy("[HLSSegmentProducer] AE#847 audio tail not padded (\(describe)): \(reason)", category: .session)
        case .streamed(let encoder, _):
            EngineLog.emitLazy("[HLSSegmentProducer] AE#847 audio tail padded with \(written) silent \(encoder) frame(s) from \(String(format: "%.3f", span.start))s (\(describe))\(span.capped ? ", capped at \(Int(AudioTailPadding.maxFillSeconds))s" : "")", category: .session)
        }
    }

    private func fillAudioHole(before packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig, muxer: MP4SegmentMuxer) {
        let audioTb = muxer.muxerAudioTimeBase
        guard audioTb.den > 0, muxer.writtenAudioEndPts != Int64.min, packet.pointee.dts != Int64.min,
              let span = Self.audioHoleSpan(writtenEnd: muxer.writtenAudioEndPts, nextDts: packet.pointee.dts, timeBase: audioTb) else { return }
        let from = Double(span.start) * av_q2d(audioTb), to = Double(span.end) * av_q2d(audioTb)
        var written = 0
        let outcome = AudioTailPadding.streamSilence(codecpar: audio.codecpar, startTicks: span.start, endTicks: span.end, timeBase: audioTb, write: { silent in
            silent.pointee.stream_index = muxer.audioOutputStreamIndex
            if muxer.writePacket(silent).rc >= 0 { written += 1 }
            var pkt: UnsafeMutablePointer<AVPacket>? = silent; trackedPacketFree(&pkt)
        })
        unconfirmedAudioHoles.append((from, to))
        switch outcome {
        case .unavailable(let reason):
            guard !loggedUnfillableAudioHole else { break }
            loggedUnfillableAudioHole = true
            EngineLog.emitLazy("[HLSSegmentProducer] audio hole \(String(format: "%.3f", from))-\(String(format: "%.3f", to))s not filled: \(reason) (later holes of this run not logged)", category: .session)
        case .streamed(let encoder, _):
            EngineLog.emitLazy("[HLSSegmentProducer] audio hole \(String(format: "%.3f", from))-\(String(format: "%.3f", to))s filled with \(written) silent \(encoder) frame(s)", category: .session)
        }
    }

    private func noteBridgeFilledGaps(_ bridge: any AudioTranscodingBridge) {
        guard let muxer = currentMuxer else { return }
        for gap in bridge.takeFilledGaps() { unconfirmedAudioHoles.append((gap.from, gap.to)) }
        settleAudioHoles(muxer: muxer)
    }

    private func settleAudioHoles(muxer: MP4SegmentMuxer) {
        guard !unconfirmedAudioHoles.isEmpty else { return }
        let video = Self.videoEvidence(muxer)
        unconfirmedAudioHoles.removeAll { hole -> Bool in
            switch Self.audioHoleVerdict(from: hole.from, to: hole.to, videoGaps: video.gaps, videoReached: video.reached, settled: true) {
            case .damage:
                onAudioHole?(hole.from, hole.to)
                return true
            case .intact:
                EngineLog.emitLazy("[HLSSegmentProducer] audio hole \(String(format: "%.3f", hole.from))-\(String(format: "%.3f", hole.to))s: the video played through it, no skip", category: .session)
                return true
            case .undecided:
                return false
            }
        }
    }

    private static func videoEvidence(_ muxer: MP4SegmentMuxer) -> (gaps: [(Double, Double)], reached: Double?) {
        let tb = av_q2d(muxer.muxerVideoTimeBase)
        guard tb > 0 else { return ([], nil) }
        let gaps = muxer.recentVideoGaps.map { (Double($0.start) * tb, Double($0.end) * tb) }
        let latest = muxer.writtenVideoLatestStartPts
        return (gaps, latest == Int64.min ? nil : Double(latest) * tb)
    }

    private static func codecFrameDuration(_ audio: AudioConfig) -> Int64? {
        let rate = audio.codecpar.pointee.sample_rate, size = audio.codecpar.pointee.frame_size
        guard rate > 0, size > 0, audio.inputTimeBase.num > 0, audio.inputTimeBase.den > 0 else { return nil }
        let ticks = av_rescale_q(Int64(size), AVRational(num: 1, den: rate), audio.inputTimeBase)
        return ticks > 0 ? ticks : nil
    }

    private func streamCopyAudioSegmentIndex(_ packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig) -> Int {
        if isLive || audioFollowsVideoCut { return pendingAudioSegIndex }
        return segmentIndex(forSourcePts: av_rescale_q(packet.pointee.pts, audio.inputTimeBase, sourceVideoTimeBase))
    }

    private func bridgedAudioSegmentIndex(_ packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig) -> Int {
        if isLive { return liveCurrentSegmentIndex }
        if audioFollowsVideoCut { return vodCutter.current }
        return segmentIndex(forSourcePts: av_rescale_q(packet.pointee.pts, audio.inputTimeBase, sourceVideoTimeBase))
    }

    // MARK: - Single-Pass Video Finalize & Audio Finalize

    private func captureSourceMetadata(_ packet: UnsafeMutablePointer<AVPacket>) -> VideoPacketMetadata? {
        let sourceRPU = VideoPacketMetadataExtract.takeSourceRPU(packet)
        guard videoPacketMetadataObserverProvider?() != nil, packet.pointee.pts != Int64.min else { return nil }
        let codecID = videoConfig.codecpar.pointee.codec_id
        let doviRPU: Data?
        switch sourceRPU {
        case .foldedUnread where packetsArriveFolded: return nil
        case .kept(let kept): doviRPU = kept
        case .untouched, .foldedUnread:
            doviRPU = VideoPacketMetadataExtract.doviRPU(packet, codecID: codecID, framing: a53NALFraming)
        }
        return VideoPacketMetadata(
            sourceSeconds: Double(Self.foldingShiftBack(packet.pointee.pts, shift: videoShiftPts)) * sourceVideoTbSeconds,
            isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
            doviRPU: doviRPU,
            hdr10Plus: shouldScanHDR10Plus
                ? HDR10PlusMetadataScan.coreMediaPayload(packet, codecID: codecID, framing: a53NALFraming) : nil,
            epoch: epoch)
    }

    private func finalizeAndWriteVideo(
        _ packet: UnsafeMutablePointer<AVPacket>, nextDts: Int64?, nextWrittenDts: Int64? = nil,
        muxer: MP4SegmentMuxer, sourceMetadata: VideoPacketMetadata?
    ) {
        muxer.nextVideoSampleDeclaresHold = Self.declaresHold(
            existingDuration: packet.pointee.duration, dts: packet.pointee.dts, nextDts: nextDts, timeBase: sourceVideoTimeBase)
        packet.pointee.duration = Self.resolveVideoSampleDuration(
            existingDuration: packet.pointee.duration, dts: packet.pointee.dts, nextDts: nextDts,
            fallback: videoFallbackDurationPts, capTicks: videoSampleDurationCapTicks)
        packet.pointee.stream_index = muxer.videoOutputStreamIndex

        // Single-pass length-prefixed NAL inspection shared with `MP4SegmentMuxer.writePacket`.
        let videoCodec = videoConfig.codecpar.pointee.codec_id
        let strippedThisCodec = stripsHDR10Plus && (videoCodec == AV_CODEC_ID_HEVC || videoCodec == AV_CODEC_ID_H264)
        var nalSummary: PacketNALPass.Summary?
        var trustedLPSummary = false
        if let spec = muxer.videoNALInspectionSpec, let data = packet.pointee.data, packet.pointee.size > 0 {
            let count = Int(packet.pointee.size)
            let summary = PacketNALPass.inspectLengthPrefixed(
                UnsafeRawBufferPointer(start: data, count: count),
                lengthPrefixSize: spec.lengthPrefixSize, isHEVC: spec.isHEVC, framingConfirmed: spec.framingConfirmed)
            nalSummary = summary
            if case .lengthPrefixed(let width) = a53NALFraming, width == spec.lengthPrefixSize,
               count >= width, summary.walkedComplete {
                trustedLPSummary = true
            }
        }
        let packetMayHaveHDR10Plus = !trustedLPSummary || (nalSummary?.hasHDR10PlusSEI ?? true)
        let packetMayHaveA53 = !trustedLPSummary || (nalSummary?.hasA53SEI ?? true)
        let hasSideData = packet.pointee.side_data_elems > 0

        if strippedThisCodec, packetMayHaveHDR10Plus || hasSideData {
            if HDR10PlusMetadataScan.stripHDR10Plus(packet, codecID: videoCodec, framing: a53NALFraming) > 0 {
                nalSummary = nil
            }
        }
        if !hdr10PlusDetected, !strippedThisCodec, (shouldScanHDR10Plus && packetMayHaveHDR10Plus) || hasSideData,
           HDR10PlusMetadataScan.packetCarriesHDR10Plus(packet, codecParameters: videoConfig.codecpar, framing: a53NALFraming) {
            hdr10PlusDetected = true
            onFirstHDR10PlusDetected?()
        }
        if packetMayHaveA53, let kind = a53CodecKind, let observe = a53CaptionObserver,
           let data = packet.pointee.data, packet.pointee.pts != Int64.min {
            let size = Int(packet.pointee.size)
            if trustedLPSummary || A53SEIParser.mayContainA53(data, size, codec: kind, framing: a53NALFraming) {
                let extracted = A53SEIParser.triplets(in: data, size: size, codec: kind, framing: a53NALFraming)
                if !extracted.isEmpty {
                    observe(extracted, Self.foldingShiftBack(packet.pointee.pts, shift: videoShiftPts),
                            Self.foldingShiftBack(packet.pointee.dts, shift: videoShiftPts), sourceVideoTimeBase)
                }
            }
        }

        let frameObserver = nativeVideoFrameTimeObserverProvider?()
        let frameSourcePts = frameObserver == nil ? Int64.min : Self.foldingShiftBack(packet.pointee.pts, shift: videoShiftPts)
        let frameIsKeyframe = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        let frameSegmentIndex = currentMuxerSegmentIndex
        let tapSourceKey = packet.pointee.pts
        let tapForWrite = convertP7Active ? videoPacketTapProvider?() : nil

        let sourceDuration = packet.pointee.duration
        av_packet_rescale_ts(packet, sourceVideoTimeBase, muxer.muxerVideoTimeBase)
        if let grid = frameGrid, muxer.muxerVideoTimeBase.den == grid.outputTimeBase.den, let placement = pendingVideoPlacement {
            if let pts = placement.pts {
                packet.pointee.pts = pts; packet.pointee.dts = placement.dts
                if placement.retimed { packet.pointee.duration = grid.frameTicks; retimedVideoPackets += 1 }
                else { packet.pointee.duration = grid.placedDuration(sourceDuration); griddedVideoPackets += 1 }
            } else { offGridVideoPackets += 1 }
            let timing = grid.writeTiming(dts: packet.pointee.dts, duration: packet.pointee.duration,
                                          previousEndDts: muxer.writtenVideoEndDts, nextWrittenDts: nextWrittenDts,
                                          capTicks: videoSampleDurationCapTicks)
            packet.pointee.dts = timing.dts; packet.pointee.duration = timing.duration
        }
        let write = muxer.writePacket(packet, nalSummary: nalSummary)
        if write.rc < 0, !loggedVideoWriteFailure {
            loggedVideoWriteFailure = true
            EngineLog.emitLazy("[HLSSegmentProducer] #369 video packet write failed rc=\(write.rc) dts=\(packet.pointee.dts) duration=\(packet.pointee.duration) (muxer TB; first occurrence only)", category: .session)
        }
        let written = write.written
        if write.rc >= 0, let sourceMetadata, let observeMetadata = videoPacketMetadataObserverProvider?() {
            observeMetadata(sourceMetadata)
        }
        if let tapForWrite, write.rc >= 0, let item = Self.cmTime(ticks: written.pts, timeBase: muxer.muxerVideoTimeBase) {
            let decode = Self.cmTime(ticks: written.dts, timeBase: muxer.muxerVideoTimeBase) ?? item
            tapForWrite.commit(sourceKey: tapSourceKey, item: item, decode: decode, epoch: epoch, isKeyframe: frameIsKeyframe)
        }
        if let frameObserver,
           let source = Self.cmTime(ticks: frameSourcePts, timeBase: sourceVideoTimeBase),
           let item = Self.cmTime(ticks: written.pts, timeBase: muxer.muxerVideoTimeBase) {
            frameObserver(NativeVideoFrameTime(source: source, item: item, segmentIndex: frameSegmentIndex,
                                               isKeyframe: frameIsKeyframe, epoch: epoch))
        }
        var pkt: UnsafeMutablePointer<AVPacket>? = packet
        trackedPacketFree(&pkt)
    }

    private static func stripADTSHeader(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard let data = packet.pointee.data, packet.pointee.size >= 7,
              data[0] == 0xFF, (data[1] & 0xF0) == 0xF0 else { return }
        let headerLen: Int32 = (data[1] & 0x01) != 0 ? 7 : 9
        guard packet.pointee.size > headerLen else { return }
        packet.pointee.data = data.advanced(by: Int(headerLen))
        packet.pointee.size -= headerLen
    }

    private func copyAudioPrimeCandidate(_ packet: UnsafeMutablePointer<AVPacket>) -> [UInt8]? {
        guard capturesAudioPrimeFrames, let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        return [UInt8](UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
    }

    private func finalizeAndWriteAudio(_ packet: UnsafeMutablePointer<AVPacket>, nextDts: Int64?,
                                       audio: AudioConfig, muxer: MP4SegmentMuxer) {
        if packet.pointee.duration <= 0 {
            if let next = nextDts {
                let inferred = SourceTimestampBounds.difference(next, packet.pointee.dts)
                let frame = isLive ? nil : (Self.codecFrameDuration(audio) ?? (audioFallbackDurationPts > 0 ? audioFallbackDurationPts : nil))
                if let frame, Double(inferred) * av_q2d(audio.inputTimeBase) >= Self.audioHoleThresholdSeconds {
                    packet.pointee.duration = frame
                } else {
                    packet.pointee.duration = inferred > 0 ? inferred : audioFallbackDurationPts
                }
            } else {
                packet.pointee.duration = audioFallbackDurationPts
            }
        }
        packet.pointee.stream_index = muxer.audioOutputStreamIndex
        av_packet_rescale_ts(packet, audio.inputTimeBase, muxer.muxerAudioTimeBase)
        if !isLive {
            fillAudioHole(before: packet, audio: audio, muxer: muxer)
            settleAudioHoles(muxer: muxer)
        }
        let prime = copyAudioPrimeCandidate(packet)
        let corrupt = (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0
        if muxer.writePacket(packet).rc >= 0, let prime {
            audioMoovPrimeFrame = prime
            noteMuxedAudioLayout(prime, corrupt: corrupt)
            if !corrupt { jocObjectsProbe?.feed(prime) }
        }
        var pkt: UnsafeMutablePointer<AVPacket>? = packet
        trackedPacketFree(&pkt)
    }
}

// MARK: - Dual-Source Merge Ordering & Seam Epochs

struct DualSourceSeamEpochs {
    enum Source { case main, side }
    static let backwardJumpMicros: Int64 = 1_000_000
    static let forwardJumpMicros: Int64 = 60_000_000
    static let maxLagMicros: Int64 = 10_000_000

    private(set) var mainEpoch = 0
    private(set) var sideEpoch = 0
    private var mainLast: Int64?
    private var sideLast: Int64?
    private var lagStart: Int64?
    private var mainRunStart: Int64?
    private var sideRunStart: Int64?

    mutating func observe(_ source: Source, micros: Int64) {
        guard micros != Int64.min else { return }
        let last = source == .main ? mainLast : sideLast
        var epoch = source == .main ? mainEpoch : sideEpoch
        let other = source == .main ? sideEpoch : mainEpoch
        var newRun = last == nil
        if let last, micros < last - Self.backwardJumpMicros || micros > last + Self.forwardJumpMicros {
            epoch += 1; newRun = true
            if epoch > other { lagStart = source == .main ? sideLast : mainLast }
        } else if epoch < other, let start = lagStart, micros - start > Self.maxLagMicros {
            epoch = other; newRun = true
        }
        if epoch == other { lagStart = nil }
        if source == .main {
            mainEpoch = epoch; mainLast = micros; if newRun { mainRunStart = micros }
        } else {
            sideEpoch = epoch; sideLast = micros; if newRun { sideRunStart = micros }
        }
    }

    var sideOffsetMicros: Int64 {
        guard mainEpoch == sideEpoch, let main = mainRunStart, let side = sideRunStart else { return 0 }
        let distance = side - main
        return abs(distance) > Self.forwardJumpMicros ? distance : 0
    }

    func sideFirst(mainMicros: Int64, sideMicros: Int64) -> Bool? {
        if mainEpoch != sideEpoch { return sideEpoch < mainEpoch }
        let offset = sideOffsetMicros
        guard offset != 0, mainMicros != Int64.min, sideMicros != Int64.min else { return nil }
        return sideMicros - offset < mainMicros
    }
}

enum DualSourceMergeOrder {
    static func sideFirst(mainTicks: Int64, mainTimeBase: AVRational, sideTicks: Int64, sideTimeBase: AVRational) -> Bool {
        if sideTicks == Int64.min { return true }
        if mainTicks == Int64.min { return false }
        let micro = AVRational(num: 1, den: 1_000_000)
        return av_rescale_q(sideTicks, sideTimeBase, micro) < av_rescale_q(mainTicks, mainTimeBase, micro)
    }
}

// MARK: - Live Recording (AE#560)

extension HLSSegmentProducer: LiveRecordingHost {
    func recordingStreamDescriptors() -> [RecordingStreamDescriptor] {
        var out: [RecordingStreamDescriptor] = []
        let videoIndex = demuxer.videoStreamIndex
        if videoIndex >= 0, let stream = demuxer.stream(at: videoIndex) {
            out.append(RecordingStreamDescriptor(
                sourceStreamIndex: videoIndex, timeBaseNum: stream.pointee.time_base.num,
                timeBaseDen: stream.pointee.time_base.den, codecParameters: stream.pointee.codecpar, isVideo: true))
        }
        let audioSource = sideAudioDemuxer ?? demuxer
        let audioIndex = audioSource.audioStreamIndex
        if audioIndex >= 0, let stream = audioSource.stream(at: audioIndex) {
            if audioIndex == videoIndex, sideAudioDemuxer != nil {
                EngineLog.emitLazy("[HLSSegmentProducer] recording refused: the side audio demuxer reuses source stream index \(audioIndex), which the video stream already holds", category: .session)
                return []
            }
            out.append(RecordingStreamDescriptor(
                sourceStreamIndex: audioIndex, timeBaseNum: stream.pointee.time_base.num,
                timeBaseDen: stream.pointee.time_base.den, codecParameters: stream.pointee.codecpar, isVideo: false))
        }
        return out
    }

    func setRecordingSink(_ sink: LiveRecordingSink?) { recordingSinkBox.withLockUnchecked { $0 = sink } }

    func tapForRecording(_ packet: UnsafeMutablePointer<AVPacket>) {
        let sink = recordingSinkBox.withLockUnchecked { $0 }
        guard let sink, let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        sink.accept(packetBytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)),
                    sourceStreamIndex: packet.pointee.stream_index, pts: packet.pointee.pts,
                    dts: packet.pointee.dts, duration: packet.pointee.duration,
                    isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)
    }
}
