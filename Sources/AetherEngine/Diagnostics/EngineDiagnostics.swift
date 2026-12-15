import Foundation
import Combine

/// Separate ObservableObject for timer-sampled diagnostics (AetherEngine#29) so 1 Hz ticks never
/// fire `objectWillChange` on `AetherEngine` itself.
@MainActor
public final class EngineDiagnostics: ObservableObject {
    /// Session-only fMP4 cache state, sampled off-main and cleared on a new source.
    @Published public internal(set) var sessionCacheStatus: SessionCacheStatus = .inactive

    /// 1 Hz snapshot while playing/paused; nil while idle. Cleared in stopInternal.
    @Published public internal(set) var liveTelemetry: LiveTelemetry?

    /// Internal gate separating playback control checks from optional telemetry snapshot work.
    var isTelemetrySamplingEnabled = true
}
