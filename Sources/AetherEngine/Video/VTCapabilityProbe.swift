import Foundation
import os
import VideoToolbox
import CoreMedia
import AetherLibavcodec
import AetherLibavutil

/// Cached hardware video-decode capability probe (`VTIsHardwareDecodeSupported` + per-format VT session probe).
enum VTCapabilityProbe {

    /// True only when AVPlayer's HLS-fMP4 pipeline can HW-decode AV1 (verified 2026-05-14 on M1 macOS 26.4).
    static let av1Available: Bool = {
        #if os(macOS) || compiler(>=6.2.3)
        if #available(tvOS 26.2, iOS 26.2, macOS 16.0, visionOS 26.2, *) {
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1)
        }
        #endif
        let supported = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        EngineLog.emitLazy("[VTProbe] codec=av01 hwSupported=\(supported)", category: .engine)
        #if os(tvOS)
        if supported {
            EngineLog.emitLazy(
                "[VTProbe] AE#1144: tvOS keeps AV1 on dav1d despite the hardware decoder "
                + "(native AV1 plays sound over a black picture on the Apple TV 4K 4th generation)",
                category: .engine)
        }
        #endif
        return supported
    }()

    /// AE#1144: whether AV1 may use the hardware decoder (held off on tvOS unless `usesHardwareAV1OnTVOS` is set).
    static var av1HardwareUsable: Bool {
        #if os(tvOS)
        let isTVOS = true
        #else
        let isTVOS = false
        #endif
        return VideoRoutingPolicy.usesHardwareAV1(
            hardwareDecodeSupported: av1Available, isTVOS: isTVOS, allowedOnTVOS: hardwareAV1AllowedOnTVOS)
    }

    nonisolated(unsafe) static var hardwareAV1AllowedOnTVOS = false

    /// Three-valued verdict because routing keeps native on `.unclassifiable` while `SoftwarePlaybackHost`
    /// requires a proven `.supported` hardware session (AE#461).
    enum HardwareDecodeVerdict: Equatable {
        case supported
        case unsupported
        case unclassifiable(reason: String)

        var keepsNativeRoute: Bool { self != .unsupported }
        var opensHardwareDecoder: Bool { self == .supported }
    }

    static func canHardwareDecode(codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        if codecpar.pointee.codec_id == AV_CODEC_ID_AV1 {
            let av1C = codecpar.pointee.extradata.map {
                Array(UnsafeBufferPointer(start: $0, count: Int(max(0, codecpar.pointee.extradata_size))))
            }
            let fits = VideoRoutingPolicy.av1FitsHardwareDecoder(av1C: av1C, codecparProfile: codecpar.pointee.profile)
            EngineLog.emitLazy("[VTProbe] canHardwareDecode codec=av01 profile=\(codecpar.pointee.profile) -> \(fits)",
                           category: .engine)
            return fits
        }
        return routingVerdict(codecpar: codecpar).keepsNativeRoute
    }

    static func opensHardwareDecoder(codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        routingVerdict(codecpar: codecpar).opensHardwareDecoder
    }

    /// Cache key for `provenFormats`. Standard <=4K <=L5.1 4:2:0 H.264/HEVC profiles normalize onto
    /// `(codecID, profile, pixelFormat)` so distinct films/episodes share one proven entry; non-standard,
    /// high-level, oversize, or exotic formats keep exact dimensions, level, and config record bytes.
    struct FormatKey: Hashable, Sendable {
        let codecID: UInt32
        let profile: Int32
        let level: Int32
        let pixelFormat: Int32
        let width: Int32
        let height: Int32
        let configRecord: [UInt8]

        init(codecpar: UnsafePointer<AVCodecParameters>) {
            let cp = codecpar.pointee
            let bytes = cp.extradata.map {
                Array(UnsafeBufferPointer(start: $0, count: Int(max(0, cp.extradata_size))))
            } ?? []
            self.init(codecpar: cp, configBytes: bytes)
        }

        init(codecpar cp: AVCodecParameters, configBytes: [UInt8]) {
            codecID = cp.codec_id.rawValue
            profile = cp.profile
            pixelFormat = cp.format
            if Self.isStandard420Profile(codecpar: cp, configBytes: configBytes) {
                level = 0
                width = 0
                height = 0
                configRecord = []
            } else {
                level = cp.level
                width = cp.width
                height = cp.height
                configRecord = configBytes
            }
        }

        /// True only for progressive standard 4:2:0 profiles within <=4096x2160 and <=Level 5.1 whose intact
        /// avcC/hvcC header agrees with `codecpar` (excluding interlaced, truncated/corrupt records, H.264
        /// High-10/4:2:2/4:4:4, HEVC Rext/12-bit/4:2:2/4:4:4, non-zero profile_space, 8K, and L5.2+).
        static func isStandard420Profile(codecpar cp: AVCodecParameters, configBytes: [UInt8]) -> Bool {
            guard cp.field_order == AV_FIELD_UNKNOWN || cp.field_order == AV_FIELD_PROGRESSIVE else { return false }
            let maxDim = max(cp.width, cp.height), minDim = min(cp.width, cp.height)
            guard maxDim > 0, maxDim <= 4096, minDim > 0, minDim <= 2160 else { return false }
            let is8Bit420 = cp.format == AV_PIX_FMT_YUV420P.rawValue || cp.format == AV_PIX_FMT_YUVJ420P.rawValue
            let is10Bit420 = cp.format == AV_PIX_FMT_YUV420P10LE.rawValue
            switch cp.codec_id {
            case AV_CODEC_ID_H264:
                // Baseline (66), Constrained Baseline (578 -> low byte 66), Main (77), High (100); level 1..5.1 (51).
                guard is8Bit420,
                      cp.profile == 66 || cp.profile == 578 || cp.profile == 77 || cp.profile == 100,
                      cp.level <= 51,
                      configBytes.count >= 8, configBytes[0] == 1,
                      configBytes[1] == UInt8(cp.profile & 0xFF),
                      configBytes[3] > 0 && configBytes[3] <= 51,
                      !VideoRoutingPolicy.spsIndicatesInterlaced(extradata: configBytes) else { return false }
                return hasIntactAVCC(configBytes)
            case AV_CODEC_ID_HEVC:
                // Main (1) 8-bit 4:2:0 or Main 10 (2) 8/10-bit 4:2:0; level 1..5.1 (153).
                guard (cp.profile == 1 && is8Bit420) || (cp.profile == 2 && (is8Bit420 || is10Bit420)),
                      cp.level <= 153,
                      configBytes.count > 23, configBytes[0] == 1,
                      (configBytes[1] & 0xC0) == 0 else { return false }
                let cfgProfile = Int32(configBytes[1] & 0x1F)
                let chromaFormat = configBytes[16] & 0x03
                let lumaBitsMinus8 = configBytes[17] & 0x07
                let chromaBitsMinus8 = configBytes[18] & 0x07
                let expectedBitsMinus8: UInt8 = is8Bit420 ? 0 : 2
                guard cfgProfile == cp.profile,
                      configBytes[12] > 0 && configBytes[12] <= 153,
                      chromaFormat == 1,
                      lumaBitsMinus8 == expectedBitsMinus8 && chromaBitsMinus8 == expectedBitsMinus8 else { return false }
                return hasIntactHVCC(configBytes)
            default:
                return false
            }
        }

        private static func hasIntactAVCC(_ record: [UInt8]) -> Bool {
            guard !VideoConfigRecord.avcRecordNeedsInBandRebuild(record),
                  VideoConfigRecord.avcNALULengthSize(record) != nil else { return false }
            let spsCount = Int(record[5] & 0x1F)
            var cursor = 6
            for _ in 0..<spsCount {
                guard cursor + 2 <= record.count else { return false }
                let len = (Int(record[cursor]) << 8) | Int(record[cursor + 1])
                cursor += 2
                guard len > 0, cursor + len <= record.count else { return false }
                cursor += len
            }
            guard cursor < record.count else { return false }
            let ppsCount = Int(record[cursor])
            cursor += 1
            guard ppsCount > 0 else { return false }
            for _ in 0..<ppsCount {
                guard cursor + 2 <= record.count else { return false }
                let len = (Int(record[cursor]) << 8) | Int(record[cursor + 1])
                cursor += 2
                guard len > 0, cursor + len <= record.count else { return false }
                cursor += len
            }
            return true
        }

        private static func hasIntactHVCC(_ record: [UInt8]) -> Bool {
            let parsed = record.withUnsafeBufferPointer { VideoConfigRecord.hvccArrays($0) }
            guard parsed.isComplete else { return false }
            return parsed.arrays.contains { $0.type == 32 && !$0.nals.isEmpty }
                && parsed.arrays.contains { $0.type == 33 && !$0.nals.isEmpty }
                && parsed.arrays.contains { $0.type == 34 && !$0.nals.isEmpty }
        }
    }

    private static let provenFormats = OSAllocatedUnfairLock(initialState: Set<FormatKey>())
    static let provenFormatMemory = 64

    /// Cached routing verdict. Unclassifiable inputs (missing/Annex-B/in-band extradata) bypass the cache
    /// so `opensHardwareDecoder` never falsely returns true for a stream lacking out-of-band parameter sets.
    static func routingVerdict(codecpar: UnsafePointer<AVCodecParameters>) -> HardwareDecodeVerdict {
        let cp = codecpar.pointee
        let codecID = cp.codec_id
        guard codecID == AV_CODEC_ID_H264 || codecID == AV_CODEC_ID_HEVC else {
            return hardwareDecodeVerdict(codecpar: codecpar)
        }
        guard let extradata = cp.extradata, cp.extradata_size > 0, extradata.pointee != 0x00 else {
            return hardwareDecodeVerdict(codecpar: codecpar)
        }
        let configBytes = Array(UnsafeBufferPointer(start: extradata, count: Int(cp.extradata_size)))
        guard configRecordCarriesParameterSets(configBytes, codecID: codecID) else {
            return hardwareDecodeVerdict(codecpar: codecpar)
        }
        let key = FormatKey(codecpar: cp, configBytes: configBytes)
        if provenFormats.withLock({ $0.contains(key) }) {
            EngineLog.emitLazy(
                "[VTProbe] routingVerdict codec=\(codecID.rawValue) \(cp.width)x\(cp.height) -> supported (proven format, from memory)",
                category: .engine)
            return .supported
        }
        let verdict = hardwareDecodeVerdict(codecpar: codecpar)
        if verdict == .supported {
            provenFormats.withLock { proven in
                if proven.count >= provenFormatMemory { proven.removeAll() }
                proven.insert(key)
            }
        }
        return verdict
    }

    static func hardwareDecodeVerdict(codecpar: UnsafePointer<AVCodecParameters>) -> HardwareDecodeVerdict {
        let cp = codecpar.pointee
        let codecID = cp.codec_id
        let vtCodecType: CMVideoCodecType, atomKey: String
        switch codecID {
        case AV_CODEC_ID_H264: vtCodecType = kCMVideoCodecType_H264; atomKey = "avcC"
        case AV_CODEC_ID_HEVC: vtCodecType = kCMVideoCodecType_HEVC; atomKey = "hvcC"
        default: return .unclassifiable(reason: "codec outside the H.264 / HEVC gate")
        }

        func unclassifiable(_ reason: String) -> HardwareDecodeVerdict {
            EngineLog.emitLazy(
                "[VTProbe] hardwareDecodeVerdict codec=\(codecID.rawValue) \(cp.width)x\(cp.height) -> unclassifiable (\(reason))",
                category: .engine)
            return .unclassifiable(reason: reason)
        }

        guard let extradata = cp.extradata, cp.extradata_size > 0 else { return unclassifiable("no extradata") }
        if extradata.pointee == 0x00 { return unclassifiable("Annex-B extradata") }
        let configBytes = Array(UnsafeBufferPointer(start: extradata, count: Int(cp.extradata_size)))
        guard configRecordCarriesParameterSets(configBytes, codecID: codecID) else {
            return unclassifiable("in-band parameter sets")
        }

        var formatDescription: CMVideoFormatDescription? = nil
        let extensions: NSDictionary = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atomKey: Data(configBytes)] as NSDictionary,
        ]
        let fdStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: vtCodecType, width: cp.width, height: cp.height,
            extensions: extensions, formatDescriptionOut: &formatDescription)
        guard fdStatus == noErr, let formatDesc = formatDescription else {
            return unclassifiable("format description failed, status=\(fdStatus)")
        }

        let decoderSpec: NSDictionary = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
        var session: VTDecompressionSession? = nil
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: formatDesc, decoderSpecification: decoderSpec,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        if let session { VTDecompressionSessionInvalidate(session) }
        let ok = status == noErr && session != nil
        EngineLog.emitLazy("[VTProbe] canHardwareDecode codec=\(codecID.rawValue) \(cp.width)x\(cp.height) -> \(ok) (status=\(status))",
                       category: .engine)
        return ok ? .supported : .unsupported
    }

    static func configRecordCarriesParameterSets(_ record: [UInt8], codecID: AVCodecID) -> Bool {
        switch codecID {
        case AV_CODEC_ID_HEVC: return record.count >= 23 && record[22] > 0
        case AV_CODEC_ID_H264: return record.count >= 6 && (record[5] & 0x1F) > 0
        default: return true
        }
    }
}

extension AetherEngine {
    /// Default off (AE#1144): allow hardware AV1 decode on tvOS for measuring later tvOS releases.
    @_spi(Diagnostics)
    public nonisolated static var usesHardwareAV1OnTVOS: Bool {
        get { VTCapabilityProbe.hardwareAV1AllowedOnTVOS }
        set { VTCapabilityProbe.hardwareAV1AllowedOnTVOS = newValue }
    }
}
