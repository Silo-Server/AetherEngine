import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// VOD producer revive gate with explicit reset policy and optional wall-clock ceiling (#99, AE#1085).
struct ReviveBudget {
    enum Reset: Equatable { case never, onProgress }
    struct Ceiling: Equatable { let maxRevives: Int; let windowSeconds: TimeInterval }

    let maxAttempts: Int, reset: Reset, ceiling: Ceiling?
    private(set) var attempts = 0, refusedByCeiling = false
    private var progressAtLastAdmit: Int? = nil, admittedAt: [DispatchTime] = []

    init(maxAttempts: Int, reset: Reset = .never, ceiling: Ceiling? = nil) {
        self.maxAttempts = maxAttempts; self.reset = reset; self.ceiling = ceiling
    }

    mutating func admit(progress: Int = 0, now: DispatchTime = .now()) -> Bool {
        if reset == .onProgress, let last = progressAtLastAdmit, progress > last { attempts = 0 }
        progressAtLastAdmit = progress; attempts += 1; refusedByCeiling = false
        guard attempts <= maxAttempts else { return false }
        guard let ceiling else { return true }
        admittedAt.removeAll { Self.seconds(from: $0, to: now) >= ceiling.windowSeconds }
        guard admittedAt.count < ceiling.maxRevives else { refusedByCeiling = true; return false }
        admittedAt.append(now); return true
    }

    var revivesInWindow: Int { admittedAt.count }
    private static func seconds(from: DispatchTime, to: DispatchTime) -> TimeInterval {
        to.uptimeNanoseconds > from.uptimeNanoseconds ? TimeInterval(to.uptimeNanoseconds - from.uptimeNanoseconds) / 1_000_000_000 : 0
    }
}

/// Per-refusal-window wall-clock revive budget for metered/refusing origins (#377 round 6).
struct RefusingSourceReviveBudget {
    static let defaultBudgetSeconds: TimeInterval = 600, defaultNewWindowAfterSeconds: TimeInterval = 180
    let budgetSeconds: TimeInterval, newWindowAfterSeconds: TimeInterval
    private(set) var attempts = 0
    private var windowStartedAt: DispatchTime? = nil, lastAdmittedAt: DispatchTime? = nil

    init(budgetSeconds: TimeInterval = defaultBudgetSeconds, newWindowAfterSeconds: TimeInterval = defaultNewWindowAfterSeconds) {
        self.budgetSeconds = budgetSeconds; self.newWindowAfterSeconds = newWindowAfterSeconds
    }

    mutating func admit(now: DispatchTime = .now()) -> Bool {
        let continuing = lastAdmittedAt.map { Self.seconds(from: $0, to: now) <= newWindowAfterSeconds } ?? false
        lastAdmittedAt = now
        guard continuing, let started = windowStartedAt else { windowStartedAt = now; attempts = 1; return budgetSeconds > 0 }
        attempts += 1; return Self.seconds(from: started, to: now) < budgetSeconds
    }

    func elapsedSeconds(now: DispatchTime = .now()) -> TimeInterval { windowStartedAt.map { Self.seconds(from: $0, to: now) } ?? 0 }
    private static func seconds(from: DispatchTime, to: DispatchTime) -> TimeInterval {
        to.uptimeNanoseconds >= from.uptimeNanoseconds ? Double(to.uptimeNanoseconds - from.uptimeNanoseconds) / 1_000_000_000 : 0
    }
}

/// Collapses burst seek restarts to one in-flight + one pending, with authoritative slot priority (#35, #79, #178).
struct RestartCoalescer {
    private var inFlight = false, pending: Int? = nil, pendingAuthoritative = false
    var isInFlight: Bool { inFlight }

    mutating func begin(_ idx: Int, authoritative: Bool = false) -> Bool {
        if inFlight {
            if authoritative { pending = idx; pendingAuthoritative = true }
            else if !pendingAuthoritative { pending = idx }
            return false
        }
        inFlight = true; return true
    }

    mutating func clearSupersededAuthoritativePending() {
        guard pendingAuthoritative else { return }
        pending = nil; pendingAuthoritative = false
    }

    mutating func next(justRan idx: Int) -> Int? {
        defer { pending = nil; pendingAuthoritative = false }
        if let p = pending, p != idx { return p }
        inFlight = false; return nil
    }
}

extension HLSVideoEngine {

    // MARK: - Pure recovery & reopen policies

    enum LiveReopenTransport: Equatable, Sendable { case url, customFactory, none }
    enum CredentialRefusalPlan: Equatable { case revive, awaitRenewal }
    enum WedgeRepair: Equatable { case reanchorProducer, nudgeConsumerFirst }

    static let rateLimitVerdictWindowSeconds: TimeInterval = 60, credentialRenewalGraceSeconds: TimeInterval = 10

    static func isFatalVODPumpExit(reason: HLSSegmentProducer.PumpExitReason, isLive: Bool, packetsWritten: Int, cachedSegments: Int) -> Bool {
        guard !isLive else { return false }
        switch reason { case .readError, .eof: return packetsWritten == 0 && cachedSegments == 0; default: return false }
    }
    static func shouldReanchorVODAfterGateStarvation(isLive: Bool, videoGateOpened: Bool, hadRestartTarget: Bool, lastDroppedKeyframePts: Int64) -> Bool {
        !isLive && !videoGateOpened && hadRestartTarget && lastDroppedKeyframePts != Int64.min
    }
    static func planSegmentIndex(forSourcePts pts: Int64, plan: [Segment]) -> Int? {
        var result: Int? = nil
        for (i, seg) in plan.enumerated() { if seg.startPts <= pts { result = i } else { break } }
        return result
    }
    static func shouldReviveVODAfterReadError(isLive: Bool, packetsWritten: Int, cachedSegments: Int) -> Bool {
        !isLive && (packetsWritten > 0 || cachedSegments > 0)
    }
    static func shouldHaltLiveProduction(reason: HLSSegmentProducer.PumpExitReason, sourceReopenable: Bool) -> Bool {
        switch reason {
        case .segmentStall, .decryptionRefused: return true
        case .sourceReplay, .eof, .readError, .keyframeStarvation: return !sourceReopenable
        case .stopRequested, .muxerFailed, .backpressureWedge, .needsAudioSampleEntryPrime, .videoConfigurationChanged: return false
        }
    }
    static func liveReopenTransport(sourceReopenableByURL: Bool, hasCustomSourceReopenFactory: Bool) -> LiveReopenTransport {
        sourceReopenableByURL ? .url : hasCustomSourceReopenFactory ? .customFactory : .none
    }
    var activeLiveReopenTransport: LiveReopenTransport {
        withSession { Self.liveReopenTransport(sourceReopenableByURL: sourceReopenableByURL, hasCustomSourceReopenFactory: customSourceReopenFactory != nil && $0.sideAudioDemuxer == nil) }
    }
    static func liveRecoveryBudgetDecision(progressIndex: Int, lastProgressIndex: Int, barrenCycles: Int, cap: Int) -> (proceed: Bool, newBarrenCycles: Int) {
        let cycles = progressIndex == lastProgressIndex ? barrenCycles + 1 : 0; return (cycles < cap, cycles)
    }
    static func liveReopenExhaustionEscalatesToHost(transport: LiveReopenTransport) -> Bool { transport != .none }
    static func liveJoinFoundNoEntryPoint(reason: HLSSegmentProducer.PumpExitReason, segmentsProduced: Int, starvedVideoDrops: Int) -> Bool {
        if case .keyframeStarvation = reason { return segmentsProduced == 0 && starvedVideoDrops > 0 }; return false
    }
    static func vodRecoveryAnchor(frozenPosition: Double, pendingSeekTarget: Double?, hasRendered: Bool, startPosition: Double?) -> Double {
        if pendingSeekTarget == nil, !hasRendered, let startPosition { return startPosition }
        return AetherEngine.recoveryAnchorPosition(frozenPosition: frozenPosition, pendingSeekTarget: pendingSeekTarget, currentRendered: frozenPosition)
    }
    static func credentialRefusalPlan(refusedRevision: UInt64, currentRevision: UInt64) -> CredentialRefusalPlan {
        currentRevision != refusedRevision ? .revive : .awaitRenewal
    }
    static func meteredReviveStillOwed(sessionUnchanged: Bool, deadProducerInstalled: Bool) -> Bool { sessionUnchanged && deadProducerInstalled }
    static func rateLimitReviveDelay(attempt: Int) -> TimeInterval {
        let ladder: [TimeInterval] = [3, 8, 20, 45]
        return attempt >= 1 ? ladder[min(attempt - 1, ladder.count - 1)] : ladder[0]
    }
    static func wedgeRepair(targetStored: Bool) -> WedgeRepair { targetStored ? .nudgeConsumerFirst : .reanchorProducer }
    nonisolated static func codecConfigurationRecord(_ stream: UnsafeMutablePointer<AVStream>) -> Data {
        guard let c = stream.pointee.codecpar, let ed = c.pointee.extradata, c.pointee.extradata_size > 0 else { return Data() }
        return Data(bytes: ed, count: Int(c.pointee.extradata_size))
    }
    var honouredStartSeconds: Double? {
        guard !isLiveSession, !sequentialOriginPinsProducerToZero, let start = initialStartSeconds, start > 0 else { return nil }
        return start
    }

