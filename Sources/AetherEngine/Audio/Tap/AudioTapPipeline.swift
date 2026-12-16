import Foundation
@preconcurrency import AVFAudio
import AudioToolbox
import CoreMedia
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswresample

// MARK: - AudioTapChunk, AudioTapDecoder, AudioTapSegmentDecoder

struct AudioTapChunk {
    let buffer: AVAudioPCMBuffer, ptsSeconds: Double
    var channels: AudioTapChannels = .downmix
}

final class AudioTapDecoder: @unchecked Sendable {
    enum TapDecoderError: Error, CustomStringConvertible, LocalizedError {
        case noCodecParameters, unsupportedCodec, allocFailed, openFailed
        var description: String {
            switch self {
            case .noCodecParameters: "AudioTapDecoder: stream has no codec parameters"
            case .unsupportedCodec: "AudioTapDecoder: no decoder for the tap codec"
            case .allocFailed: "AudioTapDecoder: avcodec_alloc_context3 failed"
            case .openFailed: "AudioTapDecoder: decoder open failed"
            }
        }
        var errorDescription: String? { description }
    }

    private let session = AudioCodecSession(), resampler = AudioPCMResampler(), stateLock = NSLock()
    private let tapFormat = AetherEngine.audioTapFormat, requestedChannels: AudioTapChannels
    private var timeBase = AVRational(num: 1, den: 90_000), anchorPTS: Double?, samplesSinceAnchor: Int64 = 0
    private var pending: [Float] = [], pendingStartPTS: Double = 0, deliveredChannels: AudioTapChannels = .downmix

    init(channels: AudioTapChannels = .downmix) { requestedChannels = channels }
    deinit { close() }

    static func centreIndex(of layout: UnsafePointer<AVChannelLayout>) -> Int? { frontCentreIndex(of: layout) }

    func open(stream: UnsafeMutablePointer<AVStream>) throws {
        guard let codecpar = stream.pointee.codecpar else { throw TapDecoderError.noCodecParameters }
        timeBase = stream.pointee.time_base
        do { _ = try session.open(codecpar: codecpar) }
        catch AudioCodecSession.OpenFailure.unsupportedCodec { throw TapDecoderError.unsupportedCodec }
        catch AudioCodecSession.OpenFailure.allocFailed { throw TapDecoderError.allocFailed }
        catch { throw TapDecoderError.openFailed }
    }

    func resetForSegment(timeBase newTimeBase: AVRational) {
        stateLock.withLock {
            session.flush(); if let swr = resampler.swr { _ = swr_init(swr) }
            timeBase = newTimeBase; anchorPTS = nil; samplesSinceAnchor = 0
            pending.removeAll(keepingCapacity: true); pendingStartPTS = 0
        }
    }

    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [AudioTapChunk] {
        stateLock.withLock { guard session.context != nil, session.sendPacket(packet) >= 0 else { return [] }; return receiveAll() }
    }

    func drain() -> [AudioTapChunk] {
        stateLock.withLock {
            guard session.context != nil else { return [] }
            _ = session.sendPacket(nil)
            var chunks = receiveAll(); if let tail = emitPending(force: true) { chunks.append(tail) }; return chunks
        }
    }

    func close() { stateLock.withLock { session.close(); resampler.close(); pending.removeAll(); anchorPTS = nil; samplesSinceAnchor = 0 } }

    private func receiveAll() -> [AudioTapChunk] {
        var chunks: [AudioTapChunk] = []
        session.receiveFrames { f in
            if !resampler.isOpen { if !initResampler(from: f) { return } }
            else if resampler.configuredInput.differ(from: f) {
                if let tail = emitPending(force: true) { chunks.append(tail) }
                resampler.resetSwrOnly(); if !initResampler(from: f) { return }
            }
            ingest(frame: f)
            if pending.count >= AudioTapDefaults.minSamplesPerChunk, let chunk = emitPending(force: false) { chunks.append(chunk) }
        }
        return chunks
    }

