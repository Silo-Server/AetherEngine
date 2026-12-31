import Foundation
import Darwin.Mach
import AVFoundation

extension AetherEngine {

    /// Presentation evidence from the active local video pipeline without waiting for a frame.
    public func hasRenderedVideoFrame() async -> Bool { await hasRenderedVideoFrame(readSoftwareMetrics: { await $0.loadRenderMetrics() }) }
    func hasRenderedVideoFrame(readSoftwareMetrics: @MainActor (SoftwarePlaybackHost) async -> SampleBufferRenderer.RenderMetrics?) async -> Bool {
        guard !Task.isCancelled else { return false }
        switch playbackBackend {
        case .native: return hasFirstFrameReadyForDisplay && nativeHost?.playerLayer.isReadyForDisplay == true
        case .software:
            guard let host = softwareHost else { return false }
            let gen = loadGeneration
            guard let m = await readSoftwareMetrics(host), !Task.isCancelled, loadGeneration == gen,
                  playbackBackend == .software, softwareHost === host else { return false }
            return m.total > m.dropped
        case .none, .audio, .aether: return false
        }
    }

    /// Triage opt-in: enables live large-block malloc + VM region census on 30 s memprobes and jump trigger.
    public nonisolated static func setLargeAllocationCensusEnabled(
        _ enabled: Bool, triggerThresholdMB: Int = 64, triggerPollHz: Double = 8, triggerCaptureCap: Int = 12
    ) {
        MallocBlockCensus.isEnabled = enabled; VMRegionCensus.isEnabled = enabled
        if enabled { MallocBlockCensus.startTriggerWatch(thresholdMB: triggerThresholdMB, pollHz: triggerPollHz, captureCap: triggerCaptureCap) }
        else { VMRegionCensus.clearBaseline(); MallocBlockCensus.stopTriggerWatch() }
    }

    private nonisolated static func sumBuffer(_ item: AVPlayerItem) -> (ahead: Double, behind: Double) {
        let now = item.currentTime().seconds
        var ahead = 0.0, behind = 0.0
        for v in item.loadedTimeRanges {
            let r = v.timeRangeValue, s = r.start.seconds, e = (r.start + r.duration).seconds
            if e > now { ahead += e - max(s, now) }; if s < now { behind += min(e, now) - s }
        }
        return (ahead, behind)
    }

    func avPlayerBufferAheadSeconds() async -> Double {
        guard let item = currentAVPlayer?.currentItem else { return 0 }
        return await AVFoundationOffMain.read(item, on: NativeAVPlayerHost.offMainReadQueue) { Self.sumBuffer($0).ahead }
    }

    func avPlayerLoadedRanges() async -> [(Double, Double)] {
        guard let item = currentAVPlayer?.currentItem else { return [] }
        return await AVFoundationOffMain.read(item, on: NativeAVPlayerHost.offMainReadQueue) {
            $0.loadedTimeRanges.map { let r = $0.timeRangeValue; return (r.start.seconds, (r.start + r.duration).seconds) }
        }
    }

    public struct NativeItemReading: Sendable { public let playhead: Double, loadedRangeCount: Int, status: Int }

    public func nativeItemReading() async -> NativeItemReading? {
        guard let item = currentAVPlayer?.currentItem else { return nil }
        return await AVFoundationOffMain.read(item, on: NativeAVPlayerHost.offMainReadQueue) {
            NativeItemReading(playhead: $0.currentTime().seconds, loadedRangeCount: $0.loadedTimeRanges.count, status: $0.status.rawValue)
        }
    }

    static let placementVerificationAttempts = 6, placementVerificationWaitSeconds = 30.0
    static let placementVerificationIntervalMS = 250, placementVerificationSlowIntervalMS = 1000, landingAxisWaitSeconds = 3.0

    func verifyAxisAtSeekLanding(session: HLSVideoEngine, landingItemSeconds: Double) {
        landingAxisTask?.cancel()
        landingAxisTask = Task { @MainActor [weak self, weak session] in
            var waited = 0.0
            while waited < Self.landingAxisWaitSeconds {
                try? await Task.sleep(for: .milliseconds(Self.placementVerificationIntervalMS))
                waited += Double(Self.placementVerificationIntervalMS) / 1000
                guard !Task.isCancelled, let self, let session else { return }
                let ranges = await self.avPlayerLoadedRanges()
                guard !Task.isCancelled else { return }
                if session.applyLandingAxisReading(landingItemSeconds: landingItemSeconds, ranges: ranges) { return }
            }
        }
    }

