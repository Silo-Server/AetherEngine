import Foundation
import CoreMedia
import CoreAudio
import AudioToolbox
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswresample

/// FFmpeg software audio decoder: `AVPacket` -> interleaved Float32 PCM `CMSampleBuffer`s.
final class AudioDecoder: @unchecked Sendable {
    private static let minSamplesPerBuffer = 1024, noPTS: Int64 = -0x7FFFFFFFFFFFFFFF - 1

    private let session = AudioCodecSession(), resampler = AudioPCMResampler(), stateLock = NSLock()
    private var audioFormatDescription: CMAudioFormatDescription?, outLayout = AVChannelLayout(), swrUsedSinceReset = false
    private var timeBase = AVRational(num: 1, den: 90_000), codecID: AVCodecID = AV_CODEC_ID_NONE
    var bridgeMode: AudioBridgeMode = .surroundCompat, shaping = AudioShaping()
    private var wideBed: SpatialSpeakerLayout?, shapingStage: AudioShapingStage?
    private var pendingBytes = Data(), pendingStartPTS: CMTime = .invalid, pendingSampleCount = 0, clock = AudioClockAnchor()

    private(set) var sampleRate: Int32 = 0
    private(set) var channels: Int32 = 0
    private var mixChannels: Int32 = 0

    private struct NormalizationState {
        var gainDB: Double?, processor: NormalizationGainProcessor?, carried = NormalizationGainProcessor.Statistics()
    }
    private let normalization = OSAllocatedUnfairLock(initialState: NormalizationState())

    var normalizationGainDB: Double? {
        get { normalization.withLock { $0.gainDB } }
        set { normalization.withLock { s -> NormalizationGainProcessor? in s.gainDB = newValue; return s.processor }?.setGainDB(newValue ?? 0) }
    }

    var normalizationStatistics: NormalizationGainProcessor.Statistics? {
        normalization.withLock { s in s.processor.map { s.carried.merged(with: $0.statistics) } ?? (s.carried.frames > 0 ? s.carried : nil) }
    }

    private func normalizationProcessor() -> NormalizationGainProcessor? {
        normalization.withLock { s in
            guard s.gainDB != nil || s.processor != nil else { return nil }
            let rate = Double(sampleRate), width = Int(mixChannels > 0 ? mixChannels : channels)
            if let p = s.processor, p.sampleRate == rate, p.channels == width { return p }
            guard rate > 0, width > 0 else { return nil }
            if let old = s.processor { s.carried = s.carried.merged(with: old.statistics) }
            let p = NormalizationGainProcessor(gainDB: s.gainDB ?? 0, sampleRate: rate, channels: width)
            s.processor = p; return p
        }
    }

