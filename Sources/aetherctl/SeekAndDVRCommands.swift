import AetherEngine
import Combine
import Foundation
import os

// MARK: - seektest (#35/#37/#38/#49/#65)

private struct SeekLogCounters: Sendable {
    var tally: [String: Int] = [:], publishedShifts: [Double] = [], gateOpenShifts: [Int] = []
    var maxLedgerDriftAbs = 0.0, ledgerCount = 0, parkCount = 0, liveConsumerParkCount = 0
    var wedgeBrokenCount = 0, reanchorCount = 0, seekReconcileCount = 0

    mutating func note(_ line: String) {
        if line.contains("producer restarted at idx") { tally["fullRestart", default: 0] += 1 }
        if line.contains("coalesced behind in-flight") { tally["coalesced", default: 0] += 1 }
        if line.contains("advancing to settled target") { tally["settleAdvance", default: 0] += 1 }
        if line.contains("abandoning it") { tally["abandon", default: 0] += 1 }
        if let r = line.range(of: "#65 VOD shift published: ") {
            let tail = line[r.upperBound...]
            if let sEnd = tail.range(of: "s "), let v = Double(tail[..<sEnd.lowerBound]) { publishedShifts.append(v) }
        }
        if let r = line.range(of: "shift="), line.contains("video gate open"),
           let v = Int(line[r.upperBound...].prefix { $0 == "-" || $0.isNumber }) { gateOpenShifts.append(v) }
        if line.contains("#65 ledger ") {
            ledgerCount += 1
            if let r = line.range(of: "drift="),
               let v = Double(line[r.upperBound...].prefix { $0 == "-" || $0 == "." || $0.isNumber }) {
                maxLedgerDriftAbs = max(maxLedgerDriftAbs, abs(v))
            }
        }
        if line.contains("#65 backpressure PARK") { parkCount += 1; if line.contains("idle=0s") { liveConsumerParkCount += 1 } }
        if line.contains("#65 backpressure WEDGE BROKEN") { wedgeBrokenCount += 1 }
        if line.contains("#65 backpressure wedge: re-anchoring") { reanchorCount += 1 }
        if line.contains("#65 seek did not land") { seekReconcileCount += 1 }
    }
}

func runSeekTest(
    url: URL, seeks: Int, gapMs: Int, settleSeconds: Double, skipStep: Double? = nil, tolerance: Double = 0
) -> Int32 {
    runMainActor {
        await seekTestRun(
            url: url, seeks: seeks, gapMs: gapMs, settleSeconds: settleSeconds, skipStep: skipStep, tolerance: tolerance)
    }
}

