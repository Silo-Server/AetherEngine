import Foundation

/// Foundation-only seam for an FFmpeg-owned payload buffer, keeping standalone cache tests free of FFmpeg.
protocol PacketPayloadBacking: AnyObject, Sendable {}

/// Lossless packet envelope for the software VOD read-ahead store (AE#592).
struct SoftwareStoredPacket: Sendable, Equatable {
    struct SideData: Sendable, Equatable { let type: UInt32; let bytes: Data }
    enum EnvelopeError: Error { case unknownVersion(UInt8), truncated, trailingBytes(Int) }

    var cacheTimingEpoch: UInt64? = nil
    let pts: Int64, dts: Int64, duration: Int64, position: Int64
    let streamIndex: Int32, flags: Int32, timeBaseNumerator: Int32, timeBaseDenominator: Int32
    let bytes: Data
    let sideData: [SideData]
    var payloadOwner: (any PacketPayloadBacking)? = nil
    static let version: UInt8 = 1, headerBytes = 1 + 4 * 8 + 4 * 4 + 4 + 8, sideDataHeaderBytes = 4 + 8

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.cacheTimingEpoch == rhs.cacheTimingEpoch && lhs.pts == rhs.pts && lhs.dts == rhs.dts
            && lhs.duration == rhs.duration && lhs.position == rhs.position
            && lhs.streamIndex == rhs.streamIndex && lhs.flags == rhs.flags
            && lhs.timeBaseNumerator == rhs.timeBaseNumerator && lhs.timeBaseDenominator == rhs.timeBaseDenominator
            && lhs.bytes == rhs.bytes && lhs.sideData == rhs.sideData
    }
    var encodedByteCount: Int { sideData.reduce(Self.headerBytes + bytes.count) { $0 + Self.sideDataHeaderBytes + $1.bytes.count } }
    func encoded() throws -> Data { var out = Data(count: encodedByteCount); out.withUnsafeMutableBytes { encode(into: $0.baseAddress!) }; return out }
    func encode(into dst: UnsafeMutableRawPointer) {
        var off = writeHeader(into: dst); Self.copy(bytes, into: dst, offset: &off)
        for s in sideData { Self.putSide(s, into: dst, offset: &off) }
    }

    /// Presents the record as up to 4 contiguous segments for zero-copy vectored disk writes.
    func writeEncoded<T>(_ body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer, UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> T) throws -> T {
        let empty = UnsafeRawBufferPointer(start: nil, count: 0)
        return try withUnsafeTemporaryAllocation(byteCount: Self.headerBytes, alignment: 1) { hdrBuf in
            _ = writeHeader(into: hdrBuf.baseAddress!); let hdr = UnsafeRawBufferPointer(hdrBuf)
            return try bytes.withUnsafeBytes { payload in
                if sideData.isEmpty { return try body(hdr, payload, empty, empty) }
                if sideData.count == 1 {
                    let s = sideData[0]
                    return try withUnsafeTemporaryAllocation(byteCount: Self.sideDataHeaderBytes, alignment: 1) { sHdr in
                        var off = 0; Self.put(s.type, into: sHdr.baseAddress!, offset: &off); Self.put(UInt64(s.bytes.count), into: sHdr.baseAddress!, offset: &off)
                        return try s.bytes.withUnsafeBytes { try body(hdr, payload, UnsafeRawBufferPointer(sHdr), $0) }
                    }
                }
                var tail = Data(count: sideData.reduce(0) { $0 + Self.sideDataHeaderBytes + $1.bytes.count })
                tail.withUnsafeMutableBytes { raw in var off = 0; for s in sideData { Self.putSide(s, into: raw.baseAddress!, offset: &off) } }
                return try tail.withUnsafeBytes { try body(hdr, payload, empty, $0) }
            }
        }
    }

    private func writeHeader(into dst: UnsafeMutableRawPointer) -> Int {
        var off = 0; Self.put(Self.version, into: dst, offset: &off)
        Self.put(pts, into: dst, offset: &off); Self.put(dts, into: dst, offset: &off)
        Self.put(duration, into: dst, offset: &off); Self.put(position, into: dst, offset: &off)
        Self.put(streamIndex, into: dst, offset: &off); Self.put(flags, into: dst, offset: &off)
        Self.put(timeBaseNumerator, into: dst, offset: &off); Self.put(timeBaseDenominator, into: dst, offset: &off)
        Self.put(UInt32(sideData.count), into: dst, offset: &off); Self.put(UInt64(bytes.count), into: dst, offset: &off)
        return off
    }
    private static func putSide(_ s: SideData, into dst: UnsafeMutableRawPointer, offset: inout Int) {
        put(s.type, into: dst, offset: &offset); put(UInt64(s.bytes.count), into: dst, offset: &offset); copy(s.bytes, into: dst, offset: &offset)
    }
    private static func put<T: FixedWidthInteger>(_ v: T, into dst: UnsafeMutableRawPointer, offset: inout Int) {
        var le = v.littleEndian; withUnsafeBytes(of: &le) { dst.advanced(by: offset).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }; offset += MemoryLayout<T>.size
    }
    private static func copy(_ data: Data, into dst: UnsafeMutableRawPointer, offset: inout Int) {
        data.withUnsafeBytes { if let src = $0.baseAddress { dst.advanced(by: offset).copyMemory(from: src, byteCount: $0.count) } }; offset += data.count
    }

    struct Header {
        let pts: Int64, dts: Int64, duration: Int64, position: Int64
        let streamIndex: Int32, flags: Int32, timeBaseNumerator: Int32, timeBaseDenominator: Int32
        let sideDataCount: UInt32, payloadCount: UInt64
        init(_ r: inout Reader) throws {
            let v: UInt8 = try r.read(); guard v == SoftwareStoredPacket.version else { throw EnvelopeError.unknownVersion(v) }
            pts = try r.read(); dts = try r.read(); duration = try r.read(); position = try r.read()
            streamIndex = try r.read(); flags = try r.read(); timeBaseNumerator = try r.read(); timeBaseDenominator = try r.read()
            sideDataCount = try r.read(); payloadCount = try r.read()
        }
        func packet(payload: Data, sideData: [SideData], owner: (any PacketPayloadBacking)? = nil) -> SoftwareStoredPacket {
            .init(pts: pts, dts: dts, duration: duration, position: position, streamIndex: streamIndex, flags: flags,
                  timeBaseNumerator: timeBaseNumerator, timeBaseDenominator: timeBaseDenominator, bytes: payload, sideData: sideData, payloadOwner: owner)
        }
    }

    struct Layout {
        let header: Header, payload: Range<Int>, sideData: [(type: UInt32, range: Range<Int>)]
        init(_ record: UnsafeRawBufferPointer) throws {
            var r = Reader(record); header = try Header(&r); payload = try r.range(count: header.payloadCount)
            sideData = try Self.readSideRanges(&r, count: header.sideDataCount)
        }
        static func readSideRanges(_ r: inout Reader, count: UInt32) throws -> [(type: UInt32, range: Range<Int>)] {
            var sides: [(UInt32, Range<Int>)] = []; sides.reserveCapacity(Int(min(count, 64)))
            for _ in 0..<count { sides.append((try r.read(), try r.range(count: try r.read() as UInt64))) }
            guard r.remaining == 0 else { throw EnvelopeError.trailingBytes(r.remaining) }; return sides
        }
        func copiedSideData(of record: UnsafeRawBufferPointer) -> [SideData] {
            sideData.map { SideData(type: $0.type, bytes: $0.range.isEmpty ? Data() : Data(UnsafeRawBufferPointer(rebasing: record[$0.range]))) }
        }
    }

    static func decodeSideData(from raw: UnsafeRawBufferPointer, count: UInt32) throws -> [SideData] {
        var r = Reader(raw)
        return try Layout.readSideRanges(&r, count: count).map {
            SideData(type: $0.type, bytes: $0.range.isEmpty ? Data() : Data(UnsafeRawBufferPointer(rebasing: raw[$0.range])))
        }
    }
    static func decode(_ record: UnsafeRawBufferPointer) throws -> Self {
        let l = try Layout(record)
        return l.header.packet(payload: l.payload.isEmpty ? Data() : Data(UnsafeRawBufferPointer(rebasing: record[l.payload])),
                               sideData: l.copiedSideData(of: record))
    }
    static func decode(_ data: Data) throws -> Self {
        let l = try data.withUnsafeBytes { try Layout($0) }
        func slice(_ r: Range<Int>) -> Data { data[(data.startIndex + r.lowerBound)..<(data.startIndex + r.upperBound)] }
        return l.header.packet(payload: slice(l.payload), sideData: l.sideData.map { SideData(type: $0.type, bytes: slice($0.range)) })
    }

    struct Reader {
        let record: UnsafeRawBufferPointer; var offset = 0
        init(_ record: UnsafeRawBufferPointer) { self.record = record }
        var remaining: Int { record.count - offset }
        mutating func read<T: FixedWidthInteger>() throws -> T {
            let size = MemoryLayout<T>.size; guard remaining >= size else { throw EnvelopeError.truncated }
            defer { offset += size }; return T(littleEndian: record.loadUnaligned(fromByteOffset: offset, as: T.self))
        }
        mutating func range(count: UInt64) throws -> Range<Int> {
            guard count <= UInt64(remaining) else { throw EnvelopeError.truncated }
            let r = offset..<(offset + Int(count)); offset = r.upperBound; return r
        }
    }
}
