// Copyright (c) 2026 Michael Connelly
//
// EWA Lanczos for AetherEngine (`EWATaps`, `EWAPlaneScaler`).
//
// The filters, their parameters and the polar sampling are libplacebo's (src/filters.c,
// src/shaders/sampling.c, src/shaders/colorspace.c; LGPL-2.1-or-later; checked against libplacebo
// 7.387.0 and its history at 7454763c). They are written here from the published math, not copied.
// Credit for them goes to:
//
// - Niklas Haas (haasn) and the libplacebo contributors: the EWA filters, the exact radius and
//   cutoff, the polar sampler and its anti-ringing, the sigmoid stage.
// - Kacper Michajłow: the reproducible blur values of ewa_lanczossharp and ewa_lanczos4sharpest.
// - Bin Jin: the fixes to polar anti-ringing (no negative weights from the table, the safe range).
// - Nicolas Robidoux: the method behind the sharpened blur value, developed for ImageMagick.
// - ImageMagick's documentation: the sigmoidization method and its center and slope.

#if !targetEnvironment(simulator)
import CoreVideo
import Foundation
import Metal

/// Single-pass 2D EWA Lanczos plane scaler (libplacebo filters, anti-ringing, sigmoid). Dispatches luma and
/// chroma concurrently; uses compiled repeating-ratio kernels where ratios repeat or snap, else the tiled
/// any-ratio kernel (4/8 KB TG memory, tight circular tap bounds, 1-load float2 LUT FMA).
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class EWAPlaneScaler {
    typealias Failure = MetalStageError
    let sourceWidth: Int, sourceHeight: Int, targetWidth: Int, targetHeight: Int, settings: EWALanczosSettings
    let picture: (x: Int, y: Int, width: Int, height: Int)
    private let taps: EWATaps, queue: MTLCommandQueue, io: MetalFrameIO, device: MTLDevice, memoryLimit: Int
    private let luma: EWAPlanePass, border: MTLComputePipelineState?
    private var chroma: [ChromaSiting: EWAPlanePass] = [:], outputPool = MetalPixelBufferPool()
    static let supportedFormats = MetalFrameIO.supported420Formats

    init(device: MTLDevice, queue: MTLCommandQueue, sourceWidth: Int, sourceHeight: Int,
         targetWidth: Int, targetHeight: Int, settings: EWALanczosSettings, io: MetalFrameIO? = nil, threadgroupMemory: Int? = nil) throws {
        guard targetWidth % 2 == 0, targetHeight % 2 == 0 else { throw Failure("odd target size") }
        guard sourceWidth > 0, sourceHeight > 0, targetWidth >= sourceWidth, targetHeight >= sourceHeight else {
            throw Failure("EWA \(sourceWidth)x\(sourceHeight) -> \(targetWidth)x\(targetHeight) is not an upscale")
        }
        guard let io = io ?? MetalFrameIO(device: device) else { throw Failure("no Metal texture cache") }
        self.device = device; self.queue = queue; self.io = io; self.settings = settings
        self.sourceWidth = sourceWidth; self.sourceHeight = sourceHeight; self.targetWidth = targetWidth; self.targetHeight = targetHeight
        memoryLimit = min(threadgroupMemory ?? device.maxThreadgroupMemoryLength, device.maxThreadgroupMemoryLength)
        taps = EWATaps(settings)
        if let s = EWATaps.snappedSize(inputWidth: sourceWidth, inputHeight: sourceHeight, outputWidth: targetWidth, outputHeight: targetHeight) {
            picture = (((targetWidth - s.width) / 2) & ~1, ((targetHeight - s.height) / 2) & ~1, s.width, s.height)
            EngineLog.emit("[Upscale] EWA Lanczos: \(sourceWidth)x\(sourceHeight) to \(s.width)x\(s.height), centered in \(targetWidth)x\(targetHeight) (repeating ratio)", category: .swPlayback)
        } else { picture = (0, 0, targetWidth, targetHeight) }
        border = picture.width == targetWidth && picture.height == targetHeight ? nil : try EWAPipelines.shared.border(device: device)
        luma = try EWAPlanePass(device: device, taps: taps, chroma: false, sigmoid: taps.sigmoid, width: sourceWidth, height: sourceHeight,
                                outputWidth: picture.width, outputHeight: picture.height, offset: (0, 0), memoryLimit: memoryLimit)
        _ = try chromaPass(for: .left)
    }

    var kernelDescription: String { "luma \(luma.kind), chroma \(chroma[.left]?.kind ?? "-")" }

    private func chromaPass(for siting: ChromaSiting) throws -> EWAPlanePass {
        if let pass = chroma[siting] { return pass }
        let pass = try EWAPlanePass(device: device, taps: taps, chroma: true, sigmoid: false, width: (sourceWidth + 1) / 2, height: (sourceHeight + 1) / 2,
                                    outputWidth: picture.width / 2, outputHeight: picture.height / 2, offset: siting.chromaOffset, memoryLimit: memoryLimit)
        chroma[siting] = pass; return pass
    }

    func encode(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion) throws -> (output: CVPixelBuffer, work: EncodedGPUWork) {
        io.flush()
        let (format, tenBit, videoRange) = try MetalFrameIO.validate420(input, width: picture.width, height: picture.height, expected: (sourceWidth, sourceHeight), owner: "scaler")
        let chromaPass = try chromaPass(for: ChromaSiting.of(input))
        let output = try outputPool.buffer(width: targetWidth, height: targetHeight, format: format), lease = io.lease()
        let (iy, ic) = try io.twoPlanes(input, tenBit: tenBit, in: lease), (oy, oc) = try io.twoPlanes(output, tenBit: tenBit, in: lease)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder(dispatchType: .concurrent) else { throw Failure("no command buffer") }
        let codeScale: Float = tenBit ? 65535.0 / 64.0 : 255, maxCode: Float = tenBit ? 1023 : 255, shift: Float = tenBit ? 4 : 1
        let (low, span) = taps.sigmoid && videoRange ? (16 * shift, 219 * shift) : (0, maxCode), out = self.picture
        var lumaU = EWAUniforms(originX: UInt32(picture.x), originY: UInt32(picture.y), width: UInt32(picture.width), height: UInt32(picture.height),
                                outWidth: UInt32(out.width), outHeight: UInt32(out.height), outX: UInt32(out.x), outY: UInt32(out.y),
                                toWork: codeScale / span, workOffset: -low / span, span: span, low: low, codeScale: codeScale, maxCode: maxCode)
        var chromaU = EWAUniforms(originX: UInt32(picture.x / 2), originY: UInt32(picture.y / 2),
                                  width: UInt32(min((picture.width + 1) / 2, ic.width - picture.x / 2)),
                                  height: UInt32(min((picture.height + 1) / 2, ic.height - picture.y / 2)),
                                  outWidth: UInt32(out.width / 2), outHeight: UInt32(out.height / 2), outX: UInt32(out.x / 2), outY: UInt32(out.y / 2),
                                  toWork: codeScale / maxCode, workOffset: 0, span: maxCode, low: 0, codeScale: codeScale, maxCode: maxCode)
        luma.encode(enc, uniforms: &lumaU, from: iy, to: oy)
        chromaPass.encode(enc, uniforms: &chromaU, from: ic, to: oc)
        if let border {
            enc.memoryBarrier(scope: .textures)
            let black = (videoRange ? 16 * shift : 0) / codeScale, gray = 128 * shift / codeScale
            fillBorder(enc, border, oy, picture: out, value: SIMD4(black, 0, 0, 1))
            fillBorder(enc, border, oc, picture: (out.x / 2, out.y / 2, out.width / 2, out.height / 2), value: SIMD4(gray, gray, 0, 1))
        }
        enc.endEncoding()
        return (output, MetalFrameIO.work(cb, lease: lease))
    }

    private func fillBorder(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, _ plane: MTLTexture,
                            picture: (x: Int, y: Int, width: Int, height: Int), value: SIMD4<Float>) {
        enc.setComputePipelineState(pipeline); enc.setTexture(plane, index: 0)
        let passes = [(false, (width: plane.width - picture.width, height: plane.height)),
                      (true, (width: plane.width, height: plane.height - picture.height))].filter { $0.1.width > 0 && $0.1.height > 0 }
        for (idx, (vertical, grid)) in passes.enumerated() {
            if idx > 0 { enc.memoryBarrier(scope: .textures) }
            var params = EWABorderParams(value: value, skipFrom: UInt32(vertical ? picture.y : picture.x), skip: UInt32(vertical ? picture.height : picture.width),
                                         vertical: vertical ? 1 : 0, gridWidth: UInt32(grid.width), gridHeight: UInt32(grid.height))
            enc.setBytes(&params, length: MemoryLayout<EWABorderParams>.stride, index: 0)
            let w = min(pipeline.threadExecutionWidth, grid.width)
            io.dispatch(enc, grid: grid, threadgroup: MTLSize(width: w, height: max(1, min(pipeline.maxTotalThreadsPerThreadgroup / w, grid.height)), depth: 1))
        }
    }
}

