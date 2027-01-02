import AVFoundation
import Combine
import Foundation
import os
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

// MARK: - Host Delegate Binding

/// Per-host delegate state for `NativeAVPlayerHost` and `SoftwarePlaybackHost`. Cleared synchronously
/// on `@MainActor` when `stopInternal()` empties `nativeCancellables` / `softwareCancellables`.
@MainActor
fileprivate final class HostDelegateBinding {
    enum Mode { case remoteHLS(url: URL, options: LoadOptions), nativeLoopback, software }
    let mode: Mode
    let generation: UInt64
    let settlePausedAtReadiness: Bool
    var lastDetectedVideoFormat: VideoFormat? = nil
    var didRerouteCarriage = false
    var didRerouteOrigin = false
    var didReleaseHeldFills = false
    var canReleaseHeldFills = false
    var defersReadyUntilWarmup = false
    var deferredReady = false
    private var active = true
    private var readyWaiters: [String: (item: AVPlayerItem, action: @MainActor () -> Void)] = [:]

    init(mode: Mode, generation: UInt64, settlePausedAtReadiness: Bool) {
        self.mode = mode; self.generation = generation; self.settlePausedAtReadiness = settlePausedAtReadiness
    }
    var isActive: Bool { active }
    func invalidate() { active = false; deferredReady = false; readyWaiters.removeAll() }
    func setReadyWaiter(tag: String, item: AVPlayerItem, action: @escaping @MainActor () -> Void) { readyWaiters[tag] = (item, action) }
    func removeReadyWaiter(tag: String) { readyWaiters.removeValue(forKey: tag) }
    func drainReadyWaiters(for currentItem: AVPlayerItem?) {
        guard !readyWaiters.isEmpty else { return }
        let waiters = readyWaiters; readyWaiters.removeAll()
        for (_, waiter) in waiters where waiter.item === currentItem { waiter.action() }
    }
}

fileprivate final class WeakObjectBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

fileprivate enum HostDelegateBindings {
    private struct Entry { let id: ObjectIdentifier; let binding: HostDelegateBinding }
    private static let table = OSAllocatedUnfairLock(uncheckedState: [ObjectIdentifier: Entry]())
    static func set(_ binding: HostDelegateBinding, for hostID: ObjectIdentifier) -> ObjectIdentifier {
        let id = ObjectIdentifier(binding); table.withLockUnchecked { $0[hostID] = Entry(id: id, binding: binding) }; return id
    }
    @MainActor static func binding(for hostID: ObjectIdentifier) -> HostDelegateBinding? { table.withLockUnchecked { $0[hostID]?.binding } }
    static func remove(for hostID: ObjectIdentifier, matching id: ObjectIdentifier) {
        table.withLockUnchecked { if $0[hostID]?.id == id { $0.removeValue(forKey: hostID) } }
    }
}

// MARK: - PlaybackHostDelegate

extension AetherEngine: PlaybackHostDelegate {
    private func activeBinding(for host: AnyObject) -> HostDelegateBinding? {
        guard let binding = HostDelegateBindings.binding(for: ObjectIdentifier(host)), binding.isActive else { return nil }
        switch binding.mode {
        case .remoteHLS, .nativeLoopback: return nativeHost === host ? binding : nil
        case .software: return softwareHost === host ? binding : nil
        }
    }

    private nonisolated static func makeDetachCancellable<Host: AnyObject>(
        hostID: ObjectIdentifier, bindingID: ObjectIdentifier,
        hostRef: WeakObjectBox<Host>, engineRef: WeakObjectBox<AetherEngine>, bindingRef: WeakObjectBox<HostDelegateBinding>,
        getDelegate: @escaping @MainActor @Sendable (Host) -> (any PlaybackHostDelegate)?,
        setDelegate: @escaping @MainActor @Sendable (Host, (any PlaybackHostDelegate)?) -> Void
    ) -> AnyCancellable {
        AnyCancellable {
            HostDelegateBindings.remove(for: hostID, matching: bindingID)
            let detach: @MainActor @Sendable () -> Void = {
                if let h = hostRef.value, getDelegate(h) === engineRef.value { setDelegate(h, nil) }
                bindingRef.value?.invalidate()
            }
            if Thread.isMainThread { MainActor.assumeIsolated { detach() } } else { Task { @MainActor in detach() } }
        }
    }

    @discardableResult
    private func bindHostDelegate<Host: AnyObject>(
        _ host: Host, mode: HostDelegateBinding.Mode, generation: UInt64, settlePausedAtReadiness: Bool,
        cancellables: inout Set<AnyCancellable>,
        getDelegate: @escaping @MainActor @Sendable (Host) -> (any PlaybackHostDelegate)?,
        setDelegate: @escaping @MainActor @Sendable (Host, (any PlaybackHostDelegate)?) -> Void
    ) -> HostDelegateBinding {
        setDelegate(host, nil); cancellables.removeAll(); sessionPublishesVideoDisplaySignal = true; handleHostDuration(0)
        let binding = HostDelegateBinding(mode: mode, generation: generation, settlePausedAtReadiness: settlePausedAtReadiness)
        let hostID = ObjectIdentifier(host), bindingID = HostDelegateBindings.set(binding, for: hostID)
        setDelegate(host, self)
        cancellables.insert(Self.makeDetachCancellable(
            hostID: hostID, bindingID: bindingID,
            hostRef: WeakObjectBox(host), engineRef: WeakObjectBox(self), bindingRef: WeakObjectBox(binding),
            getDelegate: getDelegate, setDelegate: setDelegate))
        return binding
    }

    func whenNativeHostReady(_ host: NativeAVPlayerHost, tag: String, item: AVPlayerItem, action: @escaping @MainActor () -> Void) {
        if host.isReady { action(); return }
        if let binding = HostDelegateBindings.binding(for: ObjectIdentifier(host)), binding.isActive {
            binding.setReadyWaiter(tag: tag, item: item, action: action)
        }
    }

    func cancelNativeHostReadyWaiter(_ host: NativeAVPlayerHost, tag: String) {
        HostDelegateBindings.binding(for: ObjectIdentifier(host))?.removeReadyWaiter(tag: tag)
    }

    private func setBufferingIfChanged(_ value: Bool) { if isBuffering != value { isBuffering = value } }

    func playbackHost(_ host: AnyObject, didUpdateDuration duration: Double) { guard activeBinding(for: host) != nil else { return }; handleHostDuration(duration) }
    func playbackHost(_ host: AnyObject, didFailWith error: PlaybackErrorInfo) { guard activeBinding(for: host) != nil else { return }; handleHostFailure(error) }
    func playbackHostDidReachEnd(_ host: AnyObject) { guard activeBinding(for: host) != nil else { return }; handleHostDidReachEnd() }
    func playbackHostDidBecomeReadyForDisplay(_ host: AnyObject) { guard activeBinding(for: host) != nil else { return }; handleHostFirstFrameReadyForDisplay() }

    func playbackHost(_ host: AnyObject, didChangeReady isReady: Bool) {
        guard let binding = activeBinding(for: host) else { return }
        if binding.defersReadyUntilWarmup {
            binding.deferredReady = isReady
            if !isReady { handleHostReady(false, settlePausedAtReadiness: binding.settlePausedAtReadiness) }
            return
        }
        handleHostReady(isReady, settlePausedAtReadiness: binding.settlePausedAtReadiness)
        guard isReady else { return }
        if case .remoteHLS = binding.mode, binding.canReleaseHeldFills, !binding.didReleaseHeldFills,
           let provider = remoteHLSSubtitleProxy?.provider { binding.didReleaseHeldFills = true; provider.releaseHeldFills() }
        if let native = host as? NativeAVPlayerHost { binding.drainReadyWaiters(for: native.currentPlayerItem) }
    }

    func playbackHost(_ host: AnyObject, didChangeRebuffering isRebuffering: Bool) {
        guard let binding = activeBinding(for: host), case .software = binding.mode else { return }
        if case .error = state { return }
        setBufferingIfChanged(state == .playing && isRebuffering)
    }

    func playbackHost(_ host: AnyObject, didUpdateClock currentTime: Double, renderedTime: Double, bufferedPosition: Double?) {
        guard let binding = activeBinding(for: host) else { return }
        switch binding.mode {
        case .remoteHLS:
            guard let native = host as? NativeAVPlayerHost else { return }
            let source = max(0, renderedTime - remoteHLSItemOffset)
            renderedPositionMirror.set(renderedTime)
            let bufEnd = NativeAVPlayerHost.contiguousBufferedEnd(ranges: native.loadedVideoRanges, now: pendingRecoverySeekClockTarget ?? renderedTime)
            if !native.seekInFlight {
                nativeClockSeconds = currentTime
                clock.update(currentTime: currentTime, sourceTime: source, bufferedPosition: videoRoute == .remoteBypass ? max(currentTime, bufEnd) : nil)
                if isLive { publishLiveWindow(edgeSessionTime: native.seekableEnd) }
            } else {
                clock.update(sourceTime: source, bufferedPosition: videoRoute == .remoteBypass ? max(clock.currentTime, bufEnd) : nil)
            }
        case .nativeLoopback:
            guard let native = host as? NativeAVPlayerHost else { return }
            if !native.seekInFlight { applyNativeHostClockTick(currentTime) }
            handleNativeLoopbackRenderedTime(renderedTime)
        case .software:
            guard let sw = host as? SoftwarePlaybackHost else { return }
            let buffered = bufferedPosition ?? SoftwareBufferFrontier.bufferedPosition(
                currentTime: currentTime, liveFrontier: sw.bufferedSessionTime,
                cushion: sw.displayCushionSeconds, cachedVODFrontier: sw.cachedVODSessionTime)
            clock.update(currentTime: currentTime, sourceTime: renderedTime, bufferedPosition: buffered)
        }
    }

    func playbackHost(_ host: AnyObject, didUpdateLoadedVideoRanges ranges: [(Double, Double)]) {
        guard let binding = activeBinding(for: host), let native = host as? NativeAVPlayerHost else { return }
        switch binding.mode {
        case .remoteHLS: refreshRemoteHLSBufferedPosition(rendered: native.renderedTime, ranges: ranges); refreshRebufferProgress(nativeRanges: ranges)
        case .nativeLoopback: loopbackPlayerRangesChanged(ranges, rendered: native.renderedTime)
        case .software: break
        }
    }

    func playbackHost(_ host: AnyObject, didUpdateResidentRanges ranges: [ClosedRange<Double>]) {
        guard let binding = activeBinding(for: host), case .software = binding.mode, loadGeneration == binding.generation, !isLive else { return }
        if residentRanges != ranges { residentRanges = ranges }
    }

    func playbackHost(_ host: AnyObject, didUpdateRebufferProgress progress: RebufferProgress?) {
        guard let binding = activeBinding(for: host), case .software = binding.mode else { return }
        refreshRebufferProgress(softwareReading: .some(progress))
    }

    func playbackHost(_ host: AnyObject, didUpdateLiveEdge edgeSessionTime: Double) {
        // Software host reports session-relative edge directly; native host folds raw seekableEnd via clock ticks (AE#454).
        guard let binding = activeBinding(for: host), case .software = binding.mode else { return }
        publishLiveWindow(edgeSessionTime: edgeSessionTime)
    }

    func playbackHost(_ host: AnyObject, didUpdateVideoDisplaySize size: CGSize?) {
        guard let binding = activeBinding(for: host), case .software = binding.mode else { return }
        if softwareDisplaySize != size { softwareDisplaySize = size }
    }

    func playbackHost(_ host: AnyObject, didDetectVideoFormat format: VideoFormat, frameRate: Double?, codecName: String?) {
        guard let binding = activeBinding(for: host) else { return }
        switch binding.mode {
        case .remoteHLS(_, let options):
            sourceVideoFormat = format; videoFormat = format
            if let frameRate { sourceVideoFrameRate = frameRate }
            if let codecName { sourceVideoCodecName = codecName }
            if binding.lastDetectedVideoFormat != format { binding.lastDetectedVideoFormat = format; applyRemoteHLSDisplayCriteria(format: format, frameRate: frameRate, options: options) }
        case .nativeLoopback: applyDolbyVisionLabelUpgrade(itemFormat: format)
        case .software: break
        }
    }

    func playbackHost(_ host: AnyObject, didDetectVideoDescription description: RemoteHLSStreamDescription.Video) {
        guard let binding = activeBinding(for: host), case .remoteHLS = binding.mode else { return }
        publishRemoteHLSVideoDescription(description)
    }

    func playbackHost(_ host: AnyObject, didDetectAudioTracks readings: [RemoteHLSStreamDescription.AudioReading]) {
        guard let binding = activeBinding(for: host), case .remoteHLS = binding.mode else { return }
        let (tracks, active) = RemoteHLSStreamDescription.audioTracks(readings); audioTracks = tracks; activeAudioTrackIndex = active
    }

    func playbackHost(_ host: AnyObject, didChangeTimeControlStatus status: AVPlayer.TimeControlStatus, waitingReason: AVPlayer.WaitingReason?) {
        guard let binding = activeBinding(for: host), let native = host as? NativeAVPlayerHost else { return }
        switch binding.mode {
        case .remoteHLS: handleRemoteHLSTimeControlStatus(status, waitingReason: waitingReason)
        case .nativeLoopback: handleNativeLoopbackTimeControlStatus(status, waitingReason: waitingReason, host: native)
        case .software: break
        }
    }

    func playbackHost(_ host: AnyObject, didChangeWaitingReason reason: AVPlayer.WaitingReason?) {
        guard let reason, let binding = activeBinding(for: host), let native = host as? NativeAVPlayerHost else { return }
        switch binding.mode {
        case .remoteHLS:
            if case .error = state { return }
            if state == .idle || state == .ended { return }
            setBufferingIfChanged(state == .playing && Self.nativeWaitIsRebuffer(status: native.timeControlStatus, reason: reason))
        case .nativeLoopback:
            setBufferingIfChanged((state == .playing || state == .paused) && Self.nativeWaitIsRebuffer(status: native.timeControlStatus, reason: reason))
        case .software: break
        }
    }

    func playbackHost(_ host: AnyObject, didStall count: Int) {
        guard let binding = activeBinding(for: host), case .nativeLoopback = binding.mode, let native = host as? NativeAVPlayerHost else { return }
        handleNativeStall(count: count, host: native)
    }

    func playbackHostWasRefusedAnAddress(_ host: AnyObject) {
        if case .error = state { return }
        guard let binding = activeBinding(for: host), case .nativeLoopback = binding.mode, !isLive,
              refusedAddressGate.admit(position: renderedPositionMirror.get()) else { return }
        // The few seconds the player still holds hide most of the swap.
        EngineLog.emitLazy("[AetherEngine] a filter on this device refused a segment's address; asking for it at another", category: .engine)
        // Both watch the item that goes.
        stallReengageTask?.cancel(); stallReengageTask = nil; itemDeathConfirmTask?.cancel(); itemDeathConfirmTask = nil
        reloadStalledConsumerItem(position: renderedPositionMirror.get(), allowPausedConsumer: true)
    }

    func playbackHost(_ host: AnyObject, didRecordEndFailure count: Int) {
        guard let binding = activeBinding(for: host), case .nativeLoopback = binding.mode, let native = host as? NativeAVPlayerHost else { return }
        handleNativeEndFailure(count: count, host: native, generation: binding.generation)
    }

    func playbackHost(_ host: AnyObject, didRequestDisplayRejectionFallback rejection: DisplayRejection) {
        guard let binding = activeBinding(for: host), case .nativeLoopback = binding.mode else { return }
        let gen = binding.generation; hop(for: gen) { [weak self] in self?.fallBackToMediaPlaylist(rejection, expectedGeneration: gen) }
    }

    func playbackHost(_ host: AnyObject, didRequestSoftwarePathEscalation request: SoftwarePathEscalation.Request) {
        guard let binding = activeBinding(for: host) else { return }
        switch binding.mode {
        case .remoteHLS, .nativeLoopback:
            let gen = binding.generation; hop(for: gen) { [weak self] in await self?.escalateToSoftwarePath(request, expectedGeneration: gen) }
        case .software: break
        }
    }

    func playbackHost(_ host: AnyObject, didRequestStereoRefusalFallback message: String) {
        guard let binding = activeBinding(for: host), case .nativeLoopback = binding.mode else { return }
        let gen = binding.generation; hop(for: gen) { [weak self] in await self?.fallBackToTwoDimensional(message, expectedGeneration: gen) }
    }

    func playbackHostDidRejectRemoteHLSVideoCarriage(_ host: AnyObject) {
        guard let binding = activeBinding(for: host), case .remoteHLS(let url, _) = binding.mode, !binding.didRerouteCarriage else { return }
        binding.didRerouteCarriage = true; let gen = binding.generation
        Task { @MainActor [weak self] in await self?.rerouteRemoteHLSOntoLiveIngest(url: url, expectedGeneration: gen) }
    }

    func playbackHostDidRefuseRemoteHLSOrigin(_ host: AnyObject) {
        guard let binding = activeBinding(for: host), case .remoteHLS(let url, _) = binding.mode, !binding.didRerouteOrigin else { return }
        binding.didRerouteOrigin = true; let gen = binding.generation
        Task { @MainActor [weak self] in await self?.rerouteRemoteHLSOntoLiveIngest(url: url, expectedGeneration: gen, rememberVerdict: false, evidence: "origin refusal") }
    }

    func playbackHost(_ host: AnyObject, didRequestLiveResumeCatchUp targetSeconds: Double) {
        guard let binding = activeBinding(for: host), case .software = binding.mode else { return }
        let gen = binding.generation; hop(for: gen) { [weak self] in await self?.seek(to: targetSeconds, origin: .liveRejoin) }
    }
}

// MARK: - Open Profiles, Damaged Stretches & Common Host Handlers

extension AetherEngine {
    nonisolated static func softwareReloadAudioIndex(hostIndex: Int32, requested: Int32?) -> Int? { hostIndex >= 0 ? Int(hostIndex) : requested.map { Int($0) } }
    nonisolated static func basePlaybackOpenProfile(isLive: Bool, isHLSAudioOnly: Bool) -> DemuxerOpenProfile { isLive ? (isHLSAudioOnly ? .liveHLSAudioIngest : .livePlayback) : .playback }

