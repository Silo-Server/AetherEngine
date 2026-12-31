import AetherLibavutil
import CoreAudio
import CoreGraphics
import Foundation

/// The playback state of a `AetherEngine` instance.
public enum PlaybackState: Sendable, Equatable {
    case idle, loading, playing, paused, seeking, ended
    case error(String)
}

/// Internal rendering backend.
public enum PlaybackBackend: String, Sendable, Equatable {
    /// `aether` was removed in 1.0.0; reserved for hosts that still switch on it.
    case none, aether, native, software, audio
}

/// Which pipeline is actually serving the session (#321).
public enum VideoRoute: String, Sendable, Equatable {
    case none, remoteBypass, loopback, software, audio

    static func derive(backend: PlaybackBackend, nativeRemoteHLS: Bool) -> VideoRoute {
        switch backend {
        case .none, .aether: .none
        case .native: nativeRemoteHLS ? .remoteBypass : .loopback
        case .software: .software
        case .audio: .audio
        }
    }
}

/// How the session's audio reaches the renderer, as a typed fact (AE#462).
public enum AudioDelivery: String, Sendable, Equatable, CaseIterable {
    case none, noAudioInSource, streamCopy, bridged, decoded, droppedNoPipeline, playerManaged

    static func derive(
        backend: PlaybackBackend, nativeRemoteHLS: Bool,
        loopbackSession: AudioDelivery?, softwareHost: AudioDelivery?, audioOnlyHost: AudioDelivery?
    ) -> AudioDelivery {
        switch backend {
        case .none, .aether: .none
        // Bypass has no HLSVideoEngine; never inherit a prior session's audio delivery.
        case .native: nativeRemoteHLS ? .playerManaged : (loopbackSession ?? .none)
        case .software: softwareHost ?? .none
        case .audio: audioOnlyHost ?? .none
        }
    }
}

/// What playback is doing right now, as one observable (#85).
public enum PlaybackPhase: Sendable, Equatable {
    case idle, loading, playing, paused, seeking, rebuffering
    case stalled(reconnecting: Bool)
    case ended, error(String)
}

/// Source-fetch network axis feeding `PlaybackPhase` (#85).
enum ReaderNetworkPhase: Sendable, Equatable { case flowing, reconnecting, exhausted }

extension PlaybackPhase {
    static func derive(
        state: PlaybackState, isBuffering: Bool, isSeeking: Bool,
        stall: ReaderNetworkPhase, transportHasRolled: Bool
    ) -> PlaybackPhase {
        switch state {
        case .error(let message): return .error(message)
        case .ended: return .ended
        case .idle: return .idle
        case .loading: return .loading
        case .playing, .paused, .seeking:
            if stall == .reconnecting { return .stalled(reconnecting: true) }
            if stall == .exhausted { return .stalled(reconnecting: false) }
            if isSeeking { return .seeking }
            // AE#440: hold `.loading` until AVPlayer actually rolls past autostart intent.
            if !transportHasRolled, state != .paused { return .loading }
            if isBuffering { return .rebuffering }
            return state == .paused ? .paused : .playing
        }
    }
}

/// Static snapshot of what the current display can present.
public struct DisplayCapabilities: Sendable, Equatable {
    public let supportsHDR: Bool
    public let supportsDolbyVision: Bool
    public let supportsHDR10: Bool
    public let supportsHLG: Bool

    public init(supportsHDR: Bool, supportsDolbyVision: Bool, supportsHDR10: Bool, supportsHLG: Bool) {
        self.supportsHDR = supportsHDR; self.supportsDolbyVision = supportsDolbyVision
        self.supportsHDR10 = supportsHDR10; self.supportsHLG = supportsHLG
    }

    static func onDemandEDRDisplay(hdrEligible: Bool) -> DisplayCapabilities {
        DisplayCapabilities(supportsHDR: hdrEligible, supportsDolbyVision: false,
                            supportsHDR10: hdrEligible, supportsHLG: hdrEligible)
    }

    static func observedPerModeTable(hdrEligible: Bool, hdr10: Bool, hlg: Bool, dolbyVision: Bool) -> DisplayCapabilities {
        DisplayCapabilities(supportsHDR: hdrEligible, supportsDolbyVision: dolbyVision,
                            supportsHDR10: hdr10 || hdrEligible, supportsHLG: hlg || hdrEligible)
    }

    func assertingDolbyVision(_ asserted: Bool) -> DisplayCapabilities {
        guard asserted else { return self }
        return DisplayCapabilities(supportsHDR: true, supportsDolbyVision: true,
                                   supportsHDR10: supportsHDR10, supportsHLG: supportsHLG)
    }

    func withoutDolbyVision() -> DisplayCapabilities {
        guard supportsDolbyVision else { return self }
        return DisplayCapabilities(supportsHDR: supportsHDR, supportsDolbyVision: false,
                                   supportsHDR10: supportsHDR10, supportsHLG: supportsHLG)
    }
}

/// Deinterlacer selection for the software-decode path (#107).
public enum DeinterlaceMode: String, Sendable, Equatable { case auto, software }

/// Output cadence of the hardware deinterlacer (`field`: 25i->50p, `frame`: 25i->25p).
public enum DeinterlaceFieldRate: String, Sendable, Equatable { case field, frame }

/// Inverse telecine on the software-decode path (#853).
public enum InverseTelecineMode: String, Sendable, Equatable { case auto, off, force }

/// Live-join latency profile for loopback live sessions (`LoadOptions.liveJoinProfile`, AE#195).
public enum LiveJoinProfile: Sendable, Equatable { case standard, fastZap }

/// Playback decode path override (`LoadOptions.preferredDecodePath`, #461).
public enum DecodePath: String, Sendable, Equatable, CaseIterable { case automatic, software }

/// Route composing a Profile 7 FEL picture (`LoadOptions.dualLayerRoute`).
public enum DualLayerRoute: String, Sendable, Hashable, CaseIterable { case softwareHost, avPlayerOutput }

/// Which layer of a Dolby Vision source a session presents (AE#1157).
public enum DolbyVisionHandling: String, Sendable, Equatable, CaseIterable {
    case automatic, baseLayerOnly, baseLayerOnlyForProfile7

    public func resolved(forDolbyVisionProfile dvProfile: Int?) -> DolbyVisionHandling {
        switch self {
        case .automatic, .baseLayerOnly: self
        case .baseLayerOnlyForProfile7: dvProfile == 7 ? .baseLayerOnly : .automatic
        }
    }
}

/// What an untagged video stream is shown as (AE#654, AE#1103).
public enum UntaggedVideoColor: Sendable, Equatable { case standard, hdr10, hlg }

