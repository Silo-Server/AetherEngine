import Foundation
import CoreMedia
import AudioToolbox
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

// MARK: - SoftwareEAC3Passthrough

final class SoftwareEAC3Passthrough: SoftwareAudioProducing, @unchecked Sendable {
    struct Entry { let formatDescription: CMAudioFormatDescription, carriesJOC: Bool }

    enum Probe {
        case notEAC3, noAudioPacket, budgetExhausted, dec3BuildFailed, found(Entry)
        var entry: Entry? { if case .found(let e) = self { return e }; return nil }
        func pcmReason(channels: Int32) -> String {
            switch self {
            case .notEAC3: "not E-AC-3"
            case .noAudioPacket: "no audio packet in the first packets"
            case .budgetExhausted: "the look at the stream ran out of its byte budget"
            case .dec3BuildFailed: "the dec3 box could not be built from the first packets"
            case .found(let e): e.carriesJOC ? "JOC, but \(channels) channels is not the 5.1 bed" : "no JOC in the dec3 box"
            }
        }
    }

    private static let framesPerPacket: Int64 = 1536, sampleRate: Double = 48_000
    private let formatDescription: CMAudioFormatDescription, timeBase: AVRational, tap: LazyTapDecoder, lock = NSLock()
    private var nextSeconds: Double?

    init(stream: UnsafeMutablePointer<AVStream>, formatDescription: CMAudioFormatDescription) throws {
        self.formatDescription = formatDescription; self.timeBase = stream.pointee.time_base; self.tap = LazyTapDecoder(stream: stream)
    }

    static func entry(codecpar: UnsafePointer<AVCodecParameters>, packet: UnsafePointer<AVPacket>) -> Entry? {
        guard let box = dec3Box(codecpar: codecpar, packet: packet), let desc = formatDescription(dec3Box: box) else { return nil }
        return Entry(formatDescription: desc, carriesJOC: RemoteHLSStreamDescription.eac3CarriesJOC(dec3: box))
    }

    static func formatDescription(dec3Box: Data) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatEnhancedAC3, mFormatFlags: 0,
                                               mBytesPerPacket: 0, mFramesPerPacket: UInt32(framesPerPacket), mBytesPerFrame: 0,
                                               mChannelsPerFrame: 6, mBitsPerChannel: 0, mReserved: 0)
        var layout = AudioChannelLayout(); layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_C
        var desc: CMAudioFormatDescription?
        let status = dec3Box.withUnsafeBytes {
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
                                           layout: &layout, magicCookieSize: $0.count, magicCookie: $0.baseAddress, extensions: nil, formatDescriptionOut: &desc)
        }
        return status == noErr ? desc : nil
    }

    static func dec3Box(codecpar: UnsafePointer<AVCodecParameters>, packet: UnsafePointer<AVPacket>) -> Data? {
        var ctxOut: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&ctxOut, nil, "mp4", "dec3.mp4") == 0, let ctx = ctxOut else { return nil }
        defer { avformat_free_context(ctx) }
        var pb: UnsafeMutablePointer<AVIOContext>?
        guard avio_open_dyn_buf(&pb) >= 0, let pbCtx = pb else { return nil }
        ctx.pointee.pb = pbCtx
        let written = muxOnePacket(ctx: ctx, codecpar: codecpar, packet: packet)
        var bytes: UnsafeMutablePointer<UInt8>?
        let size = avio_close_dyn_buf(pbCtx, &bytes)
        defer { if bytes != nil { av_free(bytes) } }
        guard written, size > 8, let bytes else { return nil }
        return findBox("dec3", in: UnsafeBufferPointer(start: bytes, count: Int(size)))
    }

    private static func muxOnePacket(ctx: UnsafeMutablePointer<AVFormatContext>, codecpar: UnsafePointer<AVCodecParameters>,
                                     packet: UnsafePointer<AVPacket>) -> Bool {
        guard let stream = avformat_new_stream(ctx, nil), avcodec_parameters_copy(stream.pointee.codecpar, codecpar) >= 0 else { return false }
        stream.pointee.codecpar.pointee.codec_tag = 0; stream.pointee.time_base = AVRational(num: 1, den: Int32(sampleRate))
        guard avformat_write_header(ctx, nil) >= 0 else { return false }
        var cloned: UnsafeMutablePointer<AVPacket>? = av_packet_clone(packet); defer { av_packet_free(&cloned) }
        guard let copy = cloned else { return false }
        copy.pointee.stream_index = 0; copy.pointee.pts = 0; copy.pointee.dts = 0; copy.pointee.duration = framesPerPacket
        return av_write_frame(ctx, copy) >= 0 && av_write_trailer(ctx) >= 0
    }

    static func findBox(_ type: String, in bytes: UnsafeBufferPointer<UInt8>) -> Data? { AudioISOBox.findBoxInMoov(type, in: bytes) }

    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return [] }
        let tb = timeBase, ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        let seconds: Double? = lock.withLock {
            let s: Double
            if ticks != Int64.min, tb.den > 0 { s = Double(ticks) * Double(tb.num) / Double(tb.den) }
            else if let next = nextSeconds { s = next } else { return nil }
            nextSeconds = s + Double(Self.framesPerPacket) / Self.sampleRate; return s
        }
        guard let seconds, let buf = Self.sampleBuffer(bytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)),
                                                       seconds: seconds, formatDescription: formatDescription) else { return [] }
        return [buf]
    }

    static func sampleBuffer(bytes: UnsafeRawBufferPointer, seconds: Double, formatDescription: CMAudioFormatDescription) -> CMSampleBuffer? {
        AudioSampleBuffers.make(bytes: bytes, seconds: seconds, formatDescription: formatDescription, sampleCount: 1, compressedPacket: true)
    }

    func flush() { lock.withLock { nextSeconds = nil }; tap.flush() }
    func close() { tap.close() }
    func tapBuffers(for packet: UnsafeMutablePointer<AVPacket>, produced: [CMSampleBuffer]) -> [CMSampleBuffer] { tap.buffers(for: packet) }
}

