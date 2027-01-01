#if !targetEnvironment(simulator)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
// Weak, because SDKs without a tvOS mark on MetalFX (27.0) otherwise make it a required load below
// every #available(tvOS 27.2) guard (AE#1253). Must match the other import site, or the build fails.
@_weakLinked import MetalFX
import VideoToolbox

/// Per-frame GPU upscale stage (#846): VT low-latency super resolution + MetalFX, Anime4K line art, Lanczos-3,
/// or EWA Lanczos. Lazy per-feature kernel compilation, shared `MetalFrameIO` texture cache, cancellable ML
/// timeouts, and zero-CPU-copy GPU mirror-padding and AE#846 bilinear edge blending.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class FrameUpscaler: @unchecked Sendable {
    struct Stats: Equatable, Sendable { var framesUpscaled: Int, failures: Int, meanMs: Double, maxMs: Double, stageMeanMs = StageTimes() }

    struct StageTimes: Equatable, Sendable {
        var copy = 0.0, ml = 0.0, edge = 0.0, metal = 0.0, metalGPU = 0.0, attach = 0.0, total = 0.0
        static func mean(_ all: [StageTimes]) -> StageTimes {
            guard !all.isEmpty else { return StageTimes() }
            let n = Double(all.count)
            func avg(_ k: KeyPath<StageTimes, Double>) -> Double { all.reduce(0) { $0 + $1[keyPath: k] } / n }
            return StageTimes(copy: avg(\.copy), ml: avg(\.ml), edge: avg(\.edge), metal: avg(\.metal), metalGPU: avg(\.metalGPU), attach: avg(\.attach), total: avg(\.total))
        }
        var breakdown: String { String(format: "copy %.1f, ml %.1f, edge %.1f, metal %.1f wall / %.1f gpu, attach %.1f", copy, ml, edge, metal, metalGPU, attach) }
        func logLine(frames: Int, intervalMs: Double) -> String { String(format: "total %.1f ms (%@) over %d frames at %.1f ms interval", total, breakdown, frames, intervalMs) }
    }

    enum Event: Sendable {
        case firstFrame(UpscalePlan, degraded: Bool), degraded(UpscalePlan, reason: String, stats: Stats), disabled(reason: String, stats: Stats)
        case balancedRetired
    }
    struct PictureRegion: Equatable, Sendable { var x: Int, y: Int, width: Int, height: Int }

    static let budgetWindow = 48, timingLinesPerStage = 10, budgetFraction = 0.9, maxConsecutiveFailures = 3
    static let warmupFramesAfterGap = 2 * budgetWindow, maxIdleSeconds = 1.5
    static let intervalWindow = FrameStageTracker.intervalWindow, maxFrameDelta = FrameStageTracker.maxFrameDelta
    static let stageBuildQueue = DispatchQueue(label: "AetherEngine.FrameUpscaler.build", qos: .userInitiated)
    typealias MLSubmit = (VTLowLatencySuperResolutionScalerParameters, @escaping @Sendable (Error?) -> Void) -> Void

    static func liveInterval(deltas: [Double], configured: Double) -> Double { FrameStageTracker.liveInterval(deltas: deltas, configured: configured) }
    static func recentPTS(_ window: [Double], adding seconds: Double) -> [Double] { FrameStageTracker.recentPTS(window, adding: seconds) }
    static func framePeriods(_ window: [Double]) -> [Double] { FrameStageTracker.framePeriods(window) }
    static func mlScaleFactors(_ width: Int, _ height: Int) -> [Float] {
        guard VTLowLatencySuperResolutionScalerConfiguration.isSupported, !MLRefusalMemory.refused else { return [] }
        return VTLowLatencySuperResolutionScalerConfiguration.__supportedScaleFactors(forFrameWidth: width, frameHeight: height).map(\.floatValue)
    }
    static func startsMLOnly(_ plan: UpscalePlan, metalFXAvailable: Bool) -> Bool { plan.scaler == .automatic && plan.needsMetalFX && plan.mlScale != nil && !metalFXAvailable }
    static func metalFXOnlyPlan(_ plan: UpscalePlan) -> UpscalePlan { var p = plan; p.mlScale = nil; p.mlOutputWidth = plan.sourceWidth; p.mlOutputHeight = plan.sourceHeight; return p }

    private struct Snapshot {
        var historyGeneration: UInt64 = 0
        var balancedRetired = false
        var onEvent: (@Sendable (Event) -> Void)?, isDisabled = false, isDegraded = false, disabledReason: String?, deliveredPlan: UpscalePlan?
        var stats = Stats(framesUpscaled: 0, failures: 0, meanMs: 0, maxMs: 0)
    }

    var onEvent: (@Sendable (Event) -> Void)? { get { stateLock.withLock { state.onEvent } } set { stateLock.withLock { state.onEvent = newValue } } }
    var isDisabled: Bool { stateLock.withLock { state.isDisabled } }
    var disabledReason: String? { stateLock.withLock { state.disabledReason } }
    var stats: Stats { stateLock.withLock { state.stats } }
    var deliveredPlan: UpscalePlan? { stateLock.withLock { state.deliveredPlan } }
    var delivered: (plan: UpscalePlan, degraded: Bool)? { stateLock.withLock { state.deliveredPlan.map { ($0, state.isDegraded) } } }
    var isDegraded: Bool { stateLock.withLock { state.isDegraded } }
    var plan: UpscalePlan { processLock.withLock { stage?.plan ?? initialPlan } }
    var didRetireBalanced: Bool { stateLock.withLock { state.balancedRetired } }
    func shouldRetireBalancedOnRebuild(after pipeline: PipelinedFrameStage?) -> Bool {
        // Low frame rates can give a prediction longer than settle() to time out.
        // Never start a replacement model while the old pipeline still owns work.
        pipeline?.hasUnsettledWork == true || didRetireBalanced
    }
    var abandonedMLPasses: Int { processLock.withLock { stage?.abandonedMLPasses ?? 0 } }
    var runsLineArtRestore: Bool { processLock.withLock { lineArtRestores } }
    var warmupFramesLeftForTesting: Int { processLock.withLock { warmupFramesLeft } }
    var frameBudgetMs: Double { processLock.withLock { Self.budgetFraction * tracker.frameInterval * 1000 } }
    var mlTimeout: Double { processLock.withLock { currentMLTimeout } }
    var uptimeNanoseconds: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    var mlSubmitOverride: MLSubmit? { get { processLock.withLock { _mlSubmitOverride } } set { processLock.withLock { _mlSubmitOverride = newValue } } }
    var forcedCommandBufferError: Error? { get { completionLock.withLock { _forcedCommandBufferError } } set { completionLock.withLock { _forcedCommandBufferError = newValue } } }
    private var currentMLTimeout: Double { max(0.05, 3 * tracker.frameInterval) }

    private let gpu: GPU, initialPlan: UpscalePlan, buildQueue: DispatchQueue?, sizePolicy: UpscaleSizePolicy?
    private let thermalOK: @Sendable () -> Bool
    private let processLock = NSLock(), completionLock = NSLock(), stateLock = NSLock()
    private var tracker: FrameStageTracker, state = Snapshot(), scaler: UpscaleScaler, ewa: EWALanczosSettings?
    private var stage: Stage?, recentTimes: [StageTimes] = [], lastBeginStart: UInt64?
    private var readyBalanced: Stage?, balancedFallback: Stage?
    private var fellBack = false, lastInputEightBit = true, lineArtRestores = true, degraded = false, firstFrameSent = false, rememberedOverrunNoted = false
    private var warmupFramesLeft = 0, stageFrames = 0, timingLines = 0, consecutiveFailures = 0, buildGeneration = 0
    private var totalMs = 0.0, mlPassSucceeded = false, frameIndex: Int64 = 0, _mlSubmitOverride: MLSubmit?
    private var completions: [(stage: Stage, times: StageTimes, error: Error?)] = [], _forcedCommandBufferError: Error?

    init?(plan: UpscalePlan, frameInterval: Double, buildQueue: DispatchQueue? = nil, sizePolicy: UpscaleSizePolicy? = nil,
          loadBalanced: @escaping @Sendable () throws -> Gen45Balanced = Gen45Balanced.load,
          thermalOK: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.thermalState == .nominal }) {
        guard let gpu = GPU() else { EngineLog.emitLazy("[Upscale] stage unavailable: no Metal device or kernels", category: .swPlayback); return nil }
        self.gpu = gpu; initialPlan = plan; self.buildQueue = buildQueue; self.sizePolicy = sizePolicy; self.thermalOK = thermalOK
        state.balancedRetired = plan.balanced == .retired
        scaler = plan.scaler; ewa = sizePolicy?.ewa ?? plan.ewa; tracker = FrameStageTracker(frameInterval: frameInterval)
        let mlOnly = Self.startsMLOnly(plan, metalFXAvailable: gpu.metalFXAvailable)
        if plan.scaler == .lineArt, let overrun = LineArtCostMemory.overrun(covering: plan, frameInterval: frameInterval, rung: .restore) {
            lineArtRestores = false
            EngineLog.emitLazy(String(format: "[Upscale] line art without restore: it overran on this device earlier (%.1f ms at %.1f ms)",
                                  overrun.meanMs, overrun.frameInterval * 1000), category: .swPlayback)
        }
        if mlOnly { degraded = true; state.isDegraded = true; EngineLog.emitLazy("[Upscale] MetalFX unavailable on this device, starting ML only", category: .swPlayback) }
        if let balanced = plan.gen45BalancedPlan, !mlOnly { prepareBalanced(balanced, load: loadBalanced) }
        guard let buildQueue else {
            do { stage = try Stage(plan: plan, gpu: gpu, mlOnly: mlOnly, restores: lineArtRestores) }
            catch { EngineLog.emitLazy("[Upscale] stage unavailable: \(error)", category: .swPlayback); return nil }
            return
        }
        buildAsync(plan, mlOnly: mlOnly, restores: lineArtRestores, on: buildQueue, generation: 0)
    }

    private func prepareBalanced(_ plan: UpscalePlan, load: @escaping @Sendable () throws -> Gen45Balanced) {
        let gpu = self.gpu
        // Specialization can take seconds. Do not delay the startup scaler or another player's stage build.
        Gen45Balanced.preparationQueue.async { [weak self] in
            guard self?.thermalOK() == true else { return }
            do {
                let model = try load()
                guard self != nil else { return }
                let built = try Stage(plan: plan, gpu: gpu, balanced: model)
                guard let self else { return }
                processLock.withLock {
                    // A failed VT session can replace the automatic stage without changing the picture.
                    guard !isDisabled, !didRetireBalanced else { return }
                    readyBalanced = built
                }
            } catch { EngineLog.emitLazy("[Upscale] Gen 4.5 Balanced unavailable (\(error)), staying on automatic", category: .swPlayback) }
        }
    }

    private func updateBalanced(for input: CVPixelBuffer, picture: PictureRegion) {
        guard readyBalanced != nil || balancedFallback != nil else { return }
        guard thermalOK(),
              tracker.frameInterval >= 1 / UpscaleRouteDecision.balancedMaxFPS - 0.0005,
              picture.x == 0, picture.y == 0, picture.width == CVPixelBufferGetWidth(input), picture.height == CVPixelBufferGetHeight(input),
              (CVBufferCopyAttachment(input, kCVImageBufferFieldCountKey, nil) as? NSNumber)?.intValue ?? 1 == 1,
              !degraded else { retireBalanced(reason: "thermal state, cadence or picture changed"); return }
        guard let ready = readyBalanced, let current = stage, current.plan.balanced == .prepare else { return }
        balancedFallback = current; stage = ready; readyBalanced = nil
        resetForScalerChange()
    }

    private func retireBalanced(reason: String) {
        guard !didRetireBalanced else { return }
        readyBalanced = nil
        if let fallback = balancedFallback { stage = fallback; balancedFallback = nil }
        resetForScalerChange()
        let handler = stateLock.withLock { state.balancedRetired = true; state.deliveredPlan = nil; return state.onEvent }
        handler?(.balancedRetired)
        EngineLog.emitLazy("[Upscale] Gen 4.5 Balanced stopped (\(reason)), returning to automatic", category: .swPlayback)
    }

    // The decoder can resolve a transfer or pixel aspect the container did not declare.
    // Keep its buffer and attachments intact when the fitted SDR plan no longer matches.
    private func matchesBalancedProbe(_ input: CVPixelBuffer, picture: PictureRegion) -> Bool {
        let trc = CVBufferCopyAttachment(input, kCVImageBufferTransferFunctionKey, nil) as? String
        guard trc != kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String,
              trc != kCVImageBufferTransferFunction_ITU_R_2100_HLG as String else { return false }
        if picture.width == initialPlan.sourceWidth, picture.height == initialPlan.sourceHeight {
            let sar = Self.pixelAspect(of: input)
            return lastInputEightBit && sar.0 == sar.1
        }
        return true
    }

    private func resetForScalerChange() {
        firstFrameSent = false; stageFrames = 0; timingLines = 0; consecutiveFailures = 0
        recentTimes.removeAll(); warmupFramesLeft = 0
    }

    private func buildAsync(_ plan: UpscalePlan, mlOnly: Bool, restores: Bool = true, on queue: DispatchQueue, generation: Int) {
        let gpu = self.gpu
        queue.async { [weak self] in
            let t0 = DispatchTime.now().uptimeNanoseconds
            // On a cold Apple TV, starting VT alongside Core ML can leave the first several seconds
            // unscaled. Give the renderer a fitted picture while both neural models initialize.
            if plan.balanced == .prepare, plan.mlScale != nil, !mlOnly, gpu.metalFXAvailable,
               let interim = try? Stage(plan: Self.metalFXOnlyPlan(plan), gpu: gpu) {
                self?.installInterim(interim, generation: generation)
            }
            let built = Result { UncheckedSendable(try Stage(plan: plan, gpu: gpu, mlOnly: mlOnly, restores: restores)) }
            self?.install(built, ms: MetalFrameIO.elapsedMs(since: t0), generation: generation)
        }
    }

    private func installInterim(_ interim: Stage, generation: Int) {
        processLock.withLock {
            guard generation == buildGeneration, !isDisabled, stage == nil,
                  MetalFXCostMemory.overrun(covering: interim.plan, frameInterval: tracker.frameInterval) == nil else { return }
            stage = interim
            EngineLog.emitLazy("[Upscale] MetalFX ready while VideoToolbox and Gen 4.5 Balanced prepare", category: .swPlayback)
        }
    }

    private func install(_ built: Result<UncheckedSendable<Stage>, Error>, ms: Double, generation: Int) {
        processLock.withLock {
            guard generation == buildGeneration else { if case let .success(b) = built { b.value.release() }; return }
            switch built {
            case let .success(b):
                guard !isDisabled else { b.value.release(); return }
                if balancedFallback != nil { balancedFallback = b.value }
                else {
                    if stage != nil { resetForScalerChange() }
                    stage = b.value
                }
                EngineLog.emitLazy(String(format: "[Upscale] stage built in %.0f ms", ms), category: .swPlayback)
            case let .failure(e):
                if stage == nil { disable(reason: "stage not built: \(e)") }
                else { EngineLog.emitLazy("[Upscale] VideoToolbox unavailable, retaining MetalFX fallback", category: .swPlayback) }
            }
        }
    }

    func upscale(_ input: CVPixelBuffer, pts: CMTime) -> CVPixelBuffer? {
        let start = DispatchTime.now().uptimeNanoseconds
        let output = begin(input, pts: pts).runSync(start: start)
        processLock.withLock { recordCompletions() }
        return output
    }

    // A folded live discontinuity can look like the very next timestamp. Mark it
    // after submitting the old tail, without waiting for GPU work or prediction.
    func resetHistory() { stateLock.withLock { state.historyGeneration &+= 1 } }

    func begin(_ input: CVPixelBuffer, pts: CMTime) -> PipelinedFrameStage.Begun {
        processLock.withLock {
            let now = uptimeNanoseconds(); recordCompletions()
            guard !isDisabled else { return .passThrough }
            tracker.observe(pts: pts); noteIdle(now: now)
            guard let built = stage else { tracker.notePassThrough("stage still building", tag: "Upscale"); return .passThrough }
            let format = CVPixelBufferGetPixelFormatType(input)
            lastInputEightBit = !MetalFrameIO.isTenBit(format) && FrameChain.supportedFormats.contains(format)
            let picture = Self.pictureRegion(of: input)
            if initialPlan.balanced == .prepare, picture.width != built.plan.sourceWidth || picture.height != built.plan.sourceHeight {
                retireBalanced(reason: "source size changed")
            }
            if initialPlan.balanced != .off, !matchesBalancedProbe(input, picture: picture) {
                retireBalanced(reason: "decoded format or pixel aspect changed")
                tracker.notePassThrough("decoded frame no longer matches the SDR plan", tag: "Upscale")
                return .passThrough
            }
            if built.plan.scaler == .lineArt || built.plan.scaler == .lanczos {
                guard FrameChain.supportedFormats.contains(format) else { tracker.notePassThrough("pixel format \(MetalFrameIO.fourCC(format)) is not 8 or 10-bit 4:2:0", tag: "Upscale"); return .passThrough }
            } else if !lastInputEightBit { tracker.notePassThrough("pixel format \(MetalFrameIO.fourCC(format)) is not 8-bit 4:2:0", tag: "Upscale"); return .passThrough }
            if picture.width != built.plan.sourceWidth || picture.height != built.plan.sourceHeight {
                guard rebuild(for: input, width: picture.width, height: picture.height) else { return .passThrough }
            }
            applyRememberedOverrun()
            updateBalanced(for: input, picture: picture)
            guard !isDisabled, let stage else { return .passThrough }
            tracker.clearNote()

            let start = DispatchTime.now().uptimeNanoseconds; frameIndex += 1; var times = StageTimes()
            if stage.runsMLOffThread {
                let ran = UncheckedSendable(stage), orig = UncheckedSendable(input)
                let generation = stage.plan.scaler == .gen45Balanced ? stateLock.withLock { state.historyGeneration } : 0
                let sample = Gen45Balanced.InputFilter.Sample(index: frameIndex, generation: generation, seconds: pts.seconds, interval: tracker.frameInterval)
                let timeout = currentMLTimeout, submit = _mlSubmitOverride, startTimes = times
                return .later { [weak self] resume in
                    guard let self else { resume(.passThrough); return }
                    ran.value.startML(orig.value, picture: picture, sample: sample, timeout: timeout, submit: submit, times: startTimes) { [weak self] res, t in
                        resume(self?.afterML(res, stage: ran.value, original: orig.value, picture: picture, times: t, start: start) ?? .passThrough)
                    }
                }
            }
            do {
                let enc = try stage.encode(input, picture: picture, frameIndex: frameIndex, mlTimeout: currentMLTimeout, submit: _mlSubmitOverride, times: &times)
                guard let work = enc.work else { times.total = MetalFrameIO.elapsedMs(since: start); recordSuccess(times, stage: stage); return .ready(enc.output) }
                let out = UncheckedSendable(enc.output), ran = UncheckedSendable(stage), encodedTimes = times
                return .gpu(work) { [weak self] holdMs in self?.complete(work, output: out.value, stage: ran.value, times: encodedTimes, holdMs: holdMs) }
            } catch { recordFailure(error); return .passThrough }
        }
    }

    private func afterML(_ result: Result<UncheckedSendable<CVPixelBuffer>, Error>, stage ran: Stage, original: CVPixelBuffer,
                         picture: PictureRegion, times: StageTimes, start: UInt64) -> PipelinedFrameStage.Begun {
        processLock.withLock {
            guard (ran === stage || ran === balancedFallback), !isDisabled else { return .passThrough }
            var times = times
            do {
                let enc = try ran.encodeAfterML(original, picture: picture, mlOut: try result.get().value, times: &times)
                guard let work = enc.work else {
                    times.total = MetalFrameIO.elapsedMs(since: start); queueCompletion(stage: ran, times: times, error: nil); return .ready(enc.output)
                }
                let out = UncheckedSendable(enc.output), box = UncheckedSendable(ran), encodedTimes = times
                let measureFullPass = ran.runsMLOnly
                return .gpu(work) { [weak self] holdMs in
                    let elapsed = measureFullPass ? MetalFrameIO.elapsedMs(since: start) : holdMs
                    return self?.complete(work, output: out.value, stage: box.value, times: encodedTimes, holdMs: elapsed)
                }
            } catch {
                // A failed prediction may be the last frame before a pause or an
                // audio switch. Retire it now, even if begin() never runs again.
                if ran.plan.scaler == .gen45Balanced { recordFailure(error) }
                else { queueCompletion(stage: ran, times: times, error: error) }
                return .passThrough
            }
        }
    }

    private func queueCompletion(stage: Stage, times: StageTimes, error: Error?) { completionLock.withLock { completions.append((stage, times, error)) } }
    private func complete(_ work: EncodedGPUWork, output: CVPixelBuffer, stage ran: Stage, times encodedTimes: StageTimes, holdMs: Double) -> CVPixelBuffer? {
        var times = encodedTimes
        do { times.metalGPU = try work.finish(forcedError: forcedCommandBufferError); times.total = holdMs; queueCompletion(stage: ran, times: times, error: nil); return output }
        catch { queueCompletion(stage: ran, times: times, error: error); return nil }
    }
    private func recordCompletions() {
        let done: [(stage: Stage, times: StageTimes, error: Error?)] = completionLock.withLock { let d = completions; completions.removeAll(); return d }
        for c in done where c.stage === stage && !isDisabled { if let e = c.error { recordFailure(e) } else { recordSuccess(c.times, stage: c.stage) } }
    }
    private func replaceStage(with plan: UpscalePlan, mlOnly: Bool = false, restores: Bool = true, onSyncError: (Error) -> String) -> UpscalePlan? {
        stage?.release(); stage = nil; buildGeneration += 1
        if let buildQueue {
            buildAsync(plan, mlOnly: mlOnly, restores: restores, on: buildQueue, generation: buildGeneration)
            var p = plan; if mlOnly { p.targetWidth = plan.mlOutputWidth; p.targetHeight = plan.mlOutputHeight }; return p
        }
        do { let built = try Stage(plan: plan, gpu: gpu, mlOnly: mlOnly, restores: restores); stage = built; return built.plan }
        catch { disable(reason: onSyncError(error)); return nil }
    }

    private func rebuild(for input: CVPixelBuffer, width: Int, height: Int) -> Bool {
        if let sizePolicy, !fellBack {
            guard let next = sizePolicy.scaler(width: width, height: height) else { tracker.notePassThrough("no upscale option takes \(width)x\(height)", tag: "Upscale"); return false }
            scaler = next
        }
        guard UpscaleRouteDecision.sizeAllowed(width: width, height: height, scaler: scaler) else {
            tracker.notePassThrough("\(width)x\(height) is " + (scaler == .automatic ? "not below 1080p" : "larger than 1920x1080"), tag: "Upscale"); return false
        }
        let sar = Self.pixelAspect(of: input)
        let display = CGSize(width: initialPlan.displayWidth, height: initialPlan.displayHeight)
        guard var plan = UpscaleRouteDecision.makePlan(source: SourceGeometry(width: width, height: height, sarNum: sar.0, sarDen: sar.1),
                                                       display: display, mlScaleFactors: Self.mlScaleFactors, scaler: scaler),
              plan.targetWidth > width || plan.targetHeight > height, plan.scaler != .lanczos || plan.scalesUpOnly else {
            tracker.notePassThrough("\(width)x\(height) is not smaller than the display", tag: "Upscale"); return false
        }
        if plan.scaler == .lanczos, !fellBack, let s = plan.ewaIfRepeating(ewa),
           EWACostMemory.overrun(covering: plan, settings: s, frameInterval: tracker.frameInterval) == nil { plan.ewa = s }
        if plan.ewa != nil, let buildQueue {
            stage?.release(); stage = nil; buildGeneration += 1; firstFrameSent = false; stageFrames = 0; timingLines = 0
            EngineLog.emitLazy("[Upscale] input size changed: \(width)x\(height) -> \(plan.targetWidth)x\(plan.targetHeight), building EWA Lanczos", category: .swPlayback)
            buildAsync(plan, mlOnly: false, restores: lineArtRestores, on: buildQueue, generation: buildGeneration); return false
        }
        do {
            let mlOnly = (degraded && plan.mlScale != nil) || Self.startsMLOnly(plan, metalFXAvailable: gpu.metalFXAvailable)
            let rebuilt = try Stage(plan: plan, gpu: gpu, mlOnly: mlOnly, restores: lineArtRestores)
            buildGeneration += 1
            stage?.release(); stage = rebuilt; firstFrameSent = false; stageFrames = 0; timingLines = 0
            let built = rebuilt.plan
            EngineLog.emitLazy("[Upscale] input size changed: \(width)x\(height) -> \(built.targetWidth)x\(built.targetHeight)"
                           + (built.mlScale.map { " (ML \(String(format: "%g", $0))x)" } ?? "")
                           + (degraded && !built.needsMetalFX ? ", ML only (degraded)" : ""), category: .swPlayback)
            return true
        } catch { disable(reason: "rebuild for \(width)x\(height) failed: \(error)"); return false }
    }

    private static func pixelAspect(of input: CVPixelBuffer) -> (Int, Int) {
        let par = CVBufferCopyAttachment(input, kCVImageBufferPixelAspectRatioKey, nil) as? [String: Any]
        return ((par?[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String] as? NSNumber)?.intValue ?? 1,
                (par?[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] as? NSNumber)?.intValue ?? 1)
    }

    static func pictureRegion(of buffer: CVPixelBuffer) -> PictureRegion {
        let bw = CVPixelBufferGetWidth(buffer), bh = CVPixelBufferGetHeight(buffer), whole = PictureRegion(x: 0, y: 0, width: bw, height: bh)
        guard let ap = CVBufferCopyAttachment(buffer, kCVImageBufferCleanApertureKey, nil) as? [String: Any],
              let aw = (ap[kCVImageBufferCleanApertureWidthKey as String] as? NSNumber)?.doubleValue,
              let ah = (ap[kCVImageBufferCleanApertureHeightKey as String] as? NSNumber)?.doubleValue else { return whole }
        let ho = (ap[kCVImageBufferCleanApertureHorizontalOffsetKey as String] as? NSNumber)?.doubleValue ?? 0
        let vo = (ap[kCVImageBufferCleanApertureVerticalOffsetKey as String] as? NSNumber)?.doubleValue ?? 0
        let w = min(bw, Int(aw.rounded(.down))), h = min(bh, Int(ah.rounded(.down)))
        guard w > 0, h > 0, w < bw || h < bh else { return whole }
        return PictureRegion(x: min(max(0, Int(((Double(bw) - aw) / 2 + ho).rounded(.down))) & ~1, bw - w),
                             y: min(max(0, Int(((Double(bh) - ah) / 2 + vo).rounded(.down))) & ~1, bh - h), width: w, height: h)
    }

    private func noteIdle(now: UInt64) {
        defer { lastBeginStart = now }
        guard let last = lastBeginStart, now > last else { return }
        let idle = Double(now - last) / 1e9
        guard idle > Self.maxIdleSeconds, !recentTimes.isEmpty, StageTimes.mean(recentTimes).total <= Self.budgetFraction * tracker.frameInterval * 1000 else { return }
        warmupFramesLeft = Self.warmupFramesAfterGap
        EngineLog.emitLazy(String(format: "[Upscale] %.1f s without a frame (pause, seek or stall): the next %d frames do not count against the budget, while the GPU clock comes back",
                              idle, Self.warmupFramesAfterGap), category: .swPlayback)
    }

    private func recordSuccess(_ times: StageTimes, stage: Stage) {
        consecutiveFailures = 0; if stage.plan.mlScale != nil { mlPassSucceeded = true }
        tracker.backgroundRefusalNoted = false; totalMs += times.total
        if warmupFramesLeft > 0 { warmupFramesLeft -= 1 } else { recentTimes.append(times) }
        if recentTimes.count > Self.budgetWindow { recentTimes.removeFirst() }
        let windowMean = StageTimes.mean(recentTimes)
        let handler = stateLock.withLock { () -> (@Sendable (Event) -> Void)? in
            state.stats.framesUpscaled += 1; state.stats.meanMs = totalMs / Double(state.stats.framesUpscaled)
            state.stats.maxMs = max(state.stats.maxMs, times.total); state.stats.stageMeanMs = windowMean
            return state.onEvent
        }
        if !firstFrameSent {
            firstFrameSent = true
            if stage.plan.scaler == .gen45Balanced { EngineLog.emitLazy("[Upscale] first Gen 4.5 Balanced frame", category: .swPlayback) }
            let reduced = degraded || didRetireBalanced
            stateLock.withLock { state.deliveredPlan = stage.plan; state.isDegraded = reduced }
            handler?(.firstFrame(stage.plan, degraded: reduced))
        }
        stageFrames += 1
        if stageFrames % Self.budgetWindow == 0, timingLines < Self.timingLinesPerStage {
            timingLines += 1; EngineLog.emitLazy("[Upscale] timing: " + windowMean.logLine(frames: recentTimes.count, intervalMs: tracker.frameInterval * 1000), category: .swPlayback)
        }
        let budgetMs = Self.budgetFraction * tracker.frameInterval * 1000
        guard recentTimes.count == Self.budgetWindow, windowMean.total > budgetMs else { return }
        let over = String(format: "%.2f ms mean over %d frames against %.2f ms", windowMean.total, Self.budgetWindow, budgetMs)
        if stage.plan.scaler == .gen45Balanced { retireBalanced(reason: "over budget, " + over) }
        else if stage.plan.scaler == .lineArt, lineArtRestores { dropLineArtRestore(over: over, window: windowMean, plan: stage.plan) }
        else if stage.plan.scaler == .lineArt { fallBackFromLineArt(over: over, window: windowMean, plan: stage.plan) }
        else if stage.plan.ewa != nil { fallBackFromEWA(over: over, window: windowMean, plan: stage.plan) }
        else if !degraded, stage.plan.mlScale != nil, stage.plan.needsMetalFX { degrade(over: over, window: windowMean, stage: stage) }
        else { disable(reason: "over budget, " + over) }
    }

    private func publishDegraded(_ plan: UpscalePlan, reason: String, markDegraded: Bool = false) {
        if markDegraded { degraded = true }
        recentTimes.removeAll(); stageFrames = 0; timingLines = 0
        let (stats, handler) = stateLock.withLock { () -> (Stats, (@Sendable (Event) -> Void)?) in state.isDegraded = true; state.deliveredPlan = plan; return (state.stats, state.onEvent) }
        handler?(.degraded(plan, reason: reason, stats: stats))
    }
    private func dropLineArtRestore(over: String, window: StageTimes, plan: UpscalePlan) {
        LineArtCostMemory.record(.init(width: plan.sourceWidth, height: plan.sourceHeight, frameInterval: tracker.frameInterval, meanMs: window.total), rung: .restore)
        do {
            let rebuilt = try Stage(plan: plan, gpu: gpu, restores: false)
            lineArtRestores = false; stage?.release(); stage = rebuilt
            EngineLog.emitLazy("[Upscale] degraded: line art over budget (\(over)), dropping the restore pass (\(window.breakdown))", category: .swPlayback)
            publishDegraded(plan, reason: "line art over budget, " + over)
        } catch { fallBackFromLineArt(over: over, window: window, plan: plan) }
    }
    private func fallBackFromLineArt(over: String, window: StageTimes, plan: UpscalePlan) {
        LineArtCostMemory.record(.init(width: plan.sourceWidth, height: plan.sourceHeight, frameInterval: tracker.frameInterval, meanMs: window.total), rung: .upscale)
        guard let fb = UpscaleRouteDecision.lineArtFallback(for: plan, eightBit: lastInputEightBit, mlScaleFactors: Self.mlScaleFactors),
              !UpscaleFailureMemory.contains(fb, frameRate: 1 / tracker.frameInterval) else { disable(reason: "over budget, " + over); return }
        let mlOnly = fb.scaler == .automatic && (Self.startsMLOnly(fb, metalFXAvailable: gpu.metalFXAvailable) || MetalFXCostMemory.overrun(covering: fb, frameInterval: tracker.frameInterval) != nil)
        EngineLog.emitLazy("[Upscale] degraded: line art over budget (\(over)), falling back to " + (fb.scaler == .lanczos ? "Lanczos"
                       : "the automatic scaler" + (fb.mlScale.map { ", ML \(String(format: "%g", $0))x" } ?? "") + (mlOnly ? " only" : " + MetalFX")), category: .swPlayback)
        scaler = fb.scaler; fellBack = true
        guard let published = replaceStage(with: fb, mlOnly: mlOnly, onSyncError: { "over budget, \(over); fallback not built: \($0)" }) else { return }
        degraded = mlOnly; firstFrameSent = true; publishDegraded(published, reason: "line art over budget, " + over)
    }
    private func fallBackFromEWA(over: String, window: StageTimes, plan: UpscalePlan) {
        if let s = plan.ewa { EWACostMemory.record(plan: plan, settings: s, frameInterval: tracker.frameInterval, meanMs: window.total) }
        var fb = plan; fb.ewa = nil
        guard !UpscaleFailureMemory.contains(fb, frameRate: 1 / tracker.frameInterval) else { disable(reason: "over budget, " + over); return }
        EngineLog.emitLazy("[Upscale] degraded: EWA Lanczos over budget (\(over)), falling back to Lanczos", category: .swPlayback)
        ewa = nil
        guard let published = replaceStage(with: fb, onSyncError: { "over budget, \(over); fallback not built: \($0)" }) else { return }
        firstFrameSent = true; publishDegraded(published, reason: "EWA Lanczos over budget, " + over)
    }
    private func degrade(over: String, window: StageTimes, stage: Stage) {
        let full = stage.plan
        guard let plan = stage.dropMetalFX() else { disable(reason: "over budget, " + over); return }
        MetalFXCostMemory.record(.init(width: full.targetWidth, height: full.targetHeight, frameInterval: tracker.frameInterval, meanMs: window.total))
        EngineLog.emitLazy("[Upscale] degraded: over budget (\(over)), dropping MetalFX, ML only to \(plan.targetWidth)x\(plan.targetHeight) (\(window.breakdown))", category: .swPlayback)
        publishDegraded(plan, reason: "over budget, " + over, markDegraded: true)
    }
    private func applyRememberedOverrun() {
        guard !degraded, let stage, stage.plan.needsMetalFX, let overrun = MetalFXCostMemory.overrun(covering: stage.plan, frameInterval: tracker.frameInterval) else { return }
        if stage.plan.scaler == .gen45Balanced { retireBalanced(reason: "previous MetalFX overrun"); applyRememberedOverrun(); return }
        let full = stage.plan, size = "\(full.targetWidth)x\(full.targetHeight)"
        guard full.mlScale != nil, let plan = stage.dropMetalFX() else { disable(reason: "MetalFX too slow on this device at \(size)"); return }
        let reason = String(format: "MetalFX to %@ overran on this device earlier (%.1f ms at %.1f ms)", size, overrun.meanMs, overrun.frameInterval * 1000)
        if !rememberedOverrunNoted { rememberedOverrunNoted = true; EngineLog.emitLazy("[Upscale] starting ML only: " + reason, category: .swPlayback) }
        publishDegraded(plan, reason: reason, markDegraded: true)
    }
    private func recordFailure(_ error: Error) {
        if tracker.handleBackgroundRefusal(error, tag: "Upscale") { return }
        consecutiveFailures += 1; stateLock.withLock { state.stats.failures += 1 }
        if balancedFallback != nil { retireBalanced(reason: "\(error)"); return }
        if let timeout = error as? MLTimeout, timeout.outstanding > MLScaler.maxAbandoned {
            disable(reason: "too many ML timeouts, \(timeout.outstanding) passes never completed"); return
        }
        if consecutiveFailures >= Self.maxConsecutiveFailures {
            if error is MLPassFailure, fallBackFromMLFailure(error) { return }
            disable(reason: "\(consecutiveFailures) consecutive failures, last: \(error)")
        }
    }
    private func fallBackFromMLFailure(_ error: Error) -> Bool {
        guard let stage, stage.plan.scaler == .automatic, stage.plan.mlScale != nil, !degraded, gpu.metalFXAvailable else { return false }
        let plan = Self.metalFXOnlyPlan(stage.plan)
        guard plan.needsMetalFX, MetalFXCostMemory.overrun(covering: plan, frameInterval: tracker.frameInterval) == nil else { return false }
        let neverWorked = !mlPassSucceeded; if neverWorked { MLRefusalMemory.record() }
        let reason = "ML pass failed \(consecutiveFailures) times in a row (last: \(error))"
        EngineLog.emitLazy("[Upscale] degraded: \(reason), continuing with MetalFX only to \(plan.targetWidth)x\(plan.targetHeight)"
                       + (neverWorked ? "; VT super resolution is off for this process" : ""), category: .swPlayback)
        guard let published = replaceStage(with: plan, onSyncError: { "\(reason); MetalFX only not built: \($0)" }) else { return true }
        consecutiveFailures = 0; firstFrameSent = true; publishDegraded(published, reason: reason); return true
    }
    private func disable(reason: String) {
        guard let (stats, handler) = stateLock.withLock({ () -> (Stats, (@Sendable (Event) -> Void)?)? in
            guard !state.isDisabled else { return nil }
            state.isDisabled = true; state.disabledReason = reason; return (state.stats, state.onEvent)
        }) else { return }
        EngineLog.emitLazy(String(format: "[Upscale] disabled: %@ (frames %d, failures %d, mean %.2f ms, max %.2f ms)",
                              reason, stats.framesUpscaled, stats.failures, stats.meanMs, stats.maxMs)
                       + (stats.framesUpscaled > 0 ? " (\(stats.stageMeanMs.breakdown))" : ""), category: .swPlayback)
        handler?(.disabled(reason: reason, stats: stats)); stage?.release()
        readyBalanced = nil; balancedFallback = nil
    }
}