    func playbackOpenProfile(options: LoadOptions, reader: IOReader? = nil) -> DemuxerOpenProfile {
        let profile = Self.basePlaybackOpenProfile(isLive: options.isLive, isHLSAudioOnly: options.audioOnly && (reader ?? customReader) is HLSLiveIngestReader)
        return profile.withProbeBudget(probesize: options.probesize, maxAnalyzeDuration: options.maxAnalyzeDuration)
            .withSequentialOrigin(options.sequentialOrigin, declaredDuration: options.declaredDurationSeconds)
            .withHeldSourceConnection(options.heldSourceConnection).skippingAttachments(!attachmentReadPlan.readsAtOpen)
            .withSourceOpenPolicy(options.sourceOpenPolicy).withDetourBlockCap(options.detourBlockBudgetSeconds)
            .withTailPrefetchBytes(options.trailingIndexPrefetchBytes).withSourceIdentity(options.sourceIdentity)
            .withUntaggedVideoColor(options.untaggedVideoColor).withDecryption(options.decryption)
            .withDiagnosticContext(options.sourceDiagnosticsContext).withRequestHeaders(sessionRequestHeaders)
            .withLiveReopenURL(options.isLive && !isCustomSource ? liveReopenURL : nil)
    }

    func noteDamagedStretch(fromSourceSeconds from: Double, resumeSourceSeconds resume: Double) {
        guard !isLive, resume > from else { return }
        if let index = damagedStretches.firstIndex(where: { $0.overlaps(from: from, resume: resume) }) {
            damagedStretches[index].widen(from: from, resume: resume); return
        }
        damagedStretches.append(DamagedStretch(from: from, resume: resume))
    }

    func skipDamagedStretchIfReached(itemSeconds value: Double) {
        guard !isLive, !damagedStretches.isEmpty, !isSeeking, pendingRecoverySeekClockTarget == nil else { return }
        let shift = presentationAxis.shiftSeconds(atItemSeconds: value) ?? playlistShiftSeconds, source = value + shift
        for i in damagedStretches.indices where source < damagedStretches[i].armingSeconds { damagedStretches[i].armed = true }
        guard let index = damagedStretches.firstIndex(where: { $0.armed && $0.reached(atSourceSeconds: source) }) else { return }
        damagedStretches[index].armed = false; let stretch = damagedStretches[index]
        let target = PresentationAxis.display(sourcePTS: stretch.resume, origin: displayOrigin(forShift: shift))
        EngineLog.emitLazy("[AetherEngine] damaged stretch from \(String(format: "%.3f", stretch.from))s reached at \(String(format: "%.3f", source))s; skipping to \(String(format: "%.3f", stretch.resume))s", category: .engine)
        Task { @MainActor [weak self] in await self?.seek(to: target) }
    }

    /// Damaged source stretch (thresholds pinned by `DocumentedConstantsTests`).
    struct DamagedStretch: Equatable, Sendable {
        var from: Double, resume: Double, armed = true
        static let leadSeconds = 0.25, rearmSeconds = 1.0
        var armingSeconds: Double { from - Self.leadSeconds - Self.rearmSeconds }
        func reached(atSourceSeconds value: Double) -> Bool { value >= from - Self.leadSeconds && value < resume }
        func overlaps(from other: Double, resume otherResume: Double) -> Bool { other < resume && otherResume > from }
        mutating func widen(from other: Double, resume otherResume: Double) { from = min(from, other); resume = max(resume, otherResume) }
    }

    func applyNativeHostClockTick(_ value: Double) {
        nativeClockSeconds = value; skipDamagedStretchIfReached(itemSeconds: value); measureLiveItemAxisOffset()
        if liveItemPlacementPending { return }
        if let active = presentationAxis.shiftSeconds(atItemSeconds: value), active != playlistShiftSeconds { playlistShiftSeconds = active }
        if pendingRecoverySeekClockTarget == nil {
            let next = isLive && videoRoute == .loopback
                ? value + liveSessionShiftSeconds + liveItemAxisOffsetSeconds
                : PresentationAxis.display(sourcePTS: value + playlistShiftSeconds + liveItemAxisOffsetSeconds, origin: displayOrigin(forShift: playlistShiftSeconds))
            clock.update(currentTime: next)
        }
        if isLive { publishLiveWindow(edgeSessionTime: nativeItemSeekableEnd + liveSessionShiftSeconds + liveItemAxisOffsetSeconds) }
    }

    @discardableResult
    func settleRecoveryClockIfRenderedTargetLanded(rendered: Double, shift: Double, completionRenderedTimePublished: Bool) -> Bool {
        guard pendingRecoverySeekDeadlineExpired, let pending = pendingRecoverySeekClockTarget,
              Self.pendingSeekHasRenderedLandingEvidence(rendered: rendered, target: pending, initialRendered: pendingSeekInitialRenderedPosition,
                                                         completionRenderedTimePublished: completionRenderedTimePublished) else { return false }
        if Self.shouldReanchorSubtitlesOnLateSeekLanding(alreadyReanchored: pendingRecoverySeekSubtitlesReanchored) { reanchorSubtitleOverlays() }
        setPendingRecoverySeekTarget(nil)
        clock.update(currentTime: PresentationAxis.display(sourcePTS: rendered + shift, origin: sourcePresentationOrigin))
        return true
    }

    func applySeekFinalizeSourceTime(target: Double, bufferingTowardTarget: Bool) {
        if Self.seekLandingSettlesToTarget(bufferingTowardTarget: bufferingTowardTarget) { clock.update(sourceTime: max(0, target - remoteHLSItemOffset)) }
    }

    func handleHostDuration(_ value: Double) {
        let next: Double
        if let declared = loadedOptions.declaredDurationSeconds, declared > 0 { next = declared }
        else if value > 0 { next = value } else { return }
        if duration != next { duration = next }
    }

    func handleHostFirstFrameReadyForDisplay() {
        guard !hasFirstFrameReadyForDisplay else { return }
        hasFirstFrameReadyForDisplay = true; recordStartupCheckpoint(.presenting)
    }

    func handleHostReady(_ ready: Bool, settlePausedAtReadiness: Bool) {
        if isSessionReady != ready { isSessionReady = ready }
        if ready {
            noteLiveItemStart()
            if let session = nativeVideoSession, session.servingMasterPlaylist, session.servedSourceIsHDR, !masterFallbackUsed { session.notePanelPresentsHDR(true) }
            nativeVideoSession?.clearLiveRejoinStart()
            if pendingPreReadySeek?.origin != .liveRejoin { acceptCurrentItemForPublishing() }
            recordStartupCheckpoint(.ready)
            if !sessionPublishesVideoDisplaySignal { recordStartupCheckpoint(.presenting) }
        }
        if ready, settlePausedAtReadiness, state == .loading { state = .paused }
        if ready { latchFirstFrameForExternalPlaybackIfNeeded() }
        guard ready, state != .loading, let pending = pendingPreReadySeek else { return }
        pendingPreReadySeek = nil
        EngineLog.emitLazy("[AetherEngine] replaying deferred pre-ready seek to \(String(format: "%.2f", pending.seconds))s (#127)", category: .engine)
        if pending.origin == .liveRejoin, let host = nativeHost,
           let resolved = Self.liveRejoinPlacementTarget(
               served: liveRejoinPlacementGeneration == host.itemGeneration ? nativeVideoSession?.servedLiveRejoinPlacement?.timeOffset : nil,
               reconstructed: liveRejoinItemAxisTarget(pending.seconds)) {
            let distance = abs(host.currentTime - resolved.target), provenance = resolved.stated ? "the playlist served" : "the rejoin asked for"
            if distance <= Self.liveRejoinPlacementSatisfiedSeconds {
                EngineLog.emitLazy("[AetherEngine] #454 the playlist already placed this item at its own \(String(format: "%.2f", host.currentTime))s, \(String(format: "%.3f", distance))s from the \(String(format: "%.2f", resolved.target))s \(provenance); no correcting seek", category: .engine)
                acceptCurrentItemForPublishing(); return
            }
            EngineLog.emitLazy("[AetherEngine] #454 the fresh item came up at its own \(String(format: "%.2f", host.currentTime))s of \(String(format: "%.2f", host.seekableStart))..\(String(format: "%.2f", host.seekableEnd))s, \(String(format: "%.2f", distance))s from the \(String(format: "%.2f", resolved.target))s \(provenance); the placement seek follows", category: .engine)
        }
        Task { @MainActor [weak self] in
            await self?.seek(to: pending.seconds, origin: pending.origin, exact: pending.exact, departure: pending.departure)
            if pending.origin == .liveRejoin { self?.acceptCurrentItemForPublishing() }
        }
    }

    func handleHostFailure(_ info: PlaybackErrorInfo) {
        publishError(Self.reclassifiedForCredentialRefusal(
            info, refusal: sessionRequestHeaders.recentCredentialRefusal(within: HLSVideoEngine.rateLimitVerdictWindowSeconds)))
    }
    func handleHostDidReachEnd() { if handleLiveOutageWindowExhausted() { return }; state = .ended }

    func latchFirstFrameReadyForDisplay(from publisher: Published<Bool>.Publisher, storeIn cancellables: inout Set<AnyCancellable>) {
        publisher.dropFirst().filter { $0 }.prefix(1).sink { [weak self] _ in self?.handleHostFirstFrameReadyForDisplay() }.store(in: &cancellables)
    }
    nonisolated static func shouldLatchFirstFrameForExternalPlayback(
        alreadyLatched: Bool, hasVideoDisplaySignal: Bool, isSessionReady: Bool, externalPlaybackHoldsThePicture: Bool
    ) -> Bool { !alreadyLatched && hasVideoDisplaySignal && isSessionReady && externalPlaybackHoldsThePicture }

    func latchFirstFrameForExternalPlaybackIfNeeded() {
        guard Self.shouldLatchFirstFrameForExternalPlayback(
            alreadyLatched: hasFirstFrameReadyForDisplay, hasVideoDisplaySignal: sessionPublishesVideoDisplaySignal,
            isSessionReady: isSessionReady, externalPlaybackHoldsThePicture: externalPlaybackHoldsThePicture) else { return }
        EngineLog.emitLazy("[AetherEngine] #315: an external screen holds the picture, so no local first frame is coming; latching hasFirstFrameReadyForDisplay at readiness", category: .engine)
        handleHostFirstFrameReadyForDisplay()
    }

    func mirrorSoftwareDisplaySize(from publisher: Published<CGSize?>.Publisher, storeIn cancellables: inout Set<AnyCancellable>) {
        publisher.sink { [weak self] in self?.softwareDisplaySize = $0 }.store(in: &cancellables)
    }

    func wireCommonHostSinks(
        duration: Published<Double>.Publisher, isReady: Published<Bool>.Publisher, settlePausedAtReadiness: Bool = true,
        failure: Published<PlaybackErrorInfo?>.Publisher, didReachEnd: Published<Bool>.Publisher,
        videoReadyForDisplay: Published<Bool>.Publisher? = nil, storeIn cancellables: inout Set<AnyCancellable>
    ) {
        if let videoReadyForDisplay { sessionPublishesVideoDisplaySignal = true; latchFirstFrameReadyForDisplay(from: videoReadyForDisplay, storeIn: &cancellables) }
        duration.sink { [weak self] in self?.handleHostDuration($0) }.store(in: &cancellables)
        isReady.sink { [weak self] in self?.handleHostReady($0, settlePausedAtReadiness: settlePausedAtReadiness) }.store(in: &cancellables)
        failure.compactMap { $0 }.sink { [weak self] in self?.handleHostFailure($0) }.store(in: &cancellables)
        didReachEnd.filter { $0 }.sink { [weak self] _ in self?.handleHostDidReachEnd() }.store(in: &cancellables)
    }
}

// MARK: - Native Host Construction, Transport Reconciliation & Stall/End Recovery

extension AetherEngine {
    func makeNativeHost() -> NativeAVPlayerHost {
        #if os(iOS) || os(tvOS) || os(visionOS)
        let host = NativeAVPlayerHost(ownsNowPlayingSession: Self.ownsNowPlaying(hostOptIn: ownsVideoNowPlayingSession, role: loadedOptions.sharedOutputRole))
        #else
        let host = NativeAVPlayerHost()
        #endif
        host.pictureInPictureActive = pictureInPictureActive; host.backgroundAudioAllowed = backgroundPlaybackEnabled
        host.onVideoPresentationRecovery = { [weak self, weak host] action, position in
            guard let self, let host, self.nativeHost === host, self.state == .playing, !self.pictureInPictureActive,
                  self.pendingRecoverySeekClockTarget == nil, !self.liveItemPlacementPending else { return }
            switch action {
            case .nudge: self.reengageStalledConsumer(position: position, trigger: "video presentation")
            case .reload:
                guard !self.isLive || self.nativeVideoSession != nil else { return }
                self.reloadStalledConsumerItem(position: position, preserveLivePosition: self.isLive ? self.currentTime : nil)
            }
        }
        return host
    }

    func replayVideoNowPlayingInfo(to host: NativeAVPlayerHost) {
        #if os(iOS) || os(tvOS) || os(visionOS)
        if host.ownsNowPlayingSession {
            if !pendingVideoNowPlayingInfo.isEmpty { host.setNowPlayingInfo(pendingVideoNowPlayingInfo) }
            host.becomeActiveNowPlaying()
        }
        startNowPlayingPublisher(.nativeVideo, sessionCenter: host.nowPlayingSession?.remoteCommandCenter)
        #else
        startNowPlayingPublisher(.nativeVideo, sessionCenter: nil)
        #endif
    }

    private func acquireNativeHost() -> NativeAVPlayerHost {
        let host = nativeHost ?? makeNativeHost()
        host.playerLayer.videoGravity = effectiveVideoGravity
        if !pendingExternalMetadata.isEmpty { host.setExternalMetadata(pendingExternalMetadata) }
        replayVideoNowPlayingInfo(to: host); self.nativeHost = host
        return host
    }

    private func handleRemoteHLSTimeControlStatus(_ status: AVPlayer.TimeControlStatus, waitingReason: AVPlayer.WaitingReason?) {
        if case .error = state { return }
        if state == .idle || state == .ended { return }
        setBufferingIfChanged(state == .playing && Self.nativeWaitIsRebuffer(status: status, reason: waitingReason))
        switch status {
        case .playing: if state != .playing { state = .playing }
        case .waitingToPlayAtSpecifiedRate: if state != .playing { state = .loading }
        case .paused:
            if Self.publishesTransportPause(hasTransportRolled: hasTransportRolled, transportIntentIsPlaying: nativeHost?.transportIntentIsPlaying ?? true),
               state == .playing || state == .loading { state = .paused }
        @unknown default: break
        }
        if status == .playing { hasTransportRolled = true }
    }

    private func handleNativeLoopbackTimeControlStatus(_ status: AVPlayer.TimeControlStatus, waitingReason: AVPlayer.WaitingReason?, host: NativeAVPlayerHost) {
        if Self.shouldReassertPlayDuringRecovery(statusIsPaused: status == .paused, engineStateIsPlaying: state == .playing,
                                                 now: Date(), windowUntil: stallRecoveryWindowUntil, reasserts: stallRecoveryReasserts) {
            stallRecoveryReasserts += 1
            EngineLog.emitLazy("[AetherEngine] #65 spurious pause during stall recovery; re-asserting play (\(stallRecoveryReasserts)/\(Self.maxStallRecoveryReasserts))", category: .engine)
            host.play(); return
        }
        setPlayIntentMirror(status != .paused)
        if status == .playing { hasRenderedFirstFrameMirror.set(true) }
        let startedPlaying = state == .playing || state == .paused
        setBufferingIfChanged(startedPlaying && Self.nativeWaitIsRebuffer(status: status, reason: waitingReason))
        if status == .playing { hasTransportRolled = true }
        guard startedPlaying else { return }
        switch status {
        case .paused:
            if Self.publishesTransportPause(hasTransportRolled: hasTransportRolled, transportIntentIsPlaying: nativeHost?.transportIntentIsPlaying ?? true),
               state != .paused { state = .paused }
        case .playing, .waitingToPlayAtSpecifiedRate: if state != .playing { state = .playing }
        @unknown default: break
        }
    }

    private func handleNativeLoopbackRenderedTime(_ value: Double) {
        let shift = presentationAxis.shiftSeconds(atItemSeconds: value) ?? playlistShiftSeconds
        if Self.isSubtitleReanchorJump(from: renderedPositionMirror.get(), to: value) { scheduleNativeSubtitleReanchor() }
        if let pending = pendingRecoverySeekClockTarget {
            if settleRecoveryClockIfRenderedTargetLanded(rendered: value, shift: shift, completionRenderedTimePublished: nativeHost?.latestSeekRenderedTimePublished ?? false) {
                finalizeLateRecoverySeekLanding(rendered: PresentationAxis.display(sourcePTS: value + shift, origin: sourcePresentationOrigin))
            } else {
                let prev = lastRenderedForPendingSeek
                if value > prev, value - prev < 1.0 {
                    pendingSeekProgressAccum += (value - prev)
                    if Self.isPendingSeekStale(progressWhilePending: pendingSeekProgressAccum) {
                        EngineLog.emitLazy("[AetherEngine] pending recovery seek target \(String(format: "%.2f", pending))s dropped (playback resumed elsewhere)", category: .engine)
                        setPendingRecoverySeekTarget(nil)
                    }
                }
                lastRenderedForPendingSeek = value
            }
        }
        checkPendingScrubLanding(rendered: value); renderedPositionMirror.set(value)
        clock.update(sourceTime: displayAxisIsItemAxis ? value : value + shift,
                     bufferedPosition: computeNativeBufferedPosition(playlistSeconds: value, playerRanges: nil))
    }

