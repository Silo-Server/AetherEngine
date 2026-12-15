import Foundation
import AetherLibavcodec
import AetherLibavfilter
import AetherLibavutil

/// Decides at load whether an interlaced NTSC source is hard-telecined 24p film or native interlaced video (#853).
enum TelecineCadenceProbe {
    static let startFrameCeiling = 300
    static let packetBudget = 3000
    static let wallClockBudget: TimeInterval = 2.0
    static let unflaggedFrameLimit = 30

    enum Gate: Equatable { case sample, force, skip(String) }

    static func gate(mode: InverseTelecineMode, isLive: Bool, isSeekable: Bool, codecID: AVCodecID,
                     fieldOrder: AVFieldOrder, frameRate: Double?, codedHeight: Int32) -> Gate {
        if mode == .off { return .skip("LoadOptions.inverseTelecine is .off") }
        guard alwaysDecodesInSoftware(codecID) else { return .skip("the codec can route native") }
        guard let frameRate, isNTSCRate(frameRate) else { return .skip("not a 29.97 / 30 fps source") }
        guard fieldOrder != AV_FIELD_PROGRESSIVE else { return .skip("declared progressive") }
        if mode == .force { return .force }
        guard codecID == AV_CODEC_ID_MPEG2VIDEO else { return .skip("not MPEG-2") }
        guard !isLive else { return .skip("live") }
        guard isSeekable else { return .skip("the source cannot seek back after a sample") }
        guard codedHeight > 0, codedHeight <= 576 else { return .skip("not SD") }
        return .sample
    }

    static func alwaysDecodesInSoftware(_ codecID: AVCodecID) -> Bool {
        codecID != AV_CODEC_ID_NONE && codecID != AV_CODEC_ID_H264 && codecID != AV_CODEC_ID_HEVC && codecID != AV_CODEC_ID_AV1
    }

    static func isNTSCRate(_ fps: Double) -> Bool { abs(fps - 30000.0 / 1001.0) < 0.01 || abs(fps - 30) < 0.01 }

    struct Report: Sendable, Equatable {
        var frames = 0, decided = 0, progressiveShare = 0.0, cadenceShare = 0.0, elapsedMs = 0
        var summary: String {
            "progressive \(Int((progressiveShare * 100).rounded()))% of \(decided) decided frames, cadence \(Int((cadenceShare * 100).rounded()))%, \(frames) frames in \(elapsedMs) ms"
        }
    }

    enum Verdict: Sendable, Equatable {
        case film(Report), video(Report), inconclusive(reason: String, Report)
        var isFilm: Bool { if case .film = self { return true }; return false }
        var report: Report { switch self { case .film(let r), .video(let r), .inconclusive(_, let r): return r } }
        var label: String { switch self { case .film: return "film"; case .video: return "video"; case .inconclusive(let r, _): return "inconclusive (\(r))" } }
    }

