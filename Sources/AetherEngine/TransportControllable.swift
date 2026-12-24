import AVFoundation
import CoreGraphics
import Foundation

/// Common transport surface for all four playback hosts so `AetherEngine` resolves ownership once (`activeTransportHost`).
@MainActor
protocol TransportControllable: AnyObject {
    func play()
    func pause()
    func setRate(_ rate: Float)
    /// Seeds the resume rate read by a later `play()` without starting, stopping, or re-rating playback (#436).
    func setResumeRate(_ rate: Float)
    var volume: Float { get set }
    /// Whether an in-flight seek lands playing; read only while `.seeking` (AE#1190).
    var seekLandsPlaying: Bool { get }
}

extension SoftwarePlaybackHost: TransportControllable {}
extension AudioPlaybackHost: TransportControllable {}
extension AudioAVPlayerHost: TransportControllable {
    var seekLandsPlaying: Bool { avPlayer.rate != 0 }
}
extension NativeAVPlayerHost: TransportControllable {
    var seekLandsPlaying: Bool { transportIntentIsPlaying }
}

/// Direct MainActor callback surface replacing per-property Combine `.sink` chains between playback hosts
/// (`NativeAVPlayerHost`, `SoftwarePlaybackHost`, `AudioPlaybackHost`, `AudioAVPlayerHost`) and `AetherEngine`.
/// Every method has a default no-op implementation so conformers and test doubles handle only relevant events.
@MainActor
protocol PlaybackHostDelegate: AnyObject {
    // MARK: Common lifecycle & transport
    func playbackHost(_ host: AnyObject, didUpdateDuration duration: Double)
    func playbackHost(_ host: AnyObject, didChangeReady isReady: Bool)
    func playbackHost(_ host: AnyObject, didFailWith error: PlaybackErrorInfo)
    func playbackHostDidReachEnd(_ host: AnyObject)
    func playbackHostDidBecomeReadyForDisplay(_ host: AnyObject)
    func playbackHost(_ host: AnyObject, didChangeRebuffering isRebuffering: Bool)

    // MARK: Clock & buffering
    /// Periodic or seek clock tick from a host.
    /// - Parameters:
    ///   - currentTime: Host playhead time on the host's axis.
    ///   - renderedTime: Rendered frame time (source clock on software host; rendered item time on native host; equals `currentTime` on audio hosts).
    ///   - bufferedPosition: Optional continuous buffer frontier when computed directly by the host.
    func playbackHost(
        _ host: AnyObject,
        didUpdateClock currentTime: Double,
        renderedTime: Double,
        bufferedPosition: Double?
    )
    func playbackHost(_ host: AnyObject, didUpdateLoadedVideoRanges ranges: [(Double, Double)])
    func playbackHost(_ host: AnyObject, didUpdateResidentRanges ranges: [ClosedRange<Double>])
    func playbackHost(_ host: AnyObject, didUpdateRebufferProgress progress: RebufferProgress?)
    func playbackHost(_ host: AnyObject, didUpdateLiveEdge edgeSessionTime: Double)

    // MARK: Video & track discovery
    func playbackHost(_ host: AnyObject, didUpdateVideoDisplaySize size: CGSize?)
    func playbackHost(
        _ host: AnyObject,
        didDetectVideoFormat format: VideoFormat,
        frameRate: Double?,
        codecName: String?
    )
    func playbackHost(_ host: AnyObject, didDetectVideoDescription description: RemoteHLSStreamDescription.Video)
    func playbackHost(_ host: AnyObject, didDetectAudioTracks readings: [RemoteHLSStreamDescription.AudioReading])

