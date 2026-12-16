import AetherEngine
import Combine
import Foundation
import os

// MARK: - high-bitrate seed generation

func ensureHighBitrateSeed(path: String) -> Bool {
    let fm = FileManager.default
    if fm.fileExists(atPath: path) {
        let size = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        if size > 5_000_000 { print("high-bitrate seed present: \(path) (\(size) bytes, \(fmt("%.1f", Double(size) / 1_048_576.0)) MB)"); return true }
        print("high-bitrate seed at \(path) is only \(size) bytes; regenerating")
    }
    let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
    guard let ffmpeg = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
        print("ERROR: ffmpeg not found on \(candidates). Install it (brew install ffmpeg) to generate the high-bitrate seed.")
        return false
    }
    let dir = (path as NSString).deletingLastPathComponent
    if !dir.isEmpty { try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    print("generating high-bitrate seed via ffmpeg (\(ffmpeg)) -> \(path) ...")
    let tmp = NSTemporaryDirectory() as NSString
    let introPath = tmp.appendingPathComponent("aetherctl-seed-intro.ts"), bodyPath = tmp.appendingPathComponent("aetherctl-seed-body.ts")

    func runFFmpeg(duration: Int, bitrate: String, bufsize: String, muxrate: String, out: String, label: String) -> Bool {
        let args = ["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration=\(duration)",
                    "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=\(duration)",
                    "-c:v", "libx264", "-b:v", bitrate, "-maxrate", bitrate, "-bufsize", bufsize,
                    "-g", "150", "-keyint_min", "150", "-sc_threshold", "0", "-pix_fmt", "yuv420p",
                    "-c:a", "aac", "-b:a", "128k", "-muxrate", muxrate, "-f", "mpegts", out, "-y"]
        switch runSubprocess(executable: ffmpeg, arguments: args) {
        case .failure(let err): print("ERROR: failed to launch ffmpeg (\(label)): \(err.localizedDescription)"); return false
        case .success(let res) where res.status != 0:
            print("ERROR: ffmpeg (\(label)) exited \(res.status). Output tail:")
            if let text = String(data: res.output, encoding: .utf8) { print(String(text.suffix(2000))) }
            return false
        case .success: return true
        }
    }

    guard runFFmpeg(duration: 6, bitrate: "1500k", bufsize: "3M", muxrate: "2M", out: introPath, label: "intro"),
          runFFmpeg(duration: 24, bitrate: "22M", bufsize: "44M", muxrate: "24M", out: bodyPath, label: "body") else { return false }
    guard let introData = try? Data(contentsOf: URL(fileURLWithPath: introPath)),
          let bodyData = try? Data(contentsOf: URL(fileURLWithPath: bodyPath)) else {
        print("ERROR: could not read generated intro/body TS files"); return false
    }
    var combined = introData; combined.append(bodyData)
    do { try combined.write(to: URL(fileURLWithPath: path)) } catch {
        print("ERROR: could not write combined seed to \(path): \(error.localizedDescription)"); return false
    }
    try? fm.removeItem(atPath: introPath); try? fm.removeItem(atPath: bodyPath)
    let size = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
    guard size > 5_000_000 else { print("ERROR: generated seed at \(path) is only \(size) bytes; ffmpeg may have failed silently."); return false }
    print("generated high-bitrate seed: \(path) (\(size) bytes, \(fmt("%.1f", Double(size) / 1_048_576.0)) MB; ~1.5 Mbps 6 s intro + 22 Mbps 24 s body)")
    return true
}

// MARK: - live config & entry

struct LiveConfig: Sendable {
    var seconds = 20.0, seed: String? = nil, dvrWindow: Double? = nil
    var serveOnly = false, measureRSS = false, reportCacheBytes = false
    var rewindTest = false, reloadTest = false, forceSoftware = false
    var dropAfter: Double? = nil, discontinuityAt: Double? = nil
    var realtime = false, fastZap = true
    var liveCushion: Double? = nil, startupGrace: Double? = nil, singleSegmentMinimum: Double? = nil
    var pacingPreroll: Double? = nil, pacingRate: Double? = nil, originLead: Double? = nil
    var freezeAfter: Double? = nil, unfreezeAfter: Double? = nil, rewindBeforeFreeze: Double? = nil
    var forceRecoveryReloadAt: Double? = nil, rewindHold: Double? = nil
    var blockingReload: Bool? = nil, liveOnly = false, forceMaster = false, startPosition: Double? = nil
}

