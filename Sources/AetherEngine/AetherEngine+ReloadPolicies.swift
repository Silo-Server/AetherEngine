import AVFoundation
import Foundation

/// Shared rebuild coordination for live setting adjustments, takeover rebuilds, and route reloads.
enum SessionRebuildCoordinator {
    enum SettingSlot: Sendable { case audioDelay, audioShaping }

    @MainActor private static func isInFlight(_ slot: SettingSlot, on engine: AetherEngine) -> Bool {
        switch slot { case .audioDelay: return engine.audioDelayReanchorInFlight; case .audioShaping: return engine.audioShapingReanchorInFlight }
    }

    @MainActor private static func setInFlight(_ slot: SettingSlot, _ value: Bool, on engine: AetherEngine) {
        switch slot { case .audioDelay: engine.audioDelayReanchorInFlight = value; case .audioShaping: engine.audioShapingReanchorInFlight = value }
    }

    /// Folds rapid setting changes into a single in-flight rebuild loop with at most one catch-up pass.
    @MainActor static func coalesceSettingRebuild<Value: Sendable>(
        on engine: AetherEngine, tag: String, label: String, slot: SettingSlot,
        readValue: @escaping @MainActor @Sendable (AetherEngine) -> Value,
        isChange: @escaping @MainActor @Sendable (Value, Value) -> Bool,
        describe: @escaping @MainActor @Sendable (Value) -> String,
        unavailableVerb: String, unavailableArrival: String,
        preCheck: (@MainActor (AetherEngine, Value) -> Bool)? = nil,
        perform: @escaping @MainActor @Sendable (AetherEngine, Value) async -> Bool
    ) {
        let initial = readValue(engine)
        guard AetherEngine.audioDelayRecutIsPossible(state: engine.state, isLive: engine.isLive, liveWindow: engine.liveWindow) else {
            EngineLog.emitLazy("[AetherEngine] \(tag): \(label) = \(describe(initial)) stands, but this session cannot \(unavailableVerb) at the playhead (state=\(engine.state), live=\(engine.isLive)); it arrives at \(unavailableArrival)", category: .engine)
            return
        }
        guard !isInFlight(slot, on: engine) else {
            EngineLog.emitLazy("[AetherEngine] \(tag): \(label) = \(describe(initial)) folded into the rebuild already in flight", category: .engine)
            return
        }
        if let preCheck, !preCheck(engine, initial) { return }
        setInFlight(slot, true, on: engine)
        Task { @MainActor [weak engine] in
            guard let engine else { return }
            defer { setInFlight(slot, false, on: engine) }
            var delivered = readValue(engine)
            guard await perform(engine, delivered) else { return }
            while isChange(delivered, readValue(engine)) {
                guard AetherEngine.audioDelayRecutIsPossible(state: engine.state, isLive: engine.isLive, liveWindow: engine.liveWindow) else {
                    EngineLog.emitLazy("[AetherEngine] \(tag): \(label) = \(describe(readValue(engine))) was asked for while the last rebuild ran and this session can no longer \(unavailableVerb) (state=\(engine.state)); it arrives at \(unavailableArrival)", category: .engine)
                    return
                }
                delivered = readValue(engine)
                guard await perform(engine, delivered) else { return }
            }
        }
    }

    @MainActor static func reloadInPlaceForSetting(
        on engine: AetherEngine, tag: String, label: String, valueDescription: String,
        actionVerb: String, arrivalOnRefusal: String, arrivalOnFailure: String, stopOnFailure: Bool
    ) async -> Bool {
        if let refusal = engine.sessionReloadRefusal {
            EngineLog.emitLazy("[AetherEngine] \(tag): \(label) = \(valueDescription) stands, but this session cannot be rebuilt in place (\(refusal.rawValue)); it arrives at \(arrivalOnRefusal)", category: .engine)
            return !stopOnFailure
        }
        do {
            try await engine.reloadAtCurrentPosition()
            EngineLog.emitLazy("[AetherEngine] \(tag): \(actionVerb) at the playhead with \(label) \(valueDescription)", category: .engine)
            return true
        } catch is CancellationError {
            EngineLog.emitLazy("[AetherEngine] \(tag): the \(actionVerb) was superseded by a newer load, which reads the \(label) in force", category: .engine)
            return !stopOnFailure
        } catch {
            EngineLog.emitLazy("[AetherEngine] \(tag): the \(actionVerb) failed (\(error)); the \(label) \(valueDescription) stands and arrives at \(arrivalOnFailure)", category: .engine)
            return !stopOnFailure
        }
    }

