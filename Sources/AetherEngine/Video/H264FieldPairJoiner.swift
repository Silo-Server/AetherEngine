import AetherLibavcodec
import Foundation

/// Joins the two fields of a PAFF field-coded H.264 frame into one sample packet (AE#1070).
final class H264FieldPairJoiner {
    struct Field: Equatable, Sendable { let frameNum: Int; let bottom: Bool }
    static let maxHeldPackets = 64

    private var videoStreamIndex: Int32, context: H264SPS.SliceContext
    private let framing: VideoNALFraming
    private var pending: [UnsafeMutablePointer<AVPacket>] = [], disarmed = false
    private(set) var pairsJoined = 0, unpairedFields = 0

    init(videoStreamIndex: Int32, context: H264SPS.SliceContext, framing: VideoNALFraming) {
        self.videoStreamIndex = videoStreamIndex; self.context = context; self.framing = framing
    }
    deinit { reset() }

    static func make(videoStreamIndex: Int32, codecpar: UnsafePointer<AVCodecParameters>, framing: VideoNALFraming) -> H264FieldPairJoiner? {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_H264,
              let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 else { return nil }
        let bytes = Array(UnsafeBufferPointer(start: extradata, count: Int(codecpar.pointee.extradata_size)))
        guard let sps = H264SPS.spsNAL(fromExtradata: bytes),
              let ctx = H264SPS.sliceContext(fromNAL: sps), !ctx.frameMbsOnly else { return nil }
        return H264FieldPairJoiner(videoStreamIndex: videoStreamIndex, context: ctx, framing: framing)
    }

    func reset() {
        for packet in pending { var p: UnsafeMutablePointer<AVPacket>? = packet; trackedPacketFree(&p) }
        pending.removeAll()
    }
    func disarm() { disarmed = true }
    func rearm(videoStreamIndex newIndex: Int32, extradata: [UInt8]) {
        if let sps = H264SPS.spsNAL(fromExtradata: extradata),
           let ctx = H264SPS.sliceContext(fromNAL: sps), !ctx.frameMbsOnly {
            videoStreamIndex = newIndex; context = ctx; disarmed = false
        } else { disarmed = true }
    }
    func next(read: () throws -> UnsafeMutablePointer<AVPacket>?) throws -> UnsafeMutablePointer<AVPacket>? {
        let first: UnsafeMutablePointer<AVPacket>
        if !pending.isEmpty { first = pending.removeFirst() }
        else { guard let packet = try read() else { return nil }; first = packet }
        guard !disarmed, first.pointee.stream_index == videoStreamIndex, let firstField = field(of: first) else { return first }
        var index = 0
        while true {
            let candidate: UnsafeMutablePointer<AVPacket>
            if index < pending.count { candidate = pending[index] }
            else {
                guard pending.count < Self.maxHeldPackets, let packet = try read() else { unpairedFields += 1; return first }
                pending.append(packet); candidate = packet
            }
            guard candidate.pointee.stream_index == videoStreamIndex else { index += 1; continue }
            guard let second = field(of: candidate), Self.completesPair(firstField, second), Self.append(candidate, to: first) else {
                unpairedFields += 1; return first
            }
            pending.remove(at: index)
            var consumed: UnsafeMutablePointer<AVPacket>? = candidate; trackedPacketFree(&consumed)
            pairsJoined += 1; return first
        }
    }

    static func completesPair(_ first: Field, _ second: Field) -> Bool { first.frameNum == second.frameNum && first.bottom != second.bottom }
    private func field(of packet: UnsafeMutablePointer<AVPacket>) -> Field? {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        return Self.field(in: UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)), framing: framing, context: context)
    }
    static func field(in data: UnsafeBufferPointer<UInt8>, framing: VideoNALFraming, context: H264SPS.SliceContext) -> Field? {
        guard !context.frameMbsOnly, let base = data.baseAddress,
              let range = firstSliceRange(in: data, framing: framing), range.count > 1 else { return nil }
        return RBSP.withUnescaped(base + range.lowerBound + 1, count: min(range.count - 1, 40)) { rbsp -> Field? in
            var r = BitReader(rbsp)
            guard r.ue() != nil, r.ue() != nil, r.ue() != nil else { return nil }
            if context.separateColourPlane { guard r.skip(2) else { return nil } }
            guard let frameNum = r.u(context.log2MaxFrameNum), let fieldPic = r.flag(), fieldPic, let bottom = r.flag() else { return nil }
            return Field(frameNum: frameNum, bottom: bottom)
        } ?? nil
    }
    static func firstSliceNAL(in bytes: UnsafeBufferPointer<UInt8>, framing: VideoNALFraming) -> ArraySlice<UInt8>? {
        firstSliceRange(in: bytes, framing: framing).map { ArraySlice(bytes[$0]) }
    }
    private static func firstSliceRange(in bytes: UnsafeBufferPointer<UInt8>, framing: VideoNALFraming) -> Range<Int>? {
        switch framing {
        case .lengthPrefixed(let size):
            guard size > 0, size <= 4 else { return nil }
            var p = 0
            while p + size <= bytes.count {
                var length = 0; for i in 0..<size { length = (length << 8) | Int(bytes[p + i]) }
                let start = p + size
                guard length > 0, start + length <= bytes.count else { return nil }
                let type = bytes[start] & 0x1F
                if type == 1 || type == 5 { return start..<min(start + length, start + 48) }
                p = start + length
            }
            return nil
        case .annexB:
            guard let base = bytes.baseAddress else { return nil }
            var found: Range<Int>? = nil
            AnnexB.forEachNALUnit(base, count: bytes.count) { _, range -> Bool in
                let type = bytes[range.lowerBound] & 0x1F
                if type == 1 || type == 5 { found = range.lowerBound..<min(range.upperBound, range.lowerBound + 48); return false }
                return true
            }
            return found
        }
    }

    private static func append(_ second: UnsafeMutablePointer<AVPacket>, to first: UnsafeMutablePointer<AVPacket>) -> Bool {
        let oldSize = Int(first.pointee.size), extra = Int(second.pointee.size)
        guard let source = second.pointee.data, extra > 0,
              av_grow_packet(first, Int32(extra)) == 0, let target = first.pointee.data else { return false }
        memcpy(target + oldSize, source, extra)
        if second.pointee.pts != Int64.min, first.pointee.pts == Int64.min || second.pointee.pts < first.pointee.pts {
            first.pointee.pts = second.pointee.pts
        }
        if first.pointee.duration > 0, second.pointee.duration > 0 { first.pointee.duration += second.pointee.duration }
        return true
    }
}
