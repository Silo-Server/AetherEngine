import Foundation
import AVFoundation
import CoreMedia
import Combine
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// One-shot `requestMediaDataWhenReady(on:)` bridge that broadcasts an `NSCondition`
/// when an `AVSampleBufferVideoRenderer` or `AVSampleBufferAudioRenderer` becomes ready.
private final class RendererReadySignal: @unchecked Sendable {
    typealias ReadyRenderer = NSObject & AVQueuedSampleBufferRendering
    private struct WeakTargetBox: @unchecked Sendable { weak var value: ReadyRenderer? }

    private struct State {
        var wantArmed = false, pendingDispatch = false, armSeq: UInt64 = 0
        weak var desiredTarget: ReadyRenderer?
        var activeTarget: ReadyRenderer?
    }

    private let queue: DispatchQueue
    private let condition: NSCondition
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(label: String, condition: NSCondition) {
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
        self.condition = condition
    }

    deinit {
        let active: UncheckedSendable<ReadyRenderer>? = state.withLockUnchecked { s -> UncheckedSendable<ReadyRenderer>? in
            let current = s.activeTarget
            s.armSeq &+= 1; s.wantArmed = false; s.desiredTarget = nil; s.activeTarget = nil
            return current.map { UncheckedSendable($0) }
        }
        if let active { queue.async { active.value.stopRequestingMediaData() } }
    }

    func arm(_ renderer: ReadyRenderer) { setDesired(want: true, target: renderer) }
    func disarm() { setDesired(want: false, target: nil) }

    private func setDesired(want: Bool, target: ReadyRenderer?) {
        let shouldDispatch: Bool = state.withLockUnchecked { s -> Bool in
            if !want, !s.wantArmed, s.desiredTarget == nil, s.activeTarget == nil { return false }
            s.armSeq &+= 1; s.wantArmed = want; s.desiredTarget = target
            guard !s.pendingDispatch else { return false }
            s.pendingDispatch = true
            return true
        }
        if shouldDispatch { scheduleSync() }
    }

    private func scheduleSync() {
        queue.async { [weak self] in
            guard let self else { return }
            let action: (stop: ReadyRenderer?, start: (target: ReadyRenderer, seq: UInt64)?) = self.state.withLockUnchecked { s -> (stop: ReadyRenderer?, start: (target: ReadyRenderer, seq: UInt64)?) in
                s.pendingDispatch = false
                if s.wantArmed, let target = s.desiredTarget {
                    if s.activeTarget === target { return (nil, nil) }
                    let old = s.activeTarget; s.activeTarget = target
                    return (old, (target, s.armSeq))
                }
                let old = s.activeTarget; s.activeTarget = nil
                return (old, nil)
            }
            action.stop?.stopRequestingMediaData()
            guard let started = action.start else { return }
            let condition = self.condition, weakTarget = WeakTargetBox(value: started.target), startedSeq = started.seq
            started.target.requestMediaDataWhenReady(on: self.queue) { [weak self] in
                let fired = weakTarget.value
                fired?.stopRequestingMediaData()
                let rearm: Bool = self?.state.withLockUnchecked { s -> Bool in
                    if s.activeTarget === fired { s.activeTarget = nil }
                    if s.armSeq == startedSeq { s.wantArmed = false; s.desiredTarget = nil; return false }
                    guard s.wantArmed, s.desiredTarget != nil, !s.pendingDispatch else { return false }
                    s.pendingDispatch = true
                    return true
                } ?? false
                condition.lock(); condition.broadcast(); condition.unlock()
                if rearm { self?.scheduleSync() }
            }
        }
    }
}

/// Off-main immutable session snapshot + synchronization primitives shared by VOD and Live DVR loops.
private final class DemuxContext: @unchecked Sendable {
    weak var host: SoftwarePlaybackHost?
    let demuxer: Demuxer
    let readAhead: SoftwarePacketReadAhead?, directLiveSource: DirectLiveAudioReadAhead?
    let videoDecoder: any VideoDecodingPipeline, framePipeline: PipelinedFrameStage?
    let audioDecoder: (any SoftwareAudioProducing)?, audioOutput: AudioOutput?
    let renderer: SampleBufferRenderer, condition: NSCondition
    let videoReadySignal: RendererReadySignal, audioReadySignal: RendererReadySignal
    let initialClockTime: CMTime, diag: SWPlaybackDiagState, ring: PacketRingBuffer?
    let videoStreamIndex: Int32, audioStreamIndex: Int32
    let videoTimeBaseSeconds: Double, audioTimeBaseSeconds: Double
    let isLive: Bool, foldTimeline: Bool, felFrameRate: Double?, readGateBudget: SoftwareReadGateBudget
    let subtitleStreamIndices: Set<Int32>, splitDisplaySetSubtitleStreamIndices: Set<Int32>
    let subtitleTimeBases: [Int32: AVRational]
    let playedMedia: PlayedMediaLedger, keyframeLedger: SWKeyframeLedger, audioLookahead: AudioLookaheadState
    let markClockArmed: @Sendable () -> Void

    @MainActor
    init(host: SoftwarePlaybackHost, demuxer: Demuxer, readAhead: SoftwarePacketReadAhead?,
         directLiveSource: DirectLiveAudioReadAhead?, readGateBudget: SoftwareReadGateBudget) {
        self.host = host; self.demuxer = demuxer; self.readAhead = readAhead
        self.directLiveSource = directLiveSource; self.readGateBudget = readGateBudget
        self.videoDecoder = host.videoDecoder; self.framePipeline = host.framePipeline
        self.videoStreamIndex = host.videoStreamIndex; self.audioDecoder = host.audioDecoder
        self.audioOutput = host.audioOutput; self.audioStreamIndex = host.audioStreamIndex
        self.renderer = host.renderer; self.condition = host.demuxCondition
        self.videoReadySignal = host.videoReadySignal; self.audioReadySignal = host.audioReadySignal
        self.initialClockTime = host.initialClockTime; self.diag = host.demuxDiag
        self.ring = host.dvrRing; self.videoTimeBaseSeconds = host.videoTimeBaseSeconds
        self.audioTimeBaseSeconds = host.audioTimeBaseSeconds; self.isLive = host.isLive
        self.foldTimeline = SoftwarePlaybackHost.shouldFoldTimeline(isLive: host.isLive, sourceSeekable: demuxer.isSourceSeekable)
        self.felFrameRate = host.felFrameRate; self.subtitleStreamIndices = host.subtitleStreamIndices
        self.subtitleTimeBases = host.subtitleStreamTimeBases
        self.splitDisplaySetSubtitleStreamIndices = host.splitDisplaySetSubtitleStreamIndices
        self.playedMedia = host.playedMediaLedger; self.keyframeLedger = host.keyframeLedger
        self.audioLookahead = host.audioLookahead
        self.markClockArmed = host.makeClockArmCallback(audioOutput: host.audioOutput)
    }

    var stopRequested: Bool { host?.stopRequested ?? true }
    var clockArmed: Bool { host?.clockArmed ?? true }
    var seekGeneration: UInt64 { host?.seekGeneration ?? 0 }
    var seekWindowOpen: Bool { host?.seekWindowOpen ?? false }
    var backgroundAudioOnly: Bool { host?.backgroundAudioOnly ?? false }
    var sourceEnded: Bool { host?.sourceEnded ?? true }
    var liveHoldback: SoftwareLiveHoldback { host?.liveHoldback ?? .continuous }
    var liveSourcePlacesStart: Bool { host?.liveSourcePlacesStart ?? false }
    /// The ring stands in for the direct loop, which decodes no video in the background.
    var feedsSoundAloneInBackground: Bool { backgroundAudioOnly && liveSourcePlacesStart && (host?.dvrRingHoldsCushionOnly ?? false) }
    var newestSourcePts: Double { host?.newestLiveSourcePts ?? .nan }
    var audioTapSink: (@Sendable (CMSampleBuffer) -> Void)? { host?.audioTapSink }
    var subtitleTapSink: (@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational, Bool) -> Void)? { host?.subtitleTapSink }

    var loopsMayRun: Bool {
        host.map { PausedFirstFrame.loopsMayRun(isPlaying: $0.isPlaying, pausedBeforeFirstFrame: $0.pausedBeforeFirstFrame) } ?? false
    }
    var feederMayRun: Bool {
        guard let host else { return false }
        return !host.dvrRecoveryPending && !host.seekWindowOpen && loopsMayRun
    }
    var currentRate: Float {
        host.map { PausedFirstFrame.armingRate(lastRate: $0.lastRate, pausedBeforeFirstFrame: $0.pausedBeforeFirstFrame) } ?? 1.0
    }
    var hasMockVideoReadiness: Bool {
        #if DEBUG
        return renderer.readyForMoreMediaDataForTesting != nil
        #else
        return false
        #endif
    }

    func admitsRead(_ generation: UInt64) -> Bool { host?.admitsRead(generation: generation) ?? false }
    func setDecodeGeneration(_ generation: UInt64) { host?.decodeGeneration = generation }
    func noteDecodeGeneration() { host?.noteCurrentDecodeGeneration() }
    func noteEdge(_ pts: Double) { host?.noteLiveEdge(pts) }
    func onClockAnchored(_ zero: Double) { host?.clockSessionZero = zero; host?.onClockSessionZero?(zero) }

    func noteRebuffering(_ rebuffering: Bool) {
        Task { @MainActor [weak host] in
            guard let host else { return }
            host.publishRebuffering(rebuffering)
            if !rebuffering { host.publishRebufferProgressValue(nil) }
        }
    }
    func noteRebufferProgress(_ progress: RebufferProgress, flag: Bool?) {
        Task { @MainActor [weak host] in
            guard let host else { return }
            switch flag {
            case true?: host.publishRebufferProgressValue(progress); host.publishRebuffering(true)
            case false?:
                if host.isRebuffering { host.publishRebufferProgressValue(progress); host.publishRebuffering(false) }
                host.publishRebufferProgressValue(nil)
            case nil: if host.isRebuffering { host.publishRebufferProgressValue(progress) }
            }
        }
    }
    func applyRebufferAction(
        _ action: AudioLookaheadPolicy.ClockAction, rebuffering: inout Bool, progress: RebufferProgress,
        tracker: inout RebufferProgressTracker, audioOutput aOut: AudioOutput, vodGeneration: UInt64? = nil,
        pauseLog: () -> String, resumeLog: () -> String
    ) {
        // Play or a speed change can restart the clock before the hold has filled.
        let reassert = vodGeneration != nil && rebuffering && action == .none && aOut.isCommandedToRun
        if action == .pauseForRebuffer || reassert {
            if let vodGeneration {
                // A seek landing after the generation check must win the clock write.
                let revision = aOut.clockCommandRevision
                guard seekGeneration == vodGeneration else { return }
                #if DEBUG
                host?.beforeVODRebufferPauseForTesting?(reassert)
                #endif
                aOut.setRate(0, ifRevision: revision)
                guard seekGeneration == vodGeneration else { return } // Do not publish the old hold either.
            } else { aOut.pause() }
        }
        switch action {
        case .pauseForRebuffer:
            rebuffering = true; tracker.publish(progress, flag: true, via: self); EngineLog.emitLazy(pauseLog(), category: .swPlayback)
        case .resume:
            rebuffering = false; aOut.setRate(currentRate); tracker.publish(progress, flag: false, via: self); EngineLog.emitLazy(resumeLog(), category: .swPlayback)
        case .none:
            if rebuffering { tracker.publish(progress, via: self) }
        }
    }
    func armStuckClock(isPlaying: Bool, audioArmingStillPossible: Bool, anchor: (AudioOutput) -> Void) {
        guard let aOut = audioOutput,
              SWClockAnchorPolicy.shouldArmFromParkedVideo(
                clockArmed: clockArmed, isPlaying: isPlaying, rendererReadyForMoreData: renderer.isReadyForMoreMediaData,
                audioArmingStillPossible: audioArmingStillPossible) else { return }
        anchor(aOut)
    }
    func noteLiveResumeCatchUp(_ targetPts: Double, generation: UInt64) {
        Task { @MainActor [weak host] in
            guard let host, !host.stopRequested, host.seekGeneration == generation,
                  let target = host.liveSessionSeconds(forSource: targetPts) else { return }
            host.hostDelegate?.playbackHost(host, didRequestLiveResumeCatchUp: target)
        }
    }
    func onError(_ message: String, generation: UInt64, kind: PlaybackErrorKind? = nil) {
        let live = isLive
        Task { @MainActor [weak host] in
            guard let host, host.admitsRead(generation: generation) else { return }
            host.publishFailure(PlaybackErrorInfo(kind: live ? .liveSourceUnavailable : (kind ?? .softwarePipelineFailed), message: message))
        }
    }
    func onEnd(generation: UInt64) {
        let live = isLive
        Task { @MainActor [weak host] in
            guard let host, host.admitsRead(generation: generation) else { return }
            if SoftwarePlaybackHost.liveEndIsSeam(isLive: live, sourceEndedAtSeam: host.liveSourceEndedAtSeam?() ?? false) {
                EngineLog.emitLazy("[SWHost] live source ended at a changed fMP4 init section: asking the host to retune, not ending the session", category: .swPlayback)
                host.onLiveSourceSeam?(); return
            }
            host.demuxDiag.markSourceExhausted()
            if PausedFirstFrame.endOfMediaWaitsForPlay(transportPlaying: host.isPlaying, pausedByHost: host.pausedByHost) {
                host.pausedBeforeFirstFrame = false; host.heldEndOfMedia.hold(generation: generation)
                EngineLog.emitLazy("[SWHost] AE#1024 end of file under a pause: the session ends once play() runs the clock there", category: .swPlayback)
                return
            }
            host.finishAtEndOfMedia()
        }
    }
    /// Indefinite condition wait when paused/parked (0 Hz idle wakeups).
    func waitWhile(_ predicate: () -> Bool) {
        condition.lock(); while predicate() && !stopRequested { autoreleasepool { condition.wait() } }; condition.unlock()
    }
    /// Single timed or indefinite condition wait; re-checks `predicate` under the lock.
    func waitOnce(timeout: TimeInterval?, while predicate: () -> Bool) {
        condition.lock()
        if predicate() && !stopRequested {
            autoreleasepool { if let timeout { _ = condition.wait(until: Date(timeIntervalSinceNow: timeout)) } else { condition.wait() } }
        }
        condition.unlock()
    }
    /// Exact wall wait for FEL look-ahead gating when `isReadyForMoreMediaData == true`.
    func felLookaheadWaitSeconds(ptsSeconds: Double) -> TimeInterval? {
        guard clockArmed, let aOut = audioOutput else { return 0.01 }
        let clock = aOut.currentTimeSeconds, r = currentRate
        if r <= 0 { return aOut.prerollPending ? 0.05 : nil }
        guard let felRate = felFrameRate, felRate > 0, clock.isFinite, ptsSeconds.isFinite else { return 0.004 }
        let excess = ptsSeconds - clock - Double(SampleBufferRenderer.felVideoLookaheadFrames) / felRate
        return excess > 0 ? min(max(excess / Double(r), 0.004), 1.0 / felRate) : 0.008
    }
    /// Event-driven video gate wait: arms one-shot `requestMediaDataWhenReady` when layer is full,
    /// or computes exact FEL look-ahead delta; optionally caps wait by a DVR audio-pump or read-gate deadline.
    func waitForVideoGate(ptsSeconds: Double, maxWait: TimeInterval? = nil, stillBlocked: () -> Bool) {
        let timeout: TimeInterval?
        if !renderer.isReadyForMoreMediaData {
            if hasMockVideoReadiness { timeout = maxWait.map { min($0, 0.02) } ?? 0.02 }
            else {
                videoReadySignal.arm(renderer.videoRenderer)
                let cap: TimeInterval? = (audioOutput?.rate ?? 0) > 0 || !clockArmed || audioOutput?.prerollPending == true ? 0.25 : nil
                timeout = Self.minOptional(maxWait, cap)
            }
        } else { timeout = Self.minOptional(felLookaheadWaitSeconds(ptsSeconds: ptsSeconds), maxWait) }
        waitOnce(timeout: timeout, while: stillBlocked)
    }
    static func minOptional(_ a: TimeInterval?, _ b: TimeInterval?) -> TimeInterval? {
        switch (a, b) {
        case (let x?, let y?): return min(x, y)
        case (let x?, nil): return x
        case (nil, let y?): return y
        case (nil, nil): return nil
        }
    }
    func drainEndOfStream(audio: (any SoftwareAudioProducing)?) {
        videoDecoder.drainForEndOfStream(); videoDecoder.flush(); framePipeline?.settle(); audio?.flush(); renderer.drainReorderBuffer()
    }
}

private struct RebufferProgressTracker {
    private var last: RebufferProgress?
    mutating func publish(_ progress: RebufferProgress, flag: Bool? = nil, via ctx: DemuxContext) {
        if flag == nil, let last, !last.differsNoticeably(from: progress) { return }
        last = progress; ctx.noteRebufferProgress(progress, flag: flag)
    }
}

/// Software-decode playback host (FFmpeg/dav1d + optional VT hardware decode).
/// `AVSampleBufferRenderSynchronizer` is the master clock with display layer attached for A/V sync.
@MainActor
final class SoftwarePlaybackHost {

    // MARK: - Packet cache & timing policy

    nonisolated static func presentationReorderDepth(codecID: UInt32) -> Int? {
        switch codecID {
        case AV_CODEC_ID_H264.rawValue, AV_CODEC_ID_HEVC.rawValue, AV_CODEC_ID_VC1.rawValue: return 32
        case AV_CODEC_ID_WMV1.rawValue, AV_CODEC_ID_WMV2.rawValue, AV_CODEC_ID_AV1.rawValue, AV_CODEC_ID_VP9.rawValue: return 1
        default: return nil
        }
    }

    nonisolated static func audioPacketTiming(_ parameters: UnsafeMutablePointer<AVCodecParameters>) -> SoftwareAudioPacketTiming? {
        let p = parameters.pointee
        guard p.sample_rate > 0, p.sample_rate <= 768_000 else { return nil }
        let samples: Int32
        switch p.codec_id {
        case AV_CODEC_ID_AC3: samples = 1536
        case AV_CODEC_ID_MP1: samples = 384
        case AV_CODEC_ID_MP2: samples = 1152
        case AV_CODEC_ID_MP3: samples = p.sample_rate <= 24000 ? 576 : 1152
        case AV_CODEC_ID_AAC, AV_CODEC_ID_EAC3:
            guard p.frame_size > 1 else { return nil }
            samples = p.frame_size
        case AV_CODEC_ID_FLAC:
            guard let blockSize = flacFixedBlockSize(p) else { return nil }
            samples = blockSize
        case AV_CODEC_ID_WMAV1, AV_CODEC_ID_WMAV2:
            let flagOffset = p.codec_id == AV_CODEC_ID_WMAV1 ? 2 : 4
            guard p.sample_rate <= 50_000, p.ch_layout.nb_channels > 0, p.ch_layout.nb_channels <= 2,
                  p.block_align > 0, Int(p.extradata_size) >= flagOffset + 2, let data = p.extradata else { return nil }
            guard (UInt16(data[flagOffset]) | (UInt16(data[flagOffset + 1]) << 8)) & 2 == 0 else { return nil }
            samples = p.sample_rate <= 16_000 ? 512
                : (p.sample_rate <= 22_050 || (p.codec_id == AV_CODEC_ID_WMAV1 && p.sample_rate <= 32_000) ? 1024 : 2048)
            return .init(sampleRate: p.sample_rate, layout: .fixed(samples: samples, packetBytes: Int(p.block_align)))
        default:
            let bits = av_get_exact_bits_per_sample(p.codec_id)
            guard bits > 0, bits % 8 == 0, p.ch_layout.nb_channels > 0, p.ch_layout.nb_channels <= 64 else { return nil }
            return .init(sampleRate: p.sample_rate, layout: .pcm(bytesPerSampleFrame: Int(bits / 8) * Int(p.ch_layout.nb_channels)))
        }
        return .init(sampleRate: p.sample_rate, layout: .fixed(samples: samples, packetBytes: nil))
    }

    nonisolated static func flacFixedBlockSize(_ p: AVCodecParameters) -> Int32? {
        guard let data = p.extradata, p.extradata_size >= 34 else { return nil }
        let start: Int
        if data[0] == 0x66, data[1] == 0x4C, data[2] == 0x61, data[3] == 0x43 {
            guard p.extradata_size >= 42, data[4] & 0x7F == 0 else { return nil }
            start = 8
        } else { start = 0 }
        let minBlock = Int32(data[start]) << 8 | Int32(data[start + 1])
        let maxBlock = Int32(data[start + 2]) << 8 | Int32(data[start + 3])
        return minBlock == maxBlock && minBlock >= 16 ? minBlock : nil
    }

    nonisolated static let memoryPacketStoreBounds = (forwardBytes: 96 << 20, historyBytes: 128 << 20)
    /// Measured on Apple TV 4K (A12): purgeable memory store cut 150 s 4K soak drops from 22-42 to 0-3 (~655 MB peak vs ~580 MB).
    nonisolated static let memoryPacketStoreBudget: (forwardBytes: Int, historyBytes: Int)? = {
        #if os(tvOS)
        return memoryPacketStoreBounds
        #else
        return nil
        #endif
    }()

    nonisolated static func packetCacheBudgetBytes(requestedBytes: Int?, availableBytes: Int64?, capRelaxed: Bool) -> Int {
        let budget = HLSVideoEngine.resolveSessionCacheBudget(
            requestedBytes: requestedBytes, volumeAvailableBytes: availableBytes, capRelaxed: capRelaxed)
        return min(budget.volumeSafetyLimitBytes, budget.baseEffectiveBytes > 0 ? budget.baseEffectiveBytes : 32 << 20)
    }

    nonisolated static func makePacketStore(
        storage: SoftwarePacketCacheStorage, forwardSegments: Int?, requestedBytes: Int? = nil,
        directory: URL = SoftwarePacketDiskFIFO.defaultParentDirectory, claims: RetentionClaims = .shared
    ) throws -> (any SoftwarePacketStore, Int, RetentionClaims.Claim?)? {
        let memoryBudget: (forwardBytes: Int, historyBytes: Int)?
        switch storage {
        case .automatic: memoryBudget = memoryPacketStoreBudget
        case .disk: memoryBudget = nil
        case .memory: memoryBudget = memoryPacketStoreBounds
        }
        let segments = HLSVideoEngine.clampedForwardWindow(forwardSegments)
        if let memory = memoryBudget {
            EngineLog.emitLazy("[SWHost] packet cache in memory: forward \(memory.forwardBytes >> 20) MB, history \(memory.historyBytes >> 20) MB", category: .swPlayback)
            return (SoftwarePacketMemoryFIFO(historyCapBytes: memory.historyBytes), memory.forwardBytes, nil)
        }
        let temp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let available = (try? temp.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        let capRelaxed = HLSVideoEngine.retentionCapRelaxed(forwardWindowSegments: segments)
        let diskClaim = claims.claim(volumeAvailableBytes: available) {
            packetCacheBudgetBytes(requestedBytes: requestedBytes, availableBytes: $0, capRelaxed: capRelaxed)
        }
        guard diskClaim.bytes > 0 else { return nil }
        return (try SoftwarePacketDiskFIFO(chunkTargetBytes: min(4 << 20, max(8, diskClaim.bytes)), parentDirectory: directory), diskClaim.bytes, diskClaim)
    }

    // MARK: - Delegate & published state

    /// Direct MainActor callback surface (additive alongside internal `@Published` mirrors until Wave 3b/4).
    weak var hostDelegate: (any PlaybackHostDelegate)?

    private let framesEnqueuedLock = OSAllocatedUnfairLock<Int>(initialState: 0)
    nonisolated var framesEnqueued: Int { framesEnqueuedLock.withLock { $0 } }
    nonisolated private func bumpFramesEnqueued() -> Int {
        framesEnqueuedLock.withLock { count -> Int in let prev = count; count &+= 1; return prev }
    }

    var ioWindowDiagnostics: (windowBytes: Int, aheadBytes: Int, parked: Bool)? { demuxer?.ioWindowDiagnostics }
    var demuxerBytesFetched: Int64? { demuxer?.avioBytesFetched }
    nonisolated let playedMediaLedger = PlayedMediaLedger()

    private(set) var isReady: Bool = false
    private(set) var currentTime: Double = 0
    private(set) var sourceClockSeconds: Double = 0
    private(set) var isRebuffering: Bool = false
    private(set) var rebufferProgress: RebufferProgress?
    private(set) var duration: Double = 0
    @Published private(set) var rate: Float = 0
    @Published private(set) var failure: PlaybackErrorInfo?
    private(set) var didReachEnd: Bool = false
    @Published private(set) var isVideoReadyForDisplay: Bool = false
    private(set) var videoDisplaySize: CGSize?
    private(set) var residentRanges: [ClosedRange<Double>] = []
    private var lastPublishedBufferedPosition: Double = .nan

    private func publishReady(_ value: Bool) {
        guard isReady != value else { return }; isReady = value; hostDelegate?.playbackHost(self, didChangeReady: value)
    }
    private func publishDuration(_ value: Double) {
        guard duration != value else { return }; duration = value; hostDelegate?.playbackHost(self, didUpdateDuration: value)
    }
    fileprivate func publishFailure(_ info: PlaybackErrorInfo) {
        failure = info; hostDelegate?.playbackHost(self, didFailWith: info); updateTimeTimer()
    }
    private func publishDidReachEnd() {
        guard !didReachEnd else { return }; didReachEnd = true; hostDelegate?.playbackHostDidReachEnd(self)
    }
    fileprivate func publishRebuffering(_ value: Bool) {
        guard isRebuffering != value else { return }; isRebuffering = value; hostDelegate?.playbackHost(self, didChangeRebuffering: value)
    }
    fileprivate func publishRebufferProgressValue(_ value: RebufferProgress?) {
        guard rebufferProgress != value else { return }; rebufferProgress = value; hostDelegate?.playbackHost(self, didUpdateRebufferProgress: value)
    }
    private func publishResidentRanges(_ ranges: [ClosedRange<Double>]) {
        guard residentRanges != ranges else { return }; residentRanges = ranges; hostDelegate?.playbackHost(self, didUpdateResidentRanges: ranges)
    }
    private func publishClock(current: Double, source: Double) {
        let sourceChanged = sourceClockSeconds != source
        if sourceChanged { sourceClockSeconds = source }
        let buffered = SoftwareBufferFrontier.bufferedPosition(
            currentTime: current, liveFrontier: bufferedSessionTime,
            cushion: displayCushionSeconds, cachedVODFrontier: cachedVODSessionTime)
        guard currentTime != current || sourceChanged || lastPublishedBufferedPosition != buffered else { return }
        currentTime = current
        lastPublishedBufferedPosition = buffered
        hostDelegate?.playbackHost(self, didUpdateClock: current, renderedTime: source, bufferedPosition: buffered)
    }

    // MARK: - Options, callbacks & components

    var elType: String? = nil
    var dolbyVisionHandling: DolbyVisionHandling = .automatic
    var preferDualLayerDolbyVision = false
    var upscalePlan: UpscalePlan?
    var upscaleSizePolicy: UpscaleSizePolicy?
    private(set) var frameUpscaler: AnyObject?
    var videoProcessingPlan: VideoProcessingPlan?
    private(set) var frameToneMapper: AnyObject?
    fileprivate(set) var framePipeline: PipelinedFrameStage?
    func settleFramePipeline() { framePipeline?.settle() }
    var configuredDVProfile: Int?

    private var readyForDisplayObserver: NSObjectProtocol?
    nonisolated(unsafe) var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    nonisolated(unsafe) var stripsHDR10Plus = false
    nonisolated(unsafe) var onClockSessionZero: (@Sendable (Double) -> Void)?
    nonisolated(unsafe) var onClockHoldTransition: (@Sendable (AudioOutput.PrerollTransition) -> Void)?
    nonisolated(unsafe) var onDecodedVideoFormat: (@Sendable (DecodedVideoFormat) -> Void)?
    nonisolated(unsafe) var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?
    nonisolated(unsafe) var audioTapSink: (@Sendable (CMSampleBuffer) -> Void)?
    nonisolated(unsafe) var subtitleTapSink: (@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational, Bool) -> Void)?
    nonisolated(unsafe) var subtitleHeaderEventSink: (@Sendable ([TrackInfo]) -> Void)?
    private(set) var subtitleStreamIndices: Set<Int32> = []
    private(set) var subtitleStreamTimeBases: [Int32: AVRational] = [:]
    private(set) var splitDisplaySetSubtitleStreamIndices: Set<Int32> = []
    var teletextPageForSubtitleTap: Int? = nil
    var deinterlaceConfig = DeinterlaceConfig()
    var prefersVideoToolbox = false