    private func handleNativeStall(count: Int, host: NativeAVPlayerHost) {
        stallRecoveryWindowUntil = Date().addingTimeInterval(Self.stallRecoveryWindowSeconds); stallRecoveryReasserts = 0
        let fetchesAtStall = nativeVideoSession?.mediaFetchCountSnapshot ?? 0, segmentsAtStall = nativeVideoSession?.liveSegmentCountSnapshot, stallStartedAt = Date()
        stallReengageTask?.cancel()
        stallReengageTask = Task { @MainActor [weak self, weak host] in
            var baseline = fetchesAtStall, passes = 0
            watch: while true {
                try? await Task.sleep(nanoseconds: UInt64(Self.stallReengageGraceSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self, let host, host.stallCount == count, let player = self.currentAVPlayer else { return }
                let fetchesNow = self.nativeVideoSession?.mediaFetchCountSnapshot ?? 0
                switch Self.stallWatchVerdict(fetchesNow: fetchesNow, baseline: baseline, isWaitingToPlay: player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                                              itemFailed: player.currentItem?.status == .failed, passesSoFar: passes, cap: Self.maxStallWatchPasses) {
                case .disarm: return
                case .escalate:
                    switch await self.waitOutStallHold(since: stallStartedAt, fetchesBaseline: fetchesNow, rung: "stage-1",
                                                       stillCurrent: { [weak host] in host?.stallCount == count }) {
                    case .proceed: break watch
                    case .proceedAfterHold:
                        guard self.currentAVPlayer === player, player.timeControlStatus == .waitingToPlayAtSpecifiedRate, player.currentItem?.status != .failed else { return }
                        break watch
                    case .consumerMoved: passes += 1; baseline = self.nativeVideoSession?.mediaFetchCountSnapshot ?? 0
                    case .stop: return
                    }
                case .rewatch: passes += 1; baseline = fetchesNow
                }
            }
            guard self?.currentAVPlayer != nil else { return }
            self?.reengageStalledConsumer(position: self?.renderedPositionMirror.get() ?? 0, trigger: "stall + \(Int(Self.stallReengageGraceSeconds))s without fetches")
            let fetchesAfterNudge = self?.nativeVideoSession?.mediaFetchCountSnapshot ?? 0
            try? await Task.sleep(nanoseconds: UInt64(Self.stallReengageGraceSeconds * 1_000_000_000))
            let clockAtReload: Double
            do {
                guard !Task.isCancelled, let engine = self, let h = host, h.stallCount == count else { return }
                let fetchesFinal = engine.nativeVideoSession?.mediaFetchCountSnapshot ?? 0
                guard fetchesFinal == fetchesAfterNudge, let player2 = engine.currentAVPlayer,
                      player2.timeControlStatus == .waitingToPlayAtSpecifiedRate, player2.currentItem?.status != .failed,
                      await engine.stage2HoldAllowsReload(player: player2, since: stallStartedAt, fetchesBaseline: fetchesFinal, rung: "stage-2",
                                                          stillCurrent: { [weak host] in host?.stallCount == count }) else { return }
                let reloadPosition = engine.renderedPositionMirror.get(), segmentsNow = engine.nativeVideoSession?.liveSegmentCountSnapshot
                if Self.liveProducerIsStarved(isLive: engine.isLive, segmentsAtStall: segmentsAtStall, segmentsNow: segmentsNow) {
                    let seg = segmentsNow.map(String.init) ?? "?", parked = engine.nativeVideoSession?.liveProducerParkedSnapshot == true
                    EngineLog.emitLazy("[AetherEngine] #65 stage-2 skipped: no segment finalized since the stall (producer still at seg\(seg)); the producer is " + (parked ? "PARKED by this engine (live headroom cap), not starved by its origin; see the HLSSegmentProducer park line" : "starved, not the consumer") + "; publishing liveSourceReset to host", category: .engine)
                    engine.liveSourceReset.send(); return
                }
                if engine.isLive, !engine.stallReloadReviveGate.admit(position: reloadPosition) {
                    EngineLog.emitLazy("[AetherEngine] #65 stage-2 reload budget exhausted at frozen \(String(format: "%.2f", reloadPosition))s; publishing liveSourceReset to host", category: .engine)
                    engine.liveSourceReset.send(); return
                }
                engine.reloadStalledConsumerItem(position: reloadPosition)
                clockAtReload = h.renderedTime
            }
            try? await Task.sleep(nanoseconds: UInt64(2 * Self.stallReengageGraceSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, let host, host.stallCount == count,
                  Self.shouldPublishLiveSourceReset(isLive: self.isLive, clockAtReload: clockAtReload, clockNow: host.renderedTime,
                                                    isWaitingToPlay: self.currentAVPlayer?.timeControlStatus == .waitingToPlayAtSpecifiedRate) else { return }
            EngineLog.emitLazy("[AetherEngine] #65 stage-2 reload did not move a frozen live clock; publishing liveSourceReset to host", category: .engine)
            self.liveSourceReset.send()
        }
    }

    private func handleNativeEndFailure(count: Int, host: NativeAVPlayerHost, generation: UInt64) {
        let clockAtFailure = host.renderedTime; itemDeathConfirmTask?.cancel()
        itemDeathConfirmTask = Task { @MainActor [weak self, weak host] in
            try? await Task.sleep(nanoseconds: UInt64(Self.itemDeathConfirmSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, let host, host.endFailureCount == count,
                  NativeAVPlayerHost.shouldSurfaceDeferredFailure(isPlaying: host.timeControlStatus == .playing, clockAtFailure: clockAtFailure, clockNow: host.renderedTime) else { return }
            let position = host.renderedTime
            guard self.itemDeathReviveGate.admit(position: position) else {
                EngineLog.emitLazy("[AetherEngine] #93 item death (failedToPlayToEndTime) at \(String(format: "%.2f", position))s; revive budget exhausted", category: .engine)
                let request = SoftwarePathEscalation.Request(domain: SoftwarePathEscalation.mediaErrorDomain, code: 0,
                                                             message: "item death at a frozen position, revive budget exhausted",
                                                             positionSeconds: position.isFinite ? max(0, position) : 0)
                guard self.loadedOptions.escalatesToSoftwarePath else {
                    EngineLog.emitLazy("[AetherEngine] #629 the host declined the software-path rung; surfacing the item death", category: .engine)
                    self.publishError(Self.absorbedFailure(request)); return
                }
                self.hop(for: generation) { [weak self] in await self?.escalateToSoftwarePath(request, expectedGeneration: generation) }
                return
            }
            EngineLog.emitLazy("[AetherEngine] #93 item death (failedToPlayToEndTime) at \(String(format: "%.2f", position))s; reloading item through stage-2 recovery (attempt \(self.itemDeathReviveGate.attempts), pause guard bypassed)", category: .engine)
            self.reloadStalledConsumerItem(position: position, allowPausedConsumer: true)
        }
    }
}

// MARK: - Remote HLS Loader

extension AetherEngine {
    struct RemoteMasterRejection: LocalizedError {
        let info: PlaybackErrorInfo
        var errorDescription: String? { info.message }
    }

    func loadRemoteHLS(url: URL, options: LoadOptions, startPosition: Double? = nil, generation: UInt64? = nil) async throws {
        if let generation { try checkLoadCurrent(generation) }
        releaseRendererChannelPreference(reason: "remote HLS load")
        playbackBackend = .native; extractorYieldState.activatePipeline(); sessionCacheStatusToken &+= 1
        diagnostics.sessionCacheStatus = .nativeRemoteHLS(requestedBudgetBytes: options.sessionCacheByteBudget.map { max(0, $0) })
        let bypassGeneration = generation ?? loadGeneration

        let host = acquireNativeHost()
        host.endJudgeSeconds = nil; host.onWillAttachItem = { [weak self] in if self?.isSessionReady == true { self?.isSessionReady = false } }
        presentCurrentLayer(); applyDesiredVolume(to: host); applyDesiredRate(to: host)
        playlistShiftSeconds = 0; detachRemoteHLSCueClock(); detachTimelineGapObserver(); setPresentationAxis(PresentationAxisMap())
        if currentAVPlayer !== host.avPlayer { currentAVPlayer = host.avPlayer }

        host.armStereoRefusalFallback(false)
        host.softwarePathAvailability = { [weak self] in self?.currentEscalationAvailability }
        let binding = bindHostDelegate(
            host, mode: .remoteHLS(url: url, options: options), generation: bypassGeneration,
            settlePausedAtReadiness: Self.readinessSettlesPaused(autostarts: Self.loadPerformsAutostart(options)),
            cancellables: &nativeCancellables, getDelegate: { $0.hostDelegate }, setDelegate: { $0.hostDelegate = $1 })
        startLiveWindowTimer(host: host)

        let playbackURL = try await prepareRemoteHLSStandIn(originURL: url, options: options, startPosition: startPosition, expectedGeneration: bypassGeneration) ?? url
        try checkLoadCurrent(bypassGeneration)
        if let relay = remoteHLSSubtitleProxy?.server.relay { host.upstreamTrustRefusal = { [weak relay] in relay?.upstreamTrustRefusalCode } }

        let inPlaceHandover = pendingInPlaceItemHandover; pendingInPlaceItemHandover = false
        if loadGeneration == bypassGeneration { recordStartupCheckpoint(.sessionConstructed) }
        let mountStart = Self.timelineMountStart(startPosition, origin: options.effectiveTimelineOrigin)
        host.load(
            url: playbackURL, startPosition: mountStart, perFrameHDR: true, skipInitialSeek: mountStart == nil,
            inPlaceSwap: inPlaceHandover, diagnosticContext: options.sourceDiagnosticsContext,
            contract: .init(
                isLive: options.isLive, liveJoinStartsImmediately: options.liveJoinStartsImmediately, forwardBufferDuration: 0,
                liveEdgeOffsetSeconds: LiveEdgePolicy.edgeCushion(options.liveEdgeCushionSeconds), surfaceEndFailures: true,
                httpHeaders: remoteHLSSubtitleProxy?.server.relay == nil ? options.httpHeaders : [:],
                declaresHLSPlaylistMIMEType: options.hlsPlaylistProvenByBody,
                armIngestFallback: RemoteHLSIngestFallback.shouldArm(isLive: options.isLive, fallbackEnabled: options.nativeRemoteHLSIngestFallback),
                readinessDeadline: RemoteHLSReadinessDeadline.resolvedBudgetSeconds(requested: options.nativeRemoteHLSReadinessBudgetSeconds),
                isRemoteHLS: true, liveRebufferResumeSeconds: options.liveRebufferResumeSeconds))
        binding.canReleaseHeldFills = true
        if host.isReady, !binding.didReleaseHeldFills, let provider = remoteHLSSubtitleProxy?.provider { binding.didReleaseHeldFills = true; provider.releaseHeldFills() }

        attachRemoteHLSCueClock(host: host, expectedGeneration: bypassGeneration)
        attachTimelineGapObserver(host: host, options: options, expectedGeneration: bypassGeneration)
        publishRemoteHLSSubtitleTracks(host: host)
        await activateNativeAudioSession("remote HLS bypass, no play gate"); try checkLoadCurrent(bypassGeneration)
        // A provisional host handles the throw, an established one handles the delegate event.
        if let failure = host.failure, failure.kind == .masterPlaylistRejected { throw RemoteMasterRejection(info: failure) }
        if Self.loadPerformsAutostart(options) { host.play() }
        startMemoryProbe(); startLiveTelemetrySampler()
    }

    private func attachRemoteHLSCueClock(host: NativeAVPlayerHost, expectedGeneration: UInt64) {
        detachRemoteHLSCueClock(); clock.update(sourceTimeFollowsPicture: false)
        guard let provider = remoteHLSSubtitleProxy?.provider, let item = host.currentPlayerItem else { return }
        remoteHLSCueClock = RemoteHLSCueClockObserver(
            item: item, provider: provider,
            onOffset: { [weak self] offset in
                guard let self, self.loadGeneration == expectedGeneration else { return }
                self.remoteHLSItemOffset = offset
                self.clock.update(sourceTime: self.nativeHost.map { max(0, $0.renderedTime - offset) }, sourceTimeFollowsPicture: true)
            },
            onTimeJump: { [weak self] in guard let self, self.loadGeneration == expectedGeneration else { return }; self.clock.update(sourceTimeFollowsPicture: false) })
    }

    private func attachTimelineGapObserver(host: NativeAVPlayerHost, options: LoadOptions, expectedGeneration: UInt64) {
        detachTimelineGapObserver()
        guard let origin = options.effectiveTimelineOrigin, let item = host.currentPlayerItem else { return }
        timelineGapObserver = TimelineGapObserver(item: item, origin: origin, settleSeconds: timelineGapSettleSeconds) { [weak self] target in
            guard let self, self.loadGeneration == expectedGeneration else { return }
            EngineLog.emitLazy("[AetherEngine] AVPlayer jumped to \(String(format: "%.2f", target)) s, before the timeline origin; reported", category: .engine)
            self.timelineGapSeek.send(target)
        }
    }

    func detachTimelineGapObserver() { timelineGapObserver?.detach(); timelineGapObserver = nil }
    func detachRemoteHLSCueClock() { remoteHLSCueClock?.detach(); remoteHLSCueClock = nil; remoteHLSItemOffset = 0; clock.update(sourceTimeFollowsPicture: true) }

    @MainActor func prepareRemoteHLSStandIn(originURL: URL, options: LoadOptions, startPosition: Double?, expectedGeneration: UInt64) async throws -> URL? {
        let requiresAuthRelay = options.httpRequestAuthorization != nil
        let mayNeedRelay = EngineTLS.serverTrustEvaluator != nil && originURL.scheme?.lowercased() == "https"
        let tracks = options.isLive ? [] : externalSubtitleRegistry.filter { $0.value.isTextFormat }
            .sorted { $0.key < $1.key }.map { RemoteHLSSubtitleProvider.Track(externalID: $0.key, source: $0.value) }
        let timelineOrigin = options.effectiveTimelineOrigin, proxied = EngineNetwork.keepsFromAVPlayer(originURL)
        guard !tracks.isEmpty || mayNeedRelay || timelineOrigin != nil || proxied || requiresAuthRelay else { return nil }
        let needsRelay = (timelineOrigin != nil || proxied || requiresAuthRelay) ? true
            : (mayNeedRelay ? await HLSOriginRelay.systemTrustRefuses(originURL, headers: options.httpHeaders) : false)
        try checkLoadCurrent(expectedGeneration)
        guard !options.isLive || needsRelay, !tracks.isEmpty || needsRelay else { return nil }
        try Task.checkCancellation()
        let preparation = Task { [remoteHLSStandInBudgetSeconds] in
            await RemoteHLSSubtitleProxy.prepare(
                originURL: originURL, tracks: tracks, httpHeaders: options.httpHeaders, needsRelay: needsRelay,
                httpRequestAuthorization: options.httpRequestAuthorization, timelineOrigin: timelineOrigin,
                resumeAt: options.isLive ? nil : startPosition, budgetSeconds: remoteHLSStandInBudgetSeconds, proxied: proxied)
        }
        remoteHLSPreparationTask = preparation
        let result = await withTaskCancellationHandler { await preparation.value } onCancel: { preparation.cancel() }
        if loadGeneration == expectedGeneration { remoteHLSPreparationTask = nil }
        guard !Task.isCancelled, loadGeneration == expectedGeneration else { result?.tearDown(); throw CancellationError() }
        guard let prepared = result else {
            if requiresAuthRelay { throw RemoteHLSSubtitleProxy.Refusal.serverUnavailable("required authorization relay could not start") }
            if let refusal = Self.standInRefusal(timelineOrigin: timelineOrigin, proxied: proxied) { throw refusal }
            return nil
        }
        remoteHLSSubtitleProxy = prepared
        injectedSubtitleRenditionNames = prepared.servesSubtitleRenditions ? Dictionary(uniqueKeysWithValues: zip(tracks.map(\.externalID), prepared.renditionNames)) : [:]
        #if os(iOS)
        return airPlayActive ? airPlayHostSwapped(prepared.masterURL) : prepared.masterURL
        #else
        return prepared.masterURL
        #endif
    }

    nonisolated static func standInRefusal(timelineOrigin: Double?, proxied: Bool) -> AetherEngineError? {
        if timelineOrigin != nil { return .timelineOriginRelayUnavailable }
        return proxied ? .proxiedOriginRelayUnavailable : nil
    }

    @MainActor private func applyRemoteHLSDisplayCriteria(format: VideoFormat, frameRate: Double?, options: LoadOptions) {
        // The item can stay mounted while the host prepares the next title.
        guard !options.audioOnly, displayPreparation == nil, !displayPreparedAhead else { return }
        if RemoteHLSFormatDetection.shouldApplyDisplayCriteria(format: format, engineWritesCriteria: options.engineWritesDisplayCriteria) {
            displayCriteria.apply(format: format, frameRate: frameRate, codecTag: nil, omitColorExtensions: options.omitCriteriaColorExtensions)
        } else if options.engineWritesDisplayCriteria, !displayCriteria.keepsRateOnlyRequest(for: frameRate) {
            resetDisplayCriteriaRespectingOthers()
        }
    }

    @MainActor private func rerouteRemoteHLSOntoLiveIngest(url: URL, expectedGeneration: UInt64, rememberVerdict: Bool = true, evidence: String? = nil) async {
        guard loadGeneration == expectedGeneration else {
            EngineLog.emitLazy("[AetherEngine] #168: ingest reroute dropped (session superseded)", category: .engine); return
        }
        let reason = evidence.map { "AE#363: \($0)" } ?? "#168: nativeRemoteHLS built no video track for a master that advertises video"
        EngineLog.emitLazy("[AetherEngine] \(reason); rerouting onto the live-ingest loopback path (TS -> fMP4 remux)", category: .engine)
        var options = loadedOptions; options.nativeRemoteHLS = false
        let reader = HLSLiveIngestReader.engineIngest(playlistURL: url, httpHeaders: options.httpHeaders, diagnosticContext: options.sourceDiagnosticsContext)
        do {
            _ = try await load(source: .custom(reader, formatHint: "mpegts"), options: options)
            if rememberVerdict { rerouteVerdictMemory.record(url, now: Date()) }
        } catch is CancellationError {
        } catch {
            EngineLog.emitLazy("[AetherEngine] #168: ingest reroute load failed: \(error)", category: .engine)
            if rememberVerdict, RemoteHLSIngestFallback.ingestFailureIsStreamShaped(error) {
                ingestRerouteFailures.record(url, now: Date())
                EngineLog.emitLazy("[AetherEngine] AE#1221: the next load of this master stays native, watchdog off", category: .engine)
            }
        }
    }
}

// MARK: - Native Loopback HLS Loader

extension AetherEngine {
    func loadNative(
        url: URL, sourceHTTPHeaders: [String: String] = [:], startPosition: Double?,
        audioSourceStreamIndex: Int32? = nil, keepDvh1TagWithoutDV: Bool = false,
        forceDolbyVisionOnNonDVDisplay: Bool = false, forcedDolbyVisionYieldsToHDR10Plus: Bool = false,
        dolbyVisionHandling: DolbyVisionHandling = .automatic, dolbyVisionRPUProfile: Int? = nil,
        measuredFrameRate: AVRational? = nil, matchContentEnabled: Bool = true, panelIsInHDRMode: Bool = false,
        sessionDisplayCaps: DisplayCapabilities,
        audioBridgeMode: AudioBridgeMode = .surroundCompat, isLive: Bool = false, dvrWindowSeconds: Double? = nil,
        liveRejoin: Bool = false, preopenedDemuxer: Demuxer? = nil, videoTranscode: VideoTranscodeCodec? = nil,
        keepsMediaPlaylistRoute: Bool = false, autostarts: Bool, generation: UInt64,
        resolvePanelRouting: (() async throws -> Bool)? = nil, panelPresentsHDR: Bool = false
    ) async throws {
        releaseRendererChannelPreference(reason: "native load")
        #if !os(tvOS)
        let primesAtmosDecoder = needsAtmosDecoderBeforeLoad(audioStreamIndex: audioSourceStreamIndex, isLive: isLive)
        if primesAtmosDecoder { AtmosDecoderPrimer.shared.begin() }
        #endif
        let liveIngest = customReader as? LiveIngestSourceInfo, companionAudioReader = liveIngest?.companionAudioReader
        if let liveIngest { surfaceLiveSubtitleRenditions(liveIngest.subtitleRenditions) }
        let ingestReopenFactory: HLSVideoEngine.CustomSourceReopenFactory?
        if isLive, let ingestReader = customReader as? HLSLiveIngestReader {
            ingestReopenFactory = { () -> (reader: IOReader, formatHint: String?)? in
                guard let fresh = ingestReader.makeFreshMainReader() else { return nil }
                return (reader: fresh, formatHint: "mpegts")
            }
        } else {
            ingestReopenFactory = nil
        }
        let liveCadenceObs: (@Sendable () -> Double?)?
        let liveClosedCadenceObs: (@Sendable () -> Double?)?
        let liveUpstreamSegDurObs: (@Sendable () -> Double?)?
        let liveJoinBacklogObs: (@Sendable () -> Double?)?
        let liveJoinSpentObs: (@Sendable () -> Bool?)?
        if let liveIngest {
            liveCadenceObs = { [weak liveIngest] in liveIngest?.observedLiveCadenceSeconds }
            liveClosedCadenceObs = { [weak liveIngest] in liveIngest?.closedLiveCadenceSeconds }
            liveUpstreamSegDurObs = { [weak liveIngest] in liveIngest?.upstreamSegmentDurationSeconds }
            liveJoinBacklogObs = { [weak liveIngest] in liveIngest?.joinBacklogSeconds }
            liveJoinSpentObs = { [weak liveIngest] in liveIngest?.joinIsSpent }
        } else {
            liveCadenceObs = nil; liveClosedCadenceObs = nil; liveUpstreamSegDurObs = nil
            liveJoinBacklogObs = nil; liveJoinSpentObs = nil
        }
        let liveReopenURLArg: (@Sendable (URL) -> URL?)? = (loadedOptions.isLive && !isCustomSource) ? liveReopenURL : nil
        let refusalBooksURL = (customReader as? HLSVODIngestReader)?.budgetOriginURL

        let session = HLSVideoEngine(
            url: url, sourceHTTPHeaders: sourceHTTPHeaders,
            dvModeAvailable: sessionDisplayCaps.supportsDolbyVision, displaySupportsHDR: sessionDisplayCaps.supportsHDR,
            keepDvh1TagWithoutDV: keepDvh1TagWithoutDV, forceDolbyVisionOnNonDVDisplay: forceDolbyVisionOnNonDVDisplay,
            forcedDolbyVisionYieldsToHDR10Plus: forcedDolbyVisionYieldsToHDR10Plus,
            dolbyVisionHandling: dolbyVisionHandling, dolbyVisionRPUProfile: dolbyVisionRPUProfile,
            measuredFrameRate: measuredFrameRate, matchContentEnabled: matchContentEnabled, panelIsInHDRMode: panelIsInHDRMode,
            audioSourceStreamIndexOverride: audioSourceStreamIndex, undecodableAudioStreamIndices: undecodableLiveAudioStreamIndices,
            audioBridgeMode: audioBridgeMode, objectAudioRendering: loadedOptions.objectAudioRendering,
            rendersDTSXObjectAudio: loadedOptions.rendersDTSXObjectAudio, foldsDolbyVisionFEL: loadedOptions.foldsDolbyVisionFEL,
            panelPresentsHDR: panelPresentsHDR, stereoPresentation: loadedOptions.stereoPresentation,
            isLiveSession: isLive, dvrWindowSeconds: dvrWindowSeconds, liveJoinProfile: loadedOptions.liveJoinProfile,
            sourceOpenPolicy: loadedOptions.sourceOpenPolicy, detourBlockBudgetSeconds: loadedOptions.detourBlockBudgetSeconds,
            untaggedVideoColor: loadedOptions.untaggedVideoColor, decryption: loadedOptions.decryption,
            diagnosticContext: loadedOptions.sourceDiagnosticsContext, liveStartupGraceSeconds: loadedOptions.liveStartupGraceSeconds,
            liveStartupSingleSegmentMinimumSeconds: loadedOptions.liveStartupSingleSegmentMinimumSeconds,
            liveEdgeCushionSeconds: loadedOptions.liveEdgeCushionSeconds, blockingReloadOverride: loadedOptions.liveBlockingReload,
            liveCadenceObservation: liveCadenceObs, liveClosedCadenceObservation: liveClosedCadenceObs,
            liveUpstreamSegmentDurationObservation: liveUpstreamSegDurObs, liveJoinBacklogObservation: liveJoinBacklogObs,
            liveJoinSpentObservation: liveJoinSpentObs,
            upstreamSelfReportedTargetDuration: liveIngest?.upstreamTargetDuration, preopenedDemuxer: preopenedDemuxer,
            sourceReopenableByURL: !isCustomSource, customSourceReopenFactory: ingestReopenFactory,
            liveReopenURL: liveReopenURLArg, refusalBooksURL: refusalBooksURL,
            companionAudioReader: companionAudioReader, liveSourceAnnouncesDiscontinuities: liveIngest != nil,
            probesize: loadedOptions.probesize, maxAnalyzeDuration: loadedOptions.maxAnalyzeDuration,
            sequentialOrigin: loadedOptions.sequentialOrigin, heldSourceConnection: loadedOptions.heldSourceConnection,
            declaredDurationSeconds: loadedOptions.declaredDurationSeconds,
            trailingIndexPrefetchBytes: loadedOptions.trailingIndexPrefetchBytes, sourceIdentity: loadedOptions.sourceIdentity,
            forwardBufferSegments: forwardBufferSegmentsForSession(loadedOptions.forwardBufferSegments),
            sessionCacheByteBudget: loadedOptions.sessionCacheByteBudget, sessionCacheHardLimitBytes: loadedOptions.sessionCacheHardLimitBytes,
            sessionCacheFreeReserveBytes: loadedOptions.sessionCacheFreeReserveBytes, videoTranscode: videoTranscode)
        session.transcodeDeinterlace = DeinterlaceConfig(mode: loadedOptions.deinterlaceMode, fieldRate: loadedOptions.deinterlaceFieldRate, decomb: loadedOptions.deinterlaceDecomb)
        sessionCacheStatusToken &+= 1; let cacheStatusToken = sessionCacheStatusToken
        session.onSessionCacheStatusChanged = { [weak self] s in Task { @MainActor [weak self] in self?.acceptSessionCacheStatus(s, token: cacheStatusToken) } }
        session.requestHeaders = sessionRequestHeaders; session.audioDelaySeconds = loadedOptions.audioDelaySeconds
        session.audioShaping = loadedOptions.audioShaping
        session.audioTrackChoicesForSession = companionAudioReader == nil ? audioMenuChoicesForSession() : []
        session.servesSegmentsProgressively = loadedOptions.progressiveSegmentDelivery
        session.parkingOptions = loadedOptions.retainsSessionCacheAfterStop ? loadedOptions.normalizedForSessionParking : nil
        session.sideReaderLinkGate = sideReaderLinkGate; session.generatesBackgroundScrubPreviews = loadedOptions.generatesBackgroundScrubPreviews
        if loadedOptions.serveIFramePlaylist {
            session.requestIFramePlaylist()
            if isCustomSource, let clone = customReader?.makeIndependentReader() { session.customIFrameReader = (reader: clone, formatHint: customFormatHint) }
        }
        session.setNativeVideoFrameTimeObserver(nativeVideoFrameTimeObserver)
        session.stripsHDR10Plus = loadedOptions.hdr10PlusHandling == .strip
        session.setVideoPacketMetadataObserver(videoPacketMetadataObserver)
        prepareDualLayerOutputRoute(session: session)
        let preparedOutputRoute = { [weak route = dualLayerOutputRouteObject] in route }
        var outputRouteHandedOver = false
        defer { if !outputRouteHandedOver { stopDualLayerOutputRoute(ifStill: preparedOutputRoute()) } }

        configureNativeSessionCallbacks(on: session, generation: generation)
        configureNativeSubtitles(on: session, startPosition: startPosition)
        session.initialStartSeconds = startPosition
        if keepsMediaPlaylistRoute {
            session.keepsMediaPlaylistRoute = true
            EngineLog.emitLazy("[AetherEngine] #849 audio switch keeps the media playlist: the display refused this session's HDR master, and the switch does not change what it was asked", category: .session)
        }
        #if !os(tvOS)
        if primesAtmosDecoder { await AtmosDecoderPrimer.shared.ensurePrimed(); try checkLoadCurrent(generation) }
        #endif

        func runSessionStep<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
            try await BlockingWork.detached(priority: .userInitiated) { [session] in
                do { return try work() } catch { session.stop(reason: .loadFailed); throw error }
            }.value
        }
        var playbackURL: URL
        if let resolvePanelRouting {
            try await runSessionStep { try session.prepare() }
            let routesAsHDRPanel: Bool
            do {
                routesAsHDRPanel = try await resolvePanelRouting()
                if Self.sessionPanelPresentsHDR(hostAsserts: loadedOptions.panelIsInHDRMode, criteriaReadout: sessionPanelHDRReadout) { session.notePanelPresentsHDR(true) }
            } catch { session.stop(reason: .loadFailed); throw error }
            playbackURL = try await runSessionStep { try session.serve(panelIsInHDRMode: routesAsHDRPanel) }
        } else {
            playbackURL = try await runSessionStep { try session.start() }
        }

        let served = airPlayAdjustedPlayback(url: playbackURL, session: session); playbackURL = served.url
        if loadGeneration != generation { session.stop(reason: .sourceChanged); try checkLoadCurrent(generation) }
        if let failure = session.pendingVODSourceFailure { session.stop(reason: .loadFailed); throw Self.hostFacingLoadError(failure) }
        nativeVideoSession = session; self.videoTranscode = session.videoTranscodeStatus; outputRouteHandedOver = true
        if let event = session.pendingVODVideoConfigurationMismatch {
            await handleVODVideoConfigurationChange(session: session, epoch: event.epoch, summary: event.summary, generation: generation, reportRefusal: false)
            try checkLoadCurrent(generation)
            throw HLSVideoEngine.HLSVideoEngineError.openFailed(reason: event.summary)
        }
        isSourceSeekable = session.openedSourceIsSeekable
        if !isLive, discTitles.isEmpty { latchedPresentationOrigin = session.sourceStartSeconds; sourcePresentationOrigin = session.sourceStartSeconds }
        displayAxisIsItemAxis = session.sequentialOriginPinsProducerToZero; nativeSubtitleRenditionsServed = served.subtitleRenditionsServed
        dolbyVisionConversion = session.servedDolbyVisionConversion
        #if !DolbyVisionFelCurves
        if dolbyVisionConversion == .profile7ToProfile81 { dolbyVisionFoldState = .notBuilt }
        #endif
        routeVideoFormat = mountedLoopbackRouteVideoFormat(session: session, primaryMasterMounted: served.subtitleRenditionsServed)
        extractorYieldState.activate(session: session)
        armNativeSubtitleReadersIfNeeded(on: session, url: url, startPosition: startPosition)

        let host = acquireNativeHost(); startDualLayerOutputRoute(player: host.avPlayer)
        host.iFramePlaylistWithheld = { [weak session] in session?.iFrameRenditionWithheld ?? false }
        host.endJudgeSeconds = { [weak self] raw in self?.nativeEndJudgeSeconds(raw: raw) ?? raw }
        host.onWillAttachItem = { [weak self] in
            guard let self, let attaching = self.nativeHost else { return }
            if self.isSessionReady { self.isSessionReady = false }
            self.nativeVideoSession?.armLiveItemAxisStatement()
            self.liveItemAxisArmedGeneration = attaching.itemGeneration
        }
        applyDesiredVolume(to: host); applyDesiredRate(to: host)
        if currentAVPlayer !== host.avPlayer { currentAVPlayer = host.avPlayer }

        host.armStereoRefusalFallback(session.stereoSignal != nil)
        host.softwarePathAvailability = { [weak self] in self?.currentEscalationAvailability }
        bindHostDelegate(
            host, mode: .nativeLoopback, generation: generation,
            settlePausedAtReadiness: Self.readinessSettlesPaused(autostarts: autostarts),
            cancellables: &nativeCancellables, getDelegate: { $0.hostDelegate }, setDelegate: { $0.hostDelegate = $1 })
        setPlayIntentMirror(host.timeControlStatus != .paused)
        startLiveWindowTimer(host: host)

        if !isLive, loadedOptions.sequentialOrigin { pendingPreReadySeek = PendingPreReadySeek(seconds: 0.0, origin: .host) }
        if isLive, let provider = nativeVideoSession?.provider { await Self.awaitFirstLiveWindow(provider); try checkLoadCurrent(generation) }
        let inPlaceHandover = pendingInPlaceItemHandover; pendingInPlaceItemHandover = false
        if loadGeneration == generation { recordStartupCheckpoint(.sessionConstructed) }
        // Pass provider playlistType: static .vod with startPosition == nil skips redundant seek(to: 0); .event never skips it.
        host.load(
            url: playbackURL, startPosition: startPosition, perFrameHDR: true,
            skipInitialSeek: LiveReloadPolicy.skipInitialSeek(isLive: isLive, isRejoin: liveRejoin),
            inPlaceSwap: inPlaceHandover, diagnosticContext: loadedOptions.sourceDiagnosticsContext,
            contract: .init(
                isLive: isLive, liveJoinStartsImmediately: loadedOptions.liveJoinStartsImmediately,
                holdsFirstPlayUntilReady: !isLive,
                audioIsAtmosStreamCopy: nativeVideoSession?.audioIsAtmosStreamCopy == true,
                nativeVideoFrameDiagnostics: loadedOptions.nativeVideoFrameDiagnostics,
                nativeVideoFrameRecovery: loadedOptions.nativeVideoFrameRecovery,
                liveRebufferResumeSeconds: loadedOptions.liveRebufferResumeSeconds,
                playlistType: nativeVideoSession?.provider?.playlistType))
        forceNativeLegibleDeselectedUntilHostSelects()
        let sessionAudioPick = nativeVideoSession.map(\.activeAudioSourceStreamIndex).flatMap { $0 >= 0 ? Int($0) : nil }
        let audioPick = sessionAudioPick ?? audioSourceStreamIndex.flatMap { Int(exactly: $0) } ?? activeAudioTrackIndex
        let pickTracks = nativeVideoSession.map(\.companionAudioTracks).flatMap { $0.isEmpty ? nil : $0 } ?? audioTracks
        SharedOutputCoordinator.shared.noteSourceChannels(
            audioPick.flatMap { i in pickTracks.first { $0.id == i }?.channels }.flatMap { $0 > 0 ? $0 : nil },
            for: ObjectIdentifier(self))
        logAudibleReadback(host: host); armAudioMenuPicks(host: host)
    }

    private func configureNativeSessionCallbacks(on session: HLSVideoEngine, generation: UInt64) {
        func onCurrentSession(_ body: @escaping @MainActor @Sendable (AetherEngine, HLSVideoEngine) async -> Void) -> @Sendable () -> Void {
            { [weak self, weak session] in
                self?.hop(for: generation) { [weak self, weak session] in
                    guard let self, let session, self.nativeVideoSession === session else { return }
                    await body(self, session)
                }
            }
        }
        session.onFirstHDR10PlusDetected = { [weak self] in self?.hop(for: generation) { [weak self] in self?.handleHDR10PlusDetected() } }
        session.onDolbyVisionFoldState = { [weak self] s in self?.hop(for: generation) { [weak self] in guard let self, self.dolbyVisionFoldState != s else { return }; self.dolbyVisionFoldState = s } }
        session.onAudioPipelineDescriptionChanged = { [weak self] l in self?.hop(for: generation) { [weak self] in self?.activeAudioDecoder = l } }
        installPlaylistShiftRelay(on: session, generation: generation)
        session.onSeekStateChanged = { [weak self] inFlight, playlistTime in
            self?.hop(for: generation) { [weak self] in
                guard let self else { return }
                self.setNativeScrubSeek(inFlight: inFlight, target: playlistTime.map { self.displaySeconds(forPlaylistSeconds: $0) })
            }
        }
        session.onNetworkPhaseChanged = { [weak self] p in self?.hop(for: generation) { [weak self] in self?.setReaderNetworkPhase(p) } }
        session.currentPlaybackPositionProvider = { [renderedPositionMirror] in renderedPositionMirror.get() }
        session.playIntentProvider = { [playIntentMirror] in playIntentMirror.get() }
        session.hasStartedRenderingProvider = { [hasRenderedFirstFrameMirror] in hasRenderedFirstFrameMirror.get() }
        session.consumerBufferedSecondsProvider = { [consumerContiguousBufferMirror] in consumerContiguousBufferMirror.get() }
        session.readAheadLimitProvider = { [readAheadLimitMirror] in readAheadLimitMirror.get() }
        session.recoverySeekTargetProvider = { [recoverySeekTargetMirror] in recoverySeekTargetMirror.get() }
        session.onDamagedStretch = { [weak self] f, r in self?.hop(for: generation) { [weak self] in self?.noteDamagedStretch(fromSourceSeconds: f, resumeSourceSeconds: r) } }
        session.onSkipPastDamage = { [weak self] src in
            self?.hop(for: generation) { [weak self] in
                guard let self else { return }
                await self.seek(to: PresentationAxis.display(sourcePTS: src, origin: self.displayOrigin(forShift: self.playlistShiftSeconds)))
            }
        }
        session.onConsumerReengageNeeded = { [weak self] position in
            self?.hop(for: generation) { [weak self] in
                guard let self else { return }
                self.reengageStalledConsumer(position: position, trigger: "wedge re-anchor")
                let fetchesAfterNudge = self.nativeVideoSession?.mediaFetchCountSnapshot ?? 0, nudgedAt = Date()
                self.stallReengageTask?.cancel()
                self.stallReengageTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(Self.stallReengageGraceSeconds * 1_000_000_000))
                    guard !Task.isCancelled, let self, (self.nativeVideoSession?.mediaFetchCountSnapshot ?? 0) == fetchesAfterNudge,
                          let player = self.currentAVPlayer, player.timeControlStatus == .waitingToPlayAtSpecifiedRate, player.currentItem?.status != .failed,
                          await self.stage2HoldAllowsReload(player: player, since: nudgedAt, fetchesBaseline: fetchesAfterNudge, rung: "wedge stage-2", stillCurrent: { true }) else { return }
                    self.reloadStalledConsumerItem(position: self.renderedPositionMirror.get())
                }
            }
        }
        session.onPlaylistShiftRebased = { [weak self] seconds, seamOutputSeconds in
            self?.hop(for: generation) { [weak self] in
                guard let self else { return }
                var map = self.presentationAxis; map.appendSeam(shiftSeconds: seconds, activatingAtItemSeconds: seamOutputSeconds); self.setPresentationAxis(map)
            }
        }
        session.onLiveSourceReopening = onCurrentSession { e, _ in e.endRecordingIfRunning(reason: .sourceReset) }
        if loadedOptions.hostRetriesExhaustedLiveReplay {
            session.onLiveSourceReplayExhausted = onCurrentSession { e, _ in e.noteLiveSourceGivenUp(); e.endRecordingIfRunning(reason: .sourceReset); e.liveSourceReplayExhausted.send() }
        }
        session.onLivePlaylistRenewal = onCurrentSession { e, s in
            guard let oldURL = (e.currentAVPlayer?.currentItem?.asset as? AVURLAsset)?.url, let url = s.renewedLivePlaylistURL(replacing: oldURL), url != oldURL else { return }
            e.stallReengageTask?.cancel(); e.stallReengageTask = nil; e.liveOutageResumeWatcher?.cancel(); e.liveOutageResumeWatcher = nil; s.clearLiveOutageEndlist()
            e.reloadStalledConsumerItem(position: e.renderedPositionMirror.get(), allowPausedConsumer: true, liveRejoinOverride: e.currentTime, replacementURL: url)
        }
        session.onLiveSourceReset = { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session else { EngineLog.emitLazy("[AetherEngine] onLiveSourceReset dropped: self/session deallocated", category: .session); return }
                guard self.nativeVideoSession === session else { EngineLog.emitLazy("[AetherEngine] onLiveSourceReset dropped: session superseded (not current)", category: .session); return }
                EngineLog.emitLazy("[AetherEngine] onLiveSourceReset -> publishing liveSourceReset to host", category: .session)
                self.noteLiveSourceGivenUp(); self.endRecordingIfRunning(reason: .sourceReset); self.liveSourceReset.send()
            }
        }
        session.onLiveJoinWithoutEntryPoint = { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.nativeVideoSession === session else { return }
                let req = SoftwarePathEscalation.Request(domain: SoftwarePathEscalation.liveJoinErrorDomain, code: 0,
                                                         message: "live join found no entry point the native route can open", positionSeconds: 0)
                guard SoftwarePathEscalation.shouldEscalate(errorDomain: req.domain, availability: self.currentEscalationAvailability) else {
                    EngineLog.emitLazy("[AetherEngine] AE#627 software path not on offer for this session; handing the join failure to the host", category: .session)
                    session.giveUpLiveJoinWithoutEntryPoint(); return
                }
                await self.escalateToSoftwarePath(req, expectedGeneration: generation)
            }
        }
        session.onLiveAudioDecodesNothing = { [weak self, weak session] idx, summary in
            Task { @MainActor in guard let self, let session, self.nativeVideoSession === session else { return }; await self.dropUndecodableLiveAudio(streamIndex: idx, bridgeSummary: summary) }
        }
        session.onVODVideoConfigurationChanged = { [weak self, weak session] epoch, summary in
            Task { @MainActor in guard let self, let session else { return }; await self.handleVODVideoConfigurationChange(session: session, epoch: epoch, summary: summary, generation: generation) }
        }
        session.onVODSourceFailed = { [weak self, weak session] code, reason, kind in
            Task { @MainActor in
                guard let self, let session, self.nativeVideoSession === session else {
                    EngineLog.emitLazy("[AetherEngine] onVODSourceFailed dropped: session superseded or deallocated", category: .session); return
                }
                self.publishError(HLSVideoEngine.VODSourceFailure(code: code, reason: reason, kind: kind).errorInfo)
            }
        }
    }

    private func configureNativeSubtitles(on session: HLSVideoEngine, startPosition: Double?) {
        var textTracks = subtitleTracks.filter { !Self.isBitmapSubtitleCodec($0.codec) && !Self.isEmbeddedClosedCaptionCodec($0.codec) && (!$0.isExternal || !loadedOptions.isLive) }
        if let idx = AetherEngine.bestLanguageMatchIndex(languages: textTracks.map(\.language), preferredLanguages: loadedOptions.nativeSubtitlePreferredLanguages,
                                                         kind: .subtitle, secondaryRank: { AetherEngine.subtitlePickRank(textTracks[$0]) }), idx != 0 {
            textTracks.insert(textTracks.remove(at: idx), at: 0)
        }
        nativeSubtitleTrackTable = textTracks.map {
            NativeSubtitleTrackEntry(sourceStreamIndex: $0.isExternal ? nil : $0.id, externalID: $0.isExternal ? $0.id : nil,
                                     language: $0.language, isForced: $0.isForced, title: $0.sourceTitle, isHearingImpaired: $0.isHearingImpaired)
        }
        let bitmapEntries = Self.bitmapOCRSubtitleEntries(from: subtitleTracks, isLive: loadedOptions.isLive), ccTrack = demuxableClosedCaptionTrack
        let ccName = ccTrack.map { $0.language.map { "CC (\($0))" } ?? "Closed Captions" }
        let combinedInfos = Self.nativeSubtitleRenditionInfos(for: nativeSubtitleTrackTable + bitmapEntries, reserving: ccName)
        let renditionInfos = Array(combinedInfos.prefix(nativeSubtitleTrackTable.count)), bitmapInfos = Array(combinedInfos.suffix(bitmapEntries.count))
        nativeSubtitleTracks = renditionInfos.enumerated().map { NativeSubtitleTrack(ordinal: $0, language: $1.language, displayName: $1.name) }
        let hasCC608 = ccTrack != nil, hasBitmapOCR = !bitmapEntries.isEmpty
        session.enableNativeSubtitleTrackForSession = loadedOptions.prepareNativeSubtitles && (!nativeSubtitleTrackTable.isEmpty || hasCC608 || hasBitmapOCR)
        session.preserveASSMarkupForSubtitleTap = loadedOptions.preserveASSMarkup; session.teletextPageForSubtitleTap = loadedOptions.teletextPage
        EngineLog.emitLazy("[AetherEngine] native subtitles: prepare=\(loadedOptions.prepareNativeSubtitles) eager=\(loadedOptions.eagerNativeSubtitleReaders) textTracks=\(nativeSubtitleTrackTable.count) bitmapOCR=\(bitmapEntries.count) enable=\(session.enableNativeSubtitleTrackForSession)", category: .engine)
        setupClosedCaptionTapIfNeeded(session: session)
        guard session.enableNativeSubtitleTrackForSession, !nativeSubtitleTrackTable.isEmpty || hasCC608 || hasBitmapOCR else { return }

        session.nativeSubtitleCueStoresForSession = nativeSubtitleTrackTable.map { _ in NativeSubtitleCueStore() }
        session.nativeSubtitleLanguagesForSession = nativeSubtitleTrackTable.map(\.language)
        session.nativeSubtitleRenditionInfosForSession = renditionInfos
        session.nativeSubtitleSourceStreamIndicesForSession = nativeSubtitleTrackTable.map { $0.sourceStreamIndex.map(Int32.init) }
        let defaultOrdinal = AetherEngine.bestLanguageMatchIndex(languages: nativeSubtitleTrackTable.map(\.language), preferredLanguages: loadedOptions.nativeSubtitlePreferredLanguages, kind: .subtitle) ?? 0
        session.nativeSubtitleDefaultOrdinal = defaultOrdinal; nativeSubtitleDefaultOrdinal = defaultOrdinal

        func appendExtra(store: NativeSubtitleCueStore, entry: NativeSubtitleTrackEntry, info: NativeSubtitleRenditionInfo, streamIndex: Int32?) {
            let ordinal = session.nativeSubtitleCueStoresForSession.count
            session.nativeSubtitleCueStoresForSession.append(store); session.nativeSubtitleLanguagesForSession.append(entry.language)
            session.nativeSubtitleRenditionInfosForSession.append(info); session.nativeSubtitleSourceStreamIndicesForSession.append(streamIndex)
            nativeSubtitleTrackTable.append(entry); nativeSubtitleTracks.append(NativeSubtitleTrack(ordinal: ordinal, language: entry.language, displayName: info.name))
        }
        if let ccTrack, let ccName {
            let ccStore = NativeSubtitleCueStore(); ccNativeStore = ccStore
            appendExtra(store: ccStore, entry: NativeSubtitleTrackEntry(sourceStreamIndex: ccTrack.id, language: ccTrack.language),
                        info: NativeSubtitleRenditionInfo(language: ccTrack.language, name: ccName, isForced: false), streamIndex: Int32(ccTrack.id))
        }
        for (i, entry) in bitmapEntries.enumerated() { appendExtra(store: NativeSubtitleCueStore(fillsOnDemand: true), entry: entry, info: bitmapInfos[i], streamIndex: nil) }
        session.nativeSubtitleWholeProgram = false; session.subtitleStreamStartSeconds = startPosition ?? 0
        EngineLog.emitLazy("[AetherEngine] native subtitle default ordinal=\(defaultOrdinal) wholeProgram=\(session.nativeSubtitleWholeProgram) prefLangs=\(loadedOptions.nativeSubtitlePreferredLanguages) trackLangs=\(nativeSubtitleTrackTable.map { $0.language ?? "?" })", category: .engine)
    }

    private func armNativeSubtitleReadersIfNeeded(on session: HLSVideoEngine, url: URL, startPosition: Double?) {
        guard session.enableNativeSubtitleTrackForSession else { return }
        let stores = session.nativeSubtitleCueStoresForSession; guard !stores.isEmpty else { return }
        stores.forEach { $0.setShiftSeconds(session.playlistShiftSeconds) }
        nativeSubtitleReaderParams = (url: url, stores: stores); startExternalNativeStoreFill(session: session)
        let tapArmed = session.nativeSubtitleSourceStreamIndicesForSession.contains { $0 != nil }
        if loadedOptions.eagerNativeSubtitleReaders && !tapArmed {
            let readEOF = !loadedOptions.isLive
            startNativeSubtitleReaders(url: url, stores: stores, readToEOF: readEOF, startAtSeconds: startPosition ?? 0)
            EngineLog.emitLazy("[AetherEngine] native subtitle eager readers started: stores=\(stores.count) readToEOF=\(readEOF) startAt=\(String(format: "%.1f", startPosition ?? 0))", category: .engine)
        } else if tapArmed {
            EngineLog.emitLazy("[AetherEngine] pump tap active; eager readers skipped (lazy reader covers the select burst)", category: .engine)
        }
    }
}

// MARK: - Audio Session Activation

extension AetherEngine {
    func ownSourceChannels(audioSourceStreamIndex: Int32? = nil) -> Int? {
        let idx = audioSourceStreamIndex.flatMap { Int(exactly: $0) } ?? activeAudioTrackIndex
        return idx.flatMap { i in audioTracks.first(where: { $0.id == i }) }.flatMap { $0.channels > 0 ? $0.channels : nil }
    }

