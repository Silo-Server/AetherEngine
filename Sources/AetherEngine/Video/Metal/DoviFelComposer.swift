// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation
import Metal
import CoreVideo
import CoreMedia
import Dovi
import os

/// Hardware-accelerated Metal compute engine for Dolby Vision Profile 7 Full Enhancement Layer (FEL).
final class DoviFelComposer: @unchecked Sendable {

    private static let signpostLog = OSLog(subsystem: EngineLog.subsystem, category: "dovi.compose")
    private let device: MTLDevice, commandQueue: MTLCommandQueue, inPlaceReadWrite: Bool, io: MetalFrameIO
    private var pipelines: SharedPipelines?

    private var pixelBufferPool: CVPixelBufferPool?, poolWidth = 0, poolHeight = 0
    private var poolFormat: DoviFelChromaFormat = .yuv420, poolBuffers: [WeakPoolBuffer] = []
    private var poolBufferHighWaterMark = 0, tornDown = false
    private let lock = NSLock()

    private var inPlaceEnabled = ProcessInfo.processInfo.environment["AETHER_FEL_INPLACE"] != "0"
    private var inPlaceInFlight = Set<ObjectIdentifier>(), inPlaceComposedCount = 0, inPlaceLostCount = 0
    private var chromaFormatStorage = DoviFelChromaFormat.fromEnvironment

    private final class WeakPoolBuffer {
        weak var value: CVPixelBuffer?
        init(_ value: CVPixelBuffer) { self.value = value }
    }

    private let paramBuffers: [MTLBuffer], lumaLutBuffers: [MTLBuffer], nlqLutBuffers: [MTLBuffer], mmrTableBuffers: [MTLBuffer]
    private var freeParamSlotIndices: [Int]

    // Per-scene LUT/MMR cache: RPU curves stay constant for 100-300 frames per scene,
    // so steady-state frames hit the slot tag with zero recompute, zero memcpy, and zero heap allocs.
    private struct LumaLutKey: Equatable, Sendable { let blMax: UInt32; let polyY: DoviPolynomialParams }
    private struct NlqLutKey: Equatable, Sendable { let y: DoviNlqParams, cb: DoviNlqParams, cr: DoviNlqParams }
    private struct MmrTableKey: Equatable, Sendable { let y: DoviMmrParams, cb: DoviMmrParams, cr: DoviMmrParams }
    private struct TableCache: Sendable {
        var lumaKey: LumaLutKey?, luma = [Float](repeating: 0, count: 1024), slotLuma: [LumaLutKey?]
        var nlqKey: NlqLutKey?, nlq = [Int32](repeating: 0, count: 3 * 1024), slotNlq: [NlqLutKey?]
        var mmrKey: MmrTableKey?, mmr = [Float](repeating: 0, count: DoviFelComposer.mmrTableCount), slotMmr: [MmrTableKey?]
        init(slots: Int) {
            slotLuma = .init(repeating: nil, count: slots)
            slotNlq = .init(repeating: nil, count: slots)
            slotMmr = .init(repeating: nil, count: slots)
        }
    }
    private let tableCache = OSAllocatedUnfairLock(initialState: TableCache(slots: DoviFelComposer.maxFramesInFlight))

    var allocatedPoolBuffers: Int { lock.withLock { poolBufferHighWaterMark } }
    static let layoutProbeSlots = 36 + 3 * 20
    private static let maxCoefLog2Denom = 23

    private static let loggedNonZeroDeadzone = OSAllocatedUnfairLock(initialState: false)
    private static let onceLines = OSAllocatedUnfairLock(initialState: Set<String>())
    private static func logOnce(_ line: String, category: EngineLog.Category = .swPlayback) {
        if onceLines.withLock({ $0.count < 64 && $0.insert(line).inserted }) { EngineLog.emitLazy(line, category: category) }
    }

    private static let parseCountKey = "DoviFelComposer.parseRpuCount"
    private static var _parseRpuCount: Int {
        get { Thread.current.threadDictionary[parseCountKey] as? Int ?? 0 }
        set { Thread.current.threadDictionary[parseCountKey] = newValue }
    }
    static var parseRpuCountForTesting: Int { _parseRpuCount }
    static func resetParseRpuCountForTesting() { _parseRpuCount = 0 }

    enum ComposerError: Error, Sendable { case missingKernelFunction }

    /// Process-shared compute pipelines compiled once per device (4:2:0 eager; 4:2:2, 4:4:4 and layout probe lazy).
    final class SharedPipelines: @unchecked Sendable {
        let lumaPipeline: MTLComputePipelineState, chromaPipeline: MTLComputePipelineState
        let lumaInPlacePipeline: MTLComputePipelineState?, chromaInPlacePipeline: MTLComputePipelineState?
        var hasInPlacePipelines: Bool { lumaInPlacePipeline != nil && chromaInPlacePipeline != nil }

        private enum LazySlot { case ready(MTLComputePipelineState), failed }
        private let device: MTLDevice, library: MTLLibrary, allowExtraLibraryFallback: Bool
        private let lazyLock = NSLock()
        private var extraLibrary: MTLLibrary?, extraLibraryAttempted = false
        private var lazyPipelines: [String: LazySlot] = [:]

        var chroma422Pipeline: MTLComputePipelineState { lazyPipeline("dovi_compose_chroma_422")! }
        var chroma444Pipeline: MTLComputePipelineState { lazyPipeline("dovi_compose_chroma_444")! }
        var layoutProbePipeline: MTLComputePipelineState? { lazyPipeline("dovi_layout_probe") }

        private init(device: MTLDevice, library: MTLLibrary, allowExtraLibraryFallback: Bool,
                     luma: MTLComputePipelineState, chroma: MTLComputePipelineState,
                     lumaInPlace: MTLComputePipelineState?, chromaInPlace: MTLComputePipelineState?) {
            self.device = device; self.library = library; self.allowExtraLibraryFallback = allowExtraLibraryFallback
            self.lumaPipeline = luma; self.chromaPipeline = chroma
            self.lumaInPlacePipeline = lumaInPlace; self.chromaInPlacePipeline = chromaInPlace
        }

        private func lazyPipeline(_ name: String) -> MTLComputePipelineState? {
            lazyLock.withLock {
                if let slot = lazyPipelines[name] { if case .ready(let p) = slot { return p }; return nil }
                var fn = library.makeFunction(name: name)
                if fn == nil, allowExtraLibraryFallback {
                    if !extraLibraryAttempted {
                        extraLibraryAttempted = true
                        extraLibrary = try? device.makeLibrary(source: DoviShaderSource.poolSource, options: nil)
                    }
                    fn = extraLibrary?.makeFunction(name: name)
                }
                if let fn, let p = try? device.makeComputePipelineState(function: fn) {
                    lazyPipelines[name] = .ready(p); return p
                }
                lazyPipelines[name] = .failed; return nil
            }
        }

        func tryPipeline(for format: DoviFelChromaFormat) -> MTLComputePipelineState? {
            switch format {
            case .yuv420: return chromaPipeline
            case .yuv422: return lazyPipeline("dovi_compose_chroma_422")
            case .yuv444: return lazyPipeline("dovi_compose_chroma_444")
            }
        }

