import AetherEngine
import AVFoundation
import CoreGraphics
import Foundation

// MARK: - swdecode

func runSWDecode(url: URL, maxPackets: Int) -> Int32 {
    installPrintLogHandler()
    print(EngineLog.redacted("aetherctl swdecode: \(url.absoluteString) (maxPackets=\(maxPackets))\n"))
    let r: SoftwareDecodeProbeResult
    do { r = try AetherEngine.swDecodeProbe(url: url, maxPackets: maxPackets) } catch { print("ERROR: \(error)"); return 1 }

    var summary = [
        "\n=== SW DECODER RESULT ===",
        "Codec:                \(r.codecName) (id=\(r.codecID))",
        "Source resolution:    \(r.width)x\(r.height)",
        "Decoder open:         \(r.openSucceeded ? "OK" : "FAILED")",
    ]
    if let err = r.openError { summary.append("Open error:           \(err)") }
    summary += ["Packets read:         \(r.packetsRead)", "Packets fed (video):  \(r.packetsFedToDecoder)", "Frames decoded:       \(r.framesDecoded)"]
    if let fmt = r.firstFramePixelFormat {
        summary += ["First frame pixfmt:   \(fmt)", "First frame size:     \(r.firstFrameWidth)x\(r.firstFrameHeight)"]
        if let color = r.firstFrameColor { summary.append("First frame color:    \(color)") }
    } else {
        summary.append("First frame:          (none decoded)")
    }
    if let err = r.firstError { summary.append("First demux error:    \(err)") }
    summary.append("=========================\n")
    print(summary.joined(separator: "\n"))

    let times = r.frameTimesSeconds
    if times.count >= 2 {
        let backwards = zip(times, times.dropFirst()).filter { $1 < $0 }.count
        print("=== FRAME TIMES (presentation order, first \(times.count)) ===")
        print(times.prefix(12).map { fmt("%.3f", $0) }.joined(separator: "  "))
        print("Steps backwards:      \(backwards) of \(times.count - 1)")
        if backwards > 0 { print("VERDICT: the pictures are paired with the wrong timestamps (#407).") }
        print("")
    }
    if !r.openSucceeded {
        print("VERDICT: decoder open failed (libavcodec rejected the stream). Check --enable-decoder=\(r.codecName) + extradata.")
        return 2
    }
    if r.framesDecoded == 0 {
        print("VERDICT: decoder opened but produced no frames from \(r.packetsFedToDecoder) packets. Bump --frames if long GOP.")
        return 3
    }
    print("VERDICT: SW decode end-to-end healthy. \(r.framesDecoded) frames produced into \(r.firstFramePixelFormat ?? "?") pixel buffers.")
    return 0
}

// MARK: - bench

func runBench(iterations: Int, jsonPath: String?, baselinePath: String?, tolerance: Double, compare: (String, String)?) -> Int32 {
    if let compare {
        guard let base = loadBenchReport(compare.0), let new = loadBenchReport(compare.1) else { return 1 }
        printBenchReport(new)
        return compareBenchReports(base: base, new: new, tolerance: tolerance)
    }
    let report = MainActor.assumeIsolated { AetherEngine.runPerFrameBenchmarks(iterations: iterations) }
    printBenchReport(report)
    if let jsonPath {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do { try encoder.encode(report).write(to: URL(fileURLWithPath: jsonPath)); print("report: \(jsonPath)") }
        catch { print("ERROR: could not write \(jsonPath): \(error)"); return 1 }
    }
    guard let baselinePath else { return 0 }
    guard let base = loadBenchReport(baselinePath) else { return 1 }
    return compareBenchReports(base: base, new: report, tolerance: tolerance)
}

func compareBenchReports(base: PerFrameBenchmarkReport, new: PerFrameBenchmarkReport, tolerance: Double) -> Int32 {
    if base.device != new.device || base.width != new.width || base.height != new.height {
        print("NOTE: baseline is \(base.device) \(base.width)x\(base.height), this run \(new.device) \(new.width)x\(new.height); compare like with like")
    }
    let regressions = new.regressions(against: base, tolerance: tolerance)
    print(benchColumn("case") + " " + benchNumber("base us") + " " + benchNumber("now us") + "  change")
    for result in new.results where result.iterations > 0 {
        guard let old = base.results.first(where: { $0.name == result.name }), old.iterations > 0 else {
            print("\(result.name): no baseline"); continue
        }
        let change = (result.medianMicroseconds - old.medianMicroseconds) / max(old.medianMicroseconds, 0.001)
        let regressed = regressions.contains { $0.name == result.name }
        print(benchColumn(result.name) + " " + benchNumber(old.medianMicroseconds) + " "
              + benchNumber(result.medianMicroseconds) + fmt("  %+.0f%%", change * 100) + (regressed ? "  REGRESSION" : ""))
    }
    for r in regressions { print("REGRESSION \(r.name): \(r.reason)") }
    print(regressions.isEmpty ? "verdict: no regression beyond \(Int(tolerance * 100))%" : "verdict: \(regressions.count) regression(s)")
    return regressions.isEmpty ? 0 : 1
}