struct EWABorderParams { var value: SIMD4<Float>; var skipFrom: UInt32, skip: UInt32, vertical: UInt32, gridWidth: UInt32, gridHeight: UInt32, pad0: UInt32 = 0, pad1: UInt32 = 0, pad2: UInt32 = 0 }
struct EWAUniforms { var originX: UInt32, originY: UInt32, width: UInt32, height: UInt32, outWidth: UInt32, outHeight: UInt32, outX: UInt32, outY: UInt32, toWork: Float, workOffset: Float, span: Float, low: Float, codeScale: Float, maxCode: Float }
struct EWAGeneralParams { var cut2: Float, zero2: Float, tableScale: Float, tableLast: UInt32, antiringing: Float }

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class EWAPlanePass {
    let pipeline: MTLComputePipelineState, buffers: [MTLBuffer], threads: MTLSize, groups: MTLSize, kind: String

    init(device: MTLDevice, taps: EWATaps, chroma: Bool, sigmoid: Bool, width: Int, height: Int,
         outputWidth: Int, outputHeight: Int, offset: (x: Double, y: Double), memoryLimit: Int) throws {
        if let px = EWATaps.period(inputCount: width, outputCount: outputWidth), let py = EWATaps.period(inputCount: height, outputCount: outputHeight) {
            let plan = EWAPeriodicPlan(taps: taps, period: (px, py), width: width, height: height, outputWidth: outputWidth, outputHeight: outputHeight, offset: offset)
            if plan.memory(chroma: chroma) <= memoryLimit {
                pipeline = try EWAPipelines.shared.periodic(device: device, source: EWAShaderSource.periodic(plan, taps: taps, chroma: chroma, sigmoid: sigmoid), threads: plan.cells.x * plan.cells.y)
                buffers = []; threads = MTLSize(width: plan.cells.x, height: plan.cells.y, depth: 1)
                groups = MTLSize(width: (outputWidth / px.outputs + plan.cells.x - 1) / plan.cells.x, height: (outputHeight / py.outputs + plan.cells.y - 1) / plan.cells.y, depth: 1)
                kind = "repeating \(px.outputs)x\(py.outputs)"; return
            }
        }
        let xs = (0..<outputWidth).map { EWATaps.position($0, inputCount: width, outputCount: outputWidth, offset: offset.x) }
        let ys = (0..<outputHeight).map { EWATaps.position($0, inputCount: height, outputCount: outputHeight, offset: offset.y) }
        guard EWAShaderSource.fitsWindow(xs.map(\.base), half: taps.half), EWAShaderSource.fitsWindow(ys.map(\.base), half: taps.half) else {
            throw EWAPlaneScaler.Failure("EWA taps overflow the any-ratio kernel's window")
        }
        let mem = EWAShaderSource.generalMemory(chroma: chroma)
        guard mem <= memoryLimit else { throw EWAPlaneScaler.Failure("EWA kernel needs \(mem) bytes of threadgroup memory, the GPU has \(memoryLimit)") }
        pipeline = try EWAPipelines.shared.general(device: device, chroma: chroma, antiringing: taps.antiringing > 0, sigmoid: sigmoid, half: taps.half)
        let cut2 = taps.cutRadius * taps.cutRadius, count = EWATaps.tableCount, raw = taps.squaredDistanceTable(count: count)
        // Pack (w[i], w[i+1] - w[i]) so each tap does one float2 L1 load + FMA with zero TG LUT copy.
        let pairs: [SIMD2<Float>] = (0..<count).map { SIMD2(raw[$0], raw[min($0 + 1, count - 1)] - raw[$0]) }
        let params = EWAGeneralParams(cut2: Float(cut2), zero2: Float(taps.zeroRadius * taps.zeroRadius), tableScale: Float(Double(count - 1) / cut2), tableLast: UInt32(count - 1), antiringing: Float(taps.antiringing))
        buffers = [try MetalFrameIO.makeBuffer(device, [params], label: "EWA buffer"), try MetalFrameIO.makeBuffer(device, pairs, label: "EWA buffer"),
                   try MetalFrameIO.makeBuffer(device, xs.map { Int32($0.base) }, label: "EWA buffer"), try MetalFrameIO.makeBuffer(device, xs.map { Float($0.frac) }, label: "EWA buffer"),
                   try MetalFrameIO.makeBuffer(device, ys.map { Int32($0.base) }, label: "EWA buffer"), try MetalFrameIO.makeBuffer(device, ys.map { Float($0.frac) }, label: "EWA buffer")]
        let tile = EWAShaderSource.generalTile
        threads = MTLSize(width: tile, height: tile, depth: 1)
        groups = MTLSize(width: (outputWidth + tile - 1) / tile, height: (outputHeight + tile - 1) / tile, depth: 1)
        kind = "any ratio"
    }

    func encode(_ enc: MTLComputeCommandEncoder, uniforms: inout EWAUniforms, from src: MTLTexture, to dst: MTLTexture) {
        enc.setComputePipelineState(pipeline); enc.setBytes(&uniforms, length: MemoryLayout<EWAUniforms>.size, index: 0)
        for (i, b) in buffers.enumerated() { enc.setBuffer(b, offset: 0, index: i + 1) }
        enc.setTexture(src, index: 0); enc.setTexture(dst, index: 1)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
    }
}

