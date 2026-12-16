import Combine
import CoreGraphics
import Foundation
import os

private final class LiveTimerWakeHandle: @unchecked Sendable {
    private struct State {
        var done = false
        var continuation: CheckedContinuation<Void, Never>?
        var cancellable: AnyCancellable?
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func arm(continuation: CheckedContinuation<Void, Never>, subscribe: () -> AnyCancellable) {
        let alreadyDone = state.withLockUnchecked { s -> Bool in
            if s.done { return true }
            s.continuation = continuation
            return false
        }
        if alreadyDone { continuation.resume(); return }
        let sub = subscribe()
        let cancelSub = state.withLockUnchecked { s -> Bool in
            if s.done { return true }
            s.cancellable = sub
            return false
        }
        if cancelSub { sub.cancel() }
    }

    func wake() {
        let (cont, sub) = state.withLockUnchecked { s -> (CheckedContinuation<Void, Never>?, AnyCancellable?) in
            guard !s.done else { return (nil, nil) }
            s.done = true
            let result = (s.continuation, s.cancellable)
            s.continuation = nil
            s.cancellable = nil
            return result
        }
        sub?.cancel()
        cont?.resume()
    }
}

extension AetherEngine {

    /// Frame from the live DVR window at `atSessionSeconds` (`seekableLiveRange` axis), decoded locally without network I/O.
    public func liveScrubThumbnail(atSessionSeconds seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        guard isLive else { return nil }
        if let session = nativeVideoSession {
            let outputSeconds = seconds - liveSessionShiftSeconds
            return await nativeCachedScrubStill(session: session, lookupSeconds: outputSeconds, decodeAt: outputSeconds, maxWidth: maxWidth)
        }
        guard let host = softwareHost else { return nil }
        let gen = loadGeneration
        let image = await host.liveScrubStill(atSessionSeconds: seconds, maxWidth: maxWidth)
        return loadGeneration == gen ? image : nil
    }

    /// 1 Hz timer to update live surfaces while paused or rebuffering (active playback clock updates already maintain it).
    /// Suspends while `state == .playing && !isBuffering` for zero active-playback wakeups; scoped to `loadGeneration` (AE#1135).
    func startLiveWindowTimer(host: NativeAVPlayerHost) {
        liveWindowTimerTask?.cancel()
        guard isLive else { return }
        let generation = loadGeneration
        liveWindowTimerTask = Task { @MainActor [weak self, weak host] in
            while !Task.isCancelled {
                guard host != nil else { return }
                let status: (state: PlaybackState, isBuffering: Bool)? = self.flatMap {
                    $0.loadGeneration == generation ? ($0.state, $0.isBuffering) : nil
                }
                guard let status else { return }
                switch status.state {
                case .ended, .error: return
                case .playing where !status.isBuffering:
                    let handle = LiveTimerWakeHandle()
                    weak var deallocGuard: AnyCancellable?
                    if let engine = self {
                        let token = AnyCancellable { handle.wake() }
                        engine.nativeCancellables.insert(token)
                        deallocGuard = token
                    }
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { continuation in
                            handle.arm(continuation: continuation) {
                                guard let engine = self else {
                                    handle.wake()
                                    return AnyCancellable {}
                                }
                                return Publishers.CombineLatest(engine.$state, engine.$isBuffering)
                                    .sink { state, isBuffering in
                                        if state != .playing || isBuffering { handle.wake() }
                                    }
                            }
                        }
                    } onCancel: {
                        handle.wake()
                    }
                    if let token = deallocGuard { self?.nativeCancellables.remove(token) }
                default:
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                    guard let engine = self, let host, !Task.isCancelled, engine.loadGeneration == generation else { return }
                    guard engine.isLive, !engine.liveItemPlacementPending,
                          engine.state != .playing || engine.isBuffering else { continue }
                    engine.publishLiveWindow(edgeSessionTime: host.seekableEnd
                                             + engine.liveSessionShiftSeconds + engine.liveItemAxisOffsetSeconds)
                }
            }
        }
    }

    nonisolated static let liveOnlyResumeSnapSeconds: Double = 45
    nonisolated static let liveResumeClampMarginSeconds: Double = 5

