import Foundation
import os

// MARK: - Rendition metadata

struct AudioRenditionChoice: Sendable, Equatable { let trackID: Int; let language: String?; let name: String; let channels: Int }
struct NativeSubtitleRenditionInfo: Sendable, Equatable { let language: String?; let name: String; let isForced: Bool; var isHearingImpaired: Bool = false }

// MARK: - Live window sizing

/// Single source of truth for sliding live window size across playlist firstVisible and cache eviction.
struct LiveWindowSizing {
    static let liveOnlyFloorSeconds: Double = 60, edgeCushionWindowMarginSeconds: Double = 15
    static let minSafeSegments = 8, maxWindowSegments = 900
    let targetSegmentDurationSeconds: Double, dvrWindowSeconds: Double?
    var retentionBudgetBytes: Int = 0, edgeCushionSeconds: Double? = nil

    func windowSegmentCount(observedSegmentDurationSeconds: Double?, observedSegmentBytes: Int? = nil) -> Int {
        let asked = requestedSegmentCount(observedSegmentDurationSeconds: observedSegmentDurationSeconds)
        let affordable = Self.affordableSegments(retentionBudgetBytes: retentionBudgetBytes, observedSegmentBytes: observedSegmentBytes)
        return max(Self.minSafeSegments, min(asked, affordable, Self.maxWindowSegments))
    }

    func requestedSegmentCount(observedSegmentDurationSeconds: Double?) -> Int {
        let effective = max(Self.effectiveWindowSeconds(dvrWindowSeconds),
                            edgeCushionSeconds.map { $0 + Self.edgeCushionWindowMarginSeconds } ?? 0)
        return Int(ceil(effective / max(max(0.5, targetSegmentDurationSeconds), observedSegmentDurationSeconds ?? 0)))
    }

    static func effectiveWindowSeconds(_ dvrWindowSeconds: Double?) -> Double {
        guard let window = dvrWindowSeconds, !window.isNaN else { return liveOnlyFloorSeconds }
        return min(max(window, 0), Double(LiveEdgePolicy.maxCoveredWholeSeconds))
    }

    static func affordableSegments(retentionBudgetBytes: Int, observedSegmentBytes: Int?) -> Int {
        guard retentionBudgetBytes > 0, let bytes = observedSegmentBytes, bytes > 0 else { return .max }
        return retentionBudgetBytes / bytes
    }

    var windowSegmentCount: Int { windowSegmentCount(observedSegmentDurationSeconds: nil) }
}

// MARK: - Live-edge holdback policy

/// Couples served `#EXT-X-TARGETDURATION` / `HOLD-BACK` to the startup cushion and outage close policy.
enum LiveEdgePolicy {
    static let minStartupSegments = 2, maxCoveredWholeSeconds = 86_400
    static let boundedStartFloorArmed = ProcessInfo.processInfo.environment["AETHER_BOUNDED_START_FLOOR"] == "1"
    static let firstServeLatchAllArmed = ProcessInfo.processInfo.environment["AETHER_FIRST_SERVE_LATCH_ALL"] != "0"
    static let unchangedPlaylistPatienceMultiplier: Double = 1.5, sourceCadenceJitterMargin: Double = 1.25
    static let outageCloseDepthReserveMultiplier: Double = 1.0, upstreamSegmentSealCeilingSeconds: Double = 10
    static let gopHeadroomDeliveryMarginSeconds: Double = 0.5, maximumEdgeCushionSeconds: Double = 45

    static func outageCloseDepthReserveSeconds(targetDuration: Int) -> Double { outageCloseDepthReserveMultiplier * Double(targetDuration) }

    static func outageCloseCeilingSeconds(targetDuration: Int, cadenceSeconds: Double? = nil) -> Double {
        let patience = unchangedPlaylistPatienceMultiplier * Double(targetDuration)
        return max(sourceLateSeconds(targetDuration: targetDuration, cadenceSeconds: cadenceSeconds),
                   HLSSegmentProducer.liveSourceStarvationTimeoutSeconds - patience)
    }

    static func sourceLateSeconds(targetDuration: Int, cadenceSeconds: Double?) -> Double {
        let patience = unchangedPlaylistPatienceMultiplier * Double(targetDuration)
        guard let cadence = cadenceSeconds, cadence > 0 else { return patience }
        let ceiling = max(patience, HLSSegmentProducer.liveSourceStarvationTimeoutSeconds - patience)
        return min(max(patience, cadence * sourceCadenceJitterMargin), ceiling)
    }

    static func outageCloseOnDepth(depthSeconds: Double, targetDuration: Int) -> Bool {
        depthSeconds <= outageCloseDepthReserveSeconds(targetDuration: targetDuration)
    }
    static func targetDurationForCadence(_ cadenceSeconds: Double) -> Int { wholeSecondsCovering(cadenceSeconds / unchangedPlaylistPatienceMultiplier) }
    static func targetDurationForUpstreamSegment(_ segmentSeconds: Double) -> Int {
        segmentSeconds.isNaN ? 0 : wholeSecondsCovering(Swift.min(segmentSeconds, upstreamSegmentSealCeilingSeconds))
    }

    static func targetDurationTheJoinCanPay(full: Int, withoutUpstreamSegment base: Int, finalizedSeconds: Double) -> Int {
        guard finalizedSeconds.isFinite, finalizedSeconds > 0 else { return Swift.max(base, 0) }
        return Swift.max(base, Swift.min(full, Int((servedSeconds(finalizedSeconds) / 3).rounded(.down))))
    }

    static func servedSeconds(_ seconds: Double) -> Double { (seconds * 1000).rounded(.toNearestOrAwayFromZero) / 1000 }
    static func wholeSecondsCovering(_ seconds: Double) -> Int {
        guard !seconds.isNaN else { return 0 }
        let covered = servedSeconds(seconds).rounded(.up)
        guard covered < Double(maxCoveredWholeSeconds) else { return maxCoveredWholeSeconds }
        return covered > 0 ? Int(covered) : 0
    }

    static func rejoinStartTimeOffset(segmentIndex: Int, secondsIntoSegment: Double, firstVisible: Int,
                                      visibleCount: Int, targetDuration: Int, segmentDuration: (Int) -> Double) -> Double? {
        guard segmentIndex >= firstVisible, segmentIndex < visibleCount, firstVisible < visibleCount else { return nil }
        var offset: Double = 0, total: Double = 0
        for k in firstVisible..<segmentIndex { offset += servedSeconds(segmentDuration(k)) }
        offset += servedSeconds(Swift.max(0, secondsIntoSegment))
        for k in firstVisible..<visibleCount { total += servedSeconds(segmentDuration(k)) }
        let served = servedSeconds(offset)
        return (served >= 0 && served <= servedSeconds(total - 3.0 * Double(targetDuration))) ? served : nil
    }

    static func targetDurationSeconds(maxSegmentDuration: Double, cutTargetSeconds: Double?, cadenceFloorSeconds: Double?,
                                      segmentsAreCutHere: Bool = false, upstreamSegmentSeconds: Double? = nil) -> Int {
        var td = wholeSecondsCovering(max(1.0, maxSegmentDuration))
        if let cut = cutTargetSeconds { td = max(td, wholeSecondsCovering(cut * 1.5)) }
        if gopHeadroomApplies(cutTargetSeconds: cutTargetSeconds, segmentsAreCutHere: segmentsAreCutHere) {
            td = max(td, targetDurationForGOPHeadroom(maxSegmentDuration))
        }
        if let floor = cadenceFloorSeconds { td = max(td, targetDurationForCadence(floor)) }
        if let upstream = upstreamSegmentSeconds { td = max(td, targetDurationForUpstreamSegment(upstream)) }
        return td
    }

    static func gopHeadroomApplies(cutTargetSeconds: Double?, segmentsAreCutHere: Bool) -> Bool {
        segmentsAreCutHere && (cutTargetSeconds.map { $0 < 1.0 } ?? false)
    }

    static func targetDurationForGOPHeadroom(_ maxSegmentSeconds: Double) -> Int {
        guard maxSegmentSeconds.isFinite else { return wholeSecondsCovering(maxSegmentSeconds) }
        let longerGOP = servedSeconds(maxSegmentSeconds * 1.5)
        guard longerGOP > 0 else { return 0 }
        return max(wholeSecondsCovering(longerGOP.rounded(.toNearestOrAwayFromZero)),
                   wholeSecondsCovering((longerGOP + gopHeadroomDeliveryMarginSeconds) / unchangedPlaylistPatienceMultiplier))
    }

    static func holdBackSeconds(targetDuration: Int) -> Double { Double(3 * targetDuration) }
    static func holdBackSeconds(targetDuration: Int, edgeCushionSeconds: Double?) -> Double {
        max(holdBackSeconds(targetDuration: targetDuration), edgeCushionSeconds ?? 0)
    }
    static func edgeCushion(_ requested: Double?) -> Double? {
        (requested.flatMap { ($0.isFinite && $0 > 0) ? min($0, maximumEdgeCushionSeconds) : nil })
    }
    static func firstServeTimeoutSeconds(edgeCushionSeconds: Double?) -> TimeInterval { max(30, (edgeCushionSeconds ?? 0) + 15) }

    static func startupCushionSatisfied(segmentCount: Int, summedDurationSeconds: Double, maxSegmentDuration: Double,
                                        cutTargetSeconds: Double?, cadenceFloorSeconds: Double?,
                                        segmentsAreCutHere: Bool = false, windowSegmentCount: Int,
                                        edgeCushionSeconds: Double? = nil) -> Bool {
        let td = targetDurationSeconds(maxSegmentDuration: maxSegmentDuration, cutTargetSeconds: cutTargetSeconds,
                                       cadenceFloorSeconds: cadenceFloorSeconds, segmentsAreCutHere: segmentsAreCutHere)
        return startupCushionSatisfied(segmentCount: segmentCount, summedDurationSeconds: summedDurationSeconds,
                                       targetDuration: td, windowSegmentCount: windowSegmentCount,
                                       edgeCushionSeconds: edgeCushionSeconds)
    }

    static func startupCushionSatisfied(segmentCount: Int, summedDurationSeconds: Double, targetDuration: Int,
                                        windowSegmentCount: Int, edgeCushionSeconds: Double? = nil) -> Bool {
        guard segmentCount >= minStartupSegments else { return false }
        return segmentCount >= windowSegmentCount
            || servedSeconds(summedDurationSeconds) >= holdBackSeconds(targetDuration: targetDuration, edgeCushionSeconds: edgeCushionSeconds)
    }

    static func firstServeAccount(waitedSeconds: TimeInterval, segmentCount: Int, summedDurationSeconds: Double,
                                  targetDuration: Int, edgeCushionSeconds: Double? = nil) -> String {
        let holdBack = holdBackSeconds(targetDuration: targetDuration, edgeCushionSeconds: edgeCushionSeconds)
        let reached = servedSeconds(summedDurationSeconds) >= holdBack ? ">=" : "<"
        return "first live manifest served after \(seconds(waitedSeconds))s: \(segmentCount) segments / \(seconds(summedDurationSeconds))s \(reached) \(seconds(holdBack))s holdback (TARGETDURATION \(targetDuration)s)"
    }

    static func seconds(_ value: Double) -> String { String(format: "%.3f", value) }
}

/// AE#523 / AE#524: robust delivery interval meter (drops single widest outlier across trailing window).
struct SourceDeliveryCadenceMeter {
    static let sampleCount = 12, minimumSamples = 4, sameDeliverySeconds = 0.25
    private var intervals: [Double] = []
    mutating func note(intervalSeconds: Double) {
        guard intervalSeconds.isFinite, intervalSeconds > Self.sameDeliverySeconds else { return }
        intervals.append(intervalSeconds)
        if intervals.count > Self.sampleCount { intervals.removeFirst(intervals.count - Self.sampleCount) }
    }
    var cadenceSeconds: Double? {
        guard intervals.count >= Self.minimumSamples else { return nil }
        let sorted = intervals.sorted(); return sorted[sorted.count - 2]
    }
}

enum CadenceFloorTerm {
    case measured(Double), pending, unmeasurable
    var seconds: Double? { if case .measured(let v) = self { return v }; return nil }
    var account: String {
        switch self {
        case .measured(let v): return "measured floor \(LiveEdgePolicy.seconds(v))s needs \(LiveEdgePolicy.targetDurationForCadence(v))s of patience"
        case .pending: return "measured floor none yet"
        case .unmeasurable: return "no measured floor (segments are cut here, not ingested)"
        }
    }
}

struct LiveTargetDurationDerivation {
    var value: Int; let maxSegmentDuration: Double; let cutTargetFloor: Double?
    var gopHeadroomApplies = false; let cadenceFloor: CadenceFloorTerm
    var upstreamSegment: Double? = nil
    var joinBound: (backlogSeconds: Double, finalizedSeconds: Double, full: Int)? = nil
    let selfReported: Double?

    var upstreamSegmentAccount: String? {
        guard let upstreamSegment else { return nil }
        var text = "upstream segment \(LiveEdgePolicy.seconds(upstreamSegment))s (one delivery, however finely it is cut here"
        if upstreamSegment > LiveEdgePolicy.upstreamSegmentSealCeilingSeconds {
            text += ", taken up to \(LiveEdgePolicy.seconds(LiveEdgePolicy.upstreamSegmentSealCeilingSeconds))s"
        }
        text += ")"
        if let jb = joinBound {
            text += ", of which the join pays \(value)s of \(jb.full)s (\(LiveEdgePolicy.seconds(jb.finalizedSeconds))s cut of the \(LiveEdgePolicy.seconds(jb.backlogSeconds))s it listed)"
        }
        return text
    }

    var account: String {
        var terms = ["max EXTINF \(LiveEdgePolicy.seconds(maxSegmentDuration))s"]
        if let cutTargetFloor { terms.append("1.5 x cut target \(LiveEdgePolicy.seconds(cutTargetFloor * 1.5))s") }
        if gopHeadroomApplies {
            terms.append("1.5 x max EXTINF \(LiveEdgePolicy.seconds(maxSegmentDuration * 1.5))s needs \(LiveEdgePolicy.targetDurationForGOPHeadroom(maxSegmentDuration))s (each segment is one whole GOP)")
        }
        terms.append(cadenceFloor.account)
        if let upstreamSegmentAccount { terms.append(upstreamSegmentAccount) }
        let claim = selfReported.map { "; upstream advertises \(LiveEdgePolicy.seconds($0))s (reported, not used)" } ?? ""
        return "live TARGETDURATION sealed at \(value)s (holdback \(LiveEdgePolicy.seconds(LiveEdgePolicy.holdBackSeconds(targetDuration: value)))s): " + terms.joined(separator: ", ") + claim
    }
}