struct EWAPeriodicPlan {
    struct Phase { var baseX: Int, baseY: Int, taps: [EWATaps.Tap] }
    let period: (x: (inputs: Int, outputs: Int), y: (inputs: Int, outputs: Int))
    let cells: (x: Int, y: Int), phases: [Phase], tileOrigin: (x: Int, y: Int), tileSize: (width: Int, height: Int)
    func memory(chroma: Bool) -> Int { tileSize.width * tileSize.height * (chroma ? 8 : 4) }

    init(taps: EWATaps, period: ((inputs: Int, outputs: Int), (inputs: Int, outputs: Int)),
         width: Int, height: Int, outputWidth: Int, outputHeight: Int, offset: (x: Double, y: Double)) {
        self.period = (period.0, period.1); cells = (period.0.outputs <= 2 ? 16 : 8, period.1.outputs <= 2 ? 16 : 8)
        let mx = outputWidth / period.0.outputs / 2, my = outputHeight / period.1.outputs / 2
        var phases: [Phase] = []
        for iy in 0..<period.1.outputs {
            let y = EWATaps.position(my * period.1.outputs + iy, inputCount: height, outputCount: outputHeight, offset: offset.y)
            for ix in 0..<period.0.outputs {
                let x = EWATaps.position(mx * period.0.outputs + ix, inputCount: width, outputCount: outputWidth, offset: offset.x)
                phases.append(Phase(baseX: x.base - mx * period.0.inputs, baseY: y.base - my * period.1.inputs, taps: taps.taps(fracX: x.frac, fracY: y.frac)))
            }
        }
        self.phases = phases
        let minX = phases.map(\.baseX).min()!, maxX = phases.map(\.baseX).max()!, minY = phases.map(\.baseY).min()!, maxY = phases.map(\.baseY).max()!
        tileOrigin = (minX - (taps.half - 1), minY - (taps.half - 1))
        tileSize = ((cells.0 - 1) * period.0.inputs + maxX - minX + 2 * taps.half, (cells.1 - 1) * period.1.inputs + maxY - minY + 2 * taps.half)
    }
}

