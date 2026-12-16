// Only with the DolbyVisionFelCurves trait (off by default).
#if DolbyVisionFelCurves
import Foundation

struct FelCurveSamples: Sendable {
    var base: [Float] = []
    var residual: [Float] = []
    var count: Int { base.count }
}

/// Ordinary least-squares piecewise polynomial fit of FEL luma residual over fixed stream pivots.
enum FelCurveFit {
    static let lumaPieces = 8
    static let minimumSamplesPerPiece = 30

    static func lumaResidual(_ samples: FelCurveSamples, pivots: [UInt16], baseBits: Int = 10, vdrBits: Int = 12) -> FelCurve {
        let coefs = residualCurve(base: samples.base, residual: samples.residual, pivots: pivots,
                                  baseMax: Double((1 << baseBits) - 1), vdrMax: Double((1 << vdrBits) - 1))
        return FelCurve(pivots: pivots, coefs: coefs)
    }

    static func residualCurve(base: [Float], residual: [Float], pivots: [UInt16], baseMax: Double, vdrMax: Double) -> [Double] {
        let pieces = pivots.count - 1
        var sx = [[Double]](repeating: [Double](repeating: 0, count: 5), count: pieces)
        var sy = [[Double]](repeating: [Double](repeating: 0, count: 3), count: pieces)
        var n = [Int](repeating: 0, count: pieces)
        var lo = [Double](repeating: .infinity, count: pieces)
        var hi = [Double](repeating: -.infinity, count: pieces)
        let upper = pivots.dropFirst().map { Float($0) }
        for i in 0..<min(base.count, residual.count) {
            let code = base[i]
            var piece = pieces - 1
            for p in 0..<(pieces - 1) where code < upper[p] { piece = p; break }
            let x = Double(code) / baseMax, y = Double(residual[i]) / vdrMax, x2 = x * x
            sx[piece][0] += 1; sx[piece][1] += x; sx[piece][2] += x2; sx[piece][3] += x2 * x; sx[piece][4] += x2 * x2
            sy[piece][0] += y; sy[piece][1] += y * x; sy[piece][2] += y * x2
            n[piece] += 1; lo[piece] = min(lo[piece], x); hi[piece] = max(hi[piece], x)
        }
        let fitted: [[Double]?] = (0..<pieces).map { p in
            let width = Double(pivots[p + 1] - pivots[p]) / baseMax
            let spread = n[p] > 0 ? (hi[p] - lo[p]) / width : 0
            let order = spread >= 0.5 ? 3 : (spread >= 0.1 ? 2 : 1)
            return n[p] >= minimumSamplesPerPiece ? solve(sx[p], sy[p], maxTerms: order) : nil
        }
        return bridgeEmptyPieces(fitted, pivots: pivots, baseMax: baseMax).flatMap { $0 }
    }

    /// Bridges unsampled pieces continuously between fitted neighbour edges so bright later frames avoid steps.
    static func bridgeEmptyPieces(_ fitted: [[Double]?], pivots: [UInt16], baseMax: Double) -> [[Double]] {
        func value(_ w: [Double], _ x: Double) -> Double { w[0] + w[1] * x + w[2] * x * x }
        func x(_ pivot: Int) -> Double { Double(pivots[pivot]) / baseMax }
        var out = fitted.map { $0 ?? [0, 0, 0] }
        var p = 0
        while p < fitted.count {
            guard fitted[p] == nil else { p += 1; continue }
            var end = p
            while end + 1 < fitted.count, fitted[end + 1] == nil { end += 1 }
            let left = p > 0 ? fitted[p - 1].map { value($0, x(p)) } : nil
            let right = end + 1 < fitted.count ? fitted[end + 1].map { value($0, x(end + 1)) } : nil
            let line: [Double]
            switch (left, right) {
            case let (l?, r?):
                let slope = (r - l) / (x(end + 1) - x(p))
                line = [l - slope * x(p), slope, 0]
            case let (l?, nil): line = [l, 0, 0]
            case let (nil, r?): line = [r, 0, 0]
            case (nil, nil): line = [0, 0, 0]
            }
            for q in p...end { out[q] = line }
            p = end + 1
        }
        return out
    }

    /// Extra RMS error in VDR codes of `carried` over `fresh` on `samples`.
    static func drift(of carried: FelCurve, against fresh: FelCurve, on samples: FelCurveSamples,
                      baseBits: Int = 10, vdrBits: Int = 12) -> Double {
        let baseMax = Double((1 << baseBits) - 1), vdrMax = Double((1 << vdrBits) - 1)
        let n = min(samples.base.count, samples.residual.count)
        guard n > 0 else { return 0 }
        var carriedSq = 0.0, freshSq = 0.0
        for i in 0..<n {
            let x = Double(samples.base[i]) / baseMax, r = Double(samples.residual[i])
            let a = r - carried.value(at: x) * vdrMax, b = r - fresh.value(at: x) * vdrMax
            carriedSq += a * a; freshSq += b * b
        }
        return max(0, (carriedSq - freshSq) / Double(n)).squareRoot()
    }

    /// Normal-equation solver by Gaussian elimination with partial pivoting, falling back to lower order.
    static func solve(_ s: [Double], _ t: [Double], maxTerms: Int = 3) -> [Double]? {
        func eliminate(_ size: Int) -> [Double]? {
            var a = (0..<size).map { r in (0..<size).map { s[r + $0] } + [t[r]] }
            for col in 0..<size {
                guard let pivot = (col..<size).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }),
                      abs(a[pivot][col]) > 1e-12 * max(1, abs(s[0])) else { return nil }
                a.swapAt(col, pivot)
                for r in 0..<size where r != col {
                    let f = a[r][col] / a[col][col]
                    for k in col...size { a[r][k] -= f * a[col][k] }
                }
            }
            let w = (0..<size).map { a[$0][size] / a[$0][$0] }
            return w.allSatisfy(\.isFinite) ? w : nil
        }
        if maxTerms >= 3, let w = eliminate(3) { return w }
        if maxTerms >= 2, let w = eliminate(2) { return w + [0] }
        return eliminate(1).map { $0 + [0, 0] }
    }
}
#endif
