import Foundation
import AetherLibavcodec
import AetherLibavutil

/// What playback does with HDR10+ dynamic metadata in the video stream.
public enum HDR10PlusHandling: String, Sendable, Equatable, CaseIterable {
    case keep
    case strip
}

/// Decoder-free HDR10+ (ST 2094-40) confirmation, per-frame extraction, and in-place stripping.
enum HDR10PlusMetadataScan {
    private static let t35Header: [UInt8] = [0xB5, 0x00, 0x3C, 0x00, 0x01, 0x04]

    /// Fast skip gate: skips explicit non-PQ transfers (BT.709, BT.470M/BG, SMPTE170M/240M, linear, sRGB,
    /// SDR BT.2020, HLG), while ALWAYS scanning PQ (`SMPTE2084`) and untagged (`UNSPECIFIED`/`RESERVED0`).
    static func shouldScanTransfer(_ transfer: AVColorTransferCharacteristic) -> Bool {
        switch transfer {
        case AVCOL_TRC_BT709, AVCOL_TRC_GAMMA22, AVCOL_TRC_GAMMA28,
             AVCOL_TRC_SMPTE170M, AVCOL_TRC_SMPTE240M, AVCOL_TRC_LINEAR,
             AVCOL_TRC_IEC61966_2_1, AVCOL_TRC_BT2020_10, AVCOL_TRC_BT2020_12,
             AVCOL_TRC_ARIB_STD_B67:
            false
        default:
            true
        }
    }

    static func packetCarriesHDR10Plus(
        _ packet: UnsafePointer<AVPacket>, codecParameters: UnsafePointer<AVCodecParameters>, framing: VideoNALFraming? = nil
    ) -> Bool {
        let p = codecParameters.pointee
        // A container transfer tag can disagree with parsed Matroska block additions.
        guard shouldScanTransfer(p.color_trc) else {
            switch p.codec_id {
            case AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_AV1, AV_CODEC_ID_VP9:
                var size = 0
                guard let side = av_packet_get_side_data(packet, AV_PKT_DATA_DYNAMIC_HDR10_PLUS, &size) else { return false }
                return validSideData(side, size: size)
            default: return false
            }
        }
        let resolved = framing ?? NALUnitChain.lengthPrefixSize(
            codecID: p.codec_id, extradata: p.extradata, extradataSize: Int(p.extradata_size)
        ).map { .lengthPrefixed(size: $0) } ?? .annexB
        return packetCarriesHDR10Plus(packet, codecID: p.codec_id, framing: resolved)
    }

    static func packetCarriesHDR10Plus(
        _ packet: UnsafePointer<AVPacket>, codecID: AVCodecID, framing: VideoNALFraming = .annexB
    ) -> Bool {
        switch codecID {
        case AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_AV1, AV_CODEC_ID_VP9: break
        default: return false
        }
        var sideDataSize = 0
        if let sd = av_packet_get_side_data(packet, AV_PKT_DATA_DYNAMIC_HDR10_PLUS, &sideDataSize),
           validSideData(sd, size: sideDataSize) { return true }
        return bytesCarryHDR10Plus(packet.pointee.data, size: Int(packet.pointee.size), codecID: codecID, framing: framing)
    }

    static func bytesCarryHDR10Plus(
        _ data: UnsafePointer<UInt8>?, size: Int, codecID: AVCodecID, framing: VideoNALFraming = .annexB
    ) -> Bool {
        guard let data, size > 0 else { return false }
        let bytes = UnsafeBufferPointer(start: data, count: size)
        switch codecID {
        case AV_CODEC_ID_H264, AV_CODEC_ID_HEVC:
            // Length-prefixed skips VCL slices in O(1); only Annex B needs a whole-packet SIMD prefilter.
            if framing == .annexB, !mayContainT35Header(data, size: size) { return false }
            return scanNALs(bytes, codecID: codecID, framing: framing,
                            seiPrefilter: { mayContainT35Header($0, size: $1) }, payload: validT35)
        case AV_CODEC_ID_AV1:
            return scanOBUs(bytes)
        default:
            return false
        }
    }

