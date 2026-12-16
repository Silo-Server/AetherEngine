import Foundation
import AVFoundation
import CoreMedia
import Combine
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// FFmpeg audio-only playback host with computed `NSCondition` back-pressure waits and 0 Hz idle pause.
@MainActor
final class AudioPlaybackHost {
    @Published private(set) var isReady = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rate: Float = 0
    @Published private(set) var failure: PlaybackErrorInfo?
    @Published private(set) var didReachEnd = false

    private struct Flags: Sendable {
        var isPlaying = false, stopRequested = false, lastRate: Float = 1.0, clockArmed = false
        var sessionZeroSeconds: Double = 0, seekGeneration: UInt64 = 0
    }
    private final class WeakHost: @unchecked Sendable { weak var value: AudioPlaybackHost?; init(_ v: AudioPlaybackHost) { value = v } }
    private final class DemuxWake: @unchecked Sendable {
        private let c = NSCondition()
        func broadcast() { c.lock(); c.broadcast(); c.unlock() }
        func wait(for seconds: Double?, check: () -> Bool) {
            c.lock(); defer { c.unlock() }
            if let seconds { if check() { _ = c.wait(until: Date(timeIntervalSinceNow: seconds)) } }
            else { while check() { c.wait() } }
        }
    }

    private let flags = OSAllocatedUnfairLock(initialState: Flags()), demuxWake = DemuxWake()
    private let demuxQueue = DispatchQueue(label: "engine.audio.demux", qos: .userInitiated)
    private let seekQueue = DispatchQueue(label: "engine.audio.seek", qos: .userInitiated)
    private static let seekBudgetSeconds: TimeInterval = 8.0

    private var audioDecoder: AudioDecoder?, audioOutput: AudioOutput?, demuxer: Demuxer?, audioStreamIndex: Int32 = -1
    private var timeTimer: AnyCancellable?, initialClockTime: CMTime = .zero
    private var demuxLoopStarted = false, pausedByHost = false, didParkClockAtEnd = false, seekInFlight = false, inFlightSeekResumeIntent = false

    var seekLandsPlaying: Bool { inFlightSeekResumeIntent }
    var audioShaping = AudioShaping(), audioBridgeMode: AudioBridgeMode = .surroundCompat
    var normalizationGainDB: Double? { didSet { audioDecoder?.normalizationGainDB = normalizationGainDB } }
    var normalizationStatistics: NormalizationGainProcessor.Statistics? { audioDecoder?.normalizationStatistics }
    var volume: Float = 1.0 { didSet { audioOutput?.volume = volume } }