/// Clear-key CENC keys for an MP4 or fragmented MP4 source (ISO/IEC 23001-7).
public struct ClearKeyDecryption: Sendable, Equatable, CustomStringConvertible,
                                  CustomDebugStringConvertible, CustomReflectable {
    public let defaultKey: Data?
    public let keysByKeyID: [Data: Data]

    public init?(defaultKey: Data? = nil, keysByKeyID: [Data: Data] = [:]) {
        guard defaultKey != nil || !keysByKeyID.isEmpty,
              defaultKey.map({ $0.count == Self.byteCount }) ?? true,
              keysByKeyID.allSatisfy({ $0.key.count == Self.byteCount && $0.value.count == Self.byteCount })
        else { return nil }
        self.defaultKey = defaultKey; self.keysByKeyID = keysByKeyID
    }

    static let byteCount = 16
    public var description: String { "ClearKeyDecryption(defaultKey: \(defaultKey == nil ? "none" : "set"), keyIDs: \(keysByKeyID.count))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

public struct LoadOptions: Sendable, Equatable {
    /// Diagnostic identity only; retained with the source across internal reloads.
    public var sourceDiagnosticsContext: SourceNetworkDiagnostics.Context? = nil
    /// Diagnostic lever: omit BT.2020 / transfer / YCbCr matrix from AVDisplayCriteria so AVPlayer re-reads color from the bitstream.
    public var omitCriteriaColorExtensions: Bool
    /// The engine writes no display criteria because AVKit does.
    public var suppressDisplayCriteria: Bool
    /// Who writes `preferredDisplayCriteria` for this load (AE#842).
    public var displayCriteriaOwner: DisplayCriteriaOwner = .engine
    /// Extra HTTP headers for HEAD probe, Range chunks, side-demuxer fetches.
    public var httpHeaders: [String: String]
    /// Refreshable complete headers for native HLS relay requests and playlist preflight.
    public var httpRequestAuthorization: HTTPRequestAuthorization?
    /// Clear-key CENC keys for an encrypted MP4 or fragmented MP4 source (AE#1180).
    public var decryption: ClearKeyDecryption? = nil
    /// Opt-in decoded-frame diagnostics for SDR native loopback playback.
    public var nativeVideoFrameDiagnostics: Bool = false
    /// Opt-in bounded repair of stalled SDR decoded output on native loopback playback.
    public var nativeVideoFrameRecovery: Bool = false
    /// The host owns the retry after a verified live replay exhausts in-engine recovery.
    public var hostRetriesExhaustedLiveReplay: Bool = false
    /// Diagnostic lever: force dvh1 codec tags + master playlist regardless of display capability.
    public var keepDvh1TagWithoutDV: Bool
    /// AE#455, EXPERIMENTAL, default OFF. On a display with no Dolby Vision of its own, serve a Profile 8.1 source the way a Profile 5 source is served.
    public var forceDolbyVisionOnNonDVDisplay: Bool
    /// Sodalite#245, default OFF. Lets a source's own HDR10+ (ST 2094-40) outrank the `forceDolbyVisionOnNonDVDisplay` route.
    public var preferHDR10PlusOverForcedDolbyVision: Bool
    /// A `DolbyVisionHandling`. Default `.automatic`. `.baseLayerOnly` presents the HDR10 / HLG base layer of a Dolby Vision source and leaves the Dolby Vision out of the container, on every display: the route a host offers as "Dolby Vision: off (HDR10)".
    public var dolbyVisionHandling: DolbyVisionHandling
    /// What playback does with HDR10+ in the video stream.
    public var hdr10PlusHandling: HDR10PlusHandling
    /// What to show a video stream as when it carries no colour description at all (AE#1103).
    public var untaggedVideoColor: UntaggedVideoColor = .standard
    /// Opt in to full dual-layer Dolby Vision decoding of Profile 7 FEL streams, composed on the GPU, instead of the native route (the single-layer Profile 8.1 conversion, or the HDR10 base layer).
    public var preferDualLayerDolbyVision: Bool = false
    /// Which route composes the Profile 7 FEL picture once `preferDualLayerDolbyVision` has chosen the dual-layer route.
    public var dualLayerRoute: DualLayerRoute = .softwareHost
    /// Whether a Profile 7 FEL source on the native route gets its enhancement-layer luma residual folded into the Profile 8.1 RPU's luma curve per scene (AE#988, the `DolbyVisionFelCurves` package trait).
    public var foldsDolbyVisionFEL: Bool = true
    /// Opt in to upscaling SDR video below 1080p (coded width under 1920 and height under 1080) to the display's native pixel size (#846).
    public var upscalesLowResolutionVideo: Bool = false
    /// Which scaler the upscale stage runs when `upscalesLowResolutionVideo` is on (AE#1039).
    public var upscaleScaler: UpscaleScaler = .automatic
    /// Opt in to upscaling SDR 1080p sources (larger than 1280x720 on either axis, at most 1920x1080, so cropped rips such as 1916x1036 count) to the display with `UpscaleScaler.lanczos`.
    public var upscalesFullHDVideo: Bool = false
    /// Runs a Lanczos plan (`upscalesFullHDVideo`, `upscaleScaler` `.lanczos`, and 720p under the default `.automatic` scaler) as libplacebo's EWA Lanczos instead of the separable Lanczos-3: one radial (polar) pass per plane, with the filter, anti-ringing and sigmoid these settings name.
    public var ewaLanczos: EWALanczosSettings?
    /// Opt in to picture processing for HDR10 titles brighter than the display (#957). nil (the default) is off.
    public var videoProcessing: VideoProcessingOptions? = nil
    /// Mirror of `AVDisplayManager.isDisplayCriteriaMatchingEnabled`.
    public var matchContentEnabled: Bool
    /// Host assertion that the panel is presenting HDR right now.
    public var panelIsInHDRMode: Bool
    /// Serve the HDR master to an HDR-eligible display whose panel state is unproven, and let AVFoundation's acceptance or refusal be the readout.
    public var attemptsHDRMasterOnUnprovenPanel: Bool
    /// Host assertion that this display presents Dolby Vision.
    public var panelPresentsDolbyVision: Bool
    /// Bridge encoder for codecs that cannot stream-copy into fMP4 (TrueHD, DTS, DTS-HD MA, MP3, Opus, EAC3-from-MKV-without-dec3-extradata).
    public var audioBridgeMode: AudioBridgeMode
    /// TrueHD Atmos and DTS:X delivery (#731).
    public var objectAudioRendering: ObjectAudioRendering
    /// Whether `objectAudioRendering` applies to DTS:X. `true` (default) renders TrueHD Atmos and DTS:X alike.
    public var rendersDTSXObjectAudio: Bool = true
    /// How a 3D source is presented where the system shows stereo (visionOS; elsewhere every source plays 2D as before).
    public var stereoPresentation: StereoPresentation = .automatic
    /// Treat the source as a live stream.
    public var isLive: Bool
    /// Lean audio-only path (FFmpeg + AVSampleBufferAudioRenderer): skips video probe, display-criteria handshake, HLS/muxer/loopback stack.
    public var audioOnly: Bool
    /// DVR rewind window in seconds; nil = live-only (seek is a no-op).
    public var dvrWindowSeconds: Double?
    /// Opt in to strict software DVR storage bounds and runtime capacity leases.
    public var softwareDVRRetention: SoftwareDVRRetentionOptions? = nil
    /// Disk budget in bytes for the software live DVR ring.
    public var liveDVRByteBudget: Int? = nil
    /// LL-HLS blocking-reload (`#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD`) override for live loopback sessions. nil (default) = auto.
    public var liveBlockingReload: Bool? = nil
    /// Live-join latency profile for loopback live sessions (raw TS over HTTP, live ingest).
    public var liveJoinProfile: LiveJoinProfile = .fastZap
    /// HTTP VOD opening budgets. Applied to the initial playback reader and its reopens.
    public var sourceOpenPolicy: SourceOpenPolicy = .init()
    /// The longest one detour block fetch waits before the reader reconnects at its offset, for this load's readers only. nil keeps the engine's 4 s.
    public var detourBlockBudgetSeconds: TimeInterval? = nil {
        didSet { if let v = detourBlockBudgetSeconds, !v.isFinite { detourBlockBudgetSeconds = nil } }
    }
    /// Bytes to ask for at the end of the file in the open's first round trip, for a container that keeps its index there
    /// (Matroska Cues). nil asks for 64 KiB and fetches the rest after the head names it. Clamped to 64 KiB...4 MiB.
    public var trailingIndexPrefetchBytes: Int? = nil
    /// A stable name for these exact bytes, for a host whose URL changes with every session. The engine keeps a
    /// Matroska file's header and seek index under it, so the next open of the same file needs no request for them.
    /// Name the version too (file id and size): an index that belongs to other bytes places every seek wrong.
    public var sourceIdentity: String? = nil
    /// Extra wait after an eligible finalized window for `.fastZap` loopback live joins, in the hope of a deeper first window.
    public var liveStartupGraceSeconds: Double? = nil
    /// Opt-in minimum media duration for starting a `.fastZap` loopback live session with one finalized segment.
    public var liveStartupSingleSegmentMinimumSeconds: Double? = nil
    /// How far behind the live edge a live session plays, in seconds.
    public var liveEdgeCushionSeconds: Double? = nil
    /// Cut AVPlayer's stall-avoidance wait short at the live join, once it is holding on media it has already buffered.
    public var liveJoinStartsImmediately: Bool = true
    /// Seconds of buffer at which the engine itself ends a mid-stream rebuffer of a live session on the AVPlayer paths (the native loopback and `nativeRemoteHLS`).
    public var liveRebufferResumeSeconds: Double? = nil
    /// Join a live HLS ingest at the oldest segment its playlist lists instead of near the live edge.
    public var liveJoinsAtPlaylistStart: Bool = false
    /// The server already chose where a raw live stream begins, some seconds behind live. On the software path the session starts there at once
    /// and plays on from where it stalled, instead of settling the connect burst and moving closer to the edge.
    public var liveSourcePlacesStart: Bool = false
    /// Start with the first audio track the container lists, not the one that looks best. For a host whose server chose the stream by that track.
    public var startsWithFirstAudioTrack: Bool = false
    /// Whether `play()` may move a behind-live playhead by itself.
    public var clampsLiveResumeToWindow: Bool = true
    /// AVPlayer item from the remote URL directly: no demuxer probe, no loopback.
    public var nativeRemoteHLS: Bool
    /// Reroute a live `nativeRemoteHLS` session onto the loopback live-ingest path when AVPlayer reaches readyToPlay but never builds a video track for a master that advertises one.
    public var nativeRemoteHLSIngestFallback: Bool
    /// How long a `nativeRemoteHLS` session may sit with no readiness, no failure and no reroute before the engine ends it with `.noPlayableTrackWithinBudget` (#334). nil keeps the default of 45 s.
    public var nativeRemoteHLSReadinessBudgetSeconds: Double? = nil
    /// The item second this HLS stream's first segment shows, for a server that restarts a remux at a resume point and lists only what follows (Silo's `timeline_offset_seconds`).
    public var timelineOrigin: Double? = nil
    /// `timelineOrigin` when it is one: finite and above zero.
    var effectiveTimelineOrigin: Double? {
        guard let origin = timelineOrigin, origin.isFinite, origin > 0 else { return nil }
        return origin
    }
    /// The MPEG-TS ingest uses static headers and its own clock.
    var allowsMPEGTSVODIngest: Bool {
        !isLive && httpRequestAuthorization == nil && effectiveTimelineOrigin == nil
    }
    /// Emit raw primary ASS event lines (`ReadOrder,Layer,Style,...,Text` including override tags) instead of plain-text extraction, for hosts that render ASS styling themselves; pair with `TrackInfo.assHeader` or `sidecarASSHeader`.
    public var preserveASSMarkup: Bool
    /// Declare a mov_text track in the init moov so text subtitles survive PiP / AirPlay / external display via AVMediaSelection.
    public var prepareNativeSubtitles: Bool = false
    /// Read the text of bitmap subtitle cues (PGS / DVB / DVD, embedded and sidecar) on the overlay path and publish it as `SubtitleImage.recognizedText`, so a host can draw picture subtitles in its own caption style (AE#1114).
    public var recognizesBitmapSubtitleText: Bool = false
    /// Start native WebVTT subtitle readers eagerly at load so `DEFAULT=YES` renditions are populated immediately.
    public var eagerNativeSubtitleReaders: Bool = false
    /// List every audio track of the source in the master's audio group, so a stock `AVPlayerViewController` offers all of them in its audio menu (AE#1049).
    public var nativeAudioTrackMenu: Bool = false
    /// Serve an I-frame rendition (`EXT-X-I-FRAME-STREAM-INF`) next to the master, so a stock `AVPlayerViewController` shows its own scrub thumbnails and can scan on I-frames, with no host code (AE#682).
    public var serveIFramePlaylist: Bool = false
    /// Pre-generate the sparse scrub-still ladder while the source is idle.
    public var generatesBackgroundScrubPreviews: Bool = true
    /// Confirm E-AC-3 JOC (Dolby Atmos) on this session's audio tracks, so `audioTracks` carries an honest `TrackInfo.isAtmos` for a badge instead of the pre-decode guess.
    public var confirmAtmos: Bool = false
    /// Preferred subtitle languages (ISO 639-1/2) used ONLY to choose which native WebVTT rendition is marked DEFAULT=YES in the master, so a host-selected legible track renders (AVKit hides a non-default legible selection as mute-only).
    public var nativeSubtitlePreferredLanguages: [String] = []
    /// Origin fabricates byte-range answers; read forward-only from byte 0 (pair with `declaredDurationSeconds`, AE#958).
    public var sequentialOrigin: Bool = false
    /// Most requests the reader may have open against this source's origin at once, across every path it fetches on (the pump's ranges, detour blocks, size probes, the tail prefetch and the subtitle side reader), AE#377.
    public var maxConcurrentSourceRequests: Int? = nil
    /// Ask the source ONCE and pull it, instead of ending the connection at the reader's window high water and asking again every 8 to 16 MB of drain (#377).
    public var heldSourceConnection: Bool = false
    /// Trusted media duration in seconds, overriding the container/estimate-derived value (same trust family as the disc MPLS/IFO override, AE#105).
    public var declaredDurationSeconds: Double? = nil
    /// Caller-bounded demux probe budget in bytes, mapped to `AVFormatContext.probesize` for the main playback open. nil keeps the engine default (50 MB).
    public var probesize: Int64?
    /// Caller-bounded demux probe budget in microseconds, mapped to `AVFormatContext.max_analyze_duration` for the main playback open. nil keeps the engine default (60 s).
    public var maxAnalyzeDuration: Int64?
    /// Never read a Matroska source's attached files (AE#956).
    public var skipsContainerAttachments: Bool = false
    /// Read a Matroska source's attached files while it opens, before the first frame, as the engine did before AE#1129. By default the session's open passes over them and a second reader fetches them once the first frame is up, so `fontAttachments` and a Matroska cover in `metadata` arrive a moment after `load()` returns (observe `$fontAttachments` / `$metadata`).
    public var readsContainerAttachmentsAtOpen: Bool = false
    /// Start the deferred read of a Matroska source's attached files as soon as the first frame is up.
    public var readsContainerAttachmentsAtFirstFrame: Bool = false
    /// Ordered audio-language preference (ISO 639-1 / 639-2 codes or English names, e.g. `["en", "de"]`).
    public var preferredAudioLanguages: [String]
    /// Ordered subtitle-language preference (ISO 639-1 / 639-2 codes or English names, e.g. `["en", "de"]`).
    public var preferredSubtitleLanguages: [String]
    /// External subtitle files to register at load (AetherEngine#88).
    public var externalSubtitles: [ExternalSubtitleTrack]
    /// The subtitle track to activate at the end of a successful load, named by `TrackInfo.id`.
    public var initialSubtitleTrackID: Int? = nil
    /// Forward-buffer window of the loopback HLS session, in segments (one segment ~ 4 s).
    public var forwardBufferSegments: Int?
    /// Optional temporary session-cache budget.
    public var sessionCacheByteBudget: Int? = nil
    /// Opt-in hard total for resident AND in-flight fMP4 bytes.
    public var sessionCacheHardLimitBytes: Int? = nil
    /// Free volume headroom preserved before every admitted disk write.
    public var sessionCacheFreeReserveBytes: Int = 0
    /// Keep a seekable VOD session's fMP4 segments in memory, within these limits, instead of in files. Nil (default)
    /// keeps files. Live, sequential-origin and software sessions ignore it, and so does a title with a segment
    /// larger than `aheadBytes`.
    public var segmentMemoryLimits: SegmentMemoryLimits? = nil
    /// Compressed-packet storage for seekable software VOD; automatic retains platform defaults.
    public var softwarePacketCacheStorage: SoftwarePacketCacheStorage = .automatic
    /// Keep this session's segment cache after `stop()` and reuse it when the same source loads again (AE#1095).
    public var retainsSessionCacheAfterStop: Bool = false
    /// The options a parked session is matched on.
    var normalizedForSessionParking: LoadOptions {
        var copy = self
        copy.sourceDiagnosticsContext = nil
        copy.progressiveSegmentDelivery = true
        copy.autoplay = true
        return copy
    }
    /// Serve each VOD loopback segment while it is being written instead of after its cut.
    public var progressiveSegmentDelivery: Bool = true
    /// Autostart at load completion.
    public var autoplay: Bool = true
    /// AE#464: audio presentation offset for this session, in seconds.
    public var audioDelaySeconds: Double = 0
    /// AE#923: shape the session's audio before it reaches the output (a channel cap, a dialogue lift, night-mode compression).
    public var audioShaping: AudioShaping = AudioShaping()
    /// Sodalite#242: a loudness correction for an `audioOnly` session, in dB (clamped to `NormalizationGainReport.gainRange`); nil (default) is none.
    public var normalizationGainDB: Double? = nil
    /// Teletext caption page for `dvb_teletext` subtitle decode. nil (default) = libzvbi auto-detect (`txt_page=subtitle`).
    public var teletextPage: Int? = nil
    /// Deinterlacer for the software-decode path.
    public var deinterlaceMode: DeinterlaceMode = .auto
    /// Cadence of the hardware deinterlacer: `.field` (default) doubles output to field rate (50/60 fps), `.frame` keeps frame rate.
    public var deinterlaceFieldRate: DeinterlaceFieldRate = .field
    /// AE#1230, opt-in: the hardware deinterlacer is `bwdecomb_videotoolbox` instead of `bwdif_videotoolbox`.
    public var deinterlaceDecomb: Bool = false
    /// Inverse telecine for hard-telecined film on the software path (#853).
    public var inverseTelecine: InverseTelecineMode = .auto
    /// H.264 and HEVC that play on the software path decode through libavcodec's VideoToolbox hwaccel instead of on the CPU. libavcodec keeps parsing the stream, so A53 captions, timestamps and the deinterlacer work as before; a stream VideoToolbox refuses is decoded in software.
    public var softwarePathHardwareDecode: Bool = false
    /// AE#461: which decode path this session runs on when the host needs to overrule the engine's own routing.
    public var preferredDecodePath: DecodePath = .automatic
    /// iOS: let a source an AirPlay video receiver cannot be handed as it is reach the receiver as a transcode.
    public var transcodesVideoForAirPlayReceiver: Bool = false
    /// Whether a native session AVPlayer refuses on its merits may be rebuilt on the software path (AE#561).
    public var escalatesToSoftwarePath: Bool = true
    /// Sodalite#175: `.secondary` for an engine running beside the one that owns the panel.
    public var sharedOutputRole: SharedOutputRole
    /// ENGINE-INTERNAL: marks this load as a live REJOIN (`reloadAtCurrentPosition`).
    var isLiveRejoin: Bool = false
    /// ENGINE-INTERNAL (#170): subtitle session state a session-preserving reload (`reloadAtCurrentPosition`) carries into this load.
    var subtitleSessionCarryover: SubtitleSessionCarryover? = nil
    /// ENGINE-INTERNAL: the engine read this URL's body and found an HLS playlist (the AE#154 / AE#246 reroute), which is why the session runs on the `nativeRemoteHLS` bypass.
    var hlsPlaylistProvenByBody: Bool = false
    /// ENGINE-INTERNAL: the inverse telecine decision (#853) of the session a session-preserving reload (`reloadAtCurrentPosition`) rebuilds.
    var inverseTelecineCarryover: Bool? = nil

    public init(
        omitCriteriaColorExtensions: Bool = false, suppressDisplayCriteria: Bool = false,
        displayCriteriaOwner: DisplayCriteriaOwner = .engine, httpHeaders: [String: String] = [:],
        httpRequestAuthorization: HTTPRequestAuthorization? = nil, decryption: ClearKeyDecryption? = nil,
        keepDvh1TagWithoutDV: Bool = false, forceDolbyVisionOnNonDVDisplay: Bool = false,
        preferHDR10PlusOverForcedDolbyVision: Bool = false, dolbyVisionHandling: DolbyVisionHandling = .automatic,
        hdr10PlusHandling: HDR10PlusHandling = .keep, untaggedVideoColor: UntaggedVideoColor = .standard,
        preferDualLayerDolbyVision: Bool = false, dualLayerRoute: DualLayerRoute = .softwareHost,
        foldsDolbyVisionFEL: Bool = true, upscalesLowResolutionVideo: Bool = false,
        upscaleScaler: UpscaleScaler = .automatic, upscalesFullHDVideo: Bool = false,
        ewaLanczos: EWALanczosSettings? = nil, videoProcessing: VideoProcessingOptions? = nil,
        matchContentEnabled: Bool = true, panelIsInHDRMode: Bool = false,
        attemptsHDRMasterOnUnprovenPanel: Bool = true, panelPresentsDolbyVision: Bool = false,
        audioBridgeMode: AudioBridgeMode = .surroundCompat, objectAudioRendering: ObjectAudioRendering = .off,
        rendersDTSXObjectAudio: Bool = true, stereoPresentation: StereoPresentation = .automatic,
        isLive: Bool = false, audioOnly: Bool = false,
        dvrWindowSeconds: Double? = nil, liveBlockingReload: Bool? = nil,
        liveJoinProfile: LiveJoinProfile = .fastZap, sourceOpenPolicy: SourceOpenPolicy = .init(),
        detourBlockBudgetSeconds: TimeInterval? = nil, liveStartupGraceSeconds: Double? = nil,
        liveStartupSingleSegmentMinimumSeconds: Double? = nil, liveEdgeCushionSeconds: Double? = nil,
        liveJoinStartsImmediately: Bool = true, liveRebufferResumeSeconds: Double? = nil,
        liveJoinsAtPlaylistStart: Bool = false, clampsLiveResumeToWindow: Bool = true,
        nativeRemoteHLS: Bool = false, nativeRemoteHLSIngestFallback: Bool = true,
        nativeRemoteHLSReadinessBudgetSeconds: Double? = nil, timelineOrigin: Double? = nil,
        preserveASSMarkup: Bool = false, prepareNativeSubtitles: Bool = false,
        recognizesBitmapSubtitleText: Bool = false, eagerNativeSubtitleReaders: Bool = false,
        nativeAudioTrackMenu: Bool = false, serveIFramePlaylist: Bool = false,
        generatesBackgroundScrubPreviews: Bool = true, confirmAtmos: Bool = false,
        nativeSubtitlePreferredLanguages: [String] = [], sequentialOrigin: Bool = false,
        maxConcurrentSourceRequests: Int? = nil, heldSourceConnection: Bool = false,
        declaredDurationSeconds: Double? = nil, probesize: Int64? = nil,
        maxAnalyzeDuration: Int64? = nil, skipsContainerAttachments: Bool = false,
        readsContainerAttachmentsAtOpen: Bool? = nil, readsContainerAttachmentsAtFirstFrame: Bool = false,
        preferredAudioLanguages: [String] = [], preferredSubtitleLanguages: [String] = [],
        externalSubtitles: [ExternalSubtitleTrack] = [], initialSubtitleTrackID: Int? = nil,
        forwardBufferSegments: Int? = nil, sessionCacheByteBudget: Int? = nil,
        sessionCacheHardLimitBytes: Int? = nil, sessionCacheFreeReserveBytes: Int = 0,
        softwarePacketCacheStorage: SoftwarePacketCacheStorage = .automatic, retainsSessionCacheAfterStop: Bool = false,
        progressiveSegmentDelivery: Bool = true, autoplay: Bool = true,
        teletextPage: Int? = nil, audioDelaySeconds: Double = 0,
        audioShaping: AudioShaping = AudioShaping(), normalizationGainDB: Double? = nil,
        deinterlaceMode: DeinterlaceMode = .auto, deinterlaceFieldRate: DeinterlaceFieldRate = .field,
        deinterlaceDecomb: Bool = false, inverseTelecine: InverseTelecineMode = .auto,
        preferredDecodePath: DecodePath = .automatic, transcodesVideoForAirPlayReceiver: Bool = false,
        escalatesToSoftwarePath: Bool = true, sharedOutputRole: SharedOutputRole = .primary,
        nativeVideoFrameDiagnostics: Bool = false, nativeVideoFrameRecovery: Bool = false,
        hostRetriesExhaustedLiveReplay: Bool = false
    ) {
        self.omitCriteriaColorExtensions = omitCriteriaColorExtensions; self.suppressDisplayCriteria = suppressDisplayCriteria
        self.displayCriteriaOwner = displayCriteriaOwner; self.httpHeaders = httpHeaders
        self.httpRequestAuthorization = httpRequestAuthorization; self.decryption = decryption
        self.keepDvh1TagWithoutDV = keepDvh1TagWithoutDV; self.forceDolbyVisionOnNonDVDisplay = forceDolbyVisionOnNonDVDisplay
        self.preferHDR10PlusOverForcedDolbyVision = preferHDR10PlusOverForcedDolbyVision; self.dolbyVisionHandling = dolbyVisionHandling
        self.hdr10PlusHandling = hdr10PlusHandling; self.untaggedVideoColor = untaggedVideoColor
        self.preferDualLayerDolbyVision = preferDualLayerDolbyVision; self.dualLayerRoute = dualLayerRoute
        self.foldsDolbyVisionFEL = foldsDolbyVisionFEL; self.upscalesLowResolutionVideo = upscalesLowResolutionVideo
        self.upscaleScaler = upscaleScaler; self.upscalesFullHDVideo = upscalesFullHDVideo; self.ewaLanczos = ewaLanczos
        self.videoProcessing = videoProcessing; self.matchContentEnabled = matchContentEnabled
        self.panelIsInHDRMode = panelIsInHDRMode; self.attemptsHDRMasterOnUnprovenPanel = attemptsHDRMasterOnUnprovenPanel
        self.panelPresentsDolbyVision = panelPresentsDolbyVision; self.audioBridgeMode = audioBridgeMode
        self.objectAudioRendering = objectAudioRendering; self.rendersDTSXObjectAudio = rendersDTSXObjectAudio
        self.stereoPresentation = stereoPresentation; self.isLive = isLive; self.audioOnly = audioOnly
        self.dvrWindowSeconds = dvrWindowSeconds; self.liveBlockingReload = liveBlockingReload
        self.liveJoinProfile = liveJoinProfile; self.sourceOpenPolicy = sourceOpenPolicy
        self.detourBlockBudgetSeconds = detourBlockBudgetSeconds.flatMap { $0.isFinite ? $0 : nil }
        self.liveStartupGraceSeconds = liveStartupGraceSeconds; self.liveStartupSingleSegmentMinimumSeconds = liveStartupSingleSegmentMinimumSeconds
        self.liveEdgeCushionSeconds = liveEdgeCushionSeconds; self.liveJoinStartsImmediately = liveJoinStartsImmediately
        self.liveRebufferResumeSeconds = liveRebufferResumeSeconds; self.liveJoinsAtPlaylistStart = liveJoinsAtPlaylistStart
        self.clampsLiveResumeToWindow = clampsLiveResumeToWindow; self.nativeRemoteHLS = nativeRemoteHLS
        self.nativeRemoteHLSIngestFallback = nativeRemoteHLSIngestFallback; self.nativeRemoteHLSReadinessBudgetSeconds = nativeRemoteHLSReadinessBudgetSeconds
        self.timelineOrigin = timelineOrigin; self.preserveASSMarkup = preserveASSMarkup
        self.prepareNativeSubtitles = prepareNativeSubtitles; self.recognizesBitmapSubtitleText = recognizesBitmapSubtitleText
        self.eagerNativeSubtitleReaders = eagerNativeSubtitleReaders; self.nativeAudioTrackMenu = nativeAudioTrackMenu
        self.serveIFramePlaylist = serveIFramePlaylist; self.generatesBackgroundScrubPreviews = generatesBackgroundScrubPreviews
        self.confirmAtmos = confirmAtmos; self.nativeSubtitlePreferredLanguages = nativeSubtitlePreferredLanguages
        self.sequentialOrigin = sequentialOrigin; self.maxConcurrentSourceRequests = maxConcurrentSourceRequests
        self.heldSourceConnection = heldSourceConnection; self.declaredDurationSeconds = declaredDurationSeconds
        self.probesize = probesize; self.maxAnalyzeDuration = maxAnalyzeDuration
        self.skipsContainerAttachments = skipsContainerAttachments
        // Silo's ASS renderer binds embedded fonts when it first sees the track.
        self.readsContainerAttachmentsAtOpen = readsContainerAttachmentsAtOpen
            ?? (preserveASSMarkup && !readsContainerAttachmentsAtFirstFrame)
        self.readsContainerAttachmentsAtFirstFrame = readsContainerAttachmentsAtFirstFrame; self.preferredAudioLanguages = preferredAudioLanguages
        self.preferredSubtitleLanguages = preferredSubtitleLanguages; self.externalSubtitles = externalSubtitles
        self.initialSubtitleTrackID = initialSubtitleTrackID; self.forwardBufferSegments = forwardBufferSegments
        self.sessionCacheByteBudget = sessionCacheByteBudget; self.sessionCacheHardLimitBytes = sessionCacheHardLimitBytes
        self.sessionCacheFreeReserveBytes = max(0, sessionCacheFreeReserveBytes)
        self.softwarePacketCacheStorage = softwarePacketCacheStorage; self.retainsSessionCacheAfterStop = retainsSessionCacheAfterStop
        self.progressiveSegmentDelivery = progressiveSegmentDelivery; self.autoplay = autoplay
        self.teletextPage = teletextPage; self.audioDelaySeconds = audioDelaySeconds
        self.audioShaping = audioShaping.clamped
        self.normalizationGainDB = normalizationGainDB.flatMap {
            $0.isFinite ? NormalizationGainProcessor.clampedGainDB($0) : nil }
        self.deinterlaceMode = deinterlaceMode; self.deinterlaceFieldRate = deinterlaceFieldRate
        self.deinterlaceDecomb = deinterlaceDecomb; self.inverseTelecine = inverseTelecine
        self.preferredDecodePath = preferredDecodePath; self.transcodesVideoForAirPlayReceiver = transcodesVideoForAirPlayReceiver
        self.escalatesToSoftwarePath = escalatesToSoftwarePath; self.sharedOutputRole = sharedOutputRole
        self.nativeVideoFrameRecovery = nativeVideoFrameRecovery; self.nativeVideoFrameDiagnostics = nativeVideoFrameDiagnostics
        self.hostRetriesExhaustedLiveReplay = hostRetriesExhaustedLiveReplay
    }
}

/// Detected video dynamic range format.
public enum VideoFormat: Sendable, Equatable { case sdr, hdr10, hdr10Plus, dolbyVision, hlg }

/// Dynamic range mounted on the display (`AetherEngine.dynamicRangeState`) and whether the display confirmed it.
public enum VideoDynamicRangeState: Equatable, Sendable {
    case confirmed(VideoFormat), unconfirmedSent(VideoFormat)

    public var videoFormat: VideoFormat {
        switch self { case .confirmed(let f), .unconfirmedSent(let f): f }
    }
}

/// Dolby Vision profile rewrite applied to the served stream (`AetherEngine.dolbyVisionConversion`).
public enum DolbyVisionConversion: Sendable, Equatable { case profile7ToProfile81 }

/// Profile 7 FEL curve fold status in the current session (`AetherEngine.dolbyVisionFoldState`, AE#1158).
public enum DolbyVisionFoldState: Sendable, Equatable {
    case notBuilt, notApplicable, off(OffReason), active, paused(PauseReason), failed

    public enum OffReason: Sendable, Equatable {
        case loadOption, liveSource, enhancementRouteTap, separateAudioSource
    }
    public enum PauseReason: Sendable, Equatable { case displayWithoutDolbyVision }
}

/// One-shot container + stream metadata from `AetherEngine.probe(url:options:)`.
public struct SourceProbe: Sendable {
    public let url: URL
    /// 0 for live streams / pipes.
    public let durationSeconds: Double
    /// `.sdr` when no HDR signaling or no video track.
    public internal(set) var videoFormat: VideoFormat
    /// FFmpeg AVCodecID raw value; 0 (AV_CODEC_ID_NONE) when no video track.
    public let videoCodecID: Int32
    /// Codec name from libavcodec (e.g. "hevc", "h264", "av1"). nil when unavailable.
    public let videoCodecName: String?
    /// 0 when no video track.
    public let videoWidth: Int32
    /// 0 when no video track.
    public let videoHeight: Int32
    /// Snapped to a standard rate (23.976, 24, 25, ...). nil when not advertised.
    public let videoFrameRate: Double?
    public let isDolbyVision: Bool
    /// Dolby Vision profile number (5, 7, 8, 10) read from the dvcC/dvvC configuration record; nil when not DV.
    public let dvProfile: Int?
    /// Base-layer signal compatibility id from the same dvcC/dvvC record as `dvProfile` (AE#1032).
    public let dvBLCompatID: Int?
    /// Container libavformat opened ("matroska,webm", "mov,mp4,m4a,3gp,3g2,mj2", "mpegts"), read from what the bytes are, not from the file extension (AE#1032).
    public let containerFormat: String?
    /// Selectable titles of a disc image or disc folder, longest first so id 0 is the main feature (AE#1032).
    public let discTitles: [TitleInfo]
    /// The disc title this probe opened, whose stream the tracks and `durationSeconds` describe.
    public let selectedDiscTitleID: Int?
    /// The chapters of `selectedDiscTitleID`, title-relative like a loaded session's `discChapters`.
    public let discChapters: [ChapterInfo]
    /// AE#658: pixel format, bit depth, colour description and profile of the video stream; nil when the source has no video.
    public let videoStreamFormat: VideoStreamFormat?
    /// HDR10+ (ST 2094-40) dynamic metadata was SEEN in this source's video.
    public internal(set) var carriesHDR10PlusMetadata: Bool
    /// HDR Vivid (CUVA T/UWA 005.1) dynamic metadata was SEEN in this source's HEVC video (#699).
    public internal(set) var carriesHDRVividMetadata: Bool
    /// The enhancement layer of a single-track Dolby Vision Profile 7 source, read from its first RPU (AE#1030).
    public internal(set) var dolbyVisionEnhancementLayer: DolbyVisionEnhancementLayer?
    /// Settable inside the module so `probeDetectingAtmos` can enrich one track without rebuilding the struct field by field.
    public internal(set) var audioTracks: [TrackInfo]
    /// Includes both text and bitmap (PGS / DVB) variants.
    public let subtitleTracks: [TrackInfo]
    public let metadata: MediaMetadata
    /// Heuristic: no duration + network scheme (http / https / udp / rtp / rtsp).
    public let isLive: Bool

    public init(
        url: URL, durationSeconds: Double,
        videoFormat: VideoFormat, videoCodecID: Int32,
        videoCodecName: String?, videoWidth: Int32,
        videoHeight: Int32, videoFrameRate: Double?,
        isDolbyVision: Bool, dvProfile: Int? = nil,
        dvBLCompatID: Int? = nil, containerFormat: String? = nil,
        discTitles: [TitleInfo] = [], selectedDiscTitleID: Int? = nil,
        discChapters: [ChapterInfo] = [], carriesHDR10PlusMetadata: Bool = false,
        carriesHDRVividMetadata: Bool = false, dolbyVisionEnhancementLayer: DolbyVisionEnhancementLayer? = nil,
        audioTracks: [TrackInfo], subtitleTracks: [TrackInfo],
        metadata: MediaMetadata = MediaMetadata(title: nil, artist: nil, album: nil, artworkData: nil), isLive: Bool = false,
        videoStreamFormat: VideoStreamFormat? = nil
    ) {
        self.videoStreamFormat = videoStreamFormat; self.url = url; self.durationSeconds = durationSeconds
        self.videoFormat = videoFormat; self.videoCodecID = videoCodecID; self.videoCodecName = videoCodecName
        self.videoWidth = videoWidth; self.videoHeight = videoHeight; self.videoFrameRate = videoFrameRate
        self.isDolbyVision = isDolbyVision; self.dvProfile = dvProfile; self.dvBLCompatID = dvBLCompatID
        self.containerFormat = containerFormat; self.discTitles = discTitles; self.selectedDiscTitleID = selectedDiscTitleID
        self.discChapters = discChapters; self.carriesHDR10PlusMetadata = carriesHDR10PlusMetadata
        self.carriesHDRVividMetadata = carriesHDRVividMetadata; self.dolbyVisionEnhancementLayer = dolbyVisionEnhancementLayer
        self.audioTracks = audioTracks; self.subtitleTracks = subtitleTracks; self.metadata = metadata
        self.isLive = isLive
    }
}

/// Result of `AetherEngine.swDecodeProbe(url:)`.
public struct SoftwareDecodeProbeResult: Sendable {
    public let codecName: String
    public let codecID: Int32
    public let width: Int32
    public let height: Int32
    public let openSucceeded: Bool
    public let openError: String?
    public let packetsRead: Int
    public let packetsFedToDecoder: Int
    public let framesDecoded: Int
    public let firstFramePixelFormat: String?
    public let firstFrameWidth: Int
    public let firstFrameHeight: Int
    public let firstError: String?
    /// #407: presentation timestamps of the decoded pictures, in the order the decoder handed them out.
    public let frameTimesSeconds: [Double]
    /// AE#654: the colour tags the first picture reached the display layer with, as `primaries / transfer / matrix` in CoreVideo's names, `-` for a missing one.
    public let firstFrameColor: String?

    public init(
        codecName: String, codecID: Int32,
        width: Int32, height: Int32,
        openSucceeded: Bool, openError: String?,
        packetsRead: Int, packetsFedToDecoder: Int,
        framesDecoded: Int, firstFramePixelFormat: String?,
        firstFrameWidth: Int, firstFrameHeight: Int,
        firstError: String?, frameTimesSeconds: [Double] = [],
        firstFrameColor: String? = nil
    ) {
        self.frameTimesSeconds = frameTimesSeconds; self.firstFrameColor = firstFrameColor; self.codecName = codecName
        self.codecID = codecID; self.width = width; self.height = height
        self.openSucceeded = openSucceeded; self.openError = openError; self.packetsRead = packetsRead
        self.packetsFedToDecoder = packetsFedToDecoder; self.framesDecoded = framesDecoded
        self.firstFramePixelFormat = firstFramePixelFormat; self.firstFrameWidth = firstFrameWidth
        self.firstFrameHeight = firstFrameHeight; self.firstError = firstError
    }
}

/// Verdict of a probe's `.atmos` pass on a TrueHD track's first major sync.
public enum TrueHDAtmosVerdict: Sendable, Equatable { case atmos, noAtmos, unsettled }

/// Audio or subtitle track metadata.
public struct TrackInfo: Identifiable, Sendable, Equatable {
    public let id: Int
    public let name: String
    public let codec: String
    public let language: String?
    public let channels: Int
    public let bitrate: Int64
    public let isDefault: Bool
    public let isForced: Bool
    public let isHearingImpaired: Bool
    public let isCommentary: Bool
    public let isVisualImpaired: Bool
    public internal(set) var isAtmos: Bool
    public internal(set) var isDTSX: Bool
    /// ASS / SSA `[Script Info]` + `[V4+ Styles]` + `[Events]` header from codec extradata.
    public let assHeader: String?
    public let isExternal: Bool
    public let isNativelyRenderedSubtitle: Bool
    public let sampleRate: Int
    public let bitsPerSample: Int
    public let sampleFormat: String?
    public let channelLayout: String?
    public internal(set) var profile: String?
    public internal(set) var trueHDAtmos: TrueHDAtmosVerdict?
    var sourceTitle: String? = nil
    var headerEvents: [ASSHeaderEvent] = []

    public init(id: Int, name: String, codec: String, language: String?, channels: Int = 0, bitrate: Int64 = 0, isDefault: Bool, isForced: Bool = false, isHearingImpaired: Bool = false, isCommentary: Bool = false, isVisualImpaired: Bool = false, isAtmos: Bool = false, assHeader: String? = nil, isExternal: Bool = false, isNativelyRenderedSubtitle: Bool = false, sampleRate: Int = 0, bitsPerSample: Int = 0, sampleFormat: String? = nil, channelLayout: String? = nil, profile: String? = nil, isDTSX: Bool = false) {
        self.sampleRate = sampleRate; self.bitsPerSample = bitsPerSample; self.sampleFormat = sampleFormat
        self.channelLayout = channelLayout; self.profile = profile; self.id = id; self.name = name
        self.codec = codec; self.language = language; self.channels = channels; self.bitrate = bitrate
        self.isDefault = isDefault; self.isForced = isForced; self.isHearingImpaired = isHearingImpaired
        self.isCommentary = isCommentary; self.isVisualImpaired = isVisualImpaired; self.isAtmos = isAtmos
        self.isDTSX = isDTSX || Self.profileNamesDTSX(codec: codec, profile: profile)
        self.assHeader = assHeader; self.isExternal = isExternal
        self.isNativelyRenderedSubtitle = isNativelyRenderedSubtitle
    }

    static func profileNamesDTSX(codec: String, profile: String?) -> Bool {
        ["dca", "dts"].contains(codec.lowercased()) && (profile?.contains("DTS:X") ?? false)
    }
}

/// MKV attachment filtered to font payloads.
public struct FontAttachment: Sendable, Equatable {
    public let filename: String
    public let mimeType: String
    public let data: Data

    public init(filename: String, mimeType: String, data: Data) {
        self.filename = filename; self.mimeType = mimeType; self.data = data
    }

    private static let fontMIMEs: Set<String> = [
        "font/ttf", "font/otf", "font/sfnt", "font/collection", "application/x-truetype-font",
        "application/vnd.ms-opentype", "application/font-sfnt", "application/x-font-ttf", "application/x-font-otf",
    ]
    private static let fontExtensions: Set<String> = ["ttf", "otf", "ttc"]

    static func isFontPayload(mimeType: String?, filename: String?) -> Bool {
        if let mime = mimeType?.lowercased(), fontMIMEs.contains(mime) { return true }
        if let ext = filename.flatMap({ ($0 as NSString).pathExtension.lowercased() }), fontExtensions.contains(ext) {
            let mime = mimeType?.lowercased() ?? ""
            return mime.isEmpty || mime == "application/octet-stream"
        }
        return false
    }
}

/// Container-level tags + embedded cover art.
public struct MediaMetadata: Sendable, Equatable {
    public let title: String?
    public let artist: String?
    public let album: String?
    public let artworkData: Data?

    public init(title: String?, artist: String?, album: String?, artworkData: Data?) {
        self.title = title; self.artist = artist; self.album = album; self.artworkData = artworkData
    }

    public var hasDisplayMetadata: Bool { title != nil || artist != nil || album != nil }

    public static func from(
        title: String?, artist: String?, album: String?, albumArtist: String?, artworkData: Data?
    ) -> MediaMetadata {
        func clean(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        return MediaMetadata(title: clean(title), artist: clean(artist) ?? clean(albumArtist),
                             album: clean(album), artworkData: artworkData)
    }
}

/// Straight (non-premultiplied) RGB for a coloured subtitle run.
public struct SubtitleColor: Sendable, Equatable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8
    public init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }
}

/// One contiguous same-styling span of a rich-text cue.
public struct SubtitleTextRun: Sendable, Equatable {
    public let text: String
    public let color: SubtitleColor?
    public let isBold: Bool
    public let isItalic: Bool
    public let isUnderlined: Bool
    public let isStruckThrough: Bool
    public let fontName: String?
    public let fontSize: Int?

    public init(text: String, color: SubtitleColor?, isBold: Bool = false, isItalic: Bool = false,
                isUnderlined: Bool = false, isStruckThrough: Bool = false,
                fontName: String? = nil, fontSize: Int? = nil) {
        self.text = text; self.color = color; self.isBold = isBold; self.isItalic = isItalic
        self.isUnderlined = isUnderlined; self.isStruckThrough = isStruckThrough
        self.fontName = fontName; self.fontSize = fontSize
    }

    public var isStyled: Bool {
        color != nil || isBold || isItalic || isUnderlined || isStruckThrough || fontName != nil || fontSize != nil
    }
}

/// Text cue placement from ASS `\an` / `\pos` overrides (#233).
public struct SubtitleTextPlacement: Sendable, Equatable {
    public let alignment: Int?
    public let position: CGPoint?
    public init(alignment: Int?, position: CGPoint?) { self.alignment = alignment; self.position = position }
}

/// Decoded subtitle cue (start/end in container seconds).
public struct SubtitleCue: Identifiable, Sendable {
    public let id: Int
    public let startTime: Double
    public let endTime: Double
    public let body: Body
    public let placement: SubtitleTextPlacement?

    public enum Body: Sendable { case text(String), image(SubtitleImage), richText([SubtitleTextRun]) }

    public init(id: Int, startTime: Double, endTime: Double, body: Body, placement: SubtitleTextPlacement? = nil) {
        self.id = id; self.startTime = startTime; self.endTime = endTime; self.body = body; self.placement = placement
    }

    var bitmapBytes: Int {
        guard case .image(let image) = body else { return 0 }
        return image.cgImage.bytesPerRow * image.cgImage.height
    }

    public var recognizedText: SubtitleRecognizedText? {
        guard case .image(let image) = body else { return nil }
        return image.recognizedText
    }

    public var text: String? {
        switch body {
        case .text(let s): s
        case .richText(let runs): runs.map(\.text).joined()
        case .image: nil
        }
    }

    public var isForced: Bool { if case .image(let image) = body { return image.isForced }; return false }
}

extension SubtitleCue {
    func with(id: Int? = nil, endTime: Double? = nil, body: Body? = nil) -> SubtitleCue {
        SubtitleCue(id: id ?? self.id, startTime: startTime, endTime: endTime ?? self.endTime,
                    body: body ?? self.body, placement: placement)
    }
}

extension SubtitleCue: Equatable {
    public static func == (lhs: SubtitleCue, rhs: SubtitleCue) -> Bool {
        lhs.id == rhs.id && lhs.startTime == rhs.startTime && lhs.endTime == rhs.endTime && lhs.recognizedText == rhs.recognizedText
    }
}

/// Decoded PGS / HDMV PGS / DVB / DVD bitmap subtitle.
public struct SubtitleImage: @unchecked Sendable {
    public let cgImage: CGImage
    public let position: CGRect
    public let canvasSize: CGSize
    public let isForced: Bool
    public let recognizedText: SubtitleRecognizedText?

    public init(cgImage: CGImage, position: CGRect, canvasSize: CGSize = .zero, isForced: Bool = false,
                recognizedText: SubtitleRecognizedText? = nil) {
        self.cgImage = cgImage; self.position = position; self.canvasSize = canvasSize
        self.isForced = isForced; self.recognizedText = recognizedText
    }

    func isSameComposition(as other: SubtitleImage) -> Bool {
        position == other.position && cgImage.width == other.cgImage.width && cgImage.height == other.cgImage.height
    }

    func with(recognizedText: SubtitleRecognizedText?) -> SubtitleImage {
        SubtitleImage(cgImage: cgImage, position: position, canvasSize: canvasSize, isForced: isForced, recognizedText: recognizedText)
    }
}

/// On-device recognized text of a bitmap subtitle (`SubtitleImage.recognizedText`, AE#1114).
public struct SubtitleRecognizedText: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public let text: String
        public let confidence: Float
        public let boundingBox: CGRect
        public init(text: String, confidence: Float, boundingBox: CGRect) {
            self.text = text; self.confidence = confidence; self.boundingBox = boundingBox
        }
    }

    public enum Level: Sendable, Equatable { case accurate, fast }

    public let lines: [Line]
    public let language: String?
    public let level: Level

    public init(lines: [Line], language: String?, level: Level) {
        self.lines = lines; self.language = language; self.level = level
    }

    public var text: String? { lines.isEmpty ? nil : lines.map(\.text).joined(separator: "\n") }
}

