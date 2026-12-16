import Foundation

/// Qualified video coverage matching the renderer's successor-PTS hold (positive gaps <= 1 s).
struct SoftwareVideoPacketCoverage: Sendable {
    private var coverage: SoftwarePacketCoverage, pending: [Int64] = [], emittedPTS: Int64?
    private let timeBaseNumerator: Int32, timeBaseDenominator: Int32, validConfiguration: Bool
    let reorderDepth: Int
    private(set) var isInvalidated: Bool, lateTimestampCount = 0, isFinished = false

    init(timeBaseNumerator: Int32, timeBaseDenominator: Int32, reorderDepth: Int = 32, maximumRangeCount: Int = 4096) {
        coverage = SoftwarePacketCoverage(maximumRangeCount: maximumRangeCount)
        self.timeBaseNumerator = timeBaseNumerator; self.timeBaseDenominator = timeBaseDenominator
        self.reorderDepth = min(32, max(1, reorderDepth))
        validConfiguration = timeBaseNumerator > 0 && timeBaseDenominator > 0 && (1...32).contains(reorderDepth)
        isInvalidated = !validConfiguration
    }

    var pendingCount: Int { pending.count }
    var rangeCount: Int { coverage.rangeCount }
    var isFull: Bool { coverage.isFull }
    var rangesSeconds: [ClosedRange<Double>] {
        isInvalidated ? [] : coverage.rangesSeconds(timeBaseNumerator: timeBaseNumerator, timeBaseDenominator: timeBaseDenominator)
    }

    @discardableResult mutating func insert(pts: Int64) -> Bool {
        guard !isInvalidated, !isFinished else { return false }
        guard pts != Int64.min else { invalidate(); return false }
        if let emittedPTS {
            if pts < emittedPTS { lateTimestampCount += 1; invalidate(); return false }
            if pts == emittedPTS { return true }
        }
        var lo = 0, hi = pending.count
        while lo < hi { let mid = lo + (hi - lo) / 2; if pending[mid] < pts { lo = mid + 1 } else { hi = mid } }
        if lo < pending.count, pending[lo] == pts { return true }
        pending.insert(pts, at: lo)
        return pending.count > reorderDepth ? emit(pending.removeFirst()) : true
    }

    mutating func finish() {
        guard !isInvalidated, !isFinished else { return }
        while !pending.isEmpty { if !emit(pending.removeFirst()) { break } }
        isFinished = true
    }

    func frontier(containing tick: Int64) -> Int64? { isInvalidated ? nil : coverage.frontier(containing: tick) }
    func frontierSeconds(containing seconds: Double, timeBaseNumerator: Int32, timeBaseDenominator: Int32) -> Double? {
        guard !isInvalidated, timeBaseNumerator == self.timeBaseNumerator, timeBaseDenominator == self.timeBaseDenominator else { return nil }
        return coverage.frontierSeconds(containing: seconds, timeBaseNumerator: timeBaseNumerator, timeBaseDenominator: timeBaseDenominator)
    }
    mutating func prune(before tick: Int64) { coverage.prune(before: tick) }
    mutating func reset() {
        coverage.reset(); pending.removeAll(keepingCapacity: true)
        emittedPTS = nil; lateTimestampCount = 0; isInvalidated = !validConfiguration; isFinished = false
    }

    private mutating func emit(_ pts: Int64) -> Bool {
        if let previous = emittedPTS {
            let (delta, ov) = pts.subtractingReportingOverflow(previous)
            guard !ov, delta > 0 else { invalidate(); return false }
            let maxHold = Int64(timeBaseDenominator) / Int64(timeBaseNumerator)
            if delta <= maxHold, !coverage.insert(pts: previous, duration: delta) { invalidate(); return false }
        }
        emittedPTS = pts; return true
    }
    private mutating func invalidate() { isInvalidated = true; coverage.reset(); pending.removeAll(keepingCapacity: true); emittedPTS = nil }
}
