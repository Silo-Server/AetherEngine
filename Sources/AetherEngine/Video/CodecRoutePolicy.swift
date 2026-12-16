import Foundation
import AetherLibavcodec
import AetherLibavutil

extension HLSVideoEngine {

    /// Dolby Vision profile + base-layer compatibility classification (ETSI TS 103 572).
    enum DVVariant {
        case none, profile5, profile20, profile81, profile84, profile7, profile82
        case av1Profile10, av1Profile101, av1Profile104, av1Profile102, unknown
    }

    struct CodecRoute {
        let codecTagOverride: String?
        let videoRange: HLSVideoRange
        let primaryCodecs: String
        let supplementalCodecs: String?
        let doviConfig: MP4SegmentMuxer.DoviConfigPolicy
        let convertP7ToProfile81: Bool
        let dvVariant: DVVariant

        init(
            codecTagOverride: String?, videoRange: HLSVideoRange, primaryCodecs: String,
            supplementalCodecs: String? = nil, doviConfig: MP4SegmentMuxer.DoviConfigPolicy = .keep,
            convertP7ToProfile81: Bool = false, dvVariant: DVVariant
        ) {
            self.codecTagOverride = codecTagOverride; self.videoRange = videoRange
            self.primaryCodecs = primaryCodecs; self.supplementalCodecs = supplementalCodecs
            self.doviConfig = doviConfig; self.convertP7ToProfile81 = convertP7ToProfile81
            self.dvVariant = dvVariant
        }
    }

    /// AE#674: cap declared HEVC master CODECS level at 5.1 (153); Apple TV refuses 5.2 (156) with -11848/-15517.
    static let maxDeclaredHEVCLevel = 153

    private func doviConfigRecord(from codecpar: UnsafePointer<AVCodecParameters>) -> AVDOVIDecoderConfigurationRecord? {
        let count = Int(codecpar.pointee.nb_coded_side_data)
        guard count > 0, let sideData = codecpar.pointee.coded_side_data else { return nil }
        for i in 0..<count {
            let item = sideData.advanced(by: i).pointee
            guard item.type == AV_PKT_DATA_DOVI_CONF, let raw = item.data, item.size >= 8 else { continue }
            return raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { $0.pointee }
        }
        return nil
    }

    private func classifyDVVariant(_ record: AVDOVIDecoderConfigurationRecord?, codecID: AVCodecID) -> DVVariant {
        guard let r = record else { return .none }
        let profile = Int(r.dv_profile), compat = Int(r.dv_bl_signal_compatibility_id)
        if codecID == AV_CODEC_ID_HEVC {
            switch profile {
            case 5: return .profile5
            case 20: return .profile20
            case 7: return .profile7
            case 8:
                switch compat {
                case 2: return .profile82
                case 4: return .profile84
                default: return .profile81   // includes compat=1 and malformed P8.6
                }
            default: return .unknown
            }
        }
        if codecID == AV_CODEC_ID_AV1, profile == 10 {
            switch compat {
            case 1: return .av1Profile101
            case 2: return .av1Profile102
            case 4: return .av1Profile104
            default: return .av1Profile10
            }
        }
        return .unknown
    }

    private func manifestVideoRange(_ codecpar: UnsafePointer<AVCodecParameters>) -> HLSVideoRange {
        switch codecpar.pointee.color_trc {
        case AVCOL_TRC_SMPTE2084: return .pq
        case AVCOL_TRC_ARIB_STD_B67: return .hlg
        default: return .sdr
        }
    }

    /// RFC 6381 HEVC CODECS string from an `hvcC` record (AE#187, AE#674).
    static func hevcCodecsString(fromConfigRecord hvcC: [UInt8], sampleEntry: String = "hvc1") -> String? {
        guard hvcC.count >= 13, hvcC[0] == 1 else { return nil }
        let b1 = hvcC[1], profileSpace = (b1 >> 6) & 0x3, tierFlag = (b1 >> 5) & 0x1, profileIDC = b1 & 0x1F
        let compat = (UInt32(hvcC[2]) << 24) | (UInt32(hvcC[3]) << 16) | (UInt32(hvcC[4]) << 8) | UInt32(hvcC[5])
        let spacePrefix: String
        switch profileSpace {
        case 1: spacePrefix = "A"
        case 2: spacePrefix = "B"
        case 3: spacePrefix = "C"
        default: spacePrefix = ""
        }
        var reversedCompat: UInt32 = 0
        for i in 0..<32 where (compat >> (31 - i)) & 1 == 1 { reversedCompat |= 1 << i }
        var constraints = Array(hvcC[6..<12])
        while constraints.last == 0 { constraints.removeLast() }
        let tier = tierFlag == 1 ? "H" : "L"
        var s = "\(sampleEntry).\(spacePrefix)\(profileIDC).\(String(reversedCompat, radix: 16)).\(tier)\(min(Int(hvcC[12]), maxDeclaredHEVCLevel))"
        if !constraints.isEmpty { s += "." + constraints.map { String(format: "%02x", $0) }.joined(separator: ".") }
        return s
    }

