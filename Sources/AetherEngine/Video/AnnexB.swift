import Foundation

/// Single Annex-B NAL scanner (BIT-R201): 3/4-byte start codes, leading bytes skipped, trailing zeros trimmed, empty NALs dropped.
/// Compiled standalone by `Scripts/test-h264-partial-composition-runtime.sh` (Foundation-only).
enum AnnexB {
    /// Streams `(unit, payload)` ranges for each non-empty Annex-B NAL with zero allocations.
    @discardableResult
    static func forEachNALUnit(
        _ base: UnsafePointer<UInt8>, count n: Int,
        _ body: (_ unit: Range<Int>, _ payload: Range<Int>) -> Bool
    ) -> Bool {
        guard n >= 4 else { return true }
        var scanStart = -1, prevCodeStart = -1
        var prevPayload: Range<Int>?

        func finishScan(upTo next: Int) -> Bool {
            guard scanStart >= 0 else { return true }
            var end = next
            while end > scanStart, base[end - 1] == 0 { end -= 1 }
            guard end > scanStart else { return true }
            let codeStart = (scanStart > 3 && base[scanStart - 4] == 0) ? scanStart - 4 : scanStart - 3
            if let prev = prevPayload, !body(prevCodeStart..<max(codeStart, prev.upperBound), prev) { return false }
            prevCodeStart = codeStart
            prevPayload = scanStart..<end
            return true
        }

        var i = 0
        while i + 2 < n {
            if base[i + 2] > 1 { i += 3; continue }
            if base[i] == 0, base[i + 1] == 0, base[i + 2] == 1 {
                if !finishScan(upTo: i) { return false }
                scanStart = i + 3
                i += 3
            } else { i += 1 }
        }
        guard finishScan(upTo: n) else { return false }
        if let prev = prevPayload { return body(prevCodeStart..<max(n, prev.upperBound), prev) }
        return true
    }

    static func forEachNALRange(_ base: UnsafePointer<UInt8>, count n: Int, _ body: (Range<Int>) -> Void) {
        forEachNALUnit(base, count: n) { _, payload in body(payload); return true }
    }

    static func nalRanges(_ bytes: UnsafeRawBufferPointer) -> [Range<Int>] {
        guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return [] }
        var ranges: [Range<Int>] = []
        forEachNALRange(base, count: bytes.count) { ranges.append($0) }
        return ranges
    }

    static func nalRanges(_ bytes: [UInt8]) -> [Range<Int>] { bytes.withUnsafeBytes { nalRanges($0) } }
}

