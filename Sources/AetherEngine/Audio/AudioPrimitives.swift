import Foundation
import Accelerate
import AudioToolbox
import CoreMedia
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswresample

// MARK: - AudioDecoderOptions & AudioCodecSession

enum AudioDecoderOptions {
    static func dictionary(for codecID: AVCodecID) -> [String: String] {
        codecID == AV_CODEC_ID_AC3 || codecID == AV_CODEC_ID_EAC3 ? ["drc_scale": "0"] : [:]
    }

    static func open(_ context: UnsafeMutablePointer<AVCodecContext>, _ codec: UnsafePointer<AVCodec>) -> Int32 {
        var options: OpaquePointer?
        for (k, v) in dictionary(for: codec.pointee.id) { av_dict_set(&options, k, v, 0) }
        let ret = avcodec_open2(context, codec, &options)
        av_dict_free(&options)
        return ret
    }
}

/// Reusable FFmpeg audio decoder with one persistent `AVFrame` (zero per-packet frame allocations).
final class AudioCodecSession: @unchecked Sendable {
    enum OpenFailure: Error { case unsupportedCodec(AVCodecID), allocFailed, parametersFailed(Int32), openFailed(Int32) }

    private(set) var context: UnsafeMutablePointer<AVCodecContext>?
    private(set) var frame: UnsafeMutablePointer<AVFrame>?

    func open(codecpar: UnsafePointer<AVCodecParameters>, useAudioOptions: Bool = true,
              configure: ((UnsafeMutablePointer<AVCodecContext>) -> Void)? = nil) throws -> UnsafeMutablePointer<AVCodecContext> {
        close()
        let id = codecpar.pointee.codec_id
        guard let codec = avcodec_find_decoder(id) else { throw OpenFailure.unsupportedCodec(id) }
        guard let ctx = avcodec_alloc_context3(codec) else { throw OpenFailure.allocFailed }
        context = ctx
        let parRet = avcodec_parameters_to_context(ctx, codecpar)
        guard parRet >= 0 else { close(); throw OpenFailure.parametersFailed(parRet) }
        configure?(ctx)
        let openRet = useAudioOptions ? AudioDecoderOptions.open(ctx, codec) : avcodec_open2(ctx, codec, nil)
        guard openRet >= 0 else { close(); throw OpenFailure.openFailed(openRet) }
        guard let allocated = av_frame_alloc() else { close(); throw OpenFailure.allocFailed }
        frame = allocated
        return ctx
    }

    @discardableResult func sendPacket(_ packet: UnsafePointer<AVPacket>?) -> Int32 {
        context.map { avcodec_send_packet($0, packet) } ?? -1
    }

    func receiveFrames(_ body: (UnsafeMutablePointer<AVFrame>) -> Void) {
        guard let ctx = context, let f = frame else { return }
        while avcodec_receive_frame(ctx, f) >= 0 { body(f); av_frame_unref(f) }
    }

    func flush() { if let ctx = context { avcodec_flush_buffers(ctx) } }
    func close() { if frame != nil { av_frame_free(&frame) }; if context != nil { avcodec_free_context(&context) } }
    deinit { close() }
}

// MARK: - ResamplerInputParameters & AudioPCMResampler

struct ResamplerInputParameters {
    private(set) var layout = AVChannelLayout()
    private(set) var format = AV_SAMPLE_FMT_NONE
    private(set) var rate: Int32 = 0

    mutating func adopt(layout newLayout: inout AVChannelLayout, format newFormat: AVSampleFormat, rate newRate: Int32) {
        av_channel_layout_uninit(&layout); av_channel_layout_copy(&layout, &newLayout)
        format = newFormat; rate = newRate
    }

    func differ(from frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        if frame.pointee.sample_rate > 0, frame.pointee.sample_rate != rate { return true }
        if frame.pointee.format != AV_SAMPLE_FMT_NONE.rawValue, frame.pointee.format != format.rawValue { return true }
        guard frame.pointee.ch_layout.nb_channels > 0 else { return false }
        return withUnsafePointer(to: layout) { av_channel_layout_compare($0, &frame.pointee.ch_layout) != 0 }
    }

    var planeCount: Int { av_sample_fmt_is_planar(format) != 0 ? Int(layout.nb_channels) : 1 }

    func framePlanesArePresent(_ frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        guard let planes = frame.pointee.extended_data else { return false }
        for i in 0..<planeCount where planes[i] == nil { return false }
        return true
    }

