import Foundation
import os
import AetherLibavcodec
import AetherLibavutil
import AetherLibswresample

/// Output encoding mode for the HLS-fMP4 audio transcoding bridge (`AudioBridge`).
public enum AudioBridgeMode: String, Sendable, CaseIterable {
    case surroundCompat
    case lossless
}

final class AudioBridge: @unchecked Sendable {
    typealias Mode = AudioBridgeMode

    static let pcmOutputCodecID = AV_CODEC_ID_PCM_S24LE, pcmHLSCodecs = "ipcm"
    /// Matroska rounds times to 1 ms, so a jump has to be clearly longer. The skips reported were 11 to 103 ms.
    static let decoderSkipMinimumSeconds = 0.005
    static let maxGapFillSeconds = 30.0, silentFeedPacketThreshold = 64, trueHDSilentFeedPacketThreshold = 1200
    private static let silentFeedEncoderFrameMultiple: Int64 = 4, assumedEncoderFrameSize: Int32 = 4096, avNoPTS: Int64 = -0x7FFFFFFFFFFFFFFF - 1

    static func bridgeEncoder(for mode: Mode, sourceChannels: Int32, flacCarriesLayout: Bool = true, sourceIsFLAC: Bool = false, widePCM: Bool = false) -> AVCodecID {
        if widePCM && sourceChannels > 8 { return pcmOutputCodecID }
        let lossless = flacCarriesLayout ? AV_CODEC_ID_FLAC : pcmOutputCodecID
        if sourceIsFLAC && !flacCarriesLayout { return pcmOutputCodecID }
        return mode == .lossless ? lossless : (sourceChannels > 2 ? AV_CODEC_ID_EAC3 : lossless)
    }
    static func alternateEncoder(to missing: AVCodecID) -> AVCodecID { missing == AV_CODEC_ID_EAC3 || missing == pcmOutputCodecID ? AV_CODEC_ID_FLAC : AV_CODEC_ID_EAC3 }
    static func maxEncodedChannels(for encoder: AVCodecID) -> Int32 { encoder == AV_CODEC_ID_EAC3 ? 6 : encoder == pcmOutputCodecID ? WidePCMLayout.maxChannels : 8 }
    static func encoderBitRate(for encoder: AVCodecID, channels: Int32) -> Int64 { encoder == AV_CODEC_ID_EAC3 ? Int64(channels) * 128_000 : 0 }
    static func decoderSilencePacketThreshold(for codecID: AVCodecID) -> Int {
        codecID == AV_CODEC_ID_TRUEHD || codecID == AV_CODEC_ID_MLP ? trueHDSilentFeedPacketThreshold : silentFeedPacketThreshold
    }
    static func supportedSampleRates(for encoder: AVCodecID) -> [Int32] {
        guard let codec = avcodec_find_encoder(encoder) else { return [] }
        var configs: UnsafeRawPointer?, count: Int32 = 0
        guard avcodec_get_supported_config(nil, codec, AV_CODEC_CONFIG_SAMPLE_RATE, 0, &configs, &count) >= 0, let list = configs, count > 0 else { return [] }
        let rates = list.assumingMemoryBound(to: Int32.self)
        return (0..<Int(count)).map { rates[$0] }
    }
    static func encoderSampleRate(supported: [Int32], source: Int32) -> Int32 {
        let wanted: Int32 = source > 0 ? source : 48_000, usable = supported.filter { $0 > 0 }.sorted()
        guard !usable.isEmpty else { return wanted }
        return usable.contains(wanted) ? wanted : (usable.last(where: { $0 < wanted }) ?? usable[0])
    }

    enum AudioBridgeError: Error, CustomStringConvertible, LocalizedError {
        case decoderNotFound(codecID: UInt32), decoderAllocFailed, decoderParametersFailed(code: Int32)
        case decoderOpenFailed(code: Int32), encoderNotFound(codecID: AVCodecID), encoderAllocFailed
        case encoderOpenFailed(code: Int32), codecparAllocFailed, resamplerAllocFailed(code: Int32)
        case resamplerInitFailed(code: Int32), sendPacketFailed(code: Int32), sendFrameFailed(code: Int32)

        var description: String {
            switch self {
            case .decoderNotFound(let id): "AudioBridge: no FFmpeg decoder for source codec id \(id)"
            case .decoderAllocFailed: "AudioBridge: avcodec_alloc_context3 (decoder) failed"
            case .decoderParametersFailed(let c): "AudioBridge: avcodec_parameters_to_context returned \(c)"
            case .decoderOpenFailed(let c): "AudioBridge: source decoder open failed (\(c))"
            case .encoderNotFound(let id): "AudioBridge: bridge encoder \(avcodec_get_name(id).map { String(cString: $0) } ?? "id \(id.rawValue)") not registered"
            case .encoderAllocFailed: "AudioBridge: avcodec_alloc_context3 (encoder) failed"
            case .encoderOpenFailed(let c): "AudioBridge: encoder open failed (\(c))"
            case .codecparAllocFailed: "AudioBridge: avcodec_parameters_alloc failed"
            case .resamplerAllocFailed(let c): "AudioBridge: swr_alloc_set_opts2 returned \(c)"
            case .resamplerInitFailed(let c): "AudioBridge: swr_init returned \(c)"
            case .sendPacketFailed(let c): "AudioBridge: avcodec_send_packet (decoder) returned \(c)"
            case .sendFrameFailed(let c): "AudioBridge: avcodec_send_frame (encoder) returned \(c)"
            }
        }
        var errorDescription: String? { description }
    }

