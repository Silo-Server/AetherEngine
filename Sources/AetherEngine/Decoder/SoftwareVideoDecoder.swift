import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswscale

/// libavcodec software video decoder (AV1/dav1d, VP9 fallback, interlaced H.264, legacy codecs)
/// with GPU P010 + AV1 film grain conversion, optional VideoToolbox hwaccel, and deinterlace/IVTC.
final class SoftwareVideoDecoder: VideoDecodingPipeline, @unchecked Sendable {
    struct DecodedFormatKey: Equatable {
        var pixelFormat: Int32, color: ColorDescription, pixelBufferType: OSType = 0, deinterlace: VideoDeinterlace? = nil
    }

    struct OutputFormat: Equatable {
        var tenBit: Bool, fullRange: Bool
        var pixelFormatType: OSType {
            switch (tenBit, fullRange) {
            case (false, false): kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            case (false, true): kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            case (true, false): kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            case (true, true): kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            }
        }
        var swscaleFormat: AVPixelFormat { tenBit ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12 }
    }

    enum PacketSendDisposition: Equatable { case accepted, drainAndRetry, dropped }
    final class VideoToolboxChoice: @unchecked Sendable { var chosen = false, refused = false }

    private struct PendingConversion {
        let converter: GPUFrameConverter, frame: UnsafeMutablePointer<AVFrame>
        let pixelBuffer: CVPixelBuffer, format: AVPixelFormat
    }

    private final class HeldFrame: @unchecked Sendable {
        let frame: UnsafeMutablePointer<AVFrame>
        init?(cloning source: UnsafeMutablePointer<AVFrame>) {
            guard let clone = av_frame_clone(source) else { return nil }
            frame = clone
        }
        deinit { var f: UnsafeMutablePointer<AVFrame>? = frame; av_frame_free(&f) }
    }

    private struct SkipState: Sendable { var skipUntilPTS: CMTime? = nil; var framesDecoded: UInt64 = 0 }
    private struct DeliveryState: Sendable { var handler: DecodedFrameHandler? = nil; var epoch: UInt64 = 0 }

    private let lock = NSLock()
    private let skipState = OSAllocatedUnfairLock(initialState: SkipState())
    private let deliveryState = OSAllocatedUnfairLock(initialState: DeliveryState())
    @inline(__always) private func sync<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var swsContext: UnsafeMutablePointer<SwsContext>?
    private var decodeFrame: UnsafeMutablePointer<AVFrame>?
    private var filteredFrame: UnsafeMutablePointer<AVFrame>?
    private var hardwareTransferFrame: UnsafeMutablePointer<AVFrame>?
    private var timeBase = AVRational(num: 1, den: 90000)