    @MainActor static func runTakeoverRebuild(
        on engine: AetherEngine, expectedGeneration: UInt64?,
        applying change: @escaping @Sendable (inout LoadOptions) -> Void,
        onSuccess: @MainActor () -> Void, onSuperseded: @MainActor () -> Void, onFailure: @MainActor (Error) -> Void
    ) async {
        let rebuild = engine.startTakeoverRebuild(applying: change)
        do { try await rebuild.value; onSuccess() }
        catch is CancellationError { onSuperseded() }
        catch { if let expectedGeneration, engine.loadGeneration != expectedGeneration { return }; onFailure(error) }
    }
}

// MARK: - Audio Delay (AE#464) & Audio Shaping (AE#923)

extension AetherEngine {
    /// The audio presentation offset in force for this session, in seconds. Positive presents audio LATER relative to video.
    public var audioDelaySeconds: Double { loadedOptions.audioDelaySeconds }

    /// Change the audio presentation offset while playback runs (AE#464).
    public func setAudioDelay(_ seconds: Double) {
        let clamped = AudioDelayPolicy.clamp(seconds)
        if AudioDelayPolicy.isOutOfRange(seconds) {
            EngineLog.emitLazy("[AetherEngine] AE#464: audio delay \(Self.ms(seconds)) is outside +/-\(Self.ms(AudioDelayPolicy.maxAbsSeconds)); using \(Self.ms(clamped))", category: .engine)
        }
        guard AudioDelayPolicy.isChange(from: loadedOptions.audioDelaySeconds, to: clamped) else { return }
        setLoadedAudioDelay(clamped)
        guard state != .loading else {
            EngineLog.emitLazy("[AetherEngine] AE#464: audio delay = \(Self.ms(clamped)) set while the session is being rebuilt; the load in flight reads it from the options and delivers it", category: .engine)
            return
        }
        let route = videoRoute
        switch AudioDelayPolicy.application(for: route) {
        case .unavailable:
            EngineLog.emitLazy("[AetherEngine] AE#464: audio delay = \(Self.ms(clamped)), kept for the next load: this session's audio timestamps are not the engine's to move (route=\(route.rawValue))", category: .engine)
        case .sampleTimestamps:
            softwareHost?.setAudioDelay(clamped)
            EngineLog.emitLazy("[AetherEngine] AE#464: audio delay = \(Self.ms(clamped)) on the software path", category: .engine)
            SessionRebuildCoordinator.coalesceSettingRebuild(
                on: self, tag: "AE#464", label: "audio delay", slot: .audioDelay,
                readValue: { $0.loadedOptions.audioDelaySeconds }, isChange: { AudioDelayPolicy.isChange(from: $0, to: $1) },
                describe: { Self.ms($0) }, unavailableVerb: "re-anchor", unavailableArrival: "the next seam",
                perform: { engine, _ -> Bool in await engine.seek(to: engine.positionForSessionRebuild, origin: .host); return true })
        case .segmentTimestamps:
            nativeVideoSession?.audioDelaySeconds = clamped
            EngineLog.emitLazy("[AetherEngine] AE#464: audio delay = \(Self.ms(clamped)) on the loopback path", category: .engine)
            SessionRebuildCoordinator.coalesceSettingRebuild(
                on: self, tag: "AE#464", label: "audio delay", slot: .audioDelay,
                readValue: { $0.loadedOptions.audioDelaySeconds }, isChange: { AudioDelayPolicy.isChange(from: $0, to: $1) },
                describe: { Self.ms($0) }, unavailableVerb: "re-anchor", unavailableArrival: "the next seam",
                perform: { engine, delay -> Bool in
                    await SessionRebuildCoordinator.reloadInPlaceForSetting(
                        on: engine, tag: "AE#464", label: "audio delay", valueDescription: Self.ms(delay),
                        actionVerb: "re-cut", arrivalOnRefusal: "the next seam the session makes on its own",
                        arrivalOnFailure: "the next seam", stopOnFailure: false)
                })
        }
    }

    static func audioDelayRecutIsPossible(state: PlaybackState, isLive: Bool, liveWindow: LiveWindow?) -> Bool {
        switch state { case .idle, .loading, .ended, .error: return false; default: break }
        return !isLive || liveWindow?.windowSeconds != nil
    }

    static func ms(_ seconds: Double) -> String { String(format: "%+.0f ms", seconds * 1000) }

    /// The audio shaping in force for this session, as clamped by the engine.
    public var audioShaping: AudioShaping { loadedOptions.audioShaping }