    static func coreMediaPayload(_ packet: UnsafePointer<AVPacket>, codecID: AVCodecID, framing: VideoNALFraming) -> Data? {
        var sideDataSize = 0
        if let sd = av_packet_get_side_data(packet, AV_PKT_DATA_DYNAMIC_HDR10_PLUS, &sideDataSize),
           validSideData(sd, size: sideDataSize) {
            var allocSize = 0
            guard let metadata = av_dynamic_hdr_plus_alloc(&allocSize) else { return nil }
            defer { av_free(metadata) }
            memcpy(metadata, sd, allocSize)
            return coreMediaPayload(metadata)
        }
        guard codecID == AV_CODEC_ID_H264 || codecID == AV_CODEC_ID_HEVC,
              let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        let size = Int(packet.pointee.size)
        if framing == .annexB, !mayContainT35Header(data, size: size) { return nil }
        var payload: Data?
        _ = scanNALs(UnsafeBufferPointer(start: data, count: size), codecID: codecID, framing: framing,
                     seiPrefilter: { mayContainT35Header($0, size: $1) }) { bytes, count in
            guard validT35(bytes, count) else { return false }
            if payload == nil { payload = Data(bytes: bytes, count: count) }
            return true
        }
        return payload
    }

    static func coreMediaPayload(_ metadata: UnsafePointer<AVDynamicHDRPlus>) -> Data? {
        var buffer: UnsafeMutablePointer<UInt8>?, size = 0
        guard av_dynamic_hdr_plus_to_t35(metadata, &buffer, &size) >= 0, let buffer, size > 0 else { return nil }
        defer { av_free(buffer) }
        var payload = Data(t35Header)
        payload.append(buffer, count: size)
        return payload
    }

    /// Exact prefilter (BIT-4): `t35Header` holds no `00 00` pair, so EPBs never split it.
    static func mayContainT35Header(_ data: UnsafePointer<UInt8>, size: Int) -> Bool {
        containsNeedle(data, size: size, needle: t35Header)
    }

    fileprivate static func containsNeedle(_ data: UnsafePointer<UInt8>, size: Int, needle: [UInt8]) -> Bool {
        size >= needle.count && needle.withUnsafeBufferPointer { memmem(data, size, $0.baseAddress, $0.count) != nil }
    }

    // MARK: - H.264 / HEVC SEI scan (shared with HDR Vivid)

    static func scanNALs(
        _ bytes: UnsafeBufferPointer<UInt8>, codecID: AVCodecID, framing: VideoNALFraming,
        seiPrefilter: ((UnsafePointer<UInt8>, Int) -> Bool)? = nil,
        payload: (UnsafePointer<UInt8>, Int) -> Bool
    ) -> Bool {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return false }
        let isHEVC = codecID == AV_CODEC_ID_HEVC, headerSize = isHEVC ? 2 : 1
        var found = false, checkedLeading = framing != .annexB