// MARK: - SoftwareEAC3AtmosDecoder

/// AudioToolbox `ec+3` object decoder: decodes directly to Float32 when `BedShaper` is active,
/// packs via Accelerate `PCM24Packer`, and supports zero-CMSampleBuffer emission for `EAC3JOCBedBridge`.
final class SoftwareEAC3AtmosDecoder: SoftwareAudioProducing, @unchecked Sendable {
    enum OpenError: Error, CustomStringConvertible {
        case noCookie, converter(OSStatus), cookie(OSStatus), layout(OSStatus), bedFormat, shaping
        var description: String {
            switch self {
            case .noCookie: "no dec3 cookie"
            case .converter(let s): "AudioConverterNew \(s)"
            case .cookie(let s): "decompression cookie \(s)"
            case .layout(let s): "output channel layout \(s)"
            case .bedFormat: "no PCM bed format description"
            case .shaping: "the shaping filter graph could not be built for the bed"
            }
        }
    }

    static let jocFormatID = AudioFormatID(0x6563_2B33), sampleRate: Double = 48_000
    static let framesPerPacket = 1536, leadingFrameOffset: Int64 = 224, reanchorThresholdSeconds = 0.1

    let layout: SpatialSpeakerLayout
    private let channels: Int, converterBytesPerFrame: Int, bedFormat: CMAudioFormatDescription, timeBase: AVRational
    private let tap: LazyTapDecoder, lock = NSLock(), input = AudioConverterPacketInput(), shaper: BedShaper?
    private var converter: AudioConverterRef?, _feedEpoch: UInt64 = 0, anchorSeconds: Double?, anchorFrame: Int64 = 0
    private var producedFrames: Int64 = 0, nextSeconds: Double?, outputStorage: [Float], loggedError = false
    private var shapedOut: [UInt8] = [], packScratchFloat: [Float] = [], packScratchInt32: [Int32] = []

    var shapesBed: Bool { shaper != nil }
    var feedEpoch: UInt64 { lock.withLock { _feedEpoch } }

