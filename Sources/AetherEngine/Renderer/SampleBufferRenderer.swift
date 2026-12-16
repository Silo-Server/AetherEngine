import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import os

/// Video renderer using `AVSampleBufferDisplayLayer` + `AVSampleBufferVideoRenderer` (#351).
/// Batches per-frame state into <=2 `OSAllocatedUnfairLock` acquisitions and zero-bridge `CFEqual`
/// format-description matching.
final class SampleBufferRenderer: @unchecked Sendable {
    struct ResumeQueue { let status: @MainActor () -> AVQueuedSampleBufferRenderingStatus; let flush: @MainActor () -> Void }
    enum QueueFlushReason: Sendable, Equatable {
        case requiresFlush, failed
        var trigger: FlushRecoveryTrigger { self == .requiresFlush ? .videoQueueRequiresFlush : .videoQueueFailed }
    }
    struct RenderMetrics: Sendable { let total: Int, dropped: Int, corrupted: Int, accumulatedDelay: TimeInterval }
    struct Cadence: Sendable {
        let handedOver: Int, lostBeforeLayer: Int, arrivalSkipped: Int
        let minDeltaSeconds: Double?, maxDeltaSeconds: Double?
    }
    /// Zero-bridge CF attachment cache key for `CMVideoFormatDescription` (#177, AE#957).
    private struct FormatDescriptionKey {
        let width: Int, height: Int, pixelFormat: OSType
        let primaries: CFTypeRef?, transfer: CFTypeRef?, matrix: CFTypeRef?
        let par: CFTypeRef?, masteringDisplay: CFTypeRef?, contentLightLevel: CFTypeRef?
        init(buffer b: CVPixelBuffer, width: Int, height: Int, pixelFormat: OSType) {
            self.width = width; self.height = height; self.pixelFormat = pixelFormat
            primaries = CVBufferCopyAttachment(b, kCVImageBufferColorPrimariesKey, nil)
            transfer = CVBufferCopyAttachment(b, kCVImageBufferTransferFunctionKey, nil)
            matrix = CVBufferCopyAttachment(b, kCVImageBufferYCbCrMatrixKey, nil)
            par = CVBufferCopyAttachment(b, kCVImageBufferPixelAspectRatioKey, nil)
            masteringDisplay = CVBufferCopyAttachment(b, kCVImageBufferMasteringDisplayColorVolumeKey, nil)
            contentLightLevel = CVBufferCopyAttachment(b, kCVImageBufferContentLightLevelInfoKey, nil)
        }
        @inline(__always) func matches(_ b: CVPixelBuffer, width: Int, height: Int, pixelFormat: OSType) -> Bool {
            guard self.width == width, self.height == height, self.pixelFormat == pixelFormat else { return false }
            return SampleBufferRenderer.cfEqual(primaries, CVBufferCopyAttachment(b, kCVImageBufferColorPrimariesKey, nil))
                && SampleBufferRenderer.cfEqual(transfer, CVBufferCopyAttachment(b, kCVImageBufferTransferFunctionKey, nil))
                && SampleBufferRenderer.cfEqual(matrix, CVBufferCopyAttachment(b, kCVImageBufferYCbCrMatrixKey, nil))
                && SampleBufferRenderer.cfEqual(par, CVBufferCopyAttachment(b, kCVImageBufferPixelAspectRatioKey, nil))
                && SampleBufferRenderer.cfEqual(masteringDisplay, CVBufferCopyAttachment(b, kCVImageBufferMasteringDisplayColorVolumeKey, nil))
                && SampleBufferRenderer.cfEqual(contentLightLevel, CVBufferCopyAttachment(b, kCVImageBufferContentLightLevelInfoKey, nil))
        }
    }