    func activateRendererAudioSession(audioSourceStreamIndex: Int32? = nil) async {
        guard rendererAudioSessionActivationEnabled else { return }
        #if DEBUG
        rendererAudioActivationForTesting?()
        #endif
        #if os(iOS) || os(tvOS)
        let sourceChannels = ownSourceChannels(audioSourceStreamIndex: audioSourceStreamIndex)
        SharedOutputCoordinator.shared.noteSourceChannels(sourceChannels, for: ObjectIdentifier(self))
        let preferred = SharedOutputCoordinator.shared.preferredSourceChannels ?? sourceChannels
        holdRendererChannelPreference()
        await performRendererAudioSessionActivation { AetherEngine.applyRendererAudioSession(sourceChannels: preferred) }
        #endif
    }

    func performRendererAudioSessionActivation(_ operation: @escaping @Sendable () async -> Void) async {
        guard rendererAudioSessionActivationEnabled else { return }
        await enqueueAudioSessionTransition(operation).value
    }

    #if os(iOS) || os(tvOS)
    nonisolated static func applyRendererAudioSession(sourceChannels: Int?) {
        let session = AVAudioSession.sharedInstance()
        do { try session.setActive(true) } catch { EngineLog.emitLazy("[AetherEngine] activateRendererAudioSession error: \(error)", category: .engine) }
        let maxCh = session.maximumOutputNumberOfChannels
        if let prefCh = channelPreferenceTarget(preferredNow: session.preferredOutputNumberOfChannels, sourceChannels: sourceChannels,
                                                maxOutput: maxCh, route: channelPreferenceRouteIdentity(session), landed: ChannelPreferenceLedger.shared.landed) {
            writeRendererChannelPreference(wanted: prefCh, maxOutput: maxCh, reason: "renderer activation")
        }
        EngineLog.emitLazy("[AetherEngine] renderer audio session active: sourceCh=\(sourceChannels?.formatted() ?? "unknown") maxChannels=\(maxCh) preferred=\(session.preferredOutputNumberOfChannels) output=\(session.outputNumberOfChannels)", category: .engine)
    }
    #endif

