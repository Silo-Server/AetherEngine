import Accelerate
import AudioToolbox
import CoreAudio
import Foundation
import AetherLibavfilter
import AetherLibavutil
import AetherLibswresample

fileprivate func resolveChannelLayout(_ layout: UnsafePointer<AVChannelLayout>, into out: inout AVChannelLayout) {
    if layout.pointee.order == AV_CHANNEL_ORDER_UNSPEC { av_channel_layout_default(&out, layout.pointee.nb_channels) }
    else { av_channel_layout_copy(&out, layout) }
}

// MARK: - AudioShapingMatrix

/// Downmix, centre dialogue lift, LFE fold, and wide-pair preservation as a libswresample remix matrix.
enum AudioShapingMatrix {
    private static func withResolved<R>(_ a: UnsafePointer<AVChannelLayout>, _ b: UnsafePointer<AVChannelLayout>,
                                        _ body: (inout AVChannelLayout, inout AVChannelLayout, Int, Int) -> R?) -> R? {
        let inC = Int(a.pointee.nb_channels), outC = Int(b.pointee.nb_channels)
        guard inC > 0, outC > 0 else { return nil }
        var inL = AVChannelLayout(), outL = AVChannelLayout()
        defer { av_channel_layout_uninit(&inL); av_channel_layout_uninit(&outL) }
        resolveChannelLayout(a, into: &inL); resolveChannelLayout(b, into: &outL)
        return body(&inL, &outL, inC, outC)
    }

    static func coefficients(input rawInput: UnsafePointer<AVChannelLayout>, output rawOutput: UnsafePointer<AVChannelLayout>,
                             dialogueGain: Double, lfeMixLevel: Double = 0) -> [Double]? {
        withResolved(rawInput, rawOutput) { inL, outL, inCount, outCount in
            let lift = dialogueGain.isFinite && dialogueGain > 1 ? dialogueGain : 1
            let lfe = lfeMixLevel.isFinite && lfeMixLevel > 0 ? lfeMixLevel : 0
            if lift == 1, av_channel_layout_compare(&inL, &outL) == 0 { return nil }
            var matrix = [Double](repeating: 0, count: inCount * outCount)
            // rematrix_volume stays 0: positive values overrun an inCount x outCount buffer in swr_build_matrix2.
            let built = matrix.withUnsafeMutableBufferPointer {
                swr_build_matrix2(&inL, &outL, 0.5.squareRoot(), 0.5.squareRoot(), lfe, Double(Int32.max), 0, $0.baseAddress, inCount, AV_MATRIX_ENCODING_NONE, nil)
            }
            guard built >= 0 else { return nil }
            foldWides(&matrix, input: &inL, inCount: inCount, outCount: outCount)
            if lift > 1, let c = frontCentreIndex(of: &inL) { for o in 0..<outCount { matrix[o * inCount + c] *= lift } }
            return matrix
        }
    }

    static func foldWides(_ matrix: inout [Double], input: UnsafePointer<AVChannelLayout>, inCount: Int, outCount: Int) {
        func idx(_ ch: AVChannel) -> Int? { let i = av_channel_layout_index_from_channel(input, ch); return i >= 0 && Int(i) < inCount ? Int(i) : nil }
        func col(_ c: Int) -> [Double] { (0..<outCount).map { matrix[$0 * inCount + c] } }
        let half = 0.5.squareRoot()
        for (wide, front, surrs) in [(AV_CHAN_WIDE_LEFT, AV_CHAN_FRONT_LEFT, [AV_CHAN_SIDE_LEFT, AV_CHAN_BACK_LEFT]),
                                     (AV_CHAN_WIDE_RIGHT, AV_CHAN_FRONT_RIGHT, [AV_CHAN_SIDE_RIGHT, AV_CHAN_BACK_RIGHT])] {
            guard let w = idx(wide), col(w).allSatisfy({ $0 == 0 }), let f = idx(front) else { continue }
            let fCol = col(f); var folded = fCol
            if let sCol = surrs.lazy.compactMap(idx).first.map(col) {
                folded = zip(fCol, sCol).map { half * $0 + half * $1 }
                let fp = folded.reduce(0) { $0 + $1 * $1 }
                if fp > 0 { let s = (fCol.reduce(0) { $0 + $1 * $1 } / fp).squareRoot(); folded = folded.map { $0 * s } }
            }
            for o in 0..<outCount { matrix[o * inCount + w] = folded[o] }
        }
    }

    static func plainFold(input rawInput: UnsafePointer<AVChannelLayout>, output rawOutput: UnsafePointer<AVChannelLayout>, normalized: Bool) -> [Double]? {
        withResolved(rawInput, rawOutput) { inL, outL, inCount, outCount in
            let dropsWide = [AV_CHAN_WIDE_LEFT, AV_CHAN_WIDE_RIGHT].contains { av_channel_layout_index_from_channel(&inL, $0) >= 0 && av_channel_layout_index_from_channel(&outL, $0) < 0 }
            guard dropsWide, var matrix = coefficients(input: &inL, output: &outL, dialogueGain: 1) else { return nil }
            if normalized {
                let peak = (0..<outCount).map { o in (0..<inCount).reduce(0) { $0 + abs(matrix[o * inCount + $1]) } }.max() ?? 1
                if peak > 1 { matrix = matrix.map { $0 / peak } }
            }
            return matrix
        }
    }

