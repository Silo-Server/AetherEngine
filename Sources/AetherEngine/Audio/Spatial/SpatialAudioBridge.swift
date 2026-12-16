#if TrueHDObjectAudio || DTSXObjectAudio
import AudioToolbox
import CoreMedia
import Foundation
import os
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

// MARK: - SpatialAudioBridge

/// Decodes TrueHD Atmos / DTS:X, regresses objects onto a `SpatialSpeakerLayout` bed, and encodes as APAC or 24-bit PCM.
@available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
final class SpatialAudioBridge: AudioTranscodingBridge, @unchecked Sendable {
    static let sampleRate = ObjectAudioRendering.sampleRate
    static let bitRatePerChannel = 320_000
    static let pcmHLSCodecs = AudioBridge.pcmHLSCodecs
    static let silentFeedPacketThreshold = AudioBridge.trueHDSilentFeedPacketThreshold
    private static let encodeChunkFrames = 2048, maxSilenceFillFrames = sampleRate * 5, avNoPTS: Int64 = -0x7FFFFFFFFFFFFFFF - 1

    enum BridgeError: Error, CustomStringConvertible {
        case codecparAllocFailed, unsupportedSampleRate(Int), binauralUnavailable, shapingUnavailable
        var description: String {
            switch self {
            case .codecparAllocFailed: return "SpatialAudioBridge: avcodec_parameters_alloc failed"
            case .unsupportedSampleRate(let r): return "SpatialAudioBridge: object audio at \(r) Hz (48 kHz only)"
            case .binauralUnavailable: return "SpatialAudioBridge: the spatial mixer refused the bed for binaural"
            case .shapingUnavailable: return "SpatialAudioBridge: the shaping filter graph could not be built for the bed"
            }
        }
    }

    let layout: SpatialSpeakerLayout, format: SpatialBedFormat, binaural: Bool, shapesBed: Bool
    private(set) var encoderCodecpar: UnsafeMutablePointer<AVCodecParameters>?
    let encoderTimeBase = AVRational(num: 1, den: Int32(SpatialAudioBridge.sampleRate))
    let soundSampleEntryOverride: Data?, hlsCodecs: String, peakOutputBitRate: Int64
    let packetFormatDescription: CMAudioFormatDescription, encoderLeadingFrames: Int
    var servedChannelCount: Int? { binaural ? 2 : layout.channelCount }

    private let srcTimeBase: AVRational, decoder: ObjectAudioDecoding, sink: SpatialBedSink
    private var placement: ObjectAudioPlacement?, placementGeneration = -1, levelMeter: BedLevelMeter, limiter: PeakLimiter
    private var output: SpatialBedBuffer, pendingFrames = 0
    /// Pre-allocated pointer scratch arrays (zero per-40-sample-block allocs on TrueHD 1,200/s).
    private var outputOffsetScratch: [UnsafeMutablePointer<Float>], outputConstScratch: [UnsafePointer<Float>]
    private var splitter: BedRegression?, gainSnapshot = ObjectAudioGainSnapshot()
    private var gainsDirty = true, meterNeedsObserve = true, reportedMissingBed = false
    private var cachedLFEIndices: [Int] = [], lfeScratch: [Float] = [], lfeScratchSamples = 0, lfeScratchFrames = 0
    private var heldBack: Int { splitter?.backlog ?? 0 }

    private var originFrame: Int64?, encoderStartFrame: Int64?, encoderFramesIn: Int64 = 0, nextExpectedInputOffset: Int64?
    private var drainedAtEOF = false, decoderSelfResetsSeen = 0, reanchorPending = false, consecutiveFeedFailures = 0

    private let opLock = NSLock()
    private var stats = AudioBridge.FeedStats()
    private(set) var outputBytesLifetime: Int64 = 0
    private let activityLock = OSAllocatedUnfairLock<ObjectAudioActivity?>(initialState: nil)
    private var publishedActivity: ObjectAudioActivity?
    var objectAudioActivity: ObjectAudioActivity? { activityLock.withLock { $0 } }
    var onDecoderProducedNothing: (@Sendable (AudioBridge.FeedStats) -> Void)?
    private var decodedNothingReported = false

