import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Tracks whether a video track has walked cleanly as length-prefixed across muxer rebuilds (BIT-104).
final class NALFramingLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var confirmed: Bool
    init(confirmed: Bool = false) { self.confirmed = confirmed }
    var isConfirmed: Bool { lock.withLock { confirmed } }
    func confirm() { lock.withLock { confirmed = true } }
}

/// Unified single-pass NAL walker and inspector for length-prefixed (avcC/hvcC) and Annex-B packets.
enum PacketNALPass {
    struct Unit {
        let unitRange: Range<Int>
        let payloadRange: Range<Int>
        let nalType: UInt8?
    }

    struct Summary {
        let truncatedAt: Int?
        let shortHEVCHeaderRanges: [Range<Int>]
        let hasSEI: Bool
        let hasA53SEI: Bool
        let hasHDR10PlusSEI: Bool
        let hasSPS: Bool
        let hasDolbyVisionNAL: Bool
        let walkedComplete: Bool
    }

    @inline(__always)
    static func readLength(_ base: UnsafePointer<UInt8>, offset: Int, width: Int) -> Int {
        switch width {
        case 4: Int(UInt32(bigEndian: UnsafeRawPointer(base + offset).loadUnaligned(as: UInt32.self)))
        case 2: (Int(base[offset]) << 8) | Int(base[offset + 1])
        case 1: Int(base[offset])
        case 3: (Int(base[offset]) << 16) | (Int(base[offset + 1]) << 8) | Int(base[offset + 2])
        default: 0
        }
    }

    @inline(__always)
    static func writeLength(_ length: Int, width: Int, into dst: UnsafeMutablePointer<UInt8>) {
        for i in 0..<width { dst[i] = UInt8(truncatingIfNeeded: length >> ((width - 1 - i) * 8)) }
    }

    @inline(__always)
    private static func nalType(_ base: UnsafePointer<UInt8>, payload: Range<Int>, codecID: AVCodecID?) -> UInt8? {
        guard let codecID, !payload.isEmpty else { return nil }
        if codecID == AV_CODEC_ID_HEVC { return payload.count >= 2 ? (base[payload.lowerBound] >> 1) & 0x3F : nil }
        return codecID == AV_CODEC_ID_H264 ? base[payload.lowerBound] & 0x1F : nil
    }

