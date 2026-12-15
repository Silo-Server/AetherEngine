import AetherLibavcodec
import AetherLibavutil

/// Pure codec-and-field-order routing decisions extracted from `AetherEngine.load`.
enum VideoRoutingPolicy {
    static let interlacedFieldOrders: Set<AVFieldOrder> = [AV_FIELD_TT, AV_FIELD_BB, AV_FIELD_TB, AV_FIELD_BT]
    #if os(tvOS)
    static let nativeRendersNon420H264 = false
    #else
    static let nativeRendersNon420H264 = true
    #endif

    static func hevcDolbyVisionHasIPTBase(_ dvProfile: Int?) -> Bool { dvProfile == 5 || dvProfile == 20 }

    static func dualLayerRouteIsWanted(
        codecID: AVCodecID, dvProfile: Int?, dolbyVisionHandling: DolbyVisionHandling,
        preferDualLayerDolbyVision: Bool, canHardwareDecode: (() -> Bool)?
    ) -> Bool {
        codecID == AV_CODEC_ID_HEVC && dvProfile == 7 && preferDualLayerDolbyVision
            && DualLayerRouteDecision.isBuiltIn && dolbyVisionHandling == .automatic && (canHardwareDecode?() ?? true)
    }

    static func requiresSoftwarePath(
        codecID: AVCodecID, fieldOrder: AVFieldOrder, av1Available: @autoclosure () -> Bool,
        spsIndicatesInterlaced: Bool = false, stereo3DType: AVStereo3DType? = nil, dvProfile: Int? = nil,
        dolbyVisionHandling: DolbyVisionHandling = .automatic, preferDualLayerDolbyVision: Bool = false,
        canHardwareDecode: (() -> Bool)? = nil, elType: String? = nil
    ) -> Bool {
        if codecID == AV_CODEC_ID_HEVC, dvProfile == 7 {
            return elType == "FEL" && dualLayerRouteIsWanted(
                codecID: codecID, dvProfile: dvProfile, dolbyVisionHandling: dolbyVisionHandling,
                preferDualLayerDolbyVision: preferDualLayerDolbyVision, canHardwareDecode: canHardwareDecode)
        }
        switch codecID {
        case AV_CODEC_ID_NONE, AV_CODEC_ID_HEVC: return false
        case AV_CODEC_ID_AV1: return !av1Available()
        case AV_CODEC_ID_H264:
            return routesSoftwareForMultiviewCarriage(codecID: codecID, stereo3DType: stereo3DType)
                || routesSoftwareForDeclaredInterlace(codecID: codecID, fieldOrder: fieldOrder, spsIndicatesInterlaced: spsIndicatesInterlaced)
        default: return true
        }
    }

    static func routesSoftwareForMultiviewCarriage(codecID: AVCodecID, stereo3DType: AVStereo3DType?) -> Bool {
        codecID == AV_CODEC_ID_H264 && stereo3DType == AV_STEREO3D_FRAMESEQUENCE
    }

    static func routesSoftwareForDeclaredInterlace(codecID: AVCodecID, fieldOrder: AVFieldOrder, spsIndicatesInterlaced: Bool) -> Bool {
        codecID == AV_CODEC_ID_H264 && (interlacedFieldOrders.contains(fieldOrder) || (fieldOrder == AV_FIELD_UNKNOWN && spsIndicatesInterlaced))
    }

    static func declaredInterlaceYieldsToAirPlayReceiver(declaredInterlaceRoutesSoftware: Bool, airPlayVideoReceiver: Bool) -> Bool {
        declaredInterlaceRoutesSoftware && airPlayVideoReceiver
    }