    init(srcTimeBase: AVRational, layout: SpatialSpeakerLayout, decoder: ObjectAudioDecoding,
         format requestedFormat: SpatialBedFormat = .apac, bitRate: Int? = nil,
         binaural: Bool = false, shaping: AudioShaping? = nil) throws {
        let format: SpatialBedFormat = binaural ? .lpcm : requestedFormat
        self.srcTimeBase = srcTimeBase; self.layout = layout; self.format = format; self.binaural = binaural; self.decoder = decoder
        levelMeter = BedLevelMeter(layout: layout, sampleRate: Self.sampleRate); limiter = PeakLimiter(sampleRate: Self.sampleRate)
        let rate: Int, baseSink: SpatialBedSink, codecpar: UnsafeMutablePointer<AVCodecParameters>?
        switch format {
        case .apac:
            rate = bitRate ?? layout.channelCount * Self.bitRatePerChannel
            let encoder = try APACEncoder(layout: layout, sampleRate: Double(Self.sampleRate), bitRate: rate)
            baseSink = APACEncodePipeline(encoder: encoder, channels: layout.channelCount, bufferFrames: Self.encodeChunkFrames * 4)
            packetFormatDescription = encoder.formatDescription
            soundSampleEntryOverride = APACSampleEntry.sampleEntry(magicCookie: encoder.magicCookie, sampleRate: Self.sampleRate)
            hlsCodecs = APACSampleEntry.codecsString(channelCount: layout.channelCount); codecpar = Self.makeStandInCodecpar()
        case .lpcm where binaural:
            rate = 2 * PCMBedPacker.bytesPerSample * 8 * Self.sampleRate
            guard let bSink = BinauralBedSink(layout: layout, sampleRate: Self.sampleRate, bufferFrames: Self.encodeChunkFrames * 4),
                  let desc = PCMBedPacker.stereoFormatDescription(sampleRate: Self.sampleRate) else { throw BridgeError.binauralUnavailable }
            baseSink = bSink; packetFormatDescription = desc; soundSampleEntryOverride = nil; hlsCodecs = Self.pcmHLSCodecs
            codecpar = PCMBedPacker.makeCodecpar(speakers: [.left, .right], sampleRate: Self.sampleRate)
        case .lpcm:
            rate = layout.channelCount * PCMBedPacker.bytesPerSample * 8 * Self.sampleRate
            baseSink = PCMBedPacker(channels: layout.channelCount, bufferFrames: Self.encodeChunkFrames * 4)
            guard let desc = PCMBedPacker.formatDescription(layout: layout, sampleRate: Self.sampleRate) else { throw BridgeError.codecparAllocFailed }
            packetFormatDescription = desc; soundSampleEntryOverride = nil; hlsCodecs = Self.pcmHLSCodecs
            codecpar = PCMBedPacker.makeCodecpar(layout: layout, sampleRate: Self.sampleRate)
        }
        if !binaural, let shaping, shaping.shapesBedInPlace {
            guard let shaper = BedShaper(shaping: shaping, speakers: layout.speakers, sampleRate: Self.sampleRate) else {
                baseSink.close(); throw BridgeError.shapingUnavailable
            }
            sink = ShapedBedSink(inner: baseSink, shaper: shaper, bufferFrames: Self.encodeChunkFrames * 4); shapesBed = true
        } else { sink = baseSink; shapesBed = false }
        peakOutputBitRate = Int64(rate); encoderLeadingFrames = sink.leadingFrames
        let initial = sink.takeInitialBuffer()
        output = initial; outputOffsetScratch = initial.planes; outputConstScratch = initial.planes.map { UnsafePointer($0) }
        guard let cp = codecpar else { throw BridgeError.codecparAllocFailed }
        encoderCodecpar = cp
        EngineLog.emitLazy("[SpatialAudioBridge] init: layout=\(layout.rawValue) format=\(format.rawValue)"
                       + (binaural ? " binaural stereo" : "") + (shapesBed ? " AE#923 shaped (\(shaping?.summary ?? ""))" : "")
                       + " bitRate=\(rate / 1000) kbps codecs=\(hlsCodecs) priming=\(encoderLeadingFrames) frames", category: .session)
    }