    /// Change the audio shaping while playback runs (AE#923).
    public func setAudioShaping(_ shaping: AudioShaping) {
        let next = shaping.clamped, previous = loadedOptions.audioShaping
        guard next != previous else { return }
        setLoadedAudioShaping(next); recomputeAudioShapingState()
        guard next.isActive || previous.isActive else {
            EngineLog.emitLazy("[AetherEngine] AE#923: audio shaping = \(next.summary) stored; nothing in it is active, so the session keeps its pipeline", category: .engine); return
        }
        guard state != .loading else {
            EngineLog.emitLazy("[AetherEngine] AE#923: audio shaping = \(next.summary) set while the session is being rebuilt; the load in flight reads it from the options", category: .engine); return
        }
        if videoRoute == .remoteBypass || audioAVPlayerActive || playbackBackend == .none {
            EngineLog.emitLazy("[AetherEngine] AE#923: audio shaping = \(next.summary), kept for the next load: this session's audio is not decoded by the engine (route=\(videoRoute.rawValue))", category: .engine); return
        }
        SessionRebuildCoordinator.coalesceSettingRebuild(
            on: self, tag: "AE#923", label: "audio shaping", slot: .audioShaping,
            readValue: { $0.loadedOptions.audioShaping }, isChange: { $0 != $1 }, describe: { $0.summary },
            unavailableVerb: "rebuild", unavailableArrival: "the next rebuild",
            preCheck: { engine, value -> Bool in
                if let refusal = engine.sessionReloadRefusal {
                    EngineLog.emitLazy("[AetherEngine] AE#923: audio shaping = \(value.summary) stands, but this session cannot be rebuilt in place (\(refusal.rawValue)); it arrives at the next load", category: .engine)
                    return false
                }
                return true
            },
            perform: { engine, value -> Bool in
                await SessionRebuildCoordinator.reloadInPlaceForSetting(
                    on: engine, tag: "AE#923", label: "audio shaping", valueDescription: value.summary,
                    actionVerb: "rebuilt", arrivalOnRefusal: "the next load", arrivalOnFailure: "the next load", stopOnFailure: true)
            })
    }
}

// MARK: - AirPlay Interlace & Transcode Route Reload (AE#1070)

extension AetherEngine {
    nonisolated static func interlaceRouteNeedsReload(receiverAtLoad: Bool?, receiverNow: Bool, sessionSettled: Bool, reopensAtPosition: Bool) -> Bool {
        guard let receiverAtLoad, sessionSettled, reopensAtPosition else { return false }
        return receiverAtLoad != receiverNow
    }
    nonisolated static func airPlayPictureCanMoveToReceiver(staysLocal: Bool, interlaceReceiverAtLoad: Bool?, reopensAtPosition: Bool) -> Bool {
        staysLocal && interlaceReceiverAtLoad == false && reopensAtPosition
    }
    nonisolated static func interlaceReloadFailureRestoresReceiver(generationAtDecision: UInt64, generationNow: UInt64, receiverAtLoadNow: Bool?, receiverNow: Bool) -> Bool {
        generationAtDecision == generationNow && receiverAtLoadNow == receiverNow
    }
    var interlaceRouteReopensAtPosition: Bool { !isCustomSource && loadedURL != nil && (loadedOptions.isLive || isSourceSeekable == true) }
    var airPlayRouteReceiverAtLoad: Bool? { interlaceRouteReceiverAtLoad ?? transcodeRouteReceiverAtLoad }

