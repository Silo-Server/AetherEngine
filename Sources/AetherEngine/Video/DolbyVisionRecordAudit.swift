import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Dovi

/// AE#532: reconciles a Dolby Vision container record against the stream's own RPU (contradicted
/// Profile 5 records, recordless Profile 5, and Profile 7 FEL vs MEL).
public enum DolbyVisionRecordAudit {
    static let auditPacketBudget = 16
    /// Smaller budget for untagged 10-bit HEVC SDR (measured 0.50 s without audit, 2.75 s at 16, ~1.2 s at 2).
    private static let recordlessPacketBudget = 4
    static let foreignPacketFuseMultiplier = 16
    static let walkByteBudget = 64 * 1024 * 1024

    static func rpuProfile(_ packet: UnsafePointer<AVPacket>, framing: VideoNALFraming = .lengthPrefixed(size: 4)) -> Int? {
        DoviRpuConverter.withFirstRPU(packet, framing: framing) { rpu -> Int? in
            guard let hdr = dovi_rpu_get_header(rpu) else { return nil }
            defer { dovi_rpu_free_header(hdr) }
            return Int(hdr.pointee.guessed_profile)
        }
    }

    static func recordIsContradicted(
        codecID: AVCodecID, dvProfile: Int?,
        colorTransfer: AVColorTransferCharacteristic, colorMatrix: AVColorSpace
    ) -> Bool {
        codecID == AV_CODEC_ID_HEVC && dvProfile == 5
            && VideoRoutingPolicy.vuiDeclaresYCbCrHDRBase(colorTransfer: colorTransfer, colorMatrix: colorMatrix)
    }

    static func correctedProfile(record: Int?, rpu: Int?) -> Int? {
        guard record == 5, let rpu, rpu != record, rpu == 7 || rpu == 8 else { return nil }
        return rpu
    }

    static func recordlessProfile5IsCandidate(
        codecID: AVCodecID, hasRecord: Bool, pixelFormat: Int32,
        colorTransfer: AVColorTransferCharacteristic,
        colorMatrix: AVColorSpace, colorPrimaries: AVColorPrimaries
    ) -> Bool {
        codecID == AV_CODEC_ID_HEVC && !hasRecord && pixelFormat == AV_PIX_FMT_YUV420P10LE.rawValue
            && colorTransfer == AVCOL_TRC_UNSPECIFIED && colorMatrix == AVCOL_SPC_UNSPECIFIED
            && colorPrimaries == AVCOL_PRI_UNSPECIFIED
    }

    static func rpuProvesProfile5(_ rpu: Int?) -> Bool { rpu == 5 }

    @discardableResult
    static func synthesizeProfile5Record(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        let size = MemoryLayout<AVDOVIDecoderConfigurationRecord>.size
        guard let item = av_packet_side_data_new(&codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data,
                                                 AV_PKT_DATA_DOVI_CONF, size, 0),
              let raw = item.pointee.data else { return false }
        memset(raw, 0, size)
        raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { rec in
            rec.pointee.dv_version_major = 1; rec.pointee.dv_version_minor = 0
            rec.pointee.dv_profile = 5; rec.pointee.dv_level = 6
            rec.pointee.rpu_present_flag = 1; rec.pointee.el_present_flag = 0
            rec.pointee.bl_present_flag = 1; rec.pointee.dv_bl_signal_compatibility_id = 0
        }
        return true
    }

    @discardableResult
    static func addRecordIfProfile5(
        codecpar: UnsafeMutablePointer<AVCodecParameters>, url: URL,
        extraHeaders: [String: String], decryption: ClearKeyDecryption? = nil
    ) -> Bool {
        let hasRecord = (0..<Int(codecpar.pointee.nb_coded_side_data)).contains {
            codecpar.pointee.coded_side_data?[$0].type == AV_PKT_DATA_DOVI_CONF
        }
        guard recordlessProfile5IsCandidate(
            codecID: codecpar.pointee.codec_id, hasRecord: hasRecord, pixelFormat: codecpar.pointee.format,
            colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space,
            colorPrimaries: codecpar.pointee.color_primaries) else { return false }
        let rpu = rpuProfileOfSource(url: url, extraHeaders: extraHeaders, decryption: decryption, packetBudget: recordlessPacketBudget)
        guard rpuProvesProfile5(rpu), synthesizeProfile5Record(codecpar) else {
            EngineLog.emitLazy("[AetherEngine] AE#recordless: untagged 10-bit HEVC with no DV record, RPU "
                           + (rpu.map { "reads profile \($0)" } ?? "could not be read") + "; left as it was", category: .engine)
            return false
        }
        EngineLog.emitLazy("[AetherEngine] AE#recordless: DV profile 5 from the first RPU, container has no record", category: .engine)
        return true
    }

