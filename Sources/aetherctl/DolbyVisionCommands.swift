@_spi(Diagnostics) import AetherEngine
import Darwin
import Foundation
import os

// MARK: - dovitest, dvsurvey, eltype

func runDoviTest(url: URL, outputPath: String? = nil) -> Int32 {
    let outPath = outputPath ?? debugOutputPath("aetherctl-dovitest.hevc")
    let rpuPath = outPath.hasSuffix(".hevc") ? String(outPath.dropLast(".hevc".count)) + ".rpu" : outPath + ".rpu"
    print(EngineLog.redacted("aetherctl dovitest: \(url.absoluteString)\noutput: \(outPath)\n"))
    let r: DoviConvertProbeResult
    do { r = try AetherEngine.doviConvertProbe(url: url, outputPath: outPath) } catch { print("ERROR: \(error)"); return 1 }
    guard r.videoStreamFound else { print("VERDICT: dovitest FAIL: no video stream in source."); return 2 }

    print("""
    === DOVI CONVERT RESULT ===
    Packets processed:    \(r.packetsProcessed)
    Conversions:          \(r.conversions)
    Failures:             \(r.failures)
    Enhancement layer:    \(r.enhancementLayerType ?? "n/a (not profile 7)")
    Output (Annex-B):     \(r.outputPath)
    ===========================
    """)
    if r.failures > 0 {
        print("\nVERDICT: dovitest had \(r.failures) converter failure(s).\n           dovi_tool extract-rpu -i \(outPath) -o \(rpuPath)\n           dovi_tool info -i \(rpuPath) -f 0")
        return 3
    }
    print("\nVERDICT: converted \(r.conversions) packet(s) to Profile 8.1.\n           dovi_tool extract-rpu -i \(outPath) -o \(rpuPath)\n           dovi_tool info -i \(rpuPath) -f 0 | grep -iE 'dovi_profile|disable_residual|rpu_data_crc32'")
    return 0
}

