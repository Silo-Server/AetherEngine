import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

typealias DecodedFrameHandler = @Sendable (CVPixelBuffer, CMTime, Data?) -> Void

protocol VideoDecodingPipeline: AnyObject, Sendable {
    var onFrame: DecodedFrameHandler? { get set }
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)? { get set }
    var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)? { get set }
    var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)? { get set }
    var skipUntilPTS: CMTime? { get set }
    var framesDecoded: UInt64 { get }
    var feedEpoch: UInt64 { get }
    func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws
    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64?)
    func flush()
    func drainForEndOfStream()
    func close()
}

extension VideoDecodingPipeline {
    func drainForEndOfStream() {}
    var framesDecoded: UInt64 { 0 }
}

enum VideoDecoderError: Error, LocalizedError {
    case noCodecParameters, unsupportedCodec(id: UInt32), noExtradata
    case unsupportedConfiguration(codec: String, detail: String), hardwareDecoderUnavailable(codec: String)
    case formatDescriptionFailed(status: OSStatus), sessionCreationFailed(status: OSStatus)
    case decoderClosed, composerUnavailable, composerStalled

    var errorDescription: String? {
        switch self {
        case .noCodecParameters: "No codec parameters"
        case .unsupportedCodec(let id): "Unsupported video codec (id: \(id))"
        case .noExtradata: "Missing codec extradata"
        case .unsupportedConfiguration(let codec, let detail): "Unsupported \(codec) configuration: \(detail)"
        case .hardwareDecoderUnavailable(let codec): "Hardware \(codec) decoder unavailable"
        case .formatDescriptionFailed(let s): "Format description failed (\(s))"
        case .sessionCreationFailed(let s): "Decoder session failed (\(s))"
        case .decoderClosed: "Decoder is closed (single use)"
        case .composerUnavailable: "Dolby Vision FEL composer unavailable (no Metal device or shader compilation failed)"
        case .composerStalled: "Dolby Vision FEL composition stalled: the GPU stopped completing frames and did not recover"
        }
    }
}

enum VideoDecoderOpener {
    struct Result {
        let decoder: any VideoDecodingPipeline, preferredFailureDescription: String?
        var usedFallback: Bool { preferredFailureDescription != nil }
    }

    static func openPreferredOrFallback(
        preferred: any VideoDecodingPipeline, makeFallback: () -> any VideoDecodingPipeline,
        stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler
    ) throws -> Result {
        do {
            try preferred.open(stream: stream, onFrame: onFrame)
            return Result(decoder: preferred, preferredFailureDescription: nil)
        } catch {
            preferred.close()
            let desc = error.localizedDescription, fallback = makeFallback()
            do { try fallback.open(stream: stream, onFrame: onFrame); return Result(decoder: fallback, preferredFailureDescription: desc) }
            catch { fallback.close(); throw error }
        }
    }
}

enum UpscalingFrameHandler {
    static func wrap(_ handler: @escaping DecodedFrameHandler, upscale: @escaping @Sendable (CVPixelBuffer, CMTime) -> CVPixelBuffer?) -> DecodedFrameHandler {
        { buffer, pts, hdr10Plus in handler(upscale(buffer, pts) ?? buffer, pts, hdr10Plus) }
    }
}

/// FFmpeg-to-CoreVideo color metadata mapping shared by SW and HW decoders.
enum ColorAttachments {
    static func primaries(_ v: AVColorPrimaries) -> CFString? {
        switch v {
        case AVCOL_PRI_BT709: kCVImageBufferColorPrimaries_ITU_R_709_2
        case AVCOL_PRI_BT2020: kCVImageBufferColorPrimaries_ITU_R_2020
        case AVCOL_PRI_SMPTE432: kCVImageBufferColorPrimaries_P3_D65
        case AVCOL_PRI_SMPTE431: kCVImageBufferColorPrimaries_DCI_P3
        case AVCOL_PRI_SMPTE170M, AVCOL_PRI_SMPTE240M: kCVImageBufferColorPrimaries_SMPTE_C
        case AVCOL_PRI_BT470BG: kCVImageBufferColorPrimaries_EBU_3213
        default: nil
        }
    }