    struct SourcePosition {
        var pts: Int64, samples: Int64 = 0, rate: Int32
        func expected(in tb: AVRational) -> Int64 { samples > 0 && rate > 0 ? pts &+ av_rescale_q(samples, AVRational(num: 1, den: rate), tb) : pts }
        mutating func advance(samples count: Int32, rate newRate: Int32, timeBase: AVRational) {
            guard count > 0, newRate > 0 else { return }
            if newRate != rate { pts = expected(in: timeBase); samples = 0; rate = newRate }
            samples += Int64(count)
        }
    }
    struct FilledGap: Equatable, Sendable { let from: Double, to: Double }
    struct LiveBytes: Sendable, Equatable { let fifoSamples: Int, fifoBytes: Int, swrDelaySamples: Int, swrDelayBytes: Int; var totalBytes: Int { fifoBytes + swrDelayBytes } }

    struct FeedStats: Sendable, Equatable {
        var packetsFed = 0, packetsRejected = 0, framesDecoded = 0, decodeErrors = 0
        var lastDecodeErrorCode: Int32 = 0, framesDroppedBeforeFIFO = 0, samplesEnqueued: Int64 = 0
        var packetsFedSinceLastEnqueue = 0, packetsEmitted = 0, encodeErrors = 0, lastEncodeErrorCode: Int32 = 0

        var isSilent: Bool { packetsFed > 0 && packetsEmitted == 0 }
        var decodedNothing: Bool { packetsFed > 0 && framesDecoded == 0 }
        var summary: String {
            var p = ["fed=\(packetsFed)", "decoded=\(framesDecoded)", "enqueued=\(samplesEnqueued)", "emitted=\(packetsEmitted)"]
            if packetsRejected > 0 { p.append("rejected=\(packetsRejected)") }
            if framesDroppedBeforeFIFO > 0 { p.append("droppedBeforeFIFO=\(framesDroppedBeforeFIFO)") }
            if decodeErrors > 0 { p += ["decodeErrors=\(decodeErrors)", "lastDecodeError=\(FFmpegErr.text(for: lastDecodeErrorCode))"] }
            else if packetsRejected > 0, lastDecodeErrorCode != 0 { p.append("lastDecodeError=\(FFmpegErr.text(for: lastDecodeErrorCode))") }
            if encodeErrors > 0 { p += ["encodeErrors=\(encodeErrors)", "lastEncodeError=\(FFmpegErr.text(for: lastEncodeErrorCode))"] }
            return p.joined(separator: " ")
        }
    }

    private let decoder = AudioCodecSession(), resampler = AudioPCMResampler(), opLock = NSLock()
    private let liveBytesLock = OSAllocatedUnfairLock(initialState: LiveBytes(fifoSamples: 0, fifoBytes: 0, swrDelaySamples: 0, swrDelayBytes: 0))
    private var lastPublishedLiveBytes = LiveBytes(fifoSamples: 0, fifoBytes: 0, swrDelaySamples: 0, swrDelayBytes: 0)
    private var encoderCtx: UnsafeMutablePointer<AVCodecContext>?, encFrame: UnsafeMutablePointer<AVFrame>?
    private var pcmPackScratch: UnsafeMutablePointer<UInt8>?, pcmPackCapacity = 0, fifo: OpaquePointer?
    private var swrReconfigureFailures = 0, swrUsedSinceReset = false, drainedAtEOF = false

    private let shaping: AudioShaping, srcTimeBase: AVRational, mode: Mode, decoderPacketThreshold: Int
    private var shapingStage: AudioShapingStage?
    private var pcmSampleFmt: AVSampleFormat = AV_SAMPLE_FMT_FLTP, swrOutFmt: AVSampleFormat = AV_SAMPLE_FMT_FLTP
    private var swrOutChannels: Int32 = 0, pcmBytesPerSample: Int32 = 4, pcmBitsPerRawSample: Int32 = 32

    private(set) var outputCodecID: AVCodecID = AV_CODEC_ID_NONE
    private(set) var encoderCodecpar: UnsafeMutablePointer<AVCodecParameters>?
    private(set) var encoderTimeBase = AVRational(num: 1, den: 1)
    private(set) var outputBytesLifetime: Int64 = 0
    private(set) var silentFeedReported = false
    var onDecoderProducedNothing: (@Sendable (FeedStats) -> Void)?

    private var stats = FeedStats(), nextEncoderPTS: Int64 = 0, rebaseFromNextSourcePTS = true, fillsSourceGaps = false
    private var consumedSource: SourcePosition?, lastPacketSource: SourcePosition?, filledGaps: [FilledGap] = []
    /// AE#1268: a packet gave no audio, and no timed one has given any since.
    private var pendingSkip = false

    var feedStats: FeedStats { stats }
    var fifoSampleCount: Int { liveBytes.fifoSamples }
    var liveBytes: LiveBytes { liveBytesLock.withLock { $0 } }

