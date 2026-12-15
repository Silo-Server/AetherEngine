import Foundation
import AetherLibavcodec
import AetherLibavutil

/// HDR10 static metadata in CoreVideo / HEVC SEI big-endian byte layout.
struct HDR10StaticMetadata: Equatable, Sendable {
    var maxCLL: Int, maxFALL: Int, masteringPeakNits: Double, masteringMinNits: Double

    init(maxCLL: Int, maxFALL: Int, masteringPeakNits: Double, masteringMinNits: Double) {
        self.maxCLL = maxCLL; self.maxFALL = maxFALL; self.masteringPeakNits = masteringPeakNits; self.masteringMinNits = masteringMinNits
    }

    init?(masteringDisplayColorVolume mastering: Data?, contentLightLevel lightLevel: Data?) {
        let m = mastering.flatMap { $0.count == 24 ? [UInt8]($0) : nil }
        let l = lightLevel.flatMap { $0.count == 4 ? [UInt8]($0) : nil }
        guard m != nil || l != nil else { return nil }
        func u32(_ b: [UInt8], _ i: Int) -> Double { Double(UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])) }
        masteringPeakNits = m.map { u32($0, 16) / 10_000 } ?? 0
        masteringMinNits = m.map { u32($0, 20) / 10_000 } ?? 0
        maxCLL = l.map { Int($0[0]) << 8 | Int($0[1]) } ?? 0
        maxFALL = l.map { Int($0[2]) << 8 | Int($0[3]) } ?? 0
    }

    static let bt2020Chromaticities: [UInt16] = [8500, 39850, 6550, 2300, 35400, 14600, 15635, 16450]

    var masteringDisplayColorVolume: Data {
        var b: [UInt8] = []; b.reserveCapacity(24)
        for v in Self.bt2020Chromaticities { b += [UInt8(v >> 8), UInt8(v & 0xFF)] }
        for nits in [masteringPeakNits, masteringMinNits] {
            let u = UInt32((nits * 10_000).rounded())
            b += [UInt8(u >> 24), UInt8((u >> 16) & 0xFF), UInt8((u >> 8) & 0xFF), UInt8(u & 0xFF)]
        }
        return Data(b)
    }

    var contentLightLevel: Data { Data([UInt8(maxCLL >> 8), UInt8(maxCLL & 0xFF), UInt8(maxFALL >> 8), UInt8(maxFALL & 0xFF)]) }

    static func describe(masteringDisplayColorVolume data: Data?) -> String? {
        guard let data, data.count == 24 else { return nil }
        let b = [UInt8](data)
        func u32(_ i: Int) -> Double { Double(UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])) }
        return String(format: "peak %g min %.4f", u32(16) / 10_000, u32(20) / 10_000)
    }

    static func describe(contentLightLevel data: Data?) -> String? {
        guard let data, data.count == 4 else { return nil }
        let b = [UInt8](data)
        return "\(Int(b[0]) << 8 | Int(b[1]))/\(Int(b[2]) << 8 | Int(b[3]))"
    }
}

/// AE#957: extracts HDR10 static metadata from container side data, hvcC/av1C, HEVC SEI, AV1 OBUs, or AVFrames.
enum HDR10StaticMetadataSEI {
    static let masteringDisplayPayloadType = 137, contentLightLevelPayloadType = 144
    static let masteringDisplaySize = 24, contentLightLevelSize = 4, keyFramesToScan = 3
    static let av1MetadataOBUType: UInt8 = 5, av1MetadataTypeContentLightLevel = 1, av1MetadataTypeMasteringDisplay = 2

    struct Values: Equatable, Sendable {
        var masteringDisplay: Data?, contentLightLevel: Data?
        static let none = Values()
        var isEmpty: Bool { masteringDisplay == nil && contentLightLevel == nil }
        var isComplete: Bool { masteringDisplay != nil && contentLightLevel != nil }
        func filling(from other: Values) -> Values {
            Values(masteringDisplay: masteringDisplay ?? other.masteringDisplay, contentLightLevel: contentLightLevel ?? other.contentLightLevel)
        }
    }

    static func scan(_ data: UnsafePointer<UInt8>, size: Int, codec: A53SEIParser.CodecKind, framing: A53SEIParser.NALFraming) -> Values {
        var found = Values.none
        A53SEIParser.forEachSEIRBSP(data, size, codec: codec, framing: framing) { rbsp in
            A53SEIParser.forEachSEIPayload(rbsp) { type, offset, payloadSize in
                if type == masteringDisplayPayloadType, payloadSize >= masteringDisplaySize, found.masteringDisplay == nil, offset + masteringDisplaySize <= rbsp.count {
                    found.masteringDisplay = Data(rbsp[offset..<(offset + masteringDisplaySize)])
                } else if type == contentLightLevelPayloadType, payloadSize >= contentLightLevelSize, found.contentLightLevel == nil, offset + contentLightLevelSize <= rbsp.count {
                    found.contentLightLevel = Data(rbsp[offset..<(offset + contentLightLevelSize)])
                }
                return found.isComplete
            }
            return found.isComplete
        }
        return found
    }

