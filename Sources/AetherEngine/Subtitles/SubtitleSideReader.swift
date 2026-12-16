import Foundation
import os
import AetherLibavcodec
import AetherLibavutil

/// #240: strict link priority between the video path and subtitle side readers.
enum SideReaderLinkPolicy {
    static let anchorGraceSeconds: Double = 8, maxYieldSeconds: Double = 60

    static func shouldYield(seeking: Bool, videoProducing: Bool, inAnchorGrace: Bool, yieldedSeconds: Double,
                            maxYieldSeconds: Double = SideReaderLinkPolicy.maxYieldSeconds) -> Bool {
        if yieldedSeconds >= maxYieldSeconds { return false }
        if seeking { return true }
        if inAnchorGrace { return false }
        return videoProducing
    }
}

final class SideReaderLinkGate: @unchecked Sendable {
    private struct State: Sendable { var seeking = false, producingCount = 0 }
    private let lock = OSAllocatedUnfairLock(initialState: State())
    init() {}
    func setSeeking(_ inFlight: Bool) { lock.withLock { $0.seeking = inFlight } }
    func videoFetchBegan() { lock.withLock { $0.producingCount += 1 } }
    func videoFetchEnded() { lock.withLock { $0.producingCount = max(0, $0.producingCount - 1) } }
    var state: (seeking: Bool, videoProducing: Bool) { lock.withLock { ($0.seeking, $0.producingCount > 0) } }
}

struct SideReaderLinkArbiter: Sendable {
    let state: @Sendable () -> (seeking: Bool, videoProducing: Bool)
    var anchorGraceSeconds: Double = SideReaderLinkPolicy.anchorGraceSeconds
    var maxYieldSeconds: Double = SideReaderLinkPolicy.maxYieldSeconds
    var valveGrantSeconds: Double = 10, pollNanoseconds: UInt64 = 250_000_000

    init(gate: SideReaderLinkGate) { self.state = { gate.state } }
    init(state: @escaping @Sendable () -> (seeking: Bool, videoProducing: Bool)) { self.state = state }
    func shouldDeferOpen() -> Bool { state().seeking }
    func shouldYield(inAnchorGrace: Bool, yieldedSeconds: Double) -> Bool {
        let now = state()
        return SideReaderLinkPolicy.shouldYield(seeking: now.seeking, videoProducing: now.videoProducing,
                                                inAnchorGrace: inAnchorGrace, yieldedSeconds: yieldedSeconds, maxYieldSeconds: maxYieldSeconds)
    }
    var pollSeconds: Double { Double(pollNanoseconds) / 1_000_000_000 }
}

enum SideReaderLoop {
    enum ReadStep { case packet(UnsafeMutablePointer<AVPacket>), endOfFile, failed(Error) }
    struct LinkYield { var seconds: Double, tookValve: Bool, playhead: Double? }

    static func readNext(_ demuxer: Demuxer) -> ReadStep {
        do { guard let pkt = try demuxer.readPacket() else { return .endOfFile }; return .packet(pkt) }
        catch { return .failed(error) }
    }

    static func yieldLink(_ link: SideReaderLinkArbiter, valveGrantedUntil: inout DispatchTime?, inAnchorGrace: () -> Bool,
                          playhead: () async -> Double?, onWaitStart: () -> Void = {}) async -> LinkYield? {
        if let until = valveGrantedUntil, DispatchTime.now() <= until { return LinkYield(seconds: 0, tookValve: false, playhead: nil) }
        var yielded: Double = 0, latest: Double?
        while !Task.isCancelled, link.shouldYield(inAnchorGrace: inAnchorGrace(), yieldedSeconds: yielded) {
            if yielded == 0 { onWaitStart() }
            guard let fresh = await playhead() else { return nil }
            latest = fresh
            do { try await Task.sleep(nanoseconds: link.pollNanoseconds) } catch { return nil }
            yielded += link.pollSeconds
        }
        let tookValve = yielded >= link.maxYieldSeconds
        if tookValve { valveGrantedUntil = DispatchTime.now() + link.valveGrantSeconds }
        return LinkYield(seconds: yielded, tookValve: tookValve, playhead: latest)
    }
}

/// Shared open, cue-index prewarm, link-yield, re-anchor, packet read, and park loop for all subtitle side readers.
enum SubtitleSideReader {
    struct OpenConfig: Sendable {
        let url: URL, reader: IOReader?, formatHint: String?, headers: [String: String]
        let headerStore: RequestHeaderStore?, decryption: ClearKeyDecryption?
        let callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?, selectTitleID: Int?
        let readerLabel: String, logPrefix: String
    }