    init(srcCodecpar: UnsafeMutablePointer<AVCodecParameters>, srcTimeBase: AVRational,
         mode: Mode = .surroundCompat, forcedEncoder: AVCodecID? = nil, shaping: AudioShaping = AudioShaping()) throws {
        self.srcTimeBase = srcTimeBase; self.mode = mode
        self.shaping = shaping.isActive(forSourceChannels: srcCodecpar.pointee.ch_layout.nb_channels) ? shaping.clamped : AudioShaping()

        let srcCodecID = srcCodecpar.pointee.codec_id
        decoderPacketThreshold = Self.decoderSilencePacketThreshold(for: srcCodecID)
        let isLosslessSource = [AV_CODEC_ID_TRUEHD, AV_CODEC_ID_MLP, AV_CODEC_ID_DTS, AV_CODEC_ID_FLAC, AV_CODEC_ID_ALAC,
                                AV_CODEC_ID_PCM_S24LE, AV_CODEC_ID_PCM_S24BE, AV_CODEC_ID_PCM_S32LE, AV_CODEC_ID_PCM_S32BE].contains(srcCodecID)

        let dec: UnsafeMutablePointer<AVCodecContext>
        do { dec = try decoder.open(codecpar: srcCodecpar) }
        catch AudioCodecSession.OpenFailure.unsupportedCodec(let id) { throw AudioBridgeError.decoderNotFound(codecID: id.rawValue) }
        catch AudioCodecSession.OpenFailure.allocFailed { throw AudioBridgeError.decoderAllocFailed }
        catch AudioCodecSession.OpenFailure.parametersFailed(let c) { throw AudioBridgeError.decoderParametersFailed(code: c) }
        catch AudioCodecSession.OpenFailure.openFailed(let c) { throw AudioBridgeError.decoderOpenFailed(code: c) }

        let sourceSampleRate: Int32 = srcCodecpar.pointee.sample_rate > 0 ? srcCodecpar.pointee.sample_rate : 48_000
        let containerCh = srcCodecpar.pointee.ch_layout.nb_channels, decoderCh = dec.pointee.ch_layout.nb_channels
        let wideVerdict = containerCh > 0
            ? WidePCMLayout.verdict(codecID: srcCodecID, layout: &srcCodecpar.pointee.ch_layout, mode: mode)
            : WidePCMLayout.verdict(codecID: srcCodecID, layout: &dec.pointee.ch_layout, mode: mode)
        let carriedBed: SpatialSpeakerLayout? = if case .carried(let bed) = wideVerdict { bed } else { nil }
        let carriesWide = carriedBed.map { WidePCMLayout.keepsWidth(under: self.shaping, sourceChannels: Int32($0.channelCount)) } ?? false

        let resolvedCh: Int32
        if containerCh > 0 && containerCh <= 8 { resolvedCh = containerCh }
        else if carriesWide { resolvedCh = containerCh > 0 ? containerCh : decoderCh }
        else if carriedBed != nil { resolvedCh = 8 }
        else if decoderCh > 0 && decoderCh <= 8 { resolvedCh = decoderCh }
        else {
            resolvedCh = 2
            if case .refused(let reason) = wideVerdict {
                EngineLog.emitLazy("[AudioBridge] \(max(containerCh, decoderCh))-channel source cannot keep its width: \(reason). It plays as stereo.", category: .session)
            }
            EngineLog.emitLazy("[AudioBridge] WARNING: unresolved channel layout (container=\(containerCh), decoder=\(decoderCh)); defaulting to stereo.", category: .session)
        }

        let shapedCh = self.shaping.isActive ? self.shaping.outputChannels(forSource: resolvedCh) : resolvedCh
        var sourceLayout = AVChannelLayout(); defer { av_channel_layout_uninit(&sourceLayout) }
        if containerCh > 0, srcCodecpar.pointee.ch_layout.order != AV_CHANNEL_ORDER_UNSPEC { _ = av_channel_layout_copy(&sourceLayout, &srcCodecpar.pointee.ch_layout) }
        else { _ = av_channel_layout_copy(&sourceLayout, &dec.pointee.ch_layout) }

        let encoderCodecID = forcedEncoder ?? Self.bridgeEncoder(
            for: mode, sourceChannels: shapedCh,
            flacCarriesLayout: self.shaping.isActive || FLACChannelLabels.carries(&sourceLayout),
            sourceIsFLAC: srcCodecID == AV_CODEC_ID_FLAC, widePCM: carriesWide)
        outputCodecID = encoderCodecID
        let packsPCM = encoderCodecID == Self.pcmOutputCodecID
        if encoderCodecID == AV_CODEC_ID_EAC3 { pcmSampleFmt = AV_SAMPLE_FMT_FLTP; pcmBytesPerSample = 4; pcmBitsPerRawSample = 32 }
        else if isLosslessSource || packsPCM { pcmSampleFmt = AV_SAMPLE_FMT_S32; pcmBytesPerSample = 4; pcmBitsPerRawSample = 24 }
        else { pcmSampleFmt = AV_SAMPLE_FMT_S16; pcmBytesPerSample = 2; pcmBitsPerRawSample = 16 }

        var encCodec: UnsafePointer<AVCodec>?
        if !packsPCM {
            guard let found = avcodec_find_encoder(encoderCodecID) else { cleanup(); throw AudioBridgeError.encoderNotFound(codecID: encoderCodecID) }
            encCodec = found
        }
        guard let enc = avcodec_alloc_context3(encCodec) else { cleanup(); throw AudioBridgeError.encoderAllocFailed }
        encoderCtx = enc

        let sampleRate = Self.encoderSampleRate(
            supported: packsPCM && carriesWide ? [WidePCMLayout.sampleRate] : Self.supportedSampleRates(for: encoderCodecID),
            source: sourceSampleRate)
        let nChannels = min(shapedCh, Self.maxEncodedChannels(for: encoderCodecID))
        let encName = avcodec_get_name(encoderCodecID).map { String(cString: $0) } ?? "?"
        EngineLog.emitLazy("[AudioBridge] init: mode=\(mode.rawValue) encoder=\(encName) srcCodec=\(srcCodecID.rawValue) rate=\(sampleRate) ch=\(resolvedCh)->\(nChannels)"
                       + (self.shaping.isActive ? " shaping=\(self.shaping.summary)" : ""), category: .session)

        enc.pointee.sample_rate = sampleRate; enc.pointee.sample_fmt = pcmSampleFmt
        enc.pointee.bits_per_raw_sample = pcmBitsPerRawSample
        enc.pointee.bit_rate = Self.encoderBitRate(for: encoderCodecID, channels: nChannels)
        enc.pointee.time_base = AVRational(num: 1, den: sampleRate)

        var encLayout = AVChannelLayout(); defer { av_channel_layout_uninit(&encLayout) }
        if packsPCM, let bed = carriedBed, nChannels == Int32(bed.channelCount) { WidePCMLayout.outputLayout(for: bed, into: &encLayout) }
        else if packsPCM, sourceLayout.nb_channels == nChannels, sourceLayout.order != AV_CHANNEL_ORDER_UNSPEC { _ = av_channel_layout_copy(&encLayout, &sourceLayout) }
        else { av_channel_layout_default(&encLayout, nChannels) }
        let layoutRet = av_channel_layout_copy(&enc.pointee.ch_layout, &encLayout)
        guard layoutRet >= 0 else { cleanup(); throw AudioBridgeError.encoderOpenFailed(code: layoutRet) }

        if packsPCM {
            enc.pointee.codec_type = AVMEDIA_TYPE_AUDIO; enc.pointee.codec_id = encoderCodecID
            enc.pointee.frame_size = Int32(PCMBedPacker.framesPerPacket)
            enc.pointee.bit_rate = Int64(nChannels) * Int64(PCMBedPacker.bytesPerSample * 8) * Int64(sampleRate)
        } else {
            let ret = avcodec_open2(enc, encCodec, nil)
            guard ret >= 0 else { cleanup(); throw AudioBridgeError.encoderOpenFailed(code: ret) }
        }
        encoderTimeBase = AVRational(num: 1, den: sampleRate)

        guard let cp = avcodec_parameters_alloc() else { cleanup(); throw AudioBridgeError.codecparAllocFailed }
        encoderCodecpar = cp
        let fillRet = avcodec_parameters_from_context(cp, enc)
        guard fillRet >= 0 else { cleanup(); throw AudioBridgeError.encoderOpenFailed(code: fillRet) }
        if packsPCM { cp.pointee.bits_per_coded_sample = 24; cp.pointee.bits_per_raw_sample = 24; cp.pointee.block_align = nChannels * Int32(PCMBedPacker.bytesPerSample) }

        let inFmt = dec.pointee.sample_fmt.rawValue >= 0 ? dec.pointee.sample_fmt : AV_SAMPLE_FMT_FLTP
        let inRate = dec.pointee.sample_rate > 0 ? dec.pointee.sample_rate : sourceSampleRate
        var inLayout = AVChannelLayout(); defer { av_channel_layout_uninit(&inLayout) }
        if dec.pointee.ch_layout.nb_channels > 0 { av_channel_layout_copy(&inLayout, &dec.pointee.ch_layout) } else { av_channel_layout_default(&inLayout, nChannels) }

        if self.shaping.isActive {
            let stage = AudioShapingStage(shaping: self.shaping, outputFormat: pcmSampleFmt); shapingStage = stage
            if !stage.configure(sampleRate: sampleRate, outputLayout: &enc.pointee.ch_layout, sourceLayout: &inLayout, emit: nil) {
                EngineLog.emitLazy("[AudioBridge] AE#923 filter graph unavailable; dynamics off", category: .session)
            }
        }
        swrOutFmt = shapingStage?.hasGraph == true ? AV_SAMPLE_FMT_FLT : pcmSampleFmt
        var swrOutLayout = AVChannelLayout(); defer { av_channel_layout_uninit(&swrOutLayout) }
        if let stage = shapingStage { stage.resamplerLayout(source: &inLayout, output: &enc.pointee.ch_layout, into: &swrOutLayout) }
        else { av_channel_layout_copy(&swrOutLayout, &enc.pointee.ch_layout) }
        swrOutChannels = swrOutLayout.nb_channels

        let ok = resampler.configure(inLayout: &inLayout, inFormat: inFmt, inRate: inRate, outLayout: &swrOutLayout, outFormat: swrOutFmt, outRate: sampleRate) { swr, srcL, dstL in
            AudioShapingMatrix.applyFold(stage: self.shapingStage, to: swr, input: &srcL, output: &dstL, outputFormat: self.swrOutFmt); return true
        }
        guard ok else { cleanup(); throw AudioBridgeError.resamplerInitFailed(code: -1) }
        guard let fifoPtr = av_audio_fifo_alloc(pcmSampleFmt, nChannels, sampleRate) else { cleanup(); throw AudioBridgeError.encoderAllocFailed }
        fifo = fifoPtr
    }

