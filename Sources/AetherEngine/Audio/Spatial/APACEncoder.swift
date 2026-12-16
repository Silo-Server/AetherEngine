import AVFAudio
import AudioToolbox
import CoreMedia
import Foundation

// MARK: - APACEncoder

@available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
final class APACEncoder {
    struct Packet { let data: Data; let isSync: Bool }
    enum EncoderError: Error, CustomStringConvertible {
        case formatUnavailable(SpatialSpeakerLayout), converterUnavailable(SpatialSpeakerLayout), convertFailed(String), encodeAfterFlush
        var description: String {
            switch self {
            case .formatUnavailable(let l): return "APACEncoder: no APAC output format for \(l.rawValue)"
            case .converterUnavailable(let l): return "APACEncoder: this OS has no APAC encoder for \(l.rawValue)"
            case .convertFailed(let why): return "APACEncoder: convert failed (\(why))"
            case .encodeAfterFlush: return "APACEncoder: encode after flush (reset first)"
            }
        }
    }

    static let framesPerPacket = 1024
    let layout: SpatialSpeakerLayout, sampleRate: Double, magicCookie: Data, leadingFrames: Int, formatDescription: CMAudioFormatDescription
    private let pcmFormat: AVAudioFormat, converter: AVAudioConverter
    private let inputBuffer: AVAudioPCMBuffer, outputBuffer: AVAudioCompressedBuffer
    private var ended = false

    init(layout: SpatialSpeakerLayout, sampleRate: Double = 48_000, bitRate: Int, maxInputFrames: Int = 8192) throws {
        self.layout = layout; self.sampleRate = sampleRate
        pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false,
                                  channelLayout: AVAudioChannelLayout(layoutTag: layout.channelLayoutTag)!)
        var acl = AudioChannelLayout(); acl.mChannelLayoutTag = layout.channelLayoutTag
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAPAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: layout.channelCount,
            AVChannelLayoutKey: Data(bytes: &acl, count: MemoryLayout<AudioChannelLayout>.size), AVEncoderBitRateKey: bitRate,
        ]
        guard let apac = AVAudioFormat(settings: settings) else { throw EncoderError.formatUnavailable(layout) }
        guard let conv = AVAudioConverter(from: pcmFormat, to: apac) else { throw EncoderError.converterUnavailable(layout) }
        conv.bitRate = bitRate; conv.contentSource = .appleAV_Spatial_Offline; conv.dynamicRangeControlConfiguration = .none; converter = conv
        guard let cookie = conv.magicCookie, !cookie.isEmpty,
              let described = Self.cookiedFormatDescription(apac: apac, cookie: cookie, layoutTag: layout.channelLayoutTag)
        else { throw EncoderError.converterUnavailable(layout) }
        magicCookie = cookie; leadingFrames = Int(conv.primeInfo.leadingFrames); formatDescription = described
        precondition(maxInputFrames > 0, "APACEncoder needs room for at least one input frame")
        inputBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(maxInputFrames))!
        outputBuffer = AVAudioCompressedBuffer(format: apac, packetCapacity: 16, maximumPacketSize: max(conv.maximumOutputPacketSize, 1))
    }

    static func cookiedFormatDescription(apac: AVAudioFormat, cookie: Data, layoutTag: AudioChannelLayoutTag) -> CMAudioFormatDescription? {
        guard !cookie.isEmpty else { return nil }
        var asbd = apac.streamDescription.pointee
        if asbd.mFramesPerPacket == 0 { asbd.mFramesPerPacket = UInt32(framesPerPacket) }
        var acl = AudioChannelLayout(); acl.mChannelLayoutTag = layoutTag; var desc: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes {
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
                                           layout: &acl, magicCookieSize: $0.count, magicCookie: $0.baseAddress, extensions: nil, formatDescriptionOut: &desc)
        }
        return status == noErr ? desc : nil
    }

    func encode(planes: [UnsafePointer<Float>], frameCount: Int) throws -> [Packet] {
        precondition(planes.count == layout.channelCount)
        guard !ended else { throw EncoderError.encodeAfterFlush }
        var packets: [Packet] = [], offset = 0
        let capacity = Int(inputBuffer.frameCapacity), dst = inputBuffer.floatChannelData!
        while offset < frameCount {
            let n = min(capacity, frameCount - offset)
            for c in 0..<layout.channelCount { dst[c].update(from: planes[c] + offset, count: n) }
            inputBuffer.frameLength = AVAudioFrameCount(n)
            try drain(feeding: inputBuffer, endOfStream: false, into: &packets); offset += n
        }
        return packets
    }

    func flush() throws -> [Packet] {
        guard !ended else { return [] }
        ended = true; var packets: [Packet] = []; try drain(feeding: nil, endOfStream: true, into: &packets); return packets
    }

    func reset() { converter.reset(); ended = false }

    private func drain(feeding input: AVAudioPCMBuffer?, endOfStream: Bool, into packets: inout [Packet]) throws {
        let pendingInput = APACConverterInput(input); defer { pendingInput.clear() }
        let provide: @Sendable (AVAudioPacketCount, UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? = { _, status in
            let next = pendingInput.take(); status.pointee = next != nil ? .haveData : (endOfStream ? .endOfStream : .noDataNow); return next
        }
        let output = outputBuffer
        while true {
            output.packetCount = 0; output.byteLength = 0; var error: NSError?
            let status = converter.convert(to: output, error: &error, withInputFrom: provide)
            if status == .error { throw EncoderError.convertFailed(error.map { "\($0)" } ?? "status error") }
            let count = Int(output.packetCount)
            if count > 0, let descs = output.packetDescriptions {
                let deps = output.packetDependencies, base = output.data
                for k in 0..<count {
                    let d = descs[k]
                    packets.append(Packet(data: Data(bytes: base + Int(d.mStartOffset), count: Int(d.mDataByteSize)),
                                          isSync: deps.map { $0[k].mIsIndependentlyDecodable != 0 } ?? true))
                }
            }
            if status != .haveData || output.packetCount == 0 { break }
        }
    }
}