enum MetalFXCostMemory {
    typealias Overrun = LineArtCostMemory.Overrun
    private static let store = ParetoCostMemory(strikesRequired: 1)
    static func record(_ overrun: Overrun) { store.record(overrun) }
    static func overrun(covering plan: UpscalePlan, frameInterval: Double) -> Overrun? { store.overrun(pixels: plan.targetWidth * plan.targetHeight, frameInterval: frameInterval) }
    static func reset() { store.reset() }
}

enum MLRefusalMemory {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _refused = false
    static var refused: Bool { lock.withLock { _refused } }
    static func record() { lock.withLock { _refused = true } }
    static func reset() { lock.withLock { _refused = false } }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
extension FrameUpscaler {
    static func resetMLRefusalMemoryForTesting() { MLRefusalMemory.reset() }
    static func resetMetalFXCostMemoryForTesting() { MetalFXCostMemory.reset() }
    static func resetLineArtCostMemoryForTesting() { LineArtCostMemory.reset() }
    static func resetEWACostMemoryForTesting() { EWACostMemory.reset() }
    static func recordEWAOverrunForTesting(_ plan: UpscalePlan, frameInterval: Double) {
        EWACostMemory.record(plan: plan, settings: plan.ewa ?? EWALanczosSettings(), frameInterval: frameInterval, meanMs: 40)
    }
}

private struct MLPadParams { var originX: UInt32, originY: UInt32, width: UInt32, height: UInt32, padX: UInt32, padY: UInt32 }
private struct MLEdgeParams { var srcOriginX: UInt32, srcOriginY: UInt32, srcW: UInt32, srcH: UInt32, cropX: UInt32, cropY: UInt32, band: UInt32, pad: UInt32 }

/// Color conversion + ML pad/crop/edge Metal kernels, lazily compiled once per device only for `.automatic` plans.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class UpscaleKernels: @unchecked Sendable {
    let toRGBA: MTLComputePipelineState, toNV12: MTLComputePipelineState
    let mlMirrorPad: MTLComputePipelineState, mlFinishPlane: MTLComputePipelineState, mlToRGBA: MTLComputePipelineState
    private static let cache = MetalPipelineCache<UpscaleKernels>()
    private init(toRGBA: MTLComputePipelineState, toNV12: MTLComputePipelineState, mlMirrorPad: MTLComputePipelineState,
                 mlFinishPlane: MTLComputePipelineState, mlToRGBA: MTLComputePipelineState) {
        self.toRGBA = toRGBA; self.toNV12 = toNV12; self.mlMirrorPad = mlMirrorPad; self.mlFinishPlane = mlFinishPlane; self.mlToRGBA = mlToRGBA
    }

