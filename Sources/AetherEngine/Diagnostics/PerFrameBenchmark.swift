import Foundation
import CoreMedia
import CoreVideo
import Metal
import CoreGraphics

/// Per-frame benchmark result in microseconds of wall time per frame.
public struct PerFrameBenchmarkResult: Codable, Sendable, Equatable {
    public let name: String, iterations: Int
    public let minMicroseconds: Double, medianMicroseconds: Double, p95Microseconds: Double, p99Microseconds: Double, maxMicroseconds: Double
    public let note: String?

    fileprivate func withNote(_ note: String) -> Self {
        Self(name: name, iterations: iterations, minMicroseconds: minMicroseconds, medianMicroseconds: medianMicroseconds,
             p95Microseconds: p95Microseconds, p99Microseconds: p99Microseconds, maxMicroseconds: maxMicroseconds, note: note)
    }
}

public struct PerFrameBenchmarkReport: Codable, Sendable, Equatable {
    public let device: String, os: String, width: Int, height: Int
    public let results: [PerFrameBenchmarkResult]
}

public struct PerFrameBenchmarkRegression: Sendable, Equatable { public let name: String, reason: String }

extension PerFrameBenchmarkReport {
    /// Minimum absolute slowdown (us) before a relative delta counts as a regression.
    public static let regressionFloorMicroseconds = 50.0

    public func regressions(against baseline: PerFrameBenchmarkReport, tolerance: Double) -> [PerFrameBenchmarkRegression] {
        baseline.results.filter { $0.iterations > 0 }.compactMap { old in
            guard let now = results.first(where: { $0.name == old.name }) else {
                return PerFrameBenchmarkRegression(name: old.name, reason: "ran in the baseline, missing now")
            }
            guard now.iterations > 0 else {
                return PerFrameBenchmarkRegression(name: old.name, reason: "ran in the baseline, skipped now: " + (now.note ?? "no reason given"))
            }
            let change = (now.medianMicroseconds - old.medianMicroseconds) / max(old.medianMicroseconds, 0.001)
            guard change > tolerance, now.medianMicroseconds - old.medianMicroseconds > Self.regressionFloorMicroseconds else { return nil }
            return PerFrameBenchmarkRegression(name: old.name, reason: String(format: "median %.1f us, was %.1f (%+.0f%%)", now.medianMicroseconds, old.medianMicroseconds, change * 100))
        }
    }
}

extension AetherEngine {
    @MainActor
    public static func runPerFrameBenchmarks(iterations: Int = 300, width: Int = 3840, height: Int = 2160) -> PerFrameBenchmarkReport {
        PerFrameBenchmark(iterations: max(iterations, 10), width: width, height: height).run()
    }
}

@MainActor
struct PerFrameBenchmark {
    let iterations: Int, width: Int, height: Int
    var includesGPU = true
    static let warmup = 20
    static let hdr10 = HDR10StaticMetadataSEI.Values(
        masteringDisplay: HDR10StaticMetadata(maxCLL: 1000, maxFALL: 400, masteringPeakNits: 1000, masteringMinNits: 0.005).masteringDisplayColorVolume,
        contentLightLevel: HDR10StaticMetadataSEI.contentLightLevel(maxCLL: 1000, maxFALL: 400))
    static let toneMapCurve = BT2390ToneCurve(sourcePeakNits: 1000, targetPeakNits: 600)!
    static let upscaleDisplay = CGSize(width: 3840, height: 2160)

    enum ChainCase: String, CaseIterable {
        case passThrough = "chain: pass-through, wall time"
        case twoPasses = "chain: two passes through RGB, wall time"
        case toneMap = "chain: tone map, one kernel, wall time"
        case toneMapTwoPasses = "chain: tone map, two passes, wall time"
        var onePass: Bool { self == .passThrough || self == .toneMap }
        var toneMaps: Bool { self == .toneMap || self == .toneMapTwoPasses }
    }