    func verifyPlacementAgainstLoadedRanges(session: HLSVideoEngine) {
        placementVerificationTask?.cancel()
        guard session.hasPlacementAwaitingMeasurement else { return }
        let seekLanding = nativeHost?.lastSeekItemSeconds
        placementVerificationTask = Task { @MainActor [weak self, weak session] in
            var samples = 0, lastRanges: [(Double, Double)] = [], waited = 0.0
            while waited < Self.placementVerificationWaitSeconds {
                let ms = (samples > 0 || waited < 2.0) ? Self.placementVerificationIntervalMS : Self.placementVerificationSlowIntervalMS
                waited += Double(ms) / 1000
                try? await Task.sleep(for: .milliseconds(ms))
                guard !Task.isCancelled, let self, let session else { return }
                let ranges = await self.avPlayerLoadedRanges()
                guard !Task.isCancelled, let pending = session.pendingPlacement else { return }
                lastRanges = ranges
                if let run = HLSVideoEngine.placementRunStart(ranges: ranges, predictedSeam: pending.seam, rawSeam: pending.rawSeam, seekLanding: seekLanding) {
                    session.reconcileAxisWithObservedPlacement(observedItemStart: run.start, itemClock: self.nativeClockSeconds, source: run.source); return
                }
                if case .some(false) = session.pendingPlacementDelivery { samples = Self.placementVerificationAttempts }
                else if case .some(true) = session.pendingPlacementDelivery { samples += 1 }
                if samples >= Self.placementVerificationAttempts { break }
            }
            guard !Task.isCancelled, let session, let pending = session.pendingPlacement else { return }
            session.resolveUnreadablePlacement(
                heldInBuffer: HLSVideoEngine.placementIsHeld(ranges: lastRanges, seam: pending.seam, seekLanding: seekLanding),
                answered: session.pendingPlacementDelivery != nil)
        }
    }

    private var shouldRunMemoryProbe: Bool {
        MallocBlockCensus.isEnabled || VMRegionCensus.isEnabled
            || EngineLog.hasHostHandler || EngineLog.isEnabled(category: .engine, level: .verbose)
    }