    func recheckInterlaceRouteForAirPlayReceiver() {
        #if os(iOS)
        let receiverNow = Self.airPlayVideoReceiverHoldsRoute(wirelessAirPlayRoute: Self.isWirelessAirPlayRoute(), receiverShowsVideo: airPlayReceiverShowsVideo)
        let settled: Bool
        switch state { case .playing, .paused: settled = !sessionPreservingReloadInFlight; default: settled = false }
        guard Self.interlaceRouteNeedsReload(receiverAtLoad: airPlayRouteReceiverAtLoad, receiverNow: receiverNow,
                                             sessionSettled: settled, reopensAtPosition: interlaceRouteReopensAtPosition) else { return }
        let interlaceBefore = interlaceRouteReceiverAtLoad, transcodeBefore = transcodeRouteReceiverAtLoad
        if interlaceBefore != nil { interlaceRouteReceiverAtLoad = receiverNow }
        if transcodeBefore != nil { transcodeRouteReceiverAtLoad = receiverNow }
        EngineLog.emitLazy(transcodeBefore != nil
            ? "[AirPlay] a video receiver \(receiverNow ? "now holds" : "let go of") the route; reloading \(receiverNow ? "onto the transcode route so it gets the picture" : "off the transcode route")"
            : "[AirPlay] AE#1070 interlaced H.264: a video receiver \(receiverNow ? "now holds" : "let go of") the route; reloading onto the \(receiverNow ? "native route so it gets the picture" : "software deinterlacer")",
            category: .engine)
        let generation = loadGeneration
        Task { [weak self] in
            guard let self, self.loadGeneration == generation else { return }
            do { try await self.reloadAtCurrentPosition() } catch {
                if Self.interlaceReloadFailureRestoresReceiver(generationAtDecision: generation, generationNow: self.loadGeneration,
                                                               receiverAtLoadNow: self.airPlayRouteReceiverAtLoad, receiverNow: receiverNow) {
                    self.interlaceRouteReceiverAtLoad = interlaceBefore; self.transcodeRouteReceiverAtLoad = transcodeBefore
                }
                EngineLog.emitLazy("[AirPlay] AE#1070 interlace route reload failed: \(error)", category: .engine)
            }
        }
        #endif
    }
}

// MARK: - Software Path Escalation (AE#561), Stereo Fallback & Live Audio Drop (AE#641)

extension AetherEngine {
    @MainActor var currentEscalationAvailability: SoftwarePathEscalation.Availability {
        SoftwarePathEscalation.Availability(
            alreadyEscalated: softwarePathEscalationBudget.isSpent, preferredDecodePath: loadedOptions.preferredDecodePath,
            nativeRemoteHLS: loadedOptions.nativeRemoteHLS, hostAllowsEscalation: loadedOptions.escalatesToSoftwarePath,
            finitePlaylist: loadedOptions.allowsMPEGTSVODIngest, rebuildPossible: sessionReloadRefusal == nil)
    }

    @MainActor func handleVODVideoConfigurationChange(
        session: HLSVideoEngine, epoch: UInt64, summary: String, generation: UInt64, reportRefusal: Bool = true
    ) async {
        guard loadGeneration == generation, nativeVideoSession === session,
              session.pendingVODVideoConfigurationMismatch?.epoch == epoch else { return }
        let request = SoftwarePathEscalation.Request(
            domain: SoftwarePathEscalation.videoConfigurationErrorDomain, code: 0, message: summary, positionSeconds: positionForSessionRebuild)
        guard SoftwarePathEscalation.shouldEscalate(errorDomain: request.domain, availability: currentEscalationAvailability) else {
            if reportRefusal, !softwarePathEscalationBudget.isSpent { publishError(Self.absorbedFailure(request)) }
            return
        }
        await escalateToSoftwarePath(request, expectedGeneration: generation)
    }

    @MainActor var currentMediaPlaylistRoute: SoftwarePathEscalation.MediaPlaylistRoute? {
        guard let session = nativeVideoSession else { return nil }
        return SoftwarePathEscalation.MediaPlaylistRoute(
            isH264: session.servedVideoIsH264, sourceIsHDR: session.servedSourceIsHDR, servingMasterPlaylist: session.servingMasterPlaylist,
            panelKnownInSDR: SoftwarePathEscalation.panelKnownInSDR(refusalLatched: Self.panelRefusedHDRMaster, displayEligibleForHDR: sessionObservedDisplayCaps?.supportsHDR))
    }

    @MainActor @discardableResult
    func escalateH264HDRMediaPlaylistIfDue(
        code: Int, expectedGeneration: UInt64, route: SoftwarePathEscalation.MediaPlaylistRoute? = nil,
        mediaPlaylistMisconverts: Bool = SoftwarePathEscalation.mediaPlaylistMisconvertsH264HDR
    ) -> Bool {
        guard let route = route ?? currentMediaPlaylistRoute,
              SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware(route, mediaPlaylistMisconverts: mediaPlaylistMisconverts) else { return false }
        let request = SoftwarePathEscalation.Request(
            domain: SoftwarePathEscalation.h264HDRMediaPlaylistErrorDomain, code: code,
            message: "an H.264 HDR source plays the media playlist to a panel in SDR, which AVPlayer shows in wrong colours on this platform",
            positionSeconds: positionForSessionRebuild)
        guard SoftwarePathEscalation.shouldEscalate(errorDomain: request.domain, availability: currentEscalationAvailability) else {
            EngineLog.emitLazy("[AetherEngine] H.264 HDR on the media playlist (code=\(code)); the software path is not on offer for this session, so it stays on the media playlist", category: .engine)
            return false
        }
        Task { @MainActor [weak self] in await self?.escalateToSoftwarePath(request, expectedGeneration: expectedGeneration) }
        return true
    }

