import AetherEngine
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import Vision
#if canImport(AppKit)
import AppKit
#endif

// MARK: - play configuration & request types

struct TimedRequest<Value: Sendable>: Sendable { let value: Value, delayMilliseconds: Int }

struct SubtitleReachRequest: Sendable {
    var offset: Double? = nil, delay: Double? = nil, advance: Double? = nil
    var isSet: Bool { offset != nil || delay != nil || advance != nil }
    @MainActor func apply(to engine: AetherEngine) {
        if let offset { engine.maximumSubtitleOffsetSeconds = offset }
        if let delay { engine.maximumSubtitleDelaySeconds = delay }
        if let advance { engine.maximumSubtitleAdvanceSeconds = advance }
    }
}

enum LoadOptionChange: Sendable {
    case header(name: String, value: String), audioBridgeMode(AudioBridgeMode), preferredAudioLanguages([String])
    case decodePath(DecodePath), dolbyVisionHandling(DolbyVisionHandling), untaggedVideoColor(UntaggedVideoColor)
    case preferDualLayerDolbyVision(Bool), isLive(Bool), autoplay(Bool)

    var label: String {
        switch self {
        case .header(let n, _): return "httpHeaders[\(n)]"
        case .audioBridgeMode(let m): return "audioBridgeMode=\(m.rawValue)"
        case .preferredAudioLanguages(let l): return "preferredAudioLanguages=\(l.joined(separator: ","))"
        case .decodePath(let p): return "preferredDecodePath=\(p.rawValue)"
        case .dolbyVisionHandling(let h): return "dolbyVisionHandling=\(h.rawValue)"
        case .untaggedVideoColor(let c): return "untaggedVideoColor=\(c)"
        case .preferDualLayerDolbyVision(let f): return "preferDualLayerDolbyVision=\(f)"
        case .isLive(let v): return "isLive=\(v)"
        case .autoplay(let v): return "autoplay=\(v)"
        }
    }

    func apply(to options: inout LoadOptions) {
        switch self {
        case .header(let n, let v): options.httpHeaders[n] = v
        case .audioBridgeMode(let m): options.audioBridgeMode = m
        case .preferredAudioLanguages(let l): options.preferredAudioLanguages = l
        case .decodePath(let p): options.preferredDecodePath = p
        case .dolbyVisionHandling(let h): options.dolbyVisionHandling = h
        case .untaggedVideoColor(let c): options.untaggedVideoColor = c
        case .preferDualLayerDolbyVision(let f): options.preferDualLayerDolbyVision = f
        case .isLive(let v): options.isLive = v
        case .autoplay(let v): options.autoplay = v
        }
    }
}

/// Configuration for `aetherctl play`, replacing the 68-parameter `runPlay`/`playSmokeTest` signatures.
struct PlayConfig: Sendable {
    var url: URL, options: LoadOptions = LoadOptions(suppressDisplayCriteria: true)
    var seconds = 30.0, liveIngest = false, subsPick: String? = nil, hostCalls: [String] = []
    var audioStats = false, liveReopenParameter: String? = nil
    var seekEvery: Double? = nil, seekPattern: [Double] = [], seekCount: Int? = nil, seekAfter: Int? = nil
    var startPosition: Double? = nil, mallocCensus = false, censusThresholdMB: Int? = nil, censusHz: Double? = nil
    var frameTimes = false, presentTimes = false, servedURL = false, pictureProbe = false, pictureOrigin = 0.0
    var audioSwitch: TimedRequest<Int>? = nil, teletextSwitch: TimedRequest<Int?>? = nil
    var subtitleReach: SubtitleReachRequest? = nil
    var audioDelaySwitches: [TimedRequest<Int>] = [], audioShapingSwitches: [TimedRequest<AudioShaping>] = []
    var optionCorrection: TimedRequest<[LoadOptionChange]>? = nil
    var attachSurface = false, record: URL? = nil
}

func runPlay(_ config: PlayConfig) -> Int32 {
    installPrintLogHandler()
    if config.mallocCensus {
        AetherEngine.setLargeAllocationCensusEnabled(true, triggerThresholdMB: config.censusThresholdMB ?? 32, triggerPollHz: config.censusHz ?? 8)
    }
    if config.options.preferredDecodePath == .software { print("[aetherctl] decode path: preferredDecodePath=.software (#461)") }
    if !config.options.escalatesToSoftwarePath { print("[aetherctl] escalatesToSoftwarePath=false (AE#629)") }
    if let sw = config.audioSwitch { print("[aetherctl] audio switch: selectAudioTrack(index: \(sw.value)) \(sw.delayMilliseconds) ms after the load returns") }
    print(EngineLog.redacted(
        "aetherctl play: \(config.url.absoluteString) (seconds=\(config.seconds) live=\(config.options.isLive) nativeHLS=\(config.options.nativeRemoteHLS) liveIngest=\(config.liveIngest) dvrWindow=\(config.options.dvrWindowSeconds.map { String($0) } ?? "nil") subs=\(config.subsPick ?? "off") hostCalls=\(config.hostCalls.isEmpty ? "none" : config.hostCalls.joined(separator: "+")) audioStats=\(config.audioStats) seekEvery=\(config.seekEvery.map { String($0) } ?? "off") seekCount=\(config.seekCount.map { String($0) } ?? "unbounded") seekPattern=\(config.seekPattern.isEmpty ? "off" : config.seekPattern.map { String($0) }.joined(separator: "/")) startPosition=\(config.startPosition.map { String($0) } ?? "0"))\n"
    ))
    return runMainActor { await playSmokeTest(config) }
}

// MARK: - Probes & monitors

final class PresentedFrameProbe: @unchecked Sendable {
    private struct State {
        var output: AVPlayerItemVideoOutput? = nil
        weak var attachedItem: AVPlayerItem? = nil
        var attachedID: ObjectIdentifier? = nil, harvest: DispatchSourceTimer? = nil
        var total = 0, sinceTick = 0, perTick: [Int] = [], last = Double.nan, largestGap = 0.0, largestGapAt = 0.0, suspended = false
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    @MainActor func attachIfNeeded(_ item: AVPlayerItem?) {
        guard let item else { return }
        let id = ObjectIdentifier(item)
        guard !state.withLockUnchecked({ $0.attachedID == id }) else { return }
        let fresh = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        let old = state.withLockUnchecked { ($0.output, $0.attachedItem) }
        if let out = old.0, let prev = old.1 { prev.remove(out) }
        item.add(fresh)
        state.withLockUnchecked { s -> Void in
            s.output = fresh; s.attachedItem = item; s.attachedID = id; s.last = .nan
            guard s.harvest == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "aetherctl.presented"))
            t.schedule(deadline: .now(), repeating: .milliseconds(4))
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume(); s.harvest = t
        }
    }

    private func poll() {
        guard let cur = state.withLockUnchecked({ $0.output }) else { return }
        let itemTime = cur.itemTime(forHostTime: CACurrentMediaTime())
        guard itemTime.isValid, cur.hasNewPixelBuffer(forItemTime: itemTime) else { return }
        var display = CMTime.zero
        guard cur.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &display) != nil, display.isValid else { return }
        let secs = display.seconds
        state.withLockUnchecked { s -> Void in
            guard s.last.isNaN || secs > s.last else { return }
            if !s.suspended, !s.last.isNaN, secs - s.last > s.largestGap { s.largestGap = secs - s.last; s.largestGapAt = s.last }
            s.last = secs; s.total += 1; s.sinceTick += 1
        }
    }

    func beginDiscontinuity() { state.withLockUnchecked { s -> Void in s.suspended = true; s.last = .nan } }
    func endDiscontinuity() { state.withLockUnchecked { s -> Void in s.suspended = false; s.last = .nan } }
    func drainTick() -> Int { state.withLockUnchecked { s -> Int in let n = s.sinceTick; s.sinceTick = 0; s.perTick.append(n); return n } }
    func summary() -> (total: Int, min: Int, median: Int, max: Int, largestGap: Double, gapAt: Double) {
        state.withLockUnchecked { s -> (total: Int, min: Int, median: Int, max: Int, largestGap: Double, gapAt: Double) in
            let sorted = Array(s.perTick.drop(while: { $0 == 0 })).sorted()
            return (s.total, sorted.first ?? 0, sorted.isEmpty ? 0 : sorted[sorted.count / 2], sorted.last ?? 0, s.largestGap, s.largestGapAt)
        }
    }
    func stop() { state.withLockUnchecked { s -> DispatchSourceTimer? in let t = s.harvest; s.harvest = nil; return t }?.cancel() }
}