@MainActor
private func seekTestRun(
    url: URL, seeks: Int, gapMs: Int, settleSeconds: Double, skipStep: Double?, tolerance: Double
) async -> Int32 {
    let logCounters = OSAllocatedUnfairLock(initialState: SeekLogCounters())
    EngineLog.handler = { @Sendable line in
        let t = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withFractionalSeconds])
        logCounters.withLock { s -> Void in print("[\(t)] \(line)"); s.note(line) }
    }

    print("\n=== SEEKTEST (issue #35 rapid-seek burst) ===")
    print(EngineLog.redacted("  url=\(url.absoluteString) seeks=\(seeks) gapMs=\(gapMs) settle=\(settleSeconds)s"))
    guard let engine = makeEngine(failurePrefix: "VERDICT: seektest FAIL: engine init error") else { return 1 }
    defer { engine.stop() }

    let seekEvents = UncheckedBox<[SeekEvent]>([]), seekEventTimes = UncheckedBox<[Date]>([])
    let seekEventSub = engine.seekEvents.sink { ev -> Void in seekEvents.value.append(ev); seekEventTimes.value.append(Date()) }
    defer { seekEventSub.cancel() }

    var options = LoadOptions(); options.suppressDisplayCriteria = true; options.matchContentEnabled = false
    do { try await engine.load(url: url, options: options) } catch {
        print("VERDICT: seektest FAIL: load error: \(error.localizedDescription)"); return 1
    }

    _ = await waitForPlaying(engine, timeout: 15.0, requireDuration: true)
    let duration = engine.duration
    printFmt("  loaded: state=%@ duration=%.1fs t=%.2fs", "\(engine.state)", duration, engine.currentTime)
    guard duration > 30 else { print("VERDICT: seektest FAIL: duration too short (\(duration)s); need > 30s of seekable VOD"); return 1 }
    try? await Task.sleep(nanoseconds: 1_500_000_000)

    let probeHi = duration * 0.85, probeLo = duration * 0.10
    await engine.seek(to: probeHi); try? await Task.sleep(nanoseconds: 800_000_000)
    let preSeekCt = engine.currentTime
    let probeBox = UncheckedBox<[(ct: Double, seeking: Bool)]>([])
    let sampler = Task { @MainActor in
        for _ in 0..<200 { probeBox.value.append((engine.currentTime, engine.isSeeking)); try? await Task.sleep(nanoseconds: 20_000_000) }
    }
    await engine.seek(to: probeLo); _ = await sampler.value

    let probes = probeBox.value, tol = max(2.0, duration * 0.02)
    var firstTargetIdx: Int? = nil, bounceAfterTarget = false, failures: [String] = []
    for (i, p) in probes.enumerated() {
        if firstTargetIdx == nil, abs(p.ct - probeLo) <= tol { firstTargetIdx = i }
        if let ft = firstTargetIdx, i > ft, abs(p.ct - preSeekCt) <= tol { bounceAfterTarget = true }
    }
    let sawSeeking = probes.contains { $0.seeking }, endedCleared = !(probes.last?.seeking ?? true)
    print("\n=== #37/#38 PROBE (single backward seek, concurrent sampler) ===")
    printFmt("  preSeek=%.1f target=%.1f tol=%.1f samples=%d", preSeekCt, probeLo, tol, probes.count)
    print("  #37 clock bounce back through pre-seek after reaching target: \(bounceAfterTarget ? "YES  <-- FAIL" : "no  <-- PASS")")
    if bounceAfterTarget { failures.append("#37 clock bounce") }
    print("  #38 isSeeking observed in-flight=\(sawSeeking ? "yes" : "NO") ended-cleared=\(endedCleared ? "yes" : "NO")  \((sawSeeking && endedCleared) ? "<-- PASS" : "<-- FAIL")")
    if !(sawSeeking && endedCleared) { failures.append("#38 isSeeking window") }

    let probeSeekEvents = seekEvents.value.filter { $0.origin == .programmatic }
    let probeBegan = probeSeekEvents.last { $0.outcome == .began }
    let probeTerminator = probeBegan.flatMap { b in probeSeekEvents.first { $0.id == b.id && $0.isTerminal } }
    var probeLandedAtTarget = false
    if case .landed(let rendered)? = probeTerminator?.outcome { probeLandedAtTarget = abs(rendered - probeLo) <= tol }
    print("  #38 event pair: \(probeBegan.map { "began@\(fmt("%.1f", $0.target))" } ?? "NONE") -> \(probeTerminator.map { "\($0)" } ?? "NO TERMINATOR")  \(probeLandedAtTarget ? "<-- PASS" : "<-- FAIL")")
    if !probeLandedAtTarget { failures.append("#38 seek event pair") }

    var samples: [(wall: Double, ct: Double, src: Double, playing: Bool)] = []
    let t0 = Date()
    func sample() { samples.append((Date().timeIntervalSince(t0), engine.currentTime, engine.sourceTime, engine.state == .playing)) }

    let lo = duration * 0.10, hi = duration * 0.85
    printFmt("  burst: %d seeks %@, gap=%dms tolerance=%.2fs", seeks,
             skipStep.map { fmt("stepping %.1fs", $0) } ?? fmt("alternating ~%.1f <-> ~%.1f", lo, hi), gapMs, tolerance)
    for i in 0..<seeks {
        if let skipStep {
            await engine.seek(to: engine.currentTime + skipStep, tolerance: tolerance)
        } else {
            await engine.seek(to: ((i % 2 == 0) ? lo : hi) + Double(i % 7), tolerance: tolerance)
        }
        sample()
        var slept = 0; let step = max(1, min(gapMs, 10))
        while slept < gapMs { try? await Task.sleep(nanoseconds: UInt64(step) * 1_000_000); slept += step; sample() }
    }
    let finalTarget = (duration * 0.5).rounded()
    printFmt("  settle: final seek to %.1f, sampling %.1fs", finalTarget, settleSeconds)
    await engine.seek(to: finalTarget)
    var st = 0.0
    while st < settleSeconds { try? await Task.sleep(nanoseconds: 100_000_000); st += 0.1; sample() }

    var maxWedge = 0.0, runStart: Double? = nil, backwardJumps = 0, maxForwardStep = 0.0
    for k in 1..<max(1, samples.count) {
        let cur = samples[k], prev = samples[k - 1]
        if cur.playing, abs(cur.ct - prev.ct) < 0.05 { if runStart == nil { runStart = prev.wall } }
        else if let rs = runStart { maxWedge = max(maxWedge, cur.wall - rs); runStart = nil }
        let step = cur.ct - prev.ct
        if step < -1.0 { backwardJumps += 1 }
        maxForwardStep = max(maxForwardStep, step)
    }
    if let rs = runStart, let last = samples.last { maxWedge = max(maxWedge, last.wall - rs) }
    let maxClockLead = samples.reduce(0.0) { max($0, $1.ct - $1.src) }
    let settleClockLead = samples.last.map { $0.ct - $0.src } ?? 0
    let finalCt = samples.last?.ct ?? engine.currentTime, settleError = abs(finalCt - finalTarget)

    let c = logCounters.withLock { $0 }
    let fullRestart = c.tally["fullRestart"] ?? 0, coalesced = c.tally["coalesced"] ?? 0
    let settleAdvance = c.tally["settleAdvance"] ?? 0, abandon = c.tally["abandon"] ?? 0
    let distinctPub = Set(c.publishedShifts.map { ($0 * 1000).rounded() / 1000 }), distinctRaw = Set(c.gateOpenShifts)

    print("""

    === SEEKTEST RESULTS ===
      samples=\(samples.count)
      maxWedge (playing but clock frozen) = \(fmt("%.2fs", maxWedge))
      finalSeekTarget=\(fmt("%.1f", finalTarget)) finalClock=\(fmt("%.2f", finalCt)) settleError=\(fmt("%.2fs", settleError))
      clock backwardJumps(>1s)=\(backwardJumps)  maxForwardStep=\(fmt("%.2fs", maxForwardStep))
      clockLead (currentTime ahead of sourceTime/picture) peak=\(fmt("%.2fs", maxClockLead)) settle=\(fmt("%.2fs", settleClockLead))
      --- restart-machinery log tally ---
      producer restarted (full restarts) = \(fullRestart)
      coalesced behind in-flight         = \(coalesced)
      advancing to settled target        = \(settleAdvance)
      old producer abandoned (5s timeout)= \(abandon)

      --- #65 cross-epoch shift discriminator ---
      producer gate-open shifts (raw ticks) = \(c.gateOpenShifts)  distinct=\(distinctRaw.count)
      host shifts published (seconds)       = [\(c.publishedShifts.map { fmt("%.3f", $0) }.joined(separator: ", "))]  distinct=\(distinctPub.count)
      clockLead settle = \(fmt("%.2f", settleClockLead))s  ledger segments opened = \(c.ledgerCount)  maxContentDrift = \(fmt("%.3f", c.maxLedgerDriftAbs))s
      abnormal backpressure parks = \(c.parkCount) (live consumer idle=0s: \(c.liveConsumerParkCount), AE#528)
      #65 FIX signals: wedge breaks=\(c.wedgeBrokenCount)  producer re-anchors=\(c.reanchorCount)  seek-deadline reconciles=\(c.seekReconcileCount)
    """)

    let fixEngaged = c.wedgeBrokenCount > 0 || c.reanchorCount > 0 || c.seekReconcileCount > 0
    if fixEngaged { print("  >> #65 FIX ENGAGED: VOD wedge breaker / seek-deadline reconcile fired during the burst.") }
    if fullRestart == 0 {
        print("  >> INCONCLUSIVE: 0 producer restarts. Re-run with a LONGER file to exercise #65.")
    } else if c.maxLedgerDriftAbs >= 0.5 {
        print("  >> ROOT B CONFIRMED (content-vs-clock): segment muxed \(fmt("%.2f", c.maxLedgerDriftAbs))s off plan. Grep '#65 ledger'.")
    } else if distinctRaw.count > 1 || distinctPub.count > 1 {
        print("  >> ROOT A (cross-epoch shift divergence): producer published >1 shift across the burst.")
    } else if c.parkCount > 0, c.parkCount == c.liveConsumerParkCount, !fixEngaged {
        print("  >> PARKED BEHIND A LIVE CONSUMER (not a wedge): \(c.parkCount) park(s), all idle=0s (AE#528).")
    } else if c.parkCount > 0 {
        if fixEngaged { print("  >> PRODUCER WEDGE DETECTED AND BROKEN: \(c.parkCount) abnormal park(s) recovered.") }
        else { print("  >> PRODUCER WEDGE (UNRECOVERED): \(c.parkCount) abnormal park(s) and breaker did NOT fire."); failures.append("producer wedge unrecovered") }
    } else { print("  >> NO ENGINE-LEVEL DIVERGENCE REPRODUCED: invariant shift, ledger drift ~0, no wedge.") }

    engine.stop()
    let events = seekEvents.value
    let begun = Set(events.filter { $0.outcome == .began }.map(\.id))
    let terminated = Set(events.filter { $0.isTerminal }.map(\.id))
    let stalledIDs = Set(events.filter { $0.outcome == .stalled }.map(\.id))
    let lateLandings = events.filter { ev -> Bool in if case .landed = ev.outcome { return stalledIDs.contains(ev.id) }; return false }
    let unpaired = begun.subtracting(terminated).sorted()
    print("\n=== #38 SEEK EVENT LEDGER ===\n  began=\(begun.count) terminated=\(terminated.count) stalled=\(stalledIDs.count) late-landings=\(lateLandings.count)")
    print("  unpaired begans: \(unpaired.isEmpty ? "none  <-- PASS" : "\(unpaired)  <-- FAIL")")
    if !unpaired.isEmpty { failures.append("unpaired seek begans \(unpaired)") }

    let stamped = Array(zip(events, seekEventTimes.value))
    let latencies: [(UInt64, Double)] = stamped.compactMap { ev, at -> (UInt64, Double)? in
        guard ev.outcome == .began, let end = stamped.first(where: { $0.0.id == ev.id && $0.0.isTerminal }) else { return nil }
        return (ev.id, end.1.timeIntervalSince(at) * 1000)
    }
    if latencies.isEmpty { print("  seek latency: no began/terminal pair observed") } else {
        let sorted = latencies.map(\.1).sorted()
        printFmt("  seek latency ms: n=%d min=%.1f median=%.1f max=%.1f", sorted.count, sorted.first ?? 0, sorted[sorted.count / 2], sorted.last ?? 0)
        print("    per seek: " + latencies.map { fmt("#%llu %.1f", $0.0, $0.1) }.joined(separator: "  "))
    }
    for event in events.suffix(12) { print("    \(event)") }
    print("")
    if !failures.isEmpty { print("VERDICT: seektest FAIL: " + failures.joined(separator: "; ")); return 1 }
    print("VERDICT: seektest DONE (comparison harness; compare tallies old vs new build)")
    return 0
}