        PacketNALPass.forEach(bytes, framing: framing) { unit in
            let start = unit.payloadRange.lowerBound, end = unit.payloadRange.upperBound
            if !checkedLeading {
                checkedLeading = true
                for i in 0..<(start - 3) where bytes[i] != 0 { return false }
            }
            guard end - start >= headerSize, bytes[start] & 0x80 == 0 else { return false }
            let isSEI: Bool
            if isHEVC {
                guard bytes[start + 1] & 7 != 0 else { return false }
                let type = (bytes[start] >> 1) & 0x3F
                isSEI = type == 39 || type == 40
            } else {
                isSEI = (bytes[start] & 0x1F) == 6
                if isSEI, bytes[start] & 0x60 != 0 { return false }
            }
            guard isSEI else { return true }
            let bodyStart = start + headerSize, bodyLen = end - bodyStart
            if let seiPrefilter, !seiPrefilter(base + bodyStart, bodyLen) { return true }
            guard let matched = RBSP.withUnescaped(base + bodyStart, count: bodyLen, strict: true, {
                scanSEI($0, payload: payload)
            }) ?? nil else { return false }
            found = found || matched
            return !found
        }
        return found
    }

    private static func scanSEI(_ rbsp: UnsafeBufferPointer<UInt8>, payload: (UnsafePointer<UInt8>, Int) -> Bool) -> Bool? {
        guard let base = rbsp.baseAddress else { return nil }
        var found = false
        let status = RBSP.forEachSEIMessage(rbsp) { type, _, range in
            if type == 4, payload(base + range.lowerBound, range.count) { found = true }
            return true
        }
        return found ? true : (status == .complete ? false : nil)
    }

    // MARK: - In-place stripping (HDR10PlusHandling.strip)

    enum SEIRewrite: Equatable { case unchanged, drop, replace([UInt8]) }

    /// Removes ST 2094-40 SEI messages and side data. Zero heap allocations when absent; compacts in place when shrinking.
    @discardableResult
    static func stripHDR10Plus(_ packet: UnsafeMutablePointer<AVPacket>, codecID: AVCodecID, framing: VideoNALFraming) -> Int {
        av_packet_side_data_remove(packet.pointee.side_data, &packet.pointee.side_data_elems, AV_PKT_DATA_DYNAMIC_HDR10_PLUS)
        guard codecID == AV_CODEC_ID_HEVC || codecID == AV_CODEC_ID_H264,
              let data = packet.pointee.data, packet.pointee.size > 0 else { return 0 }
        let size = Int(packet.pointee.size)
        if framing == .annexB, !mayContainT35Header(data, size: size) { return 0 }

        let bytes = UnsafeBufferPointer(start: UnsafePointer(data), count: size)
        var edits: [(unit: Range<Int>, payload: Range<Int>, action: SEIRewrite)] = []
        var covered: Int?, contiguous = true
        PacketNALPass.forEach(bytes, framing: framing) { u in
            if let prev = covered, u.unitRange.lowerBound != prev { contiguous = false; return false }
            covered = u.unitRange.upperBound
            let action = withoutHDR10Plus(UnsafeBufferPointer(rebasing: bytes[u.payloadRange]), codecID: codecID)
            if action != .unchanged { edits.append((u.unitRange, u.payloadRange, action)) }
            return true
        }
        guard !edits.isEmpty, contiguous, covered == size, av_packet_make_writable(packet) >= 0,
              let target = packet.pointee.data else { return 0 }

        let lpWidth: Int? = switch framing {
        case .lengthPrefixed(let w): w
        case .annexB: nil
        }
        var simW = 0, simR = 0, inPlace = true
        for e in edits {
            simW += e.unit.lowerBound - simR
            let repLen: Int = switch e.action {
            case .unchanged: e.unit.count
            case .drop: 0
            case .replace(let r): (lpWidth ?? (e.payload.lowerBound - e.unit.lowerBound)) + r.count
            }
            if simW + repLen > e.unit.upperBound { inPlace = false }
            simW += repLen; simR = e.unit.upperBound
        }
        let newSize = simW + (size - simR)
        if newSize > size { inPlace = false }

        func writeStripped(from src: UnsafePointer<UInt8>, into dst: UnsafeMutablePointer<UInt8>) {
            var w = 0, r = 0
            for e in edits {
                let keep = e.unit.lowerBound - r
                if keep > 0 { if UnsafePointer(dst + w) != src + r { memmove(dst + w, src + r, keep) }; w += keep }
                if case .replace(let rewritten) = e.action {
                    if let width = lpWidth { PacketNALPass.writeLength(rewritten.count, width: width, into: dst + w); w += width }
                    else {
                        let scLen = e.payload.lowerBound - e.unit.lowerBound
                        memmove(dst + w, src + e.unit.lowerBound, scLen); w += scLen
                    }
                    rewritten.withUnsafeBytes { _ = memcpy(dst + w, $0.baseAddress, rewritten.count) }
                    w += rewritten.count
                }
                r = e.unit.upperBound
            }
            let tail = size - r
            if tail > 0, UnsafePointer(dst + w) != src + r { memmove(dst + w, src + r, tail) }
        }

        if inPlace {
            writeStripped(from: UnsafePointer(target), into: target)
        } else {
            var out = [UInt8](repeating: 0, count: newSize)
            if newSize > 0 { out.withUnsafeMutableBufferPointer { writeStripped(from: UnsafePointer(target), into: $0.baseAddress!) } }
            if newSize > size, av_grow_packet(packet, Int32(newSize - size)) < 0 { return 0 }
            guard let dst = packet.pointee.data else { return 0 }
            if newSize > 0 { out.withUnsafeBytes { _ = memcpy(dst, $0.baseAddress, newSize) } }
        }
        if newSize < size { av_shrink_packet(packet, Int32(newSize)) }
        return size - newSize
    }

    static func withoutHDR10Plus(_ nal: UnsafeBufferPointer<UInt8>, codecID: AVCodecID) -> SEIRewrite {
        let hevc = codecID == AV_CODEC_ID_HEVC, headerSize = hevc ? 2 : 1
        guard nal.count > headerSize, let base = nal.baseAddress else { return .unchanged }
        let isSEI = hevc ? ((nal[0] >> 1) & 0x3F == 39 || (nal[0] >> 1) & 0x3F == 40) : (nal[0] & 0x1F) == 6
        guard isSEI, mayContainT35Header(base + headerSize, size: nal.count - headerSize) else { return .unchanged }
        return RBSP.withUnescaped(base + headerSize, count: nal.count - headerSize) { rbsp -> SEIRewrite in
            guard let rbspBase = rbsp.baseAddress else { return .unchanged }
            var count = rbsp.count
            while count > 0, rbsp[count - 1] == 0 { count -= 1 }
            var kept: [UInt8] = [], removed = false
            let status = RBSP.forEachSEIMessage(rbsp, count: count) { type, msg, range in
                if type == 4, validT35(rbspBase + range.lowerBound, range.count) { removed = true }
                else { kept.append(contentsOf: rbsp[msg]) }
                return true
            }
            guard status != .malformed, removed else { return .unchanged }
            guard !kept.isEmpty else { return .drop }
            kept.append(0x80)
            return .replace(Array(nal[0..<headerSize]) + RBSP.escape(kept))
        } ?? .unchanged
    }

    static func unescapeRBSP(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) -> [UInt8] {
        guard let base = bytes.base.baseAddress else { return [] }
        return RBSP.unescape(base + bytes.startIndex, count: bytes.count) ?? []
    }

    static func escapeRBSP(_ rbsp: [UInt8]) -> [UInt8] { RBSP.escape(rbsp) }

    // MARK: - AV1 low-overhead OBU stream & ST 2094-40 validation

    private static func scanOBUs(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var offset = 0, found = false
        while offset < bytes.count, !found {
            let header = bytes[offset]; offset += 1
            guard header & 0x81 == 0 else { return found }
            let type = (header >> 3) & 15
            if header & 4 != 0 { guard offset < bytes.count, bytes[offset] & 7 == 0 else { return found }; offset += 1 }
            let size: Int
            if header & 2 != 0 {
                guard let declared = leb128(bytes, offset: &offset, end: bytes.count),
                      declared <= bytes.count - offset else { return found }
                size = declared
            } else { size = bytes.count - offset }
            let end = offset + size
            if type == 5 {
                guard let metaType = leb128(bytes, offset: &offset, end: end) else { return found }
                if metaType == 4 {
                    var trailing = end
                    while trailing > offset, bytes[trailing - 1] == 0 { trailing -= 1 }
                    guard trailing > offset, bytes[trailing - 1] == 0x80 else { return found }
                    found = validT35(bytes.baseAddress! + offset, trailing - offset - 1) || found
                }
            }
            offset = end
        }
        return found
    }

    private static func leb128(_ bytes: UnsafeBufferPointer<UInt8>, offset: inout Int, end: Int) -> Int? {
        var value: UInt64 = 0
        for i in 0..<8 {
            guard offset < end else { return nil }
            let b = bytes[offset]; offset += 1
            value |= UInt64(b & 0x7F) << (i * 7)
            if b & 0x80 == 0 { return value <= UInt32.max ? Int(value) : nil }
        }
        return nil
    }

    static func validT35(_ bytes: UnsafePointer<UInt8>, _ size: Int) -> Bool {
        guard size > t35Header.count, size - t35Header.count <= Int(AV_HDR_PLUS_MAX_PAYLOAD_SIZE),
              t35Header.indices.allSatisfy({ bytes[$0] == t35Header[$0] }),
              let metadata = av_dynamic_hdr_plus_alloc(nil) else { return false }
        defer { av_free(metadata) }
        let body = bytes + t35Header.count, bodySize = size - t35Header.count
        guard av_dynamic_hdr_plus_from_t35(metadata, body, bodySize) >= 0,
              let bitCount = validatedBitCount(metadata.pointee),
              (bitCount + 7) / 8 == bodySize else { return false }
        return body[bodySize - 1] & UInt8((1 << (bodySize * 8 - bitCount)) - 1) == 0
    }

    private static func validSideData(_ bytes: UnsafePointer<UInt8>, size: Int) -> Bool {
        var allocSize = 0
        guard let metadata = av_dynamic_hdr_plus_alloc(&allocSize) else { return false }
        defer { av_free(metadata) }
        guard size == allocSize else { return false }
        memcpy(metadata, bytes, size)
        guard metadata.pointee.itu_t_t35_country_code == 0 || metadata.pointee.itu_t_t35_country_code == 0xB5 else { return false }
        return validatedBitCount(metadata.pointee) != nil
    }

    private static func validatedBitCount(_ m: AVDynamicHDRPlus) -> Int? {
        let windows = Int(m.num_windows)
        guard (1...3).contains(windows), m.application_version <= 1,
              rat(m.targeted_system_display_maximum_luminance, 1, 0x7FFFFFF),
              m.targeted_system_display_actual_peak_luminance_flag <= 1,
              m.mastering_display_actual_peak_luminance_flag <= 1 else { return nil }
        var bits = 8 + 2 + 153 * (windows - 1) + 27 + 2

        func checkGrid<T>(_ flag: UInt8, _ rows: UInt8, _ cols: UInt8, _ values: T) -> Bool {
            guard flag != 0 else { return true }
            guard (2...25).contains(rows), (2...25).contains(cols) else { return false }
            bits += 10 + Int(rows) * Int(cols) * 4
            return withUnsafeBytes(of: values) { s -> Bool in
                let entries = s.bindMemory(to: AVRational.self)
                for r in 0..<Int(rows) {
                    for c in 0..<Int(cols) where !rat(entries[r * 25 + c], 15, 15) { return false }
                }
                return true
            }
        }
        guard checkGrid(m.targeted_system_display_actual_peak_luminance_flag, m.num_rows_targeted_system_display_actual_peak_luminance,
                        m.num_cols_targeted_system_display_actual_peak_luminance, m.targeted_system_display_actual_peak_luminance),
              checkGrid(m.mastering_display_actual_peak_luminance_flag, m.num_rows_mastering_display_actual_peak_luminance,
                        m.num_cols_mastering_display_actual_peak_luminance, m.mastering_display_actual_peak_luminance) else { return nil }

        let valid = withUnsafeBytes(of: m.params) { storage -> Bool in
            let params = storage.bindMemory(to: AVHDRPlusColorTransformParams.self)
            for i in 0..<windows {
                let w = params[i]
                if i > 0 {
                    guard rat(w.window_upper_left_corner_x, 1, 65535), rat(w.window_upper_left_corner_y, 1, 65535),
                          rat(w.window_lower_right_corner_x, 1, 65535), rat(w.window_lower_right_corner_y, 1, 65535),
                          w.rotation_angle <= 180, w.semimajor_axis_internal_ellipse > 0,
                          w.semimajor_axis_external_ellipse >= w.semimajor_axis_internal_ellipse,
                          w.semiminor_axis_external_ellipse > 0,
                          (w.overlap_process_option.rawValue == 0 || w.overlap_process_option.rawValue == 1) else { return false }
                }
                let pcts = Int(w.num_distribution_maxrgb_percentiles)
                guard pcts <= 15, rat(w.maxscl.0, 100000, 100000), rat(w.maxscl.1, 100000, 100000),
                      rat(w.maxscl.2, 100000, 100000), rat(w.average_maxrgb, 100000, 100000),
                      rat(w.fraction_bright_pixels, 1000, 1000), w.tone_mapping_flag <= 1,
                      w.color_saturation_mapping_flag <= 1 else { return false }
                let okP = withUnsafeBytes(of: w.distribution_maxrgb) {
                    $0.bindMemory(to: AVHDRPlusPercentile.self).prefix(pcts).allSatisfy {
                        $0.percentage <= 100 && rat($0.percentile, 100000, 100000)
                    }
                }
                guard okP else { return false }
                bits += 84 + pcts * 24
                if w.tone_mapping_flag != 0 {
                    let anchors = Int(w.num_bezier_curve_anchors)
                    guard anchors <= 15, rat(w.knee_point_x, 4095, 4095), rat(w.knee_point_y, 4095, 4095) else { return false }
                    let okA = withUnsafeBytes(of: w.bezier_curve_anchors) {
                        $0.bindMemory(to: AVRational.self).prefix(anchors).allSatisfy { rat($0, 1023, 1023) }
                    }
                    guard okA else { return false }
                    bits += 28 + anchors * 10
                }
                if w.color_saturation_mapping_flag != 0 {
                    guard rat(w.color_saturation_weight, 8, 63) else { return false }
                    bits += 6
                }
            }
            return true
        }
        return valid ? bits : nil
    }

    private static func rat(_ v: AVRational, _ scale: Int64, _ max: Int64) -> Bool {
        guard v.den > 0, v.num >= 0 else { return false }
        let scaled = Int64(v.num) * scale
        return scaled % Int64(v.den) == 0 && scaled / Int64(v.den) <= max
    }
}