    static func requiresDeinterlaceWarmup(codecID: AVCodecID, fieldOrder: AVFieldOrder, spsIndicatesInterlaced: Bool = false) -> Bool {
        if interlacedFieldOrders.contains(fieldOrder) { return true }
        switch codecID {
        case AV_CODEC_ID_H264: return fieldOrder == AV_FIELD_UNKNOWN && spsIndicatesInterlaced
        case AV_CODEC_ID_MPEG4, AV_CODEC_ID_MPEG2VIDEO, AV_CODEC_ID_VC1: return fieldOrder != AV_FIELD_PROGRESSIVE
        default: return false
        }
    }

    static func spsIndicatesInterlaced(codecParameters: UnsafePointer<AVCodecParameters>) -> Bool {
        let p = codecParameters.pointee
        guard p.codec_id == AV_CODEC_ID_H264, p.field_order == AV_FIELD_UNKNOWN,
              let ed = p.extradata, p.extradata_size > 0 else { return false }
        return spsIndicatesInterlaced(extradata: Array(UnsafeBufferPointer(start: ed, count: Int(p.extradata_size))))
    }

    static func spsIndicatesInterlaced(extradata: [UInt8]) -> Bool {
        H264SPS.spsNAL(fromExtradata: extradata).map { H264SPS.frameMbsOnly(fromNAL: $0) == false } ?? false
    }

    static func forcesSoftwareForUndecodableFormat(
        codecID: AVCodecID, dvProfile: Int?, h264Profile: Int32 = AV_PROFILE_UNKNOWN, pixelFormat: Int32 = -1,
        nativeRendersNon420H264: Bool = VideoRoutingPolicy.nativeRendersNon420H264, canHardwareDecode: () -> Bool
    ) -> Bool {
        switch codecID {
        case AV_CODEC_ID_HEVC where hevcDolbyVisionHasIPTBase(dvProfile): false
        case AV_CODEC_ID_H264 where routesH264AheadOfProbe(profile: h264Profile, pixelFormat: pixelFormat, nativeRendersNon420H264: nativeRendersNon420H264): true
        case AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_AV1: !canHardwareDecode()
        default: false
        }
    }

    static func routesH264AheadOfProbe(profile: Int32, pixelFormat: Int32 = -1, nativeRendersNon420H264: Bool = VideoRoutingPolicy.nativeRendersNon420H264) -> Bool {
        !nativeRendersNon420H264 && h264ChromaIsNot420(profile: profile, pixelFormat: pixelFormat)
    }

    static func h264ChromaIsNot420(profile: Int32, pixelFormat: Int32 = -1) -> Bool {
        if pixelFormat >= 0, let d = av_pix_fmt_desc_get(AVPixelFormat(rawValue: pixelFormat)) {
            return d.pointee.nb_components >= 3 && (d.pointee.log2_chroma_w != 1 || d.pointee.log2_chroma_h != 1)
        }
        guard profile >= 0 else { return false }
        switch profile & ~0x800 { case 122, 244, 44: return true; default: return false }
    }

    static func consultsUndecodableFormatGate(codecID: AVCodecID, isLive: Bool) -> Bool { !isLive || codecID == AV_CODEC_ID_AV1 }
    static func usesHardwareAV1(hardwareDecodeSupported: Bool, isTVOS: Bool, allowedOnTVOS: Bool) -> Bool { hardwareDecodeSupported && (!isTVOS || allowedOnTVOS) }
    static func usesSoftwarePath(routedSoftware: Bool, preferred: DecodePath) -> Bool { preferred == .software || routedSoftware }

    static func av1FitsHardwareDecoder(av1C: [UInt8]?, codecparProfile: Int32) -> Bool {
        if let av1C, av1C.count >= 4, av1C[0] & 0x80 != 0 { return av1C[1] >> 5 == 0 }
        return codecparProfile <= 0
    }

    static func promotesForwardOnlySourceToSequential(
        isSourceSeekable: Bool, isLive: Bool, declaredSequential: Bool, isCustomSource: Bool,
        routedSoftware: Bool, preferred: DecodePath, containerDurationSeconds: Double
    ) -> Bool {
        !isSourceSeekable && !isLive && !declaredSequential && !isCustomSource && !routedSoftware
            && preferred == .automatic && containerDurationSeconds.isFinite && containerDurationSeconds > 0
    }

