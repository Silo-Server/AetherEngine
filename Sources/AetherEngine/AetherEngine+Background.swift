import AVFoundation
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Session selection parked across a paused-background teardown for the foreground reload to claim (#357).
struct BackgroundTeardownSelection: Sendable, Equatable {
    var subtitles = SubtitleSessionCarryover()
    var audioTrackIndex: Int?
    var discTitleID: Int?
    var requiresDeinterlaceWarmup: Bool?
    var inverseTelecine: Bool?
}

extension AetherEngine {

    // MARK: - App Lifecycle

    func setupLifecycleObservers() {
        #if os(iOS) || os(tvOS)
        func observe(_ name: Notification.Name, object: Any? = nil, _ block: @escaping @Sendable (Notification) -> Void) {
            retainLifecycleObserver(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main, using: block))
        }

        observe(UIApplication.didEnterBackgroundNotification) { [weak self] _ in
            DeinterlaceFilter.appInBackground = true
            Task { @MainActor in
                guard let self else { return }
                self.noteDidEnterBackground()
                await self.runBackgroundDecision(.enteredBackground)
            }
        }
        observe(UIApplication.didBecomeActiveNotification) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                #if os(iOS)
                self.cancelBackgroundGraceWindow()
                self.softwareHost?.exitBackgroundAudioOnly()
                #endif
                // AE#588: only a real return from background forgets a latched HDR master refusal.
                let returnedFromBackground = self.isBackgrounded
                self.isBackgrounded = false
                if returnedFromBackground { Self.clearPanelRefusalOnForegroundReturn() }
                self.backgroundActionOwed = false
                self.noteVideoPresentationToHost()
                DeinterlaceFilter.appInBackground = false
            }
        }
        #if os(iOS)
        observe(UIApplication.willEnterForegroundNotification) { [weak self] _ in
            DeinterlaceFilter.appInBackground = false
            Task { @MainActor in self?.restoreServerAfterSuspension() }
        }
        #endif
        for name in [AVAudioSession.mediaServicesWereResetNotification, AVAudioSession.mediaServicesWereLostNotification] {
            observe(name) { [weak self] note in
                let lost = note.name == AVAudioSession.mediaServicesWereLostNotification
                Task { @MainActor in self?.noteMediaServicesReset(lost: lost) }
            }
        }
        AudioRouteDescription.changeLogger
        installRouteRemovalObserver()
        installChannelCountChangeObserver()
        #if os(iOS)
        observe(AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance()) { [weak self] _ in
            Task { @MainActor in
                self?.recomputeAirPlayPictureStaysLocal()
                self?.recheckInterlaceRouteForAirPlayReceiver()
            }
        }
        #endif
        observe(AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance()) { [weak self] note in
            let info = note.userInfo ?? [:]
            let began = (info[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began
            let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            #if os(iOS)
            let reason = (info[AVAudioSessionInterruptionReasonKey] as? UInt).map(String.init) ?? "n/a"
            #else
            let reason = "n/a"
            #endif
            Task { @MainActor in
                await self?.handleAudioSessionInterruption(began: began, optionsRaw: optionsRaw, reason: reason)
            }
        }
        #endif
    }

    #if os(iOS) || os(tvOS)
    private func handleAudioSessionInterruption(began: Bool, optionsRaw: UInt, reason: String) async {
        let session = AVAudioSession.sharedInstance()
        if began {
            let intent = nativeHost?.transportIntentIsPlaying ?? (state == .playing)
            let stateEligible: Bool
            switch state {
            case .idle, .error: stateEligible = false
            default: stateEligible = true
            }
            resumeAfterInterruption = intent && stateEligible
            if stateEligible { noteAudioInterruptionBegan() }
            EngineLog.emitLazy("[AetherEngine] AVAudioSession interruption BEGAN reason=\(reason) resumeArmed=\(resumeAfterInterruption) otherAudio=\(session.isOtherAudioPlaying) silenceHint=\(session.secondaryAudioShouldBeSilencedHint)", category: .engine)
            return
        }
        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
        #if os(iOS)
        let backgroundSafe = Self.interruptionResumeIsBackgroundSafe(
            isBackgrounded: isBackgrounded, isAudioBackend: audioAVPlayerActive || audioHost != nil,
            backgroundPlaybackEnabled: backgroundPlaybackEnabled, hasSoftwareHost: softwareHost != nil,
            nativeSessionKeptForAudio: nativeSessionKeptForBackgroundAudio)
        #else
        let backgroundSafe = true
        #endif
        let deferredPlay = noteAudioInterruptionEnded()
        let firing = Self.interruptionEndShouldPlay(
            armed: resumeAfterInterruption, shouldResume: shouldResume,
            deferredPlay: deferredPlay, backgroundSafe: backgroundSafe)
        let pausesBefore = userPauseCount, loadBefore = loadGeneration
        EngineLog.emitLazy("[AetherEngine] AVAudioSession interruption ENDED shouldResume=\(shouldResume) otherAudio=\(session.isOtherAudioPlaying) resumeArmed=\(resumeAfterInterruption) autoResume=\(firing) deferredPlay=\(deferredPlay)", category: .engine)
        guard firing else { return }
        resumeAfterInterruption = false
        if softwareHost != nil || audioHost != nil {
            EngineLog.emitLazy("[AetherEngine] AE#549: reactivating the renderer audio session before the resume", category: .engine)
            await activateRendererAudioSession()
        } else if nativeHost != nil {
            await activateNativeAudioSession("interruption ended, before the resume")
        }
        guard userPauseCount == pausesBefore, loadGeneration == loadBefore else { return }
        play()
    }
    #endif

    // MARK: - Background teardown selection (#357)

    func captureBackgroundTeardownSelection() {
        backgroundTeardownSelection = liveSelection(over: backgroundTeardownSelection)
    }

    func consumeReloadSelection() -> BackgroundTeardownSelection {
        let parked = backgroundTeardownSelection
        backgroundTeardownSelection = nil
        return liveSelection(over: parked)
    }

    private func liveSelection(over parked: BackgroundTeardownSelection?) -> BackgroundTeardownSelection {
        BackgroundTeardownSelection(
            subtitles: Self.mergedSubtitleCarryover(live: captureSubtitleSessionCarryover(), snapshot: parked?.subtitles),
            audioTrackIndex: pendingAudioSelection ?? audioSwitchInFlight ?? activeAudioTrackIndex ?? parked?.audioTrackIndex,
            discTitleID: activeDiscTitleID ?? parked?.discTitleID,
            requiresDeinterlaceWarmup: playbackBackend != .none ? lastRequiresDeinterlaceWarmup : parked?.requiresDeinterlaceWarmup,
            inverseTelecine: playbackBackend != .none ? lastInverseTelecine : parked?.inverseTelecine)
    }

    nonisolated static func mergedSubtitleCarryover(
        live: SubtitleSessionCarryover, snapshot: SubtitleSessionCarryover?
    ) -> SubtitleSessionCarryover {
        guard let snapshot else { return live }
        var merged = live
        merged.hostExplicitSubtitleAction = live.hostExplicitSubtitleAction || snapshot.hostExplicitSubtitleAction
        merged.nextExternalOrdinal = max(live.nextExternalOrdinal, snapshot.nextExternalOrdinal)
        if live.activeSubtitleTrackIndex == nil, live.primarySidecarURL == nil {
            merged.activeSubtitleTrackIndex = snapshot.activeSubtitleTrackIndex
            merged.primarySidecarURL = snapshot.primarySidecarURL
            merged.primarySidecarHeaders = snapshot.primarySidecarHeaders
            merged.nativeReapplyOrdinal = snapshot.nativeReapplyOrdinal
            merged.reapplyOrdinalMatchesActiveTrack = snapshot.reapplyOrdinalMatchesActiveTrack
        }
        if live.secondaryTrackIndex == nil, live.secondarySidecarURL == nil {
            merged.secondaryTrackIndex = snapshot.secondaryTrackIndex
            merged.secondarySidecarURL = snapshot.secondarySidecarURL
            merged.secondarySidecarHeaders = snapshot.secondarySidecarHeaders
        }
        return merged
    }

    // MARK: - Owed background decision (audit CORE-2, LIF-101, LIF-R201)

    nonisolated static func backgroundDecisionSettles(state: PlaybackState, loadInFlight: Bool) -> Bool {
        !loadInFlight && !backgroundActionIsOwed(state: state)
    }

    var backgroundDecisionMustWait: Bool { !Self.backgroundDecisionSettles(state: state, loadInFlight: loadInFlight) }
    var loadInFlight: Bool { loadInFlightGeneration == loadGeneration }

    func awaitLoadInFlightSettled(pick: String) async {
        guard loadInFlight else { return }
        let generation = loadGeneration
        EngineLog.emitLazy("[AetherEngine] \(pick) waits for the load in flight to settle its route before it rebuilds (#1061)", category: .engine)
        while loadInFlightGeneration == generation, loadGeneration == generation, !Task.isCancelled {
            await withCheckedContinuation { loadSettleWaiters.append($0) }
        }
    }

    func resumeLoadSettleWaiters() {
        guard !loadSettleWaiters.isEmpty else { return }
        let waiters = loadSettleWaiters
        loadSettleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func beginLoadInFlight(_ generation: UInt64) {
        loadInFlightGeneration = generation
        if isBackgrounded { backgroundActionOwed = true }
    }

    func endLoadInFlight(_ generation: UInt64) {
        guard loadInFlightGeneration == generation else { return }
        loadInFlightGeneration = nil
        settlePlayRequestedDuringLoad()
        settleOwedBackgroundAction()
        settleOwedUpscaleNativeReturn()
    }

    func settlePlayRequestedDuringLoad() {
        guard playRequestedDuringLoad else { return }
        playRequestedDuringLoad = false
        guard Self.heldPlayIsOwedAtLoadExit(autostarted: Self.loadPerformsAutostart(loadedOptions), state: state) else { return }
        EngineLog.emitLazy("[AetherEngine] play() held during the load is given at its exit (AE#1117)", category: .engine)
        play()
    }

    func noteDidEnterBackground() {
        isBackgrounded = true
        backgroundActionOwed = backgroundDecisionMustWait
        noteVideoPresentationToHost()
    }

    func noteVideoPresentationToHost() {
        softwareHost?.noteAppInBackground(isBackgrounded && !pictureInPictureActive)
    }

    func settleBackgroundDecisionAfterPictureInPictureClosed() {
        requestBackgroundDecision(.pictureInPictureClosed)
    }

    func settleOwedBackgroundAction() {
        guard backgroundActionOwed, !backgroundDecisionMustWait else { return }
        backgroundActionOwed = false
        guard isBackgrounded, state == .playing || state == .paused else { return }
        EngineLog.emitLazy("[AetherEngine] background: an owed decision settled (state=\(state)); applying the background policy now (audit CORE-2)", category: .engine)
        Task { @MainActor [weak self] in await self?.runBackgroundDecision(.owedDecisionSettled) }
    }

    enum BackgroundTrigger: Equatable, Sendable {
        case enteredBackground, owedDecisionSettled, paused, pictureInPictureClosed
        case graceWindowExpired, graceAssertionReclaimed
    }

    struct BackgroundDecisionInputs: Equatable, Sendable {
        var isTV = false
        var isBackgrounded = true
        var loadInFlight = false
        var state: PlaybackState = .playing
        var pipelineReleased = false
        var isAudioBackend = false
        var hasSoftwareHost = false
        var softwareHostHasAudio = false
        var pipActive = false
        var backgroundPlaybackEnabled = true
        var retainsPausedVideoPipeline = false
        var graceSeconds: Double = 15
    }

    enum BackgroundDecision: Equatable, Sendable { case none, owe, step(BackgroundStep) }

    nonisolated static func backgroundKeepsVideoAlive(_ i: BackgroundDecisionInputs) -> Bool {
        i.isTV
            ? shouldKeepVideoAliveTV(enabled: i.backgroundPlaybackEnabled, pipActive: i.pipActive)
            : shouldKeepVideoAlive(enabled: i.backgroundPlaybackEnabled, pipActive: i.pipActive, state: i.state)
    }

    nonisolated static func backgroundDecision(_ i: BackgroundDecisionInputs, trigger: BackgroundTrigger) -> BackgroundDecision {
        guard i.isBackgrounded else { return .none }
        if trigger != .graceAssertionReclaimed,
           !backgroundDecisionSettles(state: i.state, loadInFlight: i.loadInFlight) { return .owe }
        if i.pipelineReleased { return .none }
        let action = backgroundAction(
            isAudioBackend: i.isAudioBackend, hasSoftwareHost: i.hasSoftwareHost,
            softwareHostHasAudio: i.softwareHostHasAudio, keepVideoAlive: backgroundKeepsVideoAlive(i),
            pipActive: i.pipActive, state: i.state, retainPausedVideoPipeline: i.retainsPausedVideoPipeline)
        switch trigger {
        case .graceWindowExpired, .graceAssertionReclaimed: return .step(.perform(action))
        default:
            return .step(backgroundStep(action: action, state: i.state, supportsGraceWindow: !i.isTV, graceSeconds: i.graceSeconds))
        }
    }

    var backgroundDecisionInputs: BackgroundDecisionInputs {
        #if os(tvOS)
        let isTV = true
        #else
        let isTV = false
        #endif
        return BackgroundDecisionInputs(
            isTV: isTV, isBackgrounded: isBackgrounded, loadInFlight: loadInFlight, state: state,
            pipelineReleased: backgroundTeardownSelection != nil,
            isAudioBackend: audioAVPlayerActive || audioHost != nil,
            hasSoftwareHost: softwareHost != nil, softwareHostHasAudio: softwareHost?.deliversAudio == true,
            pipActive: pictureInPictureActive, backgroundPlaybackEnabled: backgroundPlaybackEnabled,
            retainsPausedVideoPipeline: retainsVideoPipelineWhenBackgrounded, graceSeconds: backgroundTeardownGraceSeconds)
    }

    nonisolated static func stateChangeRequestsBackgroundDecision(from: PlaybackState, to: PlaybackState) -> Bool {
        from == .playing && to == .paused
    }

    nonisolated static func interruptionResumeIsBackgroundSafe(
        isBackgrounded: Bool, isAudioBackend: Bool, backgroundPlaybackEnabled: Bool, hasSoftwareHost: Bool,
        nativeSessionKeptForAudio: Bool
    ) -> Bool {
        !isBackgrounded || isAudioBackend || (backgroundPlaybackEnabled && (hasSoftwareHost || nativeSessionKeptForAudio))
    }

    var nativeSessionKeptForBackgroundAudio: Bool {
        playbackBackend == .native && nativeHost != nil && backgroundTeardownSelection == nil && backgroundPlaybackEnabled
    }

    func requestBackgroundDecision(_ trigger: BackgroundTrigger) {
        guard isBackgrounded else { return }
        if backgroundDecisionMustWait { backgroundActionOwed = true; return }
        Task { @MainActor [weak self] in await self?.runBackgroundDecision(trigger) }
    }

    func runBackgroundDecision(_ trigger: BackgroundTrigger) async {
        let inputs = backgroundDecisionInputs
        let decision = Self.backgroundDecision(inputs, trigger: trigger)
        backgroundDecisionObserverForTesting?(trigger, decision)
        switch decision {
        case .none: return
        case .owe: backgroundActionOwed = true
        case .step(let step):
            if let policy = backgroundPolicyForTesting { await policy(self); return }
            #if os(iOS) || os(tvOS)
            await performBackgroundStep(step, trigger: trigger, inputs: inputs)
            #endif
        }
    }

    private func performSynchronousVideoTeardown() {
        captureBackgroundTeardownSelection()
        stopInternal(resetDisplayCriteria: false, keepNativeHost: true, keepCustomReader: true)
        closeLiveIngestForBackground()
        releaseSubtitleProxyForBackground()
        state = .paused
    }

    func releaseVideoPipelineForBackground() {
        EngineLog.emitLazy("[AetherEngine] #597 background teardown: releasing the video pipeline (backend=\(playbackBackend), state=\(state))", category: .engine)
        let teardownStart = DispatchTime.now()
        performSynchronousVideoTeardown()
        let teardownMs = Double(DispatchTime.now().uptimeNanoseconds - teardownStart.uptimeNanoseconds) / 1_000_000
        EngineLog.emitLazy("[AetherEngine] #597 background teardown done in \(String(format: "%.0f", teardownMs))ms; the audio session and the native host shell stay", category: .engine)
    }

    private func closeLiveIngestForBackground() {
        (customReader as? LiveIngestSourceInfo)?.companionAudioReader?.close()
        (customReader as? HLSLiveIngestReader)?.invalidateTransport()
    }

    private func releaseSubtitleProxyForBackground() {
        guard Self.shouldReleaseSubtitleProxyForBackground(
            hasProxy: remoteHLSSubtitleProxy != nil, isCustomSource: isCustomSource) else { return }
        remoteHLSSubtitleProxy?.tearDown()
        remoteHLSSubtitleProxy = nil
        injectedSubtitleRenditionNames = [:]
        detachRemoteHLSCueClock()
        detachTimelineGapObserver()
        EngineLog.emitLazy("[AetherEngine] #597 background teardown: remote-HLS subtitle proxy released", category: .engine)
    }

    #if os(iOS) || os(tvOS)
    private func performBackgroundStep(_ step: BackgroundStep, trigger: BackgroundTrigger, inputs: BackgroundDecisionInputs) async {
        switch step {
        case .perform(.doNothing):
            if trigger == .graceWindowExpired {
                EngineLog.emitLazy("[AetherEngine] background grace window expired, session now kept alive (#127)", category: .engine)
            }
        case .perform(.enterSoftwareAudioOnly):
            softwareHost?.enterBackgroundAudioOnly()
        case .perform(.teardownVideo):
            if trigger == .graceWindowExpired {
                EngineLog.emitLazy("[AetherEngine] background grace window expired, tearing down paused pipeline (#127)", category: .engine)
            } else if inputs.hasSoftwareHost && Self.backgroundKeepsVideoAlive(inputs) {
                EngineLog.emitLazy("[AetherEngine] AE#739 the software host renders no audio, releasing it instead of entering background audio-only", category: .engine)
            }
            await teardownVideoForBackground()
        case .deferTeardown(let seconds):
            #if os(iOS)
            scheduleBackgroundGraceTeardown(afterSeconds: seconds)
            #endif
        }
    }

    func teardownVideoForBackground() async {
        let app = UIApplication.shared
        let bgTask = app.beginBackgroundTask(withName: "AetherEngine.bgVideoTeardown")
        releaseVideoPipelineForBackground()
        try? await Task.sleep(nanoseconds: 3_500_000_000)
        if bgTask != .invalid { app.endBackgroundTask(bgTask) }
    }

    #if os(iOS)
    func scheduleBackgroundGraceTeardown(afterSeconds seconds: Double) {
        guard backgroundGraceTask == nil else { return }
        let app = UIApplication.shared
        let identity = GraceAssertionIdentity()
        let assertion = app.beginBackgroundTask(withName: "AetherEngine.bgGraceWindow") { [weak self] in
            MainActor.assumeIsolated { self?.expireBackgroundGraceNow(identity.value) }
        }
        identity.value = assertion
        guard assertion != .invalid else {
            Task { @MainActor in await self.teardownVideoForBackground() }
            return
        }
        backgroundGraceAssertion = assertion
        let window = min(max(0, seconds), 60)
        EngineLog.emitLazy("[AetherEngine] background grace window armed (\(String(format: "%.0f", window))s) before paused teardown (#127)", category: .engine)
        backgroundGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await self.fireBackgroundGraceTeardown(assertion)
        }
    }

    @MainActor
    private final class GraceAssertionIdentity { var value: UIBackgroundTaskIdentifier = .invalid }

    private func fireBackgroundGraceTeardown(_ assertion: UIBackgroundTaskIdentifier) async {
        backgroundGraceTask = nil
        await runBackgroundDecision(.graceWindowExpired)
        endBackgroundGraceAssertion(assertion)
    }

    private func expireBackgroundGraceNow(_ assertion: UIBackgroundTaskIdentifier) {
        guard backgroundGraceAssertion == assertion, assertion != .invalid else { return }
        backgroundGraceTask?.cancel()
        backgroundGraceTask = nil
        if Self.backgroundDecision(backgroundDecisionInputs, trigger: .graceAssertionReclaimed) == .step(.perform(.teardownVideo)) {
            EngineLog.emitLazy("[AetherEngine] background grace assertion expired early, synchronous teardown (#127)", category: .engine)
            performSynchronousVideoTeardown()
        }
        endBackgroundGraceAssertion(assertion)
    }

    private func cancelBackgroundGraceWindow() {
        guard backgroundGraceTask != nil || backgroundGraceAssertion != .invalid else { return }
        backgroundGraceTask?.cancel()
        backgroundGraceTask = nil
        endBackgroundGraceAssertion(backgroundGraceAssertion)
        EngineLog.emitLazy("[AetherEngine] background grace window cancelled, session survives the app switch (#127)", category: .engine)
    }

    private func endBackgroundGraceAssertion(_ assertion: UIBackgroundTaskIdentifier) {
        guard assertion != .invalid, backgroundGraceAssertion == assertion else { return }
        UIApplication.shared.endBackgroundTask(assertion)
        backgroundGraceAssertion = .invalid
    }
    #endif
    #endif

    @MainActor
    func restoreServerAfterSuspension() {
        guard playbackBackend == .native, let session = nativeVideoSession, loadedURL != nil else { return }
        guard !session.ensureServerListening() else { return }
        EngineLog.emitLazy("[AetherEngine] the session's server lost its port in the suspension; reloading", category: .engine)
        Task { try? await reloadAtCurrentPosition() }
    }
}

#if DEBUG
extension AetherEngine {
    /// Enter or leave SW-path background-audio-only mode for CLI harness testing.
    @MainActor
    public func setSoftwareBackgroundAudioOnlyForTesting(_ on: Bool) {
        if on { softwareHost?.enterBackgroundAudioOnly() } else { softwareHost?.exitBackgroundAudioOnly() }
    }

    /// Invalidate the SW host's VideoToolbox session for testing (AE#739).
    @MainActor
    public func invalidateSoftwareVideoSessionForTesting() -> Bool {
        softwareHost?.invalidateVideoSessionForTesting() ?? false
    }

    /// Video frames enqueued by the SW host, or nil when inactive.
    @MainActor
    public var softwareVideoFramesEnqueuedForTesting: Int? { softwareHost?.framesEnqueued }
}
#endif