    @MainActor func escalateToSoftwarePath(_ request: SoftwarePathEscalation.Request, expectedGeneration: UInt64) async {
        guard loadGeneration == expectedGeneration else {
            EngineLog.emitLazy("[AetherEngine] #561 escalation dropped: the session it was raised for has ended", category: .engine); return
        }
        var availability = currentEscalationAvailability; availability.rebuildPossible = true
        guard SoftwarePathEscalation.shouldEscalate(errorDomain: request.domain, availability: availability),
              softwarePathEscalationBudget.take() else { return }
        let absorbed = Self.absorbedFailure(request), duringStartup = waitingLoadGenerations.contains(loadGeneration)
        let resumesAt = positionForSessionRebuild
        let verdict: String
        switch request.domain {
        case SoftwarePathEscalation.liveJoinErrorDomain: verdict = "the native route cannot open this live bitstream"
        case SoftwarePathEscalation.h264HDRMediaPlaylistErrorDomain:
            verdict = "an H.264 HDR source plays the media playlist to a panel in SDR (code=\(request.code)), which shows it in wrong colours here"
        default: verdict = "AVPlayer refused the media (\(request.domain)/\(request.code))"
        }
        EngineLog.emitLazy("[AetherEngine] #561 \(verdict) at \(String(format: "%.2f", resumesAt))s; rebuilding this session on the software path, which decodes it with libavcodec instead\(duringStartup ? " (the waiting load follows it)" : ""): \(request.message)", category: .engine)
        softwarePathEscalations.send(SoftwarePathEscalationEvent(absorbedFailure: absorbed, positionSeconds: resumesAt, duringStartup: duringStartup))

        await SessionRebuildCoordinator.runTakeoverRebuild(
            on: self, expectedGeneration: nil, applying: { $0.preferredDecodePath = .software },
            onSuccess: { EngineLog.emitLazy("[AetherEngine] #561 rebuilt on the software path", category: .engine) },
            onSuperseded: { EngineLog.emitLazy("[AetherEngine] #561 software rebuild superseded; nothing to surface", category: .engine) },
            onFailure: { error in
                guard self.loadGeneration == expectedGeneration else {
                    EngineLog.emitLazy("[AetherEngine] #561 the software rebuild failed after its teardown (\(error)); its own failure is the one surfaced", category: .engine); return
                }
                if request.domain == SoftwarePathEscalation.h264HDRMediaPlaylistErrorDomain {
                    EngineLog.emitLazy("[AetherEngine] #561 the software path cannot serve this session (\(error)); it stays on the media playlist", category: .engine); return
                }
                EngineLog.emitLazy("[AetherEngine] #561 the software path cannot serve this session (\(error)); surfacing the original failure", category: .engine)
                self.publishError(absorbed)
            })
    }

    @MainActor func startTakeoverRebuild(applying change: @escaping @Sendable (inout LoadOptions) -> Void) -> Task<Void, Error> {
        let supersededGeneration = loadGeneration, duringStartup = waitingLoadGenerations.contains(supersededGeneration)
        let rebuild = Task { @MainActor [weak self] in
            guard let self, self.loadGeneration == supersededGeneration else { throw CancellationError() }
            if duringStartup { self.continueStartupAcrossReroute() }
            self.softwarePathTakeoverArm = supersededGeneration
            defer { self.abandonStartupContinuation(); self.softwarePathTakeoverArm = nil }
            _ = try await self.reloadAtCurrentPosition(applying: change)
        }
        softwarePathRebuild = rebuild
        return rebuild
    }

    @MainActor func claimSoftwarePathTakeover() {
        guard let armed = softwarePathTakeoverArm else { return }
        softwarePathTakeoverArm = nil
        guard armed == loadGeneration, let rebuild = softwarePathRebuild else { return }
        softwarePathTakeover = SoftwarePathEscalation.Takeover(supersededGeneration: armed, rebuild: rebuild)
    }

    nonisolated static func absorbedFailure(_ request: SoftwarePathEscalation.Request) -> PlaybackErrorInfo {
        PlaybackErrorInfo(kind: .nativeItemFailed, message: request.message,
                          underlyingDomain: request.domain.isEmpty ? nil : request.domain,
                          underlyingCode: request.code == 0 ? nil : request.code)
    }