    static func shared(for device: MTLDevice) -> UpscaleKernels? {
        try? cache.resolve(device: device) {
            let lib = try device.makeLibrary(source: UpscaleShaderSource.source + mlKernelSource, options: nil)
            func make(_ n: String) throws -> MTLComputePipelineState {
                guard let fn = lib.makeFunction(name: n) else { throw MetalStageError("kernel \(n) missing") }
                return try device.makeComputePipelineState(function: fn)
            }
            return UpscaleKernels(toRGBA: try make("nv12ToRGBA"), toNV12: try make("rgbaToNV12"),
                                  mlMirrorPad: try make("mlMirrorPad"), mlFinishPlane: try make("mlFinishPlane"), mlToRGBA: try make("mlToRGBA"))
        }
    }

    private static let mlKernelSource = """
    struct MLPadParams { uint originX; uint originY; uint width; uint height; uint padX; uint padY; };
    struct MLEdgeParams { uint srcOriginX; uint srcOriginY; uint srcW; uint srcH; uint cropX; uint cropY; uint band; uint pad; };
    static inline int mirrorIndex(int i, int pad, int n) { int k = i - pad; if (k < 0) { k = -k; } else if (k >= n) { k = 2 * (n - 1) - k; } return clamp(k, 0, n - 1); }
    static inline bool inEdgeBand(uint2 g, uint w, uint h, uint b) { return b > 0 && (g.x < b || g.x >= w - b || g.y < b || g.y >= h - b); }
    kernel void mlMirrorPad(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                            constant MLPadParams &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
        dst.write(src.read(uint2(p.originX + uint(mirrorIndex(int(gid.x), int(p.padX), int(p.width))),
                                 p.originY + uint(mirrorIndex(int(gid.y), int(p.padY), int(p.height))))), gid);
    }
    static inline float4 bilinearPlane(texture2d<float, access::read> src, uint ox, uint oy, uint sw, uint sh, uint2 gid, uint dw, uint dh) {
        float px = clamp((float(gid.x) + 0.5f) * float(sw) / float(dw) - 0.5f, 0.0f, float(sw - 1));
        float py = clamp((float(gid.y) + 0.5f) * float(sh) / float(dh) - 0.5f, 0.0f, float(sh - 1));
        uint x0 = uint(floor(px)), x1 = min(x0 + 1, sw - 1), y0 = uint(floor(py)), y1 = min(y0 + 1, sh - 1);
        float ax = px - float(x0), ay = py - float(y0);
        float4 top = mix(src.read(uint2(ox + x0, oy + y0)), src.read(uint2(ox + x1, oy + y0)), ax);
        float4 bot = mix(src.read(uint2(ox + x0, oy + y1)), src.read(uint2(ox + x1, oy + y1)), ax);
        return floor(mix(top, bot, ay) * 255.0f + 0.5f) / 255.0f;
    }
    kernel void mlFinishPlane(texture2d<float, access::read> mlDst [[texture(0)]], texture2d<float, access::read> origSrc [[texture(1)]],
                              texture2d<float, access::write> outDst [[texture(2)]], constant MLEdgeParams &e [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        uint dw = outDst.get_width(), dh = outDst.get_height(); if (gid.x >= dw || gid.y >= dh) { return; }
        outDst.write(inEdgeBand(gid, dw, dh, e.band) ? bilinearPlane(origSrc, e.srcOriginX, e.srcOriginY, e.srcW, e.srcH, gid, dw, dh)
                                                     : mlDst.read(uint2(gid.x + e.cropX, gid.y + e.cropY)), gid);
    }
    static inline float2 mlChromaAt(texture2d<float, access::sample> mlC, texture2d<float, access::read> origC, constant MLEdgeParams &e, uint2 cid, uint cw, uint ch) {
        if (inEdgeBand(cid, cw, ch, e.band >> 1)) {
            uint ox = e.srcOriginX >> 1, oy = e.srcOriginY >> 1;
            return bilinearPlane(origC, ox, oy, min((e.srcW + 1) >> 1, origC.get_width() - ox), min((e.srcH + 1) >> 1, origC.get_height() - oy), cid, cw, ch).rg;
        }
        return mlC.read(uint2(cid.x + (e.cropX >> 1), cid.y + (e.cropY >> 1))).rg;
    }
    kernel void mlToRGBA(constant UpscaleColorParams &p [[buffer(0)]], constant MLEdgeParams &e [[buffer(1)]],
                         texture2d<float, access::read> mlY [[texture(0)]], texture2d<float, access::sample> mlC [[texture(1)]],
                         texture2d<float, access::read> origY [[texture(2)]], texture2d<float, access::read> origC [[texture(3)]],
                         texture2d<float, access::write> outTex [[texture(4)]], uint2 gid [[thread_position_in_grid]]) {
        uint dw = outTex.get_width(), dh = outTex.get_height(); if (gid.x >= dw || gid.y >= dh) { return; }
        float y = inEdgeBand(gid, dw, dh, e.band) ? bilinearPlane(origY, e.srcOriginX, e.srcOriginY, e.srcW, e.srcH, gid, dw, dh).r
                                                  : mlY.read(uint2(gid.x + e.cropX, gid.y + e.cropY)).r;
        uint cw = (dw + 1) >> 1, ch = (dh + 1) >> 1, margin = e.band + 2;
        float2 cf = clamp((float2(gid) - float2(p.sitingX, p.sitingY)) * 0.5f, float2(0.0f), float2(float(cw - 1), float(ch - 1))), c;
        if (e.band == 0 || (gid.x >= margin && gid.x < dw - margin && gid.y >= margin && gid.y < dh - margin)) {
            constexpr sampler bilinear(coord::pixel, address::clamp_to_edge, filter::linear);
            c = mlC.sample(bilinear, cf + float2(float(e.cropX >> 1), float(e.cropY >> 1)) + 0.5f).rg;
        } else {
            uint2 c0 = uint2(floor(cf)), c1 = min(c0 + 1, uint2(cw - 1, ch - 1)); float2 f = cf - float2(c0);
            float2 top = mix(mlChromaAt(mlC, origC, e, c0, cw, ch), mlChromaAt(mlC, origC, e, uint2(c1.x, c0.y), cw, ch), f.x);
            float2 bot = mix(mlChromaAt(mlC, origC, e, uint2(c0.x, c1.y), cw, ch), mlChromaAt(mlC, origC, e, c1, cw, ch), f.x);
            c = mix(top, bot, f.y);
        }
        outTex.write(float4(decodeNV12(y, c, p), 1.0f), gid);
    }
    """
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class GPU: @unchecked Sendable {
    let device: MTLDevice, queue: MTLCommandQueue, io: MetalFrameIO, metalFXAvailable: Bool
    private let ioLock = NSLock()

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let io = MetalFrameIO(device: device) else { return nil }
        self.device = device; self.queue = queue; self.io = io
        if #available(tvOS 27.2, *) { metalFXAvailable = MTLFXSpatialScalerDescriptor.supportsDevice(device) } else { metalFXAvailable = false }
    }
    func upscaleKernels() throws -> UpscaleKernels { guard let k = UpscaleKernels.shared(for: device) else { throw MetalStageError("upscale kernels unavailable") }; return k }
    func withIO<T>(_ body: (MetalFrameIO) throws -> T) rethrows -> T { try ioLock.withLock { try body(io) } }

