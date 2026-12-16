// Only with the DolbyVisionStillReshaping trait (off by default).
#if DolbyVisionStillReshaping
import Foundation
import CoreGraphics
import os
import AetherLibavutil

/// Converts a Dolby Vision Profile 5 / Profile 10.0 base-layer frame (IPT-PQ-C2) to SDR sRGB using
/// RPU reshaping curves, colour matrices, and BT.2390 EETF (#103). Precomputed LUTs + Float SIMD +
/// parallel row stripes eliminate per-pixel `pow()` calls.
enum DolbyVisionStillConverter {

    struct ReshapeCurve: Sendable {
        let pivots: [Double], isMMR: [Bool], poly: [[Double]]
        let mmrOrder: [Int], mmrConst: [Double], mmrCoef: [[[Double]]]

        var isIdentity: Bool {
            pivots.count == 2 && !isMMR[0] &&
            abs(poly[0][0]) < 1e-9 && abs(poly[0][1] - 1) < 1e-9 && abs(poly[0][2]) < 1e-9
        }
        var hasMMR: Bool { isMMR.contains(true) }

        func map(_ x: Double, _ sig: (Double, Double, Double)) -> Double {
            let n = pivots.count
            guard n >= 2 else { return x }
            let clamped = min(max(x, pivots[0]), pivots[n - 1])
            var seg = 0
            while seg < n - 2 && clamped >= pivots[seg + 1] { seg += 1 }
            if isMMR[seg] {
                var s = mmrConst[seg]
                let b0 = sig.0, b1 = sig.1, b2 = sig.2, b3 = b0 * b1, b4 = b0 * b2, b5 = b1 * b2, b6 = b3 * b2
                var t0 = b0, t1 = b1, t2 = b2, t3 = b3, t4 = b4, t5 = b5, t6 = b6
                let order = min(max(1, mmrOrder[seg]), 3)
                for o in 0..<order {
                    let c = mmrCoef[seg][o]
                    s += c[0] * t0 + c[1] * t1 + c[2] * t2 + c[3] * t3 + c[4] * t4 + c[5] * t5 + c[6] * t6
                    if o + 1 < order { t0 *= b0; t1 *= b1; t2 *= b2; t3 *= b3; t4 *= b4; t5 *= b5; t6 *= b6 }
                }
                return s
            }
            let c = poly[seg]
            return c[0] + clamped * (c[1] + clamped * c[2])
        }

        func makeFloatLUT(maxCode: Int, offset: Double) -> [Float] {
            let inv = 1.0 / Double(maxCode)
            return (0...maxCode).map { Float(map(Double($0) * inv, (0, 0, 0)) - offset) }
        }
    }

    private static func readCArray<Field, Elem, Out>(
        _ field: inout Field, count: Int, as _: Elem.Type, _ transform: (Elem) -> Out
    ) -> [Out] {
        withUnsafeBytes(of: &field) { raw in
            let p = raw.bindMemory(to: Elem.self)
            return (0..<count).map { transform(p[$0]) }
        }
    }

    static func parseReshapeCurves(
        mapping: UnsafePointer<AVDOVIDataMapping>, coefDenom: Double, pivotScale: Double
    ) -> [ReshapeCurve] {
        var mapCopy = mapping.pointee
        return withUnsafePointer(to: &mapCopy.curves) { tuplePtr in
            tuplePtr.withMemoryRebound(to: AVDOVIReshapingCurve.self, capacity: 3) { curves in
                (0..<3).map { i in
                    var c = curves[i]
                    let np = Int(c.num_pivots), segs = max(np - 1, 0)
                    let pivots = readCArray(&c.pivots, count: np, as: UInt16.self) { Double($0) / pivotScale }
                    let isMMR = readCArray(&c.mapping_idc, count: segs, as: Int32.self) { $0 == AV_DOVI_MAPPING_MMR.rawValue }
                    let order = readCArray(&c.poly_order, count: segs, as: UInt8.self, Int.init)
                    let poly = withUnsafeBytes(of: &c.poly_coef) { raw -> [[Double]] in
                        let p = raw.bindMemory(to: Int64.self)
                        return (0..<segs).map { j in
                            let ord = j < order.count ? order[j] : 2
                            return (0...2).map { k in k <= ord ? Double(p[j * 3 + k]) / coefDenom : 0 }
                        }
                    }
                    let mmrOrder = readCArray(&c.mmr_order, count: segs, as: UInt8.self, Int.init)
                    let mmrConst = readCArray(&c.mmr_constant, count: segs, as: Int64.self) { Double($0) / coefDenom }
                    let mmrCoef = withUnsafeBytes(of: &c.mmr_coef) { raw -> [[[Double]]] in
                        let p = raw.bindMemory(to: Int64.self)
                        return (0..<segs).map { j in (0..<3).map { o in (0..<7).map { k in Double(p[j * 21 + o * 7 + k]) / coefDenom } } }
                    }
                    return ReshapeCurve(pivots: pivots, isMMR: isMMR, poly: poly, mmrOrder: mmrOrder, mmrConst: mmrConst, mmrCoef: mmrCoef)
                }
            }
        }
    }