    mutating func release() { av_channel_layout_uninit(&layout); format = AV_SAMPLE_FMT_NONE; rate = 0 }
}

func frontCentreIndex(of layout: UnsafePointer<AVChannelLayout>) -> Int? {
    let count = layout.pointee.nb_channels
    guard count > 1 else { return nil }
    if layout.pointee.order == AV_CHANNEL_ORDER_UNSPEC {
        var assumed = AVChannelLayout(); defer { av_channel_layout_uninit(&assumed) }
        av_channel_layout_default(&assumed, count)
        let idx = av_channel_layout_index_from_channel(&assumed, AV_CHAN_FRONT_CENTER)
        return idx >= 0 ? Int(idx) : nil
    }
    let idx = av_channel_layout_index_from_channel(layout, AV_CHAN_FRONT_CENTER)
    return idx >= 0 ? Int(idx) : nil
}

/// Reusable `SwrContext` with persistent scratch buffers (zero per-frame heap allocations).
final class AudioPCMResampler: @unchecked Sendable {
    private(set) var swr: OpaquePointer?
    private(set) var configuredInput = ResamplerInputParameters()
    private var scratch: UnsafeMutablePointer<UInt8>?, scratchCapacity = 0
    private var planePointers: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?, planeCapacity = 0

    var isOpen: Bool { swr != nil }
    func delaySamples(atRate rate: Int64) -> Int64 { swr.map { swr_get_delay($0, rate) } ?? 0 }

    static func frameMatches(_ frame: UnsafeMutablePointer<AVFrame>, layout outLayout: UnsafePointer<AVChannelLayout>,
                             format outFormat: AVSampleFormat, rate outRate: Int32) -> Bool {
        guard frame.pointee.sample_rate == outRate, frame.pointee.format == outFormat.rawValue,
              frame.pointee.ch_layout.nb_channels == outLayout.pointee.nb_channels, frame.pointee.ch_layout.nb_channels > 0,
              av_channel_layout_compare(outLayout, &frame.pointee.ch_layout) == 0,
              let ext = frame.pointee.extended_data else { return false }
        let planes = av_sample_fmt_is_planar(outFormat) != 0 ? Int(outLayout.pointee.nb_channels) : 1
        for p in 0..<planes where ext[p] == nil { return false }
        return true
    }

    func configure(from frame: UnsafeMutablePointer<AVFrame>, outLayout: inout AVChannelLayout,
                   outFormat: AVSampleFormat, outRate: Int32, fallbackInChannels: Int32 = 2,
                   setupMatrix: ((OpaquePointer, inout AVChannelLayout, inout AVChannelLayout) -> Bool)? = nil) -> Bool {
        var inLayout = AVChannelLayout(); defer { av_channel_layout_uninit(&inLayout) }
        if frame.pointee.ch_layout.nb_channels > 0 { av_channel_layout_copy(&inLayout, &frame.pointee.ch_layout) }
        else { av_channel_layout_default(&inLayout, fallbackInChannels) }
        return configure(inLayout: &inLayout, inFormat: AVSampleFormat(rawValue: frame.pointee.format),
                         inRate: frame.pointee.sample_rate, outLayout: &outLayout,
                         outFormat: outFormat, outRate: outRate, setupMatrix: setupMatrix)
    }

    /// Builds a scratch `SwrContext` and swaps it in atomically on success (preserves old context on failure).
    func configure(inLayout: inout AVChannelLayout, inFormat: AVSampleFormat, inRate: Int32,
                   outLayout: inout AVChannelLayout, outFormat: AVSampleFormat, outRate: Int32,
                   setupMatrix: ((OpaquePointer, inout AVChannelLayout, inout AVChannelLayout) -> Bool)? = nil) -> Bool {
        var candidate: OpaquePointer?
        guard swr_alloc_set_opts2(&candidate, &outLayout, outFormat, outRate, &inLayout, inFormat, inRate, 0, nil) >= 0,
              let ctx = candidate else { if candidate != nil { swr_free(&candidate) }; return false }
        if let setupMatrix, !setupMatrix(ctx, &inLayout, &outLayout) { swr_free(&candidate); return false }
        guard swr_init(ctx) >= 0 else { swr_free(&candidate); return false }
        if swr != nil { swr_free(&swr) }
        swr = ctx; configuredInput.adopt(layout: &inLayout, format: inFormat, rate: inRate)
        return true
    }

