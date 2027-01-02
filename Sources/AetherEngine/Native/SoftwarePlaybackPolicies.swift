import Darwin
import Foundation
import os
import AetherLibavcodec
import AetherLibavutil

// MARK: - Flush recovery & keyframe ledger

enum FlushRecoveryTrigger: String, Sendable, CaseIterable {
    case videoQueueRequiresFlush, videoQueueFailed, audioRendererFailed
}

enum FlushRecoveryPolicy {
    enum Action: Equatable, Sendable { case ignore, reposition, flushVideoOnly, flushAudioOnly, deferToForeground }

    struct State: Sendable {
        var stopRequested = false, hasSource = true, seekInFlight = false, recoveryPending = false
        var backgroundAudioOnly = false, firstFramePresented = true, canReposition = true
        var framesPresentedSinceLastVideoRecovery: Int? = nil, lastVideoRecovery: Action? = nil
        var videoGapSeconds: Double? = nil, audioLeadSeconds: Double = 0, secondsSinceLastReposition: Double? = nil
        var repositionBackoffSeconds = FlushRecoveryPolicy.repositionBackoffSeconds, audioFlushesInWindow = 0
    }

    static let repositionBackoffSeconds: Double = 3, audioFlushWindowSeconds: Double = 10, maxAudioFlushesPerWindow = 3
    static func videoGapOutlastsAudioLead(gap: Double?, lead: Double) -> Bool { gap.map { $0 > lead } ?? true }
    static func videoQueueNeedsFlush(requiresFlush: Bool, failed: Bool) -> Bool { requiresFlush || failed }
    static func decide(_ trigger: FlushRecoveryTrigger, _ s: State) -> Action {
        guard !s.stopRequested, s.hasSource, !s.seekInFlight, !s.recoveryPending else { return .ignore }
        switch trigger {
        case .audioRendererFailed: return s.audioFlushesInWindow >= maxAudioFlushesPerWindow ? .ignore : .flushAudioOnly
        case .videoQueueRequiresFlush, .videoQueueFailed:
            if s.backgroundAudioOnly { return .deferToForeground }
            guard s.firstFramePresented else { return .ignore }
            if s.framesPresentedSinceLastVideoRecovery == 0 { return s.lastVideoRecovery == .reposition ? .flushVideoOnly : .ignore }
            guard s.canReposition, videoGapOutlastsAudioLead(gap: s.videoGapSeconds, lead: s.audioLeadSeconds) else { return .flushVideoOnly }
            if let since = s.secondsSinceLastReposition, since < s.repositionBackoffSeconds { return .flushVideoOnly }
            return .reposition
        }
    }
}

final class SWKeyframeLedger: @unchecked Sendable {
    private struct Storage: Sendable { var pending: [Double] = [], awaitingKeyframe = false, droppedWhileAwaiting = 0 }
    private let state = OSAllocatedUnfairLock(initialState: Storage())
    /// AE#1152: up to 60 s at 240 fps = 14,400 keyframes.
    static let capacity = 16_384, gateDropLimit = 4096
    enum GateVerdict: Equatable, Sendable { case pass, drop, passAndOpen }

    func noteKeyframeRead(pts: Double) {
        guard pts.isFinite else { return }
        state.withLock { s in s.pending.append(pts); if s.pending.count > Self.capacity { s.pending.removeFirst(s.pending.count - Self.capacity) } }
    }
    func noteHandedToDecoder(pts: Double, isKeyframe: Bool) {
        guard isKeyframe, pts.isFinite else { return }
        state.withLock { $0.pending.removeAll { $0 <= pts } }
    }
    func noteDropped(pts: Double, isKeyframe: Bool) {
        guard isKeyframe, pts.isFinite else { return }
        state.withLock { s in if let i = s.pending.firstIndex(of: pts) { s.pending.remove(at: i) } }
    }
    var nextKeyframe: Double? { state.withLock { $0.pending.first } }
    var isAwaitingKeyframe: Bool { state.withLock { $0.awaitingKeyframe } }
    func requireKeyframe() { state.withLock { $0.awaitingKeyframe = true; $0.droppedWhileAwaiting = 0 } }
    func discardPending() { state.withLock { $0.pending.removeAll() } }
    func reset() { state.withLock { $0.pending.removeAll(); $0.awaitingKeyframe = false; $0.droppedWhileAwaiting = 0 } }
    func gate(isKeyframe: Bool) -> GateVerdict {
        state.withLock { s -> GateVerdict in
            guard s.awaitingKeyframe else { return .pass }
            if isKeyframe || s.droppedWhileAwaiting >= Self.gateDropLimit { s.awaitingKeyframe = false; return .passAndOpen }
            s.droppedWhileAwaiting += 1
            return .drop
        }
    }
}

