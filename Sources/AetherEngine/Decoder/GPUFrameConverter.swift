import Foundation
import CoreVideo
import Metal
import os
import AetherLibavutil
import AetherLibswscale

/// Converts planar `yuv420p10le` AV1 frames to P010 on the GPU and writes AV1 film grain directly into shared `MTLBuffer`s.
final class GPUFrameConverter: @unchecked Sendable {
    nonisolated(unsafe) static var enabled = true
    static let slotCount = PipelinedFrameStage.defaultDepth
    static let statsInterval = 240
    private static let pageSize = Int(getpagesize())

    private final class Slot {
        let uniform: MTLBuffer, lumaGrain: MTLBuffer, chromaGrain: MTLBuffer, scaling: MTLBuffer
        var offsets: MTLBuffer?, staging: MTLBuffer?

        init?(device: MTLDevice) {
            guard let u = device.makeBuffer(length: MemoryLayout<AV1FilmGrainTables.Uniforms>.stride, options: .storageModeShared),
                  let lg = device.makeBuffer(length: AV1FilmGrainTables.lumaWidth * AV1FilmGrainTables.lumaHeight * 2, options: .storageModeShared),
                  let cg = device.makeBuffer(length: 2 * AV1FilmGrainTables.chromaWidth * AV1FilmGrainTables.chromaHeight * 2, options: .storageModeShared),
                  let sc = device.makeBuffer(length: 3 * AV1FilmGrainTables.scalingSize, options: .storageModeShared) else { return nil }
            uniform = u; lumaGrain = lg; chromaGrain = cg; scaling = sc
        }
    }

    private struct Window: Sendable { var frames = 0, encodeMs = 0.0, gpuMs = 0.0, heldMs = 0.0, overlapped = 0 }
    private struct Stats: Sendable { var converted = 0, grained = 0, copied = 0, window = Window(), loggedFailure = false, loggedRoute = false }

    private struct Shared: @unchecked Sendable {
        let device: MTLDevice, queue: MTLCommandQueue, luma: MTLComputePipelineState, chroma: MTLComputePipelineState
        static let instance: Shared? = {
            guard let dev = MTLCreateSystemDefaultDevice(), let queue = dev.makeCommandQueue() else { return nil }
            do {
                let lib = try dev.makeLibrary(source: AV1FilmGrainShaderSource.source, options: nil)
                guard let lumaFn = lib.makeFunction(name: "fg_luma"), let chromaFn = lib.makeFunction(name: "fg_chroma") else { return nil }
                return Shared(device: dev, queue: queue, luma: try dev.makeComputePipelineState(function: lumaFn),
                              chroma: try dev.makeComputePipelineState(function: chromaFn))
            } catch {
                EngineLog.emitLazy("[GPUFrameConverter] Metal shader compilation failed: \(error)", category: .swPlayback); return nil
            }
        }()
    }

    struct Encoded: @unchecked Sendable {
        let work: EncodedGPUWork, width: Int, height: Int, grained: Bool, copied: Bool, encodeMs: Double
    }

    struct Failure: GPUStageFailure, CustomStringConvertible {
        let status: MTLCommandBufferStatus, underlying: Error?
        var description: String { "command buffer status \(status.rawValue)" + (underlying.map { ": \($0.localizedDescription)" } ?? "") }
    }

    private struct Source { let buffer: MTLBuffer, y: Int, cb: Int, cr: Int, copied: Bool }