    func ensureScratchBytes(_ needed: Int) -> UnsafeMutablePointer<UInt8> {
        if needed > scratchCapacity || scratch == nil {
            scratch?.deallocate()
            scratchCapacity = max(needed, max(scratchCapacity * 2, 16_384))
            scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: scratchCapacity)
        }
        return scratch!
    }

    func convertInterleaved(frame: UnsafeMutablePointer<AVFrame>, bytesPerFrame: Int) -> (data: UnsafeMutablePointer<UInt8>, samples: Int)? {
        guard let swr, frame.pointee.nb_samples > 0 else { return nil }
        let maxOut = Int(swr_get_out_samples(swr, frame.pointee.nb_samples))
        guard maxOut > 0 else { return nil }
        let buf = ensureScratchBytes(maxOut * bytesPerFrame)
        var outPtr: UnsafeMutablePointer<UInt8>? = buf
        let n = withUnsafeMutablePointer(to: &outPtr) {
            swr_convert(swr, $0, Int32(maxOut),
                        UnsafePointer<UnsafePointer<UInt8>?>(OpaquePointer(frame.pointee.extended_data)), frame.pointee.nb_samples)
        }
        return n > 0 ? (buf, Int(n)) : nil
    }

    func convertPlanar(frame: UnsafeMutablePointer<AVFrame>, channels: Int,
                       bytesPerSample: Int) -> (planes: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, samples: Int)? {
        guard let swr, frame.pointee.nb_samples > 0, channels > 0 else { return nil }
        let maxOut = Int(swr_get_out_samples(swr, frame.pointee.nb_samples))
        guard maxOut > 0 else { return nil }
        let stride = (maxOut * bytesPerSample + 15) & ~15
        let buf = ensureScratchBytes(stride * channels)
        if channels > planeCapacity || planePointers == nil {
            planePointers?.deallocate()
            planePointers = UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>.allocate(capacity: channels)
            planeCapacity = channels
        }
        let ptrs = planePointers!
        for ch in 0..<channels { ptrs[ch] = buf.advanced(by: ch * stride) }
        let n = swr_convert(swr, ptrs, Int32(maxOut),
                            UnsafePointer<UnsafePointer<UInt8>?>(OpaquePointer(frame.pointee.extended_data)), frame.pointee.nb_samples)
        return n > 0 ? (ptrs, Int(n)) : nil
    }

    func resetSwrOnly() { if swr != nil { swr_free(&swr) }; configuredInput.release() }
    func close() {
        resetSwrOnly()
        scratch?.deallocate(); scratch = nil; scratchCapacity = 0
        planePointers?.deallocate(); planePointers = nil; planeCapacity = 0
    }
    deinit { close() }
}

// MARK: - PCM24Packer

/// Shared signed 24-bit little-endian PCM packers (Accelerate vDSP + 4x unrolled loops).
enum PCM24Packer {
    @inline(__always)
    private static func pack32To24LE(src: UnsafePointer<Int32>, count: Int, shift: UInt32, dst: UnsafeMutablePointer<UInt8>) {
        let s1 = shift + 8, s2 = shift + 16, limit = count & ~3
        var i = 0, o = 0
        while i < limit {
            let v0 = UInt32(bitPattern: src[i]), v1 = UInt32(bitPattern: src[i + 1])
            let v2 = UInt32(bitPattern: src[i + 2]), v3 = UInt32(bitPattern: src[i + 3])
            dst[o] = UInt8(truncatingIfNeeded: v0 >> shift); dst[o + 1] = UInt8(truncatingIfNeeded: v0 >> s1); dst[o + 2] = UInt8(truncatingIfNeeded: v0 >> s2)
            dst[o + 3] = UInt8(truncatingIfNeeded: v1 >> shift); dst[o + 4] = UInt8(truncatingIfNeeded: v1 >> s1); dst[o + 5] = UInt8(truncatingIfNeeded: v1 >> s2)
            dst[o + 6] = UInt8(truncatingIfNeeded: v2 >> shift); dst[o + 7] = UInt8(truncatingIfNeeded: v2 >> s1); dst[o + 8] = UInt8(truncatingIfNeeded: v2 >> s2)
            dst[o + 9] = UInt8(truncatingIfNeeded: v3 >> shift); dst[o + 10] = UInt8(truncatingIfNeeded: v3 >> s1); dst[o + 11] = UInt8(truncatingIfNeeded: v3 >> s2)
            i += 4; o += 12
        }
        while i < count {
            let v = UInt32(bitPattern: src[i])
            dst[o] = UInt8(truncatingIfNeeded: v >> shift); dst[o + 1] = UInt8(truncatingIfNeeded: v >> s1); dst[o + 2] = UInt8(truncatingIfNeeded: v >> s2)
            i += 1; o += 3
        }
    }