    private func initResampler(from frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        var outLayout = AVChannelLayout(); av_channel_layout_default(&outLayout, 1); defer { av_channel_layout_uninit(&outLayout) }
        deliveredChannels = .downmix
        return resampler.configure(from: frame, outLayout: &outLayout, outFormat: AV_SAMPLE_FMT_FLT,
                                   outRate: Int32(AudioTapDefaults.sampleRate), fallbackInChannels: 2) { swr, inL, outL in
            AudioShapingMatrix.applyPlainFold(to: swr, input: &inL, output: &outL, outputFormat: AV_SAMPLE_FMT_FLT)
            if self.requestedChannels == .dialogue, let c = Self.centreIndex(of: &inL) {
                var matrix = [Double](repeating: 0, count: Int(inL.nb_channels)); matrix[c] = 1
                if swr_set_matrix(swr, matrix, inL.nb_channels) >= 0 { self.deliveredChannels = .dialogue }
            }
            return true
        }
    }

    private func ingest(frame f: UnsafeMutablePointer<AVFrame>) {
        guard f.pointee.nb_samples > 0, resampler.configuredInput.framePlanesArePresent(f) else { return }
        let framePTS: Double? = f.pointee.pts != Int64.min && timeBase.den > 0 ? Double(f.pointee.pts) * Double(timeBase.num) / Double(timeBase.den) : nil
        let runningPTS = anchorPTS.map { $0 + Double(samplesSinceAnchor) / AudioTapDefaults.sampleRate }
        if anchorPTS == nil || (framePTS != nil && runningPTS != nil && abs(framePTS! - runningPTS!) > 0.25) {
            pending.removeAll(keepingCapacity: true); anchorPTS = framePTS ?? 0; samplesSinceAnchor = 0
        }
        if pending.isEmpty { pendingStartPTS = anchorPTS! + Double(samplesSinceAnchor) / AudioTapDefaults.sampleRate }
        guard let (raw, converted) = resampler.convertInterleaved(frame: f, bytesPerFrame: 4) else { return }
        raw.withMemoryRebound(to: Float.self, capacity: converted) { pending.append(contentsOf: UnsafeBufferPointer(start: $0, count: converted)) }
        samplesSinceAnchor += Int64(converted)
    }

    private func emitPending(force: Bool) -> AudioTapChunk? {
        guard !pending.isEmpty, force || pending.count >= AudioTapDefaults.minSamplesPerChunk else { return nil }
        guard let buf = AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: AVAudioFrameCount(pending.count)) else {
            pending.removeAll(keepingCapacity: true); return nil
        }
        buf.frameLength = AVAudioFrameCount(pending.count)
        pending.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        let chunk = AudioTapChunk(buffer: buf, ptsSeconds: pendingStartPTS, channels: deliveredChannels)
        pendingStartPTS += Double(pending.count) / AudioTapDefaults.sampleRate; pending.removeAll(keepingCapacity: true)
        return chunk
    }
}

final class AudioTapSegmentDecoder: @unchecked Sendable {
    private struct DecoderKey: Equatable {
        let codecID: UInt32, sampleRate: Int32, channels: Int32, layoutOrder: UInt32, layoutMask: UInt64, extradata: Data
    }
    private let channels: AudioTapChannels, lock = NSLock()
    private var cachedDecoder: AudioTapDecoder?, cachedKey: DecoderKey?

    init(channels: AudioTapChannels = .downmix) { self.channels = channels }
    deinit { cachedDecoder?.close() }

    func decode(initData: Data, segment: Data) -> [AudioTapChunk] { decode(reader: DataIOReader(parts: [initData, segment])) }
    func decode(selfContainedSegment segment: Data) -> [AudioTapChunk] { decode(reader: DataIOReader(data: segment)) }

