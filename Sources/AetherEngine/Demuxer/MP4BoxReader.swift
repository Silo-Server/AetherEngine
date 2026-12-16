import Foundation

/// Shared ISO-BMFF (MP4 / QuickTime) box reader, builder, and binary encoder used by
/// `FragmentedMP4RandomAccess`, `SourcePrewarmPlan`, `DASHVirtualMP4`, and Wave 3a muxer helpers.
/// All offsets and ranges are 0-based relative to the collection's `startIndex`.
enum MP4BoxReader {
    struct Header: Equatable, Sendable { let type: String; let size: Int64; let headerSize: Int }

    struct Box: Equatable, Sendable {
        let type: String; let start: Int; let headerSize: Int; let end: Int
        var bodyStart: Int { start + headerSize }
        var payload: Range<Int> { bodyStart..<end }
    }

    enum ParseError: Error, Equatable, Sendable {
        case truncatedHeader, boxTooLarge, outOfBounds(Int)
        var summary: String {
            switch self {
            case .truncatedHeader: "truncated box header"
            case .boxTooLarge: "box too large"
            case .outOfBounds(let offset): "box at \(offset) runs past its parent"
            }
        }
    }

    enum StreamingHeader: Equatable, Sendable {
        case needMore, needLargeSize(type: String), box(type: String, headerSize: Int, bodySize: Int)
    }

    static func u16<C: RandomAccessCollection>(_ b: C, at offset: Int) -> UInt16 where C.Element == UInt8, C.Index == Int {
        let i = b.startIndex + offset; return (UInt16(b[i]) << 8) | UInt16(b[i + 1])
    }

    static func u32<C: RandomAccessCollection>(_ b: C, at offset: Int) -> UInt32 where C.Element == UInt8, C.Index == Int {
        let i = b.startIndex + offset
        return (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
    }

    static func u64<C: RandomAccessCollection>(_ b: C, at offset: Int) -> UInt64 where C.Element == UInt8, C.Index == Int {
        (UInt64(u32(b, at: offset)) << 32) | UInt64(u32(b, at: offset + 4))
    }

    static func uInt<C: RandomAccessCollection>(_ b: C, at offset: Int, count: Int) -> UInt64 where C.Element == UInt8, C.Index == Int {
        let base = b.startIndex + offset
        var value: UInt64 = 0
        for i in 0..<count { value = (value << 8) | UInt64(b[base + i]) }
        return value
    }

    static func checkedU32<C: RandomAccessCollection>(_ b: C, at offset: Int) -> UInt32? where C.Element == UInt8, C.Index == Int {
        (offset >= 0 && offset + 4 <= b.count) ? u32(b, at: offset) : nil
    }

    static func fourCC<C: RandomAccessCollection>(_ b: C, at offset: Int, printableOnly: Bool = false) -> String?
    where C.Element == UInt8, C.Index == Int {
        guard offset >= 0, offset + 4 <= b.count else { return nil }
        let base = b.startIndex + offset, slice = b[base..<(base + 4)]
        if printableOnly && !slice.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) { return nil }
        return String(decoding: slice, as: UTF8.self)
    }

    static func header<C: RandomAccessCollection>(in b: C, at offset: Int, printableOnly: Bool = false) -> Header?
    where C.Element == UInt8, C.Index == Int {
        guard offset >= 0, offset + 8 <= b.count, let type = fourCC(b, at: offset + 4, printableOnly: printableOnly) else { return nil }
        let size32 = u32(b, at: offset)
        if size32 == 1 {
            guard offset + 16 <= b.count else { return nil }
            let large = u64(b, at: offset + 8)
            return (large >= 16 && large <= UInt64(Int64.max)) ? Header(type: type, size: Int64(large), headerSize: 16) : nil
        }
        return size32 == 0 ? Header(type: type, size: 0, headerSize: 8)
            : (size32 >= 8 ? Header(type: type, size: Int64(size32), headerSize: 8) : nil)
    }

    static func children<C: RandomAccessCollection>(in b: C, range: Range<Int>? = nil, maxCount: Int = 4096, allowLargeSize: Bool = true) -> [Box]
    where C.Element == UInt8, C.Index == Int {
        let span = range ?? 0..<b.count
        guard span.lowerBound >= 0, span.upperBound <= b.count else { return [] }
        var out: [Box] = [], p = span.lowerBound
        while p + 8 <= span.upperBound, out.count < maxCount {
            guard let hdr = header(in: b, at: p), allowLargeSize || hdr.headerSize == 8 else { break }
            let size = hdr.size == 0 ? Int64(span.upperBound - p) : hdr.size
            guard size >= Int64(hdr.headerSize), size <= Int64(span.upperBound - p) else { break }
            out.append(Box(type: hdr.type, start: p, headerSize: hdr.headerSize, end: p + Int(size)))
            p += Int(size)
        }
        return out
    }

