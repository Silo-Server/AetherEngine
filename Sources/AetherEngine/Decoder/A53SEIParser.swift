import Foundation

/// NAL framing of a packet payload: Annex B start codes (MPEG-TS) or length-prefixed (avcC/hvcC).
/// Public because the DV P7 rewrite takes it (#365); pinned in `PublicAPIDocumentationTests`.
public enum VideoNALFraming: Equatable, Sendable {
    case annexB, lengthPrefixed(size: Int)
}

/// Extracts ATSC A/53 `cc_data` triplets from H.264 / HEVC SEI NALs (#131).
/// Compiled standalone with `Video/AnnexB.swift` and `Decoder/CCDataParser.swift` by
/// `Scripts/test-h264-partial-composition-runtime.sh` (keep dependencies strictly within that set).
enum A53SEIParser {
    enum CodecKind { case h264, hevc }
    typealias NALFraming = VideoNALFraming
    private static let ga94Needle: [UInt8] = [0x47, 0x41, 0x39, 0x34]

    static func nalFraming(codec: CodecKind, extradata: UnsafePointer<UInt8>?, size: Int) -> NALFraming {
        guard let ed = extradata, size >= 7, ed[0] == 0x01 else { return .annexB }
        return codec == .h264 ? .lengthPrefixed(size: Int(ed[4] & 0x03) + 1)
            : (size >= 22 ? .lengthPrefixed(size: Int(ed[21] & 0x03) + 1) : .annexB)
    }

    /// Cheap prefilter ("GA94" has no zero pair, so EPBs cannot split it).
    static func mayContainA53(_ data: UnsafePointer<UInt8>, _ size: Int) -> Bool {
        size >= 4 && ga94Needle.withUnsafeBufferPointer { memmem(data, size, $0.baseAddress, $0.count) != nil }
    }

    /// Framing-aware prefilter: for length-prefixed packets, walks NAL headers in O(NAL count) and
    /// scans only SEI NAL payloads (skipping VCL video slices); for Annex-B, scans the whole buffer.
    static func mayContainA53(_ data: UnsafePointer<UInt8>, _ size: Int, codec: CodecKind, framing: NALFraming) -> Bool {
        switch framing {
        case .annexB:
            return mayContainA53(data, size)
        case .lengthPrefixed:
            let headerLen = codec == .h264 ? 1 : 2
            var found = false
            forEachNALUnit(data, size, framing) { nal, nalSize in
                let isSEI = codec == .h264
                    ? (nalSize > 1 && (nal[0] & 0x1F) == 6)
                    : (nalSize > 2 && (((nal[0] >> 1) & 0x3F) == 39 || ((nal[0] >> 1) & 0x3F) == 40))
                guard isSEI else { return true }
                if mayContainA53(nal + headerLen, nalSize - headerLen) {
                    found = true
                    return false
                }
                return true
            }
            return found
        }
    }

    /// All A53 `cc_data` triplets in decode order (zero-alloc stack RBSP unescape via `Video/AnnexB.swift`).
    static func triplets(in data: UnsafePointer<UInt8>, size: Int, codec: CodecKind, framing: NALFraming) -> [CCDataParser.CCTriplet] {
        if framing == .annexB, !mayContainA53(data, size) { return [] }
        var out: [CCDataParser.CCTriplet] = []
        forEachSEIRBSPBuffer(data, size, codec: codec, framing: framing, seiPrefilter: { mayContainA53($0, $1) }) { rbsp in
            RBSP.forEachSEIMessage(rbsp) { type, _, payload in
                if type == 4, !payload.isEmpty { parseT35(rbsp, payload: payload, into: &out) }
                return true
            }
            return false
        }
        return out
    }

    static func forEachSEIRBSP(_ data: UnsafePointer<UInt8>, _ size: Int, codec: CodecKind,
                               framing: NALFraming, _ body: ([UInt8]) -> Bool) {
        forEachSEIRBSPBuffer(data, size, codec: codec, framing: framing) { body(Array($0)) }
    }

