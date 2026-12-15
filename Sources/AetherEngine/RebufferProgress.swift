import Foundation

/// Progress of an active mid-playback rebuffer toward resuming (AE#1168); non-nil while `playbackPhase == .rebuffering`.
public struct RebufferProgress: Equatable, Sendable {
    public let bufferedSeconds: Double?
    public let targetSeconds: Double?

    public init(bufferedSeconds: Double?, targetSeconds: Double?) {
        self.bufferedSeconds = bufferedSeconds.map { $0.isFinite ? max(0, $0) : 0 }
        self.targetSeconds = targetSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public var fraction: Double? {
        guard let bufferedSeconds, let targetSeconds else { return nil }
        return min(1, bufferedSeconds / targetSeconds)
    }

    /// Smallest buffer delta republished (pinned by `DocumentedConstantsTests`).
    static let publishStepSeconds = 0.1

    func differsNoticeably(from next: RebufferProgress) -> Bool {
        if (targetSeconds == nil) != (next.targetSeconds == nil) { return true }
        if let a = targetSeconds, let b = next.targetSeconds, abs(a - b) >= 0.05 { return true }
        switch (bufferedSeconds, next.bufferedSeconds) {
        case (nil, nil): return false
        case let (a?, b?): return abs(a - b) >= Self.publishStepSeconds || ((fraction ?? 0) < 1 && (next.fraction ?? 0) >= 1)
        default: return true
        }
    }
}

extension AetherEngine {
    nonisolated static func rebufferProgress(
        isRebuffering: Bool, backend: PlaybackBackend, software: RebufferProgress?,
        nativeBufferedAhead: Double?, nativeTarget: Double?
    ) -> RebufferProgress? {
        guard isRebuffering else { return nil }
        switch backend {
        case .software: return software ?? RebufferProgress(bufferedSeconds: nil, targetSeconds: nil)
        case .native: return RebufferProgress(bufferedSeconds: nativeBufferedAhead, targetSeconds: nativeTarget)
        case .audio, .none, .aether: return RebufferProgress(bufferedSeconds: nil, targetSeconds: nil)
        }
    }

    func refreshRebufferProgress(
        phase: PlaybackPhase? = nil, softwareReading: RebufferProgress?? = nil,
        nativeRanges: [(Double, Double)]? = nil
    ) {
        let isRebuffering = (phase ?? playbackPhase) == .rebuffering
        let native = isRebuffering && playbackBackend == .native ? nativeHost : nil
        let nativeAhead = native.map { host in nativeRanges.map { host.bufferedAhead(of: $0) } ?? host.bufferedAheadOfPlayhead }
        let next = Self.rebufferProgress(
            isRebuffering: isRebuffering,
            backend: audioAVPlayerActive ? .audio : playbackBackend,
            software: playbackBackend == .software ? (softwareReading ?? softwareHost?.rebufferProgress) : nil,
            nativeBufferedAhead: nativeAhead,
            nativeTarget: native?.liveRebufferResumeTargetNow)
        switch (rebufferProgress, next) {
        case (nil, nil): return
        case let (current?, next?) where !current.differsNoticeably(from: next): return
        default: rebufferProgress = next
        }
    }
}