struct LiveTargetDurationSeal {
    static func accepts(_ duration: Double, target: Int) -> Bool {
        duration.isFinite && duration >= 0 && ((duration * 1_000).rounded() / 1_000).rounded() <= Double(target)
    }
    private(set) var value: Int?
    private var didLogUpwardDrift = false
    mutating func resolve(candidate: Int) -> (value: Int, shouldLogDrift: Bool, didSeal: Bool) {
        guard let sealed = value else { value = candidate; return (candidate, false, true) }
        guard candidate > sealed, !didLogUpwardDrift else { return (sealed, false, false) }
        didLogUpwardDrift = true; return (sealed, true, false)
    }
}

// MARK: - Cache-backed provider

/// `HLSSegmentProvider` over `SegmentCache` with single-lock media playlist snapshots,
/// condition-signaled subtitle waits, march-rate restart policy, and live edge/outage management.
final class VideoSegmentProvider: HLSSegmentProvider, @unchecked Sendable {

    static let forwardWaitWindow = 8, liveSegmentSoundRetained = 1024, sequentialStartupSegments = 1
    static let liveResidentParkSlackSegments = 24
    static let sequentialStartupComfortSeconds: TimeInterval = 2.0, marchRateDefaultBudgetSeconds = 3.0
    static let marchRevisitSliceSeconds = 0.25, joinSpentPollSeconds: TimeInterval = 0.025
    static let graceReadHeadPollSeconds: TimeInterval = 0.05, liveHoldRecheckSeconds: TimeInterval = 1.0
    static let measuredPeakHeadroom = 1.2
    static let untaggedAtmosRenditionName = "Dolby Atmos", atmosChannelsAttribute = "16/JOC"
    private static let repositionMaxWaits = 3, liveRecentDurationSampleCount = 20

    enum FoldedTargetDecision: Equatable { case wait, reanchor, fail }

    private let cache: SegmentCache; private var segments: [HLSVideoEngine.Segment]
    private let iFrameSourceBox = OSAllocatedUnfairLock<IFrameSegmentSource?>(uncheckedState: nil)
    private let isLive: Bool, servesSegmentsProgressively: Bool, sequentialAppendPlaylist: Bool
    private let baseLiveWindowSizing: LiveWindowSizing; private let nativeLiveDVRPolicy: LiveDVRRetentionPolicy?
    private let allowsBoundedDegradedStart: Bool, boundedStartFloorsAtHoldback: Bool, firstServeLatchCoversEngineCut: Bool
    private let startupGraceSeconds: TimeInterval, singleSegmentStartupMinimumSeconds: TimeInterval?
    private var didLogStartupPolicy = false, didAccountForFirstServe = false, didAccountForRepeatServe = false, firstManifestServed = false
    private let blockingReloadOverride: Bool?; private let liveCadencePolicy: LiveCadencePolicy?

    private let codecsString: String; private let supplementalCodecsString: String?
    private let resolution: (Int, Int); private let videoRange: HLSVideoRange
    private let videoLayout: String?, hdcpLevel: String?, audioLanguage: String?
    private let frameRate: Double?; private let sourceBitrate: Int64, bridgedAudioPeakBitrate: Int64
    private let sourcePeakBitrate: Int64?; private let audioMenuChoices: [AudioRenditionChoice]
    private let servedAudioTrackID: Int; private let audioChannelCount: Int?
    private let audioIsAtmosStreamCopy: Bool; private let jocObjectsProbe: EAC3JOCObjectsProbe?

    private let nativeSubStores: [NativeSubtitleCueStore]; private let nativeSubLanguages: [String?]
    private let nativeSubRenditionInfos: [NativeSubtitleRenditionInfo]
    let nativeSubtitleDefaultOrdinal: Int, nativeSubtitleWholeProgram: Bool
    private let currentShiftSeconds: @Sendable () -> Double
    private let segmentPlacedHandler: (@Sendable (Int) -> Void)?
    private let segmentServedHandler: (@Sendable (Int, Bool, Double?) -> Void)?
    private let stripASSMarkupInVTT: Bool

    private let restartHandler: ((Int) -> Void)?, continuousFoldHandler: ((Int) -> Void)?
    private let unrecoverableGapHandler: ((Int) -> Void)?, restartActivity: (() -> Bool)?
    private let sourceFirstDataSeconds: (() -> Double?)?
    private let activeProducerBase: (() -> Int?)?, activeWriteFront: (() -> Int)?, producerFinished: (() -> Bool)?, sourceBytesFetched: (() -> Int64)?
    private let decidesForwardWaitByMarchRate: Bool; let segmentsStartOnRandomAccess: Bool

    private var _marchRateSettleSeconds: TimeInterval; private let marchRateBurstWindowSeconds: TimeInterval
    private var _lastJump: (index: Int, time: Double)? = nil, _marchTracker = MarchRateTracker()
    private var _marchStoreCount = 0, _marchRevisitDecisions = 0, _lastRestartCostSeconds: Double? = nil
    private var _targetBeforeChange = -1, _forwardMissIndex = Int.min, _forwardMissFront = Int.min, _lastRestartIndex = 0
    private var _restartSerial: UInt64 = 0

    private let repositionWaitSlice: TimeInterval, sparseHoleWaitSlice: TimeInterval
    private let repositionRideCapSeconds: TimeInterval, forwardBackpressureWaitSeconds: TimeInterval
    private let slowServeThresholdSeconds: TimeInterval

    private let stateLock = NSLock(); private let firstSegmentCondition = NSCondition()
    private var parkedWaiters = 0, waitersCancelled = false, waitersHaltedForRetune = false, _liveProductionHalted = false
    private let subtitleCondition = NSCondition()
    private var subtitleGeneration: UInt64 = 0, subtitleWaitersCancelled = false

    private var liveTargetDurationSeal = LiveTargetDurationSeal()
    private var retiredLivePlaylists: [(targetDuration: Int, endIndex: Int)] = []
    var onLivePlaylistRenewal: (@Sendable () -> Void)?
    var consumerBufferedSecondsProvider: (@Sendable () -> Double?)?

    private var _lastLiveSegmentFinalizedAt: Date? = nil, _liveDeliveryStalledLatched = false
    private var _liveDeliveryCadence = SourceDeliveryCadenceMeter()
    private var _liveOutageEndlistLatched = false, _liveOutageSourceLateNoted = false
    private var _liveOutageEpisodeMaxSilence = 0.0, _liveOutageEpisodeMinDepth = Double.greatestFiniteMagnitude
    private var _liveRejoinStart: (segmentIndex: Int, secondsIntoSegment: Double)?
    private var _servedLiveRejoinPlacement: (timeOffset: Double, playlistStartOutputSeconds: Double)?
    private var _servedLiveItemAxisOutputSeconds: Double?
    private var refreshCounter = 0, _liveFirstVisible = 0, _discontinuitySequence = 0
    private var _liveRecentDurations: [Double] = [], _loggedLiveWindowClamp = false
    private var _liveReadHead = LiveReadHead(), _liveConsumerOutsideWindowLatched = false
    private var _liveSegmentSound: [Int: (first: Double, last: Double)] = [:]

    private var _seqDurations: [Double] = [], _seqEnded = false, _seqStartupAborted = false
    private var _seqAdvertisableCount = 0, _seqAdvertisedSeconds = 0.0, _seqLongestAdvertised = 0.0
    private var _seqFirstAdvertisedAt: Date?
    var sequentialStartupComfort: TimeInterval = VideoSegmentProvider.sequentialStartupComfortSeconds
    private var targetDeclaredByURLPath: Int? = nil, _progressiveChunkCount: UInt64 = 0, _mediaFetchCount: UInt64 = 0

    /// The requests up to two before the newest one, as bits of `newest - index`: which ones AVPlayer has not received
    /// in full, and which of those continued the run. `run` counts the jumps.
    private struct RequestRunState: Sendable {
        var newest: Int?, run: UInt64 = 0, open: UInt8 = 0, continuing: UInt8 = 0, readAheadRestarts = Set<Int>()
        func bit(_ index: Int) -> UInt8 { newest.map { (0...2).contains($0 - index) ? 1 << ($0 - index) : 0 } ?? 0 }
    }
    private let requestRunState = OSAllocatedUnfairLock(initialState: RequestRunState())

    private func withState<T>(_ body: () -> T) -> T { stateLock.lock(); defer { stateLock.unlock() }; return body() }

    private var liveWindowSizing: LiveWindowSizing {
        guard let limits = nativeLiveDVRPolicy?.snapshot else { return baseLiveWindowSizing }
        return LiveWindowSizing(targetSegmentDurationSeconds: baseLiveWindowSizing.targetSegmentDurationSeconds,
                                dvrWindowSeconds: limits.windowSeconds, retentionBudgetBytes: limits.retentionBytes,
                                edgeCushionSeconds: baseLiveWindowSizing.edgeCushionSeconds)
    }
    var liveEdgeCushionSeconds: Double? { baseLiveWindowSizing.edgeCushionSeconds }
    private var lastRestartIndex: Int {
        get { withState { _lastRestartIndex } }
        set { withState { _lastRestartIndex = newValue } }
    }
    var parkedWaiterCount: Int { firstSegmentCondition.lock(); defer { firstSegmentCondition.unlock() }; return parkedWaiters }

    init(cache: SegmentCache, segments: [HLSVideoEngine.Segment], codecsString: String, supplementalCodecs: String?,
         resolution: (Int, Int), videoRange: HLSVideoRange, frameRate: Double?, hdcpLevel: String?,
         sourceBitrate: Int64, sourcePeakBitrate: Int64? = nil, bridgedAudioPeakBitrate: Int64 = 0,
         audioLanguage: String? = nil, audioChannelCount: Int? = nil, audioIsAtmosStreamCopy: Bool = false,
         jocObjectsProbe: EAC3JOCObjectsProbe? = nil, audioMenuChoices: [AudioRenditionChoice] = [],
         servedAudioTrackID: Int = -1, videoLayout: String? = nil, isLive: Bool = false,
         servesSegmentsProgressively: Bool = true, sequentialAppendPlaylist: Bool = false,
         liveWindowSizing: LiveWindowSizing = LiveWindowSizing(targetSegmentDurationSeconds: 4.0, dvrWindowSeconds: nil),
         nativeLiveDVRPolicy: LiveDVRRetentionPolicy? = nil, allowsBoundedDegradedStart: Bool = false,
         startupGraceSeconds: TimeInterval? = nil, singleSegmentStartupMinimumSeconds: TimeInterval? = nil,
         boundedStartFloorsAtHoldback: Bool = false, firstServeLatchCoversEngineCut: Bool = false,
         blockingReloadOverride: Bool? = nil, liveCadencePolicy: LiveCadencePolicy? = nil,
         restartHandler: ((Int) -> Void)? = nil, continuousFoldHandler: ((Int) -> Void)? = nil,
         unrecoverableGapHandler: ((Int) -> Void)? = nil, restartActivity: (() -> Bool)? = nil,
         activeProducerBase: (() -> Int?)? = nil, activeWriteFront: (() -> Int)? = nil, producerFinished: (() -> Bool)? = nil,
         sourceBytesFetched: (() -> Int64)? = nil, sourceFirstDataSeconds: (() -> Double?)? = nil, decidesForwardWaitByMarchRate: Bool = true,
         segmentsStartOnRandomAccess: Bool = false, marchRateSettleSeconds: TimeInterval = 0.7,
         marchRateBurstWindowSeconds: TimeInterval = 1.5, initialRestartIndex: Int = 0,
         repositionWaitSlice: TimeInterval = 8.0, sparseHoleWaitSlice: TimeInterval = 2.0,
         repositionRideCapSeconds: TimeInterval = 90.0, forwardBackpressureWaitSeconds: TimeInterval = 30.0,
         slowServeThresholdSeconds: TimeInterval = 2.0, nativeSubtitleStores: [NativeSubtitleCueStore] = [],
         nativeSubtitleLanguages: [String?] = [], nativeSubtitleRenditionInfos: [NativeSubtitleRenditionInfo] = [],
         stripASSMarkupInVTT: Bool = false, nativeSubtitleDefaultOrdinal: Int = 0,
         nativeSubtitleWholeProgram: Bool = false, currentShiftSeconds: @escaping @Sendable () -> Double = { 0 },
         segmentPlacedHandler: (@Sendable (Int) -> Void)? = nil, segmentServedHandler: (@Sendable (Int, Bool, Double?) -> Void)? = nil) {
        self.cache = cache; self.segments = segments; self.isLive = isLive
        self.servesSegmentsProgressively = servesSegmentsProgressively; self.sequentialAppendPlaylist = sequentialAppendPlaylist
        self.baseLiveWindowSizing = liveWindowSizing; self.nativeLiveDVRPolicy = nativeLiveDVRPolicy
        self.allowsBoundedDegradedStart = allowsBoundedDegradedStart
        self.singleSegmentStartupMinimumSeconds = singleSegmentStartupMinimumSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.startupGraceSeconds = startupGraceSeconds.flatMap { $0.isFinite && $0 >= 0 ? min(120, $0) : nil } ?? 0
        self.boundedStartFloorsAtHoldback = boundedStartFloorsAtHoldback
        self.firstServeLatchCoversEngineCut = firstServeLatchCoversEngineCut
        self.blockingReloadOverride = blockingReloadOverride; self.liveCadencePolicy = liveCadencePolicy
        self.codecsString = codecsString; self.supplementalCodecsString = supplementalCodecs
        self.resolution = resolution; self.videoRange = videoRange; self.frameRate = frameRate
        self.hdcpLevel = hdcpLevel; self.sourceBitrate = sourceBitrate; self.sourcePeakBitrate = sourcePeakBitrate
        self.bridgedAudioPeakBitrate = bridgedAudioPeakBitrate; self.audioLanguage = audioLanguage
        self.audioMenuChoices = audioMenuChoices; self.servedAudioTrackID = servedAudioTrackID
        self.audioChannelCount = audioChannelCount; self.audioIsAtmosStreamCopy = audioIsAtmosStreamCopy
        self.jocObjectsProbe = jocObjectsProbe; self.videoLayout = videoLayout
        self.restartHandler = restartHandler; self.continuousFoldHandler = continuousFoldHandler
        self.unrecoverableGapHandler = unrecoverableGapHandler; self.restartActivity = restartActivity
        self.activeProducerBase = activeProducerBase; self.activeWriteFront = activeWriteFront; self.producerFinished = producerFinished
        self.sourceBytesFetched = sourceBytesFetched; self.sourceFirstDataSeconds = sourceFirstDataSeconds; self.decidesForwardWaitByMarchRate = decidesForwardWaitByMarchRate
        self.segmentsStartOnRandomAccess = segmentsStartOnRandomAccess
        self._marchRateSettleSeconds = marchRateSettleSeconds; self.marchRateBurstWindowSeconds = marchRateBurstWindowSeconds
        self._lastRestartIndex = initialRestartIndex; self.repositionWaitSlice = repositionWaitSlice
        self.sparseHoleWaitSlice = sparseHoleWaitSlice; self.repositionRideCapSeconds = repositionRideCapSeconds
        self.forwardBackpressureWaitSeconds = forwardBackpressureWaitSeconds
        self.slowServeThresholdSeconds = slowServeThresholdSeconds
        self.nativeSubStores = nativeSubtitleStores; self.nativeSubLanguages = nativeSubtitleLanguages
        self.nativeSubRenditionInfos = nativeSubtitleRenditionInfos; self.stripASSMarkupInVTT = stripASSMarkupInVTT
        self.nativeSubtitleDefaultOrdinal = nativeSubtitleDefaultOrdinal
        self.nativeSubtitleWholeProgram = nativeSubtitleWholeProgram; self.currentShiftSeconds = currentShiftSeconds
        self.segmentPlacedHandler = segmentPlacedHandler; self.segmentServedHandler = segmentServedHandler
        if !isLive, decidesForwardWaitByMarchRate {
            cache.setStoreObserver { [weak self] index, bytes, parked in
                self?.recordMarchStore(index: index, bytes: bytes, parkedBefore: parked)
            }
        }
    }