    struct PacketStep { var position: Double?, notify: Bool = false }

    static func withOpenDemuxer<Result: Sendable>(
        _ config: OpenConfig,
        register: @Sendable (Demuxer) async -> Bool,
        unregister: @escaping @Sendable @MainActor (Demuxer) -> Void,
        deferOpen: (@Sendable () async -> Bool)? = nil,
        deferTimeoutSeconds: Double = 30.0,
        onExit: @Sendable (SubtitleForwardPrefetcher.Exit) -> Result,
        body: @Sendable (Demuxer) async -> Result
    ) async -> Result {
        let demuxer = Demuxer()
        let openProfile = DemuxerOpenProfile.subtitleSideDemuxer(
            callerProbesize: config.callerProbesize, callerMaxAnalyzeDuration: config.callerMaxAnalyzeDuration)
            .withReaderLabel(config.readerLabel).withRequestHeaders(config.headerStore).withDecryption(config.decryption)
        guard await register(demuxer) else { config.reader?.close(); return onExit(.cancelled) }
        defer { Task { @MainActor [weak demuxer] in if let demuxer { unregister(demuxer) } } }
        if let deferOpen {
            let deadline = DispatchTime.now() + deferTimeoutSeconds
            while !Task.isCancelled, DispatchTime.now() < deadline, await deferOpen() { try? await Task.sleep(nanoseconds: 150_000_000) }
        }
        guard !Task.isCancelled else { config.reader?.close(); return onExit(.cancelled) }
        do {
            if let reader = config.reader {
                try demuxer.open(reader: reader, formatHint: config.formatHint, profile: openProfile, selectTitleID: config.selectTitleID, discCacheKey: config.url.absoluteString)
            } else {
                try demuxer.open(url: config.url, extraHeaders: config.headers, profile: openProfile, selectTitleID: config.selectTitleID)
            }
        } catch {
            EngineLog.emitLazy("[AetherEngine] \(config.logPrefix) open failed: \(error)", category: .engine)
            config.reader?.close(); return onExit(.openFailed)
        }
        defer { demuxer.close(); config.reader?.close() }
        return await body(demuxer)
    }

    /// Prewarm container cue index only when a seek loads one (Matroska/ASF), never on MP4/MPEG-TS/disc (AE#1239).
    static func prewarmIndexIfNeeded(_ demuxer: Demuxer, timeout: TimeInterval) {
        guard demuxer.duration > 0, HLSVideoEngine.cuePrewarmCanLoadIndex(containerFormatName: demuxer.containerFormatName, isDiscSource: demuxer.isDiscSource) else { return }
        demuxer.seekBounded(to: demuxer.indexPrewarmTargetSeconds, timeout: timeout)
    }