    // MARK: Native AVPlayer transport & recovery
    func playbackHost(
        _ host: AnyObject,
        didChangeTimeControlStatus status: AVPlayer.TimeControlStatus,
        waitingReason: AVPlayer.WaitingReason?
    )
    func playbackHost(_ host: AnyObject, didChangeWaitingReason reason: AVPlayer.WaitingReason?)
    func playbackHost(_ host: AnyObject, didStall count: Int)
    /// The system did not let the player ask for an address, which it will not on a retry either.
    func playbackHostWasRefusedAnAddress(_ host: AnyObject)
    func playbackHost(_ host: AnyObject, didRecordEndFailure count: Int)
    func playbackHost(_ host: AnyObject, didRequestDisplayRejectionFallback rejection: DisplayRejection)
    func playbackHost(_ host: AnyObject, didRequestSoftwarePathEscalation request: SoftwarePathEscalation.Request)
    func playbackHost(_ host: AnyObject, didRequestStereoRefusalFallback message: String)
    func playbackHostDidRejectRemoteHLSVideoCarriage(_ host: AnyObject)
    func playbackHostDidRefuseRemoteHLSOrigin(_ host: AnyObject)

    // MARK: Software live catch-up
    func playbackHost(_ host: AnyObject, didRequestLiveResumeCatchUp targetSeconds: Double)
}

extension PlaybackHostDelegate {
    func playbackHost(_ host: AnyObject, didUpdateDuration duration: Double) {}
    func playbackHost(_ host: AnyObject, didChangeReady isReady: Bool) {}
    func playbackHost(_ host: AnyObject, didFailWith error: PlaybackErrorInfo) {}
    func playbackHostDidReachEnd(_ host: AnyObject) {}
    func playbackHostDidBecomeReadyForDisplay(_ host: AnyObject) {}
    func playbackHost(_ host: AnyObject, didChangeRebuffering isRebuffering: Bool) {}
    func playbackHost(_ host: AnyObject, didUpdateClock currentTime: Double, renderedTime: Double, bufferedPosition: Double?) {}
    func playbackHost(_ host: AnyObject, didUpdateLoadedVideoRanges ranges: [(Double, Double)]) {}
    func playbackHost(_ host: AnyObject, didUpdateResidentRanges ranges: [ClosedRange<Double>]) {}
    func playbackHost(_ host: AnyObject, didUpdateRebufferProgress progress: RebufferProgress?) {}
    func playbackHost(_ host: AnyObject, didUpdateLiveEdge edgeSessionTime: Double) {}
    func playbackHost(_ host: AnyObject, didUpdateVideoDisplaySize size: CGSize?) {}
    func playbackHost(_ host: AnyObject, didDetectVideoFormat format: VideoFormat, frameRate: Double?, codecName: String?) {}
    func playbackHost(_ host: AnyObject, didDetectVideoDescription description: RemoteHLSStreamDescription.Video) {}
    func playbackHost(_ host: AnyObject, didDetectAudioTracks readings: [RemoteHLSStreamDescription.AudioReading]) {}
    func playbackHost(_ host: AnyObject, didChangeTimeControlStatus status: AVPlayer.TimeControlStatus, waitingReason: AVPlayer.WaitingReason?) {}
    func playbackHost(_ host: AnyObject, didChangeWaitingReason reason: AVPlayer.WaitingReason?) {}
    func playbackHost(_ host: AnyObject, didStall count: Int) {}
    func playbackHostWasRefusedAnAddress(_ host: AnyObject) {}
    func playbackHost(_ host: AnyObject, didRecordEndFailure count: Int) {}
    func playbackHost(_ host: AnyObject, didRequestDisplayRejectionFallback rejection: DisplayRejection) {}
    func playbackHost(_ host: AnyObject, didRequestSoftwarePathEscalation request: SoftwarePathEscalation.Request) {}
    func playbackHost(_ host: AnyObject, didRequestStereoRefusalFallback message: String) {}
    func playbackHostDidRejectRemoteHLSVideoCarriage(_ host: AnyObject) {}
    func playbackHostDidRefuseRemoteHLSOrigin(_ host: AnyObject) {}
    func playbackHost(_ host: AnyObject, didRequestLiveResumeCatchUp targetSeconds: Double) {}
}
