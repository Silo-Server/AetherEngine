import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import VideoToolbox
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswscale

/// Isolated, single-threaded FFmpeg decode context for still extraction (`FrameExtractor.decodeQueue`).
final class FrameDecodeContext: @unchecked Sendable {
    private let url: URL, openedHTTPHeaders: [String: String], requestHeaderStore: RequestHeaderStore?
    private var httpHeaders: [String: String] { requestHeaderStore?.current ?? openedHTTPHeaders }
    private let reader: IOReader?, formatHint: String?, allowsHardwareDecode: Bool, selectTitleID: Int?
    private let residentBudget: Duration, decryption: ClearKeyDecryption?
    private let toneMapper: HDRToneMapper, ownsToneMapper: Bool
    private var boundedReader: IOReader?, demuxer: Demuxer?
    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var hardwareDeviceContext: UnsafeMutablePointer<AVBufferRef>?
    private var swsContext: UnsafeMutablePointer<SwsContext>?
    private var vtTransferSession: VTPixelTransferSession?, vtDownscaleBuffer: CVPixelBuffer?
    private var vtDownscaleSpec: (width: Int, height: Int, format: OSType)?
    private var hardwareDecodeDisabled = false, loggedHardwareFallback = false
    private var videoStreamIndex: Int32 = -1, timeBase = AVRational(num: 1, den: 90000)
    private var presentationStartSeconds: Double?, streamSAR = AVRational(num: 1, den: 1)
    private var containerColor = ColorDescription.unspecified, permanentOpenFailure: FrameDecodeError?
    private(set) var isOpen = false, isHDR = false, isDolbyVisionNoBaseLayer = false
    private(set) var hardwareDecoderName: String?

    static let stillReadDeadlineSeconds: TimeInterval = 8
    static let pastDurationTolerance: Double = 1.0, clampBackoffSeconds: Double = 1.0
    var readDeadlineSeconds = stillReadDeadlineSeconds
    var openDecoderPixelArea: Int {
        guard isOpen, let codecContext else { return 0 }
        return max(0, Int(codecContext.pointee.width)) * max(0, Int(codecContext.pointee.height))
    }
    var bytesFetched: Int64 { demuxer?.avioBytesFetched ?? 0 }
    static func isHDRTransfer(_ trc: AVColorTransferCharacteristic) -> Bool { ColorAttachments.isHDRTransfer(trc) }
    static func yieldsStill(dolbyVisionNoBaseLayer: Bool) -> Bool { !dolbyVisionNoBaseLayer || AetherEngine.OptionalComponent.dolbyVisionStillReshaping.isBuiltIn }
    static func stillUsesHardware(allows: Bool, disabled: Bool, dvNoBaseLayer: Bool) -> Bool { allows && !disabled && !dvNoBaseLayer }
    static func stillExtractionThreadCount(activeProcessorCount: Int) -> Int { max(1, min(2, activeProcessorCount)) }
    static func clampOrigin(formatStartTime: Int64, videoStartSeconds: Double?) -> Double {
        formatStartTime != Int64.min ? Double(formatStartTime) / Double(AV_TIME_BASE) : (videoStartSeconds ?? 0)
    }
    static func clampSeekSeconds(requested: Double, duration: Double, start: Double = 0) -> Double {
        let origin = start.isFinite ? max(0, start) : 0
        guard duration > 0, requested > origin + duration + pastDurationTolerance else { return requested }
        return max(origin, origin + duration - clampBackoffSeconds)
    }
    static func isDVNoBaseLayer(codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        let count = Int(codecpar.pointee.nb_coded_side_data)
        guard count > 0, let sideData = codecpar.pointee.coded_side_data else { return false }
        for i in 0..<count {
            let item = sideData[i]
            guard item.type == AV_PKT_DATA_DOVI_CONF, let raw = item.data, item.size >= 8 else { continue }
            let r = raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { $0.pointee }
            let profile = Int(r.dv_profile)
            return VideoRoutingPolicy.hevcDolbyVisionHasIPTBase(profile) || (profile == 10 && r.dv_bl_signal_compatibility_id == 0)
        }
        return false
    }