    // MARK: - Pump finish dispatcher

    func giveUpLiveJoinWithoutEntryPoint() { escalateLiveReopenExhaustion(transport: activeLiveReopenTransport) }

    func escalateLiveReopenExhaustion(transport: LiveReopenTransport, replayRejected: Bool? = nil) {
        guard Self.liveReopenExhaustionEscalatesToHost(transport: transport) else { return }
        provider?.markLiveProductionHalted()
        let (rejected, failed) = withSession { s -> (Bool, HLSSegmentProducer?) in
            if replayRejected == false { s.liveRecoveryHasVerifiedReplay = false; s.liveSourceRequiresNegotiation = true }
            let r = replayRejected ?? s.liveRecoveryHasVerifiedReplay; s.liveRecoveryProducer = nil; return (r, s.producer)
        }
        if let failed { _ = retireLiveSourceConnection(failedProducer: failed) }
        notifyLiveSourceReset(replayRejected: rejected)
    }

    func retryLiveSourceRecovery() -> Bool {
        let snap = withSession { s -> (prov: VideoSegmentProvider?, current: HLSSegmentProducer?, transport: LiveReopenTransport, hasVerifiedReplay: Bool, requiresNegotiation: Bool) in
            let transport = Self.liveReopenTransport(sourceReopenableByURL: sourceReopenableByURL, hasCustomSourceReopenFactory: customSourceReopenFactory != nil && s.sideAudioDemuxer == nil)
            return (s.provider, s.producer, transport, s.liveRecoveryHasVerifiedReplay, s.liveSourceRequiresNegotiation)
        }
        guard isLiveSession, !snap.requiresNegotiation, let current = snap.current, snap.transport != .none else { return false }
        let hasHistory = snap.hasVerifiedReplay || (snap.prov?.liveContinuationPoint().nextIndex ?? 0) > 0
        guard hasHistory else { return false }
        guard snap.prov?.liveProductionHalted == true else { return true }
        enum Claim { case claimed, alreadyActive, ineligible }
        let claim = withSession { s -> Claim in
            guard s.producer === current, !s.liveSourceRequiresNegotiation else { return .ineligible }
            if s.liveRecoveryProducer === current { return .alreadyActive }
            s.liveRecoveryProducer = current; s.barrenReopenCycles = 0; return .claimed
        }
        switch claim {
        case .claimed: break
        case .alreadyActive: return true
        case .ineligible: return false
        }
        snap.prov?.resumeLiveProduction()
        current.stop()
        guard retireLiveSourceConnection(failedProducer: current) else { return false }
        EngineLog.emitLazy("[HLSVideoEngine] host resumed live source recovery with retained cache and replay history", category: .session)
        onLiveSourceReopening?()
        BlockingWork.detached(priority: .userInitiated) { [weak self] in
            guard let self, self.currentProducerIs(current) else { return }
            guard current.waitForFinish(timeout: 5) else {
                if self.currentProducerIs(current) { self.escalateLiveReopenExhaustion(transport: snap.transport) }; return
            }
            await self.performLiveReopen(failedProducer: current)
        }
        return true
    }

    func handlePumpFinished(_ prod: HLSSegmentProducer, reason: HLSSegmentProducer.PumpExitReason) {
        let (isCurrent, alreadyRecovering) = withSession { ($0.producer === prod, $0.liveRecoveryProducer === prod) }
        guard isCurrent else {
            if case .stopRequested = reason {} else {
                EngineLog.emitLazy("[HLSVideoEngine] superseded producer exited (reason=\(reason)); not the session's pump, ignored", category: .session)
            }
            return
        }
        guard !alreadyRecovering else { return }

        switch reason {
        case .videoConfigurationChanged(let summary): recordVODVideoConfigurationMismatch(prod, summary: summary); return
        case .backpressureWedge: handleBackpressureWedge(); return
        case .needsAudioSampleEntryPrime: handleAudioSampleEntryPrimeNeeded(prod); return
        case .muxerFailed:
            if prod.audioMoovPrimeUnobtainable { withSession { $0.sessionAudioMoovPrimeUnobtainable = true } }
            if !isLiveSession, let bridge = prod.audioBridgeFeedStats, bridge.decodedNothing {
                EngineLog.emitLazy("[HLSVideoEngine] AE#396 the audio bridge decoded nothing, so the mp4 sample entry can never be built and a revive would re-read the same bytes: \(bridge.summary)", category: .session)
                surfaceVODSourceFailure(FFmpegErr.einval, "Audio track could not be decoded", kind: .audioBridgeProducedNoOutput); return
            }
            if isLiveSession { handleLiveMuxerFailure(prod) } else { handleVODMuxerFailure() }; return
        case .decryptionRefused(let kind) where !isLiveSession:
            EngineLog.emitLazy("[HLSVideoEngine] AE#1180 the pump met a sample the keys do not cover (\(kind.rawValue)); a revive would read it again, surfacing it", category: .session)
            let err: AetherEngineError = kind == .encryptedWithoutKey ? .encryptedWithoutKey : .decryptionFailed
            surfaceVODSourceFailure(-1, err.errorDescription ?? kind.rawValue, kind: kind); return
        case .readError(let code) where !isLiveSession: handleVODReadErrorDispatch(code, deadProducer: prod); return
        default: break
        }

        if case .eof = reason, Self.shouldReanchorVODAfterGateStarvation(
            isLive: isLiveSession, videoGateOpened: prod.videoGateOpened,
            hadRestartTarget: prod.hasRestartTarget, lastDroppedKeyframePts: prod.lastPregateDroppedKeyframePts),
           handleVODGateStarvationExit(prod) { return }
        if case .eof = reason, !isLiveSession, sequentialOrigin { provider?.markSequentialEnded() }
        if Self.isFatalVODPumpExit(reason: reason, isLive: isLiveSession, packetsWritten: prod.packetsWrittenCount, cachedSegments: cache?.count ?? 0) {
            EngineLog.emitLazy("[HLSVideoEngine] #126 VOD pump reached \(reason) without producing anything (0 packets written, 0 segments cached); surfacing fatal source failure", category: .session)
            surfaceVODSourceFailure(FFmpegErr.eio, "Source produced no playable media"); return
        }
        if isLiveSession { handleLivePumpExit(prod, reason: reason) }
    }

