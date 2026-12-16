import Foundation
import AVFoundation
import Combine
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import os

/// Subtitle output channel: `.primary` is the main track, `.secondary` is the companion track (#47).
public enum SubtitleChannel: Sendable { case primary, secondary }

/// Channel-parameterized view over primary and secondary subtitle state on `AetherEngine`.
@MainActor
struct SubtitleChannelState {
    let channel: SubtitleChannel, engine: AetherEngine
    private var p: Bool { channel == .primary }
    var isActive: Bool { get { p ? engine.isSubtitleActive : engine.isSecondarySubtitleActive } nonmutating set { if p { engine.isSubtitleActive = newValue } else { engine.isSecondarySubtitleActive = newValue } } }
    var isLoading: Bool { get { p ? engine.isLoadingSubtitles : engine.isLoadingSecondarySubtitles } nonmutating set { if p { engine.isLoadingSubtitles = newValue } else { engine.isLoadingSecondarySubtitles = newValue } } }
    var isIncomplete: Bool { get { p ? engine.isSubtitleTrackIncomplete : engine.isSecondarySubtitleTrackIncomplete } nonmutating set { if p { engine.isSubtitleTrackIncomplete = newValue } else { engine.isSecondarySubtitleTrackIncomplete = newValue } } }
    var cues: [SubtitleCue] { get { p ? engine.subtitleCues : engine.secondarySubtitleCues } nonmutating set { if p { engine.subtitleCues = newValue } else { engine.secondarySubtitleCues = newValue } } }
    var sidecarASSHeader: String? { get { p ? engine.sidecarASSHeader : engine.secondarySidecarASSHeader } nonmutating set { if p { engine.sidecarASSHeader = newValue } else { engine.secondarySidecarASSHeader = newValue } } }
    var loadedSidecarURL: URL? { get { p ? engine.loadedSidecarURL : engine.loadedSecondarySidecarURL } nonmutating set { if p { engine.loadedSidecarURL = newValue } else { engine.loadedSecondarySidecarURL = newValue } } }
    var loadedSidecarHeaders: [String: String]? { get { p ? engine.loadedSidecarHeaders : engine.loadedSecondarySidecarHeaders } nonmutating set { if p { engine.loadedSidecarHeaders = newValue } else { engine.loadedSecondarySidecarHeaders = newValue } } }
    var sidecarTask: Task<Void, Never>? { get { p ? engine.sidecarTask : engine.secondarySidecarTask } nonmutating set { if p { engine.sidecarTask = newValue } else { engine.secondarySidecarTask = newValue } } }
}

/// #170: subtitle session state carried across an engine-initiated `reloadAtCurrentPosition`.
struct SubtitleSessionCarryover: Sendable, Equatable {
    struct SeededExternalTrack: Sendable, Equatable { var id: Int, track: ExternalSubtitleTrack }
    var externalTracks: [SeededExternalTrack] = [], nextExternalOrdinal = 0, hostExplicitSubtitleAction = false
    var activeSubtitleTrackIndex: Int? = nil, primarySidecarURL: URL? = nil, primarySidecarHeaders: [String: String]? = nil
    var secondaryTrackIndex: Int? = nil, secondarySidecarURL: URL? = nil, secondarySidecarHeaders: [String: String]? = nil
    var nativeReapplyOrdinal: Int? = nil, nativeSubtitleRenderingRequested = false, reapplyOrdinalMatchesActiveTrack = false
    var nativeMarkerOrdinal: Int? = nil
}

enum SubtitleSelectionRestoreAction: Equatable { case none, reselect(index: Int), sidecar(URL), clear }

extension SubtitleForwardPrefetcher {
    static func shouldHold(originPaced: Bool, originSerial: Bool) -> Bool { originPaced || originSerial }
}

extension AetherEngine {
    nonisolated static let sideReaderSeekBudgetSeconds: TimeInterval = 8.0
    nonisolated static let storedSubtitlePacketTicksPerSecond: Int32 = 1000
    nonisolated static let sidecarTruncationRetryDelaysSeconds: [Double] = [2, 5, 10, 10, 10]

    nonisolated static func nativeSubtitleReadersAllowed(isCustomSource: Bool, originSerial: Bool) -> Bool { isCustomSource || !originSerial }

    // MARK: - Channel routing & selection

    func subtitleChannelState(_ channel: SubtitleChannel) -> SubtitleChannelState { SubtitleChannelState(channel: channel, engine: self) }
    func isSubtitleActive(for channel: SubtitleChannel) -> Bool { subtitleChannelState(channel).isActive }
    func retainedSubtitleCues(for channel: SubtitleChannel) -> [SubtitleCue] { subtitleChannelState(channel).cues }
    func publishRetainedSubtitleCues(_ cues: [SubtitleCue], for channel: SubtitleChannel) { subtitleChannelState(channel).cues = cues }

    public func selectSubtitleTrack(index: Int) {
        externalSubtitleIntentGeneration &+= 1; hostExplicitSubtitleAction = true
        selectSubtitleTrack(index: index, startAt: sourceTime)
        if nativeSubtitleRenderingRequested {
            EngineLog.emitLazy("[AetherEngine] #156 native rendition re-asserted for track \(index) (hostExplicit=\(hostExplicitSubtitleAction))", category: .engine)
            setNativeSubtitleRendering(true)
        }
    }

    func selectSubtitleTrack(index: Int, startAt: Double) {
        let keepsOCR = Self.subtitleOCRWorkerSurvivesPick(
            armedOrdinal: subtitleOCRArmedOrdinal,
            pickedOrdinal: Self.nativeSubtitleOrdinal(forActiveTrack: index, in: nativeSubtitleTrackTable),
            pickIsEmbedded: index < Self.externalSubtitleTrackIDBase)
        if !keepsOCR { cancelSubtitleOCRWorker() }
        if let renditionName = injectedSubtitleRenditionNames[index] {
            if let track = styledInjectedSubtitleTrack(id: index) {
                selectExternalSubtitleTrack(id: index, track: track); refreshInjectedASSSubtitleRendering()
            } else { selectInjectedSubtitleRendition(id: index, name: renditionName) }
            return
        }
        if let external = externalSubtitleRegistry[index] { selectExternalSubtitleTrack(id: index, track: external); return }
        if RemoteHLSMediaSelection.ordinal(forTrackID: index) != nil { selectRemoteHLSSubtitleTrack(id: index); return }
        if Self.isLiveSubtitleRenditionTrackID(index) { selectLiveSubtitleRendition(id: index); return }
        guard index < Self.externalSubtitleTrackIDBase, let streamIndex = Int32(exactly: index), streamIndex >= 0, loadedURL != nil else { return }
        deselectInjectedSubtitleForOverlay()
        if let codec = subtitleTracks.first(where: { $0.id == index })?.codec, Self.isEmbeddedClosedCaptionCodec(codec) {
            cancelSidecarTask(); clearSubtitleDrainTarget(channel: .primary, reason: .closedCaptionsSelected)
            isSubtitleActive = true; activeEmbeddedSubtitleStreamIndex = streamIndex
            activeSubtitleTrackIndex = index; isLoadingSubtitles = false; subtitleCues = ccCueSnapshot; return
        }
        activateEmbeddedSubtitle(channel: .primary, streamIndex: streamIndex, trackIndex: index, startAt: startAt, keepsOCRWorker: keepsOCR)
    }

    private func activateEmbeddedSubtitle(channel: SubtitleChannel, streamIndex: Int32, trackIndex: Int, startAt: Double, keepsOCRWorker: Bool = false) {
        let ch = subtitleChannelState(channel); cancelSidecarTask(channel: channel)
        if channel == .secondary { ch.loadedSidecarURL = nil; ch.loadedSidecarHeaders = nil; ch.sidecarASSHeader = nil }
        else { activeEmbeddedSubtitleStreamIndex = streamIndex }
        ch.isActive = true; ch.cues = []; pgsStaleArrivalGates[channel]?.reset()
        if channel == .primary, !publishPrimarySelection(trackIndex) { return }
        subtitleDrainTargets[channel] = streamIndex; subtitleDrainDecoders[channel] = nil; subtitleDrainCursors[channel] = nil
        refreshSubtitleStoreProtection()
        if channel == .primary, nativeSubtitleRenderingRequested, !keepsOCRWorker,
           let ordinal = Self.nativeSubtitleOrdinal(forActiveTrack: trackIndex, in: nativeSubtitleTrackTable),
           nativeSubtitleTrackTable[ordinal].needsOCR { startSubtitleOCRWorker(ordinal: ordinal, streamIndex: streamIndex) }
        startSubtitleDrainer(); startSubtitleForwardPrefetcher(startAt: startAt); ch.isLoading = false
        if channel == .secondary { setSecondarySubtitleIdentity(embedded: streamIndex) }
        else { EngineLog.emitLazy("[AetherEngine] overlay fed by packet-store drainer for stream=\(trackIndex) (backfill requested)", category: .engine) }
    }

    nonisolated static func subtitleOCRWorkerSurvivesPick(armedOrdinal: Int?, pickedOrdinal: Int?, pickIsEmbedded: Bool) -> Bool {
        pickIsEmbedded && armedOrdinal != nil && armedOrdinal == pickedOrdinal
    }

    func applyPreferredSubtitleSelection(startAnchor: Double?, sourceDuration: Double?) {
        guard loadedOptions.initialSubtitleTrackID != nil || !loadedOptions.preferredSubtitleLanguages.isEmpty,
              !isSubtitleActive, !hostExplicitSubtitleAction,
              let index = Self.resolveInitialSubtitleIndex(tracks: subtitleTracks, initialTrackID: loadedOptions.initialSubtitleTrackID,
                                                           preferredLanguages: loadedOptions.preferredSubtitleLanguages) else { return }
        EngineLog.emitLazy("[AetherEngine] preferred-subtitle auto-select stream=\(index) initialID=\(loadedOptions.initialSubtitleTrackID.map(String.init) ?? "nil") langs=\(loadedOptions.preferredSubtitleLanguages)", category: .engine)
        var anchor = max(0, startAnchor ?? 0)
        if let duration = sourceDuration, duration > 0 { anchor = min(anchor, duration) }
        selectSubtitleTrack(index: Int(index), startAt: anchor > 0 ? anchor : sourceTime)
    }

    public func selectSecondarySubtitleTrack(index: Int) { externalSubtitleIntentGeneration &+= 1; selectSecondarySubtitleTrack(index: index, startAt: sourceTime) }

    func selectSecondarySubtitleTrack(index: Int, startAt: Double) {
        hostExplicitSubtitleAction = true
        if let external = externalSubtitleRegistry[index] {
            cancelSidecarTask(channel: .secondary, preservingActiveBitmap: true); pendingSecondaryExternalSubtitleTrackID = index
            startSecondarySidecarDecode(url: external.url, httpHeaders: external.httpHeaders, httpRequestAuthorization: external.httpRequestAuthorization, sourceStreamIndex: external.sourceStreamIndex, externalTrackID: index)
            return
        }
        guard index < Self.externalSubtitleTrackIDBase, let streamIndex = Int32(exactly: index), streamIndex >= 0, loadedURL != nil else { return }
        activateEmbeddedSubtitle(channel: .secondary, streamIndex: streamIndex, trackIndex: index, startAt: startAt)
    }

    nonisolated static func activeImageCues(in cues: [SubtitleCue], at playhead: Double) -> [SubtitleCue] {
        cues.filter { if case .image = $0.body { $0.startTime <= playhead && playhead < $0.endTime } else { false } }
    }

    // MARK: - Teletext live caption page (#364)

    public var teletextPage: Int? { loadedOptions.teletextPage }

    public func setTeletextPage(_ page: Int?) {
        guard page != loadedOptions.teletextPage else { return }
        setLoadedTeletextPage(page)
        nativeVideoSession?.teletextPageForSubtitleTap = page; softwareHost?.teletextPageForSubtitleTap = page
        nativeVideoSession?.refreshSubtitleTapDecoders()
        let rebuilt = rebuildTeletextDrainDecoders(), target = page.map(String.init) ?? "auto"
        EngineLog.emitLazy("[AetherEngine] #364: teletext page = \(target), " + (rebuilt.isEmpty ? "no active teletext track to re-decode" : "re-decoding \(rebuilt.count) channel(s)"), category: .engine)
    }

    private func rebuildTeletextDrainDecoders() -> [SubtitleChannel] {
        var affected: [SubtitleChannel] = []
        for (channel, streamIndex) in embeddedSubtitleDrainTargets {
            guard let codec = subtitleTracks.first(where: { $0.id == Int(streamIndex) })?.codec,
                  Self.isTeletextSubtitleCodec(codec) else { continue }
            subtitleDrainDecoders[channel] = nil; subtitleDrainCursors[channel] = nil
            pgsStaleArrivalGates[channel]?.reset(); publishRetainedSubtitleCues([], for: channel)
            affected.append(channel)
        }
        if !affected.isEmpty { requestSubtitleDrainTick() }
        return affected
    }

    // MARK: - Playhead-paced overlay drainer (#112, AE#628)

    var activeSubtitlePacketStore: SubtitlePacketStore? { nativeVideoSession?.subtitlePacketStore ?? softwareSubtitlePacketStore }
    func subtitlePacketStore(for channel: SubtitleChannel) -> SubtitlePacketStore? { sidecarBitmapSources[channel]?.store ?? activeSubtitlePacketStore }
    var embeddedSubtitleDrainTargets: [SubtitleChannel: Int32] { subtitleDrainTargets.filter { sidecarBitmapSources[$0.key] == nil } }
    var sourceIsPQForBitmapSubtitles: Bool { sourceVideoStreamFormat?.transfer == av_color_transfer_name(AVCOL_TRC_SMPTE2084).map { String(cString: $0) } }

    func installSidecarBitmapSource(_ source: SidecarBitmapSource, channel: SubtitleChannel, preparedDecoder: EmbeddedSubtitleDecoder? = nil) {
        sidecarBitmapSources[channel] = source; sidecarBitmapSourceEpochs[channel, default: 0] &+= 1
        subtitleDrainTargets[channel] = SidecarBitmapSource.streamKey
        subtitleDrainDecoders[channel] = preparedDecoder; subtitleDrainCursors[channel] = nil
        subtitleResolutionLastFrontier[channel] = nil; subtitleResolutionCoverageStated.remove(channel)
        subtitleDeliveryLastOutcome[channel] = nil; pgsStaleArrivalGates[channel]?.reset()
        refreshSubtitleStoreProtection(); startSubtitleDrainer()
    }

    func releaseSidecarBitmapSource(channel: SubtitleChannel) {
        if sidecarBitmapSources[channel] != nil { clearSubtitleDrainTarget(channel: channel, reason: .sidecarReleased) }
    }

    func makeSubtitleDrainDecoder(channel: SubtitleChannel, streamIndex: Int32) -> EmbeddedSubtitleDecoder? {
        if let source = sidecarBitmapSources[channel] { return source.makeDecoder(sourceIsPQ: sourceIsPQForBitmapSubtitles) }
        return makeSubtitleDrainDecoder(streamIndex: streamIndex, channel: channel)
    }

    func makeSubtitleDrainDecoder(streamIndex: Int32, channel: SubtitleChannel) -> EmbeddedSubtitleDecoder? {
        #if DEBUG
        if let factory = subtitleDrainDecoderFactoryForTesting { return factory(streamIndex) }
        #endif
        let preserveASS = channel == .primary && loadedOptions.preserveASSMarkup
        return nativeVideoSession?.makeOverlayDecoder(streamIndex: streamIndex, preserveASSMarkup: preserveASS)
            ?? softwareHost?.makeOverlayDecoder(streamIndex: streamIndex, preserveASSMarkup: preserveASS)
    }

    /// Start (or keep) the drain loop; parks event-driven at 0 Hz while paused and idle without retaining `self`.
    func startSubtitleDrainer() {
        requestSubtitleDrainTick()
        guard subtitleDrainerTask == nil else { return }
        subtitleDrainerTask = Task { [weak self] in
            var lastPausedPlayhead: Double?, lastPausedCounters: [ObjectIdentifier: UInt64] = [:]
            while !Task.isCancelled {
                if let armed = self?.armSubtitleDrainerWakeup(lastPlayhead: lastPausedPlayhead, lastCounters: lastPausedCounters) {
                    await armed.wait(); if let g = armed.deallocGuard { self?.nativeCancellables.remove(g) }
                    lastPausedPlayhead = nil; lastPausedCounters.removeAll(keepingCapacity: true)
                    guard !Task.isCancelled, self != nil else { return }; self?.requestSubtitleDrainTick(); continue
                }
                guard let next = self?.snapshotPausedDrainerState() else { return }
                lastPausedPlayhead = next.playhead; lastPausedCounters = next.counters
                try? await Task.sleep(nanoseconds: AetherEngine.subtitleDrainTickNanoseconds)
                guard !Task.isCancelled, self != nil else { return }; self?.requestSubtitleDrainTick()
            }
        }
    }

    private func snapshotPausedDrainerState() -> (playhead: Double?, counters: [ObjectIdentifier: UInt64]) {
        guard state == .paused, !isSeeking else { return (nil, [:]) }
        var out: [ObjectIdentifier: UInt64] = [:]
        for ch in subtitleDrainTargets.keys { if let s = subtitlePacketStore(for: ch) { out[ObjectIdentifier(s)] = s.currentChangeCounter } }
        return (sourceTime, out)
    }

    private func armSubtitleDrainerWakeup(lastPlayhead: Double?, lastCounters: [ObjectIdentifier: UInt64]) -> ArmedDrainerWakeup? {
        let playhead = sourceTime
        guard state == .paused, !isSeeking, subtitleDrainTickInFlight == nil, !subtitleDrainTickRequested,
              !subtitleDrainTargets.isEmpty, subtitleLandingAwaitingGround.isEmpty, lastPlayhead == playhead else { return nil }
        var stores: [SubtitlePacketStore] = [], counters: [ObjectIdentifier: UInt64] = [:]
        for ch in subtitleDrainTargets.keys {
            guard let cursor = subtitleDrainCursors[ch], cursor.harvestGap == nil,
                  pgsStaleArrivalGates[ch]?.reconstructing != true, let store = subtitlePacketStore(for: ch) else { return nil }
            let id = ObjectIdentifier(store)
            if counters[id] == nil {
                let c = store.currentChangeCounter
                guard lastCounters[id] == c else { return nil }
                counters[id] = c; stores.append(store)
            }
        }
        guard !stores.isEmpty else { return nil }
        let gate = SubtitleWakeupGate(), engineID = ObjectIdentifier(self)
        SubtitleWakeupGate.registerParked(gate, for: engineID)
        var cancellables: [AnyCancellable] = [], tokens: [(SubtitlePacketStore, UInt64)] = []
        $state.dropFirst().sink { if $0 != .paused { gate.fire() } }.store(in: &cancellables)
        $isSeeking.dropFirst().sink { if $0 { gate.fire() } }.store(in: &cancellables)
        clock.$sourceTime.dropFirst().sink { if $0 != playhead { gate.fire() } }.store(in: &cancellables)
        let deallocGuard = AnyCancellable { gate.fire() }
        nativeCancellables.insert(deallocGuard)
        for store in stores {
            let after = counters[ObjectIdentifier(store)] ?? store.currentChangeCounter
            if let token = store.addAppendObserver(after: after, { gate.fire() }) { tokens.append((store, token)) } else { gate.fire() }
        }
        if state != .paused || isSeeking || sourceTime != playhead { gate.fire() }
        return ArmedDrainerWakeup(gate: gate, engineID: engineID, cancellables: cancellables, tokens: tokens, deallocGuard: deallocGuard)
    }