    @discardableResult
    private static func setMatrix(_ matrix: [Double], on swr: OpaquePointer, inChannels: Int32, label: String) -> Bool {
        let ret = matrix.withUnsafeBufferPointer { swr_set_matrix(swr, $0.baseAddress, inChannels) }
        if ret < 0 { EngineLog.emitLazy("[AudioShaping] swr_set_matrix refused the \(label) (\(ret)); the default downmix stands", category: .session); return false }
        return true
    }
    static func applyPlainFold(to swr: OpaquePointer, input: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>, outputFormat: AVSampleFormat) {
        if let m = plainFold(input: input, output: output, normalized: av_get_packed_sample_fmt(outputFormat).rawValue < AV_SAMPLE_FMT_FLT.rawValue) {
            setMatrix(m, on: swr, inChannels: input.pointee.nb_channels, label: "wide-pair fold")
        }
    }
    static func applyFold(stage: AudioShapingStage?, to swr: OpaquePointer, input: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>, outputFormat: AVSampleFormat) {
        if let stage { stage.applyMatrix(to: swr, input: input, output: output) } else { applyPlainFold(to: swr, input: input, output: output, outputFormat: outputFormat) }
    }
    static func hasCentre(_ layout: UnsafePointer<AVChannelLayout>) -> Bool { frontCentreIndex(of: layout) != nil }
    @discardableResult
    static func apply(to swr: OpaquePointer, input: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>, dialogueGain: Double, lfeMixLevel: Double) -> Bool {
        guard let m = coefficients(input: input, output: output, dialogueGain: dialogueGain, lfeMixLevel: lfeMixLevel) else { return true }
        return setMatrix(m, on: swr, inChannels: input.pointee.nb_channels, label: "shaping matrix")
    }
}

// MARK: - LoudnessNormalizer

/// Causal ITU-R BS.1770 / EBU R128 loudness lifter (AE#1036) with vectorized `vDSP_biquadD` K-weighting.
final class LoudnessNormalizer {
    static let riseDBPerSecond: Double = 2, fallDBPerSecond: Double = 6
    private static let bins = 750, floorLUFS = -70.0, binWidth = 0.1, delayStride = 6

    let targetLUFS: Double, maxGainDB: Double
    private var sampleRate: Double, channels: Int, weights: [Double], stepLength: Int
    private var biquadSetup: vDSP_biquad_SetupD?, delays: [Double], scratch: [Double] = []
    private var stepFill = 0, stepEnergy = 0.0, recentSteps = [0.0, 0.0, 0.0, 0.0], recentWrite = 0, recentCount = 0
    private var histogramEnergy = [Double](repeating: 0, count: LoudnessNormalizer.bins), histogramCount = [Int](repeating: 0, count: LoudnessNormalizer.bins)
    private(set) var gainDB = 0.0
    private var desiredGainDB = 0.0

    init(targetLUFS: Double, maxGainDB: Double, sampleRate: Int32, layout: UnsafePointer<AVChannelLayout>) {
        self.targetLUFS = targetLUFS; self.maxGainDB = maxGainDB; self.sampleRate = Double(sampleRate); channels = Int(layout.pointee.nb_channels)
        weights = (0..<Int32(channels)).map { Self.weight(av_channel_layout_channel_from_index(layout, UInt32($0))) }
        biquadSetup = Self.makeKWeightingSetup(sampleRate: Double(sampleRate))
        delays = [Double](repeating: 0, count: channels * Self.delayStride); stepLength = max(1, Int(sampleRate) / 10)
    }
    deinit { if let setup = biquadSetup { vDSP_biquad_DestroySetupD(setup) } }

    func rebind(sampleRate newRate: Int32, layout: UnsafePointer<AVChannelLayout>) {
        let newCh = Int(layout.pointee.nb_channels)
        let newW = (0..<Int32(newCh)).map { Self.weight(av_channel_layout_channel_from_index(layout, UInt32($0))) }
        guard Double(newRate) != sampleRate || newW != weights else { return }
        if Double(newRate) != sampleRate {
            if let old = biquadSetup { vDSP_biquad_DestroySetupD(old) }
            biquadSetup = Self.makeKWeightingSetup(sampleRate: Double(newRate))
        }
        sampleRate = Double(newRate); channels = newCh; weights = newW; stepLength = max(1, Int(newRate) / 10); resetFilters()
    }
    static func weight(_ channel: AVChannel) -> Double {
        switch channel {
        case AV_CHAN_LOW_FREQUENCY, AV_CHAN_LOW_FREQUENCY_2: return 0
        case AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT, AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT,
             AV_CHAN_BACK_CENTER, AV_CHAN_SURROUND_DIRECT_LEFT, AV_CHAN_SURROUND_DIRECT_RIGHT: return 1.41
        default: return 1
        }
    }
    var integratedLUFS: Double? {
        var energy = 0.0, count = 0
        for b in 0..<Self.bins where histogramCount[b] > 0 { energy += histogramEnergy[b]; count += histogramCount[b] }
        guard count > 0 else { return nil }
        let first = max(0, Int(((Self.lufs(energy / Double(count)) - 10 - Self.floorLUFS) / Self.binWidth).rounded(.up)))
        energy = 0; count = 0
        for b in first..<Self.bins where histogramCount[b] > 0 { energy += histogramEnergy[b]; count += histogramCount[b] }
        return count > 0 ? Self.lufs(energy / Double(count)) : nil
    }
    static func lufs(_ energy: Double) -> Double { -0.691 + 10 * log10(energy) }

    func process(_ input: UnsafePointer<Float>, into output: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0, channels > 0 else { return }
        let g0 = pow(10, gainDB / 20), s = Double(frames) / sampleRate
        gainDB = desiredGainDB > gainDB ? min(desiredGainDB, gainDB + Self.riseDBPerSecond * s) : max(desiredGainDB, gainDB - Self.fallDBPerSecond * s)
        let g1 = pow(10, gainDB / 20), total = frames * channels
        if g0 == g1 {
            if g1 == 1 { if UnsafePointer(output) != input { output.update(from: input, count: total) } }
            else { var g = Float(g1); vDSP_vsmul(input, 1, &g, output, 1, vDSP_Length(total)) }
        } else {
            let start = frames > 1 ? g0 : g1, step = frames > 1 ? (g1 - g0) / Double(frames - 1) : 0
            for f in 0..<frames { let g = Float(start + step * Double(f)), base = f * channels; for c in 0..<channels { output[base + c] = input[base + c] * g } }
        }
        measure(input, frames: frames)
    }

