import CoreVideo
import Foundation

/// Y'CbCr color matrix from a pixel buffer tag; untagged and unrecognised (SMPTE 240M) default to BT.709.
enum UpscaleMatrix: Equatable, Sendable {
    case bt601, bt709, bt2020
    var kr: Float { switch self { case .bt601: 0.299; case .bt709: 0.2126; case .bt2020: 0.2627 } }
    var kb: Float { switch self { case .bt601: 0.114; case .bt709: 0.0722; case .bt2020: 0.0593 } }
    static func of(_ buffer: CVPixelBuffer) -> UpscaleMatrix {
        guard let tag = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String else { return .bt709 }
        if tag == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String { return .bt601 }
        if tag == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String { return .bt2020 }
        return .bt709
    }
}

/// Layout matches `UpscaleColorParams` in `UpscaleShaderSource`.
struct UpscaleColorParams: Equatable {
    var videoRange: UInt32, kr: Float, kb: Float, sitingX: Float, sitingY: Float
    init(videoRange: Bool, matrix: UpscaleMatrix, siting: ChromaSiting) {
        self.videoRange = videoRange ? 1 : 0; kr = matrix.kr; kb = matrix.kb; sitingX = siting.x; sitingY = siting.y
    }
}

/// Shared Y'CbCr <-> RGB math for `FrameChain` and MetalFX color conversion (replaces `UpscaleShaderSource.swift`).
enum UpscaleShaderSource {
    static let ycbcrMath = """
    inline float3 ycbcrToRGB(float y, float2 c, float kr, float kb) {
        float kg = 1.0 - kr - kb, r = y + 2.0 * (1.0 - kr) * c.y, b = y + 2.0 * (1.0 - kb) * c.x;
        return float3(r, (y - kr * r - kb * b) / kg, b);
    }
    inline float3 rgbToYCbCr(float3 rgb, float kr, float kb) {
        float y = dot(rgb, float3(kr, 1.0 - kr - kb, kb));
        return float3(y, (rgb.b - y) / (2.0 * (1.0 - kb)), (rgb.r - y) / (2.0 * (1.0 - kr)));
    }
    """
    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct UpscaleColorParams { uint videoRange; float kr; float kb; float sitingX; float sitingY; };
    \(ChromaSiting.shaderSource)
    \(ycbcrMath)
    inline float3 decodeNV12(float y, float2 c, constant UpscaleColorParams &p) {
        float yn = p.videoRange == 1 ? (y * 255.0 - 16.0) / 219.0 : y;
        float2 cn = p.videoRange == 1 ? (c * 255.0 - 128.0) / 224.0 : (c - 128.0 / 255.0);
        return saturate(ycbcrToRGB(yn, cn, p.kr, p.kb));
    }
    inline float3 encodeNV12(float3 rgb, constant UpscaleColorParams &p) {
        float3 v = rgbToYCbCr(rgb, p.kr, p.kb);
        return p.videoRange == 1 ? float3((16.0 + 219.0 * v.x) / 255.0, (128.0 + 224.0 * v.y) / 255.0, (128.0 + 224.0 * v.z) / 255.0)
                                 : float3(v.x, v.y + 128.0 / 255.0, v.z + 128.0 / 255.0);
    }
    kernel void nv12ToRGBA(constant UpscaleColorParams &p [[buffer(0)]], texture2d<float, access::read> yTex [[texture(0)]],
                           texture2d<float, access::sample> cTex [[texture(1)]], texture2d<float, access::write> outTex [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
        constexpr sampler bilinear(coord::pixel, address::clamp_to_edge, filter::linear);
        float2 c = cTex.sample(bilinear, chromaSitingSamplePos(float2(gid), float2(p.sitingX, p.sitingY))).rg;
        outTex.write(float4(decodeNV12(yTex.read(gid).r, c, p), 1.0), gid);
    }
    kernel void rgbaToNV12(constant UpscaleColorParams &p [[buffer(0)]], texture2d<float, access::read> inTex [[texture(0)]],
                           texture2d<float, access::write> yTex [[texture(1)]], texture2d<float, access::write> cTex [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {
        uint2 base = gid * 2;
        if (base.x >= inTex.get_width() || base.y >= inTex.get_height()) { return; }
        float3 sum = float3(0.0);
        for (uint k = 0; k < 4; k++) {
            uint2 pos = base + uint2(k & 1, k >> 1); float3 rgb = inTex.read(pos).rgb;
            sum += rgb * chromaSitingWeight(float2(p.sitingX, p.sitingY), k);
            yTex.write(float4(encodeNV12(rgb, p).x, 0.0, 0.0, 1.0), pos);
        }
        float3 e = encodeNV12(sum, p); cTex.write(float4(e.y, e.z, 0.0, 1.0), gid);
    }
    """
}

#if !targetEnvironment(simulator)
import Metal

/// GPU processing chain over one decoded 4:2:0 frame (AE#957, AE#1039). Compiles only active stage pipelines;
/// fuses identity + single-tone-map same-size chains into one kernel (no 66 MB 4K RGB texture; 4-wide luma).
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class FrameChain {
    typealias Failure = MetalStageError
    private enum Mode {
        case roundTrip(normal: MTLComputePipelineState, wide: MTLComputePipelineState?, toneMap: FrameChainToneMapParams?)
        case pipeline(toRGB: MTLComputePipelineState, toYCbCr: MTLComputePipelineState?, rgb: MTLTexture)
    }

    let sourceWidth: Int, sourceHeight: Int, targetWidth: Int, targetHeight: Int
    private let queue: MTLCommandQueue, io: MetalFrameIO, stages: [any FrameChainStage]
    private var mode: Mode, outputPool = MetalPixelBufferPool()
    static let supportedFormats = MetalFrameIO.supported420Formats

    var isRoundTripOnly: Bool { if case .roundTrip = mode { true } else { false } }
    var outputColorVolume: FrameChainColorVolume { FrameChainColorVolume.ofChain(stages.map(\.outputColorVolume)) }

    init(device: MTLDevice, queue: MTLCommandQueue, sourceWidth: Int, sourceHeight: Int,
         targetWidth: Int, targetHeight: Int, stages: [any FrameChainStage], fusesRoundTrip: Bool = true,
         io: MetalFrameIO? = nil) throws {
        guard let io = io ?? MetalFrameIO(device: device) else { throw Failure("no Metal texture cache") }
        guard targetWidth % 2 == 0, targetHeight % 2 == 0 else { throw Failure("odd target size") }
        let kernels = FrameChainKernels.shared(for: device)
        self.queue = queue; self.io = io; self.stages = stages
        self.sourceWidth = sourceWidth; self.sourceHeight = sourceHeight
        self.targetWidth = targetWidth; self.targetHeight = targetHeight
        let toneMaps = stages.compactMap(\.fusedToneMap)
        let fused = fusesRoundTrip && toneMaps.count <= 1 && stages.allSatisfy { $0.isIdentity || $0.fusedToneMap != nil }
            && sourceWidth == targetWidth && sourceHeight == targetHeight
        do {
            if fused {
                let tm = toneMaps.first
                mode = .roundTrip(normal: try kernels.roundTrip(mapped: tm != nil, wide: false),
                                  wide: targetWidth % 4 == 0 ? try kernels.roundTrip(mapped: tm != nil, wide: true) : nil, toneMap: tm)
            } else {
                let toRGB = try kernels.toRGB(), rgb = try Self.texture(device, sourceWidth, sourceHeight)
                var size = (sourceWidth, sourceHeight)
                for (i, stage) in stages.enumerated() {
                    size = try stage.prepare(io: io, kernels: kernels, input: size, finalTarget: i == stages.count - 1 ? (targetWidth, targetHeight) : nil)
                }
                let toYCbCr = (stages.last as? LineArtStage)?.writesOutputDirectly == true ? nil : try kernels.toYCbCr()
                mode = .pipeline(toRGB: toRGB, toYCbCr: toYCbCr, rgb: rgb)
            }
        } catch let error as Failure { throw error }
        catch { throw Failure("chain kernels not built", underlying: error) }
    }

    static func texture(_ device: MTLDevice, _ width: Int, _ height: Int, pixelFormat: MTLPixelFormat = .rgba16Float) throws -> MTLTexture {
        try MetalFrameIO.privateTexture(device, width: width, height: height, format: pixelFormat)
    }

    /// Updates tone-map uniforms and output HDR10 volume in place without rebuilding the pixel pool or cache.
    func updateToneMap(curve: BT2390ToneCurve, source: HDR10StaticMetadata) {
        for case let tone as ToneMapStage in stages { tone.update(curve: curve, source: source) }
        if case let .roundTrip(n, w, tm) = mode, tm != nil { mode = .roundTrip(normal: n, wide: w, toneMap: FrameChainToneMapParams(curve)) }
    }

    func attach(from input: CVPixelBuffer, to output: CVPixelBuffer) { FrameChainOutputAttachments.carry(from: input, to: output, volume: outputColorVolume) }

    func process(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion) throws -> (CVPixelBuffer, Double) {
        let encoded = try encode(input, picture: picture)
        return (encoded.output, try encoded.work.commitAndWait())
    }

    func encode(_ input: CVPixelBuffer, picture: FrameUpscaler.PictureRegion) throws -> (output: CVPixelBuffer, work: EncodedGPUWork) {
        io.flush()
        let (format, tenBit, videoRange) = try MetalFrameIO.validate420(input, width: picture.width, height: picture.height, expected: (sourceWidth, sourceHeight), owner: "chain")
        var params = FrameChainColorParams(tenBit: tenBit, videoRange: videoRange, matrix: UpscaleMatrix.of(input),
                                           siting: ChromaSiting.of(input), origin: (picture.x, picture.y))
        let output = try outputPool.buffer(width: targetWidth, height: targetHeight, format: format)
        let (lumaFmt, chromaFmt) = MetalFrameIO.planeFormats(tenBit: tenBit)
        let wide = isRoundTripOnly && Self.roundTripIsWide(targetWidth: targetWidth, pictureX: picture.x)
        let wideFmt: MTLPixelFormat = tenBit ? .rgba16Unorm : .rgba8Unorm
        let lease = io.lease()
        let iy = try io.planeTexture(input, plane: 0, format: wide ? wideFmt : lumaFmt, widthDivisor: wide ? 4 : 1, in: lease)
        let ic = try io.planeTexture(input, plane: 1, format: chromaFmt, in: lease)
        let oy = try io.planeTexture(output, plane: 0, format: wide ? wideFmt : lumaFmt, widthDivisor: wide ? 4 : 1, in: lease)
        let oc = try io.planeTexture(output, plane: 1, format: wide ? wideFmt : chromaFmt, widthDivisor: wide ? 2 : 1, in: lease)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { throw Failure("no command buffer") }
        enc.setBytes(&params, length: MemoryLayout<FrameChainColorParams>.size, index: 0)
        switch mode {
        case let .pipeline(toRGB, toYCbCr, rgb):
            io.dispatch(enc, toRGB, textures: [iy, ic, rgb], grid: (sourceWidth, sourceHeight), maxHeight: 16)
            var current = rgb, written = false
            for (i, stage) in stages.enumerated() {
                if i == stages.count - 1 {
                    enc.setBytes(&params, length: MemoryLayout<FrameChainColorParams>.size, index: 0)
                    if stage.encodeFinal(enc, input: current, luma: oy, chroma: oc) { written = true; continue }
                }
                current = stage.encode(enc, input: current)
            }
            if !written, let toYCbCr {
                enc.setBytes(&params, length: MemoryLayout<FrameChainColorParams>.size, index: 0)
                io.dispatch(enc, toYCbCr, textures: [current, oy, oc], grid: (targetWidth / 2, targetHeight / 2), maxHeight: 16)
            }
        case let .roundTrip(normal, widePipe, toneMap):
            if var tm = toneMap { enc.setBytes(&tm, length: MemoryLayout<FrameChainToneMapParams>.size, index: 1) }
            if wide, let widePipe { io.dispatch(enc, widePipe, textures: [iy, ic, oy, oc], grid: (targetWidth / 4, targetHeight / 2), maxHeight: 16) }
            else { io.dispatch(enc, normal, textures: [iy, ic, oy, oc], grid: (targetWidth / 2, targetHeight / 2), maxHeight: 16) }
        }
        enc.endEncoding()
        return (output, MetalFrameIO.work(cb, lease: lease))
    }

    static func roundTripIsWide(targetWidth: Int, pictureX: Int) -> Bool { targetWidth % 4 == 0 && pictureX % 4 == 0 }
    static func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, textures: [MTLTexture], grid: (Int, Int), io: MetalFrameIO) {
        io.dispatch(encoder, pipeline, textures: textures, grid: grid, maxHeight: 16)
    }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
protocol FrameChainStage: AnyObject {
    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int)
    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture
    var isIdentity: Bool { get }
    func encodeFinal(_ encoder: MTLComputeCommandEncoder, input: MTLTexture, luma: MTLTexture, chroma: MTLTexture) -> Bool
    var outputColorVolume: FrameChainColorVolume { get }
    var fusedToneMap: FrameChainToneMapParams? { get }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
extension FrameChainStage {
    var isIdentity: Bool { false }
    var outputColorVolume: FrameChainColorVolume { .unchanged }
    var fusedToneMap: FrameChainToneMapParams? { nil }
    func encodeFinal(_ encoder: MTLComputeCommandEncoder, input: MTLTexture, luma: MTLTexture, chroma: MTLTexture) -> Bool { false }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class PassThroughStage: FrameChainStage {
    var isIdentity: Bool { true }
    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int) { input }
    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture { input }
}

/// BT.2390 PQ tone-map stage (AE#957); fuses into the single round-trip kernel when same-size.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class ToneMapStage: FrameChainStage {
    private(set) var curve: BT2390ToneCurve, outputColorVolume: FrameChainColorVolume
    private var params: FrameChainToneMapParams, prepared: (io: MetalFrameIO, pipeline: MTLComputePipelineState, output: MTLTexture)?
    var fusedToneMap: FrameChainToneMapParams? { params }
    init(curve: BT2390ToneCurve, source: HDR10StaticMetadata) {
        self.curve = curve; params = FrameChainToneMapParams(curve); outputColorVolume = .hdr10(curve.outputMetadata(from: source))
    }
    func update(curve: BT2390ToneCurve, source: HDR10StaticMetadata) {
        self.curve = curve; params = FrameChainToneMapParams(curve); outputColorVolume = .hdr10(curve.outputMetadata(from: source))
    }
    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int) {
        prepared = (io, try kernels.toneMap(), try FrameChain.texture(io.device, input.0, input.1)); return input
    }
    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture {
        guard let p = prepared else { return input }
        encoder.setBytes(&params, length: MemoryLayout<FrameChainToneMapParams>.size, index: 1)
        p.io.dispatch(encoder, p.pipeline, textures: [input, p.output], grid: (p.output.width, p.output.height), maxHeight: 16)
        return p.output
    }
}

/// Anime4K line-art stage (AE#1039): parameterized threadgroup-tiled convolutions + 2 ping-pong textures.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class LineArtStage: FrameChainStage {
    private struct Prepared {
        let io: MetalFrameIO, k: FrameChainKernels.LineArtPipelines, ping: MTLTexture, pong: MTLTexture
        let restored: MTLTexture?, statsRows: MTLTexture?, stats: MTLTexture?, output: MTLTexture?, clamped: MTLTexture?
    }

    let restores: Bool
    private(set) var writesOutputDirectly = false
    private var prepared: Prepared?
    init(restores: Bool = true) { self.restores = restores }

    func prepare(io: MetalFrameIO, kernels: FrameChainKernels, input: (Int, Int), finalTarget: (Int, Int)?) throws -> (Int, Int) {
        let direct = finalTarget.map { $0 == (input.0 * 2, input.1 * 2) } ?? false
        writesOutputDirectly = direct
        let k = try kernels.lineArt(restores: restores, direct: direct), dev = io.device
        prepared = Prepared(
            io: io, k: k, ping: try FrameChain.texture(dev, input.0, input.1), pong: try FrameChain.texture(dev, input.0, input.1),
            restored: restores ? try FrameChain.texture(dev, input.0, input.1) : nil,
            statsRows: restores ? try FrameChain.texture(dev, input.0, input.1, pixelFormat: .r16Float) : nil,
            stats: restores ? try FrameChain.texture(dev, input.0, input.1, pixelFormat: .r16Float) : nil,
            output: direct ? nil : try FrameChain.texture(dev, input.0 * 2, input.1 * 2),
            clamped: (!direct && restores) ? try FrameChain.texture(dev, input.0 * 2, input.1 * 2) : nil)
        return (input.0 * 2, input.1 * 2)
    }

    private func conv(_ enc: MTLComputeCommandEncoder, _ p: MTLComputePipelineState, _ weights: MTLBuffer,
                      layer: Int, src: MTLTexture, dst: MTLTexture, residual: MTLTexture? = nil) {
        enc.setComputePipelineState(p)
        enc.setTexture(src, index: 0); enc.setTexture(dst, index: 1); enc.setTexture(residual ?? src, index: 2)
        enc.setBuffer(weights, offset: layer * LineArtShaderSource.layerStride, index: 1)
        let tg = LineArtShaderSource.tileThreadgroup
        enc.dispatchThreadgroups(MetalFrameIO.threadgroupCount(grid: (dst.width, dst.height), threadgroup: tg), threadsPerThreadgroup: tg)
    }

    private func runNet(_ enc: MTLComputeCommandEncoder, _ p: Prepared, baseLayer: Int, src: MTLTexture,
                        lastDst: MTLTexture, residual: MTLTexture? = nil) {
        conv(enc, p.k.conv0, p.k.weights, layer: baseLayer, src: src, dst: p.ping)
        conv(enc, p.k.convCReLU, p.k.weights, layer: baseLayer + 1, src: p.ping, dst: p.pong)
        conv(enc, p.k.convCReLU, p.k.weights, layer: baseLayer + 2, src: p.pong, dst: p.ping)
        conv(enc, residual != nil ? p.k.convResidual! : p.k.convCReLU, p.k.weights, layer: baseLayer + 3, src: p.ping, dst: lastDst, residual: residual)
    }

    private func encodeNetworks(_ enc: MTLComputeCommandEncoder, _ p: Prepared, input: MTLTexture) -> (MTLTexture, MTLTexture) {
        var base = input
        if restores, let cs = p.k.clampStats, let sr = p.statsRows, let st = p.stats, let restored = p.restored {
            p.io.dispatch(enc, cs.0, textures: [input, sr], grid: (input.width, input.height), maxHeight: 16)
            p.io.dispatch(enc, cs.1, textures: [sr, st], grid: (input.width, input.height), maxHeight: 16)
            runNet(enc, p, baseLayer: 4, src: input, lastDst: restored, residual: input); base = restored
        }
        runNet(enc, p, baseLayer: 0, src: base, lastDst: p.pong); return (base, p.pong)
    }
    func encode(_ encoder: MTLComputeCommandEncoder, input: MTLTexture) -> MTLTexture {
        guard let p = prepared, let d2s = p.k.depthToSpace, let out = p.output else { return input }
        let (base, last) = encodeNetworks(encoder, p, input: input)
        p.io.dispatch(encoder, d2s, textures: [base, last, out], grid: (out.width, out.height), maxHeight: 16)
        guard restores, let apply = p.k.clampApply, let st = p.stats, let cl = p.clamped else { return out }
        p.io.dispatch(encoder, apply, textures: [out, st, cl], grid: (cl.width, cl.height), maxHeight: 16); return cl
    }
    func encodeFinal(_ encoder: MTLComputeCommandEncoder, input: MTLTexture, luma: MTLTexture, chroma: MTLTexture) -> Bool {
        guard writesOutputDirectly, let p = prepared, let dir = p.k.directOutput else { return false }
        let (base, last) = encodeNetworks(encoder, p, input: input)
        p.io.dispatch(encoder, dir, textures: restores ? [base, last, luma, chroma, p.stats!] : [base, last, luma, chroma], grid: (input.width, input.height), maxHeight: 16)
        return true
    }
}

struct FrameChainColorParams {
    var originX: UInt32, originY: UInt32, codeScale: Float, maxCode: Float, yOffset: Float, yRange: Float, cOffset: Float, cRange: Float
    var kr: Float, kb: Float, sitingX: Float, sitingY: Float

    init(tenBit: Bool, videoRange: Bool, matrix: UpscaleMatrix, siting: ChromaSiting, origin: (Int, Int)) {
        originX = UInt32(origin.0); originY = UInt32(origin.1); codeScale = tenBit ? 65535.0 / 64.0 : 255; maxCode = tenBit ? 1023 : 255
        let s: Float = tenBit ? 4 : 1
        yOffset = videoRange ? 16 * s : 0; yRange = videoRange ? 219 * s : maxCode; cOffset = 128 * s; cRange = videoRange ? 224 * s : maxCode
        kr = matrix.kr; kb = matrix.kb; sitingX = siting.x; sitingY = siting.y
    }
}

/// Lazily compiles per-feature shader libraries and individual pipelines per Metal device (60 s failure backoff).
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class FrameChainKernels: @unchecked Sendable {
    struct LineArtPipelines {
        let conv0: MTLComputePipelineState, convCReLU: MTLComputePipelineState, convResidual: MTLComputePipelineState?, weights: MTLBuffer
        let depthToSpace: MTLComputePipelineState?, directOutput: MTLComputePipelineState?
        let clampStats: (MTLComputePipelineState, MTLComputePipelineState)?, clampApply: MTLComputePipelineState?
    }
    private enum Group: Hashable {
        case core, lineArt, lineArtOutput
        var source: String { switch self { case .core: FrameChainShaderSource.coreSource; case .lineArt: LineArtShaderSource.source; case .lineArtOutput: FrameChainShaderSource.lineArtOutputSource } }
    }

    private static let instancesLock = NSLock()
    nonisolated(unsafe) private static var instances: [UInt64: FrameChainKernels] = [:]
    private let device: MTLDevice, lock = NSLock()
    private let libs: [Group: MetalPipelineCache<MTLLibrary>] = [.core: .init(), .lineArt: .init(), .lineArtOutput: .init()]
    private var pipelines: [String: MTLComputePipelineState] = [:], weightsBuffer: MTLBuffer?

    private init(device: MTLDevice) { self.device = device }
    static func shared(for device: MTLDevice) -> FrameChainKernels {
        instancesLock.withLock {
            if let existing = instances[device.registryID] { return existing }
            let made = FrameChainKernels(device: device); instances[device.registryID] = made; return made
        }
    }

    func toRGB() throws -> MTLComputePipelineState { try pipeline(.core, "frameChainToRGB") }
    func toYCbCr() throws -> MTLComputePipelineState { try pipeline(.core, "frameChainToYCbCr") }
    func toneMap() throws -> MTLComputePipelineState { try pipeline(.core, "frameChainToneMap") }
    func roundTrip(mapped: Bool, wide: Bool) throws -> MTLComputePipelineState {
        try pipeline(.core, wide ? "frameChainRoundTripWide" : "frameChainRoundTrip", constants: [1: mapped])
    }

    func lineArt(restores: Bool, direct: Bool) throws -> LineArtPipelines {
        LineArtPipelines(
            conv0: try pipeline(.lineArt, "lineArtConvTiled", constants: [0: false, 1: false]),
            convCReLU: try pipeline(.lineArt, "lineArtConvTiled", constants: [0: true, 1: false]),
            convResidual: restores ? try pipeline(.lineArt, "lineArtConvTiled", constants: [0: true, 1: true]) : nil,
            weights: try lock.withLock {
                if let weightsBuffer { return weightsBuffer }
                guard let buf = LineArtShaderSource.makeWeightsBuffer(device: device) else { throw FrameChain.Failure("line-art weights buffer not allocated") }
                weightsBuffer = buf; return buf
            },
            depthToSpace: direct ? nil : try pipeline(.lineArt, "lineArtDepthToSpace"),
            directOutput: direct ? try pipeline(.lineArtOutput, "frameChainLineArtOutput", constants: [0: restores]) : nil,
            clampStats: restores ? (try pipeline(.lineArtOutput, "frameChainClampStatsRows"), try pipeline(.lineArtOutput, "frameChainClampStatsColumns")) : nil,
            clampApply: (restores && !direct) ? try pipeline(.lineArtOutput, "frameChainClampHighlights") : nil)
    }

    private func pipeline(_ group: Group, _ name: String, constants: [Int: Bool] = [:]) throws -> MTLComputePipelineState {
        let key = constants.isEmpty ? name : name + constants.sorted(by: { $0.key < $1.key }).map { "_\($0.key)=\($0.value)" }.joined()
        if let existing = lock.withLock({ pipelines[key] }) { return existing }
        let lib = try libs[group]!.resolve(device: device) { try device.makeLibrary(source: group.source, options: nil) }
        var fn: MTLFunction?
        if constants.isEmpty { fn = lib.makeFunction(name: name) } else {
            let values = MTLFunctionConstantValues()
            for (i, val) in constants { var v = val; values.setConstantValue(&v, type: .bool, index: i) }
            fn = try lib.makeFunction(name: name, constantValues: values)
        }
        guard let fn else { throw FrameChain.Failure("kernel \(name) missing") }
        let pso = try device.makeComputePipelineState(function: fn)
        return lock.withLock { pipelines[key] = pso; return pso }
    }
}

enum FrameChainShaderSource {
    private static let sharedHeader = """
    #include <metal_stdlib>
    using namespace metal;
    \(ChromaSiting.shaderSource)
    \(UpscaleShaderSource.ycbcrMath)
    struct FrameChainColorParams { uint originX; uint originY; float codeScale; float maxCode; float yOffset; float yRange; float cOffset; float cRange; float kr; float kb; float sitingX; float sitingY; };
    inline float quantize(float v, float offset, float range, constant FrameChainColorParams &p) { return clamp(rint(v * range + offset), 0.0, p.maxCode) / p.codeScale; }
    """
    static let coreSource = sharedHeader + """
    struct FrameChainToneMapParams { float kneePQ; float xScale; float xOffset; float c0; float c1; float c2; float c3; };
    inline float3 frameChainToneMap(float3 e, constant FrameChainToneMapParams &t) {
        float3 x = saturate(fma(e, float3(t.xScale), float3(-t.xOffset)));
        float3 p = fma(fma(fma(float3(t.c3), x, float3(t.c2)), x, float3(t.c1)), x, float3(t.c0));
        return select(p, e, e < t.kneePQ);
    }
    kernel void frameChainToneMap(constant FrameChainToneMapParams &t [[buffer(1)]], texture2d<half, access::read> src [[texture(0)]],
                                  texture2d<half, access::write> out [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        out.write(half4(half3(frameChainToneMap(float3(src.read(gid).rgb), t)), 1.0h), gid);
    }
    constant bool toneMapsInRoundTrip [[function_constant(1)]];
    inline half3 frameChainRGB(constant FrameChainColorParams &p, texture2d<float, access::read> yTex, texture2d<float, access::sample> cTex, uint2 gid) {
        constexpr sampler bilinear(coord::pixel, address::clamp_to_edge, filter::linear);
        uint2 pos = gid + uint2(p.originX, p.originY);
        float y = (yTex.read(pos).r * p.codeScale - p.yOffset) / p.yRange;
        float2 c = (cTex.sample(bilinear, chromaSitingSamplePos(float2(pos), float2(p.sitingX, p.sitingY))).rg * p.codeScale - p.cOffset) / p.cRange;
        return half3(saturate(ycbcrToRGB(y, c, p.kr, p.kb)));
    }
    kernel void frameChainToRGB(constant FrameChainColorParams &p [[buffer(0)]], texture2d<float, access::read> yTex [[texture(0)]],
                                texture2d<float, access::sample> cTex [[texture(1)]], texture2d<half, access::write> outTex [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
        outTex.write(half4(frameChainRGB(p, yTex, cTex, gid), 1.0h), gid);
    }
    inline void frameChainWriteBlock(constant FrameChainColorParams &p, float3 rgb[4], uint2 block, texture2d<float, access::write> yTex, texture2d<float, access::write> cTex) {
        float3 w = float3(p.kr, 1.0 - p.kr - p.kb, p.kb), mean = float3(0.0);
        for (uint k = 0; k < 4; k++) {
            mean += rgb[k] * chromaSitingWeight(float2(p.sitingX, p.sitingY), k);
            yTex.write(float4(quantize(dot(rgb[k], w), p.yOffset, p.yRange, p), 0.0, 0.0, 1.0), block * 2 + uint2(k & 1, k >> 1));
        }
        float3 ycc = rgbToYCbCr(mean, p.kr, p.kb);
        cTex.write(float4(quantize(ycc.y, p.cOffset, p.cRange, p), quantize(ycc.z, p.cOffset, p.cRange, p), 0.0, 1.0), block);
    }
    kernel void frameChainRoundTrip(constant FrameChainColorParams &p [[buffer(0)]], texture2d<float, access::read> yIn [[texture(0)]],
                                    texture2d<float, access::sample> cIn [[texture(1)]], texture2d<float, access::write> yOut [[texture(2)]], texture2d<float, access::write> cOut [[texture(3)]],
                                    constant FrameChainToneMapParams &t [[buffer(1), function_constant(toneMapsInRoundTrip)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x * 2 >= yOut.get_width() || gid.y * 2 >= yOut.get_height()) { return; }
        float3 rgb[4];
        for (uint k = 0; k < 4; k++) {
            rgb[k] = float3(frameChainRGB(p, yIn, cIn, gid * 2 + uint2(k & 1, k >> 1)));
            if (toneMapsInRoundTrip) { rgb[k] = float3(half3(frameChainToneMap(rgb[k], t))); }
        }
        frameChainWriteBlock(p, rgb, gid, yOut, cOut);
    }
    kernel void frameChainToYCbCr(constant FrameChainColorParams &p [[buffer(0)]], texture2d<float, access::sample> inTex [[texture(0)]],
                                  texture2d<float, access::write> yTex [[texture(1)]], texture2d<float, access::write> cTex [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {
        uint2 base = gid * 2; if (base.x >= yTex.get_width() || base.y >= yTex.get_height()) { return; }
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 size = float2(yTex.get_width(), yTex.get_height()); float3 rgb[4];
        for (uint k = 0; k < 4; k++) { rgb[k] = saturate(inTex.sample(bilinear, (float2(base + uint2(k & 1, k >> 1)) + 0.5) / size).rgb); }
        frameChainWriteBlock(p, rgb, gid, yTex, cTex);
    }
    kernel void frameChainRoundTripWide(constant FrameChainColorParams &p [[buffer(0)]], texture2d<float, access::read> yIn4 [[texture(0)]],
                                        texture2d<float, access::sample> cIn [[texture(1)]], texture2d<float, access::write> yOut4 [[texture(2)]], texture2d<float, access::write> cOut2 [[texture(3)]],
                                        constant FrameChainToneMapParams &t [[buffer(1), function_constant(toneMapsInRoundTrip)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= yOut4.get_width() || gid.y * 2 >= yOut4.get_height()) { return; }
        constexpr sampler bilinear(coord::pixel, address::clamp_to_edge, filter::linear);
        float ys = p.codeScale / p.yRange, yo = p.yOffset / p.yRange, cs = p.codeScale / p.cRange, co = p.cOffset / p.cRange;
        float kg = 1.0 - p.kr - p.kb, rCr = 2.0 * (1.0 - p.kr), bCb = 2.0 * (1.0 - p.kb), gCb = p.kb * bCb / kg, gCr = p.kr * rCr / kg, rcp = 1.0 / p.codeScale;
        float3 kw = float3(p.kr, kg, p.kb); uint2 inBase = uint2(gid.x + p.originX / 4, gid.y * 2 + p.originY);
        float4 row0 = yIn4.read(inBase), row1 = yIn4.read(inBase + uint2(0, 1));
        float2 c0 = chromaSitingSamplePos(float2(gid.x * 4 + p.originX, gid.y * 2 + p.originY), float2(p.sitingX, p.sitingY));
        float3 s[8];
        for (uint i = 0; i < 4; i++) {
            float y0 = row0[i] * ys - yo, y1 = row1[i] * ys - yo;
            float2 k0 = cIn.sample(bilinear, c0 + float2(i, 0) * 0.5).rg * cs - co, k1 = cIn.sample(bilinear, c0 + float2(i, 1) * 0.5).rg * cs - co;
            s[i] = float3(half3(saturate(float3(y0 + rCr * k0.y, y0 - gCb * k0.x - gCr * k0.y, y0 + bCb * k0.x))));
            s[i + 4] = float3(half3(saturate(float3(y1 + rCr * k1.y, y1 - gCb * k1.x - gCr * k1.y, y1 + bCb * k1.x))));
        }
        if (toneMapsInRoundTrip) { for (uint i = 0; i < 8; i++) { s[i] = float3(half3(frameChainToneMap(s[i], t))); } }
        float4 out0, out1, chroma;
        for (uint i = 0; i < 4; i++) {
            out0[i] = clamp(rint(dot(s[i], kw) * p.yRange + p.yOffset), 0.0, p.maxCode) * rcp;
            out1[i] = clamp(rint(dot(s[i + 4], kw) * p.yRange + p.yOffset), 0.0, p.maxCode) * rcp;
        }
        yOut4.write(out0, uint2(gid.x, gid.y * 2)); yOut4.write(out1, uint2(gid.x, gid.y * 2 + 1));
        float2 sit = float2(p.sitingX, p.sitingY);
        for (uint b = 0; b < 2; b++) {
            float3 mean = s[b * 2] * chromaSitingWeight(sit, 0) + s[b * 2 + 1] * chromaSitingWeight(sit, 1) + s[b * 2 + 4] * chromaSitingWeight(sit, 2) + s[b * 2 + 5] * chromaSitingWeight(sit, 3);
            float y = dot(mean, kw);
            chroma[b * 2] = clamp(rint(((mean.b - y) / bCb) * p.cRange + p.cOffset), 0.0, p.maxCode) * rcp;
            chroma[b * 2 + 1] = clamp(rint(((mean.r - y) / rCr) * p.cRange + p.cOffset), 0.0, p.maxCode) * rcp;
        }
        cOut2.write(chroma, gid);
    }
    """
    static let lineArtOutputSource = sharedHeader + """
    constant float3 clampLumaWeights = float3(0.299, 0.587, 0.114);
    kernel void frameChainClampStatsRows(texture2d<half, access::read> src [[texture(0)]], texture2d<half, access::write> out [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        float m = 0.0; int w = int(src.get_width()) - 1;
        for (int i = -2; i <= 2; i++) { m = max(m, dot(float3(src.read(uint2(clamp(int(gid.x) + i, 0, w), gid.y)).rgb), clampLumaWeights)); }
        out.write(half4(m), gid);
    }
    kernel void frameChainClampStatsColumns(texture2d<half, access::read> src [[texture(0)]], texture2d<half, access::write> out [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        float m = 0.0; int h = int(src.get_height()) - 1;
        for (int i = -2; i <= 2; i++) { m = max(m, float(src.read(uint2(gid.x, clamp(int(gid.y) + i, 0, h))).r)); }
        out.write(half4(m), gid);
    }
    inline float3 clampHighlight(float3 rgb, float maximum) { float l = dot(rgb, clampLumaWeights); return rgb - (l - min(l, maximum)); }
    kernel void frameChainClampHighlights(texture2d<half, access::read> src [[texture(0)]], texture2d<half, access::sample> stats [[texture(1)]],
                                          texture2d<half, access::write> out [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        float m = float(stats.sample(bilinear, (float2(gid) + 0.5) / float2(out.get_width(), out.get_height())).r);
        out.write(half4(half3(clampHighlight(float3(src.read(gid).rgb), m)), 1.0h), gid);
    }
    constant bool clampsHighlights [[function_constant(0)]];
    kernel void frameChainLineArtOutput(constant FrameChainColorParams &p [[buffer(0)]], texture2d<half, access::read> rgbTex [[texture(0)]],
                                        texture2d<half, access::read> residual [[texture(1)]], texture2d<float, access::write> yTex [[texture(2)]],
                                        texture2d<float, access::write> cTex [[texture(3)]], texture2d<half, access::sample> stats [[texture(4), function_constant(clampsHighlights)]],
                                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= rgbTex.get_width() || gid.y >= rgbTex.get_height()) { return; }
        constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 outSize = float2(rgbTex.get_width() * 2, rgbTex.get_height() * 2); int2 lim = int2(rgbTex.get_width() - 1, rgbTex.get_height() - 1);
        float3 n[9];
        for (int j = -1; j <= 1; j++) { for (int i = -1; i <= 1; i++) { n[(j + 1) * 3 + (i + 1)] = float3(rgbTex.read(uint2(clamp(int2(gid) + int2(i, j), int2(0), lim))).rgb); } }
        half4 r = residual.read(gid); float3 w = float3(p.kr, 1.0 - p.kr - p.kb, p.kb), sum = float3(0.0);
        for (uint k = 0; k < 4; k++) {
            uint i = k & 1, j = k >> 1, sx = i == 0 ? 0 : 2, sy = j == 0 ? 0 : 2;
            float3 a = n[4] * 0.75 + n[3 + sx] * 0.25, b = n[sy * 3 + 1] * 0.75 + n[sy * 3 + sx] * 0.25, rgb = a * 0.75 + b * 0.25 + float(r[k]);
            if (clampsHighlights) { rgb = clampHighlight(rgb, float(stats.sample(bilinear, (float2(gid * 2 + uint2(i, j)) + 0.5) / outSize).r)); }
            rgb = saturate(rgb); sum += rgb * chromaSitingWeight(float2(p.sitingX, p.sitingY), k);
            yTex.write(float4(quantize(dot(rgb, w), p.yOffset, p.yRange, p), 0.0, 0.0, 1.0), gid * 2 + uint2(i, j));
        }
        float3 ycc = rgbToYCbCr(sum, p.kr, p.kb);
        cTex.write(float4(quantize(ycc.y, p.cOffset, p.cRange, p), quantize(ycc.z, p.cOffset, p.cRange, p), 0.0, 1.0), gid);
    }
    """
}
#endif