// MARK: - Audio Utilities

/// CoreAudio channel layout matching the order `AudioDecoder` resamples into (#401).
func audioChannelLayoutTag(for channels: Int32) -> AudioChannelLayoutTag {
    switch channels {
    case 1: kAudioChannelLayoutTag_Mono
    case 2: kAudioChannelLayoutTag_Stereo
    case 3: kAudioChannelLayoutTag_WAVE_2_1
    case 4: kAudioChannelLayoutTag_MPEG_4_0_A
    case 5: kAudioChannelLayoutTag_MPEG_5_0_A
    case 6: kAudioChannelLayoutTag_MPEG_5_1_A
    case 7: kAudioChannelLayoutTag_MPEG_6_1_A
    case 8: kAudioChannelLayoutTag_MPEG_7_1_C
    default: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
    }
}

func makeResamplerOutputLayout(_ channels: Int32, into layout: inout AVChannelLayout) {
    if channels == 7, av_channel_layout_from_string(&layout, "6.1(back)") >= 0 { return }
    if channels == 7 {
        EngineLog.emitLazy("[AudioDecoder] no 6.1(back) layout; 7ch falls back to the default order, which no CoreAudio tag matches (#401)", category: .swPlayback)
    }
    av_channel_layout_default(&layout, channels)
}