/// Bounded process-wide EWA pipeline cache (32 periodic cap) with 60 s failure backoff.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class EWAPipelines: @unchecked Sendable {
    static let shared = EWAPipelines()
    private static let maxPeriodicPipelines = 32, failureRetryInterval: Duration = .seconds(60)
    private let lock = NSLock()
    private var pipelines: [String: MTLComputePipelineState] = [:], periodicOrder: [String] = []
    private var libraries: [String: MTLLibrary] = [:], failures: [String: (error: Error, at: ContinuousClock.Instant)] = [:]

    private func checked(_ p: MTLComputePipelineState, threads: Int, device: MTLDevice) throws -> MTLComputePipelineState {
        guard p.maxTotalThreadsPerThreadgroup >= threads else { throw EWAPlaneScaler.Failure("EWA kernel takes \(p.maxTotalThreadsPerThreadgroup) threads per group, needs \(threads)") }
        guard p.staticThreadgroupMemoryLength <= device.maxThreadgroupMemoryLength else { throw EWAPlaneScaler.Failure("EWA kernel needs \(p.staticThreadgroupMemoryLength) bytes of threadgroup memory, the GPU has \(device.maxThreadgroupMemoryLength)") }
        return p
    }

    private func cached(key: String, periodic: Bool = false, build: () throws -> MTLComputePipelineState) throws -> MTLComputePipelineState {
        try lock.withLock {
            if let p = pipelines[key] { return p }
            if let f = failures[key], f.at.duration(to: .now) < Self.failureRetryInterval { throw f.error }
            do {
                let p = try build()
                if periodic {
                    while periodicOrder.count >= Self.maxPeriodicPipelines { pipelines.removeValue(forKey: periodicOrder.removeFirst()) }
                    periodicOrder.append(key)
                }
                pipelines[key] = p; failures.removeValue(forKey: key); return p
            } catch let error as EWAPlaneScaler.Failure { failures[key] = (error, .now); throw error }
            catch { let w = EWAPlaneScaler.Failure("EWA kernel not built", underlying: error); failures[key] = (w, .now); throw w }
        }
    }

    func periodic(device: MTLDevice, source: String, threads: Int) throws -> MTLComputePipelineState {
        try cached(key: "\(device.registryID)\n\(source)", periodic: true) {
            let lib = try device.makeLibrary(source: source, options: nil)
            guard let fn = lib.makeFunction(name: "ewaPeriodic") else { throw EWAPlaneScaler.Failure("EWA kernel missing") }
            return try checked(try device.makeComputePipelineState(function: fn), threads: threads, device: device)
        }
    }

    func border(device: MTLDevice) throws -> MTLComputePipelineState {
        try cached(key: "\(device.registryID) border") {
            let lib = try device.makeLibrary(source: EWAShaderSource.border, options: nil)
            guard let fn = lib.makeFunction(name: "ewaBorder") else { throw EWAPlaneScaler.Failure("EWA border kernel missing") }
            return try device.makeComputePipelineState(function: fn)
        }
    }

    func general(device: MTLDevice, chroma: Bool, antiringing: Bool, sigmoid: Bool, half: Int) throws -> MTLComputePipelineState {
        try cached(key: "\(device.registryID) general \(chroma) \(antiringing) \(sigmoid) \(half)") {
            let libKey = "\(device.registryID) \(half)"
            let lib: MTLLibrary
            if let l = libraries[libKey] { lib = l } else { lib = try device.makeLibrary(source: EWAShaderSource.general(half: half), options: nil); libraries[libKey] = lib }
            let c = MTLFunctionConstantValues(); var ar = antiringing, sig = sigmoid
            c.setConstantValue(&ar, type: .bool, index: 0); c.setConstantValue(&sig, type: .bool, index: 1)
            let fn = try lib.makeFunction(name: chroma ? "ewaGeneralChroma" : "ewaGeneralLuma", constantValues: c), tile = EWAShaderSource.generalTile
            return try checked(try device.makeComputePipelineState(function: fn), threads: tile * tile, device: device)
        }
    }
}