    private func decode(reader: DataIOReader) -> [AudioTapChunk] {
        lock.withLock {
            let demuxer = Demuxer()
            guard (try? demuxer.open(reader: reader)) != nil else { return [] }
            defer { demuxer.close() }
            let idx = demuxer.audioStreamIndex
            guard idx >= 0, let stream = demuxer.stream(at: idx), let cp = stream.pointee.codecpar else { return [] }
            demuxer.discardAllStreamsExcept([idx])
            let extra = cp.pointee.extradata.map { Data(bytes: $0, count: max(0, Int(cp.pointee.extradata_size))) } ?? Data()
            let mask: UInt64 = cp.pointee.ch_layout.order == AV_CHANNEL_ORDER_NATIVE ? cp.pointee.ch_layout.u.mask : 0
            let key = DecoderKey(codecID: cp.pointee.codec_id.rawValue, sampleRate: cp.pointee.sample_rate, channels: cp.pointee.ch_layout.nb_channels,
                                 layoutOrder: cp.pointee.ch_layout.order.rawValue, layoutMask: mask, extradata: extra)
            let decoder: AudioTapDecoder
            if cp.pointee.ch_layout.order != AV_CHANNEL_ORDER_CUSTOM, let existing = cachedDecoder, cachedKey == key {
                existing.resetForSegment(timeBase: stream.pointee.time_base); decoder = existing
            } else {
                cachedDecoder?.close(); cachedDecoder = nil; cachedKey = nil
                let fresh = AudioTapDecoder(channels: channels)
                guard (try? fresh.open(stream: stream)) != nil else { return [] }
                cachedDecoder = fresh; cachedKey = key; decoder = fresh
            }
            var chunks: [AudioTapChunk] = []
            while let pkt = (try? demuxer.readPacket()) ?? nil {
                var p: UnsafeMutablePointer<AVPacket>? = pkt; defer { trackedPacketFree(&p) }
                if pkt.pointee.stream_index == idx { chunks.append(contentsOf: decoder.decode(packet: pkt)) }
            }
            chunks.append(contentsOf: decoder.drain())
            return chunks
        }
    }
}

// MARK: - AudioTapPCMConverter

final class AudioTapPCMConverter: @unchecked Sendable {
    private enum InputShaping: Equatable { case none, fold, extract(Int) }
    private struct FormatKey: Equatable { let sampleRate: Double, channels: UInt32, layoutTag: AudioChannelLayoutTag, layoutBitmap: UInt32 }

    private let lock = NSLock(), requestedChannels: AudioTapChannels, tapFormat = AetherEngine.audioTapFormat
    private var converter: AVAudioConverter?, sourceFormatKey: FormatKey?, sourceFormat: AVAudioFormat?
    private var converterInputFormat: AVAudioFormat?, reusableSrcBuf: AVAudioPCMBuffer?, reusableMonoBuf: AVAudioPCMBuffer?
    private var shaping = InputShaping.none, expectedNextPTS: Double?, didLogUnsupportedInput = false

    init(channels: AudioTapChannels = .downmix) { requestedChannels = channels }

    func convert(_ sample: CMSampleBuffer) -> [AudioTapBuffer] {
        lock.withLock {
            guard let fmtDesc = CMSampleBufferGetFormatDescription(sample),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee,
                  asbd.mFormatID == kAudioFormatLinearPCM else { return [] }
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0, let block = CMSampleBufferGetDataBuffer(sample),
                  let srcFormat = resolveSourceFormat(fmtDesc, asbd) else { return [] }

            let byteCount = frames * Int(asbd.mBytesPerFrame), pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let disc = !(expectedNextPTS.map { abs(pts - $0) <= 0.25 } ?? false)
            expectedNextPTS = pts + Double(frames) / srcFormat.sampleRate
            let delivered: AudioTapChannels = if case .extract = shaping { .dialogue } else { .downmix }

            if srcFormat.sampleRate == tapFormat.sampleRate, srcFormat.channelCount == 1 {
                guard let out = AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: AVAudioFrameCount(frames)),
                      let dst = out.floatChannelData?[0],
                      CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: dst) == kCMBlockBufferNoErr else { return [] }
                out.frameLength = AVAudioFrameCount(frames)
                return [AudioTapBuffer(buffer: out, sourceTime: pts, discontinuity: disc, channels: delivered)]
            }

