// Ported from dav1d's film grain synthesis (src/filmgrain_tmpl.c, src/fg_apply_tmpl.c, dav1d 1.5.4).
//
// Copyright © 2018, Niklas Haas
// Copyright © 2018, VideoLAN and dav1d authors
// Copyright © 2018, Two Orioles, LLC
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//
// 1. Redistributions of source code must retain the above copyright notice, this
//    list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright notice,
//    this list of conditions and the following disclaimer in the documentation
//    and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
// ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
// WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR
// ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
// (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
// LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
// ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
// SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

import Foundation
import AetherLibavutil

/// Per-frame AV1 film grain table synthesis (AV1 7.18.3, 10-bit 4:2:0) matching dav1d bit-for-bit.
/// `write(...)` populates GPU `MTLBuffer` pointers directly with zero heap allocations.
struct AV1FilmGrainTables {
    static let lumaWidth = 82, lumaHeight = 73, chromaWidth = 44, chromaHeight = 38
    static let blockSize = 32, bitDepth = 10, scalingSize = 1 << bitDepth

    struct Uniforms {
        var width: Int32 = 0, height: Int32 = 0, chromaWidth: Int32 = 0, chromaHeight: Int32 = 0
        var blockCols: Int32 = 0, strideY: Int32 = 0, strideC: Int32 = 0
        var scalingShift: Int32 = 0, overlap: Int32 = 0
        var applyY: Int32 = 0, applyCb: Int32 = 0, applyCr: Int32 = 0, chromaFromLuma: Int32 = 0
        var uvMultCb: Int32 = 0, uvMultCr: Int32 = 0
        var uvLumaMultCb: Int32 = 0, uvLumaMultCr: Int32 = 0
        var uvOffsetCb: Int32 = 0, uvOffsetCr: Int32 = 0
        var minY: Int32 = 0, maxY: Int32 = 1023, minC: Int32 = 0, maxC: Int32 = 1023
    }

    var uniforms = Uniforms()
    var lumaGrain: [Int16], chromaGrain: [Int16], scaling: [UInt8], offsets: [UInt8]

    private static let grainMin = -(128 << (bitDepth - 8))
    private static let grainMax = (128 << (bitDepth - 8)) - 1
    private static let gaussian: [Int] = AV1GaussianSequence.values.map { Int($0) }
    private static let lumaNeighbourTables: [[Int]] = (0...3).map { neighbours(lag: $0, width: lumaWidth) }
    private static let chromaNeighbourTables: [[Int]] = (0...3).map { neighbours(lag: $0, width: chromaWidth) }