// MARK: - Live join placement & holdback (AE#813, AE#844, AE#882)

struct SoftwareLiveJoinPolicy: Equatable {
    static let leadSeconds: Double = 4, minimumSettleSeconds: TimeInterval = 0.3, maximumSettleSeconds: TimeInterval = 1.5
    static let calmWindowSeconds: TimeInterval = 0.25, calmGrowthRatio: Double = 1.5, minimumSkipSeconds: Double = 2
    static let maximumAlignmentWaitSeconds: TimeInterval = 3, maximumAlignmentSkipSeconds: Double = 6

    enum Decision: Equatable { case fromStart, place(targetPts: Double) }
    enum Alignment: Equatable { case stay, snap, wait }

    private var firstObservedAt: TimeInterval? = nil, windowStartPts: Double? = nil, windowStartAt: TimeInterval? = nil

    mutating func observe(firstPts: Double, newestPts: Double, at now: TimeInterval,
                          leadSeconds: Double = Self.leadSeconds, minimumSpanSeconds: Double? = nil) -> Decision? {
        guard let firstObservedAt, let windowStartPts, let windowStartAt else {
            self.firstObservedAt = now; self.windowStartPts = newestPts; self.windowStartAt = now
            return nil
        }
        let elapsed = now - firstObservedAt
        var settled = elapsed >= Self.maximumSettleSeconds
        if !settled, elapsed >= Self.minimumSettleSeconds, now - windowStartAt >= Self.calmWindowSeconds {
            if newestPts - windowStartPts <= (now - windowStartAt) * Self.calmGrowthRatio { settled = true }
            else { self.windowStartPts = newestPts; self.windowStartAt = now }
        }
        guard settled else { return nil }
        let span = newestPts - firstPts
        if let minimum = minimumSpanSeconds, !(span >= minimum), elapsed < Self.maximumSettleSeconds + minimum { return nil }
        guard span.isFinite, span >= leadSeconds + Self.minimumSkipSeconds else { return .fromStart }
        return .place(targetPts: newestPts - leadSeconds)
    }

    static func dropsAudioBeforeFirstKeyframe(waited: TimeInterval, droppedSpanSeconds: Double) -> Bool {
        waited < maximumAlignmentWaitSeconds && !(droppedSpanSeconds >= maximumAlignmentSkipSeconds)
    }
    static func alignmentLead(cursorPts: Double?, newestPts: Double) -> Double? {
        guard let cursorPts, cursorPts.isFinite, newestPts.isFinite else { return nil }
        return min(AudioLookaheadPolicy.rebufferResumeLeadSeconds, max(0, newestPts - cursorPts))
    }
    static func alignment(cursorSeq: Int, keyframe: (seq: Int, pts: Double)?, wantedLead: Double?,
                          newestPts: Double, waited: TimeInterval, sourceEnded: Bool) -> Alignment {
        let giveUp = sourceEnded || waited >= maximumAlignmentWaitSeconds
        guard let keyframe else { return giveUp ? .stay : .wait }
        guard keyframe.seq > cursorSeq else { return .stay }
        guard !giveUp, let wantedLead, newestPts.isFinite else { return .snap }
        return newestPts - keyframe.pts >= wantedLead ? .snap : .wait
    }
}

