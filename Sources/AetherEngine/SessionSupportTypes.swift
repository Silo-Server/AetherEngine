import AetherLibavutil
import Foundation
import os

/// Software path clock-hold lifecycle event published on the main actor (#800).
public enum ClockHoldEvent: Sendable, Equatable {
    case began
    case released(ClockHoldRelease)
}

/// How a software clock hold ended (`ClockHoldEvent.released`).
public enum ClockHoldRelease: Sendable, Equatable {
    case ready(waitedSeconds: Double)
    case timedOut(waitedSeconds: Double)
    case cancelled
}

/// HTTP VOD opening budgets for the initial playback reader and its reopens.
public struct SourceOpenPolicy: Sendable, Equatable {
    public let firstByteTimeout: TimeInterval
    public let sizeProbeTimeout: TimeInterval

    public init(firstByteTimeout: TimeInterval = 15, sizeProbeTimeout: TimeInterval = 25) {
        self.firstByteTimeout = Self.normalized(firstByteTimeout, fallback: 15)
        self.sizeProbeTimeout = Self.normalized(sizeProbeTimeout, fallback: 25)
    }

    private static func normalized(_ value: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        value.isFinite && value > 0 ? min(120, value) : fallback
    }
}

/// FFmpeg error sentinels whose C macros Swift cannot import directly.
enum FFmpegErr {
    static let eof: Int32 = -0x20464F45
    static let eagain: Int32 = -35
    static let invalidData: Int32 = -0x41444E49
    static let exit: Int32 = -0x54495845
    static let einval: Int32 = -22
    static let eio: Int32 = -5
    static let enomem: Int32 = -12
    static let enospc: Int32 = -28

    static func text(for code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard av_strerror(code, &buffer, buffer.count) == 0 else { return "\(code)" }
        let message = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return message.isEmpty ? "\(code)" : "\(message) (\(code))"
    }
}

/// Process-wide strictly increasing allocator for frame-time epoch/generation discriminators (#314).
final class FrameTimeSequence: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: UInt64(0))

    func next() -> UInt64 {
        state.withLock { value in
            value &+= 1
            return value
        }
    }
}

/// Longest program duration parsed, planned, or served: one week (audit NET-101, HLS-102).
enum MediaDurationCeiling {
    static let seconds: Double = 7 * 24 * 3600
}

/// Positioning policy for pipeline reloads and in-place live recovery rejoins (AE#442).
enum LiveReloadPolicy {
    static func resumePosition(isLive: Bool, currentTime: Double) -> Double? {
        if isLive { return nil }
        return currentTime > 1 ? currentTime : nil
    }

    static func skipInitialSeek(isLive: Bool, isRejoin: Bool) -> Bool { isLive && isRejoin }

    static func recoveryRejoinPosition(
        isLive: Bool, playhead: Double, behindWhenLastAdvancing: Double,
        residentRange: ClosedRange<Double>?, targetDurationSeconds: Double?
    ) -> Double? {
        guard isLive, let range = residentRange, let targetDuration = targetDurationSeconds,
              behindWhenLastAdvancing > targetDuration else { return nil }
        return Swift.min(Swift.max(playhead, range.lowerBound), range.upperBound)
    }
}
