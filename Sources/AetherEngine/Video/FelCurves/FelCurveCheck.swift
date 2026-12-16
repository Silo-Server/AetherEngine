// Needs both DolbyVisionFelCurves and DualLayerDolbyVision traits (both off by default).
#if DolbyVisionFelCurves && DualLayerDolbyVision
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import CoreMedia
import CoreVideo
import Dovi
import Foundation

/// How far one picture is from the composed FEL picture, in Delta E ITP (ITU-R BT.2124).
@_spi(Diagnostics)
public struct FelCheckError: Sendable, Codable { public var mean: Double, activeMean: Double, activeP99: Double }

/// One frame of `felCheck`, three ways against the composed FEL picture.
@_spi(Diagnostics)
public struct FelCheckFrame: Sendable, Codable {
    public var seconds: Double, scene: Int
    public var base: FelCheckError, mapping: FelCheckError, fold: FelCheckError
    public var foldShowsBase: Bool = false
}

@_spi(Diagnostics)
public struct FelCheckResult: Sendable {
    public let frames: [FelCheckFrame], fold: FelCurveFoldResult, seconds: Double
}

extension AetherEngine {
    /// Diagnostic: folds a Profile 7 FEL source, then decodes frame by frame and measures base, mapping, and fold
    /// against the full FEL-composed reference.
    @_spi(Diagnostics)
    public nonisolated static func felCheck(url: URL, every: Int = 1, pixelStep: Int = 2, options: LoadOptions = .init(),
                                            progress: (@Sendable (Int) -> Void)? = nil) throws -> FelCheckResult {
        enum CheckError: Error { case composerUnavailable, residualSwitchedOff, notFEL }
        let start = Date()
        guard DoviFelComposer.residualEnabled else { throw CheckError.residualSwitchedOff }
        guard let composer = DoviFelComposer() else { throw CheckError.composerUnavailable }
        composer.chromaFormat = .yuv420

        let folded = try felCurveFold(url: url, options: options)
        guard folded.rpus.count == folded.pts.count, !folded.rpus.isEmpty else { throw CheckError.notFEL }
        var foldedByPts: [Int64: [UInt8]] = [:]
        for (pts, rpu) in zip(folded.pts, folded.rpus) { foldedByPts[pts] = [0x7C, 0x01] + rpu }

        return try DoviStreamWalker.withVideoStream(url: url, headers: options.httpHeaders) { video in
            guard video.stream.pointee.codecpar != nil else { throw AetherEngineError.noVideoStream }
            let framing = video.hevcFraming, timeBase = video.timeBase, store = FelCheckPictures(timeBase: timeBase)

            let base = HardwareVideoDecoder()
            defer { base.close() }
            try base.open(stream: video.stream) { buffer, time, _ in store.put(buffer, at: time, layer: 0) }
            var enhancement: HardwareVideoDecoder?
            defer { enhancement?.close() }

            var pending: [Int64: [UInt8]] = [:]
            var measured: [(pts: Int64, errors: [FelCheckError], foldShowsBase: Bool)] = []
            var marks: [(pts: Int64, keyframe: Bool, sceneRefresh: Bool)] = []
            let sortedPts = folded.pts.sorted()
            let chosen = Set(stride(from: 0, to: sortedPts.count, by: max(1, every)).map { sortedPts[$0] })

            func drain() {
                for (pts, pair) in store.takePairs() {
                    guard let rpu = pending.removeValue(forKey: pts) else { continue }
                    let foldRpu = foldedByPts[pts]
                    guard chosen.contains(pts) || foldRpu == nil,
                          let errors = measure(pair: pair, rpu: rpu, foldRpu: foldRpu, composer: composer,
                                               pixelStep: pixelStep) else { continue }
                    measured.append((pts, errors, foldRpu == nil))
                    progress?(measured.count)
                }
            }

            try video.forEachVideoPacket(swallowReadError: false) { packet in
                let pts = DoviStreamWalker.packetPTS(packet), keyframe = packet.pointee.flags & AV_PKT_FLAG_KEY != 0
                let layers = DoviRpuConverter.separateDualLayers(packet, framing: framing, extractEL: true, extractParams: false)
                defer { DoviStreamWalker.freePacket(layers.elPacket) }
                if let rpu = layers.rpuData {
                    let refresh = DoviStreamWalker.withParsedRpu(rpu) { FelRpuInfo.read($0)?.sceneRefresh } ?? false
                    pending[pts] = rpu; marks.append((pts, keyframe, refresh))
                }
                base.decode(packet: packet)
                if let el = layers.elPacket {
                    if enhancement == nil {
                        enhancement = FelCurveLookahead.enhancementDecoder(from: el, timeBase: timeBase) { buffer, time, _ in
                            store.put(buffer, at: time, layer: 1)
                        }
                    }
                    enhancement?.decode(packet: el)
                }
                drain()
                return true
            }
            base.flushKeepingEpoch(); enhancement?.flushKeepingEpoch(); drain()

            marks.sort { $0.pts < $1.pts }
            let marksScenes = marks.contains { $0.sceneRefresh }
            var sceneOf: [Int64: Int] = [:], scene = -1
            for m in marks { if scene < 0 || (marksScenes ? m.sceneRefresh : m.keyframe) { scene += 1 }; sceneOf[m.pts] = scene }
            measured.sort { $0.pts < $1.pts }
            let seconds = av_q2d(timeBase)
            let frames = measured.map { m in
                FelCheckFrame(seconds: Double(m.pts) * seconds, scene: sceneOf[m.pts] ?? 0,
                              base: m.errors[0], mapping: m.errors[1], fold: m.errors[2], foldShowsBase: m.foldShowsBase)
            }
            return FelCheckResult(frames: frames, fold: folded, seconds: Date().timeIntervalSince(start))
        }
    }

