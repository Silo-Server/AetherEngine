import Foundation
import AVFoundation
import CoreMedia
import QuartzCore
import Accelerate

/// Audio output via `AVSampleBufferAudioRenderer` + `AVSampleBufferRenderSynchronizer` (master clock).
final class AudioOutput: @unchecked Sendable {
    struct PrerollTransition: Sendable, Equatable { let generation: Int, event: ClockHoldEvent }

    static let prerollTimeout: Double = 2, prerollProgressCap: Double = 6, prerollStartLead: Double = 0.25
    static let anchorSettles = 1.0, anchorSlack = 0.05
    private static let fallbackPrerollInterval: Double = 0.025

    let renderer = AVSampleBufferAudioRenderer(), synchronizer = AVSampleBufferRenderSynchronizer(), timeline = RendererTimeline()

    private let lock = NSLock(), outputLatency: @Sendable () -> Double
    private let automaticFlushQueue = DispatchQueue(label: "engine.audio.autoflush")
    private let prerollQueue = DispatchQueue(label: "aether.audio.preroll", qos: .userInteractive)

    @MainActor private var attachedVideoLayer: AVSampleBufferDisplayLayer?
    @MainActor private var videoLayerRemovalTask: Task<Void, Never>?

    private var playbackEnabled = true, _clockCommandRevision: UInt64 = 0, _epoch: UInt64 = 0, commandedRate: Float = 0
    private var clockAnchor: (time: CMTime, at: CFTimeInterval)?
    private var presentationOffset: CMTime = .zero, loggedOffsetInEffect = false, automaticFlushObserver: NSObjectProtocol?
    private var _automaticFlushCount = 0, shiftedTimebase: CMTimebase?, _loggedRendererError = false
    private var _peak: Float?, _measuresPeak = false

    private var _videoPrerollSatisfied: (@Sendable (Double) -> Bool?)?, _videoPrerollProgress: (@Sendable () -> UInt64)?
    private var _onPrerollTransition: (@Sendable (PrerollTransition) -> Void)?
    private var prerollGeneration = 0, prerollRate: Float?, prerollWait: PrerollWait?, prerollWorkItem: DispatchWorkItem?, prerollNotifyPending = false

    private struct PrerollWait: Sendable {
        let gen: Int, time: CMTime, started: CFTimeInterval
        var progress: UInt64?, progressAt: CFTimeInterval, drivenByNotifier: Bool
    }

    var clockCommandRevision: UInt64 { lock.withLock { _clockCommandRevision } }
    var epoch: UInt64 { lock.withLock { _epoch } }
    var rate: Float { synchronizer.rate }
    var isCommandedToRun: Bool { lock.withLock { commandedRate != 0 || prerollRate != nil } }
    var automaticFlushCount: Int { lock.withLock { _automaticFlushCount } }
    var isReadyForMoreMediaData: Bool { renderer.isReadyForMoreMediaData }
    var prerollPending: Bool { lock.withLock { prerollRate != nil } }
    var volume: Float { get { renderer.volume } set { renderer.volume = newValue } }
    var currentTime: CMTime { timeline.sourceTime(forRenderer: synchronizer.currentTime()) }
    var currentTimeSeconds: Double { let t = CMTimeGetSeconds(currentTime); return t.isFinite ? t : 0 }

    var videoPrerollSatisfied: (@Sendable (Double) -> Bool?)? { get { lock.withLock { _videoPrerollSatisfied } } set { lock.withLock { _videoPrerollSatisfied = newValue } } }
    var videoPrerollProgress: (@Sendable () -> UInt64)? { get { lock.withLock { _videoPrerollProgress } } set { lock.withLock { _videoPrerollProgress = newValue } } }
    var onPrerollTransition: (@Sendable (PrerollTransition) -> Void)? { get { lock.withLock { _onPrerollTransition } } set { lock.withLock { _onPrerollTransition = newValue } } }

    var sourceTimebase: CMTimebase {
        guard let origin = timeline.origin, origin != 0 else { return synchronizer.timebase }
        return lock.withLock {
            if let shiftedTimebase { return shiftedTimebase }
            var child: CMTimebase?
            guard CMTimebaseCreateWithSourceTimebase(allocator: kCFAllocatorDefault, sourceTimebase: synchronizer.timebase, timebaseOut: &child) == noErr, let child,
                  CMTimebaseSetRateAndAnchorTime(child, rate: 1, anchorTime: RendererTimeline.cmTime(origin), immediateSourceTime: .zero) == noErr else { return synchronizer.timebase }
            shiftedTimebase = child; return child
        }
    }

