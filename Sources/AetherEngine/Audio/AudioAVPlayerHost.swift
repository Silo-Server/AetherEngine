import Foundation
import AVFoundation
import Combine
import MediaPlayer

/// Native audio-only host backed by a shared `AVPlayer` for AVPlayer-native codecs.
@MainActor
final class AudioAVPlayerHost {
    @Published private(set) var isReady = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rate: Float = 0
    @Published private(set) var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    @Published private(set) var isRebuffering = false
    @Published private(set) var failure: PlaybackErrorInfo?
    @Published private(set) var didReachEnd = false

    let avPlayer = AVPlayer()
    #if os(iOS) || os(tvOS) || os(visionOS)
    let nowPlayingSession: MPNowPlayingSession
    private var pendingNowPlayingInfo: [String: Any] = [:]
    #endif
    var ownsNowPlaying: Bool, normalizationGainDB: Double?

    private let diagnosticPool: ItemDiagnosticReadPool, diagnosticRead: AVPlayerItemDiagnostics.Read
    private var playerItem: AVPlayerItem?, timeObserver: Any?, itemDiagnostics: AVPlayerItemDiagnostics?
    private var observations: [NSKeyValueObservation] = [], notificationTokens: [NSObjectProtocol] = []
    private var hasStartedPlaying = false, stalledSinceLastPlaying = false, waitingReason: AVPlayer.WaitingReason?
    private var lastRate: Float = 1.0, normalizationTap: NormalizationTap?, normalizationTapRefusal: String?
    private var volumeFallbackFactor: Float = 1, hostVolume: Float = 1, loadToken: UInt64 = 0, pendingSeek: Double?
    private var pendingExternalMetadata: [AVMetadataItem] = []

    var volume: Float { get { hostVolume } set { hostVolume = newValue; avPlayer.volume = newValue * volumeFallbackFactor } }

    init(ownsNowPlaying: Bool = true, diagnosticPool: ItemDiagnosticReadPool = .shared,
         diagnosticRead: @escaping AVPlayerItemDiagnostics.Read = ItemDiagnosticSnapshot.read) {
        self.ownsNowPlaying = ownsNowPlaying; self.diagnosticPool = diagnosticPool; self.diagnosticRead = diagnosticRead
        #if os(iOS) || os(tvOS) || os(visionOS)
        nowPlayingSession = MPNowPlayingSession(players: [avPlayer])
        nowPlayingSession.automaticallyPublishesNowPlayingInfo = true
        if ownsNowPlaying { nowPlayingSession.becomeActiveIfPossible(completion: { _ in }) }
        #endif
    }

    func becomeActiveNowPlaying() {
        #if os(iOS) || os(tvOS) || os(visionOS)
        if ownsNowPlaying { nowPlayingSession.becomeActiveIfPossible(completion: { _ in }) }
        #endif
    }