    static func packS32To24LE(src: UnsafePointer<Int32>, count: Int, dst: UnsafeMutablePointer<UInt8>) {
        pack32To24LE(src: src, count: count, shift: 8, dst: dst)
    }

    static func packFloatTo24LE(src: UnsafePointer<Float>, count: Int, dst: UnsafeMutablePointer<UInt8>,
                                scratchFloat: inout [Float], scratchInt32: inout [Int32]) {
        guard count > 0 else { return }
        if scratchFloat.count < count { scratchFloat = [Float](repeating: 0, count: count) }
        if scratchInt32.count < count { scratchInt32 = [Int32](repeating: 0, count: count) }
        var scale: Float = 8_388_608, lo: Float = -8_388_608, hi: Float = 8_388_607
        let n = vDSP_Length(count)
        scratchFloat.withUnsafeMutableBufferPointer { scaled in
            vDSP_vsmul(src, 1, &scale, scaled.baseAddress!, 1, n)
            vDSP_vclip(scaled.baseAddress!, 1, &lo, &hi, scaled.baseAddress!, 1, n)
            scratchInt32.withUnsafeMutableBufferPointer { ints in
                vDSP_vfixr32(scaled.baseAddress!, 1, ints.baseAddress!, 1, n)
                pack32To24LE(src: ints.baseAddress!, count: count, shift: 0, dst: dst)
            }
        }
    }

    static func packPlanarFloatTo24LE(planes: [UnsafeMutablePointer<Float>], offset: Int, frames: Int,
                                      dst: UnsafeMutablePointer<UInt8>, scratchInterleaved: inout [Float],
                                      scratchFloat: inout [Float], scratchInt32: inout [Int32]) {
        let ch = planes.count, total = frames * ch
        guard ch > 0, frames > 0 else { return }
        if scratchInterleaved.count < total { scratchInterleaved = [Float](repeating: 0, count: total) }
        for c in 0..<ch {
            let p = planes[c].advanced(by: offset)
            var idx = c
            for f in 0..<frames { scratchInterleaved[idx] = p[f]; idx += ch }
        }
        scratchInterleaved.withUnsafeBufferPointer {
            packFloatTo24LE(src: $0.baseAddress!, count: total, dst: dst, scratchFloat: &scratchFloat, scratchInt32: &scratchInt32)
        }
    }

    static func packPlanarFloatTo24LE(planes: [UnsafeMutablePointer<Float>], offset: Int, frames: Int,
                                      dst: UnsafeMutablePointer<UInt8>) {
        var inter: [Float] = [], sf: [Float] = [], si: [Int32] = []
        packPlanarFloatTo24LE(planes: planes, offset: offset, frames: frames, dst: dst,
                              scratchInterleaved: &inter, scratchFloat: &sf, scratchInt32: &si)
    }
}

// MARK: - AudioConverterPacketInput, AudioISOBox, AudioSampleBuffers

final class AudioConverterPacketInput {
    static let needMoreInput: OSStatus = 0x6E6D_6F72
    var bytes: UnsafeMutableRawPointer?, count = 0, consumed = true, atEnd = false
    let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

    init() { description.initialize(to: AudioStreamPacketDescription()) }
    deinit { description.deallocate() }

    func arm(bytes: UnsafeMutableRawPointer?, count: Int) {
        self.bytes = bytes; self.count = count; consumed = false
        description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(count))
    }

    static let supplyInput: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, ioDesc, user in
        let input = Unmanaged<AudioConverterPacketInput>.fromOpaque(user!).takeUnretainedValue()
        guard !input.consumed, let bytes = input.bytes else {
            ioPackets.pointee = 0; return input.atEnd ? noErr : AudioConverterPacketInput.needMoreInput
        }
        input.consumed = true; ioPackets.pointee = 1; ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mData = bytes; ioData.pointee.mBuffers.mDataByteSize = UInt32(input.count)
        ioData.pointee.mBuffers.mNumberChannels = 0; ioDesc?.pointee = input.description
        return noErr
    }
}

