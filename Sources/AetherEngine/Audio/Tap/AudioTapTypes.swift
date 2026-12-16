import Foundation
import AVFAudio

/// Which part of the source's channels the audio tap folds into its mono output (#908).
public enum AudioTapChannels: Sendable, Equatable {
    /// Every channel summed to mono.
    case downmix
    /// Front-centre channel alone where present; falls back to `.downmix` when no centre exists.
    case dialogue
}

/// One decoded mono Float32 48 kHz tap buffer yielded via `AsyncStream` (#95).
public struct AudioTapBuffer: @unchecked Sendable {
    /// Mono Float32 48 kHz PCM (`AetherEngine.audioTapFormat`).
    public let buffer: AVAudioPCMBuffer
    /// Source-PTS seconds of the first sample (`AetherEngine.sourceTime` axis).
    public let sourceTime: Double
    /// True when this buffer does not abut the previous one (seek, gap, drop, track switch).
    public let discontinuity: Bool
    /// Actual channel selection delivered by this buffer (`.dialogue` or `.downmix`).
    public let channels: AudioTapChannels

    init(buffer: AVAudioPCMBuffer, sourceTime: Double, discontinuity: Bool, channels: AudioTapChannels = .downmix) {
        self.buffer = buffer; self.sourceTime = sourceTime; self.discontinuity = discontinuity; self.channels = channels
    }

    func restamped(buffer: AVAudioPCMBuffer? = nil, sourceTime: Double? = nil, discontinuity: Bool) -> AudioTapBuffer {
        AudioTapBuffer(buffer: buffer ?? self.buffer, sourceTime: sourceTime ?? self.sourceTime, discontinuity: discontinuity, channels: channels)
    }
}

public extension AetherEngine {
    /// Fixed output format of the audio tap: mono Float32 48 kHz.
    nonisolated static var audioTapFormat: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)! }
}

enum AudioTapDefaults {
    static let leadSeconds: Double = 10, toleranceSeconds: Double = 2
    static let minSamplesPerChunk = 4800, sampleRate: Double = 48_000, overlapTrimThreshold: Double = 0.25
}

enum AudioTapPacing {
    enum Decision: Equatable { case decodeNext, sleep, reanchor }
    static func decide(lastDecodedEndPTS: Double?, playhead: Double, previousPlayhead: Double?,
                       leadSeconds: Double, toleranceSeconds: Double) -> Decision {
        guard let last = lastDecodedEndPTS else { return .decodeNext }
        if (previousPlayhead.map { playhead < $0 - toleranceSeconds } ?? false) || last < playhead - toleranceSeconds { return .reanchor }
        return last - playhead >= leadSeconds ? .sleep : .decodeNext
    }
}

struct AudioTapHeldBuffers {
    private var items: [(start: Double, buffer: AudioTapBuffer)] = []
    var isEmpty: Bool { items.isEmpty }
    mutating func append(start: Double, buffer: AudioTapBuffer) { items.append((start, buffer)) }
    mutating func clear() { items.removeAll() }

    mutating func release(before limit: Double, droppingEndsBefore floor: Double, emit: (AudioTapBuffer) -> Void) -> Double? {
        var end: Double?, consumed = 0, carried = false
        for item in items {
            guard item.start < limit else { break }
            consumed += 1
            let itemEnd = item.start + Double(item.buffer.buffer.frameLength) / AudioTapDefaults.sampleRate
            end = itemEnd
            guard itemEnd >= floor else { carried = carried || item.buffer.discontinuity; continue }
            emit(item.buffer.restamped(discontinuity: item.buffer.discontinuity || carried)); carried = false
        }
        items.removeFirst(consumed)
        if carried, let next = items.first { items[0] = (next.start, next.buffer.restamped(discontinuity: true)) }
        return end
    }
}