struct SoftwareLiveHoldback: Equatable, Sendable {
    let deliveryUnitSeconds: Double?, edgeCushionSeconds: Double?
    static let continuous = SoftwareLiveHoldback(deliveryUnitSeconds: nil)
    static let maximumLeadSeconds: Double = 45, resumeSlackSeconds: Double = 2
    init(deliveryUnitSeconds: Double?, edgeCushionSeconds: Double? = nil) {
        self.deliveryUnitSeconds = deliveryUnitSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.edgeCushionSeconds = LiveEdgePolicy.edgeCushion(edgeCushionSeconds)
    }
    var joinLeadSeconds: Double {
        let own = deliveryUnitSeconds.map { Swift.min(Swift.max(SoftwareLiveJoinPolicy.leadSeconds, 1.5 * $0 + 1), Self.maximumLeadSeconds) }
            ?? SoftwareLiveJoinPolicy.leadSeconds
        return Swift.max(own, edgeCushionSeconds ?? 0)
    }
    var landingHoldbackSeconds: Double {
        deliveryUnitSeconds == nil && edgeCushionSeconds == nil ? AudioLookaheadPolicy.rebufferResumeLeadSeconds : joinLeadSeconds
    }
    var resumeCushionSeconds: Double? {
        [deliveryUnitSeconds.map { Swift.min($0 + Self.resumeSlackSeconds, joinLeadSeconds) }, edgeCushionSeconds].compactMap { $0 }.max()
    }
    /// Measured on 10 s segments: session sits up to `lead + unit` (25.5 s after 17 s landing).
    var edgeHoldbackSeconds: Double? {
        if let unit = deliveryUnitSeconds { return joinLeadSeconds + unit }
        return edgeCushionSeconds == nil ? nil : joinLeadSeconds
    }
    var resumeCatchUpSpanSeconds: Double { (edgeHoldbackSeconds ?? joinLeadSeconds) + SoftwareLiveJoinPolicy.minimumSkipSeconds }
    static func deliveryUnit(segmentDuration: Double?, closedCadence: Double?) -> Double? {
        [segmentDuration, closedCadence].compactMap { $0 }.filter { $0.isFinite && $0 > 0 }.max()
    }
}

/// A live source whose sound goes on without its picture: after a reconnect the picture can be a stream this session does not
/// decode, and only a new load finds it.
struct LivePictureLoss {
    static let limitSeconds = 5.0
    /// A longer step between two sound packets is a hole or a new clock, not sound.
    static let longestStepSeconds = 0.5
    /// Pictures that follow one another within a second make it a moving picture. A radio channel's still can come every
    /// ten seconds, and its sound alone is no loss.
    static let movingPictures = 10, movingStepSeconds = 1.0
    private var picturesInFlow = 0
    /// By sound track, because the one that plays can be another than the first, and tracks can arrive far apart.
    private var tracks: [Int32: (newest: Double, alone: Double)] = [:]
    private var soundAlone: Double { tracks.values.map(\.alone).max() ?? 0 }

    mutating func notePicture() {
        if picturesInFlow < Self.movingPictures { picturesInFlow = soundAlone < Self.movingStepSeconds ? picturesInFlow + 1 : 1 }
        for track in tracks.keys { tracks[track]?.alone = 0 }
    }
    /// True when the picture is lost.
    mutating func noteSound(stream: Int32, pts: Double) -> Bool {
        var track = tracks[stream] ?? (newest: pts, alone: 0)
        let step = pts - track.newest
        if step > 0, step <= Self.longestStepSeconds { track.alone += step }
        // Packets can come a little out of order. A step back that is longer is a new clock.
        if !(step <= 0 && step >= -Self.longestStepSeconds) { track.newest = pts }
        tracks[stream] = track
        return picturesInFlow >= Self.movingPictures && track.alone >= Self.limitSeconds
    }
}

// MARK: - Audio look-ahead & rebuffer policy (#107, AE#1025, AE#1121, AE#1168)

enum AudioLookaheadPolicy {
    static let targetLeadSeconds = 4.0, preArmPacketBudget = 64
    static let underrunPauseLeadSeconds = 0.15, rebufferResumeLeadSeconds = 2.0
    static let starvedLeadSeconds = -1.0, minimumSourceWaitSeconds = 0.05, maximumVODWaitSeconds = 0.25

    enum Verdict: Equatable { case feed, stop }
    enum ClockAction: Equatable { case none, pauseForRebuffer, resume }

    /// How far a live session is fed when its sound has a hole or it has none: the picture that came meanwhile plays on, and
    /// only a source that sends neither stops the clock.
    static let soundHoleSeconds = 1.0
    /// `newestAtLastSound` is the newest media at the time the last sound came. A stream can send its picture seconds ahead of
    /// its sound, so how far the picture is ahead does not tell late sound from missing sound. Picture that came since does.
    static func fedUntil(audio: Double, newest: Double, newestAtLastSound: Double?, atRingEnd: Bool) -> Double {
        guard atRingEnd, soundIsMissing(newest: newest, newestAtLastSound: newestAtLastSound) else { return audio }
        return audio.isFinite ? Swift.max(audio, newest) : newest
    }
    /// Nil `newestAtLastSound`: the session has no sound.
    static func soundIsMissing(newest: Double, newestAtLastSound: Double?) -> Bool {
        guard newest.isFinite else { return false }
        return newestAtLastSound.map { newest - $0 > soundHoleSeconds } ?? true
    }

