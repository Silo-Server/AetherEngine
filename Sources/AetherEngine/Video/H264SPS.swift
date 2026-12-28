import Foundation

private typealias CoreBitReader = BitReader

/// Minimal H.264 SPS reader (ITU-T H.264 7.3.2.1.1) for SSAI direct play, interlaced fallback (#150),
/// decoder config signature tracking (#785), and slice field context (AE#1070).
enum H264SPS {
    static let maxDimension = 16384

    struct SliceContext: Equatable, Sendable {
        let separateColourPlane: Bool
        let log2MaxFrameNum: Int
        let frameMbsOnly: Bool
    }

    static func dimensions(fromNAL nal: [UInt8]) -> (width: Int, height: Int)? { parse(fromNAL: nal).map { ($0.width, $0.height) } }
    static func frameMbsOnly(fromNAL nal: [UInt8]) -> Bool? { parse(fromNAL: nal)?.frameMbsOnly }
    static func isProgressive8Bit420(fromNAL nal: [UInt8]) -> Bool { parse(fromNAL: nal).map { $0.frameMbsOnly && $0.is8Bit420 } ?? false }
    static func decoderSignature(fromNAL nal: [UInt8]) -> [UInt8]? { parse(fromNAL: nal)?.signature }
    static func sliceContext(fromNAL nal: [UInt8]) -> SliceContext? { parse(fromNAL: nal)?.slice }

    static func spsNAL(fromExtradata extradata: [UInt8]) -> [UInt8]? {
        guard extradata.count > 1 else { return nil }
        if extradata[0] == 0x01 {
            guard extradata.count > 8, (extradata[5] & 0x1F) >= 1 else { return nil }
            let len = (Int(extradata[6]) << 8) | Int(extradata[7])
            guard len > 0, extradata.count >= 8 + len else { return nil }
            let nal = Array(extradata[8..<(8 + len)])
            return (nal[0] & 0x1F) == 7 ? nal : nil
        }
        return extradata.withUnsafeBufferPointer { extractSPSandPPS(fromAnnexB: $0)?.sps }
    }

    private static func parse(fromNAL nal: [UInt8]) -> (width: Int, height: Int, frameMbsOnly: Bool, signature: [UInt8], slice: SliceContext, is8Bit420: Bool)? {
        guard nal.count > 1, (nal[0] & 0x1F) == 7 else { return nil }
        return nal.withUnsafeBufferPointer { buf -> (width: Int, height: Int, frameMbsOnly: Bool, signature: [UInt8], slice: SliceContext, is8Bit420: Bool)? in
            RBSP.withUnescaped(buf.baseAddress! + 1, count: buf.count - 1) { rbsp -> (width: Int, height: Int, frameMbsOnly: Bool, signature: [UInt8], slice: SliceContext, is8Bit420: Bool)? in
                var r = CoreBitReader(rbsp)
                guard let profileIdc = r.u(8), r.skip(16), r.ue() != nil else { return nil }
                let coreStart = r.bitPosition

                var chromaFormatIdc = 1, separateColourPlane = false, is8Bit420 = true
                switch profileIdc {
                case 44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 244:
                    guard let cf = r.ue() else { return nil }
                    chromaFormatIdc = cf
                    if cf == 3 { separateColourPlane = r.flag() == true }
                    guard let lumaDepthMinus8 = r.ue(), let chromaDepthMinus8 = r.ue() else { return nil }
                    is8Bit420 = cf == 1 && lumaDepthMinus8 == 0 && chromaDepthMinus8 == 0
                    _ = r.flag()
                    if r.flag() == true {
                        for i in 0..<(chromaFormatIdc != 3 ? 8 : 12) where r.flag() == true { skipScalingList(&r, size: i < 6 ? 16 : 64) }
                    }
                default: break
                }

                guard let log2MaxFrameNumMinus4 = r.ue(), let pocType = r.ue() else { return nil }
                if pocType == 0 { guard r.ue() != nil else { return nil } }
                else if pocType == 1 {
                    _ = r.flag()
                    guard r.se() != nil, r.se() != nil, let n = r.ue() else { return nil }
                    for _ in 0..<n { guard r.se() != nil else { return nil } }
                }
                guard r.ue() != nil else { return nil }
                _ = r.flag()

                guard let widthMbsMinus1 = r.ue(), let heightMapUnitsMinus1 = r.ue(), let frameMbsOnly = r.flag() else { return nil }
                guard widthMbsMinus1 < maxDimension / 16, heightMapUnitsMinus1 < maxDimension / 16 else { return nil }
                var width = (widthMbsMinus1 + 1) * 16
                var height = (heightMapUnitsMinus1 + 1) * (frameMbsOnly ? 16 : 32)
                if !frameMbsOnly { _ = r.flag() }
                _ = r.flag()
                if r.flag() == true {
                    guard let cl = r.ue(), let cr = r.ue(), let ct = r.ue(), let cb = r.ue() else { return nil }
                    let (subW, subH) = chromaFormatIdc == 1 ? (2, 2) : (chromaFormatIdc == 2 ? (2, 1) : (1, 1))
                    width -= (cl + cr) * subW
                    height -= (ct + cb) * subH * (frameMbsOnly ? 1 : 2)
                }
                guard width > 0, height > 0, width <= maxDimension, height <= maxDimension else { return nil }

                var core = CoreBitReader(rbsp, bitOffset: coreStart), signature = [UInt8(profileIdc)]
                var rem = r.bitPosition - coreStart
                signature.reserveCapacity(1 + (rem + 7) / 8)
                while rem >= 8 { guard let byte = core.u(8) else { return nil }; signature.append(UInt8(byte)); rem -= 8 }
                if rem > 0 { guard let tail = core.u(rem) else { return nil }; signature.append(UInt8(tail << (8 - rem))) }
                return (width, height, frameMbsOnly, signature,
                        SliceContext(separateColourPlane: separateColourPlane, log2MaxFrameNum: log2MaxFrameNumMinus4 + 4, frameMbsOnly: frameMbsOnly), is8Bit420)
            } ?? nil
        }
    }