    init(stream: UnsafeMutablePointer<AVStream>, entry: SoftwareEAC3Passthrough.Entry,
         layout: SpatialSpeakerLayout, shaping: AudioShaping? = nil) throws {
        var cookieSize = 0
        guard let cookie = CMAudioFormatDescriptionGetMagicCookie(entry.formatDescription, sizeOut: &cookieSize), cookieSize > 0 else { throw OpenError.noCookie }
        guard let bed = PCMBedPacker.formatDescription(layout: layout, sampleRate: Int(Self.sampleRate)) else { throw OpenError.bedFormat }
        var builtShaper: BedShaper?
        if let shaping, shaping.shapesBedInPlace {
            guard let made = BedShaper(shaping: shaping, speakers: layout.speakers, sampleRate: Int(Self.sampleRate)) else { throw OpenError.shaping }
            builtShaper = made
        }
        var inDesc = AudioStreamBasicDescription(mSampleRate: Self.sampleRate, mFormatID: Self.jocFormatID, mFormatFlags: 0,
                                                 mBytesPerPacket: 0, mFramesPerPacket: UInt32(Self.framesPerPacket), mBytesPerFrame: 0,
                                                 mChannelsPerFrame: 16, mBitsPerChannel: 0, mReserved: 0)
        var outDesc: AudioStreamBasicDescription = builtShaper != nil
            ? AudioStreamBasicDescription(mSampleRate: Self.sampleRate, mFormatID: kAudioFormatLinearPCM,
                                          mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                          mBytesPerPacket: UInt32(layout.channelCount * 4), mFramesPerPacket: 1,
                                          mBytesPerFrame: UInt32(layout.channelCount * 4),
                                          mChannelsPerFrame: UInt32(layout.channelCount), mBitsPerChannel: 32, mReserved: 0)
            : CMAudioFormatDescriptionGetStreamBasicDescription(bed)!.pointee
        var made: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &made)
        guard status == noErr, let made else { throw OpenError.converter(status) }
        let cookieStatus = AudioConverterSetProperty(made, kAudioConverterDecompressionMagicCookie, UInt32(cookieSize), cookie)
        guard cookieStatus == noErr else { AudioConverterDispose(made); throw OpenError.cookie(cookieStatus) }
        var acl = AudioChannelLayout(); acl.mChannelLayoutTag = layout.channelLayoutTag
        let layoutStatus = AudioConverterSetProperty(made, kAudioConverterOutputChannelLayout, UInt32(MemoryLayout<AudioChannelLayout>.size), &acl)
        guard layoutStatus == noErr else { AudioConverterDispose(made); throw OpenError.layout(layoutStatus) }

