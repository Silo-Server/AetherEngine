#if !targetEnvironment(simulator)
import CoreVideo
import Foundation
import Metal

/// Fused single-pass separable Lanczos-3 plane scaler (AE#1225): 32x64 (or 32x32 on 16 KB A10X) tiles keep
/// row intermediates in threadgroup float32 memory; luma and chroma dispatch concurrently on one encoder.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LanczosPlaneScaler {
    typealias Failure = MetalStageError
    let sourceWidth: Int, sourceHeight: Int, targetWidth: Int, targetHeight: Int
    private let device: MTLDevice, queue: MTLCommandQueue, kernels: LanczosKernels, io: MetalFrameIO
    private let lumaRows: MTLBuffer, lumaColumns: MTLBuffer
    private var chromaTaps: [ChromaSiting: (rows: MTLBuffer, columns: MTLBuffer)] = [:], outputPool = MetalPixelBufferPool()
    static let supportedFormats = MetalFrameIO.supported420Formats

    init(device: MTLDevice, queue: MTLCommandQueue, sourceWidth: Int, sourceHeight: Int,
         targetWidth: Int, targetHeight: Int, io: MetalFrameIO? = nil, tileHeight: Int? = nil) throws {
        guard targetWidth % 2 == 0, targetHeight % 2 == 0 else { throw Failure("odd target size") }
        guard let lx = LanczosTaps(inputCount: sourceWidth, outputCount: targetWidth),
              let ly = LanczosTaps(inputCount: sourceHeight, outputCount: targetHeight)
        else { throw Failure("Lanczos \(sourceWidth)x\(sourceHeight) -> \(targetWidth)x\(targetHeight) is not an upscale") }
        do { kernels = try LanczosKernels.shared(for: device, tileHeight: tileHeight) }
        catch { throw Failure("Lanczos kernels not built", underlying: error) }
        guard let io = io ?? MetalFrameIO(device: device) else { throw Failure("no Metal texture cache") }
        guard Self.fitsTile(ly, height: kernels.tileHeight) else { throw Failure("Lanczos luma rows overflow the tile") }
        lumaRows = try MetalFrameIO.makeBuffer(device, lx.table, label: "tap buffer")
        lumaColumns = try MetalFrameIO.makeBuffer(device, ly.table, label: "tap buffer")
        self.device = device; self.queue = queue; self.io = io
        self.sourceWidth = sourceWidth; self.sourceHeight = sourceHeight; self.targetWidth = targetWidth; self.targetHeight = targetHeight
        _ = try chromaTaps(for: .left)
    }

    static func fitsTile(_ columns: LanczosTaps, height: Int) -> Bool {
        stride(from: 0, to: columns.outputCount, by: height).allSatisfy { y0 in
            columns.taps(at: min(y0 + height, columns.outputCount) - 1).first - columns.taps(at: y0).first <= height
        }
    }

    private func chromaTaps(for siting: ChromaSiting) throws -> (rows: MTLBuffer, columns: MTLBuffer) {
        if let taps = chromaTaps[siting] { return taps }
        let off = siting.chromaOffset
        guard let x = LanczosTaps(inputCount: (sourceWidth + 1) / 2, outputCount: targetWidth / 2, offset: off.x),
              let y = LanczosTaps(inputCount: (sourceHeight + 1) / 2, outputCount: targetHeight / 2, offset: off.y)
        else { throw Failure("Lanczos chroma is not an upscale") }
        guard Self.fitsTile(y, height: kernels.tileHeight) else { throw Failure("Lanczos chroma rows overflow the tile") }
        let taps = (try MetalFrameIO.makeBuffer(device, x.table, label: "tap buffer"), try MetalFrameIO.makeBuffer(device, y.table, label: "tap buffer"))
        chromaTaps[siting] = taps; return taps
    }

    func encode(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion) throws -> (output: CVPixelBuffer, work: EncodedGPUWork) {
        io.flush()
        let (format, tenBit, _) = try MetalFrameIO.validate420(input, width: picture.width, height: picture.height, expected: (sourceWidth, sourceHeight), owner: "scaler")
        let chromaTaps = try chromaTaps(for: ChromaSiting.of(input))
        let output = try outputPool.buffer(width: targetWidth, height: targetHeight, format: format), lease = io.lease()
        let (iy, ic) = try io.twoPlanes(input, tenBit: tenBit, in: lease), (oy, oc) = try io.twoPlanes(output, tenBit: tenBit, in: lease)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder(dispatchType: .concurrent) else { throw Failure("no command buffer") }
        let codeScale: Float = tenBit ? 65535.0 / 64.0 : 255, maxCode: Float = tenBit ? 1023 : 255
        var luma = LanczosRegion(originX: UInt32(picture.x), originY: UInt32(picture.y), width: UInt32(picture.width), height: UInt32(picture.height),
                                 codeScale: codeScale, maxCode: maxCode, rowsHeight: UInt32(sourceHeight), outWidth: UInt32(targetWidth), outHeight: UInt32(targetHeight))
        var chroma = LanczosRegion(originX: UInt32(picture.x / 2), originY: UInt32(picture.y / 2),
                                   width: UInt32(min((picture.width + 1) / 2, ic.width - picture.x / 2)),
                                   height: UInt32(min((picture.height + 1) / 2, ic.height - picture.y / 2)),
                                   codeScale: codeScale, maxCode: maxCode, rowsHeight: UInt32((sourceHeight + 1) / 2),
                                   outWidth: UInt32(targetWidth / 2), outHeight: UInt32(targetHeight / 2))
        plane(enc, kernels.luma, rows: lumaRows, columns: lumaColumns, region: &luma, from: iy, to: oy)
        plane(enc, kernels.chroma, rows: chromaTaps.rows, columns: chromaTaps.columns, region: &chroma, from: ic, to: oc)
        enc.endEncoding()
        return (output, MetalFrameIO.work(cb, lease: lease))
    }

    private func plane(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, rows: MTLBuffer,
                       columns: MTLBuffer, region: inout LanczosRegion, from src: MTLTexture, to dst: MTLTexture) {
        enc.setComputePipelineState(pipeline); enc.setTexture(src, index: 0); enc.setTexture(dst, index: 1)
        enc.setBuffer(rows, offset: 0, index: 0); enc.setBuffer(columns, offset: 0, index: 1)
        enc.setBytes(&region, length: MemoryLayout<LanczosRegion>.size, index: 2)
        let tw = LanczosKernels.tileWidth, th = kernels.tileHeight
        enc.dispatchThreadgroups(MTLSize(width: (Int(region.outWidth) + tw - 1) / tw, height: (Int(region.outHeight) + th - 1) / th, depth: 1),
                                 threadsPerThreadgroup: LanczosKernels.threads)
    }
}