func runDvSurvey(url: URL, maxFrames: Int, listFrames: Int) -> Int32 {
    print("aetherctl dvsurvey: \(url.path)\nScanning up to \(maxFrames) RPU-bearing frames...\n")
    let r: DoviRpuSurveyResult
    do { r = try AetherEngine.doviRpuSurvey(url: url, maxFrames: maxFrames) } catch { print("ERROR: doviRpuSurvey failed: \(error)"); return 1 }
    guard !r.frames.isEmpty else {
        print("VERDICT: no Dolby Vision RPUs found in \(r.packetsProcessed) video packet(s) (\(r.rpuFailures) failure(s)).")
        return 2
    }
    let maxPQs = r.frames.map(\.l1MaxPQ).sorted(), avgPQs = r.frames.map(\.l1AvgPQ).sorted()
    func pct(_ s: [UInt16], _ p: Double) -> UInt16 { s[min(s.count - 1, Int(Double(s.count - 1) * p))] }
    func nits(_ c: UInt16) -> String { fmt("%.1f", DoviRpuSurvey.pqCodeToNits(c)) }
    func col(_ s: String, _ w: Int) -> String { String(repeating: " ", count: max(0, w - s.count)) + s }
    func row(_ label: String, _ v: [UInt16]) -> String {
        ([label.padding(toLength: 10, withPad: " ", startingAt: 0)]
         + [v.first!, pct(v, 0.1), pct(v, 0.5), pct(v, 0.9), v.last!].map { col(String($0), 8) }).joined(separator: " ")
    }

    print("""
    === TITLE SUMMARY ===
    Video packets:        \(r.packetsProcessed)
    Frames with RPU:      \(r.frames.count)
    RPU parse failures:   \(r.rpuFailures)
    Enhancement layer:    \(r.enhancementLayerType ?? "n/a (not profile 7)")
    Scene changes:        \(r.frames.filter(\.sceneRefresh).count)
    L2 trims per frame:   \(Set(r.frames.map(\.l2Trims.count)).sorted().map(String.init).joined(separator: "/"))
    Attached payload:     \(Set(r.frames.map(\.payloadBytes)).sorted().map(String.init).joined(separator: "/")) bytes
    """)
    if let f = r.frames.first {
        print("Source mastering:     min_pq \(f.sourceMinPQ) (\(nits(f.sourceMinPQ)) nits), max_pq \(f.sourceMaxPQ) (\(nits(f.sourceMaxPQ)) nits)")
    }
    print("\n=== L1 DISTRIBUTION (12-bit PQ codes) ===")
    print((["field".padding(toLength: 10, withPad: " ", startingAt: 0)] + ["min", "p10", "median", "p90", "max"].map { col($0, 8) }).joined(separator: " "))
    print(row("max_pq", maxPQs))
    print(row("avg_pq", avgPQs))
    print("           in nits: \(nits(maxPQs.first!)) ... \(nits(maxPQs.last!)) (max_pq)\n")

    if listFrames > 0 {
        print("=== FIRST \(min(listFrames, r.frames.count)) FRAMES ===")
        print([col("frame", 6), col("sc", 3), col("min_pq", 7), col("max_pq", 7), col("avg_pq", 7)].joined(separator: " ") + "   L2 trims (target_max_pq: slope/offset/power)")
        for f in r.frames.prefix(listFrames) {
            let trims = f.l2Trims.map { "\($0.targetMaxPQ): \($0.slope)/\($0.offset)/\($0.power)" }.joined(separator: "  ")
            print([col(String(f.frameIndex), 6), col(f.sceneRefresh ? "*" : "", 3), col(String(f.l1MinPQ), 7),
                   col(String(f.l1MaxPQ), 7), col(String(f.l1AvgPQ), 7)].joined(separator: " ") + "   " + trims)
        }
        print("")
    }
    print("=== PIN CANDIDATES FOR THE CONSUMPTION TEST ===")
    if let d = r.darkestFrame { print("Darkest   frame \(d.frameIndex): avg_pq \(d.l1AvgPQ) (\(nits(d.l1AvgPQ)) nits), max_pq \(d.l1MaxPQ)") }
    if let b = r.brightestFrame { print("Brightest frame \(b.frameIndex): avg_pq \(b.l1AvgPQ) (\(nits(b.l1AvgPQ)) nits), max_pq \(b.l1MaxPQ)") }

    guard let poison = r.strongestPoison, let median = r.medianL1 else {
        print("\nVERDICT: surveyed \(r.frames.count) frame(s) but could not pick a pin."); return 3
    }
    let onAvg = poison.dominantField == "avg_pq"
    let pinnedValue = onAvg ? poison.frame.l1AvgPQ : poison.frame.l1MaxPQ, medianValue = onAvg ? median.avg : median.max
    let isDark = pinnedValue < medianValue
    let rule = "\(onAvg ? "avgpq" : "maxpq")\(isDark ? "<=" : ">=")\(pinnedValue)"
    let scanRule = "\(isDark ? "darkest" : "brightest"):\(max(240, poison.frame.frameIndex + 60))"
    print("""

    Strongest pin is frame \(poison.frame.frameIndex):
      L1      min \(poison.frame.l1MinPQ)  max \(poison.frame.l1MaxPQ)  avg \(poison.frame.l1AvgPQ)
      median  min \(median.min)  max \(median.max)  avg \(median.avg)
      total distance \(poison.deltaPQ) PQ codes, mostly in \(poison.dominantField) (\(nits(pinnedValue)) vs \(nits(medianValue)) nits)

    Arm the device with either of:
        aetherctl play --fel --surface --dv-pin '\(scanRule),period:2' <url>
        aetherctl play --fel --surface --dv-pin '\(rule),period:2' <url>
    """)
    if poison.deltaPQ < 300 {
        print("\nVERDICT: WEAK - the strongest pin moves L1 by only \(poison.deltaPQ) PQ codes in total."); return 4
    }
    print("\nVERDICT: surveyed \(r.frames.count) frame(s); strongest pin moves L1 by \(poison.deltaPQ) PQ codes.")
    return 0
}

func runElType(parallel: Int) -> Int32 {
    let rows = readStdinLabelURLs()
    let answers = OSAllocatedUnfairLock(initialState: Array(repeating: "", count: rows.count))
    let gate = DispatchSemaphore(value: max(1, parallel))
    DispatchQueue.concurrentPerform(iterations: rows.count) { i in
        gate.wait(); defer { gate.signal() }
        let answer: String
        do { answer = try AetherEngine.probeDolbyVisionEnhancementLayer(url: rows[i].url)?.rawValue ?? "none" }
        catch { answer = "error: \(error)" }
        answers.withLock { $0[i] = answer }
    }
    for (row, answer) in zip(rows, answers.withLock { $0 }) { print("\(row.label)\t\(answer)") }
    return 0
}

// MARK: - DualLayerDolbyVision trait commands