        self.layout = layout; self.channels = layout.channelCount; self.converterBytesPerFrame = Int(outDesc.mBytesPerFrame)
        self.bedFormat = bed; self.timeBase = stream.pointee.time_base; self.tap = LazyTapDecoder(stream: stream)
        self.converter = made; self.shaper = builtShaper
        self.outputStorage = [Float](repeating: 0, count: (Self.framesPerPacket * 2 * Int(outDesc.mBytesPerFrame) + 3) / 4)
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] { decode(packet: packet, epoch: nil) }
    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64) -> [CMSampleBuffer] { decode(packet: packet, epoch: Optional(epoch)) }

    private func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64?) -> [CMSampleBuffer] {
        lock.withLock {
            if let epoch, epoch != _feedEpoch { return [] }
            var out: [CMSampleBuffer] = []
            feedRaw(packet) { if let buf = self.makeSampleBuffer(bytes: $0, frames: $1, ptsFrames: $2) { out.append(buf) } }
            return out
        }
    }

    func decodeRaw(packet: UnsafePointer<AVPacket>, emit: (UnsafeRawBufferPointer, Int, Int64) -> Void) { lock.withLock { feedRaw(packet, emit: emit) } }

    func endOfStream() -> [CMSampleBuffer] {
        lock.withLock {
            var out: [CMSampleBuffer] = []
            endOfStreamRawLocked { if let buf = self.makeSampleBuffer(bytes: $0, frames: $1, ptsFrames: $2) { out.append(buf) } }
            return out
        }
    }

    func endOfStreamRaw(emit: (UnsafeRawBufferPointer, Int, Int64) -> Void) { lock.withLock { endOfStreamRawLocked(emit: emit) } }

    private func makeSampleBuffer(bytes: UnsafeRawBufferPointer, frames: Int, ptsFrames: Int64) -> CMSampleBuffer? {
        AudioSampleBuffers.make(bytes: bytes, time: CMTime(value: ptsFrames, timescale: CMTimeScale(Self.sampleRate)),
                                formatDescription: bedFormat, sampleCount: frames, compressedPacket: false)
    }

    private func ptsFrames(atPosition pos: Int64) -> Int64 { anchorFrame + pos + Self.leadingFrameOffset }

    private func feedRaw(_ packet: UnsafePointer<AVPacket>, emit: (UnsafeRawBufferPointer, Int, Int64) -> Void) {
        guard let converter, let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        let tb = timeBase, ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        let seconds: Double
        if ticks != Int64.min, tb.den > 0 { seconds = Double(ticks) * Double(tb.num) / Double(tb.den) }
        else if let next = nextSeconds { seconds = next } else { return }
        if let expected = nextSeconds, let anchor = anchorSeconds, abs(seconds - expected) > Self.reanchorThresholdSeconds {
            drainShaperLocked(emit: emit)
            anchorSeconds = anchor + (seconds - expected); anchorFrame = Int64((anchorSeconds! * Self.sampleRate).rounded())
        }
        nextSeconds = seconds + Double(Self.framesPerPacket) / Self.sampleRate
        if anchorSeconds == nil { anchorSeconds = seconds; anchorFrame = Int64((seconds * Self.sampleRate).rounded()); producedFrames = 0 }
        input.arm(bytes: UnsafeMutableRawPointer(data), count: Int(packet.pointee.size))
        defer { input.bytes = nil }
        drainLocked(converter, emit: emit)
    }

    private func endOfStreamRawLocked(emit: (UnsafeRawBufferPointer, Int, Int64) -> Void) {
        guard let converter else { return }
        input.bytes = nil; input.consumed = true; input.atEnd = true; defer { input.atEnd = false }
        drainLocked(converter, emit: emit); drainShaperLocked(emit: emit)
    }

    private func drainShaperLocked(emit: (UnsafeRawBufferPointer, Int, Int64) -> Void) {
        guard let shaper, anchorSeconds != nil else { return }
        shaper.drain { if let pts = $2 { self.emitShaped($0, frames: $1, position: pts, emit: emit) } }
        shaper.reset()
    }

    private func drainLocked(_ converter: AudioConverterRef, emit: (UnsafeRawBufferPointer, Int, Int64) -> Void) {
        let capacity = (outputStorage.count * 4) / converterBytesPerFrame
        while true {
            var frames = UInt32(capacity)
            let status: OSStatus = outputStorage.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels), mDataByteSize: UInt32(capacity * converterBytesPerFrame), mData: raw.baseAddress))
                return AudioConverterFillComplexBuffer(converter, AudioConverterPacketInput.supplyInput, Unmanaged.passUnretained(input).toOpaque(), &frames, &list, nil)
            }
            if frames > 0, anchorSeconds != nil {
                let n = Int(frames), pos = producedFrames; producedFrames += Int64(n)
                outputStorage.withUnsafeBufferPointer { samples in
                    if let shaper {
                        shaper.process(samples.baseAddress!, frames: n, position: pos) {
                            self.emitShaped($0, frames: $1, position: $2 ?? pos, emit: emit)
                        }
                    } else {
                        let bytes = UnsafeRawBufferPointer(samples).prefix(n * converterBytesPerFrame)
                        emit(UnsafeRawBufferPointer(rebasing: bytes), n, ptsFrames(atPosition: pos))
                    }
                }
            }
            if status == AudioConverterPacketInput.needMoreInput || (status == noErr && frames == 0) { break }
            if status != noErr {
                if !loggedError { loggedError = true; EngineLog.emitLazy("[SWHost] ERROR: E-AC-3 JOC decode failed (\(status))", category: .swPlayback) }
                break
            }
            if frames < UInt32(capacity) && input.consumed { break }
        }
    }

    private func emitShaped(_ samples: UnsafePointer<Float>, frames: Int, position: Int64, emit: (UnsafeRawBufferPointer, Int, Int64) -> Void) {
        guard frames > 0 else { return }
        let sampleCount = frames * channels, byteCount = sampleCount * 3
        if shapedOut.count < byteCount { shapedOut = [UInt8](repeating: 0, count: byteCount) }
        shapedOut.withUnsafeMutableBufferPointer {
            PCM24Packer.packFloatTo24LE(src: samples, count: sampleCount, dst: $0.baseAddress!,
                                        scratchFloat: &packScratchFloat, scratchInt32: &packScratchInt32)
        }
        shapedOut.withUnsafeBytes { emit(UnsafeRawBufferPointer(rebasing: $0.prefix(byteCount)), frames, ptsFrames(atPosition: position)) }
    }

    func flush() {
        lock.withLock {
            _feedEpoch &+= 1; if let converter { AudioConverterReset(converter) }
            shaper?.reset(); anchorSeconds = nil; producedFrames = 0; nextSeconds = nil; input.bytes = nil; input.consumed = true
        }
        tap.flush()
    }

    func close() { lock.withLock { if let converter { AudioConverterDispose(converter) }; converter = nil }; tap.close() }
    func tapBuffers(for packet: UnsafeMutablePointer<AVPacket>, produced: [CMSampleBuffer]) -> [CMSampleBuffer] { tap.buffers(for: packet) }
}