    func load(url: URL, startPosition: Double?, httpHeaders: [String: String]) async throws {
        teardownObservers()
        let asset = httpHeaders.isEmpty ? AVURLAsset(url: url) : AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": httpHeaders])
        loadToken &+= 1; let token = loadToken
        let item = AVPlayerItem(asset: asset)
        AudioRatePolicy.apply(to: item)
        await installNormalization(on: item, asset: asset, token: token)
        guard token == loadToken else { return }

        #if !os(macOS)
        item.externalMetadata = pendingExternalMetadata
        #endif
        #if os(iOS) || os(tvOS) || os(visionOS)
        item.nowPlayingInfo = pendingNowPlayingInfo.isEmpty ? nil : pendingNowPlayingInfo
        #endif
        playerItem = item

        let diagnostics = AVPlayerItemDiagnostics(item: item, pool: diagnosticPool, read: diagnosticRead)
        itemDiagnostics = diagnostics
        diagnostics.onSnapshot = { [weak self, weak diagnostics] snapshot, _ in
            guard let self, let diagnostics, self.itemDiagnostics === diagnostics else { return }
            for e in diagnostics.newErrors(in: snapshot) where self.itemDiagnostics === diagnostics {
                EngineLog.emitLazy("[AudioAVPlayerHost] item error log: domain=\(e.domain) status=\(e.code) comment=\(e.comment ?? "-") uri=\(e.uri ?? "-")", category: .swPlayback)
            }
        }

        failure = nil; didReachEnd = false; isReady = false; duration = 0
        hasStartedPlaying = false; stalledSinceLastPlaying = false; waitingReason = nil; isRebuffering = false
        if let start = startPosition, start > 0 { pendingSeek = start; currentTime = start } else { pendingSeek = nil; currentTime = 0 }

        observations = [
            item.observe(\.status, options: []) { [weak self] item, _ in
                if item.status == .readyToPlay { Task { @MainActor [weak self] in await self?.handleReadyToPlay(token: token) } }
                else if item.status == .failed {
                    let info = PlaybackErrorInfo(kind: .audioSessionFailed, message: item.error?.localizedDescription ?? "AVPlayerItem failed (no description)", underlying: item.error)
                    Task { @MainActor [weak self] in self?.failure = info }
                }
            },
            avPlayer.observe(\.rate, options: []) { [weak self] p, _ in let r = p.rate; Task { @MainActor [weak self] in self?.rate = r } },
            avPlayer.observe(\.timeControlStatus, options: []) { [weak self] p, _ in
                let st = p.timeControlStatus, reason = p.reasonForWaitingToPlay?.rawValue
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.waitingReason = reason.map(AVPlayer.WaitingReason.init(rawValue:)); self.timeControlStatus = st
                    if st == .playing { self.hasStartedPlaying = true; self.stalledSinceLastPlaying = false }
                    self.refreshRebuffering()
                }
            },
            avPlayer.observe(\.reasonForWaitingToPlay, options: []) { [weak self] p, _ in
                guard let reason = p.reasonForWaitingToPlay?.rawValue else { return }
                Task { @MainActor [weak self] in self?.waitingReason = AVPlayer.WaitingReason(rawValue: reason); self?.refreshRebuffering() }
            },
        ]

        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            let s = CMTimeGetSeconds(time); guard s.isFinite, s >= 0 else { return }
            MainActor.assumeIsolated { self?.currentTime = s }
        }

        let nc = NotificationCenter.default
        notificationTokens = [
            nc.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.didReachEnd = true }
            },
            nc.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] note in
                let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                let info = PlaybackErrorInfo(kind: .audioSessionFailed, message: err?.localizedDescription ?? "Playback failed to reach end", underlying: err)
                MainActor.assumeIsolated { self?.failure = info }
            },
            nc.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stalledSinceLastPlaying = true; self?.refreshRebuffering() }
            },
            nc.addObserver(forName: AVPlayerItem.newErrorLogEntryNotification, object: item, queue: .main) { [weak diagnostics] _ in
                MainActor.assumeIsolated { diagnostics?.request(.error) }
            },
        ]
        avPlayer.replaceCurrentItem(with: item)
    }

    private func handleReadyToPlay(token: UInt64) async {
        guard token == loadToken, let item = playerItem else { return }
        let d = CMTimeGetSeconds(item.duration); var resolved = d.isFinite && d > 0 ? d : 0
        if resolved == 0, let ad = try? await item.asset.load(.duration) {
            guard token == loadToken, playerItem === item else { return }
            let s = CMTimeGetSeconds(ad); if s.isFinite, s > 0 { resolved = s }
        }
        duration = resolved; isReady = true
        #if os(iOS) || os(tvOS)
        for track in item.tracks where track.assetTrack?.mediaType == .video { track.isEnabled = false }
        #endif
        if let seek = pendingSeek {
            pendingSeek = nil
            await avPlayer.seek(to: CMTime(seconds: seek, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func setExternalMetadata(_ items: [AVMetadataItem]) {
        pendingExternalMetadata = items
        #if !os(macOS)
        playerItem?.externalMetadata = items
        #endif
    }

    #if os(iOS) || os(tvOS) || os(visionOS)
    func setNowPlayingInfo(_ info: [String: Any]) { pendingNowPlayingInfo = info; playerItem?.nowPlayingInfo = info.isEmpty ? nil : info }
    #endif

    func play() { avPlayer.play(); rate = lastRate }
    func pause() { avPlayer.pause(); rate = 0 }
    func setRate(_ newRate: Float) {
        if newRate != 0 { lastRate = newRate; avPlayer.defaultRate = newRate }
        if avPlayer.timeControlStatus != .paused { avPlayer.rate = newRate }
        rate = newRate
    }
    func setResumeRate(_ rate: Float) { guard rate != 0 else { return }; lastRate = rate; avPlayer.defaultRate = rate }
    func seek(to seconds: Double) async {
        await avPlayer.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
    }

    func stop() {
        loadToken &+= 1; teardownObservers()
        avPlayer.pause(); avPlayer.replaceCurrentItem(with: nil)
        isReady = false; playerItem = nil; hasStartedPlaying = false; stalledSinceLastPlaying = false
        waitingReason = nil; isRebuffering = false; didReachEnd = false; failure = nil
        #if os(iOS) || os(tvOS) || os(visionOS)
        pendingNowPlayingInfo = [:]
        #endif
    }

    private func installNormalization(on item: AVPlayerItem, asset: AVURLAsset, token: UInt64) async {
        normalizationTap = nil; normalizationTapRefusal = nil; setVolumeFallback(nil)
        guard let gain = normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB) else { return }
        var track: AVAssetTrack?, refusal: String?
        do { track = try await asset.loadTracks(withMediaType: .audio).first } catch { refusal = "audio track did not load (\(error.localizedDescription))" }
        guard token == loadToken else { return }
        normalizationTapRefusal = refusal; attachTap(gainDB: gain, item: item, track: track)
    }

    private func attachTap(gainDB: Double, item: AVPlayerItem, track: AVAssetTrack?) {
        guard let track else { if normalizationTapRefusal == nil { normalizationTapRefusal = "asset has no audio track" }; setVolumeFallback(gainDB); return }
        guard let tap = NormalizationTap(gainDB: gainDB) else { normalizationTapRefusal = "MTAudioProcessingTapCreate failed"; setVolumeFallback(gainDB); return }
        normalizationTap = tap; normalizationTapRefusal = nil; setVolumeFallback(nil); item.audioMix = tap.audioMix(for: track)
    }

    private func setVolumeFallback(_ gainDB: Double?) {
        volumeFallbackFactor = gainDB.map { Float(pow(10, min(0, $0) / 20)) } ?? 1
        avPlayer.volume = hostVolume * volumeFallbackFactor
    }

    func setNormalizationGain(_ gainDB: Double?) {
        normalizationGainDB = gainDB
        let clamped = gainDB.map(NormalizationGainProcessor.clampedGainDB)
        if let tap = normalizationTap { tap.context.setGainDB(clamped ?? 0); return }
        guard let item = playerItem else { return }
        guard let clamped else { setVolumeFallback(nil); return }
        attachTap(gainDB: clamped, item: item, track: item.tracks.lazy.compactMap(\.assetTrack).first { $0.mediaType == .audio })
    }

    private var externalPlaybackActive: Bool {
        #if os(visionOS)
        false
        #else
        avPlayer.isExternalPlaybackActive
        #endif
    }

    var normalizationReport: NormalizationGainReport? {
        let requested = normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB)
        if let tap = normalizationTap {
            let stats = tap.context.statistics
            switch tap.context.preparation {
            case .unsupported(let fmt):
                return NormalizationGainReport(requestedDB: requested ?? 0, appliedDB: 0, host: .avPlayer, stage: .none,
                                               statistics: stats, note: "tap got a format it does not read (\(fmt))")
            case .pending, .running:
                let ran = (stats?.frames ?? 0) > 0
                let note: String? = !ran ? "tap has not processed audio yet" : (externalPlaybackActive ? "external playback active, the receiver may render the source" : nil)
                return NormalizationGainReport(requestedDB: requested ?? 0, appliedDB: ran ? tap.context.gainDB : 0,
                                               host: .avPlayer, stage: ran ? .tap : .none, statistics: stats, note: note)
            }
        }
        guard let requested else { return nil }
        let applied = min(0, requested)
        return NormalizationGainReport(requestedDB: requested, appliedDB: applied, host: .avPlayer,
                                       stage: applied < 0 ? .volume : .none, statistics: nil, note: normalizationTapRefusal)
    }

    private func teardownObservers() {
        itemDiagnostics?.cancel(); itemDiagnostics = nil
        if let timeObserver { avPlayer.removeTimeObserver(timeObserver); self.timeObserver = nil }
        observations.forEach { $0.invalidate() }; observations.removeAll()
        let nc = NotificationCenter.default
        notificationTokens.forEach { nc.removeObserver($0) }; notificationTokens.removeAll()
    }

    private func refreshRebuffering() {
        let next = Self.rebufferingFlag(hasStartedPlaying: hasStartedPlaying, status: timeControlStatus,
                                        waitingReason: waitingReason, stalledSinceLastPlaying: stalledSinceLastPlaying)
        if isRebuffering != next { isRebuffering = next }
    }

    nonisolated static func rebufferingFlag(hasStartedPlaying: Bool, status: AVPlayer.TimeControlStatus,
                                            waitingReason: AVPlayer.WaitingReason?, stalledSinceLastPlaying: Bool) -> Bool {
        hasStartedPlaying && status != .paused && (AetherEngine.nativeWaitIsRebuffer(status: status, reason: waitingReason) || stalledSinceLastPlaying)
    }
}