    deinit { cleanup() }

    private static func makeStandInCodecpar() -> UnsafeMutablePointer<AVCodecParameters>? {
        guard let cp = avcodec_parameters_alloc() else { return nil }
        cp.pointee.codec_type = AVMEDIA_TYPE_AUDIO; cp.pointee.codec_id = AV_CODEC_ID_ALAC
        cp.pointee.sample_rate = Int32(sampleRate); cp.pointee.frame_size = Int32(APACEncoder.framesPerPacket)
        cp.pointee.bits_per_raw_sample = 16; cp.pointee.bits_per_coded_sample = 16; av_channel_layout_default(&cp.pointee.ch_layout, 2)
        let cookie: [UInt8] = [0, 0, 0, 36, 0x61, 0x6C, 0x61, 0x63, 0, 0, 0, 0, 0, 0, 4, 0, 0, 16, 40, 10, 14, 2,
                               0, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xBB, 0x80]
        if let extra = av_mallocz(cookie.count + Int(AV_INPUT_BUFFER_PADDING_SIZE))?.assumingMemoryBound(to: UInt8.self) {
            extra.update(from: cookie, count: cookie.count); cp.pointee.extradata = extra; cp.pointee.extradata_size = Int32(cookie.count)
        }
        return cp
    }

    // MARK: - AudioTranscodingBridge

    var feedStats: AudioBridge.FeedStats { stats }
    var fifoSampleCount: Int { 0 }
    var liveBytes: AudioBridge.LiveBytes { .init(fifoSamples: 0, fifoBytes: 0, swrDelaySamples: 0, swrDelayBytes: 0) }

