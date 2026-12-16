import AetherLibavcodec
import AetherLibavutil
import CoreVideo
import Foundation

/// Video picture format in FFmpeg's vocabulary for host stats panels (AE#658).
public struct VideoStreamFormat: Sendable, Equatable {
    public let pixelFormat: String?
    public let bitDepth: Int?
    public let colorPrimaries: String?
    public let transfer: String?
    public let matrix: String?
    public let range: String?
    public let profile: String?

    public init(pixelFormat: String?, bitDepth: Int?, colorPrimaries: String?, transfer: String?,
                matrix: String?, range: String?, profile: String?) {
        self.pixelFormat = pixelFormat
        self.bitDepth = bitDepth
        self.colorPrimaries = colorPrimaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
        self.profile = profile
    }

    init(pixelFormat: AVPixelFormat, declaredBitDepth: Int32, color: ColorDescription, codecID: AVCodecID, profile: Int32) {
        let pixName = pixelFormat == AV_PIX_FMT_NONE ? nil : av_get_pix_fmt_name(pixelFormat).map { String(cString: $0) }
        let resolvedDepth = ColorDescription.bitDepth(pixelFormat: pixelFormat.rawValue, bitsPerRawSample: declaredBitDepth)
        self.init(
            pixelFormat: pixName,
            bitDepth: resolvedDepth > 0 ? resolvedDepth : nil,
            colorPrimaries: color.primaries == AVCOL_PRI_UNSPECIFIED ? nil : av_color_primaries_name(color.primaries).map { String(cString: $0) },
            transfer: color.transfer == AVCOL_TRC_UNSPECIFIED ? nil : av_color_transfer_name(color.transfer).map { String(cString: $0) },
            matrix: color.matrix == AVCOL_SPC_UNSPECIFIED ? nil : av_color_space_name(color.matrix).map { String(cString: $0) },
            range: color.range == AVCOL_RANGE_UNSPECIFIED ? nil : av_color_range_name(color.range).map { String(cString: $0) },
            profile: Self.profileName(codecID: codecID, profile: profile))
    }

    init(codecpar: UnsafePointer<AVCodecParameters>) {
        self.init(
            pixelFormat: AVPixelFormat(rawValue: codecpar.pointee.format),
            declaredBitDepth: codecpar.pointee.bits_per_raw_sample,
            color: ColorDescription(codecpar: codecpar),
            codecID: codecpar.pointee.codec_id,
            profile: codecpar.pointee.profile)
    }

    static func profileName(codecID: AVCodecID, profile: Int32) -> String? {
        guard profile != AV_PROFILE_UNKNOWN else { return nil }
        return avcodec_profile_name(codecID, profile).map { String(cString: $0) }
    }

    public var colorPrimariesLabel: String? { colorPrimaries.map(Self.primariesLabel) }
    public var transferLabel: String? { transfer.map(Self.transferLabel) }
    public var matrixLabel: String? { matrix.map(Self.matrixLabel) }
    public var rangeLabel: String? { range.map(Self.rangeLabel) }

    static func primariesLabel(_ name: String) -> String {
        switch name {
        case "bt709": "BT.709"
        case "bt2020": "BT.2020"
        case "smpte432": "Display P3"
        case "smpte431": "DCI-P3"
        case "bt470bg": "BT.601 PAL"
        case "smpte170m": "BT.601 NTSC"
        case "bt470m": "BT.470 M"
        case "smpte240m": "SMPTE 240M"
        default: name
        }
    }

    static func transferLabel(_ name: String) -> String {
        switch name {
        case "bt709": "BT.709 (SDR)"
        case "smpte2084": "PQ (SMPTE ST 2084)"
        case "arib-std-b67": "HLG"
        case "smpte170m", "bt601": "BT.601 (SDR)"
        case "bt2020-10", "bt2020-12": "BT.2020 (SDR)"
        case "iec61966-2-1": "sRGB"
        case "linear": "Linear"
        default: name
        }
    }

    static func matrixLabel(_ name: String) -> String {
        switch name {
        case "bt709": "BT.709"
        case "bt2020nc": "BT.2020 NCL"
        case "bt2020c": "BT.2020 CL"
        case "bt470bg", "smpte170m": "BT.601"
        case "ictcp": "ICtCp"
        case "gbr": "RGB"
        default: name
        }
    }