    func requestSubtitleDrainTick() {
        if subtitleDrainerTask != nil, state == .paused { SubtitleWakeupGate.fireParked(for: ObjectIdentifier(self)) }
        guard subtitleDrainTickInFlight == nil else { subtitleDrainTickRequested = true; return }
        guard let work = prepareSubtitleDrainTick() else { return }
        let handoff = work.decodeHandoff
        guard !handoff.isEmpty else { finishSubtitleDrainTick(work, events: handoff.decode()); return }
        subtitleDrainTickSerial &+= 1; let serial = subtitleDrainTickSerial
        subtitleDrainTickInFlight = Task { [weak self] in
            let events = await BlockingWork.detached(priority: .userInitiated) { handoff.decode() }.value
            guard let self, self.subtitleDrainTickSerial == serial else { return }
            self.subtitleDrainTickInFlight = nil; self.finishSubtitleDrainTick(work, events: events)
            if self.subtitleDrainTickRequested { self.subtitleDrainTickRequested = false; self.requestSubtitleDrainTick() }
        }
    }

    func stopSubtitleDrainer(reason: SubtitleDrainStopReason) {
        SubtitleWakeupGate.fireParked(for: ObjectIdentifier(self))
        subtitleDrainerTask?.cancel(); subtitleDrainerTask = nil
        subtitleDrainTickInFlight = nil; subtitleDrainTickRequested = false; subtitleDrainTickSerial &+= 1
        subtitleDrainDecoders.removeAll(); subtitleDrainCursors.removeAll(); sidecarBitmapSources.removeAll()
        subtitleDrainLastTickUptime = nil; subtitleResolutionLastFrontier.removeAll()
        subtitleResolutionCoverageStated.removeAll(); subtitleDeliveryLastOutcome.removeAll()
        cancelSubtitleForwardPrefetcher(reason: reason)
    }

    func clearSubtitleDrainTarget(channel: SubtitleChannel, reason: SubtitleDrainStopReason) {
        subtitleDrainTargets[channel] = nil; subtitleDrainDecoders[channel] = nil; subtitleDrainCursors[channel] = nil
        sidecarBitmapSources[channel] = nil; subtitleResolutionLastFrontier[channel] = nil
        subtitleResolutionCoverageStated.remove(channel); subtitleDeliveryLastOutcome[channel] = nil
        refreshSubtitleStoreProtection()
        if subtitleDrainTargets.isEmpty { stopSubtitleDrainer(reason: reason) }
    }

    func refreshSubtitleStoreProtection() { activeSubtitlePacketStore?.setProtectedStreams(Set(embeddedSubtitleDrainTargets.values)) }

    func subtitleDrainTick() {
        guard subtitleDrainTickInFlight == nil else { subtitleDrainTickRequested = true; return }
        guard let work = prepareSubtitleDrainTick() else { return }
        finishSubtitleDrainTick(work, events: work.decodeHandoff.decode()); subtitleDrainTickRequested = false
    }

    func prepareSubtitleDrainTick() -> SubtitleDrainTickWork? {
        guard !subtitleDrainTargets.isEmpty else { return nil }
        if isSeeking, subtitleDepartureClosedSeekGeneration == currentSeekGeneration { return nil }
        let sessionStore = activeSubtitlePacketStore
        if embeddedSubtitleDrainTargets.contains(where: { subtitleDrainCursors[$0.key] == nil }) { refreshSubtitleStoreProtection() }
        let playhead = sourceTime
        if !isSeeking { sessionStore?.noteHarvestReach(.pump, through: playhead) }
        let tickUptime = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        let elapsed = subtitleDrainLastTickUptime.map { tickUptime - $0 } ?? 0
        subtitleDrainLastTickUptime = tickUptime
        var work = SubtitleDrainTickWork(playhead: playhead, seekGeneration: currentSeekGeneration)
        for (channel, streamIndex) in subtitleDrainTargets {
            guard let store = subtitlePacketStore(for: channel) else { continue }
            let isSidecar = sidecarBitmapSources[channel] != nil
            if let start = subtitleLandingAwaitingGround[channel] {
                let step = Self.landingGroundStep(awaitingStart: start, playhead: playhead, isRead: { store.hasReadSpan(from: $0, through: $1) })
                if step != .keepWaiting { subtitleLandingAwaitingGround[channel] = nil }
                if step == .reconstruct { subtitleDrainCursors[channel] = nil }
            }
            let hadCursor = subtitleDrainCursors[channel] != nil
            let plan = SubtitleOverlayDrainer.drainPlan(
                cursor: subtitleDrainCursors[channel], playhead: playhead,
                lead: subtitleDrainLead(for: channel, streamIndex: streamIndex),
                backscan: Self.subtitleDrainBackscanSeconds, jumpThreshold: Self.subtitleDrainJumpThresholdSeconds,
                elapsedSinceLastPlan: elapsed)
            if !isSidecar, Self.subtitleForwardPrefetchNeedsReanchor(plan: plan, hadCursor: hadCursor) { work.prefetchNeedsReanchor = true }
            let window: (from: Double, through: Double), isReset: Bool
            var coverageStart = subtitleDrainCursors[channel]?.coverageStart, retained = subtitleDrainCursors[channel]?.retained
            switch plan {
            case .idle:
                subtitleDrainCursors[channel]?.lastPlayhead = playhead
                emitSubtitleResolutionStatementIfTransitioned(channel: channel, streamIndex: streamIndex, playhead: playhead)
                continue
            case .decode(let from, let through): isReset = false; window = (from, through)
            case .resetAndDecode(let from, let through):
                isReset = true; subtitleLandingAwaitingGround[channel] = nil; coverageStart = from
                retained = SubtitleResolutionStatement.fold(retained, windowFrom: from); subtitleDrainDecoders[channel] = nil
                var gate = pgsStaleArrivalGates[channel] ?? PGSStaleArrivalGate()
                gate.reset(); gate.reconstructing = true; pgsStaleArrivalGates[channel] = gate; window = (from, through)
            }
            if subtitleDrainDecoders[channel] == nil { subtitleDrainDecoders[channel] = makeSubtitleDrainDecoder(channel: channel, streamIndex: streamIndex) }
            guard let decoder = subtitleDrainDecoders[channel] else {
                var tally = SubtitleDeliveryStatement.Tally(); tally.decoderMissing = true
                emitSubtitleDeliveryStatementIfTransitioned(channel: channel, streamIndex: streamIndex, playhead: playhead, tally: tally, isReset: isReset)
                continue
            }
            let held = subtitleDrainCursors[channel], catchesUp = EmbeddedSubtitleDecoder.drainCatchesUp(decoder.codecID)
            let sliced = store.sliceDrainWindow(streamIndex: streamIndex, from: window.from, through: window.through) {
                slice, readProof, isRead, _ -> (decodeCount: Int, meta: (capped: Bool, hold: SubtitleOverlayDrainer.HarvestGapHold?)) in
                let base = slice.startIndex, count = slice.count
                let cap = SubtitleOverlayDrainer.tickCap(count: count, cap: Self.subtitleDrainMaxPacketsPerTick,
                                                         urgentThrough: playhead + Self.subtitleDrainUrgentLeadSeconds,
                                                         catchUpCap: Self.subtitleDrainMaxCatchUpPacketsPerTick,
                                                         catchesUp: catchesUp, ptsAt: { slice[base + $0].ptsSeconds })
                let batchEnd = SubtitleOverlayDrainer.batchEnd(count: count, cap: cap, ptsAt: { slice[base + $0].ptsSeconds })
                let step = SubtitleOverlayDrainer.harvestGapStep(
                    count: batchEnd, ptsAt: { slice[base + $0].ptsSeconds }, sequenceAt: { slice[base + $0].sequence },
                    held: held?.harvestGap, resumeFrom: held.map { ($0.lastDecodedPts, $0.lastDecodedSequence) },
                    resetFrom: isReset ? window.from : nil, releaseAt: playhead + Self.subtitleDrainHarvestGapReleaseLeadSeconds,
                    isRead: isRead, provesRead: { readProof.proves(from: $0, through: $1) })
                let capped = catchesUp && step.hold == nil && step.decodeEnd > 0 && step.decodeEnd == batchEnd && batchEnd < count
                return (step.decodeEnd, (capped, step.hold))
            }
            work.channels.append(SubtitleDrainChannelWork(
                channel: channel, streamIndex: streamIndex, store: store, isReset: isReset, window: window,
                coverageStart: coverageStart, retained: retained, decoder: decoder, entries: sliced.entries,
                decodeEnd: sliced.entries.count, reachedWindowEnd: sliced.entries.count == sliced.totalInWindow,
                appendCounter: sliced.appendCounter, capped: sliced.meta.capped, gapHold: sliced.meta.hold))
        }
        return work
    }

    func finishSubtitleDrainTick(_ work: SubtitleDrainTickWork, events decodedByChannel: [[EmbeddedSubtitleDecoder.SubtitleEvent?]]) {
        guard work.seekGeneration == currentSeekGeneration else { subtitleDrainTickRequested = true; return }
        let playhead = work.playhead
        for (job, events) in zip(work.channels, decodedByChannel) {
            let channel = job.channel, streamIndex = job.streamIndex, store = job.store
            guard subtitlePacketStore(for: channel) === store, subtitleDrainTargets[channel] == streamIndex,
                  subtitleDrainDecoders[channel] === job.decoder else { continue }
            let isReset = job.isReset, window = job.window, decodeEnd = job.decodeEnd, gapHold = job.gapHold
            let prevCursor = subtitleDrainCursors[channel]
            var cues = retainedSubtitleCues(for: channel), didMutate = false
            let isBitmap = EmbeddedSubtitleDecoder.isBitmapCodec(job.decoder.codecID)
            if isBitmap, isReset, Self.closeOpenEndedCues(&cues, startingBefore: window.from) { didMutate = true }
            var tally = SubtitleDeliveryStatement.Tally(); tally.packets = decodeEnd
            var lastDecoded = prevCursor?.lastDecodedPts, lastDecodedSequence = prevCursor?.lastDecodedSequence ?? 0
            var textBatch = SubtitleCueInsertBatch()
            for (entry, decoded) in zip(job.entries, events) {
                if let event = decoded {
                    tally.events += 1; tally.cues += event.cues.count
                    if !event.cues.isEmpty || event.pgsTrimAt != nil {
                        let applied = applySubtitleEvent(event, to: &cues, batch: &textBatch, channel: channel)
                        tally.admitted += applied.admitted; tally.published += applied.published
                        tally.landingWithheld += applied.landingWithheld; if applied.changed { didMutate = true }
                    }
                }
                lastDecoded = entry.ptsSeconds; lastDecodedSequence = entry.sequence
            }
            textBatch.merge(into: &cues)
            if isReset, decodeEnd == 0 { lastDecoded = window.from; lastDecodedSequence = 0 }
            let runRetained = job.retained ?? .init(from: job.coverageStart ?? window.from, through: nil)
            var newCursor = SubtitleDrainCursor(
                lastDecodedPts: lastDecoded ?? window.from, lastDecodedSequence: lastDecoded == nil ? 0 : lastDecodedSequence,
                lastPlayhead: playhead, coverageStart: job.coverageStart ?? window.from, retained: runRetained, harvestGap: gapHold,
                lastAlignedAppendCounter: prevCursor?.lastAlignedAppendCounter ?? 0,
                lastAlignedHorizon: prevCursor?.lastAlignedHorizon ?? -.infinity,
                lastPrunedPlayhead: prevCursor?.lastPrunedPlayhead ?? .nan,
                lastPrunedFloor: prevCursor?.lastPrunedFloor ?? .nan, lastPrunedAhead: prevCursor?.lastPrunedAhead ?? .nan)
            subtitleDrainCursors[channel] = newCursor
            if let lastDecoded, SubtitleOverlayDrainer.needsCatchUp(capped: job.capped, lastDecodedPts: lastDecoded,
                                                                    playhead: max(playhead, sourceTime),
                                                                    horizon: Self.subtitleDrainCatchUpHorizonSeconds) {
                subtitleDrainTickRequested = true
            }
            if job.reachedWindowEnd || gapHold != nil,
               SubtitleOverlayDrainer.shouldFinalizeReconstruction(reconstructing: pgsStaleArrivalGates[channel]?.reconstructing ?? false,
                                                                   hasCandidate: pgsStaleArrivalGates[channel]?.hasReconstructionCandidate ?? false) {
                for cue in pgsStaleArrivalGates[channel, default: PGSStaleArrivalGate()].finalizeReconstruction(playhead: playhead) {
                    tally.admitted += 1
                    if insertSorted(cue, into: &cues) { didMutate = true; tally.published += 1 }
                }
            }
            tally.reconstructing = pgsStaleArrivalGates[channel]?.reconstructing ?? false; tally.harvestGapAt = gapHold?.at
            let derivationHorizon = window.through + Self.subtitleForwardPrefetchLeadMarginSeconds
            if isBitmap, decodeEnd > 0 || isReset || didMutate || prevCursor == nil
                || job.appendCounter != newCursor.lastAlignedAppendCounter || derivationHorizon > newCursor.lastAlignedHorizon {
                let tickStep = 1.0 / Double(Self.storedSubtitlePacketTicksPerSecond)
                let aligned = store.withStreamFirstPTS(streamIndex: streamIndex) { firstAfter in
                    Self.alignCueEnds(&cues, toNextPacket: { cueStart in
                        guard let pts = firstAfter(cueStart + tickStep) else { return nil }
                        guard pts <= derivationHorizon else { tally.endsWithheld += 1; return nil }
                        return pts
                    })
                }
                if aligned { didMutate = true }
                newCursor.lastAlignedAppendCounter = job.appendCounter; newCursor.lastAlignedHorizon = derivationHorizon
            }
            if isSubtitleActive(for: channel) {
                let floor = playhead - Self.bitmapCueFloorSeconds(offsetReach: bitmapSubtitleHistoryReach)
                let reDecodedAfter = max(playhead + subtitleDrainLead(for: channel, streamIndex: streamIndex)
                                             + Self.subtitleForwardPrefetchLeadMarginSeconds, newCursor.lastDecodedPts)
                if decodeEnd > 0 || didMutate || prevCursor == nil || playhead != newCursor.lastPrunedPlayhead
                    || floor != newCursor.lastPrunedFloor || reDecodedAfter != newCursor.lastPrunedAhead {
                    if Self.pruneCues(&cues, before: playhead - subtitleCueRetentionSeconds) { didMutate = true }
                    if Self.pruneCues(&cues, toBitmapBytes: bitmapCueHistoryByteBudget, endedBefore: floor, startingAfter: reDecodedAfter) { didMutate = true }
                    newCursor.lastPrunedPlayhead = playhead; newCursor.lastPrunedFloor = floor; newCursor.lastPrunedAhead = reDecodedAfter
                }
            }
            subtitleDrainCursors[channel] = newCursor
            if didMutate { publishRetainedSubtitleCues(cues, for: channel) }
            emitSubtitleDeliveryStatementIfTransitioned(channel: channel, streamIndex: streamIndex, playhead: playhead, tally: tally, isReset: isReset)
            var statement = subtitleResolutionStatement(channel: channel, streamIndex: streamIndex,
                                                        reason: isReset ? .reconstruction : .frontier, playhead: playhead)
            subtitleDrainCursors[channel]?.retained = SubtitleResolutionStatement.extend(runRetained, with: statement.resolvedThrough)
            if isReset { subtitleResolutionCoverageStated.remove(channel) }
            if let reason = SubtitleResolutionStatement.transitionReason(
                statement, playhead: playhead, isReset: isReset,
                coverageStated: subtitleResolutionCoverageStated.contains(channel),
                lastFrontier: subtitleResolutionLastFrontier[channel]) {
                statement.reason = reason; emitSubtitleResolutionStatement(statement, channel: channel, playhead: playhead)
            }
        }
        if work.prefetchNeedsReanchor { startSubtitleForwardPrefetcher() }
    }

    // MARK: - Resolution & delivery statements (#250, #357)

    var subtitleResolutionFence: SubtitleResolutionStatement.Fence { .init(loadGeneration: loadGeneration, seekGeneration: currentSeekGeneration) }

    func subtitleResolutionStatement(channel: SubtitleChannel, streamIndex: Int32,
                                     reason: SubtitleResolutionStatement.Reason, playhead: Double) -> SubtitleResolutionStatement.Statement {
        let fence = subtitleResolutionFence, cursor = subtitleDrainCursors[channel]
        return SubtitleResolutionStatement.make(
            fence: fence, streamIndex: streamIndex,
            coveredFrom: cursor?.coverageStart ?? (playhead - Self.subtitleDrainBackscanSeconds),
            windowThrough: playhead + subtitleDrainLead(for: channel, streamIndex: streamIndex),
            decodedThrough: cursor?.lastDecodedPts ?? .nan,
            prefetchFrontier: SubtitlePrefetchTelemetry.resolutionFrontier(matching: fence),
            prefetchAtEndOfFile: SubtitlePrefetchTelemetry.reachedEndOfFile(matching: fence),
            retainedFrom: cursor?.retained?.from, reason: reason)
    }

    func emitSubtitleResolutionStatement(_ statement: SubtitleResolutionStatement.Statement, channel: SubtitleChannel, playhead: Double) {
        subtitleResolutionLastFrontier[channel] = statement.via
        if SubtitleResolutionStatement.statesCoverage(statement, playhead: playhead) { subtitleResolutionCoverageStated.insert(channel) }
        EngineLog.emitLazy(SubtitleResolutionStatement.format(statement), category: .engine)
    }

    func emitSubtitleResolutionStatement(channel: SubtitleChannel, streamIndex: Int32, reason: SubtitleResolutionStatement.Reason) {
        let playhead = sourceTime
        emitSubtitleResolutionStatement(subtitleResolutionStatement(channel: channel, streamIndex: streamIndex, reason: reason, playhead: playhead), channel: channel, playhead: playhead)
    }