    func startSoftwareAudioOutputAfterPlayGate(audioSourceStreamIndex: Int32?, gateHeldMs: Int) async {
        if rendererAudioSessionActivationEnabled {
            EngineLog.emitLazy("[AetherEngine] AE#1099: software load activates the renderer audio session after the play gate (gate held \(gateHeldMs)ms)", category: .engine)
        }
        await activateRendererAudioSession(audioSourceStreamIndex: audioSourceStreamIndex)
    }

    func activateNativeAudioSession(_ occasion: String) async {
        guard nativeAudioSessionActivationEnabled else { return }
        #if DEBUG
        nativeAudioActivationForTesting?()
        #endif
        EngineLog.emitLazy("[AetherEngine] AE#1110: native path activates the audio session (\(occasion))", category: .engine)
        #if os(iOS) || os(tvOS)
        await enqueueAudioSessionTransition {
            do { try AVAudioSession.sharedInstance().setActive(true) }
            catch { EngineLog.emitLazy("[AetherEngine] AE#1110: native audio session activation error: \(error)", category: .engine) }
        }.value
        #endif
    }
}

// MARK: - Software & Audio Host Loaders

extension AetherEngine {
    private nonisolated static func openOrAdoptDemuxer(
        preopened: Demuxer?, url: URL, headers: [String: String], profile: DemuxerOpenProfile,
        isLive: Bool, networkPhaseSink: @escaping @Sendable (ReaderNetworkPhase) -> Void
    ) throws -> Demuxer {
        let dem: Demuxer
        if let preopened { dem = preopened } else { dem = Demuxer(); try dem.open(url: url, extraHeaders: headers, profile: profile, isLive: isLive) }
        dem.onNetworkPhaseChanged = networkPhaseSink
        if !isLive { dem.loadIndexForAmbiguousDuration() }
        return dem
    }

    private func runDetachedDemuxerLoad(
        preopened: inout Demuxer?, url: URL, headers: [String: String], isLive: Bool, generation: UInt64,
        onLoad: @escaping @Sendable (Demuxer) async throws -> Void,
        afterLoad: (@MainActor () async -> Void)? = nil, cleanup: @MainActor () -> Void
    ) async throws {
        let openProfile = playbackOpenProfile(options: loadedOptions)
        let networkPhaseSink: @Sendable (ReaderNetworkPhase) -> Void = { [weak self] p in self?.hop(for: generation) { [weak self] in self?.setReaderNetworkPhase(p) } }
        if loadGeneration == generation { recordStartupCheckpoint(.sessionConstructed) }
        let handedOff = preopened; preopened = nil
        do {
            try await BlockingWork.detached(priority: .userInitiated) { [handedOff, url, headers, openProfile, isLive, networkPhaseSink, onLoad] in
                try await onLoad(try Self.openOrAdoptDemuxer(preopened: handedOff, url: url, headers: headers, profile: openProfile, isLive: isLive, networkPhaseSink: networkPhaseSink))
            }.value
            if loadGeneration != generation || Task.isCancelled { cleanup(); try checkLoadCurrent(generation); throw CancellationError() }
            if let afterLoad { await afterLoad() }
            if loadGeneration != generation || Task.isCancelled { cleanup(); try checkLoadCurrent(generation); throw CancellationError() }
        } catch { cleanup(); throw error }
    }

