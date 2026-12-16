import Foundation
import os
import AetherLibavutil

/// AE#886: exact frame grid for a CFR video track whose container time base is too coarse.
struct CFRFrameGrid {
    let sourceTimeBase: AVRational
    let originPts: Int64
    let outputTimeBase: AVRational
    let frameTicks: Int64

    /// Per-segment drift tracking state shared across grid copies (pump thread only).
    final class Phase: @unchecked Sendable {
        var low: Int64 = 0
        var high: Int64 = 0
        var isSet = false
        var members = 0
        var reopened = false
        var segment = Int.min
        var recent: [(source: Int64, placed: Int64)] = []
        static let recentCapacity = 32

        func open(at residual: Int64) {
            low = residual; high = residual; isSet = true; members = 0
        }

        func keepsOrder(source: Int64, placed: Int64, gap: Int64) -> Bool {
            recent.allSatisfy { ($0.source < source) == ($0.placed < placed) && abs($0.placed - placed) >= gap }
        }

        func smallestSpacing() -> Int64? {
            guard recent.count >= 2 else { return nil }
            let sorted = recent.map(\.source).sorted()
            var best = Int64.max
            for i in 1..<sorted.count { best = min(best, sorted[i] - sorted[i - 1]) }
            return best
        }

        func record(source: Int64, placed: Int64) {
            recent.append((source, placed))
            if recent.count > Self.recentCapacity { recent.removeFirst() }
        }
    }

    var scale: Int64 { Int64(sourceTimeBase.num) * Int64(outputTimeBase.den) }
    var slotSpan: Int64 { Int64(sourceTimeBase.den) * frameTicks }
    var maximumPhase: Int64 { slotSpan / 8 * 3 }
    private(set) var phase: Phase?

    func trackingCopy() -> CFRFrameGrid {
        var copy = self
        copy.phase = Phase()
        return copy
    }

    func beginSegment(_ index: Int) {
        guard let phase, phase.segment != index else { return }
        phase.segment = index
        phase.isSet = false
        phase.reopened = false
        phase.recent.removeAll(keepingCapacity: true)
    }

    static let standardRates: [AVRational] = [
        AVRational(num: 24000, den: 1001), AVRational(num: 24, den: 1), AVRational(num: 25, den: 1),
        AVRational(num: 30000, den: 1001), AVRational(num: 30, den: 1),
        AVRational(num: 48000, den: 1001), AVRational(num: 48, den: 1), AVRational(num: 50, den: 1),
        AVRational(num: 60000, den: 1001), AVRational(num: 60, den: 1),
    ]
    static let rateTolerance = 1e-4
    static let coarseTickSeconds = 1e-4

    static func make(sourceTimeBase tb: AVRational, frameRate: AVRational, startPts: Int64) -> CFRFrameGrid? {
        guard tb.num > 0, tb.den > 0, frameRate.num > 0, frameRate.den > 0 else { return nil }
        guard Double(tb.num) / Double(tb.den) >= coarseTickSeconds else { return nil }
        let measured = Double(frameRate.num) / Double(frameRate.den)
        guard let rate = standardRates.first(where: {
            let exact = Double($0.num) / Double($0.den)
            return abs(measured - exact) / exact <= rateTolerance
        }) else { return nil }
        let frameNumerator = Int64(rate.den) * Int64(tb.den)
        let frameDenominator = Int64(rate.num) * Int64(tb.num)
        guard frameNumerator % frameDenominator != 0 else { return nil }
        let scale: Int64 = rate.num < 10000 ? 1000 : 1
        return CFRFrameGrid(
            sourceTimeBase: tb,
            originPts: startPts == Int64.min ? 0 : startPts,
            outputTimeBase: AVRational(num: 1, den: Int32(Int64(rate.num) * scale)),
            frameTicks: Int64(rate.den) * scale)
    }