    func mirrorPad(from src: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, pad: (x: Int, y: Int), to dst: CVPixelBuffer, kernels: UpscaleKernels) throws {
        let (lease, sy, sc, dy, dc) = try withIO { io -> (MetalTextureLease, MTLTexture, MTLTexture, MTLTexture, MTLTexture) in
            io.flush(); let l = io.lease(); let (sy, sc) = try io.twoPlanes(src, tenBit: false, in: l); let (dy, dc) = try io.twoPlanes(dst, tenBit: false, in: l); return (l, sy, sc, dy, dc)
        }
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder(dispatchType: .concurrent) else { throw MetalStageError("no command buffer") }
        let planes: [(MTLTexture, MTLTexture, MLPadParams)] = [
            (sy, dy, MLPadParams(originX: UInt32(picture.x), originY: UInt32(picture.y), width: UInt32(picture.width), height: UInt32(picture.height), padX: UInt32(pad.x), padY: UInt32(pad.y))),
            (sc, dc, MLPadParams(originX: UInt32(picture.x / 2), originY: UInt32(picture.y / 2), width: UInt32(min((picture.width + 1) / 2, sc.width - picture.x / 2)),
                                 height: UInt32(min((picture.height + 1) / 2, sc.height - picture.y / 2)), padX: UInt32(pad.x / 2), padY: UInt32(pad.y / 2))),
        ]
        for (s, d, params) in planes { var p = params; enc.setBytes(&p, length: MemoryLayout<MLPadParams>.size, index: 0); io.dispatch(enc, kernels.mlMirrorPad, textures: [s, d], grid: (d.width, d.height)) }
        enc.endEncoding()
        _ = try MetalFrameIO.work(cb, lease: lease, label: "mirrorPad").commitAndWait()
    }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class Stage {
    private enum DirectScaler {
        case chain(FrameChain), ewa(EWAPlaneScaler), lanczos(LanczosPlaneScaler)
        var outputColorVolume: FrameChainColorVolume { if case let .chain(c) = self { return c.outputColorVolume }; return .unchanged }
        func encode(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion) throws -> (output: CVPixelBuffer, work: EncodedGPUWork) {
            switch self { case let .chain(c): return try c.encode(input, picture: picture); case let .ewa(e): return try e.encode(input, picture: picture); case let .lanczos(l): return try l.encode(input, picture: picture) }
        }
    }

    private(set) var plan: UpscalePlan
    private let gpu: GPU, direct: DirectScaler?, ml: MLScaler?, kernels: UpscaleKernels?, balanced: Gen45Balanced?
    private let balancedInput: Gen45Balanced.InputFilter?
    private var scaler: AnyObject?, rgba: MTLTexture?, scaled: MTLTexture?, sourcePAR: (Int, Int)?, outputPool = MetalPixelBufferPool()

    init(plan: UpscalePlan, gpu: GPU, mlOnly: Bool = false, restores: Bool = true, balanced: Gen45Balanced? = nil) throws {
        self.gpu = gpu; self.balanced = balanced
        guard (plan.scaler == .gen45Balanced) == (balanced != nil) else { throw MetalStageError("missing Balanced model") }
        balancedInput = try balanced.map { _ in try Gen45Balanced.InputFilter(device: gpu.device) }
        let sw = plan.sourceWidth, sh = plan.sourceHeight, tw = plan.targetWidth, th = plan.targetHeight
        var planned = plan, builtEWA: EWAPlaneScaler?
        if plan.scaler == .lanczos, let s = plan.ewa {
            do { builtEWA = try EWAPlaneScaler(device: gpu.device, queue: gpu.queue, sourceWidth: sw, sourceHeight: sh, targetWidth: tw, targetHeight: th, settings: s, io: gpu.io) }
            catch { EngineLog.emitLazy("[Upscale] EWA Lanczos not built (\(error)), using Lanczos", category: .swPlayback); planned.ewa = nil }
        }
        self.plan = planned
        if let builtEWA { direct = .ewa(builtEWA); ml = nil; kernels = nil; return }
        if plan.scaler == .lanczos {
            direct = .lanczos(try LanczosPlaneScaler(device: gpu.device, queue: gpu.queue, sourceWidth: sw, sourceHeight: sh, targetWidth: tw, targetHeight: th, io: gpu.io))
            ml = nil; kernels = nil; return
        }
        if plan.scaler == .lineArt {
            direct = .chain(try FrameChain(device: gpu.device, queue: gpu.queue, sourceWidth: sw, sourceHeight: sh, targetWidth: tw, targetHeight: th, stages: [LineArtStage(restores: restores)], io: gpu.io))
            ml = nil; kernels = nil; return
        }
        direct = nil; let k = try gpu.upscaleKernels(); kernels = k
        ml = try plan.mlScale.map { try MLScaler(width: sw, height: sh, scale: $0, gpu: gpu, kernels: k) }
        if mlOnly, let ml { self.plan = Self.mlOnlyPlan(plan, ml: ml); sourcePAR = Self.pixelAspect(of: plan); return }
        let inW = balanced == nil ? (ml?.outputWidth ?? sw) : plan.mlOutputWidth
        let inH = balanced == nil ? (ml?.outputHeight ?? sh) : plan.mlOutputHeight
        guard inW != tw || inH != th else { guard ml != nil || balanced != nil else { throw MetalStageError("plan scales nothing") }; return }
        guard #available(tvOS 27.2, *), MTLFXSpatialScalerDescriptor.supportsDevice(gpu.device) else { throw MetalStageError("MetalFX spatial scaling unsupported") }
        let d = MTLFXSpatialScalerDescriptor()
        let rgbFormat: MTLPixelFormat = balanced == nil ? .rgba8Unorm : .bgra8Unorm
        d.colorTextureFormat = rgbFormat; d.outputTextureFormat = rgbFormat; d.colorProcessingMode = .perceptual
        d.inputWidth = inW; d.inputHeight = inH; d.outputWidth = tw; d.outputHeight = th
        guard let s = d.makeSpatialScaler(device: gpu.device) else { throw MetalStageError("MetalFX scaler \(inW)x\(inH) -> \(tw)x\(th) not built") }
        let rgba = balanced == nil ? try MetalFrameIO.privateTexture(gpu.device, width: inW, height: inH, format: rgbFormat, usage: s.colorTextureUsage.union(.shaderWrite)) : nil
        let scaled = try MetalFrameIO.privateTexture(gpu.device, width: tw, height: th, format: rgbFormat, usage: s.outputTextureUsage.union(.shaderRead))
        s.colorTexture = rgba; s.outputTexture = scaled; s.inputContentWidth = inW; s.inputContentHeight = inH
        scaler = s; self.rgba = rgba; self.scaled = scaled
    }

    deinit { release() }
    func release() { ml?.end() }
    var abandonedMLPasses: Int { ml?.abandonedCount ?? 0 }
    var runsMLOffThread: Bool { ml != nil || balanced != nil }
    var runsMLOnly: Bool { ml != nil && scaler == nil }
    func dropMetalFX() -> UpscalePlan? {
        guard let ml, scaler != nil else { return nil }
        sourcePAR = Self.pixelAspect(of: plan); plan = Self.mlOnlyPlan(plan, ml: ml)
        scaler = nil; rgba = nil; scaled = nil; outputPool.removeAll(); return plan
    }
    private static func mlOnlyPlan(_ plan: UpscalePlan, ml: MLScaler) -> UpscalePlan {
        var p = plan; p.mlOutputWidth = ml.outputWidth; p.mlOutputHeight = ml.outputHeight; p.targetWidth = ml.outputWidth; p.targetHeight = ml.outputHeight; return p
    }
    private static func pixelAspect(of plan: UpscalePlan) -> (Int, Int) {
        let num = plan.targetWidth * plan.sourceHeight, den = plan.targetHeight * plan.sourceWidth
        guard num > 0, den > 0 else { return (1, 1) }
        let g = MetalFrameIO.gcd(num, den); return (num / g, den / g)
    }
    func process(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, frameIndex: Int64, mlTimeout: Double,
                 submit: FrameUpscaler.MLSubmit?, times: inout FrameUpscaler.StageTimes) throws -> CVPixelBuffer {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let encoded = try encode(original, picture: picture, frameIndex: frameIndex, mlTimeout: mlTimeout, submit: submit, times: &times)
        if let work = encoded.work { times.metalGPU = try work.commitAndWait(); times.metal = MetalFrameIO.elapsedMs(since: t0) - times.copy - times.ml - times.edge - times.attach }
        return encoded.output
    }
    func encode(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, frameIndex: Int64, mlTimeout: Double,
                submit: FrameUpscaler.MLSubmit?, times: inout FrameUpscaler.StageTimes) throws -> (output: CVPixelBuffer, work: EncodedGPUWork?) {
        if let direct {
            let t0 = DispatchTime.now().uptimeNanoseconds; let (output, work) = try direct.encode(original, picture: picture)
            times.metal = MetalFrameIO.elapsedMs(since: t0); return (attach(to: output, from: original, times: &times), work)
        }
        let mlOut = try ml?.process(original, picture: picture, frameIndex: frameIndex, timeout: mlTimeout, submit: submit, times: &times)
        return try encodeAfterML(original, picture: picture, mlOut: mlOut, times: &times)
    }
    func startML(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, sample: Gen45Balanced.InputFilter.Sample, timeout: Double,
                 submit: FrameUpscaler.MLSubmit?, times: FrameUpscaler.StageTimes,
                 done: @escaping @Sendable (Result<UncheckedSendable<CVPixelBuffer>, Error>, FrameUpscaler.StageTimes) -> Void) {
        if let balanced, let balancedInput {
            let start = DispatchTime.now().uptimeNanoseconds, input = UncheckedSendable(original)
            balancedInput.submit { [gpu] filter in
                let original = input.value
                let rgb = try balanced.inputBuffer()
                let work = try gpu.withIO { io in
                    io.flush(); let lease = io.lease()
                    let (y, c) = try io.twoPlanes(original, tenBit: false, in: lease)
                    let dest = try Self.bgra(rgb, io: io, lease: lease)
                    lease.hold(original)
                    guard let cb = gpu.queue.makeCommandBuffer() else { throw MetalStageError("no command buffer") }
                    try filter.encode(sample, input: original, color: Self.color(of: original), io: io, command: cb, luma: y, chroma: c, output: dest)
                    return MetalFrameIO.work(cb, lease: lease, label: "Balanced input")
                }
                return (UncheckedSendable(rgb), work)
            } done: { result in
                switch result {
                case let .success(rgb):
                    var t = times; t.copy = MetalFrameIO.elapsedMs(since: start)
                    balanced.start(rgb.value, timeout: timeout, times: t, done: done)
                case let .failure(error): done(.failure(error), times)
                }
            }
            return
        }
        guard let ml else { done(.failure(MetalStageError("plan has no ML pass")), times); return }
        ml.start(original, picture: picture, frameIndex: sample.index, timeout: timeout, submit: submit, times: times, done: done)
    }

    private static func color(of original: CVPixelBuffer) -> UpscaleColorParams {
        UpscaleColorParams(videoRange: MetalFrameIO.isVideoRange(CVPixelBufferGetPixelFormatType(original)),
                           matrix: UpscaleMatrix.of(original), siting: ChromaSiting.of(original))
    }

    private static func bgra(_ image: CVPixelBuffer, io: MetalFrameIO, lease: MetalTextureLease) throws -> MTLTexture {
        guard let t = io.texture(image, plane: 0, format: .bgra8Unorm, width: CVPixelBufferGetWidth(image),
                                 height: CVPixelBufferGetHeight(image), in: lease) else { throw MetalStageError("no BGRA texture") }
        lease.hold(image); return t
    }

    private func encodeBalanced(_ image: CVPixelBuffer, original: CVPixelBuffer, output: CVPixelBuffer, kernels: UpscaleKernels) throws -> EncodedGPUWork {
        let (lease, rgb, y, c) = try gpu.withIO { io in
            io.flush(); let lease = io.lease()
            let rgb = try Self.bgra(image, io: io, lease: lease)
            let (y, c) = try io.twoPlanes(output, tenBit: false, in: lease)
            return (lease, rgb, y, c)
        }
        guard let cb = gpu.queue.makeCommandBuffer() else { throw MetalStageError("no command buffer") }
        var result = rgb
        if #available(tvOS 27.2, *), let fx = scaler as? any MTLFXSpatialScaler, let scaled {
            fx.colorTexture = rgb; fx.encode(commandBuffer: cb); result = scaled
        }
        guard let enc = cb.makeComputeCommandEncoder() else { throw MetalStageError("no encoder") }
        var color = Self.color(of: original)
        enc.setBytes(&color, length: MemoryLayout<UpscaleColorParams>.size, index: 0)
        gpu.io.dispatch(enc, kernels.toNV12, textures: [result, y, c], grid: (result.width / 2, result.height / 2)); enc.endEncoding()
        return MetalFrameIO.work(cb, lease: lease, label: "Balanced output")
    }