    private func measure(_ samples: UnsafePointer<Float>, frames: Int) {
        guard let setup = biquadSetup else { return }
        var offset = 0
        while offset < frames {
            let n = min(frames - offset, stepLength - stepFill)
            if scratch.count < n * 2 { scratch = [Double](repeating: 0, count: n * 2) }
            let len = vDSP_Length(n), stride = vDSP_Stride(channels), base = samples + offset * channels
            let chunkEnergy: Double = delays.withUnsafeMutableBufferPointer { dBuf in
                scratch.withUnsafeMutableBufferPointer { buf in
                    let inPtr = buf.baseAddress!, outPtr = inPtr + n, dPtr = dBuf.baseAddress!
                    var sum = 0.0
                    for c in 0..<channels where weights[c] > 0 {
                        vDSP_vspdp(base + c, stride, inPtr, 1, len)
                        var check = 0.0; vDSP_sveD(inPtr, 1, &check, len)
                        if !check.isFinite { for i in 0..<n where !inPtr[i].isFinite { inPtr[i] = 0 } }
                        vDSP_biquadD(setup, dPtr + c * Self.delayStride, inPtr, 1, outPtr, 1, len)
                        var sq = 0.0; vDSP_svesqD(outPtr, 1, &sq, len); sum += weights[c] * sq
                    }
                    return sum
                }
            }
            stepEnergy += chunkEnergy; stepFill += n; if stepFill == stepLength { closeStep() }; offset += n
        }
    }

    private func closeStep() {
        recentSteps[recentWrite] = stepEnergy / Double(stepLength); recentWrite = (recentWrite + 1) & 3
        if recentCount < 4 { recentCount += 1 }; stepEnergy = 0; stepFill = 0
        guard recentCount == 4 else { return }
        let block = (recentSteps[0] + recentSteps[1] + recentSteps[2] + recentSteps[3]) * 0.25
        guard block > 0, block.isFinite else { return }
        let loudness = Self.lufs(block)
        guard loudness >= Self.floorLUFS else { return }
        let bin = min(Self.bins - 1, Int((loudness - Self.floorLUFS) / Self.binWidth))
        histogramEnergy[bin] += block; histogramCount[bin] += 1
        if let measured = integratedLUFS { desiredGainDB = min(max(targetLUFS - measured, 0), maxGainDB) }
    }

    func resetFilters() {
        if delays.count != channels * Self.delayStride { delays = [Double](repeating: 0, count: channels * Self.delayStride) }
        else if !delays.isEmpty { delays.withUnsafeMutableBufferPointer { vDSP_vclrD($0.baseAddress!, 1, vDSP_Length($0.count)) } }
        stepFill = 0; stepEnergy = 0; recentWrite = 0; recentCount = 0
    }

    private static func makeKWeightingSetup(sampleRate: Double) -> vDSP_biquad_SetupD? {
        guard sampleRate > 0 else { return nil }
        var f0 = 1681.974450955533, q = 0.7071752369554196, k = tan(.pi * f0 / sampleRate)
        let vh = pow(10, 3.999843853973347 / 20), vb = pow(vh, 0.4996667741545416), a0 = 1 + k / q + k * k
        let s1 = [(vh + vb * k / q + k * k) / a0, 2 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0, 2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0]
        f0 = 38.13547087602444; q = 0.5003270373238773; k = tan(.pi * f0 / sampleRate); let a0h = 1 + k / q + k * k
        return vDSP_biquad_CreateSetupD(s1 + [1.0, -2.0, 1.0, 2 * (k * k - 1) / a0h, (1 - k / q + k * k) / a0h], 2)
    }
}

// MARK: - AudioShapingGraph

/// libavfilter shaping graph (`dialoguenhance`, `acompressor`, `alimiter`, `aformat`) with persistent AVFrames & PTS ring.
final class AudioShapingGraph {
    static let ceilingDBFS: Double = -1, limiterAttackMilliseconds: Double = 5, limiterReleaseMilliseconds: Double = 50

    private let chain: String, passthroughChain: String, sampleRate: Int32, channels: Int32, layoutDescription: String
    private var inputLayout = AVChannelLayout(), builtLatency = 0, builtFull = false
    let latency: Int, normalizer: LoudnessNormalizer?
    private var gained: [Float] = [], outputPlanes: [UnsafeMutableRawPointer?] = []
    var loudnessGainDB: Double? { normalizer?.gainDB }
    var enhancesDialogue: Bool { latency > 0 }

    private var graph: UnsafeMutablePointer<AVFilterGraph>?, source: UnsafeMutablePointer<AVFilterContext>?, sink: UnsafeMutablePointer<AVFilterContext>?
    private var pushFrame: UnsafeMutablePointer<AVFrame>?, pullFrame: UnsafeMutablePointer<AVFrame>?
    private var inputSamples: Int64 = 0, trimRemaining = 0, pendingRing: [(pts: Int64?, count: Int)] = [], pendingHead = 0, pendingCount = 0
    private(set) var ended = false

    static func usesStereoDialogueEnhance(shaping: AudioShaping, outputChannels: Int32, sourceHasCentre: Bool) -> Bool {
        shaping.clamped.dialogueGainDB > 0 && outputChannels == 2 && !sourceHasCentre
    }
    static func dialogueEnhanceLatency(sampleRate: Int32) -> Int {
        let fft = sampleRate > 100_000 ? 8192 : sampleRate > 50_000 ? 4096 : 2048; return fft - fft / 4
    }
    static func formatPin(outputFormat: AVSampleFormat, layoutDescription: String) -> String {
        "aformat=sample_fmts=\(av_get_sample_fmt_name(outputFormat).map { String(cString: $0) } ?? "flt"):channel_layouts=\(layoutDescription)"
    }