    private struct State: @unchecked Sendable {
        var reorderBuffer: [(CVPixelBuffer, CMTime, Data?)] = [], reorderDepth = SampleBufferRenderer.hardwareDecoderReorderDepth
        var arrivalFloor: PresentationFloor? = nil, arrivalSkipBelow: Double? = nil, arrivalSkipLogged = false, framesBelowFloor = 0
        var felFrameRate: Double? = nil, gateMaxPacketPTS: Double? = nil, gateReorderLead: Double = 0
        var skipUntilPTS: CMTime? = nil, timeline: RendererTimeline? = nil
        var frameEnqueuedObserver: SoftwareVideoFrameTimeObserver? = nil, handoverHook: (@Sendable (Double) -> Void)? = nil
        var displaySizeObserver: (@Sendable (CGSize) -> Void)? = nil, queueFlushObserver: (@Sendable (QueueFlushReason) -> Void)? = nil
        var flushGeneration: UInt64 = SampleBufferRenderer.flushGenerations.next()
        var cachedFormatDesc: CMVideoFormatDescription? = nil, cachedFormatKey: FormatDescriptionKey? = nil
        var enqueueCount = 0, sampleBuildFailures = 0, acceptedFrameCount = 0, presentedFrameCount = 0
        var outOfOrderFramesDropped = 0, arrivalSkippedFramesDropped = 0, untimedFramesDropped = 0
        var lastHandedPtsSeconds: Double? = nil, lastReleasedPtsSeconds: Double? = nil, newestEnqueuedPtsSeconds: Double? = nil
        var minHandedDeltaSeconds = Double.infinity, maxHandedDeltaSeconds = -Double.infinity
        var displaySize: CGSize? = nil, pendingPresentation: [Double] = [], lastEnqueuedFrame: CVPixelBuffer? = nil

        mutating func installSkipThreshold(_ time: CMTime?) {
            skipUntilPTS = time; guard arrivalFloor != nil, let time, time.isNumeric else { return }
            let sec = CMTimeGetSeconds(time); arrivalFloor?.reset(start: sec)
            if arrivalSkipBelow != sec { arrivalSkipLogged = false }; arrivalSkipBelow = sec
        }
        @inline(__always) mutating func recordHandedPTS(_ shown: Double) {
            if let prev = lastHandedPtsSeconds {
                let d = shown - prev
                if d.isFinite { minHandedDeltaSeconds = min(minHandedDeltaSeconds, d); maxHandedDeltaSeconds = max(maxHandedDeltaSeconds, d) }
            }
            lastHandedPtsSeconds = shown
        }
        @inline(__always) func matchedFormatDesc(for b: CVPixelBuffer) -> CMVideoFormatDescription? {
            guard let k = cachedFormatKey,
                  k.matches(b, width: CVPixelBufferGetWidth(b), height: CVPixelBufferGetHeight(b), pixelFormat: CVPixelBufferGetPixelFormatType(b))
            else { return nil }
            return cachedFormatDesc
        }
    }
    private enum EnqueueAction {
        case none, logUntimed(Int), logArrivalSkip(Double, Double), logOutOfOrder(Double, Double, Bool)
        case single(CVPixelBuffer, CMTime, Data?, CMTime?, RendererTimeline?, CMVideoFormatDescription?)
        case batch([(CVPixelBuffer, CMTime, Data?, CMTime?)], RendererTimeline?)
        case arrival(PresentationFloor.Step, Int, Double?, UInt64, RendererTimeline?, CMVideoFormatDescription?)
    }
    static let hardwareDecoderReorderDepth = 4, presentationOrderReorderDepth = 1
    static let arrivalOrderFrameRates: ClosedRange<Double> = 10...120, felVideoLookaheadFrames = 9
    static let maxReorderPictures: Double = 16, maxLearnedReorderFrames: Double = 8
    static let felPrerollSeconds = 0.167, videoPrerollSeconds = 0.125
    private static let pendingPresentationCapacity = 256, flushGenerations = FrameTimeSequence()

