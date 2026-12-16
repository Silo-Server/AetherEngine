import AVFoundation
import Combine
import CoreMedia
import os
#if os(macOS)
import AppKit
#endif
#if canImport(AVKit)
import AVKit
#endif

/// SW-PiP bridge: layer plus transport answers backing `AVPictureInPictureSampleBufferPlaybackDelegate`.
@MainActor
public final class SoftwarePiPSource {
    struct Snapshot: Sendable { var isPaused: Bool, range: CMTimeRange }

    public let layer: AVSampleBufferDisplayLayer
    let isLive: Bool
    nonisolated let snapshot = OSAllocatedUnfairLock(initialState: Snapshot(isPaused: true, range: .invalid))
    private weak var engine: AetherEngine?
    #if canImport(AVKit) && !os(watchOS)
    private weak var controller: AVPictureInPictureController?
    #endif
    #if os(macOS)
    private(set) var windowsBeforeController: NSHashTable<NSWindow>?
    #endif
    private var stateCancellables: Set<AnyCancellable> = []

    init(layer: AVSampleBufferDisplayLayer, isLive: Bool, engine: AetherEngine) {
        self.layer = layer; self.isLive = isLive; self.engine = engine
        refreshSnapshot()
        let refresh: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.refreshSnapshot()
                #if canImport(AVKit) && !os(watchOS)
                self.controller?.invalidatePlaybackState()
                #endif
            }
        }
        engine.$state.dropFirst().sink { _ in refresh() }.store(in: &stateCancellables)
        engine.$duration.dropFirst().sink { _ in refresh() }.store(in: &stateCancellables)
    }

    @discardableResult
    func refreshSnapshot() -> Snapshot {
        let fresh: Snapshot = engine.map {
            Snapshot(isPaused: $0.state != .playing,
                     range: AetherEngine.softwarePiPTimeRange(isLive: isLive, sourceTime: $0.sourceTime, currentTime: $0.currentTime, duration: $0.duration))
        } ?? Snapshot(isPaused: true, range: .invalid)
        snapshot.withLock { $0 = fresh }
        return fresh
    }

    /// Playable range on the source PTS axis (indefinite for live, `.invalid` once engine is gone).
    public func timeRange() -> CMTimeRange { refreshSnapshot().range }
    /// Whether playback is currently paused; refreshes the off-main snapshot.
    public var isPaused: Bool { refreshSnapshot().isPaused }

    func endPictureInPicture() {
        #if canImport(AVKit) && !os(watchOS)
        controller?.stopPictureInPicture()
        #endif
    }

    func pictureInPictureRenderSizeChanged() {
        #if os(macOS)
        engine?.pictureInPictureAreaTracker?.refresh()
        #endif
    }

    public func setPlaying(_ playing: Bool) { if playing { engine?.play() } else { engine?.pause() } }
    public func skip(by seconds: Double) { Task { [weak self] in await self?.skipAndWait(by: seconds) } }

    nonisolated static func skipTarget(isLive: Bool, currentTime: Double, duration: Double, by seconds: Double) -> Double {
        let target = max(0, currentTime + seconds)
        guard !isLive, duration.isFinite, duration > 0 else { return target }
        return min(target, duration)
    }

    func skipAndWait(by seconds: Double) async {
        guard let engine else { return }
        let departure = engine.currentTime
        let target = Self.skipTarget(isLive: isLive, currentTime: departure, duration: engine.duration, by: seconds)
        guard target.isFinite else { return }
        await engine.seek(to: target, origin: .pictureInPicture, departure: departure)
    }

    #if canImport(AVKit) && !os(watchOS)
    /// Playback delegate mapping PiP play, pause, skip, and time-range queries onto this source.
    public private(set) lazy var playbackDelegate = SoftwarePiPPlaybackDelegate(source: self)
    /// True when the system offers Picture in Picture.
    public static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    /// Creates an `AVPictureInPictureController` bound to this source's display layer.
    public func makePictureInPictureController() -> AVPictureInPictureController? {
        guard Self.isSupported else { return nil }
        let content = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: playbackDelegate)
        #if os(macOS)
        let before = NSHashTable<NSWindow>.weakObjects()
        (NSApp?.windows ?? []).forEach(before.add)
        windowsBeforeController = before
        #endif
        let made = AVPictureInPictureController(contentSource: content)
        controller = made
        return made
    }
    #endif
}

#if canImport(AVKit) && !os(watchOS)
/// `AVPictureInPictureSampleBufferPlaybackDelegate` over `SoftwarePiPSource` without blocking main.
public final class SoftwarePiPPlaybackDelegate: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate, @unchecked Sendable {
    private weak var source: SoftwarePiPSource?
    init(source: SoftwarePiPSource) { self.source = source }

    public func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        if Thread.isMainThread { MainActor.assumeIsolated { source?.setPlaying(playing) } }
        else { Task { @MainActor [weak source] in source?.setPlaying(playing) } }
    }

    public func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        guard let source else { return .invalid }
        if Thread.isMainThread { return MainActor.assumeIsolated { source.timeRange() } }
        return source.snapshot.withLock { $0.range }
    }

    public func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        guard let source else { return true }
        if Thread.isMainThread { return MainActor.assumeIsolated { source.isPaused } }
        return source.snapshot.withLock { $0.isPaused }
    }

    public func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        if Thread.isMainThread { MainActor.assumeIsolated { source?.pictureInPictureRenderSizeChanged() } }
        else { Task { @MainActor [weak source] in source?.pictureInPictureRenderSizeChanged() } }
    }

    public func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping @Sendable () -> Void) {
        let seconds = skipInterval.seconds
        guard skipInterval.isNumeric, seconds.isFinite else { completionHandler(); return }
        Task { @MainActor [weak source] in await source?.skipAndWait(by: seconds); completionHandler() }
    }
}
#endif