    static func chain(shaping: AudioShaping, stereoDialogueEnhance: Bool, outputFormat: AVSampleFormat, layoutDescription: String) -> String {
        let s = shaping.clamped, f = { (v: Double) in String(format: "%.6f", v) }; var parts: [String] = []
        if stereoDialogueEnhance {
            parts += ["dialoguenhance=original=1:enhance=1:voice=2", "pan=stereo|c0=c0+\(f(s.dialogueGain - 1))*c2|c1=c1+\(f(s.dialogueGain - 1))*c2"]
        }
        if let k = s.compressor {
            let lin = { (db: Double) in pow(10, db / 20) }
            parts.append("acompressor=threshold=\(f(max(lin(k.thresholdDB), 0.000976563))):ratio=\(f(k.ratio)):attack=\(f(k.attackMilliseconds)):release=\(f(k.releaseMilliseconds)):makeup=\(f(lin(k.makeupGainDB))):knee=\(f(min(max(lin(k.kneeDB), 1), 8))):link=maximum:detection=peak")
        }
        parts.append("alimiter=limit=\(f(pow(10, ceilingDBFS / 20))):attack=\(f(limiterAttackMilliseconds)):release=\(f(limiterReleaseMilliseconds)):level=0:latency=1")
        parts.append(formatPin(outputFormat: outputFormat, layoutDescription: layoutDescription))
        return parts.joined(separator: ",")
    }

    init?(shaping: AudioShaping, sampleRate: Int32, layout: UnsafePointer<AVChannelLayout>,
          sourceHasCentre: Bool, outputFormat: AVSampleFormat, normalizer carried: LoudnessNormalizer? = nil) {
        guard let desc = Demuxer.channelLayoutDescription(layout) else { return nil }
        let enhance = Self.usesStereoDialogueEnhance(shaping: shaping, outputChannels: layout.pointee.nb_channels, sourceHasCentre: sourceHasCentre)
        chain = Self.chain(shaping: shaping, stereoDialogueEnhance: enhance, outputFormat: outputFormat, layoutDescription: desc)
        passthroughChain = Self.formatPin(outputFormat: outputFormat, layoutDescription: desc)
        self.sampleRate = sampleRate; channels = layout.pointee.nb_channels; layoutDescription = desc
        latency = enhance ? Self.dialogueEnhanceLatency(sampleRate: sampleRate) : 0
        normalizer = carried ?? shaping.clamped.loudnessTargetLUFS.map { LoudnessNormalizer(targetLUFS: $0, maxGainDB: AudioShaping.maxLoudnessGainDB, sampleRate: sampleRate, layout: layout) }
        av_channel_layout_copy(&inputLayout, layout); pushFrame = av_frame_alloc(); pullFrame = av_frame_alloc()
        guard pushFrame != nil, pullFrame != nil, build(chain, latency: latency) else {
            freeGraph(); av_frame_free(&pushFrame); av_frame_free(&pullFrame); return nil
        }
        builtFull = true
    }

    deinit { freeGraph(); av_frame_free(&pushFrame); av_frame_free(&pullFrame); av_channel_layout_uninit(&inputLayout) }
    private func freeGraph() { avfilter_graph_free(&graph); source = nil; sink = nil }

    private func build(_ chain: String, latency: Int) -> Bool {
        freeGraph()
        guard let g = avfilter_graph_alloc(), let abuf = avfilter_get_by_name("abuffer"), let asink = avfilter_get_by_name("abuffersink") else { return false }
        graph = g
        let args = "time_base=1/\(sampleRate):sample_rate=\(sampleRate):sample_fmt=flt:channel_layout=\(layoutDescription)"
        guard avfilter_graph_create_filter(&source, abuf, "in", args, nil, g) >= 0, avfilter_graph_create_filter(&sink, asink, "out", nil, nil, g) >= 0 else { return false }
        var inputs = avfilter_inout_alloc(), outputs = avfilter_inout_alloc()
        defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
        guard let i = inputs, let o = outputs else { return false }
        o.pointee.name = strdup("in"); o.pointee.filter_ctx = source; o.pointee.pad_idx = 0; o.pointee.next = nil
        i.pointee.name = strdup("out"); i.pointee.filter_ctx = sink; i.pointee.pad_idx = 0; i.pointee.next = nil
        let parsed = avfilter_graph_parse_ptr(g, chain, &inputs, &outputs, nil), rc = parsed >= 0 ? avfilter_graph_config(g, nil) : parsed
        guard rc >= 0 else { EngineLog.emitLazy("[AudioShaping] filter graph refused (\(rc)): \(chain)", category: .session); return false }
        inputSamples = 0; builtLatency = latency; trimRemaining = latency; ended = false; pendingHead = 0; pendingCount = 0
        return true
    }

    func reset() {
        normalizer?.resetFilters()
        if build(chain, latency: latency) { builtFull = true; return }
        builtFull = false
        if build(passthroughChain, latency: 0) {
            EngineLog.emitLazy("[AudioShaping] filter graph could not be rebuilt; audio passes unshaped", category: .session)
        } else {
            freeGraph(); EngineLog.emitLazy("[AudioShaping] filter graph could not be rebuilt, not even unshaped; audio drops until the next rebuild", category: .session)
        }
    }

    func process(_ samples: UnsafePointer<Float>, frames: Int, pts: Int64?, emit: ([UnsafeMutableRawPointer?], Int, Int64?) -> Void) {
        guard frames > 0, !ended, graph != nil else { return }
        pushPending((pts, frames))
        if let normalizer, builtFull {
            let count = frames * Int(channels); if gained.count < count { gained = [Float](repeating: 0, count: count) }
            gained.withUnsafeMutableBufferPointer { normalizer.process(samples, into: $0.baseAddress!, frames: frames); push(UnsafePointer($0.baseAddress!), frames: frames) }
        } else { push(samples, frames: frames) }
        pull(emit: emit)
    }