    private static let lms2rgb: [Double] = [
        3.06441879, -2.16597676, 0.10155818, -0.65612108, 1.78554118, -0.12943749, 0.01736321, -0.04725154, 1.03004253,
    ]
    private static let btCol0 = SIMD3<Float>(1.660491, -0.124550, -0.018151)
    private static let btCol1 = SIMD3<Float>(-0.587641, 1.132900, -0.100579)
    private static let btCol2 = SIMD3<Float>(-0.072850, -0.008349, 1.118730)

    // Process-wide LUTs (24 KB, L1-resident) + cached per-clip BT.2390 tone LUT.
    private static let pqLutN = 4096, toneLutN = 4096, srgbLutN = 8192
    private static let pqEOTFLUT: [Float] = (0...pqLutN).map { Float(BT2390ToneCurve.pqToLinear(Double($0) / Double(pqLutN))) }
    private static let srgbSqrtLUT: [UInt8] = (0...srgbLutN).map { i in let u = Double(i) / Double(srgbLutN); return u8(srgbOETF(u * u)) }
    private struct ToneLUTCache: Sendable { var key: UInt32? = nil; var lut: [Float] = [] }
    private static let toneCache = OSAllocatedUnfairLock(initialState: ToneLUTCache())

    private static func toneLUT(minPQ: UInt16, maxPQ: UInt16) -> [Float] {
        let key = (UInt32(minPQ) << 16) | UInt32(maxPQ)
        if let hit = toneCache.withLockUnchecked({ $0.key == key ? $0.lut : nil }) { return hit }
        let curve = ToneCurve(srcMinPQ: Double(minPQ) / 4095.0, srcMaxPQ: Double(maxPQ) / 4095.0)
        let lut = (0...toneLutN).map { i -> Float in let u = Double(i) / Double(toneLutN), u2 = u * u; return Float(curve.map(u2 * u2)) }
        toneCache.withLockUnchecked { $0 = ToneLUTCache(key: key, lut: lut) }
        return lut
    }

