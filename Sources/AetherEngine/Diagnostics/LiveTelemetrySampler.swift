import Foundation
import AVFoundation

/// Bounded O(1) ring buffer tracking sum and non-zero sample count over `capacity` values.
struct RollingWindow<T: AdditiveArithmetic> {
    private var buffer: [T], index = 0, filled = false
    private(set) var sum: T = .zero, activeCount = 0
    let capacity: Int
    var count: Int { filled ? capacity : index }

    init(capacity: Int, zero: T) { precondition(capacity > 0); self.capacity = capacity; self.buffer = Array(repeating: zero, count: capacity) }
    mutating func push(_ value: T) {
        if filled { let ev = buffer[index]; sum -= ev; if ev != .zero { activeCount -= 1 } }
        buffer[index] = value; sum += value; if value != .zero { activeCount += 1 }
        index += 1; if index == capacity { index = 0; filled = true }
    }
    mutating func reset() { for i in 0..<buffer.count { buffer[i] = .zero }; index = 0; filled = false; sum = .zero; activeCount = 0 }
}

/// Coalesced off-main snapshot of synchronous AVFoundation getters (#134).
struct NativeAVFReadings: Sendable {
    var droppedFrameCount: Int? = nil, networkThroughputMbps: Double? = nil, networkTransferredBytes: Int64? = nil
    var forwardBufferSeconds: Double? = nil, loadedRangeEndSeconds: Double? = nil, contiguousForwardBufferSeconds: Double? = nil
    var indicatedBitrate: Double = -1, indicatedAverageBitrate: Double = -1, currentTimeSeconds: Double = .nan
    var timeControlStatus: AVPlayer.TimeControlStatus = .paused, rate: Float = 0, reasonForWaitingToPlay: String? = nil
    var isPlaybackLikelyToKeepUp = false, isPlaybackBufferEmpty = false
}

/// Injectable software-host tick readings (#306).
struct SoftwareReadings: Sendable {
    var displayCushionSeconds: Double? = nil, readerWindowAheadBytes: Int? = nil
    var droppedFrameCount: Int? = nil, accumulatedFrameDelaySeconds: Double? = nil
}

/// Drives 1 Hz load-bearing playback control checks (`consumerContiguousBufferMirror`, `extractorYieldState`,
/// `evaluateEndOfMediaPark`, `refreshNativeBufferedPosition`, `tickKeyframeStillLadder`) and gated telemetry.
@MainActor
final class LiveTelemetrySampler {
    typealias NativeRead = @Sendable (AVPlayer, AVPlayerItem) -> NativeAVFReadings
    typealias SoftwareRead = @MainActor @Sendable (AetherEngine) async -> SoftwareReadings

    private weak var engine: AetherEngine?
    private var task: Task<Void, Never>?
    private let nativeRead: @Sendable (AVPlayer, AVPlayerItem, Bool, Bool) -> NativeAVFReadings
    private let softwareRead: @MainActor @Sendable (AetherEngine, Bool) async -> SoftwareReadings
    private let readQueue = DispatchQueue(label: "engine.telemetry.avfread", qos: .utility)
    private var byteWindow = RollingWindow<Int64>(capacity: 10, zero: 0)
    private var frameWindow = RollingWindow<Int>(capacity: 10, zero: 0)
    private var bridgeByteWindow = RollingWindow<Int64>(capacity: 10, zero: 0)
    private var lastDemuxerBytes: Int64 = 0, lastBridgeBytes: Int64 = 0, lastFramesEnqueued = 0
    private(set) var playedMeter = PlayedBitrateMeter()
    private var meterLedger: ObjectIdentifier?, lastTickTime: Date?
    private var lagLastClock: Double?, lagLastDroppedSum: Int?
    private var eomParkFrozenTicks = 0, eomParkLastPlayhead: Double?, didSynthesizeEomPark = false
    private static let eomParkFrozenEpsilonSeconds = 0.05
    private var pausedSettledTelemetry: Bool?, pausedSourceTime = Double.nan, pausedBufferedPosition = Double.nan

