import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Foundation

/// Reusable stream-inspection and `SourceProbe` builder shared by static `AetherEngine.probe(...)`
/// entry points and `AetherEngine.loadSession(...)` (Wave 3b `WP-C4`).
enum SourceProbeBuilder {

    /// Single-pass extraction of video stream properties from an open `AVStream`.
    struct VideoInspection: Sendable, Equatable {
        let format: VideoFormat
        let codecID: AVCodecID
        let codecName: String?
        let width: Int32
        let height: Int32
        let rawFrameRate: Double?
        let snappedFrameRate: Double?
        let dvProfile: Int?
        let dvBLCompatID: Int?
        let dvBaseLayerPresentable: Bool
        let colorTransfer: AVColorTransferCharacteristic
        let colorSpace: AVColorSpace
        let fieldOrder: AVFieldOrder
        let pixelAspectRatio: Double?
        let declaredBitrate: Int64
        let streamFormat: VideoStreamFormat
        let stereoLayout: VideoStereoLayout?
    }

    private static let liveSchemes: Set<String> = ["http", "https", "udp", "rtp", "rtsp"]

    static func inspectVideoStream(
        _ stream: UnsafeMutablePointer<AVStream>,
        demuxer: Demuxer? = nil
    ) -> VideoInspection {
        let cp = stream.pointee.codecpar.pointee
        let codecID = cp.codec_id
        let format = detectVideoFormat(stream: stream)
        let dv = dvConfig(stream: stream)
        let rawRate = detectFrameRate(stream: stream)
        let sar = PixelAspectPolicy.declaredPixelAspect(
            bitstream: cp.sample_aspect_ratio,
            container: stream.pointee.sample_aspect_ratio,
            width: cp.width,
            height: cp.height
        )
        let containerStereo = StereoVideoSignal.containerStereo(stream.pointee.codecpar)
        return VideoInspection(
            format: format,
            codecID: codecID,
            codecName: codecName(for: codecID),
            width: cp.width,
            height: cp.height,
            rawFrameRate: rawRate,
            snappedFrameRate: rawRate.flatMap { FrameRateSnap.snap($0) },
            dvProfile: dv?.profile,
            dvBLCompatID: dv?.blCompatID,
            dvBaseLayerPresentable: VideoRoutingPolicy.dolbyVisionBaseLayerIsPresentable(
                codecID: codecID,
                dvProfile: dv?.profile,
                dvBlCompatID: dv?.blCompatID,
                colorTransfer: cp.color_trc,
                colorMatrix: cp.color_space
            ),
            colorTransfer: cp.color_trc,
            colorSpace: cp.color_space,
            fieldOrder: cp.field_order,
            pixelAspectRatio: sar.map { Double($0.num) / Double($0.den) },
            declaredBitrate: demuxer?.declaredBitrate(stream: stream) ?? Int64(cp.bit_rate),
            streamFormat: VideoStreamFormat(codecpar: stream.pointee.codecpar),
            stereoLayout: VideoStereoLayout.resolve(
                multilayer: (stream.pointee.disposition & AV_DISPOSITION_MULTILAYER) != 0,
                containerStereo: containerStereo
            )
        )
    }