    /// Walks every NAL unit under `framing`, stopping early if `visit` returns `false`.
    /// Returns `true` when framing walked cleanly (or stopped early by visitor), `false` on malformed length framing.
    @discardableResult
    static func forEach(
        _ bytes: UnsafeBufferPointer<UInt8>, framing: VideoNALFraming, codecID: AVCodecID? = nil,
        _ visit: (Unit) -> Bool
    ) -> Bool {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return true }
        let count = bytes.count
        switch framing {
        case .lengthPrefixed(let width):
            guard (1...4).contains(width) else { return false }
            var offset = 0
            while offset < count {
                guard count - offset >= width else { return false }
                let len = readLength(base, offset: offset, width: width)
                let start = offset + width
                guard len > 0, len <= count - start else { return false }
                let end = start + len
                let payload = start..<end
                if !visit(Unit(unitRange: offset..<end, payloadRange: payload, nalType: nalType(base, payload: payload, codecID: codecID))) {
                    return true
                }
                offset = end
            }
            return true
        case .annexB:
            AnnexB.forEachNALUnit(base, count: count) { unit, payload in
                visit(Unit(unitRange: unit, payloadRange: payload, nalType: nalType(base, payload: payload, codecID: codecID)))
            }
            return true
        }
    }

    /// Single-pass inspection for length-prefixed packets: detects chain truncation (AE#561),
    /// short HEVC headers (#960), and SEI/SPS/DV presence while dispatching complete NALs.
    static func inspectLengthPrefixed(
        _ bytes: UnsafeRawBufferPointer, lengthPrefixSize width: Int, isHEVC: Bool,
        framingConfirmed: Bool = false, onNAL: ((Unit) -> Void)? = nil
    ) -> Summary {
        let empty = Summary(truncatedAt: nil, shortHEVCHeaderRanges: [], hasSEI: false, hasA53SEI: false,
                            hasHDR10PlusSEI: false, hasSPS: false, hasDolbyVisionNAL: false, walkedComplete: false)
        let count = bytes.count
        guard (1...4).contains(width), count >= width,
              let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return empty }
        let sc3 = count >= 3 && base[0] == 0 && base[1] == 0 && base[2] == 1
        let sc4 = count >= 4 && base[0] == 0 && base[1] == 0 && base[2] == 0 && base[3] == 1
        if !framingConfirmed && (sc3 || sc4) { return empty }
        let suppressTruncation = sc4 || (!(framingConfirmed && width == 4) && sc3)

        let codecID: AVCodecID = isHEVC ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264
        var shortRanges: [Range<Int>] = []
        var hasSEI = false, hasA53SEI = false, hasHDR10PlusSEI = false, hasSPS = false, hasDV = false, offset = 0
        while offset + width <= count {
            let len = readLength(base, offset: offset, width: width)
            let start = offset + width
            guard len > 0, len <= count - start else { break }
            let end = start + len
            if isHEVC && len < 2 { shortRanges.append(offset..<end) }
            let type = nalType(base, payload: start..<end, codecID: codecID)
            if let type {
                if isHEVC {
                    if type == 39 || type == 40 {
                        hasSEI = true
                        if len > 2 {
                            let seiPtr = base + start + 2, seiLen = len - 2
                            if !hasA53SEI, A53SEIParser.mayContainA53(seiPtr, seiLen) { hasA53SEI = true }
                            if !hasHDR10PlusSEI, HDR10PlusMetadataScan.mayContainT35Header(seiPtr, size: seiLen) { hasHDR10PlusSEI = true }
                        }
                    } else if type == 33 { hasSPS = true }
                    else if type == 62 || type == 63 { hasDV = true }
                } else {
                    if type == 6 {
                        hasSEI = true
                        if len > 1 {
                            let seiPtr = base + start + 1, seiLen = len - 1
                            if !hasA53SEI, A53SEIParser.mayContainA53(seiPtr, seiLen) { hasA53SEI = true }
                            if !hasHDR10PlusSEI, HDR10PlusMetadataScan.mayContainT35Header(seiPtr, size: seiLen) { hasHDR10PlusSEI = true }
                        }
                    } else if type == 7 { hasSPS = true }
                }
            }
            onNAL?(Unit(unitRange: offset..<end, payloadRange: start..<end, nalType: type))
            offset = end
        }
        let complete = offset == count
        return Summary(truncatedAt: (complete || suppressTruncation) ? nil : offset,
                       shortHEVCHeaderRanges: complete ? shortRanges : [],
                       hasSEI: hasSEI, hasA53SEI: hasA53SEI, hasHDR10PlusSEI: hasHDR10PlusSEI,
                       hasSPS: hasSPS, hasDolbyVisionNAL: hasDV, walkedComplete: complete)
    }

    static func allocPaddedBuffer(total: Int) -> (ref: UnsafeMutablePointer<AVBufferRef>, dst: UnsafeMutablePointer<UInt8>)? {
        guard total > 0, total <= Int(Int32.max) else { return nil }
        let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let ref = av_buffer_alloc(total + pad) else { return nil }
        guard let dst = ref.pointee.data else { var r: UnsafeMutablePointer<AVBufferRef>? = ref; av_buffer_unref(&r); return nil }
        memset(dst + total, 0, pad)
        return (ref, dst)
    }

    @discardableResult
    static func installNewBuffer(total: Int, on packet: UnsafeMutablePointer<AVPacket>, fill: (UnsafeMutablePointer<UInt8>) -> Void) -> Bool {
        guard let (ref, dst) = allocPaddedBuffer(total: total) else { return false }
        fill(dst)
        av_buffer_unref(&packet.pointee.buf)
        packet.pointee.buf = ref
        packet.pointee.data = dst
        packet.pointee.size = Int32(total)
        return true
    }
}