// MARK: - EAC3JOCBedBridge

final class EAC3JOCBedBridge: AudioTranscodingBridge, @unchecked Sendable {
    static let sampleRate = Int32(SoftwareEAC3AtmosDecoder.sampleRate), silentFeedPacketThreshold = 64, maxGapFillSeconds = AudioBridge.maxGapFillSeconds

    let layout: SpatialSpeakerLayout, encoderTimeBase = AVRational(num: 1, den: EAC3JOCBedBridge.sampleRate)
    let peakOutputBitRate: Int64, hlsCodecs = AudioBridge.pcmHLSCodecs, shapesBed: Bool
    private(set) var encoderCodecpar: UnsafeMutablePointer<AVCodecParameters>?, outputBytesLifetime: Int64 = 0
    var soundSampleEntryOverride: Data? { nil }
    var servedChannelCount: Int? { nil }

    private let decoder: SoftwareEAC3AtmosDecoder, lock = NSLock()
    private var stats = AudioBridge.FeedStats(), nextPTS: Int64?, fillsSourceGaps = false
    private var filledGaps: [AudioBridge.FilledGap] = [], decodedNothingReported = false
    var onDecoderProducedNothing: (@Sendable (AudioBridge.FeedStats) -> Void)?

    var feedStats: AudioBridge.FeedStats { lock.withLock { stats } }
    var liveBytes: AudioBridge.LiveBytes { AudioBridge.LiveBytes(fifoSamples: 0, fifoBytes: 0, swrDelaySamples: 0, swrDelayBytes: 0) }
    var fifoSampleCount: Int { 0 }

    init(stream: UnsafeMutablePointer<AVStream>, entry: SoftwareEAC3Passthrough.Entry,
         layout: SpatialSpeakerLayout, shaping: AudioShaping?) throws {
        decoder = try SoftwareEAC3AtmosDecoder(stream: stream, entry: entry, layout: layout, shaping: shaping)
        guard let cp = PCMBedPacker.makeCodecpar(layout: layout, sampleRate: Int(Self.sampleRate)) else {
            decoder.close(); throw SoftwareEAC3AtmosDecoder.OpenError.bedFormat
        }
        self.layout = layout; encoderCodecpar = cp; shapesBed = decoder.shapesBed
        peakOutputBitRate = Int64(layout.channelCount * PCMBedPacker.bytesPerSample * 8) * Int64(Self.sampleRate)
    }

    deinit { if encoderCodecpar != nil { avcodec_parameters_free(&encoderCodecpar) } }