    init(engine: AetherEngine, nativeRead: NativeRead? = nil, softwareRead: SoftwareRead? = nil) {
        self.engine = engine
        if let nativeRead {
            self.nativeRead = { @Sendable p, i, _, _ in nativeRead(p, i) }
        } else {
            self.nativeRead = Self.batchReadNativeAVF
        }
        if let softwareRead {
            self.softwareRead = { @MainActor @Sendable e, _ in await softwareRead(e) }
        } else {
            self.softwareRead = Self.readSoftwareHost
        }
    }

    func start() {
        stop()
        byteWindow.reset(); frameWindow.reset(); bridgeByteWindow.reset()
        lastDemuxerBytes = engine?.demuxerBytesFetched ?? 0; lastBridgeBytes = engine?.audioBridgeOutputBytesLifetime ?? 0; lastFramesEnqueued = 0
        playedMeter = PlayedBitrateMeter(); meterLedger = nil; lastTickTime = nil; lagLastClock = nil; lagLastDroppedSum = nil
        eomParkFrozenTicks = 0; eomParkLastPlayhead = nil; didSynthesizeEomPark = false
        pausedSettledTelemetry = nil; pausedSourceTime = .nan; pausedBufferedPosition = .nan
        task = Task { @MainActor [weak self] in while !Task.isCancelled { await self?.tick(); try? await Task.sleep(for: .seconds(1)) } }
    }
    func stop() { task?.cancel(); task = nil }

    enum BitrateCounter: Equatable { case demuxer, declaredVariant }
    static func observedTransferMbps(windowBytes: Int64, activeSeconds: Int, samples: Int) -> Double? {
        samples >= 2 && activeSeconds > 0 && windowBytes > 0 ? Double(windowBytes) * 8.0 / Double(activeSeconds) / 1_000_000.0 : nil
    }
    nonisolated static func bitrateCounter(for route: VideoRoute) -> BitrateCounter { route == .remoteBypass ? .declaredVariant : .demuxer }
    nonisolated static func declaredBitrates(indicated: Double, indicatedAverage: Double) -> (instant: Double?, average: Double?) {
        let mbps: (Double) -> Double? = { $0.isFinite && $0 > 0 ? $0 / 1_000_000.0 : nil }
        let instant = mbps(indicated); return (instant, mbps(indicatedAverage) ?? instant)
    }
    nonisolated static func readsLoopbackPipeline(_ route: VideoRoute) -> Bool { route != .remoteBypass }
    nonisolated static func ledgerPlayhead(backend: PlaybackBackend, nativeClock: Double?, playlistShift: Double,
                                           softwareSourceClock: Double?) -> Double? {
        switch backend {
        case .native: return nativeClock.flatMap { $0.isFinite ? $0 + playlistShift : nil }
        case .software: return softwareSourceClock
        case .aether, .none, .audio: return nil
        }
    }
    nonisolated static func sessionTotal<T: BinaryInteger>(perEntry values: [T]) -> T? {
        var total: T = 0, any = false
        for v in values where v >= 0 { total += v; any = true }
        return any ? total : nil
    }
    nonisolated static func foldRetired<T: BinaryInteger>(_ current: T?, retired: T) -> T? {
        current.map { $0 + retired } ?? (retired > 0 ? retired : nil)
    }