    private func handleVODReadErrorDispatch(_ code: Int32, deadProducer prod: HLSSegmentProducer) {
        if sequentialOriginPinsProducerToZero {
            EngineLog.emitLazy("[HLSVideoEngine] sequential-origin VOD pump died (readError \(code)); revive cannot resume at an offset, surfacing source failure", category: .session)
            surfaceReadFailure(code)
        } else if Self.shouldReviveVODAfterReadError(isLive: isLiveSession, packetsWritten: prod.packetsWrittenCount, cachedSegments: cache?.count ?? 0) {
            handleVODReadErrorExit(code, deadProducer: prod)
        } else {
            EngineLog.emitLazy("[HLSVideoEngine] VOD pump died before producing anything (readError \(code)); surfacing fatal source failure", category: .session)
            surfaceReadFailure(code)
        }
    }

    private func handleLivePumpExit(_ prod: HLSSegmentProducer, reason: HLSSegmentProducer.PumpExitReason) {
        let reopenTransport = activeLiveReopenTransport
        if Self.shouldHaltLiveProduction(reason: reason, sourceReopenable: reopenTransport != .none) { provider?.markLiveProductionHalted() }
        switch reason {
        case .stopRequested, .muxerFailed, .backpressureWedge, .needsAudioSampleEntryPrime, .videoConfigurationChanged, .decryptionRefused: return
        case .sourceReplay:
            if reopenTransport == .none { notifyLiveSourceReset(replayRejected: true); return }
            EngineLog.emitLazy("[HLSVideoEngine] live source repeated previously accepted media; reopening source while retaining cache and replay history", category: .session)
        case .segmentStall:
            EngineLog.emitLazy((prod.videoGateOpened
                ? "[HLSVideoEngine] live segment cutter stalled (likely SSAI ad pod); "
                : "[HLSVideoEngine] live join produced nothing at all (no video packet ever reached the cutter, so the source is not delivering the video it declares); ")
                + "requesting host retune to the server route", category: .session)
            onLiveSourceReset?(); return
        case .eof, .readError, .keyframeStarvation:
            if reopenTransport == .none {
                EngineLog.emitLazy("[HLSVideoEngine] live custom-source pump exited (reason=\(reason)); no in-engine reopen transport, requesting host retune", category: .session)
                onLiveSourceReset?(); return
            }
        }
        let segmentsNow = provider?.liveContinuationPoint().nextIndex ?? 0
        if let onLiveJoinWithoutEntryPoint, Self.liveJoinFoundNoEntryPoint(reason: reason, segmentsProduced: segmentsNow, starvedVideoDrops: prod.starvedVideoDrops) {
            EngineLog.emitLazy("[HLSVideoEngine] AE#627 live join read \(prod.starvedVideoDrops) video packets without an entry point the native route can open; a reopen joins the same bitstream, so not reopening", category: .session)
            onLiveJoinWithoutEntryPoint(); return
        }
        let (reopenDecision, claimed) = withSession { s -> ((proceed: Bool, newBarrenCycles: Int), Bool) in
            let d = Self.liveRecoveryBudgetDecision(progressIndex: segmentsNow, lastProgressIndex: s.lastReopenSegmentCount, barrenCycles: s.barrenReopenCycles, cap: Self.maxBarrenReopenCycles)
            if case .sourceReplay = reason { s.liveRecoveryHasVerifiedReplay = true }
            s.barrenReopenCycles = d.newBarrenCycles; s.lastReopenSegmentCount = segmentsNow
            guard d.proceed, s.producer === prod, s.liveRecoveryProducer !== prod else { return (d, false) }
            s.liveRecoveryProducer = prod; return (d, true)
        }
        if !reopenDecision.proceed {
            EngineLog.emitLazy("[HLSVideoEngine] live source produced no segments across \(reopenDecision.newBarrenCycles) reopen cycles; giving up (source considered dead)", category: .session)
            escalateLiveReopenExhaustion(transport: reopenTransport); return
        }
        guard claimed else { return }
        EngineLog.emitLazy("[HLSVideoEngine] live pump exited (reason=\(reason)); starting reopen", category: .session)
        onLiveSourceReopening?()
        BlockingWork.detached(priority: .userInitiated) { [weak self] in await self?.performLiveReopen(failedProducer: prod) }
    }

    // MARK: - VOD revive & recovery arms