enum AudioISOBox {
    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]

    static func readU32<C: RandomAccessCollection>(_ b: C, _ o: Int) -> UInt32 where C.Element == UInt8, C.Index == Int {
        UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
    }
    static func writeU32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        b[o] = UInt8(v >> 24); b[o + 1] = UInt8((v >> 16) & 0xFF); b[o + 2] = UInt8((v >> 8) & 0xFF); b[o + 3] = UInt8(v & 0xFF)
    }
    static func fourcc(_ b: [UInt8], _ o: Int) -> String { String(decoding: b[(o + 4)..<(o + 8)], as: UTF8.self) }
    static func topLevelTypes(_ b: [UInt8]) -> [String] {
        var out: [String] = [], o = 0
        while o + 8 <= b.count { let size = Int(readU32(b, o)); out.append(fourcc(b, o)); guard size >= 8 else { break }; o += size }
        return out
    }

    static func findDEC3(_ b: [UInt8], from start: Int = 0, to end: Int? = nil,
                         path: [Int] = []) -> (offset: Int, size: Int, ancestors: [Int])? {
        let limit = end ?? b.count; var o = start
        while o + 8 <= limit {
            let size = Int(readU32(b, o))
            guard size >= 8, o + size <= limit else { return nil }
            let kind = fourcc(b, o)
            if kind == "dec3" { return (o, size, path) }
            let child: Int? = containers.contains(kind) ? o + 8 : kind == "stsd" ? o + 16 : kind == "ec-3" ? o + 36 : nil
            if let child, child <= o + size, let hit = findDEC3(b, from: child, to: o + size, path: path + [o]) { return hit }
            o += size
        }
        return nil
    }

    static func findBoxInMoov(_ type: String, in b: UnsafeBufferPointer<UInt8>) -> Data? {
        let code = Array(type.utf8), moovCode = Array("moov".utf8)
        guard code.count == 4 else { return nil }
        var i = 0, moov: Range<Int>?
        while i + 8 <= b.count {
            let s32 = readU32(b, i); var hdr = 8, sz = Int(s32)
            if s32 == 1 { guard i + 16 <= b.count else { return nil }; sz = (8..<16).reduce(0) { ($0 << 8) | Int(b[i + $1]) }; hdr = 16 }
            else if s32 == 0 { sz = b.count - i }
            guard sz >= hdr, i + sz <= b.count else { return nil }
            if b[i + 4] == moovCode[0], b[i + 5] == moovCode[1], b[i + 6] == moovCode[2], b[i + 7] == moovCode[3] {
                moov = (i + hdr)..<(i + sz); break
            }
            i += sz
        }
        guard let moov else { return nil }
        var j = moov.lowerBound + 4
        while j + 4 <= moov.upperBound {
            if b[j] == code[0], b[j + 1] == code[1], b[j + 2] == code[2], b[j + 3] == code[3] {
                let start = j - 4, size = Int(readU32(b, start))
                if size >= 8, start >= moov.lowerBound, start + size <= moov.upperBound { return Data(b[start..<(start + size)]) }
            }
            j += 1
        }
        return nil
    }
}

enum AudioSampleBuffers {
    static func make(bytes: UnsafeRawBufferPointer, seconds: Double, formatDescription: CMAudioFormatDescription,
                     sampleCount: Int, compressedPacket: Bool) -> CMSampleBuffer? {
        make(bytes: bytes, time: CMTime(seconds: seconds, preferredTimescale: 90_000),
             formatDescription: formatDescription, sampleCount: sampleCount, compressedPacket: compressedPacket)
    }

    static func make(bytes: UnsafeRawBufferPointer, time: CMTime, formatDescription: CMAudioFormatDescription,
                     sampleCount: Int, compressedPacket: Bool) -> CMSampleBuffer? {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes.count, flags: 0, blockBufferOut: &block) == noErr, let block,
              CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0,
                                            dataLength: bytes.count) == noErr else { return nil }
        var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(bytes.count))
        var sample: CMSampleBuffer?
        let status = withUnsafeMutablePointer(to: &desc) { ptr in
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
                sampleCount: sampleCount, presentationTimeStamp: time,
                packetDescriptions: compressedPacket ? ptr : nil, sampleBufferOut: &sample)
        }
        return status == noErr ? sample : nil
    }
}

// MARK: - Protocols & LazyTapDecoder

