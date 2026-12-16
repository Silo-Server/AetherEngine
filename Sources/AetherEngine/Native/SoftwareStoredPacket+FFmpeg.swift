import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Holds one reference to an `AVBufferRef` so payload bytes are shared instead of copied.
final class PacketPayloadOwner: PacketPayloadBacking, @unchecked Sendable {
    let buffer: UnsafeMutablePointer<AVBufferRef>, isDecoderPadded: Bool
    init?(referencing source: UnsafeMutablePointer<AVBufferRef>, isDecoderPadded: Bool) {
        guard let buffer = av_buffer_ref(source) else { return nil }
        self.buffer = buffer; self.isDecoderPadded = isDecoderPadded
    }
    private init(adopting buffer: UnsafeMutablePointer<AVBufferRef>) { self.buffer = buffer; isDecoderPadded = true }
    static func decoderBuffer(count: Int) -> PacketPayloadOwner? {
        let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard count >= 0, count <= Int(Int32.max) - pad,
              let buf = av_buffer_alloc(count + pad), let data = buf.pointee.data else { return nil }
        memset(data + count, 0, pad); return PacketPayloadOwner(adopting: buf)
    }
    var data: UnsafeMutablePointer<UInt8>? { buffer.pointee.data }
    func view(_ start: UnsafeMutablePointer<UInt8>, count: Int) -> Data {
        Data(bytesNoCopy: UnsafeMutableRawPointer(start), count: count, deallocator: .custom { _, _ in withExtendedLifetime(self) {} })
    }
    deinit { var b: UnsafeMutablePointer<AVBufferRef>? = buffer; av_buffer_unref(&b) }
}

extension SoftwareStoredPacket {
    enum PacketError: Error { case invalidPacket, allocationFailed }

    init(copying packet: UnsafeMutablePointer<AVPacket>) throws {
        let p = packet.pointee
        guard p.size >= 0, p.side_data_elems >= 0, p.size == 0 || p.data != nil,
              p.side_data_elems == 0 || p.side_data != nil else { throw PacketError.invalidPacket }
        var sides: [SideData] = []; sides.reserveCapacity(Int(p.side_data_elems))
        for i in 0..<Int(p.side_data_elems) {
            let s = p.side_data[i]; guard s.size == 0 || s.data != nil else { throw PacketError.invalidPacket }
            sides.append(SideData(type: s.type.rawValue, bytes: s.size == 0 ? Data() : Data(bytes: s.data, count: s.size)))
        }
        var bytes = Data(), owner: PacketPayloadOwner?
        if p.size > 0, let data = p.data {
            if let buf = p.buf, let base = buf.pointee.data, data >= base, Int(p.size) <= buf.pointee.size - (data - base),
               let held = PacketPayloadOwner(referencing: buf, isDecoderPadded: false) {
                owner = held; bytes = held.view(data, count: Int(p.size))
            } else { bytes = Data(bytes: data, count: Int(p.size)) }
        }
        self.init(pts: p.pts, dts: p.dts, duration: p.duration, position: p.pos, streamIndex: p.stream_index,
                  flags: p.flags, timeBaseNumerator: p.time_base.num, timeBaseDenominator: p.time_base.den,
                  bytes: bytes, sideData: sides, payloadOwner: owner)
    }

    static func decodeForDecoder(_ record: UnsafeRawBufferPointer) throws -> Self {
        let l = try Layout(record), sides = l.copiedSideData(of: record), count = l.payload.count
        guard count > 0 else { return l.header.packet(payload: Data(), sideData: sides) }
        guard let owner = PacketPayloadOwner.decoderBuffer(count: count), let data = owner.data,
              let src = record.baseAddress else { throw PacketError.allocationFailed }
        UnsafeMutableRawPointer(data).copyMemory(from: src + l.payload.lowerBound, byteCount: count)
        return l.header.packet(payload: owner.view(data, count: count), sideData: sides, owner: owner)
    }