    func rescale(_ ticks: Int64) -> Int64 {
        av_rescale_q_rnd(ticks, sourceTimeBase, outputTimeBase, AV_ROUND_NEAR_INF)
    }

    func snap(_ sourcePts: Int64, tracking: Bool = true) -> Int64? {
        guard sourcePts != Int64.min else { return nil }
        let d = Int64(sourceTimeBase.den)
        let (delta, o1) = sourcePts.subtractingReportingOverflow(originPts)
        let (n, o2) = delta.multipliedReportingOverflow(by: scale)
        let (slotSpan, o3) = d.multipliedReportingOverflow(by: frameTicks)
        guard !o1, !o2, !o3, slotSpan > 0 else { return nil }
        if let phase { return snapTracked(n, slotSpan: slotSpan, phase: phase, tracking: tracking) }
        let slot = Self.roundedQuotient(n, slotSpan)
        let (onGrid, o4) = slot.multipliedReportingOverflow(by: slotSpan)
        guard !o4, abs(n - onGrid) <= scale else { return nil }
        return rescale(originPts) &+ slot &* frameTicks
    }

    private func snapTracked(_ n: Int64, slotSpan: Int64, phase: Phase, tracking: Bool) -> Int64? {
        func nearest(_ shift: Int64) -> (slot: Int64, residual: Int64)? {
            let slot = Self.roundedQuotient(n - shift, slotSpan)
            let (onGrid, overflow) = slot.multipliedReportingOverflow(by: slotSpan)
            return overflow ? nil : (slot, n - onGrid)
        }
        if tracking, !phase.isSet, let anchored = nearest(0), abs(anchored.residual) <= maximumPhase {
            phase.open(at: anchored.residual)
        }
        guard phase.isSet else {
            guard let anchored = nearest(0), abs(anchored.residual) <= scale else {
                if tracking { phase.record(source: n, placed: n) }
                return nil
            }
            return admit(n, slot: anchored.slot, slotSpan: slotSpan, phase: phase, tracking: tracking)
        }
        let middle = phase.low / 2 + phase.high / 2
        guard var fit = nearest(middle) else { return nil }
        if !tracking {
            guard abs(fit.residual - middle) <= 2 * scale else { return nil }
            return rescale(originPts) &+ fit.slot &* frameTicks
        }
        var low = min(phase.low, fit.residual)
        var high = max(phase.high, fit.residual)
        if high - low > 2 * scale {
            guard phase.members == 1, !phase.reopened,
                  let anchored = nearest(0), abs(anchored.residual) <= maximumPhase else {
                phase.record(source: n, placed: n)
                return nil
            }
            phase.open(at: anchored.residual)
            phase.reopened = true
            fit = anchored; low = anchored.residual; high = anchored.residual
        }
        guard let placed = admit(n, slot: fit.slot, slotSpan: slotSpan, phase: phase, tracking: true) else { return nil }
        phase.low = low; phase.high = high
        return placed
    }

    private func admit(_ n: Int64, slot: Int64, slotSpan: Int64, phase: Phase, tracking: Bool) -> Int64? {
        let target = slot &* slotSpan
        guard tracking else { return rescale(originPts) &+ slot &* frameTicks }
        let gap = Int64(sourceTimeBase.den)
        let spacing = phase.smallestSpacing()
        guard phase.keepsOrder(source: n, placed: target, gap: gap),
              spacing.map({ abs(target - n) < $0 - gap }) ?? true else {
            phase.record(source: n, placed: n)
            return nil
        }
        phase.record(source: n, placed: target)
        phase.members += 1
        return rescale(originPts) &+ slot &* frameTicks
    }