    private func tick() async {
        guard let engine else { return }
        // Paused VOD steady state: keep paused buffer/still/yield checks live while skipping XPC & Mach traps once settled.
        let collectTelemetry = engine.diagnostics.isTelemetrySamplingEnabled
        let currentSource = engine.sourceTime
        if engine.state == .paused {
            if !engine.isLive, let settledTel = pausedSettledTelemetry, (!collectTelemetry || settledTel),
               pausedSourceTime.bitPattern == currentSource.bitPattern {
                let prevBuffered = pausedBufferedPosition
                engine.refreshNativeBufferedPosition()
                let settled = engine.playbackBackend != .native
                    || (prevBuffered.bitPattern == engine.bufferedPosition.bitPattern
                        && engine.extractorYieldState.snapshot().consecutiveHealthyTicks >= FrameExtractor.yieldHealthyTicksRequired)
                if settled {
                    if engine.playbackBackend == .software {
                        engine.extractorYieldState.recordSoftwareTick(ExtractorYieldState.softwareTickVerdict(
                            state: .paused, isLive: false, isRebuffering: engine.softwareHost?.isRebuffering ?? true,
                            displayCushionSeconds: nil, readerWindowAheadBytes: nil))
                    }
                    engine.tickKeyframeStillLadder(); return
                }
            }
        } else { pausedSettledTelemetry = nil; pausedSourceTime = .nan; pausedBufferedPosition = .nan }

        let lagDiagEnabled = EngineLog.isEnabled(category: .engine, level: .verbose)
        let route = engine.videoRoute, tickTime = Date()
        let wallSeconds = lastTickTime.map { tickTime.timeIntervalSince($0) } ?? 0
        lastTickTime = tickTime

        // Both now: a buffer that fills during the wait below would mark the bytes from before as a full buffer's.
        let fullWaitSeconds = engine.nativeVideoSession?.bufferFullWaitSeconds
        var demuxerBytes: Int64 = 0, transferMbps: Double?, observedTransferMbps: Double?, audioBridgeBitrateMbps: Double?
        if collectTelemetry || lagDiagEnabled {
            demuxerBytes = engine.demuxerBytesFetched
            byteWindow.push(max(0, demuxerBytes - lastDemuxerBytes)); lastDemuxerBytes = demuxerBytes
            transferMbps = byteWindow.count >= 2 ? Double(byteWindow.sum) * 8.0 / Double(byteWindow.count) / 1_000_000.0 : nil
            observedTransferMbps = Self.observedTransferMbps(windowBytes: byteWindow.sum, activeSeconds: byteWindow.activeCount, samples: byteWindow.count)
            if collectTelemetry {
                let b = engine.audioBridgeOutputBytesLifetime
                bridgeByteWindow.push(max(0, b - lastBridgeBytes)); lastBridgeBytes = b
                if b > 0, bridgeByteWindow.count >= 2 { audioBridgeBitrateMbps = Double(bridgeByteWindow.sum) * 8.0 / Double(bridgeByteWindow.count) / 1_000_000.0 }
            }
        }

        var observedFps: Double?, droppedFrameCount: Int?, networkThroughputMbps: Double?, networkTransferredBytes: Int64?
        var avSyncGapMs: Double?, forwardBufferSeconds: Double?, displayCushionSeconds: Double?, accumulatedFrameDelaySeconds: Double?
        var readerWindowAheadBytes = engine.pumpIOWindow?.aheadBytes, nativeReadings: NativeAVFReadings?

        switch engine.playbackBackend {
        case .native:
            if collectTelemetry { avSyncGapMs = Self.readsLoopbackPipeline(route) ? engine.lastAVGapMs : nil }
            if let player = engine.currentAVPlayer, let item = player.currentItem {
                let read = nativeRead
                var readings = await AVFoundationOffMain.read((player, item), on: readQueue) { read($0.0, $0.1, collectTelemetry, lagDiagEnabled) }
                guard !Task.isCancelled, engine.currentAVPlayer === player, player.currentItem === item else { return }
                if collectTelemetry {
                    engine.nativeHost?.recordItemCounters(ItemLogCounters(transferredBytes: readings.networkTransferredBytes, droppedFrames: readings.droppedFrameCount), item: item)
                    readings.networkTransferredBytes = Self.foldRetired(readings.networkTransferredBytes, retired: engine.nativeHost?.retiredItemTransferredBytes ?? 0)
                    readings.droppedFrameCount = Self.foldRetired(readings.droppedFrameCount, retired: engine.nativeHost?.retiredItemDroppedFrames ?? 0)
                    droppedFrameCount = readings.droppedFrameCount; networkThroughputMbps = readings.networkThroughputMbps; networkTransferredBytes = readings.networkTransferredBytes
                }
                nativeReadings = readings; forwardBufferSeconds = readings.forwardBufferSeconds
                engine.consumerContiguousBufferMirror.set(readings.contiguousForwardBufferSeconds)
            } else {
                if collectTelemetry {
                    droppedFrameCount = Self.foldRetired(nil, retired: engine.nativeHost?.retiredItemDroppedFrames ?? 0)
                    networkTransferredBytes = Self.foldRetired(nil, retired: engine.nativeHost?.retiredItemTransferredBytes ?? 0)
                }
                engine.consumerContiguousBufferMirror.set(nil)
            }
        case .software:
            if collectTelemetry {
                let frames = engine.softwareHostFramesEnqueued
                frameWindow.push(max(0, frames - lastFramesEnqueued)); lastFramesEnqueued = frames
                if frameWindow.count >= 2 { observedFps = Double(frameWindow.sum) / Double(frameWindow.count) }
            }
            let hostBefore = engine.softwareHost, sw = await softwareRead(engine, collectTelemetry)
            guard !Task.isCancelled, engine.playbackBackend == .software, engine.softwareHost === hostBefore else { return }
            displayCushionSeconds = sw.displayCushionSeconds; readerWindowAheadBytes = sw.readerWindowAheadBytes
            if collectTelemetry {
                droppedFrameCount = sw.droppedFrameCount; accumulatedFrameDelaySeconds = sw.accumulatedFrameDelaySeconds
                networkThroughputMbps = observedTransferMbps; networkTransferredBytes = demuxerBytes
            }
        case .aether, .none, .audio: break
        }

        // Control plane (always active).
        if engine.playbackBackend == .software {
            engine.extractorYieldState.recordSoftwareTick(ExtractorYieldState.softwareTickVerdict(
                state: engine.state, isLive: engine.isLive, isRebuffering: engine.softwareHost?.isRebuffering ?? true,
                displayCushionSeconds: displayCushionSeconds, readerWindowAheadBytes: readerWindowAheadBytes))
        } else { engine.extractorYieldState.setForwardBuffer(forwardBufferSeconds) }
        if let readings = nativeReadings {
            if lagDiagEnabled { emitLagDiag(engine: engine, readings: readings, netMbps: transferMbps) }
            if Self.readsLoopbackPipeline(route) { evaluateEndOfMediaPark(engine: engine, readings: readings) }
        }
        engine.refreshNativeBufferedPosition(); engine.tickKeyframeStillLadder()
        if engine.state == .paused { pausedSettledTelemetry = collectTelemetry; pausedSourceTime = currentSource; pausedBufferedPosition = engine.bufferedPosition }
        guard collectTelemetry else { return }

        // Telemetry plane (gated).
        var instantBitrateMbps: Double?, averageBitrateMbps: Double?
        if let ledger = engine.playedMediaLedger {
            let id = ObjectIdentifier(ledger)
            if meterLedger != id { meterLedger = id; playedMeter = PlayedBitrateMeter() }
            playedMeter.advance(to: Self.ledgerPlayhead(
                backend: engine.playbackBackend, nativeClock: nativeReadings?.currentTimeSeconds,
                playlistShift: engine.playlistShiftSeconds, softwareSourceClock: engine.softwareHost?.sourceClockSeconds),
                wallSeconds: wallSeconds, ledger: ledger)
            instantBitrateMbps = playedMeter.instantMbps; averageBitrateMbps = playedMeter.averageMbps
        }
        if Self.bitrateCounter(for: route) == .declaredVariant {
            let d = Self.declaredBitrates(indicated: nativeReadings?.indicatedBitrate ?? -1, indicatedAverage: nativeReadings?.indicatedAverageBitrate ?? -1)
            instantBitrateMbps = d.instant; averageBitrateMbps = d.average
        }
        let swCache = engine.softwarePacketCacheSnapshot, relay = engine.remoteHLSSubtitleProxy?.server.relay?.mediaTransferTotals
        engine.applyLiveTelemetry(LiveTelemetry(
            instantBitrateMbps: instantBitrateMbps, averageBitrateMbps: averageBitrateMbps, audioBridgeBitrateMbps: audioBridgeBitrateMbps,
            objectAudio: engine.objectAudioActivity, observedFps: observedFps, droppedFrameCount: droppedFrameCount,
            forwardBufferSeconds: forwardBufferSeconds, displayCushionSeconds: displayCushionSeconds,
            readerWindowAheadBytes: readerWindowAheadBytes, accumulatedFrameDelaySeconds: accumulatedFrameDelaySeconds,
            cachedBytes: engine.cachedBytes, softwareCacheSeekHits: swCache?.cacheSeekHits, softwareCacheSeekMisses: swCache?.cacheSeekMisses,
            softwareCacheSourceEpoch: swCache?.sourceEpoch, networkThroughputMbps: networkThroughputMbps,
            networkTransferredBytes: networkTransferredBytes, avSyncGapMs: avSyncGapMs, producerRestartCount: engine.producerRestartCount,
            muxedBytesLifetime: engine.muxedBytesLifetime, serverBytesSentLifetime: engine.serverBytesSentLifetime,
            serverRequestCount: engine.serverRequestCount, demuxerBytesFetched: demuxerBytes,
            relayMediaReceivedBytes: relay?.bytes, relayMediaReceivingMs: relay?.receivingMs,
            relayMediaSegmentBytes: relay?.segmentBytes, relayMediaSegmentReceivingMs: relay?.segmentReceivingMs,
            relayMediaSegmentCount: relay?.segmentCount, audioBridgeLiveBytes: engine.audioBridgeLiveBytes,
            rssMb: AetherEngine.residentMemoryMB(), bufferFullWaitSeconds: fullWaitSeconds,
            segmentFileBytesWritten: engine.nativeVideoSession?.segmentFileBytesWritten ?? 0,
            segmentMemoryBytes: engine.nativeVideoSession?.segmentMemoryBytes,
            availableMemoryBytes: SegmentCache.processMemoryAvailable().map(Int64.init)))
        await engine.refreshSessionCacheStatus()
    }