func printBenchReport(_ report: PerFrameBenchmarkReport) {
    print("per-frame benchmark: \(report.device), \(report.os), \(report.width)x\(report.height)")
    print(benchColumn("case") + ["min", "median", "p95", "p99", "max"].map { " " + benchNumber($0) }.joined())
    for r in report.results {
        if r.iterations == 0 { print("\(r.name): skipped, \(r.note ?? "")"); continue }
        let nums = [r.minMicroseconds, r.medianMicroseconds, r.p95Microseconds, r.p99Microseconds, r.maxMicroseconds]
        print(benchColumn(r.name) + nums.map { " " + benchNumber($0) }.joined() + (r.note.map { "  (\($0))" } ?? ""))
    }
    print("(microseconds per frame; a frame lasts 41708 us at 23.976 fps, 16683 us at 59.94)")
}

private func benchColumn(_ text: String) -> String { text.count >= 40 ? text : text.padding(toLength: 40, withPad: " ", startingAt: 0) }
private func benchNumber(_ value: Double) -> String { benchNumber(fmt("%.1f", value)) }
private func benchNumber(_ text: String) -> String { String(repeating: " ", count: max(0, 9 - text.count)) + text }

private func loadBenchReport(_ path: String) -> PerFrameBenchmarkReport? {
    do { return try JSONDecoder().decode(PerFrameBenchmarkReport.self, from: Data(contentsOf: URL(fileURLWithPath: path))) }
    catch { print("ERROR: cannot read the benchmark report \(path): \(error)"); return nil }
}

// MARK: - extract & scrubpreview

func runExtract(url: URL, at seconds: Double, mode: FrameMode, loops: Int, maxWidth: Int) -> Int32 {
    installPrintLogHandler()
    print(EngineLog.redacted("aetherctl extract: \(url.absoluteString) at=\(seconds)s mode=\(mode) loops=\(loops)\n"))
    let extractor = FrameExtractor(url: url, httpHeaders: [:])
    var produced = 0
    let start = Date(), effectiveLoops = max(1, loops)
    for i in 0..<effectiveLoops {
        let pos = seconds + Double(i % 8)
        let image: CGImage? = runBlocking {
            switch mode {
            case .thumbnail: return await extractor.thumbnail(at: pos, maxWidth: maxWidth)
            case .preview: return await extractor.preview(at: pos, maxWidth: maxWidth)
            case .snapshot: return await extractor.snapshot(at: pos, maxSize: nil)
            }
        }
        if let image {
            produced += 1
            if i == 0 {
                let out = debugOutputPath("aetherctl-extract-\(mode).png")
                print(writePNG(image, to: out) ? "Wrote \(image.width)x\(image.height) -> \(out)" : "ERROR: could not write \(out)")
            }
        } else { print("Frame \(i) [\(mode)] at \(pos)s: (nil)") }
    }
    let elapsed = Date().timeIntervalSince(start)
    runBlocking { await extractor.shutdown() }
    print("\n=== EXTRACT RESULT ===\nFrames produced:  \(produced)/\(effectiveLoops)\nElapsed:          \(fmt("%.2f", elapsed))s\nAvg per frame:    \(fmt("%.1f", elapsed / Double(effectiveLoops) * 1000))ms\n======================")
    return produced > 0 ? 0 : 1
}

private func elapsedMs(since started: ContinuousClock.Instant) -> Double {
    let d = ContinuousClock.now - started
    return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
}