    func drain(emit: ([UnsafeMutableRawPointer?], Int, Int64?) -> Void) {
        guard !ended, graph != nil else { return }
        if builtLatency > 0 {
            let count = builtLatency * Int(channels); if gained.count < count { gained = [Float](repeating: 0, count: count) }
            gained.withUnsafeMutableBufferPointer { vDSP_vclr($0.baseAddress!, 1, vDSP_Length(count)); push(UnsafePointer($0.baseAddress!), frames: builtLatency) }
        }
        _ = av_buffersrc_add_frame(source, nil); ended = true; pull(emit: emit)
    }

    private func push(_ samples: UnsafePointer<Float>, frames: Int) {
        guard let frame = pushFrame else { return }
        defer { av_frame_unref(frame) }
        frame.pointee.format = AV_SAMPLE_FMT_FLT.rawValue; frame.pointee.sample_rate = sampleRate; frame.pointee.nb_samples = Int32(frames)
        guard av_channel_layout_copy(&frame.pointee.ch_layout, &inputLayout) >= 0, av_frame_get_buffer(frame, 0) >= 0, let dst = frame.pointee.data.0 else { return }
        memcpy(dst, samples, frames * Int(channels) * MemoryLayout<Float>.size)
        frame.pointee.pts = inputSamples; inputSamples += Int64(frames)
        let ret = av_buffersrc_add_frame_flags(source, frame, 0)
        if ret < 0 { EngineLog.emitLazy("[AudioShaping] filter graph rejected \(frames) samples (\(ret))", category: .session) }
    }

    private func pull(emit: ([UnsafeMutableRawPointer?], Int, Int64?) -> Void) {
        guard let out = pullFrame else { return }
        while av_buffersink_get_frame(sink, out) >= 0 {
            defer { av_frame_unref(out) }
            var offset = 0, count = Int(out.pointee.nb_samples)
            if trimRemaining > 0 { let d = min(trimRemaining, count); trimRemaining -= d; offset = d; count -= d }
            guard count > 0 else { continue }
            let fmt = AVSampleFormat(rawValue: out.pointee.format), planar = av_sample_fmt_is_planar(fmt) != 0
            let bytes = Int(av_get_bytes_per_sample(fmt)), ch = Int(out.pointee.ch_layout.nb_channels)
            let planeCount = planar ? ch : 1, step = planar ? bytes : bytes * ch
            outputPlanes.removeAll(keepingCapacity: true)
            for p in 0..<planeCount { outputPlanes.append(out.pointee.extended_data[p].map { UnsafeMutableRawPointer($0) + offset * step }) }
            emit(outputPlanes, count, takePTS(count))
        }
    }

    private func pushPending(_ item: (pts: Int64?, count: Int)) {
        if pendingCount == pendingRing.count {
            var next = [(pts: Int64?, count: Int)](repeating: (nil, 0), count: max(8, pendingRing.count * 2))
            for i in 0..<pendingCount { next[i] = pendingRing[(pendingHead + i) % pendingRing.count] }
            pendingRing = next; pendingHead = 0
        }
        pendingRing[(pendingHead + pendingCount) % pendingRing.count] = item; pendingCount += 1
    }

    private func takePTS(_ count: Int) -> Int64? {
        guard pendingCount > 0 else { return nil }
        let pts = pendingRing[pendingHead].pts; var left = count
        while left > 0, pendingCount > 0 {
            if pendingRing[pendingHead].count > left {
                pendingRing[pendingHead].count -= left; pendingRing[pendingHead].pts = pendingRing[pendingHead].pts.map { $0 + Int64(left) }; left = 0
            } else { left -= pendingRing[pendingHead].count; pendingHead = (pendingHead + 1) % pendingRing.count; pendingCount -= 1 }
        }
        return pts
    }
}

// MARK: - AudioShapingStage & BedShaper

final class AudioShapingStage {
    typealias Emit = ([UnsafeMutableRawPointer?], Int, Int64?) -> Void

    let shaping: AudioShaping
    private let outputFormat: AVSampleFormat
    private var sampleRate: Int32 = 0, outputLayout = AVChannelLayout(), rendererLayout = AVChannelLayout(), rendered: [Float] = [], mismatchLogged = false
    private(set) var graph: AudioShapingGraph?, renderer: BinauralRenderer?
    var hasGraph: Bool { graph != nil }
    var loudnessGainDB: Double? { graph?.loudnessGainDB }

    init(shaping: AudioShaping, outputFormat: AVSampleFormat) { self.shaping = shaping.clamped; self.outputFormat = outputFormat }
    deinit { av_channel_layout_uninit(&outputLayout); av_channel_layout_uninit(&rendererLayout) }