/// Scaler for the upscale stage (`LoadOptions.upscaleScaler`, AE#1039).
public enum UpscaleScaler: Sendable, Hashable { case automatic, lineArt, lanczos }

/// libplacebo EWA Lanczos settings (`LoadOptions.ewaLanczos`).
public struct EWALanczosSettings: Sendable, Hashable {
    public enum Filter: String, Sendable, Hashable, CaseIterable { case ewaLanczos, ewaLanczosSharp, ewaLanczos4Sharpest }

    public var filter: Filter
    public var antiringing: Float?
    public var sigmoid: Bool

    public init(filter: Filter = .ewaLanczos, antiringing: Float? = nil, sigmoid: Bool = false) {
        self.filter = filter; self.antiringing = antiringing; self.sigmoid = sigmoid
    }
}

/// Low-resolution upscale stage status published as `AetherEngine.activeUpscale` (#846).
public struct UpscaleStatus: Sendable, Equatable {
    public let sourceSize: CGSize
    public let mlScale: Float?
    public let targetSize: CGSize
    public let disabledReason: String?
    public let degraded: Bool
    public let scaler: UpscaleScaler
    public let ewaLanczos: EWALanczosSettings?

    init(plan: UpscalePlan, degraded: Bool = false, disabledReason: String? = nil) {
        self.init(sourceSize: CGSize(width: plan.sourceWidth, height: plan.sourceHeight), mlScale: plan.mlScale,
                  targetSize: CGSize(width: plan.targetWidth, height: plan.targetHeight), degraded: degraded,
                  scaler: plan.scaler, ewaLanczos: plan.ewa, disabledReason: disabledReason)
    }

