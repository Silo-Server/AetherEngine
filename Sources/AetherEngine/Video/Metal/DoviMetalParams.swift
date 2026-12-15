// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation

enum DoviMapping: UInt32, Sendable { case polynomial = 0, mmr = 1 }
enum DoviNlqMethod: UInt32, Sendable { case linear = 0, none = 0xFFFF_FFFF }
enum DoviDither: UInt32, Sendable { case none = 0, bayer8x8 = 1, debugRawVDR = 2, fullPrecision = 3 }

struct DoviComposerFlags: OptionSet, Sendable {
    let rawValue: UInt32
    init(rawValue: UInt32) { self.rawValue = rawValue }
    static let disableResidual = DoviComposerFlags(rawValue: 0x1)
    static let lumaMmr = DoviComposerFlags(rawValue: 0x2)
    #if DEBUG
    static let debugCositedElChroma = DoviComposerFlags(rawValue: 0x4)
    static let debugAnnexBElLuma = DoviComposerFlags(rawValue: 0x8)
    #endif
}

/// Piecewise reshaping curve for one component; mirrors `struct DoviPolynomialParams` in `DoviShaderSource`.
struct DoviPolynomialParams: Equatable, Sendable {
    static let maxPivots = 9, maxPieces = 8
    static let stride = 4 * (1 + maxPivots + maxPieces * 6)

    var numPivots: UInt32 = 0
    var pivots: [UInt32] = .init(repeating: 0, count: DoviPolynomialParams.maxPivots)
    var method: [UInt32] = .init(repeating: 0, count: DoviPolynomialParams.maxPieces)
    var order: [UInt32] = .init(repeating: 0, count: DoviPolynomialParams.maxPieces)
    var coef: [[Int32]] = .init(repeating: [0, 0, 0], count: DoviPolynomialParams.maxPieces)
    var coefShift: [UInt32] = .init(repeating: 0, count: DoviPolynomialParams.maxPieces)

    init() {}
    static var identity: DoviPolynomialParams { DoviPolynomialParams() }
    var isIdentity: Bool { numPivots < 2 }

    mutating func clampToCapacity() {
        if numPivots > UInt32(Self.maxPivots) { numPivots = 0 }
        for i in coefShift.indices where coefShift[i] > 31 { coefShift[i] = 31 }
        if pivots.count < Self.maxPivots { pivots += Array(repeating: 0, count: Self.maxPivots - pivots.count) }
    }

    var usesMmr: Bool {
        guard numPivots >= 2 else { return false }
        let pieces = min(Int(numPivots) - 1, Self.maxPieces)
        return (0..<pieces).contains { $0 < method.count && method[$0] == DoviMapping.mmr.rawValue }
    }
}

/// Multiple-model regression coefficients per reshaping piece; mirrors `struct DoviMmrParams`.
struct DoviMmrParams: Equatable, Sendable {
    static let maxPieces = DoviPolynomialParams.maxPieces, coefficientsPerPiece = 21
    static let stride = 4 * (maxPieces + maxPieces * coefficientsPerPiece + 1)

    var constant: [Int32] = [Int32](repeating: 0, count: DoviMmrParams.maxPieces)
    var coef: [[Int32]] = Array(repeating: [Int32](repeating: 0, count: DoviMmrParams.coefficientsPerPiece), count: DoviMmrParams.maxPieces)
    var coefShift: UInt32 = 0
    init() {}
}

/// Inverse non-linear quantisation for one component; mirrors `struct DoviNlqParams`.
struct DoviNlqParams: Equatable, Sendable {
    static let stride = 4 * 8

    var nlqMethod: DoviNlqMethod = .linear
    var nlqOffset: Int32 = 0, nlqScale: Int32 = 0, nlqThreshold: Int32 = 0, vdrInMax: Int32 = 0
    var nlqShift: UInt32 = 0, nlqPivots: [UInt32] = [0, 1023]
    init() {}
    static var disabled: DoviNlqParams { var n = DoviNlqParams(); n.nlqMethod = .none; return n }
}

/// Parameter block uploaded to the FEL kernels; mirrors `struct DoviMetalParams` in `DoviShaderSource`.
struct DoviMetalParams: Sendable {
    var blWidth: UInt32 = 3840, blHeight: UInt32 = 2160, elWidth: UInt32 = 1920, elHeight: UInt32 = 1080
    var targetMode: UInt32 = 0, ditherMode: DoviDither = .bayer8x8, frameIndex: UInt32 = 0, flags: DoviComposerFlags = []
    var polyY = DoviPolynomialParams(), mmrY = DoviMmrParams(), nlqY = DoviNlqParams()
    var polyCb = DoviPolynomialParams(), mmrCb = DoviMmrParams(), nlqCb = DoviNlqParams()
    var polyCr = DoviPolynomialParams(), mmrCr = DoviMmrParams(), nlqCr = DoviNlqParams()
    var minPq: UInt32 = 0, maxPq: UInt32 = 3079, avgPq: UInt32 = 1500
    var blMax: UInt32 = 1023, vdrMax: UInt32 = 4095, vdrScale: UInt32 = 4

