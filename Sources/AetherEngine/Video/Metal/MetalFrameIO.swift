import CoreVideo
import Foundation
import Metal

/// Shared error type for GPU frame stages (unwrapped by `EncodedGPUWork.isBackgroundRefusal`, GPU-203).
struct MetalStageError: GPUStageFailure, CustomStringConvertible {
    let description: String
    let underlying: Error?
    init(_ description: String, underlying: Error? = nil) { self.description = description; self.underlying = underlying }
}

/// Shared Metal plumbing for GPU frame stages (GPU-R201): plane textures, A10X-safe dispatch (GPU-204),
/// texture leases that outlive their cache (GPU-201), and pooled pixel buffers.
final class MetalFrameIO: @unchecked Sendable {
    let device: MTLDevice, textureCache: CVMetalTextureCache, supportsNonUniformThreadgroups: Bool

    static let supported420Formats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    ]

    init?(device: MTLDevice, nonUniformThreadgroups: Bool? = nil) {
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
        self.device = device; textureCache = cache
        supportsNonUniformThreadgroups = nonUniformThreadgroups ?? Self.supportsNonUniformThreadgroups(device)
    }

    deinit { CVMetalTextureCacheFlush(textureCache, 0) }
    static func supportsNonUniformThreadgroups(_ device: MTLDevice) -> Bool { device.supportsFamily(.apple4) || device.supportsFamily(.mac2) }
    func lease() -> MetalTextureLease { MetalTextureLease(cache: textureCache) }
    func flush() { CVMetalTextureCacheFlush(textureCache, 0) }
    func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, width: Int? = nil, height: Int? = nil, in lease: MetalTextureLease) -> MTLTexture? {
        var ref: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, buffer, nil, format,
                                                        width ?? CVPixelBufferGetWidthOfPlane(buffer, plane),
                                                        height ?? CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &ref) == kCVReturnSuccess,
              let ref, let texture = CVMetalTextureGetTexture(ref) else { return nil }
        lease.hold(ref); return texture
    }
    func planeTexture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, widthDivisor: Int = 1, in lease: MetalTextureLease) throws -> MTLTexture {
        let w = widthDivisor == 1 ? nil : CVPixelBufferGetWidthOfPlane(buffer, plane) / widthDivisor
        guard let t = texture(buffer, plane: plane, format: format, width: w, in: lease) else { throw MetalStageError("no Metal texture for plane \(plane)") }
        return t
    }
    func twoPlanes(_ buffer: CVPixelBuffer, tenBit: Bool, in lease: MetalTextureLease) throws -> (MTLTexture, MTLTexture) {
        let (yf, cf) = Self.planeFormats(tenBit: tenBit)
        return (try planeTexture(buffer, plane: 0, format: yf, in: lease), try planeTexture(buffer, plane: 1, format: cf, in: lease))
    }
    func dispatch(_ encoder: MTLComputeCommandEncoder, grid: (width: Int, height: Int), threadgroup: MTLSize) {
        Self.dispatch(encoder, grid: grid, threadgroup: threadgroup, nonUniform: supportsNonUniformThreadgroups)
    }
    func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, textures: [MTLTexture], grid: (Int, Int), maxHeight: Int = .max) {
        encoder.setComputePipelineState(pipeline)
        for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
        let w = pipeline.threadExecutionWidth
        dispatch(encoder, grid: grid, threadgroup: MTLSize(width: w, height: max(1, min(maxHeight, pipeline.maxTotalThreadsPerThreadgroup / w)), depth: 1))
    }
    static func dispatch(_ encoder: MTLComputeCommandEncoder, grid: (width: Int, height: Int), threadgroup: MTLSize, nonUniform: Bool) {
        guard grid.width > 0, grid.height > 0 else { return }
        if nonUniform { encoder.dispatchThreads(MTLSize(width: grid.width, height: grid.height, depth: 1), threadsPerThreadgroup: threadgroup) }
        else { encoder.dispatchThreadgroups(threadgroupCount(grid: grid, threadgroup: threadgroup), threadsPerThreadgroup: threadgroup) }
    }
    static func threadgroupCount(grid: (width: Int, height: Int), threadgroup: MTLSize) -> MTLSize {
        MTLSize(width: (grid.width + threadgroup.width - 1) / threadgroup.width, height: (grid.height + threadgroup.height - 1) / threadgroup.height, depth: 1)
    }

    static func isTenBit(_ format: OSType) -> Bool { format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange }
    static func isVideoRange(_ format: OSType) -> Bool { format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange }
    static func planeFormats(tenBit: Bool) -> (luma: MTLPixelFormat, chroma: MTLPixelFormat) { tenBit ? (.r16Unorm, .rg16Unorm) : (.r8Unorm, .rg8Unorm) }
    static func validate420(_ input: CVPixelBuffer, width: Int, height: Int, expected: (Int, Int), owner: String) throws -> (format: OSType, tenBit: Bool, videoRange: Bool) {
        let format = CVPixelBufferGetPixelFormatType(input)
        guard supported420Formats.contains(format) else { throw MetalStageError("pixel format \(format) not supported") }
        guard width == expected.0, height == expected.1 else { throw MetalStageError("picture \(width)x\(height) is not the \(owner)'s \(expected.0)x\(expected.1)") }
        return (format, isTenBit(format), isVideoRange(format))
    }
    static func privateTexture(_ device: MTLDevice, width: Int, height: Int, format: MTLPixelFormat = .rgba16Float,
                               usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = usage; d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { throw MetalStageError("texture \(width)x\(height) not allocated") }
        return t
    }
    static func makeBuffer<T>(_ device: MTLDevice, _ values: [T], label: String = "buffer") throws -> MTLBuffer {
        guard let b = values.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) })
        else { throw MetalStageError("\(label) not allocated") }
        return b
    }
    static func work(_ cb: MTLCommandBuffer, lease: MetalTextureLease?, label: String = "command buffer") -> EncodedGPUWork {
        EncodedGPUWork(commandBuffer: cb, textures: lease) { status, error in MetalStageError("\(label) \(status.rawValue): \(error.map { "\($0)" } ?? "no error")", underlying: error) }
    }

    static func elapsedMs(since start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
    static func gcd(_ a: Int, _ b: Int) -> Int { var x = a, y = b; while y != 0 { (x, y) = (y, x % y) }; return x }
    static func fourCC(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return bytes.allSatisfy { $0 >= 32 && $0 < 127 } ? String(decoding: bytes, as: UTF8.self) : String(code)
    }
}

