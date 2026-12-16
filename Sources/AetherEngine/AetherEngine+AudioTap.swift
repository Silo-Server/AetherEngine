import AVFAudio
import Foundation
import os

/// Opt-in decoded mono 48 kHz Float32 PCM audio tap (#95, #908).
extension AetherEngine {

    /// Install the PCM audio tap on the current session; finishes on `load()`, `stop()`, or session-preserving reload (#356).
    @MainActor
    public func installAudioTap(channels: AudioTapChannels = .downmix) -> AsyncStream<AudioTapBuffer> {
        removeAudioTap()
        let controller = AudioTapController()
        audioTapController = controller

        let stream: AsyncStream<AudioTapBuffer>
        switch AudioTapReaderSelection.kind(
            backend: playbackBackend, hasLoopbackSession: nativeVideoSession != nil,
            nativeRemoteHLS: loadedOptions.nativeRemoteHLS, hasLoadedURL: loadedURL != nil
        ) {
        case .loopback:
            stream = controller.makeStream { onStop in
                guard let reader = makeNativeTapReader(controller: controller, channels: channels) else { return }
                reader.start()
                onStop { reader.stop() }
            }
        case .remoteHLS:
            stream = controller.makeStream { onStop in
                guard let reader = makeRemoteHLSTapReader(controller: controller, channels: channels) else { return }
                reader.start()
                onStop { reader.stop() }
            }
        case .software:
            stream = controller.makeStream { onStop in
                guard softwareHost != nil else { return }
                installSoftwareTapSink(controller: controller, channels: channels)
                onStop { [weak self] in self?.softwareHost?.audioTapSink = nil }
            }
        case .none:
            stream = controller.makeStream { _ in }
        }
        if !controller.hasDeliverySource { controller.teardown() }
        EngineLog.emitLazy("[AetherEngine] audio tap installed (backend=\(playbackBackend.rawValue) channels=\(channels) live=\(controller.hasDeliverySource))", category: .engine)
        return stream
    }

    /// Remove the installed tap and finish its stream. Idempotent.
    @MainActor
    public func removeAudioTap() {
        audioTapController?.teardown()
        audioTapController = nil
    }

    /// Whether the installed tap is attached to a live audio delivery source.
    @MainActor
    public var audioTapHasDeliverySource: Bool { audioTapController?.hasDeliverySource ?? false }

    @MainActor
    private func makeNativeTapReader(controller: AudioTapController, channels: AudioTapChannels) -> LoopbackAudioReader? {
        guard let session = nativeVideoSession, let cache = session.cache,
              let provider = session.provider, let yield = controller.makeYield() else { return nil }
        guard session.audioPipelineDescription != nil else {
            EngineLog.emitLazy("[AudioTap] source has no audio track", category: .engine)
            return nil
        }
        let decoder = AudioTapSegmentDecoder(channels: channels)
        let mirror = renderedPositionMirror
        let live = isLive
        return LoopbackAudioReader(deps: .init(
            playhead: { mirror.get() },
            shiftSeconds: { [weak session] in session?.playlistShiftSeconds ?? 0 },
            anchorIndex: { [weak cache] t in
                let mapped = provider.segmentIndex(forPlaylistTime: t)
                return live ? max(mapped, cache?.targetIndex ?? 0) : mapped
            },
            initData: { [weak cache] idx in
                guard let cache else { return nil }
                return cache.initData(versionID: cache.initVersionID(forSegment: idx)) ?? cache.fetchInit(timeout: 2)
            },
            segmentData: { [weak cache] idx in cache?.peek(index: idx) },
            highestStoredIndex: { [weak cache] in cache?.highestStoredIndex ?? -1 },
            decodeSegment: { initBlob, seg in decoder.decode(initData: initBlob, segment: seg) },
            emit: yield))
    }

    @MainActor
    private func installSoftwareTapSink(controller: AudioTapController, channels: AudioTapChannels) {
        guard let host = softwareHost, let yield = controller.makeYield() else { return }
        let converter = AudioTapPCMConverter(channels: channels)
        host.audioTapSink = { sample in
            for buf in converter.convert(sample) { yield(buf) }
        }
    }

    @MainActor
    private func makeRemoteHLSTapReader(controller: AudioTapController, channels: AudioTapChannels) -> AudioTapHLSReader? {
        guard let masterURL = loadedURL, let yield = controller.makeYield() else { return nil }
        let fetcher = AudioTapHLSFetcher(httpHeaders: loadedOptions.httpHeaders, credentialOrigin: masterURL)
        let decoder = AudioTapSegmentDecoder(channels: channels)
        let base = AudioTapBaseBox(masterURL)
        return AudioTapHLSReader(deps: .init(
            playhead: { [mirror = renderedPositionMirror] in mirror.get() },
            mediaURL: masterURL,
            fetchPlaylist: { url in
                let (playlist, finalURL) = try await fetcher.fetchPlaylist(url)
                if let audioURI = AudioTapHLSVariantResolver.pickAudioURI(from: playlist),
                   let audioURL = HLSPlaylistParser.resolve(uri: audioURI, against: finalURL) {
                    let (mediaPlaylist, mediaFinal) = try await fetcher.fetchPlaylist(audioURL)
                    base.set(mediaFinal)
                    guard case .media(let media) = mediaPlaylist else {
                        throw AudioTapHLSFetcher.FetchError.invalidPlaylist("expected media playlist")
                    }
                    return media
                }
                base.set(finalURL)
                guard case .media(let media) = playlist else {
                    throw AudioTapHLSFetcher.FetchError.invalidPlaylist("expected media playlist")
                }
                return media
            },
            fetchSegment: { uri, crypt in
                guard let url = HLSPlaylistParser.resolve(uri: uri, against: base.get()) else {
                    throw AudioTapHLSFetcher.FetchError.unresolvable
                }
                return try await fetcher.fetchSegment(url, crypt: crypt, base: base.get())
            },
            decodeSegment: { decoder.decode(selfContainedSegment: $0) },
            emit: yield))
    }
}

/// Thread-safe resolved media-playlist base URL shared between playlist resolution and segment fetch.
final class AudioTapBaseBox: Sendable {
    private let state: OSAllocatedUnfairLock<URL>
    init(_ url: URL) { state = OSAllocatedUnfairLock(initialState: url) }
    func get() -> URL { state.withLock { $0 } }
    func set(_ u: URL) { state.withLock { $0 = u } }
}