    static func run(demuxer: Demuxer, streamIndex: Int32, startSeconds: Double?, frameRate: DeinterlaceConfig.SourceFrameRate,
                    frameCeiling: Int = TelecineCadenceProbe.startFrameCeiling, packetBudget: Int = TelecineCadenceProbe.packetBudget,
                    wallClockBudget: TimeInterval = TelecineCadenceProbe.wallClockBudget) -> Verdict {
        let started = DispatchTime.now()
        var report = Report()
        func finish(_ make: (Report) -> Verdict) -> Verdict {
            report.elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
            return make(report)
        }
        guard streamIndex >= 0, let stream = demuxer.stream(at: streamIndex), let codecpar = stream.pointee.codecpar else {
            return finish { .inconclusive(reason: "no video stream", $0) }
        }
        let deadline = Date(timeIntervalSinceNow: wallClockBudget)
        if let startSeconds, startSeconds > 1,
           !demuxer.seekBounded(to: startSeconds, timeout: max(0.05, deadline.timeIntervalSinceNow)) {
            return finish { .inconclusive(reason: "the start position did not seek", $0) }
        }

        let sampler = TelecineCadenceSampler(timeBase: stream.pointee.time_base, frameRate: frameRate)
        var analyzer = TelecineCadenceAnalyzer(), decodedFrames = 0, flaggedFrames = 0, stop: Verdict?
        func record(_ evidence: TelecineCadenceAnalyzer.Evidence? = nil) {
            let e = evidence ?? analyzer.evidence(from: 0)
            report.frames = analyzer.samples.count; report.decided = e.decided
            report.progressiveShare = e.progressiveShare; report.cadenceShare = e.cadenceShare
        }

        let sampleResult: (packetsRead: Int, timedOut: Bool)
        do {
            sampleResult = try FFmpegDecoderContext.sampleVideoFrames(
                demuxer: demuxer, streamIndex: streamIndex, codecpar: codecpar, skipLoopFilter: false,
                packetBudget: packetBudget, deadline: deadline,
                shouldContinue: { stop == nil && analyzer.samples.count < frameCeiling }
            ) { frame in
                decodedFrames += 1
                if frame.pointee.repeat_pict > 0 {
                    record(); stop = finish { .inconclusive(reason: "soft telecine (the decoder repeats fields)", $0) }; return false
                }
                if (frame.pointee.flags & (1 << 3)) != 0 { flaggedFrames += 1 }
                if flaggedFrames == 0, decodedFrames >= unflaggedFrameLimit {
                    record(); stop = finish { .inconclusive(reason: "the frames are not interlaced", $0) }; return false
                }
                guard let samples = sampler.push(frame) else {
                    record(); stop = finish { .inconclusive(reason: "the sample graph failed", $0) }; return false
                }
                for sample in samples { analyzer.append(sample) }
                if let (decision, evidence) = analyzer.adaptiveDecision() {
                    record(evidence); stop = finish { decision == .film ? .film($0) : .video($0) }; return false
                }
                return analyzer.samples.count < frameCeiling
            }
        } catch FFmpegDecoderContext.Failure.allocation { return finish { .inconclusive(reason: "no decoder", $0) } }
        catch { return finish { .inconclusive(reason: "decoder open failed", $0) } }
        if let stop { return stop }

        for sample in sampler.finish() { analyzer.append(sample) }
        if let (decision, evidence) = analyzer.adaptiveDecision() {
            record(evidence); return finish { decision == .film ? .film($0) : .video($0) }
        }
        record()
        if analyzer.samples.count < frameCeiling, sampleResult.timedOut || sampleResult.packetsRead >= packetBudget {
            let reason = sampleResult.timedOut ? "wall-clock budget" : "packet budget"
            return finish { .inconclusive(reason: "\(reason) spent after \(analyzer.samples.count) frames", $0) }
        }
        let (decision, evidence) = analyzer.finalDecision(); record(evidence)
        switch decision {
        case .film: return finish { .film($0) }
        case .video: return finish { .video($0) }
        case .undecided(let reason): return finish { .inconclusive(reason: reason, $0) }
        }
    }
}

/// Pure cadence decision over per-frame samples with O(1) incremental prefix updates (#853).
struct TelecineCadenceAnalyzer: Sendable {
    enum FieldClass: Sendable, Equatable { case progressive, interlaced, undetermined }
    struct Sample: Sendable, Equatable { var fieldClass: FieldClass, difference: Double? }
    enum Decision: Sendable, Equatable { case film, video, undecided(String) }

    struct Evidence: Sendable, Equatable {
        var decided = 0, progressive = 0, movingCycles = 0, cadenceHits = 0, everyFrameMovingCycles = 0
        var progressiveShare: Double { decided > 0 ? Double(progressive) / Double(decided) : 0 }
        var cadenceShare: Double { movingCycles > 1 ? Double(cadenceHits) / Double(movingCycles - 1) : 0 }
    }

    static let decidedWindow = 60, minimumCadenceHits = 4, videoMovingCycles = 20, videoCadenceHits = 1, minimumDecided = 60
    static let filmProgressiveShare = 0.90, filmCadenceShare = 0.15, repeatedFrameRatio = 0.35
    static let stillCycleFloor = 1.0, videoProgressiveShare = 0.25, everyFrameMovesFloor = 8.0

    private struct CyclePrefix: Sendable { var moving = 0, hits = 0, everyMoving = 0, hitAtCycle = false }

    private(set) var samples: [Sample] = []
    private var decidedPrefix = [0], progressivePrefix = [0], decidedIndices: [Int] = []
    private var cyclePrefixes: [[CyclePrefix]] = Array(repeating: [CyclePrefix()], count: 5)
    private var lastPhase: [Int?] = Array(repeating: nil, count: 5)

