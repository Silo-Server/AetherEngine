#if TrueHDObjectAudio || DTSXObjectAudio
import Accelerate
import Foundation

/// Per-band complex least-squares regression (`W = R * A`, or `W = D + (R - D * F) * A` for folded heights)
/// building a `SpatialSpeakerLayout` bed from a stream's channel presentation via Accelerate vDSP STFT.
final class BedRegression {
    static let fftSize = 2048, hop = 512, latency = fftSize, bandCount = 64
    static let smoothing: Double = 0.5, regularization: Double = 1e-3
    static let energyBounds: ClosedRange<Double> = 0.9...1.6, foldedEnergyBounds: ClosedRange<Double> = 0.5...2.5

    let layout: SpatialSpeakerLayout, bedRoles: [ObjectAudioRole], folds: [ObjectAudioBedFold]
    private let n = BedRegression.fftSize, h = BedRegression.hop, bins = BedRegression.fftSize / 2 + 1
    private let outputs: Int, lfeOutput: Int, bedInputs: [Int], bedLFE: Int?
    private let fallback: [Float], foldGains: [Float], bounds: ClosedRange<Double>, bands: Int, scale: Float
    private var elementCount = 0, elementHistory: [Float] = [], bedHistory: [Float], elementHop: [Float] = [], bedHop: [Float]
    private var filled = 0, accumulators: [Float], ready: [Float], consumed: Int64 = 0, written: Int64 = 0
    private var snapshot = ObjectAudioGainSnapshot(), hasSnapshot = false, gainRing: [[Float]] = [[], [], []], gainRingNewest = 0, gainRingCount = 0
    private var stat: SplitBuffer<Double>, spectra: SplitBuffer<Float>, spectraD: SplitBuffer<Double>, banded: SplitBuffer<Double>, product: SplitBuffer<Double>
    private let window: [Float], forward: vDSP_DFT_Setup, inverse: vDSP_DFT_Setup
    private var frameBuf: [Float], timeBuf: [Float], active: [Bool] = [], bandedIndex: [Double] = [], elementGains: [Double] = []
    private var regression: SplitBuffer<Double>
    private let dftIn: SplitBuffer<Float>, dftOut: SplitBuffer<Float>, lfeSpec: SplitBuffer<Float>, outSpec: SplitBuffer<Float>
    private let bedConj: SplitBuffer<Double>, bedConjIndex: [Double], bandEdges: [Int], bandPosition: [Float]
    private let weights: SplitBuffer<Float>, interpolated: SplitBuffer<Float>, bedFallback: [Double]
    private let cholesky: SplitBuffer<Double>, inverseL: SplitBuffer<Double>, inverseLH: SplitBuffer<Double>
    private let inverseM: SplitBuffer<Double>, mix: SplitBuffer<Double>, mixCov: SplitBuffer<Double>