    func open(stream: UnsafeMutablePointer<AVStream>) throws {
        guard let codecpar = stream.pointee.codecpar else { throw AudioDecoderError.noCodecParameters }
        timeBase = stream.pointee.time_base; sampleRate = codecpar.pointee.sample_rate
        codecID = codecpar.pointee.codec_id; channels = codecpar.pointee.ch_layout.nb_channels
        if case .refused(let reason) = WidePCMLayout.verdict(codecID: codecID, layout: &codecpar.pointee.ch_layout, mode: bridgeMode) {
            EngineLog.emitLazy("[AudioDecoder] \(channels)-channel source cannot keep its width: \(reason). It plays as stereo.", category: .swPlayback)
        }
        if channels <= 0 || (channels > 8 && !WidePCMLayout.carries(codecID: codecID, layout: &codecpar.pointee.ch_layout, mode: bridgeMode)) { channels = 2 }
        do { _ = try session.open(codecpar: codecpar) }
        catch AudioCodecSession.OpenFailure.unsupportedCodec { throw AudioDecoderError.unsupportedCodec }
        catch AudioCodecSession.OpenFailure.allocFailed { throw AudioDecoderError.contextAllocationFailed }
        catch AudioCodecSession.OpenFailure.parametersFailed { throw AudioDecoderError.parameterCopyFailed }
        catch AudioCodecSession.OpenFailure.openFailed { throw AudioDecoderError.openFailed }
    }

    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] {
        stateLock.withLock { guard session.context != nil, session.sendPacket(packet) >= 0 else { return [] }; return drainDecodedFrames() }
    }

    func flush() {
        stateLock.withLock {
            guard session.context != nil else { return }
            session.flush()
            if let swr = resampler.swr, swr_init(swr) < 0 {
                // Let the next decoded frame rebuild a failed resampler.
                resampler.resetSwrOnly()
            }
            swrUsedSinceReset = false; resetPending(); clock.reset(); shapingStage?.reset()
            normalization.withLock { s in if let old = s.processor { s.carried = s.carried.merged(with: old.statistics) }; s.processor = nil }
        }
    }

    func drain() -> [CMSampleBuffer] {
        stateLock.withLock {
            guard session.context != nil else { return [] }
            _ = session.sendPacket(nil)
            var results = drainDecodedFrames()
            if let processor = normalization.withLock({ $0.processor }), resampler.isOpen {
                let frames = processor.lookaheadFrames
                var tail = [Float](repeating: 0, count: frames * Int(mixChannels))
                tail.withUnsafeMutableBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    processor.process(interleaved: base, frames: frames)
                    if let stage = shapingStage, stage.hasGraph {
                        stage.process(base, frames: frames, channels: Int(mixChannels), pts: nil) { self.appendShaped($0, count: $1, pts: $2) }
                    } else {
                        base.withMemoryRebound(to: UInt8.self, capacity: buf.count * 4) { pendingBytes.append($0, count: buf.count * 4) }
                        pendingSampleCount += frames
                    }
                }
            }
            shapingStage?.drain { self.appendShaped($0, count: $1, pts: $2) }
            if let tail = emitPending() { results.append(tail) }
            return results
        }
    }

    func close() {
        stateLock.withLock { session.close(); resampler.close(); av_channel_layout_uninit(&outLayout); audioFormatDescription = nil; swrUsedSinceReset = false }
    }
    deinit { close() }

    private func drainDecodedFrames() -> [CMSampleBuffer] {
        var results: [CMSampleBuffer] = []
        session.receiveFrames { f in
            if !resampler.isOpen { if !initResamplerFromFrame(f) { return } }
            else if resampler.configuredInput.differ(from: f) {
                if let flushed = rebuildResampler(for: f) { results.append(flushed) }
                if !resampler.isOpen { return }
            }
            if let direct = processFrame(f) { results.append(direct) }
            else if pendingSampleCount >= Self.minSamplesPerBuffer, let emitted = emitPending() { results.append(emitted) }
        }
        return results
    }

    private func resolveLayouts(for frame: UnsafeMutablePointer<AVFrame>, rate: Int32, width: Int32,
                                inLayout: inout AVChannelLayout, targetLayout: inout AVChannelLayout) {
        if width > 8, frame.pointee.ch_layout.nb_channels == width,
           let bed = WidePCMLayout.bed(codecID: codecID, layout: &frame.pointee.ch_layout, mode: bridgeMode) {
            wideBed = bed; WidePCMLayout.outputLayout(for: bed, into: &targetLayout)
        } else { wideBed = nil; makeResamplerOutputLayout(width, into: &targetLayout) }
        if frame.pointee.ch_layout.nb_channels > 0 { av_channel_layout_copy(&inLayout, &frame.pointee.ch_layout) }
        else { av_channel_layout_default(&inLayout, width) }
    }

    private func resolvedOutput(for frame: UnsafeMutablePointer<AVFrame>) -> (rate: Int32, channels: Int32) {
        let rate = frame.pointee.sample_rate > 0 ? frame.pointee.sample_rate : sampleRate, fCh = frame.pointee.ch_layout.nb_channels
        let wide = fCh > 8 && WidePCMLayout.keepsWidth(under: shaping, sourceChannels: fCh)
            && WidePCMLayout.carries(codecID: codecID, layout: &frame.pointee.ch_layout, mode: bridgeMode)
        var width = fCh > 0 && (fCh <= 8 || wide) ? fCh : min(channels, 8)
        if shaping.isActive { width = shaping.outputChannels(forSource: width) }
        return (wide ? WidePCMLayout.sampleRate : rate, width)
    }

    private func rebuildResampler(for frame: UnsafeMutablePointer<AVFrame>) -> CMSampleBuffer? {
        if let stage = shapingStage, stage.hasGraph {
            let (rate, width) = resolvedOutput(for: frame)
            var inL = AVChannelLayout(), dstL = AVChannelLayout()
            defer { av_channel_layout_uninit(&inL); av_channel_layout_uninit(&dstL) }
            resolveLayouts(for: frame, rate: rate, width: width, inLayout: &inL, targetLayout: &dstL)
            stage.drainIfRebuilding(sampleRate: rate, outputLayout: &dstL, sourceLayout: &inL) { self.appendShaped($0, count: $1, pts: $2) }
        }
        let flushed = emitPending()
        resampler.resetSwrOnly(); swrUsedSinceReset = false; clock.reset()
        _ = initResamplerFromFrame(frame)
        return flushed
    }

    private func initResamplerFromFrame(_ frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        let fCh = frame.pointee.ch_layout.nb_channels
        (sampleRate, channels) = resolvedOutput(for: frame)
        var inL = AVChannelLayout(), dstL = AVChannelLayout(), swrOutL = AVChannelLayout()
        defer { av_channel_layout_uninit(&inL); av_channel_layout_uninit(&dstL); av_channel_layout_uninit(&swrOutL) }
        resolveLayouts(for: frame, rate: sampleRate, width: channels, inLayout: &inL, targetLayout: &dstL)

        if shaping.isActive(forSourceChannels: fCh) || shapingStage != nil {
            let stage = shapingStage ?? AudioShapingStage(shaping: shaping, outputFormat: AV_SAMPLE_FMT_FLT); shapingStage = stage
            _ = stage.configure(sampleRate: sampleRate, outputLayout: &dstL, sourceLayout: &inL) { self.appendShaped($0, count: $1, pts: $2) }
            stage.resamplerLayout(source: &inL, output: &dstL, into: &swrOutL)
        } else { av_channel_layout_copy(&swrOutL, &dstL) }
        mixChannels = swrOutL.nb_channels

        let inFmt = AVSampleFormat(rawValue: frame.pointee.format), inRate = frame.pointee.sample_rate > 0 ? frame.pointee.sample_rate : sampleRate
        let ok = resampler.configure(inLayout: &inL, inFormat: inFmt, inRate: inRate,
                                     outLayout: &swrOutL, outFormat: AV_SAMPLE_FMT_FLT, outRate: sampleRate) { swr, srcL, outL in
            AudioShapingMatrix.applyFold(stage: self.shapingStage, to: swr, input: &srcL, output: &outL, outputFormat: AV_SAMPLE_FMT_FLT); return true
        }
        guard ok, createFormatDescription() else { resampler.resetSwrOnly(); return false }
        av_channel_layout_uninit(&outLayout); av_channel_layout_copy(&outLayout, &swrOutL); swrUsedSinceReset = false
        return true
    }

    private func createFormatDescription() -> Bool {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels) * 4, mFramesPerPacket: 1, mBytesPerFrame: UInt32(channels) * 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var layout = AudioChannelLayout(mChannelLayoutTag: wideBed?.channelLayoutTag ?? audioChannelLayoutTag(for: channels),
                                        mChannelBitmap: [], mNumberChannelDescriptions: 0, mChannelDescriptions: (AudioChannelDescription()))
        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
        guard status == noErr, let desc else { return false }
        audioFormatDescription = desc; return true
    }

    private func processFrame(_ frame: UnsafeMutablePointer<AVFrame>) -> CMSampleBuffer? {
        guard frame.pointee.nb_samples > 0, resampler.configuredInput.framePlanesArePresent(frame) else { return nil }
        let bpf = Int(mixChannels) * 4, norm = normalizationProcessor(), hasGraph = shapingStage?.hasGraph == true

        if !hasGraph, norm == nil, !swrUsedSinceReset, shapingStage == nil,
           AudioPCMResampler.frameMatches(frame, layout: &outLayout, format: AV_SAMPLE_FMT_FLT, rate: sampleRate),
           let src = frame.pointee.extended_data?[0] {
            return emitOrBuffer(src, samples: Int(frame.pointee.nb_samples), bpf: bpf, ptsTicks: frame.pointee.pts)
        }
        guard let (buf, converted) = resampler.convertInterleaved(frame: frame, bytesPerFrame: bpf) else { return nil }
        swrUsedSinceReset = true
        if let norm { buf.withMemoryRebound(to: Float.self, capacity: converted * Int(mixChannels)) { norm.process(interleaved: $0, frames: converted) } }
        if let stage = shapingStage, hasGraph {
            let pts: Int64? = frame.pointee.pts == Self.noPTS ? nil : av_rescale_q(frame.pointee.pts, timeBase, AVRational(num: 1, den: sampleRate))
            buf.withMemoryRebound(to: Float.self, capacity: converted * Int(mixChannels)) {
                stage.process($0, frames: converted, channels: Int(mixChannels), pts: pts) { self.appendShaped($0, count: $1, pts: $2) }
            }
            return nil
        }
        return emitOrBuffer(buf, samples: converted, bpf: bpf, ptsTicks: frame.pointee.pts)
    }

    private func emitOrBuffer(_ bytes: UnsafePointer<UInt8>, samples: Int, bpf: Int, ptsTicks: Int64) -> CMSampleBuffer? {
        let startPTS = SourceTimestampBounds.cmTime(ticks: ptsTicks, timeBase: timeBase)
        if pendingSampleCount == 0, samples >= Self.minSamplesPerBuffer {
            return buildSampleBuffer(from: bytes, byteCount: samples * bpf, sampleCount: samples, startPTS: startPTS)
        }
        if pendingSampleCount == 0 { pendingStartPTS = startPTS }
        pendingBytes.append(bytes, count: samples * bpf); pendingSampleCount += samples
        return nil
    }

    private func appendShaped(_ planes: [UnsafeMutableRawPointer?], count: Int, pts: Int64?) {
        guard count > 0, let base = planes.first ?? nil else { return }
        if pendingSampleCount == 0 { pendingStartPTS = pts.map { CMTime(value: $0, timescale: sampleRate) } ?? .invalid }
        pendingBytes.append(base.assumingMemoryBound(to: UInt8.self), count: count * Int(channels) * 4)
        pendingSampleCount += count
    }

    private func emitPending() -> CMSampleBuffer? {
        guard pendingSampleCount > 0, !pendingBytes.isEmpty else { return nil }
        let samples = pendingSampleCount, bytes = pendingBytes.count, startPTS = pendingStartPTS
        let out = pendingBytes.withUnsafeBytes { $0.baseAddress.flatMap { buildSampleBuffer(from: $0, byteCount: bytes, sampleCount: samples, startPTS: startPTS) } }
        resetPending(); return out
    }

    private func buildSampleBuffer(from base: UnsafeRawPointer, byteCount: Int, sampleCount: Int, startPTS: CMTime) -> CMSampleBuffer? {
        guard let formatDesc = audioFormatDescription, byteCount > 0, sampleCount > 0 else { return nil }
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: byteCount, flags: 0, blockBufferOut: &blockBuffer) == kCMBlockBufferNoErr,
              let block = blockBuffer,
              CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount) == kCMBlockBufferNoErr else { return nil }
        let (outPTS, reanchor) = clock.resolve(startPTS: startPTS, sampleRate: sampleRate)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: sampleRate), presentationTimeStamp: outPTS, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
                                          makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc,
                                          sampleCount: CMItemCount(sampleCount), sampleTimingEntryCount: 1,
                                          sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        guard status == noErr, let sample else { return nil }
        clock.commit(pts: outPTS, reanchor: reanchor, sampleCount: sampleCount)
        return sample
    }

    private func resetPending() { pendingBytes.removeAll(keepingCapacity: true); pendingSampleCount = 0; pendingStartPTS = .invalid }
}

enum AudioDecoderError: Error, CustomStringConvertible, LocalizedError {
    case noCodecParameters, unsupportedCodec, contextAllocationFailed, parameterCopyFailed, openFailed, formatDescriptionFailed
    var description: String {
        switch self {
        case .noCodecParameters: "AudioDecoder: audio stream has no codec parameters"
        case .unsupportedCodec: "AudioDecoder: no decoder for the audio codec"
        case .contextAllocationFailed: "AudioDecoder: avcodec_alloc_context3 failed"
        case .parameterCopyFailed: "AudioDecoder: avcodec_parameters_to_context failed"
        case .openFailed: "AudioDecoder: decoder open failed"
        case .formatDescriptionFailed: "AudioDecoder: could not build the output format description"
        }
    }
    var errorDescription: String? { description }
}