    func loadSoftware(
        url: URL, sourceHTTPHeaders: [String: String] = [:], startPosition: Double?, audioSourceStreamIndex: Int32?,
        isLive: Bool = false, dvrWindowSeconds: Double? = nil, preopenedDemuxer: Demuxer?,
        requiresDeinterlaceWarmup: Bool, inverseTelecine: Bool = false, autostarts: Bool,
        generation: UInt64, elType: String? = nil, audioOutputWaitsForPlayGate: Bool = false
    ) async throws {
        var unconsumedDemuxer = preopenedDemuxer
        defer { if let dem = unconsumedDemuxer { dem.markClosed(); BlockingWork.detached { dem.close() } } }
        if let hook = beforeSoftwareHostBuildForTesting { await hook() }
        try checkLoadCurrent(generation)
        (customReader as? LiveIngestSourceInfo)?.companionAudioReader?.close()
        sessionCacheStatusToken &+= 1; diagnostics.sessionCacheStatus = .inactive

        // Overlap Metal deinterlace warm-up with audio-session activation, host setup, and demuxer load.
        let deinterlaceMode = loadedOptions.deinterlaceMode
        let warmupTask: Task<DeinterlaceHardwareWarmup.Outcome?, Never>? =
            (deinterlaceMode == .auto && requiresDeinterlaceWarmup)
            ? BlockingWork.detached(priority: .userInitiated) {
                await DeinterlaceHardwareWarmup.shared.waitIfNeeded(for: deinterlaceMode, sourceIsInterlaced: true)
            } : nil
        defer { warmupTask?.cancel() }

        if !audioOutputWaitsForPlayGate { await activateRendererAudioSession(audioSourceStreamIndex: audioSourceStreamIndex); try checkLoadCurrent(generation) }

        let host = SoftwarePlaybackHost(videoGravity: effectiveVideoGravity); extractorYieldState.activatePipeline()
        let upscaleRebuild = UpscaleRouteDecision.forRebuild(
            sessionPlan: sourceUpscalePlan, optionOn: sourceUpscalePlan.map { UpscaleSizePolicy(loadedOptions).covers($0) } ?? false, disabled: sourceUpscaleDisabled)
        let processingRebuild = VideoProcessingRouteDecision.forRebuild(
            sessionPlan: sourceVideoProcessingPlan, optionOn: loadedOptions.videoProcessing != nil, disabled: sourceVideoProcessingDisabled)
        host.configuredDVProfile = sourceDVProfile; host.dolbyVisionHandling = sessionDolbyVisionHandling
        host.preferDualLayerDolbyVision = loadedOptions.preferDualLayerDolbyVision; host.stripsHDR10Plus = loadedOptions.hdr10PlusHandling == .strip
        host.upscalePlan = upscaleRebuild.plan; host.upscaleSizePolicy = UpscaleSizePolicy(loadedOptions)
        host.videoProcessingPlan = processingRebuild.plan; host.elType = elType ?? sourceElType
        host.objectAudioRendering = loadedOptions.objectAudioRendering; host.rendersDTSXObjectAudio = loadedOptions.rendersDTSXObjectAudio
        host.setAudioDelay(loadedOptions.audioDelaySeconds); host.audioShaping = loadedOptions.audioShaping; host.audioBridgeMode = loadedOptions.audioBridgeMode
        if isLive {
            host.liveEdgeCushionSeconds = loadedOptions.liveEdgeCushionSeconds
            host.liveSourcePlacesStart = loadedOptions.liveSourcePlacesStart
        }
        if isLive, let ingest = customReader as? LiveIngestSourceInfo {
            host.liveDeliveryUnit = { [weak ingest] in SoftwareLiveHoldback.deliveryUnit(segmentDuration: ingest?.upstreamSegmentDurationSeconds, closedCadence: ingest?.closedLiveCadenceSeconds) }
            host.liveSourceEndedAtSeam = { [weak ingest] in ingest?.endedAtCarriageSeam ?? false }
            host.onLiveSourceSeam = { [weak self] in
                EngineLog.emitLazy("[AetherEngine] software live source ended at a changed fMP4 init section; publishing liveSourceReset to host", category: .engine)
                self?.liveSourceReset.send()
            }
        }
        host.deinterlaceConfig = DeinterlaceConfig(mode: loadedOptions.deinterlaceMode, fieldRate: loadedOptions.deinterlaceFieldRate, inverseTelecine: inverseTelecine, decomb: loadedOptions.deinterlaceDecomb)
        host.prefersVideoToolbox = loadedOptions.softwarePathHardwareDecode
        host.onFirstHDR10PlusDetected = { [weak self, weak host] in Task { @MainActor in guard let self, let host, self.softwareHost === host else { return }; self.handleHDR10PlusDetected() } }
        host.onDecodedVideoFormat = { [weak self, weak host] f in Task { @MainActor in guard let self, let host, self.softwareHost === host else { return }; self.decodedVideoFormat = f } }
        host.onClockHoldTransition = { [weak self, weak host] t in Task { @MainActor in guard let self, let host, self.softwareHost === host else { return }; self.applyClockHoldTransition(t) } }
        host.onClockSessionZero = { [weak self, weak host] z in Task { @MainActor in guard let self, let host, self.softwareHost === host else { return }; self.softwareClockSessionZero = z; self.republishMediaChapters() } }

        self.softwareHost = host; noteVideoPresentationToHost(); startSoftwareNowPlaying()
        armHeldPictureRelease(onSoftwareHost: host); host.setVideoFrameTimeObserver(softwareVideoFrameTimeObserver)
        hasTransportRolled = true; if softwareDisplaySize != nil { softwareDisplaySize = nil }
        let binding = bindHostDelegate(host, mode: .software, generation: generation, settlePausedAtReadiness: Self.readinessSettlesPaused(autostarts: autostarts),
                                       cancellables: &softwareCancellables, getDelegate: { $0.hostDelegate }, setDelegate: { $0.hostDelegate = $1 })
        binding.defersReadyUntilWarmup = (warmupTask != nil)

        softwarePiPSource = SoftwarePiPSource(layer: host.displayLayer, isLive: isLive, engine: self)
        Publishers.CombineLatest($subtitleCues, $secondarySubtitleCues).sink { [weak self, weak host] p, s in
            guard let self, let host else { return }
            host.updateSubtitleCompositor(cues: self.softwarePiPSubtitleCues(primary: p, secondary: s), enabled: self.pictureInPictureActive, delaySeconds: self.softwareSubtitleDelaySeconds)
        }.store(in: &softwareCancellables)

        closedCaptionTap = nil; ccCueSnapshot = []; ccLastSnapshotSeq = 0; ccNativeStore = nil
        if demuxableClosedCaptionTrack == nil {
            let ccTap = ClosedCaptionTap(engine: self, ccStreamIndex: Int32(Self.a53ClosedCaptionTrackID)); closedCaptionTap = ccTap
            host.onA53Captions = { [weak ccTap] triplets, pts in ccTap?.ingestA53Ordered(triplets, ptsSeconds: pts) }
        }
        applyDesiredVolume(to: host); applyDesiredRate(to: host)
        let packetStore = SubtitlePacketStore(); softwareSubtitlePacketStore = packetStore
        host.teletextPageForSubtitleTap = loadedOptions.teletextPage
        host.subtitleTapSink = { packetStore.harvest(streamIndex: $0, packet: $1, timeBase: $2, assembleSplitDisplaySets: $3) }
        host.subtitleHeaderEventSink = { packetStore.seedHeaderEvents(from: $0) }
        playlistShiftSeconds = 0; setPresentationAxis(PresentationAxisMap())

        let forwardBufferSegments = loadedOptions.forwardBufferSegments, sessionCacheByteBudget = loadedOptions.sessionCacheByteBudget
        let packetCacheStorage = loadedOptions.softwarePacketCacheStorage, dvrRetention = loadedOptions.softwareDVRRetention, liveDVRByteBudget = loadedOptions.liveDVRByteBudget
        try await runDetachedDemuxerLoad(
            preopened: &unconsumedDemuxer, url: url, headers: sourceHTTPHeaders, isLive: isLive, generation: generation,
            onLoad: { dem in
                try await host.load(demuxer: dem, startPosition: startPosition, audioSourceStreamIndex: audioSourceStreamIndex, isLive: isLive,
                                    dvrWindowSeconds: dvrWindowSeconds, dvrRetention: dvrRetention, liveDVRByteBudget: liveDVRByteBudget,
                                    forwardBufferSegments: forwardBufferSegments, packetCacheStorage: packetCacheStorage, sessionCacheByteBudget: sessionCacheByteBudget)
            },
            afterLoad: {
                guard let warmupTask else { return }
                let waitStarted = DispatchTime.now()
                if let outcome = await withTaskCancellationHandler(operation: { await warmupTask.value }, onCancel: { warmupTask.cancel() }) {
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - waitStarted.uptimeNanoseconds) / 1e9
                    if elapsed >= 0.05 { EngineLog.emitLazy("[AetherEngine] software load waited \(String(format: "%.3f", elapsed))s for hardware deinterlace warm-up (\(outcome.rawValue))", category: .swPlayback) }
                }
                guard self.loadGeneration == generation, !Task.isCancelled, binding.isActive else { return }
                binding.defersReadyUntilWarmup = false
                if binding.deferredReady {
                    binding.deferredReady = false
                    self.handleHostReady(true, settlePausedAtReadiness: binding.settlePausedAtReadiness)
                }
            },
            cleanup: {
                host.hostDelegate = nil
                if let dem = host.stopDetachingDemuxer() { BlockingWork.detached { dem.close() } }
                if self.softwareHost === host { self.softwareCancellables.removeAll(); self.softwareHost = nil }
            })

        isSourceSeekable = host.openedSourceIsSeekable
        let hostFormat = Self.softwareRouteDisplayFormat(
            host.presentedVideoFormat, displayCapabilities: (sessionObservedDisplayCaps ?? Self.displayCapabilities).assertingDolbyVision(loadedOptions.panelPresentsDolbyVision),
            perModeCapabilitiesObservable: Self.perModeDisplayCapabilitiesObservable)
        routeVideoFormat = sourceCarriesHDR10PlusMetadata ? Self.hdr10PlusUpgradedFormat(hostFormat) : hostFormat
        #if DEBUG
        softwareHostLoadedForTesting?(host)
        #endif
        if let status = upscaleRebuild.status { activeUpscale = status }; wireUpscaleStatus(from: host)
        if let status = processingRebuild.status { activeVideoProcessing = status }; wireVideoProcessingStatus(from: host)
        if !audioOutputWaitsForPlayGate { followAtmosOutput() }
    }

    func loadAudio(
        url: URL, sourceHTTPHeaders: [String: String] = [:], startPosition: Double?,
        audioSourceStreamIndex: Int32?, preopenedDemuxer: Demuxer?, generation: UInt64
    ) async throws {
        var unconsumedDemuxer = preopenedDemuxer
        defer { if let dem = unconsumedDemuxer { dem.markClosed(); BlockingWork.detached { dem.close() } } }
        if let hook = beforeAudioHostBuildForTesting { await hook() }
        await activateRendererAudioSession(audioSourceStreamIndex: audioSourceStreamIndex); try checkLoadCurrent(generation)
        let host = AudioPlaybackHost()
        host.audioShaping = loadedOptions.audioShaping; host.audioBridgeMode = loadedOptions.audioBridgeMode; host.normalizationGainDB = loadedOptions.normalizationGainDB
        self.audioHost = host; startNowPlayingPublisher(.audioFFmpeg, sessionCenter: nil)
        applyDesiredVolume(to: host); applyDesiredRate(to: host); playlistShiftSeconds = 0; setPresentationAxis(PresentationAxisMap())

        audioCancellables.removeAll()
        host.$currentTime.sink { [weak self] v in self?.clock.update(currentTime: v, sourceTime: v, bufferedPosition: v) }.store(in: &audioCancellables)
        hasTransportRolled = true
        wireCommonHostSinks(duration: host.$duration, isReady: host.$isReady, failure: host.$failure, didReachEnd: host.$didReachEnd, storeIn: &audioCancellables)

        try await runDetachedDemuxerLoad(
            preopened: &unconsumedDemuxer, url: url, headers: sourceHTTPHeaders, isLive: false, generation: generation,
            onLoad: { dem in try await host.load(demuxer: dem, startPosition: startPosition, audioSourceStreamIndex: audioSourceStreamIndex) },
            cleanup: { if let dem = host.stopDetachingDemuxer() { BlockingWork.detached { dem.close() } }; if self.audioHost === host { self.audioCancellables.removeAll(); self.audioHost = nil } })
    }

    func loadAudioNative(url: URL, startPosition: Double?, httpHeaders: [String: String], generation: UInt64) async throws {
        await activateRendererAudioSession(); try checkLoadCurrent(generation)
        let ownsNowPlaying = Self.ownsNowPlaying(hostOptIn: true, role: loadedOptions.sharedOutputRole)
        let host = audioAVPlayerHost ?? AudioAVPlayerHost(ownsNowPlaying: ownsNowPlaying)
        host.ownsNowPlaying = ownsNowPlaying; self.audioAVPlayerHost = host
        applyDesiredVolume(to: host); audioAVPlayerActive = true; applyDesiredRate(to: host)
        playlistShiftSeconds = 0; setPresentationAxis(PresentationAxisMap())
        host.becomeActiveNowPlaying(); host.setExternalMetadata(pendingExternalMetadata)
        #if os(iOS) || os(tvOS) || os(visionOS)
        host.setNowPlayingInfo(pendingAudioNowPlayingInfo)
        startNowPlayingPublisher(.audioAVPlayer, sessionCenter: host.nowPlayingSession.remoteCommandCenter)
        #else
        startNowPlayingPublisher(.audioAVPlayer, sessionCenter: nil)
        #endif

        audioNativeCancellables.removeAll()
        host.$currentTime.sink { [weak self] v in self?.clock.update(currentTime: v, sourceTime: v) }.store(in: &audioNativeCancellables)
        hasTransportRolled = true
        wireCommonHostSinks(duration: host.$duration, isReady: host.$isReady, failure: host.$failure, didReachEnd: host.$didReachEnd, storeIn: &audioNativeCancellables)
        host.$isRebuffering.sink { [weak self] rebuffering in
            guard let self else { return }; if case .error = self.state { return }; self.setBufferingIfChanged(self.state == .playing && rebuffering)
        }.store(in: &audioNativeCancellables)

        try checkLoadCurrent(generation); recordStartupCheckpoint(.sessionConstructed)
        host.normalizationGainDB = loadedOptions.normalizationGainDB
        try await host.load(url: url, startPosition: startPosition, httpHeaders: httpHeaders)
        try checkLoadCurrent(generation)
    }

    func syncPublishedAudioStateFromNativeSession() {
        guard let session = nativeVideoSession else { return }
        let sideTracks = session.companionAudioTracks; if !sideTracks.isEmpty { audioTracks = sideTracks; applyConfirmedTrackFlags() }
        let active = session.activeAudioSourceStreamIndex, resolved: Int? = active >= 0 ? Int(active) : nil
        if activeAudioTrackIndex != resolved {
            EngineLog.emitLazy("[AetherEngine] published active audio reconciled to the session's real pick: \(resolved.map(String.init) ?? "nil") (was \(activeAudioTrackIndex.map(String.init) ?? "nil"))", category: .engine)
            activeAudioTrackIndex = resolved
        }
        if session.audioIsConfirmedDTSX, active >= 0 { recordConfirmedDTSX(streamIndex: active) }
    }
}

// MARK: - Session-Preserving Reload & Shared Reopen/Restore Helpers

extension AetherEngine {
    private struct SubtitleRebuildSnapshot {
        let embeddedStream: Int32
        let sidecarURL: URL?
        let sidecarHeaders: [String: String]?
        let activeTrack: Int?
        let reapplyOrdinal: Int?
        let reapplyMatchesActiveTrack: Bool
        let markerOrdinal: Int?
        let secondary: (externalID: Int?, sidecarURL: URL?, embeddedIndex: Int32, sidecarHeaders: [String: String]?)
        var sourceTime: Double
        var preservedImageCues: [SubtitleCue]
    }

    private struct ReopenedDiscMetadata {
        var titles: [TitleInfo] = []
        var chapters: [ChapterInfo] = []
        var selectedTitleID: Int? = nil
        var audioTracks: [TrackInfo] = []
        var subtitleTracks: [TrackInfo] = []
        var startSeconds: Double = 0
        init(from demuxer: Demuxer?) {
            guard let pre = demuxer else { return }
            titles = pre.discTitleInfos(); guard !titles.isEmpty else { return }
            chapters = pre.discChapterInfos(); selectedTitleID = pre.selectedDiscTitleID
            audioTracks = pre.audioTrackInfos(); subtitleTracks = pre.subtitleTrackInfos(); startSeconds = pre.resolvedSourceStartOrigin
        }
    }

    private func captureSubtitleRebuildSnapshot(resumeAt: Double) -> SubtitleRebuildSnapshot {
        let sidecar: URL? = isSubtitleActive && activeEmbeddedSubtitleStreamIndex < 0 ? loadedSidecarURL : nil
        let sourceTime = PresentationAxis.source(displayTime: resumeAt, origin: sourcePresentationOrigin)
        return SubtitleRebuildSnapshot(
            embeddedStream: activeEmbeddedSubtitleStreamIndex, sidecarURL: sidecar, sidecarHeaders: sidecar == nil ? nil : loadedSidecarHeaders,
            activeTrack: activeSubtitleTrackIndex, reapplyOrdinal: nativeSubtitleReapplyOrdinal,
            reapplyMatchesActiveTrack: currentReapplyOrdinalMatchesActiveTrack(), markerOrdinal: nativeSubtitleMarkerOrdinal,
            secondary: secondarySelectionForRebuild, sourceTime: sourceTime, preservedImageCues: Self.activeImageCues(in: subtitleCues, at: sourceTime))
    }