    func feed(packet: UnsafePointer<AVPacket>) throws -> [UnsafeMutablePointer<AVPacket>] {
        opLock.lock(); defer { opLock.unlock() }
        stats.packetsFed += 1; stats.packetsFedSinceLastEnqueue += 1
        defer { if stats.decodedNothing && stats.packetsFedSinceLastEnqueue >= Self.silentFeedPacketThreshold { reportDecodedNothing("the object decoder has produced nothing") } }
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return [] }
        do { try decoder.push(UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))) } catch {
            stats.packetsRejected += 1; noteDecoderSelfReset(); noteFeedFailure(error)
            var results: [UnsafeMutablePointer<AVPacket>] = []; collectEncoded(into: &results, noteFailure: false); return results
        }
        if originFrame == nil {
            let ts = packet.pointee.pts != Self.avNoPTS ? packet.pointee.pts : packet.pointee.dts
            if ts != Self.avNoPTS { originFrame = av_rescale_q(ts, srcTimeBase, encoderTimeBase) }
        }
        var results: [UnsafeMutablePointer<AVPacket>] = []
        do {
            while let block = try decoder.nextBlock() { stats.framesDecoded += 1; try renderAndEncode(block, into: &results) }
            consecutiveFeedFailures = 0
        } catch { stats.decodeErrors += 1; noteDecoderSelfReset(); noteFeedFailure(error) }
        collectEncoded(into: &results); return results
    }

    private func noteDecoderSelfReset() {
        guard decoder.selfResetCount != decoderSelfResetsSeen else { return }
        decoderSelfResetsSeen = decoder.selfResetCount; originFrame = nil; nextExpectedInputOffset = nil; reanchorPending = encoderStartFrame != nil
    }
    private func noteFeedFailure(_ error: Error) {
        consecutiveFeedFailures += 1
        if consecutiveFeedFailures == 1 || consecutiveFeedFailures % Self.silentFeedPacketThreshold == 0 {
            EngineLog.emitLazy("[SpatialAudioBridge] feed failed (\(consecutiveFeedFailures) in a row): \(error)", category: .session)
        }
        if consecutiveFeedFailures >= Self.silentFeedPacketThreshold { reportDecodedNothing("every feed has failed for \(consecutiveFeedFailures) packets") }
    }
    private func reportDecodedNothing(_ reason: String) {
        guard !decodedNothingReported else { return }
        decodedNothingReported = true
        EngineLog.emitLazy("[SpatialAudioBridge] ERROR: AE#641 \(reason): \(stats.summary)", category: .session)
        onDecoderProducedNothing?(stats)
    }

    func settle() -> [UnsafeMutablePointer<AVPacket>] {
        opLock.lock(); defer { opLock.unlock() }
        var results: [UnsafeMutablePointer<AVPacket>] = []
        renderHeldBlocks(into: &results)
        let settled = sink.settle(); wrap(settled.packets, into: &results); noteEncodeErrors(settled.errors); return results
    }

    func flush() -> [UnsafeMutablePointer<AVPacket>] {
        opLock.lock(); defer { opLock.unlock() }
        guard !drainedAtEOF else { return [] }
        drainedAtEOF = true; var results: [UnsafeMutablePointer<AVPacket>] = []
        renderHeldBlocks(into: &results); drainSplitter(); encodePending(); flushLFEMeter()
        logLevels(levelMeter.restart())
        let finished = sink.finish(); wrap(finished.packets, into: &results); noteEncodeErrors(finished.errors)
        if !results.isEmpty { EngineLog.emitLazy("[SpatialAudioBridge] EOF flush emitted \(results.count) tail packet(s)", category: .session) }
        return results
    }

    func startSegment() {
        opLock.lock(); defer { opLock.unlock() }
        decoder.reset(); placement?.reset(); splitter?.reset(); sink.reset(); limiter.reset()
        flushLFEMeter(); logLevels(levelMeter.restart())
        pendingFrames = 0; originFrame = nil; encoderStartFrame = nil; encoderFramesIn = 0; nextExpectedInputOffset = nil; drainedAtEOF = false
        decoderSelfResetsSeen = decoder.selfResetCount; reanchorPending = false; consecutiveFeedFailures = 0
        gainsDirty = true; meterNeedsObserve = true; cachedLFEIndices.removeAll(keepingCapacity: true)
    }

    func noteTimelineJump(deltaSeconds: Double) {
        opLock.lock(); defer { opLock.unlock() }
        guard deltaSeconds > 0, let start = encoderStartFrame else { return }
        let frames = Int64((deltaSeconds * Double(Self.sampleRate)).rounded())
        encoderStartFrame = start + frames; sink.shift(by: frames)
    }

    func close() { opLock.lock(); defer { opLock.unlock() }; flushLFEMeter(); logLevels(levelMeter.restart()); sink.close(); cleanup() }
    private func cleanup() { if encoderCodecpar != nil { avcodec_parameters_free(&encoderCodecpar) } }

    // MARK: - Pipeline

    private func fillOutputOffsets() { let p = output.planes; for c in 0..<p.count { outputOffsetScratch[c] = p[c] + pendingFrames } }
    private func flushLFEMeter() {
        guard lfeScratchSamples > 0, lfeScratchFrames > 0 else { lfeScratchSamples = 0; lfeScratchFrames = 0; return }
        let samples = lfeScratchSamples, frames = lfeScratchFrames; lfeScratchSamples = 0; lfeScratchFrames = 0
        lfeScratch.withUnsafeBufferPointer { levelMeter.addLFEInput($0.baseAddress!, sampleCount: samples, frames: frames) }
    }
    private func publishActivityIfNeeded() {
        let current = levelMeter.activity
        guard current != publishedActivity else { return }
        publishedActivity = current; activityLock.withLock { $0 = current }
    }
    private func renderHeldBlocks(into results: inout [UnsafeMutablePointer<AVPacket>]) {
        decoder.releaseHeldBlocks()
        do { while let block = try decoder.nextBlock() { stats.framesDecoded += 1; try renderAndEncode(block, into: &results) } }
        catch { EngineLog.emitLazy("[SpatialAudioBridge] drain of held blocks failed: \(error)", category: .session) }
    }

    private func renderAndEncode(_ block: ObjectAudioDecodedBlock, into results: inout [UnsafeMutablePointer<AVPacket>]) throws {
        guard block.sampleRate == Self.sampleRate else { throw BridgeError.unsupportedSampleRate(block.sampleRate) }
        guard block.frameCount > 0 else { return }

        let rebuilt = placement == nil || block.configurationGeneration != placementGeneration
        if rebuilt {
            flushLFEMeter()
            EngineLog.emitLazy("[SpatialAudioBridge] object configuration\(placement == nil ? "" : " changed, placement rebuilt"): "
                           + BedLevelMeter.configurationSummary(block.roles), category: .session)
            placement = ObjectAudioPlacement(layout: layout, roles: block.roles); placementGeneration = block.configurationGeneration; gainsDirty = true
        }
        if rebuilt || meterNeedsObserve { cachedLFEIndices = block.roles.indices.filter { block.roles[$0] == .lfe } }
        if rebuilt || meterNeedsObserve || !block.updates.isEmpty {
            levelMeter.observe(roles: block.roles, updates: block.updates, configurationChanged: rebuilt)
            meterNeedsObserve = false; publishActivityIfNeeded()
        }
        if !cachedLFEIndices.isEmpty {
            let needed = lfeScratchSamples + cachedLFEIndices.count * block.frameCount
            if lfeScratch.count < needed {
                let cap = max(needed, Self.encodeChunkFrames * cachedLFEIndices.count)
                lfeScratch.reserveCapacity(cap); lfeScratch.append(contentsOf: repeatElement(Float(0), count: cap - lfeScratch.count))
            }
            var copiedAny = false
            lfeScratch.withUnsafeMutableBufferPointer { dst in
                for idx in cachedLFEIndices where idx < block.planes.count {
                    (dst.baseAddress! + lfeScratchSamples).update(from: block.planes[idx], count: block.frameCount)
                    lfeScratchSamples += block.frameCount; copiedAny = true
                }
            }
            if copiedAny { lfeScratchFrames += block.frameCount }
        }

        if encoderStartFrame == nil {
            encoderStartFrame = (originFrame ?? 0) + block.inputFrameOffset
        } else if reanchorPending, let start = encoderStartFrame {
            reanchorPending = false
            place(at: (originFrame ?? start + encoderFramesIn + Int64(pendingFrames + heldBack)) + block.inputFrameOffset)
        } else if let expected = nextExpectedInputOffset, block.inputFrameOffset > expected, let start = encoderStartFrame {
            place(at: start + encoderFramesIn + Int64(pendingFrames + heldBack) + (block.inputFrameOffset - expected))
        }
        nextExpectedInputOffset = block.inputFrameOffset + Int64(block.frameCount)

        output.ensureCapacity(pendingFrames + block.frameCount, keeping: pendingFrames)
        if !block.updates.isEmpty { placement!.apply(block.updates); gainsDirty = true }
        if let bed = block.bed {
            if splitter?.bedRoles != bed.roles || splitter?.folds != bed.folds {
                drainSplitter(); output.ensureCapacity(pendingFrames + block.frameCount, keeping: pendingFrames)
                splitter = BedRegression(layout: layout, bedRoles: bed.roles, folds: bed.folds); gainsDirty = true
                EngineLog.emitLazy("[SpatialAudioBridge] every output from the stream's \(bed.roles.count)-channel presentation, "
                               + "regressed onto the layout (latency \(BedRegression.latency) frames)", category: .session)
            }
            if gainsDirty { placement!.snapshot(into: &gainSnapshot); splitter!.setGains(gainSnapshot); gainsDirty = false }
            fillOutputOffsets()
            pendingFrames += splitter!.process(elements: block.planes, bed: bed.planes, frameCount: block.frameCount, output: outputOffsetScratch)
        } else if let splitter {
            fillOutputOffsets()
            pendingFrames += splitter.process(elements: nil, bed: nil, frameCount: block.frameCount, output: outputOffsetScratch)
        } else {
            if !reportedMissingBed {
                reportedMissingBed = true
                EngineLog.emitLazy("[SpatialAudioBridge] WARNING: object presentation without a channel presentation, playing silence until one arrives", category: .session)
            }
            for plane in output.planes { (plane + pendingFrames).update(repeating: 0, count: block.frameCount) }
            pendingFrames += block.frameCount
        }
        stats.samplesEnqueued += Int64(block.frameCount); stats.packetsFedSinceLastEnqueue = 0
        if pendingFrames >= Self.encodeChunkFrames { encodePending() }
    }

    private func place(at target: Int64) {
        guard let start = encoderStartFrame else { return }
        let gap = target - (start + encoderFramesIn + Int64(pendingFrames + heldBack))
        if gap == 0 { return }
        if gap > 0, gap <= Int64(Self.maxSilenceFillFrames) { encodeSilence(frames: Int(gap)); return }
        drainSplitter(); encodePending(); sink.restart(); limiter.reset()
        encoderStartFrame = target; encoderFramesIn = 0
        EngineLog.emitLazy("[SpatialAudioBridge] encoder re-anchored \(String(format: "%+.3f", Double(gap) / Double(Self.sampleRate))) s off its running position", category: .session)
    }

    private func encodeSilence(frames: Int) {
        var remaining = frames
        while remaining > 0 {
            let n = min(remaining, max(Self.encodeChunkFrames - pendingFrames, 0))
            if n == 0 { encodePending(); continue }
            output.ensureCapacity(pendingFrames + n, keeping: pendingFrames)
            if let splitter { fillOutputOffsets(); pendingFrames += splitter.process(elements: nil, bed: nil, frameCount: n, output: outputOffsetScratch) }
            else { for plane in output.planes { (plane + pendingFrames).update(repeating: 0, count: n) }; pendingFrames += n }
            remaining -= n; if pendingFrames >= Self.encodeChunkFrames { encodePending() }
        }
    }

    private func drainSplitter() {
        guard let splitter, splitter.backlog > 0 else { return }
        output.ensureCapacity(pendingFrames + splitter.backlog, keeping: pendingFrames)
        fillOutputOffsets(); pendingFrames += splitter.drain(output: outputOffsetScratch); gainsDirty = true
    }
    private func encodePending() {
        guard pendingFrames > 0 else { return }
        let frames = pendingFrames; pendingFrames = 0
        guard let start = encoderStartFrame else { return }
        flushLFEMeter()
        limiter.process(output.planes, frameCount: frames)
        let position = start + encoderFramesIn
        for c in 0..<output.planes.count { outputConstScratch[c] = UnsafePointer(output.planes[c]) }
        logLevels(levelMeter.add(outputConstScratch, frameCount: frames, startSeconds: Double(position) / Double(Self.sampleRate)))
        output = sink.submit(output, frames: frames, position: position); encoderFramesIn += Int64(frames)
    }
    private func collectEncoded(into results: inout [UnsafeMutablePointer<AVPacket>], noteFailure: Bool = true) {
        let encoded = sink.collect(); wrap(encoded.packets, into: &results); noteEncodeErrors(encoded.errors, noteFailure: noteFailure)
    }
    private func noteEncodeErrors(_ errors: [Error], noteFailure: Bool = true) {
        guard let first = errors.first else { return }
        stats.encodeErrors += errors.count; if noteFailure { noteFeedFailure(first) }
    }
    private func logLevels(_ line: String?) {
        guard let line else { return }
        let limited = limiter.takeLimitedFrames()
        let note = limited.frames > 0 ? String(format: "; limiter reduced %d frames, deepest %.1f dB", limited.frames, limited.deepestDB) : ""
        EngineLog.emitLazy("[SpatialAudioBridge] \(line)\(note)", category: .session)
    }
    private func wrap(_ packets: [SpatialBedPacket], into results: inout [UnsafeMutablePointer<AVPacket>]) {
        for p in packets {
            guard let avpkt = trackedPacketAlloc() else { continue }
            guard av_new_packet(avpkt, Int32(p.data.count)) >= 0 else { var owned: UnsafeMutablePointer<AVPacket>? = avpkt; trackedPacketFree(&owned); continue }
            p.data.withUnsafeBytes { if let base = $0.bindMemory(to: UInt8.self).baseAddress, p.data.count > 0 { avpkt.pointee.data.update(from: base, count: p.data.count) } }
            avpkt.pointee.pts = p.pts; avpkt.pointee.dts = p.pts; avpkt.pointee.duration = Int64(p.frames)
            if p.isSync { avpkt.pointee.flags |= AV_PKT_FLAG_KEY }
            outputBytesLifetime += Int64(p.data.count); stats.packetsEmitted += 1; results.append(avpkt)
        }
    }
}

