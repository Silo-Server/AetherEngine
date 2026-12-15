import Foundation

/// Pure cursor over successive live playlist refreshes (coverage joins, AE#684 phase equalisation,
/// AE#1090 behind-edge joins, window slides, and #199 MSN resets).
struct HLSPlaylistTracker {
    enum JoinPoint: Equatable { case liveEdge, playlistStart, sequence(Int) }

    static let sequenceResetRejoinThreshold = 3, joinEvictionMarginWindowDepth = 3, openGOPMarginSeconds: Double = 4

    let edgeOffset: Int
    private let minJoinCoverageSeconds: Double, joinPoint: JoinPoint
    private(set) var nextSequence: Int?, stallCount = 0, lastBatchFirstSequence: Int?, lastBatchRejoinedAtEdge = false
    private var sequenceRegressionCount = 0

    init(edgeOffset: Int = 8, minJoinCoverageSeconds: Double = 8, joinPoint: JoinPoint = .liveEdge) {
        self.edgeOffset = edgeOffset; self.minJoinCoverageSeconds = minJoinCoverageSeconds; self.joinPoint = joinPoint
    }

    static func joining(cushion: Double?, at joinPoint: JoinPoint = .liveEdge) -> HLSPlaylistTracker {
        guard let cushion, cushion.isFinite, cushion > 0 else { return HLSPlaylistTracker(joinPoint: joinPoint) }
        let coverage = cushion + openGOPMarginSeconds
        return HLSPlaylistTracker(edgeOffset: max(8, Int(coverage.rounded(.up))), minJoinCoverageSeconds: max(8, coverage), joinPoint: joinPoint)
    }

    static func joinSegmentLimit(edgeOffset: Int, windowSegmentCount: Int) -> Int {
        windowSegmentCount > joinEvictionMarginWindowDepth ? min(edgeOffset, windowSegmentCount - 1) : edgeOffset
    }

    static func loopbackCushionCoverageSeconds(segments: [HLSMediaSegment]) -> Double {
        guard let longest = segments.map(\.duration).max(), longest > 0 else { return 0 }
        return LiveEdgePolicy.holdBackSeconds(targetDuration: LiveEdgePolicy.targetDurationForCadence(longest)) + min(longest, openGOPMarginSeconds)
    }

    static func coverageJoinDepth(durations: ArraySlice<Double>, coverage: Double, limit: Int) -> Int? {
        var taken = 0, seconds = 0.0
        for d in durations.reversed() {
            if taken >= limit || (taken > 0 && seconds >= coverage) { return taken }
            taken += 1; seconds += d
        }
        return (taken >= limit || seconds >= coverage) ? taken : nil
    }

    static func phaseEqualisedJoinDepth(durations: [Double], coverage: Double, limit: Int) -> Int {
        guard let own = coverageJoinDepth(durations: durations[...], coverage: coverage, limit: limit) else { return min(durations.count, limit) }
        var deepest = own
        for earlier in 1..<max(1, own) {
            guard let depth = coverageJoinDepth(durations: durations.dropLast(earlier), coverage: coverage, limit: limit) else { break }
            deepest = max(deepest, depth)
        }
        return min(deepest, own + 1, limit, durations.count)
    }

    func joinCoverageSeconds(in playlist: HLSMediaPlaylist) -> Double {
        max(minJoinCoverageSeconds, 1.5 * playlist.targetDuration, Self.loopbackCushionCoverageSeconds(segments: playlist.segments))
    }

    static func behindEdgeJoinBurstDepth(durations: [Double], coverage: Double, limit: Int) -> Int {
        var taken = 0, seconds = 0.0
        for d in durations {
            if taken >= limit || seconds >= coverage { break }
            taken += 1; seconds += d
        }
        return taken
    }

