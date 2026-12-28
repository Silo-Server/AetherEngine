import Foundation
import CoreMedia
import CoreVideo
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// Builds the codec-specific Core Media description consumed by `HardwareVideoDecoder`.
enum VideoToolboxVideoFormat {
    struct Configuration { let codecName: String, codecType: CMVideoCodecType, extensions: NSDictionary, bitDepth: Int }

    struct VP9Configuration: Equatable {
        let profile: UInt8, level: UInt8, bitDepth: UInt8, chromaSubsampling: UInt8, fullRange: Bool
        let colorPrimaries: UInt8, transferCharacteristics: UInt8, matrixCoefficients: UInt8
        var configurationBoxPayload: Data {
            Data([1, 0, 0, 0, profile, level, (bitDepth << 4) | (chromaSubsampling << 1) | (fullRange ? 1 : 0),
                  colorPrimaries, transferCharacteristics, matrixCoefficients, 0, 0])
        }
    }

    /// `record` stands in for extradata that is not an `hvcC` or `avcC`.
    static func make(stream: UnsafeMutablePointer<AVStream>, record: [UInt8]? = nil) throws -> Configuration {
        guard let codecpar = stream.pointee.codecpar else { throw VideoDecoderError.noCodecParameters }
        switch codecpar.pointee.codec_id {
        case AV_CODEC_ID_HEVC, AV_CODEC_ID_AV1:
            guard let ed = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0 else { throw VideoDecoderError.noExtradata }
            if let record { return hevc(record: record, codecpar: codecpar) }
            let isHEVC = codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
            let ext = NSMutableDictionary(dictionary: [
                kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [isHEVC ? "hvcC" : "av1C": Data(bytes: ed, count: Int(codecpar.pointee.extradata_size))] as NSDictionary
            ])
            addColor(codecpar: codecpar, to: ext)
            let depth = codecpar.pointee.bits_per_raw_sample > 8 || ColorAttachments.isHDRTransfer(codecpar.pointee.color_trc) ? 10 : 8
            return Configuration(codecName: isHEVC ? "HEVC" : "AV1", codecType: isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_AV1, extensions: ext, bitDepth: depth)

        case AV_CODEC_ID_VP9:
            let vp9 = try vp9Configuration(codecpar: UnsafePointer(codecpar), frameRate: stream.pointee.avg_frame_rate)
            let ext = NSMutableDictionary(dictionary: [
                kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["vpcC": vp9.configurationBoxPayload] as NSDictionary
            ])
            if let sar = PixelAspectPolicy.declaredPixelAspect(bitstream: codecpar.pointee.sample_aspect_ratio, container: stream.pointee.sample_aspect_ratio,
                                                               width: codecpar.pointee.width, height: codecpar.pointee.height) {
                ext[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                    kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: Int(sar.num),
                    kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: Int(sar.den),
                ] as NSDictionary
            }
            addColor(codecpar: codecpar, to: ext)
            return Configuration(codecName: "VP9", codecType: kCMVideoCodecType_VP9, extensions: ext, bitDepth: Int(vp9.bitDepth))

        case AV_CODEC_ID_H264:
            guard let record else { throw VideoDecoderError.unsupportedCodec(id: codecpar.pointee.codec_id.rawValue) }
            return h264(record: record, codecpar: codecpar)

        default: throw VideoDecoderError.unsupportedCodec(id: codecpar.pointee.codec_id.rawValue)
        }
    }

