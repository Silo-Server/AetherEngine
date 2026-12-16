import AudioToolbox
import CoreMedia
import Foundation
#if os(iOS) || os(tvOS) || os(visionOS)
import AVFoundation
#elseif os(macOS)
import CoreAudio
#endif
import AetherLibavcodec
import AetherLibavutil

// MARK: - SpatialBedFormat, Buffer, Packet, Sink

enum SpatialBedFormat: String, Sendable, Equatable {
    case apac, lpcm
    static let airPlayPortType = "AirPlay"

    static func forCurrentRoute() -> SpatialBedFormat {
        #if os(iOS) || os(tvOS) || os(visionOS)
        return forRoute(portTypes: AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue))
        #elseif os(macOS)
        return defaultOutputIsAirPlay() ? .apac : .lpcm
        #else
        return .apac
        #endif
    }

    #if os(macOS)
    static func defaultOutputIsAirPlay() -> Bool {
        var device = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr, device != kAudioObjectUnknown else { return false }
        var transport = UInt32(0); size = UInt32(MemoryLayout<UInt32>.size); addr.mSelector = kAudioDevicePropertyTransportType
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &transport) == noErr && transport == kAudioDeviceTransportTypeAirPlay
    }
    #endif

    static func forRoute(portTypes: [String]) -> SpatialBedFormat { portTypes.contains(airPlayPortType) ? .apac : .lpcm }
}

final class SpatialBedBuffer: @unchecked Sendable {
    private(set) var planes: [UnsafeMutablePointer<Float>], capacity: Int
    init(channels: Int, capacity: Int) { self.capacity = capacity; planes = (0..<channels).map { _ in .allocate(capacity: capacity) } }
    deinit { planes.forEach { $0.deallocate() } }
    func ensureCapacity(_ frames: Int, keeping: Int) {
        guard frames > capacity else { return }
        let grown = max(frames, capacity * 2)
        for c in planes.indices { let p = UnsafeMutablePointer<Float>.allocate(capacity: grown); p.update(from: planes[c], count: keeping); planes[c].deallocate(); planes[c] = p }
        capacity = grown
    }
}

struct SpatialBedPacket { let data: Data, isSync: Bool, pts: Int64, frames: Int }

protocol SpatialBedSink: AnyObject {
    var leadingFrames: Int { get }
    func takeInitialBuffer() -> SpatialBedBuffer
    func submit(_ buffer: SpatialBedBuffer, frames: Int, position: Int64) -> SpatialBedBuffer
    func restart(); func shift(by frames: Int64); func reset(); func close()
    func finish() -> (packets: [SpatialBedPacket], errors: [Error])
    func collect() -> (packets: [SpatialBedPacket], errors: [Error])
    func settle() -> (packets: [SpatialBedPacket], errors: [Error])
}
extension SpatialBedSink {
    var leadingFrames: Int { 0 }
    func restart() {}; func shift(by frames: Int64) {}; func close() {}
    func finish() -> (packets: [SpatialBedPacket], errors: [Error]) { collect() }
    func settle() -> (packets: [SpatialBedPacket], errors: [Error]) { collect() }
}

// MARK: - PCMBedPacker

/// Packs planar float beds into interleaved signed 24-bit LE PCM (`ipcm`/`lpcm`) via `PCM24Packer`.
final class PCMBedPacker: SpatialBedSink, @unchecked Sendable {
    static let framesPerPacket = 1024, bytesPerSample = 3
    let channels: Int
    private var buffer: SpatialBedBuffer, ready: [SpatialBedPacket] = []
    private var scratchInterleaved: [Float] = [], scratchFloat: [Float] = [], scratchInt32: [Int32] = []

    init(channels: Int, bufferFrames: Int) { self.channels = channels; buffer = SpatialBedBuffer(channels: channels, capacity: bufferFrames) }
    func takeInitialBuffer() -> SpatialBedBuffer { buffer }