final class FrameTimeProbe: @unchecked Sendable {
    private struct State: Sendable {
        var total = 0, sinceTick = 0, outOfOrder = 0, last: CMTime? = nil, lastInGeneration: CMTime? = nil
        var generation: UInt64 = 0, generations: Set<UInt64> = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func record(_ frame: SoftwareVideoFrameTime) {
        state.withLock { s -> Void in
            s.total += 1; s.sinceTick += 1; s.generations.insert(frame.generation)
            if frame.generation != s.generation { s.generation = frame.generation; s.lastInGeneration = nil }
            if let prev = s.lastInGeneration, CMTimeCompare(frame.presentation, prev) < 0 { s.outOfOrder += 1 }
            s.lastInGeneration = frame.presentation; s.last = frame.presentation
        }
    }
    func drainTick() -> (frames: Int, last: CMTime?, generation: UInt64, outOfOrder: Int) {
        state.withLock { s -> (frames: Int, last: CMTime?, generation: UInt64, outOfOrder: Int) in
            let n = s.sinceTick; s.sinceTick = 0; return (n, s.last, s.generation, s.outOfOrder)
        }
    }
    func summary() -> String { state.withLock { "frames=\($0.total) outOfOrder=\($0.outOfOrder) generations=\($0.generations.sorted())" } }
}

final class PictureProbe: @unchecked Sendable {
    struct Sample { let itemTime: Double, pictureSourceTime: Double; var axisError: Double { pictureSourceTime - itemTime } }
    private let blocks: Int, blockPitch: Int, blockCenter: Int, frameRate: Double
    let sourceOrigin: Double
    var frameQuantum: Double { 1 / frameRate }
    private var output: AVPlayerItemVideoOutput? = nil, attachedItem: AVPlayerItem? = nil
    private(set) var attachCount = 0

    init(blocks: Int = 12, blockPitch: Int = 52, blockCenter: Int = 25, frameRate: Double = 24, sourceOrigin: Double = 0) {
        self.blocks = blocks; self.blockPitch = blockPitch; self.blockCenter = blockCenter; self.frameRate = frameRate; self.sourceOrigin = sourceOrigin
    }

    @MainActor func attachIfNeeded(_ item: AVPlayerItem?) {
        guard let item, item !== attachedItem else { return }
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(out); output = out; attachedItem = item; attachCount += 1
    }

    func sample() -> Sample? {
        guard let output else { return nil }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        guard itemTime.isNumeric else { return nil }
        var display = CMTime.zero
        guard let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &display),
              let idx = Self.decodeFrameIndex(from: buffer, blocks: blocks, pitch: blockPitch, center: blockCenter) else { return nil }
        return Sample(itemTime: display.isNumeric ? display.seconds : itemTime.seconds, pictureSourceTime: Double(idx) / frameRate)
    }

    static func decodeFrameIndex(from buffer: CVPixelBuffer, blocks: Int, pitch: Int, center: Int) -> Int? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetHeight(buffer) > center,
              CVPixelBufferGetWidth(buffer) > (blocks - 1) * pitch + center else { return nil }
        let row = base.advanced(by: center * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
        var index = 0
        for bit in 0..<blocks where row[(bit * pitch + center) * 4 + 1] > 128 { index |= (1 << bit) }
        return index
    }
}

@MainActor
private final class AudioContinuityMonitor {
    private(set) var bufferCount = 0, gapCount = 0, discontinuityCount = 0, maxGapMs = 0.0, lastEndPTS: Double? = nil
    private var totalFrames = 0
    func consume(_ buf: AudioTapBuffer) {
        let start = buf.sourceTime, frames = Int(buf.buffer.frameLength)
        if let prevEnd = lastEndPTS {
            let gapMs = (start - prevEnd) * 1000
            if buf.discontinuity { discontinuityCount += 1 }
            if abs(gapMs) > 2.0 {
                gapCount += 1; maxGapMs = max(maxGapMs, abs(gapMs))
                printFmt("  AGAP #%d at src=%.3f gap=%+.1fms frames=%d%@", gapCount, start, gapMs, frames, buf.discontinuity ? " (disc)" : "")
            }
        }
        lastEndPTS = start + Double(frames) / buf.buffer.format.sampleRate; bufferCount += 1; totalFrames += frames
    }
    var summary: String { fmt("buffers=%d frames=%d gaps>2ms=%d maxGap=%.1fms discFlags=%d", bufferCount, totalFrames, gapCount, maxGapMs, discontinuityCount) }
}

// MARK: - Observers & scheduled switches

@MainActor
private final class PlayObserverState {
    var cancellables = Set<AnyCancellable>(), seenCueEnds: [Int: Double] = [:], cueCount = 0
    var presentCueIDs: Set<Int> = [], readCueIDs: Set<Int> = [], lastCues: [SubtitleCue] = [], lastOnScreen: [Double]? = nil
}

@MainActor
private func attachPlayObservers(engine: AetherEngine, hostCalls: [String]) -> PlayObserverState {
    let obs = PlayObserverState(), loadStart = DispatchTime.now()
    func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - loadStart.uptimeNanoseconds) / 1e9 }

    engine.timelineGapSeek.sink { printFmt("  TIMELINEGAP target=%.2f", $0) }.store(in: &obs.cancellables)
    engine.$subtitleCues.sink { cues in
        let ids = Set(cues.map(\.id))
        for gone in obs.presentCueIDs.subtracting(ids).sorted() { print("  DROP #\(gone)") }
        obs.presentCueIDs = ids; if !cues.isEmpty { obs.lastCues = cues }
        for cue in cues {
            if let read = cue.recognizedText, !obs.readCueIDs.contains(cue.id) {
                obs.readCueIDs.insert(cue.id)
                let lines = read.lines.map { fmt("'%@' %.2f", $0.text, $0.confidence) }
                printFmt("  TEXT #%d %@ level=%@ language=%@ at=%.2f", cue.id, lines.isEmpty ? "(nothing readable)" : lines.joined(separator: " | "), "\(read.level)", read.language ?? "unpinned", engine.currentTime)
            }
            if let prev = obs.seenCueEnds[cue.id] {
                if prev != cue.endTime { obs.seenCueEnds[cue.id] = cue.endTime; printFmt("  TRIM #%d -> end=%.2f", cue.id, cue.endTime) }
                continue
            }
            obs.seenCueEnds[cue.id] = cue.endTime; obs.cueCount += 1
            let body: String
            switch cue.body {
            case .text(let t): body = "'\(t.replacingOccurrences(of: "\n", with: " | "))'"
            case .richText(let runs): body = "'\(runs.map(\.text).joined().replacingOccurrences(of: "\n", with: " | "))' [\(runs.filter { $0.color != nil }.count) colour run(s)]"
            case .image: body = "[bitmap]"
            }
            printFmt("  CUE #%d %.2f-%.2f %@ at=%.2f", cue.id, cue.startTime, cue.endTime, body, engine.currentTime)
        }
    }.store(in: &obs.cancellables)

    Timer.publish(every: 0.25, on: .main, in: .common).autoconnect().sink { _ in
        let playhead = engine.sourceTime
        let covering = engine.subtitleCues.filter { $0.startTime <= playhead && $0.endTime > playhead }.map(\.startTime).sorted()
        guard covering != obs.lastOnScreen else { return }
        obs.lastOnScreen = covering
        printFmt("  ONSCREEN %@ at=%.2f", covering.isEmpty ? "-" : covering.map { fmt("%.2f", $0) }.joined(separator: ","), playhead)
    }.store(in: &obs.cancellables)

    engine.$hasFirstFrameReadyForDisplay.dropFirst().sink { printFmt("  FIRSTFRAME hasFirstFrameReadyForDisplay=%@ t+%.2fs", $0 ? "true" : "false", elapsed()) }.store(in: &obs.cancellables)
    engine.$fontAttachments.filter { !$0.isEmpty }.sink { printFmt("  FONTS count=%d bytes=%d t+%.2fs", $0.count, $0.reduce(0) { $0 + $1.data.count }, elapsed()) }.store(in: &obs.cancellables)
    engine.$attachmentReadState.removeDuplicates().dropFirst().sink { printFmt("  ATTACHMENTS %@ t+%.2fs", "\($0)", elapsed()) }.store(in: &obs.cancellables)
    engine.$playbackPhase.removeDuplicates().dropFirst().sink { printFmt("  PHASE %@ t+%.2fs", "\($0)", elapsed()) }.store(in: &obs.cancellables)
    engine.$rebufferProgress.removeDuplicates().dropFirst().sink { reading in
        func f(_ v: Double?) -> String { v.map { fmt("%.2f", $0) } ?? "-" }
        guard let reading else { printFmt("  REBUFFER end t+%.2fs", elapsed()); return }
        printFmt("  REBUFFER buffered=%@ target=%@ fraction=%@ t+%.2fs", f(reading.bufferedSeconds), f(reading.targetSeconds), f(reading.fraction), elapsed())
    }.store(in: &obs.cancellables)
    engine.$decodedVideoFormat.compactMap { $0 }.removeDuplicates().sink { d in
        print("  DECODED \(d.frame.pixelFormat ?? "?") depth=\(d.frame.bitDepth.map(String.init) ?? "?") primaries=\(d.frame.colorPrimaries ?? "-") transfer=\(d.frame.transfer ?? "-") matrix=\(d.frame.matrix ?? "-") range=\(d.frame.range ?? "-") -> \(d.pixelBufferLabel)")
    }.store(in: &obs.cancellables)
    engine.$activeUpscale.compactMap { $0 }.removeDuplicates().sink { u in
        print("  UPSCALE \(Int(u.sourceSize.width))x\(Int(u.sourceSize.height)) -> \(Int(u.targetSize.width))x\(Int(u.targetSize.height)) ml=\(u.mlScale.map { fmt("%g", $0) } ?? "-") scaler=\(u.scaler)\(u.ewaLanczos.map { " ewa=\($0.filter.libplaceboName)" } ?? "")\(u.disabledReason.map { " disabled: \($0)" } ?? "")")
    }.store(in: &obs.cancellables)
    engine.$activeVideoProcessing.compactMap { $0 }.removeDuplicates().sink { p in
        print("  PROCESSING \(p.stages.map(\.rawValue).joined(separator: "+"))\(fmt(" %g nit (%@) -> %g nit", p.sourcePeakNits, p.sourcePeak.rawValue, p.targetPeakNits))\(p.disabledReason.map { " disabled: \($0)" } ?? "")")
    }.store(in: &obs.cancellables)
    engine.softwarePathEscalations.sink { ev in
        let f = ev.absorbedFailure
        printFmt("ESCALATION at %.2fs duringStartup=%@ absorbed=%@/%@ %@", ev.positionSeconds, "\(ev.duringStartup)", f.underlyingDomain ?? "-", f.underlyingCode.map(String.init) ?? "-", f.kind.rawValue)
    }.store(in: &obs.cancellables)
    if hostCalls.contains("reloadnext") {
        let traceStart = Date()
        engine.$state.sink { printFmt("  STATE %@ t=%.3f", "\($0)", Date().timeIntervalSince(traceStart)) }.store(in: &obs.cancellables)
    }
    return obs
}