    enum LiveResumeAction: Equatable { case none, edgeSnap, seek(to: Double) }

    nonisolated static func liveResumeAction(
        clampsToWindow: Bool, windowSeconds: Double?, behindLiveSeconds: Double,
        seekableLowerBound: Double?, edgeTime: Double
    ) -> LiveResumeAction {
        guard clampsToWindow else { return .none }
        let margin = liveResumeClampMarginSeconds
        guard let window = windowSeconds else {
            return behindLiveSeconds > liveOnlyResumeSnapSeconds ? .edgeSnap : .none
        }
        let floor = seekableLowerBound ?? Swift.max(0, edgeTime - window)
        guard edgeTime - behindLiveSeconds < floor + (edgeTime > window ? margin : 0) else { return .none }
        return .seek(to: (seekableLowerBound ?? edgeTime) + margin)
    }

    func clampLiveResumeIfBehindWindow() {
        guard isLive, let w = liveWindow else { return }
        let loadGen = loadGeneration, seekGen = currentSeekGeneration
        let action = Self.liveResumeAction(
            clampsToWindow: loadedOptions.clampsLiveResumeToWindow, windowSeconds: w.windowSeconds,
            behindLiveSeconds: w.behindLiveSeconds, seekableLowerBound: w.seekableRange?.lowerBound, edgeTime: w.edgeTime)
        let behind = String(format: "%.1f", w.behindLiveSeconds)
        let window = w.windowSeconds.map { String(format: "%.0f", $0) } ?? "live-only"
        func scheduleClamp(log: String, clamp: LiveResumeClamp, perform: @escaping @MainActor () async -> Void) {
            Task {
                guard loadGeneration == loadGen, currentSeekGeneration == seekGen else { return }
                EngineLog.emitLazy(log, category: .session)
                liveResumeClamped.send(clamp)
                await perform()
            }
        }
        switch action {
        case .none:
            if !loadedOptions.clampsLiveResumeToWindow, w.behindLiveSeconds > Self.liveOnlyResumeSnapSeconds {
                EngineLog.emitLazy("[AetherEngine] live resume clamp deferred to host: behind=\(behind)s window=\(window)", category: .session)
            }
        case .edgeSnap:
            scheduleClamp(log: "[AetherEngine] live resume clamp: behind=\(behind)s window=live-only -> edge snap",
                          clamp: LiveResumeClamp(skippedSeconds: w.behindLiveSeconds, behindLiveSeconds: 0)) { await self.seekToLiveEdge() }
        case .seek(let t):
            scheduleClamp(log: "[AetherEngine] live resume clamp: behind=\(behind)s window=\(window) -> seek \(String(format: "%.1f", t))",
                          clamp: LiveResumeClamp(skippedSeconds: Swift.max(0, t - (w.edgeTime - w.behindLiveSeconds)),
                                                 behindLiveSeconds: Swift.max(0, w.edgeTime - t))) { await self.seek(to: t) }
        }
    }

    func residentLiveFloorSessionSeconds() -> Double? {
        guard let session = nativeVideoSession, let outputFloor = session.residentFloorOutputSeconds() else { return nil }
        return outputFloor + liveSessionShiftSeconds
    }

    @MainActor
    func measureLiveItemAxisOffset() {
        guard isLive, let host = nativeHost else { return }
        if Self.liveItemAxisStatementApplies(armedGeneration: liveItemAxisArmedGeneration, itemGeneration: host.itemGeneration, statedGeneration: liveItemAxisStatedGeneration),
           let stated = nativeVideoSession?.servedLiveItemAxisOutputSeconds {
            liveItemStatedAxisReconstructionError(stated: Swift.max(0, stated), host: host)
            liveItemAxisStatedGeneration = host.itemGeneration
            liveItemAxisOffsetGeneration = host.itemGeneration
            liveItemAxisOffsetSeconds = Swift.max(0, stated)
            EngineLog.emitLazy("[AetherEngine] #454 the playlist this item loaded begins \(String(format: "%.2f", liveItemAxisOffsetSeconds))s into the session, so that is the axis it came up on; stated by the manifest that placed it rather than measured off the cache afterwards", category: .engine)
            return
        }
        guard host.itemGeneration != liveItemAxisOffsetGeneration,
              host.seekableEnd > host.seekableStart, let producerFloor = residentLiveFloorSessionSeconds() else { return }
        let offset = Self.liveItemAxisOffset(producerFloorSession: producerFloor, itemSeekableStart: host.seekableStart, shift: liveSessionShiftSeconds)
        guard offset.isFinite else { return }
        liveItemAxisOffsetGeneration = host.itemGeneration
        liveItemAxisOffsetSeconds = offset
        guard liveItemAxisOffsetSeconds > 0.01 else { return }
        EngineLog.emitLazy("[AetherEngine] #446 this item's playlist began \(String(format: "%.2f", liveItemAxisOffsetSeconds))s into the session, so its own clock reads that much below the session's; folding it into every conversion for as long as this item is the one playing", category: .engine)
    }