#if DualLayerDolbyVision
func runFelTest(url: URL, maxFrames: Int = 100) -> Int32 {
    print("==================================================\naetherctl feltest: Dolby Vision Profile 7 FEL Engine\nSource: \(url.path)\nMax frames to test: \(maxFrames)\n==================================================")
    let r: FelProbeResult
    do { r = try AetherEngine.felDecodeProbe(url: url, maxPackets: maxFrames) } catch { print("ERROR: felDecodeProbe failed: \(error)"); return 1 }

    print("""

    === DOLBY VISION FEL TEST RESULTS ===
    Stream Classification:    \(r.isFEL ? "Profile 7 FEL" : "Not FEL (MEL / single-layer)")
    Packets processed:        \(r.packetsProcessed)
    Frames output:            \(r.framesReconstructed)
    Frames composed on GPU:   \(r.composedFrames)
    Dimensions:               \(r.width) x \(r.height)
    Pixel Format:             \(r.pixelFormat)
    Elapsed time:             \(fmt("%.3f", r.durationSeconds)) seconds
    Reconstruction Throughput: \(fmt("%.2f", r.fps)) FPS
    --- Pixel Quality Audit ---
    Avg Luma (Y):             \(fmt("%.1f", r.avgLuma)) [10-bit code]
    Avg Chroma Cb:            \(fmt("%.1f", r.avgCb)) (std dev: \(fmt("%.2f", r.stdDevCb)))
    Avg Chroma Cr:            \(fmt("%.1f", r.avgCr)) (std dev: \(fmt("%.2f", r.stdDevCr)))
    Chroma Validity Check:    \(r.isChromaValid ? "PASS (active picture)" : "FAIL (collapsed to 64)")
    --- Dolby Vision Display Metadata ---
    Frames w/ RPU attachment: \(r.framesWithDVMetadata) / \(r.framesReconstructed)
    Distinct RPU payloads:    \(r.distinctDVPayloads)
    First payload size:       \(r.firstDVPayloadBytes) bytes
    First payload prefix:     \(r.firstDVPayloadPrefix)... (expect leading 19)
    =====================================
    """)
    guard r.framesReconstructed > 0 else { print("VERDICT: FAILED - No frames were reconstructed."); return 2 }
    if !r.isFEL { print("VERDICT: NOT FEL - Stream classified as MEL or non-FEL; enhancement layer was not engaged."); return 0 }
    if !r.isChromaValid { print("VERDICT: FAILED - Chroma collapsed to flat 64 (the known green-picture failure)!"); return 3 }
    if r.framesWithDVMetadata < r.framesReconstructed {
        print("VERDICT: FAILED - \(r.framesReconstructed - r.framesWithDVMetadata) frame(s) emitted without per-frame Dolby Vision display metadata."); return 4
    }
    if r.composedFrames == 0 { print("VERDICT: FAILED - \(r.framesReconstructed) frame(s) came out but none was composed."); return 5 }
    if r.distinctDVPayloads <= 1 && r.framesReconstructed > 1 { print("WARNING: the RPU payload is static across \(r.framesReconstructed) frames.") }
    print("VERDICT: SUCCESS - Dolby Vision Profile 7 dual-layer Metal reconstruction verified.")
    return 0
}