    func place(pts: Int64, dts: Int64, duration: Int64, shift: Int64) -> (pts: Int64, dts: Int64, duration: Int64)? {
        let unshift = shift == Int64.min ? 0 : shift
        guard pts != Int64.min, let gridPts = snap(pts &+ unshift) else { return nil }
        let shiftOut = rescale(unshift)
        let outPts = gridPts &- shiftOut
        var outDts = dts
        if dts != Int64.min {
            outDts = min(snap(dts &+ unshift, tracking: false).map { $0 &- shiftOut } ?? rescale(dts), outPts)
        }
        return (outPts, outDts, placedDuration(duration))
    }

    func placedDuration(_ duration: Int64) -> Int64 {
        let scaled = rescale(duration)
        return duration > 0 && abs(scaled - frameTicks) <= rescale(1) ? frameTicks : scaled
    }

    struct PacketPlacement {
        let pts: Int64?
        let dts: Int64
        let retimed: Bool
    }

    func placePacket(pts: Int64, dts: Int64, shift: Int64, segment: Int,
                     retimer: PulldownCadenceRetimer?) -> PacketPlacement {
        beginSegment(segment)
        // A nil result from the retimer passes the packet through. Retrying can record it twice.
        let placed: (pts: Int64, dts: Int64, duration: Int64)?
        if let retimer {
            placed = retimer.place(pts: pts, dts: dts, duration: 0, shift: shift)
        } else {
            placed = place(pts: pts, dts: dts, duration: 0, shift: shift)
        }
        return PacketPlacement(pts: placed?.pts, dts: placed?.dts ?? (dts == Int64.min ? dts : rescale(dts)),
                               retimed: retimer?.lastOutcome == .retimed)
    }

    func durationToNext(writtenDts: Int64, nextWrittenDts: Int64, capTicks: Int64) -> Int64? {
        guard writtenDts != Int64.min, nextWrittenDts != Int64.min else { return nil }
        let (gap, overflow) = nextWrittenDts.subtractingReportingOverflow(writtenDts)
        guard !overflow, gap > 0 else { return nil }
        if capTicks != Int64.max, gap > rescale(capTicks) { return nil }
        return gap
    }

    func writeTiming(dts: Int64, duration: Int64, previousEndDts: Int64,
                     nextWrittenDts: Int64?, capTicks: Int64) -> (dts: Int64, duration: Int64) {
        guard dts != Int64.min else { return (dts, duration) }
        let (overlap, overflow) = previousEndDts.subtractingReportingOverflow(dts)
        let start = !overflow && overlap > 0 && overlap <= frameTicks ? previousEndDts : dts
        guard let nextWrittenDts, nextWrittenDts != Int64.min else { return (start, duration) }
        if let gap = durationToNext(writtenDts: start, nextWrittenDts: nextWrittenDts, capTicks: capTicks) {
            return (start, gap)
        }
        let (backstep, underflow) = start.subtractingReportingOverflow(nextWrittenDts)
        if !underflow, backstep >= 0, backstep < frameTicks, start < Int64.max { return (start, 1) }
        return (start, duration)
    }

    static func roundedQuotient(_ n: Int64, _ d: Int64) -> Int64 {
        let q = n / d
        let r = n % d
        return 2 * abs(r) >= d ? (r < 0 ? q - 1 : q + 1) : q
    }
}

// MARK: - 2:3 Pulldown Cadence Retimer (Sodalite#236)

final class PulldownCadenceRetimer {
    enum Outcome: Equatable { case retimed, gridded, passedThrough }

    static let windowCapacity = 48
    static let windowEdge = 8
    static let minimumSpacings = 8

    let grid: CFRFrameGrid
    private let latch: PulldownCadenceLatch?
    private let field: Double
    private let sourceTick: Double
    private var origin: Int64
    private var window: [(source: Int64, placed: Int64)] = []
    private var deviations: [Int64] = []
    private(set) var lastOutcome: Outcome = .passedThrough