    private func restoreSubtitleRebuildSnapshot(_ snap: SubtitleRebuildSnapshot) {
        if let sidecar = snap.sidecarURL {
            if let active = snap.activeTrack, externalSubtitleRegistry[active] != nil { selectSubtitleTrack(index: active, startAt: snap.sourceTime) }
            else { selectSidecarSubtitle(url: sidecar, httpHeaders: snap.sidecarHeaders) }
        } else if snap.embeddedStream >= 0 {
            selectSubtitleTrack(index: Int(snap.embeddedStream), startAt: snap.sourceTime)
            if !snap.preservedImageCues.isEmpty, subtitleCues.isEmpty { subtitleCues = snap.preservedImageCues }
        }
        restoreSecondarySubtitleAfterRebuild(externalID: snap.secondary.externalID, sidecarURL: snap.secondary.sidecarURL,
                                             sidecarHeaders: snap.secondary.sidecarHeaders, embeddedIndex: snap.secondary.embeddedIndex, startAt: snap.sourceTime)
        nativeSubtitleMarkerOrdinal = snap.markerOrdinal
        if let ordinal = Self.nativeOrdinalToReplay(previousOrdinal: snap.reapplyOrdinal, matchesActiveTrack: snap.reapplyMatchesActiveTrack,
                                                    previousActiveTrack: snap.activeTrack, currentOrdinal: nativeSubtitleReapplyOrdinal, table: nativeSubtitleTrackTable) {
            EngineLog.emitLazy("[AetherEngine] #170 re-applying native subtitle ordinal=\(ordinal) after audio-switch reload", category: .engine)
            applyNativeSubtitleSelection(track: ordinal)
        }
    }

    private enum ReloadReopenOutcome { case opened(Demuxer?), superseded, failed(Error) }

    private func reopenDemuxerForReload(
        url: URL, titleToReopen: Int?, profile: DemuxerOpenProfile, expectedGeneration gen: UInt64, previousAudioIndex: Int?
    ) async -> ReloadReopenOutcome {
        let label: String
        let openAction: @Sendable () throws -> Demuxer
        if isCustomSource, let reader = customReader {
            let hint = customFormatHint, isLiveReload = loadedOptions.isLive, discCacheKey = url.absoluteString
            label = "custom reader"
            openAction = { () throws -> Demuxer in
                let d = Demuxer()
                try d.open(reader: reader, formatHint: hint, profile: profile, isLive: isLiveReload, selectTitleID: titleToReopen, discCacheKey: discCacheKey)
                return d
            }
        } else if titleToReopen != nil {
            let headers = loadedOptions.httpHeaders; label = "disc URL"
            openAction = { () throws -> Demuxer in
                let d = Demuxer()
                try d.open(url: url, extraHeaders: headers, profile: profile, selectTitleID: titleToReopen)
                return d
            }
        } else { return .opened(nil) }

        let reopened: Demuxer
        do { reopened = try await BlockingWork.detached(priority: .userInitiated) { try openAction() }.value } catch {
            if loadGeneration != gen { EngineLog.emitLazy("[AetherEngine] reload superseded during \(label) reopen; unwinding", category: .engine); return .superseded }
            EngineLog.emitLazy("[AetherEngine] reload: \(label) reopen failed: \(error)", category: .engine)
            activeAudioTrackIndex = previousAudioIndex
            publishError(.reloadFailed, "Reload failed: \(error.localizedDescription)", underlying: error)
            return .failed(error)
        }
        if loadGeneration != gen {
            reopened.markClosed(); BlockingWork.detached { reopened.close() }
            EngineLog.emitLazy("[AetherEngine] reload superseded after \(label) reopen; unwinding", category: .engine)
            return .superseded
        }
        return .opened(reopened)
    }

    @discardableResult
    func reloadWithAudioOverride(
        url: URL, audioStreamIndex: Int32?, expectedGeneration: UInt64,
        discTitleIDOverride: Int? = nil, forcesTitleChange: Bool = false, resumeOverride: Double? = nil, resumePlaying: Bool? = nil,
        restoredDeinterlaceWarmupDecision: Bool? = nil, restoredInverseTelecine: Bool? = nil, keepsDisplayRefusedMediaRoute: Bool = false
    ) async -> Error? {
        guard loadGeneration == expectedGeneration, loadedURL != nil else {
            EngineLog.emitLazy("[AetherEngine] reload superseded before start; ignored", category: .engine); return nil
        }
        let url = urlForLiveReopen(of: url, site: "session rebuild")
        // #227 round 2: hold the AirPlay external-playback edge across every session-preserving rebuild.
        let wasPreservingSession = sessionPreservingReloadInFlight
        sessionPreservingReloadInFlight = true
        defer {
            sessionPreservingReloadInFlight = wasPreservingSession
            if AetherEngine.rebuildOwnsHeldExternalPlaybackEdge(wasAlreadyRebuilding: wasPreservingSession) {
                reconcileExternalPlaybackAfterReload()
            }
        }

        let outgoingDiscTitleID = activeDiscTitleID, titleToReopen = discTitleIDOverride ?? outgoingDiscTitleID
        let titleChanges = forcesTitleChange || titleToReopen != outgoingDiscTitleID
        var resumeAt = resumeOverride ?? positionForSessionRebuild
        var subtitles = captureSubtitleRebuildSnapshot(resumeAt: resumeAt)
        let previousSelectionCarry = beginNativeSubtitleSelectionCarry(subtitles.reapplyOrdinal)
        defer { endNativeSubtitleSelectionCarry(restoring: previousSelectionCarry) }
        EngineLog.emitLazy("[AetherEngine] reload begin: audioStream=\(audioStreamIndex.map(String.init) ?? "nil") resumeAt=\(String(format: "%.2f", resumeAt))s embeddedSub=\(subtitles.embeddedStream) sidecar=\(subtitles.sidecarURL?.lastPathComponent ?? "nil")", category: .engine)

        let resumesPlaying = resumePlaying ?? sessionRebuildResumesPlaying
        state = .loading; positionUnderReconstruction = resumeAt; transportIntentUnderReconstruction = resumesPlaying
        let previousAudioIndex = activeAudioTrackIndex, wasOnSoftwarePath = (playbackBackend == .software)
        let sessionTranscode = sessionVideoTranscodeCodec, preservedTranscodeRefusalAwaitsLoad = airPlayTranscodeRefusalAwaitsLoad
        let preferenceRoutesSoftware = VideoRoutingPolicy.usesSoftwarePath(routedSoftware: wasOnSoftwarePath, preferred: loadedOptions.preferredDecodePath)
        let preservedVideoTranscode = Self.transcodeCarriedByRebuild(
            sessionCodec: sessionTranscode, optionOn: loadedOptions.transcodesVideoForAirPlayReceiver, preferenceRoutesSoftware: preferenceRoutesSoftware,
            receiverRefusesCodec: sessionTranscode.map { codec -> Bool in
                Self.currentAirPlayReceiverUID().flatMap { airPlayReceiversRefusingTranscode[$0] }?.refuses(codec, at: Self.monotonicSeconds()) ?? false
            } ?? false)
        let preservedTranscodeReceiverAtLoad = preservedVideoTranscode != nil ? transcodeRouteReceiverAtLoad : nil
        let targetSoftwarePath = preferenceRoutesSoftware || (sessionTranscode != nil && preservedVideoTranscode == nil)
        if sessionTranscode != nil, preservedVideoTranscode == nil {
            EngineLog.emitLazy("[AirPlay] reload: the transcode route no longer applies to this session; rebuilding on the software host", category: .engine)
        }
        if targetSoftwarePath != wasOnSoftwarePath {
            EngineLog.emitLazy("[AetherEngine] #461: reload re-routing this session native -> software on the host's preference (custom source: \(isCustomSource))", category: .engine)
        }
        let preservedVideoCodec = lastDetectedVideoCodec, preservedRequiresDeinterlaceWarmup = restoredDeinterlaceWarmupDecision ?? lastRequiresDeinterlaceWarmup
        let preservedInverseTelecine = restoredInverseTelecine ?? lastInverseTelecine, reloadStart = DispatchTime.now()
        EngineLog.emitLazy("[AetherEngine] reload: stopInternal start", category: .engine)

        let mediaServicesWereReset = consumeMediaServicesReset(); claimSoftwarePathTakeover()
        let keepAudioSwitchItem = audioStreamIndex != nil && discTitleIDOverride == nil && !targetSoftwarePath && !mediaServicesWereReset && nativeHost?.avPlayer.currentItem != nil
        let holdsSoftwarePicture = audioStreamIndex != nil && discTitleIDOverride == nil && targetSoftwarePath && softwareHost != nil
        if keepAudioSwitchItem || holdsSoftwarePicture {
            if keepAudioSwitchItem { nativeHost?.pause() }
            let heldGeneration = loadGeneration; await holdPictureAcrossItemSwap()
            guard loadGeneration == heldGeneration else { releaseHeldPicture(reason: "rebuild superseded"); return nil }
        }
        let keepsStashedSeek = Self.rebuildKeepsStashedSeek(
            pendingPreReadySeek, hostSeekOpen: hostSeekStashedDuringLoad, isLive: loadedOptions.isLive, resumeOverride: resumeOverride, discTitleIDOverride: discTitleIDOverride)
        if keepsStashedSeek, let carried = pendingPreReadySeek {
            let target = Self.rebuildResumePosition(planned: resumeAt, stashed: carried, isLive: loadedOptions.isLive, duration: duration)
            EngineLog.emitLazy("[AetherEngine] reload: seek to \(String(format: "%.2f", carried.seconds))s arrived before the teardown; resumeAt \(String(format: "%.2f", resumeAt))s -> \(String(format: "%.2f", target))s", category: .engine)
            if target != resumeAt {
                resumeAt = target; positionUnderReconstruction = target
                subtitles.sourceTime = PresentationAxis.source(displayTime: target, origin: sourcePresentationOrigin); subtitles.preservedImageCues = []
            }
        }
        let keepsMediaRoute = keepsDisplayRefusedMediaRoute && MasterFallbackDecision.audioSwitchKeepsMediaRoute(
            outgoingServingMaster: nativeVideoSession?.servingMasterPlaylist ?? true, outgoingMasterRefusedByDisplay: masterRefusedByDisplay)
        let carriedRefusalCode = masterRefusalCode
        stopInternal(resetDisplayCriteria: false, keepNativeHost: !targetSoftwarePath && !mediaServicesWereReset,
                     keepCustomReader: true, keepCurrentItem: keepAudioSwitchItem, keepsStashedSeek: keepsStashedSeek)
        sessionCacheStatusToken &+= 1; diagnostics.sessionCacheStatus = .inactive; pendingInPlaceItemHandover = keepAudioSwitchItem
        masterRefusedByDisplay = keepsMediaRoute; masterRefusalCode = keepsMediaRoute ? carriedRefusalCode : 0
        if mediaServicesWereReset { dropAudioPlayerHostAfterMediaServicesReset() }
        EngineLog.emitLazy("[AetherEngine] reload: stopInternal done (\(elapsedMs(since: reloadStart))ms)", category: .engine)

        let gen = loadGeneration; beginLoadInFlight(gen); defer { endLoadInFlight(gen) }
        loadedURL = url; adoptSessionLiveness(from: loadedOptions)
        lastDetectedVideoCodec = preservedVideoCodec; lastRequiresDeinterlaceWarmup = preservedRequiresDeinterlaceWarmup
        lastInverseTelecine = preservedInverseTelecine; sessionVideoTranscodeCodec = preservedVideoTranscode
        transcodeRouteReceiverAtLoad = preservedTranscodeReceiverAtLoad; airPlayTranscodeRefusalAwaitsLoad = preservedTranscodeRefusalAwaitsLoad

        let customPreopened: Demuxer?
        switch await reopenDemuxerForReload(url: url, titleToReopen: titleToReopen, profile: playbackOpenProfile(options: loadedOptions),
                                            expectedGeneration: gen, previousAudioIndex: previousAudioIndex) {
        case .opened(let dem): customPreopened = dem
        case .superseded: return nil
        case .failed(let err): return err
        }

        var unconsumedPreopened = customPreopened
        defer { if let d = unconsumedPreopened { d.markClosed(); BlockingWork.detached { d.close() } } }

        let reopenedDisc = ReopenedDiscMetadata(from: customPreopened)
        if let inputs = Self.rebuildSourceInputs(titleChanged: customPreopened != nil && restoredDeinterlaceWarmupDecision == nil && titleChanges,
                                                 reopenedVideoStream: customPreopened.flatMap { $0.stream(at: $0.videoStreamIndex) }) {
            adoptRebuildSourceInputs(inputs)
        }
        var reopenedRequiresDeinterlaceWarmup = preservedRequiresDeinterlaceWarmup
        if restoredDeinterlaceWarmupDecision == nil, titleChanges {
            if let pre = customPreopened, let stream = pre.stream(at: pre.videoStreamIndex), let cp = stream.pointee.codecpar {
                let spsInterlaced = VideoRoutingPolicy.spsIndicatesInterlaced(codecParameters: cp)
                reopenedRequiresDeinterlaceWarmup = VideoRoutingPolicy.requiresDeinterlaceWarmup(codecID: cp.pointee.codec_id, fieldOrder: cp.pointee.field_order, spsIndicatesInterlaced: spsInterlaced)
                sourceVideoScan = VideoScan.resolve(codecID: cp.pointee.codec_id, fieldOrder: cp.pointee.field_order, spsIndicatesInterlaced: spsInterlaced)
            } else { sourceVideoScan = .unknown }
        }
        if titleChanges, !reopenedDisc.titles.isEmpty {
            audioTracks = reopenedDisc.audioTracks; ledgerDiscTitleID = reopenedDisc.selectedTitleID; applyConfirmedTrackFlags(); subtitleTracks = reopenedDisc.subtitleTracks
        }

        do {
            var reopenedInverseTelecine = preservedInverseTelecine; lastInverseTelecineVerdict = nil
            if targetSoftwarePath, restoredInverseTelecine == nil, titleChanges,
               let pre = customPreopened, let stream = pre.stream(at: pre.videoStreamIndex), let cp = stream.pointee.codecpar {
                var sampleOptions = loadedOptions; sampleOptions.inverseTelecineCarryover = nil
                reopenedInverseTelecine = try await decideInverseTelecine(
                    options: sampleOptions, probe: pre, probeOpened: true, codecID: cp.pointee.codec_id, fieldOrder: cp.pointee.field_order,
                    frameRate: Self.detectFrameRate(stream: stream), codedHeight: cp.pointee.height, startPosition: resumeAt, generation: gen)
            }
            let loadStart = DispatchTime.now()
            let handedOffPreopened = unconsumedPreopened; unconsumedPreopened = nil
            if targetSoftwarePath {
                EngineLog.emitLazy("[AetherEngine] reload: loadSoftware enter audio=\(audioStreamIndex.map(String.init) ?? "nil") resumeAt=\(String(format: "%.2f", resumeAt))s", category: .engine)
                try await loadSoftware(
                    url: url, sourceHTTPHeaders: loadedOptions.httpHeaders, startPosition: LiveReloadPolicy.resumePosition(isLive: loadedOptions.isLive, currentTime: resumeAt),
                    audioSourceStreamIndex: audioStreamIndex, isLive: loadedOptions.isLive, dvrWindowSeconds: loadedOptions.dvrWindowSeconds,
                    preopenedDemuxer: handedOffPreopened, requiresDeinterlaceWarmup: reopenedRequiresDeinterlaceWarmup, inverseTelecine: reopenedInverseTelecine,
                    autostarts: transportIntentUnderReconstruction ?? resumesPlaying, generation: gen, elType: sourceElType)
                EngineLog.emitLazy("[AetherEngine] reload: loadSoftware done (\(elapsedMs(since: loadStart))ms)", category: .engine)
                playbackBackend = .software; lastRequiresDeinterlaceWarmup = reopenedRequiresDeinterlaceWarmup; lastInverseTelecine = reopenedInverseTelecine
                activeAudioTrackIndex = Self.softwareReloadAudioIndex(hostIndex: softwareHost?.audioStreamIndex ?? -1, requested: audioStreamIndex)
                activeVideoDecoder = Self.videoDecoderLabel(codecID: preservedVideoCodec, isSoftware: !(softwareHost?.usesHardwareVideoDecoder ?? false))
                activeAudioDecoder = Self.softwareAudioDecoderLabel(audioTracks: audioTracks, activeIndex: softwareHost?.audioStreamIndex ?? -1, route: softwareHost?.audioRoute ?? .pcm)
                presentCurrentLayer()
                if transportIntentUnderReconstruction ?? resumesPlaying { softwareHost?.play() } else { softwareHost?.pause() }
            } else {
                EngineLog.emitLazy("[AetherEngine] reload: loadNative enter audio=\(audioStreamIndex.map(String.init) ?? "nil") resumeAt=\(String(format: "%.2f", resumeAt))s", category: .engine)
                try await reloadNativeBackend(
                    url: url, resumeAt: resumeAt, audioStreamIndex: audioStreamIndex, preopenedDemuxer: handedOffPreopened,
                    preservedVideoTranscode: preservedVideoTranscode, keepsMediaRoute: keepsMediaRoute, preservedVideoCodec: preservedVideoCodec,
                    reopenedRequiresDeinterlaceWarmup: reopenedRequiresDeinterlaceWarmup, resumesPlaying: resumesPlaying, loadStart: loadStart, generation: gen)
            }
            try checkLoadCurrent(gen)
            state = (transportIntentUnderReconstruction ?? resumesPlaying) ? .playing : .paused
            startMemoryProbe(); startLiveTelemetrySampler()
            if loadedOptions.isLive, !targetSoftwarePath { armLiveReloadWatchdog(generation: gen) }
            if !targetSoftwarePath { armAirPlayTranscodeWatchdog(gen: gen) }
            recomputeAirPlayRouteAwaitsLoad()
            EngineLog.emitLazy("[AetherEngine] reload: state=\(state == .playing ? ".playing" : ".paused") total=\(elapsedMs(since: reloadStart))ms", category: .engine)
        } catch is CancellationError where loadGeneration != gen { return nil } catch {
            guard loadGeneration == gen else { return nil }
            releaseHeldPicture(reason: "rebuild failed")
            EngineLog.emitLazy("[AetherEngine] selectAudioTrack reload failed: \(error), playback stopped", category: .engine)
            activeAudioTrackIndex = previousAudioIndex
            if let failure = error as? HLSVideoEngine.VODSourceFailure { publishError(failure.errorInfo) }
            else { publishError(.audioTrackSwitchFailed, "Audio track switch failed: \(error.localizedDescription)", underlying: error) }
            return error
        }

        if !reopenedDisc.titles.isEmpty {
            activeDiscTitleID = reopenedDisc.selectedTitleID; discTitles = reopenedDisc.titles; discChapters = reopenedDisc.chapters
            selectedDiscTitle = reopenedDisc.selectedTitleID.flatMap { id in reopenedDisc.titles.first { $0.id == id } }
            sourceStartSeconds = reopenedDisc.startSeconds
            if targetSoftwarePath { audioTracks = reopenedDisc.audioTracks; applyConfirmedTrackFlags(); subtitleTracks = reopenedDisc.subtitleTracks }
            if titleChanges, loadGeneration == gen { startAtmosConfirmation() }
        } else { activeDiscTitleID = nil; ledgerDiscTitleID = nil }
        restoreSubtitleRebuildSnapshot(subtitles)
        return nil
    }