    static func extractSPSandPPS(fromAnnexB data: UnsafeBufferPointer<UInt8>) -> (sps: [UInt8], pps: [UInt8])? {
        guard let base = data.baseAddress else { return nil }
        var sps: [UInt8]?, pps: [UInt8]?
        AnnexB.forEachNALUnit(base, count: data.count) { _, range in
            let type = data[range.lowerBound] & 0x1F
            if type == 7, sps == nil { sps = Array(data[range]) }
            else if type == 8, pps == nil { pps = Array(data[range]) }
            return sps == nil || pps == nil
        }
        return (sps != nil && pps != nil) ? (sps!, pps!) : nil
    }

    struct PictureStart {
        fileprivate(set) var isIDR = false, isIntra = false
        /// `recovery_frame_cnt` of its recovery point: 0 is a whole picture, more a stream that refreshes a part of each.
        fileprivate(set) var recoveryFrames: Int?
        var isEntry: Bool { isIDR || (isIntra && recoveryFrames == 0) }
    }

    /// AE#627: IDR slice or all-I/SI picture behind a recovery point SEI with `recovery_frame_cnt == 0`.
    static func isRandomAccessEntry(fromAnnexB data: UnsafeBufferPointer<UInt8>) -> Bool { pictureStart(fromAnnexB: data).isEntry }

    static func pictureStart(fromAnnexB data: UnsafeBufferPointer<UInt8>) -> PictureStart {
        guard let base = data.baseAddress else { return PictureStart() }
        var picture = PictureStart(), sawSlice = false, allIntra = true
        AnnexB.forEachNALUnit(base, count: data.count) { _, range in
            let start = range.lowerBound, end = range.upperBound
            switch data[start] & 0x1F {
            case 5:
                // Only the header is left of it.
                guard range.count > 1 else { return true }
                picture.isIDR = true; return false
            case 1:
                sawSlice = true
                let ok = RBSP.withUnescaped(base + start + 1, count: min(end, start + 17) - (start + 1)) { head -> Bool in
                    var r = CoreBitReader(head)
                    guard r.ue() != nil, let t = r.ue() else { return false }
                    if t % 5 != 2 && t % 5 != 4 { allIntra = false }
                    return true
                } ?? false
                if !ok { allIntra = false; return false }
            case 6:
                let count = RBSP.withUnescaped(base + start + 1, count: end - (start + 1)) { recoveryFrameCount(seiRBSP: $0) } ?? nil
                if let count { picture.recoveryFrames = min(count, picture.recoveryFrames ?? count) }
            default: break
            }
            return true
        }
        picture.isIntra = sawSlice && allIntra
        return picture
    }

    static func recoveryFrameCount(seiRBSP rbsp: [UInt8]) -> Int? { rbsp.withUnsafeBufferPointer { recoveryFrameCount(seiRBSP: $0) } }

    private static func recoveryFrameCount(seiRBSP rbsp: UnsafeBufferPointer<UInt8>) -> Int? {
        guard let base = rbsp.baseAddress else { return nil }
        var result: Int?
        RBSP.forEachSEIMessage(rbsp) { type, _, range in
            guard type == 6 else { return true }
            var r = CoreBitReader(UnsafeBufferPointer(start: base + range.lowerBound, count: range.count))
            result = r.ue()
            return false
        }
        return result
    }

    static func annexBExtradata(sps: [UInt8], pps: [UInt8]) -> [UInt8] { [0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps }

    static func unescape(_ b: [UInt8]) -> [UInt8] {
        b.withUnsafeBufferPointer { guard let base = $0.baseAddress else { return [] }; return RBSP.unescape(base, count: $0.count) ?? [] }
    }

    private static func skipScalingList(_ r: inout CoreBitReader, size: Int) {
        var lastScale = 8, nextScale = 8
        for _ in 0..<size {
            if nextScale != 0 { guard let d = r.se() else { return }; nextScale = (lastScale + d + 256) % 256 }
            lastScale = nextScale == 0 ? lastScale : nextScale
        }
    }

    /// Owning compatibility shim over the shared `BitReader` for callers holding `[UInt8]`.
    struct BitReader {
        private let bytes: [UInt8]
        private(set) var position = 0
        init(_ b: [UInt8]) { bytes = b }
        private mutating func run<T>(_ body: (inout CoreBitReader) -> T) -> T {
            bytes.withUnsafeBufferPointer { var r = CoreBitReader($0, bitOffset: position); let v = body(&r); position = r.bitPosition; return v }
        }
        mutating func u(_ n: Int) -> Int? { run { $0.u(n) } }
        mutating func flag() -> Bool? { run { $0.flag() } }
        mutating func skip(_ n: Int) -> Bool { run { $0.skip(n) } }
        mutating func ue() -> Int? { run { $0.ue() } }
        mutating func se() -> Int? { run { $0.se() } }
        var lastSetBit: Int? { bytes.withUnsafeBufferPointer { CoreBitReader($0).lastSetBit } }
    }
}