    func resamplerLayout(source: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>, into layout: inout AVChannelLayout) {
        wantedBed(source: source, output: output, into: &layout)
        guard renderer != nil, av_channel_layout_compare(&layout, &rendererLayout) == 0 else { av_channel_layout_uninit(&layout); av_channel_layout_copy(&layout, output); return }
    }
    private func wantedBed(source: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>, into layout: inout AVChannelLayout) {
        av_channel_layout_uninit(&layout)
        guard graph != nil, Self.rendersBinaural(shaping: shaping, source: source, output: output) else { av_channel_layout_copy(&layout, output); return }
        Self.binauralBed(for: source, into: &layout)
    }
    static func rendersBinaural(shaping: AudioShaping, source: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>) -> Bool {
        BinauralRenderer.isAvailable && output.pointee.nb_channels == 2 && shaping.rendersBinaural(sourceChannels: source.pointee.nb_channels)
    }
    static func binauralBed(for source: UnsafePointer<AVChannelLayout>, into layout: inout AVChannelLayout) {
        av_channel_layout_uninit(&layout)
        if BinauralRenderer.labels(for: source) != nil { resolveChannelLayout(source, into: &layout) } else { av_channel_layout_default(&layout, 8) }
    }
    private func syncRenderer(sampleRate rate: Int32, source: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>) {
        var bed = AVChannelLayout(); defer { av_channel_layout_uninit(&bed) }
        wantedBed(source: source, output: output, into: &bed)
        guard av_channel_layout_compare(&bed, output) != 0 else { renderer = nil; av_channel_layout_uninit(&rendererLayout); return }
        if let cur = renderer, cur.sampleRate == rate, av_channel_layout_compare(&rendererLayout, &bed) == 0 { return }
        let next = BinauralRenderer.labels(for: &bed).flatMap { BinauralRenderer(labels: $0, sampleRate: rate) }
        renderer = next; av_channel_layout_uninit(&rendererLayout); if next != nil { av_channel_layout_copy(&rendererLayout, &bed) }
        EngineLog.emitLazy("[AudioShaping] binaural: " + (next.map { "\($0.inputChannels)ch bed -> 2ch at \(rate) Hz" } ?? "the spatial mixer refused the bed, folding to stereo instead"), category: .session)
    }
    @discardableResult
    func applyMatrix(to swr: OpaquePointer, input: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>) -> Bool {
        AudioShapingMatrix.apply(to: swr, input: input, output: output, dialogueGain: shaping.dialogueGain, lfeMixLevel: shaping.lfeMixLevel)
    }
    func rebuildNeeded(sampleRate newRate: Int32, outputLayout newLayout: UnsafePointer<AVChannelLayout>, sourceLayout: UnsafePointer<AVChannelLayout>) -> Bool {
        guard let old = graph else { return false }
        if old.ended || newRate != sampleRate || av_channel_layout_compare(&outputLayout, newLayout) != 0 { return true }
        return AudioShapingGraph.usesStereoDialogueEnhance(shaping: shaping, outputChannels: newLayout.pointee.nb_channels, sourceHasCentre: AudioShapingMatrix.hasCentre(sourceLayout)) != old.enhancesDialogue
    }
    func drainIfRebuilding(sampleRate newRate: Int32, outputLayout newLayout: UnsafePointer<AVChannelLayout>, sourceLayout: UnsafePointer<AVChannelLayout>, emit: Emit) {
        if rebuildNeeded(sampleRate: newRate, outputLayout: newLayout, sourceLayout: sourceLayout) { graph?.drain(emit: emit) }
    }

    @discardableResult
    func configure(sampleRate newRate: Int32, outputLayout newLayout: UnsafePointer<AVChannelLayout>, sourceLayout: UnsafePointer<AVChannelLayout>, emit: Emit?) -> Bool {
        defer { syncRenderer(sampleRate: sampleRate, source: sourceLayout, output: &outputLayout) }
        if let old = graph {
            guard rebuildNeeded(sampleRate: newRate, outputLayout: newLayout, sourceLayout: sourceLayout) else { return true }
            old.normalizer?.rebind(sampleRate: newRate, layout: newLayout)
            guard let next = AudioShapingGraph(shaping: shaping, sampleRate: newRate, layout: newLayout,
                                               sourceHasCentre: AudioShapingMatrix.hasCentre(sourceLayout), outputFormat: outputFormat, normalizer: old.normalizer) else {
                let keeps = !old.ended && newRate == sampleRate && av_channel_layout_compare(&outputLayout, newLayout) == 0
                if !keeps { graph = nil }
                EngineLog.emitLazy("[AudioShaping] filter graph could not follow a source layout change; " + (keeps ? "the previous graph keeps serving" : "audio passes unshaped"), category: .session)
                return graph != nil
            }
            if let emit { old.drain(emit: emit) }
            graph = next
        } else {
            graph = AudioShapingGraph(shaping: shaping, sampleRate: newRate, layout: newLayout, sourceHasCentre: AudioShapingMatrix.hasCentre(sourceLayout), outputFormat: outputFormat)
        }
        sampleRate = newRate; av_channel_layout_uninit(&outputLayout); av_channel_layout_copy(&outputLayout, newLayout)
        return graph != nil
    }

    func process(_ samples: UnsafePointer<Float>, frames: Int, channels: Int, pts: Int64?, emit: Emit) {
        guard let graph else { return }
        guard let renderer, channels == renderer.inputChannels, channels != Int(outputLayout.nb_channels) else {
            if channels != Int(outputLayout.nb_channels) {
                if !mismatchLogged { mismatchLogged = true; EngineLog.emitLazy("[AudioShaping] \(channels)ch input with no renderer for it; dropped", category: .session) }
                return
            }
            graph.process(samples, frames: frames, pts: pts, emit: emit); return
        }
        if rendered.count < frames * 2 { rendered = [Float](repeating: 0, count: frames * 2) }
        rendered.withUnsafeMutableBufferPointer { renderer.render(.interleaved(samples), frames: frames, into: $0.baseAddress!); graph.process(UnsafePointer($0.baseAddress!), frames: frames, pts: pts, emit: emit) }
    }

    func drain(emit: Emit) { graph?.drain(emit: emit) }
    func reset() { graph?.reset(); renderer?.reset() }
}

final class BedShaper {
    let channels: Int, shaping: AudioShaping
    private let centre: Int?, dialogueGain: Float, graph: AudioShapingGraph
    private var lifted: [Float] = []
    var loudnessGainDB: Double? { graph.loudnessGainDB }