    init() {}

    static let serializedSize = 4 * 8 + 3 * (DoviPolynomialParams.stride + DoviMmrParams.stride + DoviNlqParams.stride) + 4 * 6

    mutating func setBitDepths(bl: Int, vdr: Int) -> Bool {
        guard bl >= 8, bl <= 16, vdr >= bl, vdr <= 16 else { return false }
        blMax = UInt32((1 << bl) - 1); vdrMax = UInt32((1 << vdr) - 1); vdrScale = UInt32(1 << (vdr - bl))
        return true
    }

    private struct BufferWriter {
        let buffer: UnsafeMutableRawBufferPointer
        var offset = 0

        init(buffer: UnsafeMutableRawBufferPointer) {
            precondition(buffer.count >= DoviMetalParams.serializedSize, "Buffer too small for serialized DoviMetalParams")
            self.buffer = buffer
        }

        mutating func u32(_ v: UInt32) { buffer.storeBytes(of: v.littleEndian, toByteOffset: offset, as: UInt32.self); offset += 4 }
        mutating func i32(_ v: Int32) { buffer.storeBytes(of: v.littleEndian, toByteOffset: offset, as: Int32.self); offset += 4 }
        mutating func u32s(_ values: [UInt32], count: Int) { for i in 0..<count { u32(i < values.count ? values[i] : 0) } }
        mutating func i32s(_ values: [Int32], count: Int) { for i in 0..<count { i32(i < values.count ? values[i] : 0) } }

        mutating func append(_ poly: DoviPolynomialParams) {
            let start = offset
            u32(poly.numPivots)
            u32s(poly.pivots, count: DoviPolynomialParams.maxPivots)
            u32s(poly.method, count: DoviPolynomialParams.maxPieces)
            u32s(poly.order, count: DoviPolynomialParams.maxPieces)
            for p in 0..<DoviPolynomialParams.maxPieces { i32s(p < poly.coef.count ? poly.coef[p] : [], count: 3) }
            u32s(poly.coefShift, count: DoviPolynomialParams.maxPieces)
            precondition(offset - start == DoviPolynomialParams.stride, "DoviPolynomialParams stride mismatch")
        }

        mutating func append(_ mmr: DoviMmrParams) {
            let start = offset
            i32s(mmr.constant, count: DoviMmrParams.maxPieces)
            for p in 0..<DoviMmrParams.maxPieces { i32s(p < mmr.coef.count ? mmr.coef[p] : [], count: DoviMmrParams.coefficientsPerPiece) }
            u32(mmr.coefShift)
            precondition(offset - start == DoviMmrParams.stride, "DoviMmrParams stride mismatch")
        }

        mutating func append(_ nlq: DoviNlqParams) {
            let start = offset
            u32(nlq.nlqMethod.rawValue); i32(nlq.nlqOffset); i32(nlq.nlqScale); i32(nlq.nlqThreshold)
            i32(nlq.vdrInMax); u32(nlq.nlqShift)
            u32(nlq.nlqPivots.count > 0 ? nlq.nlqPivots[0] : 0); u32(nlq.nlqPivots.count > 1 ? nlq.nlqPivots[1] : 0)
            precondition(offset - start == DoviNlqParams.stride, "DoviNlqParams stride mismatch")
        }
    }

    func serialize(into buffer: UnsafeMutableRawBufferPointer) {
        var w = BufferWriter(buffer: buffer)
        w.u32(blWidth); w.u32(blHeight); w.u32(elWidth); w.u32(elHeight)
        w.u32(targetMode); w.u32(ditherMode.rawValue); w.u32(frameIndex); w.u32(flags.rawValue)
        w.append(polyY); w.append(mmrY); w.append(nlqY)
        w.append(polyCb); w.append(mmrCb); w.append(nlqCb)
        w.append(polyCr); w.append(mmrCr); w.append(nlqCr)
        w.u32(minPq); w.u32(maxPq); w.u32(avgPq); w.u32(blMax); w.u32(vdrMax); w.u32(vdrScale)
        precondition(w.offset == Self.serializedSize, "DoviMetalParams size mismatch")
    }

    func serialize() -> Data {
        var data = Data(count: Self.serializedSize)
        data.withUnsafeMutableBytes { serialize(into: $0) }
        return data
    }
}
#endif