    var displayLayer: AVSampleBufferDisplayLayer { renderer.displayLayer }
    var usesHardwareVideoDecoder: Bool { videoDecoder is HardwareVideoDecoder || decodesDualLayer }

    func displayedFrame() -> CVPixelBuffer? {
        if #available(visionOS 1.1, *), let shown = renderer.displayLayer.sampleBufferRenderer.displayedPixelBuffer() { return shown }
        return renderer.lastEnqueuedFrame
    }
    func updateSubtitleCompositor(cues: [SubtitleCue], enabled: Bool, delaySeconds: Double) {
        renderer.subtitleCompositor.update(cues: cues, enabled: enabled, delaySeconds: delaySeconds)
    }

    fileprivate let renderer: SampleBufferRenderer
    fileprivate var videoDecoder: any VideoDecodingPipeline
    fileprivate var audioDecoder: (any SoftwareAudioProducing)?
    var objectAudioActivity: ObjectAudioActivity? { audioDecoder?.objectAudioActivity }
    private(set) var audioRoute: SoftwareAtmosRoute = .pcm
    private(set) var audioRouteTakesAtmosActivator = false
    var objectAudioRendering: ObjectAudioRendering = .off
    var rendersDTSXObjectAudio = true
    var audioShaping = AudioShaping()
    var audioBridgeMode: AudioBridgeMode = .surroundCompat
    private(set) var audioShapingApplied = false
    fileprivate var audioOutput: AudioOutput?
    private struct WeakAudioOutput { weak var value: AudioOutput? }
    private let prerollOutput = OSAllocatedUnfairLock(uncheckedState: WeakAudioOutput())
    private var demuxer: Demuxer?
    private(set) var openedSourceIsSeekable = false
    private var growingReader: TimeSeekableIOReader?
    private(set) var presentedVideoFormat: VideoFormat = .sdr
    fileprivate var felFrameRate: Double?

    nonisolated static func decoderAttachesAV1DolbyVisionRPU(
        _ decoder: any VideoDecodingPipeline, stream: UnsafeMutablePointer<AVStream>
    ) -> Bool {
        guard AV1DolbyVisionRPU.attachEnabled else { return false }
        switch decoder {
        case is HardwareVideoDecoder: return HardwareVideoDecoder.decodesAV1DolbyVision(stream: stream)
        case is SoftwareVideoDecoder: return AV1DolbyVisionRPU.carriesProfile10_1(stream: stream)
        default: return false
        }
    }

    private var vodPacketReadAhead: SoftwarePacketReadAhead?
    private var directLiveReadAhead: DirectLiveAudioReadAhead?
    private var retentionClaims: [RetentionClaims.Claim] = []
    private let residentRangePublication = SoftwareResidentRangePublication()

    var cachedVODSessionTime: Double? { vodPacketReadAhead?.snapshot.frontier.map { max(0, $0 - max(0, clockSessionZero)) } }
    var cachedVODBytes: Int64? { vodPacketReadAhead.map { Int64($0.snapshot.residentBytes) } }
    var vodPacketCacheSnapshot: SoftwarePacketReadAhead.Snapshot? { vodPacketReadAhead?.snapshot }

    func sourceSeconds(forSession seconds: Double) -> Double {
        guard isLive else { return SWClockAnchorPolicy.sourceSeconds(forSession: seconds, sessionZeroSeconds: clockSessionZero) }
        return liveEdge.withLock { ($0.sessionStartPts.isFinite ? $0.sessionStartPts : 0) + seconds }
    }

    func liveSessionSeconds(forSource pts: Double) -> Double? {
        guard isLive, pts.isFinite else { return nil }
        return liveEdge.withLock { s -> Double? in s.sessionStartPts.isFinite ? max(0, pts - s.sessionStartPts) : nil }
    }

    // MARK: - Queues, locks & feeder/seek state

    private let demuxQueue = DispatchQueue(label: "engine.sw.demux", qos: .userInitiated)
    private let seekQueue = DispatchQueue(label: "engine.sw.seek", qos: .userInitiated)
    private let feedQueue = DispatchQueue(label: "engine.sw.feed", qos: .userInitiated)
    static let seekBudgetSeconds: TimeInterval = 30.0
    private var seekInFlight = false
    private var inFlightSeekResumeIntent = false
    var seekLandsPlaying: Bool { inFlightSeekResumeIntent }

    private struct ControlFlags: Sendable {
        var isPlaying = false, stopRequested = false, lastRate: Float = 1.0
        var backgroundAudioOnly = false, pausedFrameGate = PausedFrameGate()
    }
    private let flags = OSAllocatedUnfairLock(initialState: ControlFlags())

    private struct FeedState: Sendable {
        var cursor = 0, sourceEnded = false, dvrRecoveryTicket: UUID? = nil
        var clockArmed = false, clockSessionZero: Double = 0
        var seekGeneration: UInt64 = 0, settledSeekGeneration: UInt64 = 0, decodeGeneration: UInt64 = 0
    }
    private let feedState = OSAllocatedUnfairLock(initialState: FeedState())

    private struct LiveEdgeState: Sendable {
        var sessionStartPts = Double.nan, newestSourcePts = Double.nan, joinPolicy = SoftwareLiveJoinPolicy()
        /// By audio stream: `newestSourcePts` when its last packet came.
        var newestAtLastSound: [Int32: Double] = [:]
    }
    private let liveEdge = OSAllocatedUnfairLock(initialState: LiveEdgeState())

    fileprivate let demuxCondition = NSCondition()
    fileprivate let videoReadySignal: RendererReadySignal
    fileprivate let audioReadySignal: RendererReadySignal
    fileprivate let audioLookahead = AudioLookaheadState()

    nonisolated private func signalDemux() { demuxCondition.lock(); demuxCondition.broadcast(); demuxCondition.unlock() }

    nonisolated fileprivate var pausedBeforeFirstFrame: Bool {
        get { flags.withLock { $0.pausedFrameGate.isPending } }
        set {
            let gen = seekGeneration
            flags.withLock { if newValue { $0.pausedFrameGate.arm(generation: gen) } else { $0.pausedFrameGate.cancel() } }
            signalDemux()
        }
    }
    nonisolated private func takePausedBeforeFirstFrame(generation: UInt64, pts: Double) -> Bool {
        let taken = flags.withLock { $0.pausedFrameGate.consume(generation: generation, pts: pts) }
        if taken { signalDemux() }
        return taken
    }
    private func armPausedSeekFrame(generation: UInt64, minimumPTS: Double) {
        flags.withLock { $0.pausedFrameGate.arm(generation: generation, minimumPTS: minimumPTS) }; signalDemux()
    }
    nonisolated fileprivate var lastRate: Float { get { flags.withLock { $0.lastRate } } set { flags.withLock { $0.lastRate = newValue } } }
    nonisolated var isPlaying: Bool { get { flags.withLock { $0.isPlaying } } set { flags.withLock { $0.isPlaying = newValue }; signalDemux() } }
    nonisolated var stopRequested: Bool { get { flags.withLock { $0.stopRequested } } set { flags.withLock { $0.stopRequested = newValue }; signalDemux() } }
    nonisolated var backgroundAudioOnly: Bool { get { flags.withLock { $0.backgroundAudioOnly } } set { flags.withLock { $0.backgroundAudioOnly = newValue }; signalDemux() } }

    nonisolated fileprivate func readFeedCursor() -> Int { feedState.withLock { $0.cursor } }
    nonisolated fileprivate func advanceFeedCursor(from old: Int) { feedState.withLock { if $0.cursor == old { $0.cursor = old + 1 } } }
    nonisolated private func setFeedCursor(_ value: Int) { feedState.withLock { $0.cursor = value }; audioLookahead.reset(to: value); signalDemux() }
    nonisolated fileprivate func placeFeedCursor(_ value: Int, ifGeneration generation: UInt64) -> Bool {
        let placed: Bool = feedState.withLock { s -> Bool in guard s.seekGeneration == generation else { return false }; s.cursor = value; return true }
        guard placed else { return false }
        audioLookahead.reset(to: value); signalDemux()
        return true
    }
    nonisolated fileprivate var dvrRecoveryPending: Bool { feedState.withLock { $0.dvrRecoveryTicket != nil } }
    nonisolated fileprivate var sourceEnded: Bool { get { feedState.withLock { $0.sourceEnded } } set { feedState.withLock { $0.sourceEnded = newValue }; signalDemux() } }
    nonisolated fileprivate var clockArmed: Bool { get { feedState.withLock { $0.clockArmed } } set { feedState.withLock { $0.clockArmed = newValue } } }
    nonisolated fileprivate var clockSessionZero: Double { get { feedState.withLock { $0.clockSessionZero } } set { feedState.withLock { $0.clockSessionZero = newValue } } }
    nonisolated fileprivate var seekGeneration: UInt64 { feedState.withLock { $0.seekGeneration } }
    nonisolated private func bumpSeekGeneration() { feedState.withLock { $0.seekGeneration &+= 1 }; signalDemux() }
    nonisolated var seekWindowOpen: Bool { feedState.withLock { SeekWindow.isOpen(requested: $0.seekGeneration, settled: $0.settledSeekGeneration) } }
    nonisolated fileprivate func admitsRead(generation: UInt64) -> Bool {
        let (req, settled) = feedState.withLock { ($0.seekGeneration, $0.settledSeekGeneration) }
        return SoftwareReadAdmission.admits(readGeneration: generation, requestedGeneration: req, settledGeneration: settled, stopRequested: stopRequested)
    }
    nonisolated private func noteSeekSettled(_ generation: UInt64) {
        feedState.withLock { if SeekWindow.closes(settling: generation, live: $0.seekGeneration) { $0.settledSeekGeneration = generation } }
        signalDemux()
    }
    nonisolated fileprivate var decodeGeneration: UInt64 { get { feedState.withLock { $0.decodeGeneration } } set { feedState.withLock { $0.decodeGeneration = newValue } } }
    nonisolated fileprivate func noteCurrentDecodeGeneration() { feedState.withLock { $0.decodeGeneration = $0.seekGeneration } }
    nonisolated private func resetFeederState() {
        feedState.withLock { $0.cursor = 0; $0.sourceEnded = false; $0.dvrRecoveryTicket = nil; $0.clockArmed = false; $0.clockSessionZero = 0 }
        audioLookahead.reset(to: 0)
    }

    nonisolated fileprivate func recoverEvictedFeedCursor(from old: Int, ring: PacketRingBuffer) {
        let ticket = UUID()
        let generation: UInt64? = feedState.withLock { s -> UInt64? in
            guard s.cursor == old, s.dvrRecoveryTicket == nil, s.seekGeneration == s.settledSeekGeneration else { return nil }
            s.dvrRecoveryTicket = ticket
            return s.seekGeneration
        }
        guard let generation else { return }
        Task { @MainActor [weak self] in
            let target: Double? = { () -> Double? in
                guard let self, !self.stopRequested, self.dvrRing === ring, self.seekGeneration == generation,
                      self.readFeedCursor() == old, old < ring.seqBounds.first,
                      PausedFirstFrame.loopsMayRun(isPlaying: self.isPlaying, pausedBeforeFirstFrame: self.pausedBeforeFirstFrame) else { return nil }
                return self.ringFloorSessionSeconds
            }()
            if let target {
                EngineLog.emitLazy("[SWHost] DVR eviction recovery: cursor=\(old) targetSession=\(target)", category: .swPlayback)
                await self?.seek(to: target)
            }
            self?.finishDVREvictionRecovery(ticket: ticket)
        }
    }

    nonisolated private func finishDVREvictionRecovery(ticket: UUID) {
        feedState.withLock { if $0.dvrRecoveryTicket == ticket { $0.dvrRecoveryTicket = nil } }
        signalDemux()
    }

    fileprivate var heldEndOfMedia = HeldEndOfMedia()
    fileprivate var videoStreamIndex: Int32 = -1
    private(set) var audioStreamIndex: Int32 = -1
    private(set) var audioDelaySeconds: Double = 0
    private(set) var audioDelivery: AudioDelivery = .none
    fileprivate var videoTimeBaseSeconds: Double = 0
    fileprivate var audioTimeBaseSeconds: Double = 0
    private var snapsSeeksToKeyframes = false
    private var snapKeyframeSeconds: [Double] = []
    fileprivate var initialClockTime: CMTime = .zero
    fileprivate var pausedByHost = false
    private var didParkClockAtEnd = false
    private var demuxLoopStarted = false

    // MARK: - Live / DVR & live audio switch (AE#1100)

    private var stillExtractorSlot = OneShotSlot<SoftwareStillExtractor>()
    private let stillQueue = DispatchQueue(label: "engine.sw.still", qos: .userInitiated)
    private let stillRequests = StillRequestCounter()

    final class StillRequestCounter: @unchecked Sendable {
        private let value = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        func next() -> UInt64 { value.withLock { v -> UInt64 in v &+= 1; return v } }
        var latest: UInt64 { value.withLock { $0 } }
    }

    nonisolated(unsafe) fileprivate var dvrRing: PacketRingBuffer?
    private var liveAudioSelection: LiveAudioSelection?
    private var liveAlternateAudioStreams: [Int32: Double] = [:]
    private var liveReferenceAudioStreamIndex: Int32 = -1
    nonisolated(unsafe) fileprivate var dvrRingHoldsCushionOnly = false
    private let recordingSinkBox = OSAllocatedUnfairLock(uncheckedState: (nil as LiveRecordingSink?))
    fileprivate var isLive = false

    nonisolated(unsafe) var liveDeliveryUnit: (@Sendable () -> Double?)?
    nonisolated(unsafe) var liveSourceEndedAtSeam: (@Sendable () -> Bool)?
    var onLiveSourceSeam: (() -> Void)?
    nonisolated(unsafe) var liveEdgeCushionSeconds: Double?
    nonisolated(unsafe) var liveSourcePlacesStart = false
    nonisolated var liveHoldback: SoftwareLiveHoldback {
        SoftwareLiveHoldback(deliveryUnitSeconds: liveDeliveryUnit?(), edgeCushionSeconds: liveEdgeCushionSeconds)
    }

    var displayCushionSeconds: Double? {
        SoftwareBufferFrontier.cushionSeconds(newestEnqueuedPts: renderer.newestEnqueuedPtsSeconds, sourceClock: sourceClockSeconds)
    }
    var presentationTimebase: CMTimebase? { audioOutput?.sourceTimebase }
    func setVideoFrameTimeObserver(_ observer: SoftwareVideoFrameTimeObserver?) { renderer.setFrameEnqueuedObserver(observer) }
    func loadRenderMetrics() async -> SampleBufferRenderer.RenderMetrics? { await renderer.loadRenderMetrics() }

    nonisolated var bufferedSessionTime: Double {
        liveEdge.withLock { $0.sessionStartPts.isFinite && $0.newestSourcePts.isFinite ? max(0, $0.newestSourcePts - $0.sessionStartPts) : 0 }
    }
    nonisolated func noteLiveEdge(_ ptsSec: Double) {
        guard ptsSec.isFinite else { return }
        liveEdge.withLock { s in
            if s.sessionStartPts.isNaN { s.sessionStartPts = ptsSec }
            if s.newestSourcePts.isNaN || ptsSec > s.newestSourcePts { s.newestSourcePts = ptsSec }
        }
    }
    nonisolated func noteLiveSound(stream: Int32) {
        liveEdge.withLock { s in if s.newestSourcePts.isFinite { s.newestAtLastSound[stream] = s.newestSourcePts } }
    }
    /// The start of the session for a stream that has sent nothing.
    nonisolated func newestAtLastSound(stream: Int32) -> Double {
        liveEdge.withLock { $0.newestAtLastSound[stream] ?? $0.sessionStartPts }
    }
    nonisolated func observeLiveJoin() -> SoftwareLiveJoinPolicy.Decision? {
        let holdback = liveHoldback
        return liveEdge.withLock { s -> SoftwareLiveJoinPolicy.Decision? in
            guard s.sessionStartPts.isFinite, s.newestSourcePts.isFinite else { return nil }
            if liveSourcePlacesStart { return .fromStart }
            return s.joinPolicy.observe(
                firstPts: s.sessionStartPts, newestPts: s.newestSourcePts, at: ProcessInfo.processInfo.systemUptime,
                leadSeconds: holdback.joinLeadSeconds, minimumSpanSeconds: holdback.edgeCushionSeconds)
        }
    }
    nonisolated fileprivate var newestLiveSourcePts: Double { liveEdge.withLock { $0.newestSourcePts } }

    @discardableResult
    func prepareLiveDVR(windowSeconds window: Double, retention: SoftwareDVRRetentionOptions? = nil,
                        requestedBytes: Int? = nil) -> PacketRingBuffer? {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("aether-segments", isDirectory: true)
        let scratch = base.appendingPathComponent("dvr-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let available = (try? base.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
            let claim = RetentionClaims.shared.claim(volumeAvailableBytes: available) {
                PacketRingBuffer.liveByteBudget(volumeAvailableBytes: $0, requestedBytes: requestedBytes)
            }
            let ring = try PacketRingBuffer(windowSeconds: window, scratch: scratch, byteBudget: claim.bytes, retention: retention)
            claim.track { [weak ring] in ring?.diskBytes ?? 0 }
            retentionClaims.append(claim)
            dvrRing = ring
            EngineLog.emitLazy("[SWHost] DVR ring armed window=\(String(format: "%.0f", window))s budget=\(claim.bytes >> 20)MiB scratch=\(scratch.lastPathComponent)", category: .swPlayback)
            return ring
        } catch {
            EngineLog.emitLazy("[SWHost] DVR ring create failed (\(error)); live-only fallback", category: .swPlayback)
            dvrRing = nil; return nil
        }
    }

    @discardableResult
    func setLiveDVRLimits(_ limits: LiveDVRLimits, availableBytes: Int64?) -> Bool {
        guard let ring = dvrRing, !dvrRingHoldsCushionOnly else { return false }
        return ring.setLimits(limits, availableBytes: availableBytes)
    }
    var liveDVRBytes: Int? { dvrRing?.retainedBytes }
    var liveDVRWindowSeconds: Double? { dvrRingHoldsCushionOnly ? nil : dvrRing?.retainedWindowSeconds }
    var liveDVRResidentFloor: Double? {
        dvrRingHoldsCushionOnly ? nil : ringFloorSessionSeconds
    }
    /// Also of a ring that publishes no window: a pause can outlast it, and the feeder goes on from here.
    private var ringFloorSessionSeconds: Double? {
        guard let pts = dvrRing?.oldestKeyframePts else { return nil }
        return liveEdge.withLock { s -> Double? in s.sessionStartPts.isFinite ? max(0, pts - s.sessionStartPts) : nil }
    }

    enum LiveAudioSwitchOutcome: Equatable { case switched, superseded, unavailable(String) }
    func canSwitchLiveAudioInPlace(to index: Int32) -> Bool { liveAudioSwitchRefusal(to: index) == nil }

    private func liveAudioSwitchRefusal(to index: Int32) -> String? {
        guard isLive, dvrRing != nil, liveAudioSelection != nil, demuxer != nil else { return "not a ring-fed live session" }
        guard !stopRequested, failure == nil else { return "the session is stopping or failed" }
        guard clockArmed else { return "the clock has not started yet" }
        guard index == liveReferenceAudioStreamIndex || liveAlternateAudioStreams[index] != nil else {
            return "stream \(index) is not stored in the ring"
        }
        return nil
    }

    private func installAudioProducer(_ made: (producer: any SoftwareAudioProducing, route: SoftwareAtmosRoute),
                                      stream: UnsafeMutablePointer<AVStream>, index: Int32) {
        let acp = stream.pointee.codecpar!
        let atb = stream.pointee.time_base
        audioDecoder = made.producer
        audioStreamIndex = index
        audioTimeBaseSeconds = atb.den > 0 ? Double(atb.num) / Double(atb.den) : 0
        audioRoute = made.route
        audioRouteTakesAtmosActivator = made.route.takesAtmosOutputActivator(
            decodesWidePCM: WidePCMLayout.decodesWide(acp, shaping: audioShaping, mode: audioBridgeMode))
        audioShapingApplied = audioShaping.isActive(forSourceChannels: acp.pointee.ch_layout.nb_channels)
            && made.route.carriesShaping(audioShaping)
    }

    func switchLiveAudioInPlace(to index: Int32) async -> LiveAudioSwitchOutcome {
        if index == audioStreamIndex { return .switched }
        if let refusal = liveAudioSwitchRefusal(to: index) { return .unavailable(refusal) }
        guard let selection = liveAudioSelection, let dem = demuxer, let stream = dem.stream(at: index) else {
            return .unavailable("stream \(index) has no stream entry")
        }
        guard stream.pointee.time_base.den > 0 else { return .unavailable("stream \(index) has no time base") }
        let made: (producer: any SoftwareAudioProducing, route: SoftwareAtmosRoute)
        do { made = try await makeAudioProducer(demuxer: dem, streamIndex: index, isLive: true) }
        catch is CancellationError { return .superseded }
        catch { return .unavailable("the decoder for stream \(index) did not open: \(error)") }
        guard !stopRequested, liveAudioSelection === selection else { made.producer.close(); return .superseded }
        let previous = audioStreamIndex
        let outgoing = audioDecoder
        installAudioProducer(made, stream: stream, index: index)
        selection.replace(streamIndex: index, decoder: made.producer, timeBaseSeconds: audioTimeBaseSeconds)
        outgoing?.close()
        let target = liveSessionSeconds(forSource: audioOutput?.currentTimeSeconds ?? .nan) ?? currentTime
        EngineLog.emitLazy("[SWHost] AE#1100 live audio switched in place: stream \(previous) -> \(index), reseeding at \(String(format: "%.2f", target))s without reopening the source", category: .swPlayback)
        switch await seek(to: target) {
        case .superseded: return .superseded
        default: return .switched
        }
    }

    // MARK: - Surface visibility, observers & init/deinit

    var onLiveEdge: (@MainActor (Double) -> Void)?
    private var liveEdgeSessionTime: Double? {
        liveEdge.withLock { $0.sessionStartPts.isFinite && $0.newestSourcePts.isFinite ? max(0, $0.newestSourcePts - $0.sessionStartPts) : nil }
    }
    private var timeTimer: AnyCancellable?
    private var timeTimerInterval: TimeInterval = 0