    init?(shaping: AudioShaping, speakers: [SpatialSpeaker], sampleRate: Int) {
        let c = shaping.clamped; var layout = AVChannelLayout(); defer { av_channel_layout_uninit(&layout) }
        guard !speakers.isEmpty, av_channel_layout_custom_init(&layout, Int32(speakers.count)) >= 0 else { return nil }
        for (i, s) in speakers.enumerated() { layout.u.map[i].id = s.avChannel }
        guard let graph = AudioShapingGraph(shaping: c, sampleRate: Int32(sampleRate), layout: &layout, sourceHasCentre: true, outputFormat: AV_SAMPLE_FMT_FLT) else { return nil }
        self.graph = graph; self.shaping = c; channels = speakers.count; centre = speakers.firstIndex(of: .center); dialogueGain = Float(c.dialogueGain)
    }
    private static func forward(_ planes: [UnsafeMutableRawPointer?], _ count: Int, _ pts: Int64?, to emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        if let base = planes.first ?? nil { emit(UnsafePointer(base.assumingMemoryBound(to: Float.self)), count, pts) }
    }
    func process(_ samples: UnsafePointer<Float>, frames: Int, position: Int64, emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        guard frames > 0 else { return }
        withoutActuallyEscaping(emit) { emit in
            let cb: ([UnsafeMutableRawPointer?], Int, Int64?) -> Void = { Self.forward($0, $1, $2, to: emit) }
            guard let centre, dialogueGain != 1 else { graph.process(samples, frames: frames, pts: position, emit: cb); return }
            let count = frames * channels; if lifted.count < count { lifted = [Float](repeating: 0, count: count) }
            lifted.withUnsafeMutableBufferPointer { out in
                let dst = out.baseAddress!; dst.update(from: samples, count: count)
                var g = dialogueGain; vDSP_vsmul(dst + centre, vDSP_Stride(channels), &g, dst + centre, vDSP_Stride(channels), vDSP_Length(frames))
                graph.process(UnsafePointer(dst), frames: frames, pts: position, emit: cb)
            }
        }
    }
    func drain(emit: (UnsafePointer<Float>, Int, Int64?) -> Void) { graph.drain { Self.forward($0, $1, $2, to: emit) } }
    func reset() { graph.reset() }
}

// MARK: - BinauralRenderer

final class BinauralRenderer {
    static let maxFramesPerSlice = 4096, outputGainDB: Float = -3
    static let isAvailable: Bool = { var d = componentDescription; return AudioComponentFindNext(nil, &d) != nil }()
    private static var componentDescription: AudioComponentDescription {
        .init(componentType: kAudioUnitType_Mixer, componentSubType: kAudioUnitSubType_SpatialMixer,
              componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    }

    private static let directLabels: [AVChannel.RawValue: AudioChannelLabel] = [
        AV_CHAN_FRONT_LEFT.rawValue: kAudioChannelLabel_Left, AV_CHAN_FRONT_RIGHT.rawValue: kAudioChannelLabel_Right, AV_CHAN_FRONT_CENTER.rawValue: kAudioChannelLabel_Center,
        AV_CHAN_LOW_FREQUENCY.rawValue: kAudioChannelLabel_LFEScreen, AV_CHAN_LOW_FREQUENCY_2.rawValue: kAudioChannelLabel_LFE2,
        AV_CHAN_SIDE_LEFT.rawValue: kAudioChannelLabel_LeftSurround, AV_CHAN_SIDE_RIGHT.rawValue: kAudioChannelLabel_RightSurround, AV_CHAN_BACK_CENTER.rawValue: kAudioChannelLabel_CenterSurround,
        AV_CHAN_FRONT_LEFT_OF_CENTER.rawValue: kAudioChannelLabel_LeftCenter, AV_CHAN_FRONT_RIGHT_OF_CENTER.rawValue: kAudioChannelLabel_RightCenter,
        AV_CHAN_WIDE_LEFT.rawValue: kAudioChannelLabel_LeftWide, AV_CHAN_WIDE_RIGHT.rawValue: kAudioChannelLabel_RightWide,
        AV_CHAN_TOP_FRONT_LEFT.rawValue: kAudioChannelLabel_VerticalHeightLeft, AV_CHAN_TOP_FRONT_RIGHT.rawValue: kAudioChannelLabel_VerticalHeightRight, AV_CHAN_TOP_FRONT_CENTER.rawValue: kAudioChannelLabel_VerticalHeightCenter,
        AV_CHAN_TOP_SIDE_LEFT.rawValue: kAudioChannelLabel_LeftTopMiddle, AV_CHAN_TOP_SIDE_RIGHT.rawValue: kAudioChannelLabel_RightTopMiddle,
        AV_CHAN_TOP_BACK_LEFT.rawValue: kAudioChannelLabel_LeftTopRear, AV_CHAN_TOP_BACK_RIGHT.rawValue: kAudioChannelLabel_RightTopRear,
        AV_CHAN_TOP_BACK_CENTER.rawValue: kAudioChannelLabel_TopBackCenter, AV_CHAN_TOP_CENTER.rawValue: kAudioChannelLabel_TopCenterSurround,
    ]

    static func labels(for layout: UnsafePointer<AVChannelLayout>) -> [AudioChannelLabel]? {
        let count = Int(layout.pointee.nb_channels); guard count > 0 else { return nil }
        var resolved = AVChannelLayout(); defer { av_channel_layout_uninit(&resolved) }; resolveChannelLayout(layout, into: &resolved)
        let chs = (0..<count).map { av_channel_layout_channel_from_index(&resolved, UInt32($0)) }
        let hasSides = chs.contains(AV_CHAN_SIDE_LEFT) || chs.contains(AV_CHAN_SIDE_RIGHT)
        var out: [AudioChannelLabel] = []; out.reserveCapacity(count)
        for ch in chs {
            let label: AudioChannelLabel? = ch == AV_CHAN_BACK_LEFT ? (hasSides ? kAudioChannelLabel_RearSurroundLeft : kAudioChannelLabel_LeftSurround)
                : ch == AV_CHAN_BACK_RIGHT ? (hasSides ? kAudioChannelLabel_RearSurroundRight : kAudioChannelLabel_RightSurround)
                : directLabels[ch.rawValue]
            guard let label else { return nil }; out.append(label)
        }
        return out
    }

    enum Input { case interleaved(UnsafePointer<Float>), planar([UnsafePointer<Float>]) }

    let inputChannels: Int, sampleRate: Int32
    private let unit: AudioUnit, gain: Float, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, outputList: UnsafeMutableAudioBufferListPointer
    private var input: Input?, inputOffset = 0, sampleTime: Float64 = 0

    init?(labels: [AudioChannelLabel], sampleRate: Int32) {
        guard !labels.isEmpty, sampleRate > 0 else { return nil }
        var desc = Self.componentDescription, created: AudioUnit?
        guard let comp = AudioComponentFindNext(nil, &desc), AudioComponentInstanceNew(comp, &created) == noErr, let unit = created else { return nil }
        self.unit = unit; inputChannels = labels.count; self.sampleRate = sampleRate; gain = pow(10, Self.outputGainDB / 20)
        left = .allocate(capacity: Self.maxFramesPerSlice); right = .allocate(capacity: Self.maxFramesPerSlice)
        outputList = AudioBufferList.allocate(maximumBuffers: 2)
        guard configure(labels: labels) else { return nil }
    }

    deinit { AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit); left.deallocate(); right.deallocate(); free(outputList.unsafeMutablePointer) }