    /// Direct-to-`MTLBuffer` synthesis: zero Swift array allocations and zero extra copies.
    static func write(
        params: AVFilmGrainParams, width: Int, height: Int, identityMatrix: Bool,
        lumaOut: UnsafeMutablePointer<Int16>, chromaOut: UnsafeMutablePointer<Int16>,
        scalingOut: UnsafeMutablePointer<UInt8>, offsetsOut: UnsafeMutablePointer<UInt8>
    ) -> Uniforms? {
        guard params.type == AV_FILM_GRAIN_PARAMS_AV1, params.subsampling_x == 1, params.subsampling_y == 1,
              params.bit_depth_luma == 0 || params.bit_depth_luma == Int32(bitDepth), width > 0, height > 0 else { return nil }
        let aom = params.codec.aom, seed = UInt32(truncatingIfNeeded: params.seed) & 0xFFFF, lag = Int(aom.ar_coeff_lag)
        guard (0...3).contains(lag), (8...11).contains(aom.scaling_shift),
              (6...9).contains(aom.ar_coeff_shift), (0...3).contains(aom.grain_scale_shift) else { return nil }

        let blockCols = (width + blockSize - 1) / blockSize, blockRows = (height + blockSize - 1) / blockSize
        var u = Uniforms()
        u.width = Int32(width); u.height = Int32(height)
        u.chromaWidth = Int32((width + 1) >> 1); u.chromaHeight = Int32((height + 1) >> 1)
        u.blockCols = Int32(blockCols); u.scalingShift = aom.scaling_shift
        u.overlap = aom.overlap_flag != 0 ? 1 : 0; u.chromaFromLuma = aom.chroma_scaling_from_luma != 0 ? 1 : 0
        u.applyY = aom.num_y_points > 0 ? 1 : 0
        u.applyCb = (aom.num_uv_points.0 > 0 || u.chromaFromLuma != 0) ? 1 : 0
        u.applyCr = (aom.num_uv_points.1 > 0 || u.chromaFromLuma != 0) ? 1 : 0
        u.uvMultCb = aom.uv_mult.0; u.uvMultCr = aom.uv_mult.1
        u.uvLumaMultCb = aom.uv_mult_luma.0; u.uvLumaMultCr = aom.uv_mult_luma.1
        u.uvOffsetCb = aom.uv_offset.0; u.uvOffsetCr = aom.uv_offset.1
        let depthShift = Int32(bitDepth - 8)
        if aom.limit_output_range != 0 {
            u.minY = 16 << depthShift; u.maxY = 235 << depthShift
            u.minC = 16 << depthShift; u.maxC = (identityMatrix ? 235 : 240) << depthShift
        }

        let shift = 4 - Int(depthShift) + Int(aom.grain_scale_shift), arShift = Int(aom.ar_coeff_shift)
        let hasLuma = aom.num_y_points > 0, chromaPlane = chromaWidth * chromaHeight

        withUnsafeBytes(of: aom.ar_coeffs_y) { raw in
            writeTemplate(seed: seed, shift: shift, width: lumaWidth, height: lumaHeight,
                          offsets: lumaNeighbourTables[lag], coeffs: raw.baseAddress!.assumingMemoryBound(to: Int8.self),
                          arShift: arShift, luma: nil, into: lumaOut)
        }
        if u.applyCb != 0 {
            withUnsafeBytes(of: aom.ar_coeffs_uv.0) { raw in
                writeTemplate(seed: seed ^ 0xB524, shift: shift, width: chromaWidth, height: chromaHeight,
                              offsets: chromaNeighbourTables[lag], coeffs: raw.baseAddress!.assumingMemoryBound(to: Int8.self),
                              arShift: arShift, luma: hasLuma ? UnsafePointer(lumaOut) : nil, into: chromaOut)
            }
        } else { memset(chromaOut, 0, chromaPlane * 2) }
        if u.applyCr != 0 {
            withUnsafeBytes(of: aom.ar_coeffs_uv.1) { raw in
                writeTemplate(seed: seed ^ 0x49D8, shift: shift, width: chromaWidth, height: chromaHeight,
                              offsets: chromaNeighbourTables[lag], coeffs: raw.baseAddress!.assumingMemoryBound(to: Int8.self),
                              arShift: arShift, luma: hasLuma ? UnsafePointer(lumaOut) : nil, into: chromaOut + chromaPlane)
            }
        } else { memset(chromaOut + chromaPlane, 0, chromaPlane * 2) }

        memset(scalingOut, 0, 3 * scalingSize)
        if u.applyY != 0 || u.chromaFromLuma != 0 { writeScalingTuple(aom.y_points, count: Int(aom.num_y_points), limit: 14, into: scalingOut) }
        if aom.num_uv_points.0 > 0 { writeScalingTuple(aom.uv_points.0, count: Int(aom.num_uv_points.0), limit: 10, into: scalingOut + scalingSize) }
        if aom.num_uv_points.1 > 0 { writeScalingTuple(aom.uv_points.1, count: Int(aom.num_uv_points.1), limit: 10, into: scalingOut + 2 * scalingSize) }
        writeBlockOffsets(seed: seed, blockCols: blockCols, blockRows: blockRows, into: offsetsOut)
        return u
    }

    init?(params: AVFilmGrainParams, width: Int, height: Int, identityMatrix: Bool) {
        guard width > 0, height > 0 else { return nil }
        let blockCols = (width + Self.blockSize - 1) / Self.blockSize
        let blockRows = (height + Self.blockSize - 1) / Self.blockSize
        var lg = [Int16](repeating: 0, count: Self.lumaWidth * Self.lumaHeight)
        var cg = [Int16](repeating: 0, count: 2 * Self.chromaWidth * Self.chromaHeight)
        var sc = [UInt8](repeating: 0, count: 3 * Self.scalingSize)
        var off = [UInt8](repeating: 0, count: blockCols * blockRows)
        let built: Uniforms? = lg.withUnsafeMutableBufferPointer { lp in
            cg.withUnsafeMutableBufferPointer { cp in
                sc.withUnsafeMutableBufferPointer { sp in
                    off.withUnsafeMutableBufferPointer { op in
                        Self.write(params: params, width: width, height: height, identityMatrix: identityMatrix,
                                   lumaOut: lp.baseAddress!, chromaOut: cp.baseAddress!,
                                   scalingOut: sp.baseAddress!, offsetsOut: op.baseAddress!)
                    }
                }
            }
        }
        guard let built else { return nil }
        uniforms = built; lumaGrain = lg; chromaGrain = cg; scaling = sc; offsets = off
    }