@MainActor
private func schedulePlaySwitches(cfg: PlayConfig, engine: AetherEngine, monitor: AudioContinuityMonitor?) {
    func after(_ ms: Int, _ body: @MainActor @escaping () async -> Void) {
        Task { @MainActor in try? await Task.sleep(nanoseconds: sleepNanoseconds(milliseconds: ms)); await body() }
    }
    for (delay, group) in Dictionary(grouping: cfg.audioDelaySwitches, by: \.delayMilliseconds).sorted(by: { $0.key < $1.key }) {
        after(delay) {
            for sw in group {
                print("  HOSTCALL setAudioDelay(\(sw.value) ms) at +\(delay) ms (was \(Int((engine.audioDelaySeconds * 1000).rounded())) ms, route=\(engine.videoRoute.rawValue), t=\(fmt("%.2f", engine.currentTime))s)")
                engine.setAudioDelay(Double(sw.value) / 1000.0)
            }
        }
    }
    for sw in cfg.audioShapingSwitches {
        after(sw.delayMilliseconds) {
            print("  HOSTCALL setAudioShaping(\(sw.value.summary)) at +\(sw.delayMilliseconds) ms (was \(engine.audioShaping.summary), delivery=\(engine.audioDelivery.rawValue), t=\(fmt("%.2f", engine.currentTime))s)")
            engine.setAudioShaping(sw.value)
        }
    }
    if let sw = cfg.teletextSwitch {
        after(sw.delayMilliseconds) {
            print("  HOSTCALL setTeletextPage(\(sw.value.map(String.init) ?? "auto")) at +\(sw.delayMilliseconds) ms (was \(engine.teletextPage.map(String.init) ?? "auto"))")
            engine.setTeletextPage(sw.value)
        }
    }
    if let corr = cfg.optionCorrection {
        after(corr.delayMilliseconds) {
            let before = engine.currentTime
            print("  HOSTCALL reloadAtCurrentPosition(applying: \(corr.value.map(\.label).joined(separator: ", "))) at +\(corr.delayMilliseconds) ms (t=\(fmt("%.2f", before))s)")
            do {
                let o = try await engine.reloadAtCurrentPosition { opts in for c in corr.value { c.apply(to: &opts) } }
                print("  #460 outcome applied=[\(o.applied.joined(separator: ", "))] sessionOwned=[\(o.sessionOwned.joined(separator: ", "))] rebuilt=\(o.rebuilt)")
                guard o.rebuilt else { print("  #460 correction complete without a rebuild (t=\(fmt("%.2f", engine.currentTime))s, state=\(engine.state))"); return }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                print("  #460 correction applied, session resumed at \(fmt("%.2f", engine.currentTime))s from \(fmt("%.2f", before))s (state=\(engine.state))")
            } catch { print("  #460 correction refused: \(error.localizedDescription)") }
        }
    }
    if let sw = cfg.audioSwitch {
        after(sw.delayMilliseconds) {
            print("  HOSTCALL selectAudioTrack(index: \(sw.value)) at +\(sw.delayMilliseconds) ms (was \(engine.activeAudioTrackIndex.map(String.init) ?? "none"))")
            engine.selectAudioTrack(index: sw.value)
            if let monitor {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let restream = engine.installAudioTap()
                print("  AUDIOTAP re-installed after the switch (deliverySource=\(engine.audioTapHasDeliverySource))")
                Task { @MainActor in for await buf in restream { monitor.consume(buf) } }
            }
        }
    }
}

// MARK: - Playback smoke test