    private struct RowContext: @unchecked Sendable {
        let yBase: UnsafePointer<UInt16>, uBase: UnsafePointer<UInt16>, vBase: UnsafePointer<UInt16>
        let yls: Int, uls: Int, vls: Int, srcW: Int, srcH: Int, dstW: Int, dstH: Int, bytesPerRow: Int, maxCode: Int
        let outBase: UnsafeMutablePointer<UInt8>, srcX: UnsafePointer<Int>
        let lut0: UnsafePointer<Float>?, lut1: UnsafePointer<Float>?, lut2: UnsafePointer<Float>?
        let curves: [ReshapeCurve], offset: (Double, Double, Double), invMax: Double
        let pqLUT: UnsafePointer<Float>, toneLUT: UnsafePointer<Float>, srgbLUT: UnsafePointer<UInt8>
        let nl0: SIMD3<Float>, nl1: SIMD3<Float>, nl2: SIMD3<Float>, c0: SIMD3<Float>, c1: SIMD3<Float>, c2: SIMD3<Float>
    }
    @inline(__always) private static func clamp01(_ x: Float) -> Float { x > 0 ? (x < 1 ? x : 1) : 0 }
    @inline(__always) private static func sampleLUT(_ lut: UnsafePointer<Float>, _ x: Float, _ n: Int) -> Float {
        let pos = clamp01(x) * Float(n), idx = min(Int(pos), n - 1), base = lut[idx]
        return base + (lut[idx + 1] - base) * (pos - Float(idx))
    }
    private static func processRows(_ ctx: RowContext, from yStart: Int, to yEnd: Int) {
        let srgbScale = Float(srgbLutN), toneScale = Float(toneLutN)
        for oy in yStart..<yEnd {
            let sy = min(ctx.srcH - 1, oy * ctx.srcH / ctx.dstH)
            let yRow = ctx.yBase.advanced(by: sy * ctx.yls)
            let uRow = ctx.uBase.advanced(by: (sy >> 1) * ctx.uls)
            let vRow = ctx.vBase.advanced(by: (sy >> 1) * ctx.vls)
            let outRow = ctx.outBase.advanced(by: oy * ctx.bytesPerRow)
            for ox in 0..<ctx.dstW {
                let sx = ctx.srcX[ox], cx = sx >> 1
                let yc = min(Int(yRow[sx]), ctx.maxCode), uc = min(Int(uRow[cx]), ctx.maxCode), vc = min(Int(vRow[cx]), ctx.maxCode)
                let s0: Float, s1: Float, s2: Float
                if let l0 = ctx.lut0, let l1 = ctx.lut1, let l2 = ctx.lut2 {
                    s0 = l0[yc]; s1 = l1[uc]; s2 = l2[vc]
                } else {
                    let e0 = Double(yc) * ctx.invMax, e1 = Double(uc) * ctx.invMax, e2 = Double(vc) * ctx.invMax
                    s0 = ctx.lut0.map { $0[yc] } ?? Float(ctx.curves[0].map(e0, (e0, e1, e2)) - ctx.offset.0)
                    s1 = ctx.lut1.map { $0[uc] } ?? Float(ctx.curves[1].map(e1, (e0, e1, e2)) - ctx.offset.1)
                    s2 = ctx.lut2.map { $0[vc] } ?? Float(ctx.curves[2].map(e2, (e0, e1, e2)) - ctx.offset.2)
                }
                let pq = ctx.nl0 * s0 + ctx.nl1 * s1 + ctx.nl2 * s2
                let rgb2020 = ctx.c0 * sampleLUT(ctx.pqLUT, pq.x, pqLutN)
                    + ctx.c1 * sampleLUT(ctx.pqLUT, pq.y, pqLutN)
                    + ctx.c2 * sampleLUT(ctx.pqLUT, pq.z, pqLutN)
                let y = rgb2020.x * 0.2627 + rgb2020.y * 0.6780 + rgb2020.z * 0.0593
                let tPos = sqrtf(sqrtf(clamp01(y))) * toneScale, tIdx = min(Int(tPos), toneLutN - 1)
                let tBase = ctx.toneLUT[tIdx], yd = tBase + (ctx.toneLUT[tIdx + 1] - tBase) * (tPos - Float(tIdx))
                var rgb = rgb2020 * (y > 1e-6 ? yd / y : 0)
                let mx = max(rgb.x, max(rgb.y, rgb.z))
                if mx > 1.0 && mx > yd { rgb += (SIMD3<Float>(repeating: yd) - rgb) * ((mx - 1.0) / (mx - yd)) }
                let rgb709 = btCol0 * rgb.x + btCol1 * rgb.y + btCol2 * rgb.z
                let sq = SIMD3<Float>(clamp01(rgb709.x), clamp01(rgb709.y), clamp01(rgb709.z)).squareRoot() * srgbScale
                let o = ox * 4
                outRow[o] = ctx.srgbLUT[min(Int(sq.x + 0.5), srgbLutN)]
                outRow[o + 1] = ctx.srgbLUT[min(Int(sq.y + 0.5), srgbLutN)]
                outRow[o + 2] = ctx.srgbLUT[min(Int(sq.z + 0.5), srgbLutN)]
                outRow[o + 3] = 0xFF
            }
        }
    }

