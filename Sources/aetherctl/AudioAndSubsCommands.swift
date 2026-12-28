import AetherEngine
import AetherEngineSMB
import Darwin
import Foundation

// MARK: - audio & audiotap

func runAudio(url: URL, seconds playSeconds: Double, gainDB: Double? = nil) -> Int32 {
    print(EngineLog.redacted("aetherctl audio: \(url.absoluteString) (play \(playSeconds)s)"))
    return runMainActor {
        guard let engine = makeEngine() else { return 1 }
        do { try await engine.load(url: url, options: LoadOptions(audioOnly: true, normalizationGainDB: gainDB)) }
        catch { print("load failed: \(error.localizedDescription)"); return 1 }
        let backend = engine.playbackBackend
        print("backend=\(backend.rawValue) decoder=\(engine.activeAudioDecoder ?? "?") delivery=\(engine.audioDelivery.rawValue) duration=\(fmt("%.1f", engine.duration))s")
        guard backend == .audio else { print("FAIL: expected backend .audio, got \(backend.rawValue)"); return 1 }
        let duration = engine.duration
        await runTickLoop(ticks: max(1, Int(playSeconds))) { _ -> Bool in printFmt("  t=%.2fs", engine.currentTime); return true }
        let finalTime = engine.currentTime, endState = engine.state, finalDuration = engine.duration
        print("  final duration=\(fmt("%.1f", finalDuration))s")
        if gainDB != nil { print("  normalization: \(engine.normalizationGainReport?.summary ?? "no report")") }
        engine.stop()
        if finalTime <= 0.5 { print("FAIL: clock did not advance (t=\(finalTime)); decode or render path is silent"); return 1 }
        if duration > 0, playSeconds < duration - 1.0 {
            if case .playing = endState {} else {
                print("FAIL: engine left .playing early (state=\(endState)) at t=\(fmt("%.2f", finalTime))s of \(fmt("%.1f", duration))s; demuxer raced to EOF")
                return 1
            }
        }
        print("OK: audio path advanced the clock to \(fmt("%.2f", finalTime))s (state=\(endState), duration=\(fmt("%.1f", duration))s)")
        return 0
    }
}

func runAudioTap(url: URL, duration: Double, outPath: String, remote: Bool = false, software: Bool = false, channels: AudioTapChannels = .downmix) -> Int32 {
    installPrintLogHandler()
    let mode = software ? "software" : (remote ? "remote-HLS" : "loopback")
    print(EngineLog.redacted("aetherctl audiotap (\(mode)): \(url.absoluteString) duration=\(duration)s channels=\(channels) out=\(outPath)"))
    if software {
        return runMainActor {
            do {
                let report = try await AudioTapProbe.runSoftware(url: url, durationSeconds: duration, outPath: outPath, channels: channels)
                print(report)
                if !report.delivered { print("FAIL: the tap delivered no audible PCM (buffers=\(report.buffers), peak=\(report.peak))"); return 3 }
                return 0
            } catch { print("ERROR: \(error)"); return 1 }
        }
    }
    do {
        if remote { print(try AudioTapProbe.runRemote(url: url, durationSeconds: duration, outPath: outPath, channels: channels)) }
        else { print(try AudioTapProbe.run(url: url, durationSeconds: duration, outPath: outPath, channels: channels)) }
        return 0
    } catch { print("ERROR: \(error)"); return 1 }
}

// MARK: - bgaudio (DEBUG-only)