struct LanczosRegion { var originX: UInt32, originY: UInt32, width: UInt32, height: UInt32, codeScale: Float, maxCode: Float, rowsHeight: UInt32, outWidth: UInt32, outHeight: UInt32 }

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LanczosKernels: @unchecked Sendable {
    let luma: MTLComputePipelineState, chroma: MTLComputePipelineState, tileHeight: Int
    static let tileWidth = 32, threads = MTLSize(width: tileWidth, height: 8, depth: 1)
    private static let caches = [64: MetalPipelineCache<LanczosKernels>(), 32: MetalPipelineCache<LanczosKernels>()]
    private init(luma: MTLComputePipelineState, chroma: MTLComputePipelineState, tileHeight: Int) { self.luma = luma; self.chroma = chroma; self.tileHeight = tileHeight }
    static func tileHeight(for device: MTLDevice) -> Int { (64 + 6) * tileWidth * MemoryLayout<SIMD2<Float>>.size <= device.maxThreadgroupMemoryLength ? 64 : 32 }

    static func shared(for device: MTLDevice, tileHeight: Int? = nil) throws -> LanczosKernels {
        let h = tileHeight ?? Self.tileHeight(for: device)
        guard let cache = caches[h] else { throw LanczosPlaneScaler.Failure("no Lanczos tile height \(h)") }
        return try cache.resolve(device: device) {
            let lib = try device.makeLibrary(source: LanczosShaderSource.source(tileWidth: tileWidth, tileHeight: h, threadRows: threads.height), options: nil)
            guard let l = lib.makeFunction(name: "lanczosLuma"), let c = lib.makeFunction(name: "lanczosChroma") else { throw LanczosPlaneScaler.Failure("Lanczos kernels missing") }
            let ps = (try device.makeComputePipelineState(function: l), try device.makeComputePipelineState(function: c)), needed = threads.width * threads.height
            guard ps.0.maxTotalThreadsPerThreadgroup >= needed, ps.1.maxTotalThreadsPerThreadgroup >= needed else { throw LanczosPlaneScaler.Failure("Lanczos kernels take fewer than \(needed) threads per group") }
            let mem = max(ps.0.staticThreadgroupMemoryLength, ps.1.staticThreadgroupMemoryLength)
            guard mem <= device.maxThreadgroupMemoryLength else { throw LanczosPlaneScaler.Failure("Lanczos kernels need \(mem) bytes of threadgroup memory, the GPU has \(device.maxThreadgroupMemoryLength)") }
            return LanczosKernels(luma: ps.0, chroma: ps.1, tileHeight: h)
        }
    }
}