    func emitSubtitleResolutionStatementIfTransitioned(channel: SubtitleChannel, streamIndex: Int32, playhead: Double) {
        var statement = subtitleResolutionStatement(channel: channel, streamIndex: streamIndex, reason: .frontier, playhead: playhead)
        guard let reason = SubtitleResolutionStatement.transitionReason(statement, playhead: playhead, isReset: false, coverageStated: subtitleResolutionCoverageStated.contains(channel), lastFrontier: subtitleResolutionLastFrontier[channel]) else { return }
        statement.reason = reason; emitSubtitleResolutionStatement(statement, channel: channel, playhead: playhead)
    }

    func emitSubtitleResolutionStatements(reason: SubtitleResolutionStatement.Reason) {
        for (channel, streamIndex) in subtitleDrainTargets { emitSubtitleResolutionStatement(channel: channel, streamIndex: streamIndex, reason: reason) }
    }

    func emitSubtitleDeliveryStatementIfTransitioned(channel: SubtitleChannel, streamIndex: Int32, playhead: Double, tally: SubtitleDeliveryStatement.Tally, isReset: Bool) {
        let outcome = tally.outcome; defer { subtitleDeliveryLastOutcome[channel] = outcome }
        guard SubtitleDeliveryStatement.shouldEmit(outcome: outcome, last: subtitleDeliveryLastOutcome[channel], isReset: isReset) else { return }
        EngineLog.emitLazy(SubtitleDeliveryStatement.format(.init(fence: subtitleResolutionFence, streamIndex: streamIndex, playhead: playhead, tally: tally)), category: .engine)
    }

    // MARK: - Subtitle forward prefetch (#151, AE#1015, AE#1022)

    nonisolated static func subtitleForwardPrefetchRole(isLive: Bool, hasEmbeddedDrainTargets: Bool, hasSource: Bool,
                                                        advanceReach: Double, ocrArmed: Bool, hasBitmapDrainTarget: Bool) -> SubtitleForwardPrefetchRole? {
        guard !isLive, hasEmbeddedDrainTargets, hasSource else { return nil }
        return (ocrArmed || advanceReach > 0) ? .readAhead : (hasBitmapDrainTarget ? .landingWindow : nil)
    }

    var hasEmbeddedBitmapDrainTarget: Bool { embeddedSubtitleDrainTargets.contains { subtitleDrainChannelIsBitmap($0.key, streamIndex: $0.value) } }
    var subtitleAdvanceReach: Double { max(maximumSubtitleAdvanceSeconds, -softwareSubtitleDelaySeconds) }
    var wantedSubtitleForwardPrefetchRole: SubtitleForwardPrefetchRole? {
        Self.subtitleForwardPrefetchRole(isLive: isLive, hasEmbeddedDrainTargets: !embeddedSubtitleDrainTargets.isEmpty, hasSource: loadedURL != nil,
                                         advanceReach: subtitleAdvanceReach, ocrArmed: subtitleOCRArmedOrdinal != nil, hasBitmapDrainTarget: hasEmbeddedBitmapDrainTarget)
    }

    func syncSubtitleForwardPrefetchWithAdvanceReach() {
        let wanted = wantedSubtitleForwardPrefetchRole
        if let wanted, subtitleForwardPrefetchTask == nil || subtitleForwardPrefetchActiveRole != wanted { startSubtitleForwardPrefetcher() }
        else if wanted == nil, subtitleForwardPrefetchTask != nil { cancelSubtitleForwardPrefetcher(reason: .noAdvanceReach) }
        if state == .paused, !subtitleDrainTargets.isEmpty { requestSubtitleDrainTick() }
    }

    nonisolated static func subtitleForwardPrefetchNeedsReanchor(plan: SubtitleDrainPlan, hadCursor: Bool) -> Bool {
        if case .resetAndDecode = plan { return hadCursor }; return false
    }

    nonisolated private static func makeSideReaderRestartBudget() -> SubtitleForwardPrefetcher.RestartBudget {
        .init(maxConsecutiveFailures: subtitleForwardPrefetchMaxConsecutiveFailures,
              maxRestarts: subtitleForwardPrefetchMaxRestarts, backoffNanoseconds: subtitleForwardPrefetchRestartBackoffNanoseconds)
    }