    func handleVODReadErrorExit(_ code: Int32, deadProducer: HLSSegmentProducer? = nil) {
        let storedAtFailure = cache?.totalStoredCount ?? 0
        withSession { $0.storedAtSourceFailure = storedAtFailure }
        if let refusal = requestHeaders.recentCredentialRefusal(within: Self.rateLimitVerdictWindowSeconds) {
            handleCredentialRefusedReadError(code, refusal: refusal, deadProducer: deadProducer); return
        }
        if FabricatedRangeOrigins.caughtRecently(sourceURL, within: Self.rateLimitVerdictWindowSeconds) {
            EngineLog.emitLazy("[HLSVideoEngine] AE#958 VOD read failed on an origin caught fabricating a range; no revive, the session needs a sequential-origin load", category: .session)
            surfaceVODSourceFailure(code, "Source origin answers byte ranges with other bytes", kind: .sourceFabricatesRanges); return
        }
        let metered = OriginRequestBudget.shared.refusedRecently(refusalBooksURL, within: Self.rateLimitVerdictWindowSeconds)
        let reviveProgress = cache?.totalStoredCount ?? 0
        let gate = withSession { s -> (admitted: Bool, attempts: Int, cap: Int, spent: TimeInterval, budget: TimeInterval, ceilingHit: Bool, ceiling: ReviveBudget.Ceiling?) in
            let ok = metered ? s.rateLimitReviveGate.admit() : s.readErrorReviveGate.admit(progress: reviveProgress)
            if ok { s.mainDemuxerSuspectDead = true }
            return (ok, metered ? s.rateLimitReviveGate.attempts : s.readErrorReviveGate.attempts,
                    metered ? 0 : s.readErrorReviveGate.maxAttempts, metered ? s.rateLimitReviveGate.elapsedSeconds() : 0,
                    s.rateLimitReviveGate.budgetSeconds, !metered && s.readErrorReviveGate.refusedByCeiling, s.readErrorReviveGate.ceiling)
        }
        guard gate.admitted else {
            if metered {
                EngineLog.emitLazy("[HLSVideoEngine] #377 VOD refusing-source budget spent (\(String(format: "%.0f", gate.spent))s of \(String(format: "%.0f", gate.budget))s across \(gate.attempts) attempts); giving up. The source is REFUSING us, not lost: retrying this same request later is expected to work, and handing off to another player will meet the same refusal." + OriginRequestBudget.shared.refusalShapeNote(for: refusalBooksURL), category: .session)
                surfaceVODSourceFailure(code, "Source is rate limiting this session", kind: .sourceRateLimited)
            } else if gate.ceilingHit, let ceiling = gate.ceiling {
                EngineLog.emitLazy("[HLSVideoEngine] AE#1085 VOD readError revive ceiling reached (\(ceiling.maxRevives) revives already in the last \(Int(ceiling.windowSeconds))s); giving up so the host decides whether to reopen this source", category: .session)
                surfaceReadFailureOnceDrained(code)
            } else {
                EngineLog.emitLazy("[HLSVideoEngine] #169 VOD readError revive cap reached (\(gate.attempts) failures, cap \(gate.cap)); giving up (source not readable in this session)", category: .session)
                surfaceReadFailureOnceDrained(code)
            }
            return
        }
        let (anchor, idx) = consumerRecoveryTarget()
        guard metered else {
            EngineLog.emitLazy("[HLSVideoEngine] #169 VOD pump died mid-session (readError \(code)); rebuilding producer on a fresh demuxer at \(String(format: "%.2f", anchor))s -> seg\(idx) (attempt \(gate.attempts)/\(gate.cap))", category: .session)
            requestRestart(at: idx, authoritative: true, keepsPlaying: playsStoredSegment(idx)); return
        }
        let delay = Self.rateLimitReviveDelay(attempt: gate.attempts)
        onNetworkPhaseChanged?(.reconnecting)
        EngineLog.emitLazy("[HLSVideoEngine] #377 VOD pump died mid-session on a REFUSING origin (readError \(code)); waiting \(String(format: "%.0f", delay))s before rebuilding the producer at \(String(format: "%.2f", anchor))s -> seg\(idx) (attempt \(gate.attempts), \(String(format: "%.0f", gate.spent))s of \(String(format: "%.0f", gate.budget))s spent)", category: .session)
        let sessionEpoch = sessionEpochSnapshot()
        BlockingWork.detached(priority: .userInitiated) { [weak self, weak deadProducer] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            self?.fireMeteredRevive(at: idx, deadProducer: deadProducer, sessionEpoch: sessionEpoch)
        }
    }

    /// AVPlayer's last request is not stored.
    private var consumerWaitsForSegment: Bool {
        guard let cache, cache.targetIndex >= 0 else { return false }
        return cache.peekURL(index: cache.targetIndex) == nil
    }

    /// AVPlayer's last request is past a gap in the stored media: a seek that nothing has served yet. The rendered
    /// position still says where playback was before it.
    private var consumerWaitsPastGap: Bool {
        guard let cache, consumerWaitsForSegment else { return false }
        return cache.peekURL(index: cache.targetIndex - 1) == nil
    }

    /// Infinite once everything up to the end is stored: the session does not need the source any more.
    private func storedSecondsAhead() -> Double {
        guard !consumerWaitsPastGap else { return 0 }
        let (anchor, index) = consumerRecoveryTarget(), ahead = contiguousForwardReadAheadSeconds(playlistSeconds: anchor)
        guard provider?.hasStoredSegment(at: index) == true, let last = withSession({ $0.segmentPlan.last }) else { return ahead }
        return anchor + ahead >= last.startSeconds + last.durationSeconds - 0.01 ? .infinity : ahead
    }

    /// Whether a revive at `index` leaves playback alone: no seek is waiting for it and its segment is stored, so
    /// AVPlayer plays on while the source is opened again.
    func playsStoredSegment(_ index: Int) -> Bool {
        !consumerWaitsPastGap && recoverySeekTargetProvider?() == nil && (hasStartedRenderingProvider?() ?? true) && provider?.hasStoredSegment(at: index) == true
    }

    static let sourceFailureLeadSeconds: Double = 10, sourceFailureRestartGraceSeconds: Double = 10

    /// Whether a source that was given up on ends the session now. Playback that runs out of stored media needs a
    /// replacement at once. A seek past it restarts the producer a moment later, and the source may be back by then,
    /// so that restart gets some time. Not all it wants: its own retries can take minutes.
    static func lostSourceEndsSession(aheadSeconds: Double, seekWaits: Bool, producerFinished: Bool, secondsDrained: Double) -> Bool {
        guard aheadSeconds <= sourceFailureLeadSeconds else { return false }
        return !seekWaits || secondsDrained >= (producerFinished ? 2 : sourceFailureRestartGraceSeconds)
    }