func runLive(_ cfg: LiveConfig) -> Int32 {
    installRelativeLogHandler()
    AetherEngine.setForceSoftwarePathForTesting(cfg.forceSoftware)
    AetherEngine.setForceMasterPlaylistForTesting(cfg.forceMaster)
    defer { AetherEngine.setForceSoftwarePathForTesting(false); AetherEngine.setForceMasterPlaylistForTesting(false) }
    if cfg.forceMaster { print("aetherctl live: --force-master set, routing behind the master playlist") }
    if cfg.forceSoftware { print("aetherctl live: --sw set, forcing SoftwarePlaybackHost routing") }

    let resolvedSeed = cfg.seed ?? "Fixtures/user/h264-ts-sample.ts"
    let liveBanner = [
        "seed=\(resolvedSeed)", "seconds=\(cfg.seconds)",
        cfg.dvrWindow.map { "dvr-window=\($0)" } ?? "dvr-window=none (live-only floor)",
        cfg.dropAfter.map { "drop-after=\($0)s" }, cfg.freezeAfter.map { "freeze-after=\($0)s" },
        cfg.unfreezeAfter.map { "unfreeze-after=\($0)s" }, cfg.rewindBeforeFreeze.map { "rewind-before-freeze=\($0)s" },
        cfg.forceRecoveryReloadAt.map { "force-recovery-reload-at=\($0)s" }, cfg.rewindHold.map { "rewind-hold=\($0)s" },
        cfg.discontinuityAt.map { "discontinuity-at=\($0)s" },
        cfg.measureRSS ? "measure-rss=true" : nil, cfg.reportCacheBytes ? "report-cache-bytes=true" : nil,
    ].compactMap { $0 }.joined(separator: " ")
    print("aetherctl live: \(liveBanner)")

    let fixture: LiveFixture
    do { fixture = try LiveFixture(seedPath: resolvedSeed) } catch { print("ERROR: \(error)"); return 1 }
    fixture.dropAfterSeconds = cfg.dropAfter; fixture.freezeAfterSeconds = cfg.freezeAfter
    fixture.unfreezeAfterSeconds = cfg.unfreezeAfter; fixture.discontinuityAfterSeconds = cfg.discontinuityAt
    fixture.paced = cfg.realtime
    if cfg.realtime { print("aetherctl live: --realtime set, pacing fixture output at ~1x") }
    if let p = cfg.pacingPreroll { fixture.pacingPrerollSeconds = p; print("aetherctl live: --preroll \(p)s") }
    if let l = cfg.originLead { fixture.pacingLeadSeconds = l; print("aetherctl live: --origin-lead \(l)s") }
    if let r = cfg.pacingRate { fixture.pacingRateMultiple = r; print("aetherctl live: --realtime-rate \(r)x") }
    print("aetherctl live: LoadOptions.liveJoinProfile = \(cfg.fastZap ? ".fastZap (default)" : ".standard (--standard-join)")")

    let liveURL: URL
    do { liveURL = try fixture.start() } catch { print("ERROR: \(error)"); return 1 }
    print("=== LIVE URL ===\n\(liveURL.absoluteString)\n================")
    if cfg.serveOnly { print("Fixture parked (--serve-only). Ctrl-C to stop."); parkUntilSIGINT { fixture.stop() } }
    defer { fixture.stop() }

    return runMainActor {
        if cfg.rewindTest { return await liveRewindTest(url: liveURL, seconds: cfg.seconds, dvrWindow: cfg.dvrWindow ?? 60) }
        if cfg.reloadTest { return await liveReloadTest(url: liveURL, seconds: cfg.seconds, dvrWindow: cfg.dvrWindow ?? 600) }
        if let behind = cfg.rewindHold { return await liveRewindHoldTest(url: liveURL, seconds: cfg.seconds, dvrWindow: cfg.dvrWindow ?? 60, rewindBehind: behind) }
        if let freezeAt = cfg.freezeAfter {
            return await liveFreezeTest(url: liveURL, seconds: cfg.seconds, dvrWindow: cfg.dvrWindow ?? 1800, freezeAt: freezeAt,
                                        rewindBehind: cfg.rewindBeforeFreeze ?? 300, expectsRecovery: cfg.unfreezeAfter != nil,
                                        forceRecoveryReloadAt: cfg.forceRecoveryReloadAt, blockingReload: cfg.blockingReload,
                                        liveOnly: cfg.liveOnly, forceMaster: cfg.forceMaster)
        }
        return await liveSmokeTest(url: liveURL, cfg: cfg)
    }
}

// MARK: - Live smoke / reload / rewind