    // MARK: - Live & Sequential Playlist Updates

    func applyNativeLiveDVRRetention() {
        guard isLive, nativeLiveDVRPolicy?.snapshot != nil else { return }
        cache.applyNativeLiveRetentionFloor(notePlaylistBuild().firstVisible)
    }

    var livePlaylistGeneration: Int { withState { retiredLivePlaylists.count } }

    func livePlaylistEndIndex(generation: Int) -> Int? {
        withState { retiredLivePlaylists.indices.contains(generation) ? retiredLivePlaylists[generation].endIndex : nil }
    }

    func liveTargetDurationSeconds(maxSegmentDuration: Double, generation: Int) -> Int {
        let candidate = currentLiveTargetDuration(maxSegmentDuration: maxSegmentDuration)
        let (value, didSeal) = withState { () -> (Int, Bool) in
            if retiredLivePlaylists.indices.contains(generation) { return (retiredLivePlaylists[generation].targetDuration, false) }
            let r = liveTargetDurationSeal.resolve(candidate: candidate.value)
            return (r.value, r.didSeal)
        }
        if didSeal { EngineLog.emitLazy("[HLSVideoEngine] \(candidate.account)", category: .session) }
        return value
    }

    func noteLiveSegmentSound(index: Int, firstSeconds: Double, lastSeconds: Double) {
        withState { () -> Void in
            _liveSegmentSound[index] = (firstSeconds, lastSeconds)
            _liveSegmentSound.removeValue(forKey: index - Self.liveSegmentSoundRetained)
        }
    }

    func liveSegmentHeads(atOutputSeconds seconds: Double)
        -> (index: Int, secondsIntoSegment: Double, pictureStart: Double, sound: (first: Double, last: Double)?)? {
        withState { () -> (index: Int, secondsIntoSegment: Double, pictureStart: Double, sound: (first: Double, last: Double)?)? in
            guard let idx = Self.thumbnailSegmentIndex(atSeconds: seconds, segments: segments) else { return nil }
            return (idx, Swift.max(0, seconds - segments[idx].startSeconds), segments[idx].startSeconds, _liveSegmentSound[idx])
        }
    }

    func appendLiveSegment(index: Int, startSeconds: Double, durationSeconds: Double, discontinuous: Bool = false) {
        let candidate = currentLiveTargetDuration(maxSegmentDuration: durationSeconds)
        let (ok, expected, renewPlaylist) = withState { () -> (Bool, Int, Bool) in
            guard index == segments.count else { return (false, segments.count, false) }
            segments.append(HLSVideoEngine.Segment(
                startPts: 0, endPts: 0, startSeconds: startSeconds,
                durationSeconds: durationSeconds, discontinuous: discontinuous))
            var renew = false
            if let sealed = liveTargetDurationSeal.value, !LiveTargetDurationSeal.accepts(durationSeconds, target: sealed) {
                retiredLivePlaylists.append((targetDuration: sealed, endIndex: index))
                liveTargetDurationSeal = LiveTargetDurationSeal()
                _ = liveTargetDurationSeal.resolve(candidate: candidate.value)
                renew = true
            }
            let now = Date()
            if let last = _lastLiveSegmentFinalizedAt { _liveDeliveryCadence.note(intervalSeconds: now.timeIntervalSince(last)) }
            _lastLiveSegmentFinalizedAt = now
            _liveRecentDurations.append(durationSeconds)
            if _liveRecentDurations.count > Self.liveRecentDurationSampleCount {
                _liveRecentDurations.removeFirst(_liveRecentDurations.count - Self.liveRecentDurationSampleCount)
            }
            return (true, index, renew)
        }
        guard ok else {
            EngineLog.emitLazy("[HLSVideoEngine] live segment append out of order: got index=\(index), expected \(expected); ignoring", category: .session)
            return
        }
        broadcastFirstSegment()
        applyNativeLiveDVRRetention()
        if renewPlaylist {
            EngineLog.emitLazy("[HLSVideoEngine] live playlist renewed: generation=\(livePlaylistGeneration) target=\(candidate.value)s segment=\(index) duration=\(durationSeconds)s; retaining source and cache", category: .session)
            onLivePlaylistRenewal?()
        }
    }

    func appendSequentialSegmentDuration(index: Int, durationSeconds: Double) {
        let (ok, expected) = withState { () -> (Bool, Int) in
            guard index == _seqDurations.count else { return (false, _seqDurations.count) }
            let clamped = max(0, durationSeconds)
            _seqDurations.append(clamped)
            if clamped > 0 {
                _seqAdvertisableCount += 1; _seqAdvertisedSeconds += clamped
                _seqLongestAdvertised = max(_seqLongestAdvertised, clamped)
                if _seqFirstAdvertisedAt == nil { _seqFirstAdvertisedAt = Date() }
            }
            return (true, index)
        }
        guard ok else {
            EngineLog.emitLazy("[HLSVideoEngine] sequential segment append out of order: got index=\(index), expected \(expected); ignoring", category: .session)
            return
        }
        broadcastFirstSegment()
    }

    func sequentialResidentItemRanges(residentIndexes: [ClosedRange<Int>]) -> [ClosedRange<Double>]? {
        sequentialAppendPlaylist ? Self.itemRanges(durations: withState { _seqDurations }, residentIndexes: residentIndexes) : nil
    }

    func sequentialSegmentIndex(forPlaylistTime t: Double) -> Int? {
        sequentialAppendPlaylist ? Self.sequentialSegmentIndex(forPlaylistTime: t, durations: withState { _seqDurations }) : nil
    }

    static func sequentialSegmentIndex(forPlaylistTime t: Double, durations: [Double]) -> Int? {
        var cursor = 0.0
        for (index, duration) in durations.enumerated() where duration > 0 {
            cursor += duration
            if max(t, 0) < cursor { return index }
        }
        return nil
    }

    static func itemRanges(durations: [Double], residentIndexes: [ClosedRange<Int>]) -> [ClosedRange<Double>] {
        let resident = residentIndexes.reduce(into: IndexSet()) { $0.insert(integersIn: $1.lowerBound...$1.upperBound) }
        var ranges: [ClosedRange<Double>] = [], runStart: Double? = nil, cursor = 0.0
        for (index, duration) in durations.enumerated() where duration > 0 {
            if resident.contains(index) { if runStart == nil { runStart = cursor } }
            else if let start = runStart { ranges.append(start...cursor); runStart = nil }
            cursor += duration
        }
        if let start = runStart { ranges.append(start...cursor) }
        return ranges
    }

    func markSequentialEnded() { withState { _seqEnded = true }; broadcastFirstSegment() }

    static func sequentialStartupCoversFirstReload(advertisedSeconds: Double, longestSegment: Double) -> Bool {
        advertisedSeconds > Double(LiveEdgePolicy.targetDurationSeconds(
            maxSegmentDuration: longestSegment, cutTargetSeconds: nil, cadenceFloorSeconds: nil))
    }

    func waitForSequentialStartupSegments(timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        firstSegmentCondition.lock(); defer { firstSegmentCondition.unlock() }
        parkedWaiters += 1; defer { parkedWaiters -= 1 }
        while true {
            let (released, covered, comfortEnd, ended, aborted) = withState { () -> (Bool, Bool, Date?, Bool, Bool) in
                (_seqAdvertisableCount >= Self.sequentialStartupSegments,
                 Self.sequentialStartupCoversFirstReload(advertisedSeconds: _seqAdvertisedSeconds, longestSegment: _seqLongestAdvertised),
                 _seqFirstAdvertisedAt?.addingTimeInterval(sequentialStartupComfort), _seqEnded, _seqStartupAborted)
            }
            if ended || (released && covered) { return true }
            if aborted { return false }
            if released, let comfortEnd, Date() >= comfortEnd { return true }
            if !firstSegmentCondition.wait(until: released ? min(deadline, comfortEnd ?? deadline) : deadline), Date() >= deadline {
                return released
            }
        }
    }

    func abortSequentialStartupWait() { withState { _seqStartupAborted = true }; broadcastFirstSegment() }
    private func broadcastFirstSegment() { firstSegmentCondition.lock(); firstSegmentCondition.broadcast(); firstSegmentCondition.unlock() }

    // MARK: - Playlist Build & Single-Lock Snapshot

    private struct PlaylistBuildResult {
        let visibleCount: Int, firstVisible: Int, refreshCounter: Int, endlistAdded: Bool
        let discontinuitySequence: Int, evictCutoff: Int?, clampLog: String?
    }

    /// Acquires `SegmentCache` once and `stateLock` once per playlist build (replacing 5N per-segment locks).
    func mediaPlaylistSnapshot(generation: Int?) -> MediaPlaylistSnapshot {
        let cacheInputs = cache.playlistSnapshotInputs(needsResidentFloor: isLive && nativeLiveDVRPolicy?.snapshot != nil)
        let ingestCadence = isLive ? liveTargetDurationFloorSeconds : nil
        let buffered = isLive ? max(0, consumerBufferedSecondsProvider?() ?? 0) : 0.0

        stateLock.lock()
        let base = notePlaylistBuildLocked(observedBytes: cacheInputs.meanEntryBytes, residentFloor: cacheInputs.residentFloor)
        let reqGen = generation ?? retiredLivePlaylists.count
        let retiredEnd = retiredLivePlaylists.indices.contains(reqGen) ? retiredLivePlaylists[reqGen].endIndex : nil
        let count = min(base.visibleCount, retiredEnd ?? base.visibleCount)
        let firstVis = min(base.firstVisible, count)
        let initVersions = cacheInputs.initVersions
        var vIdx = 0, currentInitID = 0
        while vIdx < initVersions.count, initVersions[vIdx].fromSegment <= firstVis {
            currentInitID = initVersions[vIdx].versionID; vIdx += 1
        }
        let initialInitVersionID = currentInitID
        var entries: [MediaPlaylistSnapshot.SegmentEntry] = []
        entries.reserveCapacity(max(0, count - firstVis))
        if firstVis < count {
            for i in firstVis..<count {
                while vIdx < initVersions.count, initVersions[vIdx].fromSegment <= i {
                    currentInitID = initVersions[vIdx].versionID; vIdx += 1
                }
                let duration = (sequentialAppendPlaylist && i < _seqDurations.count) ? _seqDurations[i] : segments[i].durationSeconds
                entries.append(MediaPlaylistSnapshot.SegmentEntry(
                    duration: duration, discontinuous: segments[i].discontinuous, initVersionID: currentInitID))
            }
        }
        let outage: (endlist: Bool, logs: [String]) = (isLive && retiredEnd == nil)
            ? evaluateLiveOutageEndlistLocked(consumerTarget: cacheInputs.targetIndex, ingestCadence: ingestCadence, buffered: buffered)
            : (endlist: false, logs: [])
        let delivery: (stalled: Bool, log: String?) = isLive ? evaluateLiveDeliveryStalledLocked() : (stalled: false, log: nil)
        let blockingReload = Self.resolveLiveBlockingReload(
            halted: _liveProductionHalted, deliveryStalled: delivery.stalled,
            override: blockingReloadOverride, policy: liveCadencePolicy)
        let rejoinStart = _liveRejoinStart
        stateLock.unlock()

        if let log = base.clampLog { EngineLog.emitLazy(log, category: .session) }
        if let log = delivery.log { EngineLog.emitLazy(log, category: .session) }
        for log in outage.logs { EngineLog.emitLazy(log, category: .session) }
        if let cutoff = base.evictCutoff { scheduleLiveEviction(cutoff: cutoff) }
        return MediaPlaylistSnapshot(
            visibleCount: count, firstVisible: firstVis, refreshCounter: base.refreshCounter,
            endlistAdded: base.endlistAdded, discontinuitySequence: base.discontinuitySequence,
            requestedGeneration: reqGen, retiredEnd: retiredEnd, playlistType: playlistType,
            segmentsStartOnRandomAccess: segmentsStartOnRandomAccess, liveOutageEndlist: outage.endlist,
            liveBlockingReloadEnabled: blockingReload, liveEdgeCushionSeconds: liveEdgeCushionSeconds,
            liveRejoinStart: rejoinStart, initialInitVersionID: initialInitVersionID, entries: entries)
    }