    private nonisolated static func measure(pair: (CVPixelBuffer, CVPixelBuffer), rpu: [UInt8], foldRpu: [UInt8]?,
                                            composer: DoviFelComposer, pixelStep: Int) -> [FelCheckError]? {
        guard var fel = DoviStreamWalker.parseParams(rpu), !fel.flags.contains(.disableResidual) else { return nil }
        fel.ditherMode = .fullPrecision
        var mapping = fel; mapping.flags.insert(.disableResidual)
        guard let reference = composer.compose(baseBuffer: pair.0, enhancementBuffer: pair.1, params: fel),
              let mapped = composer.compose(baseBuffer: pair.0, enhancementBuffer: pair.1, params: mapping) else { return nil }
        guard let foldRpu else {
            return FelCheckMetric.errors(reference: reference, candidates: [pair.0, mapped], step: pixelStep).map { $0 + [$0[0]] }
        }
        guard var fold = DoviStreamWalker.parseParams(foldRpu) else { return nil }
        fold.ditherMode = .fullPrecision; fold.flags.insert(.disableResidual)
        guard let folded = composer.compose(baseBuffer: pair.0, enhancementBuffer: pair.1, params: fold) else { return nil }
        return FelCheckMetric.errors(reference: reference, candidates: [pair.0, mapped, folded], step: pixelStep)
    }
}

private final class FelCheckPictures: @unchecked Sendable {
    private let lock = NSLock(), timeBase: AVRational
    private var layers: [[Int64: CVPixelBuffer]] = [[:], [:]]
    static let maxWaiting = 48

    init(timeBase: AVRational) { self.timeBase = timeBase }

    func put(_ buffer: CVPixelBuffer, at time: CMTime, layer: Int) {
        let t = CMTimeGetSeconds(time)
        guard t.isFinite else { return }
        lock.withLock { layers[layer][Int64((t / av_q2d(timeBase)).rounded())] = buffer }
    }

    func takePairs() -> [(Int64, (CVPixelBuffer, CVPixelBuffer))] {
        lock.withLock {
            var out: [(Int64, (CVPixelBuffer, CVPixelBuffer))] = []
            for (pts, base) in layers[0] { if let el = layers[1][pts] { out.append((pts, (base, el))) } }
            for (pts, _) in out { layers[0][pts] = nil; layers[1][pts] = nil }
            for layer in 0..<2 where layers[layer].count > Self.maxWaiting {
                for pts in layers[layer].keys.sorted().prefix(layers[layer].count - Self.maxWaiting) { layers[layer][pts] = nil }
            }
            return out.sorted { $0.0 < $1.0 }
        }
    }
}

/// Delta E ITP between P010 pictures (BT.2020, PQ, video range), sampled on a grid.
enum FelCheckMetric {
    struct ITP { var i: Float, t: Float, p: Float }