    private func reloadNativeBackend(
        url: URL, resumeAt: Double, audioStreamIndex: Int32?, preopenedDemuxer: Demuxer?,
        preservedVideoTranscode: VideoTranscodeCodec?, keepsMediaRoute: Bool, preservedVideoCodec: AVCodecID,
        reopenedRequiresDeinterlaceWarmup: Bool, resumesPlaying: Bool, loadStart: DispatchTime, generation gen: UInt64
    ) async throws {
        if !loadedOptions.engineWritesDisplayCriteria { displayCriteria.armSwitchObservation(hostWrites: loadedOptions.effectiveDisplayCriteriaOwner == .host) }
        let reloadRoutingPanelHDR = Self.reloadRoutesAsHDRPanel(
            hostAsserts: loadedOptions.panelIsInHDRMode, criteriaReadoutAtLoad: sessionPanelHDRReadout,
            attemptWhenUnproven: loadedOptions.attemptsHDRMasterOnUnprovenPanel, displayEligibleForHDR: sessionDisplayEligibleForHDR, panelRefusedHDRMaster: Self.panelRefusedHDRMaster)
        if sessionObservedDisplayCaps == nil, sourceVideoFormat != .sdr {
            EngineLog.emitLazy("[DisplayCriteria] reload found no load-time panel answer (the load it replaced never settled its route): an HDR source routes as on an SDR panel (#1061)", category: .session)
        }
        if reloadRoutingPanelHDR != loadedOptions.panelIsInHDRMode {
            EngineLog.emitLazy("[DisplayCriteria] AE#541 reload routes on the load's panel answer: panelIsHDR=\(reloadRoutingPanelHDR) (hostAsserts=\(loadedOptions.panelIsInHDRMode) readoutAtLoad=\(sessionPanelHDRReadout.map { "\($0)" } ?? "suppressed") eligible=\(sessionDisplayEligibleForHDR) refusedLatch=\(Self.panelRefusedHDRMaster))", category: .session)
        }
        let reloadDisplayCaps = Self.reloadDisplayCapabilities(
            observedAtLoad: sessionObservedDisplayCaps, hostAssertsDolbyVision: loadedOptions.panelPresentsDolbyVision, readNow: { Self.displayCapabilities })
        let displayCapsNow = Self.displayCapabilities.assertingDolbyVision(loadedOptions.panelPresentsDolbyVision)
        if displayCapsNow != reloadDisplayCaps {
            EngineLog.emitLazy("[DisplayCapabilities] AE#535 rebuild routes on the load's table: hdr=\(reloadDisplayCaps.supportsHDR) hdr10=\(reloadDisplayCaps.supportsHDR10) hlg=\(reloadDisplayCaps.supportsHLG) dv=\(reloadDisplayCaps.supportsDolbyVision) (reading now: hdr=\(displayCapsNow.supportsHDR) hdr10=\(displayCapsNow.supportsHDR10) hlg=\(displayCapsNow.supportsHLG) dv=\(displayCapsNow.supportsDolbyVision))", category: .session)
        }
        sessionClampedVideoFormat = Self.rebuildClampedVideoFormat(
            sourceFormat: sourceVideoFormat, baseTransfer: sessionVideoBaseTransfer, dolbyVisionHandling: sessionDolbyVisionHandling,
            baseLayerPresentable: sourceDolbyVisionBaseLayerPresentable, capabilities: reloadDisplayCaps)
        try await loadNative(
            url: url, sourceHTTPHeaders: loadedOptions.httpHeaders, startPosition: LiveReloadPolicy.resumePosition(isLive: loadedOptions.isLive, currentTime: resumeAt),
            audioSourceStreamIndex: audioStreamIndex, keepDvh1TagWithoutDV: loadedOptions.keepDvh1TagWithoutDV,
            forceDolbyVisionOnNonDVDisplay: loadedOptions.forceDolbyVisionOnNonDVDisplay,
            forcedDolbyVisionYieldsToHDR10Plus: ForcedDolbyVisionHDR10Plus.yieldsToHDR10Plus(
                preferHDR10Plus: loadedOptions.preferHDR10PlusOverForcedDolbyVision, sourceCarriesHDR10Plus: sourceCarriesHDR10PlusMetadata, hdr10PlusHandling: loadedOptions.hdr10PlusHandling),
            dolbyVisionHandling: sessionDolbyVisionHandling, dolbyVisionRPUProfile: sourceDolbyVisionRPUProfile,
            measuredFrameRate: sourceMeasuredFrameRate, matchContentEnabled: loadedOptions.matchContentEnabled,
            panelIsInHDRMode: reloadRoutingPanelHDR, sessionDisplayCaps: reloadDisplayCaps,
            audioBridgeMode: loadedOptions.audioBridgeMode, isLive: loadedOptions.isLive, dvrWindowSeconds: loadedOptions.dvrWindowSeconds,
            liveRejoin: loadedOptions.isLive, preopenedDemuxer: preopenedDemuxer, videoTranscode: preservedVideoTranscode,
            keepsMediaPlaylistRoute: keepsMediaRoute, autostarts: transportIntentUnderReconstruction ?? resumesPlaying, generation: gen,
            panelPresentsHDR: Self.felGatePanelPresentsHDR(
                labelPresentsHDR: Self.sessionPanelPresentsHDR(hostAsserts: loadedOptions.panelIsInHDRMode, criteriaReadout: sessionPanelHDRReadout),
                hdrWriteEngagesPanel: displayCriteria.hdrWriteExpectedToEngagePanel(),
                engineWritesHDRCriteria: loadedOptions.engineWritesDisplayCriteria && videoFormat != .sdr,
                panelRefusedHDRMaster: Self.panelRefusedHDRMaster || masterFallbackUsed))
        EngineLog.emitLazy("[AetherEngine] reload: loadNative done (\(elapsedMs(since: loadStart))ms)", category: .engine)
        playbackBackend = .native; lastRequiresDeinterlaceWarmup = reopenedRequiresDeinterlaceWarmup; lastInverseTelecine = false
        syncPublishedAudioStateFromNativeSession()
        activeVideoDecoder = Self.videoDecoderLabel(codecID: preservedVideoCodec, isSoftware: false)
        activeAudioDecoder = nativeVideoSession?.servedAudioPipelineDescription
        presentCurrentLayer()
        let playGateEntry = DispatchTime.now()
        await awaitingDisplaySwitch(generation: gen) {
            await displayCriteria.waitForSwitch(
                startGrace: Self.playGateGrace(criteriaUnchanged: false, criteriaWrittenBeforeLoad: !loadedOptions.awaitsInboundCriteriaWrite,
                                               formatKnown: true, effectiveFormat: videoFormat, noWriterExpected: loadedOptions.sharedOutputRole == .secondary),
                settleCap: loadedOptions.playGateSettleCap, isCurrent: { self.loadGeneration == gen })
        }
        try checkLoadCurrent(gen)
        await activateNativeAudioSession("reload, after the play gate, held \(elapsedMs(since: playGateEntry))ms")
        try checkLoadCurrent(gen)
        if transportIntentUnderReconstruction ?? resumesPlaying { nativeHost?.play() } else { nativeHost?.pause() }
    }

    private func elapsedMs(since start: DispatchTime) -> Int { Int(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000) }

    func armLiveReloadWatchdog(generation: UInt64) {
        liveReloadWatchdogTask?.cancel()
        liveReloadWatchdogTask = Task { @MainActor [weak self] in
            let readinessBudget: TimeInterval = 10, overallBudget: TimeInterval = 60, started = Date()
            var servingSince: Date? = nil
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                guard let self, self.loadGeneration == generation, self.playbackBackend == .native, let host = self.nativeHost else { return }
                if case .error = self.state { return }
                if self.state == .idle || self.state == .ended || host.isReady { return }
                if servingSince == nil, let s = self.nativeVideoSession, s.liveSegmentCount >= 2, s.serverLifetimeBytesSent > 0 { servingSince = Date() }
                if let serving = servingSince, Date().timeIntervalSince(serving) >= readinessBudget {
                    EngineLog.emitLazy("[AetherEngine] live reload watchdog: AVPlayer item never reached readyToPlay \(Int(readinessBudget))s after the producer started serving (segments=\(self.nativeVideoSession?.liveSegmentCount ?? -1), serverBytes=\(self.nativeVideoSession?.serverLifetimeBytesSent ?? -1)); failing the reload so the host can retune", category: .engine)
                    self.stopInternal(); self.publishError(.liveReloadNeverReady, "Live reload failed: player never became ready"); return
                }
                if Date().timeIntervalSince(started) >= overallBudget { return }
            }
        }
    }

    @MainActor func handleHDR10PlusDetected() {
        sourceCarriesHDR10PlusMetadata = true
        if sourceVideoFormat == .hdr10 { sourceVideoFormat = .hdr10Plus }
        routeVideoFormat = Self.hdr10PlusUpgradedFormat(routeVideoFormat)
        guard videoFormat == .hdr10 else { return }
        EngineLog.emitLazy("[AetherEngine] HDR10+ T.35 detected, upgrading videoFormat .hdr10 -> .hdr10Plus", category: .engine)
        videoFormat = .hdr10Plus
    }

    @MainActor private func applyDolbyVisionLabelUpgrade(itemFormat: VideoFormat) {
        let servesComposable = nativeVideoSession?.servesComposableDolbyVisionRecord ?? false
        if !routeLeftPrimaryMaster, let up = Self.dolbyVisionLabelUpgrade(
            publishedFormat: routeVideoFormat, sourceFormat: sourceVideoFormat, itemFormat: itemFormat,
            servesComposableRecord: servesComposable, perModeCapabilitiesObservable: Self.perModeDisplayCapabilitiesObservable) { routeVideoFormat = up }
        guard let upgraded = Self.dolbyVisionLabelUpgrade(
            publishedFormat: videoFormat, sourceFormat: sourceVideoFormat, itemFormat: itemFormat,
            servesComposableRecord: servesComposable, perModeCapabilitiesObservable: Self.perModeDisplayCapabilitiesObservable) else { return }
        let evidence = itemFormat == .dolbyVision ? "item carries a Dolby Vision sample entry" : "served init.mp4 carries the Dolby Vision record"
        EngineLog.emitLazy("[AetherEngine] \(evidence), upgrading videoFormat \(videoFormat) -> \(upgraded); this display reports no per-mode capabilities and the clamp had nothing to read (#515, Sodalite#268)", category: .engine)
        videoFormat = upgraded
    }
}

// MARK: - Buffered Position, Shift Relay & Atmos Primer Check

extension AetherEngine {
    private func computeNativeBufferedPosition(playlistSeconds rendered: Double, playerRanges: [(Double, Double)]?) -> Double {
        let value = pendingRecoverySeekClockTarget ?? rendered
        let shift = presentationAxis.shiftSeconds(atItemSeconds: value) ?? playlistShiftSeconds
        let anchorDisplay = isLive && videoRoute == .loopback
            ? value + liveSessionShiftSeconds + liveItemAxisOffsetSeconds
            : PresentationAxis.display(sourcePTS: value + shift, origin: displayOrigin(forShift: shift))
        let diskReadAhead = nativeVideoSession?.contiguousForwardReadAheadSeconds(playlistSeconds: value) ?? 0
        let readAhead = Self.nativeReadAheadSeconds(diskReadAhead: diskReadAhead, playerRanges: playerRanges ?? nativeHost?.loadedVideoRanges ?? [], playhead: value)
        return max(clock.currentTime, anchorDisplay + readAhead)
    }

    func refreshNativeBufferedPosition(playlistSeconds rendered: Double, playerRanges: [(Double, Double)]? = nil) {
        clock.update(bufferedPosition: computeNativeBufferedPosition(playlistSeconds: rendered, playerRanges: playerRanges))
    }

    func loopbackPlayerRangesChanged(_ ranges: [(Double, Double)], rendered: Double?) {
        refreshRebufferProgress(nativeRanges: ranges)
        guard let rendered, isLive, videoRoute == .loopback, nativeVideoSession != nil else { return }
        refreshNativeBufferedPosition(playlistSeconds: rendered, playerRanges: ranges)
    }

    nonisolated static func nativeReadAheadSeconds(diskReadAhead: Double, playerRanges: [(Double, Double)], playhead: Double) -> Double {
        max(0, diskReadAhead, NativeAVPlayerHost.contiguousBufferedEnd(ranges: playerRanges, now: playhead) - playhead)
    }

    func refreshNativeBufferedPosition() {
        guard let host = nativeHost else { return }
        if nativeVideoSession != nil { refreshNativeBufferedPosition(playlistSeconds: host.renderedTime) }
        else { refreshRemoteHLSBufferedPosition(rendered: host.renderedTime, ranges: host.loadedVideoRanges) }
    }

    func refreshRemoteHLSBufferedPosition(rendered: Double, ranges: [(Double, Double)]) {
        guard videoRoute == .remoteBypass else { return }
        let end = NativeAVPlayerHost.contiguousBufferedEnd(ranges: ranges, now: pendingRecoverySeekClockTarget ?? rendered)
        clock.update(bufferedPosition: max(clock.currentTime, end))
    }

    func installPlaylistShiftRelay(on session: HLSVideoEngine, generation: UInt64) {
        session.onPlaylistShiftChanged = { [weak self, weak session] seconds, seamItemSeconds in
            self?.hop(for: generation) { [weak self, weak session] in
                guard let self else { return }
                let prevShift = self.playlistShiftSeconds, delta = seconds - prevShift
                self.sourcePresentationOrigin = PresentationOriginPolicy.origin(
                    latched: self.latchedPresentationOrigin, publishedShift: seconds, isLive: self.isLive, isDisc: !self.discTitles.isEmpty)
                self.latchedPresentationOrigin = self.sourcePresentationOrigin
                if self.isLive {
                    if self.liveDisplayShiftSeconds == nil { self.liveDisplayShiftSeconds = seconds }
                    self.setPresentationAxis(.anchored(shiftSeconds: seconds))
                } else {
                    var map = self.presentationAxis; map.appendSeam(shiftSeconds: seconds, activatingAtItemSeconds: seamItemSeconds); self.setPresentationAxis(map)
                }
                let activeShift = self.presentationAxis.shiftSeconds(atItemSeconds: self.nativeClockSeconds) ?? seconds
                if activeShift != self.playlistShiftSeconds { self.playlistShiftSeconds = activeShift }
                self.republishResidentRanges()
                let nextClock = self.isLive && self.videoRoute == .loopback
                    ? self.nativeClockSeconds + self.liveSessionShiftSeconds + self.liveItemAxisOffsetSeconds
                    : PresentationAxis.display(sourcePTS: self.nativeClockSeconds + activeShift, origin: self.displayOrigin(forShift: activeShift))
                self.clock.update(currentTime: nextClock)
                let avBufAhead = await self.avPlayerBufferAheadSeconds()
                guard self.loadGeneration == generation else {
                    EngineLog.emitLazy("[AetherEngine] VOD shift relay superseded during its buffer read (shift \(String(format: "%.3f", seconds))s); nothing applied after it", category: .session); return
                }
                EngineLog.emitLazy("[AetherEngine] VOD shift published: \(String(format: "%.3f", seconds))s (prev \(String(format: "%.3f", prevShift))s, delta \(String(format: "%.3f", delta))s, changed=\(abs(delta) > 0.001 ? "YES" : "no")) seamAt=\(String(format: "%.3f", seamItemSeconds))s seams=\(self.presentationAxis.seams.count) foldShift=\(String(format: "%.3f", activeShift))s presentationOrigin=\(String(format: "%.3f", self.sourcePresentationOrigin))s rawClock=\(String(format: "%.2f", self.nativeClockSeconds))s avBufAhead=\(String(format: "%.2f", avBufAhead))s", category: .session)
                if !self.isLive, let session { self.verifyPlacementAgainstLoadedRanges(session: session) }
            }
        }
    }

    func needsAtmosDecoderBeforeLoad(audioStreamIndex: Int32?, isLive: Bool) -> Bool {
        let index = audioStreamIndex.map(Int.init) ?? activeAudioTrackIndex
        let codecs = index.flatMap { i in audioTracks.first { $0.id == i } }.map { [$0.codec] } ?? audioTracks.map(\.codec)
        return Self.needsAtmosDecoderBeforeLoad(shaping: loadedOptions.audioShaping, rendering: loadedOptions.objectAudioRendering, isLive: isLive, audioCodecs: codecs)
    }

    nonisolated static func needsAtmosDecoderBeforeLoad(
        shaping: AudioShaping, rendering: ObjectAudioRendering, isLive: Bool, audioCodecs: [String],
        routeFormat: @autoclosure () -> SpatialBedFormat = SpatialBedFormat.forCurrentRoute()
    ) -> Bool {
        audioCodecs.contains("eac3") && HLSVideoEngine.jocBedLayout(shaping: shaping, rendering: rendering, isLive: isLive, routeFormat: routeFormat()) != nil
    }
}