    func encodeAfterML(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, mlOut: CVPixelBuffer?,
                       times: inout FrameUpscaler.StageTimes) throws -> (output: CVPixelBuffer, work: EncodedGPUWork?) {
        guard let kernels else { throw MetalStageError("plan has no kernels") }
        let format = CVPixelBufferGetPixelFormatType(original), t0 = DispatchTime.now().uptimeNanoseconds
        let output = try outputPool.buffer(width: plan.targetWidth, height: plan.targetHeight, format: format)
        if balanced != nil, let mlOut {
            let work = try encodeBalanced(mlOut, original: original, output: output, kernels: kernels)
            times.metal = MetalFrameIO.elapsedMs(since: t0)
            return (attach(to: output, from: original, times: &times), work)
        }
        let (lease, origY, origC, oy, oc, mlY, mlC) = try gpu.withIO { io -> (MetalTextureLease, MTLTexture, MTLTexture, MTLTexture, MTLTexture, MTLTexture, MTLTexture) in
            io.flush(); let l = io.lease()
            let (origY, origC) = try io.twoPlanes(original, tenBit: false, in: l), (oy, oc) = try io.twoPlanes(output, tenBit: false, in: l)
            let (mlY, mlC) = try mlOut.map { try io.twoPlanes($0, tenBit: false, in: l) } ?? (origY, origC)
            return (l, origY, origC, oy, oc, mlY, mlC)
        }
        if let mlOut { lease.hold(mlOut) }; lease.hold(original)
        guard let cb = gpu.queue.makeCommandBuffer() else { throw MetalStageError("no command buffer") }
        let crop: (x: Int, y: Int) = mlOut != nil ? (ml?.crop ?? (0, 0)) : (picture.x, picture.y)
        func edge(_ ox: Int, _ oy: Int, _ sw: Int, _ sh: Int, _ cx: Int, _ cy: Int, _ band: Int) -> MLEdgeParams {
            MLEdgeParams(srcOriginX: UInt32(ox), srcOriginY: UInt32(oy), srcW: UInt32(sw), srcH: UInt32(sh), cropX: UInt32(cx), cropY: UInt32(cy), band: UInt32(band), pad: 0)
        }
        if #available(tvOS 27.2, *), let scaler = scaler as? any MTLFXSpatialScaler, let rgba, let scaled {
            var color = Self.color(of: original)
            var e = edge(picture.x, picture.y, picture.width, picture.height, crop.x, crop.y, (mlOut != nil && rgba.width > 2 * mlEdgeBand && rgba.height > 2 * mlEdgeBand) ? mlEdgeBand : 0)
            guard let enc = cb.makeComputeCommandEncoder() else { throw MetalStageError("no encoder") }
            enc.setBytes(&color, length: MemoryLayout<UpscaleColorParams>.size, index: 0); enc.setBytes(&e, length: MemoryLayout<MLEdgeParams>.size, index: 1)
            gpu.io.dispatch(enc, kernels.mlToRGBA, textures: [mlY, mlC, origY, origC, rgba], grid: (rgba.width, rgba.height)); enc.endEncoding()
            scaler.encode(commandBuffer: cb)
            guard let enc2 = cb.makeComputeCommandEncoder() else { throw MetalStageError("no encoder") }
            enc2.setBytes(&color, length: MemoryLayout<UpscaleColorParams>.size, index: 0)
            gpu.io.dispatch(enc2, kernels.toNV12, textures: [scaled, oy, oc], grid: (scaled.width / 2, scaled.height / 2)); enc2.endEncoding()
        } else if mlOut != nil {
            guard let enc = cb.makeComputeCommandEncoder(dispatchType: .concurrent) else { throw MetalStageError("no encoder") }
            let planes: [([MTLTexture], (Int, Int), MLEdgeParams)] = [
                ([mlY, origY, oy], (oy.width, oy.height), edge(picture.x, picture.y, picture.width, picture.height, crop.x, crop.y, oy.width > 2 * mlEdgeBand && oy.height > 2 * mlEdgeBand ? mlEdgeBand : 0)),
                ([mlC, origC, oc], (oc.width, oc.height), edge(picture.x / 2, picture.y / 2, min((picture.width + 1) / 2, origC.width - picture.x / 2),
                                                               min((picture.height + 1) / 2, origC.height - picture.y / 2), crop.x / 2, crop.y / 2, oc.width > mlEdgeBand && oc.height > mlEdgeBand ? mlEdgeBand / 2 : 0)),
            ]
            for (tex, grid, params) in planes { var e = params; enc.setBytes(&e, length: MemoryLayout<MLEdgeParams>.size, index: 0); gpu.io.dispatch(enc, kernels.mlFinishPlane, textures: tex, grid: grid) }
            enc.endEncoding()
        } else { throw MetalStageError("plan has no stage") }
        times.metal = MetalFrameIO.elapsedMs(since: t0)
        return (attach(to: output, from: original, times: &times), MetalFrameIO.work(cb, lease: lease))
    }

    private func attach(to output: CVPixelBuffer, from original: CVPixelBuffer, times: inout FrameUpscaler.StageTimes) -> CVPixelBuffer {
        let t0 = DispatchTime.now().uptimeNanoseconds
        FrameChainOutputAttachments.carry(from: original, to: output, volume: direct?.outputColorVolume ?? .unchanged)
        if let s = sourcePAR {
            let par: CFTypeRef = CVBufferCopyAttachment(original, kCVImageBufferPixelAspectRatioKey, nil)
                ?? ([kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String: s.0, kCVImageBufferPixelAspectRatioVerticalSpacingKey as String: s.1] as CFDictionary)
            CVBufferSetAttachment(output, kCVImageBufferPixelAspectRatioKey, par, .shouldPropagate)
        } else {
            let square: CFDictionary = [kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String: 1, kCVImageBufferPixelAspectRatioVerticalSpacingKey as String: 1] as CFDictionary
            CVBufferSetAttachment(output, kCVImageBufferPixelAspectRatioKey, square, .shouldPropagate)
        }
        times.attach = MetalFrameIO.elapsedMs(since: t0); return output
    }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class MLScaler: @unchecked Sendable {
    let outputWidth: Int, outputHeight: Int, crop: (x: Int, y: Int)
    private let processor = VTFrameProcessor(), gpu: GPU, kernels: UpscaleKernels
    private let sourcePool: CVPixelBufferPool, destinationPool: CVPixelBufferPool, sourceFormat: OSType, pad: (x: Int, y: Int)
    private var copiesInput = false, ended = false
    private let abandoned = AbandonedPasses(), passGate = DispatchSemaphore(value: 1)
    private static let finishQueue = DispatchQueue(label: "AetherEngine.FrameUpscaler.ml", qos: .userInteractive)
    static let maxAbandoned = 8
    var abandonedCount: Int { abandoned.count }

    init(width: Int, height: Int, scale: Float, gpu: GPU, kernels: UpscaleKernels) throws {
        self.gpu = gpu; self.kernels = kernels; pad = Self.padding(width: width, height: height, scale: scale)
        crop = (Int((Float(pad.x) * scale).rounded()), Int((Float(pad.y) * scale).rounded()))
        let pw = width + 2 * pad.x, ph = height + 2 * pad.y
        let config = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: pw, frameHeight: ph, scaleFactor: scale)
        let src = config.sourcePixelBufferAttributes, dst = config.destinationPixelBufferAttributes
        let dstW = (dst[kCVPixelBufferWidthKey as String] as? NSNumber)?.intValue ?? Int((Float(pw) * scale).rounded())
        let dstH = (dst[kCVPixelBufferHeightKey as String] as? NSNumber)?.intValue ?? Int((Float(ph) * scale).rounded())
        outputWidth = dstW - 2 * crop.x; outputHeight = dstH - 2 * crop.y
        sourceFormat = (src[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        sourcePool = try makePool(attributes: src, width: pw, height: ph); destinationPool = try makePool(attributes: dst, width: dstW, height: dstH)
        try processor.startSession(configuration: config)
    }

    deinit { end() }
    static func padding(width: Int, height: Int, scale: Float) -> (x: Int, y: Int) {
        let p = mlEdgePad
        guard (Float(p) * scale).rounded() == Float(p) * scale, Int(Float(p) * scale) % 2 == 0 else { return (0, 0) }
        for (x, y) in [(p, p), (0, p), (p, 0)] where width > 2 * x && height > 2 * y && FrameUpscaler.mlScaleFactors(width + 2 * x, height + 2 * y).contains(scale) { return (x, y) }
        return (0, 0)
    }

    func end() {
        guard !ended else { return }; ended = true
        let p = UncheckedSendable(processor); DispatchQueue.global(qos: .utility).async { p.value.endSession() }
    }

    func process(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, frameIndex: Int64, timeout: Double,
                 submit: FrameUpscaler.MLSubmit?, times: inout FrameUpscaler.StageTimes) throws -> CVPixelBuffer {
        let box = SyncBox<(Result<UncheckedSendable<CVPixelBuffer>, Error>, FrameUpscaler.StageTimes)>()
        start(original, picture: picture, frameIndex: frameIndex, timeout: timeout, submit: submit, times: times, inlineDone: true) { box.put(($0, $1)) }
        let (result, outTimes) = box.take(); times = outTimes; return try result.get().value
    }

    func start(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, frameIndex: Int64, timeout: Double,
               submit: FrameUpscaler.MLSubmit?, times: FrameUpscaler.StageTimes, inlineDone: Bool = false,
               done: @escaping @Sendable (Result<UncheckedSendable<CVPixelBuffer>, Error>, FrameUpscaler.StageTimes) -> Void) {
        guard passGate.wait(timeout: .now() + timeout) == .success else { done(.failure(MLTimeout(seconds: timeout, outstanding: abandoned.count)), times); return }
        let whole = picture.x == 0 && picture.y == 0 && picture.width == CVPixelBufferGetWidth(original) && picture.height == CVPixelBufferGetHeight(original)
        let direct = !copiesInput && pad == (0, 0) && whole && CVPixelBufferGetPixelFormatType(original) == sourceFormat && CVPixelBufferGetIOSurface(original) != nil
        launch(UncheckedSendable(original), picture: picture, direct: direct, frameIndex: frameIndex, timeout: timeout, submit: submit, times: times, inlineDone: inlineDone, done: done)
    }

    private func launch(_ original: UncheckedSendable<CVPixelBuffer>, picture: FrameUpscaler.PictureRegion, direct: Bool, frameIndex: Int64,
                        timeout: Double, submit: FrameUpscaler.MLSubmit?, times: FrameUpscaler.StageTimes, inlineDone: Bool,
                        done: @escaping @Sendable (Result<UncheckedSendable<CVPixelBuffer>, Error>, FrameUpscaler.StageTimes) -> Void) {
        var times = times; let source: CVPixelBuffer, destination: CVPixelBuffer, params: VTLowLatencySuperResolutionScalerParameters
        do {
            if direct { source = original.value } else {
                let t0 = DispatchTime.now().uptimeNanoseconds; source = try pooledBuffer(sourcePool)
                try gpu.mirrorPad(from: original.value, picture: picture, pad: pad, to: source, kernels: kernels); times.copy += MetalFrameIO.elapsedMs(since: t0)
            }
            destination = try pooledBuffer(destinationPool); let pts = CMTime(value: frameIndex, timescale: 600)
            guard let sf = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: pts),
                  let df = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: pts) else { throw MetalStageError("VTFrameProcessorFrame refused a buffer") }
            params = VTLowLatencySuperResolutionScalerParameters(sourceFrame: sf, destinationFrame: df)
        } catch { passGate.signal(); done(.failure(error), times); return }
        let launchTimes = times, pass = AsyncPass(source: source, destination: destination)
        let retrySubmit = UncheckedSendable(submit), abandoned = self.abandoned, gate = passGate, t0 = DispatchTime.now().uptimeNanoseconds
        // Disarmable kernel timer: cancelled on VT callback so normal frames cause zero wakeups and release buffers immediately.
        // A retry can block the finish queue while another pass needs its permit back.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        let timerBox = UncheckedSendable(timer)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            timerBox.value.cancel()
            guard pass.timeOut({ abandoned.insert($0, $1) }) else { return }
            gate.signal(); done(.failure(MLTimeout(seconds: timeout, outstanding: abandoned.count)), launchTimes)
        }
        timer.resume()
        let callback: @Sendable (Error?) -> Void = { [self] error in
            timerBox.value.cancel()
            let (first, dst, abandonedID) = pass.finish()
            guard first else { if let abandonedID { abandoned.remove(abandonedID) }; return }
            let dstBox = dst.map(UncheckedSendable.init)
            let deliver: @Sendable () -> Void = { [self] in
                var times = launchTimes; times.ml += MetalFrameIO.elapsedMs(since: t0)
                if let error {
                    if direct, !EncodedGPUWork.isBackgroundRefusal(error) {
                        copiesInput = true
                        EngineLog.emitLazy("[Upscale] ML scaler refused the decoder buffer (\(error)), copying input from now on", category: .swPlayback)
                        launch(original, picture: picture, direct: false, frameIndex: frameIndex, timeout: timeout, submit: retrySubmit.value, times: times, inlineDone: inlineDone, done: done); return
                    }
                    gate.signal(); done(.failure(EncodedGPUWork.isBackgroundRefusal(error) ? error : MLPassFailure(underlying: error)), times); return
                }
                guard let dstBox else { gate.signal(); done(.failure(MetalStageError("missing ML destination")), times); return }
                done(.success(dstBox), times); gate.signal()
            }
            if inlineDone { deliver() } else { Self.finishQueue.async(execute: deliver) }
        }
        if let submit { submit(params) { callback($0) } } else { processor.process(parameters: params) { _, error in callback(error) } }
    }
}