    static func pauseArmOpens(wasOpen: Bool, lead: Double) -> Bool {
        wasOpen || lead >= rebufferResumeLeadSeconds || lead <= starvedLeadSeconds
    }
    static func clockAction(
        rebuffering: Bool, lastFedAudioPTS: Double, clockSeconds: Double, atRingEnd: Bool, sourceEnded: Bool,
        bufferedAheadSeconds: Double = .infinity, resumeCushionSeconds: Double? = nil
    ) -> ClockAction {
        let lead = lastFedAudioPTS.isFinite ? lastFedAudioPTS - clockSeconds : 0
        if rebuffering {
            if sourceEnded { return .resume }
            guard lead >= rebufferResumeLeadSeconds else { return .none }
            if let cushion = resumeCushionSeconds, !(bufferedAheadSeconds >= cushion) { return .none }
            return .resume
        }
        return (atRingEnd && !sourceEnded && lead < underrunPauseLeadSeconds) ? .pauseForRebuffer : .none
    }
    static func rebufferProgress(
        lastFedAudioPTS: Double, clockSeconds: Double,
        bufferedAheadSeconds: Double = .infinity, resumeCushionSeconds: Double? = nil
    ) -> RebufferProgress {
        let lead = lastFedAudioPTS.isFinite && clockSeconds.isFinite ? lastFedAudioPTS - clockSeconds : 0
        let leadReading = RebufferProgress(bufferedSeconds: lead, targetSeconds: rebufferResumeLeadSeconds)
        guard let cushion = resumeCushionSeconds, bufferedAheadSeconds != .infinity else { return leadReading }
        let cushionReading = RebufferProgress(
            bufferedSeconds: bufferedAheadSeconds.isNaN ? 0 : bufferedAheadSeconds, targetSeconds: cushion)
        guard let cf = cushionReading.fraction, let lf = leadReading.fraction else { return leadReading }
        return cf < lf ? cushionReading : leadReading
    }
    static func directLiveClockAction(
        rebuffering: Bool, clockRunning: Bool, lastFedAudioPTS: Double, clockSeconds: Double, sourceDry: () -> Bool
    ) -> ClockAction {
        guard lastFedAudioPTS.isFinite, clockSeconds.isFinite else { return .none }
        let lead = lastFedAudioPTS - clockSeconds
        if rebuffering { if lead >= rebufferResumeLeadSeconds { return .resume }; guard clockRunning else { return .none } }
        return lead < underrunPauseLeadSeconds && sourceDry() ? .pauseForRebuffer : .none
    }
    static func sourceWaitSeconds(
        clockArmed: Bool, clockRunning: Bool, lastFedAudioPTS: Double, clockSeconds: Double, rate: Float,
        pauseLeadSeconds: Double = underrunPauseLeadSeconds
    ) -> TimeInterval? {
        guard clockArmed, clockRunning, rate > 0, lastFedAudioPTS.isFinite, clockSeconds.isFinite else { return nil }
        return max((lastFedAudioPTS - clockSeconds - pauseLeadSeconds) / Double(rate), minimumSourceWaitSeconds)
    }
    static func leadReached(lastFedAudioPTS: Double, clockSeconds: Double, targetLeadSeconds: Double) -> Bool {
        decide(clockArmed: true, preArmPacketsFed: 0, lastFedAudioPTS: lastFedAudioPTS,
               clockSeconds: clockSeconds, targetLeadSeconds: targetLeadSeconds) == .stop
    }
    static func decide(
        clockArmed: Bool, preArmPacketsFed: Int, lastFedAudioPTS: Double, clockSeconds: Double,
        targetLeadSeconds: Double = targetLeadSeconds
    ) -> Verdict {
        guard clockArmed else { return preArmPacketsFed < preArmPacketBudget ? .feed : .stop }
        return (lastFedAudioPTS.isFinite ? lastFedAudioPTS - clockSeconds : 0) < targetLeadSeconds ? .feed : .stop
    }
}