    var liveItemPlacementPending: Bool {
        guard isLive, let host = nativeHost else { return false }
        return Self.liveItemPlacementPending(acceptedGeneration: liveAcceptedItemGeneration, itemGeneration: host.itemGeneration,
                                             axisGeneration: liveItemAxisOffsetGeneration, itemReportsRange: host.seekableEnd > host.seekableStart)
    }

    @MainActor func acceptCurrentItemForPublishing() { liveAcceptedItemGeneration = nativeHost?.itemGeneration ?? -1 }

    nonisolated static func liveItemPlacementPending(acceptedGeneration: Int, itemGeneration: Int, axisGeneration: Int, itemReportsRange: Bool) -> Bool {
        guard acceptedGeneration != -1 else { return false }
        return itemGeneration != acceptedGeneration || (itemGeneration != axisGeneration && !itemReportsRange)
    }

    @MainActor
    private func liveItemStatedAxisReconstructionError(stated: Double, host: NativeAVPlayerHost) {
        let floor = residentLiveFloorSessionSeconds()
        guard host.seekableEnd > host.seekableStart, let producerFloor = floor else {
            let gap = Self.liveAxisReconstructionGap(itemReportsRange: host.seekableEnd > host.seekableStart, hasProducerFloor: floor != nil) ?? ""
            EngineLog.emitLazy("[AetherEngine] #446 the reconstruction this replaces had nothing to say yet (\(gap)), so it would have been latched from a later sample", category: .engine)
            return
        }
        let reconstructed = Self.liveItemAxisOffset(producerFloorSession: producerFloor, itemSeekableStart: host.seekableStart, shift: liveSessionShiftSeconds)
        EngineLog.emitLazy("[AetherEngine] #446 the reconstruction this replaces would have said \(String(format: "%.2f", reconstructed))s, \(String(format: "%.2f", reconstructed - stated))s off the axis the manifest states", category: .engine)
    }

    nonisolated static func liveAxisReconstructionGap(itemReportsRange: Bool, hasProducerFloor: Bool) -> String? {
        switch (itemReportsRange, hasProducerFloor) {
        case (true, true): nil
        case (false, true): "the item reports no seekable range yet"
        case (true, false): "the producer holds no resident floor yet"
        case (false, false): "the item reports no seekable range yet and the producer holds no resident floor yet"
        }
    }

    nonisolated static func liveItemAxisStatementApplies(armedGeneration: Int, itemGeneration: Int, statedGeneration: Int) -> Bool {
        itemGeneration == armedGeneration && itemGeneration != statedGeneration
    }

    nonisolated static func liveItemAxisOffset(producerFloorSession: Double, itemSeekableStart: Double, shift: Double) -> Double {
        Swift.max(0, producerFloorSession - (itemSeekableStart + shift))
    }

    @MainActor
    func noteLiveItemStart() {
        guard isLive, let host = nativeHost, let session = nativeVideoSession else { return }
        let itemSeconds = host.currentTime
        EngineLog.emitLazy(Self.liveItemStartAccount(item: host.itemGeneration, itemSeconds: itemSeconds,
                                                 heads: session.liveSegmentHeads(atOutputSeconds: itemSeconds + liveItemAxisOffsetSeconds)), category: .engine)
    }