    func startSubtitleForwardPrefetcher(startAt: Double? = nil) {
        let anchor = max(0, startAt ?? sourceTime)
        guard let role = wantedSubtitleForwardPrefetchRole else { cancelSubtitleForwardPrefetcher(reason: .noAdvanceReach); return }
        let landingWindow = role == .landingWindow ? Self.subtitleLandingWindow : Self.subtitleReadAheadWindow
        let lead = subtitleOCRArmedOrdinal != nil ? Self.subtitleOCRPrefetchLeadSeconds : Self.subtitleDrainLeadSeconds + Self.subtitleForwardPrefetchLeadMarginSeconds
        if let reanchor = subtitleForwardPrefetchReanchor, subtitleForwardPrefetchTask != nil,
           subtitleForwardPrefetchActiveLead == lead, subtitleForwardPrefetchActiveRole == role {
            if let req = subtitlePrefetchLandingRequestedAt, req.seekGeneration == currentSeekGeneration,
               abs(anchor - req.seconds) < Self.subtitleDrainJumpThresholdSeconds { return }
            subtitlePrefetchLandingRequestedAt = (anchor, currentSeekGeneration)
            reanchor.request(anchor, seekGeneration: currentSeekGeneration); return
        }
        cancelSubtitleForwardPrefetcher(reason: .prefetchRebuild)
        guard let store = activeSubtitlePacketStore, let url = loadedURL, !isCustomSource || customReader != nil else { return }
        let isCustom = isCustomSource, headers = loadedOptions.httpHeaders, headerStore = sessionRequestHeaders
        let decryption = loadedOptions.decryption, formatHint = customFormatHint
        let probesize = loadedOptions.probesize, maxAnalyzeDuration = loadedOptions.maxAnalyzeDuration, titleID = activeDiscTitleID
        subtitleForwardPrefetchActiveLead = lead; subtitleForwardPrefetchActiveRole = role
        subtitlePrefetchLandingRequestedAt = (anchor, currentSeekGeneration)
        let link = SideReaderLinkArbiter(gate: sideReaderLinkGate)
        subtitleForwardPrefetchTask = BlockingWork.detached(priority: .utility) { [weak self] in
            var budget = AetherEngine.makeSideReaderRestartBudget(), resumeAt = anchor, holdingForMeteredOrigin = false
            while !Task.isCancelled {
                let paced = OriginRequestBudget.shared.isPaced(url), serial = OriginRequestBudget.shared.requiresSerialRequests(url)
                if SubtitleForwardPrefetcher.shouldHold(originPaced: paced, originSerial: serial) {
                    if !holdingForMeteredOrigin {
                        EngineLog.emitLazy("[AetherEngine] #151 forward prefetch holding: origin is metered (paced=\(paced) serial=\(serial))", category: .engine)
                        holdingForMeteredOrigin = true
                    }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }; continue
                }
                if holdingForMeteredOrigin {
                    EngineLog.emitLazy("[AetherEngine] #151 forward prefetch resuming: origin is no longer metered", category: .engine)
                    holdingForMeteredOrigin = false
                }
                var attemptReader: IOReader?
                if isCustom {
                    guard let clone = await MainActor.run(body: { [weak self] in self?.customReader?.makeIndependentReader() }) else { return }
                    attemptReader = clone
                }
                guard let self else { return }
                let outcome = await self.runSubtitleForwardPrefetchSession(
                    url: url, reader: attemptReader, formatHint: formatHint, headers: headers, headerStore: headerStore,
                    decryption: decryption, startAt: resumeAt, callerProbesize: probesize, callerMaxAnalyzeDuration: maxAnalyzeDuration,
                    selectTitleID: titleID, store: store, leadSeconds: lead, landingWindow: landingWindow, link: link)
                guard outcome.exit.isRestartable, !Task.isCancelled else { return }
                guard let backoff = budget.chargeFailure(harvested: outcome.harvested) else {
                    EngineLog.emitLazy("[AetherEngine] #151 forward prefetch giving up after \(budget.restarts) restarts (\(budget.consecutiveFailures) consecutive): cues beyond the pump's forward park will not be filled for the rest of this session", category: .engine)
                    return
                }
                do { try await Task.sleep(nanoseconds: backoff) } catch { return }
                guard let fresh = await MainActor.run(body: { [weak self] in self?.sourceTime }) else { return }
                resumeAt = max(0, fresh)
                EngineLog.emitLazy("[AetherEngine] #151 forward prefetch restarting after a read failure (restart \(budget.restarts)) at \(String(format: "%.2f", resumeAt))s", category: .engine)
            }
        }
    }

    func cancelSubtitleForwardPrefetcher(reason: SubtitleDrainStopReason) {
        if subtitleForwardPrefetchTask != nil {
            lastSubtitleDrainStopReason = reason
            EngineLog.emitLazy("[AetherEngine] #151 forward prefetch cancelled (reason=\(reason.rawValue))", category: .engine)
        }
        subtitleForwardPrefetchTask?.cancel(); subtitleForwardPrefetchTask = nil
        subtitleForwardPrefetchDemuxer?.markClosed(); subtitleForwardPrefetchDemuxer = nil
        subtitleForwardPrefetchReanchor = nil; subtitleForwardPrefetchActiveLead = nil
        subtitleForwardPrefetchActiveRole = nil; subtitlePrefetchLandingRequestedAt = nil
    }

    func closeOpenEndedSubtitleCues(atSeekFrom departure: Double, to landing: Double) {
        subtitleDepartureClosedSeekGeneration = currentSeekGeneration
        guard landing.isFinite else { return }
        for channel in [SubtitleChannel.primary, .secondary] where subtitleDrainTargets[channel] != nil {
            if let decoder = subtitleDrainDecoders[channel], !EmbeddedSubtitleDecoder.isBitmapCodec(decoder.codecID) { continue }
            var cues = retainedSubtitleCues(for: channel)
            if Self.closeOpenEndedCues(&cues, seekFrom: departure, to: landing) { publishRetainedSubtitleCues(cues, for: channel) }
        }
    }

    nonisolated static func closeOpenEndedCues(_ cues: inout [SubtitleCue], seekFrom departure: Double, to landing: Double) -> Bool {
        let from = departure.isFinite ? departure : landing; var changed = false
        for i in 0..<cues.count {
            let cue = cues[i]
            guard cue.endTime - cue.startTime > subtitleOpenEndedWindowSeconds else { continue }
            let end: Double
            if cue.startTime < from { end = from } else if cue.startTime < landing { end = cue.startTime } else { continue }
            guard end < cue.endTime else { continue }
            cues[i] = cue.with(endTime: end); changed = true
        }
        return changed
    }

    func requestSubtitlePrefetchLanding(at sourceSeconds: Double) {
        guard subtitleForwardPrefetchTask != nil, let reanchor = subtitleForwardPrefetchReanchor, sourceSeconds.isFinite else { return }
        let landing = max(0, sourceSeconds)
        subtitlePrefetchLandingRequestedAt = (landing, currentSeekGeneration)
        reanchor.request(landing, seekGeneration: currentSeekGeneration)
    }

    nonisolated private func runSubtitleForwardPrefetchSession(
        url: URL, reader: IOReader?, formatHint: String?, headers: [String: String], headerStore: RequestHeaderStore?,
        decryption: ClearKeyDecryption?, startAt: Double, callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?,
        selectTitleID: Int?, store: SubtitlePacketStore, leadSeconds: Double,
        landingWindow: SubtitleForwardPrefetcher.LandingWindow, link: SideReaderLinkArbiter?
    ) async -> SubtitleForwardPrefetcher.Outcome {
        let config = SubtitleSideReader.OpenConfig(
            url: url, reader: reader, formatHint: formatHint, headers: headers, headerStore: headerStore,
            decryption: decryption, callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration,
            selectTitleID: selectTitleID, readerLabel: "prefetch", logPrefix: "#151 forward prefetch")
        let startupDeferDeadline = DispatchTime.now() + 8.0
        return await SubtitleSideReader.withOpenDemuxer(
            config,
            register: { [weak self] d in await MainActor.run { [weak self] in guard !Task.isCancelled, let self else { return false }; self.subtitleForwardPrefetchDemuxer = d; return true } },
            unregister: { [weak self] d in if let self, self.subtitleForwardPrefetchDemuxer === d { self.subtitleForwardPrefetchDemuxer = nil; self.subtitleForwardPrefetchReanchor = nil } },
            deferOpen: { [weak self] in
                let busy = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    return self.nativeVideoSession?.restartInFlight == true || (!self.isSessionReady && DispatchTime.now() < startupDeferDeadline)
                }
                return busy || link?.shouldDeferOpen() == true
            },
            onExit: { SubtitleForwardPrefetcher.Outcome(exit: $0, harvested: 0) }
        ) { demuxer in
            let streams = demuxer.subtitleStreamIndices()
            guard !streams.isEmpty else { return .init(exit: .openFailed, harvested: 0) }
            let assembly = demuxer.splitDisplaySetSubtitleStreamIndices(), pacing = demuxer.prefetchPacingStreamIndex()
            demuxer.discardAllStreamsExcept(streams, pacing: pacing)
            SubtitleSideReader.prewarmIndexIfNeeded(demuxer, timeout: Self.sideReaderSeekBudgetSeconds)
            let anchorCandidates = streams.sorted(), engineDuration = await MainActor.run { [weak self] in self?.duration ?? 0 }
            let readFrom = landingWindow.readStart(for: startAt)
            let (landed, seekAnchor) = SubtitleForwardPrefetcher.reposition(
                demuxer: demuxer, to: readFrom, anchorCandidates: anchorCandidates, fallbackDuration: engineDuration, timeout: Self.sideReaderSeekBudgetSeconds)
            SubtitleForwardPrefetcher.noteRepositionCoverage(landed, at: readFrom, store: store)
            if landed != .seek, !Task.isCancelled {
                EngineLog.emitLazy("[AetherEngine] #151 forward prefetch seek to \(String(format: "%.2f", startAt))s timed out or failed; byte-estimate fallback \(landed == .byteEstimate ? "applied" : "unavailable")", category: .engine)
            }
            let reanchor = SubtitleForwardPrefetcher.SideReaderReanchor(anchorCandidates: anchorCandidates, fallbackDuration: engineDuration, seekTimeout: Self.sideReaderSeekBudgetSeconds)
            guard let fence = await MainActor.run(body: { [weak self] () -> SubtitleResolutionStatement.Fence? in
                guard !Task.isCancelled, let self, self.subtitleForwardPrefetchDemuxer === demuxer else { return nil }
                self.subtitleForwardPrefetchReanchor = reanchor; return self.subtitleResolutionFence
            }) else { return .init(exit: .cancelled, harvested: 0) }
            EngineLog.emitLazy("[AetherEngine] #151 forward prefetch started: streams=\(anchorCandidates) pacing=\(pacing) anchor=\(seekAnchor) startAt=\(String(format: "%.2f", startAt))s lead=\(leadSeconds)s readFrom=\(String(format: "%.2f", readFrom))s" + (landingWindow.aheadSeconds.map { " parksAt=landing+\($0)s" } ?? ""), category: .engine)
            let outcome = await SubtitleForwardPrefetcher.run(
                demuxer: demuxer, store: store, streamIndices: streams, assemblyIndices: assembly, pacingIndex: pacing, leadSeconds: leadSeconds,
                parkPollNanoseconds: landingWindow.aheadSeconds == nil ? Self.subtitleForwardPrefetchParkPollNanoseconds : Self.subtitleLandingWindowParkPollNanoseconds,
                link: link, reanchor: reanchor, fence: fence, landingWindow: landingWindow, landing: startAt,
                landingWindowRead: { [weak self] in await MainActor.run { [weak self] in self?.requestSubtitleDrainTick() } },
                playhead: { [weak self] in await MainActor.run(body: { [weak self] in self?.sourceTime }) })
            EngineLog.emitLazy("[AetherEngine] #151 forward prefetch exited (reason=\(outcome.exit) cancelled=\(Task.isCancelled)) harvested=\(outcome.harvested)", category: .engine)
            if outcome.exit == .endOfFile { await MainActor.run { [weak self] in self?.emitSubtitleResolutionStatements(reason: .eof) } }
            return outcome
        }
    }

    // MARK: - Stored packet decode & cue maintenance

    nonisolated static func decodeStoredSubtitlePacket(_ entry: StoredSubtitlePacket, with decoder: EmbeddedSubtitleDecoder) -> EmbeddedSubtitleDecoder.SubtitleEvent? {
        guard !entry.payload.isEmpty, let pkt = av_packet_alloc() else { return nil }
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        var scratch: [UInt8] = []
        return decodeStoredSubtitlePacket(entry, with: decoder, packet: pkt, scratch: &scratch)
    }

    nonisolated static func decodeStoredSubtitlePacket(_ entry: StoredSubtitlePacket, with decoder: EmbeddedSubtitleDecoder,
                                                       packet pkt: UnsafeMutablePointer<AVPacket>, scratch: inout [UInt8]) -> EmbeddedSubtitleDecoder.SubtitleEvent? {
        let size = entry.payload.count
        guard size > 0 else { return nil }
        let padding = Int(AV_INPUT_BUFFER_PADDING_SIZE), needed = size + padding
        if scratch.count < needed { scratch.reserveCapacity(needed); scratch.append(contentsOf: repeatElement(0, count: needed - scratch.count)) }
        let tps = Double(storedSubtitlePacketTicksPerSecond)
        let pts = SourceTimestampBounds.roundedTicks(entry.ptsSeconds * tps) ?? Int64.min
        let dur = max(0, SourceTimestampBounds.roundedTicks(entry.durationSeconds * tps) ?? 0)
        return scratch.withUnsafeMutableBufferPointer { buf -> EmbeddedSubtitleDecoder.SubtitleEvent? in
            guard let base = buf.baseAddress else { return nil }
            entry.payload.copyBytes(to: base, count: size); _ = memset(base.advanced(by: size), 0, padding)
            pkt.pointee.buf = nil; pkt.pointee.data = base; pkt.pointee.size = Int32(size)
            pkt.pointee.pts = pts; pkt.pointee.dts = pts; pkt.pointee.duration = dur; pkt.pointee.flags = entry.flags
            if let settings = entry.webvttSettings { WebVTTCueSettings.attach(settings: settings, to: pkt) }
            defer { pkt.pointee.data = nil; pkt.pointee.size = 0; av_packet_unref(pkt) }
            return decoder.decode(packet: pkt, streamTimeBase: AVRational(num: 1, den: storedSubtitlePacketTicksPerSecond))
        }
    }

    nonisolated static func authoredSuccessorPTS(in store: SubtitlePacketStore, streamIndex: Int32, afterCueStart cueStart: Double) -> Double? {
        store.firstPTS(streamIndex: streamIndex, after: cueStart + 1 / Double(storedSubtitlePacketTicksPerSecond))
    }

    @discardableResult
    private func applySubtitleEvent(_ event: EmbeddedSubtitleDecoder.SubtitleEvent, to cues: inout [SubtitleCue],
                                    batch: inout SubtitleCueInsertBatch, channel: SubtitleChannel) -> SubtitleDeliveryStatement.Application {
        guard isSubtitleActive(for: channel) else { return .init() }
        if channel == .primary, let firstCue = event.cues.first, subtitleCueDiagnosticBudget.claim(generation: currentSeekGeneration) {
            let openEnded = firstCue.endTime - firstCue.startTime >= Self.subtitleOpenEndedWindowSeconds
            EngineLog.emitLazy("[applySubtitleEvent] cueStart=\(String(format: "%.3f", firstCue.startTime))s cueEnd=\(openEnded ? "open-ended (closed by the successor)" : String(format: "%.3fs", firstCue.endTime)) sourceTime=\(String(format: "%.3f", sourceTime))s engine.currentTime=\(String(format: "%.3f", currentTime))s seekGen=\(currentSeekGeneration)", category: .engine)
        }
        guard SubtitleCueInsertBatch.accepts(event) else { batch.merge(into: &cues); return applyEventMutations(event, to: &cues, channel: channel) }
        var applied = SubtitleDeliveryStatement.Application(); applied.admitted = event.cues.count
        for cue in event.cues where batch.add(cue, existing: cues, nextID: &nextRetainedSubtitleCueID) { applied.changed = true; applied.published += 1 }
        return applied
    }

    @MainActor @discardableResult
    private func applyEventMutations(_ event: EmbeddedSubtitleDecoder.SubtitleEvent, to cues: inout [SubtitleCue],
                                     channel: SubtitleChannel = .primary) -> SubtitleDeliveryStatement.Application {
        var applied = SubtitleDeliveryStatement.Application()
        if let trimAt = event.pgsTrimAt {
            for i in 0..<cues.count {
                guard case .image = cues[i].body else { continue }
                let cue = cues[i]
                if cue.startTime < trimAt && cue.endTime > trimAt { cues[i] = cue.with(endTime: trimAt); applied.changed = true }
            }
            for cue in pgsStaleArrivalGates[channel, default: PGSStaleArrivalGate()].resolveHeld(trimAt: trimAt, playhead: sourceTime) {
                applied.admitted += 1; if insertSorted(cue, into: &cues) { applied.changed = true; applied.published += 1 }
            }
        }
        if let trimAt = event.textTrimAt, Self.trimTextCues(&cues, at: trimAt) { applied.changed = true }
        let unreadStart = event.isPGS ? subtitleLandingUnreadGroundStart(cues: event.cues, playhead: sourceTime, channel: channel) : nil
        if let unreadStart { applied.landingWithheld += 1; subtitleLandingAwaitingGround[channel] = unreadStart }
        let admitted = pgsStaleArrivalGates[channel, default: PGSStaleArrivalGate()]
            .admit(cues: event.cues, isPGS: event.isPGS, isSelfContained: event.isSelfContainedPGS,
                   playhead: sourceTime, groundIsRead: unreadStart == nil)
        applied.admitted += admitted.count
        for cue in admitted where insertSorted(cue, into: &cues) { applied.changed = true; applied.published += 1 }
        return applied
    }

    @MainActor @discardableResult
    private func insertSorted(_ cue: SubtitleCue, into cues: inout [SubtitleCue]) -> Bool {
        Self.insertCueSorted(cue, into: &cues, nextID: &nextRetainedSubtitleCueID)
    }

    private func subtitleLandingUnreadGroundStart(cues: [SubtitleCue], playhead: Double, channel: SubtitleChannel) -> Double? {
        guard let store = subtitlePacketStore(for: channel),
              let newestBehind = cues.lazy.map(\.startTime).filter({ $0 <= playhead }).max() else { return nil }
        return store.hasReadSpan(from: newestBehind, through: playhead) ? nil : newestBehind
    }

    enum LandingGroundStep: Equatable { case keepWaiting, reconstruct, abandon }

    nonisolated static func landingGroundStep(awaitingStart: Double, playhead: Double, isRead: (Double, Double) -> Bool) -> LandingGroundStep {
        guard playhead >= awaitingStart, playhead - awaitingStart <= subtitleDrainBackscanSeconds else { return .abandon }
        return isRead(awaitingStart, playhead) ? .reconstruct : .keepWaiting
    }

    @discardableResult
    nonisolated static func trimTextCues(_ cues: inout [SubtitleCue], at trimAt: Double) -> Bool {
        var changed = false
        for i in 0..<cues.count {
            if case .image = cues[i].body { continue }
            let cue = cues[i]
            if cue.startTime < trimAt && cue.endTime > trimAt { cues[i] = cue.with(endTime: trimAt); changed = true }
        }
        return changed
    }

    @discardableResult
    nonisolated static func insertCueSorted(_ cue: SubtitleCue, into cues: inout [SubtitleCue], nextID: inout Int) -> Bool {
        let lower = lowerBoundByStartTime(cue.startTime, in: cues), upper = upperBoundByStartTime(cue.startTime, in: cues, from: lower)
        if let text = cue.text { for i in lower..<upper where cues[i].text == text && cues[i].placement == cue.placement { return false } }
        let stamped = cue.with(id: nextID); nextID += 1
        if case .image(let stampedImage) = stamped.body {
            for i in lower..<upper {
                guard case .image(let other) = cues[i].body, other.isSameComposition(as: stampedImage) else { continue }
                cues[i] = (stampedImage.recognizedText == nil && other.recognizedText != nil)
                    ? stamped.with(body: .image(stampedImage.with(recognizedText: other.recognizedText))) : stamped
                return true
            }
        }
        cues.insert(stamped, at: upper); return true
    }

    nonisolated static func lowerBoundByStartTime(_ startTime: Double, in cues: [SubtitleCue]) -> Int {
        var lo = 0, hi = cues.count
        while lo < hi { let m = (lo + hi) / 2; if cues[m].startTime < startTime { lo = m + 1 } else { hi = m } }
        return lo
    }

    nonisolated static func upperBoundByStartTime(_ startTime: Double, in cues: [SubtitleCue], from lower: Int = 0) -> Int {
        var lo = lower, hi = cues.count
        while lo < hi { let m = (lo + hi) / 2; if cues[m].startTime <= startTime { lo = m + 1 } else { hi = m } }
        return lo
    }

    @discardableResult
    nonisolated static func insertCueSorted(_ cue: SubtitleCue, into cues: inout [SubtitleCue]) -> Bool {
        var id = cue.id; return insertCueSorted(cue, into: &cues, nextID: &id)
    }

    @discardableResult
    nonisolated static func closeOpenEndedCues(_ cues: inout [SubtitleCue], startingBefore boundary: Double) -> Bool {
        var changed = false
        for i in 0..<cues.count {
            let cue = cues[i]
            guard cue.startTime < boundary, cue.endTime > boundary, cue.endTime - cue.startTime > subtitleOpenEndedWindowSeconds else { continue }
            cues[i] = cue.with(endTime: boundary); changed = true
        }
        return changed
    }

    @discardableResult
    nonisolated static func alignCueEnds(_ cues: inout [SubtitleCue], toNextPacket nextPacketPTS: (Double) -> Double?) -> Bool {
        var changed = false
        for i in 0..<cues.count {
            let cue = cues[i]
            var isBitmap = false; if case .image = cue.body { isBitmap = true }
            guard isBitmap || cue.endTime - cue.startTime > subtitleOpenEndedWindowSeconds,
                  let end = nextPacketPTS(cue.startTime), end > cue.startTime, end < cue.endTime else { continue }
            cues[i] = cue.with(endTime: end); changed = true
        }
        return changed
    }

    nonisolated static func pruneCues(_ cues: inout [SubtitleCue], before cutoff: Double) -> Bool {
        guard !cues.isEmpty, cutoff > 0 else { return false }
        let before = cues.count; cues.removeAll { $0.endTime < cutoff }; return cues.count != before
    }

    nonisolated static func pruneCues(_ cues: inout [SubtitleCue], toBitmapBytes budget: Int,
                                      endedBefore cutoff: Double, startingAfter reDecodedAfter: Double = .infinity) -> Bool {
        var total = cues.reduce(0) { $0 + $1.bitmapBytes }
        guard total > budget else { return false }
        let ahead = cues.indices.filter { cues[$0].startTime > reDecodedAfter && cues[$0].bitmapBytes > 0 }.sorted { cues[$0].startTime > cues[$1].startTime }
        let behind = cues.indices.filter { cues[$0].endTime < cutoff && cues[$0].bitmapBytes > 0 }.sorted { cues[$0].endTime < cues[$1].endTime }
        var drop = Set<Int>()
        for index in ahead + behind where total > budget { total -= cues[index].bitmapBytes; drop.insert(index) }
        guard !drop.isEmpty else { return false }
        cues = cues.enumerated().filter { !drop.contains($0.offset) }.map(\.element); return true
    }

    // MARK: - External & sidecar subtitle tracks (#88, #600, #921)

    nonisolated static func resolvedSubtitleHeaders(for url: URL, explicit: [String: String]?, mediaURL: URL?, mediaHeaders: [String: String]) -> [String: String] {
        if let explicit { return explicit }
        guard let mediaURL, let scheme = mediaURL.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.scheme?.lowercased() == scheme, RedirectHeaderPolicy.credentialsAllowed(from: mediaURL, to: url) else { return [:] }
        return mediaHeaders
    }

    @discardableResult
    public func addExternalSubtitleTrack(_ track: ExternalSubtitleTrack) -> TrackInfo {
        let info = registerExternalSubtitleTrack(track)
        applyPreferredSubtitleSelection(startAnchor: sourceTime, sourceDuration: duration > 0 ? duration : nil)
        return info
    }

    func registerDeclaredExternalSubtitles(_ options: LoadOptions) {
        if let carryover = options.subtitleSessionCarryover { applySubtitleSessionCarryoverRegistrations(carryover) }
        else { for track in options.externalSubtitles { registerExternalSubtitleTrack(track) } }
    }

    @discardableResult
    func registerExternalSubtitleTrack(_ track: ExternalSubtitleTrack) -> TrackInfo {
        let id = Self.externalSubtitleTrackIDBase + nextExternalSubtitleOrdinal; nextExternalSubtitleOrdinal += 1
        externalSubtitleRegistry[id] = track
        let info = track.makeTrackInfo(id: id, fallbackNumber: nextExternalSubtitleOrdinal)
        subtitleTracks.append(info); return info
    }

    private func selectExternalSubtitleTrack(id: Int, track: ExternalSubtitleTrack) {
        let codec = ExternalSubtitleTrack.codecName(url: track.url, formatHint: track.formatHint)
        let wantsStyledASS = loadedOptions.preserveASSMarkup && codec == "ass"
        let sharesStoreFill = track.preparationPolicy == nil && !track.isKnownBitmapFormat
        let ordinal = Self.nativeSubtitleOrdinal(forActiveTrack: id, in: nativeSubtitleTrackTable)
        let store = ordinal.flatMap { nativeSubtitleTrackTable[$0].needsOCR ? nil : nativeStore(atOrdinal: $0) }
        if wantsStyledASS, sharesStoreFill, let styled = externalStoreFillStyledResults[id] {
            beginPrimaryExternalOverlay(id: id, track: track, cues: styled.cues, assHeader: styled.assHeader, loading: false, drainReason: .externalStoreBackfill)
            EngineLog.emitLazy("[AetherEngine] external subtitle backfilled from store fill's styled decode: id=\(id) cues=\(subtitleCues.count)", category: .engine)
            return
        }
        if !wantsStyledASS, let store, store.isFinished, !store.didEndEarly,
           store.cueCount > 0 || (sharesStoreFill && completedExternalStoreFillIDs.contains(id)) {
            beginPrimaryExternalOverlay(id: id, track: track, cues: store.snapshotCues(), assHeader: nil, loading: false, drainReason: .externalStoreBackfill)
            EngineLog.emitLazy("[AetherEngine] external subtitle backfilled from finished store: id=\(id) cues=\(subtitleCues.count)", category: .engine)
            return
        }
        if sharesStoreFill, runningExternalStoreFillIDs.contains(id), wantsStyledASS || store != nil {
            if let store { externalNativeStoreFillQueue.prioritize(store) }
            pgsStaleArrivalGates[.primary]?.reset()
            beginPrimaryExternalOverlay(id: id, track: track, cues: [], assHeader: nil, loading: true, drainReason: .sidecarSelected)
            EngineLog.emitLazy("[AetherEngine] external subtitle waits for its store fill: id=\(id)", category: .engine)
            return
        }
        startSidecarDecode(url: track.url, httpHeaders: track.httpHeaders, externalTrackID: id,
                           httpRequestAuthorization: track.httpRequestAuthorization, sourceStreamIndex: track.sourceStreamIndex)
    }

    private func beginPrimaryExternalOverlay(id: Int, track: ExternalSubtitleTrack, cues: [SubtitleCue],
                                             assHeader: String?, loading: Bool, drainReason: SubtitleDrainStopReason) {
        deselectInjectedSubtitleForOverlay(); cancelSidecarTask()
        clearSubtitleDrainTarget(channel: .primary, reason: drainReason)
        activeEmbeddedSubtitleStreamIndex = -1
        loadedSidecarURL = track.url; loadedSidecarHeaders = nil; sidecarASSHeader = assHeader
        isSubtitleActive = true; subtitleCues = cues; isLoadingSubtitles = loading
        if loading { primaryAwaitingExternalStoreFillID = id }
        _ = publishPrimarySelection(id)
    }

    private func publishPrimarySelection(_ id: Int) -> Bool {
        // @Published delivers the ID before storing it. A subscriber can clear the track mid-write.
        activeSubtitleTrackIndex = id
        guard isSubtitleActive else {
            activeSubtitleTrackIndex = nil
            return false
        }
        return true
    }

    func externalStoreFillFinished(_ outcome: ExternalSubtitleFillOutcome, generation: UInt64) {
        guard generation == externalStoreFillGeneration else { return }
        nativeVideoSession?.notifySubtitleUpdate()
        runningExternalStoreFillIDs.remove(outcome.externalID)
        if outcome.complete {
            completedExternalStoreFillIDs.insert(outcome.externalID)
            if let styled = outcome.styled, externalSubtitleRegistry[outcome.externalID] != nil { externalStoreFillStyledResults[outcome.externalID] = styled }
        }
        resumeSelectionAwaitingExternalStoreFill()
    }

    private func resumeSelectionAwaitingExternalStoreFill() {
        guard let id = primaryAwaitingExternalStoreFillID, !runningExternalStoreFillIDs.contains(id) else { return }
        primaryAwaitingExternalStoreFillID = nil
        guard isSubtitleActive, activeSubtitleTrackIndex == id, let track = externalSubtitleRegistry[id] else { return }
        selectExternalSubtitleTrack(id: id, track: track)
    }

    func resetExternalStoreFillState() {
        externalNativeStoreFillQueue.cancel(); externalStoreFillGeneration &+= 1
        runningExternalStoreFillIDs = []; externalStoreFillStyledResults = [:]
        completedExternalStoreFillIDs = []; primaryAwaitingExternalStoreFillID = nil
    }

    func nativeStore(atOrdinal ordinal: Int) -> NativeSubtitleCueStore? {
        #if DEBUG
        if let hooked = testHookNativeStores, ordinal < hooked.count { return hooked[ordinal] }
        #endif
        guard let stores = nativeVideoSession?.nativeSubtitleCueStoresForSession, ordinal < stores.count else { return nil }
        return stores[ordinal]
    }

    func startExternalNativeStoreFill(session: HLSVideoEngine) {
        externalStoreFillGeneration &+= 1; externalStoreFillStyledResults = [:]; completedExternalStoreFillIDs = []
        let jobs = Self.externalSubtitleFillJobs(
            table: nativeSubtitleTrackTable, registry: externalSubtitleRegistry, stores: session.nativeSubtitleCueStoresForSession,
            defaultHeaders: loadedOptions.httpHeaders, mediaURL: loadedURL, preserveASSMarkup: loadedOptions.preserveASSMarkup)
        let generation = externalStoreFillGeneration
        runningExternalStoreFillIDs = Set(jobs.flatMap(\.targets).filter { !$0.store.isFinished }.compactMap(\.externalID))
        externalNativeStoreFillQueue.start(jobs, holdingUnpicked: false) { [weak self, weak session] outcome in
            session?.notifySubtitleUpdate()
            await self?.externalStoreFillFinished(outcome, generation: generation)
        }
        resumeSelectionAwaitingExternalStoreFill()
    }

    nonisolated static func runExternalSubtitleFill(job: ExternalSubtitleFillJob,
                                                    onFilled: (@Sendable (ExternalSubtitleFillOutcome) async -> Void)? = nil) async {
        guard !Task.isCancelled else { return }
        job.markPending()
        if let fill = await fillDecode(job.url, {
            try await SubtitleDecoder.decodeFile(
                url: job.url, httpHeaders: job.headers, httpRequestAuthorization: job.httpRequestAuthorization,
                preserveASSMarkup: job.preserveASSMarkup, alsoPlainText: true, sourceStreamIndices: job.targets.map(\.streamIndex),
                sequentialSource: job.sequentialSource, formatHint: job.formatHint, languages: job.targets.map(\.language))
        }) {
            for (target, result) in zip(job.targets, fill.results) { await fillStore(target, with: result, endedEarly: fill.endedEarly, onFilled: onFilled) }
            return
        }
        if Task.isCancelled { return }
        guard job.targets.count > 1 else {
            if !Task.isCancelled { job.targets.forEach { $0.store.markExternalFillFailed() } }
            EngineLog.emitLazy("[AetherEngine] external native store fill failed: \(job.url.lastPathComponent)", category: .engine)
            await unfilled(job.targets, onFilled: onFilled); return
        }
        EngineLog.emitLazy("[AetherEngine] external native store fill: shared pass over \(job.url.lastPathComponent) failed, retrying \(job.targets.count) targets individually", category: .engine)
        await unfilled(Array(job.targets.dropFirst()), onFilled: onFilled)
        for target in job.targets {
            if Task.isCancelled { return }
            guard let fill = await fillDecode(job.url, {
                try await SubtitleDecoder.decodeFile(
                    url: job.url, httpHeaders: job.headers, httpRequestAuthorization: job.httpRequestAuthorization,
                    preserveASSMarkup: job.preserveASSMarkup, alsoPlainText: true, sourceStreamIndices: [target.streamIndex],
                    sequentialSource: job.sequentialSource, formatHint: job.formatHint, languages: [target.language])
            }), let result = fill.results.first else {
                guard !Task.isCancelled else { return }
                target.store.markExternalFillFailed()
                EngineLog.emitLazy("[AetherEngine] external native store fill failed: \(job.url.lastPathComponent) stream=\(target.streamIndex.map(String.init) ?? "auto")", category: .engine)
                await unfilled([target], onFilled: onFilled); continue
            }
            await fillStore(target, with: result, endedEarly: fill.endedEarly, onFilled: onFilled)
        }
    }

    nonisolated private static func fillStore(_ target: ExternalSubtitleFillJob.Target, with result: SidecarDecodeResult, endedEarly: Bool,
                                            onFilled: (@Sendable (ExternalSubtitleFillOutcome) async -> Void)?) async {
        target.store.appendCues(result.plainCues ?? result.cues); target.store.markFinished(endedEarly: endedEarly)
        guard let externalID = target.externalID, let onFilled else { return }
        let styled = result.plainCues == nil ? nil : SidecarDecodeResult(cues: result.cues, assHeader: result.assHeader)
        await onFilled(.init(externalID: externalID, complete: fillHoldsWholeTrack(result, endedEarly: endedEarly), styled: styled))
    }

    nonisolated static func fillHoldsWholeTrack(_ result: SidecarDecodeResult, endedEarly: Bool) -> Bool {
        !endedEarly && !result.cues.contains { $0.text == nil }
    }

    nonisolated private static func unfilled(_ targets: [ExternalSubtitleFillJob.Target], onFilled: (@Sendable (ExternalSubtitleFillOutcome) async -> Void)?) async {
        guard let onFilled else { return }
        for id in targets.compactMap(\.externalID) { await onFilled(.init(externalID: id, complete: false, styled: nil)) }
    }

    nonisolated private static func fillDecode(_ url: URL, _ decode: () async throws -> [SidecarDecodeResult]) async -> (results: [SidecarDecodeResult], endedEarly: Bool)? {
        do { return (try await decode(), false) }
        catch SubtitleDecoderError.truncated(let partial, _) {
            EngineLog.emitLazy("[AetherEngine] external native store fill: \(url.lastPathComponent) ended early, filling \(partial.map { String($0.cues.count) }.joined(separator: "/")) cues", category: .engine)
            return (partial, true)
        } catch { return nil }
    }

    public func removeExternalSubtitleTrack(id: Int) {
        externalSubtitleIntentGeneration &+= 1
        guard externalSubtitleRegistry.removeValue(forKey: id) != nil else { return }
        subtitleTracks.removeAll { $0.id == id }; externalStoreFillStyledResults[id] = nil
        if activeSubtitleTrackIndex == id { clearSubtitle() }
        if activeSecondaryExternalSubtitleTrackID == id { clearSecondarySubtitle() }
        if pendingSecondaryExternalSubtitleTrackID == id {
            cancelSidecarTask(channel: .secondary, preservingActiveBitmap: true); isLoadingSecondarySubtitles = false
        }
    }

    public func selectSidecarSubtitle(url: URL, httpHeaders: [String: String]? = nil) {
        externalSubtitleIntentGeneration &+= 1; hostExplicitSubtitleAction = true
        startSidecarDecode(url: url, httpHeaders: httpHeaders, externalTrackID: nil)
    }

    public func selectSecondarySidecarSubtitle(url: URL, httpHeaders: [String: String]? = nil) {
        externalSubtitleIntentGeneration &+= 1; hostExplicitSubtitleAction = true
        cancelSidecarTask(channel: .secondary); clearSubtitleDrainTarget(channel: .secondary, reason: .secondarySidecarSelected)
        startSecondarySidecarDecode(url: url, httpHeaders: httpHeaders); setSecondarySubtitleIdentity()
    }

    func startSidecarDecode(url: URL, httpHeaders: [String: String]?, externalTrackID: Int?, httpRequestAuthorization: HTTPRequestAuthorization? = nil, sourceStreamIndex: Int32? = nil) {
        runSidecarDecode(channel: .primary, url: url, httpHeaders: httpHeaders, httpRequestAuthorization: httpRequestAuthorization, sourceStreamIndex: sourceStreamIndex, externalTrackID: externalTrackID)
    }
    func startSecondarySidecarDecode(url: URL, httpHeaders: [String: String]?, httpRequestAuthorization: HTTPRequestAuthorization? = nil, sourceStreamIndex: Int32? = nil, externalTrackID: Int? = nil) {
        runSidecarDecode(channel: .secondary, url: url, httpHeaders: httpHeaders, httpRequestAuthorization: httpRequestAuthorization, sourceStreamIndex: sourceStreamIndex, externalTrackID: externalTrackID)
    }

    nonisolated static func styledSecondarySidecarCues(from decoded: SidecarDecodeResult) -> [SubtitleCue] {
        guard let header = decoded.assHeader else { return decoded.cues }
        let playRes = SubtitleRectText.playRes(fromASSHeader: header) ?? SubtitleRectText.defaultASSPlayRes
        return decoded.cues.compactMap { cue in
            guard let raw = cue.text, let parsed = SubtitleRectText.styledBody(fromASSEventLine: raw, playRes: playRes) else { return nil }
            return SubtitleCue(id: cue.id, startTime: cue.startTime, endTime: cue.endTime, body: parsed.body, placement: parsed.placement)
        }
    }

    private func runSidecarDecode(channel: SubtitleChannel, url: URL, httpHeaders: [String: String]?,
                                  httpRequestAuthorization: HTTPRequestAuthorization?, sourceStreamIndex: Int32?, externalTrackID: Int?) {
        let ch = subtitleChannelState(channel), isSecondary = channel == .secondary, transactional = isSecondary && externalTrackID != nil
        if !transactional {
            if !isSecondary {
                deselectInjectedSubtitleForOverlay(); cancelSidecarTask(channel: .primary)
                EngineLog.emitLazy("[AetherEngine] sidecar decode start: id=\(externalTrackID.map(String.init) ?? "-") stream=\(sourceStreamIndex.map(String.init) ?? "auto") replacing embedded stream=\(activeEmbeddedSubtitleStreamIndex)", category: .engine)
                clearSubtitleDrainTarget(channel: .primary, reason: .sidecarSelected)
                activeEmbeddedSubtitleStreamIndex = -1; activeSubtitleTrackIndex = externalTrackID
            }
            ch.loadedSidecarURL = url; ch.loadedSidecarHeaders = httpHeaders; ch.isActive = true
            ch.cues = []; pgsStaleArrivalGates[channel]?.reset(); ch.sidecarASSHeader = nil
        }
        ch.isLoading = true
        if transactional, pendingSecondaryExternalSubtitleTrackID != externalTrackID { return }

        let effectiveHeaders = Self.resolvedSubtitleHeaders(for: url, explicit: httpHeaders, mediaURL: loadedURL, mediaHeaders: loadedOptions.httpHeaders)
        let registered = externalTrackID.flatMap { externalSubtitleRegistry[$0] }
        let preparationPolicy = registered?.preparationPolicy, sequential = registered?.readsSequentially ?? false
        let formatHint = registered?.formatHint, language = registered?.language
        let preserveASS = !isSecondary && loadedOptions.preserveASSMarkup, sessionGeneration = loadGeneration
        let sourceIsPQ = sourceIsPQForBitmapSubtitles, label = isSecondary ? "secondary sidecar" : "sidecar"
        #if DEBUG
        let decoderFactory = isSecondary ? secondarySidecarDecoderFactoryForTesting : nil
        #endif

        ch.sidecarTask = Task { [weak self] in
            let result: SidecarDecodeResult, complete: Bool
            do {
                (result, complete) = try await Self.decodeSidecarRetryingTruncation(label: label) {
                    try await SubtitleDecoder.decodeFile(
                        url: url, httpHeaders: effectiveHeaders, httpRequestAuthorization: httpRequestAuthorization,
                        preserveASSMarkup: preserveASS, sourceStreamIndex: sourceStreamIndex, preparationPolicy: preparationPolicy,
                        sequentialSource: sequential, keepsBitmapPackets: true, formatHint: formatHint, language: language)
                } showPartial: { partial in
                    await MainActor.run {
                        guard !Task.isCancelled, let self, self.loadGeneration == sessionGeneration else { return }
                        if isSecondary, partial.bitmapSource != nil { return }
                        if transactional, let extID = externalTrackID {
                            guard self.pendingSecondaryExternalSubtitleTrackID == extID || self.activeSecondaryExternalSubtitleTrackID == extID,
                                  self.externalSubtitleRegistry[extID] == registered else { return }
                            if self.activeSecondaryExternalSubtitleTrackID != extID || !self.isSecondarySubtitleActive {
                                guard self.commitTransactionalSecondaryIdentity(externalTrackID: extID, url: url, headers: httpHeaders) else { return }
                            }
                        } else { guard self.isSubtitleActive(for: channel) else { return } }
                        let ch = self.subtitleChannelState(channel)
                        ch.sidecarASSHeader = partial.assHeader; ch.cues = partial.cues; ch.isIncomplete = true; ch.isLoading = false
                    }
                }
            } catch {
                EngineLog.emitLazy("[AetherEngine] \(label) decode failed: \(error)", category: .engine)
                await MainActor.run {
                    guard !Task.isCancelled, let self, self.loadGeneration == sessionGeneration else { return }
                    if isSecondary { self.pendingSecondaryExternalSubtitleTrackID = nil; self.isLoadingSecondarySubtitles = false }
                    else if self.isSubtitleActive { self.isLoadingSubtitles = false }
                }
                return
            }

            let bitmapDecoder: EmbeddedSubtitleDecoder?
            if isSecondary, let source = result.bitmapSource {
                bitmapDecoder = await BlockingWork.detached(priority: .userInitiated) {
                    #if DEBUG
                    if let decoderFactory { return PreparedSidecarDecoder(decoder: decoderFactory(source)) }
                    #endif
                    return PreparedSidecarDecoder(decoder: source.makeDecoder(sourceIsPQ: sourceIsPQ))
                }.value.decoder
            } else { bitmapDecoder = nil }

            await MainActor.run {
                guard !Task.isCancelled, let self, self.loadGeneration == sessionGeneration else { return }
                if isSecondary {
                    guard result.bitmapSource == nil || bitmapDecoder != nil else {
                        self.pendingSecondaryExternalSubtitleTrackID = nil; self.isLoadingSecondarySubtitles = false; return
                    }
                    guard externalTrackID != nil || self.isSecondarySubtitleActive else { return }
                    if let extID = externalTrackID, self.externalSubtitleRegistry[extID] != registered {
                        self.pendingSecondaryExternalSubtitleTrackID = nil; self.isLoadingSecondarySubtitles = false; return
                    }
                    self.pendingSecondaryExternalSubtitleTrackID = nil
                    if let extID = externalTrackID {
                        guard self.commitTransactionalSecondaryIdentity(externalTrackID: extID, url: url, headers: httpHeaders) else { return }
                    }
                } else { guard self.isSubtitleActive else { return } }
                let ch = self.subtitleChannelState(channel)
                if let source = result.bitmapSource {
                    if isSecondary {
                        ch.cues = []; ch.sidecarASSHeader = nil
                        self.installSidecarBitmapSource(source, channel: .secondary, preparedDecoder: bitmapDecoder); ch.isLoading = false
                    } else {
                        ch.isLoading = false
                        EngineLog.emitLazy("[AetherEngine] overlay fed by sidecar packets: id=\(externalTrackID.map(String.init) ?? "-") stream=\(sourceStreamIndex.map(String.init) ?? "auto") (\(source.packetCount) packets, \(source.retainedBytes) bytes)", category: .engine)
                        self.installSidecarBitmapSource(source, channel: .primary)
                        self.startSidecarOCRFillIfNeeded(externalTrackID: externalTrackID, source: source)
                    }
                    return
                }
                ch.sidecarASSHeader = result.assHeader; ch.cues = result.cues; ch.isIncomplete = !complete; ch.isLoading = false
                if !isSecondary {
                    EngineLog.emitLazy("[AetherEngine] overlay fed by sidecar decode: id=\(externalTrackID.map(String.init) ?? "-") stream=\(sourceStreamIndex.map(String.init) ?? "auto") (\(result.cues.count) cues\(complete ? "" : ", incomplete"))", category: .engine)
                }
            }
        }
    }

    private func commitTransactionalSecondaryIdentity(externalTrackID: Int, url: URL, headers: [String: String]?) -> Bool {
        clearSubtitleDrainTarget(channel: .secondary, reason: .secondarySidecarSelected)
        loadedSecondarySidecarURL = url; loadedSecondarySidecarHeaders = headers; isSecondarySubtitleActive = true
        pgsStaleArrivalGates[.secondary]?.reset(); setSecondarySubtitleIdentity(external: externalTrackID)
        return !Task.isCancelled && activeSecondaryExternalSubtitleTrackID == externalTrackID
    }

    nonisolated static func decodeSidecarRetryingTruncation(
        label: String, delays: [Double] = sidecarTruncationRetryDelaysSeconds,
        decode: @Sendable () async throws -> SidecarDecodeResult,
        showPartial: @Sendable (SidecarDecodeResult) async -> Void
    ) async throws -> (result: SidecarDecodeResult, complete: Bool) {
        var best: SidecarDecodeResult?, truncated = false, attempt = 0
        while true {
            let failure: Error
            do { return (try await decode(), true) } catch { failure = error }
            try Task.checkCancellation()
            if case .truncated(let partial, _)? = failure as? SubtitleDecoderError {
                truncated = true
                if let cut = partial.first, cut.cues.count > (best?.cues.count ?? -1) { best = cut; await showPartial(cut) }
            }
            guard truncated else { throw failure }
            guard attempt < delays.count else {
                EngineLog.emitLazy("[AetherEngine] \(label) still incomplete after \(attempt) refetches, keeping \(best?.cues.count ?? 0) cues: \(failure)", category: .engine)
                if let best { return (best, false) }; throw failure
            }
            EngineLog.emitLazy("[AetherEngine] \(label) download ended early (\(failure)); refetching in \(delays[attempt])s (\(attempt + 1)/\(delays.count))", category: .engine)
            try await Task.sleep(for: .seconds(delays[attempt])); attempt += 1
        }
    }

    var secondarySelectionForRebuild: (externalID: Int?, sidecarURL: URL?, embeddedIndex: Int32, sidecarHeaders: [String: String]?) {
        let external = pendingSecondaryExternalSubtitleTrackID ?? activeSecondaryExternalSubtitleTrackID
        let embedded: Int32 = external == nil ? activeSecondaryEmbeddedSubtitleStreamIndex : -1
        let url = external.flatMap { externalSubtitleRegistry[$0]?.url } ?? (isSecondarySubtitleActive && embedded < 0 ? loadedSecondarySidecarURL : nil)
        return (external, url, embedded, (external == nil && url != nil) ? loadedSecondarySidecarHeaders : nil)
    }

    func restoreSecondarySubtitleAfterRebuild(externalID: Int?, sidecarURL: URL?, sidecarHeaders: [String: String]? = nil,
                                              embeddedIndex: Int32, startAt: Double) {
        if let sidecarURL {
            if let externalID, externalSubtitleRegistry[externalID] != nil { selectSecondarySubtitleTrack(index: externalID, startAt: startAt) }
            else { selectSecondarySidecarSubtitle(url: sidecarURL, httpHeaders: sidecarHeaders) }
        } else if embeddedIndex >= 0 { selectSecondarySubtitleTrack(index: Int(embeddedIndex), startAt: startAt) }
    }

    // MARK: - Clear & teardown

    public func clearSubtitle() {
        externalSubtitleIntentGeneration &+= 1; hostExplicitSubtitleAction = true
        injectedSubtitleSelectionTask?.cancel(); injectedSubtitleSelectionTask = nil
        liveSubtitleFetchTask?.cancel(); liveSubtitleFetchTask = nil
        let deselectsItem = activeSubtitleTrackIndex.map {
            nativeSubtitleRenderingRequested || RemoteHLSMediaSelection.ordinal(forTrackID: $0) != nil || injectedSubtitleRenditionNames[$0] != nil
        } ?? false
        var pendingLift: [NativeSubtitleCueStore] = []
        if nativeSubtitleRenderingRequested, deselectsItem || !nativeSubtitleSelectionState.emptySelectionMeansOff {
            nativeSubtitleSelectGeneration &+= 1; setNativeSubtitleSelectionState(.idle)
            pendingLift = silenceNativeRendition(ordinal: nil, displaying: nil)
        }
        if let active = activeSubtitleTrackIndex, injectedSubtitleRenditionNames[active] != nil, nativeSubtitleReapplyOrdinal == nil {
            deselectInjectedRenditionNow(); forceNativeLegibleDeselectedUntilHostSelects(); Self.liftNativeSilence(pendingLift)
        } else if deselectsItem, let item = currentAVPlayer?.currentItem {
            Task { @MainActor in
                defer { Self.liftNativeSilence(pendingLift) }
                self.currentAVPlayer?.appliesMediaSelectionCriteriaAutomatically = false
                guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
                item.select(nil, in: group); EngineLog.emitLazy("[AetherEngine] subtitles off: legible selection cleared", category: .engine)
            }
        } else { Self.liftNativeSilence(pendingLift) }
        cancelSubtitleOCRWorker(); resetChannelContent(.primary)
        activeEmbeddedSubtitleStreamIndex = -1; activeSubtitleTrackIndex = nil; cancelNativeSubtitleReaders()
    }

    func cancelSidecarTask(channel: SubtitleChannel = .primary, preservingActiveBitmap: Bool = false) {
        if !preservingActiveBitmap { releaseSidecarBitmapSource(channel: channel) }
        let ch = subtitleChannelState(channel)
        ch.sidecarTask?.cancel(); ch.sidecarTask = nil; ch.isIncomplete = false
        if channel == .primary { primaryAwaitingExternalStoreFillID = nil } else { pendingSecondaryExternalSubtitleTrackID = nil }
    }

    public func clearSecondarySubtitle() {
        externalSubtitleIntentGeneration &+= 1; hostExplicitSubtitleAction = true
        clearSecondarySubtitleContent(); setSecondarySubtitleIdentity()
    }

    func clearSecondarySubtitleContent() { resetChannelContent(.secondary) }

    private func resetChannelContent(_ channel: SubtitleChannel) {
        cancelSidecarTask(channel: channel); clearSubtitleDrainTarget(channel: channel, reason: .subtitlesCleared)
        let ch = subtitleChannelState(channel)
        ch.loadedSidecarURL = nil; ch.loadedSidecarHeaders = nil; ch.isActive = false
        ch.cues = []; ch.sidecarASSHeader = nil; pgsStaleArrivalGates[channel]?.reset(); ch.isLoading = false
    }

    // MARK: - Native multi-track decode (#55)

    func startNativeSubtitleReaders(url: URL, stores: [NativeSubtitleCueStore], readToEOF: Bool = false, startAtSeconds: Double? = nil) {
        cancelNativeSubtitleReaders()
        guard Self.nativeSubtitleReadersAllowed(isCustomSource: isCustomSource, originSerial: OriginRequestBudget.shared.requiresSerialRequests(url)) else {
            EngineLog.emitLazy("[AetherEngine] AE#937 native subtitle readers skipped: one-request origin, the pump tap covers the produced region", category: .engine)
            return
        }
        nativeSubtitleReadersRunToEOF = readToEOF
        let pairs: [(streamIndex: Int32, store: NativeSubtitleCueStore)] = nativeSubtitleTrackTable.enumerated().compactMap { ordinal, entry in
            guard ordinal < stores.count, let src = entry.sourceStreamIndex, !entry.needsOCR else { return nil }
            return (Int32(src), stores[ordinal])
        }
        guard !pairs.isEmpty else { return }
        var customClone: IOReader?
        if isCustomSource { guard let clone = customReader?.makeIndependentReader() else { return }; customClone = clone }
        let headers = loadedOptions.httpHeaders, headerStore = sessionRequestHeaders, decryption = loadedOptions.decryption
        let formatHint = customFormatHint, w = sourceVideoWidth > 0 ? sourceVideoWidth : 1920, h = sourceVideoHeight > 0 ? sourceVideoHeight : 1080
        let startAt = startAtSeconds ?? sourceTime
        EngineLog.emitLazy("[AetherEngine] #156 reader anchor: startAt=\(String(format: "%.2f", startAt))s sourceTime=\(String(format: "%.2f", sourceTime))s clock=\(String(format: "%.2f", currentTime))s explicit=\(startAtSeconds.map { String(format: "%.2f", $0) } ?? "nil")", category: .engine)
        let reader = customClone, probesize = loadedOptions.probesize, maxAnalyzeDuration = loadedOptions.maxAnalyzeDuration
        let titleID = activeDiscTitleID, link = SideReaderLinkArbiter(gate: sideReaderLinkGate), isCustom = isCustomSource
        let session = nativeVideoSession
        nativeSubtitleReadersTask = BlockingWork.detached(priority: .utility) { [weak self, weak session] in
            var budget = AetherEngine.makeSideReaderRestartBudget(), resumeAt = startAt, attemptReader = reader
            while !Task.isCancelled {
                guard let self else { return }
                let outcome = await self.runNativeSubtitleReaders(
                    url: url, reader: attemptReader, formatHint: formatHint, headers: headers, headerStore: headerStore,
                    decryption: decryption, pairs: pairs, startAt: resumeAt, videoWidth: w, videoHeight: h,
                    callerProbesize: probesize, callerMaxAnalyzeDuration: maxAnalyzeDuration, selectTitleID: titleID,
                    readToEOF: readToEOF, link: link,
                    onCueAppended: { [weak session] in session?.notifySubtitleUpdate() })
                switch Self.nativeReaderDisposition(outcome, readToEOF: readToEOF, budget: &budget, cancelled: Task.isCancelled) {
                case .stop: return
                case .markFinished:
                    pairs.forEach { $0.store.markFinished() }
                    session?.notifySubtitleUpdate()
                    return
                case .giveUp:
                    EngineLog.emitLazy("[AetherEngine] native subtitle readers giving up after \(budget.restarts) restarts (\(budget.consecutiveFailures) consecutive)", category: .engine)
                    if readToEOF {
                        pairs.forEach { $0.store.markExternalFillFailed() }
                        session?.notifySubtitleUpdate()
                    }
                    return
                case .restart(let backoff):
                    do { try await Task.sleep(nanoseconds: backoff) } catch { return }
                    guard let fresh = await MainActor.run(body: { [weak self] in self?.sourceTime }) else { return }
                    resumeAt = readToEOF ? (outcome.resumeSeconds ?? resumeAt) : max(0, fresh)
                    if isCustom {
                        guard let clone = await MainActor.run(body: { [weak self] in self?.customReader?.makeIndependentReader() }) else { return }
                        attemptReader = clone
                    }
                    EngineLog.emitLazy("[AetherEngine] native subtitle readers restarting after a read failure (restart \(budget.restarts)) at \(String(format: "%.2f", resumeAt))s", category: .engine)
                }
            }
        }
    }

    enum NativeReaderDisposition: Equatable, Sendable { case stop, markFinished, giveUp, restart(backoffNanoseconds: UInt64) }
    struct NativeSubtitleReaderOutcome: Sendable { let exit: SubtitleForwardPrefetcher.Exit, cues: Int, resumeSeconds: Double? }

    nonisolated static func nativeReaderDisposition(_ outcome: NativeSubtitleReaderOutcome, readToEOF: Bool,
                                                    budget: inout SubtitleForwardPrefetcher.RestartBudget, cancelled: Bool) -> NativeReaderDisposition {
        guard !cancelled else { return .stop }
        switch outcome.exit {
        case .endOfFile: return readToEOF ? .markFinished : .stop
        case .cancelled, .openFailed: return .stop
        case .readFailed: return budget.chargeFailure(harvested: outcome.cues).map { .restart(backoffNanoseconds: $0) } ?? .giveUp
        }
    }

    func startLazyNativeSubtitleReadersWhenIdle() {
        guard nativeSubtitleReadersTask == nil, let params = nativeSubtitleReaderParams else { return }
        func restartBusy() -> Bool {
            #if DEBUG
            if let override = testHookRestartInFlightOverride { return override }
            #endif
            return nativeVideoSession?.restartInFlight == true
        }
        guard restartBusy() else { startNativeSubtitleReaders(url: params.url, stores: params.stores); return }
        nativeSubtitleReaderDeferralTask?.cancel()
        nativeSubtitleReaderDeferralTask = Task { @MainActor [weak self] in
            let deadline = DispatchTime.now() + 30.0
            while !Task.isCancelled, DispatchTime.now() < deadline {
                guard let self else { return }
                var busy = self.nativeVideoSession?.restartInFlight == true
                #if DEBUG
                if let override = self.testHookRestartInFlightOverride { busy = override }
                #endif
                if !busy { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled, let self, self.nativeSubtitleReadersTask == nil, let params = self.nativeSubtitleReaderParams else { return }
            EngineLog.emitLazy("[AetherEngine] deferred native subtitle readers starting (restart settled)", category: .engine)
            self.startNativeSubtitleReaders(url: params.url, stores: params.stores)
        }
    }

    func cancelNativeSubtitleReaders() {
        nativeSubtitleReaderCoverageStart = nil; nativeSubtitleReaderDeferralTask?.cancel(); nativeSubtitleReaderDeferralTask = nil
        nativeSubtitleReadersTask?.cancel(); nativeSubtitleReadersTask = nil
        nativeSubtitleReadersDemuxer?.markClosed(); nativeSubtitleReadersDemuxer = nil; nativeSubtitleReadersRunToEOF = false
    }

    nonisolated func runNativeSubtitleReaders(
        url: URL, reader: IOReader?, formatHint: String?, headers: [String: String], headerStore: RequestHeaderStore?,
        decryption: ClearKeyDecryption? = nil, pairs: [(streamIndex: Int32, store: NativeSubtitleCueStore)],
        startAt: Double, videoWidth: Int32, videoHeight: Int32, callerProbesize: Int64? = nil,
        callerMaxAnalyzeDuration: Int64? = nil, selectTitleID: Int? = nil, readToEOF: Bool = false,
        link: SideReaderLinkArbiter? = nil, onCueAppended: (@Sendable () -> Void)? = nil
    ) async -> NativeSubtitleReaderOutcome {
        let config = SubtitleSideReader.OpenConfig(
            url: url, reader: reader, formatHint: formatHint, headers: headers, headerStore: headerStore,
            decryption: decryption, callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration,
            selectTitleID: selectTitleID, readerLabel: "nativesubs", logPrefix: "native subtitle readers")
        return await SubtitleSideReader.withOpenDemuxer(
            config,
            register: { [weak self] d in await MainActor.run { [weak self] in guard !Task.isCancelled, let self else { return false }; self.nativeSubtitleReadersDemuxer = d; return true } },
            unregister: { [weak self] d in if let self, self.nativeSubtitleReadersDemuxer === d { self.nativeSubtitleReadersDemuxer = nil } },
            onExit: { NativeSubtitleReaderOutcome(exit: $0, cues: 0, resumeSeconds: nil) }
        ) { demuxer in
            SubtitleSideReader.prewarmIndexIfNeeded(demuxer, timeout: Self.sideReaderSeekBudgetSeconds)
            let (freshPlayhead, engineDuration) = await MainActor.run { [weak self] in (self?.sourceTime, self?.duration ?? 0) }
            let effectiveStart = readToEOF ? startAt : max(startAt, freshPlayhead ?? startAt)
            let seekTo = max(0, effectiveStart - SubtitleForwardPrefetcher.anchorBackscanSeconds)
            await MainActor.run { [weak self] in if let self, !Task.isCancelled { self.nativeSubtitleReaderCoverageStart = seekTo } }
            let (landed, seekAnchor) = SubtitleForwardPrefetcher.reposition(
                demuxer: demuxer, to: effectiveStart, anchorCandidates: pairs.map(\.streamIndex),
                fallbackDuration: engineDuration, timeout: Self.sideReaderSeekBudgetSeconds)
            if landed != .seek, !Task.isCancelled {
                EngineLog.emitLazy("[AetherEngine] native subtitle readers seek to \(String(format: "%.2f", seekTo))s timed out or failed; byte-estimate fallback \(landed == .byteEstimate ? "applied" : "unavailable")", category: .engine)
            }
            var routes: [Int32: (decoder: EmbeddedSubtitleDecoder, store: NativeSubtitleCueStore, tb: AVRational)] = [:]
            for pair in pairs {
                guard let stream = demuxer.stream(at: pair.streamIndex),
                      let decoder = EmbeddedSubtitleDecoder(stream: stream, sourceVideoWidth: videoWidth, sourceVideoHeight: videoHeight, preserveASSMarkup: false) else {
                    EngineLog.emitLazy("[AetherEngine] native subtitle decoder open failed for stream=\(pair.streamIndex)", category: .engine); continue
                }
                if !EmbeddedSubtitleDecoder.isBitmapCodec(decoder.codecID) { routes[pair.streamIndex] = (decoder, pair.store, stream.pointee.time_base) }
            }
            guard !routes.isEmpty else { return .init(exit: .openFailed, cues: 0, resumeSeconds: nil) }
            demuxer.discardAllStreamsExcept(Set(routes.keys), pacing: readToEOF ? -1 : demuxer.prefetchPacingStreamIndex())
            EngineLog.emitLazy("[AetherEngine] native subtitle readers started: streams=\(routes.keys.sorted()) startAt=\(String(format: "%.2f", startAt))s effectiveStart=\(String(format: "%.2f", effectiveStart))s seekTo=\(String(format: "%.2f", seekTo))s anchor=\(seekAnchor)", category: .engine)

            let routesBox = NativeSubtitleRoutes(map: routes)
            var loopState = NativeSubtitleLoopState()
            let exit = await SubtitleSideReader.runPacketLoop(
                state: &loopState, demuxer: demuxer, initialPlayhead: effectiveStart, logPrefix: "native subtitle readers",
                link: readToEOF ? nil : link, parkEnabled: !readToEOF, parkPollNanoseconds: 500_000_000,
                parkEdge: { _, snap in snap + Self.nativeSubtitleReadAheadSeconds },
                playhead: { [weak self] in await MainActor.run { [weak self] in self?.sourceTime } },
                onReadFailed: { s, err in EngineLog.emitLazy("[AetherEngine] native subtitle readers read failed after \(s.totalCues) cues: \(err)", category: .engine) },
                onPacket: { s, pkt, tbCache in
                    let idx = pkt.pointee.stream_index
                    let pktSec = SubtitleForwardPrefetcher.resolveTimeBase(streamIndex: idx, cache: &tbCache, lookup: { demuxer.stream(at: $0)?.pointee.time_base }).flatMap {
                        SubtitleForwardPrefetcher.packetSeconds(pts: pkt.pointee.pts, dts: pkt.pointee.dts, timeBase: $0, preferDecodeOrder: routesBox.map[idx] == nil)
                    }
                    if let pktSec { s.lastPosition = pktSec }
                    var notify = false
                    if let route = routesBox.map[idx], let event = route.decoder.decode(packet: pkt, streamTimeBase: route.tb), !event.cues.isEmpty {
                        s.totalCues += event.cues.count; route.store.appendCues(event.cues); onCueAppended?(); notify = route.store.cueCount > 0
                    }
                    return .init(position: pktSec, notify: notify)
                },
                onPacketNotify: { [weak self] in await MainActor.run { [weak self] in if !Task.isCancelled, let self { self.nativeSubtitleRenditionAvailable = true } } },
                onParkSleep: { s, pos, snap in
                    if !s.parkLogged { s.parkLogged = true; EngineLog.emitLazy("[AetherEngine] native subtitle readers parked: demuxPos=\(String(format: "%.1f", pos))s playhead=\(String(format: "%.1f", snap))s", category: .engine) }
                })
            EngineLog.emitLazy("[AetherEngine] native subtitle readers exited (cancelled=\(Task.isCancelled)) exit=\(exit) totalCues=\(loopState.totalCues) readToEOF=\(readToEOF)", category: .engine)
            return .init(exit: Task.isCancelled ? .cancelled : exit, cues: loopState.totalCues, resumeSeconds: loopState.lastPosition)
        }
    }

    func scheduleNativeSubtitleReanchor() {
        guard nativeSubtitleReapplyOrdinal != nil, !nativeSubtitleSelectionIsMarker, !nativeSubtitleReadersRunToEOF, nativeVideoSession != nil else { return }
        nativeSubtitleReanchorTask?.cancel()
        nativeSubtitleReanchorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: AetherEngine.subtitleReanchorSettleNanos)
            guard !Task.isCancelled, let self, let ordinal = self.nativeSubtitleReapplyOrdinal,
                  !self.nativeSubtitleReadersRunToEOF, self.nativeVideoSession != nil else { return }
            let position = self.sourceTime
            let readMax = self.nativeSubtitleReaderParams.flatMap { ordinal < $0.stores.count ? $0.stores[ordinal].readMaxCueEnd() : nil } ?? 0
            if Self.nativeSubtitleReadersCover(position: position, coverageStart: self.nativeSubtitleReaderCoverageStart, readMax: readMax) { return }
            EngineLog.emitLazy("[AetherEngine] native subtitle readers re-anchoring: playhead \(String(format: "%.2f", position))s outside coverage (start=\(self.nativeSubtitleReaderCoverageStart.map { String(format: "%.2f", $0) } ?? "none") readMax=\(String(format: "%.2f", readMax))); replaying selection ordinal=\(ordinal)", category: .engine)
            guard !self.nativeSubtitleSelectionIsMarker else { return }
            self.cancelNativeSubtitleReaders(); self.applyNativeSubtitleSelection(track: ordinal)
        }
    }

    // MARK: - Native rendition selection & menu markers (#55, AE#1052, AE#1141)

    public func setNativeSubtitleSelected(track ordinal: Int?, markerOnly: Bool = false) {
        nativeSubtitleMarkerOrdinal = markerOnly ? ordinal : nil; applyNativeSubtitleSelection(track: ordinal)
    }

    nonisolated static func nativeSelectionIsMarker(markerOrdinal: Int?, reapplyOrdinal: Int?, renderingRequested: Bool) -> Bool {
        markerOrdinal != nil && !renderingRequested && reapplyOrdinal == markerOrdinal
    }

    var nativeSubtitleSelectionIsMarker: Bool {
        Self.nativeSelectionIsMarker(markerOrdinal: nativeSubtitleMarkerOrdinal, reapplyOrdinal: nativeSubtitleReapplyOrdinal, renderingRequested: nativeSubtitleRenderingRequested)
    }

    func applyNativeSubtitleSelection(track ordinal: Int?) {
        nativeSubtitleReapplyOrdinal = ordinal; nativeSubtitleSelectGeneration &+= 1
        let generation = nativeSubtitleSelectGeneration, marker = nativeSubtitleSelectionIsMarker
        setNativeSubtitleSelectionState(ordinal.map { .preparing(ordinal: $0) } ?? .idle)
        syncSubtitleOCRWithNativeSelection(ordinal: marker ? nil : ordinal)
        if ordinal != nil, !marker { startLazyNativeSubtitleReadersWhenIdle() } else if !nativeSubtitleReadersRunToEOF { cancelNativeSubtitleReaders() }
        let pendingLift = silenceNativeRendition(ordinal: marker ? ordinal : nil, displaying: marker ? nil : ordinal)
        guard let item = currentAVPlayer?.currentItem else {
            Self.liftNativeSilence(pendingLift); if let ordinal { setNativeSubtitleSelectionState(.refused(ordinal: ordinal)) }; return
        }
        let tracks = nativeSubtitleTracks
        Task { @MainActor in
            defer { if generation == nativeSubtitleSelectGeneration { Self.liftNativeSilence(pendingLift) } }
            currentAVPlayer?.appliesMediaSelectionCriteriaAutomatically = false
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible), !group.options.isEmpty else {
                if let ordinal { publishNativeSubtitleSelectionState(.refused(ordinal: ordinal), generation: generation) }; return
            }
            guard generation == nativeSubtitleSelectGeneration else { return }
            guard let ordinal else { item.select(nil, in: group); return }
            let selected: AVMediaSelectionOption?
            if ordinal < tracks.count, let lang = tracks[ordinal].language {
                let idx = Self.nativeOptionIndex(forLanguage: lang, rank: NativeSubtitleTrack.sameLanguageRank(of: ordinal, in: tracks),
                                                 optionLanguageTags: group.options.map(\.extendedLanguageTag))
                selected = idx.map { group.options[$0] }
            } else { selected = ordinal < group.options.count ? group.options[ordinal] : nil }
            guard let option = selected else {
                EngineLog.emitLazy("[AetherEngine] native subtitle select: no matching option for ordinal=\(ordinal) lang=\(ordinal < tracks.count ? (tracks[ordinal].language ?? "nil") : "?") groupOpts=\(group.options.count)", category: .engine)
                publishNativeSubtitleSelectionState(.refused(ordinal: ordinal), generation: generation); return
            }
            if marker {
                if item.currentMediaSelection.selectedMediaOption(in: group) != nil {
                    item.select(nil, in: group); try? await Task.sleep(nanoseconds: 100_000_000)
                    guard generation == nativeSubtitleSelectGeneration else { return }
                }
                item.select(option, in: group)
                let held = item.currentMediaSelection.selectedMediaOption(in: group)
                EngineLog.emitLazy("[AetherEngine] AE#1052 native subtitle marker: ordinal=\(ordinal) selected=\(held?.displayName ?? "nil"), served empty", category: .engine)
                guard currentAVPlayer?.currentItem === item else { return }
                publishNativeSubtitleSelectionState(Self.nativeSelectionStateAfterSelect(ordinal: ordinal, landed: held != nil), generation: generation)
                return
            }
            guard let prefilledCues = await prefillNativeSubtitleOrdinal(ordinal, item: item, generation: generation),
                  generation == nativeSubtitleSelectGeneration else { return }
            if prefilledCues == 0 {
                EngineLog.emitLazy("[AetherEngine] native subtitle select refused: rendition ordinal=\(ordinal) is empty at the playhead, and AVKit caches what it is handed. Leaving it deselected; the readers' re-anchor retries once it has cues", category: .engine)
                publishNativeSubtitleSelectionState(.refused(ordinal: ordinal), generation: generation); return
            }
            let itemID = String(UInt(bitPattern: ObjectIdentifier(item).hashValue) & 0xffff, radix: 16)
            EngineLog.emitLazy("[AetherEngine] native subtitle select: item=\(itemID) opt=\(option.displayName) groupOpts=\(group.options.count) criteriaAuto=\(currentAVPlayer?.appliesMediaSelectionCriteriaAutomatically ?? true) itemIsCurrent=\(currentAVPlayer?.currentItem === item)", category: .engine)
            item.select(nil, in: group); try? await Task.sleep(nanoseconds: 100_000_000)
            guard generation == nativeSubtitleSelectGeneration else { return }
            releaseInjectedRenditionSuppression(); item.select(option, in: group)
            EngineLog.emitLazy("[AetherEngine] native subtitle select done: selected=\(item.currentMediaSelection.selectedMediaOption(in: group)?.displayName ?? "nil") itemIsCurrent=\(currentAVPlayer?.currentItem === item)", category: .engine)
            var retries = 0
            while item.currentMediaSelection.selectedMediaOption(in: group) == nil, retries < 4, currentAVPlayer?.currentItem === item {
                retries += 1; try? await Task.sleep(nanoseconds: 700_000_000)
                guard generation == nativeSubtitleSelectGeneration else { return }
                item.select(option, in: group)
                EngineLog.emitLazy("[AetherEngine] native subtitle select retry #\(retries): selected=\(item.currentMediaSelection.selectedMediaOption(in: group)?.displayName ?? "nil")", category: .engine)
            }
            guard currentAVPlayer?.currentItem === item else { return }
            publishNativeSubtitleSelectionState(Self.nativeSelectionStateAfterSelect(ordinal: ordinal, landed: item.currentMediaSelection.selectedMediaOption(in: group) != nil), generation: generation)
        }
    }

    private func prefillNativeSubtitleOrdinal(_ ordinal: Int, item: AVPlayerItem, generation: UInt64) async -> Int? {
        if ordinal < nativeSubtitleTrackTable.count, nativeSubtitleTrackTable[ordinal].needsOCR, let store = nativeStore(atOrdinal: ordinal) {
            let began = Date(), exit = await awaitSubtitleOCRCoverage(ordinal: ordinal, store: store, item: item, generation: generation)
            EngineLog.emitLazy("[AetherEngine] native subtitle OCR pre-fill done: ordinal=\(ordinal) cues=\(store.cueCount) exit=\(exit) waited=\(Int(Date().timeIntervalSince(began) * 1000))ms", category: .engine)
            return exit == "superseded" ? nil : store.cueCount
        }
        if let store = nativeStore(atOrdinal: ordinal), store.wholeProgramServe == .retryLater || store.wholeProgramServe == .failedFill {
            externalNativeStoreFillQueue.prioritize(store)
            let began = Date()
            let outcome = await Self.awaitInjectedRenditionSettled(serve: { store.wholeProgramServe }, isCurrent: { [weak self] in generation == self?.nativeSubtitleSelectGeneration })
            guard outcome != .superseded else { return nil }
            EngineLog.emitLazy("[AetherEngine] AE#984: native subtitle pre-fill waited for the sidecar of ordinal=\(ordinal): \(outcome) cues=\(store.cueCount) waited=\(Int(Date().timeIntervalSince(began) * 1000))ms", category: .engine)
            return store.cueCount
        }
        if let stores = nativeSubtitleReaderParams?.stores, ordinal < stores.count {
            let store = stores[ordinal], target = currentTime + 240.0, deadline = Date().addingTimeInterval(15.0), began = Date()
            var lastMax = 0.0, stall = 0, exit = "target"
            while store.readMaxCueEnd() < target, Date() < deadline {
                let m = store.readMaxCueEnd()
                if m > lastMax { lastMax = m; stall = 0 } else if lastMax > 0 { stall += 1 }
                if stall >= 6 { exit = "stall"; break }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            if exit == "target", store.readMaxCueEnd() < target { exit = "deadline" }
            EngineLog.emitLazy("[AetherEngine] native subtitle pre-fill done: readMax=\(String(format: "%.1f", store.readMaxCueEnd())) target=\(String(format: "%.1f", target)) cues=\(store.cueCount) exit=\(exit) waited=\(Int(Date().timeIntervalSince(began) * 1000))ms readersRunning=\(nativeSubtitleReadersTask != nil)", category: .engine)
            return store.cueCount
        }
        return -1 // No store to prefill (distinct from empty 0).
    }

    func setNativeSubtitleSelectionState(_ state: NativeSubtitleSelectionState) {
        guard nativeSubtitleSelectionState != state else { return }
        nativeSubtitleSelectionState = state
        EngineLog.emitLazy("[AetherEngine] AE#1141 native subtitle selection state: \(state)", category: .engine)
    }

    func publishNativeSubtitleSelectionState(_ state: NativeSubtitleSelectionState, generation: UInt64) {
        if generation == nativeSubtitleSelectGeneration { setNativeSubtitleSelectionState(state) }
    }
    nonisolated static func nativeSelectionStateAfterSelect(ordinal: Int, landed: Bool) -> NativeSubtitleSelectionState { landed ? .selected(ordinal: ordinal) : .refused(ordinal: ordinal) }
    func resetNativeSubtitleSelectionState() { nativeSubtitleSelectGeneration &+= 1; setNativeSubtitleSelectionState(Self.nativeSelectionStateAfterReset(carrying: nativeSubtitleSelectionCarry)) }
    nonisolated static func nativeSelectionStateAfterReset(carrying ordinal: Int?) -> NativeSubtitleSelectionState { ordinal.map { .preparing(ordinal: $0) } ?? .idle }
    func beginNativeSubtitleSelectionCarry(_ ordinal: Int?) -> Int? { let prev = nativeSubtitleSelectionCarry; nativeSubtitleSelectionCarry = ordinal ?? prev; return prev }
    func endNativeSubtitleSelectionCarry(restoring previous: Int?) {
        nativeSubtitleSelectionCarry = previous
        if previous == nil, nativeSubtitleReapplyOrdinal == nil, case .preparing = nativeSubtitleSelectionState { setNativeSubtitleSelectionState(.idle) }
    }
    nonisolated static func nativeSubtitleOrdinal(forActiveTrack id: Int, in table: [NativeSubtitleTrackEntry]) -> Int? { table.firstIndex { $0.sourceStreamIndex == id || $0.externalID == id } }

    nonisolated static func externalSubtitleFillJobs(
        table: [NativeSubtitleTrackEntry], registry: [Int: ExternalSubtitleTrack], stores: [NativeSubtitleCueStore],
        defaultHeaders: [String: String], mediaURL: URL?, preserveASSMarkup: Bool = false
    ) -> [ExternalSubtitleFillJob] {
        struct Key: Hashable { let url: URL, headers: [String: String], authorizationID: ObjectIdentifier? }
        var authByKey: [Key: HTTPRequestAuthorization] = [:], seqByKey: [Key: Bool] = [:], order: [Key] = []
        var targetsByKey: [Key: [ExternalSubtitleFillJob.Target]] = [:], hintByKey: [Key: String] = [:]
        for (ordinal, entry) in table.enumerated() {
            guard let extID = entry.externalID, let track = registry[extID], ordinal < stores.count else { continue }
            stores[ordinal].setExternalTimelineOffsetSeconds(track.nativeTimelineOffsetSeconds)
            guard !entry.needsOCR else { continue }
            let key = Key(url: track.url, headers: resolvedSubtitleHeaders(for: track.url, explicit: track.httpHeaders, mediaURL: mediaURL, mediaHeaders: defaultHeaders),
                          authorizationID: track.httpRequestAuthorization.map(ObjectIdentifier.init))
            authByKey[key] = track.httpRequestAuthorization; seqByKey[key] = (seqByKey[key] ?? true) && track.readsSequentially
            if targetsByKey[key] == nil { order.append(key) }
            targetsByKey[key, default: []].append(.init(streamIndex: track.sourceStreamIndex, store: stores[ordinal], externalID: extID, language: track.language))
            if hintByKey[key] == nil, let hint = track.formatHint { hintByKey[key] = hint }
        }
        return order.map {
            ExternalSubtitleFillJob(url: $0.url, headers: $0.headers, httpRequestAuthorization: authByKey[$0],
                                    targets: targetsByKey[$0] ?? [], preserveASSMarkup: preserveASSMarkup,
                                    sequentialSource: seqByKey[$0] ?? false, formatHint: hintByKey[$0])
        }
    }

    nonisolated static func bitmapOCRSubtitleEntries(from tracks: [TrackInfo], isLive: Bool) -> [NativeSubtitleTrackEntry] {
        guard !isLive else { return [] }
        return tracks.filter { isBitmapSubtitleCodec($0.codec) }.map {
            .init(sourceStreamIndex: $0.isExternal ? nil : $0.id, externalID: $0.isExternal ? $0.id : nil,
                  language: $0.language, isForced: $0.isForced, needsOCR: true, title: $0.sourceTitle, isHearingImpaired: $0.isHearingImpaired)
        }
    }

    nonisolated static func nativeSubtitleRenditionInfos(for entries: [NativeSubtitleTrackEntry], reserving closedCaptionName: String? = nil) -> [NativeSubtitleRenditionInfo] {
        var nextSuffix: [String: Int] = [:]; if let closedCaptionName { nextSuffix[closedCaptionName] = 2 }
        return entries.enumerated().map { i, entry in
            let base = nativeSubtitleRenditionBaseName(language: entry.language, title: entry.title, isHearingImpaired: entry.isHearingImpaired) ?? "Subtitle \(i + 1)"
            var name = base
            if var suffix = nextSuffix[base] {
                repeat { name = "\(base) \(suffix)"; suffix += 1 } while nextSuffix[name] != nil
                nextSuffix[base] = suffix
            }
            nextSuffix[name] = 2
            return .init(language: entry.language, name: name, isForced: entry.isForced, isHearingImpaired: entry.isHearingImpaired)
        }
    }

    nonisolated static func nativeSubtitleRenditionBaseName(language: String?, title: String?, isHearingImpaired: Bool = false) -> String? {
        let languageName = language.flatMap { Locale.current.localizedString(forIdentifier: $0) }
        var cleanTitle = title?.replacingOccurrences(of: "\"", with: "'").components(separatedBy: .newlines).joined(separator: " ")
        if isHearingImpaired, let t = cleanTitle {
            cleanTitle = t.replacingOccurrences(of: #"\bSDH\b"#, with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\(\s*\)|\[\s*\]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        }
        cleanTitle = cleanTitle?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "-,/|")))
        if let t = cleanTitle, t.isEmpty || (language.map { languageMatches(t, $0) } ?? false) { cleanTitle = nil }
        switch (languageName, cleanTitle) {
        case let (name?, title?): return title.localizedCaseInsensitiveContains(name) ? title : "\(name) (\(title))"
        case let (name?, nil): return name; case let (nil, title?): return title; case (nil, nil): return nil
        }
    }

    nonisolated static func nativeSubtitleTrackID(forOptionAt optionIndex: Int, optionLanguageTags: [String?],
                                                  tracks: [NativeSubtitleTrack], table: [NativeSubtitleTrackEntry]) -> Int? {
        let count = min(tracks.count, table.count)
        let tagged = (0..<count).first { o in
            guard let lang = tracks[o].language else { return false }
            return nativeOptionIndex(forLanguage: lang, rank: NativeSubtitleTrack.sameLanguageRank(of: o, in: tracks), optionLanguageTags: optionLanguageTags) == optionIndex
        }
        let ordinal = tagged ?? (optionIndex < count && tracks[optionIndex].language == nil ? optionIndex : nil)
        return ordinal.flatMap { table[$0].externalID ?? table[$0].sourceStreamIndex }
    }

    nonisolated static func nativeOptionIndex(forLanguage language: String?, rank: Int, optionLanguageTags: [String?]) -> Int? {
        guard let language, rank >= 0 else { return nil }
        let matching = optionLanguageTags.indices.filter { languageMatches(optionLanguageTags[$0], language) }
        return rank < matching.count ? matching[rank] : nil
    }

    public func setNativeSubtitleRendering(_ active: Bool) {
        nativeSubtitleRenderingRequested = active; nativeRenderingImpliedByAirPlay = false
        if sessionPreservingReloadInFlight { pendingNativeRenderingRequest = active; return }
        if let id = activeSubtitleTrackIndex, styledInjectedSubtitleTrack(id: id) != nil { refreshInjectedASSSubtitleRendering(); return }
        guard active else { applyNativeSubtitleSelection(track: nativeSubtitleMarkerOrdinal); return }
        applyNativeSubtitleSelection(track: activeSubtitleTrackIndex.flatMap { Self.nativeSubtitleOrdinal(forActiveTrack: $0, in: nativeSubtitleTrackTable) })
    }

    // MARK: - Session-preserving reload carryover (#170)

    nonisolated static func subtitleSelectionRestoreAction(previousActiveIndex: Int?, previousSidecarURL: URL?, hostHadExplicitAction: Bool,
                                                           postLoadActiveIndex: Int?, postLoadSubtitleActive: Bool) -> SubtitleSelectionRestoreAction {
        if let index = previousActiveIndex { return index == postLoadActiveIndex ? .none : .reselect(index: index) }
        if let url = previousSidecarURL { return .sidecar(url) }
        return (hostHadExplicitAction && postLoadSubtitleActive) ? .clear : .none
    }

    nonisolated static func nativeOrdinalToReplay(previousOrdinal: Int?, matchesActiveTrack: Bool, previousActiveTrack: Int?,
                                                  currentOrdinal: Int?, table: [NativeSubtitleTrackEntry]) -> Int? {
        guard let previousOrdinal, currentOrdinal == nil else { return nil }
        if matchesActiveTrack, let track = previousActiveTrack, let recomputed = nativeSubtitleOrdinal(forActiveTrack: track, in: table) { return recomputed }
        return previousOrdinal
    }

    func currentReapplyOrdinalMatchesActiveTrack() -> Bool {
        guard let ordinal = nativeSubtitleReapplyOrdinal, let active = activeSubtitleTrackIndex else { return false }
        return Self.nativeSubtitleOrdinal(forActiveTrack: active, in: nativeSubtitleTrackTable) == ordinal
    }

    func captureSubtitleSessionCarryover() -> SubtitleSessionCarryover {
        var c = SubtitleSessionCarryover()
        c.externalTracks = externalSubtitleRegistry.sorted { $0.key < $1.key }.map { .init(id: $0.key, track: $0.value) }
        c.nextExternalOrdinal = nextExternalSubtitleOrdinal; c.hostExplicitSubtitleAction = hostExplicitSubtitleAction
        c.activeSubtitleTrackIndex = activeSubtitleTrackIndex
        c.primarySidecarURL = (isSubtitleActive && activeSubtitleTrackIndex == nil && activeEmbeddedSubtitleStreamIndex < 0) ? loadedSidecarURL : nil
        c.primarySidecarHeaders = c.primarySidecarURL == nil ? nil : loadedSidecarHeaders
        let sec = secondarySelectionForRebuild
        c.secondaryTrackIndex = sec.externalID ?? (sec.embeddedIndex >= 0 ? Int(sec.embeddedIndex) : nil)
        c.secondarySidecarURL = c.secondaryTrackIndex == nil ? sec.sidecarURL : nil
        c.secondarySidecarHeaders = c.secondarySidecarURL == nil ? nil : sec.sidecarHeaders
        c.nativeReapplyOrdinal = nativeSubtitleReapplyOrdinal; c.nativeSubtitleRenderingRequested = nativeSubtitleRenderingRequested
        c.reapplyOrdinalMatchesActiveTrack = currentReapplyOrdinalMatchesActiveTrack(); c.nativeMarkerOrdinal = nativeSubtitleMarkerOrdinal
        return c
    }

    func applySubtitleSessionCarryoverRegistrations(_ carryover: SubtitleSessionCarryover) {
        nativeSubtitleRenderingRequested = carryover.nativeSubtitleRenderingRequested
        for entry in carryover.externalTracks {
            externalSubtitleRegistry[entry.id] = entry.track
            subtitleTracks.append(entry.track.makeTrackInfo(id: entry.id, fallbackNumber: entry.id - Self.externalSubtitleTrackIDBase + 1))
        }
        nextExternalSubtitleOrdinal = max(nextExternalSubtitleOrdinal, carryover.nextExternalOrdinal)
        if carryover.hostExplicitSubtitleAction { hostExplicitSubtitleAction = true }
    }

    func restoreSubtitleSelection(from carryover: SubtitleSessionCarryover, resumeAnchor: Double?) {
        var anchor = max(0, resumeAnchor ?? 0)
        if duration > 0 { anchor = min(anchor, duration) }
        let startAt = anchor > 0 ? anchor : sourceTime
        switch Self.subtitleSelectionRestoreAction(previousActiveIndex: carryover.activeSubtitleTrackIndex, previousSidecarURL: carryover.primarySidecarURL,
                                                   hostHadExplicitAction: carryover.hostExplicitSubtitleAction,
                                                   postLoadActiveIndex: activeSubtitleTrackIndex, postLoadSubtitleActive: isSubtitleActive) {
        case .reselect(let index): selectSubtitleTrack(index: index, startAt: startAt)
        case .sidecar(let url): startSidecarDecode(url: url, httpHeaders: carryover.primarySidecarHeaders, externalTrackID: nil)
        case .clear: clearSubtitle()
        case .none: break
        }
        if let secondary = carryover.secondaryTrackIndex { selectSecondarySubtitleTrack(index: secondary, startAt: startAt) }
        else if let url = carryover.secondarySidecarURL { selectSecondarySidecarSubtitle(url: url, httpHeaders: carryover.secondarySidecarHeaders) }
        nativeSubtitleMarkerOrdinal = carryover.nativeMarkerOrdinal
        if let pending = pendingNativeRenderingRequest { pendingNativeRenderingRequest = nil; setNativeSubtitleRendering(pending) }
        else if let ordinal = Self.nativeOrdinalToReplay(previousOrdinal: carryover.nativeReapplyOrdinal, matchesActiveTrack: carryover.reapplyOrdinalMatchesActiveTrack,
                                                         previousActiveTrack: carryover.activeSubtitleTrackIndex, currentOrdinal: nativeSubtitleReapplyOrdinal,
                                                         table: nativeSubtitleTrackTable) {
            EngineLog.emitLazy("[AetherEngine] #170 re-applying native subtitle ordinal=\(ordinal) after session-preserving reload", category: .engine)
            applyNativeSubtitleSelection(track: ordinal)
        }
    }

    // MARK: - Native legible deselect pin (Sodalite#38, #65) & menu markers (AE#1052)

    func forceNativeLegibleDeselectedUntilHostSelects() {
        cancelNativeLegibleDeselectPin()
        guard nativeSubtitleReapplyOrdinal == nil, let item = currentAVPlayer?.currentItem else { return }
        currentAVPlayer?.appliesMediaSelectionCriteriaAutomatically = false
        nativeLegibleDeselectPinTask = Task { @MainActor [weak self] in
            guard let self, let group = try? await item.asset.loadMediaSelectionGroup(for: .legible), !Task.isCancelled, !group.options.isEmpty else { return }
            var attempts = 0
            while attempts < 25, !Task.isCancelled, self.nativeSubtitleReapplyOrdinal == nil, self.currentAVPlayer?.currentItem === item {
                if attempts == 0 || item.currentMediaSelection.selectedMediaOption(in: group) != nil {
                    item.select(nil, in: group)
                    EngineLog.emitLazy("[AetherEngine] Sodalite#38 native legible force-deselected (attempt \(attempts))", category: .engine)
                }
                attempts += 1; try? await Task.sleep(nanoseconds: 40_000_000)
            }
            guard !Task.isCancelled, self.nativeSubtitleReapplyOrdinal == nil, self.currentAVPlayer?.currentItem === item else { return }
            self.armNativeLegibleReselectionObserver(item: item, group: group)
        }
    }

    private func armNativeLegibleReselectionObserver(item: AVPlayerItem, group: AVMediaSelectionGroup) {
        nativeLegibleDeselectPinItem = item; nativeLegibleDeselectPinGroup = group
        nativeLegibleDeselectPinObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let pinned = self.nativeLegibleDeselectPinItem, let group = self.nativeLegibleDeselectPinGroup,
                      pinned === self.currentAVPlayer?.currentItem else { return }
                guard self.nativeSubtitleReapplyOrdinal == nil else { self.cancelNativeLegibleDeselectPin(); return }
                guard let selected = pinned.currentMediaSelection.selectedMediaOption(in: group) else { return }
                guard self.nativeLegibleDeselectPinBurst.admit(now: Date().timeIntervalSinceReferenceDate) else {
                    EngineLog.emitLazy("[AetherEngine] Sodalite#65: the system keeps re-selecting legible option \"\(selected.displayName)\"; standing down, the caption box stays", category: .engine)
                    self.cancelNativeLegibleDeselectPin(); return
                }
                pinned.select(nil, in: group)
                let trackID = group.options.firstIndex(of: selected).flatMap {
                    Self.nativeSubtitleTrackID(forOptionAt: $0, optionLanguageTags: group.options.map(\.extendedLanguageTag),
                                               tracks: self.nativeSubtitleTracks, table: self.nativeSubtitleTrackTable)
                }
                EngineLog.emitLazy("[AetherEngine] Sodalite#65: legible option \"\(selected.displayName)\" was selected from outside the engine (iOS automatic captions); deselected again, publishing the request (lang=\(selected.extendedLanguageTag ?? "none") track=\(trackID.map(String.init) ?? "none"))", category: .engine)
                self.systemCaptionRequest.send(SystemCaptionRequest(language: selected.extendedLanguageTag, trackID: trackID))
            }
        }
    }

    func cancelNativeLegibleDeselectPin() {
        nativeLegibleDeselectPinTask?.cancel(); nativeLegibleDeselectPinTask = nil
        if let observer = nativeLegibleDeselectPinObserver { NotificationCenter.default.removeObserver(observer); nativeLegibleDeselectPinObserver = nil }
        nativeLegibleDeselectPinItem = nil; nativeLegibleDeselectPinGroup = nil; nativeLegibleDeselectPinBurst.reset()
    }

    func silenceNativeRendition(ordinal: Int?, displaying: Int?) -> [NativeSubtitleCueStore] {
        guard let stores = nativeVideoSession?.nativeSubtitleCueStoresForSession else { return [] }
        var pendingLift: [NativeSubtitleCueStore] = []
        for (i, store) in stores.enumerated() {
            if i == ordinal { store.servesSilently = true }
            else if store.servesSilently, i != displaying { pendingLift.append(store) }
            else { store.servesSilently = false }
        }
        return pendingLift
    }

    nonisolated static func liftNativeSilence(_ stores: [NativeSubtitleCueStore]) { stores.forEach { $0.servesSilently = false } }

    // MARK: - Remote-HLS bypass & injected renditions (AE#154, #316)

    func publishRemoteHLSSubtitleTracks(host: NativeAVPlayerHost) {
        remoteHLSSubtitleDiscoveryTask?.cancel()
        guard let item = host.avPlayer.currentItem else { return }
        remoteHLSSubtitleDiscoveryTask = Task { @MainActor [weak self] in
            var group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            if group?.options.isEmpty ?? true {
                for await ready in host.$isReady.values where ready { break }
                guard !Task.isCancelled else { return }
                group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            }
            guard let group, !group.options.isEmpty, let self, !Task.isCancelled, self.currentAVPlayer?.currentItem === item else { return }
            var snapshots: [RemoteHLSMediaSelection.LegibleOption] = []
            for option in group.options {
                snapshots.append(.init(
                    displayName: option.displayName, extendedLanguageTag: option.extendedLanguageTag,
                    isDefault: group.defaultOption == option, isForced: option.hasMediaCharacteristic(.containsOnlyForcedSubtitles),
                    isSDH: option.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility) && option.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility),
                    playlistName: await RemoteHLSMediaSelection.playlistName(of: option)))
            }
            let injected = Set(self.injectedSubtitleRenditionNames.values)
            self.subtitleTracks = RemoteHLSMediaSelection.mergedSubtitleTracks(existing: self.subtitleTracks, legible: snapshots, injectedNames: injected)
            EngineLog.emitLazy("[AetherEngine] AE#154: remote-HLS legible group surfaced \(group.options.count) subtitle rendition(s)\(injected.isEmpty ? "" : ", \(injected.count) of them engine-injected (#316)")", category: .engine)
            for await ready in host.$isReady.values where ready { break }
            guard !Task.isCancelled, self.currentAVPlayer?.currentItem === item, !self.hostExplicitSubtitleAction else { return }
            if let selected = item.currentMediaSelection.selectedMediaOption(in: group), let ordinal = group.options.firstIndex(of: selected) {
                let selectedName = await RemoteHLSMediaSelection.playlistName(of: selected) ?? selected.displayName
                self.adoptRemoteHLSSubtitleSelection(name: selectedName, ordinal: ordinal, from: item)
            }
        }
    }

    func adoptRemoteHLSSubtitleSelection(name: String, ordinal: Int, from item: AVPlayerItem) {
        guard !Task.isCancelled, currentAVPlayer?.currentItem === item, !hostExplicitSubtitleAction else { return }
        let id = injectedSubtitleRenditionNames.first { $0.value == name }?.key ?? RemoteHLSMediaSelection.subtitleTrackIDBase + ordinal
        if styledInjectedSubtitleTrack(id: id) != nil { selectSubtitleTrack(index: id, startAt: sourceTime) }
        else { activeSubtitleTrackIndex = id; isSubtitleActive = true }
        EngineLog.emitLazy("[AetherEngine] AE#154: mirrored auto-selected legible option ordinal=\(ordinal)", category: .engine)
    }

    func selectInjectedSubtitleRendition(id: Int, name: String) {
        guard currentAVPlayer?.currentItem != nil else { return }
        cancelSidecarTask(); clearSubtitleDrainTarget(channel: .primary, reason: .injectedRenditionSelected)
        activeEmbeddedSubtitleStreamIndex = -1; subtitleCues = []; loadedSidecarURL = nil; loadedSidecarHeaders = nil
        isSubtitleActive = true; activeSubtitleTrackIndex = id; isLoadingSubtitles = false
        updateInjectedSubtitleMediaSelection(id: id, name: name, nativeRendering: true)
    }

    private func styledInjectedSubtitleTrack(id: Int) -> ExternalSubtitleTrack? {
        guard loadedOptions.preserveASSMarkup, injectedSubtitleRenditionNames[id] != nil,
              let track = externalSubtitleRegistry[id],
              ExternalSubtitleTrack.codecName(url: track.url, formatHint: track.formatHint) == "ass" else { return nil }
        return track
    }

    private func deselectInjectedSubtitleForOverlay() {
        guard let id = activeSubtitleTrackIndex, injectedSubtitleRenditionNames[id] != nil else { return }
        injectedSubtitleSelectionTask?.cancel(); injectedSubtitleSelectionTask = nil
        deselectInjectedRenditionNow(); forceNativeLegibleDeselectedUntilHostSelects()
    }

    func refreshInjectedASSSubtitleRendering() {
        guard let id = activeSubtitleTrackIndex, styledInjectedSubtitleTrack(id: id) != nil, let name = injectedSubtitleRenditionNames[id] else { return }
        updateInjectedSubtitleMediaSelection(id: id, name: name, nativeRendering: nativeSubtitleRenderingRequested || pictureInPictureActive || externalPlaybackHoldsThePicture)
    }

    private func updateInjectedSubtitleMediaSelection(id: Int, name: String, nativeRendering: Bool) {
        injectedSubtitleSelectionTask?.cancel(); injectedSubtitleSelectionTask = nil; cancelNativeLegibleDeselectPin()
        guard let item = currentAVPlayer?.currentItem else { return }
        injectedRenditionSelectGeneration &+= 1; let generation = injectedRenditionSelectGeneration
        let provider = remoteHLSSubtitleProxy?.provider, ordinal = provider?.ordinal(forExternalID: id)
        if let provider, let ordinal { provider.prioritizeFill(ordinal: ordinal) }
        let ownsLoading = styledInjectedSubtitleTrack(id: id) == nil
        injectedSubtitleSelectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func stillWanted() -> Bool {
                !Task.isCancelled && generation == self.injectedRenditionSelectGeneration && self.currentAVPlayer?.currentItem === item
                    && self.remoteHLSSubtitleProxy?.provider === provider && self.activeSubtitleTrackIndex == id
            }
            self.currentAVPlayer?.appliesMediaSelectionCriteriaAutomatically = false
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible), stillWanted() else { return }
            var snapshots: [RemoteHLSMediaSelection.LegibleOption] = []
            for option in group.options {
                let playlistName = await RemoteHLSMediaSelection.playlistName(of: option)
                guard stillWanted() else { return }
                snapshots.append(.init(displayName: option.displayName, extendedLanguageTag: nil, isDefault: false, isForced: false, isSDH: false, playlistName: playlistName))
            }
            guard let index = RemoteHLSMediaSelection.injectedRenditionIndex(named: name, in: snapshots) else {
                EngineLog.emitLazy("[AetherEngine] #316: injected rendition \"\(name)\" is not in the item's legible group (\(snapshots.map(RemoteHLSMediaSelection.injectionKey).joined(separator: ", ")))", category: .engine)
                if !nativeRendering { self.forceNativeLegibleDeselectedUntilHostSelects() }; return
            }
            let option = group.options[index]; var waited = false
            if let provider, let ordinal, let serve = provider.renditionServe(ordinal: ordinal), serve == .retryLater || serve == .failedFill {
                waited = true
                if let shown = item.currentMediaSelection.selectedMediaOption(in: group), shown != option { item.select(nil, in: group) }
                if ownsLoading { self.isLoadingSubtitles = true }
                EngineLog.emitLazy("[AetherEngine] AE#984: injected rendition \"\(name)\" waits for its sidecar before AVPlayer sees it", category: .engine)
                let began = Date()
                let outcome = await Self.awaitInjectedRenditionSettled(serve: { provider.renditionServe(ordinal: ordinal) }, isCurrent: { stillWanted() })
                guard outcome != .superseded else { return }
                if ownsLoading { self.isLoadingSubtitles = false }
                let secs = String(format: "%.1f", Date().timeIntervalSince(began))
                if outcome == .failed {
                    EngineLog.emitLazy("[AetherEngine] AE#984: the sidecar for injected rendition \"\(name)\" could not be read after \(secs)s; leaving it unselected", category: .engine)
                    return
                }
                EngineLog.emitLazy("[AetherEngine] AE#984: sidecar for injected rendition \"\(name)\" ready after \(secs)s", category: .engine)
            }
            let refused = provider.flatMap { p in ordinal.map { p.renditionWasRefused(ordinal: $0) } } ?? false
            if waited || refused, item.currentMediaSelection.selectedMediaOption(in: group) == option {
                item.select(nil, in: group); try? await Task.sleep(nanoseconds: 100_000_000); guard stillWanted() else { return }
            }
            if nativeRendering { self.releaseInjectedRenditionSuppression() }
            else if self.injectedRenditionSuppression?.item !== item {
                item.select(nil, in: group)
                while !self.hiddenRenditionMayJoin() { try? await Task.sleep(nanoseconds: 200_000_000); guard stillWanted() else { return } }
                try? await Task.sleep(nanoseconds: 100_000_000); guard stillWanted() else { return }
                self.suppressInjectedRenditionDrawing(on: item)
            }
            item.select(group.options[index], in: group)
            self.injectedRenditionSelection = InjectedRenditionSelection(item: item, group: group)
            EngineLog.emitLazy("[AetherEngine] #316: selected injected rendition \"\(name)\" for external id=\(id)" + (nativeRendering ? "" : ", drawn by the host overlay (rendition suppressed)"), category: .engine)
        }
    }

    private func suppressInjectedRenditionDrawing(on item: AVPlayerItem) {
        releaseInjectedRenditionSuppression()
        let output = AVPlayerItemLegibleOutput(); output.suppressesPlayerRendering = true
        item.add(output); injectedRenditionSuppression = InjectedRenditionSuppression(output: output, item: item)
    }

    private func hiddenRenditionMayJoin() -> Bool {
        if let provider = remoteHLSSubtitleProxy?.provider, !provider.isFillFinished { return false }
        #if DEBUG
        if hiddenRenditionIgnoresPlaybackForTesting { return true }
        #endif
        return currentAVPlayer?.timeControlStatus == .playing
    }

    private func deselectInjectedRenditionNow() {
        guard let selection = injectedRenditionSelection else { return }
        injectedRenditionSelection = nil
        if let item = selection.item, item === currentAVPlayer?.currentItem { item.select(nil, in: selection.group) }
    }

    func releaseInjectedRenditionSuppression() {
        guard let suppression = injectedRenditionSuppression else { return }
        injectedRenditionSuppression = nil; suppression.item?.remove(suppression.output)
    }

    enum InjectedRenditionSettle: Equatable { case ready, failed, superseded }

    static func awaitInjectedRenditionSettled(serve: () -> NativeSubtitleCueStore.WholeProgramServe?,
                                              isCurrent: () -> Bool, pollNanoseconds: UInt64 = 250_000_000) async -> InjectedRenditionSettle {
        while true {
            guard isCurrent() else { return .superseded }
            switch serve() { case .retryLater: break; case .failedFill: return .failed; case .complete, .waitForReader, nil: return .ready }
            do { try await Task.sleep(nanoseconds: pollNanoseconds) } catch { return .superseded }
        }
    }

    func selectRemoteHLSSubtitleTrack(id: Int) {
        guard let ordinal = RemoteHLSMediaSelection.ordinal(forTrackID: id), let item = currentAVPlayer?.currentItem else { return }
        cancelNativeLegibleDeselectPin(); cancelSidecarTask()
        injectedSubtitleSelectionTask?.cancel(); injectedSubtitleSelectionTask = nil
        subtitleCues = []; isSubtitleActive = true; activeSubtitleTrackIndex = id; isLoadingSubtitles = false
        Task { @MainActor in
            self.currentAVPlayer?.appliesMediaSelectionCriteriaAutomatically = false
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible), ordinal < group.options.count,
                  self.currentAVPlayer?.currentItem === item, self.activeSubtitleTrackIndex == id else { return }
            self.releaseInjectedRenditionSuppression(); self.injectedRenditionSelection = nil
            item.select(group.options[ordinal], in: group)
            EngineLog.emitLazy("[AetherEngine] AE#154: remote-HLS legible select ordinal=\(ordinal) (\(group.options[ordinal].displayName))", category: .engine)
        }
    }
}