    deinit { cleanup() }
    func close() { opLock.withLock { cleanup(); publishLiveBytes() } }

    private func cleanup() {
        decoder.close(); resampler.close()
        if encFrame != nil { av_frame_free(&encFrame) }; if encoderCtx != nil { avcodec_free_context(&encoderCtx) }
        if encoderCodecpar != nil { avcodec_parameters_free(&encoderCodecpar) }
        if let f = fifo { av_audio_fifo_free(f); fifo = nil }
        pcmPackScratch?.deallocate(); pcmPackScratch = nil; pcmPackCapacity = 0; swrUsedSinceReset = false
    }

    private func publishLiveBytes() {
        let fifoSamples = fifo.map { Int(av_audio_fifo_size($0)) } ?? 0
        let ch = encoderCtx.map { Int($0.pointee.ch_layout.nb_channels) } ?? 0, bps = Int(pcmBytesPerSample)
        let swrDelay = (swrUsedSinceReset && encoderCtx != nil) ? Int(resampler.delaySamples(atRate: Int64(encoderCtx!.pointee.sample_rate))) : 0
        let snap = LiveBytes(fifoSamples: fifoSamples, fifoBytes: fifoSamples * ch * bps,
                             swrDelaySamples: swrDelay, swrDelayBytes: swrDelay * ch * bps)
        if snap != lastPublishedLiveBytes { lastPublishedLiveBytes = snap; liveBytesLock.withLock { $0 = snap } }
    }

    func startSegment() {
        opLock.withLock {
            defer { publishLiveBytes() }
            // AE#1265: FFmpeg's E-AC-3 encoder cannot be flushed, so it would stamp the next packet with the old position.
            if drainedAtEOF || outputCodecID == AV_CODEC_ID_EAC3 { rebuildEncoder(); drainedAtEOF = false }
            if let f = fifo { av_audio_fifo_reset(f) }
            decoder.flush()
            if let swr = resampler.swr { _ = swr_init(swr) }
            swrUsedSinceReset = false; shapingStage?.reset()
            rebaseFromNextSourcePTS = true; consumedSource = nil; lastPacketSource = nil; pendingSkip = false; filledGaps.removeAll()
        }
    }