    private final class CPUFallback: @unchecked Sendable {
        private struct Box: @unchecked Sendable { var ctx: UnsafeMutablePointer<SwsContext>? }
        private let state = OSAllocatedUnfairLock(initialState: Box())
        func convert(_ frame: UnsafeMutablePointer<AVFrame>, into pb: CVPixelBuffer, format: AVPixelFormat) -> Bool {
            state.withLockUnchecked { s in
                s.ctx = sws_getCachedContext(s.ctx, frame.pointee.width, frame.pointee.height, AVPixelFormat(rawValue: frame.pointee.format),
                                             frame.pointee.width, frame.pointee.height, format, Int32(SWS_BILINEAR.rawValue), nil, nil, nil)
                guard let ctx = s.ctx else { return false }
                SoftwareVideoDecoder.scale(frame, into: pb, with: ctx); return true
            }
        }
        deinit { state.withLockUnchecked { if $0.ctx != nil { sws_freeContext($0.ctx); $0.ctx = nil } } }
    }

    private let device: MTLDevice, queue: MTLCommandQueue, luma: MTLComputePipelineState, chroma: MTLComputePipelineState
    private let io: MetalFrameIO, slots: [Slot], fallback = CPUFallback()
    private var nextSlot = 0
    private let stats = OSAllocatedUnfairLock(initialState: Stats())

    init?() {
        guard let shared = Shared.instance, let io = MetalFrameIO(device: shared.device) else { return nil }
        device = shared.device; queue = shared.queue; luma = shared.luma; chroma = shared.chroma; self.io = io
        var made: [Slot] = []
        for _ in 0..<Self.slotCount { guard let s = Slot(device: device) else { return nil }; made.append(s) }
        slots = made
    }

    var counts: (converted: Int, grained: Int, copied: Int) { stats.withLock { ($0.converted, $0.grained, $0.copied) } }

    static func accepts(_ frame: UnsafePointer<AVFrame>) -> Bool {
        frame.pointee.format == AV_PIX_FMT_YUV420P10LE.rawValue && frame.pointee.linesize.0 > 0 && frame.pointee.linesize.1 > 0
            && frame.pointee.linesize.1 == frame.pointee.linesize.2
            && frame.pointee.data.0 != nil && frame.pointee.data.1 != nil && frame.pointee.data.2 != nil
    }