    func notePlaylistBuild() -> (visibleCount: Int, firstVisible: Int, refreshCounter: Int, endlistAdded: Bool, discontinuitySequence: Int) {
        let observedBytes = cache.meanEntryBytes
        let residentFloor = nativeLiveDVRPolicy?.snapshot != nil ? cache.highestResidentIndex.map { cache.contiguousBackwardFloor(from: $0) } : nil
        let result = withState { notePlaylistBuildLocked(observedBytes: observedBytes, residentFloor: residentFloor) }
        if let log = result.clampLog { EngineLog.emitLazy(log, category: .session) }
        if let cutoff = result.evictCutoff { scheduleLiveEviction(cutoff: cutoff) }
        return (result.visibleCount, result.firstVisible, result.refreshCounter, result.endlistAdded, result.discontinuitySequence)
    }

    private func notePlaylistBuildLocked(observedBytes: Int?, residentFloor: Int?) -> PlaylistBuildResult {
        refreshCounter += 1
        if isLive {
            let total = segments.count
            let observedMean = _liveRecentDurations.isEmpty ? nil : _liveRecentDurations.reduce(0, +) / Double(_liveRecentDurations.count)
            let window = liveWindowSizing.windowSegmentCount(observedSegmentDurationSeconds: observedMean, observedSegmentBytes: observedBytes)
            let clampLog = liveWindowClampLogLocked(window: window, observedSegmentBytes: observedBytes, observedSegmentDurationSeconds: observedMean)
            let newFirst = max(0, total - window, residentFloor ?? 0)
            var evictCutoff: Int?
            if newFirst > _liveFirstVisible {
                for i in _liveFirstVisible..<newFirst where segments[i].discontinuous { _discontinuitySequence += 1 }
                _liveFirstVisible = newFirst; evictCutoff = newFirst
            }
            return PlaylistBuildResult(visibleCount: total, firstVisible: _liveFirstVisible, refreshCounter: refreshCounter,
                                       endlistAdded: false, discontinuitySequence: _discontinuitySequence,
                                       evictCutoff: evictCutoff, clampLog: clampLog)
        }
        let visible = sequentialAppendPlaylist ? min(_seqDurations.count, segments.count) : segments.count
        return PlaylistBuildResult(visibleCount: visible, firstVisible: 0, refreshCounter: refreshCounter,
                                   endlistAdded: sequentialAppendPlaylist ? _seqEnded : false,
                                   discontinuitySequence: 0, evictCutoff: nil, clampLog: nil)
    }