    static func makeImage(frame: UnsafeMutablePointer<AVFrame>, targetWidth: Int, sar: AVRational) -> CGImage? {
        guard AVPixelFormat(rawValue: frame.pointee.format) == AV_PIX_FMT_YUV420P10LE,
              let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA), let metaRaw = sd.pointee.data else { return nil }
        let base = UnsafeRawPointer(metaRaw), meta = base.assumingMemoryBound(to: AVDOVIMetadata.self)
        let header = base.advanced(by: Int(meta.pointee.header_offset)).assumingMemoryBound(to: AVDOVIRpuDataHeader.self)
        let color = base.advanced(by: Int(meta.pointee.color_offset)).assumingMemoryBound(to: AVDOVIColorMetadata.self)
        let bitDepth = Int(header.pointee.bl_bit_depth)
        guard (8...16).contains(bitDepth) else { return nil }
        let maxCode = (1 << bitDepth) - 1
        let maxVal = Double(maxCode), srcW = Int(frame.pointee.width), srcH = Int(frame.pointee.height)
        guard srcW > 0, srcH > 0, let yPlane = frame.pointee.data.0, let uPlane = frame.pointee.data.1,
              let vPlane = frame.pointee.data.2, let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let (dstW, dstH) = FrameDecodeContext.displayDimensions(srcW: srcW, srcH: srcH, sar: sar, targetWidth: targetWidth > 0 ? targetWidth : srcW)
        guard dstW > 0, dstH > 0 else { return nil }

        var cm = color.pointee
        let nonlinear = readCArray(&cm.ycc_to_rgb_matrix, count: 9, as: AVRational.self, q2d)
        let combined = matMul(lms2rgb, readCArray(&cm.rgb_to_lms_matrix, count: 9, as: AVRational.self, q2d))
        let off = readCArray(&cm.ycc_to_rgb_offset, count: 3, as: AVRational.self, q2d)
        let mapping = base.advanced(by: Int(meta.pointee.mapping_offset)).assumingMemoryBound(to: AVDOVIDataMapping.self)
        let coefDenom = Double(UInt64(1) << UInt64(header.pointee.coef_log2_denom))
        let curves = parseReshapeCurves(mapping: mapping, coefDenom: coefDenom, pivotScale: maxVal)
        let needsReshape = curves.count == 3 && !curves.allSatisfy(\.isIdentity)

