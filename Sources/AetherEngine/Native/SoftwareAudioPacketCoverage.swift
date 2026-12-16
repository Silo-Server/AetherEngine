import Foundation

/// Exact decoded sample geometry admitted from codec/stream metadata (never bitrate).
struct SoftwareAudioPacketTiming: Sendable {
    enum Layout: Sendable { case fixed(samples: Int32, packetBytes: Int?), pcm(bytesPerSampleFrame: Int) }
    let sampleRate: Int32, layout: Layout
    func samples(byteCount: Int) -> Int64? {
        guard sampleRate > 0, sampleRate <= 768_000, byteCount > 0 else { return nil }
        let result: Int64
        switch layout {
        case let .fixed(samples, packetBytes): guard packetBytes == nil || packetBytes == byteCount else { return nil }; result = Int64(samples)
        case let .pcm(bytesPerSampleFrame): guard bytesPerSampleFrame > 0, byteCount % bytesPerSampleFrame == 0 else { return nil }; result = Int64(byteCount / bytesPerSampleFrame)
        }
        return result > 0 && result <= Int64(sampleRate) / 2 ? result : nil
    }
}

/// Strict audio coverage plus AE#1202 jitter-bridged published coverage with feasible sample phase.
struct SoftwareAudioPacketCoverage: Sendable {
    private var coverage: SoftwarePacketCoverage, published: SoftwarePacketCoverage
    private let numerator: Int32, denominator: Int32, timing: SoftwareAudioPacketTiming?
    private var previousPTS: Int64?, previousSamples: Int64?, phaseLow: Int64 = 0, phaseHigh: Int64 = 0

    init(timeBaseNumerator: Int32, timeBaseDenominator: Int32, timing: SoftwareAudioPacketTiming? = nil, maximumRangeCount: Int = 4096) {
        numerator = timeBaseNumerator; denominator = timeBaseDenominator; self.timing = timing
        coverage = SoftwarePacketCoverage(maximumRangeCount: maximumRangeCount)
        published = SoftwarePacketCoverage(maximumRangeCount: maximumRangeCount)
    }

    var isFull: Bool { coverage.isFull }
    var rangeCount: Int { coverage.rangeCount }
    func rangesSeconds(timeBaseNumerator: Int32, timeBaseDenominator: Int32) -> [ClosedRange<Double>] {
        coverage.rangesSeconds(timeBaseNumerator: timeBaseNumerator, timeBaseDenominator: timeBaseDenominator)
    }
    func frontierSeconds(containing seconds: Double, timeBaseNumerator: Int32, timeBaseDenominator: Int32,
                         bridgesTimestampJitter: Bool = false) -> Double? {
        (bridgesTimestampJitter ? published : coverage).frontierSeconds(
            containing: seconds, timeBaseNumerator: timeBaseNumerator, timeBaseDenominator: timeBaseDenominator)
    }
    var jitterToleranceTicks: Int64 {
        guard numerator > 0, denominator > 0, let timing, timing.sampleRate > 0,
              case let .fixed(samples, _) = timing.layout, samples > 0 else { return 0 }
        let (frame, ov) = Int64(samples).multipliedReportingOverflow(by: Int64(denominator))
        return ov ? 0 : max(0, (frame / (Int64(timing.sampleRate) * Int64(numerator)) - 1) / 2)
    }
    mutating func prune(before tick: Int64) { coverage.prune(before: tick); published.prune(before: tick) }
    mutating func reset() { coverage.reset(); published.reset(); resetClock() }
    private mutating func resetClock() { previousPTS = nil; previousSamples = nil; phaseLow = 0; phaseHigh = 0 }

    mutating func insert(pts: Int64, duration: Int64, byteCount: Int) {
        guard pts != Int64.min, numerator > 0, denominator > 0 else { resetClock(); return }
        let prior = previousPTS, (delta, ov) = pts.subtractingReportingOverflow(prior ?? pts)
        let samples = verifiedSamples(duration: duration, byteCount: byteCount)
        var joined = false
        if !ov, delta >= 0, let prior, let prevSamples = previousSamples, samples != nil, let timing {
            let scale = Int64(timing.sampleRate) * Int64(numerator)
            let (ticks, tOv) = delta.multipliedReportingOverflow(by: scale)
            let (elapsed, eOv) = prevSamples.multipliedReportingOverflow(by: Int64(denominator))
            let (shift, sOv) = elapsed.subtractingReportingOverflow(ticks)
            let (low, lOv) = phaseLow.addingReportingOverflow(shift), (high, hOv) = phaseHigh.addingReportingOverflow(shift)
            if !tOv, !eOv, !sOv, !lOv, !hOv, max(0, low) <= min(scale - 1, high) {
                phaseLow = max(0, low); phaseHigh = min(scale - 1, high)
                if delta > 0 { record(pts: prior, duration: delta) }
                joined = true
            }
        }
        if duration == 0, !joined, !ov, delta > 0, let prior, delta <= Int64(denominator) / (2 * Int64(numerator)) { record(pts: prior, duration: delta) }
        if duration > 0 { record(pts: pts, duration: duration, bridgesJitter: true) }
        if !joined { phaseLow = 0; phaseHigh = timing.map { Int64($0.sampleRate) * Int64(numerator) - 1 } ?? 0 }
        previousPTS = pts; previousSamples = samples
    }

    private mutating func record(pts: Int64, duration: Int64, bridgesJitter: Bool = false) {
        coverage.insert(pts: pts, duration: duration)
        published.insert(pts: pts, duration: duration, bridgingGapsUpTo: bridgesJitter ? min(jitterToleranceTicks, max(0, (duration - 1) / 2)) : 0)
    }

    private func verifiedSamples(duration: Int64, byteCount: Int) -> Int64? {
        guard duration >= 0, let timing, let samples = timing.samples(byteCount: byteCount) else { return nil }
        let scale = Int64(timing.sampleRate) * Int64(numerator)
        let (length, ov) = samples.multipliedReportingOverflow(by: Int64(denominator))
        guard !ov, scale > 0 else { return nil }
        let floor = length / scale, ceil = floor + (length % scale == 0 ? 0 : 1)
        return duration == 0 || duration == floor || duration == ceil ? samples : nil
    }
}