struct InjectedRenditionSuppression { let output: AVPlayerItemLegibleOutput; weak var item: AVPlayerItem? }
struct InjectedRenditionSelection { weak var item: AVPlayerItem?; let group: AVMediaSelectionGroup }

struct SubtitleDrainChannelWork {
    let channel: SubtitleChannel, streamIndex: Int32, store: SubtitlePacketStore, isReset: Bool
    let window: (from: Double, through: Double), coverageStart: Double?, retained: SubtitleResolutionStatement.Retention?
    let decoder: EmbeddedSubtitleDecoder, entries: [StoredSubtitlePacket], decodeEnd: Int
    let reachedWindowEnd: Bool, appendCounter: UInt64, capped: Bool, gapHold: SubtitleOverlayDrainer.HarvestGapHold?
}

struct SubtitleDrainTickWork {
    let playhead: Double; var seekGeneration: UInt64 = 0, channels: [SubtitleDrainChannelWork] = [], prefetchNeedsReanchor = false
    var decodeHandoff: SubtitleDrainDecodeHandoff { .init(jobs: channels.map { ($0.decoder, $0.entries[..<$0.decodeEnd]) }) }
}

/// Off-MainActor decode batch; reuses one `AVPacket` and one scratch buffer across the entire tick.
struct SubtitleDrainDecodeHandoff: @unchecked Sendable {
    let jobs: [(decoder: EmbeddedSubtitleDecoder, packets: ArraySlice<StoredSubtitlePacket>)]
    var isEmpty: Bool { jobs.allSatisfy { $0.packets.isEmpty } }