    enum SurfaceVisibility: Equatable { case onScreen, notInViewHierarchy, zeroSized(width: Int, height: Int) }
    nonisolated static func assessSurface(hasSuperlayer: Bool, size: CGSize) -> SurfaceVisibility {
        guard hasSuperlayer else { return .notInViewHierarchy }
        return size.width > 0 && size.height > 0 ? .onScreen : .zeroSized(width: Int(size.width), height: Int(size.height))
    }

    private static let surfaceCheckTicks = 8
    private var surfaceCheckTicksSeen = 0, surfaceChecked = false

    private func checkSurfaceVisibilityIfDue() {
        guard !surfaceChecked, !backgroundAudioOnly, framesEnqueued > 0 else { return }
        surfaceCheckTicksSeen += 1
        guard surfaceCheckTicksSeen >= Self.surfaceCheckTicks else { return }
        surfaceChecked = true
        let layer = renderer.displayLayer
        switch Self.assessSurface(hasSuperlayer: layer.superlayer != nil, size: layer.bounds.size) {
        case .onScreen: return
        case .notInViewHierarchy:
            EngineLog.emitLazy("[SWHost] \(framesEnqueued) frames decoded into a display layer that is in no view hierarchy: the host never bound a render surface (AetherEngine.bind(view:) / AetherPlayerSurface). The software path renders into that layer, not through AVPlayerViewController, so audio plays and no picture can appear", category: .swPlayback)
        case .zeroSized(let w, let h):
            EngineLog.emitLazy("[SWHost] display layer is bound but sized \(w)x\(h) after \(framesEnqueued) frames: the bound view has no layout, so no frame can be visible", category: .swPlayback)
        }
    }