        func pipeline(for format: DoviFelChromaFormat) -> MTLComputePipelineState { tryPipeline(for: format)! }

        typealias Cache = MetalPipelineCache<SharedPipelines>
        private static let shared = Cache(failureRetryInterval: nil)

        static func getOrCreate(device: MTLDevice) throws -> SharedPipelines {
            try shared.resolve(device: device) {
                do {
                    let inPlace = DoviFelComposer.supportsInPlaceReadWrite(device.readWriteTextureSupport)
                    return try compile(device: device, source: DoviShaderSource.coreSource(includingInPlace: inPlace),
                                       inPlace: inPlace, allowExtraLibraryFallback: true)
                } catch {
                    EngineLog.emitLazy("[DoviFelComposer] Metal shader compilation error: \(error)", category: .swPlayback)
                    throw error
                }
            }
        }

        static func compile(device: MTLDevice, source: String, inPlace: Bool = true) throws -> SharedPipelines {
            try compile(device: device, source: source, inPlace: inPlace, allowExtraLibraryFallback: false)
        }

        private static func compile(device: MTLDevice, source: String, inPlace: Bool,
                                    allowExtraLibraryFallback: Bool) throws -> SharedPipelines {
            let library = try device.makeLibrary(source: source, options: nil)
            guard let lumaFn = library.makeFunction(name: "dovi_compose_luma"),
                  let chromaFn = library.makeFunction(name: "dovi_compose_chroma") else {
                throw ComposerError.missingKernelFunction
            }
            let luma = try device.makeComputePipelineState(function: lumaFn)
            let chroma = try device.makeComputePipelineState(function: chromaFn)
            var lumaInPlace: MTLComputePipelineState?, chromaInPlace: MTLComputePipelineState?
            if inPlace {
                do {
                    guard let lf = library.makeFunction(name: "dovi_compose_luma_in_place"),
                          let cf = library.makeFunction(name: "dovi_compose_chroma_in_place") else {
                        throw ComposerError.missingKernelFunction
                    }
                    lumaInPlace = try device.makeComputePipelineState(function: lf)
                    chromaInPlace = try device.makeComputePipelineState(function: cf)
                } catch {
                    lumaInPlace = nil; chromaInPlace = nil
                    DoviFelComposer.logOnce("[DoviFelComposer] in-place pipelines did not build (\(error)); frames compose through the output pool")
                }
            }
            return SharedPipelines(device: device, library: library, allowExtraLibraryFallback: allowExtraLibraryFallback,
                                   luma: luma, chroma: chroma, lumaInPlace: lumaInPlace, chromaInPlace: chromaInPlace)
        }

        #if DEBUG
        static func resetCacheForTesting() { shared.removeAll() }
        #endif
    }

    private func ensurePipelines() -> SharedPipelines? {
        lock.withLock {
            if let pipelines { return pipelines }
            guard let p = try? SharedPipelines.getOrCreate(device: device) else { return nil }
            self.pipelines = p; return p
        }
    }

    private let chroma444ThreadLimitForLog = OSAllocatedUnfairLock<Int?>(initialState: nil)
    let forcedChroma444ThreadLimit = OSAllocatedUnfairLock<Int?>(initialState: nil)

    static func chroma444Refusal(threadLimit limit: Int) -> String? {
        let needed = chroma444Threadgroup.width * chroma444Threadgroup.height
        return limit < needed
            ? "4:4:4 kernel needs \(needed) threads per threadgroup but its pipeline allows \(limit); refusing to compose 4:4:4"
            : nil
    }

    static func gpuTimeLine(mean: Double, frames: Int, chroma444ThreadLimit: Int?) -> String {
        var line = String(format: "[DoviFelComposer] gpu %.1fms/frame over %d frames", mean, frames)
        if let chroma444ThreadLimit { line += ", 4:4:4 pipeline allows \(chroma444ThreadLimit) threads per threadgroup" }
        return line
    }