/// Decoder-free HDR Vivid (CUVA T/UWA 005.1) HEVC SEI confirmation (#699; rides HLG as well as PQ).
enum HDRVividMetadataScan {
    private static let t35Header: [UInt8] = [0x26, 0x00, 0x04, 0x00, 0x05]

    static func packetCarriesHDRVivid(_ packet: UnsafePointer<AVPacket>, codecParameters: UnsafePointer<AVCodecParameters>) -> Bool {
        let p = codecParameters.pointee
        guard p.codec_id == AV_CODEC_ID_HEVC else { return false }
        let framing: VideoNALFraming = NALUnitChain.lengthPrefixSize(
            codecID: p.codec_id, extradata: p.extradata, extradataSize: Int(p.extradata_size)
        ).map { .lengthPrefixed(size: $0) } ?? .annexB
        return bytesCarryHDRVivid(packet.pointee.data, size: Int(packet.pointee.size), framing: framing)
    }

    static func bytesCarryHDRVivid(_ data: UnsafePointer<UInt8>?, size: Int, framing: VideoNALFraming = .annexB) -> Bool {
        guard let data, size >= t35Header.count else { return false }
        if framing == .annexB, !HDR10PlusMetadataScan.containsNeedle(data, size: size, needle: t35Header) { return false }
        return HDR10PlusMetadataScan.scanNALs(
            UnsafeBufferPointer(start: data, count: size), codecID: AV_CODEC_ID_HEVC, framing: framing,
            seiPrefilter: { HDR10PlusMetadataScan.containsNeedle($0, size: $1, needle: t35Header) }, payload: validT35)
    }