    @MainActor func fallBackToTwoDimensional(_ message: String, expectedGeneration: UInt64) async {
        guard loadGeneration == expectedGeneration else {
            EngineLog.emitLazy("[AetherEngine] stereo fallback dropped: the session it was raised for has ended", category: .engine); return
        }
        EngineLog.emitLazy("[AetherEngine] stereo: AVPlayer refused the 3D session at startup; rebuilding it in 2D: \(message)", category: .engine)
        await SessionRebuildCoordinator.runTakeoverRebuild(
            on: self, expectedGeneration: expectedGeneration, applying: { $0.stereoPresentation = .mono },
            onSuccess: { EngineLog.emitLazy("[AetherEngine] stereo: rebuilt in 2D", category: .engine) },
            onSuperseded: { EngineLog.emitLazy("[AetherEngine] stereo: 2D rebuild superseded; nothing to surface", category: .engine) },
            onFailure: { error in
                EngineLog.emitLazy("[AetherEngine] stereo: the 2D rebuild failed (\(error)); surfacing the original failure", category: .engine)
                self.publishError(NativeAVPlayerHost.itemFailureInfo(desc: message, itemError: nil))
            })
    }

    nonisolated static func undecodableAudioStreamIndicesAcrossLoad(_ current: Set<Int32>, sessionPreservingReload: Bool) -> Set<Int32> {
        sessionPreservingReload ? current : []
    }

    @MainActor func dropUndecodableLiveAudio(streamIndex: Int32, bridgeSummary: String) async {
        guard undecodableLiveAudioStreamIndices.insert(streamIndex).inserted else {
            EngineLog.emitLazy("[AetherEngine] AE#641 stream \(streamIndex) is already marked undecodable (\(bridgeSummary)); the session is already video-only for it", category: .engine); return
        }
        EngineLog.emitLazy("[AetherEngine] AE#641 the live audio bridge decoded nothing from stream \(streamIndex) (\(bridgeSummary)); rebuilding the session video-only instead of serving an audio track that will never be filled", category: .engine)
        await SessionRebuildCoordinator.runTakeoverRebuild(
            on: self, expectedGeneration: nil, applying: { _ in },
            onSuccess: { EngineLog.emitLazy("[AetherEngine] AE#641 rebuilt video-only, audio delivery = \(self.audioDelivery.rawValue)", category: .engine) },
            onSuperseded: { EngineLog.emitLazy("[AetherEngine] AE#641 video-only rebuild superseded; nothing to do", category: .engine) },
            onFailure: { error in EngineLog.emitLazy("[AetherEngine] AE#641 video-only rebuild refused (\(error)); the session keeps its silent audio track", category: .engine) })
    }
}

// MARK: - Live Reopen URL (AE#1100) & Live Request Headers (AE#792)

extension AetherEngine {
    func urlForLiveReopen(of url: URL, site: String) -> URL {
        guard loadedOptions.isLive, !isCustomSource, let provider = liveReopenURL else { return url }
        guard let fresh = provider(url) else {
            EngineLog.emitLazy("[AetherEngine] AE#1100 \(site): liveReopenURL kept the loaded URL", category: .session); return url
        }
        EngineLog.emitLazy("[AetherEngine] AE#1100 \(site): reopening the live source on the URL the host handed over", category: .session)
        return fresh
    }

    func noteLiveAudioSwitchedInPlace(host: SoftwarePlaybackHost) {
        activeAudioTrackIndex = host.audioStreamIndex >= 0 ? Int(host.audioStreamIndex) : nil
        activeAudioDecoder = Self.softwareAudioDecoderLabel(audioTracks: audioTracks, activeIndex: host.audioStreamIndex, route: host.audioRoute)
        #if os(iOS) || os(tvOS)
        refreshRendererChannelPreference(reason: "AE#1100 live audio switch")
        #endif
    }

    /// Replace the HTTP headers carried by source requests from the next request on without a rebuild (AE#792).
    @discardableResult
    public func updateRequestHeaders(_ headers: [String: String]) -> RequestHeaderUpdateOutcome {
        guard let url = loadedURL else {
            EngineLog.emitLazy("[AetherEngine] AE#792: request headers not updated, no active session", category: .engine); return .noActiveSession
        }
        setLoadedHTTPHeaders(headers); sessionRequestHeaders.replace(headers)
        let outcome = RequestHeaderUpdateOutcome.forSession(
            isCustomSource: isCustomSource && (customReader as? HLSLiveIngestReader)?.followsSessionHeaders != true,
            isDiscImage: !isCustomSource && (Demuxer.isDiscImageURL(url) || DASHSourceOpener.isKnownManifest(url)),
            route: videoRoute, audioRequestsOwnedByAVFoundation: audioSessionRequestsOwnedByAVFoundation)
        EngineLog.emitLazy("[AetherEngine] AE#792: request headers replaced (\(headers.keys.sorted().joined(separator: ", "))): "
            + (outcome == .appliedToLiveRequests ? "live, the next source request carries them" : "installed for the next rebuild, this session's requests are fixed at load"), category: .engine)
        return outcome
    }