    static func runPacketLoop<LoopState: Sendable>(
        state: inout LoopState, demuxer: Demuxer, initialPlayhead: Double, logPrefix: String,
        link: SideReaderLinkArbiter?, reanchor: SubtitleForwardPrefetcher.SideReaderReanchor? = nil,
        reanchorReadStart: @Sendable (Double) -> Double = { $0 }, parkEnabled: Bool = true,
        parkPollNanoseconds: UInt64, parkEdge: @Sendable (LoopState, Double) -> Double, playhead: @Sendable () async -> Double?,
        onLinkWaitStart: @Sendable () -> Void = {}, onLinkYieldEnd: @Sendable (Double) -> Void = { _ in }, onValveGrant: @Sendable () -> Void = {},
        onReanchor: @Sendable (inout LoopState, SubtitleForwardPrefetcher.SideReaderReanchor.Anchor, Double, SubtitleForwardPrefetcher.Positioning, Int32) -> Void = { _, _, _, _, _ in },
        onReadFailed: @Sendable (LoopState, Error) -> Void, onEndOfFile: @Sendable (LoopState) -> Void = { _ in },
        onPacket: @Sendable (inout LoopState, UnsafeMutablePointer<AVPacket>, inout [Int32: AVRational]) -> PacketStep,
        onPacketNotify: (@Sendable () async -> Void)? = nil, onPosition: @Sendable (inout LoopState, Double) -> Void = { _, _ in },
        onParkStart: @Sendable (inout LoopState, Double) -> Bool = { _, _ in false }, onParkNotify: (@Sendable () async -> Void)? = nil,
        onParkSleep: @Sendable (inout LoopState, Double, Double) -> Void = { _, _, _ in }, onParkEnd: @Sendable () -> Void = {}
    ) async -> SubtitleForwardPrefetcher.Exit {
        var playheadSnapshot = initialPlayhead, timeBaseCache: [Int32: AVRational] = [:], valveGrantedUntil: DispatchTime?
        var anchorGraceUntil = DispatchTime.now() + (link?.anchorGraceSeconds ?? SideReaderLinkPolicy.anchorGraceSeconds)
        var exit = SubtitleForwardPrefetcher.Exit.cancelled
        readLoop: while !Task.isCancelled {
            if let link {
                let graceUntil = anchorGraceUntil
                guard let waited = await SideReaderLoop.yieldLink(
                    link, valveGrantedUntil: &valveGrantedUntil,
                    inAnchorGrace: { DispatchTime.now() < graceUntil || reanchor?.hasPending == true },
                    playhead: playhead, onWaitStart: onLinkWaitStart) else { break readLoop }
                if let fresh = waited.playhead { playheadSnapshot = fresh }
                if waited.seconds > 0 { onLinkYieldEnd(waited.seconds) }
                if waited.tookValve {
                    onValveGrant()
                    EngineLog.emitLazy("[AetherEngine] \(logPrefix) yielded the link for \(Int(waited.seconds))s; taking \(Int(link.valveGrantSeconds))s of it back (the video path is not releasing it)", category: .engine)
                }
            }
            if let reanchor, let target = reanchor.take() {
                let readFrom = reanchorReadStart(target.seconds)
                let (landed, anchor) = SubtitleForwardPrefetcher.reposition(
                    demuxer: demuxer, to: readFrom, anchorCandidates: reanchor.anchorCandidates,
                    fallbackDuration: reanchor.fallbackDuration, timeout: reanchor.seekTimeout)
                onReanchor(&state, target, readFrom, landed, anchor)
                anchorGraceUntil = DispatchTime.now() + (link?.anchorGraceSeconds ?? SideReaderLinkPolicy.anchorGraceSeconds)
                if let fresh = await playhead() { playheadSnapshot = fresh }
            }
            let pkt: UnsafeMutablePointer<AVPacket>
            switch SideReaderLoop.readNext(demuxer) {
            case .failed(let error): onReadFailed(state, error); exit = .readFailed; break readLoop
            case .endOfFile: onEndOfFile(state); exit = .endOfFile; break readLoop
            case .packet(let next): pkt = next
            }
            let step = onPacket(&state, pkt, &timeBaseCache)
            var p: UnsafeMutablePointer<AVPacket>? = pkt; trackedPacketFree(&p)
            if step.notify { await onPacketNotify?() }
            guard let position = step.position else { continue }
            onPosition(&state, position)
            guard parkEnabled else { continue }
            var didPark = false
            while !Task.isCancelled, position > parkEdge(state, playheadSnapshot) {
                if reanchor?.hasPending == true { break }
                if !didPark { didPark = true; if onParkStart(&state, position) { await onParkNotify?() } }
                guard let fresh = await playhead() else { break readLoop }
                playheadSnapshot = fresh
                if position <= parkEdge(state, playheadSnapshot) { break }
                onParkSleep(&state, position, playheadSnapshot)
                do { try await Task.sleep(nanoseconds: parkPollNanoseconds) } catch { break readLoop }
            }
            if didPark { onParkEnd() }
        }
        return exit
    }
}

enum SubtitleForwardPrefetcher {
    static let anchorBackscanSeconds: Double = 2.0, coverageNoteStepSeconds: Double = 0.5
    struct LandingWindow: Equatable, Sendable { let behindSeconds: Double, aheadSeconds: Double?; func readStart(for landing: Double) -> Double { max(0, landing - behindSeconds) } }
    enum Positioning: Equatable, Sendable { case seek, byteEstimate, failed }
    enum Exit: Equatable, Sendable { case endOfFile, cancelled, openFailed, readFailed; var isRestartable: Bool { self == .readFailed } }
    struct Outcome: Sendable { let exit: Exit, harvested: Int }

