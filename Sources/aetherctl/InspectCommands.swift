import AetherEngine
import Darwin
import Foundation

// MARK: - probe

func runProbe(
    url: URL, detecting: ProbeDetail = [], untaggedColor: UntaggedVideoColor = .standard,
    discTitleID: Int? = nil, discPlaylist: String? = nil
) -> Int32 {
    installPrintLogHandler()
    print(EngineLog.redacted(
        "aetherctl probe: \(url.absoluteString)"
        + (untaggedColor == .standard ? "" : " [--untagged-color \(untaggedColor)]")
        + (discTitleID.map { " [--title \($0)]" } ?? "")
        + (discPlaylist.map { " [--playlist \($0)]" } ?? "")
    ))
    if !detecting.isEmpty {
        let passes = [
            detecting.contains(.hdr10Plus) ? "hdr10plus (packet scan)" : nil,
            detecting.contains(.hdrVivid) ? "hdr-vivid (packet scan)" : nil,
            detecting.contains(.dolbyVisionEnhancementLayer) ? "dv-el (packet scan)" : nil,
            detecting.contains(.atmos) ? "atmos (bounded decode)" : nil,
        ].compactMap { $0 }
        print("detail passes: \(passes.joined(separator: ", "))")
    }
    print("")
    let probe: SourceProbe
    do {
        var options = LoadOptions(); options.untaggedVideoColor = untaggedColor
        probe = try AetherEngine.probe(url: url, options: options, detecting: detecting, discTitleID: discTitleID, discPlaylist: discPlaylist)
    } catch { print("ERROR: \(error)"); return 1 }

    let res = probe.videoWidth > 0 ? "\(probe.videoWidth)x\(probe.videoHeight)" : "n/a"
    let rate = probe.videoFrameRate.map { fmt("%.3f", $0) } ?? "n/a"
    print("Container:   \(probe.containerFormat ?? "(unknown)")\nDuration:    \(fmt("%.3f", probe.durationSeconds))s")
    print("Video:       codec=\(probe.videoCodecName ?? "(unknown)") resolution=\(res) fps=\(rate)\n  format:    \(probe.videoFormat)")
    if let f = probe.videoStreamFormat {
        print("  pixels:    \(f.pixelFormat ?? "-") depth=\(f.bitDepth.map { "\($0)-bit" } ?? "-") profile=\(f.profile ?? "-")")
        print("  colour:    primaries=\(f.colorPrimariesLabel ?? "-") transfer=\(f.transferLabel ?? "-") matrix=\(f.matrixLabel ?? "-") range=\(f.rangeLabel ?? "-")")
    }
    if probe.isDolbyVision {
        print("  HDR/DV:    Dolby Vision signaled\(probe.dvProfile.map { " profile=\($0)" } ?? "")\(probe.dvBLCompatID.map { " blCompatID=\($0)" } ?? "")")
    }
    if detecting.contains(.hdr10Plus) { print("  HDR10+:    \(probe.carriesHDR10PlusMetadata ? "ST 2094-40 metadata seen" : "not seen")") }
    if detecting.contains(.hdrVivid) { print("  HDR Vivid: \(probe.carriesHDRVividMetadata ? "CUVA metadata seen" : "not seen")") }
    if detecting.contains(.dolbyVisionEnhancementLayer) {
        print("  DV EL:     \(probe.dolbyVisionEnhancementLayer?.rawValue ?? (probe.dvProfile == 7 ? "no RPU seen" : "not Profile 7"))")
    }
    if !probe.discTitles.isEmpty {
        print("Disc titles:")
        for title in probe.discTitles {
            print("  [\(title.id)] \(title.name) \(fmt("%.1fs", title.durationSeconds)) chapters=\(title.chapterCount)"
                  + (title.playlist.map { " playlist=\($0)" } ?? "") + (title.titleSet.map { " titleSet=\($0)" } ?? "")
                  + (title.id == probe.selectedDiscTitleID ? " (probed)" : ""))
            for clip in title.clips {
                print("      clip \(clip.clipID) in=\(clip.inTicks) out=\(clip.outTicks) (\(fmt("%.3fs", clip.durationSeconds))) stc=\(clip.stcID) cc=\(clip.connectionCondition)")
            }
            for s in title.streams {
                print("      stream \(s.kind) pid=\(fmt("0x%04X", s.pid)) coding=\(fmt("0x%02X", s.codingType)) codec=\(s.codec ?? "-") lang=\(s.language ?? "-")")
            }
        }
        for ch in probe.discChapters { print("  chapter \(ch.id + 1) at \(fmt("%.3fs", ch.startSeconds))") }
    }
    print("")
    if probe.audioTracks.isEmpty { print("Audio:       (none)") } else {
        print("Audio tracks:")
        for t in probe.audioTracks {
            let kind = (t.isVisualImpaired ? " (audio description)" : "") + (t.isCommentary ? " (commentary)" : "")
            print("  [\(t.id)] codec=\(t.codec) channels=\(t.channels) lang=\(t.language ?? "und")\(t.isAtmos ? " [Atmos]" : "")\(t.isDefault ? " (default)" : "")\(kind)")
            print("       rate=\(t.sampleRate) Hz bits=\(t.bitsPerSample) fmt=\(t.sampleFormat ?? "-") layout=\(t.channelLayout ?? "-") profile=\(t.profile ?? "-")\(t.trueHDAtmos.map { " truehd-atmos=\($0)" } ?? "")")
            print("       title=\(t.name)")
        }
    }
    print("")
    if probe.subtitleTracks.isEmpty { print("Subtitles:   (none)") } else {
        print("Subtitle tracks:")
        for t in probe.subtitleTracks {
            print("  [\(t.id)] codec=\(t.codec) lang=\(t.language ?? "und")\(t.isDefault ? " (default)" : "")\n       title=\(t.name)")
        }
    }
    let meta = probe.metadata
    print("\nMetadata:\n  title:    \(meta.title ?? "(nil)")\n  artist:   \(meta.artist ?? "(nil)")\n  album:    \(meta.album ?? "(nil)")\n  artwork:  \(meta.artworkData.map { "\($0.count) bytes" } ?? "0 bytes (none)")")
    return 0
}