@MainActor
private func liveSmokeTest(url: URL, cfg: LiveConfig) async -> Int32 {
    guard let engine = makeEngine(failurePrefix: "VERDICT: live FAIL: engine init error") else { return 1 }
    var options = LoadOptions(isLive: true)
    options.suppressDisplayCriteria = true; options.dvrWindowSeconds = cfg.dvrWindow
    options.liveJoinProfile = cfg.fastZap ? .fastZap : .standard; options.liveEdgeCushionSeconds = cfg.liveCushion
    options.liveStartupGraceSeconds = cfg.startupGrace; options.liveStartupSingleSegmentMinimumSeconds = cfg.singleSegmentMinimum

    let loadStartedAt = Date()
    var timeline: Set<AnyCancellable> = []
    engine.$startupProgress.compactMap { $0?.checkpoint }.removeDuplicates().sink {
        printFmt("  STARTUP +%.3fs %@", Date().timeIntervalSince(loadStartedAt), "\($0)")
    }.store(in: &timeline)
    engine.$playbackPhase.removeDuplicates().sink {
        printFmt("  PHASE +%.3fs %@", Date().timeIntervalSince(loadStartedAt), "\($0)")
    }.store(in: &timeline)
    defer { timeline.removeAll() }

    do { try await engine.load(url: url, startPosition: cfg.startPosition, options: options) } catch {
        print("VERDICT: live FAIL: load error: \(error.localizedDescription)"); engine.stop(); return 1
    }
    let profile = cfg.fastZap ? "fastZap" : "standard"
    printFmt("  JOIN: load returned in %.2fs (profile=%@; live load does not await readiness)", Date().timeIntervalSince(loadStartedAt), profile)
    printFmt("  post-load state=%@ isLive=%@ t=%.2fs", "\(engine.state)", "\(engine.isLive)", engine.currentTime)

    var joinPrevT = engine.currentTime, joinCandidateElapsed: Double? = nil, joinReported = false
    if cfg.measureRSS { print("RSS_HEADER: elapsed_s  phys_footprint_mb  resident_mb") }
    if cfg.reportCacheBytes {
        let b0 = engine.segmentCacheDiskBytes ?? 0
        print("CACHE_HEADER: elapsed_s  disk_bytes  disk_mb")
        printFmt("CACHE_BYTES: elapsed=0s  disk=%lld B  disk=%.2f MB", b0, Double(b0) / 1_048_576.0)
    }

    let startTime = Date(), checkMonotonic = cfg.discontinuityAt != nil, ticks = max(1, Int(cfg.seconds))
    var lastRSSTick = 0.0, lastCacheTick = 0.0, monotonicViolation = false, maxForwardStep = 0.0
    var prevCT = engine.currentTime, prevEdge = engine.liveEdgeTime

    await runTickLoop(ticks: ticks) { tick -> Bool in
        let elapsed = Date().timeIntervalSince(startTime)
        if !joinReported {
            let t = engine.currentTime, advancing = t > joinPrevT + 0.2; joinPrevT = t
            if advancing, let first = joinCandidateElapsed {
                joinReported = true; printFmt("  JOIN: sustained clock advance from %.1fs after load start (profile=%@)", first, profile)
            } else { joinCandidateElapsed = advancing ? Date().timeIntervalSince(loadStartedAt) : nil }
        }
        if checkMonotonic {
            let ct = engine.currentTime, et = engine.liveEdgeTime
            if ct + 0.5 < prevCT || et + 0.5 < prevEdge {
                monotonicViolation = true; printFmt("  MONOTONIC VIOLATION (backward): currentTime %.2f->%.2f edge %.2f->%.2f", prevCT, ct, prevEdge, et)
            }
            let ctStep = ct - prevCT, etStep = et - prevEdge
            maxForwardStep = max(maxForwardStep, max(ctStep, etStep))
            if ctStep > 100.0 || etStep > 100.0 {
                monotonicViolation = true; printFmt("  MONOTONIC VIOLATION (raw-PTS leap): currentTime step=%.2f edge step=%.2f", ctStep, etStep)
            }
            prevCT = ct; prevEdge = et
        }
        var line = fmt("  state=%@ isLive=%@ t=%.2fs edge=%.2fs", "\(engine.state)", "\(engine.isLive)", engine.currentTime, engine.liveEdgeTime)
        if let tel = engine.liveTelemetry { line += fmt(" origin=%.1fMB restarts=%d", Double(tel.demuxerBytesFetched) / 1_048_576, tel.producerRestartCount) }
        if let item = await engine.nativeItemReading() { line += fmt(" item=%.2fs ranges=%d status=%d", item.playhead, item.loadedRangeCount, item.status) }
        print(line)
        if cfg.measureRSS && (elapsed - lastRSSTick >= 30.0 || tick == ticks) {
            let phys = physFootprintBytes(), res = residentBytes()
            printFmt("RSS_SAMPLE: elapsed=%.0fs  phys=%.1fMB  resident=%.1fMB", elapsed, phys >= 0 ? Double(phys) / 1_048_576.0 : -1, res >= 0 ? Double(res) / 1_048_576.0 : -1)
            lastRSSTick = elapsed
        }
        if cfg.reportCacheBytes && (elapsed - lastCacheTick >= 60.0 || tick == ticks) {
            let b = engine.segmentCacheDiskBytes ?? 0
            printFmt("CACHE_BYTES: elapsed=%.0fs  disk=%lld B  disk=%.2f MB", elapsed, b, Double(b) / 1_048_576.0)
            lastCacheTick = elapsed
        }
        return true
    }

    let finalState = engine.state, finalIsLive = engine.isLive, finalTime = engine.currentTime, finalEdge = engine.liveEdgeTime
    engine.stop()
    let advanceTarget = cfg.seconds >= 20 ? 15.0 : max(1.0, cfg.seconds * 0.6)
    let playing: Bool; if case .playing = finalState { playing = true } else { playing = false }
    if checkMonotonic && monotonicViolation {
        printFmt("VERDICT: live FAIL (monotonic violation across discontinuity; maxForwardStep=%.2fs, t=%.2fs, edge=%.2fs)", maxForwardStep, finalTime, finalEdge)
        return 1
    }
    if finalIsLive, playing, max(finalTime, finalEdge) >= advanceTarget {
        let mono = checkMonotonic ? fmt(" monotonic OK maxStep=%.2fs", maxForwardStep) : ""
        printFmt("VERDICT: live playing (isLive=%@, state=%@, t=%.2fs, edge=%.2fs >= %.2fs)%@", "\(finalIsLive)", "\(finalState)", finalTime, finalEdge, advanceTarget, mono)
        return 0
    }
    printFmt("VERDICT: live FAIL (isLive=%@, state=%@, t=%.2fs, edge=%.2fs, needed >=%.2fs)", "\(finalIsLive)", "\(finalState)", finalTime, finalEdge, advanceTarget)
    return 1
}