#if DEBUG
func runBackgroundAudio(url: URL, fgSeconds: Double, bgSeconds: Double, loseSession: Bool, liveSourcePlaced: Bool) -> Int32 {
    print(EngineLog.redacted("aetherctl bgaudio: \(url.absoluteString) (fg=\(fgSeconds)s bg=\(bgSeconds)s\(loseSession ? " lose-session" : ""))"))
    if loseSession || liveSourcePlaced { AetherEngine.setForceSoftwarePathForTesting(true); installPrintLogHandler() }
    defer { if loseSession || liveSourcePlaced { AetherEngine.setForceSoftwarePathForTesting(false) } }

    return runMainActor {
        guard let engine = makeEngine() else { return 1 }
        var options = LoadOptions()
        if liveSourcePlaced { options.isLive = true; options.liveSourcePlacesStart = true; options.softwarePathHardwareDecode = true }
        do { try await engine.load(url: url, options: options) } catch { print("load failed: \(error.localizedDescription)"); return 1 }
        print("backend=\(engine.playbackBackend.rawValue) duration=\(fmt("%.1f", engine.duration))s")
        guard engine.playbackBackend == .software else {
            print("FAIL: expected backend .software, got \(engine.playbackBackend.rawValue)"); return 1
        }
        engine.play()
        @MainActor func vframes() -> Int { engine.softwareVideoFramesEnqueuedForTesting ?? 0 }
        @MainActor func tickFor(_ seconds: Double, phase: String) async {
            await runTickLoop(ticks: max(1, Int(seconds * 2)), intervalNanoseconds: 500_000_000) { _ -> Bool in
                printFmt("  [%@] clock=%.2fs vframes=%d footprint=%.1fMB", phase, engine.currentTime, vframes(), Double(physFootprintBytes()) / 1_048_576)
                return true
            }
        }

        print("--- foreground (video-gated) ---")
        var fgLossVideoDelta: Int?
        if loseSession {
            await tickFor(fgSeconds / 2, phase: "FG")
            guard engine.invalidateSoftwareVideoSessionForTesting() else {
                print("FAIL: --lose-session needs the VT HEVC decoder on the SW path (HEVC source)"); engine.stop(); return 1
            }
            print("--- VT session invalidated in the foreground ---")
            await tickFor(1, phase: "FG-lost")
            let vfAfterLoss = vframes()
            await tickFor(fgSeconds / 2, phase: "FG-lost")
            fgLossVideoDelta = vframes() - vfAfterLoss
        } else { await tickFor(fgSeconds, phase: "FG") }
        let clockBeforeBg = engine.currentTime, vfBeforeBg = vframes(), fpBeforeBg = physFootprintBytes()

        print("--- background-audio-only (video dropped, pace on audio) ---")
        engine.setSoftwareBackgroundAudioOnlyForTesting(true)
        if loseSession { _ = engine.invalidateSoftwareVideoSessionForTesting() }
        await tickFor(bgSeconds, phase: "BG")
        let clockAfterBg = engine.currentTime, vfAfterBg = vframes(), fpAfterBg = physFootprintBytes()

        print("--- foreground again (video resumes) ---")
        engine.setSoftwareBackgroundAudioOnlyForTesting(false)
        await tickFor(fgSeconds, phase: "FG2")
        let vfAfterFg2 = vframes()
        engine.stop()

        let bgClockDelta = clockAfterBg - clockBeforeBg, bgVideoDelta = vfAfterBg - vfBeforeBg
        let fg2VideoDelta = vfAfterFg2 - vfAfterBg
        print("\n=== BACKGROUND AUDIO PROBE RESULT ===")
        printFmt("Background clock advance:    %.2fs over %.1fs wall (expect ~wall, audio alive)", bgClockDelta, bgSeconds)
        print("Background video frames:     +\(bgVideoDelta) (expect ~0, video dropped)")
        printFmt("Background footprint delta:  %+.1fMB (expect small, audio-paced not unbounded)", Double(fpAfterBg - fpBeforeBg) / 1_048_576)
        print("Foreground-2 video frames:   +\(fg2VideoDelta) (expect > 0, video resumed)")
        if let delta = fgLossVideoDelta { print("Video frames after FG loss:  +\(delta) (expect > 0, session rebuilt)") }
        print("=====================================")

        var ok = true
        if bgClockDelta < bgSeconds * 0.5 { print("FAIL: audio clock did not advance during background (\(fmt("%.2f", bgClockDelta))s)"); ok = false }
        if bgVideoDelta > 2 { print("WARN: video frames advanced during background (+\(bgVideoDelta))") }
        if fg2VideoDelta <= 0 {
            if loseSession { print("FAIL: video did not resume after foreground return on a lost session (AE#739)"); ok = false }
            else { print("WARN: video did not resume after foreground return (+\(fg2VideoDelta))") }
        }
        if let delta = fgLossVideoDelta, delta <= 0 { print("FAIL: video did not recover from a session lost in the foreground (AE#739)"); ok = false }
        if ok { print("OK: background-audio-only kept audio advancing while video was dropped, and video resumed on return."); return 0 }
        return 1
    }
}
#else
func runBackgroundAudio(url: URL, fgSeconds: Double, bgSeconds: Double, loseSession: Bool, liveSourcePlaced: Bool) -> Int32 {
    print("aetherctl bgaudio is a DEBUG-only harness. Rebuild in debug: swift build --product aetherctl")
    return 2
}
#endif

// MARK: - dualsubs & smbtest