    nonisolated static func liveItemStartAccount(
        item: Int, itemSeconds: Double,
        heads: (index: Int, secondsIntoSegment: Double, pictureStart: Double, sound: (first: Double, last: Double)?)?
    ) -> String {
        let head = "[AetherEngine] #684 item #\(item) starts at its own \(String(format: "%.3f", itemSeconds))s"
        guard let heads else { return head + ", in no segment the producer lists yet" }
        let place = ": segment \(heads.index) + \(String(format: "%.3f", heads.secondsIntoSegment))s, whose picture opens at \(String(format: "%.3f", heads.pictureStart))s"
        guard let sound = heads.sound else { return head + place + " and whose sound was not recorded" }
        let lead = (heads.pictureStart - sound.first) * 1000
        return head + place + " and whose sound runs \(String(format: "%.3f", sound.first))..\(String(format: "%.3f", sound.last))s (it opens \(String(format: "%.0f", abs(lead))) ms \(lead >= 0 ? "before" : "after") the picture)"
    }

    @MainActor
    func auditLiveRejoinPlacement() {
        guard let until = liveRejoinAuditUntil, let host = nativeHost else { return }
        let now = Date()
        guard now < until else { liveRejoinAuditUntil = nil; return }
        if let last = liveRejoinAuditLastEmit, now.timeIntervalSince(last) < 1.0 { return }
        liveRejoinAuditLastEmit = now
        let producer = residentLiveRangeSessionSeconds().map { "\(String(format: "%.2f", $0.lowerBound))..\(String(format: "%.2f", $0.upperBound))s" } ?? "nothing it can state"
        EngineLog.emitLazy("[AetherEngine] #446 placement audit: item clock \(String(format: "%.2f", nativeClockSeconds))s in item range \(String(format: "%.2f", host.seekableStart))..\(String(format: "%.2f", host.seekableEnd))s, session shift \(String(format: "%.2f", liveSessionShiftSeconds))s + item offset \(String(format: "%.2f", liveItemAxisOffsetSeconds))s -> session \(String(format: "%.2f", currentTime))s; the producer holds \(producer)", category: .engine)
    }

    func residentLiveRangeSessionSeconds() -> ClosedRange<Double>? {
        guard let session = nativeVideoSession,
              let floorOutput = session.residentFloorOutputSeconds(),
              let ceilingOutput = session.residentCeilingOutputSeconds() else { return nil }
        let floor = floorOutput + liveSessionShiftSeconds
        let ceiling = ceilingOutput + liveSessionShiftSeconds
        return ceiling >= floor ? floor...ceiling : nil
    }

    /// `TARGETDURATION` served by the live loopback playlist; nil on remote/software paths or before first build (AE#442).
    public var liveTargetDurationSeconds: Double? {
        nativeVideoSession?.sealedLiveTargetDurationSeconds().map(Double.init)
    }

    /// Current native item's usable live edge on the display timeline; nil before a range exists or on software routes.
    public var currentItemLiveEdgeTime: Double? {
        guard isLive, videoRoute != .software, nativeItemSeekableEnd > 0 else { return nil }
        let edge = nativeItemSeekableEnd + liveSessionShiftSeconds + liveItemAxisOffsetSeconds
        guard edge.isFinite else { return nil }
        if liveWindow?.windowSeconds != nil,
           let fallback = Self.nativePlayedResidentEdge(
               reportedEdge: edge, playedTime: currentTime,
               publishedEdge: liveWindow?.edgeTime ?? currentTime,
               residentRange: residentLiveRangeSessionSeconds()) {
            return fallback
        }
        return edge
    }

    nonisolated static func nativePlayedResidentEdge(
        reportedEdge: Double, playedTime: Double, publishedEdge: Double, residentRange: ClosedRange<Double>?
    ) -> Double? {
        guard let resident = residentRange, resident.lowerBound.isFinite, resident.upperBound.isFinite,
              reportedEdge.isFinite, reportedEdge <= resident.lowerBound,
              playedTime.isFinite, publishedEdge.isFinite else { return nil }
        return min(max(max(playedTime, publishedEdge), resident.lowerBound), resident.upperBound)
    }