func runDmPass(url: URL, maxFrames: Int, out: String?) -> Int32 {
    setenv("AETHER_DM_DIGEST", "log", 1)
    let printMode = ProcessInfo.processInfo.environment["AETHER_DM_PRINT"]
    if printMode == "hex" { setenv("AETHER_DM_DIGEST", "hex", 1) }
    if printMode == "1" || printMode == "hex" { EngineLog.handler = { @Sendable line in if line.hasPrefix("[dm-digest]") { print(line) } } }
    if let out { try? FileManager.default.removeItem(atPath: out); setenv("AETHER_DM_DIGEST_FILE", out, 1) }
    print("aetherctl dmpass: \(url.lastPathComponent)")
    let probe: FelProbeResult
    do { probe = try AetherEngine.felDecodeProbe(url: url, maxPackets: maxFrames) } catch { print("ERROR: felDecodeProbe failed: \(error)"); return 2 }
    let r = AetherEngine.dmPassthroughReport()
    let expected = r.changedFields.keys.filter { r.unexpectedFields[$0] == nil && r.normalisedFields[$0] == nil }.sorted().joined(separator: ", ")
    let normalised = r.normalisedFields.isEmpty ? "none" : r.normalisedFields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    let unexpected = r.unexpectedFields.isEmpty ? "none" : r.unexpectedFields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    print("\npackets \(probe.packetsProcessed), delivered \(probe.framesReconstructed), composed \(probe.composedFrames), FEL \(probe.isFEL)")
    print("frames observed \(r.frames), with attachment \(r.withAttachment), with source RPU \(r.withSource), pass \(r.passing), unreadable \(r.unreadable)")
    print("levels in the attached RPU (frames): " + r.levelFrames.sorted { $0.key < $1.key }.map { "L\($0.key)=\($0.value)" }.joined(separator: " "))
    print("CM version of the attached RPU (frames): " + r.cmVersions.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
    print("fields changed (expected for mode 2): \(expected)\nfields NORMALISED by mode 2 (frames \(r.normalisedFrames)): \(normalised)\nfields changed UNEXPECTEDLY: \(unexpected)")
    let ok = r.frames > 0 && r.passing == r.frames && probe.composedFrames > 0
    print(ok ? "VERDICT: PASS" : "VERDICT: FAIL")
    return ok ? 0 : 1
}

func runElSurvey(parallel: Int, points: Int) -> Int32 {
    let rows = readStdinLabelURLs(), outLock = NSLock()
    @Sendable func emit(_ line: String) { outLock.withLock { () -> Void in print(line); fflush(stdout) } }
    emit(["label", "frames", "off", "fail", "mean_abs", "mean_signed", "p99_med", "p99_max", "visible",
          "avg_nits", "hi_nits_med", "hi_nits_max", "peak_s", "secs"].joined(separator: "\t"))
    let gate = DispatchSemaphore(value: max(1, parallel))
    DispatchQueue.concurrentPerform(iterations: rows.count) { i in
        gate.wait(); defer { gate.signal() }
        let start = Date()
        do {
            let r = try AetherEngine.doviResidualSurvey(url: rows[i].url, points: points), f = r.frames
            func mean(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
            func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
            let peak = f.max { $0.highlightNits < $1.highlightNits }
            emit([rows[i].label, "\(f.count)", "\(r.residualOffFrames)", "\(r.failures)",
                  fmt("%.2f", mean(f.map(\.meanAbs))), fmt("%+.2f", mean(f.map(\.meanSigned))),
                  fmt("%.0f", median(f.map { Double($0.p99Abs) })), "\(f.map(\.p99Abs).max() ?? 0)",
                  fmt("%.3f", mean(f.map(\.visibleFraction))), fmt("%.2f", mean(f.map(\.averageLevelNits))),
                  fmt("%.1f", median(f.map(\.highlightNits))), fmt("%.1f", peak?.highlightNits ?? 0),
                  peak.map { fmt("%.0f", $0.seconds) } ?? "-", fmt("%.1f", Date().timeIntervalSince(start))].joined(separator: "\t"))
        } catch { emit("\(rows[i].label)\terror: \(error)") }
    }
    return 0
}

func runElFrame(url: URL, seconds: Double, outDir: URL) -> Int32 {
    do {
        let d = try AetherEngine.doviFrameDump(url: url, at: seconds)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        try d.felLuma.write(to: outDir.appendingPathComponent("fel_y.bin"))
        try d.felChroma.write(to: outDir.appendingPathComponent("fel_uv.bin"))
        try d.melLuma.write(to: outDir.appendingPathComponent("mel_y.bin"))
        try d.melChroma.write(to: outDir.appendingPathComponent("mel_uv.bin"))
        let meta: [String: Any] = ["seconds": d.seconds, "width": d.width, "height": d.height,
                                   "l1_avg_pq": d.l1AvgPQ, "l1_max_pq": d.l1MaxPQ, "residual_disabled_by_rpu": d.residualDisabledByRpu]
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: outDir.appendingPathComponent("frame.json"))
        print("wrote \(d.width)x\(d.height) frame at \(fmt("%.3f", d.seconds)) s to \(outDir.path)")
        if d.residualDisabledByRpu { print("note: the RPU disables the residual for this frame, so FEL and MEL are identical") }
        return 0
    } catch { print("ERROR: \(error)"); return 1 }
}
#endif

// MARK: - DolbyVisionFelCurves trait commands

#if DolbyVisionFelCurves
func runFelCurves(url: URL, outPath: String) -> Int32 {
    installPrintLogHandler()
    do {
        let r = try AetherEngine.felCurveFold(url: url)
        var file = Data()
        for rpu in r.rpus { file.append(contentsOf: [0, 0, 0, 1]); file.append(contentsOf: rpu) }
        try file.write(to: URL(fileURLWithPath: outPath))
        print("frames \(r.rpus.count) scenes fitted \(r.scenesFitted) without residual \(r.scenesWithoutResidual) failed \(r.scenesFailed), refits at keyframes \(r.keyframeRefits), recovered \(r.scenesRecovered) in \(fmt("%.1f", r.seconds)) s")
        return 0
    } catch { print("felcurves failed: \(error)"); return 1 }
}
#endif

#if DolbyVisionFelCurves && DualLayerDolbyVision
func runFelCheck(url: URL, every: Int, step: Int, jsonPath: String?) -> Int32 {
    do {
        let r = try AetherEngine.felCheck(url: url, every: every, pixelStep: step) { n in
            if n % 100 == 0 { FileHandle.standardError.write("measured \(n) frames\n".data(using: .utf8)!) }
        }
        if let jsonPath {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(r.frames).write(to: URL(fileURLWithPath: jsonPath))
        }
        print(FelCheckReport(frames: r.frames).text)
        print("fold: scenes fitted \(r.fold.scenesFitted), without residual \(r.fold.scenesWithoutResidual), failed \(r.fold.scenesFailed), refits at keyframes \(r.fold.keyframeRefits), recovered \(r.fold.scenesRecovered); \(fmt("%.1f", r.seconds)) s in all")
        return r.frames.isEmpty ? 1 : 0
    } catch { print("felcheck failed: \(error)"); return 1 }
}

struct FelCheckReport {
    let frames: [FelCheckFrame]

    static func quantile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted(), pos = q * Double(sorted.count - 1)
        let lo = Int(pos.rounded(.down)), hi = Int(pos.rounded(.up))
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - Double(lo))
    }

    var text: String {
        guard !frames.isEmpty else { return "no frame measured" }
        let ways: [(String, (FelCheckFrame) -> FelCheckError)] = [
            ("base layer (HDR10)", \.base), ("mapping, no fold", \.mapping), ("mapping + fold", \.fold)
        ]
        let scenes = Dictionary(grouping: frames, by: \.scene).values.map { $0 }
        func row(_ label: String, _ values: [Double]) -> String {
            label.padding(toLength: 20, withPad: " ", startingAt: 0)
                + [0.5, 0.95, 0.99, 1.0].map { fmt("%6.2f", Self.quantile(values, $0)) }.joined(separator: " ")
        }
        var lines = ["\(frames.count) frames, \(scenes.count) scenes, Delta E ITP against the composed FEL picture", "",
                     "per frame, mean over the picture between letterbox bars", String(repeating: " ", count: 20) + "median    p95    p99    max"]
        lines += ways.map { l, p in row(l, frames.map { p($0).activeMean }) }
        lines += ["", "per frame, mean over the whole picture"] + ways.map { l, p in row(l, frames.map { p($0).mean }) }
        lines += ["", "per frame, 99th percentile pixel between letterbox bars"] + ways.map { l, p in row(l, frames.map { p($0).activeP99 }) }
        lines += ["", "per scene, mean of its frames (letterbox excluded)"] + ways.map { l, p in row(l, scenes.map { s in s.reduce(0) { $0 + p($1).activeMean } / Double(s.count) }) }
        let showsBase = frames.filter(\.foldShowsBase).count
        if showsBase > 0 { lines += ["", "\(showsBase) frames show the base layer under the fold (its conversion refused the RPU); counted as such"] }
        func share(_ c: Int, of t: Int) -> String { fmt("%5.1f %%", 100 * Double(c) / Double(t)) }
        lines += ["", "fold worse than the mapping without it (letterbox excluded)"]
        for margin in [0.0, 0.5, 1.0] {
            let f = frames.filter { $0.fold.activeMean > $0.mapping.activeMean + margin }.count
            let s = scenes.filter { s in s.reduce(0) { $0 + $1.fold.activeMean } > s.reduce(0) { $0 + $1.mapping.activeMean } + margin * Double(s.count) }.count
            lines.append(fmt("  by more than %.1f: ", margin) + "frames \(share(f, of: frames.count)), scenes \(share(s, of: scenes.count))")
        }
        if let w = frames.max(by: { $0.fold.activeMean - $0.mapping.activeMean < $1.fold.activeMean - $1.mapping.activeMean }),
           w.fold.activeMean > w.mapping.activeMean {
            lines.append(fmt("  largest loss: %.2f at %.3f s (fold %.2f, mapping %.2f)", w.fold.activeMean - w.mapping.activeMean, w.seconds, w.fold.activeMean, w.mapping.activeMean))
        } else { lines.append("  the fold is not worse on any frame") }
        return lines.joined(separator: "\n")
    }
}
#endif