// MARK: - pktdump & disc-inspect

func runPktDump(url: URL, at seconds: Double, count: Int, profileName: String) -> Int32 {
    installPrintLogHandler()
    print(EngineLog.redacted("aetherctl pktdump: \(url.absoluteString)\n  profile=\(profileName) at=\(seconds)s count=\(count)\n"))
    do { print(try PacketTimingProbe.run(url: url, seekSeconds: seconds, packetCount: count, profileName: profileName)); return 0 }
    catch { print("ERROR: \(error)"); return 1 }
}

func runDiscInspect(url: URL, dump: Bool = false) -> Int32 {
    installPrintLogHandler()
    print(EngineLog.redacted("aetherctl disc-inspect: \(url.absoluteString)\n"))
    let d = AetherEngine.inspectDisc(url: url, verbose: dump)
    func bytesLabel(_ b: Int64) -> String { b > 0 ? fmt("%lld bytes (%.2f GB)", b, Double(b) / 1_073_741_824.0) : "0" }
    func hms(_ s: Double) -> String { let t = Int(s.rounded()); return fmt("%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60) }

    print("Verdict:     \(d.kind.rawValue)\nSignatures:  ISO9660=\(d.iso9660Signature)  UDF-anchor=\(d.udfAnchor)")
    if let err = d.udfParseError { print("UDF error:   \(err)") }
    print("")
    if !d.dvdVOBFiles.isEmpty {
        print("VIDEO_TS:    \(d.dvdVOBFiles.count) entries")
        for name in d.dvdVOBFiles.prefix(40) { print("  \(name)") }
        print("")
    }
    if d.udfAnchor {
        print("UDF root:    \(d.rootEntries.isEmpty ? "(empty / unreadable)" : "")")
        for e in d.rootEntries.prefix(40) { print("  \(e)") }
        print("BDMV:        \(d.bdmvPresent ? "present" : "MISSING")\n")
        if d.bdmvPresent {
            print("PLAYLIST:    \(d.playlistFiles.count) entries, \(d.parsedPlaylists.count) parsed")
            for pl in d.parsedPlaylists.prefix(40) { printFmt("  %@  clips=%d  dur=%.1fs", pl.name, pl.clipCount, pl.durationSeconds) }
            if !d.selectedTitleClipIDs.isEmpty { print("Main title:  clips=\(d.selectedTitleClipIDs)") }
            print("STREAM:      \(d.streamFiles.count) entries")
            for name in d.streamFiles.prefix(40) { print("  \(name)") }
            print("m2ts extents resolved: \(d.resolvedM2TSExtentCount)  total=\(bytesLabel(d.resolvedM2TSBytes))")
            if d.cutPlayItems > 0 { print("play items cut to in..out: \(d.cutPlayItems)  played=\(bytesLabel(d.playedM2TSBytes))") }
            print("")
        }
    }
    print("DiscReader.wrap: \(d.wrapRecognized ? "RECOGNIZED (format hint: \(d.wrapFormatHint ?? "?"))" : "nil (NOT recognized -> falls back to raw FFmpeg open)")")
    if !d.titles.isEmpty {
        print("\nTitles:      \(d.titles.count) (selected: \(d.selectedTitleIndex))")
        for t in d.titles {
            print("  [\(t.id)] dur=\(t.durationSeconds > 0 ? hms(t.durationSeconds) : "unknown")  chapters=\(t.chapterStartsSeconds.count)")
            if !t.chapterStartsSeconds.isEmpty {
                print("        @ \(t.chapterStartsSeconds.prefix(40).map(hms).joined(separator: ", "))\(t.chapterStartsSeconds.count > 40 ? ", ..." : "")")
            }
            if !t.streamLanguages.isEmpty {
                let shown = t.streamLanguages.sorted { $0.key < $1.key }.map { fmt("0x%04X=%@", $0.key, $0.value) }.joined(separator: ", ")
                print("        languages: \(shown)")
            }
        }
    }
    return d.wrapRecognized ? 0 : 1
}

// MARK: - serve / validate / segverify

struct ServeConfig: Sendable {
    var url: URL
    var dvModeAvailable = true, forceDVWithoutDisplay = false, dolbyVisionHandling: DolbyVisionHandling = .automatic
    var nativeSubsIndex: Int? = nil, startPosition: Double? = nil, audioDelayMs = 0, iFrames = false
    var objectAudioRendering: ObjectAudioRendering = .off, audioStreamIndex: Int32? = nil
    var stereo: StereoPresentation? = nil, untaggedColor: UntaggedVideoColor = .standard
}

private func dvFlagSuffix(_ dvAvailable: Bool, _ forceDV: Bool, _ handling: DolbyVisionHandling) -> String {
    (dvAvailable ? "" : " [--no-dv]") + (forceDV ? " [--force-dv]" : "") + (handling == .baseLayerOnly ? " [--dv-base-layer]" : "")
}

func runServe(_ cfg: ServeConfig) -> Never {
    installTimestampedLogHandler()
    var suffix = dvFlagSuffix(cfg.dvModeAvailable, cfg.forceDVWithoutDisplay, cfg.dolbyVisionHandling)
    if let idx = cfg.nativeSubsIndex { suffix += " [--native-subs \(idx)]" }
    if let pos = cfg.startPosition { suffix += " [--start-position \(pos)]" }
    if cfg.audioDelayMs != 0 { suffix += " [--audio-delay \(cfg.audioDelayMs)]" }
    if cfg.iFrames { suffix += " [--iframes]" }
    switch cfg.objectAudioRendering {
    case .apac(let l): suffix += " [--atmos-bed \(l.rawValue)]"
    case .lpcm(let l): suffix += " [--atmos-bed \(l.rawValue) --bed-format lpcm]"
    case .render(let l): suffix += " [--atmos-bed \(l.rawValue) --bed-format auto]"
    case .off: break
    }
    if let idx = cfg.audioStreamIndex { suffix += " [--audio-index \(idx)]" }
    if let s = cfg.stereo { suffix += " [--stereo \(s)]" }
    if cfg.untaggedColor != .standard { suffix += " [--untagged-color \(cfg.untaggedColor)]" }
    print(EngineLog.redacted("aetherctl serve: \(cfg.url.absoluteString)\(suffix)\n"))

    let engine = HLSVideoEngine(
        url: cfg.url, dvModeAvailable: cfg.dvModeAvailable, forceDolbyVisionOnNonDVDisplay: cfg.forceDVWithoutDisplay,
        dolbyVisionHandling: cfg.dolbyVisionHandling, dolbyVisionRPUProfile: DolbyVisionRecordAudit.rpuCorrection(url: cfg.url),
        audioSourceStreamIndexOverride: cfg.audioStreamIndex, objectAudioRendering: cfg.objectAudioRendering,
        stereoPresentation: cfg.stereo ?? .automatic, stereoOnAnySystem: cfg.stereo != nil, untaggedVideoColor: cfg.untaggedColor
    )
    engine.initialStartSeconds = cfg.startPosition
    engine.audioDelaySeconds = Double(cfg.audioDelayMs) / 1000.0
    if cfg.nativeSubsIndex != nil { engine.requestNativeSubtitleTrack() }
    if cfg.iFrames { engine.requestIFramePlaylist() }

    let playbackURL: URL
    do { playbackURL = try engine.start() } catch { print("ERROR: \(error)"); exit(1) }
    if cfg.nativeSubsIndex != nil {
        let languages = engine.attachAllNativeSubtitleStores()
        print("[native-subs] \(languages.count) WebVTT SUBTITLES rendition(s) declared in the master, cue stores attached\n[native-subs] languages: \(languages.map { $0 ?? "und" })\n[native-subs] use a full AetherEngine session to feed cues via the native multi-decode reader")
    }
    print("\n=== PLAYBACK URL ===\n\(playbackURL.absoluteString)\n====================\n\nEngine is parked. Hit Ctrl-C to tear down.\n")
    parkUntilSIGINT { print("\naetherctl: SIGINT, stopping engine"); engine.stop() }
}

private func makeBasicHLSEngine(url: URL, dvModeAvailable: Bool, forceDVWithoutDisplay: Bool, dolbyVisionHandling: DolbyVisionHandling) -> HLSVideoEngine {
    HLSVideoEngine(url: url, dvModeAvailable: dvModeAvailable, forceDolbyVisionOnNonDVDisplay: forceDVWithoutDisplay,
                   dolbyVisionHandling: dolbyVisionHandling, dolbyVisionRPUProfile: DolbyVisionRecordAudit.rpuCorrection(url: url))
}

func runValidate(url: URL, dvModeAvailable: Bool, forceDVWithoutDisplay: Bool = false, dolbyVisionHandling: DolbyVisionHandling = .automatic) -> Int32 {
    installTimestampedLogHandler()
    print(EngineLog.redacted("aetherctl validate: \(url.absoluteString)\(dvFlagSuffix(dvModeAvailable, forceDVWithoutDisplay, dolbyVisionHandling))\n"))
    let engine = makeBasicHLSEngine(url: url, dvModeAvailable: dvModeAvailable, forceDVWithoutDisplay: forceDVWithoutDisplay, dolbyVisionHandling: dolbyVisionHandling)
    let playbackURL: URL
    do { playbackURL = try engine.start() } catch { print("ERROR: \(error)"); return 1 }
    defer { engine.stop() }
    print("\n=== PLAYBACK URL ===\n\(playbackURL.absoluteString)\n====================\n\nRunning mediastreamvalidator...\n")
    switch runSubprocess(executable: "/usr/bin/xcrun", arguments: ["mediastreamvalidator", playbackURL.absoluteString]) {
    case .failure(let error):
        print("ERROR: failed to launch xcrun mediastreamvalidator: \(error)\nHint: install Xcode + run `xcode-select --install`.")
        return 1
    case .success(let res):
        if let text = String(data: res.output, encoding: .utf8), !text.isEmpty { print(text) }
        print("\nmediastreamvalidator exit code: \(res.status)")
        return res.status
    }
}

func runSegVerify(
    url: URL, from: Int, count: Int, dvModeAvailable: Bool, forceDVWithoutDisplay: Bool = false,
    dolbyVisionHandling: DolbyVisionHandling = .automatic, dumpDir: String? = nil
) -> Int32 {
    setvbuf(stdout, nil, _IONBF, 0)
    print(EngineLog.redacted("segverify: starting engine for \(url.absoluteString)"))
    let engine = makeBasicHLSEngine(url: url, dvModeAvailable: dvModeAvailable, forceDVWithoutDisplay: forceDVWithoutDisplay, dolbyVisionHandling: dolbyVisionHandling)
    let playbackURL: URL
    do { playbackURL = try engine.start() } catch { print("ERROR: engine.start failed: \(error)"); return 1 }
    print("segverify: engine started, playlist=\(playbackURL.absoluteString)")
    defer { engine.stop() }

    guard var comps = URLComponents(url: playbackURL.deletingLastPathComponent(), resolvingAgainstBaseURL: false) else { print("ERROR: cannot parse playback URL \(playbackURL)"); return 1 }
    comps.query = nil
    guard let base = comps.url else { print("ERROR: cannot derive loopback base from \(playbackURL)"); return 1 }
    let initData: Data
    do { initData = try Data(contentsOf: base.appendingPathComponent("init.mp4")) } catch { print("ERROR: fetch init.mp4 failed: \(error)"); return 1 }
    print("init.mp4: \(initData.count) B  (loopback \(base.absoluteString))")

    let last = from + count; var independent = 0, tested = 0
    for n in 0..<last {
        let segData: Data
        do { segData = try Data(contentsOf: base.appendingPathComponent("seg\(n).mp4")) } catch {
            print("seg\(n): FETCH FAILED \(error)"); if n >= from { tested += 1 }; continue
        }
        guard n >= from else { continue }
        tested += 1; var blob = initData; blob.append(segData)
        if let dumpDir { let p = "\(dumpDir)/segverify_seg\(n).mp4"; try? blob.write(to: URL(fileURLWithPath: p)); print("seg\(n): dumped \(blob.count) B -> \(p)") }
        do {
            let r = try AetherEngine.swDecodeProbe(data: blob, formatHint: "mp4", maxPackets: 400), ok = r.framesDecoded > 0
            if ok { independent += 1 }
            print("seg\(n): \(segData.count) B  fed=\(r.packetsFedToDecoder) decoded=\(r.framesDecoded)  -> \(ok ? "INDEPENDENT" : "NOT-INDEPENDENT")\(r.openSucceeded ? "" : "  (decoder open failed: \(r.openError ?? "?"))")")
        } catch { print("seg\(n): PROBE ERROR \(error)") }
    }
    print("---\nsegverify: \(independent)/\(tested) segments independently decodable  [\(from)..<\(last)]")
    return tested == 0 ? 1 : (independent == tested ? 0 : 2)
}
