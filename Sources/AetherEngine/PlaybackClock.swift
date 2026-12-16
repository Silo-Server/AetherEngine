import Combine
import Foundation

/// High-frequency playback clock split out of `AetherEngine` so ~10 Hz ticks do not invalidate unrelated views (#29).
@MainActor
public final class PlaybackClock: ObservableObject {

    /// ~10 Hz playhead on the display axis (live loopback retains its initial shift across PTS rollbacks).
    @Published public internal(set) var currentTime: Double = 0

    /// Source PTS of the displayed frame. Holds the on-screen frame during seeks (#49). On `nativeRemoteHLS`,
    /// tracks item time minus measured injected-rendition lead (AE#616).
    @Published public internal(set) var sourceTime: Double = 0

    /// Whether `sourceTime` tracks the displayed frame. Always true except `nativeRemoteHLS` before a lead measurement (AE#616).
    @Published public internal(set) var sourceTimeFollowsPicture: Bool = true

    @Published public internal(set) var progress: Float = 0

    /// Largest session-relative time reached on a live source (0 when not live).
    @Published public internal(set) var liveEdgeTime: Double = 0

    /// DVR-seekable span on the session timeline; nil when DVR is off or not live.
    @Published public internal(set) var seekableLiveRange: ClosedRange<Double>? = nil

    @Published public internal(set) var isAtLiveEdge: Bool = false

    /// Seconds behind the live edge (0 at the edge).
    @Published public internal(set) var behindLiveSeconds: Double = 0

    /// Source-axis contiguous safe buffer frontier ahead of the playhead; clamped not to trail the rendered frame (#54).
    @Published public internal(set) var bufferedPosition: Double = 0

    /// Coalesced clock update with equality guards so unchanged fields never trigger redundant `@Published` invalidations.
    /// Pass `nil` to leave a field untouched; for `seekableLiveRange`, pass `.some(nil)` to clear or `.some(range)` to set.
    func update(
        currentTime: Double? = nil,
        sourceTime: Double? = nil,
        sourceTimeFollowsPicture: Bool? = nil,
        progress: Float? = nil,
        liveEdgeTime: Double? = nil,
        seekableLiveRange: ClosedRange<Double>?? = nil,
        isAtLiveEdge: Bool? = nil,
        behindLiveSeconds: Double? = nil,
        bufferedPosition: Double? = nil
    ) {
        if let v = currentTime, self.currentTime != v { self.currentTime = v }
        if let v = sourceTime, self.sourceTime != v { self.sourceTime = v }
        if let v = sourceTimeFollowsPicture, self.sourceTimeFollowsPicture != v {
            self.sourceTimeFollowsPicture = v
        }
        if let v = progress, self.progress != v { self.progress = v }
        if let v = liveEdgeTime, self.liveEdgeTime != v { self.liveEdgeTime = v }
        if let wrapped = seekableLiveRange, self.seekableLiveRange != wrapped {
            self.seekableLiveRange = wrapped
        }
        if let v = isAtLiveEdge, self.isAtLiveEdge != v { self.isAtLiveEdge = v }
        if let v = behindLiveSeconds, self.behindLiveSeconds != v { self.behindLiveSeconds = v }
        if let v = bufferedPosition, self.bufferedPosition != v { self.bufferedPosition = v }
    }

    /// Resets all clock surfaces to their idle defaults, emitting only for fields that actually changed.
    func reset() {
        update(
            currentTime: 0,
            sourceTime: 0,
            sourceTimeFollowsPicture: true,
            progress: 0,
            liveEdgeTime: 0,
            seekableLiveRange: .some(nil),
            isAtLiveEdge: false,
            behindLiveSeconds: 0,
            bufferedPosition: 0
        )
    }
}