    /// Assemble a `SourceProbe` from an open demuxer. Shared by static probe entry points and `load(source:)`.
    static func build(demuxer: Demuxer, displayURL: URL) -> SourceProbe {
        let videoIdx = demuxer.videoStreamIndex
        let video = videoIdx >= 0 ? demuxer.stream(at: videoIdx).map { inspectVideoStream($0, demuxer: demuxer) } : nil
        let duration = demuxer.duration
        let isLive = duration <= 0 && liveSchemes.contains(displayURL.scheme?.lowercased() ?? "")
        let format = video?.format ?? .sdr
        let codecID = video?.codecID ?? AV_CODEC_ID_NONE
        return SourceProbe(
            url: displayURL,
            durationSeconds: duration,
            videoFormat: format,
            videoCodecID: Int32(bitPattern: codecID.rawValue),
            videoCodecName: video?.codecName,
            videoWidth: video?.width ?? 0,
            videoHeight: video?.height ?? 0,
            videoFrameRate: video?.snappedFrameRate,
            isDolbyVision: format == .dolbyVision,
            dvProfile: video?.dvProfile,
            dvBLCompatID: video?.dvBLCompatID,
            containerFormat: demuxer.containerFormatName,
            discTitles: demuxer.discTitleInfos(),
            selectedDiscTitleID: demuxer.selectedDiscTitleID,
            discChapters: demuxer.discChapterInfos(),
            audioTracks: demuxer.audioTrackInfos(),
            subtitleTracks: demuxer.subtitleTrackInfos(),
            metadata: demuxer.mediaMetadata(),
            isLive: isLive,
            videoStreamFormat: video?.streamFormat
        )
    }

    static func codecName(for codecID: AVCodecID) -> String? {
        guard codecID != AV_CODEC_ID_NONE, let cstr = avcodec_get_name(codecID) else { return nil }
        return String(cString: cstr)
    }

    /// Authoritative video dynamic range from dvcC/dvvC side-data first, then `color_trc`.
    static func detectVideoFormat(stream: UnsafeMutablePointer<AVStream>) -> VideoFormat {
        if streamHasDV(stream: stream) { return .dolbyVision }
        switch stream.pointee.codecpar.pointee.color_trc {
        case AVCOL_TRC_SMPTE2084: return .hdr10
        case AVCOL_TRC_ARIB_STD_B67: return .hlg
        default: return .sdr
        }
    }

    static func streamHasDV(stream: UnsafeMutablePointer<AVStream>) -> Bool {
        let nb = Int(stream.pointee.codecpar.pointee.nb_coded_side_data)
        guard nb > 0, let sideData = stream.pointee.codecpar.pointee.coded_side_data else { return false }
        for i in 0..<nb where sideData[i].type == AV_PKT_DATA_DOVI_CONF { return true }
        return false
    }

    /// Profile and base-layer signal compatibility ID from the dvcC/dvvC configuration record.
    static func dvConfig(stream: UnsafeMutablePointer<AVStream>) -> (profile: Int, blCompatID: Int)? {
        let nb = Int(stream.pointee.codecpar.pointee.nb_coded_side_data)
        guard nb > 0, let sideData = stream.pointee.codecpar.pointee.coded_side_data else { return nil }
        for i in 0..<nb {
            let item = sideData[i]
            guard item.type == AV_PKT_DATA_DOVI_CONF, let raw = item.data, item.size >= 8 else { continue }
            let record = raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { $0.pointee }
            return (Int(record.dv_profile), Int(record.dv_bl_signal_compatibility_id))
        }
        return nil
    }

    static func detectFrameRate(stream: UnsafeMutablePointer<AVStream>) -> Double? {
        let avg = stream.pointee.avg_frame_rate
        if avg.den > 0 && avg.num > 0 { return Double(avg.num) / Double(avg.den) }
        let r = stream.pointee.r_frame_rate
        if r.den > 0 && r.num > 0 { return Double(r.num) / Double(r.den) }
        return nil
    }

    /// Open profile for static probes; honors caller limits, attachment skip, untagged color, and decryption.
    static func probeOpenProfile(limits: ProbeLimits?, options: LoadOptions) -> DemuxerOpenProfile {
        let base = DemuxerOpenProfile.playback
            .skippingAttachments(options.skipsContainerAttachments)
            .withUntaggedVideoColor(options.untaggedVideoColor)
            .withDecryption(options.decryption)
        guard let limits else { return base }
        var profile = base
        profile.probesize = max(32, min(profile.probesize, limits.maxInputBytes))
        profile.auditsRecordlessDolbyVision = false
        profile.readerLabel = "probe"
        return profile
    }
}
