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

import Foundation

/// Pure libplacebo EWA Lanczos weights, period/snap detection, sigmoidization, and CPU reference.
struct EWATaps {
    static let jincZero1 = 1.2196698912665045, jincZero3 = 3.2383154841662362, jincZero4 = 4.2410628637960699
    static let cutoff = 1e-3, maxPeriod = 4, snapBorder = 8, snapAspect = 0.003, tableCount = 1024
    static let sigmoidCenter = 0.75, sigmoidSlope = 6.5

    struct Filter: Equatable {
        let radius: Double, blur: Double, ownAntiringing: Double
        var bound: Double { radius * blur }
        init(_ filter: EWALanczosSettings.Filter) {
            switch filter {
            case .ewaLanczos: (radius, blur, ownAntiringing) = (EWATaps.jincZero3, 1, 0)
            case .ewaLanczosSharp: (radius, blur, ownAntiringing) = (EWATaps.jincZero3, 0.98125058372237073562493, 0)
            case .ewaLanczos4Sharpest: (radius, blur, ownAntiringing) = (EWATaps.jincZero4, 0.88451209326050047745788, 0.8)
            }
        }
        func value(_ d: Double) -> Double { let x = abs(d); return x <= bound ? EWATaps.jinc(x / blur) * EWATaps.jinc(x / bound * EWATaps.jincZero1) : 0 }
        /// Float32 0.01 stepping matches libplacebo's `pl_filter_generate` radii bit-for-bit.
        func radii() -> (cut: Double, zero: Double) {
            let bound = Float(self.bound), step: Float = 0.01
            var prev: Float = 0, fprev = Float(value(0)), x: Float = 0, cut: Float?, zero: Float?
            while x < bound + step {
                let fx = Float(value(Double(x)))
                if (Double(fprev) > EWATaps.cutoff && Double(fx) <= EWATaps.cutoff) || (Double(fprev) < -EWATaps.cutoff && Double(fx) >= -EWATaps.cutoff) {
                    let root = min(x - fx * (x - prev) / (fx - fprev), bound); cut = root; if zero == nil { zero = root }
                }
                prev = x; fprev = fx; x += step
            }
            return (Double(cut ?? bound), Double(zero ?? bound))
        }
    }

    struct Tap: Equatable { var dx: Int, dy: Int, weight: Double, antiringing: Bool }
    let filter: Filter, cutRadius: Double, zeroRadius: Double, half: Int, antiringing: Double, sigmoid: Bool

    init(_ settings: EWALanczosSettings) {
        filter = Filter(settings.filter); (cutRadius, zeroRadius) = filter.radii(); half = Int(cutRadius.rounded(.up))
        antiringing = settings.antiringing.map { Double(min(max($0, 0), 1)) } ?? filter.ownAntiringing; sigmoid = settings.sigmoid
    }

    static func jinc(_ x: Double) -> Double { guard x >= 1e-8 else { return 1 }; let px = Double.pi * x; return 2 * j1(px) / px }

    static func position(_ o: Int, inputCount: Int, outputCount: Int, offset: Double) -> (base: Int, frac: Double) {
        let ratio = Double(inputCount) / Double(outputCount), center = (Double(o) + 0.5) * ratio - 0.5 + offset * (ratio - 1), base = center.rounded(.down)
        return (Int(base), center - base)
    }

    func taps(fracX: Double, fracY: Double) -> [Tap] {
        var all: [Tap] = [], sum = 0.0
        for gy in 0..<(2 * half) {
            for gx in 0..<(2 * half) {
                let dx = gx - (half - 1), dy = gy - (half - 1), ex = Double(dx) - fracX, ey = Double(dy) - fracY, d = (ex * ex + ey * ey).squareRoot()
                guard d < cutRadius else { continue }
                let w = filter.value(d); guard w != 0 else { continue }
                sum += w; all.append(Tap(dx: dx, dy: dy, weight: w, antiringing: w > 0 && d <= zeroRadius))
            }
        }
        for i in all.indices { all[i].weight /= sum }
        return all.filter(\.antiringing) + all.filter { !$0.antiringing }
    }

    static func period(inputCount: Int, outputCount: Int) -> (inputs: Int, outputs: Int)? {
        guard inputCount > 0, outputCount >= inputCount else { return nil }
        let g = MetalFrameIO.gcd(inputCount, outputCount)
        return outputCount / g <= maxPeriod ? (inputCount / g, outputCount / g) : nil
    }