    init(url: URL, httpHeaders: [String: String], selectTitleID: Int? = nil, allowsHardwareDecode: Bool = false,
         requestHeaderStore: RequestHeaderStore? = nil, decryption: ClearKeyDecryption? = nil) {
        self.url = url; openedHTTPHeaders = httpHeaders; self.requestHeaderStore = requestHeaderStore
        reader = nil; formatHint = nil; self.selectTitleID = selectTitleID; self.allowsHardwareDecode = allowsHardwareDecode
        residentBudget = .milliseconds(750); self.decryption = decryption; toneMapper = HDRToneMapper(); ownsToneMapper = true
    }
    init(reader: IOReader, formatHint: String?, selectTitleID: Int? = nil, allowsHardwareDecode: Bool = false,
         residentBudget: Duration = .milliseconds(750), decryption: ClearKeyDecryption? = nil, toneMapper: HDRToneMapper? = nil) {
        url = URL(string: "aether-custom://frame-extractor")!; openedHTTPHeaders = [:]; requestHeaderStore = nil
        self.reader = reader; self.formatHint = formatHint; self.selectTitleID = selectTitleID
        self.allowsHardwareDecode = allowsHardwareDecode || reader is DataIOReader
        self.residentBudget = residentBudget; self.decryption = decryption
        self.toneMapper = toneMapper ?? HDRToneMapper(); ownsToneMapper = toneMapper == nil
    }
    deinit { close(); reader?.close() }
    static func sourceFailure(_ failure: FrameDecodeError, probe: ProbeReport?) -> FrameDecodeError {
        switch probe?.stop {
        case .resolved, .probesize, .analyzeduration, .eof: failure
        case .readError, .stopped, .interrupted, nil: .streamAnalysisCutShort
        }
    }
    static func logOpenFailure(_ error: any Error) {
        EngineLog.emitLazy("[FrameExtractor] open failed: \(error)", category: .swPlayback, level: isPermanentOpenFailure(error) ? .verbose : .info)
    }
    static func isPermanentOpenFailure(_ error: any Error) -> Bool {
        switch error as? FrameDecodeError {
        case .noVideoStream, .noCodecParameters, .unsupportedCodec: true
        case .allocationFailed, .parametersCopyFailed, .decoderOpenFailed, .streamAnalysisCutShort, nil: false
        }
    }
    func ensureOpen(control: ProbeControl? = nil) throws {
        guard !isOpen else { return }
        if let permanentOpenFailure { throw permanentOpenFailure }
        do { try openInternal(control: control); isOpen = true } catch {
            close()
            if Self.isPermanentOpenFailure(error), let failure = error as? FrameDecodeError {
                permanentOpenFailure = failure
                EngineLog.emitLazy("[FrameExtractor] open failed permanently, stills off for this source: \(failure)", category: .swPlayback)
            }
            throw error
        }
    }
    private func releaseDecoder() {
        if codecContext != nil { avcodec_free_context(&codecContext) }
        if hardwareDeviceContext != nil { av_buffer_unref(&hardwareDeviceContext) }
        codecContext = nil; hardwareDeviceContext = nil; hardwareDecoderName = nil
    }
    func close() {
        releaseDecoder()
        if swsContext != nil { sws_freeContext(swsContext); swsContext = nil }
        if let s = vtTransferSession { VTPixelTransferSessionInvalidate(s); vtTransferSession = nil }
        vtDownscaleBuffer = nil; vtDownscaleSpec = nil
        if ownsToneMapper { toneMapper.reset() }
        demuxer?.close(); demuxer = nil; boundedReader?.close(); boundedReader = nil
        videoStreamIndex = -1; isHDR = false; isDolbyVisionNoBaseLayer = false; isOpen = false
    }