    static func afterFirstFrame(_ plan: UpscalePlan, degraded: Bool = false, current: UpscaleStatus?) -> UpscaleStatus {
        if let current, current.disabledReason != nil { return current }
        return UpscaleStatus(plan: plan, degraded: degraded)
    }

    static func afterDisable(reason: String, current: UpscaleStatus?, plan: UpscalePlan) -> UpscaleStatus {
        UpscaleStatus(sourceSize: current?.sourceSize ?? CGSize(width: plan.sourceWidth, height: plan.sourceHeight),
                      mlScale: current.map(\.mlScale) ?? plan.mlScale,
                      targetSize: current?.targetSize ?? CGSize(width: plan.targetWidth, height: plan.targetHeight),
                      degraded: current?.degraded ?? false, scaler: current?.scaler ?? plan.scaler,
                      ewaLanczos: current.map(\.ewaLanczos) ?? plan.ewa, disabledReason: reason)
    }

    private init(sourceSize: CGSize, mlScale: Float?, targetSize: CGSize, degraded: Bool, scaler: UpscaleScaler,
                 ewaLanczos: EWALanczosSettings?, disabledReason: String?) {
        self.sourceSize = sourceSize; self.scaler = scaler; self.ewaLanczos = ewaLanczos; self.mlScale = mlScale
        self.targetSize = targetSize; self.degraded = degraded; self.disabledReason = disabledReason
    }
}