    private func emitLagDiag(engine: AetherEngine, readings: NativeAVFReadings, netMbps: Double?) {
        let clock = readings.currentTimeSeconds, dclk = (clock.isFinite && lagLastClock != nil) ? clock - lagLastClock! : nil
        if clock.isFinite { lagLastClock = clock }
        let dropped = readings.droppedFrameCount, dDrop = dropped.flatMap { t in lagLastDroppedSum.map { t - $0 } }
        lagLastDroppedSum = dropped
        let tcs = readings.timeControlStatus == .playing ? "playing" : readings.timeControlStatus == .waitingToPlayAtSpecifiedRate ? "waiting" : readings.timeControlStatus == .paused ? "paused" : "unknown"
        let ts = ProcessInfo.processInfo.thermalState
        let thermal = ts == .nominal ? "nominal" : ts == .fair ? "fair" : ts == .serious ? "serious" : ts == .critical ? "critical" : "unknown"
        let f2: (Double) -> String = { String(format: "%.2f", $0) }
        EngineLog.emitLazy(
            "[LagDiag] clk=\(clock.isFinite ? f2(clock) : "-") dclk=\(dclk.map(f2) ?? "-") tcs=\(tcs) rate=\(f2(Double(readings.rate))) "
            + "wait=\(readings.reasonForWaitingToPlay ?? "-") fwd=\(readings.forwardBufferSeconds.map { String(format: "%.1f", $0) } ?? "-") "
            + "keepUp=\(readings.isPlaybackLikelyToKeepUp ? "y" : "n") empty=\(readings.isPlaybackBufferEmpty ? "y" : "n") "
            + "drop=\(dropped.map(String.init) ?? "-")+\(dDrop.map(String.init) ?? "-") videoFrames=unavailable "
            + "stall=\(engine.nativeHost?.stallCount ?? 0) ready=\((engine.nativeHost?.playerLayer.isReadyForDisplay ?? false) ? "y" : "n") "
            + "thermal=\(thermal) net=\(netMbps.map { String(format: "%.1f", $0) } ?? "-") restarts=\(engine.producerRestartCount)",
            category: .engine, level: .verbose)
    }

