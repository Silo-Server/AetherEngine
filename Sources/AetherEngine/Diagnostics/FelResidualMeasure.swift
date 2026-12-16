// Only with the DualLayerDolbyVision trait (off by default).
#if DualLayerDolbyVision
import Foundation
import CoreVideo
import CoreMedia
import os

/// Opt-in diagnostic (`AETHER_FEL_MEASURE=N`): compares FEL vs MEL compositions in 10-bit codes per plane.
enum FelResidualMeasure {
    static let stride: Int = { ProcessInfo.processInfo.environment["AETHER_FEL_MEASURE"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } ?? 0 }()
    private static let queue = DispatchQueue(label: "aether.fel.measure", qos: .utility)
    private static let inFlight = OSAllocatedUnfairLock(initialState: false)

    static func sampleIfDue(composer: DoviFelComposer, base: CVPixelBuffer, enhancement: CVPixelBuffer,
                            params: DoviMetalParams, frameIndex: UInt32, pts: CMTime) {
        guard stride > 0, Int(frameIndex) % stride == 0,
              inFlight.withLock({ b in if b { return false }; b = true; return true }) else { return }
        let b = SendableBuffer(value: base), e = SendableBuffer(value: enhancement)
        queue.async {
            defer { inFlight.withLock { $0 = false } }
            measure(composer: composer, base: b.value, enhancement: e.value, params: params, frameIndex: frameIndex, pts: pts)
        }
    }

    private static func measure(composer: DoviFelComposer, base: CVPixelBuffer, enhancement: CVPixelBuffer,
                                params: DoviMetalParams, frameIndex: UInt32, pts: CMTime) {
        var full = params; full.ditherMode = .none; full.flags.remove(.disableResidual)
        var mel = params; mel.ditherMode = .none; mel.flags.insert(.disableResidual)
        guard let a = composer.compose(baseBuffer: base, enhancementBuffer: enhancement, params: full, frameIndex: frameIndex),
              let m = composer.compose(baseBuffer: base, enhancementBuffer: enhancement, params: mel, frameIndex: frameIndex) else { return }
        var parts: [String] = []
        for (k, name) in ["Y", "Cb", "Cr"].enumerated() {
            let s = stats(a, m, plane: k)
            parts.append(String(format: "%@ diff=%.2f%% mean=%.3f signed=%+.3f p99=%d max=%d ge2=%.3f%% ge4=%.3f%%",
                                name, s.diffPct, s.mean, s.signedMean, s.p99, s.max, s.ge2Pct, s.ge4Pct))
            if k == 0 {
                parts.append("Yband[0-255|256-511|512-767|768+] mean=\(s.bandMean.map { String(format: "%.2f", $0) }.joined(separator: "/")) "
                    + "signed=\(s.bandSignedMean.map { String(format: "%+.2f", $0) }.joined(separator: "/")) "
                    + "share%=\(s.bandFrac.map { String(format: "%.1f", $0) }.joined(separator: "/"))")
            }
        }
        EngineLog.emitLazy("[FELMeasure] pts=\(String(format: "%.3f", pts.seconds)) " + parts.joined(separator: " | "), category: .swPlayback)
    }

    private struct Stats {
        var diffPct = 0.0, mean = 0.0, signedMean = 0.0, p99 = 0, max = 0, ge2Pct = 0.0, ge4Pct = 0.0
        var bandMean = [Double](repeating: 0, count: 4), bandSignedMean = [Double](repeating: 0, count: 4), bandFrac = [Double](repeating: 0, count: 4)
    }

    private static func stats(_ x: CVPixelBuffer, _ y: CVPixelBuffer, plane k: Int) -> Stats {
        CVPixelBufferLockBaseAddress(x, .readOnly); CVPixelBufferLockBaseAddress(y, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(x, .readOnly); CVPixelBufferUnlockBaseAddress(y, .readOnly) }
        let p = k == 0 ? 0 : 1, w = CVPixelBufferGetWidthOfPlane(x, p), h = CVPixelBufferGetHeightOfPlane(x, p)
        let stx = CVPixelBufferGetBytesPerRowOfPlane(x, p) / 2, sty = CVPixelBufferGetBytesPerRowOfPlane(y, p) / 2
        let px = CVPixelBufferGetBaseAddressOfPlane(x, p)!.assumingMemoryBound(to: UInt16.self)
        let py = CVPixelBufferGetBaseAddressOfPlane(y, p)!.assumingMemoryBound(to: UInt16.self)
        var hist = [Int](repeating: 0, count: 1024), bSum = [Int](repeating: 0, count: 4)
        var bSign = [Int](repeating: 0, count: 4), bN = [Int](repeating: 0, count: 4), signedSum = 0
        let comps = k == 0 ? 1 : 2, off = k == 2 ? 1 : 0
        for row in 0..<h {
            for col in 0..<w {
                let i = col * comps + (comps == 2 ? off : 0)
                let a = Int(px[row * stx + i] >> 6), b = Int(py[row * sty + i] >> 6), d = abs(a - b)
                hist[min(d, 1023)] += 1; signedSum += a - b
                if k == 0 { let band = min(b >> 8, 3); bSum[band] += d; bSign[band] += a - b; bN[band] += 1 }
            }
        }
        let n = w * h
        var s = Stats(), sum = 0, cum = 0, p99Set = false
        for d in 0..<1024 {
            sum += d * hist[d]; cum += hist[d]
            if hist[d] > 0 { s.max = d }
            if !p99Set, cum * 100 >= n * 99 { s.p99 = d; p99Set = true }
        }
        s.diffPct = Double(n - hist[0]) * 100 / Double(n); s.mean = Double(sum) / Double(n); s.signedMean = Double(signedSum) / Double(n)
        s.ge2Pct = Double(hist[2...].reduce(0, +)) * 100 / Double(n); s.ge4Pct = Double(hist[4...].reduce(0, +)) * 100 / Double(n)
        for i in 0..<4 {
            if bN[i] > 0 { s.bandMean[i] = Double(bSum[i]) / Double(bN[i]); s.bandSignedMean[i] = Double(bSign[i]) / Double(bN[i]) }
            s.bandFrac[i] = Double(bN[i]) * 100 / Double(n)
        }
        return s
    }
}
#endif