    /// The demuxer of a transport stream leaves `bits_per_raw_sample` at 0. The record says the depth (bitDepthLumaMinus8).
    static func hevc(record: [UInt8], codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Configuration {
        let ext = NSMutableDictionary(dictionary: [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["hvcC": Data(record)] as NSDictionary
        ])
        addColor(codecpar: codecpar, to: ext)
        let depth = max(Int(codecpar.pointee.bits_per_raw_sample), record.count > 17 ? 8 + Int(record[17] & 7) : 0)
        return Configuration(codecName: "HEVC", codecType: kCMVideoCodecType_HEVC, extensions: ext,
                             bitDepth: depth > 8 || ColorAttachments.isHDRTransfer(codecpar.pointee.color_trc) ? 10 : 8)
    }

    /// 8 bits: `AnnexBH264Feed` takes no other profile.
    static func h264(record: [UInt8], codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Configuration {
        let ext = NSMutableDictionary(dictionary: [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["avcC": Data(record)] as NSDictionary
        ])
        addColor(codecpar: codecpar, to: ext)
        return Configuration(codecName: "H.264", codecType: kCMVideoCodecType_H264, extensions: ext, bitDepth: 8)
    }

    private static func addColor(codecpar: UnsafeMutablePointer<AVCodecParameters>, to ext: NSMutableDictionary) {
        if let p = ColorAttachments.primaries(codecpar.pointee.color_primaries) { ext[kCMFormatDescriptionExtension_ColorPrimaries] = p }
        if let t = ColorAttachments.transfer(codecpar.pointee.color_trc) { ext[kCMFormatDescriptionExtension_TransferFunction] = t }
        if let m = ColorAttachments.matrix(codecpar.pointee.color_space) { ext[kCMFormatDescriptionExtension_YCbCrMatrix] = m }
        ext[kCMFormatDescriptionExtension_FullRangeVideo] = codecpar.pointee.color_range == AVCOL_RANGE_JPEG
    }

    static func vp9Configuration(codecpar: UnsafePointer<AVCodecParameters>, frameRate: AVRational) throws -> VP9Configuration {
        let p = codecpar.pointee, desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: p.format))
        let bitDepth = desc.map { Int($0.pointee.comp.0.depth) } ?? (p.bits_per_raw_sample > 0 ? Int(p.bits_per_raw_sample) : ((p.profile == 0 || p.profile == 1) ? 8 : 0))
        let profile: Int
        if p.profile >= 0 { profile = Int(p.profile) }
        else if bitDepth == 8 { profile = 0 }
        else if bitDepth == 10 { profile = 2 }
        else { throw VideoDecoderError.unsupportedConfiguration(codec: "VP9", detail: "profile and bit depth are unknown") }

        guard profile == 0 || profile == 2 else { throw VideoDecoderError.unsupportedConfiguration(codec: "VP9", detail: "profile \(profile) is not a hardware 4:2:0 profile") }
        guard (profile == 0 && bitDepth == 8) || (profile == 2 && bitDepth == 10) else { throw VideoDecoderError.unsupportedConfiguration(codec: "VP9", detail: "profile \(profile) with \(bitDepth)-bit samples") }
        if let desc, desc.pointee.log2_chroma_w != 1 || desc.pointee.log2_chroma_h != 1 {
            throw VideoDecoderError.unsupportedConfiguration(codec: "VP9", detail: "only 4:2:0 chroma is hardware-decodable")
        }
        let level = p.level >= 0 ? UInt8(clamping: p.level) : estimatedVP9Level(width: p.width, height: p.height, frameRate: frameRate)
        let chromaSubsampling: UInt8
        switch p.chroma_location {
        case AVCHROMA_LOC_LEFT: chromaSubsampling = 0
        case AVCHROMA_LOC_UNSPECIFIED, AVCHROMA_LOC_TOPLEFT: chromaSubsampling = 1
        default: throw VideoDecoderError.unsupportedConfiguration(codec: "VP9", detail: "chroma location is not representable in vpcC")
        }
        guard p.color_space != AVCOL_SPC_RGB else { throw VideoDecoderError.unsupportedConfiguration(codec: "VP9", detail: "RGB signaling requires a 4:4:4 profile") }
        return VP9Configuration(profile: UInt8(profile), level: level, bitDepth: UInt8(bitDepth), chromaSubsampling: chromaSubsampling,
                                fullRange: p.color_range == AVCOL_RANGE_JPEG, colorPrimaries: UInt8(clamping: p.color_primaries.rawValue),
                                transferCharacteristics: UInt8(clamping: p.color_trc.rawValue), matrixCoefficients: UInt8(clamping: p.color_space.rawValue))
    }

    static func vp9KeyFrameSize(_ bytes: UnsafeBufferPointer<UInt8>) -> (width: Int32, height: Int32)? {
        var r = BitReader(bytes)
        guard r.bits64(2) == 2, let low = r.bits64(1), let high = r.bits64(1) else { return nil }
        let profile = (high << 1) | low
        if profile == 3, !r.skip(1) { return nil }
        guard r.bits64(1) == 0, r.bits64(1) == 0, r.skip(2), r.bits64(24) == 0x49_83_42 else { return nil }
        if profile >= 2, !r.skip(1) { return nil }
        guard let cs = r.bits64(3) else { return nil }
        if cs != 7 { guard r.skip(1) else { return nil }; if (profile == 1 || profile == 3), !r.skip(3) { return nil } }
        else if (profile == 1 || profile == 3), !r.skip(1) { return nil }
        guard let wm1 = r.bits64(16), let hm1 = r.bits64(16) else { return nil }
        return (Int32(wm1) + 1, Int32(hm1) + 1)
    }

    private static let vp9LevelLimits: [(level: UInt8, sampleRate: Int64, pictureSize: Int64)] = [
        (10, 829_440, 36_864), (11, 2_764_800, 73_728), (20, 4_608_000, 122_880), (21, 9_216_000, 245_760),
        (30, 20_736_000, 552_960), (31, 36_864_000, 983_040), (40, 83_558_400, 2_228_224), (41, 160_432_128, 2_228_224),
        (50, 311_951_360, 8_912_896), (51, 588_251_136, 8_912_896), (52, 1_176_502_272, 8_912_896),
        (60, 1_176_502_272, 35_651_584), (61, 2_353_004_544, 35_651_584), (62, 4_706_009_088, 35_651_584),
    ]

    private static func estimatedVP9Level(width: Int32, height: Int32, frameRate: AVRational) -> UInt8 {
        let pictureSize = Int64(max(width, 0)) * Int64(max(height, 0))
        guard pictureSize > 0 else { return 0 }
        let sampleRate: Int64
        if frameRate.num > 0, frameRate.den > 0 {
            let (p, o) = pictureSize.multipliedReportingOverflow(by: Int64(frameRate.num))
            sampleRate = o ? Int64.max : p / Int64(frameRate.den)
        } else { sampleRate = 0 }
        return vp9LevelLimits.first { sampleRate <= $0.sampleRate && pictureSize <= $0.pictureSize }?.level ?? 0
    }
}