    func setFillsSourceGaps(_ on: Bool) { opLock.withLock { fillsSourceGaps = on } }
    func takeFilledGaps() -> [FilledGap] { opLock.withLock { defer { filledGaps.removeAll() }; return filledGaps } }
    func noteTimelineJump(deltaSeconds: Double) {
        opLock.withLock {
            guard deltaSeconds > 0, encoderTimeBase.den > 0 else { return }
            nextEncoderPTS += Int64((deltaSeconds * Double(encoderTimeBase.den)).rounded())
        }
    }

    func feed(packet: UnsafePointer<AVPacket>) throws -> [UnsafeMutablePointer<AVPacket>] {
        opLock.lock(); defer { opLock.unlock() }
        guard let dec = decoder.context, let sf = decoder.frame, let enc = encoderCtx, resampler.isOpen, let fifoPtr = fifo else { return [] }
        defer { publishLiveBytes() }
        stats.packetsFed += 1; stats.packetsFedSinceLastEnqueue += 1
        var results: [UnsafeMutablePointer<AVPacket>] = []
        let packetPts = packet.pointee.pts; var firstFrameOfPacket = true
        let sourcePts = SynthesizedAudioTime.isMarked(packet) ? Self.avNoPTS : packetPts

        func receiveDecodedFrames() {
            while true {
                let ret = avcodec_receive_frame(dec, sf)
                if ret < 0 {
                    if ret != FFmpegErr.eagain, ret != FFmpegErr.eof { stats.decodeErrors += 1; stats.lastDecodeErrorCode = ret }
                    break
                }
                defer { av_frame_unref(sf) }
                stats.framesDecoded += 1
                if rebaseFromNextSourcePTS, packetPts != Self.avNoPTS {
                    nextEncoderPTS = av_rescale_q(packetPts, srcTimeBase, encoderTimeBase) &+ Int64(enc.pointee.initial_padding)
                    rebaseFromNextSourcePTS = false
                } else if firstFrameOfPacket { fillSourceGapIfNeeded(before: sourcePts, enc: enc, fifo: fifoPtr, results: &results) }
                if firstFrameOfPacket, sourcePts != Self.avNoPTS {
                    lastPacketSource = SourcePosition(pts: sourcePts, rate: sf.pointee.sample_rate)
                    if consumedSource == nil { consumedSource = lastPacketSource }
                }
                firstFrameOfPacket = false
                let droppedBefore = stats.framesDroppedBeforeFIFO, n = sf.pointee.nb_samples, r = sf.pointee.sample_rate
                resampleAndPushIntoFIFO(srcFrame: sf, enc: enc, fifo: fifoPtr)
                if stats.framesDroppedBeforeFIFO == droppedBefore {
                    consumedSource?.advance(samples: n, rate: r, timeBase: srcTimeBase)
                    lastPacketSource?.advance(samples: n, rate: r, timeBase: srcTimeBase)
                }
            }
        }

        var sendRet = avcodec_send_packet(dec, packet)
        if sendRet == FFmpegErr.eagain {
            firstFrameOfPacket = false; receiveDecodedFrames(); firstFrameOfPacket = true; sendRet = avcodec_send_packet(dec, packet)
        }
        let heardBefore = stats.framesDecoded - stats.framesDroppedBeforeFIFO
        if sendRet == FFmpegErr.invalidData || sendRet == FFmpegErr.einval { stats.packetsRejected += 1; stats.lastDecodeErrorCode = sendRet }
        else if sendRet < 0 { throw AudioBridgeError.sendPacketFailed(code: sendRet) }
        else { receiveDecodedFrames() }
        if stats.framesDecoded - stats.framesDroppedBeforeFIFO == heardBefore { pendingSkip = true }
        else if sourcePts != Self.avNoPTS { pendingSkip = false }

        do { try drainFIFOIntoEncoder(enc: enc, fifo: fifoPtr, requireFull: true, results: &results) } catch {
            for p in results { var pp: UnsafeMutablePointer<AVPacket>? = p; trackedPacketFree(&pp) }
            throw error
        }
        noteSilentFeedIfNeeded(encoderFrameSize: enc.pointee.frame_size)
        return results
    }

    func flush() -> [UnsafeMutablePointer<AVPacket>] {
        opLock.withLock {
            guard !drainedAtEOF, let enc = encoderCtx, resampler.isOpen, let fifoPtr = fifo else { return [] }
            drainedAtEOF = true; defer { publishLiveBytes() }
            var results: [UnsafeMutablePointer<AVPacket>] = []
            _ = decoder.sendPacket(nil)
            decoder.receiveFrames { resampleAndPushIntoFIFO(srcFrame: $0, enc: enc, fifo: fifoPtr) }
            shapingStage?.drain { planes, count, _ in writeShaped(planes, count: count, fifo: fifoPtr) }
            try? drainFIFOIntoEncoder(enc: enc, fifo: fifoPtr, requireFull: false, results: &results)
            if outputCodecID != Self.pcmOutputCodecID {
                _ = avcodec_send_frame(enc, nil); receiveEncoderPackets(enc: enc, countEmitted: false, into: &results)
            }
            return results
        }
    }

    static func silenceIsStructural(stats: FeedStats, encoderFrameSize: Int32,
                                    decoderPacketThreshold: Int = silentFeedPacketThreshold) -> Bool {
        guard stats.isSilent else { return false }
        let frame = Int64(encoderFrameSize > 0 ? encoderFrameSize : assumedEncoderFrameSize)
        return stats.samplesEnqueued >= frame * silentFeedEncoderFrameMultiple || stats.packetsFedSinceLastEnqueue >= decoderPacketThreshold
    }