    /// Publishes a lost source once playback needs it. A host answers the failure with a new load, which throws away
    /// everything stored, so the stored media plays first. New media ends the wait: the source is back.
    private func surfaceReadFailureOnceDrained(_ code: Int32) {
        let stored = cache?.totalStoredCount ?? 0, sessionEpoch = sessionEpochSnapshot()
        let ahead = storedSecondsAhead()
        guard ahead > Self.sourceFailureLeadSeconds else {
            withSession { $0.lostSourceWait = nil }
            surfaceVODSourceFailure(code, "Source read failed"); return
        }
        let starts = withSession { s -> Bool in
            s.mainDemuxerSuspectDead = true
            guard s.sessionEpoch == sessionEpoch else { return false }
            // A source lost again waits from here, also when the running wait has not seen the media in between.
            defer { s.lostSourceWait = (sessionEpoch, stored) }
            return s.lostSourceWait?.epoch != sessionEpoch
        }
        guard starts else { return }
        EngineLog.emitLazy("[HLSVideoEngine] VOD source lost with \(String(format: "%.0f", ahead))s stored ahead; publishing the failure once \(Int(Self.sourceFailureLeadSeconds))s are left", category: .session)
        BlockingWork.detached(priority: .userInitiated) { [weak self] in
            var drained: Double = 0, frozen: Double = 0, lastPosition: Double? = nil, countedFrom = stored
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                let storedNow = self.cache?.totalStoredCount ?? 0
                let baseline = self.withSession { s -> Int? in
                    guard s.sessionEpoch == sessionEpoch, let wait = s.lostSourceWait, wait.epoch == sessionEpoch else { return nil }
                    if storedNow > wait.stored { s.lostSourceWait = nil; return nil }
                    return wait.stored
                }
                guard let baseline else { return }
                // A source that was back and is lost again starts the counts anew.
                if baseline != countedFrom { drained = 0; frozen = 0; lastPosition = nil; countedFrom = baseline }
                // A seek by AVKit into the segment after the stored ones looks like reading ahead, but nothing moves.
                let position = self.currentPlaybackPositionProvider?(), plays = self.playIntentProvider?() ?? true
                frozen = plays && position == lastPosition && self.consumerWaitsForSegment ? frozen + 1 : 0; lastPosition = position
                let ahead = frozen >= Self.sourceFailureRestartGraceSeconds ? 0 : self.storedSecondsAhead()
                drained = ahead <= Self.sourceFailureLeadSeconds ? drained + 1 : 0
                guard Self.lostSourceEndsSession(
                    aheadSeconds: ahead, seekWaits: self.consumerWaitsPastGap || self.recoverySeekTargetProvider?() != nil,
                    producerFinished: self.currentProducerFinished, secondsDrained: drained) else { continue }
                // Another error may have published it meanwhile, or found new media and moved the wait.
                let publishes = self.withSession { s -> Bool in
                    guard let wait = s.lostSourceWait, wait == (sessionEpoch, baseline) else { return false }
                    s.lostSourceWait = nil; return true
                }
                guard publishes else { continue }
                self.surfaceVODSourceFailure(code, "Source read failed"); return
            }
        }
    }

    /// Playback is paused, and the source has delivered since it last failed. A reopen that is under way proves nothing.
    var pausedMediaCanBeLoadedAgain: Bool {
        guard playIntentProvider?() == false else { return false }
        let (cache, atFailure) = withSession { ($0.cache, $0.storedAtSourceFailure) }
        return atFailure.map { (cache?.totalStoredCount ?? 0) > $0 } ?? true
    }

    /// The segment on screen, or the one a seek is on its way to. Media from here on is what playback still needs.
    var pictureSegmentIndex: Int {
        segmentIndexForPlaylistTime(Self.vodRecoveryAnchor(
            frozenPosition: currentPlaybackPositionProvider?() ?? 0, pendingSeekTarget: recoverySeekTargetProvider?(),
            hasRendered: hasStartedRenderingProvider?() ?? true, startPosition: honouredStartSeconds))
    }

    func consumerRecoveryTarget() -> (anchor: TimeInterval, index: Int) {
        let frozen = currentPlaybackPositionProvider?() ?? 0, pending = recoverySeekTargetProvider?()
        let hasRendered = hasStartedRenderingProvider?() ?? true, start = honouredStartSeconds
        let anchor = Self.vodRecoveryAnchor(frozenPosition: frozen, pendingSeekTarget: pending, hasRendered: hasRendered, startPosition: start)
        if pending == nil, !hasRendered, let start {
            EngineLog.emitLazy("[HLSVideoEngine] AE#1126 revive before the first frame keeps the load's start position \(String(format: "%.2f", start))s (rendered position \(String(format: "%.2f", frozen))s)", category: .session)
        }
        return (anchor, segmentIndexForPlaylistTime(anchor))
    }

    func handleCredentialRefusedReadError(_ code: Int32, refusal: RequestHeaderStore.CredentialRefusal, deadProducer: HLSSegmentProducer?) {
        let store = requestHeaders
        guard Self.credentialRefusalPlan(refusedRevision: refusal.revision, currentRevision: store.revision) == .awaitRenewal else {
            reviveAfterCredentialRenewal(refusal: refusal); return
        }
        onNetworkPhaseChanged?(.reconnecting)
        EngineLog.emitLazy("[HLSVideoEngine] #792 VOD pump died on a refused credential (HTTP \(refusal.status), readError \(code)); waiting up to \(Int(Self.credentialRenewalGraceSeconds))s for new request headers", category: .session)
        let sessionEpoch = sessionEpochSnapshot()
        BlockingWork.detached(priority: .userInitiated) { [weak self, weak deadProducer] in
            let deadline = Date().addingTimeInterval(Self.credentialRenewalGraceSeconds)
            while Date() < deadline, store.revision == refusal.revision { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard let self else { return }
            guard Self.meteredReviveStillOwed(sessionUnchanged: self.isSessionEpochCurrent(sessionEpoch),
                                              deadProducerInstalled: self.currentProducerIs(deadProducer)) else {
                EngineLog.emitLazy("[HLSVideoEngine] #792 credential wait ended: the dead producer was already replaced or the session stopped", category: .session); return
            }
            if store.revision != refusal.revision { self.reviveAfterCredentialRenewal(refusal: refusal) }
            else {
                EngineLog.emitLazy("[HLSVideoEngine] #792 no new request headers within \(Int(Self.credentialRenewalGraceSeconds))s; publishing the refusal", category: .session)
                self.surfaceCredentialRefusal(refusal)
            }
        }
    }

    private func reviveAfterCredentialRenewal(refusal: RequestHeaderStore.CredentialRefusal) {
        let reviveProgress = cache?.totalStoredCount ?? 0
        let (admitted, attempts, cap) = withSession { s -> (Bool, Int, Int) in
            let ok = s.credentialReviveGate.admit(progress: reviveProgress)
            if ok { s.mainDemuxerSuspectDead = true }
            return (ok, s.credentialReviveGate.attempts, s.credentialReviveGate.maxAttempts)
        }
        guard admitted else {
            EngineLog.emitLazy("[HLSVideoEngine] #792 renewed credentials refused again after \(attempts - 1) revives; publishing the refusal", category: .session)
            surfaceCredentialRefusal(refusal); return
        }
        let (anchor, idx) = consumerRecoveryTarget()
        EngineLog.emitLazy("[HLSVideoEngine] #792 request headers renewed after HTTP \(refusal.status); rebuilding the producer at \(String(format: "%.2f", anchor))s -> seg\(idx) (attempt \(attempts)/\(cap))", category: .session)
        requestRestart(at: idx, authoritative: true)
    }

    func surfaceCredentialRefusal(_ refusal: RequestHeaderStore.CredentialRefusal) {
        surfaceVODSourceFailure(Int32(refusal.status), "Source refused the session's credentials (HTTP \(refusal.status))", kind: .sourceRefused)
    }

    func surfaceReadFailure(_ code: Int32) {
        if let refusal = requestHeaders.recentCredentialRefusal(within: Self.rateLimitVerdictWindowSeconds) {
            surfaceCredentialRefusal(refusal); return
        }
        surfaceVODSourceFailure(code, "Source read failed")
    }

    func fireMeteredRevive(at idx: Int, deadProducer: HLSSegmentProducer?, sessionEpoch: UInt64) {
        guard Self.meteredReviveStillOwed(sessionUnchanged: isSessionEpochCurrent(sessionEpoch),
                                          deadProducerInstalled: currentProducerIs(deadProducer)) else {
            EngineLog.emitLazy("[HLSVideoEngine] #377 metered revive at seg\(idx) skipped: the dead producer was already replaced or the session stopped during the backoff", category: .session); return
        }
        requestRestart(at: idx, authoritative: true, reviving: (deadProducer, sessionEpoch))
    }

    @discardableResult
    func handleVODGateStarvationExit(_ prod: HLSSegmentProducer) -> Bool {
        let lastKeyPts = prod.lastPregateDroppedKeyframePts
        let (plan, admitted, attempts, cap) = withSession { s -> ([Segment], Bool, Int, Int) in
            (s.segmentPlan, s.gateStarvationReviveGate.admit(), s.gateStarvationReviveGate.attempts, s.gateStarvationReviveGate.maxAttempts)
        }
        guard admitted else {
            EngineLog.emitLazy("[HLSVideoEngine] #169 VOD gate-starvation re-anchor cap reached (\(attempts) starved pumps, cap \(cap)); giving up (no keyframe at/after the plan boundary in this session)", category: .session); return false
        }
        guard let idx = Self.planSegmentIndex(forSourcePts: lastKeyPts, plan: plan) else {
            EngineLog.emitLazy("[HLSVideoEngine] #169 VOD gate starved to EOF but the dropped keyframe (pts=\(lastKeyPts)) maps to no plan segment; not re-anchoring", category: .session); return false
        }
        EngineLog.emitLazy("[HLSVideoEngine] #169 VOD gate starved to EOF at seg\(prod.anchoredBaseIndex): no keyframe at/after the plan boundary; re-anchoring on the last real keyframe (pts=\(lastKeyPts)) -> seg\(idx) (attempt \(attempts)/\(cap))", category: .session)
        requestRestart(at: idx, authoritative: true); return true
    }

    func handleAudioSampleEntryPrimeNeeded(_ prod: HLSSegmentProducer) {
        func fallbackToMuxerFailed() { if isLiveSession { handleLiveMuxerFailure(prod) } else { handleVODMuxerFailure() } }
        guard let prime = prod.capturedAudioMoovPrimeFrame, !prime.isEmpty else {
            EngineLog.emitLazy("[HLSVideoEngine] AE#222 first cut deferred but no audio frame was captured; falling back to the muxerFailed recovery", category: .session)
            fallbackToMuxerFailed(); return
        }
        let (admitted, attempts, cap) = withSession { s -> (Bool, Int, Int) in
            let ok = s.audioSampleEntryPrimeGate.admit(); if ok { s.sessionAudioMoovPrimeFrame = prime }
            return (ok, s.audioSampleEntryPrimeGate.attempts, s.audioSampleEntryPrimeGate.maxAttempts)
        }
        guard admitted else {
            EngineLog.emitLazy("[HLSVideoEngine] AE#222 moov-prime rebuild cap reached (\(attempts) attempts, cap \(cap)); falling back to the muxerFailed recovery", category: .session)
            fallbackToMuxerFailed(); return
        }
        if isLiveSession {
            EngineLog.emitLazy("[HLSVideoEngine] AE#222 rebuilding live producer in place with a \(prime.count) B audio moov prime (audio stream-copy preserved)", category: .session)
            BlockingWork.detached(priority: .userInitiated) { [weak self] in self?.rebuildLiveProducerInPlace(failed: prod) }; return
        }
        let (anchor, idx) = consumerRecoveryTarget()
        EngineLog.emitLazy("[HLSVideoEngine] AE#222 rebuilding producer + muxer with a \(prime.count) B audio moov prime at \(String(format: "%.2f", anchor))s -> seg\(idx) (audio stream-copy preserved)", category: .session)
        requestRestart(at: idx, authoritative: true)
    }

    func handleVODMuxerFailure() {
        let currentCache = cache
        if currentCache?.storageExhausted == true, (currentCache?.totalStoredCount ?? 0) == 0 {
            EngineLog.emitLazy("[HLSVideoEngine] VOD muxerFailed on a full segment volume before any segment was stored; not reviving", category: .session)
            surfaceVODSourceFailure(FFmpegErr.enospc, "Device storage is full: video segments cannot be written", kind: .storageExhausted); return
        }
        let (admitted, attempts, cap) = withSession { ($0.muxerFailureReviveGate.admit(), $0.muxerFailureReviveGate.attempts, $0.muxerFailureReviveGate.maxAttempts) }
        guard admitted else {
            EngineLog.emitLazy("[HLSVideoEngine] #99 VOD muxerFailed revive cap reached (\(attempts) failures, cap \(cap)); giving up (source not muxable in this session)", category: .session)
            if cache?.storageExhausted == true { surfaceVODSourceFailure(FFmpegErr.enospc, "Device storage is full: video segments cannot be written", kind: .storageExhausted) }
            else if let bridge = audioBridge?.feedStats, bridge.packetsEmitted == 0 {
                EngineLog.emitLazy("[HLSVideoEngine] AE#396 the moov was never buildable because the audio bridge emitted nothing this session: \(bridge.summary)", category: .session)
                surfaceVODSourceFailure(FFmpegErr.einval, "Audio could not be transcoded for playback", kind: .audioBridgeProducedNoOutput)
            } else { surfaceVODSourceFailure(FFmpegErr.einval, "Source audio cannot be muxed") }
            return
        }
        let (anchor, idx) = consumerRecoveryTarget()
        EngineLog.emitLazy("[HLSVideoEngine] #99 VOD pump died with muxerFailed; rebuilding producer + muxer at \(String(format: "%.2f", anchor))s -> seg\(idx) (attempt \(attempts)/\(cap))", category: .session)
        requestRestart(at: idx, authoritative: true)
    }

    func handleLiveMuxerFailure(_ prod: HLSSegmentProducer) {
        let nextNow = withSession { $0.provider }?.liveContinuationPoint().nextIndex ?? 0
        let decision = withSession { s -> (proceed: Bool, newBarrenCycles: Int) in
            let d = Self.liveRecoveryBudgetDecision(progressIndex: nextNow, lastProgressIndex: s.lastMuxerRebuildSegmentCount, barrenCycles: s.liveMuxerRebuildCycles, cap: Self.maxLiveMuxerRebuildCycles)
            s.liveMuxerRebuildCycles = d.newBarrenCycles; s.lastMuxerRebuildSegmentCount = nextNow; return d
        }
        guard decision.proceed else {
            EngineLog.emitLazy("[HLSVideoEngine] live muxer died \(decision.newBarrenCycles) times with no new segment; halting production and requesting host retune", category: .session)
            provider?.markLiveProductionHalted(); onLiveSourceReset?(); return
        }
        EngineLog.emitLazy("[HLSVideoEngine] live pump died with muxerFailed; rebuilding producer in place at seg\(nextNow) (barren cycle \(decision.newBarrenCycles)/\(Self.maxLiveMuxerRebuildCycles))", category: .session)
        BlockingWork.detached(priority: .userInitiated) { [weak self] in self?.rebuildLiveProducerInPlace(failed: prod) }
    }

    func rebuildLiveProducerInPlace(failed: HLSSegmentProducer) {
        guard let prov = withSession({ s -> VideoSegmentProvider? in s.producer === failed ? s.provider : nil }) else { return }
        let (nextIndex, outputEnd) = prov.liveContinuationPoint()
        let newProd: HLSSegmentProducer
        do { newProd = try makeProducer(baseIndex: nextIndex, liveReopenOutputEndSeconds: outputEnd) }
        catch {
            EngineLog.emitLazy("[HLSVideoEngine] live in-place producer rebuild failed (\(error)); halting production and requesting host retune", category: .session)
            prov.markLiveProductionHalted(); onLiveSourceReset?(); return
        }
        newProd.continueLiveReplayHistory(from: failed); newProd.firstSegmentDiscontinuous = true
        let newEpoch = newProd.epoch
        newProd.onVideoShiftKnown = { [weak self] shiftPts, _, _ in self?.handleLiveTimelineRebase(shiftPts, seamOutputSeconds: outputEnd, producerEpoch: newEpoch) }
        let installed = withSession { s -> Bool in
            guard s.producer === failed else { return false }
            installProducerLocked(newProd, in: &s); s.liveRecoveryProducer = nil; return true
        }
        guard installed else { return }
        retireProducer(failed); newProd.start()
        EngineLog.emitLazy("[HLSVideoEngine] live producer rebuilt in place: continuing at seg\(nextIndex) (outputEnd=\(String(format: "%.1f", outputEnd))s)", category: .session)
    }

    // MARK: - Backpressure wedge recovery (#65, #358, #421)

    func handleBackpressureWedge() {
        guard let pos = currentPlaybackPositionProvider?() else {
            EngineLog.emitLazy("[HLSVideoEngine] #65 backpressure wedge but no AVPlayer position available; cannot re-anchor", category: .session); return
        }
        if let fold = provider?.consumerTargetFold, fold.folds >= Self.foldsProvingUnrecoverableGap {
            EngineLog.emitLazy("[HLSVideoEngine] #358 consumer is blocked on seg\(fold.index), which \(fold.folds) pumps have now folded away (no IRAP reaches its plan boundary). A re-anchor rebuilds the same gap, so the source cannot be played past it; failing instead of re-anchoring.", category: .session)
            surfaceVODSourceFailure(FFmpegErr.eio, "Source segment could not be produced"); return
        }
        let attempts = withSession { s -> Int in
            if pos > s.lastWedgeReanchorPosition + 0.5 { s.consecutiveWedgeReanchors = 0 }
            s.lastWedgeReanchorPosition = pos; s.consecutiveWedgeReanchors += 1; return s.consecutiveWedgeReanchors
        }
        guard attempts <= Self.maxConsecutiveWedgeReanchors else {
            EngineLog.emitLazy("[HLSVideoEngine] #65 backpressure wedge re-anchor cap reached (\(attempts) consecutive at pos=\(String(format: "%.2f", pos))s); giving up (AVPlayer not resuming). Engine clock already reconciled by the seek-deadline path.", category: .session); return
        }
        let anchor = AetherEngine.recoveryAnchorPosition(frozenPosition: pos, pendingSeekTarget: recoverySeekTargetProvider?(), currentRendered: pos)
        let idx = segmentIndexForPlaylistTime(anchor)
        EngineLog.emitLazy("[HLSVideoEngine] #65 backpressure wedge: re-anchoring producer to \(String(format: "%.2f", anchor))s -> seg\(idx)"
            + (anchor != pos ? " (requested seek target; frozen clock \(String(format: "%.2f", pos))s)" : " (AVPlayer position)")
            + " (attempt \(attempts)/\(Self.maxConsecutiveWedgeReanchors))", category: .session)
        if Self.wedgeRepair(targetStored: provider?.hasStoredSegment(at: idx) ?? false) == .nudgeConsumerFirst {
            EngineLog.emitLazy("[HLSVideoEngine] #421 backpressure wedge with seg\(idx) already stored: the consumer is silent on content it can have, so nudging it before touching the producer (pos=\(String(format: "%.2f", anchor))s, attempt \(attempts)/\(Self.maxConsecutiveWedgeReanchors))", category: .session)
            onConsumerReengageNeeded?(anchor)
            afterGraceIfConsumerStaysSilent(capturedPosition: pos) { [weak self] _ in
                guard let self else { return }
                EngineLog.emitLazy("[HLSVideoEngine] #421 nudge did not re-engage the consumer within \(Int(Self.consumerReengageGraceSeconds))s; re-anchoring producer to seg\(idx) after all", category: .session)
                self.requestRestart(at: idx, authoritative: true)
            }
            return
        }
        requestRestart(at: idx, authoritative: true)
        afterGraceIfConsumerStaysSilent(capturedPosition: pos) { [weak self] freshPos in
            guard let self else { return }
            EngineLog.emitLazy("[HLSVideoEngine] #65 consumer re-engage: no segment fetch for \(Int(Self.consumerReengageGraceSeconds))s after wedge re-anchor (pos=\(String(format: "%.2f", freshPos))s"
                + (freshPos != pos ? ", wedge capture \(String(format: "%.2f", pos))s" : "") + "); asking host to nudge AVPlayer", category: .session)
            self.onConsumerReengageNeeded?(freshPos)
        }
    }

    private func afterGraceIfConsumerStaysSilent(capturedPosition: Double, _ follow: @escaping @Sendable (Double) -> Void) {
        let fetchesBefore = provider?.mediaFetchCount ?? 0, epoch = sessionEpochSnapshot()
        BlockingWork.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.consumerReengageGraceSeconds * 1_000_000_000))
            guard let self, self.isSessionEpochCurrent(epoch), (self.provider?.mediaFetchCount ?? 0) == fetchesBefore,
                  self.playIntentProvider?() == true else { return }
            follow(self.currentPlaybackPositionProvider?() ?? capturedPosition)
        }
    }

    // MARK: - Live source reopen loop

    private func notifyLiveSourceReset(replayRejected: Bool) {
        if replayRejected, let onLiveSourceReplayExhausted {
            EngineLog.emitLazy("[HLSVideoEngine] verified live replay recovery parked; host can retry with retained cache and history", category: .session)
            onLiveSourceReplayExhausted()
        } else { onLiveSourceReset?() }
    }

    private func performLiveReopen(failedProducer: HLSSegmentProducer) async {
        guard retireLiveSourceConnection(failedProducer: failedProducer) else { return }
        let transport = activeLiveReopenTransport
        for attempt in 1...Self.liveReopenMaxAttempts {
            guard currentProducerIs(failedProducer) else { return }
            let delay = min(0.5 * pow(2.0, Double(attempt - 1)), 8.0)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            let dem = Demuxer()
            guard registerReopenDemuxer(dem, failedProducer: failedProducer) else { return }
            defer { unregisterReopenDemuxer(dem) }
            var freshReader: IOReader? = nil
            func closeCandidate() { dem.close(); (freshReader as? LiveIngestSourceInfo)?.companionAudioReader?.close(); freshReader?.close() }
            do {
                switch transport {
                case .url:
                    let reopenURL = liveReopenURL?(sourceURL) ?? sourceURL
                    if reopenURL != sourceURL { EngineLog.emitLazy("[HLSVideoEngine] AE#1100 live reopen attempt \(attempt): on the URL the host handed over", category: .session) }
                    try dem.open(url: reopenURL, extraHeaders: sourceHTTPHeaders, profile: openProfile.withRequestHeaders(requestHeaders).withLiveReopenURL(liveReopenURL), isLive: true)
                case .customFactory:
                    guard let vend = customSourceReopenFactory?() else {
                        EngineLog.emitLazy("[HLSVideoEngine] #199 live reopen attempt \(attempt)/\(Self.liveReopenMaxAttempts): factory vended no reader", category: .session); continue
                    }
                    freshReader = vend.reader
                    try dem.open(reader: vend.reader, formatHint: vend.formatHint, profile: openProfile, isLive: true)
                    (vend.reader as? LiveIngestSourceInfo)?.companionAudioReader?.close()
                case .none: return
                }
            } catch {
                EngineLog.emitLazy("[HLSVideoEngine] live reopen attempt \(attempt)/\(Self.liveReopenMaxAttempts) failed: \(error)", category: .session)
                closeCandidate(); continue
            }
            guard dem.videoStreamIndex == videoStreamIndex else {
                EngineLog.emitLazy("[HLSVideoEngine] live reopen attempt \(attempt): video stream index changed (\(dem.videoStreamIndex) != \(videoStreamIndex)), retrying", category: .session)
                closeCandidate(); continue
            }
            if let audio = savedAudioConfig, sideAudioDemuxer == nil { applyLiveEmptyAACDefaultIfNeeded(dem, streamIndex: audio.sourceStreamIndex) }
            guard reopenedTrackLayoutMatches(dem, failedProducer: failedProducer) else {
                closeCandidate()
                if currentProducerIs(failedProducer) {
                    EngineLog.emitLazy("[HLSVideoEngine] live reopen track layout changed; requesting host negotiation", category: .session)
                    escalateLiveReopenExhaustion(transport: transport, replayRejected: false)
                }
                return
            }
            switch finishLiveReopen(failedProducer: failedProducer, dem: dem, freshReader: freshReader, attempt: attempt) {
            case .done, .aborted: return
            case .retry: continue
            }
        }
        EngineLog.emitLazy("[HLSVideoEngine] live reopen FAILED after \(Self.liveReopenMaxAttempts) attempts; source considered permanently lost", category: .session)
        escalateLiveReopenExhaustion(transport: transport)
    }

    func retireLiveSourceConnection(failedProducer: HLSSegmentProducer) -> Bool {
        let failed = withSession { s -> (ok: Bool, dem: Demuxer?) in s.producer === failedProducer ? (true, s.demuxer) : (false, nil) }
        guard failed.ok else { return false }
        failed.dem?.markClosed()
        EngineLog.emitLazy("[HLSVideoEngine] live source connection retired before reopen", category: .session); return true
    }

    func applyLiveEmptyAACDefaultIfNeeded(_ demuxer: Demuxer, streamIndex: Int32) {
        guard isLiveSession, streamIndex >= 0 else { return }
        let repaired = demuxer.withStream(at: streamIndex) { st -> Bool in
            guard st.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_AAC, st.pointee.codecpar.pointee.sample_rate == 0 else { return false }
            st.pointee.codecpar.pointee.sample_rate = 48000
            if st.pointee.codecpar.pointee.ch_layout.nb_channels <= 0 { av_channel_layout_default(&st.pointee.codecpar.pointee.ch_layout, 2) }
            if st.pointee.codecpar.pointee.profile < 0 { st.pointee.codecpar.pointee.profile = 1 }
            return true
        }
        if repaired == true { EngineLog.emitLazy("[HLSVideoEngine] audio: AAC stream had no codec parameters from the live probe; assuming 48 kHz stereo AAC-LC (Jellyfin live transcode default)", category: .session) }
    }

    func reopenedTrackLayoutMatches(_ dem: Demuxer, failedProducer: HLSSegmentProducer) -> Bool {
        let snap = withSession { s -> (previous: Demuxer, audio: HLSSegmentProducer.AudioConfig?, hasSideAudio: Bool)? in
            guard s.producer === failedProducer, let previous = s.demuxer else { return nil }
            return (previous, s.savedAudioConfig, s.sideAudioDemuxer != nil)
        }
        guard let snap else { return false }
        let previous = snap.previous
        func videoSig(_ src: Demuxer) -> (AVCodecID, Int32, Int32, Int32, Int32)? {
            src.withStream(at: videoStreamIndex) { st in let c = st.pointee.codecpar.pointee; return (c.codec_id, st.pointee.time_base.num, st.pointee.time_base.den, c.width, c.height) }
        }
        guard let pv = videoSig(previous), let nv = videoSig(dem), pv == nv else { return false }
        let checkFMP4 = customSourceReopenFactory != nil && (previous.isFragmentedMP4Container || dem.isFragmentedMP4Container)
        if checkFMP4, previous.withStream(at: videoStreamIndex, Self.codecConfigurationRecord) != dem.withStream(at: videoStreamIndex, Self.codecConfigurationRecord) {
            EngineLog.emitLazy("[HLSVideoEngine] live reopen: fMP4 video configuration record changed", category: .session); return false
        }
        guard let audio = snap.audio, !snap.hasSideAudio else { return true }
        let live = isLiveSession
        func audioSig(_ src: Demuxer) -> (AVCodecID, Int32, Int32, Int32, Int32)? {
            src.withStream(at: audio.sourceStreamIndex) { st in
                let c = st.pointee.codecpar.pointee; var sr = c.sample_rate, ch = c.ch_layout.nb_channels
                if live, c.codec_id == AV_CODEC_ID_AAC, sr == 0 { sr = 48000; if ch <= 0 { ch = 2 } }
                return (c.codec_id, st.pointee.time_base.num, st.pointee.time_base.den, sr, ch)
            }
        }
        guard let pa = audioSig(previous), let na = audioSig(dem), pa == na else { return false }
        if checkFMP4, previous.withStream(at: audio.sourceStreamIndex, Self.codecConfigurationRecord) != dem.withStream(at: audio.sourceStreamIndex, Self.codecConfigurationRecord) {
            EngineLog.emitLazy("[HLSVideoEngine] live reopen: fMP4 audio configuration changed", category: .session); return false
        }
        return true
    }

    private func currentProducerIs(_ p: HLSSegmentProducer?) -> Bool { withSession { $0.producer === p } }
    func registerReopenDemuxer(_ dem: Demuxer, failedProducer: HLSSegmentProducer) -> Bool {
        withSession { s -> Bool in guard s.producer === failedProducer else { return false }; s.reopenDemuxer = dem; return true }
    }
    private func unregisterReopenDemuxer(_ dem: Demuxer) { withSession { if $0.reopenDemuxer === dem { $0.reopenDemuxer = nil } } }

    private enum LiveReopenOutcome { case done, aborted, retry }

    private func finishLiveReopen(failedProducer: HLSSegmentProducer, dem: Demuxer, freshReader: IOReader?, attempt: Int) -> LiveReopenOutcome {
        guard let prov = withSession({ s -> VideoSegmentProvider? in s.producer === failedProducer ? s.provider : nil }) else {
            dem.close(); freshReader?.close(); return .aborted
        }
        let (nextIndex, outputEnd) = prov.liveContinuationPoint()
        let newProd: HLSSegmentProducer
        do { newProd = try makeProducer(baseIndex: nextIndex, liveReopenOutputEndSeconds: outputEnd, demuxerOverride: dem) }
        catch {
            dem.close(); freshReader?.close()
            EngineLog.emitLazy("[HLSVideoEngine] live reopen attempt \(attempt): producer build failed (\(error))", category: .session)
            return .retry
        }
        newProd.continueLiveReplayHistory(from: failedProducer); newProd.firstSegmentDiscontinuous = true
        let newEpoch = newProd.epoch
        newProd.onVideoShiftKnown = { [weak self] shiftPts, _, _ in self?.handleLiveTimelineRebase(shiftPts, seamOutputSeconds: outputEnd, producerEpoch: newEpoch) }
        let swapped = withSession { s -> (oldDem: Demuxer?, oldReader: IOReader?)? in
            guard s.producer === failedProducer, s.provider != nil else { return nil }
            let oldDem = s.demuxer, oldReader = s.reopenCustomReader
            s.demuxer = dem
            installProducerLocked(newProd, in: &s)
            s.liveRecoveryProducer = nil
            if freshReader != nil { s.reopenCustomReader = freshReader }
            return (oldDem, oldReader)
        }
        guard let swapped else {
            dem.close(); freshReader?.close(); return .aborted
        }
        swapped.oldDem?.onNetworkPhaseChanged = nil
        dem.onNetworkPhaseChanged = onNetworkPhaseChanged
        dem.playIntentProvider = playIntentProvider
        retireProducer(failedProducer); retireDemuxer(swapped.oldDem); swapped.oldDem?.close()
        if freshReader != nil { swapped.oldReader?.close() }
        newProd.start()
        EngineLog.emitLazy("[HLSVideoEngine] live reopen succeeded on attempt \(attempt): continuing at seg\(nextIndex) (outputEnd=\(String(format: "%.1f", outputEnd))s)", category: .session)
        return .done
    }
}