enum EWAShaderSource {
    static let generalTile = 16, generalWindow = 32
    static func generalMemory(chroma: Bool) -> Int { generalWindow * generalWindow * (chroma ? 8 : 4) }
    static func fitsWindow(_ bases: [Int], half: Int) -> Bool {
        stride(from: 0, to: bases.count, by: generalTile).allSatisfy { i0 in bases[min(i0 + generalTile, bases.count) - 1] - bases[i0] + 2 * half <= generalWindow }
    }

    static let common = """
    #include <metal_stdlib>
    using namespace metal;
    struct EWAUniforms { uint originX; uint originY; uint width; uint height; uint outWidth; uint outHeight; uint outX; uint outY; float toWork; float workOffset; float span; float low; float codeScale; float maxCode; };
    constant float kSigCenter = \(String(format: "%.9ef", EWATaps.sigmoidCenter)), kSigSlope = \(String(format: "%.9ef", EWATaps.sigmoidSlope));
    constant float kSigOffset = \(String(format: "%.9ef", EWATaps.sigmoidOffset)), kSigScale = \(String(format: "%.9ef", EWATaps.sigmoidScale));
    template <typename T> static inline T sigmoidize(T x) { return kSigCenter - log(1.0f / (clamp(x, 0.0f, 1.0f) * kSigScale + kSigOffset) - 1.0f) / kSigSlope; }
    template <typename T> static inline T desigmoidize(T y) { return (1.0f / (1.0f + exp(kSigSlope * (kSigCenter - y))) - kSigOffset) / kSigScale; }
    static inline float lanes(float4 v, float) { return v.x; }
    static inline float2 lanes(float4 v, float2) { return v.xy; }
    static inline float4 widen(float v) { return float4(v, 0, 0, 1); }
    static inline float4 widen(float2 v) { return float4(v, 0, 1); }
    template <typename T> static inline T pow32(T x) { x *= x; x *= x; x *= x; x *= x; return x * x; }
    template <typename T> struct Antiring {
        T alo = T(0), ahi = T(0), slo = T(0), shi = T(0);
        void add(T c, float w) { T cl = T(1.0f) - c, wl = w * pow32(cl + 0.1f), wh = w * pow32(c + 0.1f); alo += wl * cl; slo += wl; ahi += wh * c; shi += wh; }
        T apply(T acc, float s) { T lo = T(1.0f) - alo / slo, hi = ahi / shi; return acc + (select(clamp(acc, lo, hi), T(0.5f) * (lo + hi), lo > hi) - acc) * s; }
    };
    template <typename T> static inline T load(texture2d<float, access::read> src, constant EWAUniforms &u, int2 at, bool sig) {
        T v = lanes(src.read(uint2(u.originX, u.originY) + uint2(clamp(at, int2(0), int2(int(u.width) - 1, int(u.height) - 1)))), T(0)) * u.toWork + u.workOffset;
        return sig ? sigmoidize(v) : v;
    }
    template <typename T> static inline float4 store(T acc, constant EWAUniforms &u, bool sig) {
        if (sig) { acc = desigmoidize(acc); }
        return widen(clamp(rint(acc * u.span + u.low), 0.0f, u.maxCode) / u.codeScale);
    }
    """