protocol AudioTranscodingBridge: AnyObject, Sendable {
    var encoderCodecpar: UnsafeMutablePointer<AVCodecParameters>? { get }; var encoderTimeBase: AVRational { get }
    var soundSampleEntryOverride: Data? { get }; var servedChannelCount: Int? { get }; var peakOutputBitRate: Int64 { get }
    func feed(packet: UnsafePointer<AVPacket>) throws -> [UnsafeMutablePointer<AVPacket>]
    func settle() -> [UnsafeMutablePointer<AVPacket>]; func flush() -> [UnsafeMutablePointer<AVPacket>]
    func startSegment(); func noteTimelineJump(deltaSeconds: Double); func setFillsSourceGaps(_ on: Bool)
    func takeFilledGaps() -> [AudioBridge.FilledGap]; func close()
    var feedStats: AudioBridge.FeedStats { get }; var liveBytes: AudioBridge.LiveBytes { get }
    var fifoSampleCount: Int { get }; var outputBytesLifetime: Int64 { get }; var objectAudioActivity: ObjectAudioActivity? { get }
}

/// AE#1366: marks an audio packet whose time the producer made up because the source gave none. A bridge may place
/// sound by that time but never measure a gap with it: whole 1 ms steps for 0.833 ms TrueHD units run 20 % fast.
enum SynthesizedAudioTime {
    nonisolated(unsafe) private static let tag = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
    static func mark(_ packet: UnsafeMutablePointer<AVPacket>) { packet.pointee.opaque = tag }
    static func isMarked(_ packet: UnsafePointer<AVPacket>) -> Bool { packet.pointee.opaque == tag }
}

extension AudioBridge: AudioTranscodingBridge {
    var soundSampleEntryOverride: Data? { nil }; var servedChannelCount: Int? { nil }
    var peakOutputBitRate: Int64 {
        guard let cp = encoderCodecpar else { return 0 }
        return Self.peakBitRate(bitRate: cp.pointee.bit_rate, channels: cp.pointee.ch_layout.nb_channels,
                                sampleRate: cp.pointee.sample_rate, bitsPerRawSample: cp.pointee.bits_per_raw_sample)
    }
    static func peakBitRate(bitRate: Int64, channels: Int32, sampleRate: Int32, bitsPerRawSample: Int32) -> Int64 {
        bitRate > 0 ? bitRate : Int64(max(0, channels)) * Int64(max(0, sampleRate)) * (bitsPerRawSample > 0 ? Int64(bitsPerRawSample) : 32)
    }
    func settle() -> [UnsafeMutablePointer<AVPacket>] { [] }
}

extension AudioTranscodingBridge {
    var objectAudioActivity: ObjectAudioActivity? { nil }
    func setFillsSourceGaps(_ on: Bool) {}; func takeFilledGaps() -> [AudioBridge.FilledGap] { [] }
}

protocol SoftwareAudioProducing: AnyObject, Sendable {
    func decode(packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer]
    var feedEpoch: UInt64 { get }; func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64) -> [CMSampleBuffer]
    var firstBufferPacketBudget: Int { get }; func flush(); func close(); func endOfStream() -> [CMSampleBuffer]
    func tapBuffers(for packet: UnsafeMutablePointer<AVPacket>, produced: [CMSampleBuffer]) -> [CMSampleBuffer]
    var objectAudioActivity: ObjectAudioActivity? { get }
}

extension SoftwareAudioProducing {
    var feedEpoch: UInt64 { 0 }; var firstBufferPacketBudget: Int { 50 }; var objectAudioActivity: ObjectAudioActivity? { nil }
    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64) -> [CMSampleBuffer] { decode(packet: packet) }
    func endOfStream() -> [CMSampleBuffer] { [] }
    func tapBuffers(for packet: UnsafeMutablePointer<AVPacket>, produced: [CMSampleBuffer]) -> [CMSampleBuffer] { produced }
}

extension AudioDecoder: SoftwareAudioProducing { func endOfStream() -> [CMSampleBuffer] { drain() } }

final class LazyTapDecoder: @unchecked Sendable {
    private let stream: UnsafeMutablePointer<AVStream>, lock = NSLock()
    private var decoder: AudioDecoder?, openFailed = false, closed = false

    init(stream: UnsafeMutablePointer<AVStream>) { self.stream = stream }

    func buffers(for packet: UnsafeMutablePointer<AVPacket>) -> [CMSampleBuffer] {
        let tap: AudioDecoder? = lock.withLock {
            if decoder == nil, !openFailed, !closed {
                let c = AudioDecoder()
                if (try? c.open(stream: stream)) != nil { decoder = c } else { openFailed = true }
            }
            return decoder
        }
        return tap?.decode(packet: packet) ?? []
    }

    func flush() { lock.withLock { decoder }?.flush() }
    func close() { lock.withLock { () -> AudioDecoder? in closed = true; defer { decoder = nil }; return decoder }?.close() }
}