    static func hevcCodecsString(fromAnnexBExtradata extradata: [UInt8], sampleEntry: String = "hvc1") -> String? {
        guard let sps = VideoConfigRecord.splitAnnexBNALs(extradata)
            .first(where: { $0.count > 2 && (($0[0] >> 1) & 0x3F) == 33 }) else { return nil }
        let rbsp = H264SPS.unescape(Array(sps.dropFirst(2)))
        guard rbsp.count >= 13 else { return nil }
        return hevcCodecsString(fromConfigRecord: [1] + Array(rbsp[1...12]), sampleEntry: sampleEntry)
    }

    static func avcCodecsString(fromConfigRecord avcC: [UInt8]) -> String? {
        guard avcC.count >= 4, avcC[0] == 1 else { return nil }
        return String(format: "avc1.%02X%02X%02X", avcC[1], avcC[2], avcC[3])
    }

    static func avcCodecsString(fromSPSNAL sps: [UInt8]) -> String? {
        guard sps.count >= 4, (sps[0] & 0x1F) == 7 else { return nil }
        return String(format: "avc1.%02X%02X%02X", sps[1], sps[2], sps[3])
    }

    static func avcCodecsString(profile: Int32, level: Int32) -> String {
        let raw = profile > 0 ? Int(profile) : 100, safeLevel = level > 0 ? Int(level) : 40
        var compatibility = 0
        if raw & 0x200 != 0 { compatibility |= 0x40 }   // AV_PROFILE_H264_CONSTRAINED -> constraint_set1
        if raw & 0x800 != 0 { compatibility |= 0x10 }   // AV_PROFILE_H264_INTRA -> constraint_set3
        return String(format: "avc1.%02X%02X%02X", raw & 0xFF, compatibility, safeLevel)
    }

    private func avcCodecs(codecpar: UnsafePointer<AVCodecParameters>) -> String {
        if let ed = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 {
            let bytes = Array(UnsafeBufferPointer(start: ed, count: Int(codecpar.pointee.extradata_size)))
            if let derived = Self.avcCodecsString(fromConfigRecord: bytes) { return derived }
            if let sps = H264SPS.spsNAL(fromExtradata: bytes), let derived = Self.avcCodecsString(fromSPSNAL: sps) {
                return derived
            }
        }
        return Self.avcCodecsString(profile: codecpar.pointee.profile, level: codecpar.pointee.level)
    }

    private func plainHEVCCodecs(codecpar: UnsafePointer<AVCodecParameters>, fallbackLevel hevcLevel: Int) -> String {
        if let ed = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 {
            let bytes = Array(UnsafeBufferPointer(start: ed, count: Int(codecpar.pointee.extradata_size)))
            if let derived = Self.hevcCodecsString(fromConfigRecord: bytes)
                ?? Self.hevcCodecsString(fromAnnexBExtradata: bytes) { return derived }
        }
        return "hvc1.2.4.L\(hevcLevel)"
    }

    private func forcedProfile5Route(
        profileLabel: String, dvLevelStr: String, convertP7: Bool, dvVariant: DVVariant
    ) -> CodecRoute? {
        guard !effectiveDvMode && forceDolbyVisionOnNonDVDisplay else { return nil }
        if forcedDolbyVisionYieldsToHDR10Plus {
            EngineLog.emitLazy("[HLSVideoEngine] Sodalite#245: HEVC DV Profile \(profileLabel) carries HDR10+ and the host prefers it; keeping the native route instead of the AE#455 Profile 5 packaging", category: .session)
            return nil
        }
        EngineLog.emitLazy("[HLSVideoEngine] AE#455: serving HEVC DV Profile \(profileLabel) as Profile 5 (dvh1 sample entry, dvcC profile=5 compat=0, CODECS=dvh1.05.\(dvLevelStr)) so AVPlayer composes the RPU on a display without Dolby Vision", category: .session)
        return CodecRoute(codecTagOverride: "dvh1", videoRange: .pq, primaryCodecs: "dvh1.05.\(dvLevelStr)",
                          doviConfig: .rewriteToProfile5, convertP7ToProfile81: convertP7, dvVariant: dvVariant)
    }