    static func reorderDepth(forHardwareDecoder hardware: Bool) -> Int { hardware ? hardwareDecoderReorderDepth : presentationOrderReorderDepth }
    static func felPrerollSeconds(frameRate: Double) -> Double { min(felPrerollSeconds, Double(felVideoLookaheadFrames - 1) / frameRate) }
    static func isSchedulable(_ pts: CMTime) -> Bool { pts.isNumeric }
    static func presentationSize(of desc: CMVideoFormatDescription) -> CGSize {
        CMVideoFormatDescriptionGetPresentationDimensions(desc, usePixelAspectRatio: true, useCleanAperture: true)
    }
    static func frameDuration(from pts: CMTime, to nextPTS: CMTime?) -> CMTime {
        guard let nextPTS, pts.isNumeric, nextPTS.isNumeric else { return .invalid }
        let d = CMTimeSubtract(nextPTS, pts), s = CMTimeGetSeconds(d)
        return s > 0 && s <= 1.0 ? d : .invalid
    }
    static func displayOrderPTS(packetPTS: Double, maxSeenPTS: Double?, reorderLead: Double,
                                maxLead: Double = .infinity, maxLearnedLead: Double = .infinity) -> (pts: Double, maxSeen: Double, lead: Double) {
        let seen = maxSeenPTS ?? packetPTS
        if seen - packetPTS > maxLead { return (packetPTS - reorderLead, packetPTS, reorderLead) }
        let maxSeen = max(seen, packetPTS), lead = min(maxLearnedLead, max(reorderLead, maxSeen - packetPTS))
        return (packetPTS - lead, maxSeen, lead)
    }
    static func mayEnqueueAnotherFrame(rendererReady: Bool, felFrameRate: Double?, framePTS: Double,
                                       clockSeconds: Double, clockArmed: Bool) -> Bool {
        guard rendererReady else { return false }
        guard let rate = felFrameRate, rate.isFinite, rate > 0, clockArmed, clockSeconds.isFinite, framePTS.isFinite else { return true }
        return framePTS - clockSeconds <= Double(felVideoLookaheadFrames) / rate
    }
    @inline(__always) private static func cfEqual(_ a: CFTypeRef?, _ b: CFTypeRef?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return x === y || CFEqual(x, y)
        default: return false
        }
    }

    @MainActor private let resumeQueue: ResumeQueue?
    let displayLayer: AVSampleBufferDisplayLayer, videoRenderer: AVSampleBufferVideoRenderer
    let subtitleCompositor = SubtitleFrameCompositor()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var queueNotificationTokens: [NSObjectProtocol] = []
    private let queueNotificationQueue = DispatchQueue(label: "engine.renderer.queue-flush")
    private var loggedLayerFailed = false, loggedNotReady = false, loggedRequiresFlushAtEnqueue = false, hdr10PlusAttachedCount = 0

    var queueTarget: any AVQueuedSampleBufferRendering { videoRenderer }
    private var queueStatus: AVQueuedSampleBufferRenderingStatus { videoRenderer.status }
    private var queueError: Error? { videoRenderer.error }
    var diagStatusName: String { statusName }
    var framesBelowFloor: Int { state.withLockUnchecked { $0.framesBelowFloor } }
    var handsOverInArrivalOrder: Bool { state.withLockUnchecked { $0.arrivalFloor != nil } }
    var heldFrameCount: Int { state.withLockUnchecked { $0.reorderBuffer.count } }
    var flushGeneration: UInt64 { state.withLockUnchecked { $0.flushGeneration } }
    var enqueueCount: Int { state.withLockUnchecked { $0.enqueueCount } }
    var outOfOrderFramesDropped: Int { state.withLockUnchecked { $0.outOfOrderFramesDropped } }
    var arrivalSkippedFramesDropped: Int { state.withLockUnchecked { $0.arrivalSkippedFramesDropped } }
    var untimedFramesDropped: Int { state.withLockUnchecked { $0.untimedFramesDropped } }
    var newestEnqueuedPtsSeconds: Double? { state.withLockUnchecked { $0.newestEnqueuedPtsSeconds } }
    var displaySize: CGSize? { state.withLockUnchecked { $0.displaySize } }
    var acceptedFrameCount: Int { state.withLockUnchecked { $0.acceptedFrameCount } }
    var lastEnqueuedFrame: CVPixelBuffer? { state.withLockUnchecked { $0.lastEnqueuedFrame } }

    func setReorderDepth(_ depth: Int) { state.withLockUnchecked { $0.reorderDepth = max(1, min(depth, Self.hardwareDecoderReorderDepth)) } }
    func setFrameEnqueuedObserver(_ observer: SoftwareVideoFrameTimeObserver?) { state.withLockUnchecked { $0.frameEnqueuedObserver = observer } }
    func setHandoverHook(_ hook: (@Sendable (Double) -> Void)?) { state.withLockUnchecked { $0.handoverHook = hook } }
    func setTimeline(_ timeline: RendererTimeline?) { state.withLockUnchecked { $0.timeline = timeline } }
    func setQueueFlushObserver(_ observer: (@Sendable (QueueFlushReason) -> Void)?) { state.withLockUnchecked { $0.queueFlushObserver = observer } }
    func setSkipThreshold(_ time: CMTime?) { state.withLockUnchecked { $0.installSkipThreshold(time) } }
    func setDisplaySizeObserver(_ observer: (@Sendable (CGSize) -> Void)?) {
        if let settled = state.withLockUnchecked({ s -> CGSize? in s.displaySizeObserver = observer; return s.displaySize }) { observer?(settled) }
    }
    func setArrivalOrderHandover(frameRate: Double?) {
        state.withLockUnchecked { s in
            if #available(visionOS 1.1, *), let r = frameRate, Self.arrivalOrderFrameRates.contains(r) { s.arrivalFloor = PresentationFloor(interval: 1 / r) }
            else { s.arrivalFloor = nil }
        }
    }
    func setFELLookahead(enabled: Bool, frameRate: Double?) {
        state.withLockUnchecked { s in
            s.felFrameRate = enabled ? (frameRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 24) : nil
            s.gateMaxPacketPTS = nil; s.gateReorderLead = 0
        }
    }

    @MainActor init(resumeQueue: ResumeQueue? = nil, videoGravity: AVLayerVideoGravity = .resizeAspect) {
        self.resumeQueue = resumeQueue
        let layer = Self.makeDisplayLayer(isHDR: false, gravity: videoGravity)
        displayLayer = layer; videoRenderer = layer.sampleBufferRenderer; observeQueueFlushRequirements()
    }
    deinit { for token in queueNotificationTokens { NotificationCenter.default.removeObserver(token) } }
    func prerollSatisfied(clock: Double, live: Bool) -> Bool? {
        let layerFull = !isReadyForMoreMediaData
        return state.withLockUnchecked { s in
            guard clock.isFinite else { return nil }
            let rate = s.felFrameRate; if rate == nil, live { return nil }
            guard let handed = s.arrivalFloor != nil ? s.arrivalFloor?.frontier : s.lastReleasedPtsSeconds else { return false }
            if layerFull { return true }
            guard let rate else { return handed - clock >= Self.videoPrerollSeconds }
            return handed + 1 / rate - clock >= Self.felPrerollSeconds(frameRate: rate)
        }
    }
    func mayEnqueueVideoFrame(ptsSeconds: Double, clockSeconds: Double, clockArmed: Bool) -> Bool {
        let (rate, gatePTS) = state.withLockUnchecked { s -> (Double?, Double) in
            let rate = s.felFrameRate
            var gate = ptsSeconds.isFinite ? ptsSeconds : (s.newestEnqueuedPtsSeconds ?? .nan)
            if let rate, ptsSeconds.isFinite {
                let d = Self.displayOrderPTS(packetPTS: ptsSeconds, maxSeenPTS: s.gateMaxPacketPTS, reorderLead: s.gateReorderLead,
                                             maxLead: Self.maxReorderPictures / rate, maxLearnedLead: Self.maxLearnedReorderFrames / rate)
                s.gateMaxPacketPTS = d.maxSeen; s.gateReorderLead = d.lead; gate = d.pts
            }
            return (rate, gate)
        }
        return Self.mayEnqueueAnotherFrame(rendererReady: isReadyForMoreMediaData, felFrameRate: rate,
                                           framePTS: gatePTS, clockSeconds: clockSeconds, clockArmed: clockArmed)
    }
    func presentedFrameCount(clockSeconds: Double) -> Int {
        let healthy = queueFlushReasonNow() == nil
        return state.withLockUnchecked { s in
            if healthy, clockSeconds.isFinite {
                let passed = s.pendingPresentation.prefix { $0 <= clockSeconds }.count
                if passed > 0 { s.pendingPresentation.removeFirst(passed); s.presentedFrameCount += passed }
            }
            return s.presentedFrameCount
        }
    }
    func takeCadence() -> Cadence {
        state.withLockUnchecked { s in
            let minD = s.minHandedDeltaSeconds.isFinite ? s.minHandedDeltaSeconds : nil
            let maxD = s.maxHandedDeltaSeconds.isFinite ? s.maxHandedDeltaSeconds : nil
            s.minHandedDeltaSeconds = .infinity; s.maxHandedDeltaSeconds = -.infinity
            return Cadence(handedOver: s.enqueueCount, lostBeforeLayer: s.untimedFramesDropped + s.sampleBuildFailures + s.outOfOrderFramesDropped,
                           arrivalSkipped: s.arrivalSkippedFramesDropped, minDeltaSeconds: minD, maxDeltaSeconds: maxD)
        }
    }
    @MainActor func loadRenderMetrics() async -> RenderMetrics? {
        guard #available(visionOS 1.1, *) else { return nil }
        let renderer = videoRenderer
        return await withCheckedContinuation { (cont: CheckedContinuation<RenderMetrics?, Never>) in
            renderer.loadVideoPerformanceMetrics { m in
                cont.resume(returning: m.map { RenderMetrics(total: $0.totalNumberOfFrames, dropped: $0.numberOfDroppedFrames,
                                                             corrupted: $0.numberOfCorruptedFrames, accumulatedDelay: $0.totalAccumulatedFrameDelay) })
            }
        }
    }
    var isReadyForMoreMediaData: Bool {
        #if DEBUG
        if let answer = readyForMoreMediaDataForTesting { return answer() }
        #endif
        return queueTarget.isReadyForMoreMediaData
    }
    @MainActor func recoverAfterSuspensionIfNeeded() {
        guard (resumeQueue?.status() ?? queueStatus) == .failed else { return }
        EngineLog.emitLazy("[Renderer] AE#870 queue target failed while paused (\(queueError?.localizedDescription ?? "nil")), flushing before the feeder resumes", category: .swPlayback)
        if let resumeQueue { resumeQueue.flush() } else { queueTarget.flush() }
    }
    @MainActor private static func makeDisplayLayer(isHDR: Bool, gravity: AVLayerVideoGravity = .resizeAspect) -> AVSampleBufferDisplayLayer {
        let layer = AVSampleBufferDisplayLayer(); layer.videoGravity = gravity
        #if !os(visionOS)
        layer.preventsDisplaySleepDuringVideoPlayback = true
        #endif
        applyDynamicRange(isHDR, to: layer); return layer
    }
    func setHDROutput(_ isHDR: Bool) { Self.applyDynamicRange(isHDR, to: displayLayer) }
    private static func applyDynamicRange(_ isHDR: Bool, to layer: AVSampleBufferDisplayLayer) {
        if #available(tvOS 26.0, iOS 26.0, macOS 26.0, visionOS 26.0, *) { layer.preferredDynamicRange = isHDR ? .high : .standard }
        else {
            #if os(iOS) || os(macOS)
            layer.wantsExtendedDynamicRangeContent = isHDR
            #endif
        }
    }
    private func reportQueueFlush(_ reason: QueueFlushReason) { state.withLockUnchecked { $0.queueFlushObserver }?(reason) }
    private func observeQueueFlushRequirements() {
        let c = NotificationCenter.default, r = videoRenderer
        queueNotificationTokens = [
            c.addObserver(forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification, object: r, queue: nil) { [weak self] _ in
                self?.queueNotificationQueue.async { [weak self] in
                    guard let self, self.queueFlushReasonNow() != nil else { return }
                    EngineLog.emitLazy("[Renderer] video queue requires a flush to resume decoding (status=\(self.statusName))", category: .swPlayback)
                    self.reportQueueFlush(.requiresFlush)
                }
            },
            c.addObserver(forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: r, queue: nil) { [weak self] note in
                let err = note.userInfo?[AVSampleBufferVideoRenderer.didFailToDecodeNotificationErrorKey] as? NSError
                self?.queueNotificationQueue.async { [weak self] in
                    guard let self else { return }
                    EngineLog.emitLazy("[Renderer] video queue failed to decode: \(err.map { "\($0.domain)/\($0.code)" } ?? "nil") (status=\(self.statusName))", category: .swPlayback)
                    if self.queueFlushReasonNow() != nil { self.reportQueueFlush(.failed) }
                }
            }
        ]
    }

    private func queueFlushReasonNow() -> QueueFlushReason? {
        #if DEBUG
        if let answer = queueNeedsFlushForTesting { return answer() ? .requiresFlush : nil }
        #endif
        return videoRenderer.status == .failed ? .failed : (videoRenderer.requiresFlushToResumeDecoding ? .requiresFlush : nil)
    }

    #if DEBUG
    func reportQueueFlushForTesting(_ reason: QueueFlushReason) { reportQueueFlush(reason) }
    func drainQueueNotificationsForTesting() { queueNotificationQueue.sync {} }
    private struct TestAnswers: Sendable { var queueNeedsFlush: (@Sendable () -> Bool)? = nil; var readyForMoreMediaData: (@Sendable () -> Bool)? = nil }
    private let testAnswers = OSAllocatedUnfairLock(initialState: TestAnswers())
    var queueNeedsFlushForTesting: (@Sendable () -> Bool)? {
        get { testAnswers.withLockUnchecked { $0.queueNeedsFlush } }
        set { testAnswers.withLockUnchecked { $0.queueNeedsFlush = newValue } }
    }
    var readyForMoreMediaDataForTesting: (@Sendable () -> Bool)? {
        get { testAnswers.withLockUnchecked { $0.readyForMoreMediaData } }
        set { testAnswers.withLockUnchecked { $0.readyForMoreMediaData = newValue } }
    }
    var pendingPresentationCountForTesting: Int { state.withLockUnchecked { $0.pendingPresentation.count } }
    #endif

    func enqueue(pixelBuffer: CVPixelBuffer, pts: CMTime, hdr10PlusData: Data? = nil) {
        // Lock #1: admission, reorder/arrival decision, timeline + format-desc cache match.
        let action: EnqueueAction = state.withLockUnchecked { s in
            guard Self.isSchedulable(pts) else { s.untimedFramesDropped += 1; return .logUntimed(s.untimedFramesDropped) }
            let ptsSec = CMTimeGetSeconds(pts)
            if let threshold = s.skipUntilPTS {
                if CMTimeCompare(pts, threshold) < 0 {
                    guard s.arrivalFloor != nil else { return .none }
                    s.arrivalSkippedFramesDropped += 1
                    let first = !s.arrivalSkipLogged; s.arrivalSkipLogged = true
                    return first ? .logArrivalSkip(ptsSec, CMTimeGetSeconds(threshold)) : .none
                }
                s.skipUntilPTS = nil
            }
            if s.arrivalFloor != nil {
                if let below = s.arrivalSkipBelow, ptsSec < below {
                    s.arrivalSkippedFramesDropped += 1
                    let first = !s.arrivalSkipLogged; s.arrivalSkipLogged = true
                    return first ? .logArrivalSkip(ptsSec, below) : .none
                }
                if ptsSec > (s.newestEnqueuedPtsSeconds ?? -.greatestFiniteMagnitude) { s.newestEnqueuedPtsSeconds = ptsSec }
                var clock: Double?
                if let tb = videoRenderer.timebase as CMTimebase?, CMTimebaseGetRate(tb) > 0 {
                    let rSec = CMTimeGetSeconds(CMTimebaseGetTime(tb))
                    clock = s.timeline?.sourceSeconds(forRenderer: rSec) ?? rSec
                }
                guard let step = s.arrivalFloor?.record(ptsSec, clockSeconds: clock) else { return .none }
                if step.belowFloor { s.framesBelowFloor += 1 }
                return .arrival(step, s.framesBelowFloor, s.arrivalFloor?.floor, s.flushGeneration,
                                s.timeline, s.matchedFormatDesc(for: pixelBuffer))
            }
            if let handed = s.lastReleasedPtsSeconds, ptsSec < handed {
                s.outOfOrderFramesDropped += 1
                let raised = s.reorderDepth < Self.hardwareDecoderReorderDepth
                s.reorderDepth = Self.hardwareDecoderReorderDepth
                return s.outOfOrderFramesDropped == 1 ? .logOutOfOrder(ptsSec, handed, raised) : .none
            }
            if ptsSec > (s.newestEnqueuedPtsSeconds ?? -.greatestFiniteMagnitude) { s.newestEnqueuedPtsSeconds = ptsSec }
            let idx = s.reorderBuffer.firstIndex(where: { CMTimeGetSeconds($0.1) > ptsSec }) ?? s.reorderBuffer.endIndex
            s.reorderBuffer.insert((pixelBuffer, pts, hdr10PlusData), at: idx)
            let excess = s.reorderBuffer.count - s.reorderDepth
            guard excess > 0 else { return .none }
            if excess == 1 {
                let (pb, t, hdr) = s.reorderBuffer.removeFirst()
                s.lastReleasedPtsSeconds = CMTimeGetSeconds(t)
                return .single(pb, t, hdr, s.reorderBuffer.first?.1, s.timeline, s.matchedFormatDesc(for: pb))
            }
            var out: [(CVPixelBuffer, CMTime, Data?, CMTime?)] = []; out.reserveCapacity(excess)
            for _ in 0..<excess {
                let (pb, t, hdr) = s.reorderBuffer.removeFirst()
                s.lastReleasedPtsSeconds = CMTimeGetSeconds(t)
                out.append((pb, t, hdr, s.reorderBuffer.first?.1))
            }
            return .batch(out, s.timeline)
        }

        switch action {
        case .none: return
        case .logUntimed(let n):
            if n == 1 || n % 250 == 0 { EngineLog.emitLazy("[Renderer] dropped \(n) frame(s) with no usable timestamp (unschedulable)", category: .swPlayback) }
        case .logArrivalSkip(let ptsSec, let thresh):
            EngineLog.emitLazy("[Renderer] frame at \(String(format: "%.3f", ptsSec))s is below the seek threshold \(String(format: "%.3f", thresh))s; skipping until the first frame at or past it", category: .swPlayback)
        case .logOutOfOrder(let ptsSec, let handed, let raised):
            EngineLog.emitLazy("[Renderer] frame at \(String(format: "%.3f", ptsSec))s arrived after \(String(format: "%.3f", handed))s was handed over; dropped, reorder depth \(raised ? "raised to \(Self.hardwareDecoderReorderDepth)" : "already \(Self.hardwareDecoderReorderDepth)")", category: .swPlayback)
        case let .single(pb, t, hdr, next, timeline, desc):
            flushFrame(pixelBuffer: pb, pts: t, hdr10PlusData: hdr, nextPTS: next, timeline: timeline, precheckedDesc: desc)
        case let .batch(items, timeline):
            for (pb, t, hdr, next) in items { flushFrame(pixelBuffer: pb, pts: t, hdr10PlusData: hdr, nextPTS: next, timeline: timeline) }
        case let .arrival(step, belowCount, floor, generation, timeline, desc):
            flushFrame(pixelBuffer: pixelBuffer, pts: pts, hdr10PlusData: hdr10PlusData, displayOrderSpacing: step.contiguous,
                       timeline: timeline, precheckedDesc: desc, raisedFloor: step.raisedFloor, arrivalGeneration: generation)
            if step.belowFloor, belowCount == 1 || belowCount % 250 == 0 {
                EngineLog.emitLazy("[Renderer] frame at \(String(format: "%.3f", CMTimeGetSeconds(pts)))s arrived below the promised floor \(String(format: "%.3f", floor ?? .nan))s (\(belowCount) so far); handed over anyway", category: .swPlayback)
            }
        }
    }

    func flush(removingDisplayedImage: Bool = true, skipThreshold: CMTime? = nil) {
        state.withLockUnchecked { s in
            s.reorderBuffer.removeAll(); s.pendingPresentation.removeAll()
            if removingDisplayedImage { s.lastEnqueuedFrame = nil }
            s.lastHandedPtsSeconds = nil; s.lastReleasedPtsSeconds = nil; s.arrivalFloor?.reset()
            s.arrivalSkipBelow = nil; s.arrivalSkipLogged = false; s.newestEnqueuedPtsSeconds = nil
            s.gateMaxPacketPTS = nil; s.gateReorderLead = 0; s.flushGeneration = Self.flushGenerations.next()
            s.cachedFormatDesc = nil; s.cachedFormatKey = nil
            if let skipThreshold { s.installSkipThreshold(skipThreshold) }
        }
        videoRenderer.flush(removingDisplayedImage: removingDisplayedImage) {}
    }

    func drainReorderBuffer() {
        let (remaining, timeline) = state.withLockUnchecked { s -> ([(CVPixelBuffer, CMTime, Data?)], RendererTimeline?) in
            if s.arrivalFloor != nil, #available(visionOS 1.1, *) { videoRenderer.presentationTimeExpectation = .none }
            let rem = s.reorderBuffer; s.reorderBuffer.removeAll()
            if let newest = rem.last { s.lastReleasedPtsSeconds = CMTimeGetSeconds(newest.1) }
            return (rem, s.timeline)
        }
        for (i, (pb, t, hdr)) in remaining.enumerated() {
            flushFrame(pixelBuffer: pb, pts: t, hdr10PlusData: hdr, nextPTS: i + 1 < remaining.count ? remaining[i + 1].1 : nil, timeline: timeline)
        }
    }

    private func flushFrame(pixelBuffer: CVPixelBuffer, pts: CMTime, hdr10PlusData: Data?, nextPTS: CMTime? = nil,
                            displayOrderSpacing: [Double]? = nil, timeline: RendererTimeline?,
                            precheckedDesc: CMVideoFormatDescription? = nil, raisedFloor: Double? = nil, arrivalGeneration: UInt64 = 0) {
        let outputBuffer = subtitleCompositor.composite(pixelBuffer, ptsSeconds: pts.seconds)
        guard let sampleBuffer = makeSampleBuffer(
            from: outputBuffer, pts: timeline?.rendererTime(forSource: pts) ?? pts,
            duration: Self.frameDuration(from: pts, to: nextPTS),
            precheckedDesc: outputBuffer === pixelBuffer ? precheckedDesc : nil) else {
            state.withLockUnchecked { $0.sampleBuildFailures += 1 }; return
        }
        if let hdr10PlusData {
            CMSetAttachment(sampleBuffer, key: kCMSampleAttachmentKey_HDR10PlusPerFrameData,
                            value: hdr10PlusData as CFData, attachmentMode: CMAttachmentMode(kCMAttachmentMode_ShouldPropagate))
            hdr10PlusAttachedCount += 1
            if hdr10PlusAttachedCount == 1 || hdr10PlusAttachedCount == 30 || hdr10PlusAttachedCount % 600 == 0 {
                EngineLog.emitLazy("[Renderer] HDR10+ attachment count: \(hdr10PlusAttachedCount) (last payload \(hdr10PlusData.count) bytes)", category: .swPlayback)
            }
        }
        let target = queueTarget
        if let reason = queueFlushReasonNow() {
            let n = enqueueCount + 1
            if reason == .failed, !loggedLayerFailed {
                loggedLayerFailed = true
                EngineLog.emitLazy("[Renderer] queue target failed at enqueue #\(n): \(queueError?.localizedDescription ?? "nil"), attempting recovery via flush()", category: .swPlayback)
            } else if reason == .requiresFlush, !loggedRequiresFlushAtEnqueue {
                loggedRequiresFlushAtEnqueue = true
                EngineLog.emitLazy("[Renderer] queue target requires a flush at enqueue #\(n) (status=\(statusName)), flushing", category: .swPlayback)
            }
            target.flush(); state.withLockUnchecked { $0.pendingPresentation.removeAll() }; reportQueueFlush(reason)
        }
        if !target.isReadyForMoreMediaData, !loggedNotReady {
            loggedNotReady = true
            EngineLog.emitLazy("[Renderer] isReadyForMoreMediaData=false at enqueue #\(enqueueCount + 1) status=\(statusName)", category: .swPlayback)
        }
        target.enqueue(sampleBuffer)
        let accepted = queueFlushReasonNow() == nil

        // Lock #2: record accepted/enqueued state, cadence spacing (zero alloc), floor update, and observers.
        let (observer, generation, handoverHook, handed) = state.withLockUnchecked { s -> (SoftwareVideoFrameTimeObserver?, UInt64, (@Sendable (Double) -> Void)?, Int) in
            s.lastEnqueuedFrame = pixelBuffer
            if accepted {
                s.acceptedFrameCount += 1
                if pts.isNumeric {
                    s.pendingPresentation.append(CMTimeGetSeconds(pts))
                    if s.pendingPresentation.count > Self.pendingPresentationCapacity {
                        s.pendingPresentation.removeFirst(s.pendingPresentation.count - Self.pendingPresentationCapacity)
                    }
                }
            }
            s.enqueueCount += 1
            if let spacing = displayOrderSpacing { for shown in spacing { s.recordHandedPTS(shown) } }
            else { s.recordHandedPTS(CMTimeGetSeconds(pts)) }
            if let raised = raisedFloor, #available(visionOS 1.1, *), arrivalGeneration == s.flushGeneration {
                let source = CMTime(seconds: raised, preferredTimescale: 90_000)
                videoRenderer.presentationTimeExpectation = .minimumUpcoming(s.timeline?.rendererTime(forSource: source) ?? source)
            }
            return (s.frameEnqueuedObserver, s.flushGeneration, accepted ? s.handoverHook : nil, s.enqueueCount)
        }
        observer?(SoftwareVideoFrameTime(presentation: pts, generation: generation))
        if let handoverHook, pts.isNumeric { handoverHook(CMTimeGetSeconds(pts)) }
        if handed == 1 || handed == 30 || handed == 100 || handed == 1000 || handed == 5000 {
            EngineLog.emitLazy("[Renderer] enqueue #\(handed): status=\(statusName) ready=\(target.isReadyForMoreMediaData) error=\(queueError?.localizedDescription ?? "nil")", category: .swPlayback)
        }
    }

    private var statusName: String {
        switch queueStatus {
        case .unknown: return "unknown"
        case .rendering: return "rendering"
        case .failed: return "failed"
        @unknown default: return "?"
        }
    }
    func createSampleBuffer(from pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime = .invalid) -> CMSampleBuffer? {
        makeSampleBuffer(from: pixelBuffer, pts: pts, duration: duration, precheckedDesc: nil)
    }
    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime, precheckedDesc: CMVideoFormatDescription?) -> CMSampleBuffer? {
        let desc: CMVideoFormatDescription
        if let precheckedDesc { desc = precheckedDesc } else {
            let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer), fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
            if let hit = state.withLockUnchecked({ s -> CMVideoFormatDescription? in
                guard let k = s.cachedFormatKey, k.matches(pixelBuffer, width: w, height: h, pixelFormat: fmt) else { return nil }
                return s.cachedFormatDesc
            }) { desc = hit } else {
                var formatDesc: CMVideoFormatDescription?
                guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDesc) == noErr,
                      let new = formatDesc else { return nil }
                let key = FormatDescriptionKey(buffer: pixelBuffer, width: w, height: h, pixelFormat: fmt), settled = Self.presentationSize(of: new)
                let sizeObserver = state.withLockUnchecked { s -> (@Sendable (CGSize) -> Void)? in
                    s.cachedFormatDesc = new; s.cachedFormatKey = key
                    guard settled != s.displaySize else { return nil }
                    s.displaySize = settled; return s.displaySizeObserver
                }
                sizeObserver?(settled); desc = new
            }
        }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid), sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescription: desc,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