@MainActor
private func liveReloadTest(url: URL, seconds playSeconds: Double, dvrWindow: Double) async -> Int32 {
    guard let engine = await loadLiveSession(url: url, dvrWindow: dvrWindow, label: "live-reload") else { return 1 }
    defer { engine.stop() }
    let warmup = max(8.0, min(playSeconds, 20.0))
    printFmt("  warmup %.0fs before reload ...", warmup)
    await runTickLoop(ticks: Int(warmup)) { tick -> Bool in
        if (tick - 1) % 4 == 0 { printFmt("    +%2ds state=%@ t=%.2f edge=%.2f", tick, "\(engine.state)", engine.currentTime, engine.liveEdgeTime) }
        return true
    }
    guard case .playing = engine.state else { print("VERDICT: live-reload FAIL: warmup never reached .playing (state=\(engine.state))"); return 1 }
    printFmt("  RELOAD at t=%.2fs (reloadAtCurrentPosition, live rejoin)", engine.currentTime)
    do { try await engine.reloadAtCurrentPosition() } catch { print("VERDICT: live-reload FAIL: reload threw: \(error.localizedDescription)"); return 1 }

    var baseline: Double? = nil, advanced = false, errored = false
    await runTickLoop(ticks: 25) { tick -> Bool in
        let state = engine.state, t = engine.currentTime
        printFmt("    +%2ds state=%@ t=%.2f edge=%.2f behind=%.2f", tick, "\(state)", t, engine.liveEdgeTime, engine.behindLiveSeconds)
        if case .error(let msg) = state { print("VERDICT: live-reload FAIL: rejoin errored: \(msg)"); errored = true; return false }
        if case .playing = state {
            if baseline == nil { baseline = t }
            if let b = baseline, t - b >= 3.0 { advanced = true; return false }
        }
        return true
    }
    if errored { return 1 }
    if advanced { printFmt("VERDICT: live-reload OK (rejoined, state=%@, clock advanced to %.2fs)", "\(engine.state)", engine.currentTime); return 0 }
    printFmt("VERDICT: live-reload FAIL (state=%@, t=%.2fs, clock never advanced >=3s past rejoin baseline %@)",
             "\(engine.state)", engine.currentTime, baseline.map { fmt("%.2fs", $0) } ?? "n/a")
    return 1
}

@MainActor
private func liveRewindTest(url: URL, seconds playSeconds: Double, dvrWindow: Double) async -> Int32 {
    guard let engine = await loadLiveSession(url: url, dvrWindow: dvrWindow, label: "live") else { return 1 }
    defer { engine.stop() }
    printFmt("  post-load state=%@ isLive=%@ dvrWindow=%.0fs t=%.2fs", "\(engine.state)", "\(engine.isLive)", dvrWindow, engine.currentTime)
    let warmup = Int(max(playSeconds, 40.0))
    var normalBehind: [Double] = []
    print("  NORMAL_PLAYBACK behindLiveSeconds series (every ~4s, 1x feed):")
    await runTickLoop(ticks: warmup) { tick -> Bool in
        if (tick - 1) % 4 == 0 || tick == warmup {
            let b = engine.behindLiveSeconds; normalBehind.append(b)
            printFmt("    +%2ds  t=%.2f  edge=%.2f  behind=%.2f", tick, engine.currentTime, engine.liveEdgeTime, b)
        }
        return true
    }
    let settled = normalBehind.count > 1 ? Array(normalBehind.dropFirst()) : normalBehind
    let normalMin = settled.min() ?? 0, normalMax = settled.max() ?? 0, normalSpread = normalMax - normalMin
    printFmt("  NORMAL_PLAYBACK behind: min=%.2f max=%.2f spread=%.2f", normalMin, normalMax, normalSpread)
    printFmt("  pre-rewind edge=%.2fs t=%.2fs behind=%.2fs range=%@", engine.liveEdgeTime, engine.currentTime, engine.behindLiveSeconds,
             engine.seekableLiveRange.map { "\($0.lowerBound)...\($0.upperBound)" } ?? "nil")

    let edgeBefore = engine.liveEdgeTime, timeBefore = engine.currentTime
    await engine.seek(to: edgeBefore - 20)
    var behindSamples: [Double] = [], timeAfter = engine.currentTime
    await runTickLoop(ticks: 5) { tick -> Bool in
        timeAfter = engine.currentTime; let b = engine.behindLiveSeconds; behindSamples.append(b)
        printFmt("    +%ds t=%.2f edge=%.2f behind=%.2f", tick, timeAfter, engine.liveEdgeTime, b)
        return true
    }
    let behindAfter = behindSamples.min() ?? engine.behindLiveSeconds
    let movedBack = timeAfter < edgeBefore, behindOK = abs(behindAfter - 20) <= 5, rewindPass = movedBack && behindOK
    printFmt("  REWIND: edgeBefore=%.2f tBefore=%.2f -> tAfter=%.2f settledBehind=%.2f (belowEdge=%@, behind~20=%@)\n  REWIND: %@",
             edgeBefore, timeBefore, timeAfter, behindAfter, "\(movedBack)", "\(behindOK)", rewindPass ? "PASS" : "FAIL")
    await engine.seekToLiveEdge(); try? await Task.sleep(nanoseconds: 3_000_000_000)
    let atEdge = engine.isAtLiveEdge
    printFmt("  RETURN: behind=%.2fs isAtLiveEdge=%@\n  RETURN: %@", engine.behindLiveSeconds, "\(atEdge)", atEdge ? "PASS" : "FAIL")
    let normalStable = normalSpread <= 15.0 && normalMax < 30.0
    printFmt("  NORMAL_STABLE: %@ (spread=%.2f max=%.2f)", normalStable ? "PASS" : "FAIL", normalSpread, normalMax)
    if rewindPass && atEdge && normalStable { print("VERDICT: native DVR rewind+return OK; behind stable at 1x"); return 0 }
    print("VERDICT: native DVR rewind+return FAIL (rewind=\(rewindPass) return=\(atEdge) normalStable=\(normalStable))")
    return 1
}