    func feed(packet: UnsafePointer<AVPacket>) throws -> [UnsafeMutablePointer<AVPacket>] {
        lock.withLock {
            stats.packetsFed += 1; stats.packetsFedSinceLastEnqueue += 1
            var out: [UnsafeMutablePointer<AVPacket>] = []
            decoder.decodeRaw(packet: packet) { appendPacket(bytes: $0, frames: $1, pts: $2, into: &out) }
            if !decodedNothingReported, stats.packetsFedSinceLastEnqueue >= Self.silentFeedPacketThreshold {
                decodedNothingReported = true
                EngineLog.emitLazy("[EAC3JOCBedBridge] ERROR: AE#641 decoder produced nothing: \(stats.summary)", category: .session)
                onDecoderProducedNothing?(stats)
            }
            return out
        }
    }

    func settle() -> [UnsafeMutablePointer<AVPacket>] { [] }
    func flush() -> [UnsafeMutablePointer<AVPacket>] {
        lock.withLock { var out: [UnsafeMutablePointer<AVPacket>] = []; decoder.endOfStreamRaw { appendPacket(bytes: $0, frames: $1, pts: $2, into: &out) }; return out }
    }
    func startSegment() { lock.withLock { nextPTS = nil; decodedNothingReported = false }; decoder.flush() }
    func noteTimelineJump(deltaSeconds: Double) {}
    func setFillsSourceGaps(_ on: Bool) { lock.withLock { fillsSourceGaps = on } }
    func takeFilledGaps() -> [AudioBridge.FilledGap] { lock.withLock { defer { filledGaps.removeAll() }; return filledGaps } }
    func close() { decoder.close() }

    private func makePacket(byteCount: Int, frames: Int, pts: Int64, fill: (UnsafeMutablePointer<UInt8>) -> Void) -> UnsafeMutablePointer<AVPacket>? {
        guard byteCount > 0, let packet = trackedPacketAlloc() else { return nil }
        guard av_new_packet(packet, Int32(byteCount)) >= 0 else { var p: UnsafeMutablePointer<AVPacket>? = packet; trackedPacketFree(&p); return nil }
        fill(packet.pointee.data)
        packet.pointee.pts = pts; packet.pointee.dts = pts; packet.pointee.duration = Int64(frames); packet.pointee.flags |= AV_PKT_FLAG_KEY
        outputBytesLifetime += Int64(byteCount); stats.packetsEmitted += 1; return packet
    }

    private func appendPacket(bytes: UnsafeRawBufferPointer, frames: Int, pts: Int64, into out: inout [UnsafeMutablePointer<AVPacket>]) {
        guard frames > 0, let base = bytes.baseAddress, bytes.count > 0 else { return }
        guard let pkt = makePacket(byteCount: bytes.count, frames: frames, pts: pts, fill: { memcpy($0, base, bytes.count) }) else { return }
        if let next = nextPTS, pts > next { fillGap(from: next, to: pts, into: &out) }
        nextPTS = pts + Int64(frames); stats.framesDecoded += 1; stats.samplesEnqueued += Int64(frames); stats.packetsFedSinceLastEnqueue = 0
        out.append(pkt)
    }

    private func fillGap(from: Int64, to: Int64, into out: inout [UnsafeMutablePointer<AVPacket>]) {
        let gap = to - from
        guard fillsSourceGaps, gap <= Int64(Self.maxGapFillSeconds * Double(Self.sampleRate)) else { return }
        let bpf = layout.channelCount * PCMBedPacker.bytesPerSample; var at = from
        while at < to {
            let n = Int(min(Int64(PCMBedPacker.framesPerPacket), to - at)), len = n * bpf
            guard let pkt = makePacket(byteCount: len, frames: n, pts: at, fill: { memset($0, 0, len) }) else { return }
            out.append(pkt); at += Int64(n)
        }
        let lead = SoftwareEAC3AtmosDecoder.leadingFrameOffset
        filledGaps.append(AudioBridge.FilledGap(from: Double(from - lead) / Double(Self.sampleRate), to: Double(to - lead) / Double(Self.sampleRate)))
    }
}