    nonisolated static func reclassifiedForCredentialRefusal(_ info: PlaybackErrorInfo, refusal: RequestHeaderStore.CredentialRefusal?) -> PlaybackErrorInfo {
        guard info.kind == .softwarePipelineFailed, let refusal else { return info }
        return PlaybackErrorInfo(kind: .sourceRefused, message: "Source refused the session's credentials (HTTP \(refusal.status))", underlyingCode: refusal.status)
    }
}

/// What `updateRequestHeaders(_:)` did (AE#792).
public enum RequestHeaderUpdateOutcome: Sendable, Equatable {
    case appliedToLiveRequests, installedForNextRebuild, noActiveSession

    static func forSession(isCustomSource: Bool, isDiscImage: Bool, route: VideoRoute, audioRequestsOwnedByAVFoundation: Bool) -> RequestHeaderUpdateOutcome {
        if isCustomSource || isDiscImage { return .installedForNextRebuild }
        switch route {
        case .remoteBypass: return .installedForNextRebuild
        case .audio: return audioRequestsOwnedByAVFoundation ? .installedForNextRebuild : .appliedToLiveRequests
        case .none, .loopback, .software: return .appliedToLiveRequests
        }
    }
}

// MARK: - Native Audio Menu (AE#1049) & Audible Readback (AE#458)

extension AetherEngine {
    func audioMenuChoicesForSession() -> [AudioRenditionChoice] {
        guard loadedOptions.nativeAudioTrackMenu, !(isCustomSource && !customSourceIsSeekable),
              !Self.audioSwitchNeedsFreshLoad(isLive: isLive, sequentialOrigin: loadedOptions.sequentialOrigin),
              audioTracks.count > 1 else { return [] }
        return Self.audioMenuChoices(for: audioTracks)
    }

    nonisolated static func audioMenuChoices(for tracks: [TrackInfo]) -> [AudioRenditionChoice] {
        VideoSegmentProvider.uniquelyNamed(tracks.enumerated().map { i, track -> AudioRenditionChoice in
            let bare = track.language.flatMap { Locale.current.localizedString(forIdentifier: $0) }
            var name = nativeSubtitleRenditionBaseName(language: track.language, title: track.sourceTitle) ?? "Audio \(i + 1)"
            let repeats = track.language.map { lang -> Bool in tracks.filter { languageMatches($0.language, lang) }.count > 1 } ?? false
            if repeats, let bare, name == bare { name = "\(bare) (Track \(i + 1))" }
            return AudioRenditionChoice(trackID: track.id, language: track.language, name: name, channels: track.channels)
        })
    }

    nonisolated static func audioMenuTrackID(selectedName: String?, selectedLanguage: String?, rankInLanguage: Int, declared: [AudioRenditionChoice]) -> Int? {
        if let selectedName, let exact = declared.first(where: { $0.name == selectedName }) { return exact.trackID }
        guard let selectedLanguage else { return nil }
        let sameLanguage = declared.filter { languageMatches($0.language, selectedLanguage) }
        return rankInLanguage < sameLanguage.count ? sameLanguage[rankInLanguage].trackID : nil
    }