// MARK: - live freeze (AE#442 / AE#446 / AE#454) & rewind-hold (AE#441)

private struct HandoffSample: Sendable { let at: Date, t: Double }

private struct FreezeRecoveryState: Sendable {
    var itemDeaths = 0, edgeRejoins = 0, keptPlace = 0, reopenAttempts = 0, fullReloads = 0
    var unsatisfiable = 0, segmentFetches = 0, lastSegmentFetched = -1, playlistPolls = 0
    var withdrewBlockingReload = false, fetchedBeforeSwap: Set<Int> = [], fetchedAfterSwap: Set<Int> = []
    var segmentDuration = 0.0, handedToHost = false, handedWhileRunwayPlaying = false
    var windowClosed = false, gapAbsorbed = false, runwayEnded = false, didSwap = false
    var swapAt: Date? = nil, heldPlace: Double? = nil, firstFetchAfterSwap: Int? = nil, placementLandedAt: Date? = nil

    var segmentsSkippedAcrossSwap: Int? {
        guard let last = fetchedBeforeSwap.max(), let resume = fetchedAfterSwap.min() else { return nil }
        return max(0, resume - (last + 1))
    }
    var rejoinBacktrack: (segments: Int, allowance: Int, seconds: Double)? {
        guard let last = fetchedBeforeSwap.max(), let resume = fetchedAfterSwap.min(), segmentDuration > 0 else { return nil }
        let depth = max(0, (last + 1) - resume)
        return (depth, Int((8.0 / segmentDuration).rounded(.up)) + 1, Double(depth) * segmentDuration)
    }

    mutating func note(_ line: String) {
        if line.contains("[HLSLocalServer] GET"), let r = line.range(of: "/seg"),
           let dot = line[r.upperBound...].firstIndex(of: "."), let idx = Int(line[r.upperBound..<dot]) {
            segmentFetches += 1; lastSegmentFetched = max(lastSegmentFetched, idx)
            if didSwap { if firstFetchAfterSwap == nil { firstFetchAfterSwap = idx }; fetchedAfterSwap.insert(idx) }
            else { fetchedBeforeSwap.insert(idx) }
        }
        if line.contains("#446 the window ran out and the source is delivering again") || line.contains("nudge did not revive the consumer") {
            didSwap = true
            if swapAt == nil, let marker = line.range(of: "s, the place it held"),
               let at = line[..<marker.lowerBound].range(of: "at ", options: .backwards),
               let held = Double(String(line[at.upperBound..<marker.lowerBound])) { swapAt = Date(); heldPlace = held }
        }
        if line.contains("#446 the window ran out") { runwayEnded = true }
        if line.contains("serving the rest of the window as a finished asset") { windowClosed = true }
        if line.contains("#446 the source is cutting again and the window was never closed") { gapAbsorbed = true }
        if line.contains("requesting host retune") || line.contains("publishing liveSourceReset") {
            handedToHost = true; if !runwayEnded { handedWhileRunwayPlaying = true }
        }
        if line.contains("finalized:"), let r = line.range(of: "dur="),
           let d = Double(line[r.upperBound...].prefix(while: { $0.isNumber || $0 == "." })), d > 0 { segmentDuration = d }
        if line.contains("[HLSLocalServer] GET"), line.contains("media.m3u8") { playlistPolls += 1 }
        if line.contains("#446 source stopped delivering") { withdrewBlockingReload = true }
        if line.contains("item death (failedToPlayToEndTime)") { itemDeaths += 1 }
        if line.contains("nudge did not revive the consumer") { if line.contains("the place it held") { keptPlace += 1 } else { edgeRejoins += 1 } }
        if didSwap, placementLandedAt == nil, line.contains("programmatic landed") || line.contains("#454 the playlist already placed") { placementLandedAt = Date() }
        if line.contains("live reopen attempt") { reopenAttempts += 1 }
        if line.contains("reload: stopInternal start") { fullReloads += 1 }
        if line.contains("blocking reload msn=") { unsatisfiable += 1 }
    }
}