            guard let srcBuf = borrowBuffer(&reusableSrcBuf, format: srcFormat, frames: AVAudioFrameCount(frames)),
                  let srcDst = srcBuf.audioBufferList.pointee.mBuffers.mData,
                  CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: srcDst) == kCMBlockBufferNoErr else { return [] }
            srcBuf.frameLength = AVAudioFrameCount(frames)

            if srcFormat.sampleRate == tapFormat.sampleRate, shaping != .none {
                let ch: Int? = if case .extract(let c) = shaping { c } else { nil }
                guard let out = AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: AVAudioFrameCount(frames)),
                      fillMono(from: srcBuf, into: out, channel: ch) else { return [] }
                return [AudioTapBuffer(buffer: out, sourceTime: pts, discontinuity: disc, channels: delivered)]
            }

            guard let converter, let inFormat = converterInputFormat else { return [] }
            let inBuf: AVAudioPCMBuffer
            if shaping == .none {
                inBuf = srcBuf
            } else {
                let ch: Int? = if case .extract(let c) = shaping { c } else { nil }
                guard let mono = borrowBuffer(&reusableMonoBuf, format: inFormat, frames: AVAudioFrameCount(frames)),
                      fillMono(from: srcBuf, into: mono, channel: ch) else { return [] }
                inBuf = mono
            }

            let outCap = AVAudioFrameCount((Double(frames) * tapFormat.sampleRate / inFormat.sampleRate).rounded(.up) + 64)
            guard let out = AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: outCap) else { return [] }
            nonisolated(unsafe) var fed = false; var convError: NSError?
            converter.convert(to: out, error: &convError) { _, st in if fed { st.pointee = .noDataNow; return nil }; fed = true; st.pointee = .haveData; return inBuf }
            guard convError == nil, out.frameLength > 0 else { return [] }
            return [AudioTapBuffer(buffer: out, sourceTime: pts, discontinuity: disc, channels: delivered)]
        }
    }

    private func borrowBuffer(_ slot: inout AVAudioPCMBuffer?, format: AVAudioFormat, frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let existing = slot, existing.format == format, existing.frameCapacity >= frames { return existing }
        let allocated = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frames, 4096)); slot = allocated; return allocated
    }

    private func resolveSourceFormat(_ fmtDesc: CMAudioFormatDescription, _ asbd: AudioStreamBasicDescription) -> AVAudioFormat? {
        guard asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
              asbd.mBitsPerChannel == 32, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0,
              asbd.mBytesPerFrame == asbd.mChannelsPerFrame * 4 else { noteUnsupportedInput("not packed interleaved Float32"); return nil }
        var layoutSize = 0
        let acl = CMAudioFormatDescriptionGetChannelLayout(fmtDesc, sizeOut: &layoutSize)
        let tag = (acl != nil && layoutSize > 0) ? acl!.pointee.mChannelLayoutTag : audioChannelLayoutTag(for: Int32(asbd.mChannelsPerFrame))
        let bitmap = (acl != nil && layoutSize > 0) ? acl!.pointee.mChannelBitmap.rawValue : 0
        let key = FormatKey(sampleRate: asbd.mSampleRate, channels: asbd.mChannelsPerFrame, layoutTag: tag, layoutBitmap: bitmap)
        if tag != kAudioChannelLayoutTag_UseChannelDescriptions, let cached = sourceFormat, sourceFormatKey == key { return cached }
        let layout = (acl != nil && layoutSize > 0 ? AVAudioChannelLayout(layout: acl!) : nil)
            ?? AVAudioChannelLayout(layoutTag: audioChannelLayoutTag(for: Int32(asbd.mChannelsPerFrame)))
        var copy = asbd
        guard let layout, let format = AVAudioFormat(streamDescription: &copy, channelLayout: layout) else {
            noteUnsupportedInput("AVAudioFormat rejected \(asbd.mChannelsPerFrame)ch"); return nil
        }
        if sourceFormat != format { rebuildConverter(for: format); sourceFormat = format }
        sourceFormatKey = key; return format
    }

    private func rebuildConverter(for srcFormat: AVAudioFormat) {
        converter = nil; converterInputFormat = nil; shaping = .none
        let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: srcFormat.sampleRate, channels: 1, interleaved: true)
        if requestedChannels == .dialogue, let centre = Self.centreIndex(of: srcFormat), let mono = monoFmt, let picked = makeConverter(from: mono) {
            converter = picked; converterInputFormat = mono; shaping = .extract(centre); return
        }
        if let direct = makeConverter(from: srcFormat), converterMixesDown(direct, from: srcFormat) {
            converter = direct; converterInputFormat = srcFormat; return
        }
        guard srcFormat.channelCount > 1, let mono = monoFmt, let folded = makeConverter(from: mono) else { noteUnsupportedInput("no usable converter"); return }
        converter = folded; converterInputFormat = mono; shaping = .fold
    }

    private func makeConverter(from format: AVAudioFormat) -> AVAudioConverter? {
        let conv = AVAudioConverter(from: format, to: tapFormat); conv?.primeMethod = .none; conv?.downmix = true; return conv
    }

    private func converterMixesDown(_ converter: AVAudioConverter, from format: AVAudioFormat) -> Bool {
        guard format.channelCount > 1 else { return true }
        defer { converter.reset() }
        let frames: AVAudioFrameCount = 4096
        guard let pIn = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let pOut = AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: frames + 64),
              let raw = pIn.audioBufferList.pointee.mBuffers.mData else { return true }
        pIn.frameLength = frames
        let s = raw.assumingMemoryBound(to: Float.self); for i in 0..<(Int(frames) * Int(format.channelCount)) { s[i] = 1.0 }
        nonisolated(unsafe) var fed = false; var err: NSError?
        converter.convert(to: pOut, error: &err) { _, st in if fed { st.pointee = .noDataNow; return nil }; fed = true; st.pointee = .haveData; return pIn }
        guard err == nil, pOut.frameLength > 0, let out = pOut.floatChannelData?[0] else { return true }
        for i in 0..<Int(pOut.frameLength) where out[i] != 0 { return true }
        return false
    }

    static func centreIndex(of format: AVAudioFormat) -> Int? {
        guard format.channelCount > 1, let layout = format.channelLayout else { return nil }
        let labels = channelLabels(layout.layout)
        return labels.count == Int(format.channelCount) ? labels.firstIndex(of: kAudioChannelLabel_Center) : nil
    }

    private static func channelLabels(_ layout: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel] {
        let tag = layout.pointee.mChannelLayoutTag
        if tag == kAudioChannelLayoutTag_UseChannelDescriptions { return descriptionLabels(layout) }
        let prop: AudioFormatPropertyID = tag == kAudioChannelLayoutTag_UseChannelBitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
        var spec: UInt32 = tag == kAudioChannelLayoutTag_UseChannelBitmap ? layout.pointee.mChannelBitmap.rawValue : tag
        let specSize = UInt32(MemoryLayout<UInt32>.size); var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(prop, specSize, &spec, &size) == noErr, size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment); defer { raw.deallocate() }
        guard AudioFormatGetProperty(prop, specSize, &spec, &size, raw) == noErr else { return [] }
        return descriptionLabels(UnsafePointer(raw.assumingMemoryBound(to: AudioChannelLayout.self)))
    }

    private static func descriptionLabels(_ layout: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel] {
        let count = Int(layout.pointee.mNumberChannelDescriptions)
        guard count > 0, let off = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else { return [] }
        let first = (UnsafeRawPointer(layout) + off).assumingMemoryBound(to: AudioChannelDescription.self)
        return (0..<count).map { first[$0].mChannelLabel }
    }

    private func fillMono(from buffer: AVAudioPCMBuffer, into mono: AVAudioPCMBuffer, channel: Int?) -> Bool {
        let frames = Int(buffer.frameLength), ch = Int(buffer.format.channelCount)
        guard frames > 0, ch > 0,
              let src = buffer.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self),
              let dst = mono.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else { return false }
        mono.frameLength = AVAudioFrameCount(frames)
        if let channel { guard channel < ch else { return false }; for f in 0..<frames { dst[f] = src[f * ch + channel] }; return true }
        let scale = 1.0 / Float(ch)
        for f in 0..<frames { var sum: Float = 0; let base = f * ch; for c in 0..<ch { sum += src[base + c] }; dst[f] = sum * scale }
        return true
    }

    private func noteUnsupportedInput(_ reason: String) {
        guard !didLogUnsupportedInput else { return }
        didLogUnsupportedInput = true; EngineLog.emitLazy("[AudioTap] SW sink cannot convert input, tap stays silent: \(reason)", category: .engine)
    }
}