    mutating func append(_ sample: Sample) {
        let idx = samples.count; samples.append(sample)
        let isDecided = sample.fieldClass != .undetermined
        decidedPrefix.append(decidedPrefix[idx] + (isDecided ? 1 : 0))
        progressivePrefix.append(progressivePrefix[idx] + (sample.fieldClass == .progressive ? 1 : 0))
        if isDecided { decidedIndices.append(idx) }

        guard samples.count >= 5 else { return }
        let base = samples.count - 5, alignment = base % 5
        var prev = cyclePrefixes[alignment][cyclePrefixes[alignment].count - 1]; prev.hitAtCycle = false
        guard let d0 = samples[base].difference, let d1 = samples[base + 1].difference,
              let d2 = samples[base + 2].difference, let d3 = samples[base + 3].difference,
              let d4 = samples[base + 4].difference else {
            lastPhase[alignment] = nil; cyclePrefixes[alignment].append(prev); return
        }
        var lowIdx = 0, lowVal = d0, secondVal = Double.infinity
        @inline(__always) func consider(_ offset: Int, _ v: Double) {
            if v < lowVal { secondVal = lowVal; lowVal = v; lowIdx = offset } else if v < secondVal { secondVal = v }
        }
        consider(1, d1); consider(2, d2); consider(3, d3); consider(4, d4)
        guard secondVal >= Self.stillCycleFloor else {
            lastPhase[alignment] = nil; cyclePrefixes[alignment].append(prev); return
        }
        prev.moving += 1
        if lowVal >= Self.everyFrameMovesFloor { prev.everyMoving += 1 }
        let repeats = lowVal < Self.repeatedFrameRatio * secondVal
        if repeats, lastPhase[alignment] == lowIdx { prev.hits += 1; prev.hitAtCycle = true }
        lastPhase[alignment] = repeats ? lowIdx : nil
        cyclePrefixes[alignment].append(prev)
    }

    func evidence(from start: Int) -> Evidence {
        guard start >= 0, start < samples.count else { return Evidence() }
        var e = Evidence(decided: decidedPrefix[samples.count] - decidedPrefix[start],
                         progressive: progressivePrefix[samples.count] - progressivePrefix[start])
        let r = start % 5, c0 = (start - r) / 5, cEnd = (samples.count - r) / 5
        if cEnd > c0 {
            let p = cyclePrefixes[r]
            e.movingCycles = p[cEnd].moving - p[c0].moving
            e.everyFrameMovingCycles = p[cEnd].everyMoving - p[c0].everyMoving
            e.cadenceHits = (p[cEnd].hits - p[c0].hits) - (p[c0 + 1].hitAtCycle ? 1 : 0)
        }
        return e
    }

    func trailingWindowStart() -> Int? {
        decidedIndices.count >= Self.decidedWindow ? decidedIndices[decidedIndices.count - Self.decidedWindow] : nil
    }

    static func isFilm(_ e: Evidence) -> Bool {
        e.decided >= minimumDecided && e.progressiveShare >= filmProgressiveShare
            && e.cadenceShare >= filmCadenceShare && e.cadenceHits >= minimumCadenceHits
    }

    func adaptiveDecision() -> (Decision, Evidence)? {
        guard let windowStart = trailingWindowStart() else { return nil }
        let window = evidence(from: windowStart)
        if Self.isFilm(window) { return (.film, window) }
        let all = evidence(from: 0)
        if all.progressiveShare <= Self.videoProgressiveShare, all.cadenceHits == 0 { return (.video, all) }
        if all.everyFrameMovingCycles >= Self.videoMovingCycles, all.cadenceHits <= Self.videoCadenceHits { return (.video, all) }
        return nil
    }

    func finalDecision() -> (Decision, Evidence) {
        let all = evidence(from: 0)
        guard all.decided >= Self.minimumDecided else { return (.undecided("only \(all.decided) decided frames"), all) }
        if Self.isFilm(all) { return (.film, all) }
        if let windowStart = trailingWindowStart() {
            let window = evidence(from: windowStart)
            if Self.isFilm(window) { return (.film, window) }
        }
        if all.progressiveShare < 0.75 || all.cadenceShare < Self.filmCadenceShare { return (.video, all) }
        return (.undecided("no clean film window"), all)
    }
}

/// Runs decoded frames through `fieldmatch,idet` and measures worst 16x16 block luma diff in-place (#853).
final class TelecineCadenceSampler {
    static let chain = "fieldmatch=order=auto:combmatch=none,idet"
    static let blockSide = 16
    private static let blockRows = [0, 1, 4, 5, 8, 9, 12, 13]
    private static let samplesPerBlock = 64

    private let timeBase: AVRational, frameRate: DeinterlaceConfig.SourceFrameRate
    private var graph: UnsafeMutablePointer<AVFilterGraph>?, srcCtx: UnsafeMutablePointer<AVFilterContext>?, sinkCtx: UnsafeMutablePointer<AVFilterContext>?
    private var out: UnsafeMutablePointer<AVFrame>?, previousLuma: [UInt8] = [], hasPreviousLuma = false, failed = false

    init(timeBase: AVRational, frameRate: DeinterlaceConfig.SourceFrameRate) { self.timeBase = timeBase; self.frameRate = frameRate }
    deinit { if graph != nil { avfilter_graph_free(&graph) }; if out != nil { av_frame_free(&out) } }

    func push(_ frame: UnsafeMutablePointer<AVFrame>) -> [TelecineCadenceAnalyzer.Sample]? {
        guard !failed else { return nil }
        if graph == nil, !build(for: frame) { failed = true; return nil }
        guard let src = srcCtx, av_buffersrc_add_frame_flags(src, frame, Int32(AV_BUFFERSRC_FLAG_KEEP_REF)) >= 0 else { failed = true; return nil }
        return pull()
    }