/// HDR10 picture processing options (`LoadOptions.videoProcessing`, #957).
public struct VideoProcessingOptions: Sendable, Equatable {
    public var targetPeakNits: Double
    public init(targetPeakNits: Double) { self.targetPeakNits = targetPeakNits }
}

/// One stage of `VideoProcessingStatus.stages`.
public enum VideoProcessingStage: String, Sendable, Equatable { case toneMap }

/// Active picture processing status published as `AetherEngine.activeVideoProcessing` (#957).
public struct VideoProcessingStatus: Sendable, Equatable {
    public let stages: [VideoProcessingStage]
    public let sourcePeakNits: Double
    public let sourcePeak: ToneMapSourcePeak
    public let targetPeakNits: Double
    public let disabledReason: String?

    init(stages: [VideoProcessingStage], sourcePeakNits: Double, sourcePeak: ToneMapSourcePeak,
         targetPeakNits: Double, disabledReason: String? = nil) {
        self.stages = stages; self.sourcePeakNits = sourcePeakNits; self.sourcePeak = sourcePeak
        self.targetPeakNits = targetPeakNits; self.disabledReason = disabledReason
    }

    init(plan: VideoProcessingPlan, disabledReason: String? = nil) {
        self.init(stages: [.toneMap], sourcePeakNits: plan.curve.sourcePeakNits, sourcePeak: plan.sourcePeak,
                  targetPeakNits: plan.curve.targetPeakNits, disabledReason: disabledReason)
    }

    static func afterProcessedFrame(_ delivered: VideoProcessingStatus, current: VideoProcessingStatus?) -> VideoProcessingStatus {
        if let current, current.disabledReason != nil { return current }
        return delivered
    }

    static func afterDisable(reason: String, current: VideoProcessingStatus?, plan: VideoProcessingPlan) -> VideoProcessingStatus {
        let base = current ?? VideoProcessingStatus(plan: plan)
        return VideoProcessingStatus(stages: base.stages, sourcePeakNits: base.sourcePeakNits,
                                     sourcePeak: base.sourcePeak, targetPeakNits: base.targetPeakNits, disabledReason: reason)
    }
}