    static func filmGrain(of frame: UnsafePointer<AVFrame>) -> AVFilmGrainParams? {
        guard let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_FILM_GRAIN_PARAMS),
              let data = sd.pointee.data, sd.pointee.size >= MemoryLayout<AVFilmGrainParams>.size else { return nil }
        let params = UnsafeRawPointer(data).loadUnaligned(as: AVFilmGrainParams.self)
        return params.type == AV_FILM_GRAIN_PARAMS_AV1 ? params : nil
    }

    func convert(_ frame: UnsafeMutablePointer<AVFrame>, into pixelBuffer: CVPixelBuffer) -> Bool {
        guard let encoded = encode(frame, into: pixelBuffer) else { return false }
        encoded.work.commandBuffer.commit(); encoded.work.commandBuffer.waitUntilCompleted()
        return finished(encoded, heldMs: nil)
    }

    func encode(_ frame: UnsafeMutablePointer<AVFrame>, into pixelBuffer: CVPixelBuffer) -> Encoded? {
        let started = DispatchTime.now().uptimeNanoseconds
        let width = Int(frame.pointee.width), height = Int(frame.pointee.height)
        let chromaW = (width + 1) >> 1, chromaH = (height + 1) >> 1
        guard Self.accepts(frame), width > 0, height > 0,
              CVPixelBufferGetWidth(pixelBuffer) == width, CVPixelBufferGetHeight(pixelBuffer) == height else { return nil }

        let slot = slots[nextSlot]; nextSlot = (nextSlot + 1) % slots.count
        let neededOffsets = max(16, ((width + AV1FilmGrainTables.blockSize - 1) / AV1FilmGrainTables.blockSize)
                                    * ((height + AV1FilmGrainTables.blockSize - 1) / AV1FilmGrainTables.blockSize))
        if (slot.offsets?.length ?? 0) < neededOffsets { slot.offsets = device.makeBuffer(length: neededOffsets, options: .storageModeShared) }
        guard let offsets = slot.offsets else { return fail("no offsets buffer") }

        var grainedFrame = false, uniforms = AV1FilmGrainTables.Uniforms()
        if let params = Self.filmGrain(of: frame),
           let u = AV1FilmGrainTables.write(
                params: params, width: width, height: height, identityMatrix: frame.pointee.colorspace == AVCOL_SPC_RGB,
                lumaOut: slot.lumaGrain.contents().assumingMemoryBound(to: Int16.self),
                chromaOut: slot.chromaGrain.contents().assumingMemoryBound(to: Int16.self),
                scalingOut: slot.scaling.contents().assumingMemoryBound(to: UInt8.self),
                offsetsOut: offsets.contents().assumingMemoryBound(to: UInt8.self)) {
            uniforms = u; grainedFrame = true
        }
        uniforms.width = Int32(width); uniforms.height = Int32(height)
        uniforms.chromaWidth = Int32(chromaW); uniforms.chromaHeight = Int32(chromaH)
        uniforms.strideY = frame.pointee.linesize.0 / 2; uniforms.strideC = frame.pointee.linesize.1 / 2
        if !grainedFrame { uniforms.applyY = 0; uniforms.applyCb = 0; uniforms.applyCr = 0 }

        guard let source = sourceBuffer(frame, chromaHeight: chromaH, slot: slot),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return fail("no command buffer or source") }
        let textures = io.lease()
        guard let outY = io.texture(pixelBuffer, plane: 0, format: .r16Uint, width: width, height: height, in: textures),
              let outUV = io.texture(pixelBuffer, plane: 1, format: .rg16Uint, width: chromaW, height: chromaH, in: textures) else {
            enc.endEncoding(); return fail("no destination textures")
        }

        withUnsafeBytes(of: &uniforms) { slot.uniform.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        enc.setComputePipelineState(luma)
        enc.setBuffer(source.buffer, offset: source.y, index: 0); enc.setBuffer(slot.uniform, offset: 0, index: 1)
        enc.setBuffer(slot.lumaGrain, offset: 0, index: 2); enc.setBuffer(slot.scaling, offset: 0, index: 3)
        enc.setBuffer(offsets, offset: 0, index: 4); enc.setTexture(outY, index: 0)
        dispatch(enc, pipeline: luma, width: width, height: height)

        enc.setComputePipelineState(chroma)
        enc.setBuffer(slot.chromaGrain, offset: 0, index: 2)
        enc.setBuffer(source.buffer, offset: source.cb, index: 5); enc.setBuffer(source.buffer, offset: source.cr, index: 6)
        enc.setTexture(outUV, index: 0)
        dispatch(enc, pipeline: chroma, width: chromaW, height: chromaH)
        enc.endEncoding()

        let work = EncodedGPUWork(commandBuffer: cb, textures: textures) { Failure(status: $0, underlying: $1) }
        return Encoded(work: work, width: width, height: height, grained: grainedFrame, copied: source.copied,
                       encodeMs: Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    }

    func finished(_ encoded: Encoded, heldMs: Double?) -> Bool {
        let gpuMs: Double
        do { gpuMs = try encoded.work.finish() }
        catch { if !EncodedGPUWork.isBackgroundRefusal(error) { _ = fail("\(error)") }; return false }
        let (firstFrame, report) = stats.withLock { s -> (Bool, Window?) in
            s.converted += 1; if encoded.grained { s.grained += 1 }; if encoded.copied { s.copied += 1 }
            let first = !s.loggedRoute; s.loggedRoute = true
            s.window.frames += 1; s.window.encodeMs += encoded.encodeMs; s.window.gpuMs += gpuMs
            if let heldMs { s.window.heldMs += heldMs; s.window.overlapped += 1 } else { s.window.heldMs += encoded.encodeMs + gpuMs }
            let rep = s.window.frames >= Self.statsInterval ? s.window : nil
            if rep != nil { s.window = Window() }
            return (first, rep)
        }
        if firstFrame {
            EngineLog.emitLazy("[GPUFrameConverter] \(encoded.width)x\(encoded.height) yuv420p10le -> P010 on the GPU, "
                           + (encoded.grained ? "AV1 film grain applied here" : "no film grain on the first frame")
                           + (encoded.copied ? ", frame copied to a staging buffer" : ", frame read in place")
                           + (heldMs != nil ? ", up to \(Self.slotCount) frames on the GPU" : ", waiting for each frame"), category: .swPlayback)
        }
        if let report {
            let n = Double(report.frames)
            EngineLog.emitLazy("[GPUFrameConverter] last \(report.frames) frames: "
                           + String(format: "encode %.2f ms, GPU %.2f ms, decoder thread held %.2f ms per frame",
                                    report.encodeMs / n, report.gpuMs / n, report.heldMs / n)
                           + (report.overlapped == report.frames ? " (overlapped)" : " (waited for each)"), category: .swPlayback)
        }
        return true
    }

    func convertOnCPU(_ frame: UnsafeMutablePointer<AVFrame>, into pixelBuffer: CVPixelBuffer, format: AVPixelFormat) -> Bool {
        fallback.convert(frame, into: pixelBuffer, format: format)
    }

    private func sourceBuffer(_ frame: UnsafeMutablePointer<AVFrame>, chromaHeight: Int, slot: Slot) -> Source? {
        guard let y = frame.pointee.data.0, let u = frame.pointee.data.1, let v = frame.pointee.data.2 else { return nil }
        let yPtr = UnsafeMutableRawPointer(y), uPtr = UnsafeMutableRawPointer(u), vPtr = UnsafeMutableRawPointer(v)
        let yLen = Int(frame.pointee.linesize.0) * Int(frame.pointee.height), cLen = Int(frame.pointee.linesize.1) * chromaHeight
        if let ref = frame.pointee.buf.0, let base = ref.pointee.data {
            let start = Int(bitPattern: base), end = start + Int(ref.pointee.size)
            let yA = Int(bitPattern: yPtr), uA = Int(bitPattern: uPtr), vA = Int(bitPattern: vPtr)
            if yA >= start, yA + yLen <= end, uA >= start, uA + cLen <= end, vA >= start, vA + cLen <= end, start % Self.pageSize == 0 {
                let len = (Int(ref.pointee.size) + Self.pageSize - 1) / Self.pageSize * Self.pageSize
                if let buf = device.makeBuffer(bytesNoCopy: base, length: len, options: .storageModeShared, deallocator: nil) {
                    return Source(buffer: buf, y: yA - start, cb: uA - start, cr: vA - start, copied: false)
                }
            }
        }
        let total = yLen + cLen + cLen
        if (slot.staging?.length ?? 0) < total { slot.staging = device.makeBuffer(length: total, options: .storageModeShared) }
        guard let staging = slot.staging else { return nil }
        let dst = staging.contents()
        dst.copyMemory(from: yPtr, byteCount: yLen); (dst + yLen).copyMemory(from: uPtr, byteCount: cLen); (dst + yLen + cLen).copyMemory(from: vPtr, byteCount: cLen)
        return Source(buffer: staging, y: 0, cb: yLen, cr: yLen + cLen, copied: true)
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth
        io.dispatch(enc, grid: (width, height), threadgroup: MTLSize(width: w, height: max(1, pipeline.maxTotalThreadsPerThreadgroup / w / 2), depth: 1))
    }

    private func fail(_ why: String) -> Encoded? {
        if stats.withLock({ let f = !$0.loggedFailure; $0.loggedFailure = true; return f }) {
            EngineLog.emitLazy("[GPUFrameConverter] frame left to sws_scale (logged once): \(why)", category: .swPlayback)
        }
        return nil
    }
}

extension AetherEngine {
    @_spi(Diagnostics)
    public nonisolated static var convertsAV1FramesOnGPU: Bool {
        get { GPUFrameConverter.enabled }
        set { GPUFrameConverter.enabled = newValue }
    }
}
