// aetherctl: standalone reproduction harness for AetherEngine on macOS (docs/cli.md).

@_spi(Diagnostics) import AetherEngine
import Darwin
import Foundation

setbuf(stdout, nil)

func printUsage() {
    print("""
    aetherctl: standalone AetherEngine repro harness (full reference: docs/cli.md)
    Subcommands:
      probe | serve | validate | segverify | play | swdecode | bench | extract | scrubpreview
      audio | audiotap | bgaudio | customio | live | dvr | dualsubs | hlsfixture | hlslive
      seektest | pktdump | disc-inspect | smbtest
      dovitest | dvsurvey | eltype | feltest | dmpass | elsurvey | elframe | felcurves | felcheck
      aetherctl <url>   (alias for `serve`)
    """)
}

private func applyThrottleIfSet(_ kbps: Int?, detail: String = " (slow-CDN simulation)") {
    guard let kbps else { return }
    AetherEngine.setSourceThrottleKbpsForTesting(kbps)
    print("[aetherctl] source throttle: \(kbps) kbit/s\(detail)")
}

private func parseReloadApplying(_ specs: [String]) -> [LoadOptionChange] {
    func enumVal<T: RawRepresentable & CaseIterable>(_ key: String, _ raw: String, _: T.Type) -> T where T.RawValue == String {
        guard let v = T(rawValue: raw) else { cliFail("ERROR: --reload-applying \(key) takes \(T.allCases.map(\.rawValue).joined(separator: "|")), got '\(raw)'") }
        return v
    }
    return specs.map { spec -> LoadOptionChange in
        guard let eq = spec.firstIndex(of: "=") else { cliFail("ERROR: --reload-applying expects <key>=<value>, got '\(spec)'") }
        let key = String(spec[..<eq]).trimmingCharacters(in: .whitespaces)
        let value = String(spec[spec.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        func boolVal() -> Bool {
            guard let b = Bool(value) else { cliFail("ERROR: --reload-applying \(key) takes true|false, got '\(value)'") }
            return b
        }
        if key.hasPrefix("header.") { return .header(name: String(key.dropFirst("header.".count)), value: value) }
        switch key {
        case "audio-bridge": return .audioBridgeMode(enumVal(key, value, AudioBridgeMode.self))
        case "preferred-audio": return .preferredAudioLanguages(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        case "decode-path": return .decodePath(enumVal(key, value, DecodePath.self))
        case "untagged-color": return .untaggedVideoColor(parseUntaggedColor(value, flagName: "--reload-applying untagged-color"))
        case "dolby-vision": return .dolbyVisionHandling(enumVal(key, value, DolbyVisionHandling.self))
        case "prefer-dual-layer-dv", "fel-mode": return .preferDualLayerDolbyVision(boolVal())
        case "is-live": return .isLive(boolVal())
        case "autoplay": return .autoplay(boolVal())
        default: cliFail("ERROR: --reload-applying key '\(key)' is not one of header.<Name>, audio-bridge, preferred-audio, decode-path, dolby-vision, prefer-dual-layer-dv, fel-mode, is-live, autoplay")
        }
    }
}

private func parseDecryptionKeys(_ specs: [String]) -> ClearKeyDecryption? {
    var defaultKey: Data? = nil, keysByKeyID: [Data: Data] = [:]
    for spec in specs {
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(hexData)
        switch (parts.count, parts.first ?? nil, parts.last ?? nil) {
        case (1, let key?, _): defaultKey = key
        case (2, let keyID?, let key?): keysByKeyID[keyID] = key
        default: cliFail("ERROR: --decryption-key expects KEY or KID:KEY in hex")
        }
    }
    if defaultKey == nil, keysByKeyID.isEmpty { return nil }
    guard let keys = ClearKeyDecryption(defaultKey: defaultKey, keysByKeyID: keysByKeyID) else {
        cliFail("ERROR: --decryption-key: every key and key ID is 16 bytes (32 hex digits)")
    }
    return keys
}

#if DualLayerDolbyVision
private nonisolated func startCycleELThread(period: Double) {
    Thread {
        var on = true
        func announce() {
            let name = on ? "FEL (full)" : "MEL (no residual)"
            print("[aetherctl] cycle-el: \(name)")
            DispatchQueue.main.async { NotificationCenter.default.post(name: Notification.Name("aetherctl.elmode"), object: name) }
        }
        announce()
        while true { Thread.sleep(forTimeInterval: period); on.toggle(); AetherEngine.felResidualEnabled = on; announce() }
    }.start()
}
#endif

@MainActor
private func dispatchPlay(_ cli: inout CLIArgs) -> Int32 {
    var cfg = PlayConfig(url: URL(fileURLWithPath: "/"))
    cfg.seconds = cli.double("--seconds", in: 0...maxRunSeconds) ?? 30.0
    cfg.options.isLive = cli.flag("--live"); cfg.options.nativeRemoteHLS = cli.flag("--native-hls")
    cfg.options.nativeRemoteHLSReadinessBudgetSeconds = cli.double("--readiness-budget", in: 0...maxRunSeconds)
    let trustAnyCert = cli.flag("--trust-any-certificate"), socks5Proxy = cli.string("--socks5")
    cfg.liveIngest = cli.flag("--live-ingest")
    let standardJoin = cli.flag("--standard-join"); _ = cli.flag("--fast-zap")
    cfg.options.liveJoinProfile = standardJoin ? .standard : .fastZap
    let startNow = cli.flag("--live-start-immediately"), noStartNow = cli.flag("--no-live-start-immediately")
    cfg.options.liveJoinStartsImmediately = startNow ? true : !noStartNow
    cfg.options.liveEdgeCushionSeconds = cli.double("--live-cushion")
    cfg.options.liveRebufferResumeSeconds = cli.double("--live-rebuffer-resume")
    cfg.options.liveJoinsAtPlaylistStart = cli.flag("--live-join-at-start")
    cfg.options.liveSourcePlacesStart = cli.flag("--live-source-placed")
    cfg.options.startsWithFirstAudioTrack = cli.flag("--first-audio")
    cfg.options.dvrWindowSeconds = cli.double("--dvr-window")
    cfg.subsPick = cli.string("--subs")
    cfg.hostCalls = cli.string("--host-calls").map { $0.split(separator: ",").map(String.init) } ?? []
    cfg.audioStats = cli.flag("--audio-stats"); cfg.liveReopenParameter = cli.string("--live-reopen-param")
    cfg.seekEvery = cli.double("--seek-every")
    cfg.seekPattern = cli.string("--seek-pattern").map { $0.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } } ?? []
    cfg.seekCount = cli.int("--seek-count"); cfg.seekAfter = cli.int("--seek-after"); cfg.mallocCensus = cli.flag("--malloc-census")
    cfg.options.preferredDecodePath = cli.flag("--sw") ? .software : .automatic
    cfg.options.softwarePathHardwareDecode = cli.flag("--sw-hardware")
    cfg.options.escalatesToSoftwarePath = !cli.flag("--no-sw-escalation")
    cfg.options.panelPresentsDolbyVision = cli.flag("--assert-dv")

    let dvBaseP7 = cli.flag("--dv-base-layer-p7"), dvBase = cli.flag("--dv-base-layer")
    if dvBase && dvBaseP7 { cliFail("ERROR: --dv-base-layer and --dv-base-layer-p7 exclude each other") }
    cfg.options.dolbyVisionHandling = dvBase ? .baseLayerOnly : (dvBaseP7 ? .baseLayerOnlyForProfile7 : .automatic)
    cfg.record = cli.string("--record").map { URL(fileURLWithPath: $0) }
    let playFel = cli.flag("--fel")
    cfg.options.preferDualLayerDolbyVision = playFel
    cfg.options.dualLayerRoute = cli.flag("--fel-output") ? .avPlayerOutput : .softwareHost
    let lineArt = cli.flag("--line-art"), balanced = cli.flag("--gen45-balanced")
    if lineArt && balanced { cliFail("ERROR: --line-art and --gen45-balanced cannot be used together") }
    cfg.options.upscalesLowResolutionVideo = cli.flag("--upscale") || lineArt || balanced
    cfg.options.upscaleScaler = balanced ? .gen45Balanced : (lineArt ? .lineArt : .automatic)
    cfg.options.upscalesFullHDVideo = cli.flag("--upscale-fullhd")
    if let spec = cli.string("--ewa-lanczos") {
        guard let s = EWALanczosSettings(aetherctlSpec: spec) else { cliFail("ERROR: --ewa-lanczos invalid spec '\(spec)'") }
        cfg.options.ewaLanczos = s
    }
    if let spec = cli.string("--tone-map") {
        guard let nits = Double(spec), nits.isFinite, nits > 0 else { cliFail("ERROR: --tone-map takes a target peak in nit above 0, got '\(spec)'") }
        cfg.options.videoProcessing = VideoProcessingOptions(targetPeakNits: nits)
    }
    let surface = cli.flag("--surface"), window = cli.flag("--window")
    cfg.attachSurface = surface || window
    if let spec = cli.string("--cycle-el") {
        guard let period = Double(spec), period.isFinite, period >= 0.1 else { cliFail("ERROR: --cycle-el takes a period of at least 0.1 seconds, got '\(spec)'") }
        #if !DualLayerDolbyVision
        _ = period; cliFail("ERROR: --cycle-el needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
        #else
        if !playFel { print("[aetherctl] note: --cycle-el only changes a session on the dual-layer route; add --fel") }
        startCycleELThread(period: period)
        #endif
    }
    if let spec = cli.string("--dv-pin") {
        #if !DualLayerDolbyVision
        _ = spec; cliFail("ERROR: --dv-pin needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
        #elseif DEBUG
        guard AetherEngine.armDolbyVisionPinTest(spec) else { cliFail("ERROR: --dv-pin '\(spec)' carries no capture rule") }
        #else
        _ = spec; cliFail("ERROR: --dv-pin needs a DEBUG build of aetherctl")
        #endif
    }

    cfg.options.deinterlaceFieldRate = cli.rawValue("--deinterlace-field-rate", choices: "field|frame", as: DeinterlaceFieldRate.self) ?? .field
    cfg.options.deinterlaceDecomb = cli.flag("--deinterlace-decomb")
    cfg.options.inverseTelecine = cli.rawValue("--inverse-telecine", choices: "auto|off|force", as: InverseTelecineMode.self) ?? .auto
    if cli.flag("--drop-audio") { AetherEngine.setForceAudioPipelineFailureForTesting(true); print("[aetherctl] TEST-ONLY: audio pipeline forced to fail (AE#462 video-only drop)") }
    cfg.censusThresholdMB = cli.int("--census-threshold-mb"); cfg.censusHz = cli.double("--census-hz")
    let throttleKbps = cli.int("--throttle-kbps"); cfg.startPosition = cli.double("--start-position")
    cfg.options.sequentialOrigin = cli.flag("--sequential-origin")
    cfg.options.maxConcurrentSourceRequests = cli.int("--max-concurrent-requests")
    cfg.options.trailingIndexPrefetchBytes = cli.int("--trailing-index-bytes")
    cfg.options.heldSourceConnection = cli.flag("--held-connection")
    if cli.flag("--progressive-segments") { print("NOTE: --progressive-segments is the default now; --no-progressive-segments is the other arm") }
    cfg.options.progressiveSegmentDelivery = !cli.flag("--no-progressive-segments")
    cfg.options.forwardBufferSegments = cli.int("--forward-buffer-segments")
    cfg.options.sessionCacheByteBudget = cli.int("--session-cache-mb").map { $0 << 20 }
    cfg.options.objectAudioRendering = objectAudioRendering(cli.string("--atmos-bed"), format: cli.string("--bed-format"))
    cfg.options.rendersDTSXObjectAudio = !cli.flag("--no-dtsx-objects")
    cfg.options.declaredDurationSeconds = cli.double("--declared-duration")

    cfg.frameTimes = cli.flag("--frame-times"); cfg.presentTimes = cli.flag("--present-times")
    cfg.servedURL = cli.flag("--served-url"); cfg.pictureProbe = cli.flag("--picture-probe")
    cfg.options.nativeVideoFrameDiagnostics = cli.flag("--native-video-frame-diagnostics")
    cfg.options.nativeVideoFrameRecovery = cli.flag("--native-video-frame-recovery")
    cfg.pictureOrigin = cli.double("--picture-origin") ?? 0
    cfg.options.externalSubtitles = (cli.string("--sidecar") ?? "").split(separator: ",").map { entry -> ExternalSubtitleTrack in
        let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
        let (lang, path): (String?, String) = parts.count == 2 ? (parts[0], parts[1]) : (nil, parts[0]); let u = parseSourceURL(path)
        return ExternalSubtitleTrack(url: u, name: lang.map { $0.uppercased() } ?? u.deletingPathExtension().lastPathComponent, language: lang)
    }
    func parseTimed<T: Sendable>(_ spec: String, defaultMs: Int, err: String, parse: (String) -> T?) -> TimedRequest<T> {
        let (h, ms) = parseTimedSpec(spec, defaultMs: defaultMs)
        guard let v = parse(h) else { cliFail("ERROR: \(err), got '\(spec)'") }
        return TimedRequest(value: v, delayMilliseconds: ms)
    }
    cfg.audioSwitch = cli.string("--switch-audio").map { parseTimed($0, defaultMs: 20, err: "--switch-audio takes <index>[@ms]") { Int($0) } }
    cfg.options.teletextPage = cli.int("--teletext-page")
    cfg.subtitleReach = SubtitleReachRequest(offset: cli.double("--subtitle-offset-reach", in: 0...600),
                                             delay: cli.double("--subtitle-delay-reach", in: 0...600),
                                             advance: cli.double("--subtitle-advance-reach", in: 0...600))
    cfg.teletextSwitch = cli.string("--switch-teletext-page").map {
        parseTimed($0, defaultMs: 20_000, err: "--switch-teletext-page takes <page|auto>[@ms]") { s -> Int?? in
            s.lowercased() == "auto" ? .some(nil) : Int(s).map(Optional.some)
        }
    }
    cfg.options.audioDelaySeconds = Double(cli.int("--audio-delay") ?? 0) / 1000.0
    cfg.audioDelaySwitches = cli.allStrings("--switch-audio-delay").map { parseTimed($0, defaultMs: 20_000, err: "--switch-audio-delay takes <ms>[@ms]") { Int($0) } }
    if let spec = cli.string("--audio-shaping") {
        guard let s = parseAudioShapingSpec(spec) else { cliFail("ERROR: --audio-shaping invalid spec '\(spec)'") }
        cfg.options.audioShaping = s
    }
    cfg.audioShapingSwitches = cli.allStrings("--switch-audio-shaping").map { parseTimed($0, defaultMs: 20_000, err: "--switch-audio-shaping takes <spec>[@ms]") { parseAudioShapingSpec($0) } }
    cfg.options.autoplay = !cli.flag("--paused"); cfg.options.timelineOrigin = cli.double("--timeline-origin")
    cfg.options.preserveASSMarkup = cli.flag("--preserve-ass-markup"); cfg.options.skipsContainerAttachments = cli.flag("--skip-attachments")
    cfg.options.probesize = cli.int("--probesize").map(Int64.init); cfg.options.maxAnalyzeDuration = cli.int("--max-analyze-duration").map(Int64.init)
    cfg.options.readsContainerAttachmentsAtOpen = cli.flag("--attachments-at-open")
    cfg.options.readsContainerAttachmentsAtFirstFrame = cli.flag("--attachments-at-first-frame")
    cfg.options.serveIFramePlaylist = cli.flag("--iframes"); cfg.options.recognizesBitmapSubtitleText = cli.flag("--bitmap-text")

    let changes = parseReloadApplying(cli.allStrings("--reload-applying")), corrDelay = cli.int("--reload-applying-at") ?? 20_000
    cfg.optionCorrection = changes.isEmpty ? nil : TimedRequest(value: changes, delayMilliseconds: corrDelay)
    for spec in cli.allStrings("--header") { let h = parseHeaderSpec(spec, flagName: "--header"); cfg.options.httpHeaders[h.name] = h.value }
    cfg.options.decryption = parseDecryptionKeys(cli.allStrings("--decryption-key"))
    let prewarmRequested = cli.flag("--prewarm"), prewarmBytes = cli.int("--prewarm-bytes")

    cfg.url = cli.requireURL(subcommand: "play")
    applyThrottleIfSet(throttleKbps)
    if trustAnyCert { EngineTLS.serverTrustEvaluator = { _ in true }; print("[aetherctl] AE#495: accepting any server certificate for this run") }
    if let proxy = socks5Proxy {
        guard let c = socks5ProxyConfiguration(proxy) else { cliFail("ERROR: --socks5 takes HOST:PORT, got \(proxy)") }
        EngineNetwork.proxyConfigurations = [c]; print("[aetherctl] AE#1196: every engine request goes through the SOCKS5 proxy at \(proxy)")
    }
    if prewarmRequested || prewarmBytes != nil {
        let target = cfg.url, headers = cfg.options.httpHeaders, budget = prewarmBytes ?? AetherEngine.defaultPrewarmByteBudget, started = Date()
        let report = runBlocking { await AetherEngine.prewarm(url: target, httpHeaders: headers, byteBudget: budget) }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if let declined = report.declined { print("[aetherctl] prewarm declined after \(ms)ms: \(declined)") }
        else { print("[aetherctl] prewarm retained \(report.retainedBytes)B of \(report.contentLength.map(String.init) ?? "?")B in \(ms)ms") }
    }
    return runPlay(cfg)
}

private func dispatchLive(_ cli: inout CLIArgs) -> Int32 {
    var cfg = LiveConfig()
    cfg.seconds = cli.double("--seconds", in: 0...maxRunSeconds) ?? 20.0
    cfg.dvrWindow = cli.double("--dvr-window"); cfg.seed = cli.string("--seed")
    cfg.serveOnly = cli.flag("--serve-only"); cfg.measureRSS = cli.flag("--measure-rss")
    cfg.reportCacheBytes = cli.flag("--report-cache-bytes"); cfg.rewindTest = cli.flag("--rewind-test")
    cfg.reloadTest = cli.flag("--reload-test"); cfg.forceSoftware = cli.flag("--sw")
    cfg.dropAfter = cli.double("--drop-after"); cfg.discontinuityAt = cli.double("--discontinuity-at")
    let realtime = cli.flag("--realtime"), standardJoin = cli.flag("--standard-join"); _ = cli.flag("--fast-zap")
    cfg.fastZap = !standardJoin
    cfg.liveCushion = cli.double("--live-cushion"); cfg.startupGrace = cli.double("--startup-grace")
    cfg.singleSegmentMinimum = cli.double("--single-segment-min"); cfg.pacingPreroll = cli.double("--preroll")
    cfg.pacingRate = cli.double("--realtime-rate"); cfg.originLead = cli.double("--origin-lead")
    cfg.realtime = realtime || cfg.pacingRate != nil
    if cli.flag("--gen-highbitrate-seed") { return ensureHighBitrateSeed(path: cfg.seed ?? "Fixtures/user/highbitrate-1080p.ts") ? 0 : 1 }
    cfg.freezeAfter = cli.double("--freeze-after"); cfg.rewindBeforeFreeze = cli.double("--rewind-before-freeze")
    cfg.unfreezeAfter = cli.double("--unfreeze-after"); cfg.forceRecoveryReloadAt = cli.double("--force-recovery-reload-at")
    cfg.rewindHold = cli.double("--rewind-hold"); cfg.blockingReload = cli.flag("--no-blocking-reload") ? false : nil
    cfg.liveOnly = cli.flag("--live-only"); cfg.forceMaster = cli.flag("--force-master")
    cfg.startPosition = cli.double("--start-position"); _ = cli.flag("--sliding")
    cli.rejectStrayFlags(subcommand: "live")
    return runLive(cfg)
}

private func dispatchMediaCommand(_ first: String, _ cli: inout CLIArgs) -> Int32 {
    let noDV = cli.flag("--no-dv"), forceDV = cli.flag("--force-dv")
    let dvHandling: DolbyVisionHandling = cli.flag("--dv-base-layer") ? .baseLayerOnly : .automatic
    let framesOverride = cli.int("--frames"), atSeconds = cli.double("--at") ?? 60.0
    let extractLoops = cli.int("--loops") ?? 1, extractWidth = cli.int("--width") ?? 320
    let previewMode = cli.flag("--preview"), snapshotMode = cli.flag("--snapshot")
    var probeDetail: ProbeDetail = []
    if cli.flag("--detect-hdr10plus") { probeDetail.insert(.hdr10Plus) }
    if cli.flag("--detect-hdr-vivid") { probeDetail.insert(.hdrVivid) }
    if cli.flag("--detect-dv-el") { probeDetail.insert(.dolbyVisionEnhancementLayer) }
    if cli.flag("--detect-atmos") { probeDetail.insert(.atmos) }

    let inMemory = cli.flag("--memory"), forwardOnly = cli.flag("--forward-only"), customAudioIndex = cli.int("--audio-index").map(Int32.init)
    let probeTitleID = cli.int("--title"); if probeTitleID != nil, first != "probe" { cliFail("ERROR: --title applies to probe only") }
    let probePlaylist = cli.string("--playlist"); if probePlaylist != nil, first != "probe" { cliFail("ERROR: --playlist applies to probe only") }
    let untaggedColor = parseUntaggedColor(cli.string("--untagged-color"))
    let serveStereo: StereoPresentation? = cli.string("--stereo").map { spec -> StereoPresentation in
        switch spec { case "mono": return .mono; case "sbs": return .sideBySide; case "ou": return .overUnder; default: return .automatic }
    }

    let audioOnlyFlag = cli.flag("--audio-only"), customLive = cli.flag("--live")
    var spool = LiveSpoolConfig(path: "")
    spool.rateKbps = cli.int("--rate-kbps") ?? 8000; spool.dvrWindow = cli.double("--dvr-window")
    spool.reportsSize = cli.flag("--report-size"); spool.wraps = !cli.flag("--no-wrap")
    spool.vodDeclaredSeconds = cli.double("--vod-sequential"); spool.seekDuringLoad = cli.double("--seek-during-load")
    spool.playDuringLoad = cli.flag("--play-during-load"); spool.mallocCensus = cli.flag("--malloc-census")
    spool.foundationReader = cli.flag("--foundation-reader"); spool.reloadAt = cli.double("--reload-at")
    spool.cancelLatches = cli.flag("--cancel-latches")
    spool.axis = cli.rawValue("--reader-axis", choices: "absolute|join|mismatched", as: ReaderAxis.self) ?? .absolute
    spool.joinOffsetMB = cli.int("--join-offset-mb") ?? 4
    let customReloadDecodePath = cli.rawValue("--reload-decode-path", as: DecodePath.self)
    spool.reloadDecodePath = customReloadDecodePath
    spool.carryTrim = cli.rawValue("--host-carry", choices: "none|removeFirst|subdata", as: HostCarryTrim.self) ?? .none

    let reloadFlag = cli.flag("--reload"), switchAudioFlag = cli.flag("--switch-audio")
    let selectSubsFlag = cli.flag("--select-subs"), extractFlag = cli.flag("--extract")
    let secondsFlag = cli.double("--seconds", in: 0...maxRunSeconds), audioGain = cli.double("--gain")
    let nativeSubsIndex = cli.int("--native-subs"), serveIFrames = cli.flag("--iframes")
    let throttleKbps = cli.int("--throttle-kbps"), startPosition = cli.double("--start-position")
    let serveAudioDelayMs = cli.int("--audio-delay") ?? 0
    let serveObjectAudio = objectAudioRendering(cli.string("--atmos-bed"), format: cli.string("--bed-format"))

    cli.rejectStrayFlags(subcommand: first)
    let rawArg = cli.takePositional(subcommand: first), url = parseSourceURL(rawArg)
    applyThrottleIfSet(throttleKbps)
    switch first {
    case "probe": return runProbe(url: url, detecting: probeDetail, untaggedColor: untaggedColor, discTitleID: probeTitleID, discPlaylist: probePlaylist)
    case "serve":
        runServe(ServeConfig(url: url, dvModeAvailable: !noDV, forceDVWithoutDisplay: forceDV, dolbyVisionHandling: dvHandling,
                             nativeSubsIndex: nativeSubsIndex, startPosition: startPosition, audioDelayMs: serveAudioDelayMs,
                             iFrames: serveIFrames, objectAudioRendering: serveObjectAudio, audioStreamIndex: customAudioIndex,
                             stereo: serveStereo, untaggedColor: untaggedColor))
    case "validate": return runValidate(url: url, dvModeAvailable: !noDV, forceDVWithoutDisplay: forceDV, dolbyVisionHandling: dvHandling)
    case "swdecode": return runSWDecode(url: url, maxPackets: framesOverride ?? 100)
    case "extract":
        if previewMode, snapshotMode { cliFail("ERROR: extract accepts only one of --preview or --snapshot") }
        return runExtract(url: url, at: atSeconds, mode: previewMode ? .preview : (snapshotMode ? .snapshot : .thumbnail), loops: extractLoops, maxWidth: extractWidth)
    case "audio": return runAudio(url: url, seconds: secondsFlag ?? 10, gainDB: audioGain)
    case "customio":
        if customLive { spool.path = rawArg; spool.seconds = secondsFlag ?? 720; return runCustomLiveSpool(spool) }
        return runCustomIO(CustomIOConfig(path: rawArg, inMemory: inMemory, forwardOnly: forwardOnly, audioOnly: audioOnlyFlag,
                                          reload: reloadFlag, switchAudio: switchAudioFlag, selectSubs: selectSubsFlag,
                                          extract: extractFlag, audioIndex: customAudioIndex, reloadDecodePath: customReloadDecodePath))
    default: printUsage(); return 64
    }
}

// MARK: - Top-level dispatch

let args = CommandLine.arguments
guard args.count >= 2 else { printUsage(); exit(64) }
let first = args[1]
if first == "--help" || first == "-h" || first == "help" { printUsage(); exit(0) }
var cli = CLIArgs(args.dropFirst(2))

switch first {
case "dvr":
    let path = cli.string("--path") ?? "both", seconds = cli.double("--seconds", in: 0...maxRunSeconds) ?? 120.0, dvrWin = cli.double("--dvr-window") ?? 60.0
    guard ["native", "sw", "both"].contains(path) else { cliFail("ERROR: --path must be native, sw, or both (got '\(path)')") }
    cli.rejectStrayFlags(subcommand: "dvr"); exit(runDVR(path: path, seconds: seconds, dvrWindow: dvrWin))
case "segverify":
    let fromIdx = cli.int("--from", in: 0...1_000_000) ?? 0, count = cli.int("--count", in: 0...1_000_000) ?? 12
    let noDV = cli.flag("--no-dv"), forceDV = cli.flag("--force-dv"), dvBase = cli.flag("--dv-base-layer"), dumpDir = cli.string("--dump")
    exit(runSegVerify(url: cli.requireURL(subcommand: "segverify"), from: fromIdx, count: count, dvModeAvailable: !noDV,
                      forceDVWithoutDisplay: forceDV, dolbyVisionHandling: dvBase ? .baseLayerOnly : .automatic, dumpDir: dumpDir))
case "seektest":
    let seeks = cli.int("--seeks", in: 0...1_000_000) ?? 40, gapMs = cli.int("--gap-ms") ?? 60, settle = cli.double("--settle") ?? 5.0
    let step = cli.double("--step"), tolerance = cli.double("--tolerance", in: 0...2) ?? 0
    let throttleKbps = cli.int("--throttle-kbps"), url = cli.requireURL(subcommand: "seektest")
    applyThrottleIfSet(throttleKbps); exit(runSeekTest(url: url, seeks: seeks, gapMs: gapMs, settleSeconds: settle, skipStep: step, tolerance: tolerance))
case "bgaudio":
    let fg = cli.double("--fg", in: 0...maxRunSeconds) ?? 3.0, bg = cli.double("--bg", in: 0...maxRunSeconds) ?? 6.0, lose = cli.flag("--lose-session"), placed = cli.flag("--live-source-placed")
    exit(runBackgroundAudio(url: cli.requireURL(subcommand: "bgaudio", usage: "aetherctl bgaudio [--fg N] [--bg N] [--lose-session] [--live-source-placed] <url>"), fgSeconds: fg, bgSeconds: bg, loseSession: lose, liveSourcePlaced: placed))
case "smbtest":
    let reads = cli.int("--reads", in: 0...1_000_000) ?? 64
    cli.rejectStrayFlags(subcommand: "smbtest"); exit(runSMBTest(rawURL: cli.takePositional(subcommand: "smbtest", label: "<smb-url>"), reads: reads))
case "dualsubs":
    let u = "aetherctl dualsubs <file> --primary <streamIndex> --secondary <streamIndex> [--seek <seconds>]"
    let p = cli.int("--primary"), s = cli.int("--secondary"), seek = cli.double("--seek")
    cli.rejectStrayFlags(subcommand: "dualsubs"); let path = cli.takePositional(subcommand: "dualsubs", label: "<file>", usage: u)
    guard let primary = p else { cliFail("ERROR: dualsubs requires --primary <streamIndex>", usage: u) }
    guard let secondary = s else { cliFail("ERROR: dualsubs requires --secondary <streamIndex>", usage: u) }
    exit(runDualSubs(path: path, primaryIndex: primary, secondaryIndex: secondary, seekTo: seek))
case "disc-inspect":
    let dump = cli.flag("--dump")
    exit(runDiscInspect(url: cli.requireURL(subcommand: "disc-inspect", label: "<file>", usage: "aetherctl disc-inspect [--dump] <disc.iso>"), dump: dump))
case "dovitest":
    let out = cli.string("--out")
    exit(runDoviTest(url: cli.requireURL(subcommand: "dovitest", label: "<file>", usage: "aetherctl dovitest [--out PATH.hevc] <file>"), outputPath: out))
case "dmpass":
    let frames = cli.int("--frames") ?? 300, out = cli.string("--out")
    let url = cli.requireURL(subcommand: "dmpass", label: "<file>", usage: "aetherctl dmpass [--frames N] [--out PATH.jsonl] <file>")
    #if DualLayerDolbyVision
    exit(runDmPass(url: url, maxFrames: frames, out: out))
    #else
    _ = (frames, out, url); cliFail("ERROR: dmpass needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
    #endif
case "feltest":
    let frames = cli.int("--frames") ?? 100
    let url = cli.requireURL(subcommand: "feltest", label: "<file>", usage: "aetherctl feltest [--frames N] <file>")
    #if DualLayerDolbyVision
    exit(runFelTest(url: url, maxFrames: frames))
    #else
    _ = (frames, url); cliFail("ERROR: feltest needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
    #endif
case "scrubpreview":
    let at = cli.string("--at") ?? "2,5,30,50,65", warm = cli.double("--warm") ?? 4, keep = cli.string("--keep"), stills = cli.flag("--stills")
    let maxReq = cli.int("--max-concurrent-requests"), fwd = cli.int("--forward-buffer-segments")
    let ivtc = cli.rawValue("--inverse-telecine", choices: "auto|off|force", as: InverseTelecineMode.self) ?? .auto
    applyThrottleIfSet(cli.int("--throttle-kbps"), detail: "")
    let url = cli.requireURL(subcommand: "scrubpreview", usage: "aetherctl scrubpreview [--at s1,s2,...] [--warm S] [--keep DIR] [--throttle-kbps N] [--stills ...] <url>")
    let positions = at.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    exit(stills ? runScrubStills(url: url, positions: positions, warmSeconds: warm, maxConcurrentRequests: maxReq, forwardBufferSegments: fwd, inverseTelecine: ivtc)
                : runScrubPreview(url: url, positions: positions, warmSeconds: warm, keepDir: keep))
case "dvsurvey":
    let frames = cli.int("--frames") ?? 2000, list = cli.int("--list") ?? 0
    exit(runDvSurvey(url: cli.requireURL(subcommand: "dvsurvey", label: "<file>", usage: "aetherctl dvsurvey [--frames N] [--list K] <file>"), maxFrames: frames, listFrames: list))
case "elframe":
    #if DualLayerDolbyVision
    let at = cli.double("--at") ?? 0
    guard let out = cli.string("--out") else { cliFail("Usage: aetherctl elframe --at SECONDS --out DIR <url>") }
    exit(runElFrame(url: cli.requireURL(subcommand: "elframe", usage: "aetherctl elframe --at SECONDS --out DIR <url>"), seconds: at, outDir: URL(fileURLWithPath: out)))
    #else
    cliFail("ERROR: elframe needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
    #endif
case "elsurvey":
    #if DualLayerDolbyVision
    let parallel = cli.int("--parallel") ?? 8, points = cli.int("--points") ?? 48
    cli.rejectStrayFlags(subcommand: "elsurvey"); exit(runElSurvey(parallel: parallel, points: points))
    #else
    cliFail("ERROR: elsurvey needs the DualLayerDolbyVision trait (swift build --traits DualLayerDolbyVision)")
    #endif
case "felcurves":
    #if DolbyVisionFelCurves
    guard cli.rest.count == 2 else { cliFail("Usage: aetherctl felcurves <url> <out.rpu>") }
    exit(runFelCurves(url: parseSourceURL(cli.rest[0]), outPath: cli.rest[1]))
    #else
    cliFail("ERROR: felcurves needs the DolbyVisionFelCurves trait (swift build --traits DolbyVisionFelCurves)")
    #endif
case "felcheck":
    #if DolbyVisionFelCurves && DualLayerDolbyVision
    let every = cli.int("--every") ?? 1, step = cli.int("--step") ?? 2, json = cli.string("--json")
    exit(runFelCheck(url: cli.requireURL(subcommand: "felcheck", usage: "aetherctl felcheck [--every N] [--step N] [--json FILE] <url>"), every: every, step: step, jsonPath: json))
    #else
    cliFail("ERROR: felcheck needs the DolbyVisionFelCurves and DualLayerDolbyVision traits")
    #endif
case "bench":
    let iterations = cli.int("--iterations", in: 10...100_000) ?? 300, jsonPath = cli.string("--json"), baseline = cli.string("--baseline")
    let tolerance = (cli.double("--tolerance", in: 1...500) ?? 20) / 100
    var compare: (String, String)?
    if cli.flag("--compare") {
        guard cli.rest.count == 2 else { cliFail("Usage: aetherctl bench --compare <base.json> <new.json> [--tolerance PCT]") }
        compare = (cli.rest[0], cli.rest[1]); cli.rest.removeAll()
    }
    cli.rejectStrayFlags(subcommand: "bench")
    exit(runBench(iterations: iterations, jsonPath: jsonPath, baselinePath: baseline, tolerance: tolerance, compare: compare))
case "eltype":
    let parallel = cli.int("--parallel") ?? 8; cli.rejectStrayFlags(subcommand: "eltype"); exit(runElType(parallel: parallel))
case "pktdump":
    let at = cli.double("--at") ?? 0, count = cli.int("--count") ?? 200, profile = cli.string("--profile") ?? "playback"
    exit(runPktDump(url: cli.requireURL(subcommand: "pktdump", usage: "aetherctl pktdump [--at S] [--count N] [--profile playback|restartReopen|stillExtraction] <url>"), at: at, count: count, profileName: profile))
case "audiotap":
    let duration = cli.double("--duration") ?? 30, out = cli.string("--out") ?? debugOutputPath("audiotap.wav")
    let remote = cli.flag("--remote"), sw = cli.flag("--software"), dialogue = cli.flag("--dialogue")
    exit(runAudioTap(url: cli.requireURL(subcommand: "audiotap", usage: "aetherctl audiotap [--duration S] [--out PATH.wav] [--remote | --software] [--dialogue] <url>"), duration: duration, outPath: out, remote: remote, software: sw, channels: dialogue ? .dialogue : .downmix))
case "hlsfixture": exit(runHLSFixture(args: cli.rest))
case "hlslive": exit(runHLSLiveRepro(args: cli.rest))
case "live": exit(dispatchLive(&cli))
case "play": exit(dispatchPlay(&cli))
case "probe", "serve", "validate", "swdecode", "extract", "audio", "customio": exit(dispatchMediaCommand(first, &cli))
default: runServe(ServeConfig(url: parseSourceURL(first), dvModeAvailable: true))
}