    static func transfer(_ v: AVColorTransferCharacteristic) -> CFString? {
        switch v {
        case AVCOL_TRC_BT709, AVCOL_TRC_SMPTE170M, AVCOL_TRC_BT2020_10, AVCOL_TRC_BT2020_12: kCVImageBufferTransferFunction_ITU_R_709_2
        case AVCOL_TRC_SMPTE2084: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case AVCOL_TRC_ARIB_STD_B67: kCVImageBufferTransferFunction_ITU_R_2100_HLG
        case AVCOL_TRC_IEC61966_2_1: kCVImageBufferTransferFunction_sRGB
        case AVCOL_TRC_LINEAR: kCVImageBufferTransferFunction_Linear
        case AVCOL_TRC_SMPTE240M: kCVImageBufferTransferFunction_SMPTE_240M_1995
        default: nil
        }
    }

    static func matrix(_ v: AVColorSpace) -> CFString? {
        switch v {
        case AVCOL_SPC_BT709: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL: kCVImageBufferYCbCrMatrix_ITU_R_2020
        case AVCOL_SPC_SMPTE170M, AVCOL_SPC_BT470BG: kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case AVCOL_SPC_SMPTE240M: kCVImageBufferYCbCrMatrix_SMPTE_240M_1995
        default: nil
        }
    }

    struct Tags: Equatable { var primaries: CFString, transfer: CFString, matrix: CFString }

    static func presented(_ d: ColorDescription) -> Tags {
        let p = primaries(d.primaries), m = matrix(d.matrix)
        let resolvedP: CFString = p ?? (m == kCVImageBufferYCbCrMatrix_ITU_R_601_4 ? kCVImageBufferColorPrimaries_SMPTE_C
                                        : m == kCVImageBufferYCbCrMatrix_ITU_R_2020 ? kCVImageBufferColorPrimaries_ITU_R_2020
                                        : kCVImageBufferColorPrimaries_ITU_R_709_2)
        let resolvedM: CFString = m ?? ((p == kCVImageBufferColorPrimaries_SMPTE_C || p == kCVImageBufferColorPrimaries_EBU_3213) ? kCVImageBufferYCbCrMatrix_ITU_R_601_4
                                        : p == kCVImageBufferColorPrimaries_ITU_R_2020 ? kCVImageBufferYCbCrMatrix_ITU_R_2020
                                        : kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        return Tags(primaries: resolvedP, transfer: transfer(d.transfer) ?? kCVImageBufferTransferFunction_ITU_R_709_2, matrix: resolvedM)
    }

    static func colorSpace(for tags: Tags) -> CGColorSpace? {
        CVImageBufferCreateColorSpaceFromAttachments([
            kCVImageBufferColorPrimariesKey: tags.primaries, kCVImageBufferTransferFunctionKey: tags.transfer, kCVImageBufferYCbCrMatrixKey: tags.matrix,
        ] as NSDictionary)?.takeRetainedValue()
    }

    static func isHDRTransfer(_ trc: AVColorTransferCharacteristic) -> Bool {
        trc == AVCOL_TRC_SMPTE2084 || trc == AVCOL_TRC_ARIB_STD_B67
    }
}

/// Stream color description reconciling bitstream VUI (`AVFrame`) and container (`AVCodecParameters`) (AE#499).
struct ColorDescription: Equatable {
    var primaries: AVColorPrimaries, transfer: AVColorTransferCharacteristic, matrix: AVColorSpace, range: AVColorRange
    static let unspecified = ColorDescription(primaries: AVCOL_PRI_UNSPECIFIED, transfer: AVCOL_TRC_UNSPECIFIED, matrix: AVCOL_SPC_UNSPECIFIED, range: AVCOL_RANGE_UNSPECIFIED)

    init(primaries: AVColorPrimaries, transfer: AVColorTransferCharacteristic, matrix: AVColorSpace, range: AVColorRange) {
        self.primaries = primaries; self.transfer = transfer; self.matrix = matrix; self.range = range
    }
    init(frame: UnsafePointer<AVFrame>) { let f = frame.pointee; self.init(primaries: f.color_primaries, transfer: f.color_trc, matrix: f.colorspace, range: f.color_range) }
    init(codecpar: UnsafePointer<AVCodecParameters>) { let p = codecpar.pointee; self.init(primaries: p.color_primaries, transfer: p.color_trc, matrix: p.color_space, range: p.color_range) }

    var isNamed: Bool { primaries != AVCOL_PRI_UNSPECIFIED || transfer != AVCOL_TRC_UNSPECIFIED || matrix != AVCOL_SPC_UNSPECIFIED }

    static func resolved(bitstream b: ColorDescription, container c: ColorDescription) -> ColorDescription {
        ColorDescription(primaries: b.primaries == AVCOL_PRI_UNSPECIFIED ? c.primaries : b.primaries,
                         transfer: b.transfer == AVCOL_TRC_UNSPECIFIED ? c.transfer : b.transfer,
                         matrix: b.matrix == AVCOL_SPC_UNSPECIFIED ? c.matrix : b.matrix,
                         range: b.range == AVCOL_RANGE_UNSPECIFIED ? c.range : b.range)
    }

