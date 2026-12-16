import Foundation
import AVFAudio
import os

/// #95/#400 verification probe: drives loopback, remote HLS, or software audio taps into a mono Float32 48 kHz WAV.
public enum AudioTapProbe {

    public enum ProbeError: Error, CustomStringConvertible, LocalizedError {
        case noCacheOrProvider, noInitSegment, wavWriteFailed(String), notSoftwareRouted(String)
        public var description: String {
            switch self {
            case .noCacheOrProvider: return "session has no cache/provider"
            case .noInitSegment: return "no init segment after 30s"
            case .wavWriteFailed(let p): return "WAV write failed at \(p)"
            case .notSoftwareRouted(let b): return "source routed to \(b), not the software host; the SW sink cannot run"
            }
        }
        public var errorDescription: String? { description }
    }

    public struct SoftwareTapReport: CustomStringConvertible, Sendable {
        public let buffers: Int, pcmSeconds: Double, discontinuities: Int, dialogueBuffers: Int
        public let firstSource: Double?, lastSource: Double, peak: Float, outPath: String
        public var delivered: Bool { buffers > 0 && peak > 0.0001 }
        public var description: String {
            "audiotap (software): buffers=\(buffers) pcmSeconds=\(String(format: "%.2f", pcmSeconds)) "
                + "discontinuities=\(discontinuities) dialogue=\(dialogueBuffers)/\(buffers) "
                + "peak=\(String(format: "%.4f", peak)) sourceTime=[\(firstSource ?? -1) ... \(lastSource)] wrote=\(outPath)"
        }
    }

    private struct TapState: Sendable {
        var samples: [Float] = [], buffers = 0, discontinuities = 0, dialogueBuffers = 0
        var firstSource: Double?, lastSource = 0.0, lastEmittedEndPTS = 0.0, peak: Float = 0
        var pcmSeconds: Double { Double(samples.count) / AudioTapDefaults.sampleRate }