    private func evaluateEndOfMediaPark(engine: AetherEngine, readings: NativeAVFReadings) {
        guard !didSynthesizeEomPark else { return }
        let playhead = readings.currentTimeSeconds
        guard playhead.isFinite else { eomParkFrozenTicks = 0; return }
        let waiting = readings.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let minStalls = readings.reasonForWaitingToPlay == AVPlayer.WaitingReason.toMinimizeStalls.rawValue
        let loadedEnd = readings.loadedRangeEndSeconds ?? playhead, parked = waiting && minStalls
        let judgedPlayhead = parked ? engine.nativeEndJudgeSeconds(raw: playhead) : playhead
        let judgedLoadedEnd = parked ? engine.nativeEndJudgeSeconds(raw: loadedEnd) : loadedEnd
        let qualifies = AetherEngine.endOfMediaParkTickQualifies(
            isLive: engine.isLive, duration: engine.duration, playhead: judgedPlayhead,
            loadedEnd: judgedLoadedEnd, waitingToPlay: waiting, minimizingStalls: minStalls)
        let frozen = eomParkLastPlayhead.map { abs(playhead - $0) < Self.eomParkFrozenEpsilonSeconds } ?? false
        eomParkLastPlayhead = playhead
        eomParkFrozenTicks = AetherEngine.endOfMediaParkFrozenTicks(previous: eomParkFrozenTicks, tickQualifies: qualifies, playheadFrozen: frozen)
        if AetherEngine.shouldSynthesizeEndOfMediaFromPark(frozenTicks: eomParkFrozenTicks) {
            didSynthesizeEomPark = true
            engine.synthesizeEndOfMediaFromTailPark(playhead: judgedPlayhead, loadedEnd: judgedLoadedEnd)
        }
    }