    static func scanHEVCConfigRecord(_ record: UnsafePointer<UInt8>, size: Int) -> Values {
        guard size >= 23, record[0] == 1 else { return .none }
        var seiNALs: [UInt8] = [], offset = 23
        for _ in 0..<Int(record[22]) {
            guard offset + 3 <= size else { return .none }
            let nalType = Int(record[offset]) & 0x3F, count = Int(record[offset + 1]) << 8 | Int(record[offset + 2])
            offset += 3
            for _ in 0..<count {
                guard offset + 2 <= size else { return .none }
                let length = Int(record[offset]) << 8 | Int(record[offset + 1])
                guard offset + 2 + length <= size else { return .none }
                if nalType == 39 || nalType == 40 { seiNALs.append(contentsOf: UnsafeBufferPointer(start: record + offset, count: 2 + length)) }
                offset += 2 + length
            }
        }
        guard !seiNALs.isEmpty else { return .none }
        return seiNALs.withUnsafeBufferPointer { scan($0.baseAddress!, size: $0.count, codec: .hevc, framing: .lengthPrefixed(size: 2)) }
    }

    static func declared(by codecpar: UnsafePointer<AVCodecParameters>) -> (values: Values, source: String) {
        guard codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084 else { return (.none, "none") }
        var values = fromCodedSideData(codecpar), source = values.isEmpty ? "none" : "container"
        if !values.isComplete, let ed = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 {
            let sz = Int(codecpar.pointee.extradata_size)
            let pair: (Values, String)? = switch codecpar.pointee.codec_id {
            case AV_CODEC_ID_HEVC: (scanHEVCConfigRecord(ed, size: sz), "hvcC")
            case AV_CODEC_ID_AV1: (scanAV1ConfigRecord(ed, size: sz), "av1C")
            default: nil
            }
            if let (fromRecord, tag) = pair, !fromRecord.isEmpty {
                source = values.isEmpty ? tag : "\(source)+\(tag)"; values = values.filling(from: fromRecord)
            }
        }
        return (values, source)
    }