    static func strictChildren<C: RandomAccessCollection>(in b: C, range: Range<Int>? = nil) throws -> [Box]
    where C.Element == UInt8, C.Index == Int {
        let span = range ?? 0..<b.count
        guard span.lowerBound >= 0, span.upperBound <= b.count else { throw ParseError.outOfBounds(span.lowerBound) }
        var out: [Box] = [], p = span.lowerBound
        while p + 8 <= span.upperBound {
            let size32 = u32(b, at: p)
            var size = Int(size32), headerSize = 8
            if size32 == 1 {
                guard p + 16 <= span.upperBound else { throw ParseError.truncatedHeader }
                let large = u64(b, at: p + 8)
                guard large <= UInt64(Int.max) else { throw ParseError.boxTooLarge }
                size = Int(large); headerSize = 16
            } else if size32 == 0 { size = span.upperBound - p }
            guard size >= headerSize, size <= span.upperBound - p else { throw ParseError.outOfBounds(p) }
            out.append(Box(type: fourCC(b, at: p + 4) ?? "", start: p, headerSize: headerSize, end: p + size))
            p += size
        }
        return out
    }

    static func firstChild<C: RandomAccessCollection>(_ type: String, in b: C, range: Range<Int>? = nil, allowLargeSize: Bool = true) -> Box?
    where C.Element == UInt8, C.Index == Int { children(in: b, range: range, allowLargeSize: allowLargeSize).first { $0.type == type } }

    static func strictFirstChild<C: RandomAccessCollection>(_ type: String, in b: C, range: Range<Int>? = nil) throws -> Box?
    where C.Element == UInt8, C.Index == Int { try strictChildren(in: b, range: range).first { $0.type == type } }

    static func parseStreamingHeader<C: RandomAccessCollection>(_ b: C) -> StreamingHeader where C.Element == UInt8, C.Index == Int {
        guard b.count >= 8 else { return .needMore }
        let size32 = u32(b, at: 0), base = b.startIndex + 4
        let type = String(bytes: b[base..<(base + 4)], encoding: .ascii) ?? "????"
        if size32 == 1 {
            guard b.count >= 16 else { return .needLargeSize(type: type) }
            return .box(type: type, headerSize: 16, bodySize: max(0, Int(clamping: u64(b, at: 8)) - 16))
        }
        return .box(type: type, headerSize: 8, bodySize: size32 == 0 ? Int.max : max(0, Int(size32) - 8))
    }

    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    static func be64(_ v: UInt64) -> [UInt8] {
        [UInt8((v >> 56) & 0xFF), UInt8((v >> 48) & 0xFF), UInt8((v >> 40) & 0xFF), UInt8((v >> 32) & 0xFF),
         UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { be32(UInt32(8 + payload.count)) + Array(type.utf8) + payload }
    static func fullBox(_ type: String, version: UInt8, flags: UInt32, payload: [UInt8]) -> [UInt8] {
        box(type, [version] + Array(be32(flags).dropFirst()) + payload)
    }
    static func rewritingUInt32(_ bytes: [UInt8], at offset: Int, to value: UInt32) -> [UInt8] {
        var copy = bytes; copy.replaceSubrange(offset..<(offset + 4), with: be32(value)); return copy
    }

    static func splice<C: RandomAccessCollection>(_ b: C, replacing range: Range<Int>, with replacement: [UInt8], ancestorStarts: [Int]) -> Data
    where C.Element == UInt8, C.Index == Int {
        let base = b.startIndex
        var out: [UInt8] = []; out.reserveCapacity(b.count - range.count + replacement.count)
        out.append(contentsOf: b[base..<(base + range.lowerBound)])
        out.append(contentsOf: replacement)
        out.append(contentsOf: b[(base + range.upperBound)..<(base + b.count)])
        let delta = replacement.count - range.count
        for start in ancestorStarts {
            guard start >= 0, start + 4 <= out.count, let old = checkedU32(b, at: start), old != 0, old != 1,
                  let updated = UInt32(exactly: Int(old) + delta), updated >= 8 else { continue }
            out.replaceSubrange(start..<(start + 4), with: be32(updated))
        }
        return Data(out)
    }
}