final class AudioLookaheadState: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (cursor: 0, lastFedPTS: Double.nan))
    func reset(to seq: Int) { state.withLock { $0 = (seq, .nan) } }
    var current: Int { state.withLock { $0.cursor } }
    var lastFedAudioPTS: Double { state.withLock { $0.lastFedPTS } }
    func align(to seq: Int) -> Int {
        state.withLock { s -> Int in if s.cursor < seq { s.cursor = seq; s.lastFedPTS = .nan }; return s.cursor }
    }
    func advance(from old: Int, fedPTS: Double?) -> Bool {
        state.withLock { s -> Bool in
            guard s.cursor == old else { return false }
            s.cursor = old + 1; if let fedPTS { s.lastFedPTS = fedPTS }; return true
        }
    }
}

// MARK: - Software path escalation (AE#561, AE#627, AE#629, AE#990)

/// A native session rebuilt on the software path after AVPlayer refused its media (AE#561),
/// published through `AetherEngine.softwarePathEscalations` (AE#629).
public struct SoftwarePathEscalationEvent: Sendable, Equatable {
    /// The failure absorbed by the rebuild.
    public let absorbedFailure: PlaybackErrorInfo
    /// Session position in seconds where the rebuild resumes.
    public let positionSeconds: Double
    /// True when `load()` was still waiting on startup and continues across the rebuild.
    public let duringStartup: Bool

    public init(absorbedFailure: PlaybackErrorInfo, positionSeconds: Double, duringStartup: Bool) {
        self.absorbedFailure = absorbedFailure
        self.positionSeconds = positionSeconds
        self.duringStartup = duringStartup
    }
}

enum SoftwarePathEscalation {
    struct Request: Equatable, Sendable { let domain: String, code: Int, message: String, positionSeconds: Double }

    final class Budget: @unchecked Sendable {
        private let spent = OSAllocatedUnfairLock(initialState: false)
        var isSpent: Bool { spent.withLock { $0 } }
        func take() -> Bool { spent.withLock { f -> Bool in if f { return false }; f = true; return true } }
    }

    struct Availability: Equatable, Sendable {
        let alreadyEscalated: Bool, preferredDecodePath: DecodePath, nativeRemoteHLS: Bool
        var hostAllowsEscalation: Bool = true, finitePlaylist: Bool = false, rebuildPossible: Bool = true
    }

    struct Takeover {
        let supersededGeneration: UInt64, rebuild: Task<Void, Error>
        var rebuildGeneration: UInt64 { supersededGeneration &+ 1 }
    }

    static let mediaErrorDomain = "CoreMediaErrorDomain"
    static let videoConfigurationErrorDomain = "AetherEngine.VideoConfiguration"
    static let liveJoinErrorDomain = "AetherEngine.LiveJoin"
    static let h264HDRMediaPlaylistErrorDomain = "AetherEngine.H264HDRMediaPlaylist"

    /// Measured on Apple TV 4K (A10X): H.264 Main PQ on media playlist to SDR panel scored SSIM 0.54 vs 0.87 on SW path.
    #if os(tvOS)
    static let mediaPlaylistMisconvertsH264HDR = true
    #else
    static let mediaPlaylistMisconvertsH264HDR = false
    #endif

    struct MediaPlaylistRoute: Equatable, Sendable {
        let isH264: Bool, sourceIsHDR: Bool, servingMasterPlaylist: Bool, panelKnownInSDR: Bool
    }

    static func panelKnownInSDR(refusalLatched: Bool, displayEligibleForHDR: Bool?) -> Bool {
        refusalLatched || displayEligibleForHDR == false
    }

    static func h264HDRMediaPlaylistGoesToSoftware(
        _ route: MediaPlaylistRoute, mediaPlaylistMisconverts: Bool = mediaPlaylistMisconvertsH264HDR
    ) -> Bool {
        mediaPlaylistMisconverts && route.isH264 && route.sourceIsHDR && !route.servingMasterPlaylist && route.panelKnownInSDR
    }

    static func shouldEscalate(errorDomain: String?, availability: Availability?) -> Bool {
        guard let availability, !availability.alreadyEscalated, availability.hostAllowsEscalation,
              availability.rebuildPossible, availability.preferredDecodePath == .automatic,
              !availability.nativeRemoteHLS || availability.finitePlaylist else { return false }
        return errorDomain == mediaErrorDomain || errorDomain == liveJoinErrorDomain
            || errorDomain == videoConfigurationErrorDomain || errorDomain == h264HDRMediaPlaylistErrorDomain
    }
}