    private func noteSilentFeedIfNeeded(encoderFrameSize: Int32) {
        guard !silentFeedReported, Self.silenceIsStructural(stats: stats, encoderFrameSize: encoderFrameSize,
                                                            decoderPacketThreshold: decoderPacketThreshold) else { return }
        silentFeedReported = true
        let encoder = avcodec_get_name(outputCodecID).map { String(cString: $0) } ?? "the encoder"
        EngineLog.emitLazy("[AudioBridge] ERROR: AE#396 produced no encoded audio (mode=\(mode.rawValue), encoder=\(encoder)): \(stats.summary)", category: .session)
        if stats.decodedNothing { onDecoderProducedNothing?(stats) }
    }

    private func fillSourceGapIfNeeded(before packetPts: Int64, enc: UnsafeMutablePointer<AVCodecContext>,
                                       fifo: OpaquePointer, results: inout [UnsafeMutablePointer<AVPacket>]) {
        guard fillsSourceGaps, packetPts != Self.avNoPTS, let consumed = consumedSource, srcTimeBase.den > 0, srcTimeBase.num > 0 else { return }
        let tb = av_q2d(srcTimeBase)
        if let last = lastPacketSource {
            let jump = Double(packetPts &- last.expected(in: srcTimeBase)) * tb
            if jump < HLSSegmentProducer.audioHoleThresholdSeconds {
                // AE#1268: without a packet that gave no audio, a short jump is only timestamp jitter. With one, an early
                // time before it makes the jump too long, so never fill more than the sample count is behind.
                guard pendingSkip else { return }
                let missing = min(jump, Double(packetPts &- consumed.expected(in: srcTimeBase)) * tb)
                guard missing >= Self.decoderSkipMinimumSeconds else { return }
                pushSilence(samples: Int((missing * Double(enc.pointee.sample_rate)).rounded()), enc: enc, fifo: fifo, results: &results)
                consumedSource?.advance(samples: Int32((missing * Double(consumed.rate)).rounded()), rate: consumed.rate, timeBase: srcTimeBase)
                return
            }
        }
        let expected = consumed.expected(in: srcTimeBase)
        guard let span = HLSSegmentProducer.audioHoleSpan(writtenEnd: expected, nextDts: packetPts, timeBase: srcTimeBase) else {
            if Double(packetPts &- expected) * tb > AudioTailPadding.maxFillSeconds { consumedSource = SourcePosition(pts: packetPts, rate: consumed.rate) }
            return
        }
        let from = Double(span.start) * tb, to = Double(span.end) * tb
        consumedSource = SourcePosition(pts: packetPts, rate: consumed.rate)
        guard to - from <= Self.maxGapFillSeconds, enc.pointee.sample_rate > 0 else { return }
        pushSilence(samples: Int(((to - from) * Double(enc.pointee.sample_rate)).rounded()), enc: enc, fifo: fifo, results: &results)
        filledGaps.append(FilledGap(from: from, to: to))
    }

    private func pushSilence(samples: Int, enc: UnsafeMutablePointer<AVCodecContext>, fifo: OpaquePointer,
                             results: inout [UnsafeMutablePointer<AVPacket>]) {
        let chunk = 4096; var left = samples
        if let stage = shapingStage, stage.hasGraph {
            let ch = Int(swrOutChannels > 0 ? swrOutChannels : enc.pointee.ch_layout.nb_channels)
            guard ch > 0 else { return }
            let floats = UnsafeMutablePointer<Float>.allocate(capacity: chunk * ch); defer { floats.deallocate() }
            floats.initialize(repeating: 0, count: chunk * ch)
            while left > 0 {
                let n = min(chunk, left)
                stage.process(floats, frames: n, channels: ch, pts: nil) { planes, count, _ in self.writeShaped(planes, count: count, fifo: fifo) }
                left -= n; try? drainFIFOIntoEncoder(enc: enc, fifo: fifo, requireFull: true, results: &results)
            }
            return
        }
        let ch = Int(enc.pointee.ch_layout.nb_channels); guard ch > 0 else { return }
        let isPlanar = av_sample_fmt_is_planar(pcmSampleFmt) != 0
        let bytesPerPlane = chunk * Int(pcmBytesPerSample) * (isPlanar ? 1 : ch)
        let zeroBuf = UnsafeMutableRawPointer.allocate(byteCount: bytesPerPlane, alignment: 16); defer { zeroBuf.deallocate() }
        zeroBuf.initializeMemory(as: UInt8.self, repeating: 0, count: bytesPerPlane)
        var ptrs = [UnsafeMutableRawPointer?](repeating: zeroBuf, count: isPlanar ? ch : 1)
        while left > 0 {
            let n = min(chunk, left)
            let written = ptrs.withUnsafeMutableBufferPointer { av_audio_fifo_write(fifo, $0.baseAddress, Int32(n)) }
            guard written > 0 else { return }
            stats.samplesEnqueued += Int64(written); left -= n
            try? drainFIFOIntoEncoder(enc: enc, fifo: fifo, requireFull: true, results: &results)
        }
    }