        mutating func append(_ buf: AudioTapBuffer, trackPeak: Bool = false) {
            buffers += 1
            if buf.discontinuity { discontinuities += 1 }
            if buf.channels == .dialogue { dialogueBuffers += 1 }
            if firstSource == nil { firstSource = buf.sourceTime }
            lastSource = buf.sourceTime
            let n = Int(buf.buffer.frameLength)
            lastEmittedEndPTS = buf.sourceTime + Double(n) / AudioTapDefaults.sampleRate
            if let ptr = buf.buffer.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: n))
                if trackPeak { for i in 0..<n { peak = max(peak, abs(ptr[i])) } }
            }
        }
    }

    private final class TapSink: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: TapState())
        func record(_ buf: AudioTapBuffer) { state.withLock { $0.append(buf) } }
        func playhead() -> Double { state.withLock { max(0, $0.lastEmittedEndPTS - (AudioTapDefaults.leadSeconds - 1)) } }
        func waitAndFinish(duration: Double, label: String, outPath: String, stop: () -> Void) throws -> String {
            let deadline = Date().addingTimeInterval(duration * 3)
            while Date() < deadline {
                Thread.sleep(forTimeInterval: 0.5)
                if state.withLock(\.pcmSeconds) >= duration { break }
            }
            stop()
            let s = state.withLock { $0 }
            guard writeFloat32WAV(samples: s.samples, sampleRate: Int(AudioTapDefaults.sampleRate), to: outPath) else {
                throw ProbeError.wavWriteFailed(outPath)
            }
            return "\(label): buffers=\(s.buffers) pcmSeconds=\(String(format: "%.2f", s.pcmSeconds)) "
                + "discontinuities=\(s.discontinuities) dialogue=\(s.dialogueBuffers)/\(s.buffers) "
                + "sourceTime=[\(s.firstSource ?? -1) ... \(s.lastSource)] wrote=\(outPath)"
        }
    }

    public static func run(url: URL, durationSeconds: Double, outPath: String,
                           channels: AudioTapChannels = .downmix) throws -> String {
        let session = HLSVideoEngine(url: url, dvModeAvailable: false)
        _ = try session.start()
        defer { session.stop() }
        guard let cache = session.cache, let provider = session.provider else { throw ProbeError.noCacheOrProvider }
        guard cache.fetchInit(timeout: 30) != nil else { throw ProbeError.noInitSegment }
        let sink = TapSink(), decoder = AudioTapSegmentDecoder(channels: channels)
        let reader = LoopbackAudioReader(deps: .init(
            playhead: { sink.playhead() },
            shiftSeconds: { [weak session] in session?.playlistShiftSeconds ?? 0 },
            anchorIndex: { provider.segmentIndex(forPlaylistTime: $0) },
            initData: { cache.initData(versionID: cache.initVersionID(forSegment: $0)) },
            segmentData: { cache.peek(index: $0) },
            highestStoredIndex: { cache.highestStoredIndex },
            decodeSegment: { decoder.decode(initData: $0, segment: $1) },
            emit: { sink.record($0) }))
        reader.start()
        return try sink.waitAndFinish(duration: durationSeconds, label: "audiotap", outPath: outPath) { reader.stop() }
    }

    @MainActor
    public static func runSoftware(url: URL, durationSeconds: Double, outPath: String,
                                   channels: AudioTapChannels = .downmix) async throws -> SoftwareTapReport {
        let engine = try AetherEngine()
        try await engine.load(url: url)
        guard engine.playbackBackend == .software else { throw ProbeError.notSoftwareRouted(engine.playbackBackend.rawValue) }
        let stream = engine.installAudioTap(channels: channels)
        engine.play()
        let deadline = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 3 * 1_000_000_000)); engine.removeAudioTap()
        }
        defer { deadline.cancel(); engine.removeAudioTap(); engine.stop() }
        var acc = TapState()
        for await buf in stream { acc.append(buf, trackPeak: true); if acc.pcmSeconds >= durationSeconds { break } }
        guard writeFloat32WAV(samples: acc.samples, sampleRate: Int(AudioTapDefaults.sampleRate), to: outPath) else {
            throw ProbeError.wavWriteFailed(outPath)
        }
        return SoftwareTapReport(buffers: acc.buffers, pcmSeconds: acc.pcmSeconds, discontinuities: acc.discontinuities,
                                 dialogueBuffers: acc.dialogueBuffers, firstSource: acc.firstSource, lastSource: acc.lastSource,
                                 peak: acc.peak, outPath: outPath)
    }

    public static func runRemote(url: URL, durationSeconds: Double, outPath: String,
                                 channels: AudioTapChannels = .downmix) throws -> String {
        let sink = TapSink(), fetcher = AudioTapHLSFetcher(), decoder = AudioTapSegmentDecoder(channels: channels), base = AudioTapBaseBox(url)
        let reader = AudioTapHLSReader(deps: .init(
            playhead: { sink.playhead() }, mediaURL: url,
            fetchPlaylist: { u in
                let (playlist, finalURL) = try await fetcher.fetchPlaylist(u)
                let resolved: (HLSPlaylist, URL)
                if let audioURI = AudioTapHLSVariantResolver.pickAudioURI(from: playlist),
                   let audioURL = HLSPlaylistParser.resolve(uri: audioURI, against: finalURL) {
                    resolved = try await fetcher.fetchPlaylist(audioURL)
                } else {
                    resolved = (playlist, finalURL)
                }
                base.set(resolved.1)
                guard case .media(let media) = resolved.0 else {
                    throw AudioTapHLSFetcher.FetchError.invalidPlaylist("expected media playlist")
                }
                return media
            },
            fetchSegment: { uri, crypt in
                guard let segURL = HLSPlaylistParser.resolve(uri: uri, against: base.get()) else { throw AudioTapHLSFetcher.FetchError.unresolvable }
                return try await fetcher.fetchSegment(segURL, crypt: crypt, base: base.get())
            },
            decodeSegment: { decoder.decode(selfContainedSegment: $0) },
            emit: { sink.record($0) }))
        reader.start()
        return try sink.waitAndFinish(duration: durationSeconds, label: "audiotap(remote)", outPath: outPath) { reader.stop() }
    }

    static func writeFloat32WAV(samples: [Float], sampleRate: Int, to path: String) -> Bool {
        let byteCount = samples.count * 4
        var d = Data(capacity: 44 + byteCount)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: "RIFF".utf8); u32(UInt32(36 + byteCount)); d.append(contentsOf: "WAVEfmt ".utf8)
        u32(16); u16(3); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 4)); u16(4); u16(32)
        d.append(contentsOf: "data".utf8); u32(UInt32(byteCount))
        samples.withUnsafeBytes { d.append(contentsOf: $0) }
        return (try? d.write(to: URL(fileURLWithPath: path))) != nil
    }
}