enum LanczosShaderSource {
    static func source(tileWidth: Int, tileHeight: Int, threadRows: Int) -> String { """
    #include <metal_stdlib>
    using namespace metal;
    struct LanczosTap { float first; float w[6]; float pad; };
    struct LanczosRegion { uint originX; uint originY; uint width; uint height; float codeScale; float maxCode; uint rowsHeight; uint outWidth; uint outHeight; };
    constant int TW = \(tileWidth), TH = \(tileHeight), TY = \(threadRows);
    template <typename T> inline T channels(float4 v);
    template <> inline float channels<float>(float4 v) { return v.x; }
    template <> inline float2 channels<float2>(float4 v) { return v.xy; }
    inline float4 widen(float v) { return float4(v, 0, 0, 0); }
    inline float4 widen(float2 v) { return float4(v, 0, 0); }
    template <typename T>
    inline void lanczosPlane(constant LanczosTap *rowTaps, constant LanczosTap *colTaps, constant LanczosRegion &r,
                             texture2d<float, access::read> src, texture2d<float, access::write> dst, threadgroup T *tile, uint2 tid, uint2 tg) {
        int y0 = int(tg.y) * TH; if (y0 >= int(r.outHeight)) { return; }
        int yEnd = min(y0 + TH, int(r.outHeight)) - 1, tFirst = int(colTaps[y0].first), nRows = int(colTaps[yEnd].first) + 6 - tFirst;
        int x = int(tg.x) * TW + int(tid.x), lastX = int(r.width) - 1, lastRow = int(r.rowsHeight) - 1;
        if (x < int(r.outWidth)) {
            constant LanczosTap &t = rowTaps[x]; int first = int(t.first);
            for (int j = int(tid.y); j < nRows; j += TY) {
                uint y = r.originY + min(uint(clamp(tFirst + j, 0, lastRow)), r.height - 1); T acc = T(0.0);
                for (int k = 0; k < 6; k++) { acc += t.w[k] * channels<T>(src.read(uint2(r.originX + uint(clamp(first + k, 0, lastX)), y))); }
                tile[j * TW + int(tid.x)] = acc;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (x >= int(r.outWidth)) { return; }
        for (int oy = y0 + int(tid.y); oy <= yEnd; oy += TY) {
            constant LanczosTap &t = colTaps[oy]; int base = int(t.first) - tFirst; T acc = T(0.0);
            for (int k = 0; k < 6; k++) { acc += t.w[k] * tile[(base + k) * TW + int(tid.x)]; }
            dst.write(widen(clamp(rint(acc * r.codeScale), 0.0, r.maxCode) / r.codeScale), uint2(x, oy));
        }
    }
    kernel void lanczosLuma(constant LanczosTap *rT [[buffer(0)]], constant LanczosTap *cT [[buffer(1)]], constant LanczosRegion &r [[buffer(2)]],
                            texture2d<float, access::read> s [[texture(0)]], texture2d<float, access::write> d [[texture(1)]], uint2 tid [[thread_position_in_threadgroup]], uint2 tg [[threadgroup_position_in_grid]]) {
        threadgroup float tile[(TH + 6) * TW]; lanczosPlane<float>(rT, cT, r, s, d, tile, tid, tg);
    }
    kernel void lanczosChroma(constant LanczosTap *rT [[buffer(0)]], constant LanczosTap *cT [[buffer(1)]], constant LanczosRegion &r [[buffer(2)]],
                              texture2d<float, access::read> s [[texture(0)]], texture2d<float, access::write> d [[texture(1)]], uint2 tid [[thread_position_in_threadgroup]], uint2 tg [[threadgroup_position_in_grid]]) {
        threadgroup float2 tile[(TH + 6) * TW]; lanczosPlane<float2>(rT, cT, r, s, d, tile, tid, tg);
    }
    """ }
}
#endif