    static func softwarePathCannotRepresent(codecID: AVCodecID, dvProfile: Int?, dvBlCompatID: Int?, presentsDolbyVisionBaseLayer: Bool = false) -> Bool {
        if presentsDolbyVisionBaseLayer { return false }
        switch codecID {
        case AV_CODEC_ID_HEVC: return hevcDolbyVisionHasIPTBase(dvProfile)
        case AV_CODEC_ID_AV1: return dvProfile == 10 && dvBlCompatID == 0
        default: return false
        }
    }

    static func dolbyVisionBaseLayerIsPresentable(
        codecID: AVCodecID, dvProfile: Int?, dvBlCompatID: Int?,
        colorTransfer: AVColorTransferCharacteristic, colorMatrix: AVColorSpace
    ) -> Bool {
        guard let dvProfile else { return false }
        switch codecID {
        case AV_CODEC_ID_HEVC:
            switch dvProfile {
            case 7, 8: return true
            case 5: return vuiDeclaresYCbCrHDRBase(colorTransfer: colorTransfer, colorMatrix: colorMatrix)
            default: return false
            }
        case AV_CODEC_ID_AV1:
            guard dvProfile == 10 else { return false }
            return (dvBlCompatID != nil && dvBlCompatID != 0) || vuiDeclaresYCbCrHDRBase(colorTransfer: colorTransfer, colorMatrix: colorMatrix)
        default: return false
        }
    }

    static func vuiDeclaresYCbCrHDRBase(colorTransfer: AVColorTransferCharacteristic, colorMatrix: AVColorSpace) -> Bool {
        (colorTransfer == AVCOL_TRC_SMPTE2084 || colorTransfer == AVCOL_TRC_ARIB_STD_B67)
            && (colorMatrix == AVCOL_SPC_BT2020_NCL || colorMatrix == AVCOL_SPC_BT2020_CL)
    }

    static func dolbyVisionHandlingLogLine(option: DolbyVisionHandling, routedProfile: Int?, blCompatID: Int?, presentsBaseLayer: Bool) -> String? {
        let source = routedProfile.map { "DV Profile \($0)" } ?? "DV source without a profile record"
        switch option.resolved(forDolbyVisionProfile: routedProfile) {
        case .baseLayerOnly:
            let res = option == .baseLayerOnly ? "" : " resolved to baseLayerOnly"
            if presentsBaseLayer {
                return "[AetherEngine] dolbyVisionHandling=\(option.rawValue)\(res): \(source) presents its base layer; the format clamp and the criteria request leave Dolby Vision unclaimed"
            }
            let reason = (blCompatID == 0 || blCompatID == nil) ? "(IPT-PQ-c2, VUI unspecified)" : "(not an HEVC / AV1 YCbCr HDR base)"
            return "[AetherEngine] dolbyVisionHandling=\(option.rawValue)\(res) ignored: \(source) compat=\(blCompatID ?? 0) has no base layer to present \(reason); keeping the Dolby Vision route"
        case .automatic, .baseLayerOnlyForProfile7:
            return option == .automatic ? nil : "[AetherEngine] dolbyVisionHandling=\(option.rawValue) resolved to automatic: \(source) keeps its Dolby Vision route"
        }
    }

    static func presentsDolbyVisionBaseLayer(
        handling: DolbyVisionHandling, codecID: AVCodecID, dvProfile: Int?, dvBlCompatID: Int?,
        colorTransfer: AVColorTransferCharacteristic, colorMatrix: AVColorSpace
    ) -> Bool {
        handling == .baseLayerOnly && dolbyVisionBaseLayerIsPresentable(
            codecID: codecID, dvProfile: dvProfile, dvBlCompatID: dvBlCompatID, colorTransfer: colorTransfer, colorMatrix: colorMatrix)
    }
}