    var onFrame: DecodedFrameHandler?
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?
    var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)?
    var onCacheTiming: (@Sendable (UInt64, Int64, Int64) -> Void)?
    var overlapsGPUConversion = false
    var deinterlaceConfig = DeinterlaceConfig()
    var decodesSingleThreaded = false
    var activeProcessorCount = ProcessInfo.processInfo.activeProcessorCount
    private(set) var threadCount = 0
    var prefersVideoToolbox = false
    /// For a live source, which is joined in the middle. The pictures shown before the first keyframe can refer to ones
    /// that never came. libavcodec leaves them out itself, except in MPEG-2 coded as single fields, where it draws grey blocks.
    var skipsPicturesBeforeFirstKeyframe = false

    var skipUntilPTS: CMTime? {
        get { skipState.withLock { $0.skipUntilPTS } }
        set { skipState.withLock { $0.skipUntilPTS = newValue } }
    }
    var framesDecoded: UInt64 { skipState.withLock { $0.framesDecoded } }
    var feedEpoch: UInt64 { sync { _feedEpoch } }
    var gpuConversionCounts: (converted: Int, grained: Int, copied: Int)? { sync { gpuConverter?.counts } }
    var convertsInPipeline: Bool { sync { conversionPipeline != nil } }

    private var _feedEpoch: UInt64 = 0
    /// Set by every open and every flush where pictures are to be skipped.
    private var awaitsFirstKeyframe = false
    private var seenHDR10Plus = false, use10Bit = false, attachesAV1DolbyVisionRPU = false
    private var decodedFormatKey: DecodedFormatKey?, reportedFormatKey: DecodedFormatKey?
    private var streamSAR = AVRational(num: 1, den: 1), latchedSAR: AVRational?, latchedSARDict: CFDictionary?
    private var loggedSARLatch = false, loggedSARReject = false
    private let rpuTable = AV1DolbyVisionRPUTable(logPrefix: "[SWDecoder]")
    private var gpuConverter: GPUFrameConverter?, conversionPipeline: PipelinedFrameStage?, pendingConversion: PendingConversion?
    private var submitStarted: UInt64 = 0
    private var pixelBufferPool: CVPixelBufferPool?, poolWidth = 0, poolHeight = 0
    private var poolFormat = OutputFormat(tenBit: false, fullRange: false), loggedOutputFormat: OutputFormat?
    private let deinterlacer = DeinterlaceFilter()
    private var deinterlaceTiming = DeinterlaceTimingWindow()
    private let videoToolboxChoice = VideoToolboxChoice()
    private var videoToolboxDevice: UnsafeMutablePointer<AVBufferRef>?
    private var videoToolboxParameters: UnsafeMutablePointer<AVCodecParameters>?
    private var videoToolboxFrames = 0, videoToolboxFailures = 0, loggedVideoToolboxRefusal = false
    private var containerColor = ColorDescription.unspecified
    private var containerHDR10 = HDR10StaticMetadataSEI.Values.none, streamHDR10 = HDR10StaticMetadataSEI.Values.none
    private var droppedUntimestampedFields = 0, repairedTimestamps = 0
    private var transferSession: VTPixelTransferSession?, loggedTransferFailure = false, loggedSendFailure = false

    private static func elapsedMs(since startNs: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000 }
    nonisolated static let videoToolboxFailuresBeforeSoftware = 6

    nonisolated static func usesVideoToolbox(
        preferred: Bool, codecID: AVCodecID, singleThreaded: Bool, h264Profile: Int32 = AV_PROFILE_UNKNOWN,
        pixelFormat: Int32 = -1, hevcHardwareRefused: Bool = false,
        nativeRendersNon420H264: Bool = VideoRoutingPolicy.nativeRendersNon420H264
    ) -> Bool {
        guard preferred, !singleThreaded else { return false }
        switch codecID {
        case AV_CODEC_ID_HEVC: return !hevcHardwareRefused
        case AV_CODEC_ID_H264: return nativeRendersNon420H264 || !VideoRoutingPolicy.h264ChromaIsNot420(profile: h264Profile, pixelFormat: pixelFormat)
        default: return false
        }
    }

    nonisolated static func leavesVideoToolbox(chosen: Bool, framesFromIt: Int, failures: Int) -> Bool {
        chosen && framesFromIt == 0 && failures >= videoToolboxFailuresBeforeSoftware
    }

    private static let choosesVideoToolbox: @convention(c) (UnsafeMutablePointer<AVCodecContext>?, UnsafePointer<AVPixelFormat>?) -> AVPixelFormat = { ctx, fmts in
        guard let fmts else { return AV_PIX_FMT_NONE }
        let choice = ctx?.pointee.opaque.map { Unmanaged<VideoToolboxChoice>.fromOpaque($0).takeUnretainedValue() }
        var i = 0
        while fmts[i] != AV_PIX_FMT_NONE {
            if fmts[i] == AV_PIX_FMT_VIDEOTOOLBOX { choice?.chosen = true; choice?.refused = false; return fmts[i] }
            i += 1
        }
        choice?.refused = true
        return FFmpegDecoderContext.softwareOnlyGetFormat(ctx, fmts)
    }

    nonisolated static func playbackThreadCount(activeProcessorCount: Int) -> Int { max(1, min(16, activeProcessorCount)) }

    /// Right-sizes dav1d threads and `max_frame_delay` by resolution to cap in-flight frame RAM at <=1080p.
    nonisolated static func av1PlaybackThreading(activeProcessorCount: Int, width: Int32, height: Int32) -> (threads: Int, maxFrameDelay: Int) {
        let cores = playbackThreadCount(activeProcessorCount: activeProcessorCount)
        let pixels = Int64(max(0, width)) * Int64(max(0, height))
        let t = pixels > 0 && pixels <= 2_304_000 ? min(cores, 4) : min(cores, 8)
        return (t, min(t, pixels > 0 && pixels <= 2_304_000 ? 2 : 4))
    }

    nonisolated static func outputFormat(pixelFormat: Int32, colorRange: AVColorRange, streamIs10Bit: Bool) -> OutputFormat {
        let format = AVPixelFormat(rawValue: pixelFormat)
        let depth = av_pix_fmt_desc_get(format)?.pointee.comp.0.depth ?? 8
        let yuvj = format == AV_PIX_FMT_YUVJ420P || format == AV_PIX_FMT_YUVJ422P || format == AV_PIX_FMT_YUVJ444P || format == AV_PIX_FMT_YUVJ440P
        return OutputFormat(tenBit: streamIs10Bit || depth > 8, fullRange: colorRange == AVCOL_RANGE_JPEG && !yuvj)
    }

    nonisolated static func decodedPixelFormat(_ f: UnsafePointer<AVFrame>) -> Int32 {
        guard f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue,
              let data = f.pointee.hw_frames_ctx?.pointee.data else { return f.pointee.format }
        return UnsafeRawPointer(data).assumingMemoryBound(to: AVHWFramesContext.self).pointee.sw_format.rawValue
    }

    static func repairedPTS(pts: Int64, bestEffort: Int64) -> Int64? { pts == Int64.min && bestEffort != Int64.min ? bestEffort : nil }
    nonisolated static func disposition(forSendResult ret: Int32) -> PacketSendDisposition { ret >= 0 ? .accepted : (ret == FFmpegErr.eagain ? .drainAndRetry : .dropped) }

    // MARK: - Open

    func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws {
        self.onFrame = onFrame
        deinterlacer.config = deinterlaceConfig
        guard let codecpar = stream.pointee.codecpar else { throw VideoDecoderError.noCodecParameters }
        timeBase = stream.pointee.time_base
        streamSAR = Self.declaredStreamSAR(bitstream: codecpar.pointee.sample_aspect_ratio, container: stream.pointee.sample_aspect_ratio)
        latchedSAR = nil; latchedSARDict = nil; loggedSARLatch = false; loggedSARReject = false
        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else {
            throw VideoDecoderError.unsupportedCodec(id: codecpar.pointee.codec_id.rawValue)
        }

        gpuConverter = (GPUFrameConverter.enabled && codecpar.pointee.codec_id == AV_CODEC_ID_AV1
                        && codecpar.pointee.format == AV_PIX_FMT_YUV420P10LE.rawValue) ? GPUFrameConverter() : nil

        var hardwareContext: UnsafeMutablePointer<AVCodecContext>?
        if Self.usesVideoToolbox(
            preferred: prefersVideoToolbox, codecID: codecpar.pointee.codec_id, singleThreaded: decodesSingleThreaded,
            h264Profile: codecpar.pointee.profile, pixelFormat: codecpar.pointee.format,
            hevcHardwareRefused: prefersVideoToolbox && codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
                && VTCapabilityProbe.hardwareDecodeVerdict(codecpar: codecpar) == .unsupported
        ), av_hwdevice_ctx_create(&videoToolboxDevice, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0,
           videoToolboxDevice != nil {
            videoToolboxParameters = avcodec_parameters_alloc()
            if let copied = videoToolboxParameters, avcodec_parameters_copy(copied, codecpar) >= 0 {
                do { hardwareContext = try openCodecContext(codec: codec, codecpar: codecpar, hardware: true) }
                catch { EngineLog.emitLazy("[SWDecoder] VideoToolbox hwaccel did not open (\(error)); libavcodec decodes in software", category: .swPlayback) }
            }
        }
        let ctx: UnsafeMutablePointer<AVCodecContext>
        if let hardwareContext { ctx = hardwareContext }
        else { releaseVideoToolbox(); ctx = try openCodecContext(codec: codec, codecpar: codecpar, hardware: false) }
        codecContext = ctx; threadCount = Int(ctx.pointee.thread_count); armKeyframeWait(ctx)

        conversionPipeline = nil
        if gpuConverter != nil, overlapsGPUConversion, !decodesSingleThreaded {
            deliveryState.withLock { $0.handler = onFrame; $0.epoch = _feedEpoch }
            conversionPipeline = PipelinedFrameStage(
                depth: GPUFrameConverter.slotCount,
                stamp: { [weak self] in self?.deliveryState.withLock { $0.epoch } ?? 0 },
                isCurrent: { [weak self] epoch in self?.deliveryState.withLock { $0.epoch } == epoch },
                deliver: { [weak self] buf, pts, hdr10Plus in self?.deliveryState.withLock { $0.handler }?(buf, pts, hdr10Plus) },
                begin: { [weak self] _, _, _ in self?.beginPendingConversion() ?? .passThrough })
        }

        containerColor = ColorDescription(codecpar: codecpar)
        containerHDR10 = codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084 ? HDR10StaticMetadataSEI.fromCodedSideData(codecpar) : .none
        use10Bit = codecpar.pointee.bits_per_raw_sample > 8 || ColorAttachments.isHDRTransfer(codecpar.pointee.color_trc)
        attachesAV1DolbyVisionRPU = AV1DolbyVisionRPU.carriesProfile10_1(stream: stream)

        EngineLog.emitLazy(
            "[SWDecoder] Opened: \(codecpar.pointee.width)x\(codecpar.pointee.height), codec=\(String(cString: codec.pointee.name)), threads=\(ctx.pointee.thread_count), \(use10Bit ? "10-bit" : "8-bit")"
            + (videoToolboxParameters != nil ? ", VideoToolbox hwaccel" : "")
            + (attachesAV1DolbyVisionRPU ? ", Dolby Vision 10.1 (RPU attached per frame)" : "")
            + (gpuConverter != nil ? ", P010 and film grain on the GPU" : "")
            + (conversionPipeline != nil ? " (\(GPUFrameConverter.slotCount) frames in flight)" : ""),
            category: .swPlayback)
    }

    private func openCodecContext(codec: UnsafePointer<AVCodec>, codecpar: UnsafePointer<AVCodecParameters>, hardware: Bool) throws -> UnsafeMutablePointer<AVCodecContext> {
        var options: [String: String] = hardware ? [:] : ["hwaccel": "none"]
        let isAV1 = codecpar.pointee.codec_id == AV_CODEC_ID_AV1
        let av1 = isAV1 ? Self.av1PlaybackThreading(activeProcessorCount: activeProcessorCount, width: codecpar.pointee.width, height: codecpar.pointee.height) : nil
        if let av1, !hardware { options["max_frame_delay"] = decodesSingleThreaded ? "1" : String(av1.maxFrameDelay) }
        do {
            return try FFmpegDecoderContext.open(codec: codec, codecpar: codecpar, maxPixels: FFmpegDecoderContext.maxVideoPixels, options: options) { ctx in
                if hardware, let device = videoToolboxDevice {
                    ctx.pointee.hw_device_ctx = av_buffer_ref(device)
                    ctx.pointee.opaque = Unmanaged.passUnretained(videoToolboxChoice).toOpaque()
                    ctx.pointee.get_format = Self.choosesVideoToolbox
                } else {
                    ctx.pointee.get_format = FFmpegDecoderContext.softwareOnlyGetFormat
                }
                if decodesSingleThreaded || hardware {
                    ctx.pointee.thread_count = 1; ctx.pointee.thread_type = 0
                } else {
                    ctx.pointee.thread_count = Int32(av1?.threads ?? Self.playbackThreadCount(activeProcessorCount: activeProcessorCount))
                    ctx.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
                }
                if gpuConverter != nil { ctx.pointee.export_side_data |= Int32(AV_CODEC_EXPORT_DATA_FILM_GRAIN) }
                if onCacheTiming != nil { ctx.pointee.flags |= AV_CODEC_FLAG_COPY_OPAQUE }
            }
        } catch FFmpegDecoderContext.Failure.allocation { throw VideoDecoderError.sessionCreationFailed(status: -1) }
        catch FFmpegDecoderContext.Failure.parameters { throw VideoDecoderError.noCodecParameters }
        catch { throw VideoDecoderError.sessionCreationFailed(status: -2) }
    }

    private func releaseVideoToolbox() {
        if videoToolboxDevice != nil { av_buffer_unref(&videoToolboxDevice) }
        if videoToolboxParameters != nil { avcodec_parameters_free(&videoToolboxParameters) }
    }

    private func leaveVideoToolboxIfItFails() {
        sync {
            guard let par = videoToolboxParameters, codecContext != nil,
                  Self.leavesVideoToolbox(chosen: videoToolboxChoice.chosen && !videoToolboxChoice.refused, framesFromIt: videoToolboxFrames, failures: videoToolboxFailures),
                  let codec = avcodec_find_decoder(par.pointee.codec_id),
                  let sw = try? openCodecContext(codec: codec, codecpar: par, hardware: false) else { return }
            avcodec_free_context(&codecContext); codecContext = sw; releaseVideoToolbox()
            EngineLog.emitLazy("[SWDecoder] VideoToolbox failed \(videoToolboxFailures) packets before its first frame; libavcodec decodes in software from the next keyframe", category: .swPlayback)
        }
    }

    private func noteVideoToolboxFailure() {
        if videoToolboxParameters != nil, videoToolboxFrames == 0, videoToolboxChoice.chosen, !videoToolboxChoice.refused { videoToolboxFailures += 1 }
    }

    private func noteDecodedFrame(_ f: UnsafeMutablePointer<AVFrame>) {
        guard videoToolboxParameters != nil else { return }
        if f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            videoToolboxFrames += 1
            if videoToolboxFrames == 1 { EngineLog.emitLazy("[SWDecoder] VideoToolbox decodes: first hardware frame \(f.pointee.width)x\(f.pointee.height)", category: .swPlayback) }
        } else if !loggedVideoToolboxRefusal {
            loggedVideoToolboxRefusal = true
            let name = av_get_pix_fmt_name(AVPixelFormat(rawValue: f.pointee.format)).map { String(cString: $0) } ?? "?"
            EngineLog.emitLazy("[SWDecoder] VideoToolbox refused \(f.pointee.width)x\(f.pointee.height) \(name); libavcodec decodes in software", category: .swPlayback)
        }
    }

    private func softwareCopy(of f: UnsafeMutablePointer<AVFrame>) -> UnsafeMutablePointer<AVFrame>? {
        if hardwareTransferFrame == nil { hardwareTransferFrame = av_frame_alloc() }
        guard let copy = hardwareTransferFrame else { return nil }
        av_frame_unref(copy)
        guard av_hwframe_transfer_data(copy, f, 0) >= 0, av_frame_copy_props(copy, f) >= 0 else { av_frame_unref(copy); return nil }
        return copy
    }

    // MARK: - Decode & Drain

    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64? = nil) {
        if attachesAV1DolbyVisionRPU, let data = packet.pointee.data, packet.pointee.size > 0 {
            rpuTable.store(temporalUnit: UnsafePointer(data), size: Int(packet.pointee.size),
                           pts: SourceTimestampBounds.cmTime(ticks: packet.pointee.pts, timeBase: timeBase))
        }
        guard let (ctx, firstRet) = sync({ () -> (UnsafeMutablePointer<AVCodecContext>, Int32)? in
            guard epoch == nil || epoch == _feedEpoch, let ctx = codecContext else { return nil }
            if awaitsFirstKeyframe { skipPicturesLocked(before: packet) }
            let timing = deinterlacer.isActive
            let t0 = timing ? DispatchTime.now().uptimeNanoseconds : 0
            let ret = avcodec_send_packet(ctx, packet)
            if timing { deinterlaceTiming.addDecode(ms: Self.elapsedMs(since: t0)) }
            return (ctx, ret)
        }) else { return }

        var sendRet = firstRet
        if Self.disposition(forSendResult: sendRet) == .drainAndRetry {
            drainDecodedFrames()
            guard let retryRet = sync({ () -> Int32? in
                guard epoch == nil || epoch == _feedEpoch else { return nil }
                let timing = deinterlacer.isActive
                let t0 = timing ? DispatchTime.now().uptimeNanoseconds : 0
                let ret = codecContext != ctx ? FFmpegErr.einval : avcodec_send_packet(ctx, packet)
                if timing { deinterlaceTiming.addDecode(ms: Self.elapsedMs(since: t0)) }
                return ret
            }) else { return }
            sendRet = retryRet
        }
        if Self.disposition(forSendResult: sendRet) == .dropped {
            sync { noteVideoToolboxFailure() }
            if !loggedSendFailure {
                loggedSendFailure = true
                EngineLog.emitLazy("[SWDecoder] send_packet returned \(sendRet); packet dropped (logged once)", category: .swPlayback)
            }
        }
        drainDecodedFrames()
        leaveVideoToolboxIfItFails()
    }

    private func armKeyframeWait(_ ctx: UnsafeMutablePointer<AVCodecContext>) {
        awaitsFirstKeyframe = skipsPicturesBeforeFirstKeyframe && ctx.pointee.codec_id == AV_CODEC_ID_MPEG2VIDEO
    }

    /// A later threshold stays: it is a seek's target.
    private func skipPicturesLocked(before packet: UnsafeMutablePointer<AVPacket>) {
        guard packet.pointee.flags & AV_PKT_FLAG_KEY != 0 else { return }
        let start = SourceTimestampBounds.cmTime(ticks: packet.pointee.pts, timeBase: timeBase)
        guard start.isValid else { return }
        awaitsFirstKeyframe = false
        skipState.withLock { $0.skipUntilPTS = $0.skipUntilPTS.map { CMTimeMaximum($0, start) } ?? start }
    }

    private func drainDecodedFrames() {
        guard let (ctx, f) = sync({ () -> (UnsafeMutablePointer<AVCodecContext>, UnsafeMutablePointer<AVFrame>)? in
            guard let ctx = codecContext else { return nil }
            if decodeFrame == nil { decodeFrame = av_frame_alloc() }
            return decodeFrame.map { (ctx, $0) }
        }) else { return }

        while sync({ () -> Bool in
            guard codecContext == ctx, decodeFrame == f else { return false }
            let timing = deinterlacer.isActive
            let t0 = timing ? DispatchTime.now().uptimeNanoseconds : 0
            let ret = avcodec_receive_frame(ctx, f)
            let receiveMs = timing ? Self.elapsedMs(since: t0) : 0
            guard ret >= 0 else {
                if ret != FFmpegErr.eagain, ret != FFmpegErr.eof { noteVideoToolboxFailure() }
                if timing { deinterlaceTiming.addDecode(ms: receiveMs) }
                return false
            }
            processDecodedFrameLocked(f, receiveMs: receiveMs)
            return true
        }) {}
    }

    private func processDecodedFrameLocked(_ f: UnsafeMutablePointer<AVFrame>, receiveMs: Double) {
        noteDecodedFrame(f)
        ColorDescription.backfill(frame: f, container: containerColor)
        decodedFormatKey = DecodedFormatKey(pixelFormat: Self.decodedPixelFormat(f), color: ColorDescription(frame: f))
        if f.pointee.nb_side_data > 0 { streamHDR10 = HDR10StaticMetadataSEI.fromFrameSideData(f).filling(from: streamHDR10) }
        if let repaired = Self.repairedPTS(pts: f.pointee.pts, bestEffort: f.pointee.best_effort_timestamp) {
            f.pointee.pts = repaired; repairedTimestamps += 1
            if repairedTimestamps == 1 || repairedTimestamps % 250 == 0 {
                EngineLog.emitLazy("[SWDecoder] repaired \(repairedTimestamps) frame timestamp(s) from best_effort_timestamp", category: .swPlayback)
            }
        }
        if let onCacheTiming, let (sourceEpoch, pos) = SoftwarePacketCacheIdentity.identity(f) { onCacheTiming(sourceEpoch, pos, f.pointee.pts) }
        if let onA53 = onA53Captions, let sd = av_frame_get_side_data(f, AV_FRAME_DATA_A53_CC),
           let sdData = sd.pointee.data, sd.pointee.size >= 3, f.pointee.pts != Int64.min, timeBase.den > 0 {
            let triplets = CCDataParser.parseCCDataTriplets(bytes: sdData, count: Int(sd.pointee.size))
            if !triplets.isEmpty { onA53(triplets, Double(f.pointee.pts) * Double(timeBase.num) / Double(timeBase.den)) }
        }

        let isInterlaced = (f.pointee.flags & (1 << 3)) != 0
        if isInterlaced || deinterlacer.isActive { deinterlaceTiming.addDecode(ms: receiveMs) }
        if deinterlacer.isActive, deinterlacer.breaksInverseTelecineCadence(f, timeBase: timeBase) {
            if filteredFrame == nil { filteredFrame = av_frame_alloc() }
            if deinterlacer.sendEndOfStream() >= 0, let out = filteredFrame { emitFilteredFramesLocked(out) }
            deinterlacer.teardown()
        }
        if isInterlaced || deinterlacer.isActive,
           let field = f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue ? softwareCopy(of: f) : f {
            let buildsBefore = deinterlacer.graphBuilds, tEnsure = DispatchTime.now().uptimeNanoseconds
            let ready = deinterlacer.ensureGraph(frame: field, timeBase: timeBase)
            let ensureMs = Self.elapsedMs(since: tEnsure)
            if deinterlacer.graphBuilds != buildsBefore { deinterlaceTiming.addBuild(ms: ensureMs) } else { deinterlaceTiming.addPush(ms: ensureMs) }
            if ready {
                let tPush = DispatchTime.now().uptimeNanoseconds, pushRet = deinterlacer.push(field)
                deinterlaceTiming.addPush(ms: Self.elapsedMs(since: tPush))
                if pushRet >= 0 {
                    let active = deinterlacer.activeDeinterlace
                    decodedFormatKey?.deinterlace = active
                    let pts = f.pointee.pts; av_frame_unref(f)
                    if filteredFrame == nil { filteredFrame = av_frame_alloc() }
                    if let out = filteredFrame { emitFilteredFramesLocked(out) }
                    if let active {
                        let secs = pts != Int64.min && timeBase.den > 0 ? Double(pts) * Double(timeBase.num) / Double(timeBase.den) : nil
                        if let report = deinterlaceTiming.finishInput(label: DeinterlaceTimingWindow.label(for: active), ptsSeconds: secs) {
                            EngineLog.emitLazy(report.logLine, category: .swPlayback)
                        }
                    }
                    return
                }
            }
            deinterlaceTiming.discardPending()
        }
        emit(f, timeBase: timeBase)
        av_frame_unref(f)
    }

    private func emitFilteredFramesLocked(_ out: UnsafeMutablePointer<AVFrame>) {
        while true {
            let tPull = DispatchTime.now().uptimeNanoseconds
            let ret = deinterlacer.pull(into: out)
            deinterlaceTiming.addPull(ms: Self.elapsedMs(since: tPull))
            guard ret >= 0 else { deinterlacer.noteGraphError(afterPull: ret); break }
            deinterlaceTiming.addOutput()
            if out.pointee.pts == Int64.min {
                droppedUntimestampedFields += 1
                if droppedUntimestampedFields == 1 || droppedUntimestampedFields % 250 == 0 {
                    EngineLog.emitLazy("[SWDecoder] dropped \(droppedUntimestampedFields) untimestamped deinterlaced frame(s)", category: .swPlayback)
                }
                av_frame_unref(out); continue
            }
            emit(out, timeBase: deinterlacer.outputTimeBase, fromGraph: true)
            av_frame_unref(out)
        }
    }

    private func emit(_ f: UnsafeMutablePointer<AVFrame>, timeBase tb: AVRational, fromGraph: Bool = false) {
        autoreleasepool { emitInner(f, timeBase: tb, fromGraph: fromGraph) }
    }

    private func emitInner(_ f: UnsafeMutablePointer<AVFrame>, timeBase tb: AVRational, fromGraph: Bool) {
        let cmPTS = SourceTimestampBounds.cmTime(ticks: f.pointee.pts, timeBase: tb)
        let threshold: CMTime? = skipState.withLock { $0.framesDecoded &+= 1; return $0.skipUntilPTS }
        let rpu = attachesAV1DolbyVisionRPU ? rpuTable.take(for: cmPTS) : nil
        if let threshold, cmPTS.isValid {
            if CMTimeCompare(cmPTS, threshold) < 0 { return }
            skipState.withLock { if let cur = $0.skipUntilPTS, CMTimeCompare(cur, threshold) == 0 { $0.skipUntilPTS = nil } }
        }

        let pixelBuffer: CVPixelBuffer
        if f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            guard let raw = f.pointee.data.3 else { return }
            let src = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(raw)).takeUnretainedValue()
            let t0 = fromGraph ? DispatchTime.now().uptimeNanoseconds : 0
            let transferred = transferToOwnPool(src)
            if fromGraph { deinterlaceTiming.addTransfer(ms: Self.elapsedMs(since: t0)) }
            if let copied = transferred { pixelBuffer = copied }
            else {
                if !loggedTransferFailure { loggedTransferFailure = true; EngineLog.emitLazy("[SWDecoder] VT pixel transfer failed; passing filter pool buffer through", category: .swPlayback) }
                pixelBuffer = src
            }
            attachColorSpace(from: f, to: pixelBuffer)
            attachPixelAspectRatio(from: f, to: pixelBuffer)
        } else {
            let t0 = fromGraph ? DispatchTime.now().uptimeNanoseconds : 0
            let converted = convertFrameToPixelBuffer(f)
            if fromGraph { deinterlaceTiming.addConvert(ms: Self.elapsedMs(since: t0)) }
            guard let converted else { return }
            pixelBuffer = converted
        }
        if attachesAV1DolbyVisionRPU { AV1DolbyVisionRPUTable.attach(AV1DolbyVisionRPU.attachEnabled ? rpu : nil, to: pixelBuffer) }
        reportDecodedFormat(pixelBuffer: pixelBuffer)

        let hdr10Plus = extractHDR10PlusBytes(from: f)
        if hdr10Plus != nil, !seenHDR10Plus { seenHDR10Plus = true; onFirstHDR10PlusDetected?() }

        if let conversionPipeline {
            submitStarted = DispatchTime.now().uptimeNanoseconds
            conversionPipeline.submit(pixelBuffer, pts: cmPTS, hdr10Plus: hdr10Plus)
            pendingConversion = nil
        } else {
            onFrame?(pixelBuffer, cmPTS, hdr10Plus)
        }
    }

    private func beginPendingConversion() -> PipelinedFrameStage.Begun {
        guard let pending = pendingConversion else { return .passThrough }
        pendingConversion = nil
        let pb = pending.pixelBuffer
        guard let held = HeldFrame(cloning: pending.frame), let encoded = pending.converter.encode(pending.frame, into: pb) else {
            return scaleLocked(pending.frame, into: pb, format: pending.format) ? .passThrough : .drop
        }
        let heldMs = Double(DispatchTime.now().uptimeNanoseconds - submitStarted) / 1_000_000
        let converter = pending.converter, format = pending.format, buffer = UncheckedSendable(pb)
        return .later { resume in
            let cb = encoded.work.commandBuffer
            cb.addCompletedHandler { _ in
                let ok = converter.finished(encoded, heldMs: heldMs) || converter.convertOnCPU(held.frame, into: buffer.value, format: format)
                withExtendedLifetime(held) {}
                resume(ok ? .ready(buffer.value) : .drop)
            }
            cb.commit()
        }
    }

    func flush() { flush(resetFilterGraph: true) }

    func drainForEndOfStream() {
        guard let (ret, pipeline) = sync({ codecContext.map { (avcodec_send_packet($0, nil), conversionPipeline) } }), ret >= 0 else { return }
        drainDecodedFrames()
        sync {
            guard codecContext != nil, deinterlacer.isActive else { return }
            if deinterlacer.sendEndOfStream() >= 0 {
                if filteredFrame == nil { filteredFrame = av_frame_alloc() }
                if let out = filteredFrame { emitFilteredFramesLocked(out) }
            }
            deinterlacer.teardown(); deinterlaceTiming.noteDiscontinuity()
        }
        pipeline?.settle()
    }

    func flush(resetFilterGraph: Bool) {
        let pipeline: PipelinedFrameStage? = sync {
            _feedEpoch &+= 1
            deliveryState.withLock { $0.epoch = _feedEpoch }
            if resetFilterGraph { deinterlacer.teardown() }
            deinterlaceTiming.noteDiscontinuity(); rpuTable.removeAll()
            if let ctx = codecContext { avcodec_flush_buffers(ctx); armKeyframeWait(ctx) }
            return conversionPipeline
        }
        pipeline?.settle()
    }

    private func extractHDR10PlusBytes(from frame: UnsafeMutablePointer<AVFrame>) -> Data? {
        guard frame.pointee.nb_side_data > 0, let sideData = frame.pointee.side_data else { return nil }
        for i in 0..<Int(frame.pointee.nb_side_data) {
            guard let entry = sideData[i], entry.pointee.type == AV_FRAME_DATA_DYNAMIC_HDR_PLUS,
                  let raw = entry.pointee.data, entry.pointee.size > 0 else { continue }
            return raw.withMemoryRebound(to: AVDynamicHDRPlus.self, capacity: 1) { HDR10PlusMetadataScan.coreMediaPayload($0) }
        }
        return nil
    }

    func close() { close(settling: true) }

    private func close(settling: Bool) {
        let pipeline: PipelinedFrameStage? = sync {
            let p = conversionPipeline; conversionPipeline = nil; pendingConversion = nil
            deliveryState.withLock { $0.handler = nil }
            deinterlacer.teardown()
            if codecContext != nil { avcodec_free_context(&codecContext) }
            if swsContext != nil { sws_freeContext(swsContext); swsContext = nil }
            if decodeFrame != nil { av_frame_free(&decodeFrame) }
            if filteredFrame != nil { av_frame_free(&filteredFrame) }
            if hardwareTransferFrame != nil { av_frame_free(&hardwareTransferFrame) }
            gpuConverter = nil; releaseVideoToolbox()
            videoToolboxFrames = 0; videoToolboxFailures = 0; loggedVideoToolboxRefusal = false
            videoToolboxChoice.chosen = false; videoToolboxChoice.refused = false
            pixelBufferPool = nil; poolWidth = 0; poolHeight = 0; loggedOutputFormat = nil
            latchedSAR = nil; latchedSARDict = nil
            if let s = transferSession { VTPixelTransferSessionInvalidate(s); transferSession = nil }
            streamHDR10 = .none; onFrame = nil; onCacheTiming = nil
            return p
        }
        if settling { pipeline?.settle() }
    }

    deinit { close(settling: false) }

    // MARK: - Pool, Scaling & Metadata

    private func ensurePixelBufferPool(width: Int, height: Int, format: OutputFormat) -> CVPixelBufferPool? {
        if pixelBufferPool == nil || poolWidth != width || poolHeight != height || poolFormat != format {
            pixelBufferPool = nil
            let poolAttrs: NSDictionary = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
            let pbAttrs: NSDictionary = [
                kCVPixelBufferPixelFormatTypeKey: format.pixelFormatType,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs, pbAttrs, &pixelBufferPool)
            poolWidth = width; poolHeight = height; poolFormat = format
        }
        return pixelBufferPool
    }

    private func transferToOwnPool(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        if transferSession == nil {
            var s: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &s) == noErr, let s else { return nil }
            transferSession = s
        }
        guard let session = transferSession,
              let pool = ensurePixelBufferPool(width: CVPixelBufferGetWidth(src), height: CVPixelBufferGetHeight(src),
                                               format: OutputFormat(tenBit: use10Bit, fullRange: false)) else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess,
              let out = dst, VTPixelTransferSessionTransferImage(session, from: src, to: out) == noErr else { return nil }
        return out
    }

    private func reportDecodedFormat(pixelBuffer: CVPixelBuffer) {
        guard let onDecodedFormat, var key = decodedFormatKey else { return }
        key.pixelBufferType = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard key != reportedFormatKey else { return }
        reportedFormatKey = key
        onDecodedFormat(DecodedVideoFormat(
            frame: VideoStreamFormat(pixelFormat: AVPixelFormat(rawValue: key.pixelFormat), declaredBitDepth: 0, color: key.color,
                                     codecID: codecContext?.pointee.codec_id ?? AV_CODEC_ID_NONE,
                                     profile: codecContext?.pointee.profile ?? AV_PROFILE_UNKNOWN),
            pixelBufferFormat: DecodedVideoFormat.fourCC(key.pixelBufferType), deinterlace: key.deinterlace))
    }

    private func convertFrameToPixelBuffer(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let width = Int(frame.pointee.width), height = Int(frame.pointee.height)
        guard width > 0, height > 0 else { return nil }
        let fmt = Self.outputFormat(pixelFormat: frame.pointee.format, colorRange: frame.pointee.color_range, streamIs10Bit: use10Bit)
        if fmt != loggedOutputFormat {
            loggedOutputFormat = fmt
            let name = av_get_pix_fmt_name(AVPixelFormat(rawValue: frame.pointee.format)).map { String(cString: $0) } ?? "?"
            EngineLog.emitLazy("[SWDecoder] output \(fmt.tenBit ? "10-bit P010" : "8-bit NV12"), \(fmt.fullRange ? "full" : "video") range (frame \(name), color_range=\(frame.pointee.color_range.rawValue))", category: .swPlayback)
        }
        var pixelBuffer: CVPixelBuffer?
        guard let pool = ensurePixelBufferPool(width: width, height: height, format: fmt),
              CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
              let pb = pixelBuffer else { return nil }
        attachColorSpace(from: frame, to: pb)
        attachPixelAspectRatio(from: frame, to: pb)
        if let gpuConverter, fmt.tenBit, GPUFrameConverter.accepts(frame) {
            if conversionPipeline != nil {
                pendingConversion = PendingConversion(converter: gpuConverter, frame: frame, pixelBuffer: pb, format: fmt.swscaleFormat)
                return pb
            }
            if gpuConverter.convert(frame, into: pb) { return pb }
        }
        return scaleLocked(frame, into: pb, format: fmt.swscaleFormat) ? pb : nil
    }

    private func scaleLocked(_ frame: UnsafeMutablePointer<AVFrame>, into pb: CVPixelBuffer, format dstFmt: AVPixelFormat) -> Bool {
        swsContext = sws_getCachedContext(swsContext, frame.pointee.width, frame.pointee.height, AVPixelFormat(rawValue: frame.pointee.format),
                                          frame.pointee.width, frame.pointee.height, dstFmt, Int32(SWS_BILINEAR.rawValue), nil, nil, nil)
        guard let swsContext else { return false }
        Self.scale(frame, into: pb, with: swsContext)
        return true
    }

    static func scale(_ frame: UnsafeMutablePointer<AVFrame>, into pb: CVPixelBuffer, with swsContext: UnsafeMutablePointer<SwsContext>) {
        CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        var dstData: (UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?,
                      UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?) = (
            CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
            CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self), nil, nil, nil, nil, nil, nil)
        var dstLs: (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32) = (
            Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 0)), Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 1)), 0, 0, 0, 0, 0, 0)
        _ = withUnsafePointer(to: &frame.pointee.data) { sd in withUnsafePointer(to: &frame.pointee.linesize) { sl in
            withUnsafeMutablePointer(to: &dstData) { dd in withUnsafeMutablePointer(to: &dstLs) { dl in
                sws_scale(swsContext, UnsafeRawPointer(sd).assumingMemoryBound(to: UnsafePointer<UInt8>?.self),
                          UnsafeRawPointer(sl).assumingMemoryBound(to: Int32.self), 0, Int32(frame.pointee.height),
                          UnsafeMutableRawPointer(dd).assumingMemoryBound(to: UnsafeMutablePointer<UInt8>?.self),
                          UnsafeMutableRawPointer(dl).assumingMemoryBound(to: Int32.self))
            }}
        }}
    }

    private func attachColorSpace(from frame: UnsafeMutablePointer<AVFrame>, to pb: CVPixelBuffer) {
        let tags = ColorAttachments.presented(ColorDescription(frame: frame))
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, tags.primaries, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, tags.transfer, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, tags.matrix, .shouldPropagate)
        Self.attachChromaLocation(frame.pointee.chroma_location, to: pb)
        Self.setHDR10(frame.pointee.color_trc == AVCOL_TRC_SMPTE2084 ? streamHDR10.filling(from: containerHDR10) : .none, on: pb)
    }

    static func attachChromaLocation(_ location: AVChromaLocation, to pb: CVPixelBuffer) {
        CVBufferRemoveAttachment(pb, kCVImageBufferChromaLocationTopFieldKey)
        CVBufferRemoveAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey)
        guard ChromaSiting.isFourTwoZero(pb), let tag = chromaLocationTag(location) else { return }
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, tag, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey, tag, .shouldPropagate)
    }

    static func chromaLocationTag(_ location: AVChromaLocation) -> CFString? {
        switch location {
        case AVCHROMA_LOC_LEFT: kCVImageBufferChromaLocation_Left
        case AVCHROMA_LOC_CENTER: kCVImageBufferChromaLocation_Center
        case AVCHROMA_LOC_TOPLEFT: kCVImageBufferChromaLocation_TopLeft
        case AVCHROMA_LOC_TOP: kCVImageBufferChromaLocation_Top
        case AVCHROMA_LOC_BOTTOMLEFT: kCVImageBufferChromaLocation_BottomLeft
        case AVCHROMA_LOC_BOTTOM: kCVImageBufferChromaLocation_Bottom
        default: nil
        }
    }

    static func setHDR10(_ values: HDR10StaticMetadataSEI.Values, on pb: CVPixelBuffer) {
        if let md = values.masteringDisplay { CVBufferSetAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey, md as CFData, .shouldPropagate) }
        else { CVBufferRemoveAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey) }
        if let cll = values.contentLightLevel { CVBufferSetAttachment(pb, kCVImageBufferContentLightLevelInfoKey, cll as CFData, .shouldPropagate) }
        else { CVBufferRemoveAttachment(pb, kCVImageBufferContentLightLevelInfoKey) }
    }

    static func declaredStreamSAR(bitstream: AVRational, container: AVRational) -> AVRational {
        if container.num > 0, container.den > 0, container.num != container.den { return container }
        return bitstream.num > 0 && bitstream.den > 0 ? bitstream : container
    }

    static func resolveSAR(frame: AVRational, codecCtx: AVRational, stream: AVRational, width: Int32, height: Int32) -> AVRational? {
        if let s = PixelAspectPolicy.saneSAR(frame, width: width, height: height), s.num != s.den { return s }
        if let s = PixelAspectPolicy.saneSAR(codecCtx, width: width, height: height), s.num != s.den { return s }
        if let s = PixelAspectPolicy.saneSAR(stream, width: width, height: height), s.num != s.den { return s }
        return nil
    }

    static func sarForAttachment(resolved: AVRational?, latched: AVRational?) -> (attach: AVRational?, latch: AVRational?) {
        if let latched { return (latched, latched) }
        guard let resolved, resolved.num != resolved.den else { return (nil, nil) }
        return (resolved, resolved)
    }

    private func attachPixelAspectRatio(from frame: UnsafeMutablePointer<AVFrame>, to pb: CVPixelBuffer) {
        if let dict = latchedSARDict { CVBufferSetAttachment(pb, kCVImageBufferPixelAspectRatioKey, dict, .shouldPropagate); return }
        let ctxSAR = codecContext?.pointee.sample_aspect_ratio ?? AVRational(num: 0, den: 1)
        let w = frame.pointee.width, h = frame.pointee.height
        let resolved = Self.resolveSAR(frame: frame.pointee.sample_aspect_ratio, codecCtx: ctxSAR, stream: streamSAR, width: w, height: h)
        if resolved == nil, !loggedSARReject, latchedSAR == nil,
           let msg = Self.rejectedSARMessage(frame: frame.pointee.sample_aspect_ratio, ctx: ctxSAR, stream: streamSAR, width: w, height: h) {
            loggedSARReject = true; EngineLog.emitLazy(msg, category: .swPlayback)
        }
        let (attach, latch) = Self.sarForAttachment(resolved: resolved, latched: latchedSAR)
        latchedSAR = latch
        guard let sar = attach else { CVBufferRemoveAttachment(pb, kCVImageBufferPixelAspectRatioKey); return }
        let dict: CFDictionary = [kCVImageBufferPixelAspectRatioHorizontalSpacingKey: Int(sar.num),
                                  kCVImageBufferPixelAspectRatioVerticalSpacingKey: Int(sar.den)] as NSDictionary
        latchedSARDict = dict
        if !loggedSARLatch {
            loggedSARLatch = true; let fSAR = frame.pointee.sample_aspect_ratio
            EngineLog.emitLazy("[SWDecoder] SAR latched \(sar.num):\(sar.den) (frame=\(fSAR.num):\(fSAR.den) ctx=\(ctxSAR.num):\(ctxSAR.den) stream=\(streamSAR.num):\(streamSAR.den))", category: .swPlayback)
        }
        CVBufferSetAttachment(pb, kCVImageBufferPixelAspectRatioKey, dict, .shouldPropagate)
    }

    static func rejectedSARMessage(frame: AVRational, ctx: AVRational, stream: AVRational, width: Int32, height: Int32) -> String? {
        func rejected(_ sar: AVRational) -> Bool {
            PixelAspectPolicy.saneSAR(sar) != nil && PixelAspectPolicy.saneSAR(sar, width: width, height: height) == nil
        }
        guard let r = rejected(frame) ? frame : (rejected(ctx) ? ctx : (rejected(stream) ? stream : nil)) else { return nil }
        let aspect = PixelAspectPolicy.displayAspect(sar: r, width: width, height: height)
        return "[SWDecoder] SAR \(r.num):\(r.den) rejected on \(width)x\(height): "
            + String(format: "display aspect %.2f outside %.2f...%.2f", aspect, PixelAspectPolicy.minDisplayAspect, PixelAspectPolicy.maxDisplayAspect)
            + ", using square pixels (frame=\(frame.num):\(frame.den) ctx=\(ctx.num):\(ctx.den) stream=\(stream.num):\(stream.den))"
    }
}