    enum UpscaleCase: String, CaseIterable {
        case automatic480 = "upscale: 480p to 2160p, automatic, wall time"
        case automatic720 = "upscale: 720p to 2160p, automatic, wall time"
        case metalFX720 = "upscale: 720p to 2160p, MetalFX only, wall time"
        case lanczos480 = "upscale: 480p to 2160p, Lanczos, wall time"
        case ewaLanczos480 = "upscale: 480p to 2160p, EWA Lanczos, wall time"
        case lanczos720 = "upscale: 720p to 2160p, Lanczos, wall time"
        case ewaLanczos720 = "upscale: 720p to 2160p, EWA Lanczos, wall time"
        case lineArt1080 = "upscale: 1080p to 2160p, line art, wall time"
        case lineArtRestore1080 = "upscale: 1080p to 2160p, line art with restore, wall time"
        case lanczos1080 = "upscale: 1080p to 2160p, Lanczos, wall time"
        case ewaLanczos1080 = "upscale: 1080p to 2160p, EWA Lanczos, wall time"
        case ewaLanczosCropped = "upscale: 1916x1036 to 2160p, EWA Lanczos, wall time"
        case ewaLanczosAnyRatio = "upscale: 1904x800 to 2160p, EWA Lanczos, wall time"

        private var spec: (w: Int, h: Int, sarN: Int, sarD: Int, scaler: UpscaleScaler, ewa: Bool) {
            switch self {
            case .automatic480: return (720, 480, 32, 27, .automatic, false)
            case .lanczos480: return (720, 480, 32, 27, .lanczos, false)
            case .ewaLanczos480: return (720, 480, 32, 27, .lanczos, true)
            case .automatic720, .metalFX720: return (1280, 720, 1, 1, .automatic, false)
            case .lanczos720: return (1280, 720, 1, 1, .lanczos, false)
            case .ewaLanczos720: return (1280, 720, 1, 1, .lanczos, true)
            case .lineArt1080, .lineArtRestore1080: return (1920, 1080, 1, 1, .lineArt, false)
            case .lanczos1080: return (1920, 1080, 1, 1, .lanczos, false)
            case .ewaLanczos1080: return (1920, 1080, 1, 1, .lanczos, true)
            case .ewaLanczosCropped: return (1916, 1036, 1, 1, .lanczos, true)
            case .ewaLanczosAnyRatio: return (1904, 800, 1, 1, .lanczos, true)
            }
        }
        var source: SourceGeometry { let s = spec; return SourceGeometry(width: s.w, height: s.h, sarNum: s.sarN, sarDen: s.sarD) }
        var scaler: UpscaleScaler { spec.scaler }
        var ewa: EWALanczosSettings? { spec.ewa ? EWALanczosSettings() : nil }
    }

    func run() -> PerFrameBenchmarkReport {
        var results: [PerFrameBenchmarkResult] = []
        if let frame = Self.makeFrame(width: width, height: height, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) {
            let norm = VideoToolboxOutputMetadataNormalizer(); _ = apply(norm, frame, modifiable: true)
            results.append(time("normalizer: frame already tagged") { _ = apply(norm, frame, modifiable: false) })
            results.append(time("normalizer: tag in place", prepare: { Self.strip(frame) }) { _ = apply(norm, frame, modifiable: true) })
            Self.strip(frame)
            results.append(time("normalizer: owned copy") { _ = apply(norm, frame, modifiable: false) })
            let renderer = SampleBufferRenderer(); _ = apply(norm, frame, modifiable: true); var n: Int64 = 0
            results.append(time("renderer: sample buffer") { n += 1; _ = renderer.createSampleBuffer(from: frame, pts: CMTime(value: n, timescale: 24)) })
            results.append(contentsOf: ChainCase.allCases.map { includesGPU ? chain(frame, $0) : Self.skipped($0.rawValue, "not requested") })
        } else { results.append(Self.skipped("frames", "could not create a \(width)x\(height) P010 buffer")) }
        let packet = Self.keyFramePacket(sliceBytes: 250_000)
        results.append(packet.withUnsafeBufferPointer { b in
            time("sei: HDR10 scan of a 250 KB key frame") {
                _ = HDR10StaticMetadataSEI.scan(b.baseAddress!, size: b.count, codec: .hevc, framing: .lengthPrefixed(size: 4))
            }
        })
        results.append(contentsOf: UpscaleCase.allCases.map { includesGPU ? upscale($0) : Self.skipped($0.rawValue, "not requested") })
        return PerFrameBenchmarkReport(device: Self.deviceName(), os: ProcessInfo.processInfo.operatingSystemVersionString, width: width, height: height, results: results)
    }