    /// Periodic 30 s memprobe/cpuprobe under `.engine`; skips XPC, Mach task_info, malloc_zone_statistics,
    /// and ThreadCPUSampler when no host log handler, verbose OSLog, or census is observing.
    func startMemoryProbe() {
        memoryProbeTask?.cancel()
        let memoryProbeQueue = DispatchQueue(label: "engine.memprobe.avfread", qos: .utility)
        let sessionStart = Date()
        HTTPDiscIOReader.resetLifetimeFetchedBytes()
        memoryProbeTask = Task { @MainActor [weak self] in
            var cpuSampler: ThreadCPUSampler?
            if self?.shouldRunMemoryProbe == true { let s = ThreadCPUSampler(); _ = s.sample(); cpuSampler = s }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                let censusActive = MallocBlockCensus.isEnabled || VMRegionCensus.isEnabled
                guard self.shouldRunMemoryProbe else { continue }
                if self.state == .paused && !self.isLive && !censusActive { continue }
                var cpuJustPrimed = false
                if cpuSampler == nil { let s = ThreadCPUSampler(); _ = s.sample(); cpuSampler = s; cpuJustPrimed = true }

                var ahead = 0.0, behind = 0.0
                if let item = self.currentAVPlayer?.currentItem {
                    (ahead, behind) = await AVFoundationOffMain.read(item, on: memoryProbeQueue) { Self.sumBuffer($0) }
                    if Task.isCancelled { return }
                }
                let elapsed = Int(Date().timeIntervalSince(sessionStart)), st = self.nativeVideoSession?.diagnosticStats()
                let discMB = HTTPDiscIOReader.lifetimeFetchedBytes >> 20
                let vmStr = Self.vmBreakdownMB().map { "vmInt=\($0.internalMB)MB vmExt=\($0.externalMB)MB vmCmp=\($0.compressedMB)MB vmIOS=\($0.iosurfaceMB)MB physFP=\($0.physFootprintMB)MB " } ?? ""
                let mallocStr = Self.mallocZoneSummary().map { "mallocBlocks=\($0.blocksInUse) mallocMB=\($0.sizeInUseMB) " } ?? ""
                let readerStr = Self.readerWindowFragment(
                    pump: self.pumpIOWindow, prefetch: self.subtitleForwardPrefetchDemuxer?.ioWindowDiagnostics,
                    pumpFetchedBytes: self.softwareHost?.demuxerBytesFetched ?? self.nativeVideoSession?.demuxerBytesFetched,
                    prefetchFetchedBytes: self.subtitleForwardPrefetchDemuxer?.avioBytesFetched)
                let swStr = Self.softwareReadAheadFragment(cushionSeconds: self.softwareHost?.displayCushionSeconds, metrics: await self.softwareHost?.loadRenderMetrics())

                EngineLog.emitLazy(
                    "[AetherEngine] memprobe t=\(elapsed)s rss=\(Self.residentMemoryMB())MB " + vmStr + mallocStr
                    + MallocBlockCensus.probeFragment() + (MallocBlockCensus.isEnabled ? "peakMB=\(MallocBlockCensus.peakSizeInUseMB) " : "")
                    + VMRegionCensus.probeFragment() + "avioFetchedMB=\((st?.avioBytesFetched ?? 0) >> 20) "
                    + (discMB > 0 ? "discFetchedMB=\(discMB) " : "")
                    + "cacheCount=\(st?.segmentCacheCount ?? 0) cacheMB=\((st?.segmentCacheBytes ?? 0) >> 20) "
                    + "segFilesMB=\((self.nativeVideoSession?.segmentFileBytesWritten ?? 0) >> 20) "
                    + (self.nativeVideoSession?.segmentMemoryBytes.map { "segMemMB=\($0 >> 20) " } ?? "")
                    + (SegmentCache.processMemoryAvailable().map { "availMB=\($0 >> 20) " } ?? "")
                    + "packetsWritten=\(st?.producerPacketsWritten ?? 0) audioFifo=\(st?.audioFifoSamples ?? 0) "
                    + "abFifoKB=\((st?.audioBridgeFifoBytes ?? 0) >> 10) abSwrKB=\((st?.audioBridgeSwrBytes ?? 0) >> 10) abTotKB=\((st?.audioBridgeTotalBytes ?? 0) >> 10) "
                    + "muxBytesMB=\((st?.muxerLifetimeFragmentBytes ?? 0) >> 20) muxCuts=\(st?.muxerFragmentCuts ?? 0) "
                    + "srvConns=\(st?.serverConnectionCount ?? 0) srvBytesMB=\((st?.serverLifetimeBytesSent ?? 0) >> 20) srvSfMB=\((st?.serverSendfileBytesSent ?? 0) >> 20) "
                    + "pktAlive=\(st?.packetsAlive ?? 0) pktTotal=\(st?.packetsTotalAllocs ?? 0) subCues=\(self.subtitleCues.count) "
                    + readerStr + SubtitlePrefetchTelemetry.probeFragment(playhead: self.sourceTime)
                    + "swFrames=\(self.softwareHostFramesEnqueued) " + swStr
                    + "audioTracks=\(self.audioTracks.count) subTracks=\(self.subtitleTracks.count) subActive=\(self.isSubtitleActive) "
                    + "avBufAhead=\(String(format: "%.1f", ahead))s avBufBehind=\(String(format: "%.1f", behind))s "
                    + "frameAhead=\(String(format: "%.2f", self.frameAhead))s prodShift=\(String(format: "%.2f", self.activeProducerShiftSeconds))s "
                    + "hostShift=\(String(format: "%.2f", self.playlistShiftSeconds))s seams=\(self.presentationAxis.seams.count)",
                    category: .engine)
                if !cpuJustPrimed, let cpu = cpuSampler?.sample() { EngineLog.emitLazy("[AetherEngine] cpuprobe t=\(elapsed)s " + cpu.logFragment(), category: .engine) }
                self.emitSubtitleResolutionStatements(reason: .tick)
            }
        }
    }

    func startLiveTelemetrySampler() { liveTelemetrySampler?.stop(); let s = LiveTelemetrySampler(engine: self); liveTelemetrySampler = s; s.start() }
    private nonisolated static func readTaskInfo<T>(_ flavor: Int32, _ info: inout T) -> Bool {
        var count = mach_msg_type_number_t(MemoryLayout<T>.size / MemoryLayout<integer_t>.size)
        return withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(flavor), $0, &count) }
        } == KERN_SUCCESS
    }
    static func residentMemoryMB() -> Int { var info = mach_task_basic_info(); return readTaskInfo(MACH_TASK_BASIC_INFO, &info) ? Int(info.resident_size >> 20) : 0 }
    static func vmBreakdownMB() -> (internalMB: Int, externalMB: Int, compressedMB: Int, iosurfaceMB: Int, physFootprintMB: Int)? {
        var info = task_vm_info_data_t()
        guard readTaskInfo(TASK_VM_INFO, &info) else { return nil }
        return (Int(info.internal >> 20), Int(info.external >> 20), Int(info.compressed >> 20), Int(info.device >> 20), Int(info.phys_footprint >> 20))
    }
    static func mallocZoneSummary() -> (blocksInUse: Int, sizeInUseMB: Int)? {
        var stats = malloc_statistics_t(); malloc_zone_statistics(nil, &stats)
        return (Int(stats.blocks_in_use), Int(stats.size_in_use >> 20))
    }

    nonisolated static func readerWindowFragment(
        pump: (windowBytes: Int, aheadBytes: Int, parked: Bool)?, prefetch: (windowBytes: Int, aheadBytes: Int, parked: Bool)?,
        pumpFetchedBytes: Int64? = nil, prefetchFetchedBytes: Int64? = nil
    ) -> String {
        func frag(_ p: String, _ w: (windowBytes: Int, aheadBytes: Int, parked: Bool)?, _ f: Int64?) -> String {
            guard let w else { return "" }
            return "\(p)WinMB=\(w.windowBytes >> 20) \(p)AheadMB=\(w.aheadBytes >> 20) \(p)Parked=\(w.parked ? 1 : 0) " + (f.map { "\(p)FetchedMB=\($0 >> 20) " } ?? "")
        }
        return frag("pump", pump, pumpFetchedBytes) + frag("pref", prefetch, prefetchFetchedBytes)
    }

    nonisolated static func softwareReadAheadFragment(cushionSeconds: Double?, metrics: SampleBufferRenderer.RenderMetrics?) -> String {
        var out = cushionSeconds.map { "swAhead=\(String(format: "%.2f", $0))s " } ?? ""
        if let m = metrics {
            out += "swDropped=\(m.dropped)/\(m.total) "
            if m.corrupted > 0 { out += "swCorrupt=\(m.corrupted) " }
            out += "swDelay=\(String(format: "%.2f", m.accumulatedDelay))s "
        }
        return out
    }

    func acceptSessionCacheStatus(_ status: SessionCacheStatus, token: UInt64) {
        guard token == sessionCacheStatusToken, status.cleanupResult != .notRun || nativeVideoSession != nil else { return }
        if diagnostics.sessionCacheStatus != status { diagnostics.sessionCacheStatus = status }
    }

    func refreshSessionCacheStatus() async {
        guard let session = nativeVideoSession else { return }
        let token = sessionCacheStatusToken, gen = loadGeneration
        let status = await BlockingWork.detached(priority: .utility) { session.sessionCacheStatus() }.value
        guard !Task.isCancelled, sessionCacheStatusToken == token, loadGeneration == gen, nativeVideoSession === session else { return }
        if diagnostics.sessionCacheStatus != status { diagnostics.sessionCacheStatus = status }
    }

    func applyLiveTelemetry(_ snapshot: LiveTelemetry) { diagnostics.liveTelemetry = snapshot }
    nonisolated static func pumpBytesFetched(software: Int64?, native: Int64?) -> Int64 { software ?? native ?? 0 }
    var demuxerBytesFetched: Int64 { Self.pumpBytesFetched(software: softwareHost?.demuxerBytesFetched, native: nativeVideoSession?.demuxerBytesFetched) }
    var playedMediaLedger: PlayedMediaLedger? { softwareHost?.playedMediaLedger ?? nativeVideoSession?.playedMediaLedger }
    var pumpIOWindow: (windowBytes: Int, aheadBytes: Int, parked: Bool)? { softwareHost?.ioWindowDiagnostics ?? nativeVideoSession?.demuxer?.ioWindowDiagnostics }
    var cachedBytes: Int64? { softwareHost?.cachedVODBytes ?? nativeVideoSession.map { Int64($0.segmentCacheTotalBytes) } }
    var softwarePacketCacheSnapshot: SoftwarePacketReadAhead.Snapshot? { softwareHost?.vodPacketCacheSnapshot }
    public var segmentCacheDiskBytes: Int64? { nativeVideoSession?.segmentCacheDiskBytes }
    public var softwareHostFramesEnqueued: Int { softwareHost?.framesEnqueued ?? 0 }
    var producerRestartCount: Int { nativeVideoSession?.producerRestartCount ?? 0 }
    var muxedBytesLifetime: Int64 { Int64(nativeVideoSession?.muxedBytesLifetime ?? 0) }
    var serverBytesSentLifetime: Int64 { Int64(nativeVideoSession?.serverLifetimeBytesSent ?? 0) }
    var serverRequestCount: Int { nativeVideoSession?.serverRequestCount ?? 0 }
    var audioBridgeLiveBytes: Int { nativeVideoSession?.audioBridgeLiveBytes ?? 0 }
    var objectAudioActivity: ObjectAudioActivity? { softwareHost?.objectAudioActivity ?? nativeVideoSession?.objectAudioActivity }
    var audioBridgeOutputBytesLifetime: Int64 { nativeVideoSession?.audioBridgeOutputBytesLifetime ?? 0 }
    var lastAVGapMs: Double { nativeVideoSession?.lastAVGapMs ?? 0 }
}