    static func fromCodedSideData(_ codecpar: UnsafePointer<AVCodecParameters>) -> Values {
        var found = Values.none
        guard codecpar.pointee.nb_coded_side_data > 0, let sd = codecpar.pointee.coded_side_data else { return found }
        for i in 0..<Int(codecpar.pointee.nb_coded_side_data) {
            let item = sd[i]
            guard let raw = item.data else { continue }
            if item.type == AV_PKT_DATA_MASTERING_DISPLAY_METADATA, item.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
                found.masteringDisplay = masteringDisplay(raw.withMemoryRebound(to: AVMasteringDisplayMetadata.self, capacity: 1) { $0.pointee })
            } else if item.type == AV_PKT_DATA_CONTENT_LIGHT_LEVEL, item.size >= MemoryLayout<AVContentLightMetadata>.size {
                let md = raw.withMemoryRebound(to: AVContentLightMetadata.self, capacity: 1) { $0.pointee }
                found.contentLightLevel = contentLightLevel(maxCLL: md.MaxCLL, maxFALL: md.MaxFALL)
            }
        }
        return found
    }

    static func fromFrameSideData(_ frame: UnsafePointer<AVFrame>) -> Values {
        var found = Values.none
        guard frame.pointee.nb_side_data > 0 else { return found }
        if let item = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA),
           let raw = item.pointee.data, item.pointee.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
            found.masteringDisplay = masteringDisplay(raw.withMemoryRebound(to: AVMasteringDisplayMetadata.self, capacity: 1) { $0.pointee })
        }
        if let item = av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL),
           let raw = item.pointee.data, item.pointee.size >= MemoryLayout<AVContentLightMetadata>.size {
            let md = raw.withMemoryRebound(to: AVContentLightMetadata.self, capacity: 1) { $0.pointee }
            found.contentLightLevel = contentLightLevel(maxCLL: md.MaxCLL, maxFALL: md.MaxFALL)
        }
        return found
    }

    static func scanAV1(_ data: UnsafePointer<UInt8>, size: Int) -> Values {
        var found = Values.none, offset = 0
        while offset < size, !found.isComplete {
            let header = data[offset]; offset += 1
            guard header & 0x80 == 0 else { return found }
            let type = (header >> 3) & 15
            if header & 4 != 0 { offset += 1 }
            let payloadSize: Int
            if header & 2 != 0 {
                guard let declared = leb128(data, size: size, offset: &offset) else { return found }
                payloadSize = declared
            } else { payloadSize = size - offset }
            guard offset <= size, payloadSize <= size - offset else { return found }
            let end = offset + payloadSize
            if type == av1MetadataOBUType {
                var cursor = offset
                if let mType = leb128(data, size: end, offset: &cursor) {
                    let body = UnsafeBufferPointer(start: data + cursor, count: end - cursor)
                    if mType == av1MetadataTypeContentLightLevel, found.contentLightLevel == nil, body.count >= contentLightLevelSize {
                        found.contentLightLevel = Data(body.prefix(contentLightLevelSize))
                    } else if mType == av1MetadataTypeMasteringDisplay, found.masteringDisplay == nil {
                        found.masteringDisplay = av1MasteringDisplay(body)
                    }
                }
            }
            offset = end
        }
        return found
    }

    static func scanAV1ConfigRecord(_ record: UnsafePointer<UInt8>, size: Int) -> Values {
        size > 4 && record[0] == 0x81 ? scanAV1(record + 4, size: size - 4) : .none
    }

    static func av1MasteringDisplay(_ body: UnsafeBufferPointer<UInt8>) -> Data? {
        guard body.count >= masteringDisplaySize else { return nil }
        func u16(_ at: Int) -> UInt32 { UInt32(body[at]) << 8 | UInt32(body[at + 1]) }
        func u32(_ at: Int) -> UInt64 { UInt64(u16(at)) << 16 | UInt64(u16(at + 2)) }
        func chrom(_ at: Int) -> UInt32 { (u16(at) * 50_000 + 32_768) >> 16 }
        var b: [UInt8] = []; b.reserveCapacity(masteringDisplaySize)
        for pair in [4, 8, 0, 12] { for v in [chrom(pair), chrom(pair + 2)] { b += [UInt8(v >> 8), UInt8(v & 0xFF)] } }
        for v in [(u32(16) * 10_000 + 128) >> 8, (u32(20) * 10_000 + 8_192) >> 14] {
            guard v <= UInt64(UInt32.max) else { return nil }
            b += [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        return Data(b)
    }

    private static func leb128(_ data: UnsafePointer<UInt8>, size: Int, offset: inout Int) -> Int? {
        var value: UInt64 = 0
        for i in 0..<8 {
            guard offset < size else { return nil }
            let byte = data[offset]; offset += 1
            value |= UInt64(byte & 0x7F) << (i * 7)
            if byte & 0x80 == 0 { return value <= UInt64(UInt32.max) ? Int(value) : nil }
        }
        return nil
    }

    static func masteringDisplay(_ m: AVMasteringDisplayMetadata) -> Data? {
        guard m.has_primaries != 0, m.has_luminance != 0 else { return nil }
        func units(_ q: AVRational, _ scale: Double, max: Double) -> Double? {
            guard q.den != 0 else { return nil }
            let v = (av_q2d(q) * scale).rounded()
            return v >= 0 && v <= max ? v : nil
        }
        let p = m.display_primaries
        var b: [UInt8] = []; b.reserveCapacity(masteringDisplaySize)
        for q in [p.1.0, p.1.1, p.2.0, p.2.1, p.0.0, p.0.1, m.white_point.0, m.white_point.1] {
            guard let v = units(q, 50_000, max: Double(UInt16.max)) else { return nil }
            let u = UInt16(v); b += [UInt8(u >> 8), UInt8(u & 0xFF)]
        }
        for q in [m.max_luminance, m.min_luminance] {
            guard let v = units(q, 10_000, max: Double(UInt32.max)) else { return nil }
            let u = UInt32(v); b += [UInt8(u >> 24), UInt8((u >> 16) & 0xFF), UInt8((u >> 8) & 0xFF), UInt8(u & 0xFF)]
        }
        return Data(b)
    }

    static func contentLightLevel(maxCLL: UInt32, maxFALL: UInt32) -> Data {
        let cll = UInt16(min(maxCLL, UInt32(UInt16.max))), fall = UInt16(min(maxFALL, UInt32(UInt16.max)))
        return Data([UInt8(cll >> 8), UInt8(cll & 0xFF), UInt8(fall >> 8), UInt8(fall & 0xFF)])
    }
}

/// AE#839: `alternative_transfer_characteristics` SEI (payloadType 147) for broadcast HLG.
enum AlternativeTransferSEI {
    static let payloadType = 147
    static let hlgTransfer: UInt8 = 18

    static func declaredTransferMayHideHLG(codecID: AVCodecID, primaries: AVColorPrimaries, transfer: AVColorTransferCharacteristic) -> Bool {
        guard codecID == AV_CODEC_ID_HEVC || codecID == AV_CODEC_ID_H264, primaries == AVCOL_PRI_BT2020 else { return false }
        switch transfer { case AVCOL_TRC_BT709, AVCOL_TRC_BT2020_10, AVCOL_TRC_BT2020_12, AVCOL_TRC_UNSPECIFIED: return true; default: return false }
    }

    static func preferredTransfer(in data: UnsafePointer<UInt8>, size: Int, codec: A53SEIParser.CodecKind, framing: A53SEIParser.NALFraming) -> UInt8? {
        var preferred: UInt8?
        A53SEIParser.forEachSEIRBSP(data, size, codec: codec, framing: framing) { rbsp in
            A53SEIParser.forEachSEIPayload(rbsp) { type, offset, payloadSize in
                guard type == payloadType, payloadSize >= 1 else { return false }
                preferred = rbsp[offset]; return true
            }
            return preferred != nil
        }
        return preferred
    }
}