@MainActor
private func liveFreezeTest(
    url: URL, seconds playSeconds: Double, dvrWindow: Double, freezeAt: Double, rewindBehind: Double,
    expectsRecovery: Bool = false, forceRecoveryReloadAt: Double? = nil,
    blockingReload: Bool? = nil, liveOnly: Bool = false, forceMaster: Bool = false
) async -> Int32 {
    let counters = OSAllocatedUnfairLock(initialState: FreezeRecoveryState())
    let restoreLog = chainEngineLogHandler { line in counters.withLock { $0.note(line) } }
    defer { restoreLog() }

    guard let engine = await loadLiveSession(
        url: url, dvrWindow: liveOnly ? nil : dvrWindow, label: "live-freeze",
        configure: { options in
            if liveOnly { print("  live-only: LoadOptions.dvrWindowSeconds = nil (the session advertises no rewind)") }
            options.prepareNativeSubtitles = forceMaster; options.liveBlockingReload = blockingReload
            if let blockingReload { print("  blocking reload forced \(blockingReload ? "ON" : "OFF") for this leg") }
        }
    ) else { return 1 }

    let handoff = OSAllocatedUnfairLock(initialState: [HandoffSample]())
    let handoffSampler = Task { @MainActor in
        while !Task.isCancelled {
            let t = engine.currentTime; handoff.withLock { $0.append(HandoffSample(at: Date(), t: t)) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    let startTime = Date(), rewindAt = max(5.0, freezeAt - 12.0)
    var didRewind = false, didForceReload = false, maxForwardSnap = 0.0, advanceAfterFreeze = 0.0
    var behindAtFreeze: Double? = nil, playheadAtFreeze: Double? = nil, firstPostFreezeT: Double? = nil, playheadBeforeForcedReload: Double? = nil
    var prevT = engine.currentTime, lastT = engine.currentTime

    await runTickLoop(ticks: max(1, Int(playSeconds))) { _ -> Bool in
        let elapsed = Date().timeIntervalSince(startTime)
        if !didRewind, elapsed >= rewindAt {
            didRewind = true
            if liveOnly { print("  REWIND: skipped, this session advertises no rewind to seek into") } else {
                let target = max(0, engine.liveEdgeTime - rewindBehind)
                printFmt("  REWIND: edge=%.2fs target=%.2fs (%.0fs behind)", engine.liveEdgeTime, target, rewindBehind)
                await engine.seek(to: target)
                printFmt("  REWIND: landed t=%.2fs behind=%.2fs", engine.currentTime, engine.liveEdgeTime - engine.currentTime)
                prevT = engine.currentTime
            }
        }
        if !didForceReload, let forceAt = forceRecoveryReloadAt, elapsed >= forceAt {
            didForceReload = true; playheadBeforeForcedReload = engine.currentTime
            printFmt("  FORCE: driving the #93/#65 stage-2 recovery reload at t=%.2fs (%.2fs behind the edge)", engine.currentTime, engine.liveEdgeTime - engine.currentTime)
            engine.forceStalledConsumerReloadForTesting()
        }
        let t = engine.currentTime, edge = engine.liveEdgeTime
        if elapsed >= freezeAt {
            if behindAtFreeze == nil {
                behindAtFreeze = edge - t; playheadAtFreeze = t
                counters.withLock { s -> Void in s.segmentFetches = 0; s.lastSegmentFetched = -1; s.playlistPolls = 0 }
                printFmt("  FREEZE: playhead=%.2fs edge=%.2fs behind=%.2fs runway=%.2fs", t, edge, edge - t, (engine.seekableLiveRange?.upperBound ?? edge) - t)
            } else {
                if firstPostFreezeT == nil { firstPostFreezeT = t }
                maxForwardSnap = max(maxForwardSnap, t - prevT); advanceAfterFreeze = t - (firstPostFreezeT ?? t)
            }
        }
        prevT = t; lastT = t
        let snap = counters.withLock { ($0.itemDeaths, $0.edgeRejoins + $0.keptPlace) }
        let item = await engine.nativeItemReading(), buffered = engine.liveTelemetry?.forwardBufferSeconds
        printFmt("  state=%@ t=%.2fs edge=%.2fs behind=%.2fs range=%@ deaths=%d rejoins=%d item=%@ buf=%@",
                 "\(engine.state)", t, edge, max(0, edge - t), formatRange(engine.seekableLiveRange, decimals: 1),
                 snap.0, snap.1, item.map { fmt("%.2fs", $0.playhead) } ?? "none", buffered.map { fmt("%.2fs", $0) } ?? "none")
        return true
    }

    let finalState = engine.state; handoffSampler.cancel(); engine.stop()
    let c = counters.withLock { $0 }, skipped = c.segmentsSkippedAcrossSwap, backtrack = c.rejoinBacktrack
    print("\n=== AE#442 FREEZE LEG ===\n  playhead at freeze:   \(fmt("%.2fs (%.2fs behind the edge)", playheadAtFreeze ?? -1, behindAtFreeze ?? -1))\n  playhead at the end:  \(fmt("%.2fs", lastT))\n  largest forward step: \(fmt("%.2fs", maxForwardSnap))\n  advance after freeze: \(fmt("%.2fs", advanceAfterFreeze))")
    if let before = playheadBeforeForcedReload { printFmt("  forced recovery reload: playhead %.2fs before", before) }
    print("  after the freeze: segment fetches=\(c.segmentFetches) (last seg\(c.lastSegmentFetched)) playlist polls=\(c.playlistPolls) blocking-reload withdrawn=\(c.withdrewBlockingReload)")
    if let last = c.fetchedBeforeSwap.max(), !c.fetchedAfterSwap.isEmpty {
        print("  across the swap: consumed through seg\(last), resumed into seg\(c.fetchedAfterSwap.sorted().map(String.init).prefix(4).joined(separator: ",")), never fetched \(skipped ?? 0) segment(s) in between"
              + (backtrack.map { fmt(", re-fetched %d segment(s) below it (%.1fs, lookback allows %d)", $0.segments, $0.seconds, $0.allowance) } ?? ""))
    }
    var handoffFlash: (above: Double, below: Double, spanMS: Int)? = nil, handoffJoinedElsewhere: (first: Int, lastBefore: Int)? = nil
    if let swapAt = c.swapAt, let held = c.heldPlace {
        let tol = max(1.0, c.segmentDuration * 0.5), spanSec = c.placementLandedAt.map { $0.timeIntervalSince(swapAt) } ?? 1.5
        let rows = handoff.withLock { all in all.filter { $0.at >= swapAt && $0.at.timeIntervalSince(swapAt) <= spanSec } }
        print("\n=== AE#454 HAND-OFF ===\n  the place it held:    \(fmt("%.2fs (tolerance %.2fs)", held, tol))\n  hand-off lasted:      \(Int(spanSec * 1000))ms (swap to placement landing)")
        if let dep = rows.firstIndex(where: { abs($0.t - held) > tol }) {
            let back = rows[dep...].firstIndex { abs($0.t - held) <= tol }, exc = Array(rows[dep..<(back ?? rows.endIndex)])
            let hi = exc.map(\.t).max() ?? held, lo = exc.map(\.t).min() ?? held
            let ms = (exc.first != nil && exc.last != nil) ? Int(exc.last!.at.timeIntervalSince(exc.first!.at) * 1000) + 20 : 0
            printFmt("  left it for:          %.2fs .. %.2fs over %dms (%d sample(s) at 20ms)\n  above / below:        %.2fs / %.2fs\n  came back to it:      %@",
                     lo, hi, ms, exc.count, max(0, hi - held), max(0, held - lo), back == nil ? "not within 6s" : "yes")
            handoffFlash = (max(0, hi - held), max(0, held - lo), ms)
        } else { print("  left it:              never (\(rows.count) sample(s) at 20ms)") }
        if let first = c.firstFetchAfterSwap, let lastBefore = c.fetchedBeforeSwap.max() {
            let joined = first > lastBefore + 1
            print("  fresh item asked for: seg\(first) first (consumed through seg\(lastBefore))\(joined ? "  <- joined its own edge before placement" : "")")
            if joined { handoffJoinedElsewhere = (first, lastBefore) }
        }
    }
    print("  recovery lines: itemDeath=\(c.itemDeaths) edgeRejoin=\(c.edgeRejoins) keptPlace=\(c.keptPlace) reopen=\(c.reopenAttempts) fullReload=\(c.fullReloads) unsatisfiable503=\(c.unsatisfiable)\n  final state: \(finalState)")
    let absorbedGap = c.gapAbsorbed && !c.windowClosed
    if absorbedGap { print("  the gap was absorbed: source returned inside close deadline, no ENDLIST, no swap") }
    if expectsRecovery, c.fetchedAfterSwap.isEmpty, !absorbedGap {
        if c.handedWhileRunwayPlaying { print("VERDICT: live-freeze NO REJOIN (source read given up while closed window still playing; final state \(finalState))"); return 1 }
        if c.handedToHost { print("VERDICT: live-freeze handed to the host after the runway ran out (no in-CLI retune handler; final state \(finalState))"); return 0 }
        print("VERDICT: live-freeze NO REJOIN (source delivered again and session never went live; final state \(finalState))"); return 1
    }
    if let skipped, skipped > 0 { print("VERDICT: live-freeze POSITION LOST (\(skipped) segment(s) skipped across the rejoin)"); return 1 }
    if let bt = backtrack, bt.segments > bt.allowance { printFmt("VERDICT: live-freeze POSITION LOST (re-entered %d segments / %.1fs of already-played content, past lookback %d)", bt.segments, bt.seconds, bt.allowance); return 1 }
    if c.fetchedAfterSwap.isEmpty, maxForwardSnap > 30.0 { printFmt("VERDICT: live-freeze POSITION LOST (forward step %.2fs, no rejoin)", maxForwardSnap); return 1 }
    if let j = handoffJoinedElsewhere { print("VERDICT: live-freeze HAND-OFF JOINED ELSEWHERE (first request seg\(j.first), \(j.first - j.lastBefore) above seg\(j.lastBefore))"); return 1 }
    if let f = handoffFlash, max(f.above, f.below) > max(1.0, c.segmentDuration) { printFmt("VERDICT: live-freeze HAND-OFF FLASHED (%.2fs above / %.2fs below held place for %dms)", f.above, f.below, f.spanMS); return 1 }
    if absorbedGap { printFmt("VERDICT: live-freeze gap absorbed (largest step %.2fs, advanced %.2fs after freeze)", maxForwardSnap, advanceAfterFreeze); return 0 }
    printFmt("VERDICT: live-freeze position held (largest step %.2fs, advanced %.2fs after the freeze)", maxForwardSnap, advanceAfterFreeze); return 0
}

private struct SlideStats: Sendable {
    var count = 0, maxGap = 0, gapsAboveOne = 0
    mutating func note(_ line: String) {
        guard line.contains("live window slid past the consumer") else { return }
        count += 1
        func intField(_ key: String) -> Int? { line.range(of: key).flatMap { Int(line[$0.upperBound...].prefix { $0 == "-" || $0.isNumber }) } }
        guard let first = intField("firstVisible="), let target = intField("consumerTarget=") else { return }
        let gap = first - target; maxGap = max(maxGap, gap); if gap > 1 { gapsAboveOne += 1 }
    }
}

@MainActor
private func liveRewindHoldTest(url: URL, seconds playSeconds: Double, dvrWindow: Double, rewindBehind: Double) async -> Int32 {
    let slides = OSAllocatedUnfairLock(initialState: SlideStats())
    let restoreLog = chainEngineLogHandler { line in slides.withLock { $0.note(line) } }
    defer { restoreLog() }
    guard let engine = await loadLiveSession(url: url, dvrWindow: dvrWindow, label: "live-rewind-hold") else { return 1 }

    let fillFor = dvrWindow + 12.0
    printFmt("  FILL: %.0fs before the rewind (window=%.0fs, filled past full)", fillFor, dvrWindow)
    if playSeconds < fillFor + 30.0 { printFmt("  WARNING: --seconds %.0f leaves %.0fs of hold after a %.0fs fill", playSeconds, playSeconds - fillFor, fillFor) }
    let startTime = Date()
    while Date().timeIntervalSince(startTime) < fillFor { try? await Task.sleep(nanoseconds: 500_000_000) }

    let target = max(0, engine.liveEdgeTime - rewindBehind)
    printFmt("  REWIND: edge=%.2fs target=%.2fs (%.0fs behind)", engine.liveEdgeTime, target, rewindBehind)
    await engine.seek(to: target)
    printFmt("  REWIND: landed t=%.2fs behind=%.2fs range=%@", engine.currentTime, engine.liveEdgeTime - engine.currentTime, formatRange(engine.seekableLiveRange))

    var maxInversion = 0.0, invertedTicks = 0, stalledTicks = 0, prevT = engine.currentTime
    let holdTicks = max(1, Int(playSeconds - fillFor))
    await runTickLoop(ticks: holdTicks) { _ -> Bool in
        let t = engine.currentTime, edge = engine.liveEdgeTime, floor = engine.seekableLiveRange?.lowerBound ?? 0, inv = floor - t
        if inv > 0.05 { invertedTicks += 1; maxInversion = max(maxInversion, inv) }
        if t <= prevT + 0.05 { stalledTicks += 1 }
        prevT = t
        printFmt("  t=%.2fs edge=%.2fs behind=%.2fs floor=%.2fs floor-t=%+.2fs buffered=%.2fs", t, edge, max(0, edge - t), floor, inv, engine.bufferedPosition)
        return true
    }
    let finalState = engine.state; engine.stop()
    let s = slides.withLock { $0 }
    print("\n=== AE#441 REWIND-HOLD LEG ===\n  ticks with floor above the playhead: \(invertedTicks)/\(holdTicks) (max \(fmt("%.2fs", maxInversion)))\n  ticks where the clock did not advance: \(stalledTicks)/\(holdTicks)")
    print("  'live window slid past the consumer': \(s.count)\(s.count > 0 ? " (max firstVisible-consumerTarget gap \(s.maxGap), \(s.gapsAboveOne) above one segment)" : "")\n  final state: \(finalState)")
    if s.count > 0 { print("VERDICT: live-rewind-hold WINDOW PASSED THE CONSUMER (\(s.count) latched line(s))"); return 1 }
    printFmt("VERDICT: live-rewind-hold reader stayed above the floor (max inversion %.2fs, %d stalled tick(s))", maxInversion, stalledTicks)
    return 0
}