// MARK: - dvr matrix harness

func runDVR(path: String, seconds: Double, dvrWindow: Double) -> Int32 {
    installPrintLogHandler()
    let nativeSeed = "Fixtures/user/h264-ts-sample.ts", swSeed = "Fixtures/user/h264-aac-ts-sample.ts", fm = FileManager.default
    print("aetherctl dvr: path=\(path) seconds=\(seconds) dvrWindow=\(dvrWindow)s")
    let runNative = path == "native" || path == "both"
    var runSW = path == "sw" || path == "both"
    if runSW && !fm.fileExists(atPath: swSeed) {
        print("SW leg skipped: no a/v seed at \(swSeed); generate with:\n  ffmpeg -i \(nativeSeed) -f lavfi -t 5 -i \"sine=frequency=440:sample_rate=48000\" -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -b:a 96k -muxrate 2M -f mpegts \(swSeed) -y")
        if path == "sw" { return 1 }
        runSW = false
    }
    var overallRC: Int32 = 0
    if runNative {
        guard fm.fileExists(atPath: nativeSeed) else { print("ERROR: native seed not found at \(nativeSeed)"); return 1 }
        if runDVRLeg(label: "native", seed: nativeSeed, forceSW: false, seconds: seconds, dvrWindow: dvrWindow) != 0 { overallRC = 1 }
    }
    if runSW, runDVRLeg(label: "sw", seed: swSeed, forceSW: true, seconds: seconds, dvrWindow: dvrWindow) != 0 { overallRC = 1 }
    return overallRC
}