/// Length-prefixed NAL chain helpers for fMP4 muxing (AE#561 truncation guard and #960 short-header guard).
enum NALUnitChain {
    static func lengthPrefixSize(codecID: AVCodecID, extradata: UnsafePointer<UInt8>?, extradataSize: Int) -> Int? {
        guard let extradata, extradataSize > 0, extradata[0] == 1 else { return nil }
        if codecID == AV_CODEC_ID_HEVC, extradataSize >= 23 { return Int(extradata[21] & 0x03) + 1 }
        if codecID == AV_CODEC_ID_H264, extradataSize >= 5 { return Int(extradata[4] & 0x03) + 1 }
        return nil
    }

    static func completeRunLength(_ bytes: UnsafeRawBufferPointer, lengthPrefixSize: Int, framingConfirmed: Bool = false) -> Int? {
        PacketNALPass.inspectLengthPrefixed(bytes, lengthPrefixSize: lengthPrefixSize, isHEVC: false, framingConfirmed: framingConfirmed).truncatedAt
    }

    static func walksExactly(_ bytes: UnsafeRawBufferPointer, lengthPrefixSize: Int) -> Bool {
        guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
        return VideoConfigRecord.walksAsLengthPrefixed(base, size: bytes.count, lengthSize: lengthPrefixSize)
    }

    static func shortHEVCHeaderRanges(_ bytes: UnsafeRawBufferPointer, lengthPrefixSize: Int, framingConfirmed: Bool) -> [Range<Int>] {
        PacketNALPass.inspectLengthPrefixed(bytes, lengthPrefixSize: lengthPrefixSize, isHEVC: true, framingConfirmed: framingConfirmed).shortHEVCHeaderRanges
    }
}

enum VideoNALUnits {
    static func forEach(_ bytes: UnsafeBufferPointer<UInt8>, framing: VideoNALFraming,
                        _ visit: (_ unit: Range<Int>, _ payload: Range<Int>) -> Bool) {
        PacketNALPass.forEach(bytes, framing: framing) { visit($0.unitRange, $0.payloadRange) }
    }
}

/// Rewrites Annex-B video samples to 4-byte length-prefixed NALs preserving in-band parameter sets (PR #703).
enum AnnexBSampleConverter {
    static func convertToLengthPrefixed(_ packet: UnsafeMutablePointer<AVPacket>, removeUHDPaddingCrop: Bool = false) -> Bool {
        guard let packetData = packet.pointee.data, packet.pointee.size > 0 else { return false }
        let packetBytes = UnsafeRawBufferPointer(start: packetData, count: Int(packet.pointee.size))
        let packetRanges = AnnexB.nalRanges(packetBytes)
        guard !packetRanges.isEmpty else { return false }
        if removeUHDPaddingCrop,
           let cropFree = HEVCConformanceCrop.removingUHDPaddingCrop(fromAnnexB: packetBytes, ranges: packetRanges) {
            return cropFree.withUnsafeBytes { write(packet, source: $0, ranges: AnnexB.nalRanges($0)) }
        }
        return write(packet, source: packetBytes, ranges: packetRanges)
    }

    @discardableResult
    static func replacePayload(_ packet: UnsafeMutablePointer<AVPacket>, with bytes: [UInt8]) -> Bool {
        PacketNALPass.installNewBuffer(total: bytes.count, on: packet) { dst in
            bytes.withUnsafeBufferPointer { _ = memcpy(dst, $0.baseAddress!, bytes.count) }
        }
    }

    private static func write(_ packet: UnsafeMutablePointer<AVPacket>, source: UnsafeRawBufferPointer, ranges: [Range<Int>]) -> Bool {
        guard let data = source.baseAddress?.assumingMemoryBound(to: UInt8.self), !ranges.isEmpty else { return false }
        let total = ranges.reduce(0) { $0 + 4 + $1.count }
        return PacketNALPass.installNewBuffer(total: total, on: packet) { dst in
            var w = 0
            for range in ranges {
                let len = range.count
                PacketNALPass.writeLength(len, width: 4, into: dst + w)
                memcpy(dst + w + 4, data + range.lowerBound, len)
                w += 4 + len
            }
        }
    }
}