    private func chain(_ frame: CVPixelBuffer, _ c: ChainCase) -> PerFrameBenchmarkResult {
        #if targetEnvironment(simulator)
        return Self.skipped(c.rawValue, "the frame chain is not built for the simulator")
        #else
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) else { return Self.skipped(c.rawValue, "the frame chain needs OS 26") }
        let stage: any FrameChainStage = c.toneMaps
            ? ToneMapStage(curve: Self.toneMapCurve, source: HDR10StaticMetadata(maxCLL: 1000, maxFALL: 400, masteringPeakNits: 1000, masteringMinNits: 0.005))
            : PassThroughStage()
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(),
              let fc = try? FrameChain(device: dev, queue: q, sourceWidth: width, sourceHeight: height,
                                       targetWidth: width, targetHeight: height, stages: [stage], fusesRoundTrip: c.onePass)
        else { return Self.skipped(c.rawValue, "no Metal device or the chain could not be built") }
        let pic = FrameUpscaler.pictureRegion(of: frame); var gpu: [Double] = []
        let r = time(c.rawValue) { if let (_, ms) = try? fc.process(frame, picture: pic) { gpu.append(ms) } }
        guard !gpu.isEmpty else { return r }
        gpu.sort()
        return r.withNote(String(format: "GPU median %.0f us", gpu[gpu.count / 2] * 1000))
        #endif
    }

    private func upscale(_ u: UpscaleCase) -> PerFrameBenchmarkResult {
        #if targetEnvironment(simulator)
        return Self.skipped(u.rawValue, "the upscale stage is not built for the simulator")
        #else
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) else { return Self.skipped(u.rawValue, "the upscale stage needs OS 26") }
        let src = u.source, fxOnly = u == .metalFX720
        guard var plan = UpscaleRouteDecision.makePlan(
            source: src, display: Self.upscaleDisplay, mlScaleFactors: { fxOnly ? [] : FrameUpscaler.mlScaleFactors($0, $1) }, scaler: u.scaler),
              let frame = Self.makeFrame(width: src.width, height: src.height, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        else { return Self.skipped(u.rawValue, "no plan or no \(src.width)x\(src.height) NV12 buffer") }
        plan.ewa = u.ewa
        let stage: UpscaleBenchmarkStage
        do { stage = try UpscaleBenchmarkStage(plan: plan, restores: u == .lineArtRestore1080); _ = try stage.process(frame) }
        catch { return Self.skipped(u.rawValue, "\(error)") }
        var steps: [FrameUpscaler.StageTimes] = [], failures = 0
        let r = time(u.rawValue) { if let t = try? stage.process(frame) { steps.append(t) } else { failures += 1 } }
        func med(_ kp: KeyPath<FrameUpscaler.StageTimes, Double>) -> Double { let s = steps.map { $0[keyPath: kp] }.sorted(); return s.isEmpty ? 0 : s[s.count / 2] * 1000 }
        var note = Self.describe(stage.plan)
        if stage.plan.mlScale != nil { note += String(format: "; ML median %.0f us; edge median %.0f us", med(\.ml), med(\.edge)) }
        note += String(format: "; GPU median %.0f us", med(\.metalGPU))
        if failures > 0 { note += "; \(failures) frames failed" }
        return r.withNote(note)
        #endif
    }

    static func describe(_ plan: UpscalePlan) -> String {
        var steps = ["\(plan.sourceWidth)x\(plan.sourceHeight)"]
        switch plan.scaler {
        case .gen45Balanced:
            steps.append("Gen 4.5 Balanced \(plan.mlOutputWidth)x\(plan.mlOutputHeight)")
            if plan.needsMetalFX { steps.append("MetalFX \(plan.targetWidth)x\(plan.targetHeight)") }
        case .lineArt:
            steps.append("line art \(plan.mlOutputWidth)x\(plan.mlOutputHeight)")
            if plan.mlOutputWidth != plan.targetWidth || plan.mlOutputHeight != plan.targetHeight { steps.append("bilinear \(plan.targetWidth)x\(plan.targetHeight)") }
        case .lanczos:
            steps.append((plan.ewa.map { "EWA Lanczos (\($0.logDescription))" } ?? "Lanczos") + " \(plan.targetWidth)x\(plan.targetHeight)")
        case .automatic:
            if let s = plan.mlScale { steps.append("ML " + String(format: "%g", s) + "x \(plan.mlOutputWidth)x\(plan.mlOutputHeight)") }
            if plan.needsMetalFX { steps.append("MetalFX \(plan.targetWidth)x\(plan.targetHeight)") }
        }
        return steps.joined(separator: " -> ")
    }

    private func apply(_ norm: VideoToolboxOutputMetadataNormalizer, _ frame: CVPixelBuffer, modifiable: Bool) -> CVPixelBuffer {
        norm.applyingOutputMetadata(to: frame, isModifiable: modifiable, colorPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
                                    transferFunction: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                                    yCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020, pixelAspectRatio: nil, hdr10: Self.hdr10)
    }

    private static func strip(_ f: CVPixelBuffer) {
        CVBufferRemoveAttachment(f, kCVImageBufferMasteringDisplayColorVolumeKey); CVBufferRemoveAttachment(f, kCVImageBufferContentLightLevelInfoKey)
    }

    private func time(_ name: String, prepare: () -> Void = {}, _ body: () -> Void) -> PerFrameBenchmarkResult {
        for _ in 0..<Self.warmup { prepare(); body() }
        var s: [Double] = []; s.reserveCapacity(iterations)
        for _ in 0..<iterations { prepare(); let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); body(); s.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1000) }
        s.sort()
        let at: (Double) -> Double = { s[min(s.count - 1, Int(Double(s.count) * $0))] }
        return PerFrameBenchmarkResult(name: name, iterations: iterations, minMicroseconds: s[0], medianMicroseconds: at(0.5),
                                       p95Microseconds: at(0.95), p99Microseconds: at(0.99), maxMicroseconds: s[s.count - 1], note: nil)
    }

    private static func skipped(_ name: String, _ why: String) -> PerFrameBenchmarkResult {
        PerFrameBenchmarkResult(name: name, iterations: 0, minMicroseconds: 0, medianMicroseconds: 0, p95Microseconds: 0, p99Microseconds: 0, maxMicroseconds: 0, note: why)
    }

    private static func makeFrame(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: NSDictionary = [kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(), kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        for p in 0..<CVPixelBufferGetPlaneCount(buffer) {
            if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, p) { memset(base, 0x40, CVPixelBufferGetBytesPerRowOfPlane(buffer, p) * CVPixelBufferGetHeightOfPlane(buffer, p)) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    static func keyFramePacket(sliceBytes: Int) -> [UInt8] {
        let rbsp: [UInt8] = [137, 24] + [UInt8](hdr10.masteringDisplay ?? Data()) + [144, 4] + [UInt8](hdr10.contentLightLevel ?? Data()) + [0x80]
        var sei: [UInt8] = [39 << 1, 1], zeros = 0
        for b in rbsp { if zeros >= 2, b <= 3 { sei.append(3); zeros = 0 }; sei.append(b); zeros = b == 0 ? zeros + 1 : 0 }
        let nals: [[UInt8]] = [[35 << 1, 1, 0x50], sei] + (0..<4).map { i in [19 << 1, 1] + (0..<sliceBytes / 4).map { UInt8(0x11 &+ UInt8(truncatingIfNeeded: $0 &* 7 &+ i)) | 1 } }
        return nals.flatMap { n in [UInt8((n.count >> 24) & 0xFF), UInt8((n.count >> 16) & 0xFF), UInt8((n.count >> 8) & 0xFF), UInt8(n.count & 0xFF)] + n }
    }

    private static func deviceName() -> String {
        var info = utsname(); uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