    /// Update native HLS DVR retention limits at runtime without reloading.
    @discardableResult
    public func setNativeLiveDVRLimits(_ limits: LiveDVRLimits, availableCapacityBytes: Int64?) -> Bool {
        guard isLive, isSessionReady, videoRoute == .loopback, let session = nativeVideoSession,
              session.setNativeLiveDVRLimits(limits, availableCapacityBytes: availableCapacityBytes) else { return false }
        if liveWindow?.windowSeconds != session.nativeLiveDVRWindow?.windowSeconds {
            publishLiveWindow(edgeSessionTime: liveWindow?.edgeTime ?? currentTime)
        }
        return true
    }

    /// Update software live DVR packet spool limits at runtime (requires `LoadOptions.softwareDVRRetention`).
    @discardableResult
    public func setSoftwareLiveDVRLimits(_ limits: LiveDVRLimits, availableCapacityBytes: Int64?) -> Bool {
        guard isLive, isSessionReady, videoRoute == .software, let host = softwareHost else { return false }
        return host.setLiveDVRLimits(limits, availableBytes: availableCapacityBytes)
    }

    public var softwareLiveDVRBytes: Int64? { softwareHost?.liveDVRBytes.map(Int64.init) }

    /// Pinned native live DVR payload bytes that may exceed the optional retention allowance.
    public var nativeLiveDVRMandatoryBytes: Int64? {
        guard isLive, videoRoute == .loopback, let session = nativeVideoSession else { return nil }
        return Int64(session.nativeLiveDVRMandatoryBytes)
    }

    func publishLiveWindow(edgeSessionTime: Double) {
        guard var w = liveWindow else { return }
        if videoRoute == .loopback, let limits = nativeVideoSession?.nativeLiveDVRWindow {
            w.setWindowSeconds(limits.windowSeconds)
        } else if videoRoute == .software {
            w.setWindowSeconds(softwareHost?.liveDVRWindowSeconds)
        }
        w.noteEdgeHoldback(videoRoute == .software ? softwareHost?.liveHoldback.edgeHoldbackSeconds : nil)
        var residentFloor = videoRoute == .software ? softwareHost?.liveDVRResidentFloor : residentLiveFloorSessionSeconds()
        var reportedEdge = edgeSessionTime
        if videoRoute == .loopback, w.windowSeconds != nil,
           let floor = residentFloor, floor.isFinite, reportedEdge <= floor,
           let resident = residentLiveRangeSessionSeconds(),
           let fallback = Self.nativePlayedResidentEdge(
               reportedEdge: reportedEdge, playedTime: currentTime, publishedEdge: w.edgeTime, residentRange: resident) {
            residentFloor = resident.lowerBound
            reportedEdge = fallback
        }
        w.noteEdge(reportedEdge)
        w.notePlayhead(currentTime)
        w.noteResidentFloor(residentFloor)
        w.noteTargetDuration(liveTargetDurationSeconds)
        let advance = lastPublishedLivePlayhead.map { currentTime - $0 } ?? 0
        let sampleDue = lastLiveCadenceSamplePlayhead.map { currentTime - $0 >= 0.5 } ?? true
        let tracking = state == .playing && !isSeeking && advance > 0 && advance < 1.5 && sampleDue
        if tracking { lastLiveCadenceSamplePlayhead = currentTime }
        w.settleEdgeVerdict(tracking: tracking)
        auditLiveRejoinPlacement()
        liveWindow = w
        if let previous = lastPublishedLivePlayhead, currentTime > previous + 0.05 {
            liveBehindWhenLastAdvancing = w.behindLiveSeconds
        }
        lastPublishedLivePlayhead = currentTime
        if clock.isAtLiveEdge != w.isAtEdge {
            EngineLog.emitLazy(
                "[AetherEngine] #104 live edge verdict \(w.isAtEdge ? "AT EDGE" : "BEHIND"): "
                + "behind=\(String(format: "%.2f", w.behindLiveSeconds))s "
                + "playhead=\(String(format: "%.2f", currentTime))s "
                + "edge=\(String(format: "%.2f", w.edgeTime))s "
                + "lastEdgeStep=\(String(format: "%.2f", w.lastEdgeStepSeconds))s "
                + "targetDuration=\(w.targetDurationSeconds.map { String(format: "%.2f", $0) + "s" } ?? "none") "
                + "trackingCadence=\(w.trackingCadenceSeconds.map { String(format: "%.2f", $0) + "s" } ?? "none") "
                + "tolerance=\(String(format: "%.2f", w.edgeToleranceSeconds))s "
                + "exitAbove=\(String(format: "%.2f", w.edgeToleranceSeconds + LiveWindow.edgeExitSlack))s",
                category: .session)
        }
        clock.update(
            liveEdgeTime: w.edgeTime,
            seekableLiveRange: .some(w.seekableRange),
            isAtLiveEdge: w.isAtEdge,
            behindLiveSeconds: w.behindLiveSeconds)
        logLiveCushionIfDue(window: w)
    }