    @MainActor
    private static func readSoftwareHost(_ engine: AetherEngine, collectTelemetry: Bool) async -> SoftwareReadings {
        guard let host = engine.softwareHost else { return SoftwareReadings() }
        let metrics = collectTelemetry ? await host.loadRenderMetrics() : nil
        return SoftwareReadings(displayCushionSeconds: host.displayCushionSeconds, readerWindowAheadBytes: engine.pumpIOWindow?.aheadBytes,
                                droppedFrameCount: metrics?.dropped, accumulatedFrameDelaySeconds: metrics?.accumulatedDelay)
    }

    /// Single off-main XPC batch reading `loadedTimeRanges` once and skipping `accessLog()` / LagDiag getters when unused.
    private nonisolated static func batchReadNativeAVF(
        player: AVPlayer, item: AVPlayerItem, includeTelemetry: Bool, includeLagDiag: Bool
    ) -> NativeAVFReadings {
        var r = NativeAVFReadings()
        if includeTelemetry, let events = item.accessLog()?.events {
            if let last = events.last {
                let obs = last.observedBitrate
                r.networkThroughputMbps = obs.isFinite && obs > 0 ? obs / 1_000_000.0 : nil
                r.indicatedBitrate = last.indicatedBitrate; r.indicatedAverageBitrate = last.indicatedAverageBitrate
            }
            var bytes: Int64 = 0, hasB = false, dropped = 0, hasD = false
            for e in events {
                if e.numberOfBytesTransferred >= 0 { bytes += e.numberOfBytesTransferred; hasB = true }
                if e.numberOfDroppedVideoFrames >= 0 { dropped += e.numberOfDroppedVideoFrames; hasD = true }
            }
            r.networkTransferredBytes = hasB ? bytes : nil; r.droppedFrameCount = hasD ? dropped : nil
        }
        let now = player.currentTime().seconds; r.currentTimeSeconds = now
        let ranges = item.loadedTimeRanges
        if let last = ranges.last?.timeRangeValue {
            let end = CMTimeGetSeconds(CMTimeAdd(last.start, last.duration))
            if end.isFinite { r.loadedRangeEndSeconds = end; if now.isFinite { r.forwardBufferSeconds = max(0, end - now) } }
        }
        if now.isFinite {
            for v in ranges {
                let tr = v.timeRangeValue, s = tr.start.seconds, e = CMTimeGetSeconds(CMTimeAdd(tr.start, tr.duration))
                if s.isFinite, e.isFinite, s <= now, e > now { r.contiguousForwardBufferSeconds = e - now; break }
            }
        }
        r.timeControlStatus = player.timeControlStatus; r.reasonForWaitingToPlay = player.reasonForWaitingToPlay?.rawValue
        if includeLagDiag { r.rate = player.rate; r.isPlaybackLikelyToKeepUp = item.isPlaybackLikelyToKeepUp; r.isPlaybackBufferEmpty = item.isPlaybackBufferEmpty }
        return r
    }
}