func runDualSubs(path: String, primaryIndex: Int, secondaryIndex: Int, seekTo: Double?) -> Int32 {
    runMainActor {
        print("\n=== DUALSUBS (issue #47 dual subtitle channels) ===\n  file=\(path) primary=\(primaryIndex) secondary=\(secondaryIndex) seek=\(seekTo.map { String($0) } ?? "none")")
        guard let engine = makeEngine(failurePrefix: "VERDICT: dualsubs FAIL: engine init error") else { return 1 }
        defer { engine.stop() }
        do { try await engine.load(url: URL(fileURLWithPath: path)) } catch {
            print("VERDICT: dualsubs FAIL: load error: \(error.localizedDescription)"); return 1
        }
        guard await waitForPlaying(engine, timeout: 15.0) else {
            print("VERDICT: dualsubs FAIL: engine did not reach .playing within 15s (state=\(engine.state))"); return 1
        }
        printFmt("  loaded: state=%@ duration=%.1fs t=%.2fs", "\(engine.state)", engine.duration, engine.currentTime)
        engine.selectSubtitleTrack(index: primaryIndex); engine.selectSecondarySubtitleTrack(index: secondaryIndex)
        print("  waiting 8s for both side demuxers to emit cues...")
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        let p1 = engine.subtitleCues.count, s1 = engine.secondarySubtitleCues.count
        print("  after activation: primaryCues=\(p1) secondaryCues=\(s1)")
        if let seekTo {
            print("  seeking to \(seekTo)s..."); await engine.seek(to: seekTo)
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            print("  after seek to \(seekTo)s: primaryCues=\(engine.subtitleCues.count) secondaryCues=\(engine.secondarySubtitleCues.count)")
        }
        let ok = p1 > 0 && s1 > 0
        print("\nVERDICT: dualsubs \(ok ? "PASS" : "FAIL"): \(ok ? "both subtitle channels emitted cues independently" : "a channel emitted no cues (primary=\(p1) secondary=\(s1))")")
        return ok ? 0 : 1
    }
}

func runSMBTest(rawURL: String, reads randomReads: Int) -> Int32 {
    runMainActor {
        do {
            let u = try SMBURL.parse(rawURL), started = ProcessInfo.processInfo.systemUptime
            print("connecting to \(u.server.absoluteString) share=\(u.share) path=\(u.path) user=\(u.user.isEmpty ? "(guest/anonymous)" : u.user)")
            let connection = try await SMBConnection.connect(server: u.server, share: u.share, path: u.path, user: u.user, password: u.password)
            let reader = SMBIOReader(source: connection)
            let total = reader.seek(offset: 0, whence: 65536)
            print("connected: \(u.path) size=\(total) bytes")

            struct Probe { let offset: Int64, length: Int; var reference: [UInt8] }
            var rng = SystemRandomNumberGenerator(), probes: [Probe] = []
            if total > 0 {
                for _ in 0..<randomReads {
                    let off = Int64.random(in: 0..<max(1, total - 16), using: &rng), len = Int(min(16, total - off))
                    probes.append(Probe(offset: off, length: len, reference: [UInt8](repeating: 0, count: len)))
                }
            }
            let byOffset = probes.indices.sorted { probes[$0].offset < probes[$1].offset }
            var cursor = 0, buf = [UInt8](repeating: 0, count: 1 << 20), readBytes: Int64 = 0
            _ = reader.seek(offset: 0, whence: Int32(SEEK_SET))
            let seqStart = ProcessInfo.processInfo.systemUptime
            while true {
                let n = buf.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32(1 << 20)) }
                if n <= 0 { break }
                let chunkEnd = readBytes + Int64(n)
                while cursor < byOffset.count, probes[byOffset[cursor]].offset + Int64(probes[byOffset[cursor]].length) <= readBytes { cursor += 1 }
                for i in byOffset[cursor...] {
                    if probes[i].offset >= chunkEnd { break }
                    let lo = max(probes[i].offset, readBytes), hi = min(probes[i].offset + Int64(probes[i].length), chunkEnd)
                    if lo < hi { for pos in lo..<hi { probes[i].reference[Int(pos - probes[i].offset)] = buf[Int(pos - readBytes)] } }
                }
                readBytes = chunkEnd
            }
            let seqElapsed = ProcessInfo.processInfo.systemUptime - seqStart
            printFmt("sequential: %lld bytes in %.2fs = %.1f MiB/s", readBytes, seqElapsed, seqElapsed > 0 ? Double(readBytes) / 1_048_576.0 / seqElapsed : 0)
            guard readBytes == total else { print("FAIL: sequential read \(readBytes) != size \(total)"); return 1 }

            for probe in probes {
                for attempt in 1...2 {
                    _ = reader.seek(offset: probe.offset, whence: Int32(SEEK_SET))
                    var got = Data(), tmp = [UInt8](repeating: 0, count: probe.length)
                    while got.count < probe.length {
                        let n = tmp.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32(probe.length - got.count)) }
                        if n <= 0 { break }
                        got.append(contentsOf: tmp.prefix(Int(n)))
                    }
                    guard got.count == probe.length else { print("FAIL: random read \(attempt) at \(probe.offset) returned \(got.count) of \(probe.length) bytes"); return 1 }
                    guard [UInt8](got) == probe.reference else { print("FAIL: random read \(attempt) at \(probe.offset) differs from the sequential pass"); return 1 }
                }
            }
            print("random-seek: \(probes.count) offsets match the sequential pass")
            reader.close()
            printFmt("OK in %.2fs", ProcessInfo.processInfo.systemUptime - started)
            return 0
        } catch {
            FileHandle.standardError.write(Data("smbtest error: \(error)\n".utf8)); return 1
        }
    }
}