    @discardableResult
    static func backfill(frame: UnsafeMutablePointer<AVFrame>, container: ColorDescription) -> Bool {
        let cur = ColorDescription(frame: frame), res = resolved(bitstream: cur, container: container)
        guard res != cur else { return false }
        frame.pointee.color_primaries = res.primaries; frame.pointee.color_trc = res.transfer
        frame.pointee.colorspace = res.matrix; frame.pointee.color_range = res.range
        return true
    }

    static func assumed(_ assumption: UntaggedVideoColor, for declared: ColorDescription, bitDepth: Int, isDolbyVision: Bool) -> ColorDescription? {
        let transfer: AVColorTransferCharacteristic
        switch assumption { case .standard: return nil; case .hdr10: transfer = AVCOL_TRC_SMPTE2084; case .hlg: transfer = AVCOL_TRC_ARIB_STD_B67 }
        guard bitDepth >= 10, !isDolbyVision, declared.primaries == AVCOL_PRI_UNSPECIFIED,
              declared.transfer == AVCOL_TRC_UNSPECIFIED, declared.matrix == AVCOL_SPC_UNSPECIFIED else { return nil }
        return ColorDescription(primaries: AVCOL_PRI_BT2020, transfer: transfer, matrix: AVCOL_SPC_BT2020_NCL,
                                range: declared.range == AVCOL_RANGE_UNSPECIFIED ? AVCOL_RANGE_MPEG : declared.range)
    }

    static func bitDepth(pixelFormat: Int32, bitsPerRawSample: Int32) -> Int {
        if pixelFormat >= 0, let d = av_pix_fmt_desc_get(AVPixelFormat(rawValue: pixelFormat)), d.pointee.nb_components > 0 { return Int(d.pointee.comp.0.depth) }
        return max(0, Int(bitsPerRawSample))
    }

    static func isStandardDefinition(width: Int32, height: Int32) -> Bool { width > 0 && height > 0 && width < 1280 && height <= 576 }

    static func standardDefinitionGuess(for declared: ColorDescription, width: Int32, height: Int32) -> ColorDescription? {
        guard declared.primaries == AVCOL_PRI_UNSPECIFIED, declared.matrix == AVCOL_SPC_UNSPECIFIED,
              !ColorAttachments.isHDRTransfer(declared.transfer), isStandardDefinition(width: width, height: height) else { return nil }
        let p: AVColorPrimaries = height == 576 ? AVCOL_PRI_BT470BG : (height == 480 || height == 486) ? AVCOL_PRI_SMPTE170M : AVCOL_PRI_BT709
        return ColorDescription(primaries: p, transfer: declared.transfer == AVCOL_TRC_UNSPECIFIED ? AVCOL_TRC_SMPTE170M : declared.transfer,
                                matrix: height == 576 ? AVCOL_SPC_BT470BG : AVCOL_SPC_SMPTE170M, range: declared.range)
    }
}

/// Validates declared sample aspect ratios against magnitude (#177) and display aspect (#290).
enum PixelAspectPolicy {
    static let maxDisplayAspect: Double = 3.0, minDisplayAspect: Double = 1.0 / 3.0

    static func saneSAR(_ sar: AVRational) -> AVRational? {
        guard sar.num > 0, sar.den > 0 else { return nil }
        let n = Int64(sar.num), d = Int64(sar.den)
        return (n <= d * 256 && d <= n * 256) ? sar : nil
    }

    static func saneSAR(_ sar: AVRational, width: Int32, height: Int32) -> AVRational? {
        guard let sar = saneSAR(sar) else { return nil }
        guard sar.num != sar.den, width > 0, height > 0 else { return sar }
        let aspect = displayAspect(sar: sar, width: width, height: height)
        return (aspect >= minDisplayAspect && aspect <= maxDisplayAspect) ? sar : nil
    }

    static func displayAspect(sar: AVRational, width: Int32, height: Int32) -> Double {
        (Double(width) * Double(sar.num)) / (Double(height) * Double(sar.den))
    }

    static func declaredPixelAspect(bitstream: AVRational, container: AVRational, width: Int32, height: Int32) -> AVRational? {
        let declared = SoftwareVideoDecoder.declaredStreamSAR(bitstream: bitstream, container: container)
        guard let sane = saneSAR(declared, width: width, height: height), sane.num != sane.den else { return nil }
        return sane
    }
}