        func lutFor(_ idx: Int) -> [Float]? {
            if !needsReshape { return (0...maxCode).map { Float(Double($0) / maxVal - off[idx]) } }
            return curves[idx].hasMMR ? nil : curves[idx].makeFloatLUT(maxCode: maxCode, offset: off[idx])
        }
        let l0Arr = lutFor(0), l1Arr = lutFor(1), l2Arr = lutFor(2)
        let tLUT = toneLUT(minPQ: cm.source_min_pq, maxPQ: cm.source_max_pq)
        let srcX = (0..<dstW).map { min(srcW - 1, $0 * srcW / dstW) }
        func cols(_ m: [Double]) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
            (SIMD3(Float(m[0]), Float(m[3]), Float(m[6])), SIMD3(Float(m[1]), Float(m[4]), Float(m[7])), SIMD3(Float(m[2]), Float(m[5]), Float(m[8])))
        }
        let (nl0, nl1, nl2) = cols(nonlinear), (c0, c1, c2) = cols(combined)
        let yBase = UnsafeRawPointer(yPlane).assumingMemoryBound(to: UInt16.self)
        let uBase = UnsafeRawPointer(uPlane).assumingMemoryBound(to: UInt16.self)
        let vBase = UnsafeRawPointer(vPlane).assumingMemoryBound(to: UInt16.self)
        let yls = Int(frame.pointee.linesize.0) / 2, uls = Int(frame.pointee.linesize.1) / 2, vls = Int(frame.pointee.linesize.2) / 2

        return FrameDecodeContext.makeRGBAImage(width: dstW, height: dstH, colorSpace: srgbSpace) { outBase, bytesPerRow in
            func withOpt(_ arr: [Float]?, _ body: (UnsafePointer<Float>?) -> Void) {
                if let arr { arr.withUnsafeBufferPointer { body($0.baseAddress) } } else { body(nil) }
            }
            withOpt(l0Arr) { p0 in withOpt(l1Arr) { p1 in withOpt(l2Arr) { p2 in
                srcX.withUnsafeBufferPointer { sxBuf in pqEOTFLUT.withUnsafeBufferPointer { pqBuf in
                    tLUT.withUnsafeBufferPointer { tBuf in srgbSqrtLUT.withUnsafeBufferPointer { sBuf in
                        let ctx = RowContext(
                            yBase: yBase, uBase: uBase, vBase: vBase, yls: yls, uls: uls, vls: vls,
                            srcW: srcW, srcH: srcH, dstW: dstW, dstH: dstH, bytesPerRow: bytesPerRow, maxCode: maxCode,
                            outBase: outBase, srcX: sxBuf.baseAddress!, lut0: p0, lut1: p1, lut2: p2,
                            curves: curves, offset: (off[0], off[1], off[2]), invMax: 1.0 / maxVal,
                            pqLUT: pqBuf.baseAddress!, toneLUT: tBuf.baseAddress!, srgbLUT: sBuf.baseAddress!,
                            nl0: nl0, nl1: nl1, nl2: nl2, c0: c0, c1: c1, c2: c2)
                        if dstW * dstH < 131_072 {
                            processRows(ctx, from: 0, to: dstH)
                        } else {
                            let stripe = 16, chunks = (dstH + stripe - 1) / stripe
                            DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                                let y0 = chunk * stripe; processRows(ctx, from: y0, to: min(y0 + stripe, dstH))
                            }
                        }
                    }}
                }}
            }}}
            return true
        }
    }

    static func q2d(_ r: AVRational) -> Double { r.den != 0 ? Double(r.num) / Double(r.den) : 0 }
    static func matMul(_ a: [Double], _ b: [Double]) -> [Double] {
        (0..<9).map { i in let r = (i / 3) * 3, c = i % 3; return a[r] * b[c] + a[r + 1] * b[3 + c] + a[r + 2] * b[6 + c] }
    }
    static func pqEOTF(_ e: Double) -> Double { BT2390ToneCurve.pqToLinear(e) }
    static func pqOETF(_ l: Double) -> Double { BT2390ToneCurve.linearToPQ(l) }
    /// BT.2390 EETF anchored on the DV RPU source PQ range (fit to libplacebo's static curve).
    struct ToneCurve {
        private let srcMin: Double, rng: Double, maxLum: Double, minLum: Double, ks: Double
        private static let dstWhiteLinear = 100.0 / 10_000.0
        init(srcMinPQ: Double, srcMaxPQ: Double) {
            let lo = min(max(srcMinPQ, 0), 1); var hi = min(max(srcMaxPQ, 0), 1)
            if hi <= lo + 1e-4 { hi = BT2390ToneCurve.linearToPQ(0.1) }
            srcMin = lo; rng = hi - lo
            maxLum = min(max((BT2390ToneCurve.linearToPQ(Self.dstWhiteLinear) - lo) / rng, 0), 1)
            minLum = max((BT2390ToneCurve.linearToPQ(0.05 / 10_000.0) - lo) / rng, 0)
            ks = min(max(1.982 * (maxLum - 0.5), 0), maxLum)
        }
        func map(_ sceneLuma: Double) -> Double {
            let x = BT2390ToneCurve.linearToPQ(sceneLuma)
            var e = BT2390ToneCurve.hermite(e: min(max((x - srcMin) / rng, 0), 1), kneeStart: ks, maxLum: maxLum)
            let d = 1 - e, d2 = d * d; e += minLum * d2 * d2
            return BT2390ToneCurve.pqToLinear(e * rng + srcMin) / Self.dstWhiteLinear
        }
    }
    static func srgbOETF(_ x: Double) -> Double {
        let v = min(max(x, 0), 1); return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055
    }
    private static func u8(_ x: Double) -> UInt8 { UInt8(min(max(x, 0), 1) * 255.0 + 0.5) }
}
#endif