    static func errors(reference: CVPixelBuffer, candidates: [CVPixelBuffer], step: Int) -> [FelCheckError]? {
        guard let ref = Picture(reference) else { return nil }
        defer { ref.unlock() }
        let others = candidates.compactMap(Picture.init)
        defer { others.forEach { $0.unlock() } }
        guard others.count == candidates.count, others.allSatisfy({ $0.width == ref.width && $0.height == ref.height }) else { return nil }

        let step = max(1, step), rows = Array(stride(from: 0, to: ref.height, by: step)), columns = Array(stride(from: 0, to: ref.width, by: step))
        let bright = rows.map { y in columns.contains { ref.luma(x: $0, y: y) > 70 } }
        let top = bright.firstIndex(of: true) ?? rows.count, bottom = (bright.lastIndex(of: true) ?? -1) + 1
        let bins = 2_000, binWidth: Float = 0.05

        final class Partial: @unchecked Sendable {
            var sum: [Double], active: [Double], hist: [[Int]]
            init(_ n: Int, bins: Int) { sum = [Double](repeating: 0, count: n); active = sum; hist = Array(repeating: [Int](repeating: 0, count: bins), count: n) }
        }
        let chunks = min(rows.count, max(1, ProcessInfo.processInfo.activeProcessorCount * 2))
        let partials = (0..<chunks).map { _ in Partial(others.count, bins: bins) }
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            let part = partials[c]
            for r in stride(from: c, to: rows.count, by: chunks) {
                let y = rows[r], inside = r >= top && r < bottom
                for x in columns {
                    let a = ref.itp(x: x, y: y)
                    for (k, other) in others.enumerated() {
                        let b = other.itp(x: x, y: y), di = a.i - b.i, dt = a.t - b.t, dp = a.p - b.p
                        let de = 720 * (di * di + dt * dt + dp * dp).squareRoot()
                        part.sum[k] += Double(de)
                        if inside { part.active[k] += Double(de); part.hist[k][min(bins - 1, Int(de / binWidth))] += 1 }
                    }
                }
            }
        }
        let all = Double(rows.count * columns.count), activeCount = Double(max(0, bottom - top) * columns.count)
        return (0..<others.count).map { k in
            let sum = partials.reduce(0) { $0 + $1.sum[k] }, act = partials.reduce(0) { $0 + $1.active[k] }
            var hist = [Int](repeating: 0, count: bins), p99 = 0.0
            for part in partials { for b in 0..<bins { hist[b] += part.hist[k][b] } }
            if activeCount > 0 {
                let target = 0.99 * activeCount; var running = 0.0
                for b in 0..<bins { running += Double(hist[b]); if running >= target { p99 = Double(b + 1) * Double(binWidth); break } }
            }
            return FelCheckError(mean: sum / all, activeMean: activeCount > 0 ? act / activeCount : sum / all, activeP99: p99)
        }
    }

    static func pqToLinear(_ e: Float) -> Float { BT2390ToneCurve.pqToLinear(e) }
    static func linearToPQ(_ y: Float) -> Float { BT2390ToneCurve.linearToPQ(y) }

    /// BT.2020 non-constant-luminance Y'CbCr (normalised) to ICtCp, with T halved per BT.2124.
    static func itp(y: Float, cb: Float, cr: Float) -> ITP {
        let r = pqToLinear(y + 1.4746 * cr), g = pqToLinear(y - 0.16455 * cb - 0.57135 * cr), b = pqToLinear(y + 1.8814 * cb)
        let l = linearToPQ((1688 * r + 2146 * g + 262 * b) / 4096)
        let m = linearToPQ((683 * r + 2951 * g + 462 * b) / 4096)
        let s = linearToPQ((99 * r + 309 * g + 3688 * b) / 4096)
        return ITP(i: 0.5 * l + 0.5 * m, t: 0.5 * (6610 * l - 13613 * m + 7003 * s) / 4096, p: (17933 * l - 17390 * m - 543 * s) / 4096)
    }

    struct Picture: @unchecked Sendable {
        let buffer: CVPixelBuffer, width: Int, height: Int, y: UnsafeRawPointer, uv: UnsafeRawPointer
        let yStride: Int, uvStride: Int, chromaShiftX: Int, chromaShiftY: Int

        init?(_ buffer: CVPixelBuffer) {
            guard CVPixelBufferGetPlaneCount(buffer) == 2, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
                CVPixelBufferUnlockBaseAddress(buffer, .readOnly); return nil
            }
            self.buffer = buffer; self.y = UnsafeRawPointer(y); self.uv = UnsafeRawPointer(uv)
            width = CVPixelBufferGetWidthOfPlane(buffer, 0); height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0); uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            chromaShiftX = CVPixelBufferGetWidthOfPlane(buffer, 1) < width ? 1 : 0
            chromaShiftY = CVPixelBufferGetHeightOfPlane(buffer, 1) < height ? 1 : 0
        }

        func unlock() { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        func luma(x: Int, y yy: Int) -> Int { Int(y.load(fromByteOffset: yy * yStride + x * 2, as: UInt16.self) >> 6) }
        func itp(x: Int, y yy: Int) -> ITP {
            let l = Float(y.load(fromByteOffset: yy * yStride + x * 2, as: UInt16.self)) / 64
            let c = (yy >> chromaShiftY) * uvStride + (x >> chromaShiftX) * 4
            let cb = Float(uv.load(fromByteOffset: c, as: UInt16.self)) / 64
            let cr = Float(uv.load(fromByteOffset: c + 2, as: UInt16.self)) / 64
            return FelCheckMetric.itp(y: (l - 64) / 876, cb: (cb - 512) / 896, cr: (cr - 512) / 896)
        }
    }
}
#endif