    static func snappedSize(inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int) -> (width: Int, height: Int)? {
        func axis(_ input: Int, _ output: Int) -> Int? {
            var best: Int?
            for q in 2...maxPeriod { for p in 1..<q where (input * q) % p == 0 {
                let s = input * q / p; if s % 2 == 0, s <= output, output - s <= snapBorder { best = max(best ?? 0, s) }
            } }
            return best
        }
        guard period(inputCount: inputWidth, outputCount: outputWidth) == nil || period(inputCount: inputHeight, outputCount: outputHeight) == nil,
              let w = axis(inputWidth, outputWidth), let h = axis(inputHeight, outputHeight),
              abs(Double(w * outputHeight) / Double(h * outputWidth) - 1) <= snapAspect else { return nil }
        return (w, h)
    }

    static func repeats(sourceWidth: Int, sourceHeight: Int, targetWidth: Int, targetHeight: Int) -> Bool {
        let p = snappedSize(inputWidth: sourceWidth, inputHeight: sourceHeight, outputWidth: targetWidth, outputHeight: targetHeight) ?? (targetWidth, targetHeight)
        func both(_ w: Int, _ h: Int, _ ow: Int, _ oh: Int) -> Bool { period(inputCount: w, outputCount: ow) != nil && period(inputCount: h, outputCount: oh) != nil }
        return p.width > sourceWidth && p.height > sourceHeight && both(sourceWidth, sourceHeight, p.width, p.height)
            && both((sourceWidth + 1) / 2, (sourceHeight + 1) / 2, p.width / 2, p.height / 2)
    }

    func squaredDistanceTable(count: Int) -> [Float] {
        let top = cutRadius * cutRadius
        return (0..<count).map { Float(filter.value((top * Double($0) / Double(count - 1)).squareRoot())) }
    }

    static var sigmoidOffset: Double { 1 / (1 + exp(sigmoidSlope * sigmoidCenter)) }
    static var sigmoidScale: Double { 1 / (1 + exp(sigmoidSlope * (sigmoidCenter - 1))) - sigmoidOffset }
    static func sigmoidize(_ x: Double) -> Double { sigmoidCenter - log(1 / (min(max(x, 0), 1) * sigmoidScale + sigmoidOffset) - 1) / sigmoidSlope }
    static func desigmoidize(_ y: Double) -> Double { (1 / (1 + exp(sigmoidSlope * (sigmoidCenter - y))) - sigmoidOffset) / sigmoidScale }

    func scale(_ codes: [Int], width: Int, height: Int, outputWidth: Int, outputHeight: Int,
               offset: (x: Double, y: Double) = (0, 0), maxCode: Int, low: Double = 0, span: Double? = nil) -> [Int] {
        let span = span ?? Double(maxCode), sig = sigmoid
        let work = codes.map { let v = (Double($0) - low) / span; return sig ? Self.sigmoidize(v) : v }
        let xs = (0..<outputWidth).map { Self.position($0, inputCount: width, outputCount: outputWidth, offset: offset.x) }
        let ys = (0..<outputHeight).map { Self.position($0, inputCount: height, outputCount: outputHeight, offset: offset.y) }
        var out = [Int](repeating: 0, count: outputWidth * outputHeight)
        for oy in 0..<outputHeight {
            for ox in 0..<outputWidth {
                let (bx, fx) = xs[ox], (by, fy) = ys[oy]; var acc = 0.0, alo = 0.0, ahi = 0.0, slo = 0.0, shi = 0.0
                for t in taps(fracX: fx, fracY: fy) {
                    let c = work[min(max(by + t.dy, 0), height - 1) * width + min(max(bx + t.dx, 0), width - 1)]; acc += t.weight * c
                    if antiringing > 0, t.antiringing {
                        let cl = 1 - c, wl = t.weight * pow(cl + 0.1, 32), wh = t.weight * pow(c + 0.1, 32)
                        alo += wl * cl; slo += wl; ahi += wh * c; shi += wh
                    }
                }
                if antiringing > 0 { let lo = 1 - alo / slo, hi = ahi / shi; acc += ((lo > hi ? 0.5 * (lo + hi) : min(max(acc, lo), hi)) - acc) * antiringing }
                if sig { acc = Self.desigmoidize(acc) }
                out[oy * outputWidth + ox] = Int(min(max((acc * span + low).rounded(.toNearestOrEven), 0), Double(maxCode)))
            }
        }
        return out
    }
}