    func armAudioMenuPicks(host: NativeAVPlayerHost) {
        cancelAudioMenuPicks()
        guard let session = nativeVideoSession, let provider = session.provider, let item = host.avPlayer.currentItem else { return }
        let alternates = provider.masterAudioAlternates
        guard !alternates.isEmpty, let primary = provider.masterAudioRendition else { return }
        let servedID = Int(session.activeAudioSourceStreamIndex), primaryName = primary.name
        let declared = [AudioRenditionChoice(trackID: servedID, language: primary.language, name: primaryName, channels: 0)] + alternates
        EngineLog.emitLazy("[AetherEngine] AE#1049 audio menu: served=\(servedID) alternates=\(alternates.map { "\($0.trackID):\($0.name)" })", category: .session)
        whenNativeHostReady(host, tag: "audioMenu", item: item) { [weak self] in
            guard let self else { return }
            self.audioMenuPickTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, self.currentAVPlayer?.currentItem === item,
                      let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                      !Task.isCancelled, self.currentAVPlayer?.currentItem === item else { return }
                var servedOption: AVMediaSelectionOption? = nil
                for option in group.options where await Self.renditionName(of: option) == primaryName { servedOption = option; break }
                guard !Task.isCancelled, self.currentAVPlayer?.currentItem === item else { return }
                if let served = servedOption, item.currentMediaSelection.selectedMediaOption(in: group) != served {
                    EngineLog.emitLazy("[AetherEngine] AE#1049 audio menu: item came up on \"\(item.currentMediaSelection.selectedMediaOption(in: group)?.displayName ?? "nil")\", selecting the served \"\(primaryName)\"", category: .session)
                    item.select(served, in: group)
                }
                let itemBox = UncheckedSendable(item)
                self.audioMenuPickObserver = NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        let observed = itemBox.value
                        self?.audioMenuPickTask?.cancel()
                        self?.audioMenuPickTask = Task { @MainActor [weak self] in await self?.answerAudioMenuPick(item: observed, servedID: servedID, declared: declared) }
                    }
                }
            }
        }
    }

    private func answerAudioMenuPick(item: AVPlayerItem, servedID: Int, declared: [AudioRenditionChoice]) async {
        guard currentAVPlayer?.currentItem === item, let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
              !Task.isCancelled, currentAVPlayer?.currentItem === item,
              let selected = item.currentMediaSelection.selectedMediaOption(in: group) else { return }
        let selectedName = await Self.renditionName(of: selected)
        guard !Task.isCancelled, currentAVPlayer?.currentItem === item, item.currentMediaSelection.selectedMediaOption(in: group) == selected else { return }
        let language = selected.extendedLanguageTag
        let rank = group.options.prefix { $0 != selected }.filter { Self.languageMatches($0.extendedLanguageTag, language ?? "") }.count
        guard let trackID = Self.audioMenuTrackID(selectedName: selectedName, selectedLanguage: language, rankInLanguage: rank, declared: declared) else {
            EngineLog.emitLazy("[AetherEngine] AE#1049 audio menu: pick \"\(selected.displayName)\" lang=\(language ?? "nil") matches no declared track, ignored", category: .session); return
        }
        guard trackID != servedID else { return }
        EngineLog.emitLazy("[AetherEngine] AE#1049 audio menu: viewer picked \"\(selected.displayName)\", switching to stream \(trackID)", category: .session)
        selectAudioTrack(index: trackID)
    }

    nonisolated static func renditionName(of option: AVMediaSelectionOption) async -> String? {
        guard let title = option.commonMetadata.first(where: { $0.commonKey == .commonKeyTitle }) else { return nil }
        return try? await title.load(.stringValue)
    }

    func cancelAudioMenuPicks() {
        if let host = nativeHost { cancelNativeHostReadyWaiter(host, tag: "audioMenu") }
        if let observer = audioMenuPickObserver { NotificationCenter.default.removeObserver(observer) }
        audioMenuPickObserver = nil; audioMenuPickTask?.cancel(); audioMenuPickTask = nil
    }

    func logAudibleReadback(host: NativeAVPlayerHost) {
        cancelNativeHostReadyWaiter(host, tag: "audibleReadback"); audibleReadbackTask?.cancel()
        guard let item = host.avPlayer.currentItem else { return }
        let servingMaster = nativeVideoSession?.servingMasterPlaylist ?? false
        let rendition = nativeVideoSession?.provider?.masterAudioRendition
        let served = rendition?.language, declaredUntagged = rendition != nil && served == nil
        whenNativeHostReady(host, tag: "audibleReadback", item: item) { [weak self] in
            guard let self else { return }
            self.audibleReadbackTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self, self.currentAVPlayer?.currentItem === item else { return }
                let group = try? await item.asset.loadMediaSelectionGroup(for: .audible)
                guard !Task.isCancelled, self.currentAVPlayer?.currentItem === item else { return }
                let options = (group?.options ?? []).map { AudibleSelectionReadback.Option(displayName: $0.displayName, languageTag: $0.extendedLanguageTag) }
                let selected = group.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
                    .map { AudibleSelectionReadback.Option(displayName: $0.displayName, languageTag: $0.extendedLanguageTag) }
                EngineLog.emitLazy(AudibleSelectionReadback.line(served: served, declaredUntagged: declaredUntagged, servingMaster: servingMaster,
                                                             groupPresent: group != nil, options: options, selected: selected), category: .session)
            }
        }
    }
}