    func resolveCodecRoute(codecpar: UnsafePointer<AVCodecParameters>, stereoMultiview: Bool = false) throws -> CodecRoute {
        switch codecpar.pointee.codec_id {
        case AV_CODEC_ID_H264:
            let hasDV = doviConfigRecord(from: codecpar) != nil
            if hasDV {
                EngineLog.emitLazy("[HLSVideoEngine] AVC+DV (Profile 9) detected; no Apple AVC+DV decoder, playing Rec.709 base as plain avc1 (DV config stripped)", category: .session)
            }
            return CodecRoute(codecTagOverride: "avc1", videoRange: manifestVideoRange(codecpar),
                              primaryCodecs: avcCodecs(codecpar: codecpar), doviConfig: hasDV ? .strip : .keep, dvVariant: .none)
        case AV_CODEC_ID_AV1:
            return try resolveAV1CodecRoute(codecpar: codecpar)
        default:
            return try resolveHEVCCodecRoute(codecpar: codecpar, stereoMultiview: stereoMultiview)
        }
    }

    private func resolveAV1CodecRoute(codecpar: UnsafePointer<AVCodecParameters>) throws -> CodecRoute {
        let sourceRecord = doviConfigRecord(from: codecpar)
        let presentsBaseLayer = sourceRecord.map { r in
            VideoRoutingPolicy.presentsDolbyVisionBaseLayer(
                handling: dolbyVisionHandling, codecID: AV_CODEC_ID_AV1,
                dvProfile: Int(r.dv_profile), dvBlCompatID: Int(r.dv_bl_signal_compatibility_id),
                colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space)
        } ?? false
        if presentsBaseLayer, let r = sourceRecord {
            EngineLog.emitLazy("[HLSVideoEngine] AV1 DV Profile \(r.dv_profile) compat=\(r.dv_bl_signal_compatibility_id): presenting the base layer only (dolbyVisionHandling=baseLayerOnly), plain av01, dvcC stripped, no SUPPLEMENTAL-CODECS", category: .session)
        }
        let dvRecord = (effectiveDvMode && !presentsBaseLayer) ? sourceRecord : nil
        let dvVariant = classifyDVVariant(dvRecord, codecID: AV_CODEC_ID_AV1)
        let av1Profile = (0...2).contains(Int(codecpar.pointee.profile)) ? Int(codecpar.pointee.profile) : 0
        let av1Level = (0...23).contains(Int(codecpar.pointee.level)) ? Int(codecpar.pointee.level) : 8
        let bitDepthRaw = Int(codecpar.pointee.bits_per_raw_sample)
        let dvLevelStr = String(format: "%02d", Int(dvRecord?.dv_level ?? 0) > 0 ? Int(dvRecord!.dv_level) : 6)

        switch dvVariant {
        case .av1Profile10:
            return CodecRoute(codecTagOverride: "dav1", videoRange: .pq, primaryCodecs: "dav1.10.\(dvLevelStr)", dvVariant: dvVariant)
        case .av1Profile101:
            let primary = String(format: "av01.%d.%02dM.%02d.0.111.09.16.09.0", av1Profile, av1Level, bitDepthRaw > 0 ? bitDepthRaw : 10)
            return CodecRoute(codecTagOverride: "av01", videoRange: .pq, primaryCodecs: primary,
                              supplementalCodecs: "dav1.10.\(dvLevelStr)/db1p", dvVariant: dvVariant)
        case .av1Profile104:
            let primary = String(format: "av01.%d.%02dM.%02d.0.111.09.18.09.0", av1Profile, av1Level, bitDepthRaw > 0 ? bitDepthRaw : 10)
            return CodecRoute(codecTagOverride: "av01", videoRange: .hlg, primaryCodecs: primary,
                              supplementalCodecs: "dav1.10.\(dvLevelStr)/db4h", dvVariant: dvVariant)
        case .unknown:
            throw HLSVideoEngineError.unsupportedDVProfile(profile: Int(dvRecord?.dv_profile ?? 0),
                                                           compatID: Int(dvRecord?.dv_bl_signal_compatibility_id ?? 0))
        case .none, .av1Profile102:
            if dvVariant == .av1Profile102 {
                EngineLog.emitLazy("[HLSVideoEngine] AV1 DV Profile 10.2 (SDR base) detected; not DV-routable, playing Rec.709 base as plain av01 (DV config stripped)", category: .session)
            }
            let trc = codecpar.pointee.color_trc
            let (videoRange, cp, tc, mc, defaultBD): (HLSVideoRange, Int, Int, Int, Int) =
                trc == AVCOL_TRC_ARIB_STD_B67 ? (.hlg, 9, 18, 9, 10)
                : trc == AVCOL_TRC_SMPTE2084 ? (.pq, 9, 16, 9, 10)
                : (.sdr, 1, 1, 1, 8)
            let primary = String(format: "av01.%d.%02dM.%02d.0.111.%02d.%02d.%02d.0",
                                 av1Profile, av1Level, bitDepthRaw > 0 ? bitDepthRaw : defaultBD, cp, tc, mc)
            return CodecRoute(codecTagOverride: "av01", videoRange: videoRange, primaryCodecs: primary,
                              doviConfig: (dvVariant == .av1Profile102 || presentsBaseLayer) ? .strip : .keep,
                              dvVariant: presentsBaseLayer ? classifyDVVariant(sourceRecord, codecID: AV_CODEC_ID_AV1) : dvVariant)
        case .profile5, .profile20, .profile81, .profile84, .profile7, .profile82:
            throw HLSVideoEngineError.unsupportedDVProfile(profile: -1, compatID: -1)
        }
    }

