import Foundation
import CoreMedia
import AetherLibavcodec

/// Audit SEG-1 / NAT-101 / DEC-101 / SUB-105: timestamp plausibility bounds and saturating tick arithmetic.
enum SourceTimestampBounds {
    static let plausibleMagnitude: Int64 = 1 << 60
    static let demuxedMagnitude: Int64 = 1 << 62
    static let maxPlausibleSeconds: Double = 4e9

    static func plausible(_ ticks: Int64) -> Int64 {
        guard ticks != Int64.min else { return ticks }
        return ticks > -plausibleMagnitude && ticks < plausibleMagnitude ? ticks : Int64.min
    }

    static func plausible(_ ticks: Int64, timeBase: AVRational) -> Int64 {
        guard ticks != Int64.min, ticks > -demuxedMagnitude, ticks < demuxedMagnitude else { return Int64.min }
        guard timeBase.num > 0, timeBase.den > 0 else { return ticks }
        let seconds = Double(ticks) * Double(timeBase.num) / Double(timeBase.den)
        return abs(seconds) < maxPlausibleSeconds ? ticks : Int64.min
    }

    @discardableResult
    static func sanitize(_ packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational) -> Bool {
        let pts = plausible(packet.pointee.pts, timeBase: timeBase)
        let dts = plausible(packet.pointee.dts, timeBase: timeBase)
        let duration = packet.pointee.duration
        let durationOK = duration >= 0 && plausible(duration, timeBase: timeBase) == duration
        guard pts != packet.pointee.pts || dts != packet.pointee.dts || !durationOK else { return false }
        packet.pointee.pts = pts
        packet.pointee.dts = dts
        if !durationOK { packet.pointee.duration = 0 }
        return true
    }

    @discardableResult
    static func sanitize(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        let pts = plausible(packet.pointee.pts)
        let dts = plausible(packet.pointee.dts)
        let duration = packet.pointee.duration
        let durationOK = duration >= 0 && duration < plausibleMagnitude
        guard pts != packet.pointee.pts || dts != packet.pointee.dts || !durationOK else { return false }
        packet.pointee.pts = pts
        packet.pointee.dts = dts
        if !durationOK { packet.pointee.duration = 0 }
        return true
    }

    static func difference(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (value, overflow) = lhs.subtractingReportingOverflow(rhs)
        guard overflow else { return max(value, Int64.min + 1) }
        return lhs < rhs ? Int64.min + 1 : Int64.max
    }

    static func sum(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return max(value, Int64.min + 1) }
        return lhs < 0 ? Int64.min + 1 : Int64.max
    }

    static func cmTime(ticks: Int64, timeBase: AVRational) -> CMTime {
        guard ticks != Int64.min, timeBase.den > 0 else { return .invalid }
        let (value, overflow) = ticks.multipliedReportingOverflow(by: Int64(timeBase.num))
        return overflow ? .invalid : CMTimeMake(value: value, timescale: timeBase.den)
    }

    static func roundedTicks(_ value: Double) -> Int64? {
        guard let ticks = Int64(exactly: value.rounded()), ticks != Int64.min else { return nil }
        return ticks
    }

    static func shifted(_ ticks: Int64, back offset: Int64?) -> Int64 {
        guard ticks != Int64.min, let offset else { return Int64.min }
        let (value, overflow) = ticks.subtractingReportingOverflow(offset)
        return overflow ? Int64.min : value
    }

    static func clampedSeconds(_ seconds: Double) -> Double {
        guard !seconds.isNaN else { return 0 }
        return min(max(seconds, -maxPlausibleSeconds), maxPlausibleSeconds)
    }
}

// MARK: - Decode-Order Keyframe-Gated VOD Segment Cutter (#92 / AE#268 / AE#561)

struct VODSegmentCutter {
    let boundaries: [Int64]
    let baseIndex: Int
    let reachTicks: [Int64]
    private(set) var current: Int

    init(sourceBoundaries: [Int64], planAnchorPts: Int64, baseIndex: Int, reachTicks: [Int64] = []) {
        self.boundaries = sourceBoundaries.map { $0 &- planAnchorPts }
        self.baseIndex = baseIndex
        self.reachTicks = reachTicks.map { max(0, $0) }
        self.current = baseIndex
    }

    func reach(at index: Int) -> Int64 {
        index >= 0 && index < reachTicks.count ? reachTicks[index] : 0
    }

    mutating func index(pts: Int64, isKeyframe: Bool) -> Int {
        guard isKeyframe, pts != Int64.min else { return current }
        var nextLocal = (current - baseIndex) + 1
        while nextLocal < boundaries.count - 1,
              SourceTimestampBounds.sum(pts, reach(at: nextLocal)) >= boundaries[nextLocal] {
            current += 1
            nextLocal += 1
        }
        return current
    }

    func peekIndex(pts: Int64, isKeyframe: Bool) -> Int {
        var copy = self
        return copy.index(pts: pts, isKeyframe: isKeyframe)
    }
}

// MARK: - Container Index Boundary Axis (AE#561)

enum PlanBoundaryAxis: Sendable, Equatable {
    case decode
    case presentation

    static func forContainer(formatName: String?) -> PlanBoundaryAxis {
        let names = formatName?.split(separator: ",") ?? []
        return names.contains("matroska") || names.contains("webm") ? .presentation : .decode
    }

    func timestamp(dts: Int64, pts: Int64) -> Int64 {
        switch self {
        case .decode: return dts != Int64.min ? dts : pts
        case .presentation: return pts != Int64.min ? pts : dts
        }
    }
}