    private func scheduleLiveEviction(cutoff: Int) {
        let cacheRef = cache
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let consumerTarget = cacheRef.targetIndex
            cacheRef.evictBelow(Self.liveEvictionFloor(firstVisible: cutoff, consumerTarget: consumerTarget))
            self?.noteWindowSlideRelativeToConsumer(cutoff: cutoff, consumerTarget: consumerTarget)
        }
    }

    static func windowSlidPastConsumer(firstVisible: Int, consumerTarget: Int) -> Bool { consumerTarget + 1 < firstVisible }
    static func liveEvictionFloor(firstVisible: Int, consumerTarget: Int) -> Int {
        consumerTarget >= 0 ? max(firstVisible - 1, min(firstVisible, consumerTarget)) : firstVisible
    }

    private func noteWindowSlideRelativeToConsumer(cutoff: Int, consumerTarget: Int) {
        guard consumerTarget >= 0 else { return }
        let shouldLog = withState { () -> Bool in
            let outside = Self.windowSlidPastConsumer(firstVisible: cutoff, consumerTarget: consumerTarget)
            let log = outside && !_liveConsumerOutsideWindowLatched
            _liveConsumerOutsideWindowLatched = outside
            return log
        }
        guard shouldLog else { return }
        EngineLog.emitLazy("[HLSVideoEngine] live window slid past the consumer: firstVisible=\(cutoff) consumerTarget=\(consumerTarget) (producer is running more than one window ahead; expect a cache miss or a live-edge jump)", category: .session)
    }

    private func liveWindowClampLogLocked(window: Int, observedSegmentBytes: Int?, observedSegmentDurationSeconds: Double?) -> String? {
        guard !_loggedLiveWindowClamp else { return nil }
        let asked = liveWindowSizing.requestedSegmentCount(observedSegmentDurationSeconds: observedSegmentDurationSeconds)
        guard window < asked else { return nil }
        _loggedLiveWindowClamp = true
        let cadence = max(max(0.5, liveWindowSizing.targetSegmentDurationSeconds), observedSegmentDurationSeconds ?? 0)
        let affordable = LiveWindowSizing.affordableSegments(retentionBudgetBytes: liveWindowSizing.retentionBudgetBytes, observedSegmentBytes: observedSegmentBytes)
        let bound = affordable <= LiveWindowSizing.maxWindowSegments
            ? "\(liveWindowSizing.retentionBudgetBytes / (1 << 20)) MiB of retention holds \(affordable) segments of \((observedSegmentBytes ?? 0) / 1024) KiB"
            : "a live playlist is rebuilt and re-served on every poll, so it is capped at \(LiveWindowSizing.maxWindowSegments) entries"
        return "[HLSVideoEngine] #443 live window served at \(window) segments (~\(Int(Double(window) * cadence))s) of the \(asked) asked for (~\(Int(Double(asked) * cadence))s): \(bound). The window slides here instead of the producer parking against a resident cap it cannot pass"
    }

    func liveResidentParkCap() -> Int {
        let observedMean = withState { _liveRecentDurations.isEmpty ? nil : _liveRecentDurations.reduce(0, +) / Double(_liveRecentDurations.count) }
        return liveWindowSizing.windowSegmentCount(observedSegmentDurationSeconds: observedMean, observedSegmentBytes: cache.meanEntryBytes)
            + Self.liveResidentParkSlackSegments
    }

    var firstVisibleSegmentIndex: Int { isLive ? withState { _liveFirstVisible } : 0 }

    // MARK: - Thumbnail & Resident Bounds

    static func thumbnailSegmentIndex(atSeconds seconds: Double, segments: [HLSVideoEngine.Segment]) -> Int? {
        segments.lastIndex(where: { $0.startSeconds <= seconds && seconds < $0.startSeconds + $0.durationSeconds })
    }

    func thumbnailSegment(atSeconds seconds: Double) -> (index: Int, startSeconds: Double, durationSeconds: Double, fileURL: URL)? {
        let segs = withState { segments }
        guard let idx = Self.thumbnailSegmentIndex(atSeconds: seconds, segments: segs), let url = cache.peekURL(index: idx) else { return nil }
        return (idx, segs[idx].startSeconds, segs[idx].durationSeconds, url)
    }

    func residentFloorOutputSeconds() -> Double? {
        guard let top = cache.highestResidentIndex else { return nil }
        let floor = cache.contiguousBackwardFloor(from: top), segs = withState { segments }
        return (floor >= 0 && floor < segs.count) ? segs[floor].startSeconds : nil
    }

    func residentCeilingOutputSeconds() -> Double? {
        guard let top = cache.highestResidentIndex else { return nil }
        let segs = withState { segments }
        return (top >= 0 && top < segs.count) ? segs[top].startSeconds + segs[top].durationSeconds : nil
    }

    func peekInitSegmentWithGeneration() -> (data: Data, generation: UInt64)? { cache.peekInitWithGeneration() }

    // MARK: - Segment Serving & Target Handling

    func initSegment() -> Data? { served(cache.fetchInit(timeout: 30.0)) }
    func initVersionID(forSegment index: Int) -> Int { cache.initVersionID(forSegment: index) }
    func initSegment(versionID: Int) -> Data? {
        served(versionID == 0 ? cache.fetchInit(timeout: 30.0) : cache.initData(versionID: versionID))
    }
    private func served(_ data: Data?) -> Data? { data.map { jocObjectsProbe?.servedInit($0) ?? $0 } }

    func mediaSegmentURL(at index: Int) -> URL? {
        guard index >= 0, index < currentSegmentCount else { return nil }
        handleTargetChange(to: index)
        guard let url = cache.peekURL(index: index) else { withState { targetDeclaredByURLPath = index }; return nil }
        return url
    }

    private func takeTargetDeclaredByURLPath(_ index: Int) -> Bool {
        withState { () -> Bool in guard targetDeclaredByURLPath == index else { return false }; targetDeclaredByURLPath = nil; return true }
    }

    var mediaFetchCount: UInt64 { withState { _mediaFetchCount &+ _progressiveChunkCount } }
    func didDeliverProgressiveChunk(index: Int) { withState { _progressiveChunkCount &+= 1 } }
    var consumerTargetFold: (index: Int, folds: Int) { let i = cache.targetIndex; return (i, cache.foldCount(i)) }
    func videoReach(at index: Int) -> SegmentCache.VideoReach? { cache.videoReach(index) }
    func hasStoredSegment(at index: Int) -> Bool { cache.peekURL(index: index) != nil }
    func didServeMediaSegment(index: Int, delivered: Bool, run: UInt64) {
        // AVPlayer asks again for a segment whose body broke off. One that arrives after a jump ends no request made
        // since.
        if delivered { requestRunState.withLock { if $0.run == run { $0.open &= ~$0.bit(index) } } }
        segmentServedHandler?(index, delivered, delivered ? cache.audioLeadIn(index) : nil)
    }
    static func placesSegmentAnew(index: Int, previousTarget: Int) -> Bool { index != previousTarget }
    static func foldReanchorContinuesRun(index: Int, previousTarget: Int) -> Bool { previousTarget >= 0 && index == previousTarget + 1 }
    static func foldedTargetDecision(folds: Int, alreadyReanchoredHere: Bool) -> FoldedTargetDecision {
        guard folds > 0 else { return .wait }
        if folds >= HLSVideoEngine.foldsProvingUnrecoverableGap { return .fail }
        return alreadyReanchoredHere ? .wait : .reanchor
    }

    private func handleTargetChange(to index: Int) {
        stateLock.lock(); _mediaFetchCount += 1; stateLock.unlock()
        let previousTarget = cache.targetIndex
        cache.declareTarget(index)
        if previousTarget != index {
            stateLock.lock(); _targetBeforeChange = previousTarget; stateLock.unlock()
        }
        if Self.placesSegmentAnew(index: index, previousTarget: previousTarget) { segmentPlacedHandler?(index) }

        if !isLive, cache.peekURL(index: index) == nil {
            let folds = cache.foldCount(index)
            switch Self.foldedTargetDecision(folds: folds, alreadyReanchoredHere: lastRestartIndex == index) {
            case .wait:
                break
            case .fail:
                EngineLog.emitLazy("[VideoSegmentProvider] #358 seg\(index) folded by \(folds) pumps and requested again; no re-anchor can open it, failing the source", category: .session)
                unrecoverableGapHandler?(index)
                return
            case .reanchor:
                if Self.foldReanchorContinuesRun(index: index, previousTarget: previousTarget), let skip = continuousFoldHandler {
                    EngineLog.emitLazy("[VideoSegmentProvider] #358 seg\(index) was folded away by the cutter and AVPlayer played on into it; moving playback past the damage instead of rebuilding it", category: .session)
                    lastRestartIndex = index
                    skip(index)
                    return
                }
                guard let restart = restartHandler else { break }
                EngineLog.emitLazy("[VideoSegmentProvider] #358 seg\(index) was folded away by the cutter; re-anchoring the producer there so its boundary can open", category: .session)
                lastRestartIndex = index
                restart(index)
                cache.resetHighWaterForRestart()
                return
            }
        }

        if previousTarget >= 0, index < previousTarget - 2, let restart = restartHandler {
            if cache.peekURL(index: index) != nil {
                if sequentialAppendPlaylist {
                    EngineLog.emitLazy("[HLSVideoEngine] declareTarget backward jump \(previousTarget) -> \(index): resident on a sequential origin, served from the cache", category: .session)
                    return
                }
                let frontier = cache.contiguousForwardFrontier(from: index)
                let front = activeMarchFront
                if Self.residentBackwardTargetKeepsProducer(index: index, residentFrontier: frontier,
                                                            activeMarchFront: front, prefetchDepth: Self.forwardWaitWindow) {
                    EngineLog.emitLazy("[HLSVideoEngine] declareTarget backward jump \(previousTarget) -> \(index): resident through seg\(frontier) (march front \(front)), no restart", category: .session)
                    return
                }
                EngineLog.emitLazy("[HLSVideoEngine] declareTarget backward jump \(previousTarget) -> \(index): resident only through seg\(frontier), which is below the march front \(front), so the band ends in a gap nothing is producing", category: .session)
            }
            EngineLog.emitLazy("[HLSVideoEngine] declareTarget backward jump \(previousTarget) → \(index), proactively restarting producer", category: .session)
            lastRestartIndex = index
            restart(index)
            cache.resetHighWaterForRestart()
        }
    }

    func mediaSegment(at index: Int) -> Data? { mediaSegment(at: index, onSlow: nil) }
    func mediaSegment(at index: Int, onSlow: (@Sendable () -> Void)?) -> Data? {
        _ = noteSegmentRequest(index)
        return Self.drain(mediaSegmentSource(at: index, onSlow: onSlow))
    }

    func mediaSegmentSource(at index: Int, onSlow: (@Sendable () -> Void)?) -> SegmentSource? {
        guard let onSlow, !isLive else { return serveSource(at: index) }
        let signal = SlowServeSignal(thresholdSeconds: slowServeThresholdSeconds, onSlow: onSlow)
        defer { signal.complete() }
        return serveSource(at: index)
    }

    static func requestContinuesRun(index: Int, previous: Int) -> Bool { index > previous && index - previous <= 2 }

    /// AVPlayer can have two requests out, and it asks again for one that ran out of time. That retry is no jump back
    /// from the newer request (AE#1496).
    func noteSegmentRequest(_ index: Int) -> UInt64 {
        requestRunState.withLock { s in
            guard s.open & s.bit(index) == 0 else { return s.run }
            if let newest = s.newest, Self.requestContinuesRun(index: index, previous: newest) {
                // A request AVPlayer left behind drops out, or a later jump back to it would pass for a retry.
                s.open = s.open << (index - newest) & 0b111 | 1
                s.continuing = s.continuing << (index - newest) & 0b111 | 1
            } else {
                s.run &+= 1; s.open = 1; s.continuing = 0
            }
            s.newest = index
            return s.run
        }
    }

    private func noteRestartReason(_ index: Int) {
        requestRunState.withLock { s -> Void in
            guard s.open & s.continuing & s.bit(index) != 0 else { return }
            if s.readAheadRestarts.count > 32 { s.readAheadRestarts.removeAll() }
            s.readAheadRestarts.insert(index)
        }
    }

    func takeReadAheadRestart(_ index: Int) -> Bool {
        requestRunState.withLock { $0.readAheadRestarts.remove(index) != nil }
    }

    static func drain(_ source: SegmentSource?) -> Data? {
        switch source {
        case .data(let data): return data
        case .progressive(let reader): return reader.readToEnd()
        case nil: return nil
        }
    }

    private var fetchesProgressively: Bool { !isLive && servesSegmentsProgressively }

    func liveSegmentIsGone(_ index: Int) -> Bool {
        guard isLive else { return false }
        stateLock.lock(); let firstVisible = _liveFirstVisible; stateLock.unlock()
        if index < firstVisible { return true }
        return index < cache.highestStoredIndex && cache.peekURL(index: index) == nil
    }

    private enum ServeMissOutcome {
        case immediate(SegmentSource?)
        case restart(marchProvenDead: Bool, marchTooSlow: Bool)
        case waitForward(tookForwardWait: Bool)
    }

    private func serveSource(at index: Int) -> SegmentSource? {
        guard index >= 0, index < currentSegmentCount else { return nil }
        let alreadyDeclared = takeTargetDeclaredByURLPath(index)
        if liveSegmentIsGone(index) {
            EngineLog.emitLazy("[HLSVideoEngine] seg\(index): gone from the live window, fast 404", category: .session)
            return nil
        }
        let totalStart = DispatchTime.now()
        if !alreadyDeclared { handleTargetChange(to: index) }
        if let hit = cache.peek(index: index) {
            return logServed(index: index, source: .data(hit), totalStart: totalStart, restarted: false)
        }

        let range = cache.indexRange()
        let highWater = writeFront, serial = restartSerial
        switch classifyServeMiss(index: index, range: range, highWater: highWater, serial: serial) {
        case .immediate(let source):
            return logServed(index: index, source: source, totalStart: totalStart, restarted: false)
        case .restart(let marchProvenDead, let marchTooSlow):
            if let restart = restartHandler {
                let source = runRepositionLoop(index: index, range: range, highWater: highWater,
                                               marchProvenDead: marchProvenDead, marchTooSlow: marchTooSlow,
                                               serial: serial, restart: restart)
                return logServed(index: index, source: source, totalStart: totalStart, restarted: true)
            }
            let source = cache.fetchSource(index: index, timeout: forwardBackpressureWaitSeconds,
                                           progressive: fetchesProgressively)
            return logServed(index: index, source: source, totalStart: totalStart, restarted: true)
        case .waitForward(let tookForwardWait):
            let source = cache.fetchSource(index: index, timeout: forwardBackpressureWaitSeconds,
                                           progressive: fetchesProgressively)
            if tookForwardWait {
                if source == nil { recordForwardWaitMiss(index: index, front: activeMarchFront, serial: serial) }
                else { clearForwardWaitMiss() }
            }
            return logServed(index: index, source: source, totalStart: totalStart, restarted: false)
        }
    }

    private func classifyServeMiss(index: Int, range: (Int, Int)?, highWater: Int, serial: UInt64) -> ServeMissOutcome {
        let staleBelowProducer = index < lastRestartIndex - 2
        let producerPassedAndPruned = highWater > index && (range.map { index < $0.0 || index > $0.1 } ?? true)
        if staleBelowProducer || producerPassedAndPruned {
            return .restart(marchProvenDead: false, marchTooSlow: false)
        }
        guard let r = range else {
            let needs = index < lastRestartIndex || index - lastRestartIndex > 2
            return needs ? .restart(marchProvenDead: false, marchTooSlow: false) : .waitForward(tookForwardWait: false)
        }
        let waitWindow = Self.forwardWaitWindow
        if index < r.0 { return .restart(marchProvenDead: false, marchTooSlow: false) }
        if index > r.1 + waitWindow {
            var marchTooSlow = false
            let front = activeMarchFront
            if !isLive, decidesForwardWaitByMarchRate {
                let storesAtDecision = marchStoreCount
                let decision = index <= front + waitWindow
                    ? marchRateDecision(index: index, front: front, branch: "b")
                    : settleRestartPastWindow(index: index, branch: "b")
                if let served = decision.served { return .immediate(served) }
                marchTooSlow = decision.restart
                if decision.revisit {
                    switch waitRevisitingMarchRate(index: index, storesAtDecision: storesAtDecision,
                                                   budget: repositionWaitSlice, branch: "b-revisit") {
                    case .served(let source): return .immediate(source)
                    case .restart: marchTooSlow = true
                    case .timedOut, .closed: break
                    }
                }
            }
            return .restart(marchProvenDead: false, marchTooSlow: marchTooSlow)
        }
        if index >= r.0 && index <= r.1 {
            if activeProducerCovers(index),
               let waited = cache.fetchSource(index: index, timeout: sparseHoleWaitSlice, progressive: fetchesProgressively) {
                return .immediate(waited)
            }
            return .restart(marchProvenDead: false, marchTooSlow: false)
        }

        // Forward window: r.1 < index <= r.1 + forwardWaitWindow.
        let front = activeMarchFront
        var marchProvenDead = false
        var marchTooSlow = false
        if !isLive {
            stateLock.lock()
            let missIndex = _forwardMissIndex
            let missFront = _forwardMissFront
            stateLock.unlock()
            let finished = producerFinished?() ?? false
            marchProvenDead = Self.forwardWaitMarchDead(
                index: index, marchFront: front, producerFinished: finished,
                lastMissIndex: missIndex, lastMissFront: missFront)
            if marchProvenDead {
                EngineLog.emitLazy("[HLSVideoEngine] seg\(index): #169 forward-wait march dead (front=\(front) "
                               + (finished ? "producer finished" : "frozen across a full wait")
                               + "); escalating to restart", category: .session)
            }
            if decidesForwardWaitByMarchRate, !marchProvenDead {
                let storesAtDecision = marchStoreCount
                let decision = index <= front + waitWindow
                    ? marchRateDecision(index: index, front: front, branch: "c")
                    : settleRestartPastWindow(index: index, branch: "c")
                if let served = decision.served { return .immediate(served) }
                marchTooSlow = decision.restart
                if decision.revisit {
                    switch waitRevisitingMarchRate(index: index, storesAtDecision: storesAtDecision,
                                                   budget: forwardBackpressureWaitSeconds, branch: "c-revisit") {
                    case .served(let source):
                        clearForwardWaitMiss()
                        return .immediate(source)
                    case .restart:
                        marchTooSlow = true
                    case .timedOut:
                        recordForwardWaitMiss(index: index, front: activeMarchFront, serial: serial)
                        return .immediate(nil)
                    case .closed:
                        return .immediate(nil)
                    }
                }
            }
        }
        if index > front + waitWindow || marchProvenDead || marchTooSlow {
            return .restart(marchProvenDead: marchProvenDead, marchTooSlow: marchTooSlow)
        }
        return .waitForward(tookForwardWait: !isLive)
    }

    private func runRepositionLoop(index: Int, range: (Int, Int)?, highWater: Int,
                                   marchProvenDead: Bool, marchTooSlow: Bool, serial: UInt64,
                                   restart: (Int) -> Void) -> SegmentSource? {
        let rideDeadline = DispatchTime.now() + repositionRideCapSeconds
        var attempt = 0
        var firedThisCall = false
        var firedAt: DispatchTime?
        while attempt < Self.repositionMaxWaits {
            if restartActivity?() == true {
                if DispatchTime.now() > rideDeadline { break }
            } else {
                // What the request found out about a producer says nothing about the one that replaced it.
                let judged = (marchProvenDead || marchTooSlow) && restartSerial == serial
                let producerCovers = !judged && activeProducerCovers(index)
                let isLatestTarget = cache.targetIndex == index
                let orphanBackstop = attempt == Self.repositionMaxWaits - 1
                    && !firedThisCall && !producerCovers && isLatestTarget
                if isLatestTarget && ((lastRestartIndex != index && !producerCovers) || orphanBackstop) {
                    EngineLog.emitLazy(
                        "[HLSVideoEngine] seg\(index): out-of-range fetch (cache.range=\(range.map { "\($0.0)..\($0.1)" } ?? "empty") highWater=\(highWater) attempt=\(attempt + 1)/\(Self.repositionMaxWaits)), restarting producer",
                        category: .session)
                    lastRestartIndex = index
                    firedAt = DispatchTime.now()
                    noteRestartReason(index)
                    restart(index)
                    cache.resetHighWaterForRestart()
                    firedThisCall = true
                }
                attempt += 1
            }
            if let source = cache.fetchSource(index: index, timeout: repositionWaitSlice, progressive: fetchesProgressively) {
                if let firedAt {
                    let cost = Double(DispatchTime.now().uptimeNanoseconds - firedAt.uptimeNanoseconds) / 1e9
                    stateLock.lock(); _lastRestartCostSeconds = cost; stateLock.unlock()
                }
                return source
            }
            if cache.isClosed { break }
        }
        return nil
    }

    static func forwardWaitMarchDead(index: Int, marchFront: Int, producerFinished: Bool,
                                     lastMissIndex: Int, lastMissFront: Int) -> Bool {
        producerFinished || (lastMissIndex == index && lastMissFront == marchFront)
    }

    /// `serial` is from before the wait: a producer that took over during it did not miss anything yet.
    private func recordForwardWaitMiss(index: Int, front: Int, serial: UInt64) {
        withState { () -> Void in if _restartSerial == serial { _forwardMissIndex = index; _forwardMissFront = front } }
    }
    private func clearForwardWaitMiss() { withState { () -> Void in _forwardMissIndex = .min; _forwardMissFront = .min } }

    // MARK: - March Rate Policy

    func setMarchRateSettleSecondsForTesting(_ seconds: TimeInterval) { withState { _marchRateSettleSeconds = seconds } }

    func recordMarchStore(index: Int, bytes: Int, parkedBefore: Bool = false, time: Double? = nil) {
        let now = time ?? Double(DispatchTime.now().uptimeNanoseconds) / 1e9, source = sourceBytesFetched?()
        withState { () -> Void in
            _marchTracker.record(index: index, time: now, bytes: bytes, sourceBytes: source, parkedBefore: parkedBefore)
            _marchStoreCount += 1
        }
    }

    private var marchStoreCount: Int { withState { _marchStoreCount } }
    var marchRevisitDecisionsForTesting: Int { withState { _marchRevisitDecisions } }

    /// What a restart should cost before this session has measured one: two trips to the origin (the stop and the
    /// reposition), one segment at the rate the producer runs, and the rebuild between them.
    static func expectedRestartCost(firstDataSeconds: Double?, rate: Double) -> Double {
        guard let firstDataSeconds, firstDataSeconds > 0, rate > 0 else { return marchRateDefaultBudgetSeconds }
        return Swift.min(marchRateDefaultBudgetSeconds, 2 * firstDataSeconds + 1 / rate + 0.1)
    }

    static func marchRateRestarts(distance: Int, rate: Double, secondsSinceLastStore: Double, budgetSeconds: Double) -> (restart: Bool, eta: Double) {
        guard rate > 0 else { return (false, 0) }
        let eta = Swift.max(0, Double(Swift.max(0, distance)) / rate - secondsSinceLastStore)
        return (eta > budgetSeconds, eta)
    }

    private func marchRateDecision(index: Int, front: Int, branch: String, isRevisit: Bool = false)
        -> (restart: Bool, served: SegmentSource?, revisit: Bool) {
        switch marchVerdict(index: index, front: front, branch: branch, logsWait: !isRevisit) {
        case .stock: return (false, nil, false)
        case .unmeasured, .wait: return (false, nil, true)
        case .restart:
            if isRevisit { return (true, nil, false) }
            let settled = settleRestart(index: index, branch: branch)
            return (settled.restart, settled.served, false)
        }
    }

    private enum RevisitedWait { case served(SegmentSource), restart, timedOut, closed }

    private func waitRevisitingMarchRate(index: Int, storesAtDecision: Int, budget: TimeInterval, branch: String) -> RevisitedWait {
        let deadline = DispatchTime.now() + budget
        var seen = storesAtDecision, revisits = true
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return .timedOut }
            let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9
            let slice = revisits ? Swift.min(Self.marchRevisitSliceSeconds, remaining) : remaining
            if let source = cache.fetchSource(index: index, timeout: slice, progressive: fetchesProgressively) { return .served(source) }
            if cache.isClosed { return .closed }
            let stores = marchStoreCount
            guard revisits, stores != seen else { continue }
            seen = stores; withState { _marchRevisitDecisions += 1 }
            let decision = marchRateDecision(index: index, front: activeMarchFront, branch: branch, isRevisit: true)
            if let served = decision.served { return .served(served) }
            if decision.restart { return .restart }
            revisits = decision.revisit
        }
    }

    private func settleRestartPastWindow(index: Int, branch: String) -> (restart: Bool, served: SegmentSource?, revisit: Bool) {
        guard cache.targetIndex == index, isForwardJump(index) else { return (false, nil, false) }
        EngineLog.emitLazy("[HLSVideoEngine] seg\(index): march-rate restart (past the window) branch=\(branch)", category: .session)
        return (false, settleRestart(index: index, branch: branch).served, false)
    }

    private func settleRestart(index: Int, branch: String) -> (restart: Bool, served: SegmentSource?) {
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        let (previous, settle) = withState { () -> ((index: Int, time: Double)?, TimeInterval) in
            let prev = _lastJump
            if prev?.index != index { _lastJump = (index, now) }
            return (prev, _marchRateSettleSeconds)
        }
        guard let previous, previous.index != index, now - previous.time <= marchRateBurstWindowSeconds else { return (true, nil) }
        if let source = cache.fetchSource(index: index, timeout: settle, progressive: fetchesProgressively, whileTarget: true) {
            EngineLog.emitLazy("[HLSVideoEngine] seg\(index): march-rate arrived while settling branch=\(branch)", category: .session)
            return (false, source)
        }
        guard cache.targetIndex == index else {
            EngineLog.emitLazy("[HLSVideoEngine] seg\(index): march-rate superseded by seg\(cache.targetIndex) while settling branch=\(branch)", category: .session)
            return (false, nil)
        }
        return (true, nil)
    }

    private func isForwardJump(_ index: Int) -> Bool {
        let previousTarget = withState { _targetBeforeChange }
        return previousTarget >= 0 && index > previousTarget + 1
    }

    private enum MarchVerdict { case stock, unmeasured, wait, restart }

    private func marchVerdict(index: Int, front: Int, branch: String, logsWait: Bool = true) -> MarchVerdict {
        guard cache.targetIndex == index else {
            EngineLog.emitLazy("[HLSVideoEngine] seg\(index): march-rate stock reason=not-latest-target branch=\(branch)", category: .session)
            return .stock
        }
        guard isForwardJump(index) else {
            let previousTarget = withState { _targetBeforeChange }
            EngineLog.emitLazy("[HLSVideoEngine] seg\(index): march-rate stock reason=not-a-jump (prev=\(previousTarget) front=\(front)) branch=\(branch)", category: .session)
            return .stock
        }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        let highWater = writeFront, parkedSinceStore = cache.parkedSinceLastStore, restartIndex = lastRestartIndex
        let (estimate, lastStore, measuredCost): ((rate: Double, source: MarchRateTracker.Source)?, MarchRateTracker.Sample?, Double?) = withState {
            (_marchTracker.estimate(activeAnchor: restartIndex), _marchTracker.lastSample, _lastRestartCostSeconds)
        }
        guard let estimate else {
            if logsWait { EngineLog.emitLazy("[HLSVideoEngine] seg\(index): march-rate wait reason=no-measurement (front=\(front)) branch=\(branch)", category: .session) }
            return .unmeasured
        }
        let budget = measuredCost ?? Self.expectedRestartCost(
            firstDataSeconds: sourceFirstDataSeconds?(), rate: estimate.rate)
        let writing = highWater >= restartIndex ? highWater + 1 : restartIndex
        let sinceStore: Double
        if !parkedSinceStore, let lastStore, lastStore.index == writing - 1 {
            sinceStore = now - lastStore.time
        } else {
            sinceStore = 0
        }
        let decision = Self.marchRateRestarts(distance: index - writing, rate: estimate.rate, secondsSinceLastStore: sinceStore, budgetSeconds: budget)
        guard decision.restart || logsWait else { return .wait }
        EngineLog.emitLazy("[HLSVideoEngine] seg\(index): march-rate \(decision.restart ? "restart" : "wait") (front=\(front) writing=\(writing) d=\(index - front) rate=\(String(format: "%.3f", estimate.rate))/s src=\(estimate.source.rawValue) eta=\(String(format: "%.1f", decision.eta))s budget=\(String(format: "%.2f", budget))s) branch=\(branch)", category: .session)
        return decision.restart ? .restart : .wait
    }

    private func logServed(index: Int, source: SegmentSource?, totalStart: DispatchTime, restarted: Bool) -> SegmentSource? {
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - totalStart.uptimeNanoseconds) / 1_000_000
        if case .data(let bytes) = source {
            EngineLog.emitLazy("[HLSVideoEngine] seg\(index): served \(bytes.count) B (wait=\(String(format: "%.1f", elapsedMs))ms cache=\(cache.count) restarted=\(restarted))", category: .session)
        } else if source != nil {
            EngineLog.emitLazy("[HLSVideoEngine] seg\(index): serving while it is written (wait=\(String(format: "%.1f", elapsedMs))ms cache=\(cache.count) restarted=\(restarted))", category: .session)
        } else {
            EngineLog.emitLazy("[HLSVideoEngine] seg\(index): cache miss after \(String(format: "%.0f", elapsedMs))ms (cache=\(cache.count) restarted=\(restarted))", category: .session)
        }
        return source
    }

    static func residentBackwardTargetKeepsProducer(index: Int, residentFrontier: Int, activeMarchFront: Int, prefetchDepth: Int) -> Bool {
        residentFrontier >= activeMarchFront || residentFrontier - index >= prefetchDepth
    }
    /// The producer at `index` takes over from here. Only the session knows this moment: a restart asked for may be
    /// queued behind another one or dropped, and a revive is not asked for here at all (AE#1494).
    func producerRestarts(at index: Int) {
        withState { _restartSerial &+= 1; _lastRestartIndex = index; _forwardMissIndex = .min; _forwardMissFront = .min }
    }
    private var restartSerial: UInt64 { withState { _restartSerial } }
    private func activeProducerCovers(_ index: Int) -> Bool {
        activeProducerBase?().map { Self.producerMarchCovers(index: index, base: $0, front: writeFront) } ?? false
    }
    static func producerMarchCovers(index: Int, base: Int, front: Int) -> Bool { base <= index && index <= max(base, front) + forwardWaitWindow }
    /// How far the running producer itself has written. The cache's mark also counts what others stored, and protects it.
    private var writeFront: Int { activeWriteFront?() ?? cache.highestStoredIndex }
    /// `lastRestartIndex` can name a restart that is still queued.
    private var marchBase: Int { activeProducerBase?() ?? lastRestartIndex }
    private var activeMarchFront: Int { max(writeFront, marchBase) }
    func activeMarchCovers(_ index: Int) -> Bool { Self.producerMarchCovers(index: index, base: marchBase, front: writeFront) }
    private var currentSegmentCount: Int { isLive ? withState { segments.count } : segments.count }
    var segmentCount: Int { currentSegmentCount }

    func segmentDuration(at index: Int) -> Double {
        if isLive { return withState { (index >= 0 && index < segments.count) ? segments[index].durationSeconds : 0 } }
        if sequentialAppendPlaylist {
            return withState { () -> Double in
                if index >= 0, index < _seqDurations.count { return _seqDurations[index] }
                return (index >= 0 && index < segments.count) ? segments[index].durationSeconds : 0
            }
        }
        return (index >= 0 && index < segments.count) ? segments[index].durationSeconds : 0
    }

    static func segmentIndex(forPlaylistTime t: Double, durations: [Double]) -> Int {
        guard !durations.isEmpty, t > 0 else { return 0 }
        var acc = 0.0
        for (i, d) in durations.enumerated() { acc += d; if t < acc { return i } }
        return durations.count - 1
    }

    func segmentIndex(forPlaylistTime t: Double) -> Int {
        let durations = isLive ? withState { segments.map { $0.durationSeconds } } : segments.map { $0.durationSeconds }
        return Self.segmentIndex(forPlaylistTime: t, durations: durations)
    }

    func segmentIsDiscontinuous(at index: Int) -> Bool {
        if isLive { return withState { (index >= 0 && index < segments.count) ? segments[index].discontinuous : false } }
        return (index >= 0 && index < segments.count) ? segments[index].discontinuous : false
    }

    var playlistType: HLSPlaylistType { isLive ? .live : (sequentialAppendPlaylist ? .event : .vod) }
    var liveTargetSegmentDuration: Double? { isLive ? liveWindowSizing.targetSegmentDurationSeconds : nil }
    var liveBlockingReloadEnabled: Bool {
        Self.resolveLiveBlockingReload(halted: liveProductionHalted, deliveryStalled: liveDeliveryStalled,
                                       override: blockingReloadOverride, policy: liveCadencePolicy)
    }

    // MARK: - Live Outage, Delivery Stall & Rejoin

    var liveDeliveryStalled: Bool {
        let result = withState { evaluateLiveDeliveryStalledLocked() }
        if let log = result.log { EngineLog.emitLazy(log, category: .session) }
        return result.stalled
    }

    private func evaluateLiveDeliveryStalledLocked() -> (stalled: Bool, log: String?) {
        if _liveDeliveryStalledLatched { return (true, nil) }
        guard isLive, let last = _lastLiveSegmentFinalizedAt, let td = liveTargetDurationSeal.value else { return (false, nil) }
        let since = Date().timeIntervalSince(last)
        guard since > 1.5 * Double(td) else { return (false, nil) }
        _liveDeliveryStalledLatched = true
        return (true, "[HLSVideoEngine] #446 source stopped delivering (no segment finalized for \(String(format: "%.1f", since))s, TARGETDURATION \(td)s); withdrawing CAN-BLOCK-RELOAD so a held poll cannot starve a client the cache could still feed")
    }

    var liveOutageEndlist: Bool {
        let consumerTarget = cache.targetIndex, ingestCadence = liveTargetDurationFloorSeconds
        let buffered = max(0, consumerBufferedSecondsProvider?() ?? 0)
        let result = withState { evaluateLiveOutageEndlistLocked(consumerTarget: consumerTarget, ingestCadence: ingestCadence, buffered: buffered) }
        for log in result.logs { EngineLog.emitLazy(log, category: .session) }
        return result.endlist
    }

    private func evaluateLiveOutageEndlistLocked(consumerTarget: Int, ingestCadence: Double?, buffered: Double) -> (endlist: Bool, logs: [String]) {
        if _liveOutageEndlistLatched { return (true, []) }
        let total = segments.count, silence = sourceSilenceLocked(), targetDuration = liveTargetDurationSeal.value
        let late = sourceIsLateLocked(ingestCadenceSeconds: ingestCadence), cadence = cadenceSecondsLocked(ingest: ingestCadence)
        let ceiling = targetDuration.map { LiveEdgePolicy.outageCloseCeilingSeconds(targetDuration: $0, cadenceSeconds: cadence) }
        let pastCeiling = silence.flatMap { s in ceiling.map { s > $0 } } ?? false
        let runway = runwayAheadOfConsumerLocked(fetchPoint: consumerTarget), depth = runway + buffered
        let reserve = targetDuration.map { LiveEdgePolicy.outageCloseDepthReserveSeconds(targetDuration: $0) } ?? 0
        let noteWentLate = late && !_liveOutageSourceLateNoted, noteCameBack = !late && _liveOutageSourceLateNoted
        if late {
            _liveOutageEpisodeMaxSilence = Swift.max(_liveOutageEpisodeMaxSilence, silence ?? 0)
            _liveOutageEpisodeMinDepth = Swift.min(_liveOutageEpisodeMinDepth, depth)
        }
        let episodeMaxSilence = _liveOutageEpisodeMaxSilence, episodeMinDepth = _liveOutageEpisodeMinDepth
        if noteCameBack { _liveOutageEpisodeMaxSilence = 0; _liveOutageEpisodeMinDepth = .greatestFiniteMagnitude }
        _liveOutageSourceLateNoted = late
        var logs: [String] = []
        let hasDepth = consumerTarget >= 0 && depth > 0
        if isLive, noteWentLate, let silence, let targetDuration, let ceiling {
            logs.append("[VideoSegmentProvider] #446 the source has missed its cadence (quiet \(String(format: "%.2f", silence))s, "
                + (cadence.map { "it delivers every \(String(format: "%.2f", $0))s" } ?? "no rhythm measured yet, TARGETDURATION \(targetDuration)s")
                + "); "
                + (hasDepth
                   ? "the consumer is at \(consumerTarget) of \(total) and can play for \(String(format: "%.1f", depth))s without being handed anything (\(String(format: "%.1f", runway))s listed, \(String(format: "%.1f", buffered))s already in hand), and the window stays live while more than \(String(format: "%.1f", reserve))s of that is left to tell it in, and in any case no longer than \(String(format: "%.1f", ceiling))s of silence"
                   : "the consumer has nothing left to play, so there is nothing to serve as a finished asset"))
        }
        if isLive, noteCameBack {
            logs.append("[VideoSegmentProvider] #446 the source is cutting again and the window was never closed (it was quiet for \(String(format: "%.2f", episodeMaxSilence))s at the widest, and the consumer never fell below \(String(format: "%.1f", episodeMinDepth))s of playable depth against the \(String(format: "%.1f", reserve))s a close would have needed); no ENDLIST and no item swap. A source that hands its backlog over at once on the way back can still step the picture, which is not this decision's to give")
        }
        let outOfRunway = late && LiveEdgePolicy.outageCloseOnDepth(depthSeconds: depth, targetDuration: targetDuration ?? 0)
        guard isLive, hasDepth, pastCeiling || outOfRunway else { return (false, logs) }
        _liveOutageEndlistLatched = true; _liveOutageSourceLateNoted = false
        _liveOutageEpisodeMaxSilence = 0; _liveOutageEpisodeMinDepth = .greatestFiniteMagnitude
        logs.append("[VideoSegmentProvider] #446 the source stopped delivering with the consumer at \(consumerTarget) of \(total) (quiet \(String(format: "%.2f", silence ?? 0))s, \(String(format: "%.1f", depth))s of playable depth left, \(String(format: "%.1f", runway))s of it still to fetch"
            + (outOfRunway
               ? ", at or under the \(String(format: "%.1f", reserve))s the close itself needs to reach the consumer, so the wait has run out of content"
               : ", past the \(String(format: "%.1f", ceiling ?? 0))s at which the producer gives up a source that cuts nothing, so a window left open here would never be closed at all")
            + "); serving the rest of the window as a finished asset (ENDLIST) so AVPlayer keeps fetching the runway it already holds instead of striking out on an unchanged playlist")
        return (true, logs)
    }

    var liveOutageEndlistLatched: Bool { withState { _liveOutageEndlistLatched } }

    var outageRunwayAheadOfConsumer: Bool {
        let consumerTarget = cache.targetIndex
        let (latched, total) = withState { (_liveOutageEndlistLatched, segments.count) }
        return latched && consumerTarget >= 0 && consumerTarget + 1 < total
    }

    private func sourceIsLateLocked(ingestCadenceSeconds: Double?) -> Bool {
        guard let silence = sourceSilenceLocked() else { return false }
        return silence > LiveEdgePolicy.sourceLateSeconds(
            targetDuration: liveTargetDurationSeal.value ?? 0, cadenceSeconds: cadenceSecondsLocked(ingest: ingestCadenceSeconds))
    }

    private func cadenceSecondsLocked(ingest: Double?) -> Double? {
        let local = _liveDeliveryCadence.cadenceSeconds
        if let ingest, let local { return Swift.max(ingest, local) }
        return ingest ?? local
    }

    func backdateLastLiveSegmentFinalizeForTesting(bySeconds seconds: Double) {
        withState { if let last = _lastLiveSegmentFinalizedAt { _lastLiveSegmentFinalizedAt = last.addingTimeInterval(-seconds) } }
    }

    private func runwayAheadOfConsumerLocked(fetchPoint: Int) -> Double {
        guard fetchPoint >= 0, fetchPoint + 1 < segments.count else { return 0 }
        return segments[(fetchPoint + 1)...].reduce(0) { $0 + $1.durationSeconds }
    }

    private func sourceSilenceLocked() -> Double? {
        guard let last = _lastLiveSegmentFinalizedAt, let td = liveTargetDurationSeal.value, td > 0 else { return nil }
        return Date().timeIntervalSince(last)
    }

    var liveOutageProductionResumed: Bool {
        let ingestCadence = liveTargetDurationFloorSeconds
        return withState { _liveOutageEndlistLatched && !sourceIsLateLocked(ingestCadenceSeconds: ingestCadence) }
    }

    func clearLiveOutageEndlist() {
        let wasLatched = withState { () -> Bool in let prev = _liveOutageEndlistLatched; _liveOutageEndlistLatched = false; return prev }
        if wasLatched {
            EngineLog.emitLazy("[VideoSegmentProvider] #446 the source is cutting again; the window is live once more for the next item", category: .session)
        }
    }

    @discardableResult
    func armLiveRejoinStart(atOutputSeconds seconds: Double) -> (segmentIndex: Int, secondsIntoSegment: Double)? {
        let segs = withState { segments }
        guard let idx = Self.thumbnailSegmentIndex(atSeconds: seconds, segments: segs) else { return nil }
        let into = Swift.max(0, seconds - segs[idx].startSeconds)
        withState { () -> Void in _liveRejoinStart = (idx, into); _servedLiveRejoinPlacement = nil }
        return (idx, into)
    }

    func noteServedLiveRejoinPlacement(timeOffset: Double, firstVisible: Int) {
        withState { () -> Void in
            guard _servedLiveRejoinPlacement == nil, firstVisible >= 0, firstVisible < segments.count else { return }
            _servedLiveRejoinPlacement = (timeOffset, segments[firstVisible].startSeconds)
        }
    }

    var servedLiveRejoinPlacement: (timeOffset: Double, playlistStartOutputSeconds: Double)? { withState { _servedLiveRejoinPlacement } }
    func armLiveItemAxisStatement() { withState { _servedLiveItemAxisOutputSeconds = nil } }

    func noteServedLiveItemAxis(firstVisible: Int) {
        withState { () -> Void in
            guard _servedLiveItemAxisOutputSeconds == nil, firstVisible >= 0, firstVisible < segments.count else { return }
            _servedLiveItemAxisOutputSeconds = segments[firstVisible].startSeconds
        }
    }

    var servedLiveItemAxisOutputSeconds: Double? { withState { _servedLiveItemAxisOutputSeconds } }
    func clearLiveRejoinStart() { withState { _liveRejoinStart = nil } }
    var liveRejoinStart: (segmentIndex: Int, secondsIntoSegment: Double)? { withState { _liveRejoinStart } }
    var liveBlockingReloadHoldSeconds: TimeInterval { Double(3 * (withState { liveTargetDurationSeal.value } ?? 6)) }
    var sealedLiveTargetDurationSeconds: Int? { withState { liveTargetDurationSeal.value } }
    var liveProductionHalted: Bool { withState { _liveProductionHalted } }

    func markLiveProductionHalted() {
        withState { _liveProductionHalted = true }
        firstSegmentCondition.lock(); waitersHaltedForRetune = true; firstSegmentCondition.broadcast(); firstSegmentCondition.unlock()
    }

    func resumeLiveProduction() {
        withState { _liveProductionHalted = false }
        firstSegmentCondition.lock(); waitersHaltedForRetune = false; firstSegmentCondition.unlock()
    }

    var liveTargetDurationFloorSeconds: Double? { isLive ? liveCadencePolicy?.targetDurationFloorSeconds : nil }

    func currentLiveTargetDuration(maxSegmentDuration: Double) -> LiveTargetDurationDerivation {
        let cutTarget = liveWindowSizing.targetSegmentDurationSeconds
        let floor: CadenceFloorTerm = liveCadencePolicy.map { policy in
            policy.targetDurationFloorSeconds.map { CadenceFloorTerm.measured($0) } ?? .pending
        } ?? .unmeasurable
        let cutHere = liveCadencePolicy == nil
        let upstreamSegment = liveCadencePolicy?.upstreamSegmentDurationSeconds
        return LiveTargetDurationDerivation(
            value: LiveEdgePolicy.targetDurationSeconds(
                maxSegmentDuration: maxSegmentDuration, cutTargetSeconds: cutTarget,
                cadenceFloorSeconds: floor.seconds, segmentsAreCutHere: cutHere,
                upstreamSegmentSeconds: upstreamSegment),
            maxSegmentDuration: maxSegmentDuration,
            cutTargetFloor: cutTarget,
            gopHeadroomApplies: LiveEdgePolicy.gopHeadroomApplies(cutTargetSeconds: cutTarget, segmentsAreCutHere: cutHere),
            cadenceFloor: floor,
            upstreamSegment: upstreamSegment,
            selfReported: liveCadencePolicy?.selfReportedTargetDurationSeconds)
    }

    func firstServeTargetDuration(
        _ snap: (count: Int, summed: Double, maxDuration: Double),
        joinIsSpent: Bool?
    ) -> LiveTargetDurationDerivation {
        var derivation = currentLiveTargetDuration(maxSegmentDuration: snap.maxDuration)
        guard derivation.upstreamSegment != nil,
              snap.count >= LiveEdgePolicy.minStartupSegments,
              joinIsSpent == true else { return derivation }
        let backlog = liveCadencePolicy?.joinBacklogSeconds ?? 0
        let base = LiveEdgePolicy.targetDurationSeconds(
            maxSegmentDuration: snap.maxDuration, cutTargetSeconds: derivation.cutTargetFloor,
            cadenceFloorSeconds: derivation.cadenceFloor.seconds, segmentsAreCutHere: false,
            upstreamSegmentSeconds: nil)
        let paid = LiveEdgePolicy.targetDurationTheJoinCanPay(
            full: derivation.value, withoutUpstreamSegment: base, finalizedSeconds: snap.summed)
        guard paid < derivation.value else { return derivation }
        derivation.joinBound = (backlog, snap.summed, derivation.value)
        derivation.value = paid
        return derivation
    }

    private func sealLiveTargetDuration(_ derivation: LiveTargetDurationDerivation) -> Int {
        stateLock.lock()
        let resolved = liveTargetDurationSeal.resolve(candidate: derivation.value)
        stateLock.unlock()
        if resolved.didSeal { EngineLog.emitLazy("[HLSVideoEngine] \(derivation.account)", category: .session) }
        return resolved.value
    }

    func liveTargetDurationSeconds(maxSegmentDuration: Double) -> Int {
        let candidate = currentLiveTargetDuration(maxSegmentDuration: maxSegmentDuration)
        stateLock.lock()
        let resolved = liveTargetDurationSeal.resolve(candidate: candidate.value)
        stateLock.unlock()
        if resolved.didSeal { EngineLog.emitLazy("[HLSVideoEngine] \(candidate.account)", category: .session) }
        if resolved.shouldLogDrift {
            EngineLog.emitLazy(
                "[HLSVideoEngine] live TARGETDURATION remains sealed at "
                + "\(resolved.value)s, later candidate \(candidate.value)s "
                + "(max segment \(String(format: "%.3f", maxSegmentDuration))s, "
                + candidate.cadenceFloor.account
                + (candidate.upstreamSegmentAccount.map { ", " + $0 } ?? "") + ")",
                category: .session)
        }
        return resolved.value
    }

    static func resolveLiveBlockingReload(halted: Bool = false, deliveryStalled: Bool = false,
                                          override: Bool?, policy: LiveCadencePolicy?) -> Bool {
        if halted || deliveryStalled { return false }
        if let override { return override }
        if let policy { return policy.blockingReloadEnabled }
        return true
    }

    // MARK: - Live Startup Gate & Blocking Reload

    private func liveCushionSnapshot() -> (count: Int, summed: Double, maxDuration: Double) {
        stateLock.lock(); defer { stateLock.unlock() }
        var summed = 0.0
        var maxDuration = 0.0
        for seg in segments {
            summed += seg.durationSeconds
            maxDuration = max(maxDuration, seg.durationSeconds)
        }
        return (segments.count, summed, maxDuration)
    }

    private func hasBoundedStartupMedia(_ snapshot: (count: Int, summed: Double, maxDuration: Double)) -> Bool {
        if let cushion = liveEdgeCushionSeconds,
           !(LiveEdgePolicy.servedSeconds(snapshot.summed) >= cushion) { return false }
        if snapshot.count >= LiveEdgePolicy.minStartupSegments { return true }
        guard snapshot.count == 1, let minimum = singleSegmentStartupMinimumSeconds else { return false }
        return snapshot.summed.isFinite && snapshot.summed >= minimum
    }

    func waitForFirstLiveSegment(timeout: TimeInterval) -> Bool {
        guard isLive else { return true }
        let deadline = Date().addingTimeInterval(timeout)
        let enteredAt = DispatchTime.now()
        let window = liveWindowSizing.windowSegmentCount
        var degradedDeadline: Date?
        var degradedGrace: TimeInterval?
        firstSegmentCondition.lock()
        defer { firstSegmentCondition.unlock() }
        parkedWaiters += 1
        defer { parkedWaiters -= 1 }
        while true {
            if waitersCancelled || waitersHaltedForRetune { return false }
            if !didLogStartupPolicy {
                didLogStartupPolicy = true
                let grace = LiveEdgePolicy.seconds(startupGraceSeconds)
                let single = singleSegmentStartupMinimumSeconds.map(LiveEdgePolicy.seconds) ?? "off"
                let cushion = liveEdgeCushionSeconds.map(LiveEdgePolicy.seconds) ?? "off"
                EngineLog.emitLazy("[HLSVideoEngine] live startup policy: bounded=\(allowsBoundedDegradedStart) grace=\(grace) singleSegmentMinimum=\(single) holdbackFloor=\(boundedStartFloorsAtHoldback) edgeCushion=\(cushion)", category: .session)
            }
            if firstManifestServed, liveCadencePolicy != nil || firstServeLatchCoversEngineCut || livePlaylistGeneration > 0 {
                accountForRepeatServe(since: enteredAt, note: "first-serve latch")
                return true
            }
            let spent = liveCadencePolicy?.joinIsSpent
            let snap = liveCushionSnapshot()
            let target = firstServeTargetDuration(snap, joinIsSpent: spent)
            if LiveEdgePolicy.startupCushionSatisfied(segmentCount: snap.count, summedDurationSeconds: snap.summed,
                                                      targetDuration: target.value, windowSegmentCount: window,
                                                      edgeCushionSeconds: liveEdgeCushionSeconds) {
                accountForFirstServe(since: enteredAt, snapshot: snap, targetDuration: sealLiveTargetDuration(target))
                return true
            }
            if allowsBoundedDegradedStart, !boundedStartFloorsAtHoldback,
               hasBoundedStartupMedia(snap), degradedDeadline == nil {
                degradedGrace = startupGraceSeconds
                degradedDeadline = Date().addingTimeInterval(startupGraceSeconds)
            }
            if let degradedDeadline, let degradedGrace, hasBoundedStartupMedia(snap),
               fastZapGraceIsFutile(remainingSeconds: degradedDeadline.timeIntervalSinceNow) {
                let spentGrace = degradedGrace - max(0, degradedDeadline.timeIntervalSinceNow)
                accountForFirstServe(
                    since: enteredAt, snapshot: snap, targetDuration: sealLiveTargetDuration(target),
                    note: "fastZap bounded start, \(LiveEdgePolicy.seconds(degradedGrace))s grace ended after "
                        + "\(LiveEdgePolicy.seconds(spentGrace))s: next keyframe out of reach")
                return true
            }
            var effectiveDeadline = degradedDeadline.map { min(deadline, $0) } ?? deadline
            if degradedDeadline != nil {
                effectiveDeadline = min(effectiveDeadline, Date().addingTimeInterval(Self.graceReadHeadPollSeconds))
            }
            if spent == false {
                effectiveDeadline = min(effectiveDeadline, Date().addingTimeInterval(Self.joinSpentPollSeconds))
            }
            if !firstSegmentCondition.wait(until: effectiveDeadline) {
                let afterSpent = liveCadencePolicy?.joinIsSpent
                let after = liveCushionSnapshot()
                let afterTarget = firstServeTargetDuration(after, joinIsSpent: afterSpent)
                if LiveEdgePolicy.startupCushionSatisfied(segmentCount: after.count, summedDurationSeconds: after.summed,
                                                          targetDuration: afterTarget.value, windowSegmentCount: window,
                                                          edgeCushionSeconds: liveEdgeCushionSeconds) {
                    accountForFirstServe(since: enteredAt, snapshot: after, targetDuration: sealLiveTargetDuration(afterTarget))
                    return true
                }
                if let degradedDeadline, Date() >= degradedDeadline, hasBoundedStartupMedia(after) {
                    accountForFirstServe(
                        since: enteredAt, snapshot: after, targetDuration: sealLiveTargetDuration(afterTarget),
                        note: "fastZap bounded start after \(LiveEdgePolicy.seconds(degradedGrace ?? 0))s grace")
                    return true
                }
                guard Date() >= deadline else { continue }
                guard after.count > 0 else {
                    accountForUnservedFirstManifest(since: enteredAt)
                    return false
                }
                accountForFirstServe(
                    since: enteredAt, snapshot: after, targetDuration: sealLiveTargetDuration(afterTarget),
                    warning: true, note: "\(Int(timeout))s timeout (undersized startup cushion)")
                return true
            }
        }
    }

    func noteLiveReadHead(ptsSeconds: Double) {
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        stateLock.lock(); _liveReadHead.note(ptsSeconds: ptsSeconds, at: now); stateLock.unlock()
    }

    private func fastZapGraceIsFutile(remainingSeconds: TimeInterval) -> Bool {
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        stateLock.lock(); defer { stateLock.unlock() }
        guard let last = segments.last, let head = _liveReadHead.latestPtsSeconds else { return false }
        var shortest = Double.greatestFiniteMagnitude
        for seg in segments where seg.durationSeconds < shortest { shortest = seg.durationSeconds }
        guard shortest.isFinite else { return false }
        return LiveEdgePolicy.fastZapGraceIsFutile(
            openSegmentSeconds: head - (last.startSeconds + last.durationSeconds),
            shortestSegmentSeconds: shortest,
            deliveryRate: _liveReadHead.deliveryRate(
                now: now, window: LiveEdgePolicy.graceRateWindowSeconds,
                minimumSpan: LiveEdgePolicy.graceRateMinimumSpanSeconds),
            remainingGraceSeconds: remainingSeconds)
    }

    private func accountForFirstServe(since entered: DispatchTime,
                                      snapshot: (count: Int, summed: Double, maxDuration: Double),
                                      targetDuration: Int, warning: Bool = false, note: String? = nil) {
        firstManifestServed = true
        firstSegmentCondition.broadcast()
        guard !didAccountForFirstServe else {
            accountForRepeatServe(since: entered, note: note)
            return
        }
        didAccountForFirstServe = true
        let account = LiveEdgePolicy.firstServeAccount(
            waitedSeconds: Self.secondsSince(entered), segmentCount: snapshot.count,
            summedDurationSeconds: snapshot.summed, targetDuration: targetDuration,
            edgeCushionSeconds: liveEdgeCushionSeconds)
        EngineLog.emitLazy("[HLSVideoEngine] \(warning ? "WARNING: " : "")\(account)" + (note.map { ", \($0)" } ?? ""),
                       category: .session)
    }

    private func accountForRepeatServe(since entered: DispatchTime, note: String?) {
        guard !didAccountForRepeatServe else { return }
        didAccountForRepeatServe = true
        EngineLog.emitLazy("[HLSVideoEngine] repeat live manifest request held \(LiveEdgePolicy.seconds(Self.secondsSince(entered)))s"
                       + (note.map { ", \($0)" } ?? ""), category: .session)
    }

    private func accountForUnservedFirstManifest(since entered: DispatchTime) {
        guard !didAccountForFirstServe else { return }
        didAccountForFirstServe = true
        EngineLog.emitLazy("[HLSVideoEngine] WARNING: first live manifest not served after \(LiveEdgePolicy.seconds(Self.secondsSince(entered)))s: no segment was cut", category: .session)
    }

    private static func secondsSince(_ start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000_000
    }

    func cancelWaiters() {
        firstSegmentCondition.lock(); waitersCancelled = true; firstSegmentCondition.broadcast(); firstSegmentCondition.unlock()
        subtitleCondition.lock(); subtitleWaitersCancelled = true; subtitleCondition.broadcast(); subtitleCondition.unlock()
    }

    /// Signals parked WebVTT subtitle readiness waits when cues arrive or a subtitle reader finishes.
    func notifySubtitleUpdate() {
        subtitleCondition.lock(); subtitleGeneration &+= 1; subtitleCondition.broadcast(); subtitleCondition.unlock()
    }

    func liveContinuationPoint() -> (nextIndex: Int, outputEndSeconds: Double) {
        withState { (segments.count, segments.last.map { $0.startSeconds + $0.durationSeconds } ?? 0) }
    }

    func waitForLiveSegment(index: Int, timeout: TimeInterval) -> Bool {
        guard isLive else { return true }
        let deadline = Date().addingTimeInterval(timeout)
        firstSegmentCondition.lock(); defer { firstSegmentCondition.unlock() }
        parkedWaiters += 1; defer { parkedWaiters -= 1 }
        while true {
            if waitersCancelled || waitersHaltedForRetune { return false }
            if withState({ segments.count }) > index { return true }
            if !firstSegmentCondition.wait(until: min(deadline, Date().addingTimeInterval(Self.liveHoldRecheckSeconds))) {
                if Date() >= deadline { return withState { segments.count } > index }
                if liveDeliveryStalled { return false }
            }
        }
    }

    // MARK: - I-Frame & Master Playlist Attributes

    func setIFrameSource(_ source: IFrameSegmentSource?) { iFrameSourceBox.withLockUnchecked { $0 = source } }
    private var iFrameSource: IFrameSegmentSource? { iFrameSourceBox.withLockUnchecked { $0 } }
    var iFrameRenditionServed: Bool { iFrameSource != nil }
    var iFrameRenditionFormat: IFrameRenditionFormat? { iFrameSource?.format }
    func iFrameInitSegment() -> Data? { iFrameSource?.initSegment() }
    func iFrameSegment(at index: Int, isAbandoned: @escaping () -> Bool) -> Data? { iFrameSource?.fragment(at: index, isAbandoned: isAbandoned) }

    var masterCodecs: String? { codecsString }
    var masterSupplementalCodecs: String? { supplementalCodecsString }
    var masterResolution: (width: Int, height: Int)? { (resolution.0, resolution.1) }
    var masterVideoRange: HLSVideoRange? { videoRange }
    var masterVideoLayout: String? { videoLayout }
    var masterAverageBandwidth: Int? { sourceBitrate > 0 ? Int(sourceBitrate) : 25_000_000 }
    var masterBandwidth: Int? {
        Self.declaredPeakBandwidth(averageBandwidth: masterAverageBandwidth ?? 25_000_000,
                                   sourcePeakBitrate: sourcePeakBitrate, bridgedAudioPeakBitrate: bridgedAudioPeakBitrate)
    }
    var masterFrameRate: Double? { frameRate }
    var masterHDCPLevel: String? { hdcpLevel }
    var masterClosedCaptions: String? { "NONE" }

    static func measuredPeakCeiling(averageBandwidth: Int) -> Int { min(max(averageBandwidth * 4, 40_000_000), 160_000_000) }
    static func declaredPeakBandwidth(averageBandwidth: Int, sourcePeakBitrate: Int64?, bridgedAudioPeakBitrate: Int64) -> Int {
        let estimate = max(averageBandwidth * 2, 5_000_000)
        guard let peak = sourcePeakBitrate, peak > 0 else { return estimate }
        let measured = Double(peak) * measuredPeakHeadroom + Double(max(0, bridgedAudioPeakBitrate))
        return max(estimate, Int(min(measured, Double(measuredPeakCeiling(averageBandwidth: averageBandwidth)))))
    }

    var masterAudioRendition: (language: String?, name: String)? {
        if let rendition = languageOrAtmosRendition, let served = audioMenuChoices.first(where: { $0.trackID == servedAudioTrackID }) {
            return (language: rendition.language, name: served.name)
        }
        return languageOrAtmosRendition
    }
    private var languageOrAtmosRendition: (language: String?, name: String)? {
        if let audioLanguage { return (language: audioLanguage, name: Locale.current.localizedString(forIdentifier: audioLanguage) ?? audioLanguage) }
        return audioIsAtmosStreamCopy ? (language: nil, name: Self.untaggedAtmosRenditionName) : nil
    }
    var masterAudioAlternates: [AudioRenditionChoice] {
        guard masterAudioRendition != nil, audioMenuChoices.contains(where: { $0.trackID == servedAudioTrackID }) else { return [] }
        return audioMenuChoices.filter { $0.trackID != servedAudioTrackID }
    }
    static func uniquelyNamed(_ choices: [AudioRenditionChoice]) -> [AudioRenditionChoice] {
        var taken: Set<String> = []
        return choices.map { choice -> AudioRenditionChoice in
            var name = choice.name, n = 2
            while taken.contains(name) { name = "\(choice.name) \(n)"; n += 1 }
            taken.insert(name)
            return AudioRenditionChoice(trackID: choice.trackID, language: choice.language, name: name, channels: choice.channels)
        }
    }
    var masterAudioChannels: String? {
        guard masterAudioRendition != nil else { return nil }
        if audioIsAtmosStreamCopy { return Self.atmosChannelsAttribute }
        return audioChannelCount.flatMap { $0 > 0 ? String($0) : nil }
    }

    // MARK: - Native Subtitle Renditions

    var nativeSubtitleRenditions: [(ordinal: Int, language: String?, name: String, isForced: Bool)] {
        nativeSubStores.indices.map { i -> (ordinal: Int, language: String?, name: String, isForced: Bool) in
            if i < nativeSubRenditionInfos.count {
                let info = nativeSubRenditionInfos[i]
                return (ordinal: i, language: info.language, name: info.name, isForced: info.isForced)
            }
            let lang = i < nativeSubLanguages.count ? nativeSubLanguages[i] : nil
            return (ordinal: i, language: lang, name: lang.flatMap { Locale.current.localizedString(forIdentifier: $0) } ?? "Subtitle \(i + 1)", isForced: false)
        }
    }
    var nativeSubtitleHearingImpairedOrdinals: Set<Int> { Set(nativeSubRenditionInfos.indices.filter { nativeSubRenditionInfos[$0].isHearingImpaired }) }
    func nativeSubtitleServesEmptyByDesign(ordinal: Int) -> Bool { ordinal >= 0 && ordinal < nativeSubStores.count && nativeSubStores[ordinal].servesEmptyByDesign }

    func nativeSubtitleVTT(ordinal: Int, segmentIndex: Int) -> NativeSubtitleVTTResponse {
        guard ordinal >= 0, ordinal < nativeSubStores.count else { return .missing }
        let store = nativeSubStores[ordinal]
        if store.servesSilently, nativeSubtitleWholeProgram { return .ready(WebVTTBuilder.body(cues: [])) }
        if nativeSubtitleWholeProgram { return wholeProgramSubtitleVTT(store: store, ordinal: ordinal) }
        guard let (start, end) = withState({ () -> (Double, Double)? in
            guard segmentIndex >= 0, segmentIndex < segments.count else { return nil }
            let s = segments[segmentIndex].startSeconds; return (s, s + segments[segmentIndex].durationSeconds)
        }) else { return .missing }
        if store.servesSilently || store.wholeProgramServe == .failedFill { return .ready(WebVTTBuilder.segment(cues: [], segmentStart: start)) }
        if store.wholeProgramServe == .retryLater { store.noteRefusedWhilePending() }
        let deadline = Date().addingTimeInterval(3.0), waits = store.waitsForFill
        if !waits { noteServedWithoutFill(store: store, ordinal: ordinal) }
        var waitStep: TimeInterval = 0.025
        while waits {
            let mark = subtitleWaitMark()
            guard !mark.cancelled else { break }
            let readMax = store.readMaxCueEnd()
            guard !store.isFinished, readMax < end, (end <= readMax + 30.0 || readMax <= 0), Date() < deadline else { break }
            guard awaitSubtitleChange(after: mark.generation, deadline: deadline, slice: waitStep) else { break }
            waitStep = min(0.10, waitStep * 2)
        }
        let cues = stripMarkupIfNeeded(store.cuesInWindow(start: start, end: end))
        EngineLog.emitLazy("[HLSVideoEngine] subtitle .vtt ord=\(ordinal) seg=\(segmentIndex) win=[\(String(format: "%.1f", start)),\(String(format: "%.1f", end))) inWin=\(cues.count) readMax=\(String(format: "%.1f", store.readMaxCueEnd()))", category: .hlsServer, level: .verbose)
        return .ready(WebVTTBuilder.segment(cues: cues, segmentStart: start))
    }

    private func wholeProgramSubtitleVTT(store: NativeSubtitleCueStore, ordinal: Int) -> NativeSubtitleVTTResponse {
        var serve = store.wholeProgramServe
        if serve == .waitForReader, store.waitsForFill {
            let deadline = Date().addingTimeInterval(30.0)
            var waitStep: TimeInterval = 0.025
            while serve == .waitForReader, Date() < deadline {
                let mark = subtitleWaitMark()
                guard !mark.cancelled else { break }
                serve = store.wholeProgramServe
                guard serve == .waitForReader, awaitSubtitleChange(after: mark.generation, deadline: deadline, slice: waitStep) else { break }
                waitStep = min(0.10, waitStep * 2); serve = store.wholeProgramServe
            }
        }
        switch serve {
        case .retryLater:
            store.noteRefusedWhilePending()
            EngineLog.emitLazy("[HLSVideoEngine] AE#984: whole-program subtitle .vtt ord=\(ordinal) requested before its sidecar is decoded; answering 404 so AVPlayer asks again", category: .hlsServer)
            return .missing
        case .waitForReader where !store.waitsForFill: noteServedWithoutFill(store: store, ordinal: ordinal)
        case .waitForReader: return .pending
        case .failedFill: return .ready(WebVTTBuilder.body(cues: []))
        case .complete: break
        }
        let shift = currentShiftSeconds(); store.setShiftSeconds(shift)
        let cues = stripMarkupIfNeeded(store.allCues())
        EngineLog.emitLazy("[HLSVideoEngine] whole-program subtitle .vtt ord=\(ordinal) cues=\(cues.count) finished=\(store.isFinished) shift=\(String(format: "%.2f", shift)) first=\(cues.first.map { String(format: "%.1f", $0.start) } ?? "-") last=\(cues.last.map { String(format: "%.1f", $0.end) } ?? "-")", category: .hlsServer)
        return .ready(WebVTTBuilder.body(cues: cues))
    }

    private func subtitleWaitMark() -> (generation: UInt64, cancelled: Bool) {
        subtitleCondition.lock(); defer { subtitleCondition.unlock() }
        return (subtitleGeneration, subtitleWaitersCancelled)
    }

    private func awaitSubtitleChange(after mark: UInt64, deadline: Date, slice: TimeInterval) -> Bool {
        subtitleCondition.lock(); defer { subtitleCondition.unlock() }
        guard !subtitleWaitersCancelled else { return false }
        if subtitleGeneration == mark { _ = subtitleCondition.wait(until: min(deadline, Date().addingTimeInterval(slice))) }
        return !subtitleWaitersCancelled
    }

    private func noteServedWithoutFill(store: NativeSubtitleCueStore, ordinal: Int) {
        guard store.noteServedWithoutFill() else { return }
        EngineLog.emitLazy("[HLSVideoEngine] AE#1052 subtitle rendition ord=\(ordinal) is a bitmap track no OCR worker fills; its segments are served at once, without the readiness wait", category: .hlsServer)
    }

    private func stripMarkupIfNeeded(_ cues: [(start: Double, end: Double, text: String)]) -> [(start: Double, end: Double, text: String)] {
        guard stripASSMarkupInVTT else { return cues }
        return cues.compactMap { c -> (start: Double, end: Double, text: String)? in
            SubtitleRectText.plainText(fromASSEventLine: c.text).map { (c.start, c.end, $0) }
        }
    }
}