    static func rpuProfileOfSource(
        url: URL, extraHeaders: [String: String], decryption: ClearKeyDecryption? = nil, packetBudget: Int = auditPacketBudget
    ) -> Int? {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        do {
            try demuxer.open(url: url, extraHeaders: extraHeaders,
                             profile: .dolbyVisionRecordAuditDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil).withDecryption(decryption))
        } catch { return nil }
        return rpuProfile(walking: demuxer, packetBudget: packetBudget)
    }

    /// Bounded demuxer walk shared by RPU audit, EL probe, and forced-DV HDR10+ head scan (BIT-2, BIT-103).
    fileprivate static func walkStream<T>(
        demuxer: Demuxer, streamIndex: Int32, packetBudget: Int, byteBudget: Int64 = Int64(walkByteBudget),
        _ inspect: (UnsafePointer<AVPacket>) -> T?
    ) -> T? {
        demuxer.beginInputByteBudget(byteBudget)
        defer { demuxer.endInputByteBudget() }
        var walked = 0, packetsRead = 0, bytesRead = 0
        while walked < packetBudget {
            guard !walkExhausted(packetsRead: packetsRead, bytesRead: bytesRead, packetBudget: packetBudget),
                  let packet = (try? demuxer.readPacket()) ?? nil else { return nil }
            defer { av_packet_unref(packet); av_packet_free_safe(packet) }
            packetsRead += 1
            bytesRead += Int(max(packet.pointee.size, 0))
            guard packet.pointee.stream_index == streamIndex else { continue }
            walked += 1
            if let result = inspect(UnsafePointer(packet)) { return result }
        }
        return nil
    }

    private static func hevcFraming(for stream: UnsafeMutablePointer<AVStream>) -> VideoNALFraming {
        let cp = stream.pointee.codecpar
        return A53SEIParser.nalFraming(codec: .hevc, extradata: cp?.pointee.extradata, size: Int(cp?.pointee.extradata_size ?? 0))
    }

    static func rpuProfile(walking demuxer: Demuxer, packetBudget: Int = auditPacketBudget, byteBudget: Int64 = Int64(walkByteBudget)) -> Int? {
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx) else { return nil }
        let framing = hevcFraming(for: stream)
        return walkStream(demuxer: demuxer, streamIndex: videoIdx, packetBudget: packetBudget, byteBudget: byteBudget) { rpuProfile($0, framing: framing) }
    }

    static func probeEnhancementLayerType(demuxer: Demuxer, streamIndex: Int32, packetBudget: Int = auditPacketBudget, byteBudget: Int64 = Int64(walkByteBudget)) -> String? {
        guard let stream = demuxer.stream(at: streamIndex) else { return nil }
        let framing = hevcFraming(for: stream)
        return walkStream(demuxer: demuxer, streamIndex: streamIndex, packetBudget: packetBudget, byteBudget: byteBudget) {
            DoviRpuConverter.enhancementLayerType($0, framing: framing)
        }
    }

    static func walkExhausted(packetsRead: Int, bytesRead: Int, packetBudget: Int) -> Bool {
        let (fuse, overflow) = packetBudget.multipliedReportingOverflow(by: foreignPacketFuseMultiplier)
        return packetsRead >= (overflow ? Int.max : fuse) || bytesRead >= walkByteBudget
    }

    public static func rpuCorrection(url: URL, extraHeaders: [String: String] = [:]) -> Int? {
        let demuxer = Demuxer()
        do { try demuxer.open(url: url, extraHeaders: extraHeaders, profile: .playback) } catch { demuxer.close(); return nil }
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx), let codecpar = stream.pointee.codecpar else {
            demuxer.close(); return nil
        }
        let record = AetherEngine.dvConfig(stream: stream)
        let contradicted = recordIsContradicted(codecID: codecpar.pointee.codec_id, dvProfile: record?.profile,
                                                colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space)
        demuxer.close()
        return contradicted ? correctedProfile(record: record?.profile, rpu: rpuProfileOfSource(url: url, extraHeaders: extraHeaders)) : nil
    }
}

/// Sodalite#245: decides when the forced Profile 5 route yields to the source's own HDR10+.
enum ForcedDolbyVisionHDR10Plus {
    static let headPacketBudget = 8

    static func scansHead(
        forceDolbyVisionOnNonDVDisplay: Bool, preferHDR10Plus: Bool, displayTakesDolbyVision: Bool,
        dolbyVisionHandling: DolbyVisionHandling, codecID: AVCodecID, dvProfile: Int?, dvBLCompatID: Int?,
        isLive: Bool, isSourceSeekable: Bool, hdr10PlusHandling: HDR10PlusHandling
    ) -> Bool {
        guard hdr10PlusHandling == .keep, forceDolbyVisionOnNonDVDisplay, preferHDR10Plus,
              !displayTakesDolbyVision, dolbyVisionHandling == .automatic, codecID == AV_CODEC_ID_HEVC,
              !isLive, isSourceSeekable else { return false }
        return dvProfile == 7 || (dvProfile == 8 && dvBLCompatID != 4 && dvBLCompatID != 2)
    }

    static func yieldsToHDR10Plus(preferHDR10Plus: Bool, sourceCarriesHDR10Plus: Bool, hdr10PlusHandling: HDR10PlusHandling) -> Bool {
        preferHDR10Plus && sourceCarriesHDR10Plus && hdr10PlusHandling == .keep
    }

    static func headCarriesHDR10Plus(demuxer: Demuxer, streamIndex: Int32, packetBudget: Int = headPacketBudget) -> Bool {
        guard let stream = demuxer.stream(at: streamIndex), let codecpar = stream.pointee.codecpar else { return false }
        let cp = UnsafePointer(codecpar)
        return DolbyVisionRecordAudit.walkStream(demuxer: demuxer, streamIndex: streamIndex, packetBudget: packetBudget) {
            HDR10PlusMetadataScan.packetCarriesHDR10Plus($0, codecParameters: cp) ? true : nil
        } ?? false
    }
}
