import Foundation
import os

/// Session-relative DVR timeline in seconds since first decoded frame, monotonic (`windowSeconds == nil` = live-only).
struct LiveWindow: Equatable {
    static let trackingSampleCount = 12, trackingMinimumSamples = 4
    static let edgeTolerance: Double = 2.0, edgeExitSlack: Double = 2.0

    private(set) var windowSeconds: Double? = nil, edgeTime: Double = 0
    private var playhead: Double = 0
    private(set) var residentFloorSeconds: Double? = nil, lastEdgeStepSeconds: Double = 0
    private(set) var targetDurationSeconds: Double? = nil, edgeHoldbackSeconds: Double? = nil
    private var trackingDistances: [Double] = []
    private(set) var isAtEdge = false

    init(windowSeconds: Double?) { self.windowSeconds = windowSeconds }
    mutating func setWindowSeconds(_ seconds: Double?) { windowSeconds = seconds }
    mutating func noteTargetDuration(_ seconds: Double?) { if let seconds, seconds > 0 { targetDurationSeconds = seconds } }
    mutating func noteEdgeHoldback(_ seconds: Double?) { edgeHoldbackSeconds = seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
    mutating func notePlayhead(_ t: Double) { playhead = t }
    mutating func noteResidentFloor(_ t: Double?) { residentFloorSeconds = t }
    mutating func noteEdge(_ t: Double) {
        let prev = edgeTime; edgeTime = Swift.max(edgeTime, t)
        if prev > 0, edgeTime > prev { lastEdgeStepSeconds = edgeTime - prev }
    }
    var trackingCadenceSeconds: Double? {
        guard trackingDistances.count >= Self.trackingMinimumSamples else { return nil }
        var max1 = -Double.infinity, max2 = -Double.infinity
        for x in trackingDistances { if x >= max1 { max2 = max1; max1 = x } else if x > max2 { max2 = x } }
        return max2
    }
    var seekableRange: ClosedRange<Double>? { seekableRange(edge: edgeTime) }
    func seekableRange(edge: Double) -> ClosedRange<Double>? {
        guard let w = windowSeconds else { return nil }
        let honest = Swift.max(Swift.max(0, edge - w), residentFloorSeconds ?? 0)
        return Swift.min(honest, edge)...edge
    }
    func clamp(_ t: Double) -> Double { clamp(t, edge: edgeTime) }
    func clamp(_ t: Double, edge: Double) -> Double {
        guard let r = seekableRange(edge: edge) else { return edge }
        return Swift.min(Swift.max(t, r.lowerBound), r.upperBound)
    }
    var behindLiveSeconds: Double { Swift.max(0, edgeTime - playhead) }
    var isWithinEdgeTolerance: Bool { behindLiveSeconds <= edgeToleranceSeconds }
    var edgeToleranceSeconds: Double {
        if let holdback = edgeHoldbackSeconds { return Self.edgeTolerance + holdback }
        return Self.edgeTolerance + (targetDurationSeconds ?? trackingCadenceSeconds ?? lastEdgeStepSeconds)
    }
    mutating func settleEdgeVerdict(tracking: Bool) {
        isAtEdge = behindLiveSeconds <= (isAtEdge ? edgeToleranceSeconds + Self.edgeExitSlack : edgeToleranceSeconds)
        guard tracking, isAtEdge else { return }
        trackingDistances.append(behindLiveSeconds)
        if trackingDistances.count > Self.trackingSampleCount { trackingDistances.removeFirst(trackingDistances.count - Self.trackingSampleCount) }
    }
}

/// Closed arrival/segment evidence used to seal a live playlist's served TARGETDURATION (AE#447, AE#684).
struct LiveCadenceEvidence: Sendable, Equatable {
    var closedCadenceSeconds: Double? = nil, servedSegmentDurationSeconds: Double? = nil
    var joinBacklogSeconds: Double? = nil, joinIsSpent: Bool? = nil
}

/// Converts observed live ingest cadence into LL-HLS blocking-reload eligibility and TARGETDURATION floor (AE#167).
final class LiveCadencePolicy: @unchecked Sendable {
    enum GateState { case observing, disciplined, bursty }
    private struct State {
        var gate: GateState = .observing, firstObservationTime: Double? = nil
        var measuredFloorSeconds: Double = 0, longestUpstreamSegmentSeconds: Double = 0
        var joinedBacklogSeconds: Double? = nil, joinSpent: Bool? = nil
    }