    func decode() -> [[EmbeddedSubtitleDecoder.SubtitleEvent?]] {
        guard let pkt = av_packet_alloc() else { return jobs.map { Array(repeating: nil, count: $0.packets.count) } }
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        var scratch: [UInt8] = []
        return jobs.map { job in job.packets.map { AetherEngine.decodeStoredSubtitlePacket($0, with: job.decoder, packet: pkt, scratch: &scratch) } }
    }
}

private struct PreparedSidecarDecoder: @unchecked Sendable { let decoder: EmbeddedSubtitleDecoder? }
private struct NativeSubtitleLoopState: Sendable { var parkLogged = false, totalCues = 0, lastPosition: Double? }
private struct NativeSubtitleRoutes: @unchecked Sendable {
    let map: [Int32: (decoder: EmbeddedSubtitleDecoder, store: NativeSubtitleCueStore, tb: AVRational)]
}
@MainActor
private struct ArmedDrainerWakeup {
    let gate: SubtitleWakeupGate, engineID: ObjectIdentifier
    let cancellables: [AnyCancellable], tokens: [(SubtitlePacketStore, UInt64)]
    weak var deallocGuard: AnyCancellable?
    func wait() async {
        let gate = self.gate
        defer { SubtitleWakeupGate.clearParked(gate, for: engineID); cancellables.forEach { $0.cancel() }; tokens.forEach { $0.0.removeAppendObserver($0.1) } }
        await withTaskCancellationHandler { await gate.wait() } onCancel: { gate.fire() }
    }
}