    static func prewarmPipelines() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        let start = CFAbsoluteTimeGetCurrent()
        guard (try? SharedPipelines.getOrCreate(device: device)) != nil else { return false }
        EngineLog.emitLazy(String(format: "[DoviFelComposer] pipelines ready after %.1f ms (prewarm)",
                              (CFAbsoluteTimeGetCurrent() - start) * 1000), category: .swPlayback, level: .verbose)
        return true
    }

    #if DEBUG
    var lumaPipelineForTesting: MTLComputePipelineState? { ensurePipelines()?.lumaPipeline }
    var chromaPipelineForTesting: MTLComputePipelineState? { ensurePipelines()?.chromaPipeline }
    #endif

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(), let queue = dev.makeCommandQueue(),
              let io = MetalFrameIO(device: dev) else { return nil }
        self.device = dev; self.commandQueue = queue
        self.inPlaceReadWrite = Self.supportsInPlaceReadWrite(dev.readWriteTextureSupport); self.io = io

        var pBufs: [MTLBuffer] = [], lBufs: [MTLBuffer] = [], nBufs: [MTLBuffer] = [], mBufs: [MTLBuffer] = []
        for _ in 0..<Self.maxFramesInFlight {
            guard let p = dev.makeBuffer(length: DoviMetalParams.serializedSize, options: .storageModeShared),
                  let l = dev.makeBuffer(length: 1024 * MemoryLayout<Float>.stride, options: .storageModeShared),
                  let n = dev.makeBuffer(length: 3 * 1024 * MemoryLayout<Int32>.stride, options: .storageModeShared),
                  let m = dev.makeBuffer(length: Self.mmrTableCount * MemoryLayout<Float>.stride, options: .storageModeShared) else { return nil }
            pBufs.append(p); lBufs.append(l); nBufs.append(n); mBufs.append(m)
        }
        paramBuffers = pBufs; lumaLutBuffers = lBufs; nlqLutBuffers = nBufs; mmrTableBuffers = mBufs
        freeParamSlotIndices = Array(0..<Self.maxFramesInFlight)
        Self.logOnce(Self.inPlaceStatusLine(tier: dev.readWriteTextureSupport, switchedOn: inPlaceEnabled))
    }

    // MARK: - Pixel Buffer Pool

    private func ensurePool(width: Int, height: Int, format: DoviFelChromaFormat) -> CVPixelBufferPool? {
        lock.withLock {
            guard !tornDown else { return nil }
            if let pool = pixelBufferPool, poolWidth == width, poolHeight == height, poolFormat == format { return pool }
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 4, kCVPixelBufferPoolMaximumBufferAgeKey: 1.0,
                kCVPixelBufferPoolAllocationThresholdKey: DoviFelComposer.outputPoolAllocationThreshold,
            ]
            let pbAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: format.pixelFormat, kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &newPool) == kCVReturnSuccess,
                  let pool = newPool else { return nil }
            pixelBufferPool = pool; poolWidth = width; poolHeight = height; poolFormat = format
            poolBuffers.removeAll(); poolBufferHighWaterMark = 0
            return pool
        }
    }

    private func recordPoolBuffer(_ buffer: CVPixelBuffer, pool: CVPixelBufferPool) {
        lock.withLock {
            guard pool === pixelBufferPool else { return }
            poolBuffers.removeAll { $0.value == nil }
            if !poolBuffers.contains(where: { $0.value === buffer }) { poolBuffers.append(WeakPoolBuffer(buffer)) }
            poolBufferHighWaterMark = max(poolBufferHighWaterMark, poolBuffers.count)
        }
    }

    #if DEBUG
    func ensurePoolForTesting(width: Int, height: Int, format: DoviFelChromaFormat = .yuv420) -> CVPixelBufferPool? {
        ensurePool(width: width, height: height, format: format)
    }

    func createOutputBufferForTesting(pool: CVPixelBufferPool, reserve: Bool = false) -> (status: CVReturn, buffer: CVPixelBuffer?) {
        var buf: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault, pool, reserve ? Self.poolReserveAuxAttributes : Self.poolAuxAttributes, &buf)
        if status == kCVReturnSuccess, let buf { recordPoolBuffer(buf, pool: pool) }
        return (status, buf)
    }
    #endif

    // MARK: - Frame Composition

    func compose(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer,
                 params: DoviMetalParams, frameIndex: UInt32 = 0) -> CVPixelBuffer? {
        acquireSlot(); defer { releaseInFlightSlot() }
        guard let work = encodeCompose(baseBuffer: baseBuffer, enhancementBuffer: enhancementBuffer,
                                       params: params, frameIndex: frameIndex) else { return nil }
        defer { returnParamSlot(work.paramSlot) }
        work.commandBuffer.commit()
        work.commandBuffer.waitUntilCompleted()
        #if DEBUG
        let gpuSeconds = work.commandBuffer.gpuEndTime - work.commandBuffer.gpuStartTime
        lastGpuSecondsStorage.withLock { $0 = gpuSeconds }
        #endif
        if let failure = Self.commandBufferFailure(work.commandBuffer, forced: forcedCommandBufferFailure.withLock { $0 }) {
            Self.logOnce("[DoviFelComposer] Command buffer error: \(failure)"); return nil
        }
        withExtendedLifetime(work.textures) {}
        return work.destination
    }

    #if DEBUG
    private let lastGpuSecondsStorage = OSAllocatedUnfairLock(initialState: 0.0)
    var lastGpuSecondsForTesting: Double { lastGpuSecondsStorage.withLock { $0 } }
    #endif

    let forcedCommandBufferFailure = OSAllocatedUnfairLock(initialState: false)
    private static func commandBufferFailure(_ cb: MTLCommandBuffer, forced: Bool) -> String? {
        forced ? "forced failure (test)" : cb.error?.localizedDescription
    }

    func composeAsync(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer, params: DoviMetalParams,
                      frameIndex: UInt32 = 0, completion: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        acquireSlot()
        composeAsyncWithAcquiredSlot(baseBuffer: baseBuffer, enhancementBuffer: enhancementBuffer,
                                     params: params, frameIndex: frameIndex, completion: completion)
    }

    func acquireSlot() { _ = acquireSlot(timeout: .distantFuture) }
    func acquireSlot(timeout: DispatchTime) -> Bool {
        guard inFlight.wait(timeout: timeout) == .success else { return false }
        slotLock.withLock { activeSlotsInUse += 1; peakSlotsInUse = max(peakSlotsInUse, activeSlotsInUse) }
        return true
    }
    func releaseSlot() { releaseInFlightSlot() }
    private func releaseInFlightSlot() {
        slotLock.withLock { if activeSlotsInUse > 0 { activeSlotsInUse -= 1 } }
        inFlight.signal()
    }
    func takePeakSlotsInUse() -> Int {
        slotLock.withLock { defer { peakSlotsInUse = activeSlotsInUse }; return peakSlotsInUse }
    }
    private func takeParamSlot() -> Int? { slotLock.withLock { freeParamSlotIndices.isEmpty ? nil : freeParamSlotIndices.removeLast() } }
    private func returnParamSlot(_ slot: Int) { slotLock.withLock { freeParamSlotIndices.append(slot) } }

    func composeAsyncWithAcquiredSlot(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer,
                                      params: DoviMetalParams, frameIndex: UInt32 = 0,
                                      completion: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        startComposeAsync(baseBuffer: baseBuffer, enhancementBuffer: enhancementBuffer, params: params,
                          frameIndex: frameIndex, inPlace: false) { buffer, _ in completion(buffer) }
    }

    private func startComposeAsync(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer,
                                   params: DoviMetalParams, frameIndex: UInt32, inPlace: Bool,
                                   finish completion: @escaping @Sendable (CVPixelBuffer?, _ corrupt: Bool) -> Void) {
        let signpostID = OSSignpostID(log: Self.signpostLog)
        os_signpost(.begin, log: Self.signpostLog, name: "Compose", signpostID: signpostID, "frame=%{public}u", frameIndex)
        guard let work = encodeCompose(baseBuffer: baseBuffer, enhancementBuffer: enhancementBuffer,
                                       params: params, frameIndex: frameIndex, inPlace: inPlace) else {
            os_signpost(.end, log: Self.signpostLog, name: "Compose", signpostID: signpostID, "encode-failed")
            if inPlace { endInPlace(baseBuffer, composed: false, started: false) }
            releaseInFlightSlot(); completion(nil, false); return
        }
        let frame = ComposedFrame(destination: work.destination, source: baseBuffer,
                                  enhancement: enhancementBuffer, textures: work.textures)
        let deliveryQueue = self.deliveryQueue, paramSlot = work.paramSlot
        let inFlightSemaphore = self.inFlight, forcedFailure = self.forcedCommandBufferFailure
        work.commandBuffer.addCompletedHandler { [weak self] cb in
            os_signpost(.event, log: Self.signpostLog, name: "Compose", signpostID: signpostID, "metal-completion-fired")
            if let s = self { s.returnParamSlot(paramSlot); s.releaseInFlightSlot() } else { inFlightSemaphore.signal() }
            let errorDescription = Self.commandBufferFailure(cb, forced: forcedFailure.withLock { $0 })
            let gpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000
            let composer = self
            deliveryQueue.async {
                if let errorDescription { Self.logOnce("[DoviFelComposer] Command buffer error: \(errorDescription)") }
                composer?.recordGPUTime(ms: gpuMs)
                os_signpost(.end, log: Self.signpostLog, name: "Compose", signpostID: signpostID)
                if inPlace { composer?.endInPlace(frame.destination, composed: errorDescription == nil, started: true) }
                completion(errorDescription == nil ? frame.destination : nil, errorDescription != nil && inPlace)
                frame.release()
            }
        }
        work.commandBuffer.commit()
    }

    static let maxFramesInFlight = 2
    private static let residualSwitch = OSAllocatedUnfairLock(initialState: true)
    static var residualEnabled: Bool {
        get { residualSwitch.withLock { $0 } }
        set { residualSwitch.withLock { $0 = newValue } }
    }
    static let outputPoolAllocationThreshold = SampleBufferRenderer.felVideoLookaheadFrames + 2 + maxFramesInFlight + 1
    nonisolated(unsafe) private static let poolAuxAttributes: CFDictionary = [
        kCVPixelBufferPoolAllocationThresholdKey: outputPoolAllocationThreshold
    ] as CFDictionary
    static let outputPoolReserve = 3
    static let outputPoolAttempts = 10
    static let outputPoolRetryInterval: TimeInterval = 0.004
    nonisolated(unsafe) private static let poolReserveAuxAttributes: CFDictionary = [
        kCVPixelBufferPoolAllocationThresholdKey: outputPoolAllocationThreshold + outputPoolReserve
    ] as CFDictionary

    private let inFlight = DispatchSemaphore(value: DoviFelComposer.maxFramesInFlight)
    private let slotLock = NSLock()
    private var activeSlotsInUse = 0, peakSlotsInUse = 0
    private let deliveryQueue = DispatchQueue(label: "de.superuser404.dovi.compose-delivery", qos: .userInteractive)

    private final class ComposedFrame: @unchecked Sendable {
        let destination: CVPixelBuffer
        private var source_: CVPixelBuffer?, enhancement_: CVPixelBuffer?, textures_: MetalTextureLease?
        init(destination: CVPixelBuffer, source: CVPixelBuffer, enhancement: CVPixelBuffer, textures: MetalTextureLease) {
            self.destination = destination; self.source_ = source; self.enhancement_ = enhancement; self.textures_ = textures
        }
        func release() { source_ = nil; enhancement_ = nil; textures_ = nil }
    }

    private struct EncodedFrame {
        let commandBuffer: MTLCommandBuffer, destination: CVPixelBuffer, textures: MetalTextureLease, paramSlot: Int
    }

    private func encodeCompose(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer,
                               params: DoviMetalParams, frameIndex: UInt32, inPlace: Bool = false) -> EncodedFrame? {
        let blW = CVPixelBufferGetWidth(baseBuffer), blH = CVPixelBufferGetHeight(baseBuffer)
        let elW = CVPixelBufferGetWidth(enhancementBuffer), elH = CVPixelBufferGetHeight(enhancementBuffer)
        guard blW > 0, blH > 0, elW > 0, elH > 0 else { return nil }
        let blCW = (blW + 1) / 2, blCH = (blH + 1) / 2, elCW = (elW + 1) / 2, elCH = (elH + 1) / 2
        let format = chromaFormat
        if inPlace, format != .yuv420 { return nil }
        let (outCW, outCH) = format.chromaSize(width: blW, height: blH)

        if format == .yuv444 {
            guard let pipelines = ensurePipelines(), let p444 = pipelines.tryPipeline(for: .yuv444) else { return nil }
            let limit = forcedChroma444ThreadLimit.withLock { $0 } ?? p444.maxTotalThreadsPerThreadgroup
            chroma444ThreadLimitForLog.withLock { $0 = limit }
            if let refusal = Self.chroma444Refusal(threadLimit: limit) { Self.logOnce("[DoviFelComposer] \(refusal)"); return nil }
        }

        var serialized = params
        serialized.blWidth = UInt32(blW); serialized.blHeight = UInt32(blH)
        serialized.elWidth = UInt32(elW); serialized.elHeight = UInt32(elH); serialized.frameIndex = frameIndex
        serialized.polyY.clampToCapacity(); serialized.polyCb.clampToCapacity(); serialized.polyCr.clampToCapacity()
        if inPlace, serialized.flags.contains(.lumaMmr) { return nil }

        let dst: CVPixelBuffer
        if inPlace {
            guard !isTornDown else { return nil }
            dst = baseBuffer
        } else {
            guard let pool = ensurePool(width: blW, height: blH, format: format), let rented = rentOutputBuffer(from: pool) else { return nil }
            dst = rented; CVBufferPropagateAttachments(baseBuffer, dst)
        }

        let lease = io.lease()
        guard let blYTex = io.texture(baseBuffer, plane: 0, format: .r16Uint, width: blW, height: blH, in: lease),
              let elYTex = io.texture(enhancementBuffer, plane: 0, format: .r16Uint, width: elW, height: elH, in: lease),
              let elUvTex = io.texture(enhancementBuffer, plane: 1, format: .rg16Uint, width: elCW, height: elCH, in: lease) else { return nil }

        // In-place binds base chroma once as packed r32Uint (no redundant rg16Uint since luma in-place skips bl_uv_tex).
        let chromaBlUvTex: MTLTexture
        var poolTex: (blUv: MTLTexture, outY: MTLTexture, outUv: MTLTexture)?
        if inPlace {
            guard let packed = io.texture(baseBuffer, plane: 1, format: .r32Uint, width: blCW, height: blCH, in: lease) else { return nil }
            chromaBlUvTex = packed
        } else {
            guard let blUv = io.texture(baseBuffer, plane: 1, format: .rg16Uint, width: blCW, height: blCH, in: lease),
                  let outY = io.texture(dst, plane: 0, format: .r16Uint, width: blW, height: blH, in: lease),
                  let outUv = io.texture(dst, plane: 1, format: .rg16Uint, width: outCW, height: outCH, in: lease) else { return nil }
            chromaBlUvTex = blUv; poolTex = (blUv, outY, outUv)
        }

        guard let pipelines = ensurePipelines() else { return nil }
        let lumaKernel: MTLComputePipelineState, chromaKernel: MTLComputePipelineState
        if inPlace {
            guard let lp = pipelines.lumaInPlacePipeline, let cp = pipelines.chromaInPlacePipeline else { return nil }
            lumaKernel = lp; chromaKernel = cp
        } else {
            guard let cp = pipelines.tryPipeline(for: format) else { return nil }
            lumaKernel = pipelines.lumaPipeline; chromaKernel = cp
        }

        guard let slot = takeParamSlot() else { return nil }
        if !Self.residualEnabled { serialized.flags.insert(.disableResidual) }
        serialized.serialize(into: UnsafeMutableRawBufferPointer(start: paramBuffers[slot].contents(), count: DoviMetalParams.serializedSize))
        uploadTables(slot: slot, params: serialized)

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder(dispatchType: inPlace ? .serial : .concurrent) else {
            returnParamSlot(slot); return nil
        }

        func encodeLuma() {
            encoder.setComputePipelineState(lumaKernel)
            encoder.setTexture(blYTex, index: 0)
            if let pool = poolTex {
                encoder.setTexture(pool.blUv, index: 1); encoder.setTexture(elYTex, index: 2); encoder.setTexture(pool.outY, index: 3)
                encoder.setBuffer(mmrTableBuffers[slot], offset: 0, index: 3)
            } else {
                encoder.setTexture(elYTex, index: 1)
            }
            encoder.setBuffer(paramBuffers[slot], offset: 0, index: 0)
            encoder.setBuffer(lumaLutBuffers[slot], offset: 0, index: 1)
            encoder.setBuffer(nlqLutBuffers[slot], offset: 0, index: 2)
            io.dispatch(encoder, grid: (blW, blH), threadgroup: threadgroupSize(for: lumaKernel))
        }
        func encodeChroma() {
            encoder.setComputePipelineState(chromaKernel)
            encoder.setTexture(blYTex, index: 0); encoder.setTexture(chromaBlUvTex, index: 1); encoder.setTexture(elUvTex, index: 2)
            if let pool = poolTex { encoder.setTexture(pool.outUv, index: 3) }
            encoder.setBuffer(paramBuffers[slot], offset: 0, index: 0)
            encoder.setBuffer(nlqLutBuffers[slot], offset: 0, index: 2)
            encoder.setBuffer(mmrTableBuffers[slot], offset: 0, index: 3)
            io.dispatch(encoder, grid: (outCW, outCH),
                        threadgroup: format == .yuv444 ? Self.chroma444Threadgroup : threadgroupSize(for: chromaKernel))
        }

        if inPlace { encodeChroma(); encoder.memoryBarrier(scope: .textures); encodeLuma() }
        else { encodeLuma(); encodeChroma() }
        encoder.endEncoding()
        if inPlace { Self.removeNonPropagatingAttachments(from: dst) }
        return EncodedFrame(commandBuffer: commandBuffer, destination: dst, textures: lease, paramSlot: slot)
    }

    private func uploadTables(slot: Int, params: DoviMetalParams) {
        let lumaKey = LumaLutKey(blMax: params.blMax, polyY: params.polyY)
        let nlqKey = params.flags.contains(.disableResidual) ? nil : NlqLutKey(y: params.nlqY, cb: params.nlqCb, cr: params.nlqCr)
        let mmrKey = MmrTableKey(y: params.mmrY, cb: params.mmrCb, cr: params.mmrCr)
        func sync<K: Equatable, T>(_ key: K, slotKeys: inout [K?], cachedKey: inout K?,
                                   storage: inout [T], buf: MTLBuffer, fill: (UnsafeMutablePointer<T>) -> Void) {
            guard slotKeys[slot] != key else { return }
            if cachedKey != key { storage.withUnsafeMutableBufferPointer { fill($0.baseAddress!) }; cachedKey = key }
            storage.withUnsafeBytes { buf.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            slotKeys[slot] = key
        }
        tableCache.withLockUnchecked { c in
            if !params.flags.contains(.lumaMmr) {
                sync(lumaKey, slotKeys: &c.slotLuma, cachedKey: &c.lumaKey, storage: &c.luma, buf: lumaLutBuffers[slot]) {
                    Self.populateLumaLut(into: $0, params: params)
                }
            }
            if let nlqKey {
                sync(nlqKey, slotKeys: &c.slotNlq, cachedKey: &c.nlqKey, storage: &c.nlq, buf: nlqLutBuffers[slot]) {
                    Self.populateNlqLut(into: $0, params: params)
                }
            }
            sync(mmrKey, slotKeys: &c.slotMmr, cachedKey: &c.mmrKey, storage: &c.mmr, buf: mmrTableBuffers[slot]) {
                Self.populateMmrTable(into: $0, params: params)
            }
        }
    }

    private func rentOutputBuffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var outBuffer: CVPixelBuffer?, poolStatus = kCVReturnError
        for attempt in 0..<Self.outputPoolAttempts {
            for aux in [Self.poolAuxAttributes, Self.poolReserveAuxAttributes] {
                poolStatus = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &outBuffer)
                if poolStatus != kCVReturnWouldExceedAllocationThreshold { break }
            }
            if poolStatus != kCVReturnWouldExceedAllocationThreshold { break }
            if attempt < Self.outputPoolAttempts - 1 { Thread.sleep(forTimeInterval: Self.outputPoolRetryInterval) }
        }
        guard poolStatus == kCVReturnSuccess, let dst = outBuffer else {
            EngineLog.emitLazy("[DoviFelComposer] output pool refused a buffer (status \(poolStatus)); frame falls back to the base layer",
                           category: .swPlayback, level: .verbose)
            return nil
        }
        recordPoolBuffer(dst, pool: pool)
        return dst
    }

    // MARK: - In-place composition

    enum InPlaceRefusal: Equatable, Sendable {
        case switchedOff, tornDown, outputChroma, readWriteUnsupported
        case inPlacePipelinesUnavailable, notIOSurfaceBacked, notX420, planeLayout, lumaMmr
    }

    static func supportsInPlaceReadWrite(_ tier: MTLReadWriteTextureTier) -> Bool {
        tier.rawValue >= MTLReadWriteTextureTier.tier2.rawValue
    }

    static func inPlaceStatusLine(tier: MTLReadWriteTextureTier, switchedOn: Bool) -> String {
        let name = tier == .tierNone ? "none" : (tier == .tier1 ? "1" : (tier == .tier2 ? "2" : "\(tier.rawValue)"))
        let state = !supportsInPlaceReadWrite(tier)
            ? "off (needs tier 2; frames compose through the output pool)"
            : (!switchedOn ? "off (switched off by AETHER_FEL_INPLACE=0)" : "on")
        return "[DoviFelComposer] read_write texture tier \(name); in-place compose \(state)"
    }

    func inPlaceDecision(baseBuffer: CVPixelBuffer, params: DoviMetalParams) -> InPlaceRefusal? {
        let (enabled, torn, format) = lock.withLock { (inPlaceEnabled, tornDown, chromaFormatStorage) }
        if !enabled { return .switchedOff }
        if torn { return .tornDown }
        if format != .yuv420 { return .outputChroma }
        if let r = Self.inPlaceRefusal(baseBuffer: baseBuffer, params: params, readWriteSupported: inPlaceReadWrite) { return r }
        if let p = ensurePipelines(), !p.hasInPlacePipelines { return .inPlacePipelinesUnavailable }
        return nil
    }

    static func inPlaceRefusal(baseBuffer: CVPixelBuffer, params: DoviMetalParams, readWriteSupported: Bool) -> InPlaceRefusal? {
        guard readWriteSupported else { return .readWriteUnsupported }
        guard CVPixelBufferGetIOSurface(baseBuffer) != nil else { return .notIOSurfaceBacked }
        guard CVPixelBufferGetPixelFormatType(baseBuffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange else { return .notX420 }
        let w = CVPixelBufferGetWidth(baseBuffer), h = CVPixelBufferGetHeight(baseBuffer)
        guard w > 0, h > 0, w % 2 == 0, h % 2 == 0, CVPixelBufferGetPlaneCount(baseBuffer) == 2,
              CVPixelBufferGetWidthOfPlane(baseBuffer, 0) == w, CVPixelBufferGetHeightOfPlane(baseBuffer, 0) == h,
              CVPixelBufferGetWidthOfPlane(baseBuffer, 1) == w / 2, CVPixelBufferGetHeightOfPlane(baseBuffer, 1) == h / 2
        else { return .planeLayout }
        return params.flags.contains(.lumaMmr) ? .lumaMmr : nil
    }

    func canComposeInPlace(baseBuffer: CVPixelBuffer, params: DoviMetalParams) -> Bool {
        inPlaceDecision(baseBuffer: baseBuffer, params: params) == nil
    }

    enum InPlaceResult: Sendable, Equatable { case composed, baseIntact, baseCorrupted }

    func composeInPlaceAsyncWithAcquiredSlot(baseBuffer: CVPixelBuffer, enhancementBuffer: CVPixelBuffer,
                                             params: DoviMetalParams, frameIndex: UInt32 = 0,
                                             completion: @escaping @Sendable (InPlaceResult) -> Void) {
        guard beginInPlace(baseBuffer) else {
            EngineLog.emitLazy("[DoviFelComposer] in-place compose refused: the buffer is already being composed; frame dropped", category: .swPlayback)
            releaseInFlightSlot(); completion(.baseCorrupted); return
        }
        startComposeAsync(baseBuffer: baseBuffer, enhancementBuffer: enhancementBuffer, params: params,
                          frameIndex: frameIndex, inPlace: true) { buffer, corrupt in
            completion(buffer != nil ? .composed : (corrupt ? .baseCorrupted : .baseIntact))
        }
    }

    private func beginInPlace(_ buffer: CVPixelBuffer) -> Bool { lock.withLock { inPlaceInFlight.insert(ObjectIdentifier(buffer)).inserted } }
    private func endInPlace(_ buffer: CVPixelBuffer, composed: Bool, started: Bool) {
        lock.withLock {
            inPlaceInFlight.remove(ObjectIdentifier(buffer))
            if composed { inPlaceComposedCount += 1 } else if started { inPlaceLostCount += 1 }
        }
    }

    var inPlaceComposedFrames: Int { lock.withLock { inPlaceComposedCount } }
    var inPlaceLostFrames: Int { lock.withLock { inPlaceLostCount } }
    private var isTornDown: Bool { lock.withLock { tornDown } }
    var hasOutputPool: Bool { lock.withLock { pixelBufferPool != nil } }
    var inPlaceComposeEnabled: Bool { get { lock.withLock { inPlaceEnabled } } set { lock.withLock { inPlaceEnabled = newValue } } }
    var chromaFormat: DoviFelChromaFormat { get { lock.withLock { chromaFormatStorage } } set { lock.withLock { chromaFormatStorage = newValue } } }

    #if DEBUG
    func claimInPlaceForTesting(_ buffer: CVPixelBuffer) -> Bool { beginInPlace(buffer) }
    func releaseInPlaceClaimForTesting(_ buffer: CVPixelBuffer) { endInPlace(buffer, composed: false, started: false) }
    #endif

    private static func removeNonPropagatingAttachments(from buffer: CVPixelBuffer) {
        guard let local = CVBufferCopyAttachments(buffer, .shouldNotPropagate) as? [CFString: Any] else { return }
        for key in local.keys { CVBufferRemoveAttachment(buffer, key) }
    }

    // MARK: - Per-scene CPU tables

    private static func populateLumaLut(into ptr: UnsafeMutablePointer<Float>, params: DoviMetalParams) {
        let poly = params.polyY, blMax = Float(params.blMax) + 1
        guard poly.numPivots >= 2 else { for code in 0..<1024 { ptr[code] = Float(code) / blMax }; return }
        let numPivots = Int(poly.numPivots), lastPiece = numPivots - 2
        let lo = Int(poly.pivots[0]), hi = Int(poly.pivots[numPivots - 1])
        for code in 0..<1024 {
            var piece = 0
            for i in 0...lastPiece where code >= Int(poly.pivots[i]) { piece = i }
            let p = max(0, min(piece, lastPiece))
            let method = (p < DoviPolynomialParams.maxPieces && p < poly.method.count) ? poly.method[p] : DoviMapping.polynomial.rawValue
            if method != DoviMapping.polynomial.rawValue { ptr[code] = Float(code) / blMax; continue }
            let x = Float(min(max(code, lo), hi)) / blMax
            let inv = ldexpf(1.0, -(p < poly.coefShift.count ? Int32(poly.coefShift[p]) : 0))
            let row = p < poly.coef.count ? poly.coef[p] : []
            var pred = (row.count > 0 ? Float(row[0]) : 0) * inv
            let order = p < poly.order.count ? poly.order[p] : 0
            if order >= 1 { pred = fmaf((row.count > 1 ? Float(row[1]) : 0) * inv, x, pred) }
            if order >= 2 { pred = fmaf((row.count > 2 ? Float(row[2]) : 0) * inv, x * x, pred) }
            ptr[code] = pred
        }
    }

    static let chroma444Threadgroup = MTLSize(width: 16, height: 16, depth: 1)

    static func populateNlqLut(into ptr: UnsafeMutablePointer<Int32>, params: DoviMetalParams) {
        guard !params.flags.contains(.disableResidual) else { return }
        fillNlq(ptr, params.nlqY); fillNlq(ptr + 1024, params.nlqCb); fillNlq(ptr + 2048, params.nlqCr)
    }

    static let mmrTableCount = 3 * DoviMmrParams.maxPieces * (1 + DoviMmrParams.coefficientsPerPiece)

    static func populateMmrTable(into ptr: UnsafeMutablePointer<Float>, params: DoviMetalParams) {
        let piece = 1 + DoviMmrParams.coefficientsPerPiece, compStride = DoviMmrParams.maxPieces * piece
        func fill(_ dst: UnsafeMutablePointer<Float>, _ mmr: DoviMmrParams) {
            let inv = ldexpf(1, -Int32(truncatingIfNeeded: mmr.coefShift))
            for p in 0..<DoviMmrParams.maxPieces {
                let base = dst + p * piece
                base[0] = Float(mmr.constant[p]) * inv
                for t in 0..<DoviMmrParams.coefficientsPerPiece { base[1 + t] = Float(mmr.coef[p][t]) * inv }
            }
        }
        fill(ptr, params.mmrY); fill(ptr + compStride, params.mmrCb); fill(ptr + 2 * compStride, params.mmrCr)
    }

    private static func fillNlq(_ ptr: UnsafeMutablePointer<Int32>, _ nlq: DoviNlqParams) {
        guard nlq.nlqMethod == .linear, nlq.nlqScale != 0 else { return }
        for code in 0..<1024 { ptr[code] = inverseNlq(nlq, elCode: code) }
    }

    static func inverseNlq(_ nlq: DoviNlqParams, elCode: Int) -> Int32 {
        guard nlq.nlqMethod == .linear, nlq.nlqScale != 0 else { return 0 }
        let r = Int32(truncatingIfNeeded: elCode) &- nlq.nlqOffset
        if r == 0 { return 0 }
        let magFp = (2 &* Int64(r.magnitude) &- 1) &* Int64(nlq.nlqScale)
        var mag = (magFp &+ 2 &* Int64(nlq.nlqThreshold)) >> (Int64(nlq.nlqShift) + 1)
        if nlq.vdrInMax > 0 && mag > Int64(nlq.vdrInMax) { mag = Int64(nlq.vdrInMax) }
        let m = Int32(truncatingIfNeeded: mag)
        return r < 0 ? 0 &- m : m
    }

    private func threadgroupSize(for pipeline: MTLComputePipelineState) -> MTLSize {
        let w = pipeline.threadExecutionWidth
        return w >= 32
            ? MTLSize(width: w, height: max(1, min(pipeline.maxTotalThreadsPerThreadgroup / w, 8)), depth: 1)
            : MTLSize(width: 16, height: 16, depth: 1)
    }

    // MARK: - GPU Timing, Flush & Layout Probe

    var meanGPUTimeMs: Double? { gpuTimeLock.withLock { gpuTimeMean ?? (gpuTimeCount > 0 ? gpuTimeAccum / Double(gpuTimeCount) : nil) } }
    private static let gpuTimeWindow = 120
    private let gpuTimeLock = NSLock()
    private var gpuTimeAccum = 0.0, gpuTimeCount = 0, gpuTimeMean: Double?

    private func recordGPUTime(ms: Double) {
        guard ms.isFinite, ms >= 0 else { return }
        let closed: Double? = gpuTimeLock.withLock {
            gpuTimeAccum += ms; gpuTimeCount += 1
            guard gpuTimeCount >= Self.gpuTimeWindow else { return nil }
            let mean = gpuTimeAccum / Double(gpuTimeCount)
            gpuTimeMean = mean; gpuTimeAccum = 0; gpuTimeCount = 0
            return mean
        }
        if let closed {
            EngineLog.emitLazy(Self.gpuTimeLine(mean: closed, frames: Self.gpuTimeWindow,
                                            chroma444ThreadLimit: chroma444ThreadLimitForLog.withLock { $0 }),
                           category: .swPlayback, level: .verbose)
        }
    }

    func flushTextureCache() { lock.withLock { io.flush() } }
    func flush() { lock.withLock { io.flush(); if let pool = pixelBufferPool { CVPixelBufferPoolFlush(pool, .excessBuffers) } } }
    func releaseOutputPool() {
        lock.withLock { tornDown = true; pixelBufferPool = nil; poolBuffers.removeAll(); poolBufferHighWaterMark = 0; poolWidth = 0; poolHeight = 0 }
    }

    func probeLayout(params: DoviMetalParams) -> [UInt32]? {
        guard let pipelines = ensurePipelines(), let pipeline = pipelines.layoutProbePipeline else { return nil }
        let slots = Self.layoutProbeSlots
        guard let outBuffer = device.makeBuffer(length: slots * 4, options: .storageModeShared),
              let cb = commandQueue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        memset(outBuffer.contents(), 0, slots * 4)
        enc.setComputePipelineState(pipeline)
        let paramData = params.serialize()
        paramData.withUnsafeBytes { if let ptr = $0.baseAddress { enc.setBytes(ptr, length: $0.count, index: 0) } }
        enc.setBuffer(outBuffer, offset: 0, index: 1)
        io.dispatch(enc, grid: (1, 1), threadgroup: MTLSize(width: 1, height: 1, depth: 1))
        enc.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        guard cb.error == nil else { return nil }
        return Array(UnsafeBufferPointer(start: outBuffer.contents().bindMemory(to: UInt32.self, capacity: slots), count: slots))
    }

    // MARK: - RPU Parsing via libdovi

    static func layerBitDepthsSupported(bl: Int, el: Int) -> Bool {
        guard bl == 10 else { logOnce("[DoviFelComposer] bl_bit_depth \(bl) unsupported; refusing to compose"); return false }
        guard el == 10 else { logOnce("[DoviFelComposer] el_bit_depth \(el) unsupported; refusing to compose"); return false }
        return true
    }

    static func parseRpuParameters(rpu: OpaquePointer) -> DoviMetalParams? {
        _parseRpuCount += 1
        if let err = dovi_rpu_get_error(rpu) { logOnce("[DoviFelComposer] libdovi error: \(String(cString: err))") }
        guard let mapping = dovi_rpu_get_data_mapping(rpu) else { logOnce("[DoviFelComposer] dovi_rpu_get_data_mapping returned nil"); return nil }
        defer { dovi_rpu_free_data_mapping(mapping) }
        guard let header = dovi_rpu_get_header(rpu) else {
            logOnce("[DoviFelComposer] dovi_rpu_get_header returned nil; refusing to guess bit depths"); return nil
        }
        defer { dovi_rpu_free_header(header) }

        var params = DoviMetalParams()
        let h = header.pointee
        guard h.coefficient_data_type == 0 else {
            logOnce("[DoviFelComposer] coefficient_data_type \(h.coefficient_data_type) is not fixed point; refusing to compose"); return nil
        }
        guard h.coefficient_log2_denom <= UInt64(maxCoefLog2Denom) else {
            logOnce("[DoviFelComposer] coefficient_log2_denom \(h.coefficient_log2_denom) out of range; refusing to compose"); return nil
        }
        let denom = Int(h.coefficient_log2_denom)
        let blBits = Int(h.bl_bit_depth_minus8) + 8, vdrBits = Int(h.vdr_bit_depth_minus8) + 8, elBits = Int(h.el_bit_depth_minus8) + 8
        guard layerBitDepthsSupported(bl: blBits, el: elBits) else { return nil }
        guard params.setBitDepths(bl: blBits, vdr: vdrBits) else {
            logOnce("[DoviFelComposer] bit depth pair bl=\(blBits) vdr=\(vdrBits) unsupported; refusing to compose"); return nil
        }
        if h.disable_residual_flag || (h.el_type.map { strcmp($0, "MEL") == 0 } ?? false) { params.flags.insert(.disableResidual) }

        let nlqShift = UInt32(max(0, denom - vdrBits)), nlqIdc = mapping.pointee.nlq_method_idc
        var nlqMethod: DoviNlqMethod = .none
        if denom < vdrBits {
            logOnce("[DoviFelComposer] coefficient_log2_denom \(denom) below vdr_bit_depth \(vdrBits); dropping residual")
        } else if nlqIdc == 0 {
            nlqMethod = .linear
        } else if nlqIdc > 0 {
            logOnce("[DoviFelComposer] nlq_method_idc \(nlqIdc) not implemented; dropping residual")
        }

        var nlqPivots: [UInt32] = [0, params.blMax]
        if mapping.pointee.nlq_pred_pivot_value.len >= 2, let d = mapping.pointee.nlq_pred_pivot_value.data {
            nlqPivots = [UInt32(d[0]), UInt32(d[0]) + UInt32(d[1])]
        }

        let curves = [mapping.pointee.curves.0, mapping.pointee.curves.1, mapping.pointee.curves.2], labels = ["Y", "Cb", "Cr"]
        for c in 0..<3 {
            var poly = DoviPolynomialParams(), mmr = DoviMmrParams()
            if !parseReshapingCurve(curves[c], coefLog2Denom: denom, blMax: params.blMax, polyOut: &poly, mmrOut: &mmr) {
                logOnce("[DoviFelComposer] \(labels[c]) reshaping curve rejected; falling back to identity")
                poly = .identity; mmr = DoviMmrParams()
            }
            let nlq = parseNlqParams(nlq: mapping.pointee.nlq, component: c, label: labels[c], method: nlqMethod,
                                     coefLog2Denom: denom, nlqShift: nlqShift, pivots: nlqPivots)
            switch c {
            case 0: params.polyY = poly; params.mmrY = mmr; params.nlqY = nlq
            case 1: params.polyCb = poly; params.mmrCb = mmr; params.nlqCb = nlq
            default: params.polyCr = poly; params.mmrCr = mmr; params.nlqCr = nlq
            }
        }
        if params.polyY.usesMmr {
            logOnce("[DoviFelComposer] luma curve uses MMR; enabling cross-component luma path")
            params.flags.insert(.lumaMmr)
        }
        return params
    }

    private static func fixedPoint(int intPart: Int64, frac: UInt64, denom: Int) -> Int32? {
        guard let wide = fixedPointWide(int: intPart, frac: frac, denom: denom),
              wide >= Int64(Int32.min), wide <= Int64(Int32.max) else { return nil }
        return Int32(wide)
    }

    private static func fixedPointWide(int intPart: Int64, frac: UInt64, denom: Int) -> Int64? {
        guard denom >= 0, denom <= maxCoefLog2Denom else { return nil }
        let scale = Int64(1) << Int64(denom)
        guard frac < UInt64(scale) else { return nil }
        let (shifted, ov1) = intPart.multipliedReportingOverflow(by: scale)
        guard !ov1 else { return nil }
        let (sum, ov2) = shifted.addingReportingOverflow(Int64(frac))
        return ov2 ? nil : sum
    }

    private static func parseReshapingCurve(_ curve: DoviReshapingCurve, coefLog2Denom: Int, blMax: UInt32,
                                            polyOut: inout DoviPolynomialParams, mmrOut: inout DoviMmrParams) -> Bool {
        let numPivots = Int(curve.num_pivots_minus2) + 2, pieces = numPivots - 1
        guard numPivots >= 2, numPivots <= DoviPolynomialParams.maxPivots, pieces >= 1, pieces <= DoviPolynomialParams.maxPieces,
              let pivotsData = curve.pivots.data, curve.pivots.len >= numPivots else { return false }
        var running: UInt64 = 0
        for i in 0..<numPivots {
            running += UInt64(pivotsData[i])
            guard running <= UInt64(blMax) else { return false }
            polyOut.pivots[i] = UInt32(running)
        }
        guard polyOut.pivots[numPivots - 1] > polyOut.pivots[0] else { return false }
        polyOut.numPivots = UInt32(numPivots)

        switch curve.mapping_idc {
        case 0:
            guard let poly = curve.polynomial,
                  let orderData = poly.pointee.poly_order_minus1.data, poly.pointee.poly_order_minus1.len >= pieces,
                  let intPieces = poly.pointee.poly_coef_int.list, poly.pointee.poly_coef_int.len >= pieces,
                  let fracPieces = poly.pointee.poly_coef.list, poly.pointee.poly_coef.len >= pieces else { return false }
            for p in 0..<pieces {
                let order = Int(orderData[p]) + 1
                guard order >= 1, order <= 2,
                      let intData = intPieces[p]?.pointee, let iv = intData.data, intData.len >= order + 1,
                      let fracData = fracPieces[p]?.pointee, let fv = fracData.data, fracData.len >= order + 1 else { return false }
                polyOut.method[p] = DoviMapping.polynomial.rawValue
                polyOut.order[p] = UInt32(order); polyOut.coefShift[p] = UInt32(coefLog2Denom)
                for j in 0...order {
                    guard let coef = fixedPoint(int: iv[j], frac: fv[j], denom: coefLog2Denom) else { return false }
                    polyOut.coef[p][j] = coef
                }
            }
            return true
        case 1:
            guard let mmr = curve.mmr,
                  let orderData = mmr.pointee.mmr_order_minus1.data, mmr.pointee.mmr_order_minus1.len >= pieces,
                  let constInt = mmr.pointee.mmr_constant_int.data, mmr.pointee.mmr_constant_int.len >= pieces,
                  let constFrac = mmr.pointee.mmr_constant.data, mmr.pointee.mmr_constant.len >= pieces,
                  let intPieces = mmr.pointee.mmr_coef_int.list, mmr.pointee.mmr_coef_int.len >= pieces,
                  let fracPieces = mmr.pointee.mmr_coef.list, mmr.pointee.mmr_coef.len >= pieces else { return false }
            for p in 0..<pieces {
                let order = Int(orderData[p]) + 1
                guard order >= 1, order <= 3,
                      let constant = fixedPoint(int: constInt[p], frac: constFrac[p], denom: coefLog2Denom),
                      let intOrders = intPieces[p]?.pointee, let iList = intOrders.list, intOrders.len >= order,
                      let fracOrders = fracPieces[p]?.pointee, let fList = fracOrders.list, fracOrders.len >= order else { return false }
                polyOut.method[p] = DoviMapping.mmr.rawValue; polyOut.order[p] = UInt32(order); mmrOut.constant[p] = constant
                for o in 0..<order {
                    guard let iTerms = iList[o]?.pointee, let iv = iTerms.data, iTerms.len >= 7,
                          let fTerms = fList[o]?.pointee, let fv = fTerms.data, fTerms.len >= 7 else { return false }
                    for k in 0..<7 {
                        guard let coef = fixedPoint(int: iv[k], frac: fv[k], denom: coefLog2Denom) else { return false }
                        mmrOut.coef[p][o * 7 + k] = coef
                    }
                }
            }
            mmrOut.coefShift = UInt32(coefLog2Denom)
            return true
        default: return false
        }
    }

    static func parseNlqParams(nlq: UnsafePointer<DoviRpuDataNlq>?, component c: Int, label: String,
                               method: DoviNlqMethod, coefLog2Denom: Int, nlqShift: UInt32, pivots: [UInt32]) -> DoviNlqParams {
        var disabled = DoviNlqParams.disabled; disabled.nlqPivots = pivots; disabled.nlqShift = nlqShift
        guard method == .linear, let nlq else { return disabled }
        func pick<T>(_ t: (T, T, T)) -> T { c == 0 ? t.0 : (c == 1 ? t.1 : t.2) }
        let n = nlq.pointee
        guard let slopeInt = Int64(exactly: pick(n.linear_deadzone_slope_int)),
              let thrInt = Int64(exactly: pick(n.linear_deadzone_threshold_int)),
              let maxInt = Int64(exactly: pick(n.vdr_in_max_int)),
              let scale = fixedPoint(int: slopeInt, frac: pick(n.linear_deadzone_slope), denom: coefLog2Denom),
              let threshold = fixedPoint(int: thrInt, frac: pick(n.linear_deadzone_threshold), denom: coefLog2Denom),
              let maxFp = fixedPointWide(int: maxInt, frac: pick(n.vdr_in_max), denom: coefLog2Denom) else {
            logOnce("[DoviFelComposer] \(label) NLQ parameters do not fit the fixed-point ABI; dropping residual"); return disabled
        }
        let scaledMax = maxFp >> Int64(nlqShift)
        guard scaledMax > 0, scaledMax <= Int64(Int32.max) else {
            logOnce("[DoviFelComposer] \(label) vdr_in_max \(scaledMax) zero or out of range; dropping residual"); return disabled
        }
        if threshold != 0, loggedNonZeroDeadzone.withLock({ let first = !$0; $0 = true; return first }) {
            EngineLog.emitLazy("[DoviFelComposer] \(label) linear_deadzone_threshold = \(threshold) (non-zero)", category: .swPlayback)
        }
        var params = DoviNlqParams()
        params.nlqMethod = .linear; params.nlqPivots = pivots; params.nlqShift = nlqShift
        params.nlqOffset = Int32(pick(n.nlq_offset)); params.nlqScale = scale
        params.nlqThreshold = threshold; params.vdrInMax = Int32(scaledMax)
        return params
    }
}
#endif
