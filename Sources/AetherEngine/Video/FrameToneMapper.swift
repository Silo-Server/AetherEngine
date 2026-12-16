#if !targetEnvironment(simulator)
import CoreMedia
import CoreVideo
import Foundation
import Metal

/// Per-frame HDR10 BT.2390 tone-map stage (#957) backed by a fused single-kernel `FrameChain`.
/// Metadata changes at the same geometry update uniforms in place without rebuilding the pixel pool or cache.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class FrameToneMapper: @unchecked Sendable {
    struct Stats: Equatable, Sendable { var framesProcessed = 0, failures = 0, meanMs = 0.0, maxMs = 0.0 }
    enum Event: Sendable { case processed(VideoProcessingStatus), disabled(reason: String, cause: DisableCause, stats: Stats) }
    enum DisableCause: Sendable, Equatable { case overrun, failures, hdr10Plus }
    private struct Snapshot { var onEvent: (@Sendable (Event) -> Void)?, disabledReason: String?, disabledCause = DisableCause.failures, delivered: VideoProcessingStatus?, stats = Stats() }

    static let budgetWindow = FrameUpscaler.budgetWindow, budgetFraction = FrameUpscaler.budgetFraction
    static let maxConsecutiveFailures = FrameUpscaler.maxConsecutiveFailures, timingLines = 10

    let plan: VideoProcessingPlan
    var onEvent: (@Sendable (Event) -> Void)? { get { stateLock.withLock { state.onEvent } } set { stateLock.withLock { state.onEvent = newValue } } }
    var disabledReason: String? { stateLock.withLock { state.disabledReason } }
    var disabled: (reason: String, cause: DisableCause)? { stateLock.withLock { state.disabledReason.map { ($0, state.disabledCause) } } }
    var delivered: VideoProcessingStatus? { stateLock.withLock { state.delivered } }
    var stats: Stats { stateLock.withLock { state.stats } }
    var frameBudgetMs: Double { processLock.withLock { Self.budgetFraction * tracker.frameInterval * 1000 } }
    var forcedCommandBufferError: Error? { get { processLock.withLock { _forcedCommandBufferError } } set { processLock.withLock { _forcedCommandBufferError = newValue } } }

    private let stateLock = NSLock(), processLock = NSLock(), device: MTLDevice?, queue: MTLCommandQueue?
    private var state = Snapshot(), tracker: FrameStageTracker, recentMs: [Double] = []
    private var chain: FrameChain?, chainSize: (width: Int, height: Int)?, chainSource: HDR10StaticMetadata?
    private var totalMs = 0.0, timingLinesLogged = 0, consecutiveFailures = 0, isDisabled = false, _forcedCommandBufferError: Error?

    init(plan: VideoProcessingPlan, frameInterval: Double, device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.plan = plan; self.device = device; queue = device?.makeCommandQueue(); tracker = FrameStageTracker(frameInterval: frameInterval)
    }

    func process(_ input: CVPixelBuffer, pts: CMTime, carriesHDR10Plus: Bool) -> CVPixelBuffer? {
        let start = DispatchTime.now().uptimeNanoseconds
        return begin(input, pts: pts, carriesHDR10Plus: carriesHDR10Plus).runSync(start: start)
    }

    func begin(_ input: CVPixelBuffer, pts: CMTime, carriesHDR10Plus: Bool) -> PipelinedFrameStage.Begun {
        processLock.withLock {
            guard !isDisabled else { return .passThrough }
            if carriesHDR10Plus { disable(reason: "HDR10+ metadata in the stream (the display would map the mapped picture again)", cause: .hdr10Plus); return .passThrough }
            tracker.observe(pts: pts)
            let format = CVPixelBufferGetPixelFormatType(input)
            guard FrameChain.supportedFormats.contains(format) else { tracker.notePassThrough("pixel format \(format) is not 8 or 10-bit 4:2:0", tag: "VideoProcessing"); return .passThrough }
            guard HDR10StaticMetadata.isPQ(input) else { tracker.notePassThrough("the frame is not PQ", tag: "VideoProcessing"); return .passThrough }
            let picture = FrameUpscaler.pictureRegion(of: input)
            guard picture.width % 2 == 0, picture.height % 2 == 0 else { tracker.notePassThrough("picture \(picture.width)x\(picture.height) is odd", tag: "VideoProcessing"); return .passThrough }
            do {
                guard let built = try chain(for: HDR10StaticMetadata.from(input) ?? plan.source, width: picture.width, height: picture.height) else { return .passThrough }
                let (output, work) = try built.chain.encode(input, picture: picture)
                built.chain.attach(from: input, to: output); tracker.clearNote()
                let delivered = UncheckedSendable(output), status = built.status
                return .gpu(work) { [weak self] holdMs in self?.complete(work, output: delivered.value, status: status, holdMs: holdMs) }
            } catch { recordFailure(error); return .passThrough }
        }
    }

    private func complete(_ work: EncodedGPUWork, output: CVPixelBuffer, status: VideoProcessingStatus, holdMs: Double) -> CVPixelBuffer? {
        processLock.withLock {
            do { _ = try work.finish(forcedError: _forcedCommandBufferError) } catch { if !isDisabled { recordFailure(error) }; return nil }
            if !isDisabled { recordSuccess(holdMs, status: status) }
            return output
        }
    }

    private func chain(for source: HDR10StaticMetadata, width: Int, height: Int) throws -> (chain: FrameChain, status: VideoProcessingStatus)? {
        let target = plan.curve.targetPeakNits
        guard let peak = ToneMapSourcePeak.choose(masteringPeakNits: source.masteringPeakNits, maxCLL: source.maxCLL),
              let curve = BT2390ToneCurve(sourcePeakNits: peak.nits, targetPeakNits: target) else {
            tracker.notePassThrough("the frame's metadata gives no curve to the \(String(format: "%g", target)) nit target", tag: "VideoProcessing"); return nil
        }
        let status = VideoProcessingStatus(stages: [.toneMap], sourcePeakNits: curve.sourcePeakNits, sourcePeak: peak.from, targetPeakNits: target)
        func log(_ verb: String, _ c: FrameChain) {
            EngineLog.emitLazy(String(format: "[VideoProcessing] chain %@ for %dx%d: tone map %g nit (%@) to %g nit, knee at %.0f nit, %@",
                                  verb, width, height, curve.sourcePeakNits, peak.from.rawValue, target, curve.kneeNits, c.isRoundTripOnly ? "one kernel" : "two passes"), category: .swPlayback)
        }
        if let chain, chainSize.map({ $0 == (width, height) }) == true {
            if chainSource != source { chain.updateToneMap(curve: curve, source: source); chainSource = source; log("updated", chain) }
            return (chain, status)
        }
        guard let device, let queue else { throw FrameToneMapperError.noMetalDevice }
        let rebuilt = chain != nil
        let built = try FrameChain(device: device, queue: queue, sourceWidth: width, sourceHeight: height,
                                   targetWidth: width, targetHeight: height, stages: [ToneMapStage(curve: curve, source: source)])
        chain = built; chainSize = (width, height); chainSource = source; log(rebuilt ? "rebuilt" : "built", built)
        return (built, status)
    }

    private func recordSuccess(_ ms: Double, status: VideoProcessingStatus) {
        consecutiveFailures = 0; totalMs += ms; recentMs.append(ms)
        if recentMs.count > Self.budgetWindow { recentMs.removeFirst() }
        let (frames, changed, handler) = stateLock.withLock { () -> (Int, Bool, (@Sendable (Event) -> Void)?) in
            state.stats.framesProcessed += 1; state.stats.meanMs = totalMs / Double(state.stats.framesProcessed); state.stats.maxMs = max(state.stats.maxMs, ms)
            let changed = state.delivered != status; if changed { state.delivered = status }
            return (state.stats.framesProcessed, changed, state.onEvent)
        }
        if changed { handler?(.processed(status)) }
        let windowMean = recentMs.reduce(0, +) / Double(recentMs.count)
        if frames % Self.budgetWindow == 0, timingLinesLogged < Self.timingLines {
            timingLinesLogged += 1
            EngineLog.emitLazy(String(format: "[VideoProcessing] timing: %.2f ms mean over %d frames at %.1f ms interval", windowMean, recentMs.count, tracker.frameInterval * 1000), category: .swPlayback)
        }
        let budgetMs = Self.budgetFraction * tracker.frameInterval * 1000
        if recentMs.count == Self.budgetWindow, windowMean > budgetMs {
            disable(reason: String(format: "over budget, %.2f ms mean over %d frames against %.2f ms", windowMean, Self.budgetWindow, budgetMs), cause: .overrun)
        }
    }

    private func recordFailure(_ error: Error) {
        if tracker.handleBackgroundRefusal(error, tag: "VideoProcessing") { return }
        consecutiveFailures += 1; stateLock.withLock { state.stats.failures += 1 }
        if consecutiveFailures >= Self.maxConsecutiveFailures { disable(reason: "\(consecutiveFailures) consecutive failures, last: \(error)", cause: .failures) }
    }

    private func disable(reason: String, cause: DisableCause) {
        guard !isDisabled else { return }
        isDisabled = true; chain = nil
        let (stats, handler) = stateLock.withLock { () -> (Stats, (@Sendable (Event) -> Void)?) in state.disabledReason = reason; state.disabledCause = cause; return (state.stats, state.onEvent) }
        EngineLog.emitLazy(String(format: "[VideoProcessing] disabled: %@ (frames %d, failures %d, mean %.2f ms, max %.2f ms)",
                              reason, stats.framesProcessed, stats.failures, stats.meanMs, stats.maxMs), category: .swPlayback)
        handler?(.disabled(reason: reason, cause: cause, stats: stats))
    }
}

enum FrameToneMapperError: Error, CustomStringConvertible { case noMetalDevice; var description: String { "no Metal device" } }
#endif