    private func reconfigureSwrInputIfNeeded(forFrame sf: UnsafeMutablePointer<AVFrame>, enc: UnsafeMutablePointer<AVCodecContext>) -> Bool {
        let frameFmtRaw = sf.pointee.format, frameRate = sf.pointee.sample_rate
        guard frameFmtRaw >= 0, frameRate > 0, sf.pointee.ch_layout.nb_channels > 0, resampler.configuredInput.differ(from: sf) else { return true }
        let frameFmt = AVSampleFormat(rawValue: frameFmtRaw)
        if let stage = shapingStage, stage.hasGraph, let fifoPtr = fifo {
            _ = stage.configure(sampleRate: enc.pointee.sample_rate, outputLayout: &enc.pointee.ch_layout,
                                sourceLayout: &sf.pointee.ch_layout) { planes, count, _ in self.writeShaped(planes, count: count, fifo: fifoPtr) }
        }
        var outLayout = AVChannelLayout(); defer { av_channel_layout_uninit(&outLayout) }
        if let stage = shapingStage, stage.hasGraph, swrOutFmt == AV_SAMPLE_FMT_FLT {
            stage.resamplerLayout(source: &sf.pointee.ch_layout, output: &enc.pointee.ch_layout, into: &outLayout)
        } else { av_channel_layout_copy(&outLayout, &enc.pointee.ch_layout) }
        let ok = resampler.configure(inLayout: &sf.pointee.ch_layout, inFormat: frameFmt, inRate: frameRate,
                                     outLayout: &outLayout, outFormat: swrOutFmt, outRate: enc.pointee.sample_rate) { swr, srcL, dstL in
            AudioShapingMatrix.applyFold(stage: self.shapingStage, to: swr, input: &srcL, output: &dstL, outputFormat: self.swrOutFmt); return true
        }
        guard ok else {
            swrReconfigureFailures += 1
            if swrReconfigureFailures == 1 || swrReconfigureFailures % 500 == 0 {
                EngineLog.emitLazy("[AudioBridge] ERROR: resampler rejected \(frameRate)Hz/\(sf.pointee.ch_layout.nb_channels)ch fmt=\(frameFmtRaw); \(swrReconfigureFailures) dropped", category: .session)
            }
            return false
        }
        swrOutChannels = outLayout.nb_channels; swrUsedSinceReset = false
        if mode == .lossless, !shaping.isActive,
           frameRate != enc.pointee.sample_rate || (av_channel_layout_compare(&sf.pointee.ch_layout, &enc.pointee.ch_layout) != 0
                                                    && !WidePCMLayout.sameSpeakers(&sf.pointee.ch_layout, &enc.pointee.ch_layout)) {
            EngineLog.emitLazy("[AudioBridge] WARNING: lossless not bit-perfect (\(frameRate)Hz/\(sf.pointee.ch_layout.nb_channels)ch vs \(enc.pointee.sample_rate)Hz/\(enc.pointee.ch_layout.nb_channels)ch)", category: .session)
        }
        return true
    }

    private func resampleAndPushIntoFIFO(srcFrame sf: UnsafeMutablePointer<AVFrame>, enc: UnsafeMutablePointer<AVCodecContext>, fifo: OpaquePointer) {
        guard sf.pointee.nb_samples > 0, let ext = sf.pointee.extended_data,
              reconfigureSwrInputIfNeeded(forFrame: sf, enc: enc), resampler.isOpen,
              resampler.configuredInput.framePlanesArePresent(sf) else { stats.framesDroppedBeforeFIFO += 1; return }

        let nCh = Int(enc.pointee.ch_layout.nb_channels)
        // Direct-to-FIFO fast path: bypass swr_convert when decoded frame matches encoder format/rate/layout.
        if !shaping.isActive, !swrUsedSinceReset,
           AudioPCMResampler.frameMatches(sf, layout: &enc.pointee.ch_layout, format: pcmSampleFmt, rate: enc.pointee.sample_rate) {
            let planes = av_sample_fmt_is_planar(pcmSampleFmt) != 0 ? nCh : 1
            let written = ext.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: planes) { av_audio_fifo_write(fifo, $0, sf.pointee.nb_samples) }
            if written > 0 { stats.samplesEnqueued += Int64(written); stats.packetsFedSinceLastEnqueue = 0 }
            return
        }

        if shapingStage?.hasGraph == true {
            let ch = Int(swrOutChannels > 0 ? swrOutChannels : enc.pointee.ch_layout.nb_channels)
            guard let (raw, produced) = resampler.convertInterleaved(frame: sf, bytesPerFrame: ch * 4) else { stats.framesDroppedBeforeFIFO += 1; return }
            swrUsedSinceReset = true
            raw.withMemoryRebound(to: Float.self, capacity: produced * ch) {
                shapingStage?.process($0, frames: produced, channels: ch, pts: nil) { planes, count, _ in self.writeShaped(planes, count: count, fifo: fifo) }
            }
            return
        }