// MARK: - Clock anchor, keyframe snap, paused-first-frame & end-of-media clock

enum SWClockAnchorPolicy {
    static let toleranceSeconds: Double = 2.0
    struct Resolution: Equatable { let anchorSeconds: Double, sessionZeroSeconds: Double }

    static func resolve(initialSeconds: Double, firstSampleSeconds: Double,
                        toleranceSeconds: Double = SWClockAnchorPolicy.toleranceSeconds) -> Resolution {
        guard firstSampleSeconds.isFinite, firstSampleSeconds - initialSeconds > toleranceSeconds else {
            return Resolution(anchorSeconds: initialSeconds, sessionZeroSeconds: 0)
        }
        return Resolution(anchorSeconds: firstSampleSeconds, sessionZeroSeconds: max(0, firstSampleSeconds - initialSeconds))
    }
    static func resumeSessionZero(sourceOriginSeconds: Double,
                                  toleranceSeconds: Double = SWClockAnchorPolicy.toleranceSeconds) -> Double {
        sourceOriginSeconds.isFinite && sourceOriginSeconds > toleranceSeconds ? sourceOriginSeconds : 0
    }
    static func sourceSeconds(forSession seconds: Double, sessionZeroSeconds: Double) -> Double {
        seconds.isFinite && sessionZeroSeconds.isFinite && sessionZeroSeconds > 0 ? seconds + sessionZeroSeconds : seconds
    }
    static func shouldArmFromParkedVideo(clockArmed: Bool, isPlaying: Bool,
                                         rendererReadyForMoreData: Bool, audioArmingStillPossible: Bool) -> Bool {
        !clockArmed && isPlaying && !rendererReadyForMoreData && !audioArmingStillPossible
    }
}

enum SWKeyframeSnap {
    nonisolated(unsafe) static var enabled = true
    /// Measured on Apple TV 4K (A15) 4K AV1 +30 s seeks: 0.13-0.54 s snapped vs 2.5-4.6 s exact.
    static let reachSeconds: Double = 10

    static func snappedSeconds(target: Double, current: Double, keyframes: [Double], reach: Double = reachSeconds) -> Double? {
        guard target.isFinite, current.isFinite, !keyframes.isEmpty else { return nil }
        let reach = min(reach, abs(target - current) / 2)
        var lo = 0, hi = keyframes.count
        while lo < hi { let mid = (lo + hi) / 2; if keyframes[mid] < target { lo = mid + 1 } else { hi = mid } }
        guard lo < keyframes.count,
              let nearest = [lo - 1, lo].filter(keyframes.indices.contains).map({ keyframes[$0] })
                .min(by: { abs($0 - target) < abs($1 - target) }),
              abs(nearest - target) <= reach, target > current ? nearest > current : nearest < current else { return nil }
        return nearest
    }

    static func candidates(retained: [Double], indexed: [Double]) -> [Double] {
        var merged: [(seconds: Double, retained: Bool)] = []
        merged.reserveCapacity(retained.count + indexed.count)
        let tagged = retained.map { (seconds: $0, retained: true) } + indexed.map { (seconds: $0, retained: false) }
        for entry in tagged.sorted(by: { $0.seconds < $1.seconds }) where entry.seconds.isFinite {
            if let last = merged.last, entry.seconds - last.seconds < 0.001 {
                if entry.retained, !last.retained { merged[merged.count - 1] = entry }
                continue
            }
            merged.append(entry)
        }
        return merged.map(\.seconds)
    }
}

extension AetherEngine {
    /// True (default) lands dav1d AV1 seeks on the nearest keyframe unless `exact: true`.
    @_spi(Diagnostics)
    public nonisolated static var snapsAV1SeeksToKeyframes: Bool {
        get { SWKeyframeSnap.enabled }
        set { SWKeyframeSnap.enabled = newValue }
    }
}