// MARK: - SoftwareAPACProducer

@available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
final class SoftwareAPACProducer: SoftwareAudioProducing, @unchecked Sendable {
    private let bridge: SpatialAudioBridge, sampleRate = Double(SpatialAudioBridge.sampleRate), tap: LazyTapDecoder
    private let loggedFeedError = OSAllocatedUnfairLock(initialState: false), feedLock = NSLock()
    private var _feedEpoch: UInt64 = 0

    var objectAudioActivity: ObjectAudioActivity? { bridge.objectAudioActivity }
    var feedEpoch: UInt64 { feedLock.withLock { _feedEpoch } }
    var firstBufferPacketBudget: Int { SpatialAudioBridge.silentFeedPacketThreshold }

    init(bridge: SpatialAudioBridge, stream: UnsafeMutablePointer<AVStream>) { self.bridge = bridge; tap = LazyTapDecoder(stream: stream) }
    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] { feedLock.withLock { feed(packet) } }
    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64) -> [CMSampleBuffer] { feedLock.withLock { epoch == _feedEpoch ? feed(packet) : [] } }

    private func feed(_ packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] {
        do { return buffers(from: try bridge.feed(packet: packet)) } catch {
            if loggedFeedError.withLock({ v -> Bool in defer { v = true }; return !v }) {
                EngineLog.emitLazy("[SWHost] ERROR: object-audio bridge refused a packet (\(error)); later ones are not logged", category: .swPlayback)
            }
            return []
        }
    }

    func endOfStream() -> [CMSampleBuffer] { buffers(from: bridge.flush()) }
    private func buffers(from packets: [UnsafeMutablePointer<AVPacket>]) -> [CMSampleBuffer] {
        let leading = Int64(bridge.encoderLeadingFrames)
        var out: [CMSampleBuffer] = []; out.reserveCapacity(packets.count)
        for encoded in packets {
            if let data = encoded.pointee.data, encoded.pointee.size > 0,
               let sample = Self.sampleBuffer(bytes: UnsafeRawBufferPointer(start: data, count: Int(encoded.pointee.size)),
                                              seconds: Double(encoded.pointee.pts - leading) / sampleRate,
                                              formatDescription: bridge.packetFormatDescription,
                                              pcmFrames: bridge.format == .lpcm ? Int(encoded.pointee.duration) : nil) {
                out.append(sample)
            }
            var owned: UnsafeMutablePointer<AVPacket>? = encoded; trackedPacketFree(&owned)
        }
        return out
    }
    static func sampleBuffer(bytes: UnsafeRawBufferPointer, seconds: Double,
                             formatDescription: CMAudioFormatDescription, pcmFrames: Int? = nil) -> CMSampleBuffer? {
        AudioSampleBuffers.make(bytes: bytes, seconds: seconds, formatDescription: formatDescription,
                                sampleCount: pcmFrames ?? 1, compressedPacket: pcmFrames == nil)
    }
    func flush() { feedLock.withLock { _feedEpoch &+= 1; bridge.startSegment() }; tap.flush() }
    func close() { bridge.close(); tap.close() }
    func tapBuffers(for packet: UnsafeMutablePointer<AVPacket>, produced: [CMSampleBuffer]) -> [CMSampleBuffer] { tap.buffers(for: packet) }
}
#endif