    @inline(__always)
    static func random(_ bits: Int, _ state: inout UInt32) -> Int {
        let r = state, bit = ((r >> 0) ^ (r >> 1) ^ (r >> 3) ^ (r >> 12)) & 1
        state = (r >> 1) | (bit << 15)
        return Int((state >> UInt32(16 - bits)) & ((1 << UInt32(bits)) - 1))
    }

    @inline(__always)
    static func round2(_ x: Int, _ shift: Int) -> Int { (x + ((1 << shift) >> 1)) >> shift }

    static func writeBlockOffsets(seed: UInt32, blockCols: Int, blockRows: Int, into dst: UnsafeMutablePointer<UInt8>) {
        let frameSeed = Int(seed)
        var row = 0
        while row < blockRows {
            var state = frameSeed ^ (((row * 37 + 178) & 0xFF) << 8) ^ ((row * 173 + 105) & 0xFF)
            var col = 0; let rowBase = row * blockCols
            while col < blockCols {
                let bit = (state ^ (state >> 1) ^ (state >> 3) ^ (state >> 12)) & 1
                state = (state >> 1) | (bit << 15)
                dst[rowBase + col] = UInt8(truncatingIfNeeded: state >> 8)
                col += 1
            }
            row += 1
        }
    }

    static func blockOffsets(seed: UInt32, blockCols: Int, blockRows: Int) -> [UInt8] {
        var table = [UInt8](repeating: 0, count: blockRows * blockCols)
        table.withUnsafeMutableBufferPointer { if let b = $0.baseAddress { writeBlockOffsets(seed: seed, blockCols: blockCols, blockRows: blockRows, into: b) } }
        return table
    }

    static func neighbours(lag: Int, width: Int) -> [Int] {
        var out: [Int] = [], dy = -lag
        while dy <= 0 {
            var dx = -lag
            while dx <= lag {
                if dy == 0 && dx == 0 { return out }
                out.append(dy * width + dx); dx += 1
            }
            dy += 1
        }
        return out
    }

    /// Unified pointer-level template builder for luma (`luma == nil`) and chroma (`luma != nil` when adding luma).
    private static func writeTemplate(
        seed: UInt32, shift: Int, width w: Int, height h: Int, offsets: [Int],
        coeffs: UnsafePointer<Int8>, arShift: Int, luma: UnsafePointer<Int16>?, into b: UnsafeMutablePointer<Int16>
    ) {
        let total = w * h, count = offsets.count, lw = lumaWidth
        let rounding = (1 << shift) >> 1, arRounding = (1 << arShift) >> 1
        let lo = grainMin, hi = grainMax
        let lumaWeight = luma != nil ? Int(coeffs[count]) : 0
        var state = Int(seed)
        gaussian.withUnsafeBufferPointer { gp in
        offsets.withUnsafeBufferPointer { op in
            let g = gp.baseAddress!
            var i = 0
            while i < total {
                let bit = (state ^ (state >> 1) ^ (state >> 3) ^ (state >> 12)) & 1
                state = (state >> 1) | (bit << 15)
                b[i] = Int16(truncatingIfNeeded: (g[(state >> 5) & 0x7FF] + rounding) >> shift)
                i += 1
            }
            guard count > 0 || luma != nil else { return }
            let off = op.baseAddress
            var y = 3
            while y < h {
                var x = 3
                while x < w - 3 {
                    let at = y * w + x
                    var sum = 0, k = 0
                    while k < count { sum += Int(coeffs[k]) * Int(b[at + off![k]]); k += 1 }
                    if let l = luma {
                        let la = (((y - 3) << 1) + 3) * lw + ((x - 3) << 1) + 3
                        sum += ((Int(l[la]) + Int(l[la + 1]) + Int(l[la + lw]) + Int(l[la + lw + 1]) + 2) >> 2) * lumaWeight
                    }
                    var v = Int(b[at]) + ((sum + arRounding) >> arShift)
                    if v < lo { v = lo } else if v > hi { v = hi }
                    b[at] = Int16(truncatingIfNeeded: v); x += 1
                }
                y += 1
            }
        }}
    }

    static func lumaTemplate(seed: UInt32, shift: Int, lag: Int, coeffs: [Int8], arShift: Int) -> [Int] {
        var padded = coeffs
        if padded.count < 24 { padded.append(contentsOf: repeatElement(0, count: 24 - padded.count)) }
        var tmp = [Int16](repeating: 0, count: lumaWidth * lumaHeight)
        padded.withUnsafeBufferPointer { cp in tmp.withUnsafeMutableBufferPointer { tp in
            writeTemplate(seed: seed, shift: shift, width: lumaWidth, height: lumaHeight,
                          offsets: lumaNeighbourTables[lag], coeffs: cp.baseAddress!, arShift: arShift, luma: nil, into: tp.baseAddress!)
        }}
        return tmp.map { Int($0) }
    }