    static func reposition(demuxer: Demuxer, to seconds: Double, anchorCandidates: [Int32],
                           fallbackDuration: Double, timeout: TimeInterval) -> (positioning: Positioning, anchor: Int32) {
        let seekTo = max(0, seconds - anchorBackscanSeconds)
        let anchor = demuxer.sideReaderSeekAnchor(among: anchorCandidates, forSeconds: seekTo)
        if demuxer.seekBounded(to: seekTo, anchorStreamIndex: anchor, timeout: timeout) { return (.seek, anchor) }
        demuxer.markTimestampSeekUnreliable()
        let estimated = demuxer.seekByteEstimate(to: seekTo, knownDuration: demuxer.duration > 0 ? demuxer.duration : fallbackDuration, timeout: timeout)
        return (estimated ? .byteEstimate : .failed, anchor)
    }

    static func noteRepositionCoverage(_ landed: Positioning, at seconds: Double, store: SubtitlePacketStore) {
        if landed == .seek { store.noteHarvestAnchor(.prefetch, at: seconds) } else { store.noteHarvestPositionLost(.prefetch) }
    }

    final class SideReaderReanchor: @unchecked Sendable {
        struct Anchor: Equatable, Sendable { var seconds: Double, seekGeneration: UInt64 }
        let anchorCandidates: [Int32], fallbackDuration: Double, seekTimeout: TimeInterval
        private let pending = OSAllocatedUnfairLock<Anchor?>(initialState: nil)
        init(anchorCandidates: [Int32], fallbackDuration: Double, seekTimeout: TimeInterval) {
            self.anchorCandidates = anchorCandidates; self.fallbackDuration = fallbackDuration; self.seekTimeout = seekTimeout
        }
        func request(_ seconds: Double, seekGeneration: UInt64 = 0) { pending.withLock { $0 = Anchor(seconds: seconds, seekGeneration: seekGeneration) } }
        func take() -> Anchor? { pending.withLock { let v = $0; $0 = nil; return v } }
        var hasPending: Bool { pending.withLock { $0 != nil } }
        func clear() { pending.withLock { $0 = nil } }
    }

    struct RestartBudget: Sendable {
        let maxConsecutiveFailures: Int, maxRestarts: Int, backoffNanoseconds: UInt64
        private(set) var consecutiveFailures = 0, restarts = 0
        init(maxConsecutiveFailures: Int, maxRestarts: Int, backoffNanoseconds: UInt64) {
            self.maxConsecutiveFailures = maxConsecutiveFailures; self.maxRestarts = maxRestarts; self.backoffNanoseconds = backoffNanoseconds
        }
        mutating func chargeFailure(harvested: Int) -> UInt64? {
            consecutiveFailures = harvested > 0 ? 1 : consecutiveFailures + 1; restarts += 1
            guard consecutiveFailures <= maxConsecutiveFailures, restarts <= maxRestarts else { return nil }
            return backoffNanoseconds << min(consecutiveFailures - 1, 3)
        }
    }

    static func resolveTimeBase(streamIndex: Int32, cache: inout [Int32: AVRational], lookup: (Int32) -> AVRational?) -> AVRational? {
        if let cached = cache[streamIndex] { return cached }
        guard let resolved = lookup(streamIndex), resolved.num > 0, resolved.den > 0 else { return nil }
        cache[streamIndex] = resolved; return resolved
    }