/// Retains a frame's `CVMetalTexture`s alongside their cache so textures always finalize before the cache (GPU-201).
final class MetalTextureLease: @unchecked Sendable {
    let cache: CVMetalTextureCache
    private var held: [CVBuffer] = []
    init(cache: CVMetalTextureCache) { self.cache = cache }
    func hold(_ object: CVBuffer) { held.append(object) }
    var count: Int { held.count }
    deinit { held.removeAll() }
}

/// Per-device compiled pipeline cache (GPU-R202) with configurable failure retry backoff (R-P4-1).
final class MetalPipelineCache<Value>: @unchecked Sendable {
    private let lock = NSLock(), failureRetryInterval: Duration?, now: @Sendable () -> ContinuousClock.Instant
    private var entries: [UInt64: (result: Result<Value, Error>, builtAt: ContinuousClock.Instant)] = [:]

    init(failureRetryInterval: Duration? = .seconds(60), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.failureRetryInterval = failureRetryInterval; self.now = now
    }

    func resolve(device: MTLDevice, compile: () throws -> Value) throws -> Value {
        try lock.withLock {
            let key = device.registryID
            if let e = entries[key] {
                var expired = false
                if case .failure = e.result, let t = failureRetryInterval { expired = e.builtAt.duration(to: now()) >= t }
                if !expired { return try e.result.get() }
            }
            let result = Result { try compile() }
            entries[key] = (result, now())
            return try result.get()
        }
    }

    func removeAll() { lock.withLock { entries.removeAll() } }
}

struct MetalPixelBufferPool {
    private var pools: [OSType: CVPixelBufferPool] = [:]
    mutating func buffer(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        let pool: CVPixelBufferPool
        if let p = pools[format] { pool = p } else { pool = try makePool(width: width, height: height, format: format); pools[format] = pool }
        return try pooledBuffer(pool)
    }
    mutating func removeAll() { pools.removeAll() }
}

func makePool(width: Int, height: Int, format: OSType) throws -> CVPixelBufferPool {
    try makePool(attributes: [kCVPixelBufferPixelFormatTypeKey as String: format], width: width, height: height)
}

func makePool(attributes: [String: Any], width: Int, height: Int) throws -> CVPixelBufferPool {
    var attrs = attributes
    attrs[kCVPixelBufferWidthKey as String] = width; attrs[kCVPixelBufferHeightKey as String] = height
    attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
    if attrs[kCVPixelBufferIOSurfacePropertiesKey as String] == nil { attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]() }
    var pool: CVPixelBufferPool?
    let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary,
                                         attrs as CFDictionary, &pool)
    guard status == kCVReturnSuccess, let pool else { throw MetalStageError("pixel buffer pool \(width)x\(height): \(status)") }
    return pool
}

func pooledBuffer(_ pool: CVPixelBufferPool) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw MetalStageError("pool buffer: \(status)") }
    return buffer
}