/// Mirrored source margin per side (VT rings at edges if unpadded; measured up to 147 codes at 1.5x).
let mlEdgePad = 16
/// Outer bilinear band in output luma samples (4 in chroma) eliminating DVD dark-edge overshoot (AE#846).
let mlEdgeBand = 8

private final class AsyncPass: @unchecked Sendable {
    private let lock = NSLock(); private var state = 0, buffers: (CVPixelBuffer, CVPixelBuffer)?, abandonedID: Int?
    init(source: CVPixelBuffer, destination: CVPixelBuffer) { buffers = (source, destination) }
    func finish() -> (first: Bool, destination: CVPixelBuffer?, abandonedID: Int?) {
        lock.withLock { guard state == 0 else { return (false, nil, abandonedID) }; state = 1; let d = buffers?.1; buffers = nil; return (true, d, nil) }
    }
    func timeOut(_ abandon: (CVPixelBuffer, CVPixelBuffer) -> Int) -> Bool {
        lock.withLock { guard state == 0, let b = buffers else { return false }; state = 2; buffers = nil; abandonedID = abandon(b.0, b.1); return true }
    }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class AbandonedPasses: @unchecked Sendable {
    private let lock = NSLock(); private var nextID = 0, buffers: [Int: (CVPixelBuffer, CVPixelBuffer)] = [:]
    var count: Int { lock.withLock { buffers.count } }
    func insert(_ s: CVPixelBuffer, _ d: CVPixelBuffer) -> Int { lock.withLock { nextID += 1; buffers[nextID] = (s, d); return nextID } }
    func remove(_ id: Int) { lock.withLock { buffers[id] = nil } }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private struct MLPassFailure: Error, CustomStringConvertible { let underlying: Error; var description: String { "ML pass failed: \(underlying)" } }
private struct MLTimeout: Error, CustomStringConvertible { let seconds: Double, outstanding: Int; var description: String { String(format: "ML pass did not complete within %.0f ms", seconds * 1000) } }

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class UpscaleBenchmarkStage {
    let plan: UpscalePlan
    private let stage: Stage
    private var frameIndex: Int64 = 0
    init(plan: UpscalePlan, restores: Bool = true) throws {
        guard let gpu = GPU() else { throw MetalStageError("no Metal device or upscale kernels") }
        stage = try Stage(plan: plan, gpu: gpu, restores: restores); self.plan = stage.plan
    }
    func process(_ frame: CVPixelBuffer, mlTimeout: Double = 1) throws -> FrameUpscaler.StageTimes {
        frameIndex += 1; var times = FrameUpscaler.StageTimes()
        _ = try stage.process(frame, picture: FrameUpscaler.pictureRegion(of: frame), frameIndex: frameIndex, mlTimeout: mlTimeout, submit: nil, times: &times)
        return times
    }
}
#endif