    private func armReadyForDisplayObserver() {
        disarmReadyForDisplayObserver()
        guard #available(visionOS 1.1, *) else { return }
        readyForDisplayObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: renderer.displayLayer, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let ready = self.renderer.displayLayer.isReadyForDisplay
                guard ready != self.isVideoReadyForDisplay else { return }
                EngineLog.emitLazy("[SWHost] layer.isReadyForDisplay=\(ready) after \(self.framesEnqueued) frames", category: .swPlayback)
                self.isVideoReadyForDisplay = ready
                if ready { self.hostDelegate?.playbackHostDidBecomeReadyForDisplay(self) }
            }
        }
    }

    private func disarmReadyForDisplayObserver() {
        if let obs = readyForDisplayObserver { NotificationCenter.default.removeObserver(obs); readyForDisplayObserver = nil }
    }

    nonisolated private func noteFirstFrameEnqueuedForDisplayFallback() {
        guard #unavailable(visionOS 1.1) else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.isVideoReadyForDisplay else { return }
            self.isVideoReadyForDisplay = true
            self.hostDelegate?.playbackHostDidBecomeReadyForDisplay(self)
        }
    }

    private var videoSessionRecoveryOwed = false, videoSessionRetry = VideoSessionRetryPolicy(), appInBackground = false

    typealias Reposition = @Sendable (Demuxer, Double, TimeInterval, DispatchQueue, @escaping @Sendable () -> Bool) async -> Demuxer.RepositionOutcome
    private let reposition: Reposition

    init(videoGravity: AVLayerVideoGravity = .resizeAspect, renderer: SampleBufferRenderer? = nil,
         reposition: @escaping Reposition = { await $0.seekBounded(to: $1, timeout: $2, on: $3, isSuperseded: $4) }) {
        self.reposition = reposition
        self.renderer = renderer ?? SampleBufferRenderer(videoGravity: videoGravity)
        self.videoDecoder = SoftwareVideoDecoder()
        self.videoReadySignal = RendererReadySignal(label: "engine.sw.video-ready", condition: demuxCondition)
        self.audioReadySignal = RendererReadySignal(label: "engine.sw.audio-ready", condition: demuxCondition)
        self.renderer.setDisplaySizeObserver { [weak self] size in
            Task { @MainActor in
                guard let self, self.videoDisplaySize != size else { return }
                self.videoDisplaySize = size
                self.hostDelegate?.playbackHost(self, didUpdateVideoDisplaySize: size)
                EngineLog.emitLazy("[SWHost] picture settles at \(Int(size.width))x\(Int(size.height)) after \(self.framesEnqueued) frames", category: .swPlayback)
            }
        }
        self.renderer.setQueueFlushObserver { [weak self] reason in
            Task { @MainActor [weak self] in self?.handleFlushTrigger(reason.trigger) }
        }
    }

    deinit {
        flags.withLock { $0.stopRequested = true }
        videoReadySignal.disarm(); audioReadySignal.disarm()
        // A wait predicate can release the last host reference with this condition held.
        let condition = demuxCondition
        DispatchQueue.global(qos: .userInitiated).async {
            condition.lock()
            condition.broadcast()
            condition.unlock()
        }
    }

    // MARK: - Routing, read-gate & decoder selection predicates

    nonisolated static func audioDelivery(resolvedAudioIndex: Int32, decoderOpened: Bool,
                                          sourceCarriesAudio: Bool, route: SoftwareAtmosRoute = .pcm) -> AudioDelivery {
        guard resolvedAudioIndex >= 0 else { return sourceCarriesAudio ? .droppedNoPipeline : .noAudioInSource }
        guard decoderOpened else { return .droppedNoPipeline }
        switch route {
        case .pcm: return .decoded
        case .compressedEAC3JOC: return .streamCopy
        case .apac, .pcmBed, .binauralBed, .decodedEAC3JOC: return .bridged
        }
    }

    var deliversAudio: Bool { audioDelivery == .decoded || audioDelivery == .bridged || audioDelivery == .streamCopy }

    nonisolated static func resolveAudioStreamIndex(explicit: Int32?, bestStream: Int32, firstByType: Int32, isLive: Bool) -> Int32 {
        if let explicit, explicit >= 0 { return explicit }
        if bestStream >= 0 { return bestStream }
        return isLive && firstByType >= 0 ? firstByType : -1
    }

    nonisolated static func shouldRepairLiveAACCodecpar(isLive: Bool, codecID: AVCodecID, sampleRate: Int32) -> Bool {
        isLive && codecID == AV_CODEC_ID_AAC && sampleRate == 0
    }
    nonisolated static func shouldFoldTimeline(isLive: Bool, sourceSeekable: Bool) -> Bool { isLive || !sourceSeekable }

    struct PastCapRead: Equatable, Sendable { var parkedBytes: Int, videoLeadSeconds: Double, clockSinceDrainSeconds: Double }
    nonisolated static let starvedAudioParkedByteCeiling = 192 << 20, starvedAudioVideoLeadCeilingSeconds = 60.0
    nonisolated static let pastCapDrainStallSeconds = 1.0, starvedVideoLeadSeconds = 1.0
    nonisolated static let starvedVideoAudioCeilingSeconds = 12.0, parkedVideoReadWaitSeconds: TimeInterval = 0.020

    nonisolated static func pastCapBound(_ read: PastCapRead) -> String? {
        if read.parkedBytes >= starvedAudioParkedByteCeiling { return "bytes" }
        if !(read.videoLeadSeconds < starvedAudioVideoLeadCeilingSeconds) { return "video lead" }
        if !(read.clockSinceDrainSeconds < pastCapDrainStallSeconds) { return "renderer" }
        return nil
    }

    nonisolated static func shouldHoldDemuxRead(
        parkedCount: Int, parkedCap: Int, clockArmed: Bool, lastAudioPts: Double, clockSeconds: Double,
        targetLeadSeconds: Double = AudioLookaheadPolicy.targetLeadSeconds,
        videoLeadSeconds: Double? = nil, pastCap: PastCapRead? = nil
    ) -> Bool {
        func audioHasItsLead() -> Bool {
            AudioLookaheadPolicy.leadReached(lastFedAudioPTS: lastAudioPts, clockSeconds: clockSeconds, targetLeadSeconds: targetLeadSeconds)
        }
        if parkedCount >= parkedCap {
            guard let pastCap, clockArmed, clockSeconds.isFinite, pastCapBound(pastCap) == nil else { return true }
            return audioHasItsLead()
        }
        guard clockArmed, clockSeconds.isFinite, audioHasItsLead() else { return false }
        guard let videoLead = videoLeadSeconds, videoLead.isFinite, videoLead < starvedVideoLeadSeconds else { return true }
        return lastAudioPts - clockSeconds >= max(targetLeadSeconds, starvedVideoAudioCeilingSeconds)
    }

    nonisolated static func parkedDrainYieldsAfterOnePacket(directLive: Bool, readsBetweenPackets: Bool) -> Bool {
        directLive && readsBetweenPackets
    }
    nonisolated static func shouldWaitForLivePacketCapacity(parkedBytes: Int, packetBytes: Int, byteLimit: Int) -> Bool {
        parkedBytes > 0 && (packetBytes > byteLimit || parkedBytes > byteLimit - packetBytes)
    }
    nonisolated static func parkedRendererWaitSeconds(
        clockArmed: Bool, lastAudioPts: Double, clockSeconds: Double, rate: Float,
        targetLeadSeconds: Double = AudioLookaheadPolicy.targetLeadSeconds
    ) -> TimeInterval {
        let floor = 0.005, ceiling = 0.020
        guard clockArmed else { return floor }
        guard rate > 0 else { return 0.5 }
        guard lastAudioPts.isFinite, clockSeconds.isFinite else { return floor }
        let untilOpen = (lastAudioPts - clockSeconds - targetLeadSeconds) / Double(rate)
        return untilOpen.isFinite ? min(max(untilOpen, floor), ceiling) : floor
    }

    nonisolated static func shouldUseDualLayerDecoder(
        dvProfile: Int?, elType: String?, preferDualLayerDolbyVision: Bool, dolbyVisionHandling: DolbyVisionHandling
    ) -> Bool {
        DualLayerRouteDecision.isBuiltIn && dvProfile == 7 && elType == "FEL"
            && preferDualLayerDolbyVision && dolbyVisionHandling == .automatic
    }
    nonisolated static func prepareForPlayback(_ decoder: any VideoDecodingPipeline) {
        (decoder as? SoftwareVideoDecoder)?.overlapsGPUConversion = true
    }
    nonisolated static func isDualLayer(_ decoder: any VideoDecodingPipeline) -> Bool {
        #if DualLayerDolbyVision
        return decoder is DualLayerVideoDecoder
        #else
        return false
        #endif
    }
    var decodesDualLayer: Bool { Self.isDualLayer(videoDecoder) }

    /// Enables VideoToolbox hwaccel in `SoftwareVideoDecoder` for progressive 8-bit 4:2:0 H.264 streams
    /// routed to the software host for GPU upscaling or picture processing, avoiding 10-thread CPU decode.
    nonisolated static func autoPrefersVideoToolboxForGPUStage(
        codecpar: UnsafePointer<AVCodecParameters>?, hasGPUStage: Bool, deinterlace: DeinterlaceConfig
    ) -> Bool {
        guard hasGPUStage, !deinterlace.inverseTelecine, deinterlace.mode != .software, !deinterlace.decomb, let codecpar else { return false }
        let cp = codecpar.pointee
        guard cp.codec_id == AV_CODEC_ID_H264, cp.bits_per_raw_sample <= 8,
              !VideoRoutingPolicy.routesSoftwareForDeclaredInterlace(
                codecID: cp.codec_id, fieldOrder: cp.field_order,
                spsIndicatesInterlaced: VideoRoutingPolicy.spsIndicatesInterlaced(codecParameters: codecpar)),
              !VideoRoutingPolicy.h264ChromaIsNot420(profile: cp.profile, pixelFormat: cp.format) else { return false }
        let baseProfile = cp.profile & ~0x800
        guard baseProfile != 110, baseProfile != 118, baseProfile != 128 else { return false }
        if let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: cp.format)), desc.pointee.comp.0.depth > 8 { return false }
        return true
    }

    func selectVideoDecoder(codecID: AVCodecID, canHardwareDecode: Bool, dvProfile: Int?) -> any VideoDecodingPipeline {
        if codecID == AV_CODEC_ID_VP9 && canHardwareDecode { return HardwareVideoDecoder() }
        if codecID == AV_CODEC_ID_HEVC && canHardwareDecode {
            if Self.shouldUseDualLayerDecoder(dvProfile: dvProfile, elType: elType,
                                              preferDualLayerDolbyVision: preferDualLayerDolbyVision,
                                              dolbyVisionHandling: dolbyVisionHandling) {
                #if DualLayerDolbyVision
                if let composer = DoviFelComposer() { return DualLayerVideoDecoder(composer: composer) }
                EngineLog.emitLazy("[SWHost] DV P7 dual-layer route: no Metal device for the composer, decoding the base layer alone", category: .swPlayback)
                #endif
            }
            return HardwareVideoDecoder()
        }
        return SoftwareVideoDecoder()
    }

    /// The decoder of a raw transport stream's HEVC, or a live one's H.264 above 1080p, where the host asked for hardware on this path.
    /// Nil leaves it to libavcodec: fields, Dolby Vision, parameter sets that are not complete, or a format VideoToolbox does not take.
    private func annexBDecoder(stream: UnsafeMutablePointer<AVStream>) -> HardwareVideoDecoder? {
        guard prefersVideoToolbox, let codecpar = stream.pointee.codecpar,
              (configuredDVProfile ?? AetherEngine.dvProfile(stream: stream)) == nil,
              codecpar.pointee.field_order == AV_FIELD_PROGRESSIVE || codecpar.pointee.field_order == AV_FIELD_UNKNOWN,
              let bytes = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0,
              let source = Self.annexBSource(
                extradata: Array(UnsafeBufferPointer(start: bytes, count: Int(codecpar.pointee.extradata_size))),
                codecID: codecpar.pointee.codec_id, width: codecpar.pointee.width, height: codecpar.pointee.height, isLive: isLive) else { return nil }
        var described = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&described) }
        guard let described, avcodec_parameters_copy(described, codecpar) >= 0,
              VideoConfigRecord.installExtradata(described, source.record),
              VTCapabilityProbe.opensHardwareDecoder(codecpar: described) else { return nil }
        let decoder = HardwareVideoDecoder()
        decoder.annexBSource = source
        decoder.onDecodeStuck = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, SoftwareReadAdmission.admitsSessionFailure(stopRequested: self.stopRequested) else { return }
                self.publishFailure(PlaybackErrorInfo(kind: .softwarePipelineFailed, message: "Playback error: the video cannot be decoded"))
            }
        }
        return decoder
    }

    nonisolated static func annexBSource(extradata: [UInt8], codecID: AVCodecID, width: Int32, height: Int32, isLive: Bool) -> (feed: any AnnexBFeed, record: [UInt8])? {
        switch codecID {
        case AV_CODEC_ID_HEVC: AnnexBHEVCFeed.make(extradata: extradata, width: width, height: height).map { ($0.feed, $0.record) }
        // A recording that this decoder has to give up would come to the same place again.
        case AV_CODEC_ID_H264 where isLive && AnnexBH264Feed.isWorthIt(width: width, height: height):
            AnnexBH264Feed.make(extradata: extradata, width: width, height: height).map { ($0.feed, $0.record) }
        default: nil
        }
    }

    func upscaledFrameHandler(_ handler: @escaping DecodedFrameHandler, decoder: any VideoDecodingPipeline, frameRate: Double?) -> DecodedFrameHandler {
        frameUpscaler = nil; frameToneMapper = nil; framePipeline?.settle(); framePipeline = nil
        guard !Self.isDualLayer(decoder) else { return handler }
        let interval = frameRate.flatMap { $0.isFinite && $0 > 0 ? 1 / $0 : nil } ?? 1.0 / 25
        if let plan = videoProcessingPlan, upscalePlan == nil {
            #if !targetEnvironment(simulator)
            if #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) {
                let stage = FrameToneMapper(plan: plan, frameInterval: interval)
                frameToneMapper = stage
                let strips = stripsHDR10Plus
                return installFramePipeline(handler) { stage.begin($0, pts: $1, carriesHDR10Plus: $2 != nil && !strips) }
            }
            #endif
            return handler
        }
        if upscalePlan == nil, let settings = HDR10ProbeSettings.fromEnvironment() {
            let probe = HDR10ProbeStage(settings: settings)
            return UpscalingFrameHandler.wrap(handler) { probe.process($0, pts: $1) }
        }
        guard let plan = upscalePlan else { return handler }
        #if !targetEnvironment(simulator)
        if #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *),
           let stage = FrameUpscaler(plan: plan, frameInterval: interval, buildQueue: FrameUpscaler.stageBuildQueue, sizePolicy: upscaleSizePolicy) {
            frameUpscaler = stage
            return installFramePipeline(handler) { buffer, pts, _ in stage.begin(buffer, pts: pts) }
        }
        #endif
        return handler
    }

    private func installFramePipeline(_ handler: @escaping DecodedFrameHandler,
                                      begin: @escaping (CVPixelBuffer, CMTime, Data?) -> PipelinedFrameStage.Begun) -> DecodedFrameHandler {
        let pipeline = PipelinedFrameStage(
            stamp: { [weak self] in self?.decodeGeneration ?? 0 },
            isCurrent: { [weak self] in self?.seekGeneration == $0 },
            deliver: handler, begin: begin)
        framePipeline = pipeline
        return pipeline.frameHandler
    }

    // MARK: - Load

    func load(
        demuxer dem: Demuxer, startPosition: Double?, audioSourceStreamIndex: Int32?,
        isLive: Bool = false, dvrWindowSeconds: Double? = nil, dvrRetention: SoftwareDVRRetentionOptions? = nil,
        liveDVRByteBudget: Int? = nil, forwardBufferSegments: Int? = nil,
        packetCacheStorage: SoftwarePacketCacheStorage = .automatic, sessionCacheByteBudget: Int? = nil,
        onInitialReposition: (Double) -> Void = { _ in }
    ) async throws {
        if stopRequested { dem.markClosed(); BlockingWork.detached { dem.close() }; throw CancellationError() }
        self.demuxer = dem
        openedSourceIsSeekable = dem.isSourceSeekable
        publishDuration(dem.duration)
        self.growingReader = dem.timeSeekableReader.flatMap { $0.sourceIsGrowing ? $0 : nil }
        self.isLive = isLive

        guard dem.videoStreamIndex >= 0, let vStream = dem.stream(at: dem.videoStreamIndex) else { throw HostError.noVideoStream }
        videoStreamIndex = dem.videoStreamIndex
        let vtb = vStream.pointee.time_base
        videoTimeBaseSeconds = vtb.den > 0 ? Double(vtb.num) / Double(vtb.den) : 0
        if let cp = vStream.pointee.codecpar {
            videoYieldsStills = FrameDecodeContext.yieldsStill(dolbyVisionNoBaseLayer: FrameDecodeContext.isDVNoBaseLayer(codecpar: cp))
        }
        armReadyForDisplayObserver()

        dvrRingHoldsCushionOnly = false
        if isLive, let window = dvrWindowSeconds {
            _ = prepareLiveDVR(windowSeconds: window, retention: dvrRetention, requestedBytes: liveDVRByteBudget)
        } else if isLive, let cushion = LiveEdgePolicy.edgeCushion(liveEdgeCushionSeconds) {
            dvrRingHoldsCushionOnly = prepareLiveDVR(windowSeconds: cushion + LiveWindowSizing.edgeCushionWindowMarginSeconds, retention: nil) != nil
        } else if isLive, liveSourcePlacesStart {
            // The ring is what keeps all that the server sent, and its loops know the rules for lost sound and picture.
            dvrRingHoldsCushionOnly = prepareLiveDVR(windowSeconds: LiveWindowSizing.liveOnlyFloorSeconds, retention: nil) != nil
        }

        let resolvedAudioIdx = Self.resolveAudioStreamIndex(
            explicit: audioSourceStreamIndex, bestStream: dem.audioStreamIndex,
            firstByType: dem.firstAudioStreamIndexByType, isLive: isLive)
        if audioSourceStreamIndex == nil, dem.audioStreamIndex < 0, resolvedAudioIdx >= 0 {
            EngineLog.emitLazy("[SWHost] audio: av_find_best_stream found no usable audio (live probe left empty codecpar?); falling back to first audio-type stream \(resolvedAudioIdx)", category: .swPlayback)
        }
        let vCodecID = vStream.pointee.codecpar?.pointee.codec_id.rawValue ?? 0
        let aCodecID = resolvedAudioIdx >= 0 ? (dem.stream(at: resolvedAudioIdx)?.pointee.codecpar?.pointee.codec_id.rawValue ?? 0) : 0
        EngineLog.emitLazy("[SWHost] session start: videoCodecID=\(vCodecID) audioCodecID=\(aCodecID == 0 ? "none" : String(aCodecID)) duration=\(String(format: "%.1f", dem.duration))s", category: .swPlayback)

        if !isLive,
           Self.shouldUseDualLayerDecoder(
               dvProfile: configuredDVProfile ?? AetherEngine.dvProfile(stream: vStream),
               elType: elType, preferDualLayerDolbyVision: preferDualLayerDolbyVision, dolbyVisionHandling: dolbyVisionHandling) {
            dem.enableDolbyVisionEnhancementLayerJoin()
            let vIdx = dem.videoStreamIndex
            await BlockingWork.detached(priority: .userInitiated) { _ = VideoConfigRecord.completeHEVCRecordFromInBandParameterSets(demuxer: dem, streamIndex: vIdx) }.value
            guard !stopRequested else { return }
        }

        if let cp = vStream.pointee.codecpar,
           cp.pointee.codec_id == AV_CODEC_ID_VP9
            || (cp.pointee.codec_id == AV_CODEC_ID_HEVC && VTCapabilityProbe.hardwareDecodeVerdict(codecpar: cp).opensHardwareDecoder) {
            videoDecoder.close()
            let chosen = selectVideoDecoder(codecID: cp.pointee.codec_id, canHardwareDecode: true,
                                            dvProfile: configuredDVProfile ?? AetherEngine.dvProfile(stream: vStream))
            videoDecoder = chosen
            #if DualLayerDolbyVision
            if let dual = chosen as? DualLayerVideoDecoder {
                dual.onFatalDecodeError = { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, SoftwareReadAdmission.admitsSessionFailure(stopRequested: self.stopRequested) else { return }
                        self.publishFailure(PlaybackErrorInfo(kind: .softwarePipelineFailed, message: "Playback error: \(error.localizedDescription)"))
                    }
                }
            }
            #endif
            EngineLog.emitLazy(decodesDualLayer
                ? "[SWHost] selected DualLayerVideoDecoder (Metal P7 FEL) for codec_id=\(cp.pointee.codec_id.rawValue)"
                : "[SWHost] selected HardwareVideoDecoder (VT) for codec_id=\(cp.pointee.codec_id.rawValue)", category: .swPlayback)
        } else if HardwareVideoDecoder.decodesAV1DolbyVision(stream: vStream) {
            videoDecoder.close(); videoDecoder = HardwareVideoDecoder()
            EngineLog.emitLazy("[SWHost] selected HardwareVideoDecoder (VT AV1, Dolby Vision 10.1 RPU attached) for codec_id=\(vCodecID)", category: .swPlayback)
        } else if let hardware = annexBDecoder(stream: vStream) {
            videoDecoder.close(); videoDecoder = hardware
            EngineLog.emitLazy("[SWHost] selected HardwareVideoDecoder (VT, start codes converted) for codec_id=\(vCodecID)", category: .swPlayback)
        } else if !(videoDecoder is SoftwareVideoDecoder) {
            videoDecoder.close(); videoDecoder = SoftwareVideoDecoder()
            EngineLog.emitLazy("[SWHost] selected SoftwareVideoDecoder (libavcodec) for codec_id=\(vCodecID)", category: .swPlayback)
        }

        let cacheTiming: SoftwarePacketCacheTiming?
        if !isLive, !dem.readsSourceDirectly, dem.isSourceSeekable, dem.usesAVIMPEG4CacheTiming(at: videoStreamIndex),
           let software = videoDecoder as? SoftwareVideoDecoder {
            let extra = vStream.pointee.codecpar.flatMap { p -> Data? in
                p.pointee.extradata_size > 0 ? p.pointee.extradata.map { Data(bytes: $0, count: Int(p.pointee.extradata_size)) } : nil
            } ?? Data()
            let timing = SoftwarePacketCacheTiming(numerator: vtb.num, denominator: vtb.den, extradata: extra)
            software.onCacheTiming = { timing.observe(epoch: $0, position: $1, pts: $2) }
            cacheTiming = timing
        } else {
            (videoDecoder as? SoftwareVideoDecoder)?.onCacheTiming = nil; cacheTiming = nil
        }

        let detectedFPS = AetherEngine.detectFrameRate(stream: vStream)
        renderer.setReorderDepth(SampleBufferRenderer.reorderDepth(forHardwareDecoder: usesHardwareVideoDecoder))
        felFrameRate = decodesDualLayer ? (detectedFPS.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 24) : nil
        renderer.setFELLookahead(enabled: decodesDualLayer, frameRate: detectedFPS)
        renderer.setArrivalOrderHandover(frameRate: decodesDualLayer ? detectedFPS : nil)

        if let cp = vStream.pointee.codecpar {
            let trc = cp.pointee.color_trc
            presentedVideoFormat = AetherEngine.softwareRouteVideoFormat(
                transfer: trc, attachesDolbyVisionRPU: decodesDualLayer || Self.decoderAttachesAV1DolbyVisionRPU(videoDecoder, stream: vStream))
            if trc == AVCOL_TRC_SMPTE2084 || trc == AVCOL_TRC_ARIB_STD_B67 {
                renderer.setHDROutput(true)
                EngineLog.emitLazy("[SWHost] HDR mode ON on display layer (transfer=\(trc.rawValue))", category: .swPlayback)
            }
        }

        if deinterlaceConfig.inverseTelecine { deinterlaceConfig.sourceFrameRate = DeinterlaceConfig.SourceFrameRate(stream: vStream) }
        if let swDecoder = videoDecoder as? SoftwareVideoDecoder {
            swDecoder.deinterlaceConfig = deinterlaceConfig
            let autoVT = Self.autoPrefersVideoToolboxForGPUStage(
                codecpar: vStream.pointee.codecpar.map { UnsafePointer($0) },
                hasGPUStage: upscalePlan != nil || videoProcessingPlan != nil, deinterlace: deinterlaceConfig)
            swDecoder.prefersVideoToolbox = prefersVideoToolbox || autoVT
            if autoVT && !prefersVideoToolbox {
                EngineLog.emitLazy("[SWHost] progressive 8-bit H.264 on GPU stage: enabling VideoToolbox hwaccel", category: .swPlayback)
            }
        }

        let baseOnFrame: DecodedFrameHandler = { [weak self] pixelBuffer, pts, hdr10PlusData in
            guard let self, self.decodeGeneration == self.seekGeneration else { return }
            self.renderer.enqueue(pixelBuffer: pixelBuffer, pts: pts, hdr10PlusData: self.stripsHDR10Plus ? nil : hdr10PlusData)
            self.prerollOutput.withLockUnchecked { $0.value }?.notifyVideoPrerollProgress()
            if self.bumpFramesEnqueued() == 0 {
                self.noteFirstFrameEnqueuedForDisplayFallback()
                EngineLog.emitLazy("[SWHost] first video frame enqueued: pixfmt=0x\(String(CVPixelBufferGetPixelFormatType(pixelBuffer), radix: 16)) size=\(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer)) pts=\(String(format: "%.3f", pts.seconds))s", category: .swPlayback)
            }
        }
        renderer.setHandoverHook { [weak self] ptsSeconds in
            guard let self else { return }
            self.prerollOutput.withLockUnchecked { $0.value }?.notifyVideoPrerollProgress()
            let generation = self.decodeGeneration
            if self.takePausedBeforeFirstFrame(generation: generation, pts: ptsSeconds) {
                self.presentFirstFrameUnderPause(pts: ptsSeconds, generation: generation)
            }
        }

        let stagedFPS = deinterlaceConfig.inverseTelecine ? deinterlaceConfig.sourceFrameRate.framesPerSecond.map { $0 * 0.8 } : detectedFPS
        let onFrame = upscaledFrameHandler(baseOnFrame, decoder: videoDecoder, frameRate: stagedFPS)
        Self.prepareForPlayback(videoDecoder)

        if vStream.pointee.codecpar?.pointee.codec_id == AV_CODEC_ID_VP9
            || (videoDecoder as? HardwareVideoDecoder)?.annexBSource != nil {
            let opened = try VideoDecoderOpener.openPreferredOrFallback(
                preferred: videoDecoder,
                makeFallback: { () -> any VideoDecodingPipeline in
                    let d = SoftwareVideoDecoder(); d.deinterlaceConfig = self.deinterlaceConfig; d.prefersVideoToolbox = self.prefersVideoToolbox; return d
                },
                stream: vStream, onFrame: onFrame)
            videoDecoder = opened.decoder
            renderer.setReorderDepth(SampleBufferRenderer.reorderDepth(forHardwareDecoder: videoDecoder is HardwareVideoDecoder))
            if let reason = opened.preferredFailureDescription {
                EngineLog.emitLazy("[SWHost] hardware open failed; using libavcodec: \(reason)", category: .swPlayback)
            }
        } else {
            try videoDecoder.open(stream: vStream, onFrame: onFrame)
        }

        videoDecoder.onFirstHDR10PlusDetected = { [weak self] in if let self, !self.stripsHDR10Plus { self.onFirstHDR10PlusDetected?() } }
        videoDecoder.onDecodedFormat = { [weak self] in self?.onDecodedVideoFormat?($0) }
        videoDecoder.onA53Captions = { [weak self] in self?.onA53Captions?($0, $1) }
        (videoDecoder as? any VideoSessionRebuilding)?.onSessionLost = { [weak self] in Task { @MainActor in self?.handleVideoSessionLost() } }
        (videoDecoder as? any VideoSessionKeyframeReporting)?.onKeyframeWhileLost = { [weak self] in Task { @MainActor in self?.handleKeyframeWhileSessionLost() } }

        if resolvedAudioIdx >= 0, let aStream = dem.stream(at: resolvedAudioIdx), let acp = aStream.pointee.codecpar {
            if Self.shouldRepairLiveAACCodecpar(isLive: isLive, codecID: acp.pointee.codec_id, sampleRate: acp.pointee.sample_rate) {
                acp.pointee.sample_rate = 48000
                if acp.pointee.ch_layout.nb_channels <= 0 { av_channel_layout_default(&acp.pointee.ch_layout, 2) }
                if acp.pointee.profile < 0 { acp.pointee.profile = 1 }
                EngineLog.emitLazy("[SWHost] audio: live AAC had no codec parameters from the probe; assuming 48 kHz stereo AAC-LC", category: .swPlayback)
            }
            do {
                if AetherEngine.forceAudioPipelineFailureForTesting {
                    throw NSError(domain: "AetherEngineTestHook", code: -462,
                                  userInfo: [NSLocalizedDescriptionKey: "audio pipeline forced to fail (TEST-ONLY)"])
                }
                let made = try await makeAudioProducer(demuxer: dem, streamIndex: resolvedAudioIdx, isLive: isLive)
                guard !stopRequested else { made.producer.close(); return }
                installAudioProducer(made, stream: aStream, index: resolvedAudioIdx)
            } catch is CancellationError { return }
            catch {
                EngineLog.emitLazy("[SWHost] audio open failed (\(error)); video-only", category: .swPlayback)
                audioStreamIndex = -1
            }
        }
        guard !stopRequested else { return }
        audioDelivery = Self.audioDelivery(
            resolvedAudioIndex: resolvedAudioIdx, decoderOpened: audioDecoder != nil,
            sourceCarriesAudio: dem.firstAudioStreamIndexByType >= 0, route: audioRoute)

        let subTracks = dem.subtitleTrackInfos()
        subtitleStreamIndices = Set(subTracks.map { Int32($0.id) })
        subtitleStreamTimeBases = Dictionary(uniqueKeysWithValues: subTracks.map { info -> (Int32, AVRational) in
            let idx = Int32(info.id)
            return (idx, dem.stream(at: idx)?.pointee.time_base ?? AVRational(num: 1, den: 1000))
        })
        splitDisplaySetSubtitleStreamIndices = dem.splitDisplaySetSubtitleStreamIndices()
        subtitleHeaderEventSink?(subTracks)

        let audioOutput = AudioOutput()
        self.audioOutput = audioOutput
        prerollOutput.withLockUnchecked { $0.value = audioOutput }
        renderer.setTimeline(audioOutput.timeline)
        audioOutput.volume = volume
        audioOutput.setPresentationOffset(seconds: audioDelaySeconds)
        #if DualLayerDolbyVision
        if let dual = videoDecoder as? DualLayerVideoDecoder {
            dual.setRenderClock({ [weak audioOutput] in
                audioOutput.map { .init(seconds: $0.currentTimeSeconds, running: $0.rate > 0, prerolling: $0.prerollPending, rate: Double($0.rate)) }
            }, frameRate: detectedFPS)
        }
        #endif
        let prerollRenderer = renderer, prerollLive = isLive, prerollDecoder = videoDecoder
        audioOutput.videoPrerollSatisfied = { [weak self] clock in
            self?.backgroundAudioOnly == true ? nil : prerollRenderer.prerollSatisfied(clock: clock, live: prerollLive)
        }
        audioOutput.videoPrerollProgress = { prerollDecoder.framesDecoded }
        audioOutput.onPrerollTransition = { [weak self] in self?.onClockHoldTransition?($0) }

        snapsSeeksToKeyframes = SWKeyframeSnap.enabled && videoDecoder is SoftwareVideoDecoder && vCodecID == AV_CODEC_ID_AV1.rawValue
        snapKeyframeSeconds = []
        if let route = AudioRouteDescription.current() {
            EngineLog.emitLazy("[SoftwarePlaybackHost] audioRoute \(route) (session start, live=\(isLive))", category: .swPlayback)
        }

        resetFeederState()
        if !isLive {
            let predictedZero = SWClockAnchorPolicy.resumeSessionZero(sourceOriginSeconds: dem.resolvedSourceStartOrigin)
            if predictedZero != clockSessionZero { clockSessionZero = predictedZero; onClockSessionZero?(predictedZero) }
        }

        if let start = startPosition, start.isFinite, start > 0 {
            let sourceStart = SWClockAnchorPolicy.sourceSeconds(forSession: start, sessionZeroSeconds: clockSessionZero)
            let outcome = await reposition(dem, sourceStart, Self.seekBudgetSeconds, seekQueue, { [weak self] in self?.stopRequested ?? true })
            guard !stopRequested, !Task.isCancelled, outcome != .superseded else { throw CancellationError() }
            EngineLog.emitLazy("[SWReposition] flags=\(outcome == .landed ? 0 : 1)", category: .swPlayback)
            guard outcome == .landed else { throw HostError.repositionFailed }
            let startTime = CMTime(seconds: sourceStart, preferredTimescale: 90000)
            videoDecoder.skipUntilPTS = startTime
            renderer.setSkipThreshold(startTime)
            initialClockTime = startTime
            // A subtitle drain at zero must not extend its read span across the resume.
            if !isLive { onInitialReposition(sourceStart) }
            publishClock(current: start, source: sourceStart)
        } else { initialClockTime = .zero }

        // Matroska reads its cues during the first seek. A skip can follow load immediately.
        let waitForIndex = !isLive && initialClockTime != .zero
        let index = refreshSnapKeyframes(priority: waitForIndex ? .userInitiated : .utility)
        if waitForIndex, let index {
            await index.value
            guard !stopRequested, !Task.isCancelled else { throw CancellationError() }
        }

        if !isLive, dem.isSourceSeekable, !dem.readsSourceDirectly {
            let video = SoftwarePacketReadAhead.Stream(index: videoStreamIndex, numerator: vtb.num, denominator: vtb.den)
            let audio: SoftwarePacketReadAhead.Stream? = audioStreamIndex >= 0
                ? dem.stream(at: audioStreamIndex).map { .init(index: audioStreamIndex, numerator: $0.pointee.time_base.num,
                                                               denominator: $0.pointee.time_base.den, audioTiming: Self.audioPacketTiming($0.pointee.codecpar)) } : nil
            let initialSourceClock = initialClockTime.seconds, reorderDepth = Self.presentationReorderDepth(codecID: vCodecID), snap = snapsSeeksToKeyframes
            let cacheResult = await BlockingWork.detached(priority: .userInitiated) { () throws -> (SoftwarePacketReadAhead, RetentionClaims.Claim?)? in
                let segments = HLSVideoEngine.clampedForwardWindow(forwardBufferSegments)
                guard let (fifo, bytes, claim) = try Self.makePacketStore(
                    storage: packetCacheStorage, forwardSegments: segments, requestedBytes: sessionCacheByteBudget) else { return nil }
                let ra = SoftwarePacketReadAhead(
                    video: video, audio: audio, byteBudget: bytes, forwardSeconds: Double(segments) * 4,
                    initialSourceClock: initialSourceClock, fifo: fifo, videoReorderDepth: reorderDepth,
                    cacheTiming: cacheTiming, anchorsOnLastKeyframe: snap
                ) { isCurrent throws -> SoftwareStoredPacket? in
                    guard let packet = try dem.readPacket(isCurrent: isCurrent) else { return nil }
                    defer { av_packet_unref(packet); av_packet_free_safe(packet) }
                    return try SoftwareStoredPacket(copying: packet)
                }
                claim?.track { [weak ra] in ra?.snapshot.residentBytes ?? 0 }
                return (ra, claim)
            }.result
            let readAhead: SoftwarePacketReadAhead?
            switch cacheResult {
            case .success(let cache):
                readAhead = cache?.0
                if !stopRequested, let claim = cache?.1 { retentionClaims.append(claim) }
            case .failure:
                EngineLog.emitLazy("[SWHost] packet cache unavailable; retaining direct playback", category: .swPlayback)
                readAhead = nil
            }
            guard !stopRequested else { readAhead?.close(); return }
            vodPacketReadAhead = readAhead; readAhead?.start()
        }

        if isLive, dvrRing == nil, audioDecoder != nil {
            let vIdx = videoStreamIndex, aIdx = audioStreamIndex
            let source: DirectLiveAudioReadAhead?
            switch await BlockingWork.detached(priority: .userInitiated, operation: { try DirectLiveAudioReadAhead(demuxer: dem, videoIndex: vIdx, audioIndex: aIdx) }).result {
            case .success(let ra): source = ra
            case .failure: EngineLog.emitLazy("[SWHost] live read-ahead unavailable; retaining direct playback", category: .swPlayback); source = nil
            }
            guard !stopRequested, !Task.isCancelled else { source?.close(); return }
            directLiveReadAhead = source; source?.packets.start()
        }

        await Self.awaitAtmosPrimer(for: audioRoute, wait: atmosPrimerWait)
        guard !stopRequested else { return }
        publishReady(true); sampleResidentRanges(); updateTimeTimer()
    }

    var atmosPrimerWait: @MainActor () async -> Void = { await AtmosDecoderPrimer.shared.ensurePrimed() }
    static func awaitAtmosPrimer(for route: SoftwareAtmosRoute, wait: @MainActor () async -> Void) async {
        guard route.needsAtmosDecoder else { return }
        await wait()
    }

    // MARK: - Transport

    func play() {
        guard !stopRequested, failure == nil else { return }
        renderer.recoverAfterSuspensionIfNeeded()
        audioOutput?.setPlaybackEnabled(true)
        switch RendererClockResume.onPlay(
            hostPaused: pausedByHost, clockArmed: clockArmed,
            synchronizerRate: audioOutput?.prerollPending == true ? lastRate : audioOutput?.rate ?? 0,
            rebuffering: demuxDiag.snapshot.rebuffering, parkedAtEndOfMedia: didParkClockAtEnd
        ) {
        case .resumeHostPause:
            pausedByHost = false; pausedBeforeFirstFrame = false
            if clockArmed { audioOutput?.setRate(lastRate) }
        case .restartStalledClock:
            if let aOut = audioOutput {
                let start = aOut.resumeTime
                EngineLog.emitLazy("[SWHost] AE#549: the clock stopped without a pause of ours; restarting at \(String(format: "%.3f", start.seconds))s rate=\(lastRate) (was \(aOut.rate), renderer self-flushes=\(aOut.automaticFlushCount))", category: .swPlayback)
                aOut.seekClock(to: start, rate: lastRate)
            }
        case .none: break
        }
        startLoopsIfNeeded()
        rate = lastRate; isPlaying = true; inFlightSeekResumeIntent = true
        updateTimeTimer()
        if heldEndOfMedia.release(currentGeneration: seekGeneration) { finishAtEndOfMedia() }
    }

    func makeOverlayDecoder(streamIndex: Int32, preserveASSMarkup: Bool) -> EmbeddedSubtitleDecoder? {
        guard let dem = demuxer, let stream = dem.stream(at: streamIndex) else { return nil }
        let vpar = dem.stream(at: videoStreamIndex)?.pointee.codecpar
        let w = vpar?.pointee.width ?? 1920, h = vpar?.pointee.height ?? 1080
        return EmbeddedSubtitleDecoder(
            stream: stream, sourceVideoWidth: w > 0 ? w : 1920, sourceVideoHeight: h > 0 ? h : 1080,
            sourceIsPQ: vpar?.pointee.color_trc == AVCOL_TRC_SMPTE2084,
            preserveASSMarkup: preserveASSMarkup, teletextPage: teletextPageForSubtitleTap)
    }

    func makeClockArmCallback(audioOutput aOut: AudioOutput?) -> @Sendable () -> Void {
        { [weak self] in
            guard let self, let aOut else { return }
            let generation = self.seekGeneration, revision = aOut.clockCommandRevision
            self.clockArmed = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.audioOutput === aOut, self.admitsRead(generation: generation) else { return }
                    guard self.pausedByHost || (!self.didParkClockAtEnd && !self.didReachEnd) else { return }
                    if !self.isPlaying || self.pausedBeforeFirstFrame {
                        aOut.setRate(0, ifRevision: revision)
                    } else if let rate = PausedFirstFrame.rateCorrectionAtArm(
                        transportPlaying: true, pausedBeforeFirstFrame: false,
                        synchronizerRate: aOut.synchronizer.rate, lastRate: self.lastRate) {
                        aOut.setRate(rate, ifRevision: revision)
                    }
                }
            }
        }
    }

    func pause() {
        audioOutput?.setPlaybackEnabled(false)
        pausedByHost = true
        // Unconditional write before `isPlaying = false` (Sodalite#104 clock-arm pause invariant).
        rate = 0
        let startsLoops = PausedFirstFrame.startsLoopsForFirstFrame(loaded: isReady && failure == nil, loopsStarted: demuxLoopStarted)
        if PausedFirstFrame.holdsForFirstFrame(loopsStarted: demuxLoopStarted, framesEnqueued: framesEnqueued) || startsLoops, !stopRequested {
            pausedBeforeFirstFrame = true
            EngineLog.emitLazy("[SWHost] #104 paused before the first frame: the loops keep reading at a stopped clock until it presents"
                + (startsLoops ? " (AE#973: started for it, nothing had played this host)" : ""), category: .swPlayback)
        }
        isPlaying = false; inFlightSeekResumeIntent = false
        if startsLoops, !stopRequested { startLoopsIfNeeded() }
        if let aOut = audioOutput {
            let clock = aOut.currentTimeSeconds
            _ = renderer.presentedFrameCount(clockSeconds: clock)
            publishClockSample(clock)
        }
        sampleResidentRanges()
        updateTimeTimer()
    }

    private func startLoopsIfNeeded() {
        guard !demuxLoopStarted else { return }
        audioOutput?.attachVideoLayer(renderer.displayLayer)
        demuxLoopStarted = true
        startDemuxLoop()
    }

    nonisolated private func presentFirstFrameUnderPause(pts: Double, generation: UInt64) {
        Task { @MainActor [weak self] in
            guard let self, !self.stopRequested, !self.isPlaying, self.pausedByHost,
                  generation == self.seekGeneration, let aOut = self.audioOutput else { return }
            let clock = aOut.currentTimeSeconds
            let anchor = PausedFirstFrame.presentationAnchor(framePTS: pts, clockArmed: self.clockArmed, clockSeconds: clock)
            if let anchor { aOut.seekClock(to: CMTime(seconds: anchor, preferredTimescale: 90000), rate: 0) }
            self.schedulePausedTickIfIdle()
            EngineLog.emitLazy("[SWHost] #104 first frame in under the pause: pts=\(String(format: "%.3f", pts))s clock=\(String(format: "%.3f", clock))s"
                + (anchor != nil ? ", stopped clock moved onto the frame" : ", presented where the clock stands"), category: .swPlayback)
        }
    }

    nonisolated static func liveEndIsSeam(isLive: Bool, sourceEndedAtSeam: Bool) -> Bool { isLive && sourceEndedAtSeam }

    fileprivate func finishAtEndOfMedia() {
        heldEndOfMedia = HeldEndOfMedia(); parkClockAtEndOfMedia(); publishDidReachEnd(); isPlaying = false; updateTimeTimer()
    }

    private func parkClockAtEndOfMedia() {
        guard !didParkClockAtEnd else { return }
        didParkClockAtEnd = true
        guard clockArmed, let aOut = audioOutput else {
            rate = 0
            return
        }
        let tail = SoftwareEndOfMediaClock.tailPlayoutSeconds(clockSeconds: aOut.currentTimeSeconds, lastAudioPts: demuxDiag.snapshot.lastAudioPts)
        guard tail > 0 else { return parkClockNow() }
        let target = aOut.currentTimeSeconds + tail, generation = seekGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(tail * 1_000_000_000))
            guard let self, self.admitsRead(generation: generation) else { return }
            self.parkClockNow(notAfter: target)
        }
    }

    private func parkClockNow(notAfter latest: Double = .infinity) {
        guard !stopRequested, let aOut = audioOutput else { return }
        aOut.pause(notAfter: latest)
        rate = 0
        publishClockSample(aOut.currentTimeSeconds)
        EngineLog.emitLazy("[SWHost] end of media: clock parked at \(String(format: "%.3f", aOut.currentTimeSeconds))s", category: .swPlayback)
        updateTimeTimer()
    }

    // MARK: - Background audio, video session & flush recovery

    func enterBackgroundAudioOnly() {
        guard !backgroundAudioOnly else { return }
        backgroundAudioOnly = true
        videoReadySignal.disarm()
        // Video no longer gates playback and no more frames will signal readiness.
        audioOutput?.notifyVideoPrerollProgress()
        EngineLog.emitLazy("[SWHost] background audio-only: dropping video, audio keeps playing", category: .swPlayback)
    }

    func exitBackgroundAudioOnly() {
        videoSessionRetry.reset()
        if backgroundAudioOnly {
            audioReadySignal.disarm()
            flushVideoForRecovery(removingDisplayedImage: true)
            let rebuilt = (videoDecoder as? any VideoSessionRebuilding)?.rebuildSession()
            if rebuilt == false { videoSessionRecoveryOwed = true }
            if rebuilt == true { videoSessionRetry.reset() }
            backgroundAudioOnly = false
            EngineLog.emitLazy("[SWHost] background audio-only left, video resumes at the next keyframe"
                + (rebuilt.map { ", hardware session rebuilt=\($0)" } ?? ""), category: .swPlayback)
        }
        let repositioned = videoSessionRecoveryOwed ? recoverVideoSession() : false
        if videoQueueFlushOwed {
            videoQueueFlushOwed = false
            if !repositioned { handleFlushTrigger(.videoQueueRequiresFlush) }
        }
    }

    private func handleVideoSessionLost() {
        guard !stopRequested else { return }
        if backgroundAudioOnly {
            videoSessionRecoveryOwed = true
            EngineLog.emitLazy("[SWHost] AE#739 video session lost in the background, recovery owed to the foreground return", category: .swPlayback)
            return
        }
        recoverVideoSession()
    }

    private func handleKeyframeWhileSessionLost() {
        guard !stopRequested, !backgroundAudioOnly, !appInBackground else { return }
        if case .retry(let attempt) = videoSessionRetry.onKeyframe(owed: videoSessionRecoveryOwed, now: ProcessInfo.processInfo.systemUptime) {
            EngineLog.emitLazy("[SWHost] AE#739 video session still lost at a keyframe, rebuild retry \(attempt)", category: .swPlayback)
            recoverVideoSession()
        }
    }

    func noteAppInBackground(_ inBackground: Bool) {
        if appInBackground && !inBackground { videoSessionRetry.reset() }
        appInBackground = inBackground
    }

    @discardableResult
    private func recoverVideoSession() -> Bool {
        guard !stopRequested, let hw = videoDecoder as? any VideoSessionRebuilding else { videoSessionRecoveryOwed = false; return false }
        guard hw.rebuildSession() else { videoSessionRecoveryOwed = true; return false }
        videoSessionRecoveryOwed = false; videoSessionRetry.reset()
        if isLive && dvrRing == nil {
            EngineLog.emitLazy("[SWHost] AE#739 video session rebuilt on a live source, resuming at the next keyframe", category: .swPlayback)
            return false
        }
        let target = recoveryPlayheadSeconds()
        EngineLog.emitLazy("[SWHost] AE#739 video session rebuilt, repositioning to the playhead at \(String(format: "%.3f", target))s", category: .swPlayback)
        Task { @MainActor [weak self] in await self?.seek(to: target) }
        return true
    }

    private var flushRecoveryPending = false, videoQueueFlushOwed = false
    private(set) var flushRecoveriesCompleted = 0
    private var lastVideoRecovery: (action: FlushRecoveryPolicy.Action, presentedFrames: Int)?
    private var lastRepositionUptime: Double? = nil, repositionBackoffSeconds = FlushRecoveryPolicy.repositionBackoffSeconds
    private var audioRendererWasFailed = false, audioFlushUptimes: [Double] = []
    private(set) var flushRecoveryLog: [(trigger: FlushRecoveryTrigger, action: FlushRecoveryPolicy.Action)] = []
    fileprivate let keyframeLedger = SWKeyframeLedger()

    private func flushRecoveryState() -> FlushRecoveryPolicy.State {
        var s = FlushRecoveryPolicy.State()
        s.stopRequested = stopRequested; s.hasSource = demuxer != nil && isReady && failure == nil
        s.seekInFlight = seekInFlight; s.recoveryPending = flushRecoveryPending; s.backgroundAudioOnly = backgroundAudioOnly
        let clock = audioOutput?.currentTimeSeconds ?? .nan
        s.firstFramePresented = renderer.acceptedFrameCount > 0; s.canReposition = !(isLive && dvrRing == nil)
        if let last = lastVideoRecovery {
            s.framesPresentedSinceLastVideoRecovery = renderer.presentedFrameCount(clockSeconds: clock) - last.presentedFrames
            s.lastVideoRecovery = last.action
        }
        s.repositionBackoffSeconds = repositionBackoffSeconds
        let now = ProcessInfo.processInfo.systemUptime
        if let at = lastRepositionUptime { s.secondsSinceLastReposition = now - at }
        audioFlushUptimes.removeAll { now - $0 >= FlushRecoveryPolicy.audioFlushWindowSeconds }
        s.audioFlushesInWindow = audioFlushUptimes.count
        let fedUntil = Self.diagAudioMarker(demuxLoopPts: demuxDiag.snapshot.lastAudioPts,
                                            dvrPumpPts: audioLookahead.lastFedAudioPTS, isDVRSession: isLive && dvrRing != nil)
        s.audioLeadSeconds = fedUntil.isFinite && clock.isFinite ? max(0, fedUntil - clock) : 0
        if clock.isFinite, let keyframe = keyframeLedger.nextKeyframe { s.videoGapSeconds = max(0, keyframe - clock) }
        return s
    }

    private func recoveryPlayheadSeconds() -> Double {
        if !isLive, let raw = audioOutput?.currentTimeSeconds, raw.isFinite, raw >= 0 {
            let zero = clockSessionZero; return zero > 0 ? max(0, raw - zero) : raw
        }
        return currentTime
    }

    private func flushVideoForRecovery(removingDisplayedImage: Bool) {
        keyframeLedger.requireKeyframe()
        let clock = audioOutput?.currentTimeSeconds
        let threshold = clock.flatMap { $0.isFinite && $0 >= 0 ? CMTime(seconds: $0, preferredTimescale: 90000) : nil }
        videoDecoder.flush(); settleFramePipeline()
        renderer.flush(removingDisplayedImage: removingDisplayedImage, skipThreshold: threshold)
        if let threshold { videoDecoder.skipUntilPTS = threshold }
        keyframeLedger.requireKeyframe(); signalDemux()
    }

    @discardableResult
    func handleFlushTrigger(_ trigger: FlushRecoveryTrigger) -> FlushRecoveryPolicy.Action {
        let state = flushRecoveryState()
        let action = FlushRecoveryPolicy.decide(trigger, state)
        guard action != .ignore else { return action }
        flushRecoveryLog.append((trigger, action))
        if flushRecoveryLog.count > 16 { flushRecoveryLog.removeFirst(flushRecoveryLog.count - 16) }
        if action == .reposition || action == .flushVideoOnly {
            lastVideoRecovery = (action, renderer.presentedFrameCount(clockSeconds: audioOutput?.currentTimeSeconds ?? .nan))
            if action == .reposition { lastRepositionUptime = ProcessInfo.processInfo.systemUptime }
        }
        switch action {
        case .ignore: break
        case .deferToForeground:
            videoQueueFlushOwed = true
            EngineLog.emitLazy("[SWHost] flush recovery (\(trigger.rawValue)): video not wanted now, paid on the foreground return", category: .swPlayback)
        case .flushVideoOnly:
            flushVideoForRecovery(removingDisplayedImage: false)
            EngineLog.emitLazy("[SWHost] flush recovery (\(trigger.rawValue)): video queue and decoder flushed, resuming at the next keyframe"
                + (state.canReposition ? "" : " (live, no rewind)"), category: .swPlayback)
        case .flushAudioOnly:
            audioFlushUptimes.append(ProcessInfo.processInfo.systemUptime)
            audioOutput?.flush(); demuxDiag.audioQueueEmptied(); signalDemux()
            EngineLog.emitLazy("[SWHost] flush recovery (\(trigger.rawValue)): audio queue flushed", category: .swPlayback)
        case .reposition:
            let target = recoveryPlayheadSeconds()
            flushRecoveryPending = true
            EngineLog.emitLazy("[SWHost] flush recovery (\(trigger.rawValue)): repositioning to the playhead at \(String(format: "%.3f", target))s (next keyframe \(state.videoGapSeconds.map { String(format: "%.1fs", $0) } ?? "not read") ahead, audio lead \(String(format: "%.1fs", state.audioLeadSeconds)))", category: .swPlayback)
            Task { @MainActor [weak self] in
                await self?.seek(to: target)
                self?.flushRecoveryPending = false; self?.flushRecoveriesCompleted += 1
            }
        }
        return action
    }

    func pollAudioRendererStatus(_ status: AVQueuedSampleBufferRenderingStatus) {
        guard status == .failed else { audioRendererWasFailed = false; return }
        guard !audioRendererWasFailed else { return }
        if handleFlushTrigger(.audioRendererFailed) != .ignore { audioRendererWasFailed = true }
    }

    func setRate(_ newRate: Float) {
        if newRate == 0 { pause(); return }
        lastRate = newRate; rate = newRate
        if clockArmed, isPlaying { audioOutput?.setRate(newRate) }
    }
    var resumeRateForTesting: Float { lastRate }
    func setAudioDelay(_ seconds: Double) { audioDelaySeconds = seconds; audioOutput?.setPresentationOffset(seconds: seconds) }
    func setResumeRate(_ rate: Float) { if rate != 0 { lastRate = rate } }

    #if DEBUG
    nonisolated(unsafe) var beforeVODRebufferPauseForTesting: (@Sendable (Bool) -> Void)?
    func stallClockForTesting() -> Bool { guard let aOut = audioOutput, clockArmed else { return false }; aOut.pause(); return true }
    var clockRateForTesting: Float? { audioOutput?.rate }
    func installClockOutputForTesting(_ output: AudioOutput, armed: Bool = false) {
        audioOutput = output; prerollOutput.withLockUnchecked { $0.value = output }; clockArmed = armed
    }
    var endOfMediaOwedOnPlayForTesting: Bool { heldEndOfMedia.isPending }
    func finishClockOutputForTesting() { publishDidReachEnd(); isPlaying = false; updateTimeTimer() }
    func invalidateVideoSessionForTesting() -> Bool {
        #if DualLayerDolbyVision
        if let dual = videoDecoder as? DualLayerVideoDecoder { dual.invalidateSessionsForTesting(); return true }
        #endif
        guard let hw = videoDecoder as? HardwareVideoDecoder else { return false }
        hw.invalidateSessionForTesting(); return true
    }
    var videoQueueFlushOwedForTesting: Bool { videoQueueFlushOwed }
    var audioRendererForTesting: AVSampleBufferAudioRenderer? { audioOutput?.renderer }
    var videoRendererForTesting: SampleBufferRenderer { renderer }
    var directLiveReadAheadForTesting: DirectLiveAudioReadAhead? { directLiveReadAhead }
    func observeDeliveredAudioForTesting(_ observer: @escaping @Sendable () -> Void) { audioOutput?.afterRendererEnqueueForTesting = observer }
    var keyframeLedgerForTesting: SWKeyframeLedger { keyframeLedger }
    func setLiveForTesting(_ live: Bool) { isLive = live }
    func setVideoDecoderForTesting(_ decoder: any VideoDecodingPipeline) { videoDecoder = decoder }
    func seekClockForTesting(to seconds: Double) {
        audioOutput?.seekClock(to: CMTime(seconds: seconds, preferredTimescale: 90000), rate: 0)
        schedulePausedTickIfIdle()
    }
    func setAudioFedUntilForTesting(_ pts: Double) { demuxDiag.update(lastAudioPts: pts, parked: 0, rebuffering: false, generation: .max) }
    func setAudioFedUntilUnderCurrentGenerationForTesting(_ pts: Double) { demuxDiag.update(lastAudioPts: pts, parked: 0, rebuffering: false, generation: seekGeneration) }
    var audioFedUntilForTesting: Double { demuxDiag.snapshot.lastAudioPts }
    var parkedVideoCountForTesting: Int { demuxDiag.snapshot.parked }
    var recoveryPendingForTesting: Bool { flushRecoveryPending }
    func setRepositionBackoffForTesting(_ seconds: Double) { repositionBackoffSeconds = seconds }
    var audioAutomaticFlushCountForTesting: Int? { audioOutput?.automaticFlushCount }
    var loopsStartedForTesting: Bool { demuxLoopStarted }
    func setVideoSessionRecoveryOwedForTesting() { videoSessionRecoveryOwed = true }
    func keyframeWhileSessionLostForTesting() { handleKeyframeWhileSessionLost() }
    func spendVideoSessionRetriesForTesting() {
        var policy = VideoSessionRetryPolicy()
        for i in 0..<VideoSessionRetryPolicy.maxAttempts { _ = policy.onKeyframe(owed: true, now: Double(i) * VideoSessionRetryPolicy.minSpacing) }
        videoSessionRetry = policy
    }
    var videoSessionRetryAttemptsForTesting: Int { videoSessionRetry.attempts }
    var appInBackgroundForTesting: Bool { appInBackground }
    #endif

    // MARK: - Keyframe snap & seek

    @discardableResult
    private func refreshSnapKeyframes(priority: TaskPriority = .utility) -> Task<Void, Never>? {
        guard snapsSeeksToKeyframes, let dem = demuxer else { return nil }
        let idx = videoStreamIndex, tb = videoTimeBaseSeconds
        return Task { [weak self] in
            let keys = await BlockingWork.detached(priority: priority) { dem.indexedKeyframes(streamIndex: idx).map { Double($0) * tb }.sorted() }.value
            guard let self, self.demuxer === dem else { return }
            if keys.count != self.snapKeyframeSeconds.count {
                EngineLog.emitLazy("[SWHost] keyframe-snapped seeks: \(keys.count) indexed keyframes", category: .swPlayback)
            }
            self.snapKeyframeSeconds = keys
        }
    }

    func keyframeLanding(forSession seconds: Double) -> Double? {
        guard snapsSeeksToKeyframes, !isLive else { return nil }
        let source = SWClockAnchorPolicy.sourceSeconds(forSession: seconds, sessionZeroSeconds: clockSessionZero)
        guard let snapped = SWKeyframeSnap.snappedSeconds(
            target: source, current: sourceClockSeconds,
            keyframes: SWKeyframeSnap.candidates(retained: vodPacketReadAhead?.retainedKeyframeSeconds ?? [], indexed: snapKeyframeSeconds)) else { return nil }
        EngineLog.emitLazy("[SWHost] seek snapped to keyframe target_s=\(String(format: "%.3f", source)) keyframe_s=\(String(format: "%.3f", snapped))", category: .swPlayback)
        return seconds + snapped - source
    }

    private func landClock(at targetTime: CMTime, resume: Bool) {
        videoDecoder.skipUntilPTS = targetTime
        renderer.setSkipThreshold(targetTime)
        if resume { audioOutput?.seekClock(to: targetTime, rate: lastRate) }
        else { audioOutput?.seekClock(to: targetTime, rate: 0); pausedByHost = true }
        holdForLandedFrame(paused: !resume, minimumPTS: targetTime.seconds)
        clockArmed = true
    }

    @discardableResult
    func seek(to seconds: Double, snapped: Bool = false) async -> Demuxer.RepositionOutcome {
        guard !stopRequested else { return .superseded }
        guard failure == nil, let dem = demuxer else { return .stalled }
        bumpSeekGeneration()
        let generation = seekGeneration
        pausedBeforeFirstFrame = false; residentRangePublication.invalidate()
        didReachEnd = false; heldEndOfMedia = HeldEndOfMedia(); didParkClockAtEnd = false; didEmitParkedDiag = false
        let packetSource = vodPacketReadAhead
        let sourceSeconds = SWClockAnchorPolicy.sourceSeconds(forSession: seconds, sessionZeroSeconds: clockSessionZero)
        let cacheGeneration = packetSource?.beginSeek(to: sourceSeconds)
        let wasPlaying = SeekResumeIntent.resolve(isPlaying: isPlaying, seekInFlight: seekInFlight, inFlightIntent: inFlightSeekResumeIntent)
        inFlightSeekResumeIntent = wasPlaying; isPlaying = false

        videoDecoder.flush(); settleFramePipeline(); audioDecoder?.flush()
        renderer.flush(removingDisplayedImage: false); audioOutput?.flush()
        demuxDiag.audioFlushed(generation: generation); keyframeLedger.reset()

        if isLive, let ring = dvrRing {
            let targetSource = self.sourceSeconds(forSession: seconds)
            landClock(at: CMTime(seconds: targetSource, preferredTimescale: 90000), resume: wasPlaying)
            let seq = ring.seq(forKeyframeAtOrBefore: targetSource) ?? ring.firstKeyframeSeq() ?? ring.seqBounds.first
            setFeedCursor(seq)
            EngineLog.emitLazy("[SWHost] DVR rewind: targetSession=\(String(format: "%.2f", seconds)) targetSource=\(String(format: "%.2f", targetSource)) -> cursor seq=\(seq)", category: .swPlayback)
            publishClock(current: seconds, source: targetSource)
            if wasPlaying { isPlaying = true }
            noteSeekSettled(generation); updateTimeTimer()
            return .landed
        }

        publishClock(current: seconds, source: sourceClockSeconds)
        seekInFlight = true
        let targetTime = CMTime(seconds: sourceSeconds, preferredTimescale: 90000)
        videoDecoder.skipUntilPTS = targetTime; renderer.setSkipThreshold(targetTime)

        var cacheHit = false
        if let packetSource, let cacheGeneration {
            let prep = await BlockingWork.detached(priority: .userInitiated) { try packetSource.prepareSeek(cacheGeneration, to: sourceSeconds, snapped: snapped) }.result
            guard seekGeneration == generation, !stopRequested else { return .superseded }
            switch prep {
            case .success(let hit):
                cacheHit = hit
                if !hit { publishResidentRanges([]) }
                EngineLog.emitLazy("[SWHost] packet cache seek generation=\(generation) result=\(hit ? "hit" : "miss") target_s=\(String(format: "%.3f", sourceSeconds)) resident_bytes=\(packetSource.snapshot.residentBytes)", category: .swPlayback)
            case .failure(SoftwarePacketReadAhead.ReadError.interrupted), .failure(SoftwarePacketReadAhead.ReadError.closed):
                return .superseded
            case .failure:
                seekInFlight = false; packetSource.close(); publishResidentRanges([]); noteSeekSettled(generation)
                EngineLog.emitLazy("[SWHost] packet cache seek generation=\(generation) result=error", category: .swPlayback)
                publishFailure(PlaybackErrorInfo(kind: .softwarePipelineFailed, message: "Playback cache could not reposition."))
                return .stalled
            }
        }
        let outcome: Demuxer.RepositionOutcome = cacheHit ? .landed
            : await reposition(dem, sourceSeconds, Self.seekBudgetSeconds, seekQueue, { [weak self] in self?.seekGeneration != generation || (self?.stopRequested ?? true) })
        guard seekGeneration == generation, !stopRequested, outcome != .superseded else { return .superseded }
        seekInFlight = false
        EngineLog.emitLazy("[SWReposition] flags=\(outcome == .landed ? 2 : 3)", category: .swPlayback)
        guard outcome == .landed else {
            isPlaying = false; pausedByHost = true; audioOutput?.setPlaybackEnabled(false)
            let restored = clockSessionZero > 0 ? max(0, sourceClockSeconds - clockSessionZero) : sourceClockSeconds
            publishClock(current: restored, source: sourceClockSeconds)
            packetSource?.close(); publishResidentRanges([]); noteSeekSettled(generation)
            publishFailure(PlaybackErrorInfo(kind: .softwarePipelineFailed, message: "Playback source could not reposition."))
            return .stalled
        }

        landClock(at: targetTime, resume: inFlightSeekResumeIntent)
        publishClock(current: seconds, source: sourceSeconds)
        if inFlightSeekResumeIntent { isPlaying = true }
        noteSeekSettled(generation)
        if let cacheGeneration { packetSource?.endSeek(cacheGeneration, sourceClock: sourceSeconds) }
        refreshSnapKeyframes(); sampleResidentRanges(); updateTimeTimer()
        return outcome
    }

    private func holdForLandedFrame(paused: Bool, minimumPTS: Double) {
        guard paused else { pausedBeforeFirstFrame = false; return }
        guard !stopRequested, PausedFirstFrame.holdsAfterPausedLanding(
            loopsStarted: demuxLoopStarted, hasVideo: videoStreamIndex >= 0 && !backgroundAudioOnly) else { return }
        armPausedSeekFrame(generation: seekGeneration, minimumPTS: minimumPTS)
        EngineLog.emitLazy("[SWHost] AE#1023 paused landing: the loops read at a stopped clock until the landed frame presents", category: .swPlayback)
    }

    // MARK: - Scrub stills & ring packet feed

    func releaseStillDecoder() async {
        guard let extractor = stillExtractorSlot.release() else { return }
        _ = stillRequests.next()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in stillQueue.async { extractor.close(); c.resume() } }
    }

    private func resolveStillExtractor() -> SoftwareStillExtractor? {
        stillExtractorSlot.resolve { () -> SoftwareStillExtractor? in
            guard let dem = demuxer, let stream = dem.stream(at: videoStreamIndex) else {
                EngineLog.emitLazy("[SWHost] #544 still extractor unavailable (no video stream)", category: .swPlayback)
                return nil
            }
            do {
                var cfg = deinterlaceConfig; cfg.inverseTelecine = false; cfg.decomb = false
                let built = try SoftwareStillExtractor(stream: stream, videoStreamIndex: videoStreamIndex,
                                                       timeBaseSeconds: videoTimeBaseSeconds, deinterlace: cfg)
                EngineLog.emitLazy("[SWHost] #595 still extractor built on request", category: .swPlayback)
                return built
            } catch {
                EngineLog.emitLazy("[SWHost] #544 still extractor unavailable (\(error))", category: .swPlayback)
                return nil
            }
        }
    }

    private func enqueueStill<T>(_ work: @escaping @Sendable (@escaping @Sendable () -> Bool) -> T?) async -> T? {
        let requests = stillRequests, ticket = requests.next()
        return await withCheckedContinuation { (continuation: CheckedContinuation<UncheckedSendable<T?>, Never>) in
            stillQueue.async {
                let superseded: @Sendable () -> Bool = { ticket != requests.latest }
                guard !superseded() else { continuation.resume(returning: UncheckedSendable(nil)); return }
                continuation.resume(returning: UncheckedSendable(work(superseded)))
            }
        }.value
    }

    func scrubPreviewFrame(atSessionSeconds seconds: Double, refined: Bool, maxWidth: Int,
                           isCancelled: @escaping @Sendable () -> Bool) async -> ScrubFrame? {
        guard let extractor = resolveStillExtractor() else { return nil }
        let source = sourceSeconds(forSession: seconds), ring = isLive ? dvrRing : nil, cache = isLive ? nil : vodPacketReadAhead
        return await enqueueStill { superseded -> ScrubFrame? in
            let cancelled: () -> Bool = { isCancelled() || superseded() }
            guard !cancelled() else { return nil }
            var actual: Double? = nil, didRefine = false, sourceRange: Range<Double>? = nil
            let report: (Double, Bool) -> Void = { actual = $0; didRefine = $1 }
            let reportRange: (Range<Double>) -> Void = { sourceRange = $0 }
            let image: CGImage?
            if let ring {
                image = extractor.still(from: ring, targetPts: source, maxWidth: maxWidth, precise: refined,
                                        isCancelled: cancelled, reportTime: report, reportRange: reportRange)
            } else if let cache, let run = cache.stillRun(atSeconds: source, maxPackets: 900, maxSpanSeconds: 12, reorderTail: 16, isCancelled: cancelled) {
                image = extractor.still(from: run, targetPts: source, maxWidth: maxWidth, precise: refined,
                                        isCancelled: cancelled, reportTime: report, reportRange: reportRange)
            } else { image = nil }
            guard let image, let actual, actual.isFinite, !cancelled() else { return nil }
            return ScrubFrame(image: image, actualSeconds: seconds + actual - source, refined: didRefine,
                              validRange: sourceRange.map { (seconds + $0.lowerBound - source)..<(seconds + $0.upperBound - source) })
        }
    }

    func liveScrubStill(atSessionSeconds seconds: Double, maxWidth: Int) async -> CGImage? {
        guard isLive, let ring = dvrRing, let extractor = resolveStillExtractor() else { return nil }
        let target = sourceSeconds(forSession: seconds)
        return await enqueueStill { _ in extractor.still(from: ring, targetPts: target, maxWidth: maxWidth) }
    }

    var servesPacketCacheStills: Bool { !isLive && vodPacketReadAhead != nil }
    private(set) var videoYieldsStills = true

    func vodScrubStill(atSessionSeconds seconds: Double, maxWidth: Int) async -> CGImage? {
        guard !isLive, let cache = vodPacketReadAhead, let extractor = resolveStillExtractor() else { return nil }
        let target = sourceSeconds(forSession: seconds), lim = SoftwareStillExtractor.Limits.vod
        return await enqueueStill { _ -> CGImage? in
            guard let run = cache.stillRun(atSeconds: target, maxPackets: lim.maxPackets,
                                           maxSpanSeconds: lim.maxSpanSeconds, reorderTail: lim.reorderTail) else { return nil }
            return extractor.still(from: run, targetPts: target, maxWidth: maxWidth)
        }
    }

    @discardableResult
    nonisolated static func feedRingPacket(
        _ pkt: PacketRingBuffer.Packet, videoDecoder: any VideoDecodingPipeline, audioDecoder: (any SoftwareAudioProducing)?,
        audioOutput: AudioOutput?, videoStreamIndex: Int32, audioStreamIndex: Int32,
        videoTimeBaseSeconds: Double, audioTimeBaseSeconds: Double,
        audioTapSink: (@Sendable (CMSampleBuffer) -> Void)?, audioEpoch: UInt64, videoEpoch: UInt64? = nil,
        noteDecodeGeneration: @Sendable () -> Void
    ) -> Bool {
        let tbSec = pkt.isVideo ? videoTimeBaseSeconds : audioTimeBaseSeconds
        guard tbSec > 0, !pkt.bytes.isEmpty, let p = trackedPacketAlloc() else { return false }
        var avPkt: UnsafeMutablePointer<AVPacket>? = p
        defer { trackedPacketFree(&avPkt) }
        guard av_new_packet(p, Int32(pkt.bytes.count)) >= 0 else { return false }
        pkt.bytes.withUnsafeBytes { if let base = $0.baseAddress, let dst = p.pointee.data { memcpy(dst, base, pkt.bytes.count) } }
        p.pointee.pts = SourceTimestampBounds.roundedTicks(pkt.pts / tbSec) ?? Int64.min
        p.pointee.dts = p.pointee.pts
        p.pointee.flags = pkt.isKeyframe ? AV_PKT_FLAG_KEY : 0
        p.pointee.stream_index = pkt.isVideo ? videoStreamIndex : audioStreamIndex
        if pkt.isVideo { noteDecodeGeneration(); videoDecoder.decode(packet: p, epoch: videoEpoch); return false }
        guard let aDec = audioDecoder, let aOut = audioOutput else { return false }
        var enqueued = false
        for buf in aDec.decode(packet: p) {
            guard aOut.enqueue(sampleBuffer: buf, ifEpoch: audioEpoch) else { return enqueued }
            audioTapSink?(buf); enqueued = true
        }
        return enqueued
    }

    // MARK: - Stop & volume

    func stop() { stopDetachingDemuxer()?.close() }

    func stopDetachingDemuxer() -> Demuxer? {
        demuxer?.markClosed(); stopRequested = true
        videoReadySignal.disarm(); audioReadySignal.disarm()
        pausedBeforeFirstFrame = false; isPlaying = false
        publishRebuffering(false); publishRebufferProgressValue(nil)
        seekInFlight = false; videoQueueFlushOwed = false; noteSeekSettled(seekGeneration)
        stopTimeUpdates(); growingReader = nil
        residentRangePublication.invalidate(); publishResidentRanges([])
        vodPacketReadAhead?.close(); vodPacketReadAhead = nil
        directLiveReadAhead?.close(); directLiveReadAhead = nil
        renderer.subtitleCompositor.reset()
        if let extractor = stillExtractorSlot.reset() { stillQueue.async { extractor.close() } }
        dvrRing?.close(); dvrRing = nil
        liveAudioSelection = nil; liveAlternateAudioStreams = [:]; liveReferenceAudioStreamIndex = -1
        retentionClaims.forEach { $0.release() }; retentionClaims.removeAll()
        liveEdge.withLock { $0 = LiveEdgeState() }
        prerollOutput.withLockUnchecked { $0.value = nil }
        if let aOut = audioOutput { aOut.stop(); aOut.detachVideoLayer(renderer.displayLayer) }
        audioOutput = nil; audioDecoder?.close(); audioDecoder = nil
        videoDecoder.close(); settleFramePipeline(); renderer.flush()
        let held = demuxer; demuxer = nil
        publishReady(false); disarmReadyForDisplayObserver(); isVideoReadyForDisplay = false
        return held
    }

    var volume: Float = 1.0 { didSet { audioOutput?.volume = volume } }

    // MARK: - Demux loops (VOD & Live DVR)

    private func startDemuxLoop() {
        guard let dem = demuxer else { return }
        let readGateBudget = SoftwareReadGateBudget(
            audioReadLeadSeconds: dem.dashInterleaveLeadSeconds, videoSubsegmentSeconds: dem.dashVideoSubsegmentSeconds,
            frameRate: dem.stream(at: videoStreamIndex).flatMap { AetherEngine.detectFrameRate(stream: $0) })
        if readGateBudget != .ordinary {
            EngineLog.emitLazy("[SWHost] AE#1079 read gate sized to the DASH interleave: audio lead \(String(format: "%.1f", readGateBudget.audioLeadSeconds)) s, parked video cap \(readGateBudget.parkedVideoCap)", category: .swPlayback)
        }
        let directLiveSource = directLiveReadAhead
        let ctx = DemuxContext(host: self, demuxer: dem, readAhead: directLiveSource?.packets ?? vodPacketReadAhead,
                               directLiveSource: directLiveSource, readGateBudget: readGateBudget)

        if isLive, let ring = dvrRing {
            let alternateAudio = LiveAudioSelection.alternateStreams(
                audioTracks: dem.audioTrackInfos().compactMap { info -> (Int32, Double)? in
                    let idx = Int32(info.id)
                    guard let tb = dem.stream(at: idx)?.pointee.time_base, tb.den > 0 else { return nil }
                    return (idx, Double(tb.num) / Double(tb.den))
                }, reference: audioStreamIndex)
            let audioSelection = LiveAudioSelection(streamIndex: audioStreamIndex, decoder: audioDecoder, timeBaseSeconds: audioTimeBaseSeconds)
            liveAudioSelection = audioSelection; liveAlternateAudioStreams = alternateAudio; liveReferenceAudioStreamIndex = audioStreamIndex
            if !alternateAudio.isEmpty {
                EngineLog.emitLazy("[SWHost] AE#1100 live ring also stores audio streams \(alternateAudio.keys.sorted()) beside stream \(audioStreamIndex), so an audio pick switches in place without reopening the source", category: .swPlayback)
            }
            let recordingTap: @Sendable (UnsafeMutablePointer<AVPacket>) -> Void = { [weak self] in self?.tapForRecording($0) }
            demuxQueue.async {
                Self.runLiveReaderLoop(
                    demuxer: dem, videoStreamIndex: ctx.videoStreamIndex, audioStreamIndex: ctx.audioStreamIndex,
                    condition: ctx.condition, ring: ring, videoTimeBaseSeconds: ctx.videoTimeBaseSeconds,
                    audioTimeBaseSeconds: ctx.audioTimeBaseSeconds, alternateAudioStreams: alternateAudio,
                    noteEdge: { ctx.noteEdge($0) }, noteSound: { [weak self] in self?.noteLiveSound(stream: $0) },
                    readerMayAdvance: { [weak self] in self.map { !$0.dvrRecoveryPending && !$0.seekWindowOpen } ?? false },
                    stopRequested: { ctx.stopRequested }, onError: { ctx.onError($0, generation: ctx.seekGeneration) },
                    onSourceEnded: { [weak self] in self?.sourceEnded = true },
                    subtitleStreamIndices: ctx.subtitleStreamIndices, subtitleTimeBases: ctx.subtitleTimeBases,
                    splitDisplaySetSubtitleStreamIndices: ctx.splitDisplaySetSubtitleStreamIndices,
                    subtitleTapSink: { ctx.subtitleTapSink }, recordingTap: recordingTap, playedMedia: ctx.playedMedia,
                    failsWhenPictureIsLost: ctx.liveSourcePlacesStart)
            }
            feedQueue.async { Self.runLiveFeederLoop(ctx: ctx, ring: ring, audioSelection: audioSelection) }
            return
        }
        demuxQueue.async { Self.runDemuxLoop(ctx: ctx) }
    }

    nonisolated private static func foldPacketTimestamps(
        _ packet: UnsafeMutablePointer<AVPacket>, isVideo: Bool, isAudio: Bool, alternateAudioTB: Double? = nil,
        videoTB: Double, audioTB: Double, fold: inout LiveTimelineFold, loggedSeamCount: inout Int,
        route: String, onVideoSeam: (() -> Void)? = nil
    ) {
        let foldStream: LiveTimelineFold.Stream = (isAudio || alternateAudioTB != nil) ? .audio : .video
        if (isVideo || isAudio), packet.pointee.pts != Int64.min {
            let tbSec = foldStream == .video ? videoTB : audioTB
            if tbSec > 0, let seam = fold.observe(foldStream, rawSeconds: Double(packet.pointee.pts) * tbSec) {
                if seam.stream == .video { onVideoSeam?() }
                if loggedSeamCount < LiveTimelineFold.loggedSeamCap {
                    loggedSeamCount += 1
                    EngineLog.emitLazy(LiveTimelineFold.logLine(seam, number: loggedSeamCount, route: route), category: .swPlayback)
                }
            }
        }
        let offsetSec = fold.offsetSeconds(for: foldStream)
        if offsetSec != 0 {
            let tbSec = isVideo ? videoTB : (alternateAudioTB ?? audioTB)
            if tbSec > 0 {
                let offsetTicks = SourceTimestampBounds.roundedTicks(offsetSec / tbSec)
                packet.pointee.pts = SourceTimestampBounds.shifted(packet.pointee.pts, back: offsetTicks)
                packet.pointee.dts = SourceTimestampBounds.shifted(packet.pointee.dts, back: offsetTicks)
            }
        }
    }

    nonisolated static func runLiveReaderLoop(
        demuxer: Demuxer, videoStreamIndex: Int32, audioStreamIndex: Int32, condition: NSCondition,
        ring: PacketRingBuffer, videoTimeBaseSeconds: Double, audioTimeBaseSeconds: Double,
        alternateAudioStreams: [Int32: Double] = [:], noteEdge: @Sendable (Double) -> Void,
        noteSound: @Sendable (Int32) -> Void = { _ in },
        readerMayAdvance: @Sendable () -> Bool = { true }, stopRequested: @Sendable () -> Bool,
        onError: @Sendable (String) -> Void, onSourceEnded: @Sendable () -> Void,
        subtitleStreamIndices: Set<Int32> = [], subtitleTimeBases: [Int32: AVRational] = [:],
        splitDisplaySetSubtitleStreamIndices: Set<Int32> = [],
        subtitleTapSink: @Sendable () -> ((@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational, Bool) -> Void)?) = { nil },
        recordingTap: @escaping @Sendable (UnsafeMutablePointer<AVPacket>) -> Void = { _ in },
        playedMedia: PlayedMediaLedger? = nil, failsWhenPictureIsLost: Bool = false
    ) {
        var pictureLoss = LivePictureLoss()
        var timelineFold = LiveTimelineFold(), loggedSeamCount = 0, lastSeenExtradata: Data? = nil
        let replayReader = LiveReplayPacketReader(videoIndex: videoStreamIndex, audioIndex: audioStreamIndex,
                                                  videoTimeBase: videoTimeBaseSeconds, audioTimeBase: audioTimeBaseSeconds)
        func awaitAdmission() -> Bool {
            condition.lock(); while !readerMayAdvance() && !stopRequested() { condition.wait() }; condition.unlock()
            return !stopRequested()
        }
        defer { condition.lock(); condition.broadcast(); condition.unlock() }

        func readerIteration() -> Bool {
            let packet: UnsafeMutablePointer<AVPacket>?
            do {
                guard awaitAdmission() else { return false }
                packet = try replayReader.read(isCurrent: { !stopRequested() }) { try demuxer.readPacket() }
            } catch {
                if stopRequested() { return false }
                EngineLog.emitLazy("[SWHost] live reader read failed: \(error)", category: .swPlayback)
                onError("Playback error: \(error.localizedDescription)"); onSourceEnded(); return false
            }
            guard let packet else {
                EngineLog.emitLazy("[SWHost] live reader EOF (source lost)", category: .swPlayback); onSourceEnded(); return false
            }
            defer { av_packet_unref(packet); av_packet_free_safe(packet) }
            guard awaitAdmission() else { return false }

            // AE#560: live recording tap #1 (DVR reader path).
            recordingTap(packet)

            let streamIdx = packet.pointee.stream_index
            if streamIdx == videoStreamIndex {
                var sdSize = 0
                if let sd = av_packet_get_side_data(packet, AV_PKT_DATA_NEW_EXTRADATA, &sdSize), sdSize > 0 {
                    let extra = Data(bytes: sd, count: sdSize)
                    if extra != lastSeenExtradata {
                        lastSeenExtradata = extra
                        EngineLog.emitLazy("[SWHost] WARNING: in-band video extradata change (\(sdSize) bytes) on the live source. SW decoders follow in-band parameter sets; the VT HEVC decoder keeps its session-start format description and needs a reinit if artifacts follow.", category: .swPlayback)
                    }
                }
            }
            let altTB = alternateAudioStreams[streamIdx], isVideo = streamIdx == videoStreamIndex, isAudio = streamIdx == audioStreamIndex
            if (isVideo || isAudio || altTB != nil), packet.pointee.pts == Int64.min, packet.pointee.dts != Int64.min {
                packet.pointee.pts = packet.pointee.dts
            }
            foldPacketTimestamps(packet, isVideo: isVideo, isAudio: isAudio, alternateAudioTB: altTB,
                                 videoTB: videoTimeBaseSeconds, audioTB: audioTimeBaseSeconds,
                                 fold: &timelineFold, loggedSeamCount: &loggedSeamCount, route: "reader")

            func appendToRing(pts: Double, isKeyframe: Bool, isVideo: Bool) {
                guard let data = packet.pointee.data, packet.pointee.size > 0 else { return }
                try? ring.append(pts: pts, isKeyframe: isKeyframe, isVideo: isVideo, streamIndex: streamIdx,
                                 bytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
                condition.lock(); condition.broadcast(); condition.unlock()
            }
            if failsWhenPictureIsLost {
                // A picture without a time is still a picture.
                if isVideo { pictureLoss.notePicture() }
                else if isAudio || altTB != nil, packet.pointee.pts != Int64.min,
                        pictureLoss.noteSound(stream: streamIdx, pts: Double(packet.pointee.pts) * (altTB ?? audioTimeBaseSeconds)) {
                    EngineLog.emitLazy("[SWHost] live source goes on with sound alone: its picture changed streams or stopped", category: .swPlayback)
                    onError("The live source lost its picture"); onSourceEnded(); return false
                }
            }
            if let tbSec = altTB {
                if packet.pointee.pts != Int64.min { appendToRing(pts: Double(packet.pointee.pts) * tbSec, isKeyframe: false, isVideo: false) }
            } else if isVideo || isAudio {
                let tbSec = isVideo ? videoTimeBaseSeconds : audioTimeBaseSeconds
                if packet.pointee.pts != Int64.min, tbSec > 0 {
                    let ptsSec = Double(packet.pointee.pts) * tbSec
                    noteEdge(ptsSec)
                    playedMedia?.record(isVideo ? .video : .audio, pts: ptsSec, bytes: Int(packet.pointee.size))
                    appendToRing(pts: ptsSec, isKeyframe: isVideo && (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0, isVideo: isVideo)
                }
            } else if subtitleStreamIndices.contains(streamIdx), let sink = subtitleTapSink() {
                sink(streamIdx, packet, subtitleTimeBases[streamIdx] ?? AVRational(num: 1, den: 1000),
                     splitDisplaySetSubtitleStreamIndices.contains(streamIdx))
            }
            // After the append: until then the feeder is to see the sound as missing, not as here but absent from the ring.
            if altTB != nil || isAudio, packet.pointee.pts != Int64.min { noteSound(streamIdx) }
            return true
        }
        while !stopRequested() { if !autoreleasepool(invoking: readerIteration) { break } }
    }

    nonisolated private static func runLiveFeederLoop(ctx: DemuxContext, ring: PacketRingBuffer, audioSelection: LiveAudioSelection) {
        var liveJoinPending = true, liveJoinAlignSince: TimeInterval? = nil, liveJoinAlignLead: Double? = nil
        var resumePlacement: SoftwareLiveJoinPolicy? = nil, preArmPacketsFed = 0, hadLead = false, rebuffering = false
        var progressTracker = RebufferProgressTracker(), lastLowLeadLog = DispatchTime(uptimeNanoseconds: 0)
        var feederGeneration = ctx.seekGeneration, videoAwaitsKeyframe = false, picturesSkipped = 0

        func readCursor() -> Int { ctx.host?.readFeedCursor() ?? 0 }
        func advanceCursor(_ old: Int) { ctx.host?.advanceFeedCursor(from: old) }
        func placeCursor(_ seq: Int, _ gen: UInt64) -> Bool { ctx.host?.placeFeedCursor(seq, ifGeneration: gen) ?? false }
        func feedPacket(_ pkt: PacketRingBuffer.Packet, audio: LiveAudioSelection.Snapshot, epoch: UInt64, videoEpoch: UInt64? = nil) -> Bool {
            feedRingPacket(pkt, videoDecoder: ctx.videoDecoder, audioDecoder: audio.decoder, audioOutput: ctx.audioOutput,
                           videoStreamIndex: ctx.videoStreamIndex, audioStreamIndex: audio.streamIndex,
                           videoTimeBaseSeconds: ctx.videoTimeBaseSeconds, audioTimeBaseSeconds: audio.timeBaseSeconds,
                           audioTapSink: ctx.audioTapSink, audioEpoch: epoch, videoEpoch: videoEpoch, noteDecodeGeneration: { ctx.noteDecodeGeneration() })
        }
        /// Nil: the session has no sound to wait for.
        func newestAtLastSound(_ audio: LiveAudioSelection.Snapshot) -> Double? {
            audio.decoder == nil || audio.streamIndex < 0 ? nil : ctx.host?.newestAtLastSound(stream: audio.streamIndex)
        }
        /// How far the session is fed: by its sound, and where the source places the start also by a picture whose sound is missing.
        func fedUntil(_ audio: LiveAudioSelection.Snapshot, atRingEnd: Bool) -> Double {
            let fed = ctx.audioLookahead.lastFedAudioPTS
            guard ctx.liveSourcePlacesStart else { return fed }
            return AudioLookaheadPolicy.fedUntil(audio: fed, newest: ctx.newestSourcePts, newestAtLastSound: newestAtLastSound(audio), atRingEnd: atRingEnd)
        }

        func pumpAudio(epoch audioEpoch: UInt64) {
            let audio = audioSelection.snapshot
            let isSilent = audio.decoder == nil || audio.streamIndex < 0
            guard let aOut = ctx.audioOutput, !isSilent || ctx.liveSourcePlacesStart else { return }
            var seq = ctx.audioLookahead.align(to: readCursor())
            func pumpIteration() -> Bool {
                guard readCursor() >= ring.seqBounds.first, ctx.seekGeneration == feederGeneration else { return false }
                let armed = ctx.clockArmed
                guard AudioLookaheadPolicy.decide(clockArmed: armed, preArmPacketsFed: preArmPacketsFed,
                                                  lastFedAudioPTS: ctx.audioLookahead.lastFedAudioPTS,
                                                  clockSeconds: aOut.currentTimeSeconds) == .feed,
                      seq < ring.seqBounds.end else { return false }
                guard let kind = ring.kind(atSeq: seq), !kind.isVideo,
                      PacketRingBuffer.audioPacket(ofStream: kind.streamIndex, feeds: audio.streamIndex),
                      let pkt = ring.packet(atSeq: seq) else {
                    guard ctx.audioLookahead.advance(from: seq, fedPTS: nil) else { return false }
                    seq += 1; return true
                }
                let produced = feedPacket(pkt, audio: audio, epoch: audioEpoch)
                if !armed {
                    preArmPacketsFed += 1
                    if produced { aOut.seekClock(to: CMTime(seconds: pkt.pts, preferredTimescale: 90000), rate: ctx.currentRate); ctx.markClockArmed() }
                }
                guard ctx.audioLookahead.advance(from: seq, fedPTS: pkt.pts) else { return false }
                seq += 1; return true
            }
            while !isSilent, !ctx.stopRequested, ctx.feederMayRun { if !autoreleasepool(invoking: pumpIteration) { break } }
            guard ctx.clockArmed, ctx.feederMayRun, readCursor() >= ring.seqBounds.first, ctx.seekGeneration == feederGeneration else { return }
            let clock = aOut.currentTimeSeconds, newest = ctx.newestSourcePts
            let atRingEnd = (isSilent ? readCursor() : ctx.audioLookahead.current) >= ring.seqBounds.end
            let lastPTS = fedUntil(audio, atRingEnd: isSilent || atRingEnd)
            let lead = lastPTS.isFinite ? lastPTS - clock : 0
            let ahead = newest.isFinite ? newest - clock : 0, cushion = ctx.liveHoldback.resumeCushionSeconds
            let progress = AudioLookaheadPolicy.rebufferProgress(
                lastFedAudioPTS: lastPTS, clockSeconds: clock, bufferedAheadSeconds: ahead, resumeCushionSeconds: cushion)
            let action = AudioLookaheadPolicy.clockAction(
                rebuffering: rebuffering, lastFedAudioPTS: lastPTS, clockSeconds: clock,
                atRingEnd: atRingEnd,
                sourceEnded: ctx.sourceEnded, bufferedAheadSeconds: ahead, resumeCushionSeconds: cushion)
            ctx.applyRebufferAction(
                action, rebuffering: &rebuffering, progress: progress, tracker: &progressTracker, audioOutput: aOut,
                pauseLog: { "[SWHost] live source underrun: pausing clock to rebuffer (lead=\(String(format: "%.2f", lead))s"
                    + (cushion.map { ", resumes at \(String(format: "%.1f", $0))s ahead" } ?? "") + ")" },
                resumeLog: { "[SWHost] rebuffered: resuming clock (lead=\(String(format: "%.2f", lead))s ahead=\(String(format: "%.2f", ahead))s)" })
            if action == .pauseForRebuffer { resumePlacement = nil }
            else if action == .resume { resumePlacement = ctx.liveSourcePlacesStart ? nil : SoftwareLiveJoinPolicy() }
            else {
                if var placement = resumePlacement, newest.isFinite, clock.isFinite {
                    let holdback = ctx.liveHoldback
                    switch placement.observe(firstPts: clock, newestPts: newest, at: ProcessInfo.processInfo.systemUptime, leadSeconds: holdback.joinLeadSeconds) {
                    case nil: resumePlacement = placement
                    case .fromStart?: resumePlacement = nil
                    case .place(let targetPts)?:
                        resumePlacement = nil
                        if newest - clock >= holdback.resumeCatchUpSpanSeconds {
                            EngineLog.emitLazy("[SWHost] live resume re-placed \(String(format: "%.1f", holdback.joinLeadSeconds))s behind the newest media: the source handed over \(String(format: "%.1f", newest - clock))s at once after the pause (target pts=\(String(format: "%.2f", targetPts)))", category: .swPlayback)
                            ctx.noteLiveResumeCatchUp(targetPts, generation: feederGeneration)
                        }
                    }
                }
                if lead >= 0.5 { hadLead = true }
                if hadLead, lead < 0.1, !rebuffering {
                    let now = DispatchTime.now()
                    if now.uptimeNanoseconds &- lastLowLeadLog.uptimeNanoseconds > 5_000_000_000 {
                        lastLowLeadLog = now
                        EngineLog.emitLazy("[SWHost] audio lead low: \(String(format: "%.2f", lead))s (ring end=\(ring.seqBounds.end) audioSeq=\(ctx.audioLookahead.current))", category: .swPlayback)
                    }
                }
            }
        }

        func feederIteration() -> Bool {
            let audioEpoch = ctx.audioOutput?.epoch ?? 0
            if !ctx.feederMayRun { ctx.videoReadySignal.disarm(); ctx.waitWhile { !ctx.feederMayRun }; return true }
            let generation = ctx.seekGeneration
            if generation != feederGeneration {
                feederGeneration = generation; preArmPacketsFed = 0; hadLead = false; videoAwaitsKeyframe = false
                if rebuffering { ctx.noteRebuffering(false) }
                rebuffering = false; resumePlacement = nil; liveJoinPending = false; liveJoinAlignSince = nil
            }
            if liveJoinPending {
                let decision: SoftwareLiveJoinPolicy.Decision?
                if let host = ctx.host { decision = host.observeLiveJoin() } else { decision = .fromStart }
                switch decision {
                case nil:
                    if ctx.sourceEnded { liveJoinPending = false }
                    else { ctx.waitOnce(timeout: 0.05) { ctx.feederMayRun && !ctx.sourceEnded }; return true }
                case .fromStart?: liveJoinPending = false
                case .place(let targetPts)?:
                    liveJoinPending = false
                    let holdback = ctx.liveHoldback, cursor = readCursor()
                    if let seq = ring.seq(forKeyframeAtOrBefore: targetPts), seq > cursor,
                       let kf = ring.packet(atSeq: seq), placeCursor(seq, generation) {
                        let unit = holdback.deliveryUnitSeconds.map { String(format: "%.1f", $0) + "s" } ?? "continuous"
                        let skipped = kf.pts - (ring.packet(atSeq: cursor)?.pts ?? kf.pts)
                        EngineLog.emitLazy("[SWHost] live join placed \(String(format: "%.1f", holdback.joinLeadSeconds))s behind the newest media (delivery unit \(unit)): skipped \(String(format: "%.1f", skipped))s of the connect burst (cursor seq=\(cursor) -> \(seq), keyframe pts=\(String(format: "%.2f", kf.pts)))", category: .swPlayback)
                        return true
                    }
                }
                if !liveJoinPending {
                    liveJoinAlignSince = ProcessInfo.processInfo.systemUptime
                    // Without a lead to wait for, the first keyframe is taken as soon as it is here.
                    liveJoinAlignLead = ctx.liveSourcePlacesStart ? nil
                        : SoftwareLiveJoinPolicy.alignmentLead(cursorPts: ring.pts(atSeq: readCursor()), newestPts: ctx.newestSourcePts)
                }
            }
            if let since = liveJoinAlignSince {
                let cursor = readCursor(), keyframe = ring.keyframe(atOrAfterSeq: cursor)
                let newest = ctx.newestSourcePts, waited = ProcessInfo.processInfo.systemUptime - since
                switch SoftwareLiveJoinPolicy.alignment(cursorSeq: cursor, keyframe: keyframe, wantedLead: liveJoinAlignLead,
                                                        newestPts: newest, waited: waited, sourceEnded: ctx.sourceEnded) {
                case .wait: ctx.waitOnce(timeout: 0.05) { ctx.feederMayRun && !ctx.sourceEnded }; return true
                case .snap:
                    liveJoinAlignSince = nil
                    if let kf = keyframe, placeCursor(kf.seq, generation) {
                        let skipped = kf.pts - (ring.pts(atSeq: cursor) ?? kf.pts)
                        EngineLog.emitLazy("[SWHost] live join moved to the first keyframe: skipped \(String(format: "%.2f", skipped))s before it (cursor seq=\(cursor) -> \(kf.seq), keyframe pts=\(String(format: "%.2f", kf.pts)), lead \(String(format: "%.2f", newest - kf.pts))s, waited \(String(format: "%.0f", waited * 1000)) ms)", category: .swPlayback)
                        return true
                    }
                case .stay:
                    liveJoinAlignSince = nil
                    if keyframe == nil { EngineLog.emitLazy("[SWHost] live join found no keyframe in \(String(format: "%.0f", waited * 1000)) ms; starting at the cursor (seq=\(cursor))", category: .swPlayback) }
                }
            }

            let cursor = readCursor(), bounds = ring.seqBounds
            if cursor < bounds.first {
                // Read EOF first so the final keyframe, if any, is visible before deciding to drain.
                let ended = ctx.sourceEnded
                if ring.oldestKeyframePts != nil {
                    ctx.host?.recoverEvictedFeedCursor(from: cursor, ring: ring)
                } else if ended {
                    guard ctx.feederMayRun, ctx.seekGeneration == generation, readCursor() == cursor else { return true }
                    ctx.drainEndOfStream(audio: audioSelection.snapshot.decoder)
                    ctx.onEnd(generation: generation)
                    return false
                } else {
                    ctx.waitOnce(timeout: nil) { ring.oldestKeyframePts == nil && ctx.feederMayRun && !ctx.sourceEnded }
                }
                return true
            }
            pumpAudio(epoch: audioEpoch)
            guard ctx.feederMayRun, ctx.seekGeneration == generation, readCursor() == cursor, cursor >= ring.seqBounds.first else { return true }
            let audio = audioSelection.snapshot
            if let kind = ring.kind(atSeq: cursor), !kind.isVideo,
               cursor < ctx.audioLookahead.current || !PacketRingBuffer.audioPacket(ofStream: kind.streamIndex, feeds: audio.streamIndex) {
                advanceCursor(cursor); return true
            }
            guard let pkt = ring.packet(atSeq: cursor) else {
                if cursor < bounds.end {
                    EngineLog.emitLazy("[SWHost] feeder: packet seq=\(cursor) unreadable; skipping", category: .swPlayback)
                    advanceCursor(cursor); return true
                }
                if ctx.sourceEnded { ctx.drainEndOfStream(audio: audio.decoder); ctx.onEnd(generation: generation); return false }
                var edgeWait: TimeInterval?
                if ctx.clockArmed, !rebuffering, let aOut = ctx.audioOutput {
                    if aOut.rate > 0 {
                        let lastPTS = fedUntil(audio, atRingEnd: true), clock = aOut.currentTimeSeconds
                        if lastPTS.isFinite, clock.isFinite {
                            edgeWait = min(max((lastPTS - clock - AudioLookaheadPolicy.underrunPauseLeadSeconds) / Double(aOut.rate), 0.05), 0.5)
                        }
                        if resumePlacement != nil { edgeWait = DemuxContext.minOptional(edgeWait, SoftwareLiveJoinPolicy.calmWindowSeconds) }
                    } else if aOut.prerollPending {
                        edgeWait = 0.1
                    }
                }
                ctx.waitOnce(timeout: edgeWait) {
                    cursor >= ring.seqBounds.end && !ctx.sourceEnded && ctx.feederMayRun && ctx.seekGeneration == generation && readCursor() == cursor
                }
                return true
            }

            let hasSound = audio.decoder != nil && audio.streamIndex >= 0
            func feedsSoundAlone() -> Bool { hasSound && ctx.feedsSoundAloneInBackground }
            if feedsSoundAlone(), pkt.isVideo { videoAwaitsKeyframe = true; picturesSkipped = 0 }
            if feedsSoundAlone() || videoAwaitsKeyframe {
                // No picture paces the cursor here, so it stays behind the sound that `pumpAudio` has fed. Past it, how far the
                // sound is fed would no longer be known, and the clock would pause for it. A clock that has not started is
                // left to the picture: the sound can be one that never decodes.
                guard !hasSound || cursor < ctx.audioLookahead.current || (!ctx.clockArmed && !feedsSoundAlone()) else {
                    ctx.waitOnce(timeout: 0.1) { ctx.feederMayRun && ctx.seekGeneration == generation }
                    return true
                }
                // A stream that sends no keyframe is left to the decoder, which tells when nothing decodes.
                guard pkt.isVideo, !feedsSoundAlone(), pkt.isKeyframe || picturesSkipped >= DecodeFailureRun.limitWithoutKeyFrames else {
                    if pkt.isVideo { picturesSkipped += 1 }
                    advanceCursor(cursor); return true
                }
                videoAwaitsKeyframe = false
            }

            if pkt.isVideo {
                var nextAudioPump = ProcessInfo.processInfo.systemUptime + 0.1
                func videoGateBlocked() -> Bool {
                    !ctx.renderer.mayEnqueueVideoFrame(ptsSeconds: pkt.pts, clockSeconds: ctx.audioOutput?.currentTimeSeconds ?? .nan, clockArmed: ctx.clockArmed)
                        && !ctx.stopRequested && ctx.feederMayRun && !feedsSoundAlone()
                        && ctx.seekGeneration == generation && readCursor() == cursor && cursor >= ring.seqBounds.first
                }
                while videoGateBlocked() {
                    autoreleasepool {
                        // Sound that does not come at all must not hold a picture that does.
                        let soundIsMissing = ctx.liveSourcePlacesStart && AudioLookaheadPolicy.soundIsMissing(newest: ctx.newestSourcePts, newestAtLastSound: newestAtLastSound(audio))
                        ctx.armStuckClock(isPlaying: ctx.feederMayRun, audioArmingStillPossible: !soundIsMissing && preArmPacketsFed < AudioLookaheadPolicy.preArmPacketBudget) { aOut in
                            EngineLog.emitLazy("[SWHost] clock unarmed at the video gate: no decoded sound after \(preArmPacketsFed) packets; anchoring on video at \(String(format: "%.3f", pkt.pts))s", category: .swPlayback)
                            aOut.seekClock(to: CMTime(seconds: pkt.pts, preferredTimescale: 90000), rate: ctx.currentRate)
                            ctx.markClockArmed()
                        }
                        if ProcessInfo.processInfo.systemUptime >= nextAudioPump {
                            pumpAudio(epoch: audioEpoch)
                            nextAudioPump = ProcessInfo.processInfo.systemUptime + 0.1
                        }
                        guard videoGateBlocked() else { return }
                        ctx.waitForVideoGate(ptsSeconds: pkt.pts, maxWait: max(0.005, nextAudioPump - ProcessInfo.processInfo.systemUptime), stillBlocked: videoGateBlocked)
                    }
                }
                ctx.videoReadySignal.disarm()
                if ctx.stopRequested { return false }
                if !ctx.feederMayRun || feedsSoundAlone() || ctx.seekGeneration != generation || readCursor() != cursor || cursor < ring.seqBounds.first { return true }
            } else if cursor < ctx.audioLookahead.current { advanceCursor(cursor); return true }

            // Read before the checks: a seek in between flushes the decoder, which then refuses this packet.
            let videoEpoch = ctx.videoDecoder.feedEpoch
            guard ctx.seekGeneration == generation, readCursor() == cursor else { return true }
            let produced = feedPacket(pkt, audio: audio, epoch: audioEpoch, videoEpoch: videoEpoch)
            if !ctx.clockArmed, let aOut = ctx.audioOutput, (audio.decoder == nil ? pkt.isVideo : produced) {
                aOut.seekClock(to: CMTime(seconds: pkt.pts, preferredTimescale: 90000), rate: ctx.currentRate)
                ctx.markClockArmed()
            }
            advanceCursor(cursor)
            return true
        }
        while !ctx.stopRequested { if !autoreleasepool(invoking: feederIteration) { break } }
        ctx.videoReadySignal.disarm()
    }

    nonisolated private static func armClock(
        _ aOut: AudioOutput, resolution: SWClockAnchorPolicy.Resolution,
        initialClockTime: CMTime, rate: Float, onClockAnchored: @Sendable (Double) -> Void
    ) {
        let anchorTime = resolution.anchorSeconds == initialClockTime.seconds
            ? initialClockTime : CMTime(seconds: resolution.anchorSeconds, preferredTimescale: 90000)
        aOut.seekClock(to: anchorTime, rate: rate)
        if resolution.anchorSeconds != initialClockTime.seconds {
            EngineLog.emitLazy("[SWHost] clock re-anchored to first sample: anchor=\(String(format: "%.3f", resolution.anchorSeconds))s (load anchor \(String(format: "%.3f", initialClockTime.seconds))s, sessionZero=\(String(format: "%.3f", resolution.sessionZeroSeconds))s)", category: .swPlayback)
            onClockAnchored(resolution.sessionZeroSeconds)
        }
    }

    nonisolated private static func runDemuxLoop(ctx: DemuxContext) {
        let recordingTap: (UnsafeMutablePointer<AVPacket>) -> Void = { ctx.host?.tapForRecording($0) }
        func keyframeTime(_ p: UnsafeMutablePointer<AVPacket>) -> (pts: Double, isKey: Bool)? {
            p.pointee.pts != Int64.min && ctx.videoTimeBaseSeconds > 0
                ? (Double(p.pointee.pts) * ctx.videoTimeBaseSeconds, (p.pointee.flags & AV_PKT_FLAG_KEY) != 0) : nil
        }
        func packetSeconds(_ p: UnsafeMutablePointer<AVPacket>) -> Double {
            p.pointee.pts != Int64.min && ctx.videoTimeBaseSeconds > 0 ? Double(p.pointee.pts) * ctx.videoTimeBaseSeconds : .nan
        }
        func mayDecodeVideo(_ p: UnsafeMutablePointer<AVPacket>) -> Bool {
            ctx.renderer.mayEnqueueVideoFrame(ptsSeconds: packetSeconds(p), clockSeconds: ctx.audioOutput?.currentTimeSeconds ?? .nan, clockArmed: ctx.clockArmed)
        }
        func reassertGateIfRefused(_ verdict: SWKeyframeLedger.GateVerdict, epoch: UInt64) {
            if verdict == .passAndOpen, ctx.videoDecoder.feedEpoch != epoch { ctx.keyframeLedger.requireKeyframe() }
        }

        var timelineFold = LiveTimelineFold(), loggedSeamCount = 0
        let replayReader = ctx.isLive && ctx.directLiveSource == nil ? LiveReplayPacketReader(
            videoIndex: ctx.videoStreamIndex, audioIndex: ctx.audioStreamIndex,
            videoTimeBase: ctx.videoTimeBaseSeconds, audioTimeBase: ctx.audioTimeBaseSeconds) : nil
        var replayGeneration = ctx.seekGeneration
        var audioPacketsSeen = 0, audioBuffersProduced = false
        let audioFirstBufferPacketBudget = ctx.audioDecoder?.firstBufferPacketBudget ?? 0
        var liveJoinAwaitsKeyframe = ctx.isLive && ctx.videoStreamIndex >= 0 && ctx.audioDecoder != nil
        var liveJoinDropStartedAt: TimeInterval? = nil, liveJoinFirstDroppedPts = Double.nan, liveJoinDroppedPackets = 0

        var parkedVideo: [UnsafeMutablePointer<AVPacket>] = []
        let parkedVideoCap = ctx.readGateBudget.parkedVideoCap, targetAudioLead = ctx.readGateBudget.audioLeadSeconds
        var parkedVideoBytes = 0, lastReadVideoSec = Double.nan, readingForStarvedVideo = false
        var readingPastCapForAudio = false, pastCapBoundLogged = false, clockAtLastDrain = Double.nan, lastReadVideoAnySec = Double.nan
        var terminalGeneration = SoftwareTerminalGeneration(), lastEnqueuedAudioPtsSec = Double.nan
        var rebuffering = false, progressTracker = RebufferProgressTracker(), pauseArmOpen = false
        var unfedSince = Double.nan
        var parkedSeekGeneration = ctx.seekGeneration
        let decoupleAudio = (!ctx.isLive || ctx.directLiveSource != nil) && ctx.audioDecoder != nil && ctx.audioOutput != nil
        var diagAudioPtsSec = Double.nan, diagAudioPtsGeneration = parkedSeekGeneration
        var videoSeamPending = false, seamParkedPackets = Set<UnsafeMutablePointer<AVPacket>>()
        var lateParkedTail: (count: Int, newest: Double, clock: Double)?

        func freeParkedVideo() {
            for p in parkedVideo { av_packet_unref(p); av_packet_free_safe(p) }
            parkedVideo.removeAll(); parkedVideoBytes = 0; lastReadVideoSec = .nan
            readingForStarvedVideo = false; readingPastCapForAudio = false; pastCapBoundLogged = false
            clockAtLastDrain = .nan; lastReadVideoAnySec = .nan; seamParkedPackets.removeAll(); videoSeamPending = false
            ctx.keyframeLedger.discardPending()
        }

        func drainParkedVideo(readsBetweenPackets: Bool = true, whileWaiting: () -> Bool = { true }) {
            if ctx.seekGeneration != parkedSeekGeneration { return }
            while let head = parkedVideo.first, mayDecodeVideo(head), !ctx.stopRequested, !ctx.backgroundAudioOnly {
                if seamParkedPackets.remove(head) != nil { ctx.drainEndOfStream(audio: nil) }
                let epoch = ctx.videoDecoder.feedEpoch
                if ctx.seekGeneration != parkedSeekGeneration { return }
                let p = parkedVideo.removeFirst()
                defer { av_packet_unref(p); av_packet_free_safe(p) }
                parkedVideoBytes -= DirectLiveAudioReadAhead.packetBytes(p)
                clockAtLastDrain = ctx.audioOutput?.currentTimeSeconds ?? .nan
                let verdict = ctx.keyframeLedger.gate(isKeyframe: (p.pointee.flags & AV_PKT_FLAG_KEY) != 0)
                if verdict != .drop {
                    ctx.setDecodeGeneration(parkedSeekGeneration)
                    if let t = keyframeTime(p) { ctx.keyframeLedger.noteHandedToDecoder(pts: t.pts, isKeyframe: t.isKey) }
                    ctx.videoDecoder.decode(packet: p, epoch: epoch)
                    reassertGateIfRefused(verdict, epoch: epoch)
                }
                if Self.parkedDrainYieldsAfterOnePacket(directLive: ctx.directLiveSource != nil, readsBetweenPackets: readsBetweenPackets) || !whileWaiting() { return }
            }
        }

        func releaseRebufferHold(_ why: String) {
            guard rebuffering else { return }
            rebuffering = false; ctx.audioOutput?.setRate(ctx.currentRate); ctx.noteRebuffering(false)
            EngineLog.emitLazy("[SWHost] releasing rebuffer hold: \(why)", category: .swPlayback)
        }

        func armFromVideoPacket(_ packet: UnsafeMutablePointer<AVPacket>, _ aOut: AudioOutput) {
            let resolution = SWClockAnchorPolicy.resolve(initialSeconds: ctx.initialClockTime.seconds, firstSampleSeconds: packetSeconds(packet))
            armClock(aOut, resolution: resolution, initialClockTime: ctx.initialClockTime, rate: ctx.currentRate, onClockAnchored: { ctx.onClockAnchored($0) })
            ctx.markClockArmed()
        }

        func newestParkedVideoSeconds() -> Double? {
            guard ctx.videoTimeBaseSeconds > 0, !parkedVideo.isEmpty else { return nil }
            var newest = Int64.min
            for p in parkedVideo { guard p.pointee.pts != Int64.min else { return nil }; newest = max(newest, p.pointee.pts) }
            return Double(newest) * ctx.videoTimeBaseSeconds
        }

        func endMayFreeLateParkedTail() -> Bool {
            guard ctx.directLiveSource != nil, ctx.loopsMayRun, ctx.clockArmed,
                  let newest = newestParkedVideoSeconds(), let clock = ctx.audioOutput?.currentTimeSeconds,
                  SoftwareEndOfMediaClock.parkedTailIsBehindClock(newestParkedSeconds: newest, clockSeconds: clock) else { return false }
            lateParkedTail = (parkedVideo.count, newest, clock); return true
        }

        enum ParkWait { case readGate, packetCapacity(Int), drainAll }

        func readGateHolds() -> Bool {
            if let dl = ctx.directLiveSource, parkedVideoBytes >= dl.parkedByteLimit { return true }
            let clock = ctx.audioOutput?.currentTimeSeconds ?? .nan
            func holds(videoLead: Double?, pastCap: PastCapRead? = nil) -> Bool {
                Self.shouldHoldDemuxRead(parkedCount: parkedVideo.count, parkedCap: parkedVideoCap, clockArmed: ctx.clockArmed,
                                         lastAudioPts: lastEnqueuedAudioPtsSec, clockSeconds: clock,
                                         targetLeadSeconds: targetAudioLead, videoLeadSeconds: videoLead, pastCap: pastCap)
            }
            guard ctx.directLiveSource != nil else {
                if parkedVideo.isEmpty || !clockAtLastDrain.isFinite || clock < clockAtLastDrain { clockAtLastDrain = clock }
                let pastCap = PastCapRead(parkedBytes: parkedVideoBytes, videoLeadSeconds: lastReadVideoAnySec - clock, clockSinceDrainSeconds: clock - clockAtLastDrain)
                let verdict = holds(videoLead: nil, pastCap: pastCap), atCap = parkedVideo.count >= parkedVideoCap
                if !readingPastCapForAudio, !verdict, atCap {
                    readingPastCapForAudio = true
                    EngineLog.emitLazy("[SWHost] AE#1152 read passes the \(parkedVideoCap)-packet cap to reach audio: audio lead \(String(format: "%.2f", lastEnqueuedAudioPtsSec - clock)) s", category: .swPlayback)
                } else if !atCap {
                    if readingPastCapForAudio { EngineLog.emitLazy("[SWHost] AE#1152 parked video back under the packet cap", category: .swPlayback) }
                    readingPastCapForAudio = false; pastCapBoundLogged = false
                }
                if atCap, verdict, !pastCapBoundLogged, ctx.clockArmed,
                   !AudioLookaheadPolicy.leadReached(lastFedAudioPTS: lastEnqueuedAudioPtsSec, clockSeconds: clock, targetLeadSeconds: targetAudioLead),
                   let bound = Self.pastCapBound(pastCap) {
                    pastCapBoundLogged = true
                    EngineLog.emitLazy("[SWHost] AE#1152 read past the cap held by its \(bound) bound: \(parkedVideo.count) packets, \(parkedVideoBytes >> 20) MB parked, video lead \(String(format: "%.2f", pastCap.videoLeadSeconds)) s, \(String(format: "%.2f", pastCap.clockSinceDrainSeconds)) s since the last drain, audio lead \(String(format: "%.2f", lastEnqueuedAudioPtsSec - clock)) s", category: .swPlayback)
                }
                return verdict
            }
            let videoLead = lastReadVideoSec - clock, verdict = holds(videoLead: videoLead), starvedOpen = !verdict && holds(videoLead: nil)
            if starvedOpen != readingForStarvedVideo {
                readingForStarvedVideo = starvedOpen
                if starvedOpen {
                    EngineLog.emitLazy("[SWHost] AE#1145 read gate stays open for starved video: video lead \(String(format: "%.2f", videoLead)) s, audio lead \(String(format: "%.2f", lastEnqueuedAudioPtsSec - clock)) s", category: .swPlayback)
                }
            }
            return verdict
        }

        func waitForRenderer(_ reason: ParkWait) {
            func stillWaiting() -> Bool {
                switch reason {
                case .readGate: return readGateHolds()
                case .packetCapacity(let bytes):
                    return ctx.directLiveSource.map { Self.shouldWaitForLivePacketCapacity(parkedBytes: parkedVideoBytes, packetBytes: bytes, byteLimit: $0.parkedByteLimit) } ?? false
                case .drainAll: return !parkedVideo.isEmpty && !endMayFreeLateParkedTail()
                }
            }
            defer { ctx.videoReadySignal.disarm() }
            while stillWaiting(), !ctx.stopRequested, !ctx.backgroundAudioOnly {
                if ctx.seekGeneration != parkedSeekGeneration { return }
                if !ctx.loopsMayRun { ctx.videoReadySignal.disarm(); ctx.waitWhile { !ctx.loopsMayRun }; continue }
                releaseRebufferHold("the renderer needs a running clock to take parked video")
                if let head = parkedVideo.first {
                    ctx.armStuckClock(isPlaying: ctx.loopsMayRun, audioArmingStillPossible: false) { aOut in
                        EngineLog.emitLazy("[SWHost] clock unarmed with \(parkedVideo.count) video packets parked: the selected audio stream (index \(ctx.audioStreamIndex)) has produced nothing by the renderer's fill point (audioPacketsSeen=\(audioPacketsSeen)); anchoring on video", category: .swPlayback)
                        armFromVideoPacket(head, aOut)
                    }
                }
                drainParkedVideo(readsBetweenPackets: false, whileWaiting: stillWaiting)
                ctx.diag.update(lastAudioPts: diagAudioPtsSec, parked: parkedVideo.count, rebuffering: rebuffering, generation: diagAudioPtsGeneration)
                guard stillWaiting() else { break }

                let clock = ctx.audioOutput?.currentTimeSeconds ?? .nan, r = ctx.currentRate
                if ctx.hasMockVideoReadiness {
                    let wait = Self.parkedRendererWaitSeconds(clockArmed: ctx.clockArmed, lastAudioPts: lastEnqueuedAudioPtsSec,
                                                              clockSeconds: clock, rate: r, targetLeadSeconds: targetAudioLead)
                    ctx.waitOnce(timeout: wait) { stillWaiting() && ctx.loopsMayRun && ctx.seekGeneration == parkedSeekGeneration && !ctx.backgroundAudioOnly }
                } else {
                    var gateDelta: TimeInterval?
                    if !ctx.clockArmed { gateDelta = 0.01 }
                    else if r <= 0 { gateDelta = ctx.audioOutput?.prerollPending == true ? 0.05 : nil }
                    else {
                        switch reason {
                        case .drainAll:
                            if ctx.directLiveSource != nil, let newest = newestParkedVideoSeconds(), clock.isFinite {
                                gateDelta = max(0.01, (newest - clock) / Double(r))
                            }
                        case .readGate:
                            if lastEnqueuedAudioPtsSec.isFinite, clock.isFinite {
                                let untilOpen = (lastEnqueuedAudioPtsSec - clock - targetAudioLead) / Double(r)
                                if untilOpen.isFinite { gateDelta = max(0.005, untilOpen) }
                            }
                        case .packetCapacity: break
                        }
                    }
                    if let head = parkedVideo.first {
                        ctx.waitForVideoGate(ptsSeconds: packetSeconds(head), maxWait: gateDelta) {
                            stillWaiting() && !mayDecodeVideo(head) && ctx.loopsMayRun && ctx.seekGeneration == parkedSeekGeneration && !ctx.backgroundAudioOnly
                        }
                    } else {
                        ctx.waitOnce(timeout: gateDelta) {
                            stillWaiting() && ctx.loopsMayRun && ctx.seekGeneration == parkedSeekGeneration && !ctx.backgroundAudioOnly
                        }
                    }
                }
            }
        }

        func applyAudioClockAction(_ aOut: AudioOutput, clock: Double) {
            var fed = lastEnqueuedAudioPtsSec
            // A seek can land before its first sound. Count starvation only on an empty VOD source.
            if !fed.isFinite, ctx.directLiveSource == nil, ctx.readAhead?.queuedPacketCount == 0 {
                if !unfedSince.isFinite { unfedSince = aOut.resumeTime.seconds; return }
                fed = unfedSince
            }
            let lead = fed.isFinite ? fed - clock : 0
            let action: AudioLookaheadPolicy.ClockAction
            if let dl = ctx.directLiveSource {
                guard ctx.loopsMayRun || rebuffering else { return }
                action = AudioLookaheadPolicy.directLiveClockAction(
                    rebuffering: rebuffering, clockRunning: aOut.rate != 0,
                    lastFedAudioPTS: lastEnqueuedAudioPtsSec, clockSeconds: clock, sourceDry: { dl.packets.queuedPacketCount == 0 })
            } else {
                pauseArmOpen = AudioLookaheadPolicy.pauseArmOpens(wasOpen: pauseArmOpen, lead: lead)
                guard pauseArmOpen, ctx.loopsMayRun || rebuffering else { return }
                action = AudioLookaheadPolicy.clockAction(rebuffering: rebuffering, lastFedAudioPTS: fed,
                                                          clockSeconds: clock, atRingEnd: true, sourceEnded: false)
            }
            ctx.applyRebufferAction(
                action, rebuffering: &rebuffering,
                progress: AudioLookaheadPolicy.rebufferProgress(lastFedAudioPTS: lastEnqueuedAudioPtsSec, clockSeconds: clock),
                tracker: &progressTracker, audioOutput: aOut, vodGeneration: ctx.isLive ? nil : parkedSeekGeneration,
                pauseLog: { "[SWHost] audio lead exhausted (\(String(format: "%.2f", lead))s); pausing clock for rebuffer" },
                resumeLog: { "[SWHost] rebuffered to \(String(format: "%.2f", lead))s audio lead; resuming clock" })
        }

        func demuxIteration() -> Bool {
            if !ctx.isLive, terminalGeneration.shouldPark(generation: ctx.seekGeneration) {
                ctx.waitWhile { terminalGeneration.shouldPark(generation: ctx.seekGeneration) }
                return !ctx.stopRequested
            }
            if !SeekWindow.loopMayRead(isPlaying: ctx.loopsMayRun, windowOpen: ctx.seekWindowOpen) {
                ctx.waitWhile { !SeekWindow.loopMayRead(isPlaying: ctx.loopsMayRun, windowOpen: ctx.seekWindowOpen) }
                return true
            }

            var audioClock = Double.nan
            if decoupleAudio {
                let gen = ctx.seekGeneration
                if gen != parkedSeekGeneration {
                    parkedSeekGeneration = gen; freeParkedVideo()
                    lastEnqueuedAudioPtsSec = .nan; diagAudioPtsSec = .nan; diagAudioPtsGeneration = gen
                    if rebuffering { ctx.noteRebuffering(false) }
                    rebuffering = false; pauseArmOpen = false; unfedSince = .nan
                }
                if ctx.backgroundAudioOnly {
                    freeParkedVideo(); releaseRebufferHold("background audio-only uses audio renderer pacing")
                } else {
                    drainParkedVideo()
                    if ctx.clockArmed, let output = ctx.audioOutput {
                        audioClock = output.currentTimeSeconds
                        applyAudioClockAction(output, clock: audioClock)
                    }
                    if readGateHolds() { waitForRenderer(.readGate); return true }
                }
            }

            let genBeforeRead = ctx.seekGeneration
            var epochBeforeRead = ctx.videoDecoder.feedEpoch
            let audioEpochBeforeRead = ctx.audioOutput?.epoch ?? 0, audioFeedEpochBeforeRead = ctx.audioDecoder?.feedEpoch ?? 0
            let packet: UnsafeMutablePointer<AVPacket>?
            do {
                if let readAhead = ctx.readAhead {
                    let maxWait: TimeInterval?
                    if ctx.directLiveSource != nil {
                        let readyVideo = parkedVideo.first.map(mayDecodeVideo) ?? false
                        ctx.diag.update(lastAudioPts: diagAudioPtsSec, parked: parkedVideo.count, rebuffering: rebuffering, generation: diagAudioPtsGeneration)
                        maxWait = parkedVideo.isEmpty ? AudioLookaheadPolicy.sourceWaitSeconds(
                            clockArmed: ctx.clockArmed, clockRunning: ctx.loopsMayRun && !ctx.backgroundAudioOnly && (ctx.audioOutput?.rate ?? 0) != 0,
                            lastFedAudioPTS: lastEnqueuedAudioPtsSec, clockSeconds: ctx.audioOutput?.currentTimeSeconds ?? .nan, rate: ctx.currentRate)
                            : (readyVideo ? 0 : 0.01)
                    } else if rebuffering {
                        maxWait = AudioLookaheadPolicy.maximumVODWaitSeconds
                    } else if !parkedVideo.isEmpty {
                        maxWait = Self.parkedVideoReadWaitSeconds
                    } else if audioClock.isFinite {
                        // Play, preroll or a speed change can invalidate the deadline while we wait.
                        let limit = AudioLookaheadPolicy.maximumVODWaitSeconds
                        let wait = AudioLookaheadPolicy.sourceWaitSeconds(
                            clockArmed: true, clockRunning: ctx.loopsMayRun,
                            lastFedAudioPTS: lastEnqueuedAudioPtsSec, clockSeconds: audioClock, rate: ctx.currentRate,
                            pauseLeadSeconds: pauseArmOpen ? AudioLookaheadPolicy.underrunPauseLeadSeconds : AudioLookaheadPolicy.starvedLeadSeconds)
                        maxWait = min(wait ?? limit, limit)
                    } else { maxWait = nil }
                    packet = try readAhead.read(isCurrent: { ctx.admitsRead(genBeforeRead) }, maximumWait: maxWait)?.makeAVPacket()
                } else {
                    if replayGeneration != genBeforeRead { replayReader?.reset(); replayGeneration = genBeforeRead }
                    if let replayReader {
                        packet = try replayReader.read(isCurrent: { ctx.admitsRead(genBeforeRead) }) { try ctx.demuxer.readPacket(isCurrent: { ctx.admitsRead(genBeforeRead) }) }
                    } else { packet = try ctx.demuxer.readPacket(isCurrent: { ctx.admitsRead(genBeforeRead) }) }
                }
            } catch {
                guard ctx.admitsRead(genBeforeRead) else { return !ctx.stopRequested }
                if case SoftwarePacketReadAhead.ReadError.interrupted = error { return true }
                if case SoftwarePacketReadAhead.ReadError.idle = error {
                    ctx.diag.update(lastAudioPts: diagAudioPtsSec, parked: parkedVideo.count, rebuffering: rebuffering, generation: diagAudioPtsGeneration)
                    return true
                }
                EngineLog.emitLazy("[SWHost] demux read failed: \(error)", category: .swPlayback)
                if terminalGeneration.record(genBeforeRead) {
                    ctx.onError("Playback error: \(error.localizedDescription)", generation: genBeforeRead, kind: PlaybackErrorKind.decryptionKind(of: error))
                }
                return !ctx.isLive
            }

            guard ctx.admitsRead(genBeforeRead) else {
                if let packet { av_packet_unref(packet); av_packet_free_safe(packet) }
                return !ctx.stopRequested
            }
            guard let packet else {
                if let aDec = ctx.audioDecoder, let aOut = ctx.audioOutput {
                    for buf in aDec.endOfStream() { guard aOut.enqueue(sampleBuffer: buf, ifEpoch: audioEpochBeforeRead) else { break } }
                }
                releaseRebufferHold("end of media, nothing left to rebuffer from")
                lateParkedTail = nil; waitForRenderer(.drainAll)
                guard ctx.admitsRead(genBeforeRead) else { return !ctx.stopRequested }
                if let late = lateParkedTail {
                    EngineLog.emitLazy("[SWHost] end of media: \(late.count) parked video packets lie behind the clock (newest \(String(format: "%.3f", late.newest))s, clock \(String(format: "%.3f", late.clock))s); freeing them instead of waiting for the renderer", category: .swPlayback)
                }
                freeParkedVideo(); ctx.drainEndOfStream(audio: ctx.audioDecoder)
                if terminalGeneration.record(genBeforeRead) { ctx.onEnd(generation: genBeforeRead) }
                return !ctx.isLive
            }

            var ownedPacket: UnsafeMutablePointer<AVPacket>? = packet
            defer { if let p = ownedPacket { av_packet_unref(p); av_packet_free_safe(p) } }

            // AE#560: live recording tap #2 (combined demux path).
            recordingTap(packet)

            let streamIdx = packet.pointee.stream_index
            let isVideo = streamIdx == ctx.videoStreamIndex, isAudio = streamIdx == ctx.audioStreamIndex
            if ctx.foldTimeline {
                foldPacketTimestamps(packet, isVideo: isVideo, isAudio: isAudio,
                                     videoTB: ctx.videoTimeBaseSeconds, audioTB: ctx.audioTimeBaseSeconds,
                                     fold: &timelineFold, loggedSeamCount: &loggedSeamCount, route: "demux",
                                     onVideoSeam: { videoSeamPending = true; ctx.audioDecoder?.flush() })
            }

            if isVideo || isAudio {
                let tbSec = isVideo ? ctx.videoTimeBaseSeconds : ctx.audioTimeBaseSeconds
                let ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                if ticks != Int64.min, tbSec > 0 { ctx.playedMedia.record(isVideo ? .video : .audio, pts: Double(ticks) * tbSec, bytes: Int(packet.pointee.size)) }
                if ctx.isLive, packet.pointee.pts != Int64.min, tbSec > 0 {
                    let ptsSec = Double(packet.pointee.pts) * tbSec
                    ctx.noteEdge(ptsSec)
                    if let ring = ctx.ring, let data = packet.pointee.data, packet.pointee.size > 0 {
                        try? ring.append(pts: ptsSec, isKeyframe: isVideo && (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
                                         isVideo: isVideo, bytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
                    }
                }
            }

            if liveJoinAwaitsKeyframe {
                if ctx.clockArmed || ctx.backgroundAudioOnly { liveJoinAwaitsKeyframe = false }
                else if isVideo, packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                    liveJoinAwaitsKeyframe = false
                    if liveJoinDroppedPackets > 0 {
                        let keyPts = packetSeconds(packet)
                        EngineLog.emitLazy("[SWHost] live join starts on the first keyframe: dropped \(liveJoinDroppedPackets) audio packets (\(String(format: "%.2f", keyPts - liveJoinFirstDroppedPts))s) before it, keyframe pts=\(String(format: "%.2f", keyPts))", category: .swPlayback)
                    }
                } else if isAudio {
                    let now = ProcessInfo.processInfo.systemUptime
                    let pts = packet.pointee.pts != Int64.min ? Double(packet.pointee.pts) * ctx.audioTimeBaseSeconds : .nan
                    if liveJoinDropStartedAt == nil { liveJoinDropStartedAt = now; liveJoinFirstDroppedPts = pts }
                    if SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(waited: now - (liveJoinDropStartedAt ?? now), droppedSpanSeconds: pts - liveJoinFirstDroppedPts) {
                        liveJoinDroppedPackets += 1; return true
                    }
                    liveJoinAwaitsKeyframe = false
                    EngineLog.emitLazy("[SWHost] live join found no keyframe after \(liveJoinDroppedPackets) audio packets; starting on the audio", category: .swPlayback)
                }
            }

            if isVideo {
                if ctx.backgroundAudioOnly { freeParkedVideo(); return true }
                if decoupleAudio {
                    let bytes = DirectLiveAudioReadAhead.packetBytes(packet)
                    if ctx.directLiveSource != nil {
                        waitForRenderer(.packetCapacity(bytes))
                        guard ctx.admitsRead(genBeforeRead), !ctx.backgroundAudioOnly else { return !ctx.stopRequested }
                    }
                    parkedVideoBytes += bytes
                    if let t = keyframeTime(packet) { if t.isKey { ctx.keyframeLedger.noteKeyframeRead(pts: t.pts) }; lastReadVideoSec = t.pts }
                    let readTs = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                    if readTs != Int64.min, ctx.videoTimeBaseSeconds > 0 { lastReadVideoAnySec = Double(readTs) * ctx.videoTimeBaseSeconds }
                    if videoSeamPending { videoSeamPending = false; seamParkedPackets.insert(packet) }
                    parkedVideo.append(packet); ownedPacket = nil
                    if !ctx.clockArmed, let aOut = ctx.audioOutput, audioPacketsSeen >= audioFirstBufferPacketBudget, !audioBuffersProduced {
                        armFromVideoPacket(packet, aOut)
                    }
                    drainParkedVideo(); return true
                }

                if let t = keyframeTime(packet), t.isKey { ctx.keyframeLedger.noteKeyframeRead(pts: t.pts) }
                func lockstepBlocked() -> Bool {
                    !mayDecodeVideo(packet) && !ctx.stopRequested && !ctx.backgroundAudioOnly
                        && !(Self.isDualLayer(ctx.videoDecoder) && ctx.seekGeneration != genBeforeRead)
                }
                while lockstepBlocked() {
                    autoreleasepool {
                        if !ctx.loopsMayRun { ctx.videoReadySignal.disarm(); ctx.waitWhile { !ctx.loopsMayRun } }
                        else {
                            ctx.armStuckClock(isPlaying: ctx.loopsMayRun, audioArmingStillPossible: false) { aOut in
                                EngineLog.emitLazy("[SWHost] clock unarmed at the video gate: the selected audio stream (index \(ctx.audioStreamIndex)) has produced nothing by the renderer's fill point (audioPacketsSeen=\(audioPacketsSeen)); anchoring on video", category: .swPlayback)
                                armFromVideoPacket(packet, aOut)
                            }
                            ctx.waitForVideoGate(ptsSeconds: packetSeconds(packet), stillBlocked: { lockstepBlocked() && ctx.loopsMayRun })
                        }
                    }
                }
                ctx.videoReadySignal.disarm()
                if ctx.backgroundAudioOnly { if let t = keyframeTime(packet) { ctx.keyframeLedger.noteDropped(pts: t.pts, isKeyframe: t.isKey) }; return true }
                if ctx.stopRequested { return false }
                if videoSeamPending { videoSeamPending = false; ctx.drainEndOfStream(audio: nil) }
                epochBeforeRead = ctx.videoDecoder.feedEpoch
                if ctx.seekGeneration != genBeforeRead { if let t = keyframeTime(packet) { ctx.keyframeLedger.noteDropped(pts: t.pts, isKeyframe: t.isKey) }; return true }
                let verdict = ctx.keyframeLedger.gate(isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)
                if verdict == .drop { return true }
                ctx.setDecodeGeneration(genBeforeRead)
                if let t = keyframeTime(packet) { ctx.keyframeLedger.noteHandedToDecoder(pts: t.pts, isKeyframe: t.isKey) }
                ctx.videoDecoder.decode(packet: packet, epoch: epochBeforeRead)
                reassertGateIfRefused(verdict, epoch: epochBeforeRead)
                if !ctx.clockArmed, let aOut = ctx.audioOutput,
                   ctx.audioDecoder == nil || (audioPacketsSeen >= audioFirstBufferPacketBudget && !audioBuffersProduced) {
                    armFromVideoPacket(packet, aOut)
                }
            } else if isAudio, let aDec = ctx.audioDecoder, let aOut = ctx.audioOutput {
                if ctx.backgroundAudioOnly {
                    while !aOut.isReadyForMoreMediaData && !ctx.stopRequested && ctx.backgroundAudioOnly {
                        autoreleasepool {
                            if !ctx.loopsMayRun { ctx.audioReadySignal.disarm(); ctx.waitWhile { !ctx.loopsMayRun } }
                            else {
                                ctx.audioReadySignal.arm(aOut.renderer)
                                ctx.waitOnce(timeout: aOut.rate > 0 || !ctx.clockArmed ? 0.25 : nil) {
                                    !aOut.isReadyForMoreMediaData && ctx.loopsMayRun && ctx.backgroundAudioOnly
                                }
                            }
                        }
                    }
                    ctx.audioReadySignal.disarm()
                    if ctx.stopRequested { return false }
                }
                if ctx.seekGeneration != genBeforeRead { return true }
                audioPacketsSeen += 1
                let buffers = aDec.decode(packet: packet, epoch: audioFeedEpochBeforeRead)
                if !buffers.isEmpty { audioBuffersProduced = true }
                if ctx.seekGeneration != genBeforeRead { return true }
                for buf in buffers { guard aOut.enqueue(sampleBuffer: buf, ifEpoch: audioEpochBeforeRead) else { return true } }
                if let tapSink = ctx.audioTapSink { for buf in aDec.tapBuffers(for: packet, produced: buffers) { tapSink(buf) } }
                if let last = buffers.last {
                    let pts = CMSampleBufferGetPresentationTimeStamp(last)
                    if pts.isValid {
                        if decoupleAudio { lastEnqueuedAudioPtsSec = pts.seconds }
                        diagAudioPtsSec = pts.seconds; diagAudioPtsGeneration = genBeforeRead
                    }
                }
                if !ctx.clockArmed, !buffers.isEmpty {
                    let firstPts = CMSampleBufferGetPresentationTimeStamp(buffers[0])
                    let res = SWClockAnchorPolicy.resolve(initialSeconds: ctx.initialClockTime.seconds,
                                                          firstSampleSeconds: firstPts.isValid ? firstPts.seconds : .nan)
                    armClock(aOut, resolution: res, initialClockTime: ctx.initialClockTime, rate: ctx.currentRate, onClockAnchored: { ctx.onClockAnchored($0) })
                    ctx.markClockArmed()
                }
            } else if ctx.subtitleStreamIndices.contains(streamIdx), let sink = ctx.subtitleTapSink {
                sink(streamIdx, packet, ctx.subtitleTimeBases[streamIdx] ?? AVRational(num: 1, den: 1000),
                     ctx.splitDisplaySetSubtitleStreamIndices.contains(streamIdx))
            }
            return true
        }

        while !ctx.stopRequested {
            let keepGoing = autoreleasepool(invoking: demuxIteration)
            ctx.diag.update(lastAudioPts: diagAudioPtsSec, parked: parkedVideo.count, rebuffering: rebuffering, generation: diagAudioPtsGeneration)
            if !keepGoing { break }
        }
        ctx.videoReadySignal.disarm(); ctx.audioReadySignal.disarm(); freeParkedVideo()
    }

    // MARK: - Time updates (0 Hz when paused/ended) & 1 Hz gated diagnostics

    nonisolated static func displayResidentRanges(_ ranges: [ClosedRange<Double>], sessionZeroSeconds: Double) -> [ClosedRange<Double>] {
        guard sessionZeroSeconds.isFinite else { return [] }
        let zero = max(0, sessionZeroSeconds)
        return ranges.compactMap { r -> ClosedRange<Double>? in
            let s = max(0, r.lowerBound - zero), e = r.upperBound - zero
            return s.isFinite && e.isFinite && s < e ? s...e : nil
        }
    }

    private func sampleResidentRanges() {
        guard !isLive, !stopRequested, !seekInFlight, let source = vodPacketReadAhead else { return }
        let zero = clockSessionZero
        residentRangePublication.sample { Self.displayResidentRanges(source.residentRanges, sessionZeroSeconds: zero) } publish: { [weak self] ranges in
            guard let self, self.vodPacketReadAhead === source, !self.stopRequested, self.clockSessionZero == zero else { return }
            self.publishResidentRanges(ranges)
        }
    }

    /// Keep sampling sources that can change during pause. Memory pressure can evict
    /// retained packets even when the producer is parked.
    private func updateTimeTimer() {
        let desired: TimeInterval
        if stopRequested || failure != nil || !isReady { desired = 0 }
        else if isPlaying || (didReachEnd && rate > 0) { desired = 0.25 }
        else if !didReachEnd && (dvrRing != nil || growingReader != nil || vodPacketReadAhead != nil) { desired = 1.0 }
        else { desired = 0 }
        guard desired != timeTimerInterval else { return }
        stopTimeUpdates()
        guard desired > 0 else { return }
        timeTimerInterval = desired
        timeTimer = Timer.publish(every: desired, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.handleTimeTick() }
    }

    private func stopTimeUpdates() { timeTimer?.cancel(); timeTimer = nil; timeTimerInterval = 0 }

    /// Runs one asynchronous tick when the repeating timer is suspended while paused, so a discrete
    /// clock move (paused first-frame/seek landing or test clock advance) retires passed frames
    /// without restarting the 4 Hz timer.
    private func schedulePausedTickIfIdle() {
        guard timeTimer == nil, !stopRequested, failure == nil, isReady else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.stopRequested, self.failure == nil, self.isReady else { return }
            self.handleTimeTick()
        }
    }

    private func handleTimeTick() {
        checkSurfaceVisibilityIfDue(); sampleResidentRanges(); followGrowingDuration()
        guard let aOut = audioOutput else { return }
        pollAudioRendererStatus(aOut.renderer.status)
        _ = renderer.presentedFrameCount(clockSeconds: aOut.currentTimeSeconds)
        guard !seekInFlight, failure == nil else { return }
        let raw = aOut.currentTimeSeconds
        emitDiagIfDue(clock: raw)
        publishClockSample(raw)
    }

    private func publishClockSample(_ raw: Double) {
        guard !stopRequested, !seekInFlight, failure == nil, isLive || clockArmed else { return }
        if raw.isFinite, raw >= 0 {
            vodPacketReadAhead?.updatePlayhead(raw); directLiveReadAhead?.packets.updatePlayhead(raw)
            let published: Double
            if isLive {
                let start = liveEdge.withLock { $0.sessionStartPts.isFinite ? $0.sessionStartPts : 0 }
                published = max(0, raw - start)
            } else {
                let zero = clockSessionZero; published = zero > 0 ? max(0, raw - zero) : raw
            }
            publishClock(current: published, source: raw)
        }
        if isLive, let edge = liveEdgeSessionTime {
            onLiveEdge?(edge); hostDelegate?.playbackHost(self, didUpdateLiveEdge: edge)
        }
    }

    private func followGrowingDuration() {
        guard let reader = growingReader else { return }
        let stillGrowing = reader.sourceIsGrowing, grown = reader.mediaDuration
        if grown > duration { publishDuration(grown) }
        if !stillGrowing {
            growingReader = nil
            EngineLog.emitLazy("[SoftwarePlaybackHost] AE#1249: recording complete, duration=\(String(format: "%.1f", duration))s", category: .engine)
            updateTimeTimer()
        }
    }

    fileprivate let demuxDiag = SWPlaybackDiagState()
    private var diagTickCounter = 0, diagPrevClock = Double.nan, diagPrevDropped = 0, diagPrevEnqueued = 0
    private var diagPrevDelay: TimeInterval = 0, diagPrevHandedOver = 0, diagPrevLost = 0
    private var diagMinVideoLead = Double.infinity, didEmitParkedDiag = false

    nonisolated static func diagAudioMarker(demuxLoopPts: Double, dvrPumpPts: Double, isDVRSession: Bool) -> Double {
        isDVRSession ? dvrPumpPts : demuxLoopPts
    }

    private func emitDiagIfDue(clock: Double) {
        guard EngineLog.hasHostHandler || EngineLog.isEnabled(category: .swPlayback, level: .verbose) else { return }
        diagTickCounter += 1
        if let frontier = renderer.newestEnqueuedPtsSeconds, clock.isFinite { diagMinVideoLead = min(diagMinVideoLead, frontier - clock) }
        guard timeTimerInterval >= 1.0 || diagTickCounter % 4 == 0 else { return }
        let prevClock = diagPrevClock, d = demuxDiag.snapshot
        if d.sourceExhausted {
            if didEmitParkedDiag { return }
            if prevClock.isFinite, clock == prevClock { didEmitParkedDiag = true }
        }
        diagPrevClock = clock
        let audioMarker = Self.diagAudioMarker(demuxLoopPts: d.lastAudioPts, dvrPumpPts: audioLookahead.lastFedAudioPTS, isDVRSession: isLive && dvrRing != nil)
        let lead = audioMarker.isFinite && clock.isFinite ? audioMarker - clock : .nan
        let enqueued = framesEnqueued, dEnq = enqueued - diagPrevEnqueued; diagPrevEnqueued = enqueued
        let cadence = renderer.takeCadence()
        let dHanded = cadence.handedOver - diagPrevHandedOver; diagPrevHandedOver = cadence.handedOver
        let dLost = cadence.lostBeforeLayer - diagPrevLost; diagPrevLost = cadence.lostBeforeLayer
        let videoLead = diagMinVideoLead.isFinite ? diagMinVideoLead : nil; diagMinVideoLead = .infinity
        let spacing = (cadence.minDeltaSeconds != nil && cadence.maxDeltaSeconds != nil)
            ? String(format: "%.1f/%.1f", cadence.minDeltaSeconds! * 1000, cadence.maxDeltaSeconds! * 1000) : "-"
        let renderTarget = renderer
        Task { @MainActor [weak self] in
            let m = await renderTarget.loadRenderMetrics()
            guard let self else { return }
            let dropped = m?.dropped ?? -1, dDrop = dropped >= 0 ? dropped - self.diagPrevDropped : 0
            if dropped >= 0 { self.diagPrevDropped = dropped }
            let delay = m?.accumulatedDelay ?? -1, dDelay = delay >= 0 ? delay - self.diagPrevDelay : 0
            if delay >= 0 { self.diagPrevDelay = delay }
            let dclk = clock.isFinite && prevClock.isFinite ? clock - prevClock : .nan
            let layer = self.renderer.displayLayer
            let surface = layer.superlayer != nil ? "\(Int(layer.bounds.width))x\(Int(layer.bounds.height))" : "DETACHED"
            let r4d: String
            if #available(visionOS 1.1, *) { r4d = layer.isReadyForDisplay ? "y" : "n" } else { r4d = "-" }
            guard EngineLog.isEnabled(category: .swPlayback) else { return }
            let message = "[SWDiag] clk=\(String(format: "%.2f", clock)) dclk=\(dclk.isFinite ? String(format: "%.2f", dclk) : "-") "
                + "rate=\(String(format: "%.2f", self.audioOutput?.rate ?? 0)) aLead=\(lead.isFinite ? String(format: "%.2f", lead) : "-") "
                + "aRend=\(self.audioOutput?.diagRendererState ?? "-") aOut=\(self.audioOutput?.diagLevel ?? "-") vLead=\(videoLead.map { String(format: "%.2f", $0) } ?? "-") "
                + "parkedPkts=\(d.parked) rebuf=\(d.rebuffering ? "y" : "n") " + (d.sourceExhausted ? "eof=y " : "")
                + "enq=+\(dEnq) disp=+\(dHanded) lost=\(cadence.lostBeforeLayer)(\(dLost >= 0 ? "+" : "")\(dLost)) "
                + "skip=\(cadence.arrivalSkipped) dpts=\(spacing) layerDrop=\(dropped)(\(dDrop >= 0 ? "+" : "")\(dDrop)) "
                + "delay=\(delay >= 0 ? String(format: "%.2f", delay) : "-")(\(dDelay >= 0 ? "+" : "")\(String(format: "%.2f", dDelay))) "
                + "corrupt=\(m?.corrupted ?? -1) status=\(self.renderer.diagStatusName) surf=\(surface) r4d=\(r4d)"
            EngineLog.emitLazy(message, category: .swPlayback)
        }
    }

    enum HostError: Error, LocalizedError {
        case noVideoStream, repositionFailed
        var errorDescription: String? {
            switch self {
            case .noVideoStream: return "Source has no video stream"
            case .repositionFailed: return "Playback source could not resume at the requested position."
            }
        }
    }
}

// MARK: - AVPacket free helper, diagnostics & live recording

func av_packet_free_safe(_ packet: UnsafeMutablePointer<AVPacket>) {
    var p: UnsafeMutablePointer<AVPacket>? = packet
    trackedPacketFree(&p)
}

final class SWPlaybackDiagState: @unchecked Sendable {
    private struct Storage: Sendable {
        var lastAudioPts = Double.nan, audioFlushGeneration: UInt64 = 0, emptiedAudioPts = -Double.infinity
        var parked = 0, rebuffering = false, sourceExhausted = false
    }
    private let state = OSAllocatedUnfairLock(initialState: Storage())

    func update(lastAudioPts: Double, parked: Int, rebuffering: Bool, generation: UInt64) {
        state.withLock { s in
            if generation >= s.audioFlushGeneration, !(lastAudioPts.isFinite && lastAudioPts <= s.emptiedAudioPts) { s.lastAudioPts = lastAudioPts }
            s.parked = parked; s.rebuffering = rebuffering
        }
    }
    func audioFlushed(generation: UInt64) {
        state.withLock { s in
            guard generation >= s.audioFlushGeneration else { return }
            s.audioFlushGeneration = generation; s.lastAudioPts = .nan; s.emptiedAudioPts = -.infinity; s.sourceExhausted = false
        }
    }
    func audioQueueEmptied() {
        state.withLock { s in
            if s.lastAudioPts.isFinite { s.emptiedAudioPts = max(s.emptiedAudioPts, s.lastAudioPts) }
            s.lastAudioPts = .nan
        }
    }
    func markSourceExhausted() { state.withLock { $0.sourceExhausted = true } }
    var snapshot: (lastAudioPts: Double, parked: Int, rebuffering: Bool, sourceExhausted: Bool) {
        state.withLock { ($0.lastAudioPts, $0.parked, $0.rebuffering, $0.sourceExhausted) }
    }
}

extension SoftwarePlaybackHost: LiveRecordingHost {
    func recordingStreamDescriptors() -> [RecordingStreamDescriptor] {
        guard let demuxer else { return [] }
        let videoIndex = demuxer.videoStreamIndex
        return [videoIndex, demuxer.audioStreamIndex].compactMap { idx -> RecordingStreamDescriptor? in
            guard idx >= 0, let stream = demuxer.stream(at: idx) else { return nil }
            return RecordingStreamDescriptor(sourceStreamIndex: idx, timeBaseNum: stream.pointee.time_base.num,
                                             timeBaseDen: stream.pointee.time_base.den, codecParameters: stream.pointee.codecpar,
                                             isVideo: idx == videoIndex)
        }
    }
    func setRecordingSink(_ sink: LiveRecordingSink?) { recordingSinkBox.withLockUnchecked { $0 = sink } }
    nonisolated func tapForRecording(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard let sink = recordingSinkBox.withLockUnchecked({ $0 }), let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        sink.accept(packetBytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)),
                    sourceStreamIndex: packet.pointee.stream_index, pts: packet.pointee.pts, dts: packet.pointee.dts,
                    duration: packet.pointee.duration, isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)
    }
}

@MainActor
final class SoftwareResidentRangePublication {
    private var task: Task<Void, Never>?
    private var revision: UInt64 = 0
    func invalidate() { revision &+= 1; task?.cancel(); task = nil }
    @discardableResult
    func sample(_ read: @escaping @Sendable () async -> [ClosedRange<Double>],
                publish: @escaping @MainActor ([ClosedRange<Double>]) -> Void) -> Task<Void, Never>? {
        guard task == nil else { return nil }
        let token = revision
        task = Task { [weak self] in
            let ranges = await BlockingWork.detached(priority: .utility, operation: read).value
            guard let self, !Task.isCancelled, self.revision == token else { return }
            self.task = nil; publish(ranges)
        }
        return task
    }
}