    private static func validT35(_ bytes: UnsafePointer<UInt8>, _ size: Int) -> Bool {
        guard size > t35Header.count, t35Header.indices.allSatisfy({ bytes[$0] == t35Header[$0] }) else { return false }
        return bodyIsComplete(UnsafeBufferPointer(start: bytes + t35Header.count, count: size - t35Header.count))
    }

    static func bodyIsComplete(_ body: UnsafeBufferPointer<UInt8>) -> Bool {
        var r = BitReader(body)
        guard let startCode = r.u(8), (1...7).contains(startCode), r.skip(48), let toneMapping = r.u(1) else { return false }
        if toneMapping == 1 {
            guard let extraParams = r.u(1) else { return false }
            for _ in 0...extraParams {
                guard r.skip(12), let baseEnable = r.u(1) else { return false }
                if baseEnable == 1, !r.skip(64) { return false }
                guard let splineEnable = r.u(1) else { return false }
                if splineEnable == 1 {
                    guard let extraSplines = r.u(1) else { return false }
                    for _ in 0...extraSplines {
                        guard let mode = r.u(2) else { return false }
                        if mode == 0 || mode == 2, !r.skip(8) { return false }
                        guard r.skip(40) else { return false }
                    }
                }
            }
        }
        guard let satMapping = r.u(1) else { return false }
        if satMapping == 1 { guard let gains = r.u(3), r.skip(gains * 8) else { return false } }
        return r.remainderIsZero
    }
}
