import Foundation

/// Lowest presentation time still to come for decode-order arrival handover via
/// `AVSampleBufferVideoRenderer.presentationTimeExpectation = .minimumUpcoming(_:)`.
struct PresentationFloor {
    let interval: Double
    private(set) var frontier: Double?
    private(set) var ahead: [Double] = []
    private(set) var floor: Double = -.infinity
    static let maxClockGap: Double = 1, maxAhead = 64

    init(interval: Double) { self.interval = interval }

    struct Step: Equatable {
        var contiguous: [Double] = [], raisedFloor: Double? = nil, belowFloor = false
    }

    /// Starts half a frame below `start` (#774) so off-grid seek targets join before the clock runs.
    mutating func reset(start: Double? = nil) {
        frontier = start.map { $0 - 0.5 * interval }; ahead.removeAll(); floor = -.infinity
    }

    mutating func record(_ pts: Double, clockSeconds: Double?) -> Step {
        var step = Step(), f = frontier ?? (pts - interval)
        if pts < floor { step.belowFloor = true }
        else if pts > f { ahead.insert(pts, at: ahead.firstIndex(where: { $0 > pts }) ?? ahead.endIndex) }
        let clock = clockSeconds.flatMap { $0.isFinite && $0 - f <= Self.maxClockGap ? $0 : nil }
        if ahead.count > Self.maxAhead, let head = ahead.first { f = max(f, head - interval) }
        while true {
            if let next = ahead.first, next < f + 1.5 * interval {
                step.contiguous.append(next); f = max(f, next); ahead.removeFirst()
            } else if let clock, f + 1.5 * interval <= clock { f += interval }
            else { break }
        }
        frontier = f
        let candidate = f + 0.5 * interval
        if candidate > floor { floor = candidate; step.raisedFloor = candidate }
        return step
    }
}