        let written: Int32
        if av_sample_fmt_is_planar(pcmSampleFmt) != 0 {
            guard let (planes, produced) = resampler.convertPlanar(frame: sf, channels: nCh, bytesPerSample: Int(pcmBytesPerSample)) else { stats.framesDroppedBeforeFIFO += 1; return }
            swrUsedSinceReset = true
            written = planes.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: nCh) { av_audio_fifo_write(fifo, $0, Int32(produced)) }
        } else {
            guard let (raw, produced) = resampler.convertInterleaved(frame: sf, bytesPerFrame: nCh * Int(pcmBytesPerSample)) else { stats.framesDroppedBeforeFIFO += 1; return }
            swrUsedSinceReset = true
            var ptr: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(raw)
            written = withUnsafeMutablePointer(to: &ptr) { av_audio_fifo_write(fifo, $0, Int32(produced)) }
        }
        if written > 0 { stats.samplesEnqueued += Int64(written); stats.packetsFedSinceLastEnqueue = 0 }
    }

    private func writeShaped(_ planes: [UnsafeMutableRawPointer?], count: Int, fifo: OpaquePointer) {
        var ptrs = planes
        let written = ptrs.withUnsafeMutableBufferPointer { av_audio_fifo_write(fifo, $0.baseAddress, Int32(count)) }
        if written > 0 { stats.samplesEnqueued += Int64(written); stats.packetsFedSinceLastEnqueue = 0 }
    }

    static func packPCM24(_ source: UnsafePointer<UInt8>?, frames: Int, channels: Int, pts: Int64) -> UnsafeMutablePointer<AVPacket>? {
        let samples = frames * channels
        guard let source, samples > 0, let packet = trackedPacketAlloc() else { return nil }
        guard av_new_packet(packet, Int32(samples * 3)) >= 0, let out = packet.pointee.data else {
            var p: UnsafeMutablePointer<AVPacket>? = packet; trackedPacketFree(&p); return nil
        }
        if Int(bitPattern: source) & 3 == 0 {
            source.withMemoryRebound(to: Int32.self, capacity: samples) { PCM24Packer.packS32To24LE(src: $0, count: samples, dst: out) }
        } else {
            for i in 0..<samples { out[i * 3] = source[i * 4 + 1]; out[i * 3 + 1] = source[i * 4 + 2]; out[i * 3 + 2] = source[i * 4 + 3] }
        }
        packet.pointee.pts = pts; packet.pointee.dts = pts; packet.pointee.duration = Int64(frames); packet.pointee.flags |= AV_PKT_FLAG_KEY
        return packet
    }

    private func receiveEncoderPackets(enc: UnsafeMutablePointer<AVCodecContext>, countEmitted: Bool,
                                       into results: inout [UnsafeMutablePointer<AVPacket>]) {
        while let outPkt = trackedPacketAlloc() {
            let ret = avcodec_receive_packet(enc, outPkt)
            if ret < 0 {
                if countEmitted, ret != FFmpegErr.eagain, ret != FFmpegErr.eof { stats.encodeErrors += 1; stats.lastEncodeErrorCode = ret }
                var p: UnsafeMutablePointer<AVPacket>? = outPkt; trackedPacketFree(&p); break
            }
            outputBytesLifetime += Int64(outPkt.pointee.size); if countEmitted { stats.packetsEmitted += 1 }; results.append(outPkt)
        }
    }

    private func drainFIFOIntoEncoder(enc: UnsafeMutablePointer<AVCodecContext>, fifo: OpaquePointer,
                                      requireFull: Bool, results: inout [UnsafeMutablePointer<AVPacket>]) throws {
        let frameSize = enc.pointee.frame_size > 0 ? enc.pointee.frame_size : Self.assumedEncoderFrameSize
        let nCh = enc.pointee.ch_layout.nb_channels, planes = av_sample_fmt_is_planar(pcmSampleFmt) != 0 ? Int(nCh) : 1

        while true {
            let available = av_audio_fifo_size(fifo)
            let chunkSize: Int32 = available >= frameSize ? frameSize : (!requireFull && available > 0 ? available : 0)
            guard chunkSize > 0 else { break }

            if outputCodecID == Self.pcmOutputCodecID {
                let needed = Int(chunkSize) * Int(nCh) * Int(pcmBytesPerSample)
                if needed > pcmPackCapacity || pcmPackScratch == nil {
                    pcmPackScratch?.deallocate(); pcmPackScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: needed); pcmPackCapacity = needed
                }
                var rawPtr: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(pcmPackScratch!)
                let read = withUnsafeMutablePointer(to: &rawPtr) { av_audio_fifo_read(fifo, $0, chunkSize) }
                guard read > 0 else { break }
                let pts = nextEncoderPTS; nextEncoderPTS += Int64(read)
                guard let pkt = Self.packPCM24(pcmPackScratch, frames: Int(read), channels: Int(nCh), pts: pts) else { break }
                outputBytesLifetime += Int64(pkt.pointee.size); stats.packetsEmitted += 1; results.append(pkt); continue
            }

            if encFrame == nil { encFrame = av_frame_alloc() }
            guard let of = encFrame else { break }
            let needsAlloc = of.pointee.buf.0 == nil || of.pointee.nb_samples != chunkSize || of.pointee.format != pcmSampleFmt.rawValue
                || of.pointee.sample_rate != enc.pointee.sample_rate || av_channel_layout_compare(&of.pointee.ch_layout, &enc.pointee.ch_layout) != 0
            if needsAlloc {
                av_frame_unref(of)
                of.pointee.format = pcmSampleFmt.rawValue; of.pointee.nb_samples = chunkSize; of.pointee.sample_rate = enc.pointee.sample_rate
                av_channel_layout_copy(&of.pointee.ch_layout, &enc.pointee.ch_layout)
                guard av_frame_get_buffer(of, 0) >= 0 else { break }
            } else if av_frame_make_writable(of) < 0 { break }

            guard let ext = of.pointee.extended_data else { break }
            let read = ext.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: planes) { av_audio_fifo_read(fifo, $0, chunkSize) }
            guard read > 0 else { break }
            of.pointee.nb_samples = read; of.pointee.pts = nextEncoderPTS; nextEncoderPTS += Int64(read)
            let sendRet = avcodec_send_frame(enc, of)
            if sendRet < 0 { throw AudioBridgeError.sendFrameFailed(code: sendRet) }
            receiveEncoderPackets(enc: enc, countEmitted: true, into: &results)
        }
    }

    private func rebuildEncoder() {
        guard outputCodecID != Self.pcmOutputCodecID, let oldEnc = encoderCtx,
              let encCodec = avcodec_find_encoder(outputCodecID), let enc = avcodec_alloc_context3(encCodec) else { return }
        enc.pointee.sample_rate = oldEnc.pointee.sample_rate; enc.pointee.sample_fmt = pcmSampleFmt
        enc.pointee.bits_per_raw_sample = pcmBitsPerRawSample; enc.pointee.bit_rate = oldEnc.pointee.bit_rate
        enc.pointee.time_base = oldEnc.pointee.time_base
        guard av_channel_layout_copy(&enc.pointee.ch_layout, &oldEnc.pointee.ch_layout) >= 0, avcodec_open2(enc, encCodec, nil) >= 0 else {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = enc; avcodec_free_context(&tmp); return
        }
        if encFrame != nil { av_frame_free(&encFrame) }
        avcodec_free_context(&encoderCtx); encoderCtx = enc
        if let cp = encoderCodecpar { _ = avcodec_parameters_from_context(cp, enc) }
    }
}