    func submit(_ buffer: SpatialBedBuffer, frames: Int, position: Int64) -> SpatialBedBuffer {
        var offset = 0
        while offset < frames {
            let n = min(Self.framesPerPacket, frames - offset), byteCount = n * buffer.planes.count * Self.bytesPerSample
            var data = Data(count: byteCount)
            if byteCount > 0 {
                data.withUnsafeMutableBytes {
                    PCM24Packer.packPlanarFloatTo24LE(planes: buffer.planes, offset: offset, frames: n, dst: $0.bindMemory(to: UInt8.self).baseAddress!,
                                                      scratchInterleaved: &scratchInterleaved, scratchFloat: &scratchFloat, scratchInt32: &scratchInt32)
                }
            }
            ready.append(SpatialBedPacket(data: data, isSync: true, pts: position + Int64(offset), frames: n)); offset += n
        }
        return buffer
    }

    func reset() { ready.removeAll() }
    func collect() -> (packets: [SpatialBedPacket], errors: [Error]) { let out = ready; ready.removeAll(keepingCapacity: true); return (out, []) }

    static func interleave(_ planes: [UnsafeMutablePointer<Float>], from offset: Int, frames: Int) -> Data {
        let byteCount = frames * planes.count * bytesPerSample; var data = Data(count: byteCount); guard byteCount > 0 else { return data }
        data.withUnsafeMutableBytes { PCM24Packer.packPlanarFloatTo24LE(planes: planes, offset: offset, frames: frames, dst: $0.bindMemory(to: UInt8.self).baseAddress!) }
        return data
    }

    static func formatDescription(layout: SpatialSpeakerLayout, sampleRate: Int) -> CMAudioFormatDescription? {
        formatDescription(channels: layout.channelCount, tag: layout.channelLayoutTag, sampleRate: sampleRate)
    }
    static func stereoFormatDescription(sampleRate: Int) -> CMAudioFormatDescription? {
        formatDescription(channels: 2, tag: kAudioChannelLayoutTag_Stereo, sampleRate: sampleRate)
    }

    private static func formatDescription(channels count: Int, tag: AudioChannelLayoutTag, sampleRate: Int) -> CMAudioFormatDescription? {
        let ch = UInt32(count), bpf = ch * UInt32(bytesPerSample)
        var asbd = AudioStreamBasicDescription(mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: bpf, mFramesPerPacket: 1, mBytesPerFrame: bpf, mChannelsPerFrame: ch, mBitsPerChannel: UInt32(bytesPerSample * 8), mReserved: 0)
        var acl = AudioChannelLayout(); acl.mChannelLayoutTag = tag; var desc: CMAudioFormatDescription?
        return CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
                                              layout: &acl, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc) == noErr ? desc : nil
    }

    static func makeCodecpar(layout: SpatialSpeakerLayout, sampleRate: Int) -> UnsafeMutablePointer<AVCodecParameters>? {
        makeCodecpar(speakers: layout.speakers, sampleRate: sampleRate)
    }

    static func makeCodecpar(speakers: [SpatialSpeaker], sampleRate: Int) -> UnsafeMutablePointer<AVCodecParameters>? {
        let count = speakers.count; guard let cp = avcodec_parameters_alloc() else { return nil }
        cp.pointee.codec_type = AVMEDIA_TYPE_AUDIO; cp.pointee.codec_id = AV_CODEC_ID_PCM_S24LE
        cp.pointee.sample_rate = Int32(sampleRate); cp.pointee.frame_size = Int32(framesPerPacket)
        cp.pointee.bits_per_raw_sample = 24; cp.pointee.bits_per_coded_sample = 24
        cp.pointee.block_align = Int32(count * bytesPerSample); cp.pointee.bit_rate = Int64(count * bytesPerSample * 8 * sampleRate)
        if speakers == [.left, .right] { av_channel_layout_default(&cp.pointee.ch_layout, 2); return cp }
        guard av_channel_layout_custom_init(&cp.pointee.ch_layout, Int32(count)) >= 0 else { var p: UnsafeMutablePointer<AVCodecParameters>? = cp; avcodec_parameters_free(&p); return nil }
        for (i, s) in speakers.enumerated() { cp.pointee.ch_layout.u.map[i].id = s.avChannel }
        return cp
    }
}

// MARK: - BinauralBedSink & ShapedBedSink

final class BinauralBedSink: SpatialBedSink, @unchecked Sendable {
    let bedChannels: Int
    private let renderer: BinauralRenderer, packer: PCMBedPacker, bed: SpatialBedBuffer, stereo: SpatialBedBuffer
    private var interleaved: [Float] = [], bedPointers: [UnsafePointer<Float>] = [], limiter: PeakLimiter