func runScrubPreview(url: URL, positions: [Double], warmSeconds: Double, keepDir: String?) -> Int32 {
    print(EngineLog.redacted("aetherctl scrubpreview: \(url.absoluteString)"))
    return runMainActor {
        guard let engine = makeEngine(failurePrefix: "load failed") else { return 1 }
        do { try await engine.load(url: url, options: LoadOptions()) } catch { print("load failed: \(error.localizedDescription)"); return 1 }
        engine.play()
        try? await Task.sleep(for: .seconds(warmSeconds))
        print("backend=\(engine.playbackBackend.rawValue) drawsInView=\(engine.scrubPreviewDrawsInView) \(fmt("t=%.1fs duration=%.1fs", engine.currentTime, engine.duration))")
        guard engine.scrubPreviewDrawsInView else { print("FAIL: this source does not draw its previews in a view"); engine.stop(); return 1 }
        let view = AetherScrubPreviewView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        var shown = 0
        for target in positions {
            let resident = engine.residentRanges.contains { $0.contains(target) }, started = ContinuousClock.now
            let placement = await engine.showScrubPreview(atSeconds: target, in: view)
            if placement != nil { shown += 1 }
            let detail = placement.map { fmt("shown %.2f..%.2f", $0.validRange.lowerBound, $0.validRange.upperBound) } ?? "nil"
            printFmt("  t=%7.2f resident=%@ -> %@ in %.0f ms", target, resident ? "yes" : "no ", detail, elapsedMs(since: started))
        }
        if let keepDir { copyScrubPreviewFiles(to: keepDir) }
        view.clear(); engine.stop()
        print("\(shown) of \(positions.count) positions showed a picture")
        return shown == positions.count ? 0 : 2
    }
}

private func copyScrubPreviewFiles(to keepDir: String) {
    let fm = FileManager.default
    let sessions = (try? fm.contentsOfDirectory(at: fm.temporaryDirectory.appendingPathComponent("aether-segments"),
                                                includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    let newest = sessions.max { a, b -> Bool in
        let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return da < db
    }
    guard let preview = newest?.appendingPathComponent("preview"),
          let mp4s = (try? fm.contentsOfDirectory(atPath: preview.path))?.filter({ $0.hasSuffix(".mp4") }) else { return }
    let out = URL(fileURLWithPath: keepDir, isDirectory: true)
    try? fm.createDirectory(at: out, withIntermediateDirectories: true)
    for name in mp4s {
        try? fm.removeItem(at: out.appendingPathComponent(name))
        try? fm.copyItem(at: preview.appendingPathComponent(name), to: out.appendingPathComponent(name))
    }
    print("kept \(mp4s.count) preview files in \(keepDir)")
}

func runScrubStills(
    url: URL, positions: [Double], warmSeconds: Double,
    maxConcurrentRequests: Int?, forwardBufferSegments: Int?, inverseTelecine: InverseTelecineMode = .auto
) -> Int32 {
    print(EngineLog.redacted("aetherctl scrubpreview --stills: \(url.absoluteString)"))
    installPrintLogHandler()
    return runMainActor {
        guard let engine = makeEngine(failurePrefix: "load failed") else { return 1 }
        do {
            try await engine.load(url: url, options: LoadOptions(
                maxConcurrentSourceRequests: maxConcurrentRequests, forwardBufferSegments: forwardBufferSegments,
                inverseTelecine: inverseTelecine
            ))
        } catch { print("load failed: \(error.localizedDescription)"); return 1 }
        engine.play()
        try? await Task.sleep(for: .seconds(warmSeconds))
        print("backend=\(engine.playbackBackend.rawValue) cacheBackedStills=\(engine.supportsCacheBackedStills) \(fmt("t=%.1fs buffered=%.1fs duration=%.1fs", engine.currentTime, engine.bufferedPosition, engine.duration))")
        var shown = 0
        for target in positions {
            let resident = engine.residentRanges.contains { $0.contains(target) }, started = ContinuousClock.now
            let frame = await engine.scrubPreviewFrame(atSeconds: target, refined: false, isCancelled: { false })
            if frame != nil { shown += 1 }
            let detail = frame.map { f -> String in
                fmt("still at %.2f", f.actualSeconds)
                    + (f.validRange.map { fmt(" span %.2f..%.2f", $0.lowerBound, $0.upperBound) } ?? "")
                    + " \(f.image.width)x\(f.image.height)"
            } ?? "nil"
            printFmt("  t=%7.2f resident=%@ -> %@ in %.0f ms", target, resident ? "yes" : "no ", detail, elapsedMs(since: started))
        }
        engine.stop()
        print("\(shown) of \(positions.count) positions showed a picture")
        return shown == positions.count ? 0 : 2
    }
}