    func finish() -> [TelecineCadenceAnalyzer.Sample] {
        guard !failed, let src = srcCtx, av_buffersrc_add_frame_flags(src, nil, 0) >= 0 else { return [] }
        return pull() ?? []
    }

    private func pull() -> [TelecineCadenceAnalyzer.Sample]? {
        guard let sink = sinkCtx else { return nil }
        if out == nil { out = av_frame_alloc() }
        guard let out else { return nil }
        var samples: [TelecineCadenceAnalyzer.Sample] = []
        while true {
            let ret = av_buffersink_get_frame(sink, out)
            if ret == FFmpegErr.eagain || ret == FFmpegErr.eof { break }
            guard ret >= 0 else { failed = true; return samples.isEmpty ? nil : samples }
            samples.append(.init(fieldClass: Self.fieldClass(of: out), difference: difference(of: out)))
            av_frame_unref(out)
        }
        return samples
    }

    static func fieldClass(of frame: UnsafeMutablePointer<AVFrame>) -> TelecineCadenceAnalyzer.FieldClass {
        guard let value = av_dict_get(frame.pointee.metadata, "lavfi.idet.multiple.current_frame", nil, 0)?.pointee.value else { return .undetermined }
        switch String(cString: value) {
        case "progressive": return .progressive
        case "tff", "bff": return .interlaced
        default: return .undetermined
        }
    }

    private func difference(of frame: UnsafeMutablePointer<AVFrame>) -> Double? {
        guard let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: frame.pointee.format)),
              desc.pointee.comp.0.depth == 8, let base = frame.pointee.data.0 else { hasPreviousLuma = false; return nil }
        let w = Int(frame.pointee.width), h = Int(frame.pointee.height), rowBytes = Int(frame.pointee.linesize.0)
        let margin = 8, side = Self.blockSide, blocksX = (w - 2 * margin) / side, blocksY = (h - 2 * margin) / side
        guard blocksX > 0, blocksY > 0 else { hasPreviousLuma = false; return nil }

        let count = blocksX * blocksY * Self.samplesPerBlock, compare = hasPreviousLuma && previousLuma.count == count
        if previousLuma.count != count { previousLuma = [UInt8](repeating: 0, count: count) }
        var worst = 0
        previousLuma.withUnsafeMutableBufferPointer { prev in
            var idx = 0
            for by in 0..<blocksY {
                let y0 = margin + by * side
                for bx in 0..<blocksX {
                    let x0 = margin + bx * side; var sum = 0
                    for dy in Self.blockRows {
                        let row = base + (y0 + dy) * rowBytes + x0; var dx = 0
                        while dx < side {
                            let cur = row[dx]
                            if compare { sum += abs(Int(cur) - Int(prev[idx])) }
                            prev[idx] = cur; idx += 1; dx += 2
                        }
                    }
                    if compare, sum > worst { worst = sum }
                }
            }
        }
        hasPreviousLuma = true
        return compare ? Double(worst) / Double(Self.samplesPerBlock) : nil
    }

    private func build(for frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        guard let g = avfilter_graph_alloc(), let bF = avfilter_get_by_name("buffer"),
              let sF = avfilter_get_by_name("buffersink") else { return false }
        var built = false, gOpt: UnsafeMutablePointer<AVFilterGraph>? = g
        defer { if !built { avfilter_graph_free(&gOpt) } }
        let sar = frame.pointee.sample_aspect_ratio
        var args = "video_size=\(frame.pointee.width)x\(frame.pointee.height):pix_fmt=\(frame.pointee.format)"
            + ":time_base=\(max(1, timeBase.num))/\(max(1, timeBase.den)):pixel_aspect=\(sar.num > 0 ? sar.num : 1)/\(sar.den > 0 ? sar.den : 1)"
        if frameRate.isKnown { args += ":frame_rate=\(frameRate.num)/\(frameRate.den)" }
        var src: UnsafeMutablePointer<AVFilterContext>?, sink: UnsafeMutablePointer<AVFilterContext>?
        guard avfilter_graph_create_filter(&src, bF, "in", args, nil, g) >= 0,
              avfilter_graph_create_filter(&sink, sF, "out", nil, nil, g) >= 0,
              let srcC = src, let sinkC = sink,
              FFmpegDecoderContext.parseFilterChain(Self.chain, in: g, src: srcC, sink: sinkC) >= 0,
              avfilter_graph_config(g, nil) >= 0 else { return false }
        built = true; graph = g; srcCtx = srcC; sinkCtx = sinkC; return true
    }
}