private func runDVRLeg(label: String, seed: String, forceSW: Bool, seconds: Double, dvrWindow: Double) -> Int32 {
    if forceSW { AetherEngine.setForceSoftwarePathForTesting(true) }
    defer { if forceSW { AetherEngine.setForceSoftwarePathForTesting(false) } }
    let fixture: LiveFixture
    do { fixture = try LiveFixture(seedPath: seed) } catch { print("ERROR: LiveFixture (\(label)) init: \(error)"); return 1 }
    fixture.paced = true; fixture.pacingPrerollSeconds = 30
    let liveURL: URL
    do { liveURL = try fixture.start() } catch { print("ERROR: LiveFixture (\(label)) start: \(error)"); return 1 }
    defer { fixture.stop() }
    print("[\(label)] live URL: \(liveURL.absoluteString)")
    return runMainActor { await dvrMatrixRun(label: label, url: liveURL, seconds: seconds, dvrWindow: dvrWindow) }
}

@MainActor
private func dvrMatrixRun(label: String, url: URL, seconds playSeconds: Double, dvrWindow: Double) async -> Int32 {
    print("\n=== DVR MATRIX: \(label) path ===\n  dvrWindow=\(dvrWindow)s  playSeconds=\(playSeconds)s")
    guard let engine = await loadLiveSession(url: url, dvrWindow: dvrWindow, label: "dvr \(label)") else { return 1 }
    defer { engine.stop() }
    printFmt("  post-load state=%@ isLive=%@ t=%.2fs", "\(engine.state)", "\(engine.isLive)", engine.currentTime)

    let sampleInterval = 12, totalTicks = max(sampleInterval * 3, Int(playSeconds)), rewindTick = (totalTicks * 2) / 3
    var rewindDone = false, seekToEdgeDone = false, atEdgeAfterReturn = false, anyStall = false
    var rewindEdgeBefore = 0.0, seekTargetTime = 0.0, prevTime = engine.currentTime
    var postSeekTimes: [Double] = [], postReturnBehinds: [Double] = [], diskSamples: [Int64] = []

    print("  SAMPLE_HEADER: tick  state  t  edge  behind  atEdge  diskMB")
    await runTickLoop(ticks: totalTicks) { tick -> Bool in
        let ct = engine.currentTime, edge = engine.liveEdgeTime, behind = engine.behindLiveSeconds
        let atEdge = engine.isAtLiveEdge, stateNow = engine.state, disk = engine.segmentCacheDiskBytes ?? 0
        diskSamples.append(disk)
        if case .playing = stateNow {
            if ct <= prevTime && tick > 5 { anyStall = true; printFmt("  WARNING: time did not advance tick=%d ct=%.2f", tick, ct) }
        } else { anyStall = true; print("  WARNING: state not .playing at tick=\(tick) state=\(stateNow)") }
        prevTime = ct
        if tick % sampleInterval == 0 || tick == rewindTick || tick == totalTicks {
            printFmt("  SAMPLE: tick=%d state=%@ t=%.2f edge=%.2f behind=%.2f atEdge=%@ disk=%.2fMB",
                     tick, "\(stateNow)", ct, edge, behind, "\(atEdge)", Double(disk) / 1_048_576.0)
        }
        if tick == rewindTick && !rewindDone {
            rewindEdgeBefore = engine.liveEdgeTime; seekTargetTime = rewindEdgeBefore - 20.0
            printFmt("  REWIND: seeking to %.2f (edge=%.2f minus 20s)", seekTargetTime, rewindEdgeBefore)
            await engine.seek(to: seekTargetTime); rewindDone = true
            for si in 1...5 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let pt = engine.currentTime; postSeekTimes.append(pt); prevTime = pt
                printFmt("    post-seek +%ds t=%.2f behind=%.2f", si, pt, engine.behindLiveSeconds)
            }
            print("  RETURN: seeking to live edge")
            await engine.seekToLiveEdge(); seekToEdgeDone = true
            for ri in 1...5 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let pt = engine.currentTime, pb = engine.behindLiveSeconds, ae = engine.isAtLiveEdge
                postReturnBehinds.append(pb); if ae { atEdgeAfterReturn = true }; prevTime = pt
                printFmt("    post-return +%ds t=%.2f edge=%.2f behind=%.2f atEdge=%@", ri, pt, engine.liveEdgeTime, pb, "\(ae)")
            }
        }
        return true
    }

    let finalState = engine.state, finalTime = engine.currentTime, finalEdge = engine.liveEdgeTime
    let finalRange = engine.seekableLiveRange, finalBehind = engine.behindLiveSeconds, rangeStr = formatRange(finalRange)
    let check1 = !anyStall, check2 = finalRange.map { $0.upperBound - $0.lowerBound > 0 } ?? false
    var check3 = false, check3detail = "no rewind performed"
    if rewindDone, let first = postSeekTimes.first {
        let movedBack = first < rewindEdgeBefore, landedNear = abs(first - seekTargetTime) <= dvrWindow
        check3 = movedBack && landedNear
        check3detail = fmt("edgeBefore=%.2f target=%.2f landed=%.2f movedBack=%@ landedNear=%@", rewindEdgeBefore, seekTargetTime, first, "\(movedBack)", "\(landedNear)")
    }
    var check4 = false, check4detail = "no seekToLiveEdge performed"
    if seekToEdgeDone {
        let minBehind = postReturnBehinds.min() ?? finalBehind, dropped = minBehind < 10.0
        check4 = atEdgeAfterReturn || dropped
        check4detail = fmt("atEdge=%@ minBehind=%.2f behindDropped=%@", "\(atEdgeAfterReturn)", minBehind, "\(dropped)")
    }
    var check5 = true, check5detail = "no samples"
    if diskSamples.count >= 3 {
        let firstMax = diskSamples.prefix(diskSamples.count / 3).max() ?? 0
        let lastMax = diskSamples.suffix(diskSamples.count / 3).max() ?? 0
        let growthMB = Double(max(0, lastMax - firstMax)) / 1_048_576.0
        check5 = growthMB < 100.0
        check5detail = fmt("firstMax=%.2fMB lastMax=%.2fMB growth=%.2fMB", Double(firstMax) / 1_048_576.0, Double(lastMax) / 1_048_576.0, growthMB)
    }

    let phys = physFootprintBytes(), res = residentBytes()
    print("""

    === HARD INVARIANT CHECKS (\(label)) ===
      [1] Sustained .playing with advancing time: \(check1 ? "PASS" : "FAIL")
      [2] seekableLiveRange non-nil and advancing: \(check2 ? "PASS" : "FAIL")  (\(rangeStr))
      [3] After rewind, playhead moved back to near target: \(check3 ? "PASS" : "FAIL")  (\(check3detail))
      [4] After seekToLiveEdge, isAtLiveEdge or behind < 10s: \(check4 ? "PASS" : "FAIL")  (\(check4detail))
      [5] Disk bytes not unbounded (plateau): \(check5 ? "PASS" : "FAIL")  (\(check5detail))

    === INFO (device-verify) metrics (\(label)) ===
      INFO (device-verify): phys_footprint=\(fmt("%.1fMB", phys >= 0 ? Double(phys) / 1_048_576.0 : -1))  resident=\(fmt("%.1fMB", res >= 0 ? Double(res) / 1_048_576.0 : -1))
      INFO (device-verify): macOS phys_footprint ~7-8GB VM does NOT map to tvOS jetsam; verify on device.
    """)
    if !postSeekTimes.isEmpty {
        print("  INFO (device-verify): behindLiveSeconds post-seek min=\(postReturnBehinds.min().map { fmt("%.2f", $0) } ?? "n/a")s (unreliable on synthetic fixture; verify on device.)")
    }
    print("\n=== SUMMARY (\(label)) ===\n  finalState=\(finalState)  t=\(fmt("%.2fs", finalTime))  edge=\(fmt("%.2fs", finalEdge))  behind=\(fmt("%.2fs", finalBehind))  range=\(rangeStr)")
    let hardPassed = check1 && check2 && check3 && check4 && check5
    if hardPassed { print("VERDICT: dvr \(label) OK"); return 0 }
    let failed = [(!check1, "[1] sustained play"), (!check2, "[2] seekableLiveRange"), (!check3, "[3] rewind landed near target"),
                  (!check4, "[4] seekToLiveEdge"), (!check5, "[5] disk plateau")].compactMap { $0.0 ? $0.1 : nil }
    print("VERDICT: dvr \(label) FAIL -- failed hard checks: \(failed.joined(separator: ", "))")
    return 1
}