    private static func forEachSEIRBSPBuffer(_ data: UnsafePointer<UInt8>, _ size: Int, codec: CodecKind,
                                             framing: NALFraming,
                                             seiPrefilter: ((UnsafePointer<UInt8>, Int) -> Bool)? = nil,
                                             _ body: (UnsafeBufferPointer<UInt8>) -> Bool) {
        forEachNALUnit(data, size, framing) { nal, nalSize in
            let headerLen = codec == .h264 ? 1 : 2
            let isSEI = codec == .h264
                ? (nalSize > 1 && (nal[0] & 0x1F) == 6)
                : (nalSize > 2 && (((nal[0] >> 1) & 0x3F) == 39 || ((nal[0] >> 1) & 0x3F) == 40))
            guard isSEI else { return true }
            if let seiPrefilter, !seiPrefilter(nal + headerLen, nalSize - headerLen) { return true }
            return !(RBSP.withUnescaped(nal + headerLen, count: nalSize - headerLen, body) ?? false)
        }
    }

    static func forEachNAL(_ data: UnsafePointer<UInt8>, _ size: Int, _ framing: NALFraming,
                           _ body: (UnsafePointer<UInt8>, Int) -> Void) {
        forEachNALUnit(data, size, framing) { nal, len in body(nal, len); return true }
    }

    private static func forEachNALUnit(_ data: UnsafePointer<UInt8>, _ size: Int, _ framing: NALFraming,
                                       _ body: (UnsafePointer<UInt8>, Int) -> Bool) {
        switch framing {
        case .annexB:
            AnnexB.forEachNALUnit(data, count: size) { _, payload in body(data + payload.lowerBound, payload.count) }
        case .lengthPrefixed(let lenSize):
            guard lenSize > 0 else { return }
            var i = 0
            while i + lenSize <= size {
                var nalLen = 0; for k in 0..<lenSize { nalLen = (nalLen << 8) | Int(data[i + k]) }
                i += lenSize; guard nalLen > 0, i + nalLen <= size else { return }
                if !body(data + i, nalLen) { return }
                i += nalLen
            }
        }
    }

    static func unescapeRBSP(_ p: UnsafePointer<UInt8>, _ n: Int) -> [UInt8] { RBSP.unescape(p, count: n) ?? [] }
    static func unescapeRBSP(_ bytes: [UInt8]) -> [UInt8] {
        bytes.withUnsafeBufferPointer { buf in buf.baseAddress.map { RBSP.unescape($0, count: buf.count) ?? [] } ?? [] }
    }

    static func forEachSEIPayload(_ rbsp: [UInt8], _ body: (Int, Int, Int) -> Bool) {
        rbsp.withUnsafeBufferPointer { buf in
            _ = RBSP.forEachSEIMessage(buf) { type, _, payload in !body(type, payload.lowerBound, payload.count) }
        }
    }

    private static func parseT35(_ rbsp: UnsafeBufferPointer<UInt8>, payload: Range<Int>,
                                 into out: inout [CCDataParser.CCTriplet]) {
        let i = payload.lowerBound, end = payload.upperBound
        guard i + 10 <= end, rbsp[i] == 0xB5, rbsp[i + 1] == 0x00, rbsp[i + 2] == 0x31,
              rbsp[i + 3] == 0x47, rbsp[i + 4] == 0x41, rbsp[i + 5] == 0x39, rbsp[i + 6] == 0x34,
              rbsp[i + 7] == 0x03 else { return }
        let flags = rbsp[i + 8], ccCount = Int(flags & 0x1F)
        guard (flags & 0x40) != 0, ccCount > 0, i + 10 + ccCount * 3 <= end, let base = rbsp.baseAddress else { return }
        CCDataParser.appendTriplets(bytes: base + i + 10, count: ccCount * 3, into: &out)
    }
}
