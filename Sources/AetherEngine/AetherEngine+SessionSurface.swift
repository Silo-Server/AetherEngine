import AVFoundation
import CoreMedia
import Foundation

/// Consolidated small public surfaces on `AetherEngine`: version, optional traits, prewarm,
/// retained session cache, frame-time observers, item failure disposition, and DEBUG clock hooks.
extension AetherEngine {

    // MARK: - Version

    /// Engine release version; kept in step with README and CHANGELOG (`DocumentedConstantsTests`).
    public nonisolated static let version = "7.82.0"

    // MARK: - Optional package traits

    /// Engine components compiled only when their package trait is enabled (all off by default).
    public enum OptionalComponent: String, CaseIterable, Sendable {
        case trueHDObjectAudio = "TrueHDObjectAudio"
        case dtsxObjectAudio = "DTSXObjectAudio"
        case dualLayerDolbyVision = "DualLayerDolbyVision"
        case dolbyVisionStillReshaping = "DolbyVisionStillReshaping"
        case dolbyVisionFelCurves = "DolbyVisionFelCurves"

        public var traitName: String { rawValue }

        public var isBuiltIn: Bool {
            switch self {
            case .trueHDObjectAudio:
                #if TrueHDObjectAudio
                return true
                #else
                return false
                #endif
            case .dtsxObjectAudio:
                #if DTSXObjectAudio
                return true
                #else
                return false
                #endif
            case .dualLayerDolbyVision:
                #if DualLayerDolbyVision
                return true
                #else
                return false
                #endif
            case .dolbyVisionStillReshaping:
                #if DolbyVisionStillReshaping
                return true
                #else
                return false
                #endif
            case .dolbyVisionFelCurves:
                #if DolbyVisionFelCurves
                return true
                #else
                return false
                #endif
            }
        }
    }

    // MARK: - Prewarm & retained session cache

    /// Compile the Dolby Vision Profile 7 FEL composer's Metal shaders off-actor before playback.
    @discardableResult
    public nonisolated static func prewarmDualLayerDolbyVision() async -> Bool {
        #if DualLayerDolbyVision
        await BlockingWork.detached(priority: .utility) { DoviFelComposer.prewarmPipelines() }.value
        #else
        false
        #endif
    }

    /// Default source bytes retained by `prewarm(url:)` (8 MB).
    public nonisolated static var defaultPrewarmByteBudget: Int { SourcePrewarmFetcher.defaultByteBudget }

    /// Prefetch opening bytes of a source URL so a subsequent `load()` starts faster (#551).
    @discardableResult
    public nonisolated static func prewarm(
        url: URL, httpHeaders: [String: String] = [:], byteBudget: Int? = nil
    ) async -> SourcePrewarmReport {
        await SourcePrewarmFetcher.warm(
            url: url, extraHeaders: httpHeaders,
            byteBudget: byteBudget ?? SourcePrewarmFetcher.defaultByteBudget)
    }

    /// Whether opening bytes are currently warmed for `url` without consuming them.
    public nonisolated static func isPrewarmed(url: URL) -> Bool {
        SourcePrewarmStore.shared.isWarm(for: url)
    }

    /// Discard all prewarmed source byte buffers.
    public nonisolated static func discardPrewarmedSources() {
        SourcePrewarmStore.shared.clear()
    }

    /// Open connections to the server a title will stream from while the host is still resolving its URL, so the
    /// load's first requests skip the TCP and TLS handshakes. `url` should be something the server answers cheaply
    /// (a health check): it is asked with HEAD, without headers, and the answer is ignored.
    public nonisolated static func preconnect(to url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        AVIOReader.preconnect(to: url)
    }

    /// Forget every header and seek index kept under `LoadOptions.sourceIdentity`.
    public nonisolated static func discardSourceIndexes() { SourceIndexCache.shared.removeAll() }

    /// Delete any segment cache kept across `stop()` by `LoadOptions.retainsSessionCacheAfterStop` (AE#1095).
    public nonisolated static func discardRetainedSessionCache() {
        ParkedSegmentSessionStore.shared.discard(reason: "the host discarded it")
    }

    /// Bytes on disk held by a retained stopped-session cache (0 when none).
    public nonisolated static var retainedSessionCacheBytes: Int {
        ParkedSegmentSessionStore.shared.parkedBytes
    }

    // MARK: - Frame times & item failure disposition

    /// Observe presentation times of muxed native video frames on both axes (#260). Must not block.
    public func setNativeVideoFrameTimeObserver(_ observer: NativeVideoFrameTimeObserver?) {
        nativeVideoFrameTimeObserver = observer
        nativeVideoSession?.setNativeVideoFrameTimeObserver(observer)
    }

    /// Observe raw per-packet Dolby Vision RPU and HDR10+ metadata on the native path. Must not block.
    public func setVideoPacketMetadataObserver(_ observer: VideoPacketMetadataObserver?) {
        videoPacketMetadataObserver = observer
        nativeVideoSession?.setVideoPacketMetadataObserver(observer)
    }

    /// Observe presentation times of enqueued software-decoded frames (#311). Must not block.
    public func setSoftwareVideoFrameTimeObserver(_ observer: SoftwareVideoFrameTimeObserver?) {
        softwareVideoFrameTimeObserver = observer
        softwareHost?.setVideoFrameTimeObserver(observer)
    }

    /// Master `CMTimebase` of the software path on the source axis, or nil when inactive (#311).
    public var softwarePresentationTimebase: CMTimebase? { softwareHost?.presentationTimebase }

    /// Shared engine verdict on whether the engine absorbs or surfaces an `AVPlayerItem` failure (AE#1151).
    public func failureDisposition(of item: AVPlayerItem, event: ItemFailureEvent) -> ItemFailureDisposition {
        guard let host = nativeHost, host.isCurrentItem(item) else { return .notCurrentItem }
        return host.failureRoute(for: item, event: event).disposition
    }
}

#if DEBUG
extension AetherEngine {
    /// Stop the renderer path's master clock directly for interruption recovery testing (AE#549).
    @MainActor
    public func stallRendererClockForTesting() -> Bool {
        if let softwareHost { return softwareHost.stallClockForTesting() }
        if let audioHost { return audioHost.stallClockForTesting() }
        return false
    }

    /// Active renderer synchronizer rate, or nil when inactive.
    @MainActor
    public var rendererClockRateForTesting: Float? {
        softwareHost?.clockRateForTesting ?? audioHost?.clockRateForTesting
    }
}
#endif