    static func rangeLabel(_ name: String) -> String {
        switch name {
        case "tv": "Limited"
        case "pc": "Full"
        default: name
        }
    }
}

/// Software-decoded video picture format and active deinterlace graph (AE#658, AE#983).
public struct DecodedVideoFormat: Sendable, Equatable {
    public let frame: VideoStreamFormat
    public let pixelBufferFormat: String
    public let deinterlace: VideoDeinterlace?

    public init(frame: VideoStreamFormat, pixelBufferFormat: String, deinterlace: VideoDeinterlace? = nil) {
        self.frame = frame
        self.pixelBufferFormat = pixelBufferFormat
        self.deinterlace = deinterlace
    }

    public var pixelBufferLabel: String {
        switch pixelBufferFormat {
        case "420v": "NV12 (420v)"
        case "420f": "NV12 full range (420f)"
        case "x420": "P010 (x420)"
        case "xf20": "P010 full range (xf20)"
        default: pixelBufferFormat
        }
    }

    static func libavPixelFormat(forPixelBufferType type: OSType) -> AVPixelFormat {
        switch type {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: AV_PIX_FMT_NV12
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: AV_PIX_FMT_P010LE
        default: AV_PIX_FMT_NONE
        }
    }

    static func fourCC(_ type: OSType) -> String {
        let bytes = [UInt8((type >> 24) & 0xFF), UInt8((type >> 16) & 0xFF),
                     UInt8((type >> 8) & 0xFF), UInt8(type & 0xFF)]
        return bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F })
            ? String(decoding: bytes, as: UTF8.self) : "0x" + String(type, radix: 16)
    }
}

/// Source picture scan mode resolved from routing evidence (AE#983).
public enum VideoScan: Sendable, Equatable {
    case unknown
    case progressive
    case interlaced(VideoFieldOrder)

    public var isInterlaced: Bool {
        if case .interlaced = self { return true }
        return false
    }

    static func resolve(
        codecID: AVCodecID, fieldOrder: AVFieldOrder,
        spsIndicatesInterlaced: Bool, frameSampleRefutesInterlace: Bool = false
    ) -> VideoScan {
        if frameSampleRefutesInterlace { return .progressive }
        switch fieldOrder {
        case AV_FIELD_PROGRESSIVE: return .progressive
        case AV_FIELD_TT, AV_FIELD_BT: return .interlaced(.topFieldFirst)
        case AV_FIELD_BB, AV_FIELD_TB: return .interlaced(.bottomFieldFirst)
        default: break
        }
        if spsIndicatesInterlaced { return .interlaced(.unknown) }
        switch codecID {
        case AV_CODEC_ID_AV1, AV_CODEC_ID_VP9, AV_CODEC_ID_VP8: return .progressive
        default: return .unknown
        }
    }
}

/// Displayed field order for interlaced video.
public enum VideoFieldOrder: String, Sendable, Equatable {
    case topFieldFirst
    case bottomFieldFirst
    case unknown
}

/// Active deinterlace filter graph in the software decoder path (AE#983, #853, AE#1108).
public struct VideoDeinterlace: Sendable, Equatable {
    public let filter: String
    public let isHardware: Bool
    public let fieldRate: DeinterlaceFieldRate
    public let inverseTelecine: Bool
    public let inverseTelecineIsHardware: Bool

    public init(filter: String, isHardware: Bool, fieldRate: DeinterlaceFieldRate,
                inverseTelecine: Bool = false, inverseTelecineIsHardware: Bool = false) {
        self.filter = filter
        self.isHardware = isHardware
        self.fieldRate = fieldRate
        self.inverseTelecine = inverseTelecine
        self.inverseTelecineIsHardware = inverseTelecine && isHardware && inverseTelecineIsHardware
    }

    public var outputFramesPerSourceFrame: Int { fieldRate == .field ? 2 : 1 }
    public var outputFrameRateFactor: Double { inverseTelecine ? 0.8 : Double(outputFramesPerSourceFrame) }
}