    private let observe: @Sendable () -> Double?, observeSealEvidence: (@Sendable () -> LiveCadenceEvidence)?
    let selfReportedTargetDurationSeconds: Double?
    private let clock: @Sendable () -> Double, burstThresholdSeconds: Double, disciplineObservationSeconds: Double
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(observe: @escaping @Sendable () -> Double?, cutTargetSeconds: Double, disciplineObservationSeconds: Double = 12,
         observeSealEvidence: (@Sendable () -> LiveCadenceEvidence)? = nil, selfReportedTargetDurationSeconds: Double? = nil,
         clock: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }) {
        self.observe = observe; self.observeSealEvidence = observeSealEvidence
        self.selfReportedTargetDurationSeconds = selfReportedTargetDurationSeconds; self.clock = clock
        self.burstThresholdSeconds = cutTargetSeconds * 1.5; self.disciplineObservationSeconds = disciplineObservationSeconds
    }

    private func read<T>(_ project: (State) -> T) -> T {
        state.withLockUnchecked { s -> T in
            let now = clock()
            if let ev = observeSealEvidence?() {
                if let served = ev.servedSegmentDurationSeconds, served > 0 {
                    s.measuredFloorSeconds = max(s.measuredFloorSeconds, served)
                    s.longestUpstreamSegmentSeconds = max(s.longestUpstreamSegmentSeconds, served)
                }
                if s.joinedBacklogSeconds == nil, let joined = ev.joinBacklogSeconds, joined > 0 { s.joinedBacklogSeconds = joined }
                if let spent = ev.joinIsSpent, s.joinSpent != true { s.joinSpent = spent }
                if let closed = ev.closedCadenceSeconds, closed > 0 { s.measuredFloorSeconds = max(s.measuredFloorSeconds, closed) }
            }
            if let cadence = observe() {
                if s.firstObservationTime == nil { s.firstObservationTime = now }
                switch s.gate {
                case .bursty: break
                case .observing:
                    if cadence > burstThresholdSeconds { s.gate = .bursty }
                    else if let t0 = s.firstObservationTime, now - t0 >= disciplineObservationSeconds { s.gate = .disciplined }
                case .disciplined:
                    if cadence > burstThresholdSeconds { s.gate = .bursty }
                }
            }
            return project(s)
        }
    }

    var upstreamSegmentDurationSeconds: Double? { read { $0.longestUpstreamSegmentSeconds > 0 ? $0.longestUpstreamSegmentSeconds : nil } }
    var joinIsSpent: Bool? { read(\.joinSpent) }
    var joinBacklogSeconds: Double? { read(\.joinedBacklogSeconds) }
    var blockingReloadEnabled: Bool { read { $0.gate == .disciplined } }
    var targetDurationFloorSeconds: Double? { read { $0.measuredFloorSeconds > 0 ? $0.measuredFloorSeconds : nil } }
}

/// Tracks open-segment read depth and trailing delivery rate for fastZap grace futility (AE#936).
struct LiveReadHead {
    private var samples: [(at: TimeInterval, ptsSeconds: Double)] = []
    private static let retainedSeconds: TimeInterval = 1.0
    var latestPtsSeconds: Double? { samples.last?.ptsSeconds }

    mutating func note(ptsSeconds: Double, at now: TimeInterval) {
        guard ptsSeconds.isFinite else { return }
        if let last = samples.last, ptsSeconds < last.ptsSeconds - 1 { samples.removeAll(keepingCapacity: true) }
        samples.append((now, ptsSeconds))
        let floor = now - Self.retainedSeconds
        if let keep = samples.firstIndex(where: { $0.at >= floor }), keep > 0 { samples.removeFirst(keep) }
    }

    func deliveryRate(now: TimeInterval, window: TimeInterval, minimumSpan: TimeInterval) -> Double? {
        guard let last = samples.last, let first = samples.first(where: { $0.at >= now - window }),
              now - first.at >= minimumSpan else { return nil }
        return max(0, last.ptsSeconds - first.ptsSeconds) / (now - first.at)
    }
}

extension LiveEdgePolicy {
    static let graceRateWindowSeconds: TimeInterval = 0.5
    static let graceRateMinimumSpanSeconds: TimeInterval = 0.25
    static let graceReachSlackSeconds: TimeInterval = 0.5

    static func fastZapGraceIsFutile(openSegmentSeconds: Double, shortestSegmentSeconds: Double,
                                     deliveryRate: Double?, remainingGraceSeconds: TimeInterval) -> Bool {
        guard let deliveryRate, deliveryRate.isFinite, openSegmentSeconds.isFinite, openSegmentSeconds >= 0,
              shortestSegmentSeconds.isFinite, shortestSegmentSeconds > 0,
              remainingGraceSeconds.isFinite, remainingGraceSeconds > 0 else { return false }
        return openSegmentSeconds + max(1, deliveryRate) * remainingGraceSeconds + graceReachSlackSeconds < shortestSegmentSeconds
    }
}