    /// Reads directly from a backing store (e.g. disk `pread`) into a padded `AVBufferRef` with zero payload copy.
    static func decodeForDecoder(recordLength: Int, readAt: (UnsafeMutableRawBufferPointer, Int) throws -> Void) throws -> Self {
        guard recordLength >= Self.headerBytes else { throw EnvelopeError.truncated }
        let header: Header = try withUnsafeTemporaryAllocation(byteCount: Self.headerBytes, alignment: 1) { buf in
            try readAt(buf, 0); var r = Reader(UnsafeRawBufferPointer(buf)); return try Header(&r)
        }
        guard header.payloadCount <= UInt64(recordLength - Self.headerBytes) else { throw EnvelopeError.truncated }
        let count = Int(header.payloadCount)
        var bytes = Data(), owner: PacketPayloadOwner?
        if count > 0 {
            guard let bufOwner = PacketPayloadOwner.decoderBuffer(count: count), let data = bufOwner.data else { throw PacketError.allocationFailed }
            try readAt(UnsafeMutableRawBufferPointer(start: data, count: count), Self.headerBytes)
            owner = bufOwner; bytes = bufOwner.view(data, count: count)
        }
        let tailOff = Self.headerBytes + count, tailLen = recordLength - tailOff
        let sides: [SideData]
        if header.sideDataCount == 0 {
            guard tailLen == 0 else { throw EnvelopeError.trailingBytes(tailLen) }
            sides = []
        } else {
            guard tailLen > 0 else { throw EnvelopeError.truncated }
            var tail = Data(count: tailLen)
            sides = try tail.withUnsafeMutableBytes { try readAt($0, tailOff); return try Self.decodeSideData(from: UnsafeRawBufferPointer($0), count: header.sideDataCount) }
        }
        return header.packet(payload: bytes, sideData: sides, owner: owner)
    }

    func makeAVPacket() throws -> UnsafeMutablePointer<AVPacket> {
        guard bytes.count <= Int(Int32.max), let packet = trackedPacketAlloc() else { throw PacketError.allocationFailed }
        do {
            if let owner = payloadOwner as? PacketPayloadOwner, owner.isDecoderPadded, let data = owner.data, !bytes.isEmpty,
               bytes.withUnsafeBytes({ $0.baseAddress == UnsafeRawPointer(data) }) {
                guard let ref = av_buffer_ref(owner.buffer) else { throw PacketError.allocationFailed }
                packet.pointee.buf = ref; packet.pointee.data = data; packet.pointee.size = Int32(bytes.count)
            } else {
                guard av_new_packet(packet, Int32(bytes.count)) >= 0 else { throw PacketError.allocationFailed }
                if !bytes.isEmpty { bytes.copyBytes(to: packet.pointee.data, count: bytes.count) }
            }
            packet.pointee.pts = pts; packet.pointee.dts = dts; packet.pointee.duration = duration; packet.pointee.pos = position
            packet.pointee.stream_index = streamIndex; packet.pointee.flags = flags
            packet.pointee.time_base = AVRational(num: timeBaseNumerator, den: timeBaseDenominator)
            for s in sideData {
                guard let target = av_packet_new_side_data(packet, AVPacketSideDataType(rawValue: s.type), s.bytes.count) else { throw PacketError.allocationFailed }
                s.bytes.copyBytes(to: target, count: s.bytes.count)
            }
            if let cacheTimingEpoch { SoftwarePacketCacheIdentity.attach(epoch: cacheTimingEpoch, position: position, to: packet) }
            return packet
        } catch { av_packet_unref(packet); av_packet_free_safe(packet); throw error }
    }
}

/// Ref-counted private (epoch, position) tag carried through the decoder for `SoftwarePacketCacheTiming`.
enum SoftwarePacketCacheIdentity {
    private static let magic: UInt64 = 0x434143484554494d
    static func attach(epoch: UInt64, position: Int64, to packet: UnsafeMutablePointer<AVPacket>) {
        guard packet.pointee.opaque_ref == nil, let buf = av_buffer_alloc(24), let data = buf.pointee.data else { return }
        var values = [magic, epoch, UInt64(bitPattern: position)]
        values.withUnsafeMutableBytes { data.update(from: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 24) }
        packet.pointee.opaque_ref = buf
    }
    static func identity(_ frame: UnsafeMutablePointer<AVFrame>) -> (UInt64, Int64)? {
        guard let buf = frame.pointee.opaque_ref, buf.pointee.size == 24, let data = buf.pointee.data else { return nil }
        let raw = UnsafeRawPointer(data)
        guard raw.loadUnaligned(as: UInt64.self) == magic else { return nil }
        return (raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self), Int64(bitPattern: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self)))
    }
}