    var normalizationReport: NormalizationGainReport? {
        let stats = normalizationStatistics
        guard let req = normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB) else {
            return stats.map { NormalizationGainReport(requestedDB: 0, appliedDB: 0, host: .ffmpeg, stage: .decoder, statistics: $0, note: nil) }
        }
        return NormalizationGainReport(requestedDB: req, appliedDB: req, host: .ffmpeg, stage: .decoder, statistics: stats, note: nil)
    }

    nonisolated private func wakeDemux() { demuxWake.broadcast() }
    nonisolated var isPlaying: Bool { get { flags.withLock { $0.isPlaying } } set { flags.withLock { $0.isPlaying = newValue }; wakeDemux() } }
    nonisolated var stopRequested: Bool { get { flags.withLock { $0.stopRequested } } set { flags.withLock { $0.stopRequested = newValue }; wakeDemux() } }

    nonisolated static func clockAnchor(initialClockTime: CMTime, firstPTS: CMTime) -> (anchor: CMTime, sessionZeroSeconds: Double) {
        let r = SWClockAnchorPolicy.resolve(initialSeconds: initialClockTime.seconds, firstSampleSeconds: firstPTS.isValid ? firstPTS.seconds : .nan)
        return (r.anchorSeconds == initialClockTime.seconds ? initialClockTime : CMTime(seconds: r.anchorSeconds, preferredTimescale: 90_000), r.sessionZeroSeconds)
    }

    nonisolated static func publishedTime(raw: Double, sessionZeroSeconds: Double) -> Double {
        sessionZeroSeconds > 0 ? max(0, raw - sessionZeroSeconds) : raw
    }

    init() {}
    deinit { flags.withLock { $0.stopRequested = true; $0.isPlaying = false }; demuxWake.broadcast() }

    func load(demuxer dem: Demuxer, startPosition: Double?, audioSourceStreamIndex: Int32?) async throws {
        if stopRequested { dem.markClosed(); BlockingWork.detached { dem.close() }; throw CancellationError() }
        self.demuxer = dem; self.duration = dem.duration
        let idx = audioSourceStreamIndex ?? dem.audioStreamIndex
        guard idx >= 0, let aStream = dem.stream(at: idx) else { throw HostError.noAudioStream }
        let aDec = AudioDecoder()
        aDec.shaping = audioShaping; aDec.bridgeMode = audioBridgeMode; aDec.normalizationGainDB = normalizationGainDB
        try aDec.open(stream: aStream)
        audioDecoder = aDec; audioStreamIndex = idx
        audioOutput = AudioOutput(); audioOutput?.volume = volume

        if let start = startPosition, start.isFinite, start > 0 {
            _ = await dem.seekBounded(to: start, timeout: Self.seekBudgetSeconds, on: seekQueue)
            guard !stopRequested else { return }
            initialClockTime = CMTime(seconds: start, preferredTimescale: 90_000); currentTime = start
        } else { initialClockTime = .zero }
        isReady = true
    }

    func play() {
        audioOutput?.setPlaybackEnabled(true)
        let f = flags.withLock { $0 }
        switch RendererClockResume.onPlay(hostPaused: pausedByHost, clockArmed: f.clockArmed && demuxLoopStarted,
                                          synchronizerRate: audioOutput?.rate ?? 0, rebuffering: false, parkedAtEndOfMedia: didParkClockAtEnd) {
        case .resumeHostPause: pausedByHost = false; if f.clockArmed { audioOutput?.setRate(f.lastRate) }
        case .restartStalledClock: if let aOut = audioOutput { aOut.seekClock(to: aOut.currentTime, rate: f.lastRate) }
        case .none: break
        }
        if !demuxLoopStarted { demuxLoopStarted = true; startDemuxLoop() }
        rate = f.lastRate; isPlaying = true; inFlightSeekResumeIntent = true; startTimeUpdates()
    }

    #if DEBUG
    func stallClockForTesting() -> Bool {
        guard let aOut = audioOutput, flags.withLock({ $0.clockArmed }), demuxLoopStarted else { return false }
        aOut.pause(); return true
    }
    var clockRateForTesting: Float? { audioOutput?.rate }
    var resumeRateForTesting: Float { flags.withLock { $0.lastRate } }
    var clockSecondsForTesting: Double? { audioOutput?.currentTimeSeconds }
    var isClockArmedForTesting: Bool { flags.withLock { $0.clockArmed } }
    var sessionZeroForTesting: Double { flags.withLock { $0.sessionZeroSeconds } }
    var outputVolumeForTesting: Float? { audioOutput?.volume }
    #endif

    func pause() {
        audioOutput?.setPlaybackEnabled(false)
        pausedByHost = true; rate = 0; isPlaying = false; inFlightSeekResumeIntent = false
        stopTimeUpdates(); publishCurrentTimeNow()
    }

    func setRate(_ newRate: Float) {
        if newRate == 0 { pause(); return }
        let armed = flags.withLock { s -> Bool in s.lastRate = newRate; return s.clockArmed && s.isPlaying }
        wakeDemux(); rate = newRate; if armed { audioOutput?.setRate(newRate) }
    }

    func setResumeRate(_ rate: Float) { guard rate != 0 else { return }; flags.withLock { $0.lastRate = rate }; wakeDemux() }

    @discardableResult
    func seek(to seconds: Double) async -> Demuxer.RepositionOutcome {
        guard let dem = demuxer else { return .stalled }
        let (generation, wasPlaying) = flags.withLock { state in
            let playing = state.isPlaying
            state.isPlaying = false
            state.seekGeneration &+= 1
            return (state.seekGeneration, playing)
        }
        wakeDemux()
        didParkClockAtEnd = false
        inFlightSeekResumeIntent = SeekResumeIntent.resolve(isPlaying: wasPlaying, seekInFlight: seekInFlight, inFlightIntent: inFlightSeekResumeIntent)
        audioDecoder?.flush()
        audioOutput?.flush()

        let sourceSeconds = SWClockAnchorPolicy.sourceSeconds(forSession: seconds, sessionZeroSeconds: flags.withLock { $0.sessionZeroSeconds })
        currentTime = seconds; seekInFlight = true
        let outcome = await dem.seekBounded(to: sourceSeconds, timeout: Self.seekBudgetSeconds, on: seekQueue,
                                            isSuperseded: { [weak self] in self?.flags.withLock { $0.seekGeneration } != generation })
        guard flags.withLock({ $0.seekGeneration == generation && !$0.stopRequested }) else { return .superseded }
        seekInFlight = false; currentTime = seconds

        let targetTime = CMTime(seconds: sourceSeconds, preferredTimescale: 90_000)
        guard demuxLoopStarted else { initialClockTime = targetTime; return outcome }
        if inFlightSeekResumeIntent {
            audioOutput?.seekClock(to: targetTime, rate: flags.withLock { $0.lastRate }); isPlaying = true; startTimeUpdates()
        } else {
            audioOutput?.seekClock(to: targetTime, rate: 0); pausedByHost = true; stopTimeUpdates()
        }
        flags.withLock { $0.clockArmed = true }
        return outcome
    }

    func stop() { stopDetachingDemuxer()?.close() }

    func stopDetachingDemuxer() -> Demuxer? {
        demuxer?.markClosed()
        flags.withLock { $0.stopRequested = true; $0.isPlaying = false }; wakeDemux()
        seekInFlight = false; stopTimeUpdates()
        audioOutput?.stop(); audioOutput = nil; audioDecoder?.close(); audioDecoder = nil
        let held = demuxer; demuxer = nil; isReady = false; return held
    }

    private func startDemuxLoop() {
        guard let dem = demuxer else { return }
        let box = WeakHost(self), aDec = audioDecoder, aOut = audioOutput, aIdx = audioStreamIndex
        let wake = demuxWake, flagsLock = flags, initClock = initialClockTime
        demuxQueue.async {
            Self.runDemuxLoop(hostBox: box, demuxer: dem, audioDecoder: aDec, audioOutput: aOut,
                              audioStreamIndex: aIdx, wake: wake, flags: flagsLock, initialClockTime: initClock)
        }
    }

    nonisolated private static func runDemuxLoop(
        hostBox: WeakHost, demuxer: Demuxer, audioDecoder: AudioDecoder?, audioOutput: AudioOutput?,
        audioStreamIndex: Int32, wake: DemuxWake, flags: OSAllocatedUnfairLock<Flags>, initialClockTime: CMTime
    ) {
        let maxBufferAhead = 8.0, lowWaterAhead = 6.0
        var lastEnqueuedEnd = 0.0, seenGen = flags.withLock { $0.seekGeneration }

        func trackEnd(_ buffers: [CMSampleBuffer]) {
            guard let last = buffers.last else { return }
            let end = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(last)) + CMTimeGetSeconds(CMSampleBufferGetDuration(last))
            if end.isFinite, end > lastEnqueuedEnd { lastEnqueuedEnd = end }
        }

        func iteration() -> Bool {
            let snap = flags.withLock { $0 }
            if !snap.isPlaying {
                wake.wait(for: nil) { flags.withLock { !$0.isPlaying && !$0.stopRequested } }
                return true
            }
            if snap.seekGeneration != seenGen { seenGen = snap.seekGeneration; lastEnqueuedEnd = 0 }

            if snap.clockArmed, let aOut = audioOutput {
                while true {
                    let s = flags.withLock { $0 }
                    if s.stopRequested { return false }
                    if !s.isPlaying || s.seekGeneration != seenGen { return true }
                    let lead = lastEnqueuedEnd - aOut.currentTimeSeconds
                    guard lead > maxBufferAhead else { break }
                    let wait = max(0.05, min(2.0, (lead - lowWaterAhead) / Double(max(aOut.rate, s.lastRate, 0.25))))
                    wake.wait(for: wait) { flags.withLockUnchecked { !$0.stopRequested && $0.isPlaying && $0.seekGeneration == seenGen } }
                }
            }

            let epochBeforeRead = audioOutput?.epoch ?? 0
            let packet: UnsafeMutablePointer<AVPacket>?
            do { packet = try demuxer.readPacket() } catch {
                if flags.withLock({ $0.stopRequested }) { return false }
                let msg = "Playback error: \(error.localizedDescription)", kind = PlaybackErrorKind.decryptionKind(of: error) ?? .audioSessionFailed
                Task { @MainActor in hostBox.value?.failure = PlaybackErrorInfo(kind: kind, message: msg) }
                return false
            }

            guard let packet else {
                if let aDec = audioDecoder, let aOut = audioOutput, flags.withLockUnchecked({ $0.seekGeneration == seenGen }) {
                    let drained = aDec.drain()
                    if flags.withLockUnchecked({ $0.seekGeneration == seenGen }),
                       drained.allSatisfy({ aOut.enqueue(sampleBuffer: $0, ifEpoch: epochBeforeRead) }) { trackEnd(drained) }
                }
                audioDecoder?.flush()
                while flags.withLockUnchecked({ !$0.stopRequested && $0.seekGeneration == seenGen }) {
                    let remaining = (lastEnqueuedEnd - 0.25) - (audioOutput?.currentTimeSeconds ?? lastEnqueuedEnd)
                    guard remaining > 0 else { break }
                    if !flags.withLock({ $0.isPlaying }) {
                        wake.wait(for: nil) { flags.withLockUnchecked { !$0.isPlaying && !$0.stopRequested && $0.seekGeneration == seenGen } }
                        continue
                    }
                    let wait = max(0.05, min(1.0, remaining / Double(max(audioOutput?.rate ?? 0, 0.25))))
                    wake.wait(for: wait) { flags.withLockUnchecked { !$0.stopRequested && $0.isPlaying && $0.seekGeneration == seenGen } }
                }
                if flags.withLockUnchecked({ $0.seekGeneration != seenGen }) { return true }
                if flags.withLock({ $0.stopRequested }) { return false }
                let gen = seenGen, endPos = lastEnqueuedEnd
                Task { @MainActor in
                    guard let host = hostBox.value, host.flags.withLock({ $0.seekGeneration == gen }) else { return }
                    host.parkClockAtEndOfMedia(lastEnqueuedEnd: endPos); host.didReachEnd = true; host.isPlaying = false
                }
                return false
            }

            defer { av_packet_unref(packet); av_packet_free_safe(packet) }
            if flags.withLockUnchecked({ $0.seekGeneration != seenGen }) { return true }

            if packet.pointee.stream_index == audioStreamIndex, let aDec = audioDecoder, let aOut = audioOutput {
                let buffers = aDec.decode(packet: packet)
                if flags.withLockUnchecked({ $0.seekGeneration != seenGen }) { return true }
                for buf in buffers { if !aOut.enqueue(sampleBuffer: buf, ifEpoch: epochBeforeRead) { return true } }
                trackEnd(buffers)
                if !flags.withLock({ $0.clockArmed }), !buffers.isEmpty {
                    let resolved = clockAnchor(initialClockTime: initialClockTime, firstPTS: CMSampleBufferGetPresentationTimeStamp(buffers[0]))
                    if resolved.sessionZeroSeconds > 0 { flags.withLock { $0.sessionZeroSeconds = resolved.sessionZeroSeconds } }
                    aOut.seekClock(to: resolved.anchor, rate: flags.withLock { $0.lastRate })
                    let revision = aOut.clockCommandRevision
                    let armGen = flags.withLock { s -> UInt64 in s.clockArmed = true; return s.seekGeneration }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let host = hostBox.value, host.audioOutput === aOut, host.flags.withLock({ $0.seekGeneration == armGen }) else { return }
                            guard host.pausedByHost || (!host.didParkClockAtEnd && !host.didReachEnd) else { return }
                            let s = host.flags.withLock { $0 }; aOut.setRate(s.isPlaying ? s.lastRate : 0, ifRevision: revision)
                        }
                    }
                }
            }
            return true
        }

        while !flags.withLock({ $0.stopRequested }) { if !autoreleasepool(invoking: iteration) { break } }
    }

    private func parkClockAtEndOfMedia(lastEnqueuedEnd: Double) {
        guard !didParkClockAtEnd else { return }
        didParkClockAtEnd = true
        guard flags.withLock({ $0.clockArmed }), let aOut = audioOutput else { return }
        let clock = aOut.currentTimeSeconds, tail = SoftwareEndOfMediaClock.tailPlayoutSeconds(clockSeconds: clock, lastAudioPts: lastEnqueuedEnd)
        guard tail > 0 else { return parkClockNow(notAfter: lastEnqueuedEnd) }
        let target = clock + tail, generation = flags.withLock { $0.seekGeneration }
        Task { @MainActor [weak self] in
            var wait = tail
            while true {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard let self, self.flags.withLock({ $0.seekGeneration == generation }), self.didParkClockAtEnd, let aOut = self.audioOutput else { return }
                guard let next = SoftwareEndOfMediaClock.parkWaitSeconds(clockSeconds: aOut.currentTimeSeconds, rate: aOut.rate, target: target) else {
                    return self.parkClockNow(notAfter: lastEnqueuedEnd)
                }
                wait = next
            }
        }
    }

    private func parkClockNow(notAfter latest: Double) {
        guard !stopRequested, let aOut = audioOutput else { return }
        aOut.pause(notAfter: latest); rate = 0; stopTimeUpdates(); publishCurrentTimeNow()
    }

    private func startTimeUpdates() {
        guard timeTimer == nil else { return }
        timeTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.publishCurrentTimeNow() }
    }

    private func stopTimeUpdates() { timeTimer?.cancel(); timeTimer = nil }

    private func publishCurrentTimeNow() {
        guard let aOut = audioOutput, !seekInFlight else { return }
        let t = aOut.currentTimeSeconds
        if t.isFinite, t >= 0 { currentTime = Self.publishedTime(raw: t, sessionZeroSeconds: flags.withLock { $0.sessionZeroSeconds }) }
    }

    enum HostError: Error, LocalizedError {
        case noAudioStream
        var errorDescription: String? { "Source has no audio stream" }
    }
}