enum PausedFirstFrame {
    static func holdsForFirstFrame(loopsStarted: Bool, framesEnqueued: Int) -> Bool { loopsStarted && framesEnqueued == 0 }
    static func startsLoopsForFirstFrame(loaded: Bool, loopsStarted: Bool) -> Bool { loaded && !loopsStarted }
    static func holdsAfterPausedLanding(loopsStarted: Bool, hasVideo: Bool) -> Bool { loopsStarted && hasVideo }
    static func endOfMediaWaitsForPlay(transportPlaying: Bool, pausedByHost: Bool) -> Bool { pausedByHost && !transportPlaying }
    static func loopsMayRun(isPlaying: Bool, pausedBeforeFirstFrame: Bool) -> Bool { isPlaying || pausedBeforeFirstFrame }
    static func armingRate(lastRate: Float, pausedBeforeFirstFrame: Bool) -> Float { pausedBeforeFirstFrame ? 0 : lastRate }
    static func rateCorrectionAtArm(transportPlaying: Bool, pausedBeforeFirstFrame: Bool,
                                    synchronizerRate: Float, lastRate: Float) -> Float? {
        let target: Float = transportPlaying && !pausedBeforeFirstFrame ? lastRate : 0
        return synchronizerRate == target ? nil : target
    }
    static func presentationAnchor(framePTS: Double, clockArmed: Bool, clockSeconds: Double) -> Double? {
        clockArmed && framePTS.isFinite && clockSeconds.isFinite && clockSeconds < framePTS ? framePTS : nil
    }
}

struct PausedFrameGate {
    private var request: (generation: UInt64, minimumPTS: Double?)?
    var isPending: Bool { request != nil }
    mutating func arm(generation: UInt64, minimumPTS: Double? = nil) { request = (generation, minimumPTS) }
    mutating func cancel() { request = nil }
    mutating func consume(generation: UInt64, pts: Double) -> Bool {
        guard let request, request.generation == generation, pts.isFinite,
              request.minimumPTS.map({ pts >= $0 }) ?? true else { return false }
        self.request = nil
        return true
    }
}

struct HeldEndOfMedia {
    private var generation: UInt64?
    var isPending: Bool { generation != nil }
    mutating func hold(generation: UInt64) { self.generation = generation }
    mutating func release(currentGeneration: UInt64) -> Bool { defer { generation = nil }; return generation == currentGeneration }
}

enum SoftwareEndOfMediaClock {
    static let maxTailPlayoutSeconds: TimeInterval = 5.0, stoppedClockPollSeconds: TimeInterval = 0.1
    static func tailPlayoutSeconds(clockSeconds: Double, lastAudioPts: Double) -> TimeInterval {
        guard clockSeconds.isFinite, lastAudioPts.isFinite else { return 0 }
        let remaining = lastAudioPts - clockSeconds
        return remaining > 0 ? min(remaining, maxTailPlayoutSeconds) : 0
    }
    static func parkSeconds(clockSeconds: Double, notAfter latest: Double) -> Double? {
        clockSeconds.isFinite && latest.isFinite && clockSeconds > latest ? latest : nil
    }
    static func parkWaitSeconds(clockSeconds: Double, rate: Float, target: Double) -> TimeInterval? {
        guard clockSeconds.isFinite, target.isFinite, clockSeconds < target else { return nil }
        return rate > 0 ? (target - clockSeconds) / Double(rate) : stoppedClockPollSeconds
    }
    static func parkedTailIsBehindClock(newestParkedSeconds: Double, clockSeconds: Double) -> Bool {
        newestParkedSeconds.isFinite && clockSeconds.isFinite && newestParkedSeconds < clockSeconds
    }
}

// MARK: - Read gate budget, video session retry, buffer frontier & direct live read-ahead

struct SoftwareReadGateBudget: Equatable, Sendable {
    static let interleaveCeilingSeconds = 15.0, ordinaryParkedVideoCap = 256, fallbackFrameRate = 60.0, parkedVideoMargin = 64
    let audioLeadSeconds: Double, parkedVideoCap: Int

    init(audioReadLeadSeconds: Double, videoSubsegmentSeconds: Double, frameRate: Double?) {
        func clamped(_ seconds: Double) -> Double { seconds.isFinite ? min(max(seconds, 0), Self.interleaveCeilingSeconds) : 0 }
        let videoSpan = clamped(videoSubsegmentSeconds)
        audioLeadSeconds = AudioLookaheadPolicy.targetLeadSeconds + clamped(audioReadLeadSeconds)
        guard videoSpan > 0 else { parkedVideoCap = Self.ordinaryParkedVideoCap; return }
        let fps = frameRate.flatMap { $0.isFinite && $0 > 0 ? min($0, 240) : nil } ?? Self.fallbackFrameRate
        parkedVideoCap = max(Self.ordinaryParkedVideoCap, Int(((AudioLookaheadPolicy.targetLeadSeconds + videoSpan) * fps).rounded(.up)) + Self.parkedVideoMargin)
    }

