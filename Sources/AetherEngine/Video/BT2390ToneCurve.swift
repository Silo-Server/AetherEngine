import Foundation

/// ITU-R BT.2390 EETF (section 5.4.1) on PQ values (AE#957), plus shared ST 2084 PQ EOTF/OETF and Hermite
/// roll-off helpers reused by Dolby Vision still conversion and FEL curve verification.
struct BT2390ToneCurve: Equatable, Sendable {
    let sourcePeakNits: Double, targetPeakNits: Double, sourcePeakPQ: Double, maxLum: Double, kneeStart: Double

    init?(sourcePeakNits: Double, targetPeakNits: Double) {
        guard sourcePeakNits.isFinite, targetPeakNits.isFinite, targetPeakNits > 0, sourcePeakNits <= 10_000,
              targetPeakNits < sourcePeakNits else { return nil }
        let peakPQ = Self.pq(nits: sourcePeakNits), maxLum = Self.pq(nits: targetPeakNits) / peakPQ
        guard maxLum >= 1.0 / 3 else { return nil }
        self.sourcePeakNits = sourcePeakNits; self.targetPeakNits = targetPeakNits
        sourcePeakPQ = peakPQ; self.maxLum = maxLum; kneeStart = 1.5 * maxLum - 0.5
    }

    func map(pq e: Double) -> Double {
        let e1 = min(max(e / sourcePeakPQ, 0), 1)
        return e1 < kneeStart ? e : Self.hermite(e: e1, kneeStart: kneeStart, maxLum: maxLum) * sourcePeakPQ
    }

    var kneeNits: Double { Self.nits(pq: kneeStart * sourcePeakPQ) }
    func map(nits: Double) -> Double { Self.nits(pq: map(pq: Self.pq(nits: nits))) }

    func outputMetadata(from source: HDR10StaticMetadata) -> HDR10StaticMetadata {
        func mapped(_ level: Int) -> Int { level > 0 ? max(1, Int(map(nits: Double(level)).rounded())) : 0 }
        let maxCLL = mapped(source.maxCLL), maxFALL = mapped(source.maxFALL)
        return HDR10StaticMetadata(maxCLL: maxCLL, maxFALL: maxCLL > 0 ? min(maxFALL, maxCLL) : maxFALL,
                                   masteringPeakNits: targetPeakNits, masteringMinNits: source.masteringMinNits)
    }

    private static let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128
    private static let c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32

    static func hermite(e: Double, kneeStart: Double, maxLum: Double) -> Double {
        guard e > kneeStart, kneeStart < 1 else { return e }
        let t = (e - kneeStart) / (1 - kneeStart), t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * kneeStart + (t3 - 2 * t2 + t) * (1 - kneeStart) + (-2 * t3 + 3 * t2) * maxLum
    }

    /// SMPTE ST 2084 OETF/EOTF on normalized scene-linear luminance (1.0 == 10000 nits) <-> PQ [0, 1].
    static func linearToPQ(_ linear: Double) -> Double {
        let y = pow(min(max(linear, 0), 1), m1)
        return pow((c1 + c2 * y) / (1 + c3 * y), m2)
    }
    static func pqToLinear(_ e: Double) -> Double {
        let p = pow(min(max(e, 0), 1), 1 / m2)
        return pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
    }
    static func linearToPQ(_ linear: Float) -> Float {
        let yp = powf(max(0, linear), Float(m1))
        return powf((Float(c1) + Float(c2) * yp) / (1 + Float(c3) * yp), Float(m2))
    }
    static func pqToLinear(_ e: Float) -> Float {
        let ep = powf(max(0, min(1, e)), 1 / Float(m2))
        return powf(max(ep - Float(c1), 0) / (Float(c2) - Float(c3) * ep), 1 / Float(m1))
    }
    static func pq(nits: Double) -> Double { linearToPQ(nits / 10_000) }
    static func nits(pq e: Double) -> Double { 10_000 * pqToLinear(e) }
}

/// Which of the source's values set the peak the curve maps from.
public enum ToneMapSourcePeak: String, Equatable, Sendable {
    /// The mastering display's peak luminance.
    case mastering
    /// MaxCLL, the brightest pixel in the title, when it is below the mastering peak.
    case maxCLL

    static func choose(masteringPeakNits: Double?, maxCLL: Int?) -> (nits: Double, from: ToneMapSourcePeak)? {
        let m = masteringPeakNits.flatMap { $0 > 0 ? $0 : nil }, b = maxCLL.flatMap { $0 > 0 ? Double($0) : nil }
        switch (m, b) {
        case let (m?, b?): return b < m ? (b, .maxCLL) : (m, .mastering)
        case let (m?, nil): return (m, .mastering)
        case let (nil, b?): return (b, .maxCLL)
        case (nil, nil): return nil
        }
    }
}

/// Pre-collected BT.2390 Hermite cubic matching `FrameChainToneMapParams` in `FrameChainShaderSource`.
struct FrameChainToneMapParams: Equatable {
    var kneePQ: Float, xScale: Float, xOffset: Float, c0: Float, c1: Float, c2: Float, c3: Float

    init(_ curve: BT2390ToneCurve) {
        let ks = curve.kneeStart, peak = curve.sourcePeakPQ, m = curve.maxLum, rollOff = 1 - ks
        kneePQ = Float(ks * peak); xScale = Float(1 / (peak * rollOff)); xOffset = Float(ks / rollOff)
        c0 = Float(ks * peak); c1 = Float(rollOff * peak)
        c2 = Float((-3 * ks - 2 * rollOff + 3 * m) * peak); c3 = Float((2 * ks + rollOff - 2 * m) * peak)
    }
}