    static func packetSeconds(pts: Int64, dts: Int64, timeBase: AVRational, preferDecodeOrder: Bool) -> Double? {
        let raw = preferDecodeOrder ? (dts != Int64.min ? dts : pts) : (pts != Int64.min ? pts : dts)
        guard raw != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return nil }
        return Double(raw) * Double(timeBase.num) / Double(timeBase.den)
    }

    private struct LoopState: Sendable {
        var harvested = 0, timeBaseFailures = 0, currentLanding: Double, landingReadOwed: Bool, lastCoverageNoted = -Double.infinity
    }

    static func run(
        demuxer: Demuxer, store: SubtitlePacketStore, streamIndices: Set<Int32>, assemblyIndices: Set<Int32>,
        pacingIndex: Int32, leadSeconds: Double, parkPollNanoseconds: UInt64,
        link: SideReaderLinkArbiter? = nil, reanchor: SideReaderReanchor? = nil,
        fence: SubtitleResolutionStatement.Fence = .init(), landingWindow: LandingWindow? = nil,
        landing: Double = 0, landingWindowRead: (@Sendable () async -> Void)? = nil,
        playhead: @Sendable () async -> Double?
    ) async -> Outcome {
        guard let initialPlayhead = await playhead() else { return Outcome(exit: .cancelled, harvested: 0) }
        var state = LoopState(currentLanding: landing, landingReadOwed: landingWindow?.aheadSeconds != nil), exit = Exit.cancelled
        let telemetryGeneration = SubtitlePrefetchTelemetry.sessionStarted(fence: fence)
        defer { SubtitlePrefetchTelemetry.sessionEnded(generation: telemetryGeneration, exit: exit) }

        exit = await SubtitleSideReader.runPacketLoop(
            state: &state, demuxer: demuxer, initialPlayhead: initialPlayhead, logPrefix: "#151 forward prefetch",
            link: link, reanchor: reanchor, reanchorReadStart: { landingWindow?.readStart(for: $0) ?? $0 },
            parkEnabled: true, parkPollNanoseconds: parkPollNanoseconds,
            parkEdge: { s, snap in landingWindow?.aheadSeconds.map { s.currentLanding + $0 } ?? snap + leadSeconds },
            playhead: playhead,
            onLinkWaitStart: { SubtitlePrefetchTelemetry.recordLinkYield(true) },
            onLinkYieldEnd: { SubtitlePrefetchTelemetry.recordLinkYield(false, seconds: $0) },
            onValveGrant: { SubtitlePrefetchTelemetry.recordLinkValveGrant() },
            onReanchor: { s, target, readFrom, landed, anchor in
                s.currentLanding = target.seconds; s.landingReadOwed = landingWindow?.aheadSeconds != nil
                EngineLog.emitLazy("[AetherEngine] #151 forward prefetch re-anchored in place at \(String(format: "%.2f", target.seconds))s (\(landed)) anchor=\(anchor)", category: .engine)
                SubtitlePrefetchTelemetry.recordReanchor(seekGeneration: target.seekGeneration)
                noteRepositionCoverage(landed, at: readFrom, store: store); s.lastCoverageNoted = -Double.infinity
            },
            onReadFailed: { s, err in EngineLog.emitLazy("[AetherEngine] #151 forward prefetch read failed after \(s.harvested) packets: \(err)", category: .engine) },
            onEndOfFile: { _ in store.noteHarvestReach(.prefetch, through: .greatestFiniteMagnitude) },
            onPacket: { s, pkt, timeBaseCache in
                let streamIdx = pkt.pointee.stream_index, isTarget = streamIndices.contains(streamIdx)
                guard isTarget || streamIdx == pacingIndex else { return .init(position: nil) }
                guard let tb = resolveTimeBase(streamIndex: streamIdx, cache: &timeBaseCache, lookup: { demuxer.stream(at: $0)?.pointee.time_base }) else {
                    if isTarget { store.notePrefetchDroppedPacket(streamIndex: streamIdx) }
                    s.timeBaseFailures += 1; SubtitlePrefetchTelemetry.recordTimeBaseFallback()
                    if s.timeBaseFailures == 1 {
                        EngineLog.emitLazy("[AetherEngine] #151 forward prefetch: no usable time base for stream \(streamIdx); packet dropped (logged once)", category: .engine)
                    }
                    return .init(position: nil)
                }
                if isTarget {
                    store.harvest(streamIndex: streamIdx, packet: pkt, timeBase: tb, assembleSplitDisplaySets: assemblyIndices.contains(streamIdx), writer: .prefetch)
                    s.harvested += 1
                }
                return .init(position: packetSeconds(pts: pkt.pointee.pts, dts: pkt.pointee.dts, timeBase: tb, preferDecodeOrder: !isTarget))
            },
            onPosition: { s, position in
                SubtitlePrefetchTelemetry.recordPacket(seconds: position, harvested: s.harvested)
                if position >= s.lastCoverageNoted + coverageNoteStepSeconds { store.noteHarvestProgress(.prefetch, through: position); s.lastCoverageNoted = position }
            },
            onParkStart: { s, position in
                SubtitlePrefetchTelemetry.recordPark(true)
                if position > s.lastCoverageNoted { store.noteHarvestProgress(.prefetch, through: position); s.lastCoverageNoted = position }
                guard s.landingReadOwed else { return false }; s.landingReadOwed = false; return true
            },
            onParkNotify: landingWindowRead,
            onParkEnd: { SubtitlePrefetchTelemetry.recordPark(false) }
        )
        return Outcome(exit: exit, harvested: state.harvested)
    }
}

enum SubtitleForwardPrefetchRole: Equatable, Sendable { case readAhead, landingWindow }