    init?(grid: CFRFrameGrid, latch: PulldownCadenceLatch? = nil) {
        let rate = Double(grid.outputTimeBase.den) / Double(grid.frameTicks)
        guard abs(rate - 24000.0 / 1001.0) < 0.01 || abs(rate - 24) < 0.01 else { return nil }
        self.grid = grid
        self.latch = latch
        self.field = Double(grid.frameTicks) * 2 / 5
        self.sourceTick = Double(max(grid.rescale(1) - grid.rescale(0), 1))
        self.origin = grid.rescale(grid.originPts)
    }

    func place(pts: Int64, dts: Int64, duration: Int64, shift: Int64) -> (pts: Int64, dts: Int64, duration: Int64)? {
        guard pts != Int64.min else {
            lastOutcome = .passedThrough
            return grid.place(pts: pts, dts: dts, duration: duration, shift: shift)
        }
        let unshift = shift == Int64.min ? 0 : shift
        let source = grid.rescale(pts &+ unshift)
        let shiftOut = grid.rescale(unshift)
        if isFilmCadence() {
            latch?.confirm()
            if let placed = retime(source) {
                record(source: source, placed: placed)
                lastOutcome = .retimed
                let outDts = dts == Int64.min ? dts : min(slot(for: grid.rescale(dts &+ unshift)) &- shiftOut, placed &- shiftOut)
                return (placed &- shiftOut, outDts, grid.frameTicks)
            }
            record(source: source, placed: source)
            lastOutcome = .passedThrough
            return nil
        }
        let gridded = grid.place(pts: pts, dts: dts, duration: duration, shift: shift)
        record(source: source, placed: gridded.map { $0.pts &+ shiftOut } ?? source)
        lastOutcome = gridded == nil ? .passedThrough : .gridded
        return gridded
    }

    private func isFilmCadence() -> Bool {
        let lowerEdge = window.count >= Self.windowCapacity ? Self.windowEdge : 0
        let sorted = window.map(\.source).sorted()
        guard sorted.count - lowerEdge - Self.windowEdge > Self.minimumSpacings else {
            return latch?.isConfirmed ?? false
        }
        let times = sorted[lowerEdge..<(sorted.count - Self.windowEdge)]
        var previous: Int64?
        for time in times {
            if let previous {
                let spacing = Double(time - previous)
                guard min(abs(spacing - 2 * field), abs(spacing - 3 * field)) <= sourceTick else { return false }
            }
            previous = time
        }
        let mean = Double(times.last! - times.first!) / Double(times.count - 1)
        return abs(mean - 2.5 * field) <= 0.3 * field
    }

    private func retime(_ source: Int64) -> Int64? {
        let candidate = slot(for: source)
        var placed: Int64?
        if Double(abs(source - candidate)) <= field + sourceTick, keepsOrder(source: source, placed: candidate) {
            placed = candidate
        } else if keepsOrder(source: source, placed: source) {
            origin = source; deviations.removeAll(); placed = source
        }
        guard let placed else { return nil }
        deviations.append(source - placed)
        if deviations.count > 8 { deviations.removeFirst() }
        let mean = Double(deviations.reduce(0, +)) / Double(deviations.count)
        if deviations.count >= 4, abs(mean) > field / 2 {
            origin += Int64(mean.rounded()); deviations.removeAll()
        }
        return placed
    }

    private func slot(for source: Int64) -> Int64 {
        origin &+ CFRFrameGrid.roundedQuotient(source &- origin, grid.frameTicks) &* grid.frameTicks
    }

    private func keepsOrder(source: Int64, placed: Int64) -> Bool {
        window.allSatisfy { ($0.source < source) == ($0.placed < placed) && $0.placed != placed }
    }

    private func record(source: Int64, placed: Int64) {
        window.append((source, placed))
        if window.count > Self.windowCapacity { window.removeFirst() }
    }
}

final class PulldownCadenceLatch: @unchecked Sendable {
    private let confirmed = OSAllocatedUnfairLock(initialState: false)
    var isConfirmed: Bool { confirmed.withLock { $0 } }
    func confirm() { confirmed.withLock { $0 = true } }
}
