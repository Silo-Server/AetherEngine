import Foundation

/// Presentation-time coverage of retained compressed packets in a single stream's time base.
struct SoftwarePacketCoverage: Sendable {
    private var ranges: [Range<Int64>] = []
    let maximumRangeCount: Int
    init(maximumRangeCount: Int = 4096) { self.maximumRangeCount = max(1, maximumRangeCount) }
    var rangeCount: Int { ranges.count }
    var isFull: Bool { ranges.count >= maximumRangeCount }

    func rangesSeconds(timeBaseNumerator: Int32, timeBaseDenominator: Int32) -> [ClosedRange<Double>] {
        guard timeBaseNumerator > 0, timeBaseDenominator > 0 else { return [] }
        let num = Double(timeBaseNumerator), den = Double(timeBaseDenominator)
        return ranges.compactMap { r in
            guard Int64(exactly: Double(r.lowerBound)) == r.lowerBound,
                  Int64(exactly: Double(r.upperBound)) == r.upperBound else { return nil }
            let start = Double(r.lowerBound) * num / den, end = Double(r.upperBound) * num / den
            return start.isFinite && end.isFinite && start < end ? start...end : nil
        }
    }

    static func intersection(_ video: [ClosedRange<Double>], _ audio: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = [], v = 0, a = 0
        while v < video.count, a < audio.count {
            let start = max(video[v].lowerBound, audio[a].lowerBound), end = min(video[v].upperBound, audio[a].upperBound)
            if start < end { result.append(start...end) }
            if video[v].upperBound < audio[a].upperBound { v += 1 } else { a += 1 }
        }
        return result
    }

    @discardableResult mutating func insert(pts: Int64, duration: Int64) -> Bool {
        guard pts != Int64.min, duration > 0 else { return false }
        let (end, ov) = pts.addingReportingOverflow(duration)
        guard !ov else { return false }
        let first = firstIndex { $0.upperBound >= pts }
        var last = first, mergedStart = pts, mergedEnd = end
        while last < ranges.count, ranges[last].lowerBound <= mergedEnd {
            mergedStart = min(mergedStart, ranges[last].lowerBound); mergedEnd = max(mergedEnd, ranges[last].upperBound); last += 1
        }
        guard ranges.count - (last - first) < maximumRangeCount else { return false }
        ranges.replaceSubrange(first..<last, with: [mergedStart..<mergedEnd])
        return true
    }

    /// Extends a preceding range within `maxGapTicks` before `pts` (AE#1202 published buffer).
    @discardableResult mutating func insert(pts: Int64, duration: Int64, bridgingGapsUpTo maxGapTicks: Int64) -> Bool {
        guard maxGapTicks > 0, pts != Int64.min, duration > 0 else { return insert(pts: pts, duration: duration) }
        let (floor, fOv) = pts.subtractingReportingOverflow(maxGapTicks), (end, eOv) = pts.addingReportingOverflow(duration)
        guard !fOv, !eOv else { return insert(pts: pts, duration: duration) }
        let idx = firstIndex { $0.upperBound >= floor }
        guard idx < ranges.count, ranges[idx].upperBound < pts, ranges[idx].lowerBound < pts else { return insert(pts: pts, duration: duration) }
        let start = ranges[idx].upperBound, (span, sOv) = end.subtractingReportingOverflow(start)
        return sOv ? insert(pts: pts, duration: duration) : insert(pts: start, duration: span)
    }

    func frontier(containing tick: Int64) -> Int64? {
        guard tick != Int64.min else { return nil }
        let idx = firstIndex { $0.upperBound > tick }
        return idx < ranges.count && ranges[idx].contains(tick) ? ranges[idx].upperBound : nil
    }

    /// Binary-searched seconds frontier with fail-closed Int64->Double exactness check (AE#592).
    func frontierSeconds(containing seconds: Double, timeBaseNumerator: Int32, timeBaseDenominator: Int32) -> Double? {
        guard seconds.isFinite, timeBaseNumerator > 0, timeBaseDenominator > 0 else { return nil }
        let num = Double(timeBaseNumerator), den = Double(timeBaseDenominator)
        func endSeconds(_ i: Int) -> Double? {
            let r = ranges[i]
            guard Int64(exactly: Double(r.lowerBound)) == r.lowerBound,
                  Int64(exactly: Double(r.upperBound)) == r.upperBound else { return nil }
            let end = Double(r.upperBound) * num / den
            return end.isFinite ? end : nil
        }
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            guard let end = endSeconds(mid) else { return nil }
            if end <= seconds { lo = mid + 1 } else { hi = mid }
        }
        guard lo < ranges.count, let end = endSeconds(lo) else { return nil }
        let start = Double(ranges[lo].lowerBound) * num / den
        return start.isFinite && start < end && seconds >= start ? end : nil
    }

    mutating func prune(before tick: Int64) {
        guard tick != Int64.min else { return }
        let expired = firstIndex { $0.upperBound > tick }
        if expired > 0 { ranges.removeFirst(expired) }
    }
    mutating func reset() { ranges.removeAll(keepingCapacity: true) }

    static func combinedFrontier(video: Double?, audio: Double?, requiresAudio: Bool) -> Double? {
        guard let video, video.isFinite else { return nil }
        guard requiresAudio else { return video }
        guard let audio, audio.isFinite else { return nil }
        return min(video, audio)
    }

    private func firstIndex(where predicate: (Range<Int64>) -> Bool) -> Int {
        var lo = 0, hi = ranges.count
        while lo < hi { let mid = lo + (hi - lo) / 2; if predicate(ranges[mid]) { hi = mid } else { lo = mid + 1 } }
        return lo
    }
}