    static func chromaTemplate(
        seed: UInt32, shift: Int, lag: Int, coeffs: [Int8], arShift: Int, luma: [Int], addsLuma: Bool
    ) -> [Int] {
        var padded = coeffs
        if padded.count < 25 { padded.append(contentsOf: repeatElement(0, count: 25 - padded.count)) }
        let luma16 = luma.map { Int16(truncatingIfNeeded: $0) }
        var tmp = [Int16](repeating: 0, count: chromaWidth * chromaHeight)
        padded.withUnsafeBufferPointer { cp in luma16.withUnsafeBufferPointer { lp in tmp.withUnsafeMutableBufferPointer { tp in
            writeTemplate(seed: seed, shift: shift, width: chromaWidth, height: chromaHeight,
                          offsets: chromaNeighbourTables[lag], coeffs: cp.baseAddress!, arShift: arShift,
                          luma: addsLuma ? lp.baseAddress! : nil, into: tp.baseAddress!)
        }}}
        return tmp.map { Int($0) }
    }

    static func narrow(_ values: [Int], into destination: inout [Int16], at offset: Int = 0) {
        values.withUnsafeBufferPointer { sp in destination.withUnsafeMutableBufferPointer { dp in
            guard let s = sp.baseAddress, let d = dp.baseAddress, offset >= 0, offset + sp.count <= dp.count else { return }
            var i = 0; while i < sp.count { d[offset + i] = Int16(truncatingIfNeeded: s[i]); i += 1 }
        }}
    }

    private static func writeScalingCore(count: Int, xAt: (Int) -> Int, yAt: (Int) -> Int, into dst: UnsafeMutablePointer<UInt8>) {
        guard count > 0 else { return }
        let shiftX = bitDepth - 8, size = scalingSize, segments = count - 1
        withUnsafeTemporaryAllocation(of: Int.self, capacity: size) { sp in
            let v = sp.baseAddress!
            var i = 0; while i < size { v[i] = 0; i += 1 }
            let firstEnd = min(xAt(0) << shiftX, size), firstY = yAt(0)
            i = 0; while i < firstEnd { v[i] = firstY; i += 1 }
            var p = 0
            while p < segments {
                let bx = xAt(p), by = yAt(p), dx = xAt(p + 1) - bx, dy = yAt(p + 1) - by
                if dx > 0 {
                    let delta = dy * ((0x10000 + (dx >> 1)) / dx)
                    var d = 0x8000, x = 0
                    while x < dx { v[(bx + x) << shiftX] = (by + (d >> 16)) & 0xFF; d += delta; x += 1 }
                }
                p += 1
            }
            let lastY = yAt(segments); i = xAt(segments) << shiftX; while i < size { v[i] = lastY; i += 1 }
            let pad = 1 << shiftX, rnd = pad >> 1
            p = 0
            while p < segments {
                let bx = xAt(p) << shiftX, dx = (xAt(p + 1) << shiftX) - bx
                var x = 0
                while x < dx {
                    let range = v[bx + x + pad] - v[bx + x]; var r = rnd, k = 1
                    while k < pad { r += range; v[bx + x + k] = (v[bx + x] + (r >> shiftX)) & 0xFF; k += 1 }
                    x += pad
                }
                p += 1
            }
            i = 0; while i < size { dst[i] = UInt8(truncatingIfNeeded: v[i]); i += 1 }
        }
    }

    private static func writeScalingTuple<T>(_ tuple: T, count: Int, limit: Int, into dst: UnsafeMutablePointer<UInt8>) {
        let n = min(max(count, 0), limit)
        guard n > 0 else { return }
        withUnsafeBytes(of: tuple) { raw in
            writeScalingCore(count: n, xAt: { Int(raw[2 * $0]) }, yAt: { Int(raw[2 * $0 + 1]) }, into: dst)
        }
    }

    static func fillScaling(_ tables: inout [UInt8], table: Int, points: [(x: Int, y: Int)]) {
        guard !points.isEmpty, table >= 0, (table + 1) * scalingSize <= tables.count else { return }
        tables.withUnsafeMutableBufferPointer { tp in
            writeScalingCore(count: points.count, xAt: { points[$0].x }, yAt: { points[$0].y }, into: tp.baseAddress! + table * scalingSize)
        }
    }
}