/// Shared H.264 / HEVC RBSP emulation-prevention unescaper and escaper.
enum RBSP {
    /// Strips `00 00 03` into `dst` (capacity >= `count`). Strict mode rejects invalid escapes and unescaped `00 00 00/01/02`.
    static func unescape(
        _ src: UnsafePointer<UInt8>, count: Int, into dst: UnsafeMutablePointer<UInt8>, strict: Bool = false
    ) -> Int? {
        var out = 0, zeros = 0
        for i in 0..<max(0, count) {
            let b = src[i]
            if zeros >= 2 {
                if b == 3 {
                    if strict { guard i + 1 < count, src[i + 1] <= 3 else { return nil } }
                    zeros = 0; continue
                }
                if strict, b < 3 { return nil }
            }
            dst[out] = b; out += 1
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// Runs `body` over the unescaped RBSP in temporary stack storage (zero heap alloc for typical NALs/RPUs).
    static func withUnescaped<R>(
        _ src: UnsafePointer<UInt8>, count: Int, strict: Bool = false, _ body: (UnsafeBufferPointer<UInt8>) -> R
    ) -> R? {
        guard count >= 0 else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(count, 1)) { buf -> R? in
            guard let n = unescape(src, count: count, into: buf.baseAddress!, strict: strict) else { return nil }
            return body(UnsafeBufferPointer(start: buf.baseAddress, count: n))
        }
    }

    static func unescape(_ src: UnsafePointer<UInt8>, count: Int, strict: Bool = false) -> [UInt8]? {
        withUnescaped(src, count: count, strict: strict) { Array($0) }
    }

    static func escape(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + bytes.count / 64 + 4)
        var zeros = 0
        for b in bytes {
            if zeros >= 2, b <= 3 { out.append(3); zeros = 0 }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    enum SEIWalkResult { case complete, completeWithoutStopBit, malformed }

    /// Walks SEI messages in an unescaped RBSP (`count` defaults to `rbsp.count`), stopping early if `visit` returns `false`.
    @discardableResult
    static func forEachSEIMessage(
        _ rbsp: UnsafeBufferPointer<UInt8>, count: Int? = nil,
        _ visit: (_ type: Int, _ message: Range<Int>, _ payload: Range<Int>) -> Bool
    ) -> SEIWalkResult {
        let n = count ?? rbsp.count
        var offset = 0
        func readExt() -> Int? {
            var v = 0
            while offset < n {
                let b = rbsp[offset]; offset += 1
                let (sum, ovf) = v.addingReportingOverflow(Int(b))
                guard !ovf else { return nil }
                v = sum
                if b != 0xFF { return v }
            }
            return nil
        }
        while offset < n {
            if offset == n - 1, rbsp[offset] == 0x80 { return .complete }
            let start = offset
            guard let type = readExt(), let size = readExt(), size <= n - offset else { return .malformed }
            let end = offset + size
            if !visit(type, start..<end, offset..<end) { return .complete }
            offset = end
        }
        return .completeWithoutStopBit
    }
}

/// Word-buffered 64-bit MSB-first bitstream reader over raw memory (zero heap allocation).
struct BitReader {
    private let base: UnsafePointer<UInt8>?
    private let count: Int
    private var byteIndex = 0
    private var cache: UInt64 = 0
    private var cacheBits = 0
    /// Set by `ue64(maxLeadingZeros:)` when an Exp-Golomb prefix reaches `maxLeadingZeros`.
    var hostile = false

    init(_ bytes: UnsafeBufferPointer<UInt8>, bitOffset: Int = 0) {
        self.base = bytes.baseAddress
        self.count = bytes.count
        _ = skip(max(0, min(bitOffset, bytes.count * 8)))
    }

    static func withBytes<R>(_ bytes: [UInt8], bitOffset: Int = 0, _ body: (inout BitReader) -> R) -> R {
        bytes.withUnsafeBufferPointer { var r = BitReader($0, bitOffset: bitOffset); return body(&r) }
    }

    var bitCount: Int { count * 8 }
    var bitPosition: Int { byteIndex * 8 - cacheBits }
    var remainingBits: Int { bitCount - bitPosition }

    @inline(__always)
    private mutating func refill() {
        guard let base, byteIndex < count, cacheBits <= 56 else { return }
        if count - byteIndex >= 8 && cacheBits == 0 {
            cache = UInt64(bigEndian: UnsafeRawPointer(base + byteIndex).loadUnaligned(as: UInt64.self))
            byteIndex += 8; cacheBits = 64
            return
        }
        while cacheBits <= 56 && byteIndex < count {
            cache |= UInt64(base[byteIndex]) << (56 - cacheBits)
            byteIndex += 1; cacheBits += 8
        }
    }

    mutating func bits64(_ n: Int) -> UInt64? {
        guard n >= 0, n <= 64 else { return nil }
        if n == 0 { return 0 }
        if n > cacheBits {
            guard n <= remainingBits else { return nil }
            if n > 56 {
                guard let hi = bits64(32), let lo = bits64(n - 32) else { return nil }
                return (hi << (n - 32)) | lo
            }
            refill()
        }
        let v = cache >> (64 - n)
        cache = n == 64 ? 0 : (cache << n)
        cacheBits -= n
        return v
    }

    mutating func u(_ n: Int) -> Int? { n < Int.bitWidth ? bits64(n).map { Int($0) } : nil }
    mutating func flag() -> Bool? { bits64(1).map { $0 == 1 } }

    mutating func skip(_ n: Int) -> Bool {
        guard n >= 0, n <= remainingBits else { return false }
        if n <= cacheBits {
            if n > 0 { cache = n == 64 ? 0 : (cache << n); cacheBits -= n }
            return true
        }
        let target = bitPosition + n
        byteIndex = target >> 3; cache = 0; cacheBits = 0
        let sub = target & 7
        if sub != 0 { refill(); cache <<= sub; cacheBits -= sub }
        return true
    }

    mutating func alignToByte() -> Bool {
        let rem = bitPosition & 7
        return rem == 0 ? true : skip(8 - rem)
    }

    mutating func ue64(maxLeadingZeros: Int = 32) -> UInt64? {
        var zeros = 0
        while true {
            if cacheBits == 0 { refill(); if cacheBits == 0 { return nil } }
            let lz = min(cache.leadingZeroBitCount, cacheBits)
            if zeros + lz >= maxLeadingZeros { hostile = true; return nil }
            if lz < cacheBits {
                zeros += lz
                let consume = lz + 1
                cache = consume == 64 ? 0 : (cache << consume)
                cacheBits -= consume
                break
            }
            zeros += cacheBits; cache = 0; cacheBits = 0
        }
        guard let rest = bits64(zeros) else { return nil }
        return ((UInt64(1) << UInt64(zeros)) - 1) + rest
    }

    mutating func ue() -> Int? { ue64(maxLeadingZeros: 31).map { Int($0) } }
    mutating func se() -> Int? {
        guard let code = ue64(maxLeadingZeros: 32) else { return nil }
        let magnitude = Int((code + 1) >> 1)
        return code & 1 == 1 ? magnitude : -magnitude
    }

    var lastSetBit: Int? {
        guard let base else { return nil }
        for i in stride(from: count - 1, through: 0, by: -1) where base[i] != 0 {
            return i * 8 + (7 - base[i].trailingZeroBitCount)
        }
        return nil
    }

    var remainderIsZero: Bool {
        if cache != 0 { return false }
        guard let base else { return true }
        for i in byteIndex..<count where base[i] != 0 { return false }
        return true
    }
}