    static let border = """
    #include <metal_stdlib>
    using namespace metal;
    struct EWABorder { float4 value; uint skipFrom; uint skip; uint vertical; uint gridWidth; uint gridHeight; };
    kernel void ewaBorder(constant EWABorder &b [[buffer(0)]], texture2d<float, access::write> dst [[texture(0)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= b.gridWidth || gid.y >= b.gridHeight) { return; }
        uint2 at = gid; if (b.vertical != 0) { at.y += at.y >= b.skipFrom ? b.skip : 0; } else { at.x += at.x >= b.skipFrom ? b.skip : 0; }
        if (at.x < dst.get_width() && at.y < dst.get_height()) { dst.write(b.value, at); }
    }
    """

    static func general(half: Int) -> String { common + """
    constant bool kAntiring [[function_constant(0)]];
    constant bool kSigmoid [[function_constant(1)]];
    struct EWAGeneral { float cut2; float zero2; float tableScale; uint tableLast; float antiringing; };
    #define kHalf \(half)
    #define TILE \(generalTile)
    #define MAXWIN \(generalWindow)
    template <typename T>
    static void ewaGeneral(constant EWAUniforms &u, constant EWAGeneral &g, device const float2 *table,
                           constant int *baseX, constant float *fracX, constant int *baseY, constant float *fracY,
                           texture2d<float, access::read> src, texture2d<float, access::write> dst, threadgroup T *tile, uint2 tid, uint2 tgid) {
        const uint2 o0 = tgid * TILE, o1 = min(o0 + (TILE - 1), uint2(u.outWidth - 1, u.outHeight - 1));
        const int2 org = int2(baseX[o0.x], baseY[o0.y]) - (kHalf - 1);
        const int tw = baseX[o1.x] - baseX[o0.x] + 2 * kHalf, th = baseY[o1.y] - baseY[o0.y] + 2 * kHalf;
        for (int ty = int(tid.y); ty < th; ty += TILE) { for (int tx = int(tid.x); tx < tw; tx += TILE) { tile[ty * tw + tx] = load<T>(src, u, org + int2(tx, ty), kSigmoid); } }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        const uint2 o = o0 + tid; if (o.x >= u.outWidth || o.y >= u.outHeight) { return; }
        const int2 b = int2(baseX[o.x], baseY[o.y]) - (kHalf - 1) - org;
        const float fx = fracX[o.x], fy = fracY[o.y], cx = float(kHalf - 1) + fx;
        float ex2[2 * kHalf];
        #pragma unroll
        for (int gx = 0; gx < 2 * kHalf; gx++) { float e = float(gx - (kHalf - 1)) - fx; ex2[gx] = e * e; }
        T acc = T(0); float wsum = 0; Antiring<T> ar;
        for (int gy = 0; gy < 2 * kHalf; gy++) {
            const float ey = float(gy - (kHalf - 1)) - fy, ey2 = ey * ey; if (ey2 >= g.cut2) { continue; }
            const float r = sqrt(g.cut2 - ey2);
            const int gx0 = max(0, int(floor(cx - r))), gx1 = min(2 * kHalf - 1, int(ceil(cx + r)));
            threadgroup const T *row = tile + (b.y + gy) * tw + b.x;
            for (int gx = gx0; gx <= gx1; gx++) {
                const float d2 = ex2[gx] + ey2; if (d2 >= g.cut2) { continue; }
                const float t = d2 * g.tableScale; const uint i = min(uint(t), g.tableLast - 1);
                const float2 td = table[i]; const float w = fma(td.y, t - float(i), td.x);
                const T c = row[gx]; acc += w * c; wsum += w;
                if (kAntiring && w > 0.0f && d2 <= g.zero2) { ar.add(c, w); }
            }
        }
        acc /= wsum; if (kAntiring) { acc = ar.apply(acc, g.antiringing); }
        dst.write(store(acc, u, kSigmoid), o + uint2(u.outX, u.outY));
    }
    kernel void ewaGeneralLuma(constant EWAUniforms &u [[buffer(0)]], constant EWAGeneral &g [[buffer(1)]], device const float2 *tb [[buffer(2)]],
                               constant int *bX [[buffer(3)]], constant float *fX [[buffer(4)]], constant int *bY [[buffer(5)]], constant float *fY [[buffer(6)]],
                               texture2d<float, access::read> s [[texture(0)]], texture2d<float, access::write> d [[texture(1)]], uint2 tid [[thread_position_in_threadgroup]], uint2 tgid [[threadgroup_position_in_grid]]) {
        threadgroup float tile[MAXWIN * MAXWIN]; ewaGeneral<float>(u, g, tb, bX, fX, bY, fY, s, d, tile, tid, tgid);
    }
    kernel void ewaGeneralChroma(constant EWAUniforms &u [[buffer(0)]], constant EWAGeneral &g [[buffer(1)]], device const float2 *tb [[buffer(2)]],
                                 constant int *bX [[buffer(3)]], constant float *fX [[buffer(4)]], constant int *bY [[buffer(5)]], constant float *fY [[buffer(6)]],
                                 texture2d<float, access::read> s [[texture(0)]], texture2d<float, access::write> d [[texture(1)]], uint2 tid [[thread_position_in_threadgroup]], uint2 tgid [[threadgroup_position_in_grid]]) {
        threadgroup float2 tile[MAXWIN * MAXWIN]; ewaGeneral<float2>(u, g, tb, bX, fX, bY, fY, s, d, tile, tid, tgid);
    }
    """ }

