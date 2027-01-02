import Foundation
import Dovi

/// Check the CRC and known panic paths before calling libdovi, still built with `panic=abort`.
/// Zero heap allocations on `parse` / `parseAV1` / `crcIsValid`.
enum DoviRpuGuard {
    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i) << 24
        for _ in 0..<8 { c = c & 0x8000_0000 != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
        return c
    }

    private static let av1Header: [UInt8] = [0x00, 0x3B, 0x00, 0x00, 0x08, 0x00, 0x37, 0xCD, 0x08]

    /// Layout after unescaping: header(2) 0x19 payload... crc32(4) 0x80 [trailing 0x00...].
    private static func trimmedVerifiedCount(_ u: UnsafeBufferPointer<UInt8>) -> Int? {
        var n = u.count
        while n > 0, u[n - 1] == 0 { n -= 1 }
        guard n >= 8, u[2] == 0x19, u[n - 1] == 0x80 else { return nil }
        let tailAt = n - 5
        var crc: UInt32 = 0xFFFF_FFFF
        for i in 3..<tailAt { crc = (crc << 8) ^ crcTable[Int((crc >> 24) ^ UInt32(u[i]))] }
        let stored = (UInt32(u[tailAt]) << 24) | (UInt32(u[tailAt + 1]) << 16)
            | (UInt32(u[tailAt + 2]) << 8) | UInt32(u[tailAt + 3])
        return crc == stored ? n : nil
    }

    static func verifiedUnescaped(_ nal: UnsafePointer<UInt8>, _ len: Int) -> [UInt8]? {
        guard len >= 8 else { return nil }
        return RBSP.withUnescaped(nal, count: len) { u -> [UInt8]? in
            trimmedVerifiedCount(u).map { Array(u.prefix($0)) }
        } ?? nil
    }

    static func crcIsValid(_ nal: UnsafePointer<UInt8>, _ len: Int) -> Bool {
        guard len >= 8 else { return false }
        return RBSP.withUnescaped(nal, count: len) { trimmedVerifiedCount($0) != nil } ?? false
    }

    /// True when the unescaped trimmed RPU steers libdovi 3.4 into a panic (order-0 linear poly,
    /// mixed `mapping_idc` writer OOB, OOM pivot/block counts, undefined DM L8/9/10 lengths, or >=32-zero UE).
    static func reachesUnimplementedPath(_ u: [UInt8]) -> Bool {
        u.withUnsafeBufferPointer { reachesUnimplementedPath($0) }
    }

    private static func reachesUnimplementedPath(_ u: UnsafeBufferPointer<UInt8>) -> Bool {
        var r = BitReader(u, bitOffset: 3 * 8) // mirror libdovi bound through CRC + trailing 0x80
        return scan(&r) || r.hostile
    }

    @inline(__always)
    private static func skipUE(_ r: inout BitReader, _ n: Int = 1) -> Bool {
        for _ in 0..<n { guard r.ue64() != nil else { return false } }
        return true
    }

    private static func scan(_ r: inout BitReader) -> Bool {
        guard r.bits64(6) == 2, let format = r.bits64(11),
              r.skip(8), r.bits64(1) == 1, r.skip(1), let dataType = r.bits64(2) else { return false }
        var denom: UInt64 = 0
        if dataType == 0 { guard let d = r.ue64() else { return false }; denom = d }
        guard r.skip(3) else { return false }

        var blDepth: UInt64 = 0, elDepth: UInt64 = 0, reserved3: UInt64 = 0, disableResidual = false
        if format & 0x700 == 0 {
            guard let bl = r.ue64(), let el = r.ue64(), r.ue64() != nil,
                  r.skip(1), let res = r.bits64(3), r.skip(1), let dr = r.bits64(1) else { return false }
            blDepth = bl; elDepth = el & 0xFF; reserved3 = res; disableResidual = dr == 1
        }
        let coefLen: Int
        if dataType == 0 { guard denom <= 32 else { return false }; coefLen = Int(denom) }
        else if dataType == 1 { coefLen = 32 } else { return false }
        guard blDepth == 2, denom <= 23,
              let dmPresent = r.bits64(1), let usePrev = r.bits64(1) else { return false }
        if usePrev == 1 {
            guard r.ue64() != nil, dmPresent == 1 else { return false }
            return reachesInvalidDmBlock(&r, compressed: reserved3 == 1)
        }
        guard skipUE(&r, 3) else { return false }

        let depth = Int(blDepth) + 8
        var p0 = 0, p1 = 0, p2 = 0
        for c in 0..<3 {
            guard let n = r.ue64() else { return false }
            if n > UInt64(r.remainingBits) / UInt64(depth) { return true }
            let count = Int(n) + 1
            if c == 0 { p0 = count } else if c == 1 { p1 = count } else { p2 = count }
            guard r.skip((Int(n) + 2) * depth) else { return false }
        }
        if format & 0x700 == 0 && !disableResidual {
            guard r.bits64(3) == 0, r.skip(2 * depth) else { return false }
        }
        guard skipUE(&r, 2) else { return false }

        @inline(__always)
        func skipCoef(_ r: inout BitReader) -> Bool { (dataType != 0 || r.ue64() != nil) && r.skip(coefLen) }

        for c in 0..<3 {
            let pieceCount = c == 0 ? p0 : (c == 1 ? p1 : p2)
            var curveIdc: UInt64?
            for _ in 0..<pieceCount {
                guard let idc = r.ue64() else { return false }
                if let curveIdc, idc <= 1, idc != curveIdc { return true }
                curveIdc = idc
                if idc == 0 {
                    guard let order = r.ue64(), order <= 1 else { return false }
                    if order == 0 { guard let linear = r.bits64(1) else { return false }; if linear == 1 { return true } }
                    for _ in 0..<(Int(order) + 2) { guard skipCoef(&r) else { return false } }
                } else if idc == 1 {
                    guard let order = r.bits64(2), order <= 2, skipCoef(&r) else { return false }
                    for _ in 0..<((Int(order) + 1) * 7) { guard skipCoef(&r) else { return false } }
                } else { return false }
            }
        }
        if format & 0x700 == 0 && !disableResidual {
            guard elDepth == 2 else { return false }
            for _ in 0..<3 {
                guard r.skip(Int(elDepth) + 8) else { return false }
                for _ in 0..<3 { guard skipCoef(&r) else { return false } }
            }
        }
        return dmPresent == 1 && reachesInvalidDmBlock(&r, compressed: reserved3 == 1)
    }

    private static func reachesInvalidDmBlock(_ r: inout BitReader, compressed: Bool) -> Bool {
        guard skipUE(&r, 3), compressed || r.skip(509) else { return false }
        for section in 0..<2 {
            if section == 1 && r.remainingBits < 56 { return false }
            guard let count = r.ue64() else { return false }
            if count > UInt64(r.remainingBits) / 9 { return true }
            guard r.alignToByte() else { return false }
            for _ in 0..<count {
                guard let length = r.ue64(), let level = r.bits64(8) else { return false }
                if section == 1 {
                    switch level {
                    case 8: switch length { case 10, 12, 13, 19, 25: break; default: return true }
                    case 9: if length != 1 && length != 17 { return true }
                    case 10: if length != 5 && length != 21 { return true }
                    case 3, 11, 253, 254: break
                    default: return false
                    }
                } else {
                    switch level { case 1, 2, 4, 5, 6, 255: break; default: return false }
                }
                guard length < (1 << 20), r.skip(Int(length) * 8) else { return false }
            }
        }
        return false
    }

    static func parse(_ nal: UnsafePointer<UInt8>, _ len: Int) -> OpaquePointer? {
        guard len >= 8 else { return nil }
        let safe = RBSP.withUnescaped(nal, count: len) { u -> Bool in
            guard let n = trimmedVerifiedCount(u) else { return false }
            return !reachesUnimplementedPath(UnsafeBufferPointer(start: u.baseAddress, count: n))
        } ?? false
        return safe ? dovi_parse_unspec62_nalu(nal, len) : nil
    }

    static func parseAV1(_ t35: UnsafePointer<UInt8>, _ len: Int) -> OpaquePointer? {
        guard len >= 34 else { return nil }
        let safe = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: len + 3) { buf -> Bool in
            let dst = buf.baseAddress!
            dst[0] = 0x7C; dst[1] = 0x01
            guard let bodyLen = extractAV1RPU(t35, len, into: dst + 2, capacity: len + 1),
                  let n = trimmedVerifiedCount(UnsafeBufferPointer(start: dst, count: bodyLen + 2)) else { return false }
            return !reachesUnimplementedPath(UnsafeBufferPointer(start: dst, count: n))
        }
        return safe ? dovi_parse_itu_t35_dovi_metadata_obu(t35, len) : nil
    }

    static func av1RPU(_ t35: UnsafePointer<UInt8>, _ len: Int) -> [UInt8]? {
        guard len >= 34 else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: len + 1) { buf -> [UInt8]? in
            extractAV1RPU(t35, len, into: buf.baseAddress!, capacity: len + 1).map {
                Array(UnsafeBufferPointer(start: buf.baseAddress, count: $0))
            }
        }
    }

    private static func extractAV1RPU(
        _ t35: UnsafePointer<UInt8>, _ len: Int, into dst: UnsafeMutablePointer<UInt8>, capacity: Int
    ) -> Int? {
        let offset = t35[0] == 0xB5 ? 1 : 0
        let rem = len - offset
        let base = t35 + offset
        guard rem >= av1Header.count else { return nil }
        for i in 0..<av1Header.count where base[i] != av1Header[i] { return nil }
        var r = BitReader(UnsafeBufferPointer(start: base, count: rem), bitOffset: 48)
        guard r.bits64(2) == 0, r.bits64(3) == 6, r.bits64(5) == 31, variableBits(&r, 5) == 225,
              r.bits64(4) == 0, r.bits64(1) == 1,
              let size = variableBits(&r, 8), Int(size) * 8 <= r.remainingBits else { return nil }
        let n = Int(size)
        guard n + 1 <= capacity else { return nil }
        dst[0] = 0x19
        for i in 0..<n { dst[i + 1] = UInt8(r.bits64(8)!) }
        return n + 1
    }

    private static func variableBits(_ r: inout BitReader, _ n: Int) -> UInt64? {
        var value: UInt64 = 0
        for _ in 0..<4 {
            guard let group = r.bits64(n), let more = r.bits64(1) else { return nil }
            value += group
            if more == 0 { return value }
            value = (value << UInt64(n)) + (1 << UInt64(n))
        }
        return nil
    }
}