    private func configure(labels: [AudioChannelLabel]) -> Bool {
        func set<T>(_ id: AudioUnitPropertyID, _ scope: AudioUnitScope, _ value: T) -> Bool {
            withUnsafePointer(to: value) { AudioUnitSetProperty(unit, id, scope, 0, $0, UInt32(MemoryLayout<T>.size)) == noErr }
        }
        func fmt(_ ch: Int) -> AudioStreamBasicDescription {
            .init(mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
                  mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked,
                  mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(ch), mBitsPerChannel: 32, mReserved: 0)
        }
        guard set(kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, UInt32(1)),
              set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, fmt(labels.count)),
              set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, fmt(2)), setInputLayout(labels),
              set(kAudioUnitProperty_SpatialMixerSourceMode, kAudioUnitScope_Input, AUSpatialMixerSourceMode.spatialMixerSourceMode_AmbienceBed.rawValue),
              set(kAudioUnitProperty_SpatializationAlgorithm, kAudioUnitScope_Input, AUSpatializationAlgorithm.spatializationAlgorithm_UseOutputType.rawValue),
              set(kAudioUnitProperty_SpatialMixerOutputType, kAudioUnitScope_Global, AUSpatialMixerOutputType.spatialMixerOutputType_Headphones.rawValue),
              set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, UInt32(Self.maxFramesPerSlice)) else { return false }
        var stereo = AudioChannelLayout(); stereo.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        _ = AudioUnitSetProperty(unit, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Output, 0, &stereo, UInt32(MemoryLayout<AudioChannelLayout>.size))
        #if !os(visionOS)
        if #available(iOS 18, tvOS 18, *) { _ = set(kAudioUnitProperty_SpatialMixerEnableHeadTracking, kAudioUnitScope_Global, UInt32(0)) }
        #endif
        if #available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *) {
            _ = set(kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode, kAudioUnitScope_Global, AUSpatialMixerPersonalizedHRTFMode.auto.rawValue)
        }
        var cb = AURenderCallbackStruct(inputProc: { refCon, _, _, _, frames, ioData in
            Unmanaged<BinauralRenderer>.fromOpaque(refCon).takeUnretainedValue().supply(frames: Int(frames), into: ioData)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        return AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr && AudioUnitInitialize(unit) == noErr
    }

    private func setInputLayout(_ labels: [AudioChannelLabel]) -> Bool {
        let size = MemoryLayout<AudioChannelLayout>.size + (labels.count - 1) * MemoryLayout<AudioChannelDescription>.stride
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioChannelLayout>.alignment); defer { raw.deallocate() }
        memset(raw, 0, size); let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions; layout.pointee.mNumberChannelDescriptions = UInt32(labels.count)
        let descs = (raw + MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions)!).assumingMemoryBound(to: AudioChannelDescription.self)
        for (i, label) in labels.enumerated() { descs[i].mChannelLabel = label }
        return AudioUnitSetProperty(unit, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Input, 0, layout, UInt32(size)) == noErr
    }

    func render(_ input: Input, frames: Int, into output: UnsafeMutablePointer<Float>) {
        var done = 0, g = gain
        while done < frames {
            let slice = min(Self.maxFramesPerSlice, frames - done)
            self.input = input; inputOffset = done
            outputList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(slice * 4), mData: left)
            outputList[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(slice * 4), mData: right)
            var flags = AudioUnitRenderActionFlags(), stamp = AudioTimeStamp(); stamp.mFlags = .sampleTimeValid; stamp.mSampleTime = sampleTime
            let status = AudioUnitRender(unit, &flags, &stamp, 0, UInt32(slice), outputList.unsafeMutablePointer)
            sampleTime += Float64(slice); let out = output + done * 2
            if status == noErr { let len = vDSP_Length(slice); vDSP_vsmul(left, 1, &g, out, 2, len); vDSP_vsmul(right, 1, &g, out + 1, 2, len) }
            else { out.update(repeating: 0, count: slice * 2) }
            done += slice
        }
        self.input = nil
    }

    func reset() { AudioUnitReset(unit, kAudioUnitScope_Global, 0); sampleTime = 0 }

    private func supply(frames: Int, into ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let ioData else { return kAudio_ParamError }
        for (ch, buffer) in UnsafeMutableAudioBufferListPointer(ioData).enumerated() {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            switch input {
            case .interleaved(let base)?:
                let stride = inputChannels; var src = base + inputOffset * stride + ch
                for f in 0..<frames { data[f] = src.pointee; if f + 1 < frames { src += stride } }
            case .planar(let planes)? where ch < planes.count: data.update(from: planes[ch] + inputOffset, count: frames)
            default: data.update(repeating: 0, count: frames)
            }
        }
        return noErr
    }
}