    init?(layout: SpatialSpeakerLayout, sampleRate: Int, bufferFrames: Int) {
        guard let r = BinauralRenderer(labels: layout.speakers.map(\.channelLabel), sampleRate: Int32(sampleRate)) else { return nil }
        renderer = r; bedChannels = layout.channelCount; packer = PCMBedPacker(channels: 2, bufferFrames: bufferFrames)
        bed = SpatialBedBuffer(channels: layout.channelCount, capacity: bufferFrames)
        stereo = SpatialBedBuffer(channels: 2, capacity: bufferFrames); limiter = PeakLimiter(sampleRate: sampleRate)
    }

    func takeInitialBuffer() -> SpatialBedBuffer { bed }
    func submit(_ buffer: SpatialBedBuffer, frames: Int, position: Int64) -> SpatialBedBuffer {
        guard frames > 0 else { return buffer }
        if interleaved.count < frames * 2 { interleaved = [Float](repeating: 0, count: frames * 2) }
        stereo.ensureCapacity(frames, keeping: 0); bedPointers.removeAll(keepingCapacity: true)
        for p in buffer.planes { bedPointers.append(UnsafePointer(p)) }
        interleaved.withUnsafeMutableBufferPointer { out in
            renderer.render(.planar(bedPointers), frames: frames, into: out.baseAddress!)
            let l = stereo.planes[0], r = stereo.planes[1]; for f in 0..<frames { l[f] = out[2 * f]; r[f] = out[2 * f + 1] }
        }
        limiter.process(stereo.planes, frameCount: frames); _ = packer.submit(stereo, frames: frames, position: position); return buffer
    }

    func restart() { renderer.reset(); limiter.reset() }
    func reset() { renderer.reset(); limiter.reset(); packer.reset() }
    func collect() -> (packets: [SpatialBedPacket], errors: [Error]) { packer.collect() }
}

final class ShapedBedSink: SpatialBedSink, @unchecked Sendable {
    private let inner: SpatialBedSink, shaper: BedShaper, channels: Int, bed: SpatialBedBuffer
    private var innerBuffer: SpatialBedBuffer, interleaved: [Float] = []
    var leadingFrames: Int { inner.leadingFrames }

    init(inner: SpatialBedSink, shaper: BedShaper, bufferFrames: Int) {
        self.inner = inner; self.shaper = shaper; channels = shaper.channels
        bed = SpatialBedBuffer(channels: shaper.channels, capacity: bufferFrames); innerBuffer = inner.takeInitialBuffer()
    }

    func takeInitialBuffer() -> SpatialBedBuffer { bed }
    func submit(_ buffer: SpatialBedBuffer, frames: Int, position: Int64) -> SpatialBedBuffer {
        guard frames > 0 else { return buffer }
        let count = frames * channels; if interleaved.count < count { interleaved = [Float](repeating: 0, count: count) }
        interleaved.withUnsafeMutableBufferPointer { out in
            for c in 0..<channels { let p = buffer.planes[c]; var i = c; for f in 0..<frames { out[i] = p[f]; i += channels } }
            shaper.process(UnsafePointer(out.baseAddress!), frames: frames, position: position) { forward($0, frames: $1, position: $2 ?? position) }
        }
        return buffer
    }

    private func forward(_ samples: UnsafePointer<Float>, frames: Int, position: Int64) {
        guard frames > 0 else { return }
        innerBuffer.ensureCapacity(frames, keeping: 0)
        for c in 0..<channels { let p = innerBuffer.planes[c]; var i = c; for f in 0..<frames { p[f] = samples[i]; i += channels } }
        innerBuffer = inner.submit(innerBuffer, frames: frames, position: position)
    }

    private func flushShaper() { shaper.drain { s, n, pts in if let pts { forward(s, frames: n, position: pts) } }; shaper.reset() }
    func restart() { flushShaper(); inner.restart() }; func shift(by frames: Int64) { flushShaper(); inner.shift(by: frames) }
    func reset() { shaper.reset(); inner.reset() }; func close() { inner.close() }
    func finish() -> (packets: [SpatialBedPacket], errors: [Error]) { flushShaper(); return inner.finish() }
    func settle() -> (packets: [SpatialBedPacket], errors: [Error]) { inner.settle() }
    func collect() -> (packets: [SpatialBedPacket], errors: [Error]) { inner.collect() }
}