// MARK: - APACEncodePipeline

@available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
final class APACEncodePipeline: SpatialBedSink, @unchecked Sendable {
    typealias StampedPacket = SpatialBedPacket
    typealias PlaneBuffer = SpatialBedBuffer

    let leadingFrames: Int, magicCookie: Data
    private let encoder: APACEncoder, queue = DispatchQueue(label: "AetherEngine.SpatialAudioBridge.encode"), cond = NSCondition()
    private var freeBuffers: [PlaneBuffer], ready: [StampedPacket] = [], errors: [Error] = []
    private var generation = 0, pendingJobs = 0, workerGeneration = 0, runStart: Int64?, packetsInRun: Int64 = 0, planeScratch: [UnsafePointer<Float>] = []

    init(encoder: APACEncoder, channels: Int, bufferFrames: Int, bufferCount: Int = 3) {
        precondition(bufferCount >= 2, "one buffer to render into and one to encode")
        self.encoder = encoder; leadingFrames = encoder.leadingFrames; magicCookie = encoder.magicCookie
        freeBuffers = (0..<bufferCount).map { _ in PlaneBuffer(channels: channels, capacity: bufferFrames) }
    }

    func takeInitialBuffer() -> PlaneBuffer { acquire() }
    func submit(_ buffer: PlaneBuffer, frames: Int, position: Int64) -> PlaneBuffer {
        enqueue({ [self] in encode(buffer, frames: frames, position: position) }, release: { [self] in release(buffer) }); return acquire()
    }
    func restart() { enqueue { [self] in stamp((try? encoder.flush()) ?? []); encoder.reset(); runStart = nil } }
    func shift(by frames: Int64) { enqueue { [self] in runStart = runStart.map { $0 + frames } } }
    func finish() -> (packets: [StampedPacket], errors: [Error]) { enqueue { [self] in stamp((try? encoder.flush()) ?? []) }; close(); return collect() }
    func reset() {
        cond.lock(); generation += 1; ready.removeAll(); errors.removeAll(); cond.unlock()
        enqueue { [self] in encoder.reset(); runStart = nil; packetsInRun = 0 }
    }
    func collect() -> (packets: [StampedPacket], errors: [Error]) {
        cond.lock(); defer { cond.unlock() }
        let out = (ready, errors); ready.removeAll(keepingCapacity: true); errors.removeAll(); return out
    }
    func settle() -> (packets: [StampedPacket], errors: [Error]) { close(); return collect() }
    func close() { cond.lock(); while pendingJobs > 0 { cond.wait() }; cond.unlock() }

    private func enqueue(_ job: @escaping @Sendable () -> Void, release: (@Sendable () -> Void)? = nil) {
        cond.lock(); let submitted = generation; pendingJobs += 1; cond.unlock()
        queue.async { [self] in
            cond.lock(); let current = submitted == generation; if current { workerGeneration = submitted }; cond.unlock()
            if current { job() }
            release?()
            cond.lock(); pendingJobs -= 1; cond.broadcast(); cond.unlock()
        }
    }

    private func encode(_ buffer: PlaneBuffer, frames: Int, position: Int64) {
        if runStart == nil { runStart = position; packetsInRun = 0 }
        do {
            planeScratch.removeAll(keepingCapacity: true); for p in buffer.planes { planeScratch.append(UnsafePointer(p)) }
            stamp(try encoder.encode(planes: planeScratch, frameCount: frames))
        } catch {
            encoder.reset(); runStart = nil
            cond.lock(); if workerGeneration == generation { errors.append(error) }; cond.unlock()
        }
    }

    private func stamp(_ packets: [APACEncoder.Packet]) {
        guard !packets.isEmpty, let start = runStart else { return }
        var stamped: [StampedPacket] = []; stamped.reserveCapacity(packets.count)
        for p in packets {
            stamped.append(StampedPacket(data: p.data, isSync: p.isSync, pts: start + packetsInRun * Int64(APACEncoder.framesPerPacket), frames: APACEncoder.framesPerPacket))
            packetsInRun += 1
        }
        cond.lock(); if workerGeneration == generation { ready.append(contentsOf: stamped) }; cond.unlock()
    }

    private func release(_ buffer: PlaneBuffer) { cond.lock(); freeBuffers.append(buffer); cond.broadcast(); cond.unlock() }
    private func acquire() -> PlaneBuffer { cond.lock(); defer { cond.unlock() }; while freeBuffers.isEmpty { cond.wait() }; return freeBuffers.removeLast() }
}