    private func resolveHEVCCodecRoute(codecpar: UnsafePointer<AVCodecParameters>, stereoMultiview: Bool) throws -> CodecRoute {
        let sourceDVRecord = doviConfigRecord(from: codecpar)
        var dvRecord = sourceDVRecord
        if let corrected = DolbyVisionRecordAudit.correctedProfile(
            record: sourceDVRecord.map { Int($0.dv_profile) }, rpu: dolbyVisionRPUProfile) {
            dvRecord?.dv_profile = UInt8(corrected)
            EngineLog.emitLazy("[HLSVideoEngine] AE#532: DV Profile 5 record contradicted by its own RPU (RPU reads profile \(corrected)); serving it as Profile \(corrected), not as Profile 5. A Profile 5 RPU cannot carry a residual or an NLQ", category: .session)
        }
        let dvVariant = classifyDVVariant(dvRecord, codecID: AV_CODEC_ID_HEVC)

        if let r = sourceDVRecord {
            EngineLog.emitLazy("[HLSVideoEngine] DV source: profile=\(r.dv_profile) compat=\(r.dv_bl_signal_compatibility_id) level=\(r.dv_level) rpu=\(r.rpu_present_flag) el=\(r.el_present_flag) bl=\(r.bl_present_flag) color_primaries=\(codecpar.pointee.color_primaries.rawValue) color_trc=\(codecpar.pointee.color_trc.rawValue) color_space=\(codecpar.pointee.color_space.rawValue)", category: .session)
        }

        let dvLevelStr = String(format: "%02d", Int(dvRecord?.dv_level ?? 0) > 0 ? Int(dvRecord!.dv_level) : 6)
        let hevcLevelRaw = Int(codecpar.pointee.level)
        let hevcLevel = hevcLevelRaw > 0 ? min(hevcLevelRaw, Self.maxDeclaredHEVCLevel) : 150

        if let r = dvRecord {
            let recordProfile = Int(r.dv_profile), recordCompat = Int(r.dv_bl_signal_compatibility_id)
            if dvVariant == .profile5, dolbyVisionHandling == .automatic,
               VideoRoutingPolicy.vuiDeclaresYCbCrHDRBase(colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space) {
                EngineLog.emitLazy("[HLSVideoEngine] DV Profile 5 record over a BT.2020 YCbCr VUI (trc=\(codecpar.pointee.color_trc.rawValue) matrix=\(codecpar.pointee.color_space.rawValue)); a genuine Profile 5 leaves both unspecified. If the picture is green / violet the record is wrong and the base layer is HDR10: LoadOptions.dolbyVisionHandling = .baseLayerOnly presents it as such", category: .session)
            }
            if VideoRoutingPolicy.presentsDolbyVisionBaseLayer(
                handling: dolbyVisionHandling, codecID: AV_CODEC_ID_HEVC,
                dvProfile: recordProfile, dvBlCompatID: recordCompat,
                colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space) {
                let baseRange: HLSVideoRange
                switch dvVariant {
                case .profile84: baseRange = .hlg
                case .profile81, .profile7: baseRange = .pq
                default: baseRange = manifestVideoRange(codecpar)
                }
                EngineLog.emitLazy("[HLSVideoEngine] DV Profile \(recordProfile) compat=\(recordCompat): presenting the \(baseRange.rawValue) base layer only (dolbyVisionHandling=baseLayerOnly), plain hvc1, dvcC stripped, no SUPPLEMENTAL-CODECS" + (dvVariant == .profile7 ? ", no P7 -> P8.1 conversion" : ""), category: .session)
                return CodecRoute(codecTagOverride: "hvc1", videoRange: baseRange,
                                  primaryCodecs: plainHEVCCodecs(codecpar: codecpar, fallbackLevel: hevcLevel),
                                  doviConfig: .strip, dvVariant: dvVariant)
            }
        }

        switch dvVariant {
        case .profile5:
            return CodecRoute(codecTagOverride: "dvh1", videoRange: .pq, primaryCodecs: "dvh1.05.\(dvLevelStr)", dvVariant: dvVariant)
        case .profile20:
            if stereoMultiview {
                return CodecRoute(codecTagOverride: "dvh1", videoRange: .pq, primaryCodecs: "dvh1.20.\(dvLevelStr)", dvVariant: dvVariant)
            }
            // VT refuses a Profile 5 record declaring version 3.0 (-12910 on macOS 27); rewrite to 1.0.
            EngineLog.emitLazy("[HLSVideoEngine] DV Profile 20 (MV-HEVC) in 2D: serving the base view as Profile 5 (dvh1, dvcC profile=5 version=1.0, CODECS=dvh1.05.\(dvLevelStr)), second view skipped", category: .session)
            return CodecRoute(codecTagOverride: "dvh1", videoRange: .pq, primaryCodecs: "dvh1.05.\(dvLevelStr)",
                              doviConfig: .rewriteToProfile5, dvVariant: dvVariant)
        case .profile81:
            if let forced = forcedProfile5Route(profileLabel: "8.1", dvLevelStr: dvLevelStr, convertP7: false, dvVariant: dvVariant) {
                return forced
            }
            let compat = Int(dvRecord?.dv_bl_signal_compatibility_id ?? 1)
            let needsCompatRewrite = compat != 1
            if needsCompatRewrite {
                EngineLog.emitLazy("[HLSVideoEngine] HEVC DV Profile 8 with invalid compat=\(compat) (\"P8.6\"); normalizing container dvcC to P8.1 (compat=1)", category: .session)
            }
            return CodecRoute(codecTagOverride: "hvc1", videoRange: .pq,
                              primaryCodecs: plainHEVCCodecs(codecpar: codecpar, fallbackLevel: hevcLevel),
                              supplementalCodecs: "dvh1.08.\(dvLevelStr)/db1p",
                              doviConfig: needsCompatRewrite ? .rewriteToProfile81 : .keep, dvVariant: dvVariant)
        case .profile84:
            return CodecRoute(codecTagOverride: "hvc1", videoRange: .hlg,
                              primaryCodecs: plainHEVCCodecs(codecpar: codecpar, fallbackLevel: hevcLevel),
                              supplementalCodecs: "dvh1.08.\(dvLevelStr)/db4h", dvVariant: dvVariant)
        case .profile7:
            if let forced = forcedProfile5Route(profileLabel: "7 (converted to 8.1)", dvLevelStr: dvLevelStr, convertP7: true, dvVariant: dvVariant) {
                return forced
            }
            return CodecRoute(codecTagOverride: "hvc1", videoRange: .pq,
                              primaryCodecs: plainHEVCCodecs(codecpar: codecpar, fallbackLevel: hevcLevel),
                              supplementalCodecs: "dvh1.08.\(dvLevelStr)/db1p",
                              doviConfig: .rewriteToProfile81, convertP7ToProfile81: true, dvVariant: dvVariant)
        case .unknown:
            throw HLSVideoEngineError.unsupportedDVProfile(profile: Int(dvRecord?.dv_profile ?? 0),
                                                           compatID: Int(dvRecord?.dv_bl_signal_compatibility_id ?? 0))
        case .none, .profile82:
            if dvVariant == .profile82 {
                EngineLog.emitLazy("[HLSVideoEngine] HEVC DV Profile 8.2 (SDR base) detected; not DV-routable, playing Rec.709 base as plain hvc1 (DV config stripped)", category: .session)
            }
            return CodecRoute(codecTagOverride: "hvc1", videoRange: manifestVideoRange(codecpar),
                              primaryCodecs: plainHEVCCodecs(codecpar: codecpar, fallbackLevel: hevcLevel),
                              doviConfig: dvVariant == .profile82 ? .strip : .keep, dvVariant: dvVariant)
        case .av1Profile10, .av1Profile101, .av1Profile104, .av1Profile102:
            throw HLSVideoEngineError.unsupportedDVProfile(profile: -1, compatID: -1)
        }
    }
}