    mutating func newSegments(in playlist: HLSMediaPlaylist) -> [HLSMediaSegment] {
        let windowStart = playlist.mediaSequence, windowEnd = playlist.mediaSequence &+ playlist.segments.count
        func joinStart() -> Int {
            let coverage = joinCoverageSeconds(in: playlist)
            let limit = Self.joinSegmentLimit(edgeOffset: edgeOffset, windowSegmentCount: playlist.segments.count)
            return windowEnd &- Self.phaseEqualisedJoinDepth(durations: playlist.segments.map(\.duration), coverage: coverage, limit: limit)
        }
        func batch(from sequence: Int, markFirstDiscontinuity: Bool, edgeRejoin: Bool) -> [HLSMediaSegment] {
            let startIndex = sequence &- windowStart
            guard startIndex < playlist.segments.count else { return [] }
            var result = Array(playlist.segments[max(0, startIndex)...])
            if markFirstDiscontinuity, let f = result.first {
                result[0] = HLSMediaSegment(uri: f.uri, duration: f.duration, discontinuityBefore: true, crypt: f.crypt,
                                            programDateTime: f.programDateTime, byteRange: f.byteRange, initSection: f.initSection)
            }
            if !result.isEmpty { lastBatchFirstSequence = max(sequence, windowStart); lastBatchRejoinedAtEdge = edgeRejoin }
            return result
        }
        guard let cursor = nextSequence else {
            switch joinPoint {
            case .liveEdge: nextSequence = windowEnd; return batch(from: joinStart(), markFirstDiscontinuity: false, edgeRejoin: false)
            case .playlistStart: nextSequence = windowEnd; return batch(from: windowStart, markFirstDiscontinuity: false, edgeRejoin: false)
            case .sequence(let resume):
                guard resume < windowEnd else { nextSequence = resume; return [] }
                nextSequence = windowEnd; return batch(from: max(resume, windowStart), markFirstDiscontinuity: false, edgeRejoin: false)
            }
        }
        if cursor < windowStart {
            nextSequence = windowEnd; stallCount = 0; sequenceRegressionCount = 0
            return batch(from: joinStart(), markFirstDiscontinuity: true, edgeRejoin: true)
        }
        if cursor > windowEnd {
            sequenceRegressionCount += 1
            guard sequenceRegressionCount >= Self.sequenceResetRejoinThreshold else { return [] }
            nextSequence = windowEnd; stallCount = 0; sequenceRegressionCount = 0
            return batch(from: joinStart(), markFirstDiscontinuity: true, edgeRejoin: true)
        }
        sequenceRegressionCount = 0
        let fresh = batch(from: cursor, markFirstDiscontinuity: false, edgeRejoin: false)
        if fresh.isEmpty { stallCount += 1 } else { stallCount = 0; nextSequence = windowEnd }
        return fresh
    }
}

/// Trailing-window arrival cadence meter for live HLS playlist shaping (AetherEngine#167, AE#447).
struct LiveArrivalCadenceMeter {
    private var recentIntervals: [Double] = [], lastArrival: Double?
    private let windowSize = 8
    mutating func recordArrival(at now: Double) {
        if let last = lastArrival, now > last {
            recentIntervals.append(now - last)
            if recentIntervals.count > windowSize { recentIntervals.removeFirst() }
        }
        lastArrival = now
    }
    func observedCadence(at now: Double) -> Double? { lastArrival.map { max(recentIntervals.max() ?? 0, max(0, now - $0)) } }
    var closedCadence: Double? { recentIntervals.max() }
}

/// AE#1090: releases a behind-edge join backlog at 1x after the initial `leadSeconds` burst.
struct LiveBacklogPacer {
    let anchor: Double, leadSeconds: Double
    private(set) var scheduledEndSeconds: Double = 0
    init(anchor: Double, leadSeconds: Double) { self.anchor = anchor; self.leadSeconds = max(0, leadSeconds) }
    mutating func dueTime(forNextSegmentOfDuration duration: Double) -> Double {
        if duration.isFinite, duration > 0 { scheduledEndSeconds += duration }
        return anchor + max(0, scheduledEndSeconds - leadSeconds)
    }
}