    private func openInternal(control: ProbeControl?) throws {
        let demuxer = Demuxer(), profile = DemuxerOpenProfile.stillExtraction.withDecryption(decryption)
        demuxer.probeControl = control
        if let control {
            let source: IOReader
            if let reader { source = reader }
            else if url.isFileURL {
                guard let file = FileIOReader(url: url) else { throw DemuxerError.openFailed(code: -1) }
                source = file; boundedReader = file
            } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                let http = ProbeHTTPReader(url: url, headers: httpHeaders, control: control, boundedWindowBytes: 64 * 1024)
                source = http; boundedReader = http
            } else { throw ProbeError.unsupportedURL }
            let counted = ProbeIOReader(reader: source, control: control)
            try control.check()
            if let http = source as? ProbeHTTPReader { try http.open() }
            try control.check()
            try demuxer.open(reader: counted, formatHint: formatHint, profile: profile, selectTitleID: selectTitleID)
            try control.check()
        } else if let reader {
            try demuxer.open(reader: reader, formatHint: formatHint, profile: profile, selectTitleID: selectTitleID)
        } else {
            try demuxer.open(url: url, extraHeaders: httpHeaders, profile: profile.withRequestHeaders(requestHeaderStore), selectTitleID: selectTitleID)
        }
        self.demuxer = demuxer

        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx) else { throw Self.sourceFailure(.noVideoStream, probe: demuxer.probeReport) }
        videoStreamIndex = videoIdx; timeBase = stream.pointee.time_base
        presentationStartSeconds = stream.pointee.start_time == Int64.min || timeBase.den <= 0
            ? nil : Double(stream.pointee.start_time) * Double(timeBase.num) / Double(timeBase.den)
        demuxer.discardAllStreamsExcept([videoIdx])

        guard let codecpar = stream.pointee.codecpar else { throw FrameDecodeError.noCodecParameters }
        let declared = SoftwareVideoDecoder.declaredStreamSAR(bitstream: codecpar.pointee.sample_aspect_ratio, container: stream.pointee.sample_aspect_ratio)
        if declared.num > 0, declared.den > 0 { streamSAR = declared }
        containerColor = ColorDescription(codecpar: codecpar)
        isHDR = Self.isHDRTransfer(codecpar.pointee.color_trc)
        isDolbyVisionNoBaseLayer = Self.isDVNoBaseLayer(codecpar: codecpar)
        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else { throw Self.sourceFailure(.unsupportedCodec, probe: demuxer.probeReport) }

        var openedHW = false
        if Self.stillUsesHardware(allows: allowsHardwareDecode, disabled: hardwareDecodeDisabled, dvNoBaseLayer: isDolbyVisionNoBaseLayer) {
            let ret = av_hwdevice_ctx_create(&hardwareDeviceContext, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0)
            if ret >= 0, hardwareDeviceContext != nil {
                do { codecContext = try makeCodecContext(codecpar: codecpar, codec: codec, useHardware: true); openedHW = true }
                catch { disableHardwareDecode("decoder open failed") }
            } else { disableHardwareDecode("device creation failed ret=\(ret)") }
        }
        if !openedHW {
            if hardwareDeviceContext != nil { av_buffer_unref(&hardwareDeviceContext) }
            hardwareDeviceContext = nil
            codecContext = try makeCodecContext(codecpar: codecpar, codec: codec, useHardware: false)
            logOpened(codecpar: codecpar, codec: codec, hardware: "none")
        }
    }

    private func makeCodecContext(codecpar: UnsafeMutablePointer<AVCodecParameters>, codec: UnsafePointer<AVCodec>,
                                  useHardware: Bool) throws -> UnsafeMutablePointer<AVCodecContext> {
        let hwDev = useHardware ? hardwareDeviceContext : nil
        do {
            return try FFmpegDecoderContext.open(codec: codec, codecpar: codecpar, maxPixels: FFmpegDecoderContext.maxVideoPixels,
                                                 options: useHardware ? [:] : ["hwaccel": "none"]) { ctx in
                if let hwDev {
                    ctx.pointee.hw_device_ctx = av_buffer_ref(hwDev)
                    ctx.pointee.get_format = { _, fmts in
                        guard let fmts else { return AV_PIX_FMT_NONE }
                        var fallback = AV_PIX_FMT_NONE, i = 0
                        while fmts[i] != AV_PIX_FMT_NONE {
                            if fmts[i] == AV_PIX_FMT_VIDEOTOOLBOX { return fmts[i] }
                            if fallback == AV_PIX_FMT_NONE { fallback = fmts[i] }
                            i += 1
                        }
                        return fallback
                    }
                } else { ctx.pointee.get_format = FFmpegDecoderContext.softwareOnlyGetFormat }
                ctx.pointee.thread_count = Int32(Self.stillExtractionThreadCount(activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount))
                ctx.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
            }
        } catch FFmpegDecoderContext.Failure.allocation { throw FrameDecodeError.allocationFailed }
        catch FFmpegDecoderContext.Failure.parameters(let code) { throw FrameDecodeError.parametersCopyFailed(code) }
        catch { throw FrameDecodeError.decoderOpenFailed }
    }

    private func disableHardwareDecode(_ reason: String) {
        hardwareDecodeDisabled = true; guard !loggedHardwareFallback else { return }; loggedHardwareFallback = true
        EngineLog.emitLazy("[FrameDecode] VideoToolbox unavailable; using software (\(reason))", category: .swPlayback)
    }
    private func logOpened(codecpar: UnsafeMutablePointer<AVCodecParameters>, codec: UnsafePointer<AVCodec>, hardware: String) {
        hardwareDecoderName = hardware; guard let ctx = codecContext else { return }
        EngineLog.emitLazy("[FrameDecode] Opened \(codecpar.pointee.width)x\(codecpar.pointee.height) codec=\(String(cString: codec.pointee.name)) threads=\(ctx.pointee.thread_count) hw=\(hardware)", category: .swPlayback)
    }
    private func noteDecoderNameIfNeeded(_ hardware: String) {
        guard hardwareDecoderName == nil, let stream = demuxer?.stream(at: videoStreamIndex),
              let codecpar = stream.pointee.codecpar, let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else { return }
        logOpened(codecpar: codecpar, codec: codec, hardware: hardware)
    }
    private func replaceHardwareDecoderWithSoftware(reason: String) -> Bool {
        disableHardwareDecode(reason); releaseDecoder()
        guard let stream = demuxer?.stream(at: videoStreamIndex), let codecpar = stream.pointee.codecpar,
              let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else { isOpen = false; return false }
        do {
            codecContext = try makeCodecContext(codecpar: codecpar, codec: codec, useHardware: false)
            logOpened(codecpar: codecpar, codec: codec, hardware: "none"); return true
        } catch { isOpen = false; return false }
    }
    func decodeFrame(
        at seconds: Double, mode: FrameMode, targetWidth: Int, maxSize: CGSize?, afterFirstFrame offsetSeconds: Double? = nil,
        isCancelled: () -> Bool, residentTarget: Double? = nil, reportResidentTime: ((Double, Bool) -> Void)? = nil,
        residentDeadline: ContinuousClock.Instant? = nil, reportDecodedTime: ((Double?) -> Void)? = nil, bounded: Bool = false
    ) -> CGImage? {
        guard isOpen, let ctx = codecContext, let demuxer,
              Self.yieldsStill(dolbyVisionNoBaseLayer: isDolbyVisionNoBaseLayer) else { return nil }
        let codecFastFlag: Int32 = 1 << 0
        ctx.pointee.skip_loop_filter = mode.isFrameAccurate ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        if mode.isFrameAccurate { ctx.pointee.flags2 &= ~codecFastFlag } else { ctx.pointee.flags2 |= codecFastFlag }
        demuxer.beginReadDeadline(secondsFromNow: readDeadlineSeconds); defer { demuxer.endReadDeadline() }
        avcodec_flush_buffers(ctx); ctx.pointee.skip_frame = AVDISCARD_DEFAULT
        let containerStart = Self.clampOrigin(formatStartTime: demuxer.formatStartTime, videoStartSeconds: presentationStartSeconds)
        let seekSeconds = Self.clampSeekSeconds(requested: seconds, duration: demuxer.duration, start: containerStart)
        if seekSeconds != seconds {
            EngineLog.emitLazy("[FrameExtractor] still past duration: t=\(String(format: "%.2f", seconds))s > duration=\(String(format: "%.2f", demuxer.duration))s; clamped to \(String(format: "%.2f", seekSeconds))s", category: .swPlayback)
        }
        if let residentTarget, mode == .snapshot {
            guard let start = presentationStartSeconds, abs(residentTarget - start) <= 12 else { return nil }
        }
        demuxer.seek(to: residentTarget == nil ? seekSeconds : 0)
        guard var targetPTS = Demuxer.ticks(forSeconds: residentTarget ?? seekSeconds, timeBase: timeBase) else { return nil }
        var offsetTicks: Int64?
        if let offsetSeconds {
            guard let ticks = Demuxer.ticks(forSeconds: max(0, offsetSeconds), timeBase: timeBase) else { return nil }
            offsetTicks = ticks
        }
        let deadline = residentDeadline ?? ContinuousClock.now.advanced(by: residentBudget)
        var packetCount = 0, frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc(), hardwareTransferFailure: Int32?
        guard frame != nil else { return nil }; defer { av_frame_free(&frame) }
        func makeImage(_ decodedFrame: UnsafeMutablePointer<AVFrame>) -> CGImage? {
            let isVT = decodedFrame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue
            noteDecoderNameIfNeeded(isVT ? "videotoolbox" : "none")
            let sar = resolvedSAR(frame: decodedFrame)
            let width = mode.usesTargetWidth ? targetWidth : Self.clampedWidth(frame: decodedFrame, sar: sar, maxSize: maxSize)
            if isVT, let rawPB = decodedFrame.pointee.data.3 {
                let srcPB = Unmanaged<CVPixelBuffer>.fromOpaque(rawPB).takeUnretainedValue()
                let srcW = Int(decodedFrame.pointee.width), srcH = Int(decodedFrame.pointee.height)
                if srcW > 0, srcH > 0, width > 0 {
                    let (dstW, dstH) = Self.displayDimensions(srcW: srcW, srcH: srcH, sar: sar, targetWidth: width)
                    if !isHDR, let img = downscaleVideoToolboxSDR(srcPB, frame: decodedFrame, srcW: srcW, srcH: srcH, dstW: dstW, dstH: dstH) { return img }
                    if isHDR, let img = downscaleVideoToolboxHDR(srcPB, frame: decodedFrame, srcW: srcW, srcH: srcH,
                                                                 dstW: dstW, dstH: dstH, highQuality: mode.isFrameAccurate) { return img }
                }
            }
            var transferred: UnsafeMutablePointer<AVFrame>?
            let f: UnsafeMutablePointer<AVFrame>
            if isVT {
                transferred = av_frame_alloc()
                guard let target = transferred else { return nil }
                let ret = av_hwframe_transfer_data(target, decodedFrame, 0)
                guard ret >= 0 else { hardwareTransferFailure = ret; av_frame_free(&transferred); return nil }
                let propRet = av_frame_copy_props(target, decodedFrame)
                guard propRet >= 0 else { hardwareTransferFailure = propRet; av_frame_free(&transferred); return nil }
                f = target
            } else { f = decodedFrame }
            defer { if transferred != nil { av_frame_free(&transferred) } }

            let fSar = resolvedSAR(frame: f)
            let fW = mode.usesTargetWidth ? targetWidth : Self.clampedWidth(frame: f, sar: fSar, maxSize: maxSize)
            #if DolbyVisionStillReshaping
            if isDolbyVisionNoBaseLayer, let img = DolbyVisionStillConverter.makeImage(frame: f, targetWidth: fW, sar: fSar) { return img }
            #endif
            if isHDR {
                var toned = toneMapper.toneMap(frame: f, targetWidth: fW, timeBase: timeBase, sar: fSar, highQuality: mode.isFrameAccurate)
                if toned != nil { defer { av_frame_free(&toned) }; if let img = Self.cgImageFromRGBAFrame(toned!) { return img } }
            }
            return convertToCGImage(frame: f, targetWidth: fW, highQuality: mode.isFrameAccurate)
        }

        var draining = false
        while true {
            if isCancelled() { return nil }
            if residentTarget != nil || bounded, (ContinuousClock.now >= deadline || packetCount >= 900) { return nil }
            if !draining {
                let pkt: UnsafeMutablePointer<AVPacket>?
                do { pkt = try demuxer.readPacket() } catch { return nil }
                guard let packet = pkt else { avcodec_send_packet(ctx, nil); draining = true; continue }
                packetCount += 1
                if packet.pointee.stream_index != videoStreamIndex { av_packet_unref(packet); av_packet_free_safe(packet); continue }
                let sendRet = avcodec_send_packet(ctx, packet)
                av_packet_unref(packet); av_packet_free_safe(packet)
                guard sendRet >= 0 else { continue }
            }
            while true {
                if isCancelled() { return nil }
                let recvRet = avcodec_receive_frame(ctx, frame)
                if recvRet == FFmpegErr.eagain { if draining { return nil }; break }
                if recvRet == FFmpegErr.eof { return nil }
                guard recvRet >= 0, let f = frame else { if draining { return nil }; break }
                ColorDescription.backfill(frame: f, container: containerColor)
                if let ticks = offsetTicks, f.pointee.pts != Int64.min { targetPTS = f.pointee.pts + ticks; offsetTicks = nil }
                if !mode.accepts(framePTS: f.pointee.pts, targetPTS: targetPTS) { continue }
                if isCancelled() { return nil }
                let image = makeImage(f)
                if let err = hardwareTransferFailure {
                    guard replaceHardwareDecoderWithSoftware(reason: "frame transfer failed ret=\(err)") else { return nil }
                    return decodeFrame(at: seconds, mode: mode, targetWidth: targetWidth, maxSize: maxSize,
                                       afterFirstFrame: offsetSeconds, isCancelled: isCancelled,
                                       residentTarget: residentTarget, reportResidentTime: reportResidentTime,
                                       residentDeadline: deadline, reportDecodedTime: reportDecodedTime, bounded: bounded)
                }
                if let residentTarget {
                    guard f.pointee.pts != Int64.min else { return nil }
                    let raw = Double(f.pointee.pts) * Double(timeBase.num) / Double(timeBase.den)
                    guard raw.isFinite else { return nil }
                    reportResidentTime?(raw, mode == .snapshot && raw >= residentTarget && presentationStartSeconds.map { residentTarget >= $0 } == true)
                }
                let decodedPTS = f.pointee.pts == Int64.min ? nil : Optional(Double(f.pointee.pts) * Double(timeBase.num) / Double(timeBase.den))
                reportDecodedTime?(decodedPTS.flatMap { $0.isFinite ? $0 : nil })
                return image
            }
        }
    }

    private func ensureVTTransferSession() -> VTPixelTransferSession? {
        if let vtTransferSession { return vtTransferSession }
        var created: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created) == noErr, let created else { return nil }
        VTSessionSetProperty(created, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        vtTransferSession = created; return created
    }
    private func reusableVTBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        if let s = vtDownscaleSpec, s.width == width, s.height == height, s.format == format, let buf = vtDownscaleBuffer { return buf }
        var created: CVPixelBuffer?
        let attrs: NSDictionary = [kCVPixelBufferIOSurfacePropertiesKey: NSDictionary()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs, &created) == kCVReturnSuccess, let created else { return nil }
        vtDownscaleBuffer = created; vtDownscaleSpec = (width, height, format); return created
    }
    private static func copyRows(from src: UnsafeRawPointer, srcStride: Int, to dst: UnsafeMutableRawPointer, dstStride: Int, rowBytes: Int, rows: Int) {
        if srcStride == dstStride && dstStride == rowBytes { memcpy(dst, src, rowBytes * rows) }
        else { for r in 0..<rows { memcpy(dst.advanced(by: r * dstStride), src.advanced(by: r * srcStride), rowBytes) } }
    }
    private func downscaleVideoToolboxSDR(_ srcPB: CVPixelBuffer, frame: UnsafeMutablePointer<AVFrame>,
                                          srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> CGImage? {
        guard dstW > 0, dstH > 0, CVPixelBufferGetWidth(srcPB) == srcW, CVPixelBufferGetHeight(srcPB) == srcH else { return nil }
        let tags = ColorAttachments.presented(ColorDescription(frame: frame))
        let srcMatrix = CVBufferCopyAttachment(srcPB, kCVImageBufferYCbCrMatrixKey, nil)
        let matrixOK = srcMatrix.map { $0 === tags.matrix || CFEqual($0, tags.matrix) }
            ?? (tags.matrix === kCVImageBufferYCbCrMatrix_ITU_R_709_2 || CFEqual(tags.matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2))
        guard matrixOK, let session = ensureVTTransferSession(),
              let dst = reusableVTBuffer(width: dstW, height: dstH, format: kCVPixelFormatType_32BGRA) else { return nil }
        CVBufferRemoveAllAttachments(dst)
        CVBufferSetAttachment(dst, kCVImageBufferColorPrimariesKey, tags.primaries, .shouldPropagate)
        CVBufferSetAttachment(dst, kCVImageBufferTransferFunctionKey, tags.transfer, .shouldPropagate)
        guard VTPixelTransferSessionTransferImage(session, from: srcPB, to: dst) == noErr,
              let colorSpace = ColorAttachments.colorSpace(for: tags) ?? CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        CVPixelBufferLockBaseAddress(dst, .readOnly); defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRow(dst)
        let bgraInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return Self.makeRGBAImage(width: dstW, height: dstH, colorSpace: colorSpace, bitmapInfo: bgraInfo) { dstPtr, dstStride in
            Self.copyRows(from: srcBase, srcStride: srcStride, to: dstPtr, dstStride: dstStride, rowBytes: dstStride, rows: dstH); return true
        }
    }
    private func downscaleVideoToolboxHDR(_ srcPB: CVPixelBuffer, frame: UnsafeMutablePointer<AVFrame>,
                                          srcW: Int, srcH: Int, dstW: Int, dstH: Int, highQuality: Bool) -> CGImage? {
        let evenW = max(2, (dstW + 1) & ~1), evenH = max(2, (dstH + 1) & ~1)
        guard evenW < srcW, evenH < srcH, CVPixelBufferGetWidth(srcPB) == srcW, CVPixelBufferGetHeight(srcPB) == srcH else { return nil }
        let srcFmt = CVPixelBufferGetPixelFormatType(srcPB), avFmt: AVPixelFormat, sampleBytes: Int
        switch srcFmt {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: avFmt = AV_PIX_FMT_P010LE; sampleBytes = 2
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: avFmt = AV_PIX_FMT_NV12; sampleBytes = 1
        default: return nil
        }
        guard let session = ensureVTTransferSession(), let dst = reusableVTBuffer(width: evenW, height: evenH, format: srcFmt) else { return nil }
        CVBufferRemoveAllAttachments(dst); CVBufferPropagateAttachments(srcPB, dst)
        guard VTPixelTransferSessionTransferImage(session, from: srcPB, to: dst) == noErr else { return nil }
        var small: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard let smallFrame = small else { return nil }; defer { av_frame_free(&small) }
        smallFrame.pointee.width = Int32(evenW); smallFrame.pointee.height = Int32(evenH); smallFrame.pointee.format = avFmt.rawValue
        guard av_frame_get_buffer(smallFrame, 0) == 0, av_frame_copy_props(smallFrame, frame) >= 0 else { return nil }
        smallFrame.pointee.crop_top = 0; smallFrame.pointee.crop_bottom = 0
        smallFrame.pointee.crop_left = 0; smallFrame.pointee.crop_right = 0
        CVPixelBufferLockBaseAddress(dst, .readOnly)
        guard let sY = CVPixelBufferGetBaseAddressOfPlane(dst, 0), let sUV = CVPixelBufferGetBaseAddressOfPlane(dst, 1),
              let dY = smallFrame.pointee.data.0, let dUV = smallFrame.pointee.data.1 else { CVPixelBufferUnlockBaseAddress(dst, .readOnly); return nil }
        let rowBytes = evenW * sampleBytes
        Self.copyRows(from: sY, srcStride: CVPixelBufferGetBytesPerRowOfPlane(dst, 0), to: dY, dstStride: Int(smallFrame.pointee.linesize.0), rowBytes: rowBytes, rows: evenH)
        Self.copyRows(from: sUV, srcStride: CVPixelBufferGetBytesPerRowOfPlane(dst, 1), to: dUV, dstStride: Int(smallFrame.pointee.linesize.1), rowBytes: rowBytes, rows: evenH / 2)
        CVPixelBufferUnlockBaseAddress(dst, .readOnly)
        let sar = (evenW == dstW && evenH == dstH) ? AVRational(num: 1, den: 1) : AVRational(num: Int32(dstW * evenH), den: Int32(evenW * dstH))
        smallFrame.pointee.sample_aspect_ratio = sar
        var toned = toneMapper.toneMap(frame: smallFrame, targetWidth: dstW, timeBase: timeBase, sar: sar, highQuality: highQuality)
        guard toned != nil else { return nil }; defer { av_frame_free(&toned) }
        return Self.cgImageFromRGBAFrame(toned!)
    }
    static func makeRGBAImage(
        width: Int, height: Int, colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        fill: (UnsafeMutablePointer<UInt8>, Int) -> Bool
    ) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let (bpr, o1) = width.multipliedReportingOverflow(by: 4)
        let (byteCount, o2) = bpr.multipliedReportingOverflow(by: height)
        guard !o1, !o2, byteCount > 0, let raw = malloc(byteCount) else { return nil }
        guard fill(raw.assumingMemoryBound(to: UInt8.self), bpr) else { free(raw); return nil }
        let data = Data(bytesNoCopy: raw, count: byteCount, deallocator: .free)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr,
                       space: colorSpace, bitmapInfo: bitmapInfo, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
    static func displayDimensions(srcW: Int, srcH: Int, sar: AVRational, targetWidth: Int) -> (Int, Int) {
        let dstW = min(targetWidth, srcW), n = sar.num > 0 ? Double(sar.num) : 1, d = sar.den > 0 ? Double(sar.den) : 1
        return (dstW, max(1, Int((Double(dstW) * Double(srcH) * d / (Double(srcW) * n)).rounded())))
    }
    private static func clampedWidth(frame: UnsafeMutablePointer<AVFrame>, sar: AVRational, maxSize: CGSize?) -> Int {
        let w = Int(frame.pointee.width), h = Int(frame.pointee.height)
        guard let maxSize, maxSize.width > 0, maxSize.height > 0, w > 0, h > 0 else { return w }
        let heightLimited = maxSize.height.rounded(.down) * CGFloat(w) / (CGFloat(h) * CGFloat(sar.den) / CGFloat(sar.num))
        return max(1, Int(min(CGFloat(w), maxSize.width.rounded(.down), heightLimited).rounded(.down)))
    }
    private static func cgImageFromRGBAFrame(_ frame: UnsafeMutablePointer<AVFrame>) -> CGImage? {
        let w = Int(frame.pointee.width), h = Int(frame.pointee.height)
        guard w > 0, h > 0, let src = frame.pointee.data.0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let srcStride = Int(frame.pointee.linesize.0)
        return makeRGBAImage(width: w, height: h, colorSpace: space) { dst, dstStride in
            copyRows(from: src, srcStride: srcStride, to: dst, dstStride: dstStride, rowBytes: dstStride, rows: h); return true
        }
    }
    private func resolvedSAR(frame: UnsafeMutablePointer<AVFrame>) -> AVRational {
        let w = frame.pointee.width, h = frame.pointee.height
        if streamSAR.num > 1 || streamSAR.den > 1, let sane = PixelAspectPolicy.saneSAR(streamSAR, width: w, height: h) { return sane }
        return PixelAspectPolicy.saneSAR(frame.pointee.sample_aspect_ratio, width: w, height: h) ?? AVRational(num: 1, den: 1)
    }
    static func swsColorspace(for description: ColorDescription) -> Int32 {
        switch ColorAttachments.presented(description).matrix {
        case kCVImageBufferYCbCrMatrix_ITU_R_601_4:     SWS_CS_ITU601
        case kCVImageBufferYCbCrMatrix_ITU_R_2020:      SWS_CS_BT2020
        case kCVImageBufferYCbCrMatrix_SMPTE_240M_1995: SWS_CS_SMPTE240M
        default:                                        SWS_CS_ITU709
        }
    }
    static func isFullRange(_ frame: UnsafePointer<AVFrame>) -> Bool {
        if frame.pointee.color_range == AVCOL_RANGE_JPEG { return true }
        switch AVPixelFormat(rawValue: frame.pointee.format) {
        case AV_PIX_FMT_YUVJ420P, AV_PIX_FMT_YUVJ422P, AV_PIX_FMT_YUVJ444P, AV_PIX_FMT_YUVJ440P, AV_PIX_FMT_YUVJ411P: return true
        default: return false
        }
    }
    private func convertToCGImage(frame: UnsafeMutablePointer<AVFrame>, targetWidth: Int, highQuality: Bool) -> CGImage? {
        let srcW = Int(frame.pointee.width), srcH = Int(frame.pointee.height)
        guard srcW > 0, srcH > 0, targetWidth > 0 else { return nil }
        let (dstW, dstH) = Self.displayDimensions(srcW: srcW, srcH: srcH, sar: resolvedSAR(frame: frame), targetWidth: targetWidth)
        swsContext = sws_getCachedContext(swsContext, Int32(srcW), Int32(srcH), AVPixelFormat(rawValue: frame.pointee.format),
                                          Int32(dstW), Int32(dstH), AV_PIX_FMT_RGBA, Int32((highQuality ? SWS_BICUBIC : SWS_BILINEAR).rawValue), nil, nil, nil)
        guard swsContext != nil else { return nil }
        let desc = ColorDescription(frame: frame), coeff = sws_getCoefficients(Self.swsColorspace(for: desc))
        sws_setColorspaceDetails(swsContext, coeff, Self.isFullRange(frame) ? 1 : 0, coeff, 1, 0, 1 << 16, 1 << 16)
        guard let colorSpace = ColorAttachments.colorSpace(for: ColorAttachments.presented(desc)) ?? CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        return Self.makeRGBAImage(width: dstW, height: dstH, colorSpace: colorSpace) { dstBase, bpr in
            var dstData: (UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?,
                          UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?) = (dstBase, nil, nil, nil, nil, nil, nil, nil)
            var dstLs: (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32) = (Int32(bpr), 0, 0, 0, 0, 0, 0, 0)
            return withUnsafePointer(to: &frame.pointee.data) { sp in withUnsafePointer(to: &frame.pointee.linesize) { sl in
                withUnsafeMutablePointer(to: &dstData) { dp in withUnsafeMutablePointer(to: &dstLs) { dl in
                    sws_scale(swsContext, UnsafeRawPointer(sp).assumingMemoryBound(to: UnsafePointer<UInt8>?.self),
                              UnsafeRawPointer(sl).assumingMemoryBound(to: Int32.self), 0, Int32(srcH),
                              UnsafeMutableRawPointer(dp).assumingMemoryBound(to: UnsafeMutablePointer<UInt8>?.self),
                              UnsafeMutableRawPointer(dl).assumingMemoryBound(to: Int32.self)) > 0
                }}
            }}
        }
    }
}

enum FrameDecodeError: Error, CustomStringConvertible, LocalizedError {
    case noVideoStream, noCodecParameters, unsupportedCodec, allocationFailed
    case parametersCopyFailed(Int32), decoderOpenFailed, streamAnalysisCutShort
    var description: String {
        switch self {
        case .noVideoStream: "FrameDecode: source has no video stream"
        case .noCodecParameters: "FrameDecode: video stream has no codec parameters"
        case .unsupportedCodec: "FrameDecode: no decoder for the video codec"
        case .allocationFailed: "FrameDecode: avcodec_alloc_context3 failed"
        case .parametersCopyFailed(let code): "FrameDecode: avcodec_parameters_to_context failed (\(code))"
        case .decoderOpenFailed: "FrameDecode: decoder open failed"
        case .streamAnalysisCutShort: "FrameDecode: no usable video stream before the stream analysis was cut short"
        }
    }
    var errorDescription: String? { description }
}