    static func periodic(_ plan: EWAPeriodicPlan, taps: EWATaps, chroma: Bool, sigmoid: Bool) -> String {
        let T = chroma ? "float2" : "float", (cx, cy) = plan.cells, (tw, th) = plan.tileSize
        let (px, qx) = plan.period.x, (py, qy) = plan.period.y, ar = taps.antiringing > 0
        func f(_ v: Double) -> String { String(format: "%.9ef", v) }
        var s = common + """
        kernel void ewaPeriodic(constant EWAUniforms &u [[buffer(0)]], texture2d<float, access::read> src [[texture(0)]],
                                texture2d<float, access::write> dst [[texture(1)]], uint2 tid [[thread_position_in_threadgroup]], uint2 tgid [[threadgroup_position_in_grid]]) {
            threadgroup \(T) tile[\(tw * th)];
            const int2 org = int2(tgid) * int2(\(cx * px), \(cy * py)) + int2(\(plan.tileOrigin.x), \(plan.tileOrigin.y));
            for (int ty = int(tid.y); ty < \(th); ty += \(cy)) { for (int tx = int(tid.x); tx < \(tw); tx += \(cx)) { tile[ty * \(tw) + tx] = load<\(T)>(src, u, org + int2(tx, ty), \(sigmoid)); } }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            const uint2 cell = tgid * uint2(\(cx), \(cy)) + tid; if (cell.x * \(qx) >= u.outWidth || cell.y * \(qy) >= u.outHeight) { return; }
            threadgroup const \(T) *t0 = tile + int(tid.y) * \(py * tw) + int(tid.x) * \(px);
            const uint2 out = cell * uint2(\(qx), \(qy)) + uint2(u.outX, u.outY);\n
        """
        for (index, phase) in plan.phases.enumerated() {
            s += "{\(T) acc = \(T)(0);" + (ar ? " Antiring<\(T)> ar;" : "") + "\n"
            for tap in phase.taps {
                let read = "t0[\((phase.baseY + tap.dy - plan.tileOrigin.y) * tw + phase.baseX + tap.dx - plan.tileOrigin.x)]"
                if ar && tap.antiringing { s += "{\(T) c = \(read); acc += \(f(tap.weight)) * c; ar.add(c, \(f(tap.weight)));}\n" }
                else { s += "acc += \(f(tap.weight)) * \(read);\n" }
            }
            if ar { s += "acc = ar.apply(acc, \(f(taps.antiringing)));\n" }
            s += "dst.write(store(acc, u, \(sigmoid)), out + uint2(\(index % qx), \(index / qx)));}\n"
        }
        return s + "}\n"
    }
}
#endif