    @MainActor
    func logLiveCushionIfDue(window w: LiveWindow) {
        let now = Date()
        if let last = lastLiveCushionLogAt, now.timeIntervalSince(last) < 1.0 { return }
        lastLiveCushionLogAt = now
        let playhead = currentTime, edge = w.edgeTime
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ahead = await self.avPlayerBufferAheadSeconds()
            let generation = self.nativeHost?.itemGeneration ?? -1
            guard ahead < Self.liveThinRunwaySeconds else {
                self.liveRunwayHealthyGeneration = generation
                self.liveThinRunwayNoted = false
                return
            }
            guard Self.reportsThinLiveRunway(itemGeneration: generation,
                                             healthyGeneration: self.liveRunwayHealthyGeneration,
                                             alreadyNoted: self.liveThinRunwayNoted) else { return }
            self.liveThinRunwayNoted = true
            EngineLog.emitLazy(
                "[AetherEngine] #524 the client is running thin: it holds "
                + "\(String(format: "%.2f", ahead))s of fetched runway, playhead "
                + "\(String(format: "%.2f", playhead))s against a seekable edge of "
                + "\(String(format: "%.2f", edge))s", category: .session)
        }
    }

    static let liveThinRunwaySeconds: Double = 2.0

    nonisolated static func reportsThinLiveRunway(itemGeneration: Int, healthyGeneration: Int?, alreadyNoted: Bool) -> Bool {
        guard let healthyGeneration, healthyGeneration == itemGeneration else { return false }
        return !alreadyNoted
    }

    enum SeekOrigin: Sendable {
        case host, liveRejoin, remoteCommand, pictureInPicture

        var followsHostContract: Bool { self != .liveRejoin }

        var eventOrigin: SeekEvent.Origin {
            switch self {
            case .host, .liveRejoin: return .programmatic
            case .remoteCommand: return .remoteCommand
            case .pictureInPicture: return .pictureInPicture
            }
        }
    }

    nonisolated static func liveSeekRefusedWithoutDVR(origin: SeekOrigin, windowSeconds: Double?) -> Bool {
        origin.followsHostContract && windowSeconds == nil
    }

    nonisolated static func liveSeekLanding(
        requested: Double, window: LiveWindow, itemEnd: Double, shift: Double, axis: PresentationAxisMap,
        origin: SeekOrigin = .host, residentRange: ClosedRange<Double>? = nil,
        itemAxisOffset: Double = 0, nativePlayedTime: Double? = nil
    ) -> (sessionTarget: Double, clockTarget: Double) {
        let reportedEdge = itemEnd + shift + itemAxisOffset
        let playedResidentEdge = nativePlayedTime.flatMap {
            Self.nativePlayedResidentEdge(reportedEdge: reportedEdge, playedTime: $0,
                                          publishedEdge: window.edgeTime, residentRange: residentRange)
        }
        let edge = playedResidentEdge ?? (itemEnd > 0 ? reportedEdge : window.edgeTime)
        var landingWindow = window
        if playedResidentEdge != nil, let resident = residentRange { landingWindow.noteResidentFloor(resident.lowerBound) }
        let sessionTarget: Double
        if origin == .liveRejoin, let resident = residentRange {
            sessionTarget = Swift.min(Swift.max(requested, resident.lowerBound), resident.upperBound)
        } else {
            sessionTarget = landingWindow.clamp(requested, edge: edge)
        }
        let mappedClockTarget = Swift.max(0, (axis.itemSeconds(forSourceSeconds: sessionTarget) ?? (sessionTarget - shift)) - itemAxisOffset)
        let clockTarget = origin.followsHostContract && itemEnd > 0 && playedResidentEdge == nil
            ? Swift.min(mappedClockTarget, itemEnd) : mappedClockTarget
        return (sessionTarget, clockTarget)
    }

    nonisolated static func softwareLiveLanding(
        requested: Double, window: LiveWindow, holdbackSeconds: Double = AudioLookaheadPolicy.rebufferResumeLeadSeconds
    ) -> Double {
        window.clamp(Swift.min(requested, window.edgeTime - holdbackSeconds))
    }

    nonisolated static let liveRejoinPlacementSatisfiedSeconds: Double = 0.5

    nonisolated static func liveRejoinPlacementTarget(served: Double?, reconstructed: Double?) -> (target: Double, stated: Bool)? {
        if let served { return (served, true) }
        if let reconstructed { return (reconstructed, false) }
        return nil
    }

    @MainActor
    func liveRejoinItemAxisTarget(_ sessionTarget: Double) -> Double? {
        guard isLive, let window = liveWindow, let host = nativeHost else { return nil }
        return Self.liveSeekLanding(
            requested: sessionTarget, window: window, itemEnd: host.seekableEnd, shift: liveSessionShiftSeconds,
            axis: liveSessionSeekAxis, origin: .liveRejoin, residentRange: residentLiveRangeSessionSeconds(),
            itemAxisOffset: liveItemAxisOffsetSeconds).clockTarget
    }

    /// Seek behind the current live edge by `offsetSeconds` (0 = live edge), clamped to retained media.
    public func seekToLiveEdge(offsetSeconds: Double = 0) async {
        let offset = offsetSeconds.isFinite ? Swift.max(0, offsetSeconds) : 0
        guard isLive, let w = liveWindow else {
            EngineLog.emitLazy("[AetherEngine] seekToLiveEdge() ignored: no live session (state=\(state), live=\(isLive))",
                           category: .engine)
            return
        }
        guard w.windowSeconds != nil else {
            guard let host = nativeHost else {
                EngineLog.emitLazy("[AetherEngine] seekToLiveEdge() ignored: live-only session with no native item to snap",
                               category: .engine)
                return
            }
            let edge = Swift.max(0, host.seekableEnd)
            let floor = Swift.min(edge, Swift.max(0, host.seekableStart))
            let clockTarget = Swift.max(floor, edge - offset)
            EngineLog.emitLazy(
                "[AetherEngine] live-only edge seek: target=\(String(format: "%.1f", clockTarget)) "
                + "edge=\(String(format: "%.1f", host.seekableEnd)) offset=\(String(format: "%.1f", offset))",
                category: .engine)
            let loadGen = loadGeneration
            let seekGen = advanceSeekGeneration()
            await host.seek(to: clockTarget)
            guard loadGeneration == loadGen, currentSeekGeneration == seekGen else {
                EngineLog.emitLazy("[AetherEngine] live-only edge snap superseded; clock left to the successor", category: .engine)
                return
            }
            nativeClockSeconds = clockTarget
            clock.update(currentTime: clockTarget + liveSessionShiftSeconds + liveItemAxisOffsetSeconds)
            return
        }
        let edge = Swift.min(w.edgeTime, currentItemLiveEdgeTime ?? w.edgeTime)
        let floor = w.seekableRange(edge: edge)?.lowerBound ?? edge
        await seek(to: Swift.max(floor, edge - offset))
    }

    nonisolated static func awaitFirstLiveWindow(_ provider: VideoSegmentProvider) async {
        let timeout = LiveEdgePolicy.firstServeTimeoutSeconds(edgeCushionSeconds: provider.liveEdgeCushionSeconds)
        let started = DispatchTime.now()
        let ready = await BlockingWork.detached(priority: .userInitiated) {
            provider.waitForFirstLiveSegment(timeout: timeout)
        }.value
        let waited = Double(DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds) / 1_000_000_000
        EngineLog.emitLazy(
            "[AetherEngine] AE#851 first live window \(ready ? "ready" : "not ready") after "
            + "\(LiveEdgePolicy.seconds(waited))s, before the item was attached", category: .session)
    }
}