    static let ordinary = SoftwareReadGateBudget(audioReadLeadSeconds: 0, videoSubsegmentSeconds: 0, frameRate: nil)
}

struct VideoSessionRetryPolicy: Equatable {
    static let maxAttempts = 4, minSpacing: TimeInterval = 2.0, slowSpacing: TimeInterval = 30.0
    enum Decision: Equatable { case retry(attempt: Int), none }

    private(set) var attempts = 0
    private var lastAttempt: TimeInterval?

    mutating func onKeyframe(owed: Bool, now: TimeInterval) -> Decision {
        guard owed else { return .none }
        let spacing = attempts < Self.maxAttempts ? Self.minSpacing : Self.slowSpacing
        if let lastAttempt, now - lastAttempt < spacing { return .none }
        attempts += 1; lastAttempt = now
        return .retry(attempt: attempts)
    }

    mutating func reset() { attempts = 0; lastAttempt = nil }
}

enum SoftwareBufferFrontier {
    static func cushionSeconds(newestEnqueuedPts: Double?, sourceClock: Double) -> Double? {
        guard let newestEnqueuedPts, newestEnqueuedPts.isFinite, sourceClock.isFinite else { return nil }
        return max(0, newestEnqueuedPts - sourceClock)
    }

    static func bufferedPosition(currentTime: Double, liveFrontier: Double, cushion: Double?,
                                 cachedVODFrontier: Double? = nil) -> Double {
        max(currentTime, liveFrontier, currentTime + (cushion ?? 0), cachedVODFrontier ?? currentTime)
    }
}

final class DirectLiveAudioReadAhead: @unchecked Sendable {
    let packets: SoftwarePacketReadAhead
    let parkedByteLimit = 4 << 20

    init(demuxer: Demuxer, videoIndex: Int32, audioIndex: Int32) throws {
        guard let vb = demuxer.withStream(at: videoIndex, { $0.pointee.time_base }),
              let ab = demuxer.withStream(at: audioIndex, { $0.pointee.time_base }) else { throw Failure.unavailable }
        let admission = LiveReplayPacketReader(
            videoIndex: videoIndex, audioIndex: audioIndex, videoTimeBase: av_q2d(vb), audioTimeBase: av_q2d(ab))
        let fifo = SoftwarePacketMemoryFIFO(chunkTargetBytes: Int(getpagesize()), historyCapBytes: 0)
        packets = SoftwarePacketReadAhead(
            video: .init(index: videoIndex, numerator: vb.num, denominator: vb.den),
            audio: .init(index: audioIndex, numerator: ab.num, denominator: ab.den),
            byteBudget: 4 << 20, forwardSeconds: AudioLookaheadPolicy.targetLeadSeconds,
            initialSourceClock: demuxer.resolvedSourceStartOrigin, fifo: fifo, forwardOnly: true
        ) { isCurrent throws -> SoftwareStoredPacket? in
            guard let packet = try admission.read(isCurrent: isCurrent, from: { try demuxer.readPacket(isCurrent: isCurrent) }) else { return nil }
            defer { av_packet_unref(packet); av_packet_free_safe(packet) }
            return try SoftwareStoredPacket(copying: packet)
        }
    }

    static func packetBytes(_ packet: UnsafePointer<AVPacket>) -> Int {
        let payload = max(Int(max(0, packet.pointee.size)), Int(packet.pointee.buf?.pointee.size ?? 0))
        if payload > Int.max - 512 { return Int.max }
        var bytes = 512 + payload
        if let side = packet.pointee.side_data {
            for index in 0..<Int(max(0, packet.pointee.side_data_elems)) {
                let size = side[index].size
                if size > Int.max - 64 || Int(size) + 64 > Int.max - bytes { return Int.max }
                bytes += Int(size) + 64
            }
        }
        return bytes
    }

    func close() { packets.close() }

    enum Failure: Error, LocalizedError {
        case unavailable
        var errorDescription: String? { "Live audio read-ahead requires usable audio and video tracks. Reopen the source and retry." }
    }
}