    init(layout: SpatialSpeakerLayout, bedRoles: [ObjectAudioRole], folds: [ObjectAudioBedFold] = []) {
        self.layout = layout; self.bedRoles = bedRoles; self.folds = folds
        outputs = layout.channelCount; lfeOutput = layout.lfeIndex
        bedLFE = bedRoles.firstIndex(of: .lfe); bedInputs = bedRoles.indices.filter { bedRoles[$0] != .lfe }
        let nb = bedInputs.count, ch = layout.channelCount, panner = AllocentricPanner(layout: layout)
        var fb = [Float](repeating: 0, count: ch * nb), row: [Float] = []
        for (j, plane) in bedInputs.enumerated() {
            let pos: SIMD3<Float>
            switch bedRoles[plane] {
            case .bed(let s): if let d = layout.speakers.firstIndex(of: s) { fb[d * nb + j] = 1; continue }; pos = s.position
            case .fixed(let p): pos = p
            default: pos = SIMD3(0.5, 0.5, 0)
            }
            panner.pointGains(pos, into: &row); for c in 0..<ch { fb[c * nb + j] = row[c] }
        }
        fallback = fb; bounds = folds.isEmpty ? Self.energyBounds : Self.foldedEnergyBounds
        var fg = [Float](repeating: 0, count: ((folds.map(\.element).max() ?? -1) + 1) * ch)
        for fold in folds { if let j = bedInputs.firstIndex(of: fold.plane) { for c in 0..<ch { fg[fold.element * ch + c] -= fold.gain * fb[c * nb + j] } } }
        foldGains = fg
        var edges = [0]
        for i in 0..<Self.bandCount {
            let e = Int((2 * pow(Double(bins) / 2, Double(i) / Double(Self.bandCount - 1))).rounded())
            if e > edges.last! { edges.append(min(e, bins)) }
        }
        if edges.last! < bins { edges.append(bins) }
        bands = edges.count - 1; bandEdges = edges
        let centers = (0..<bands).map { Float(edges[$0] + edges[$0 + 1] - 1) / 2 }
        var pos = [Float](repeating: 0, count: bins), lower = 0
        for k in 0..<bins {
            let fk = Float(k); while lower + 1 < bands, centers[lower + 1] <= fk { lower += 1 }
            let upper = min(lower + 1, bands - 1)
            pos[k] = Float(lower) + ((upper != lower && fk > centers[lower]) ? min(1, (fk - centers[lower]) / (centers[upper] - centers[lower])) : 0)
        }
        bandPosition = pos
        let size = Self.fftSize
        window = (0..<size).map { (0.5 - 0.5 * cos(2 * .pi * Float($0) / Float(size))).squareRoot() }
        scale = 1 / (2 * Float(size) * 2)
        forward = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(size), .FORWARD)!
        inverse = vDSP_DFT_zrop_CreateSetup(forward, vDSP_Length(size), .INVERSE)!
        bedHistory = [Float](repeating: 0, count: bedRoles.count * n); bedHop = [Float](repeating: 0, count: bedRoles.count * h)
        accumulators = [Float](repeating: 0, count: ch * n); ready = [Float](repeating: 0, count: ch * h)
        frameBuf = [Float](repeating: 0, count: n); timeBuf = frameBuf
        dftIn = SplitBuffer(n / 2); dftOut = SplitBuffer(n / 2); lfeSpec = SplitBuffer(bins); outSpec = SplitBuffer(ch * bins)
        stat = SplitBuffer(bands * nb * nb); spectra = SplitBuffer(nb * bins); spectraD = SplitBuffer(nb * bins)
        banded = SplitBuffer(nb * bins); bedConj = SplitBuffer(bins * nb)
        var conjIdx = [Double](repeating: 0, count: bins * nb)
        for k in 0..<bins { for j in 0..<nb { conjIdx[k * nb + j] = Double(j * bins + k) } }
        bedConjIndex = conjIdx; product = SplitBuffer(bands * nb * nb)
        weights = SplitBuffer(ch * nb * (bands + 1)); interpolated = SplitBuffer(bins)
        var bfb = [Double](repeating: 0, count: ch * nb)
        for o in 0..<ch where o != layout.lfeIndex { for j in 0..<nb { bfb[o * nb + j] = Double(fb[o * nb + j]) } }
        bedFallback = bfb
        cholesky = SplitBuffer(nb * nb); inverseL = SplitBuffer(nb * nb); inverseLH = SplitBuffer(nb * nb)
        inverseM = SplitBuffer(nb * nb); regression = SplitBuffer(0); mix = SplitBuffer(ch * nb); mixCov = SplitBuffer(ch * nb)
        rebuildBandedIndex()
    }

    deinit { vDSP_DFT_DestroySetup(forward); vDSP_DFT_DestroySetup(inverse) }
    var backlog: Int { Int(consumed - written) }
    func setGains(_ source: ObjectAudioGainSnapshot) { snapshot = source; hasSnapshot = true }

    func reset() {
        for i in elementHistory.indices { elementHistory[i] = 0 }; for i in bedHistory.indices { bedHistory[i] = 0 }
        for i in accumulators.indices { accumulators[i] = 0 }; for i in ready.indices { ready[i] = 0 }
        stat.clear(); gainRingCount = 0; hasSnapshot = false; filled = 0; consumed = 0; written = 0
    }

    @discardableResult
    func process(elements: [UnsafePointer<Float>]?, bed: [UnsafePointer<Float>]?, frameCount: Int, output: [UnsafeMutablePointer<Float>]) -> Int {
        let count = elements?.count ?? elementCount; if count != elementCount { resizeElements(count) }
        var taken = 0, out = 0
        while taken < frameCount {
            let take = min(h - filled, frameCount - taken)
            elementHop.withUnsafeMutableBufferPointer { hop in
                for c in 0..<elementCount {
                    let dst = hop.baseAddress! + c * h + filled
                    if let elements { dst.update(from: elements[c] + taken, count: take) } else { dst.update(repeating: 0, count: take) }
                }
            }
            bedHop.withUnsafeMutableBufferPointer { hop in
                for c in 0..<bedRoles.count {
                    let dst = hop.baseAddress! + c * h + filled
                    if let bed, c < bed.count { dst.update(from: bed[c] + taken, count: take) } else { dst.update(repeating: 0, count: take) }
                }
            }
            let skip = Int(max(0, min(Int64(take), Int64(Self.latency) - consumed)))
            if take > skip {
                ready.withUnsafeBufferPointer { r in for c in 0..<outputs { (output[c] + out).update(from: r.baseAddress! + c * h + filled + skip, count: take - skip) } }
                out += take - skip
            }
            consumed += Int64(take); filled += take; taken += take
            if filled == h { filled = 0; processHop() }
        }
        written += Int64(out); return out
    }

    func drain(output: [UnsafeMutablePointer<Float>]) -> Int {
        let pending = backlog; guard pending > 0 else { reset(); return 0 }
        var out = 0, remaining = Self.latency, cursor = output
        while remaining > 0, out < pending {
            let step = min(remaining, h), keep = min(process(elements: nil, bed: nil, frameCount: step, output: cursor), pending - out)
            out += keep; for c in cursor.indices { cursor[c] += keep }; remaining -= step
        }
        reset(); return out
    }

    private func resizeElements(_ count: Int) {
        let nb = bedInputs.count, oldRows = nb + elementCount, rows = nb + count
        elementCount = count; elementHistory = [Float](repeating: 0, count: count * n); elementHop = [Float](repeating: 0, count: count * h)
        active = [Bool](repeating: false, count: count); for i in gainRing.indices { gainRing[i] = [Float](repeating: 0, count: count * outputs) }
        gainRingCount = 0
        let resized = SplitBuffer<Double>(bands * rows * nb)
        for b in 0..<bands { resized.copy(from: stat, at: b * oldRows * nb, to: b * rows * nb, count: nb * nb) }
        stat = resized; spectra = SplitBuffer(rows * bins); spectraD = SplitBuffer(rows * bins); banded = SplitBuffer(rows * bins)
        product = SplitBuffer(bands * rows * nb); regression = SplitBuffer(count * nb)
        elementGains = [Double](repeating: 0, count: outputs * count); rebuildBandedIndex()
    }

    private func rebuildBandedIndex() {
        let rows = bedInputs.count + elementCount; bandedIndex = [Double](repeating: 0, count: rows * bins)
        for b in 0..<bands {
            let e0 = bandEdges[b], m = bandEdges[b + 1] - e0
            for r in 0..<rows { for k in 0..<m { bandedIndex[rows * e0 + r * m + k] = Double(r * bins + e0 + k) } }
        }
    }

    private func processHop() {
        shiftIn(&elementHistory, from: elementHop, channels: elementCount); shiftIn(&bedHistory, from: bedHop, channels: bedRoles.count)
        pushGains(); transformInputs(); accumulateStatistics()
        solveWeights(gains: gainRingCount > 0 ? gainRing[(gainRingNewest + 3 - (gainRingCount - 1)) % 3] : nil)
        applyWeights(); synthesize()
    }

    private func shiftIn(_ history: inout [Float], from hopBuffer: [Float], channels: Int) {
        let n = self.n, h = self.h
        history.withUnsafeMutableBufferPointer { hist in
            hopBuffer.withUnsafeBufferPointer { hop in
                for c in 0..<channels { let p = hist.baseAddress! + c * n; p.update(from: p + h, count: n - h); (p + n - h).update(from: hop.baseAddress! + c * h, count: h) }
            }
        }
    }

    private func pushGains() {
        guard hasSnapshot, snapshot.positions.count == elementCount, snapshot.layoutGains.count == elementCount * outputs else { return }
        gainRingNewest = (gainRingNewest + 1) % 3; gainRingCount = min(gainRingCount + 1, 3)
        gainRing[gainRingNewest].withUnsafeMutableBufferPointer { ring in
            for k in 0..<elementCount {
                let placed = snapshot.positions[k] != nil
                for c in 0..<outputs { ring[k * outputs + c] = placed && c != lfeOutput ? snapshot.layoutGains[k * outputs + c] : 0 }
            }
        }
    }

    private func spectrum(_ source: UnsafePointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        let half = n / 2; vDSP_vmul(source, 1, window, 1, &frameBuf, 1, vDSP_Length(n))
        frameBuf.withUnsafeBufferPointer { $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
            var s = dftIn.split(at: 0); vDSP_ctoz($0, 2, &s, 1, vDSP_Length(half))
        } }
        vDSP_DFT_Execute(forward, dftIn.re, dftIn.im, dftOut.re, dftOut.im)
        re.update(from: dftOut.re, count: half); im.update(from: dftOut.im, count: half); re[half] = dftOut.im[0]; im[0] = 0; im[half] = 0
    }

    private func transformInputs() {
        let bins = self.bins, nb = bedInputs.count
        bedHistory.withUnsafeBufferPointer { hist in
            for (j, plane) in bedInputs.enumerated() { spectrum(hist.baseAddress! + plane * n, re: spectra.re + j * bins, im: spectra.im + j * bins) }
            if let bedLFE { spectrum(hist.baseAddress! + bedLFE * n, re: lfeSpec.re, im: lfeSpec.im) }
        }
        let ring = gainRingCount > 0 ? gainRing[(gainRingNewest + 3 - (gainRingCount - 1)) % 3] : nil
        elementHistory.withUnsafeBufferPointer { hist in
            for k in 0..<elementCount {
                var placed = false; if let ring { for c in 0..<outputs where ring[k * outputs + c] != 0 { placed = true; break } }
                active[k] = placed; let row = (nb + k) * bins
                guard placed else { vDSP_vclr(spectra.re + row, 1, vDSP_Length(bins)); vDSP_vclr(spectra.im + row, 1, vDSP_Length(bins)); continue }
                spectrum(hist.baseAddress! + k * n, re: spectra.re + row, im: spectra.im + row)
            }
        }
    }

    private func accumulateStatistics() {
        let nb = bedInputs.count, rows = nb + elementCount, bins = self.bins; guard nb > 0 else { return }
        let total = vDSP_Length(rows * bins), bedCount = vDSP_Length(bins * nb)
        vDSP_vspdp(spectra.re, 1, spectraD.re, 1, total); vDSP_vspdp(spectra.im, 1, spectraD.im, 1, total)
        vDSP_vindexD(spectraD.re, bandedIndex, 1, banded.re, 1, total); vDSP_vindexD(spectraD.im, bandedIndex, 1, banded.im, 1, total)
        var w = 1 - Self.smoothing, minusW = -w
        vDSP_vindexD(spectraD.re, bedConjIndex, 1, bedConj.re, 1, bedCount); vDSP_vindexD(spectraD.im, bedConjIndex, 1, bedConj.im, 1, bedCount)
        vDSP_vsmulD(bedConj.re, 1, &w, bedConj.re, 1, bedCount); vDSP_vsmulD(bedConj.im, 1, &minusW, bedConj.im, 1, bedCount)
        for b in 0..<bands {
            let e0 = bandEdges[b], m = bandEdges[b + 1] - e0
            var a = banded.split(at: rows * e0), c = bedConj.split(at: e0 * nb), p = product.split(at: b * rows * nb)
            vDSP_zmmulD(&a, 1, &c, 1, &p, 1, vDSP_Length(rows), vDSP_Length(nb), vDSP_Length(m))
        }
        var sm = Self.smoothing; let count = vDSP_Length(bands * rows * nb)
        vDSP_vsmaD(stat.re, 1, &sm, product.re, 1, stat.re, 1, count); vDSP_vsmaD(stat.im, 1, &sm, product.im, 1, stat.im, 1, count)
    }

    private func solveWeights(gains: [Float]?) {
        let nb = bedInputs.count, K = elementCount, O = outputs, rows = nb + K, stride = bands + 1
        weights.clear(); guard nb > 0 else { return }
        guard let gains, active.contains(true) else {
            for r in 0..<(O * nb) { var v = fallback[r]; vDSP_vfill(&v, weights.re + r * stride, 1, vDSP_Length(stride)) }
            return
        }
        let folded = !foldGains.isEmpty
        for o in 0..<O {
            for e in 0..<K {
                var g = 0.0
                if o != lfeOutput, active[e] { g = Double(gains[e * O + o]); if folded, e * O + o < foldGains.count { g += Double(foldGains[e * O + o]) } }
                elementGains[o * K + e] = g
            }
        }
        let L = cholesky, Z = inverseL, ZH = inverseLH
        for b in 0..<bands {
            let base = b * rows * nb, cr = stat.re + base, ci = stat.im + base
            var trace = 0.0; for i in 0..<nb { trace += cr[i * nb + i] }
            guard trace > 1e-12, factor(cr, ci, reg: Self.regularization * trace / Double(nb) + 1e-15, into: L, nb: nb) else { continue }
            invertLower(L, into: Z, adjoint: ZH, nb: nb)
            var zh = ZH.split(at: 0), z = Z.split(at: 0), mInv = inverseM.split(at: 0)
            vDSP_zmmulD(&zh, 1, &z, 1, &mInv, 1, vDSP_Length(nb), vDSP_Length(nb), vDSP_Length(nb))
            var cross = stat.split(at: base + nb * nb), a = regression.split(at: 0)
            vDSP_zmmulD(&cross, 1, &mInv, 1, &a, 1, vDSP_Length(K), vDSP_Length(nb), vDSP_Length(nb))
            vDSP_mmulD(elementGains, 1, regression.re, 1, mix.re, 1, vDSP_Length(O), vDSP_Length(nb), vDSP_Length(K))
            vDSP_mmulD(elementGains, 1, regression.im, 1, mix.im, 1, vDSP_Length(O), vDSP_Length(nb), vDSP_Length(K))
            if folded { vDSP_vaddD(mix.re, 1, bedFallback, 1, mix.re, 1, vDSP_Length(O * nb)) }
            var w = mix.split(at: 0), cov = stat.split(at: base), wc = mixCov.split(at: 0)
            vDSP_zmmulD(&w, 1, &cov, 1, &wc, 1, vDSP_Length(O), vDSP_Length(nb), vDSP_Length(nb))
            var eoRe = 0.0, eoIm = 0.0
            vDSP_dotprD(mixCov.re, 1, mix.re, 1, &eoRe, vDSP_Length(O * nb)); vDSP_dotprD(mixCov.im, 1, mix.im, 1, &eoIm, vDSP_Length(O * nb))
            let eo = eoRe + eoIm; var g = 1.0
            if eo > 1e-15 {
                let r = eo / trace
                if r > bounds.upperBound { g = (bounds.upperBound / r).squareRoot() } else if r < bounds.lowerBound { g = (bounds.lowerBound / r).squareRoot() }
            }
            vDSP_vsmulD(mix.re, 1, &g, mix.re, 1, vDSP_Length(O * nb)); vDSP_vsmulD(mix.im, 1, &g, mix.im, 1, vDSP_Length(O * nb))
            vDSP_vdpsp(mix.re, 1, weights.re + b, stride, vDSP_Length(O * nb)); vDSP_vdpsp(mix.im, 1, weights.im + b, stride, vDSP_Length(O * nb))
        }
        var one: Float = 1
        vDSP_vsmul(weights.re + bands - 1, stride, &one, weights.re + bands, stride, vDSP_Length(O * nb))
        vDSP_vsmul(weights.im + bands - 1, stride, &one, weights.im + bands, stride, vDSP_Length(O * nb))
    }

    private func factor(_ cr: UnsafePointer<Double>, _ ci: UnsafePointer<Double>, reg: Double, into L: SplitBuffer<Double>, nb: Int) -> Bool {
        let lr = L.re, li = L.im
        for j in 0..<nb {
            var d = cr[j * nb + j] + reg
            for k in 0..<j { d -= lr[j * nb + k] * lr[j * nb + k] + li[j * nb + k] * li[j * nb + k] }
            guard d > 0 else { return false }
            let l = d.squareRoot(); lr[j * nb + j] = l; li[j * nb + j] = 0
            for i in (j + 1)..<nb {
                var sr = cr[i * nb + j], si = ci[i * nb + j]
                for k in 0..<j { let pr = lr[i * nb + k], pi = li[i * nb + k], qr = lr[j * nb + k], qi = li[j * nb + k]; sr -= pr * qr + pi * qi; si -= pi * qr - pr * qi }
                lr[i * nb + j] = sr / l; li[i * nb + j] = si / l
            }
        }
        return true
    }

    private func invertLower(_ L: SplitBuffer<Double>, into Z: SplitBuffer<Double>, adjoint ZH: SplitBuffer<Double>, nb: Int) {
        let lr = L.re, li = L.im, zr = Z.re, zi = Z.im; Z.clear()
        for c in 0..<nb {
            zr[c * nb + c] = 1 / lr[c * nb + c]
            for i in (c + 1)..<nb {
                var sr = 0.0, si = 0.0
                for k in c..<i { let ar = lr[i * nb + k], ai = li[i * nb + k], br = zr[k * nb + c], bi = zi[k * nb + c]; sr -= ar * br - ai * bi; si -= ar * bi + ai * br }
                let d = lr[i * nb + i]; zr[i * nb + c] = sr / d; zi[i * nb + c] = si / d
            }
        }
        for r in 0..<nb { for c in 0..<nb { ZH.re[r * nb + c] = zr[c * nb + r]; ZH.im[r * nb + c] = -zi[c * nb + r] } }
    }

    private func applyWeights() {
        let nb = bedInputs.count, O = outputs, bins = self.bins, stride = bands + 1, count = vDSP_Length(bins)
        outSpec.clear()
        bandPosition.withUnsafeBufferPointer { pos in
            var w = interpolated.split(at: 0)
            for o in 0..<O where o != lfeOutput {
                var out = outSpec.split(at: o * bins)
                for j in 0..<nb {
                    let row = (o * nb + j) * stride
                    vDSP_vlint(weights.re + row, pos.baseAddress!, 1, interpolated.re, 1, count, vDSP_Length(stride))
                    vDSP_vlint(weights.im + row, pos.baseAddress!, 1, interpolated.im, 1, count, vDSP_Length(stride))
                    var x = spectra.split(at: j * bins); vDSP_zvma(&w, 1, &x, 1, &out, 1, &out, 1, count)
                }
            }
        }
        if bedLFE != nil { outSpec.copy(from: lfeSpec, at: 0, to: lfeOutput * bins, count: bins) }
    }

    private func synthesize() {
        let half = n / 2, bins = self.bins; var sc = scale
        for o in 0..<outputs {
            dftIn.re.update(from: outSpec.re + o * bins, count: half); dftIn.im.update(from: outSpec.im + o * bins, count: half)
            dftIn.im[0] = outSpec.re[o * bins + half]
            vDSP_DFT_Execute(inverse, dftIn.re, dftIn.im, dftOut.re, dftOut.im)
            timeBuf.withUnsafeMutableBufferPointer { t in
                t.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                    var s = dftOut.split(at: 0); vDSP_ztoc(&s, 1, $0, 2, vDSP_Length(half))
                }
                vDSP_vmul(t.baseAddress!, 1, window, 1, t.baseAddress!, 1, vDSP_Length(n))
                vDSP_vsmul(t.baseAddress!, 1, &sc, t.baseAddress!, 1, vDSP_Length(n))
            }
            accumulators.withUnsafeMutableBufferPointer { acc in
                let a = acc.baseAddress! + o * n; vDSP_vadd(a, 1, timeBuf, 1, a, 1, vDSP_Length(n))
                ready.withUnsafeMutableBufferPointer { ($0.baseAddress! + o * h).update(from: a, count: h) }
                a.update(from: a + h, count: n - h); (a + n - h).update(repeating: 0, count: h)
            }
        }
    }
}

private final class SplitBuffer<T: FloatingPoint> {
    let re: UnsafeMutablePointer<T>, im: UnsafeMutablePointer<T>, count: Int
    init(_ count: Int) {
        self.count = count; let n = max(1, count)
        re = .allocate(capacity: n); re.initialize(repeating: 0, count: n); im = .allocate(capacity: n); im.initialize(repeating: 0, count: n)
    }
    deinit { re.deallocate(); im.deallocate() }
    func clear() { let n = max(1, count); re.update(repeating: 0, count: n); im.update(repeating: 0, count: n) }
    func copy(from other: SplitBuffer<T>, at src: Int, to dst: Int, count: Int) {
        (re + dst).update(from: other.re + src, count: count); (im + dst).update(from: other.im + src, count: count)
    }
}
private extension SplitBuffer where T == Float { func split(at offset: Int) -> DSPSplitComplex { .init(realp: re + offset, imagp: im + offset) } }
private extension SplitBuffer where T == Double { func split(at offset: Int) -> DSPDoubleSplitComplex { .init(realp: re + offset, imagp: im + offset) } }
#endif