    var diagRendererState: String {
        let status = renderer.status == .rendering ? "rendering" : renderer.status == .failed ? "failed" : renderer.status == .unknown ? "unknown" : "?"
        let error = (renderer.error as NSError?).map { "\($0.domain)/\($0.code)" } ?? "-"
        return "\(status)/\(renderer.hasSufficientMediaDataForReliablePlaybackStart ? "y" : "n")/\(error)"
    }

    /// Loudest sample enqueued since the last call. Tells silence in the stream from sound that is lost after the
    /// renderer. Measuring starts with the first call. Nil: nothing measured, or not float PCM.
    func takePeak() -> Float? { lock.withLock { defer { _peak = nil; _measuresPeak = true }; return _peak } }

    var diagLevel: String {
        let level = takePeak().map { $0 > 0 ? String(format: "%.0fdB", 20 * log10($0)) : "silent" } ?? "-"
        return level + "/" + (renderer.isMuted ? "muted" : String(format: "%.2f", renderer.volume))
    }

    static func peak(of sampleBuffer: CMSampleBuffer) -> Float? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32,
              let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let total = CMBlockBufferGetDataLength(block)
        var peak: Float = 0, offset = 0
        while offset < total {
            var length = 0, bytes: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: offset, lengthAtOffsetOut: &length, totalLengthOut: nil, dataPointerOut: &bytes) == noErr,
                  let bytes, length >= 4, Int(bitPattern: bytes) % 4 == 0 else { return nil }
            var part: Float = 0
            bytes.withMemoryRebound(to: Float.self, capacity: length / 4) { vDSP_maxmgv($0, 1, &part, vDSP_Length(length / 4)) }
            peak = max(peak, part); offset += length
        }
        return total > 0 ? peak : nil
    }

    static let sessionOutputLatency: @Sendable () -> Double = {
        #if os(iOS) || os(tvOS)
        AVAudioSession.sharedInstance().outputLatency
        #else
        0
        #endif
    }

    init(outputLatency: @escaping @Sendable () -> Double = AudioOutput.sessionOutputLatency) {
        self.outputLatency = outputLatency
        synchronizer.addRenderer(renderer)
        renderer.allowedAudioSpatializationFormats = .multichannel
        AudioRatePolicy.apply(to: renderer)
        automaticFlushObserver = NotificationCenter.default.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer, queue: nil) { [weak self] note in
            guard let self else { return }
            let from = (note.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue).map { self.timeline.sourceTime(forRenderer: $0.timeValue).seconds }
            self.automaticFlushQueue.async { [weak self] in
                guard let self else { return }
                let count: Int = self.lock.withLock { self._automaticFlushCount += 1; self.renderer.flush(); return self._automaticFlushCount }
                EngineLog.emitLazy("[AudioOutput] AE#549 renderer flushed itself (#\(count)): dropped from \(from.map { String(format: "%.3f", $0) } ?? "unknown")s, clock at \(String(format: "%.3f", currentTimeSeconds))s rate=\(rate)", category: .swPlayback)
            }
        }
    }

    deinit {
        if let automaticFlushObserver { NotificationCenter.default.removeObserver(automaticFlushObserver) }
        lock.withLock { prerollWorkItem?.cancel(); prerollWorkItem = nil }
    }

    @MainActor func attachVideoLayer(_ displayLayer: AVSampleBufferDisplayLayer) {
        precondition(videoLayerRemovalTask == nil, "Await video layer removal before attaching again")
        guard attachedVideoLayer !== displayLayer else { return }
        precondition(attachedVideoLayer == nil, "An audio output owns only one video layer")
        synchronizer.addRenderer(displayLayer.sampleBufferRenderer); attachedVideoLayer = displayLayer
    }

    @MainActor @discardableResult
    func detachVideoLayer(_ displayLayer: AVSampleBufferDisplayLayer,
                          removeRenderer: @escaping @MainActor (AVSampleBufferRenderSynchronizer, AVSampleBufferDisplayLayer) async -> Void = AudioOutput.removeVideoRenderer) -> Task<Void, Never>? {
        guard attachedVideoLayer === displayLayer else { return nil }
        if let videoLayerRemovalTask { return videoLayerRemovalTask }
        let task = Task { @MainActor [self, displayLayer] in
            await removeRenderer(synchronizer, displayLayer)
            attachedVideoLayer = nil; videoLayerRemovalTask = nil; withExtendedLifetime((self, displayLayer)) {}
        }
        videoLayerRemovalTask = task; return task
    }

    @MainActor private static func removeVideoRenderer(from synchronizer: AVSampleBufferRenderSynchronizer, displayLayer: AVSampleBufferDisplayLayer) async {
        await withCheckedContinuation { c in synchronizer.removeRenderer(displayLayer.sampleBufferRenderer, at: .invalid) { _ in c.resume() } }
    }

    // A command must not write a pre-seek reading back while the synchronizer takes up the new anchor.
    var resumeTime: CMTime { lock.withLock { timeline.sourceTime(forRenderer: commandTimeLocked()) } }

    private func commandTimeLocked() -> CMTime {
        guard let anchor = clockAnchor else { return synchronizer.currentTime() }
        return Self.resumeTime(read: synchronizer.currentTime(), anchor: anchor.time, rate: commandedRate,
                               elapsed: CACurrentMediaTime() - anchor.at)
    }

    static func resumeTime(read: CMTime, anchor: CMTime, rate: Float, elapsed: Double) -> CMTime {
        guard anchor.isNumeric else { return read }
        if rate == 0 { return anchor }
        guard elapsed < anchorSettles, read.isNumeric else { return read }
        // A real first audio packet can start a little before the picture.
        let delta = CMTimeSubtract(read, anchor).seconds
        return delta < -anchorSlack || delta > Double(rate) * elapsed + anchorSlack ? anchor : read
    }

    private func commandRate(_ rate: Float, time: CMTime, atHostTime host: CMTime? = nil) {
        commandedRate = rate; clockAnchor = (time, CACurrentMediaTime())
        if let host { synchronizer.setRate(rate, time: time, atHostTime: host) } else { synchronizer.setRate(rate, time: time) }
    }

    private func commandCurrentTimeLocked(_ rate: Float) -> Double {
        _clockCommandRevision &+= 1; endPreroll()
        let at = commandTimeLocked(); commandRate(rate, time: at)
        return timeline.sourceSeconds(forRenderer: at.seconds)
    }

    func setPlaybackEnabled(_ enabled: Bool) {
        let src: Double? = lock.withLock { playbackEnabled = enabled; return enabled ? nil : commandCurrentTimeLocked(0) }
        if let src { EngineLog.emitLazy("[AudioOutput] pause at t=\(String(format: "%.3f", src)) (host transport disabled)", category: .swPlayback) }
    }

    func setRate(_ rate: Float, ifRevision revision: UInt64? = nil) {
        if rate > 0, updatePrerollRate(rate, ifRevision: revision) { return }
        if rate > 0, lock.withLock({ rate == commandedRate }) { return }
        if rate > 0, synchronizer.rate == 0, let ready = videoPrerollSatisfied {
            let start = resumeTime
            if ready(start.seconds) != nil { seekClock(to: start, rate: rate, ifRevision: revision); return }
        }
        let src: Double? = lock.withLock {
            ((rate != 0 && !playbackEnabled) || (revision != nil && revision != _clockCommandRevision)) ? nil : commandCurrentTimeLocked(rate)
        }
        if let src { EngineLog.emitLazy("[AudioOutput] setRate \(rate) at t=\(String(format: "%.3f", src))", category: .swPlayback) }
    }

    func pause() {
        let src = lock.withLock { commandCurrentTimeLocked(0) }
        EngineLog.emitLazy("[AudioOutput] pause at t=\(String(format: "%.3f", src))", category: .swPlayback)
    }

    func pause(notAfter latest: Double) {
        let at: CMTime = lock.withLock {
            _clockCommandRevision &+= 1; endPreroll()
            let now = timeline.sourceTime(forRenderer: commandTimeLocked())
            let clamped = SoftwareEndOfMediaClock.parkSeconds(clockSeconds: CMTimeGetSeconds(now), notAfter: latest)
                .map { CMTime(seconds: $0, preferredTimescale: 90_000) } ?? now
            commandRate(0, time: timeline.rendererTime(forSource: clamped)); return clamped
        }
        EngineLog.emitLazy("[AudioOutput] pause at t=\(String(format: "%.3f", at.seconds))", category: .swPlayback)
    }

    func setPresentationOffset(seconds: Double) {
        lock.withLock { presentationOffset = seconds == 0 ? .zero : CMTime(seconds: seconds, preferredTimescale: 90_000); loggedOffsetInEffect = false }
    }

    @discardableResult
    func enqueue(sampleBuffer: CMSampleBuffer, ifEpoch epoch: UInt64? = nil) -> Bool {
        var offsetLine: String?
        let accepted: Bool = lock.withLock {
            if let epoch, epoch != _epoch { return false }
            let offset = presentationOffset, shift = CMTimeSubtract(offset, timeline.offset(latchingFrom: sampleBuffer))
            let delivered = shift == .zero ? sampleBuffer : Self.retimed(sampleBuffer, by: shift)
            if offset != .zero, !loggedOffsetInEffect, delivered !== sampleBuffer {
                loggedOffsetInEffect = true
                let source = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                offsetLine = "[AudioOutput] AE#464 audio delay: " + String(format: "%+.0f ms (%.3fs -> %.3fs)", offset.seconds * 1000, source, source + offset.seconds)
            }
            if _measuresPeak, let peak = Self.peak(of: sampleBuffer) { _peak = max(_peak ?? 0, peak) }
            renderer.enqueue(delivered)
            #if DEBUG
            afterRendererEnqueueForTesting?()
            #endif
            return true
        }
        guard accepted else { return false }
        if let offsetLine { EngineLog.emitLazy(offsetLine, category: .swPlayback) }
        if !_loggedRendererError, let err = renderer.error {
            _loggedRendererError = true
            let fmt = CMSampleBufferGetFormatDescription(sampleBuffer).flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            EngineLog.emitLazy("[AudioOutput] ERROR: renderer error on format \(fmt.map { String(format: "0x%08x", $0.mFormatID) } ?? "?"): \(err)", category: .swPlayback)
        }
        return true
    }

    #if DEBUG
    var afterRendererEnqueueForTesting: (@Sendable () -> Void)?
    func holdPrerollForTesting(rate: Float) { lock.withLock { _clockCommandRevision &+= 1; endPreroll(); prerollRate = rate } }
    var prerollRateForTesting: Float? { lock.withLock { prerollRate } }
    #endif

    static func retimed(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer {
        guard offset != .zero else { return sampleBuffer }
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr, count > 0 else { return sampleBuffer }
        func shift(_ t: inout CMSampleTimingInfo) {
            guard t.presentationTimeStamp.isValid else { return }
            t.presentationTimeStamp = CMTimeAdd(t.presentationTimeStamp, offset)
            if t.decodeTimeStamp.isValid { t.decodeTimeStamp = CMTimeAdd(t.decodeTimeStamp, offset) }
        }
        var shifted: CMSampleBuffer?
        if count == 1 {
            var t = CMSampleTimingInfo.invalid
            guard CMSampleBufferGetSampleTimingInfo(sampleBuffer, at: 0, timingInfoOut: &t) == noErr else { return sampleBuffer }
            shift(&t)
            return CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer, sampleTimingEntryCount: 1, sampleTimingArray: &t, sampleBufferOut: &shifted) == noErr ? (shifted ?? sampleBuffer) : sampleBuffer
        }
        var timings = [CMSampleTimingInfo](repeating: .invalid, count: Int(count))
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timings, entriesNeededOut: nil) == noErr else { return sampleBuffer }
        for i in timings.indices { shift(&timings[i]) }
        return CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer, sampleTimingEntryCount: count, sampleTimingArray: &timings, sampleBufferOut: &shifted) == noErr ? (shifted ?? sampleBuffer) : sampleBuffer
    }

    func flush() { lock.withLock { _clockCommandRevision &+= 1; _epoch &+= 1; renderer.flush() } }

    func stop() {
        lock.withLock {
            _clockCommandRevision &+= 1; _epoch &+= 1; playbackEnabled = false; endPreroll()
            if synchronizer.rate != 0 { commandRate(0, time: .zero) }
            commandedRate = 0; clockAnchor = nil; renderer.flush()
        }
    }

    func seekClock(to time: CMTime, rate: Float, ifRevision revision: UInt64? = nil) {
        let preroll = rate > 0 ? videoPrerollSatisfied?(time.seconds) : nil, progress = preroll == false ? videoPrerollProgress?() : nil
        lock.lock(); defer { lock.unlock() }
        if let revision, revision != _clockCommandRevision { return }
        let rate = playbackEnabled ? rate : 0
        _clockCommandRevision &+= 1
        EngineLog.emitLazy("[AudioOutput] seekClock to=\(String(format: "%.3f", time.seconds)) rate=\(rate)", category: .swPlayback)
        endPreroll()
        switch rate > 0 ? preroll : nil {
        case nil: commandRate(rate, time: timeline.rendererTime(forSource: time))
        case true?: startAfterPreroll(rate: rate, time: time)
        case false?:
            commandRate(0, time: timeline.rendererTime(forSource: time))
            let gen = prerollGeneration, started = CACurrentMediaTime()
            prerollRate = rate
            prerollWait = PrerollWait(gen: gen, time: time, started: started, progress: progress, progressAt: started, drivenByNotifier: false)
            _onPrerollTransition?(PrerollTransition(generation: gen, event: .began))
            schedulePrerollCheckLocked(gen: gen, delay: Self.fallbackPrerollInterval)
        }
    }

    static func prerollKeepsWaiting(waited: Double, sinceProgress: Double) -> Bool { waited < prerollProgressCap && sinceProgress < prerollTimeout }
    static func prerollStartsAtHostTime(outputLatency: Double) -> Bool { outputLatency <= prerollStartLead }

    /// Event-driven video preroll wakeup: switches active preroll to 0 Hz single-timeout mode.
    func notifyVideoPrerollProgress() {
        let gen: Int? = lock.withLock {
            guard prerollRate != nil, var wait = prerollWait else { return nil }
            wait.drivenByNotifier = true; prerollWait = wait
            prerollWorkItem?.cancel(); prerollWorkItem = nil
            guard !prerollNotifyPending else { return nil }
            prerollNotifyPending = true; return wait.gen
        }
        if let gen { prerollQueue.async { [weak self] in self?.evaluatePreroll(gen: gen, fromNotifier: true) } }
    }

    private func schedulePrerollCheckLocked(gen: Int, delay: Double) {
        prerollWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.evaluatePreroll(gen: gen, fromNotifier: false) }
        prerollWorkItem = item; prerollQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func evaluatePreroll(gen: Int, fromNotifier: Bool) {
        let time: CMTime? = lock.withLock {
            if fromNotifier { prerollNotifyPending = false }
            return prerollGeneration == gen && prerollRate != nil ? prerollWait?.time : nil
        }
        guard let time else { return }
        let ready = videoPrerollSatisfied?(time.seconds) != false, progressCount = videoPrerollProgress?(), now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        guard prerollGeneration == gen, var wait = prerollWait, let rate = prerollRate else { return }
        if fromNotifier { wait.drivenByNotifier = true; wait.progressAt = now; if let progressCount { wait.progress = progressCount } }
        else if let progressCount, progressCount != wait.progress { if wait.progress != nil { wait.progressAt = now }; wait.progress = progressCount }
        let waited = now - wait.started, sinceProgress = now - wait.progressAt
        if !ready, Self.prerollKeepsWaiting(waited: waited, sinceProgress: sinceProgress) {
            prerollWait = wait
            let remaining = max(0.005, min(Self.prerollTimeout - sinceProgress, Self.prerollProgressCap - waited))
            schedulePrerollCheckLocked(gen: gen, delay: wait.drivenByNotifier ? remaining : min(Self.fallbackPrerollInterval, remaining))
            return
        }
        prerollRate = nil; prerollWait = nil; prerollWorkItem?.cancel(); prerollWorkItem = nil; prerollNotifyPending = false
        guard playbackEnabled else { return }
        EngineLog.emitLazy("[AudioOutput] preroll \(ready ? "ready" : "timed out") after \(String(format: "%.0f", waited * 1000)) ms; starting at t=\(String(format: "%.3f", wait.time.seconds)) rate=\(rate)", category: .swPlayback)
        startAfterPreroll(rate: rate, time: wait.time)
        _onPrerollTransition?(PrerollTransition(generation: gen, event: .released(ready ? .ready(waitedSeconds: waited) : .timedOut(waitedSeconds: waited))))
    }

    private func startAfterPreroll(rate: Float, time: CMTime) {
        guard Self.prerollStartsAtHostTime(outputLatency: outputLatency()) else { commandRate(rate, time: timeline.rendererTime(forSource: time)); return }
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: Self.prerollStartLead, preferredTimescale: 1_000_000_000))
        commandRate(rate, time: timeline.rendererTime(forSource: time), atHostTime: host)
    }

    private func endPreroll() {
        if prerollRate != nil { _onPrerollTransition?(PrerollTransition(generation: prerollGeneration, event: .released(.cancelled))) }
        prerollGeneration &+= 1; prerollRate = nil; prerollWait = nil
        prerollWorkItem?.cancel(); prerollWorkItem = nil; prerollNotifyPending = false
    }

    private func updatePrerollRate(_ rate: Float, ifRevision revision: UInt64?) -> Bool {
        lock.withLock {
            if let revision, revision != _clockCommandRevision { return false }
            guard playbackEnabled else { return true }
            guard prerollRate != nil else { return false }
            _clockCommandRevision &+= 1; prerollRate = rate; return true
        }
    }
}