// MARK: - AudioTapMonotonicGate & AudioTapController

enum AudioTapGateDecision: Equatable { case pass, forceDiscontinuity, drop, trim(dropFrames: Int) }

enum AudioTapMonotonicGate {
    static func decide(sourceTime: Double, frameLength: Int, discontinuity: Bool,
                       lastEnd: Double?, sampleRate: Double, overlapTrimThreshold: Double) -> AudioTapGateDecision {
        guard !discontinuity, let lastEnd else { return .pass }
        let eps = 0.5 / sampleRate
        if sourceTime >= lastEnd - eps { return .pass }
        let overlap = lastEnd - sourceTime
        if overlap > overlapTrimThreshold { return .forceDiscontinuity }
        if overlap >= Double(frameLength) / sampleRate - eps { return .drop }
        let dropFrames = min(frameLength, max(0, Int((overlap * sampleRate).rounded())))
        return dropFrames == 0 ? .pass : .trim(dropFrames: dropFrames)
    }
}

final class AudioTapMonotonicFilter: @unchecked Sendable {
    private struct State { var lastEnd: Double?, pendingDiscontinuity = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let sampleRate = AudioTapDefaults.sampleRate, threshold = AudioTapDefaults.overlapTrimThreshold
    private let downstream: @Sendable (AudioTapBuffer) -> Bool