@MainActor
private func playSmokeTest(_ cfg: PlayConfig) async -> Int32 {
    func hasCall(_ name: String) -> Bool { cfg.hostCalls.contains(name) }
    func verdict(_ message: String, _ code: Int32) -> Int32 { print("VERDICT: \(message)"); return code }
    guard let engine = makeEngine() else { return 1 }
    if let name = cfg.liveReopenParameter { engine.liveReopenURL = { liveReopenURL($0, freshening: name) } }
    if let reach = cfg.subtitleReach, reach.isSet {
        reach.apply(to: engine)
        print("  SUBTITLE offset reach later=\(engine.maximumSubtitleDelaySeconds)s earlier=\(engine.maximumSubtitleAdvanceSeconds)s")
    }
    let obs = attachPlayObservers(engine: engine, hostCalls: cfg.hostCalls)

    var options = cfg.options
    options.prepareNativeSubtitles = hasCall("nativesubs")
    options.nativeRemoteHLS = options.nativeRemoteHLS || options.timelineOrigin != nil
    let stopReopen = cfg.hostCalls.first(where: { $0.hasPrefix("stopreopen") }).map { call -> (tick: Double, retains: Bool) in
        let spec = call.dropFirst("stopreopen".count)
        let tick = spec.split(separator: ":").first.flatMap { $0.hasPrefix("@") ? Double($0.dropFirst()) : nil } ?? 20
        return (tick, !spec.hasSuffix(":off"))
    }
    if let stopReopen { options.retainsSessionCacheAfterStop = stopReopen.retains }

    let frameProbe = cfg.frameTimes ? FrameTimeProbe() : nil, presentProbe = cfg.presentTimes ? PresentedFrameProbe() : nil
    let picture = cfg.pictureProbe ? PictureProbe(sourceOrigin: cfg.pictureOrigin) : nil
    var servedURLItem: ObjectIdentifier?
    if let frameProbe { engine.setSoftwareVideoFrameTimeObserver { [weak frameProbe] in frameProbe?.record($0) } }

    #if canImport(AppKit)
    var surfaceWindow: NSWindow? = nil, surfaceView: AetherPlayerView? = nil
    if cfg.attachSurface {
        _ = NSApplication.shared
        let pv = AetherPlayerView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        win.title = "AetherEngine Dolby Vision FEL Playback"; win.contentView = pv
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 44, weight: .heavy); label.textColor = .white; label.drawsBackground = true
        label.backgroundColor = NSColor.black.withAlphaComponent(0.7); label.isHidden = true
        label.frame = NSRect(x: 24, y: 24, width: 640, height: 64); label.autoresizingMask = [.maxXMargin, .maxYMargin]
        pv.addSubview(label)
        NotificationCenter.default.addObserver(forName: Notification.Name("aetherctl.elmode"), object: nil, queue: .main) { note in
            let text = (note.object as? String) ?? ""
            MainActor.assumeIsolated { label.stringValue = " \(text) "; label.isHidden = false; win.title = "AetherEngine: \(text)" }
        }
        win.orderFront(nil); engine.bind(view: pv); surfaceView = pv; surfaceWindow = win
        print("  SURFACE attached: 1280x720 window active for display layer")
    }
    #endif

    if cfg.hostCalls.contains(where: { $0.hasPrefix("nativerender") }) { warmUpTextRecognition() }

    do {
        let probe: SourceProbe?
        if cfg.liveIngest {
            probe = try await engine.load(source: .custom(HLSLiveIngestReader(playlistURL: cfg.url, httpHeaders: options.httpHeaders), formatHint: "mpegts"), options: options)
        } else {
            probe = try await engine.load(url: cfg.url, startPosition: cfg.startPosition, options: options)
        }
        if hasCall("reloadlive"), let probe, probe.isLive, !engine.isLive {
            print("  HOSTCALL reload as live (probe.isLive)")
            var liveOpts = options; liveOpts.isLive = true; liveOpts.dvrWindowSeconds = 1800
            try await engine.load(url: cfg.url, options: liveOpts)
        }
        if hasCall("reloadnext") {
            try await Task.sleep(for: .seconds(4)); print("  HOSTCALL reload in place")
            _ = try await engine.load(url: cfg.url, startPosition: cfg.startPosition, options: options)
        }
        if let stopReopen {
            try await Task.sleep(for: .seconds(stopReopen.tick))
            let pos = engine.currentTime; engine.stop()
            if stopReopen.retains { for _ in 0..<50 { if AetherEngine.retainedSessionCacheBytes > 0 { break }; try await Task.sleep(for: .milliseconds(100)) } }
            printFmt("  HOSTCALL stopreopen: stopped at %.2fs, retained %d MiB", pos, AetherEngine.retainedSessionCacheBytes / (1 << 20))
            try await Task.sleep(for: .seconds(2))
            let reopenStart = Date()
            _ = try await engine.load(url: cfg.url, startPosition: pos, options: options)
            printFmt("  HOSTCALL stopreopen: reopened at %.2fs, load returned after %.0f ms", pos, Date().timeIntervalSince(reopenStart) * 1000)
            for _ in 0..<600 { if engine.currentTime >= pos + 0.2 { break }; try await Task.sleep(for: .milliseconds(25)) }
            printFmt("  HOSTCALL stopreopen: clock moving after %.0f ms (cur=%.2fs)", Date().timeIntervalSince(reopenStart) * 1000, engine.currentTime)
        }
    } catch { print("LOAD FAILED: \(error)"); return 1 }

    if !options.externalSubtitles.isEmpty {
        print("  SIDECARS declared=\(options.externalSubtitles.count) -> tracks: \(engine.subtitleTracks.map { "#\($0.id) \($0.name)(\($0.language ?? "?"))" }.joined(separator: ", "))")
    }
    print("  SOURCE codec=\(engine.sourceVideoCodecName ?? "nil") container=\(engine.sourceContainerFormat ?? "nil") \(engine.sourceVideoWidth)x\(engine.sourceVideoHeight) fps=\(engine.sourceVideoFrameRate.map { fmt("%.3f", $0) } ?? "nil") bitrate=\(engine.sourceVideoBitrate) fmt=\(engine.sourceVideoFormat)\(engine.sourceDVProfile.map { " dvProfile=\($0)" } ?? "")\(engine.dolbyVisionConversion.map { " dvConversion=\($0)" } ?? "")\(engine.dolbyVisionFoldState.map { " dvFold=\($0)" } ?? "")")

    var recordingRefused = false
    if let record = cfg.record {
        do { try await engine.startRecording(to: record); print("  RECORD started -> \(record.path)") }
        catch { print("  RECORD refused: \(error)"); recordingRefused = true }
    }

    var frameExtractor: FrameExtractor?
    for call in cfg.hostCalls {
        switch call {
        case "play": print("  HOSTCALL play()"); engine.play()
        case "extractor": frameExtractor = engine.makeFrameExtractor(); print("  HOSTCALL makeFrameExtractor() -> \(frameExtractor == nil ? "nil" : "instance")")
        case "setrate": print("  HOSTCALL setRate(1.0)"); engine.setRate(1.0)
        case "ratehold": print("  HOSTCALL setRate(\(Issue436RateHold.rate)) (held across a pause/resume)"); engine.setRate(Issue436RateHold.rate)
        case "pausestart": print("  HOSTCALL pause() right after load"); engine.pause()
        case "reloadlive", "reloadnext", "seekback", "overlapseek", "pauseseek", "pausehold", "still",
             "stallclock", "pausereload", "playreload", "extplayreload", "nativesubs", "subsatload": break
        case let c where c.hasPrefix("seekfar") || c.hasPrefix("subsoff") || c.hasPrefix("subson")
            || c.hasPrefix("nativerender") || c.hasPrefix("lanreload") || c.hasPrefix("stopreopen"): break
        default: print("  HOSTCALL unknown '\(call)'")
        }
    }
    defer { if let frameExtractor { Task { await frameExtractor.shutdown() } } }

    var monitor: AudioContinuityMonitor? = nil, tapTask: Task<Void, Never>? = nil
    if cfg.audioStats {
        let mon = AudioContinuityMonitor(); monitor = mon
        let stream = engine.installAudioTap()
        print("  AUDIOTAP installed (deliverySource=\(engine.audioTapHasDeliverySource))")
        tapTask = Task { @MainActor in for await buf in stream { mon.consume(buf) }; print("  AUDIOTAP stream finished (buffers=\(mon.bufferCount))") }
    }
    schedulePlaySwitches(cfg: cfg, engine: engine, monitor: monitor)

    print("\nbackend=\(engine.playbackBackend.rawValue) route=\(engine.videoRoute.rawValue) duration=\(fmt("%.1f", engine.duration))s isLive=\(engine.isLive)\naudio delivery=\(engine.audioDelivery.rawValue) pipeline=\(engine.activeAudioDecoder ?? "none") tracks=\(engine.audioTracks.count) shaping=\(engine.audioShapingState.rawValue)")
    if cfg.frameTimes {
        print(engine.softwarePresentationTimebase.map { fmt("  timebase: present, time=%.3fs rate=%.2f", $0.time.seconds, $0.rate) } ?? "  timebase: nil (not the software path)")
    }
    for t in engine.audioTracks { print("  audio    id=\(t.id) codec=\(t.codec) lang=\(t.language ?? "?") ch=\(t.channels)\(t.isDefault ? " default" : "")") }
    for t in engine.subtitleTracks { print("  subtitle id=\(t.id) codec=\(t.codec) lang=\(t.language ?? "?")\(t.isDefault ? " default" : "")") }
    print("")

    func matchSubtitle(_ q: String) -> TrackInfo? {
        if let wanted = Int(q) { return engine.subtitleTracks.first { $0.id == wanted } }
        return engine.subtitleTracks.first { $0.codec.localizedCaseInsensitiveContains(q) || ($0.language?.localizedCaseInsensitiveContains(q) ?? false) }
    }
    func parseHostTick(_ prefix: String, defaultTick: Int) -> Int? {
        cfg.hostCalls.first(where: { $0.hasPrefix(prefix) }).map { call -> Int in let p = call.split(separator: "@"); return p.count == 2 ? (Int(p[1]) ?? defaultTick) : defaultTick }
    }

    var subsSelected = false
    if let pick = cfg.subsPick, hasCall("subsatload"), let m = matchSubtitle(pick) {
        print("  SELECT (at load) subtitle id=\(m.id) codec=\(m.codec) clock=\(fmt("%.2f", engine.currentTime))")
        engine.selectSubtitleTrack(index: m.id); subsSelected = true
    }
    let supersededSeeks = UncheckedBox<Int>(0)
    let seekEventSub = hasCall("overlapseek") ? engine.seekEvents.sink { if $0.outcome == .superseded { supersededSeeks.value += 1 } } : nil
    defer { seekEventSub?.cancel() }

    let seekFarTick = parseHostTick("seekfar", defaultTick: 15), nativeRenderTick = parseHostTick("nativerender", defaultTick: 8)
    let lanReloadTick = parseHostTick("lanreload", defaultTick: 10), subsOffTick = parseHostTick("subsoff", defaultTick: 12)
    let subsOnSpec = cfg.hostCalls.first(where: { $0.hasPrefix("subson") }).map { $0.split(separator: "@").dropFirst().joined().split(separator: ":") }
    let subsOnTick: Int? = subsOnSpec.map { Int($0.first ?? "") ?? 18 }, subsOnLang: String? = subsOnSpec.flatMap { $0.count > 1 ? String($0[1]) : nil }

    let ticks = max(1, Int(cfg.seconds)), pausedMount = !options.autoplay
    let resumeAnchor: Double? = (cfg.startPosition ?? 0) > 0 && !options.isLive && cfg.seekEvery == nil
        && cfg.hostCalls.allSatisfy { $0 == "play" } && (!pausedMount || cfg.hostCalls == ["play"])
        && cfg.audioSwitch == nil ? cfg.startPosition : nil

    var seekPatternIndex = 0, seekLandings: [Double] = [], overlapVerdicts: [String] = []
    var observedDisplaySize: CGSize? = nil, observedCodedSize: (Int32, Int32) = (0, 0)
    var stillAttempts = 0, stillHits = 0, rateHoldAfterResume: Float? = nil, rateHoldAtEnd: Float? = nil
    var stallClockStalled = false, stallClockAtStall: Double? = nil, stallClockBeforeResume: Double? = nil, stallClockAtEnd: Double? = nil
    var recoveryReloadClockAfter: Double? = nil, recoveryReloadClockAtEnd: Double? = nil
    var pauseHoldPlayhead: Double? = nil, resumeLowest: Double? = nil
    var clockAdvance = 0.0, sawNativeVideo = false, sawFirstFrame = false
    var previousTickTime: Double? = engine.currentTime, lastAudioPipeline = engine.activeAudioDecoder

    await runTickLoop(ticks: ticks) { tick -> Bool in
        if engine.activeAudioDecoder != lastAudioPipeline { lastAudioPipeline = engine.activeAudioDecoder; print("  audio pipeline now: \(lastAudioPipeline ?? "none")") }
        if resumeAnchor != nil, tick <= 3 { resumeLowest = min(resumeLowest ?? .infinity, engine.currentTime) }
        let tickTime = engine.currentTime
        if let prev = previousTickTime { clockAdvance += max(0, min(tickTime - prev, 2.0)) }
        previousTickTime = tickTime

        var line = fmt("  t=%02d state=%@ phase=%@ cur=%.2f src=%.2f buf=%.2f dur=%.1f rfd=%@",
                       tick, "\(engine.state)", "\(engine.playbackPhase)", engine.currentTime, engine.sourceTime,
                       engine.bufferedPosition, engine.duration, engine.hasFirstFrameReadyForDisplay ? "y" : "n")
        let bitmaps = engine.subtitleCues.compactMap { cue -> Int? in
            guard case .image(let img) = cue.body else { return nil }
            return img.cgImage.bytesPerRow * img.cgImage.height
        }
        if !bitmaps.isEmpty { line += fmt(" bmp=%d/%.1fMB", bitmaps.count, Double(bitmaps.reduce(0, +)) / 1_000_000) }
        sawFirstFrame = sawFirstFrame || engine.hasFirstFrameReadyForDisplay
        sawNativeVideo = sawNativeVideo || (engine.playbackBackend == .native && engine.sourceVideoCodecName != nil)
        if let presentProbe { presentProbe.attachIfNeeded(engine.currentAVPlayerItem); line += " pres=\(presentProbe.drainTick())" }
        if cfg.servedURL, let item = engine.currentAVPlayerItem, ObjectIdentifier(item) != servedURLItem, let asset = item.asset as? AVURLAsset {
            servedURLItem = ObjectIdentifier(item)
            FileHandle.standardOutput.write(Data("  SERVED \(printableURL(asset.url, engine: engineEndpoint(mounted: asset.url, source: cfg.url)))\n".utf8))
        }
        if engine.isLive { line += fmt(" edge=%.2f behind=%.2f atEdge=%@ range=%@", engine.liveEdgeTime, engine.behindLiveSeconds, engine.isAtLiveEdge ? "y" : "n", formatRange(engine.seekableLiveRange)) }
        if let monitor, let end = monitor.lastEndPTS { line += fmt(" alead=%.2f abufs=%d", end - engine.sourceTime, monitor.bufferCount) }
        line += networkTelemetryFragment(engine.liveTelemetry)
        if let picture {
            picture.attachIfNeeded(engine.currentAVPlayerItem)
            if let s = picture.sample() {
                let picSrc = s.pictureSourceTime + picture.sourceOrigin, capErr = picSrc - engine.sourceTime
                line += fmt(" pic=%.3f picItem=%.3f axisErr=%+.3f capErr=%+.3f capFr=%+.2f", picSrc, s.itemTime, s.axisError, capErr, capErr / picture.frameQuantum)
            } else { line += " pic=none" }
        }
        if let frameProbe {
            let ft = frameProbe.drainTick()
            line += " ft=\(ft.frames)\(ft.last.map { fmt(" ftLast=%.3fs", $0.seconds) } ?? "") ftGen=\(ft.generation) ooo=\(ft.outOfOrder)"
            if let tb = engine.softwarePresentationTimebase { line += fmt(" tb=%.3fs", tb.time.seconds) }
            if let size = engine.softwareDisplaySize {
                line += " disp=\(Int(size.width))x\(Int(size.height))"
                observedDisplaySize = size; observedCodedSize = (engine.sourceVideoWidth, engine.sourceVideoHeight)
            }
        }
        print(line)

        if hasCall("ratehold") {
            if tick == 3 { printFmt("  HOSTCALL pause() at rate %.2f", Issue436RateHold.observedRate(engine)); engine.pause() }
            if tick == 5 { print("  HOSTCALL play() (no rate written by the client, which is the point)"); engine.play() }
            if tick >= 6 { let r = Issue436RateHold.observedRate(engine); if rateHoldAfterResume == nil { rateHoldAfterResume = r }; rateHoldAtEnd = r }
        }
        if hasCall("still"), [15, 20, 25].contains(tick) {
            let (target, label): (Double, String) = { () -> (Double, String) in
                switch (tick, engine.isLive) {
                case (15, true): return (max(0, engine.currentTime - 20), "playhead-20")
                case (20, true): return (max(0, engine.currentTime - 5), "playhead-5")
                case (_, true): return (engine.seekableLiveRange?.upperBound ?? engine.currentTime, "edge")
                case (15, false): return (max(0, engine.currentTime - 10.5), "playhead-10.5")
                case (20, false): return (engine.currentTime + 4.5, "playhead+4.5")
                default: return (min(engine.currentTime + 600, max(0, engine.duration - 1)), "past-frontier")
                }
            }()
            if tick == 15 { print("  HOSTCALL supportsCacheBackedStills -> \(engine.supportsCacheBackedStills)") }
            let started = Date()
            let img = engine.isLive ? await engine.liveScrubThumbnail(atSessionSeconds: target, maxWidth: 320) : await engine.scrubThumbnail(atSeconds: target, maxWidth: 320)
            let ms = Int(Date().timeIntervalSince(started) * 1000); stillAttempts += 1
            if let img {
                stillHits += 1; let path = debugOutputPath("aetherctl-still-\(tick).png")
                printFmt("  HOSTCALL still(at: %.2f, %@) -> %dx%d in %d ms  %@", target, label, img.width, img.height, ms, writePNG(img, to: path) ? path : "(png write failed)")
            } else { printFmt("  HOSTCALL still(at: %.2f, %@) -> MISS in %d ms", target, label, ms) }
        }
        if hasCall("seekback"), tick == 15 { let t = max(0, engine.currentTime - 20); printFmt("  HOSTCALL seek(to: %.2f) (currentTime - 20)", t); await engine.seek(to: t) }
        if tick == seekFarTick {
            let t = max(engine.bufferedPosition + 60, engine.duration * 0.85)
            printFmt("  HOSTCALL seek(to: %.2f) (past bufferedPosition %.2f)", t, engine.bufferedPosition); await engine.seek(to: t)
        }
        if hasCall("seekback"), tick == 30 { print("  HOSTCALL seekToLiveEdge()"); await engine.seekToLiveEdge() }
        if hasCall("pausehold") {
            let resumeTick = max(11, ticks - 10)
            if tick == 10 { print("  HOSTCALL pause() and HOLD (resumes at t=\(resumeTick))"); engine.pause(); pauseHoldPlayhead = engine.currentTime }
            if tick > 10, tick < resumeTick {
                let r = engine.clock.seekableLiveRange
                printFmt("    PAUSEHOLD t=%02d playhead=%.2f (moved %+.2f) edge=%.2f window=%@ resident=%.1fs",
                         tick, engine.currentTime, engine.currentTime - (pauseHoldPlayhead ?? 0), engine.clock.liveEdgeTime, formatRange(r, decimals: 1), r.map { $0.upperBound - $0.lowerBound } ?? 0)
            }
            if tick == resumeTick { printFmt("  HOSTCALL play() after the hold (playhead %.2f, moved %+.2f while paused)", engine.currentTime, engine.currentTime - (pauseHoldPlayhead ?? 0)); engine.play() }
        }
        if hasCall("stallclock") {
            if tick == 4 {
                #if DEBUG
                stallClockStalled = engine.stallRendererClockForTesting(); stallClockAtStall = engine.currentTime
                printFmt("  HOSTCALL AE#549 stopped the master clock at %.2f%@", engine.currentTime, stallClockStalled ? "" : " -- NO renderer clock on this backend")
                #else
                stallClockStalled = false; stallClockAtStall = nil
                print("  HOSTCALL stallclock needs a DEBUG build: swift build --product aetherctl")
                #endif
            }
            if tick == 6 { stallClockBeforeResume = engine.currentTime }
            if tick == 7 {
                #if DEBUG
                let rate = engine.rendererClockRateForTesting ?? -1
                #else
                let rate: Float = -1
                #endif
                printFmt("  HOSTCALL play() on the stalled clock (playhead %.2f, rate %.2f)", engine.currentTime, rate); engine.play()
            }
            if tick >= 9 { stallClockAtEnd = engine.currentTime }
        }
        let pauseReload = hasCall("pausereload"), extPlayReload = hasCall("extplayreload")
        if pauseReload || extPlayReload || hasCall("playreload") {
            if (pauseReload || extPlayReload), tick == 6 { print("  HOSTCALL pause()"); engine.pause() }
            if extPlayReload, tick == 8 { print("  HOSTCALL play() straight on the AVPlayer, as AVKit does"); engine.currentAVPlayer?.play() }
            if tick == 10 { printFmt("  HOSTCALL AE#626 forcing the stage-2 reload at %.2f (state=%@)", engine.currentTime, "\(engine.state)"); engine.forceStalledConsumerReloadForTesting() }
            if tick == 13 { recoveryReloadClockAfter = engine.currentTime }
            if tick >= 13 { recoveryReloadClockAtEnd = engine.currentTime }
        }
        if hasCall("pausestart"), tick == 8 { printFmt("  HOSTCALL play() after the start pause (playhead %.2f)", engine.currentTime); engine.play() }
        if hasCall("pauseseek") {
            if tick == 12 { print("  HOSTCALL pause()"); engine.pause() }
            if tick == 15 {
                let target = cfg.seekPattern.first ?? min(engine.currentTime + 20, engine.duration * 0.9)
                printFmt("  HOSTCALL seek(to: %.2f) while paused (stays paused until tick 20)", target); await engine.seek(to: target)
                printFmt("  SEEKLANDED target=%.2f (clock=%.2f, state=%@)", target, engine.currentTime, "\(engine.state)")
            }
            if tick == 20 { print("  HOSTCALL play()"); engine.play() }
        }
        if hasCall("overlapseek"), tick == 8 {
            let tA = engine.duration * 0.25
            overlapVerdicts.append(await seekIntentDrill(engine: engine, label: "A superseded scrub while playing", target: tA, startPlaying: true, expectPlaying: true, extraPrecondition: { supersededSeeks.value > 0 }, duringReposition: { await engine.seek(to: tA) }))
            overlapVerdicts.append(await seekIntentDrill(engine: engine, label: "B pause during the reposition", target: engine.duration * 0.45, startPlaying: true, expectPlaying: false, duringReposition: { engine.pause() }))
            let before = engine.currentTime; engine.play(); try? await Task.sleep(nanoseconds: 2_000_000_000)
            let resumed = engine.currentTime - before; printFmt("    B resume: play() advanced the clock %+.2fs in 2s", resumed)
            if resumed < 0.5 { overlapVerdicts.append("FAIL B resume: play() did not restart the clock") }
            overlapVerdicts.append(await seekIntentDrill(engine: engine, label: "C play during the reposition", target: engine.duration * 0.65, startPlaying: false, expectPlaying: true, duringReposition: { engine.play() }))
        }
        if let seekEvery = cfg.seekEvery, seekEvery > 0, tick > (cfg.seekAfter ?? 10),
           Double(tick).truncatingRemainder(dividingBy: seekEvery) == 0, seekLandings.count < (cfg.seekCount ?? .max) {
            let target: Double
            if cfg.seekPattern.isEmpty { target = max(0, engine.currentTime - 6) }
            else { target = cfg.seekPattern[seekPatternIndex % cfg.seekPattern.count]; seekPatternIndex += 1 }
            printFmt("  SEEKCHURN seek(to: %.2f)", target); presentProbe?.beginDiscontinuity()
            let began = DispatchTime.now(); await engine.seek(to: target)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1e6
            seekLandings.append(ms); presentProbe?.endDiscontinuity()
            printFmt("  SEEKLANDED target=%.2f in %.0fms (clock=%.2f)", target, ms, engine.currentTime)
        }
        if let pick = cfg.subsPick, !subsSelected, tick >= 5 {
            if let m = matchSubtitle(pick) { print("  SELECT subtitle id=\(m.id) codec=\(m.codec) lang=\(m.language ?? "?")"); engine.selectSubtitleTrack(index: m.id); subsSelected = true }
            else if tick == 5 { print("  SELECT subtitle: no track matching '\(pick)' (have: \(engine.subtitleTracks.map(\.codec).joined(separator: ", ")))") }
        }
        if let t = nativeRenderTick, tick == t { print("  HOSTCALL setNativeSubtitleRendering(true)"); engine.setNativeSubtitleRendering(true) }
        if let t = nativeRenderTick, tick == t + 2 { await reportLegibleSelection(engine, "after render on"); await reportServedVTT(engine, "after render on", around: engine.currentTime, source: cfg.url) }
        if let t = lanReloadTick, tick == t {
            print("  HOSTCALL reloadAtCurrentPosition() (AE#955 LAN swap) active=\(engine.activeSubtitleTrackIndex.map(String.init) ?? "nil")")
            do { try await engine.reloadAtCurrentPosition() } catch { print("  reload threw \(error)") }
            print("  AE#955 after reload active=\(engine.activeSubtitleTrackIndex.map(String.init) ?? "nil")")
        }
        if let t = lanReloadTick, tick == t + 4 { await reportLegibleSelection(engine, "after LAN reload"); await reportServedVTT(engine, "after LAN reload", around: engine.currentTime, source: cfg.url) }
        if let t = subsOffTick, tick == t { print("  HOSTCALL subtitles off"); engine.clearSubtitle() }
        if let t = subsOnTick, tick == t, let w = subsOnLang ?? cfg.subsPick, let m = matchSubtitle(w) { print("  HOSTCALL subtitles on id=\(m.id)"); engine.selectSubtitleTrack(index: m.id) }
        if let t = subsOffTick, tick == t + 1 { await reportLegibleSelection(engine, "after off") }
        if let t = subsOnTick, tick == t + 4 { await reportLegibleSelection(engine, "after on"); await reportServedVTT(engine, "after on", around: engine.currentTime, source: cfg.url) }
        return true
    }

    let finalTime = engine.currentTime, endState = engine.state, finalSubs = engine.subtitleTracks, finalActiveSub = engine.activeSubtitleTrackIndex
    let settledSource = "SOURCE codec=\(engine.sourceVideoCodecName ?? "nil") \(engine.sourceVideoWidth)x\(engine.sourceVideoHeight) fmt=\(engine.sourceVideoFormat) stream=\(engine.sourceVideoStreamFormat.map { "\($0)" } ?? "nil")"
    let settledAudio = engine.audioTracks.map { "#\($0.id) \($0.name) codec=\($0.codec) ch=\($0.channels) sr=\($0.sampleRate)\($0.profile.map { " profile=\($0)" } ?? "")\($0.isAtmos ? " atmos" : "")" }.joined(separator: ", ")
    let settledActiveAudio = engine.activeAudioTrackIndex
    if cfg.record != nil { await engine.stopRecording(); print("  RECORD final state: \(engine.recordingState)") }
    let recordingState = engine.recordingState; engine.stop(); tapTask?.cancel()

    print("\n=== PLAY RESULT ===")
    if !seekLandings.isEmpty { let s = seekLandings.sorted(); printFmt("seek landings: n=%d min=%.0fms median=%.0fms max=%.0fms (%@)", s.count, s[0], s[s.count / 2], s[s.count - 1], s.map { fmt("%.0f", $0) }.joined(separator: ", ")) }
    if let monitor { print("audio continuity: \(monitor.summary)") }
    if let presentProbe { presentProbe.stop(); let p = presentProbe.summary(); printFmt("presented frames: total=%d perSecond min/median/max=%d/%d/%d largestGap=%.3fs at %.3fs", p.total, p.min, p.median, p.max, p.largestGap, p.gapAt) }
    if let frameProbe { print("frame times: \(frameProbe.summary())\n\(observedDisplaySize.map { "display size: \(Int($0.width))x\(Int($0.height)) (coded \(observedCodedSize.0)x\(observedCodedSize.1))" } ?? "display size: never published (not the software path, or no frame built)")") }
    if !finalSubs.isEmpty { print("subtitle tracks (* = external): \(finalSubs.map { "#\($0.id) \($0.name)(\($0.language ?? "?"))\($0.isExternal ? "*" : "")" }.joined(separator: ", "))\nactive subtitle: \(finalActiveSub.map(String.init) ?? "none")") }
    print("settled \(settledSource)\naudio tracks: \(settledAudio.isEmpty ? "none" : settledAudio) active=\(settledActiveAudio.map(String.init) ?? "none")\nfinal t=\(fmt("%.2f", finalTime))s state=\(endState) cues=\(obs.cueCount)\nWINDOW \(obs.lastCues.count) cues in the last published window")
    for cue in obs.lastCues { printFmt("  HELD #%d %.2f-%.2f", cue.id, cue.startTime, cue.endTime) }
    #if canImport(AppKit)
    _ = (surfaceWindow, surfaceView)
    #endif

    if case .error(let msg) = endState { return verdict("session ended in error: \(msg)", 2) }
    if hasCall("still") {
        print("#544 scrub stills: \(stillHits) of \(stillAttempts) hit")
        if stillAttempts == 0 { return verdict("#544 drill inconclusive (session ended before the first still tick)", 5) }
        if stillHits == 0 { return verdict("#544 reproduced (the live scrub preview has no frame to show)", 6) }
    }
    if hasCall("ratehold") {
        printFmt("#436 rate hold: requested %.2f, transport reported %.2f after the resume", Issue436RateHold.rate, rateHoldAfterResume ?? -1)
        guard let obsRate = rateHoldAfterResume else { return verdict("#436 drill inconclusive (session ended before the resume tick)", 5) }
        if abs(obsRate - Issue436RateHold.rate) > 0.01 { return verdict("#436 reproduced (the resume discarded the rate)", 4) }
        if let endRate = rateHoldAtEnd, abs(endRate - Issue436RateHold.rate) > 0.01 { return verdict("#436 held across resume but lost later (\(fmt("%.2f", endRate)))", 4) }
    }
    if hasCall("pausereload") || hasCall("playreload") || hasCall("extplayreload") {
        guard let after = recoveryReloadClockAfter, let atEnd = recoveryReloadClockAtEnd else { return verdict("AE#626 drill inconclusive (run it for at least 20 s)", 5) }
        let moved = atEnd - after; printFmt("AE#626 after the reload: %.2f, at the last tick %.2f (%+.2f s), state=%@", after, atEnd, moved, "\(endState)")
        if hasCall("pausereload"), moved > 0.25 { return verdict("AE#626 reproduced (the reload of a paused session played it)", 4) }
        if (hasCall("playreload") || hasCall("extplayreload")), moved <= 0.25 { return verdict("AE#626 regression (the reload of a playing session came back stopped)", 4) }
    }
    if hasCall("stallclock") {
        guard stallClockStalled, let atStall = stallClockAtStall, let beforeResume = stallClockBeforeResume, let atEnd = stallClockAtEnd else { return verdict("AE#549 drill inconclusive (no renderer clock to stall, or session ended before resume)", 5) }
        printFmt("AE#549 stalled clock: %.2f at stall, %.2f before resume, %.2f at last tick", atStall, beforeResume, atEnd)
        if beforeResume > atStall + 0.25 { return verdict("AE#549 drill inconclusive (clock kept running through stall)", 5) }
        if atEnd <= beforeResume + 0.25 { return verdict("AE#549 reproduced (play() could not restart stalled clock)", 4) }
    }
    if hasCall("overlapseek") {
        print("#292 seek-window drills:\n" + (overlapVerdicts.isEmpty ? "  not run (session ended before tick 8)" : overlapVerdicts.map { "  \($0)" }.joined(separator: "\n")))
        if overlapVerdicts.contains(where: { $0.hasPrefix("FAIL") }) { return verdict("#292 reproduced (seek window swallowed a transport call)", 4) }
        if overlapVerdicts.isEmpty || overlapVerdicts.contains(where: { $0.hasPrefix("INCONCLUSIVE") }) { return verdict("#292 drill inconclusive; widen reposition window", 5) }
    }
    if let anchor = resumeAnchor, let lowest = resumeLowest, lowest < anchor - 1.0 { return verdict(fmt("resume clock fell behind its anchor (loaded at %.2fs, read %.2fs)", anchor, lowest), 2) }
    let clockShouldRun = !pausedMount || hasCall("play")
    if clockShouldRun, clockAdvance <= 3.0 {
        if let sw = cfg.audioSwitch { return verdict("clock never left \(fmt("%.2f", finalTime))s after selectAudioTrack(index: \(sw.value)) at +\(sw.delayMilliseconds) ms (state=\(endState))", 2) }
        return verdict("clock did not advance (t=\(fmt("%.2f", finalTime))s, ran \(fmt("%.2f", clockAdvance))s); transport stalled after load", 2)
    }
    if clockShouldRun, sawNativeVideo, !sawFirstFrame { return verdict("clock advanced \(fmt("%.2f", clockAdvance))s but no video frame ever became ready for display (black picture)", 2) }
    if let sw = cfg.audioSwitch { print("audio switch: index=\(sw.value) at +\(sw.delayMilliseconds) ms, clock reached \(fmt("%.2f", finalTime))s") }
    if cfg.subsPick != nil && !subsSelected { return verdict("playback OK but requested subtitle track was never found", 3) }
    if cfg.subsPick != nil && obs.cueCount == 0 { return verdict("playback OK, subtitle track selected, but no cues arrived", 3) }
    if recordingRefused { return verdict("playback OK but the requested recording was refused", 3) }
    if let record = cfg.record {
        switch recordingState {
        case .failed(let failure): return verdict("playback OK but the recording failed: \(failure)", 3)
        case .ended, .recording, .idle:
            guard let bytes = (try? FileManager.default.attributesOfItem(atPath: record.path)[.size] as? Int64) ?? nil, bytes > 0 else { return verdict("playback OK but the recording produced no bytes", 3) }
            print("recording: \(bytes) B at \(record.path)")
        }
    }
    return verdict("OK", 0)
}

// MARK: - Drills & native subtitle inspection helpers

@MainActor
private func seekIntentDrill(
    engine: AetherEngine, label: String, target: Double, startPlaying: Bool, expectPlaying: Bool,
    extraPrecondition: @MainActor () -> Bool = { true }, duringReposition: @MainActor @escaping () async -> Void
) async -> String {
    engine.pause(); engine.play()
    let healClock = engine.currentTime; try? await Task.sleep(nanoseconds: 1_500_000_000)
    if engine.currentTime - healClock < 0.5 { return fmt("INCONCLUSIVE %@: session did not play at drill start (%+.2fs in 1.5s)", label, engine.currentTime - healClock) }
    if !startPlaying { engine.pause(); try? await Task.sleep(nanoseconds: 500_000_000) }
    printFmt("  #292 DRILL %@: from %@, seek(to: %.2f), transport call mid-reposition", label, startPlaying ? "playing" : "paused", target)
    let seekTask = Task { @MainActor in await engine.seek(to: target) }
    await Task.yield(); try? await Task.sleep(nanoseconds: 2_000_000)
    let inWindow = engine.isSeeking; await duringReposition(); _ = await seekTask.value
    let stateAtLanding = engine.state, clockAtLanding = engine.currentTime
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    let advanced = engine.currentTime - clockAtLanding, playing = advanced >= 1.0
    printFmt("    inWindow=%@ landed state=%@ clock=%.2f -> %.2f (%+.2fs in 3s)", inWindow ? "yes" : "NO", "\(stateAtLanding)", clockAtLanding, engine.currentTime, advanced)
    guard inWindow, extraPrecondition() else { return "INCONCLUSIVE \(label): the transport call did not land inside the reposition window" }
    guard playing == expectPlaying else { return fmt("FAIL %@: expected %@, clock advanced %+.2fs", label, expectPlaying ? "playing" : "paused", advanced) }
    guard (stateAtLanding == .playing) == expectPlaying else { return "FAIL \(label): engine reported \(stateAtLanding) over a host that landed \(playing ? "playing" : "paused")" }
    return "PASS \(label)"
}

enum Issue436RateHold {
    static let rate: Float = 1.5
    @MainActor static func observedRate(_ engine: AetherEngine) -> Float {
        if let player = engine.currentAVPlayer { return player.rate }
        if let tb = engine.softwarePresentationTimebase { return Float(CMTimebaseGetRate(tb)) }
        return -1
    }
}

@MainActor
private func reportLegibleSelection(_ engine: AetherEngine, _ label: String) async {
    guard let item = engine.currentAVPlayer?.currentItem else { print("  LEGIBLE \(label): no item"); return }
    guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { print("  LEGIBLE \(label): no legible group"); return }
    let name = item.currentMediaSelection.selectedMediaOption(in: group)?.displayName ?? "none"
    print("  LEGIBLE \(label): selected=\(name) options=\(group.options.count) engineActive=\(engine.activeSubtitleTrackIndex.map(String.init) ?? "nil")")
}

private func vttSeconds(_ s: String) -> Double? {
    let p = s.split(separator: ":").map(String.init)
    guard !p.isEmpty, let last = Double(p.last!) else { return nil }
    return last + (p.count >= 2 ? (Double(p[p.count - 2]) ?? 0) * 60 : 0) + (p.count >= 3 ? (Double(p[p.count - 3]) ?? 0) * 3600 : 0)
}

private func engineEndpoint(mounted: URL, source: URL) -> URL? {
    let host = mounted.host?.lowercased()
    return (mounted != source && (host == "127.0.0.1" || host == "localhost" || host == "::1")) ? mounted : nil
}

private func printableURL(_ url: URL, engine: URL?) -> String {
    (engine.map { url.scheme == $0.scheme && url.host == $0.host && url.port == $0.port } ?? false) ? url.absoluteString : EngineLog.redacted(url.absoluteString)
}

@MainActor
private func reportServedVTT(_ engine: AetherEngine, _ label: String, around playhead: Double, source: URL) async {
    guard let item = engine.currentAVPlayerItem, let asset = item.asset as? AVURLAsset else { print("  VTT \(label): no item"); return }
    let master = asset.url, endpoint = engineEndpoint(mounted: master, source: source)
    func get(_ url: URL) async -> String? { (try? await URLSession.shared.data(from: url)).flatMap { String(data: $0.0, encoding: .utf8) } }
    guard let masterBody = await get(master) else { print("  VTT \(label): master unreachable at \(printableURL(master, engine: endpoint))"); return }
    let wantedName = (try? await item.asset.loadMediaSelectionGroup(for: .legible)).flatMap { item.currentMediaSelection.selectedMediaOption(in: $0)?.displayName }
    let renditions: [(name: String, uri: String)] = masterBody.split(separator: "\n")
        .filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=SUBTITLES") }
        .compactMap { line -> (name: String, uri: String)? in
            func field(_ key: String) -> String? {
                guard let r = line.range(of: "\(key)=\"") else { return nil }
                let rest = line[r.upperBound...]
                return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
            }
            guard let name = field("NAME"), let uri = field("URI") else { return nil }
            return (name, uri)
        }
    guard let pick = renditions.first(where: { $0.name == wantedName }) ?? renditions.first else { print("  VTT \(label): no SUBTITLES rendition in the master"); return }
    let mediaURL = URL(string: pick.uri, relativeTo: master)?.absoluteURL
    guard let mediaURL, let media = await get(mediaURL) else { print("  VTT \(label): \(mediaURL.map { printableURL($0, engine: endpoint) } ?? EngineLog.redacted(pick.uri)) unreachable"); return }
    var offsets: [(name: String, url: URL, start: Double)] = [], acc = 0.0, pending: Double? = nil
    for line in media.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("#EXTINF:") { pending = Double(line.dropFirst(8).split(separator: ",").first ?? "") ?? 0 }
        else if !line.isEmpty, !line.hasPrefix("#"), let u = URL(string: String(line), relativeTo: mediaURL)?.absoluteURL, u.pathExtension == "vtt" {
            offsets.append((u.lastPathComponent, u, acc)); acc += pending ?? 0; pending = nil
        }
    }
    let relative = max(0, playhead), startIndex = offsets.lastIndex(where: { $0.start <= relative }) ?? 0
    var checked = 0, nonEmpty = 0, cues = 0, misplaced = 0, firstMismatch: String? = nil
    for (name, url, start) in offsets[startIndex...] where checked < 8 {
        checked += 1
        guard let body = await get(url) else { continue }
        let c = body.components(separatedBy: "-->").count - 1; cues += c; if c > 0 { nonEmpty += 1 }
        let end = offsets.first(where: { $0.start > start })?.start ?? (start + 4)
        for line in body.split(separator: "\n") where line.contains("-->") {
            guard let t = line.split(separator: " ").first.map(String.init), let cueStart = vttSeconds(t) else { continue }
            if cueStart < start - 1 || cueStart > end + 1 {
                misplaced += 1; if firstMismatch == nil { firstMismatch = fmt("%@ declares [%.1f,%.1f) but carries a cue at %.1f", name, start, end, cueStart) }
            }
            break
        }
    }
    print("  VTT \(label): rendition=\(pick.name) segments=\(checked) nonEmpty=\(nonEmpty) cues=\(cues)\(misplaced > 0 ? " MISPLACED=\(misplaced) \(firstMismatch ?? "")" : "") picked=\(offsets[startIndex...].prefix(2).map(\.name).joined(separator: ",")) of=\(offsets.count) relative=\(fmt("%.1f", relative)) playhead=\(fmt("%.1f", playhead))\(checked > 0 && nonEmpty == 0 ? "   <- a caption box with nothing in it" : "")")
}

private func warmUpTextRecognition() {
    guard let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return }
    ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
    guard let image = ctx.makeImage() else { return }
    let began = Date(), request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
    try? VNImageRequestHandler(cgImage: image).perform([request])
    print("  OCR warm-up: Vision text recognition ready after \(fmt("%.2f", Date().timeIntervalSince(began))) s")
}

private let liveReopenCounter = OSAllocatedUnfairLock(initialState: 0)

func liveReopenURL(_ url: URL, freshening name: String) -> URL? {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    let n = liveReopenCounter.withLock { value -> Int in value += 1; return value }
    var items = parts.queryItems ?? []
    let base = items.first(where: { $0.name == name })?.value ?? ""
    items.removeAll { $0.name == name }; items.append(URLQueryItem(name: name, value: "\(base)r\(n)"))
    parts.queryItems = items; print("  LIVEREOPEN \(name) -> \(base)r\(n)")
    return parts.url
}