    init(downstream: @escaping @Sendable (AudioTapBuffer) -> Bool) { self.downstream = downstream }

    func accept(_ buf: AudioTapBuffer) {
        let frames = Int(buf.buffer.frameLength)
        let work: (AudioTapBuffer, Double, Bool, Int)? = state.withLock { s in
            switch AudioTapMonotonicGate.decide(sourceTime: buf.sourceTime, frameLength: frames, discontinuity: buf.discontinuity,
                                                lastEnd: s.lastEnd, sampleRate: sampleRate, overlapTrimThreshold: threshold) {
            case .pass: (buf, buf.sourceTime, buf.discontinuity, frames)
            case .forceDiscontinuity: (buf, buf.sourceTime, true, frames)
            case .drop: nil
            case .trim(let drop):
                Self.trimmedBuffer(buf.buffer, dropFrames: drop).flatMap { trimmed in
                    s.lastEnd.map { (buf.restamped(buffer: trimmed, discontinuity: false), $0, false, frames - drop) }
                }
            }
        }
        guard let (outBuf, sourceTime, disc, outFrames) = work else { return }
        let (delivered, warnDrop): (AudioTapBuffer, Bool) = state.withLock { s in
            s.lastEnd = sourceTime + Double(outFrames) / sampleRate
            return (outBuf.restamped(sourceTime: sourceTime, discontinuity: disc || s.pendingDiscontinuity), !s.pendingDiscontinuity)
        }
        let accepted = downstream(delivered)
        if !accepted, warnDrop { EngineLog.emitLazy("[AudioTap] consumer behind, stream full, dropping from \(sourceTime)s", category: .engine) }
        state.withLock { $0.pendingDiscontinuity = !accepted }
    }

    static func trimmedBuffer(_ buffer: AVAudioPCMBuffer, dropFrames: Int) -> AVAudioPCMBuffer? {
        let remaining = Int(buffer.frameLength) - dropFrames
        guard remaining > 0, let src = buffer.floatChannelData,
              let out = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(remaining)) else { return nil }
        out.frameLength = AVAudioFrameCount(remaining)
        out.floatChannelData![0].update(from: src[0] + dropFrames, count: remaining)
        return out
    }
}

@MainActor
final class AudioTapController {
    typealias StartReader = (_ onStop: (@escaping () -> Void) -> Void) -> Void
    nonisolated static let streamCapacity = 256
    private var continuation: AsyncStream<AudioTapBuffer>.Continuation?, filter: AudioTapMonotonicFilter?
    private var stopReader: (() -> Void)?, torndown = false
    var hasDeliverySource: Bool { stopReader != nil }

    func makeStream(startReader: StartReader) -> AsyncStream<AudioTapBuffer> {
        let (stream, cont) = AsyncStream.makeStream(of: AudioTapBuffer.self, bufferingPolicy: .bufferingOldest(Self.streamCapacity))
        continuation = cont
        filter = AudioTapMonotonicFilter { if case .dropped = cont.yield($0) { return false }; return true }
        startReader { [weak self] stop in self?.stopReader = stop }
        cont.onTermination = { [weak self] _ in Task { @MainActor in self?.teardown() } }
        return stream
    }

    func makeYield() -> (@Sendable (AudioTapBuffer) -> Void)? {
        guard !torndown, let filter else { return nil }
        return { filter.accept($0) }
    }

    func teardown() {
        guard !torndown else { return }
        torndown = true; stopReader?(); stopReader = nil; continuation?.finish(); continuation = nil; filter = nil
    }
}
