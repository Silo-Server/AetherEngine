import AetherEngine
import Darwin
import Foundation
import os

private func openErr(_ path: String) -> NSError {
    NSError(domain: "aetherctl", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot open \(path)"])
}

// MARK: - customio

struct CustomIOConfig: Sendable {
    var path: String, inMemory = false, forwardOnly = false, audioOnly = false
    var reload = false, switchAudio = false, selectSubs = false, extract = false
    var audioIndex: Int32? = nil, reloadDecodePath: DecodePath? = nil
}

final class FileHandleIOReader: IOReader, @unchecked Sendable {
    private let path: String, data: Data?, handle: FileHandle?, totalSize: Int64, forwardOnly: Bool
    private var position: Int64 = 0
    private let lock = NSLock()
    private static let cancelCounter = OSAllocatedUnfairLock(initialState: 0)
    static var cancelCount: Int { cancelCounter.withLock { $0 } }

    init(path: String, inMemory: Bool, forwardOnly: Bool) throws {
        self.path = path; self.forwardOnly = forwardOnly
        self.totalSize = ((try FileManager.default.attributesOfItem(atPath: path))[.size] as? NSNumber)?.int64Value ?? 0
        if inMemory { self.data = try Data(contentsOf: URL(fileURLWithPath: path)); self.handle = nil }
        else { guard let h = FileHandle(forReadingAtPath: path) else { throw openErr(path) }; self.data = nil; self.handle = h }
    }

    func cancel() { Self.cancelCounter.withLock { $0 += 1 } }
    func makeIndependentReader() -> IOReader? { forwardOnly ? nil : (try? FileHandleIOReader(path: path, inMemory: false, forwardOnly: false)) }
    func close() { try? handle?.close() }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        lock.lock(); defer { lock.unlock() }
        let want = Int(size); guard position >= 0 else { return -1 }
        let chunk: Data
        if let data {
            let start = Int(position); if start >= data.count { return 0 }
            chunk = data.subdata(in: start..<min(start + want, data.count))
        } else if let handle {
            handle.seek(toFileOffset: UInt64(position)); chunk = handle.readData(ofLength: want)
            if chunk.isEmpty { return 0 }
        } else { return -1 }
        chunk.copyBytes(to: buffer, count: chunk.count); position += Int64(chunk.count)
        return Int32(chunk.count)
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        if whence == 0x10000 { return totalSize }
        if forwardOnly { return -1 }
        switch whence {
        case 0: position = max(0, offset)
        case 1: position = max(0, position + offset)
        case 2: position = max(0, totalSize + offset)
        default: return -1
        }
        return position
    }
}

func runCustomIO(_ cfg: CustomIOConfig) -> Int32 {
    installPrintLogHandler()
    let base: String
    switch (cfg.inMemory, cfg.forwardOnly) {
    case (true, true): base = "in-memory + forward-only"
    case (true, false): base = "in-memory"
    case (false, true): base = "forward-only streaming file"
    case (false, false): base = "seekable file"
    }
    print("aetherctl customio: \(cfg.path) (\(base)\(cfg.audioOnly ? " + audio-only" : ""))")
    return runMainActor { await customIOSmokeTest(cfg) }
}

@MainActor
private func customIOSmokeTest(_ cfg: CustomIOConfig) async -> Int32 {
    let reader: FileHandleIOReader
    do { reader = try FileHandleIOReader(path: cfg.path, inMemory: cfg.inMemory, forwardOnly: cfg.forwardOnly) } catch {
        print("VERDICT: custom source failed: reader init error: \(error.localizedDescription)"); return 1
    }
    guard let engine = makeEngine(failurePrefix: "VERDICT: custom source failed: engine init error") else { return 1 }
    func stopVerdict(_ msg: String, _ code: Int32) -> Int32 { print("VERDICT: \(msg)"); engine.stop(); return code }

    var options = LoadOptions(); options.suppressDisplayCriteria = true; options.audioOnly = cfg.audioOnly
    do {
        _ = try await engine.load(source: .custom(reader), options: options, audioSourceStreamIndex: cfg.audioIndex)
        if let idx = cfg.audioIndex {
            print("  AUDIOPICK requested=\(idx) active=\(engine.activeAudioTrackIndex.map(String.init) ?? "none") tracks=\(engine.audioTracks.map { "\($0.id):\($0.language ?? "und")" })")
        }
    } catch { return stopVerdict("custom source failed: load error: \(error.localizedDescription)", 1) }

    let postState = engine.state, postTime = engine.currentTime
    printFmt("  post-load state=%@ t=%.2fs dur=%.2fs", "\(postState)", postTime, engine.duration)
    if case .playing = postState { printFmt("VERDICT: custom source playing. currentTime=%.2fs", postTime) }
    else if case .error(let msg) = postState { return stopVerdict("custom source failed: \(msg)", 1) }
    else {
        var reached = false, errMsg: String? = nil
        await runTickLoop(ticks: 8) { _ -> Bool in
            let t = engine.currentTime, st = engine.state; printFmt("  state=%@ t=%.2fs", "\(st)", t)
            switch st {
            case .playing: printFmt("VERDICT: custom source playing. currentTime=%.2fs", t); reached = true; return false
            case .error(let m): errMsg = m; return false
            default: return true
            }
        }
        if let errMsg { return stopVerdict("custom source failed: \(errMsg)", 1) }
        if !reached { return stopVerdict("custom source timed out after 8s (state=\(engine.state), t=\(fmt("%.2f", engine.currentTime))s)", 1) }
    }

    if cfg.reload {
        let bBack = engine.playbackBackend, bPos = engine.currentTime
        do {
            if let p = cfg.reloadDecodePath {
                printFmt("  RELOAD applying preferredDecodePath=%@: playhead=%.2fs backend=%@", p.rawValue, bPos, "\(bBack)")
                try await engine.reloadAtCurrentPosition { $0.preferredDecodePath = p }
            } else { try await engine.reloadAtCurrentPosition() }
        } catch {
            guard cfg.reloadDecodePath != nil else { return stopVerdict("reload threw: \(error.localizedDescription)", 5) }
            print("  REFUSED: \(error.localizedDescription)")
            printFmt("  REFUSED state=%@ backend=%@ playhead=%.2fs (was %.2fs) decoder=%@", "\(engine.state)", "\(engine.playbackBackend)", engine.currentTime, bPos, engine.activeVideoDecoder ?? "nil")
            if case .playing = engine.state, engine.playbackBackend == bBack { return stopVerdict("correction refused, session untouched and still playing", 0) }
            return stopVerdict("correction refused but the session did not survive it", 5)
        }
        try? await Task.sleep(nanoseconds: 600_000_000)
        if cfg.reloadDecodePath != nil { printFmt("  RELOAD done: playhead %.2fs -> %.2fs, backend %@ -> %@, decoder=%@", bPos, engine.currentTime, "\(bBack)", "\(engine.playbackBackend)", engine.activeVideoDecoder ?? "nil") }
        guard case .playing = engine.state else { return stopVerdict("reload left state \(engine.state)", 5) }
        print("VERDICT: reload OK, still playing")
    }
    if cfg.switchAudio {
        let cur = engine.activeAudioTrackIndex
        guard let target = engine.audioTracks.map(\.id).first(where: { $0 != cur }) else {
            return stopVerdict("switch-audio: no second audio track to switch to (tracks=\(engine.audioTracks.map(\.id)), active=\(String(describing: cur)))", 6)
        }
        engine.selectAudioTrack(index: target); try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard case .playing = engine.state else { return stopVerdict("audio switch left state \(engine.state)", 6) }
        print("VERDICT: audio switch OK to id=\(target), still playing (was \(String(describing: cur)))")
    }
    if cfg.selectSubs {
        guard let subID = engine.subtitleTracks.first?.id else { return stopVerdict("select-subs: no subtitle tracks in source", 7) }
        engine.selectSubtitleTrack(index: subID); try? await Task.sleep(nanoseconds: 2_000_000_000)
        let cues = engine.subtitleCues.count
        print("VERDICT: subtitle select id=\(subID), cues=\(cues) active=\(engine.isSubtitleActive)")
        if cues == 0 { return stopVerdict("select-subs FAILED: no cues produced", 7) }
    }
    if cfg.extract {
        guard let fx = engine.makeFrameExtractor() else { return stopVerdict("makeFrameExtractor returned nil", 8) }
        if let img = await fx.thumbnail(at: 1.0, maxWidth: 320) { print("VERDICT: extract OK, image \(img.width)x\(img.height)") }
        else { await fx.shutdown(); return stopVerdict("extract returned nil image", 8) }
        await fx.shutdown()
    }
    engine.stop(); try? await Task.sleep(nanoseconds: 3_500_000_000)
    print("cancel() override invocations: \(FileHandleIOReader.cancelCount)")
    return 0
}

// MARK: - customio --live (AE#445 / AE#460 / AE#1117)

enum HostCarryTrim: String, Sendable { case none, removeFirst, subdata }
enum ReaderAxis: String, Sendable { case absolute, join, mismatched }

struct LiveSpoolConfig: Sendable {
    var path: String, seconds = 720.0, rateKbps = 8000, dvrWindow: Double? = nil
    var reportsSize = false, wraps = true, mallocCensus = false, foundationReader = false
    var carryTrim: HostCarryTrim = .none, reloadAt: Double? = nil, cancelLatches = false
    var reloadDecodePath: DecodePath? = nil, axis: ReaderAxis = .absolute, joinOffsetMB = 4
    var vodDeclaredSeconds: Double? = nil, seekDuringLoad: Double? = nil, playDuringLoad = false
}

final class PacedLiveSpoolIOReader: IOReader, @unchecked Sendable {
    private let path: String, handle: FileHandle?, fd: Int32, fileSize: Int64, rateBytesPerSecond: Double
    private let reportsSize: Bool, wraps: Bool, axis: ReaderAxis, joinOffset: Int64, cancelLatches: Bool, carryTrim: HostCarryTrim
    private let lock = NSLock()
    private var position: Int64, released: Int64 = 0, startTime = Date(), cancelEpoch = 0, latched = false, carry = Data()
    private(set) var bytesRead: Int64 = 0, maxLookbackBytes: Int64 = 0, seekCount = 0, carryCount = 0, carryStartIndex = 0
    var logicalPosition: Int64 { lock.withLock { position } }
    var releasedBytes: Int64 { lock.withLock { released } }

    init(path: String, rateKbps: Int, reportsSize: Bool, wraps: Bool, foundationRead: Bool = false,
         carryTrim: HostCarryTrim = .none, cancelLatches: Bool = false, axis: ReaderAxis = .absolute, joinOffsetBytes: Int64 = 0) throws {
        self.path = path; self.carryTrim = carryTrim; self.cancelLatches = cancelLatches; self.axis = axis
        self.joinOffset = axis == .absolute ? 0 : joinOffsetBytes; self.position = self.joinOffset
        self.fileSize = ((try FileManager.default.attributesOfItem(atPath: path))[.size] as? NSNumber)?.int64Value ?? 0
        if foundationRead { guard let h = FileHandle(forReadingAtPath: path) else { throw openErr(path) }; self.handle = h; self.fd = -1 }
        else { let d = open(path, O_RDONLY); guard d >= 0 else { throw openErr(path) }; self.handle = nil; self.fd = d }
        self.rateBytesPerSecond = Double(rateKbps) * 1000.0 / 8.0; self.reportsSize = reportsSize; self.wraps = wraps
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        let want = Int(size), epoch = lock.withLock { cancelEpoch }, releaseChunk: Int64 = 32 * 1024
        while true {
            lock.lock()
            if latched || cancelEpoch != epoch { lock.unlock(); return -1 }
            let earned = Int64(Date().timeIntervalSince(startTime) * rateBytesPerSecond) / releaseChunk * releaseChunk
            released = min(joinOffset + earned, wraps ? .max : fileSize)
            let available = released - position
            if available > 0 {
                let n = min(want, Int(min(available, Int64(want)))), offset = wraps ? position % fileSize : position
                let contiguous = Int(min(Int64(n), fileSize - offset)), got: Int
                if let handle {
                    handle.seek(toFileOffset: UInt64(offset)); let chunk = handle.readData(ofLength: contiguous)
                    if chunk.isEmpty { lock.unlock(); return 0 }
                    chunk.copyBytes(to: buffer, count: chunk.count); got = chunk.count
                } else {
                    got = pread(fd, buffer, contiguous, off_t(offset)); if got <= 0 { lock.unlock(); return Int32(got) }
                }
                position += Int64(got); bytesRead += Int64(got)
                if carryTrim != .none, got > 0 {
                    carry.append(buffer, count: got)
                    let consumable = (carry.count / 188) * 188
                    if consumable > 0 {
                        if carryTrim == .removeFirst { carry.removeFirst(consumable) }
                        else if carryTrim == .subdata { carry = carry.subdata(in: consumable..<carry.count) }
                    }
                    carryCount = carry.count; carryStartIndex = carry.startIndex
                }
                lock.unlock(); return Int32(got)
            }
            if !wraps && position >= fileSize { lock.unlock(); return 0 }
            lock.unlock(); usleep(20_000)
        }
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        if whence == 0x10000 { return reportsSize ? fileSize : -1 }
        let base = axis == .absolute ? 0 : joinOffset
        switch whence {
        case 0: position = max(base, base + offset)
        case 1: position = max(base, position + offset)
        case 2: return -1
        default: return -1
        }
        seekCount += 1; maxLookbackBytes = max(maxLookbackBytes, released - position)
        return axis == .join ? position - joinOffset : position
    }

    func cancel() {
        let n = lock.withLock { () -> Int in cancelEpoch += 1; if cancelLatches { latched = true }; return cancelEpoch }
        printFmt("  READER cancel() #%d at t=%.0fs", n, Date().timeIntervalSince(startTime))
    }

    func makeIndependentReader() -> IOReader? {
        try? PacedLiveSpoolIOReader(path: path, rateKbps: Int(rateBytesPerSecond * 8.0 / 1000.0), reportsSize: reportsSize,
                                    wraps: wraps, foundationRead: handle != nil, carryTrim: carryTrim, cancelLatches: cancelLatches,
                                    axis: axis, joinOffsetBytes: joinOffset)
    }
    var discImageProbeEnabled: Bool { false }
    func close() { try? handle?.close(); if fd >= 0 { Darwin.close(fd) } }
}

func runCustomLiveSpool(_ cfg: LiveSpoolConfig) -> Int32 {
    installPrintLogHandler()
    if cfg.mallocCensus { AetherEngine.setLargeAllocationCensusEnabled(true, triggerThresholdMB: 32, triggerPollHz: 8, triggerCaptureCap: 0) }
    print("aetherctl customio --live: \(cfg.path) (rate=\(cfg.rateKbps) kbit/s seconds=\(cfg.seconds) dvrWindow=\(cfg.dvrWindow.map { String($0) } ?? "nil") size=\(cfg.reportsSize ? "reported" : "unknown") wrap=\(cfg.wraps) census=\(cfg.mallocCensus) reader=\(cfg.foundationReader ? "foundation" : "posix") hostCarry=\(cfg.carryTrim.rawValue) cancel=\(cfg.cancelLatches ? "latches" : "unblocks") axis=\(cfg.axis.rawValue)\(cfg.axis == .absolute ? "" : " join=\(cfg.joinOffsetMB)MB")\(cfg.vodDeclaredSeconds.map { fmt(" vodSequential=%.0fs", $0) } ?? ""))")
    return runMainActor { await customLiveSpoolRun(cfg) }
}

@MainActor
private func customLiveSpoolRun(_ cfg: LiveSpoolConfig) async -> Int32 {
    let reader: PacedLiveSpoolIOReader
    do {
        reader = try PacedLiveSpoolIOReader(path: cfg.path, rateKbps: cfg.rateKbps, reportsSize: cfg.reportsSize, wraps: cfg.wraps,
                                            foundationRead: cfg.foundationReader, carryTrim: cfg.carryTrim, cancelLatches: cfg.cancelLatches,
                                            axis: cfg.axis, joinOffsetBytes: Int64(cfg.joinOffsetMB) * 1_048_576)
    } catch { print("VERDICT: reader init failed: \(error.localizedDescription)"); return 1 }
    guard let engine = makeEngine(failurePrefix: "VERDICT: engine init failed") else { return 1 }

    var options = LoadOptions(); options.suppressDisplayCriteria = true
    if let vodSec = cfg.vodDeclaredSeconds { options.isLive = false; options.sequentialOrigin = true; options.declaredDurationSeconds = vodSec }
    else { options.isLive = true; options.dvrWindowSeconds = cfg.dvrWindow }

    if let target = cfg.seekDuringLoad {
        Task { @MainActor in
            for _ in 0..<200 { if engine.state == .loading { break }; try? await Task.sleep(nanoseconds: 5_000_000) }
            guard engine.state == .loading else { print("  SEEK during load skipped: never read .loading (state=\(engine.state))"); return }
            printFmt("  SEEK during load to %.2fs", target); await engine.seek(to: target)
        }
    }
    if cfg.playDuringLoad {
        Task { @MainActor in
            for _ in 0..<200 { if engine.state == .loading { break }; try? await Task.sleep(nanoseconds: 5_000_000) }
            var presses = 0, last = ""; let start = Date()
            while Date().timeIntervalSince(start) < 8 {
                let line = fmt("currentTime=%.3fs duration=%.3fs state=%@", engine.currentTime, engine.duration, "\(engine.state)")
                let atEnd = engine.duration > 0 && engine.currentTime >= engine.duration - 0.5
                if line != last && (atEnd || engine.state == .loading || last.isEmpty || !last.hasSuffix("state=\(engine.state)")) {
                    print(fmt("  CLOCK t=%.2fs ", Date().timeIntervalSince(start)) + line + (atEnd ? " AT-END" : ""))
                }
                last = line; if engine.state == .loading { presses += 1; engine.play() }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            print("  PLAY during load: \(presses) presses, state now \(engine.state)")
        }
    }
    do { _ = try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options) } catch {
        print("VERDICT: load failed: \(error.localizedDescription)"); engine.stop(); return 1
    }

    let reloadReport = UncheckedBox<String?>(nil)
    if let reloadAt = cfg.reloadAt {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(reloadAt * 1_000_000_000))
            let bPos = engine.currentTime, bCur = reader.logicalPosition, bEdge = reader.releasedBytes, bBack = engine.playbackBackend
            printFmt("  RELOAD at t=%.0fs: playhead=%.2fs cursor=%.1fMB edge=%.1fMB backend=%@", reloadAt, bPos, Double(bCur) / 1_048_576, Double(bEdge) / 1_048_576, "\(bBack)")
            do {
                if let p = cfg.reloadDecodePath { try await engine.reloadAtCurrentPosition { $0.preferredDecodePath = p } }
                else { try await engine.reloadAtCurrentPosition { $0.httpHeaders["X-Aether-Probe"] = "1" } }
                print("  RELOAD returned without throwing, state=\(engine.state)")
            } catch { reloadReport.value = "threw \(error), state=\(engine.state)"; print("  RELOAD threw: \(error), state=\(engine.state)"); return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            reloadReport.value = fmt("playhead %.2fs -> %.2fs, reader cursor %.1f -> %.1f MB, edge %.1f -> %.1f MB, backend %@ -> %@",
                                     bPos, engine.currentTime, Double(bCur) / 1_048_576, Double(reader.logicalPosition) / 1_048_576,
                                     Double(bEdge) / 1_048_576, Double(reader.releasedBytes) / 1_048_576, "\(bBack)", "\(engine.playbackBackend)")
            print("  RELOAD done: \(reloadReport.value ?? "")")
        }
    }

    let start = Date()
    var firstSample: (t: Double, footprint: Int, srcBytes: Int64)? = nil, lastSample: (t: Double, footprint: Int, srcBytes: Int64)? = nil
    while Date().timeIntervalSince(start) < cfg.seconds {
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        let elapsed = Date().timeIntervalSince(start), fp = Int(physFootprintBytes() / 1_048_576), srcMB = Double(reader.bytesRead) / 1_048_576.0
        if elapsed >= 60, firstSample == nil { firstSample = (elapsed, fp, reader.bytesRead) }
        lastSample = (elapsed, fp, reader.bytesRead)
        let slope = firstSample.map { f -> String in let dt = elapsed - f.t; return dt > 1 ? fmt("%.2f", Double(fp - f.footprint) / dt) : "n/a" } ?? "n/a"
        let carryLine = cfg.carryTrim == .none ? "" : fmt(" carryCount=%dB carryStart=%.1fMB", reader.carryCount, Double(reader.carryStartIndex) / 1_048_576.0)
        printFmt("  t=%.0fs state=%@ pos=%.2fs physFP=%dMB srcMB=%.1f growthMBps=%@%@", elapsed, "\(engine.state)", engine.currentTime, fp, srcMB, slope, carryLine)
        if case .error(let msg) = engine.state { print("VERDICT: session errored: \(msg)"); engine.stop(); return 1 }
    }

    if let line = reloadReport.value { print("RELOAD: \(line)") }
    let srcMBps = Double(cfg.rateKbps) * 1000.0 / 8.0 / 1_048_576.0, lookbackMB = Double(reader.maxLookbackBytes) / 1_048_576.0
    printFmt("LOOKBACK: %d seeks, deepest reach-back %.1f MB behind the live edge (%.0f s of source at this rate)", reader.seekCount, lookbackMB, lookbackMB / srcMBps)
    if cfg.carryTrim != .none {
        let reading = reader.carryStartIndex > (1 << 20) ? "riding a backing store that large" : "re-based, so the allocation is the count"
        printFmt("HOST CARRY (%@): count=%dB, slice lower bound %.1f MB: %@.", cfg.carryTrim.rawValue, reader.carryCount, Double(reader.carryStartIndex) / 1_048_576.0, reading)
    }
    if let f = firstSample, let l = lastSample, l.t - f.t > 30 {
        let growth = Double(l.footprint - f.footprint) / (l.t - f.t), readMBps = Double(l.srcBytes - f.srcBytes) / 1_048_576.0 / (l.t - f.t)
        let base = cfg.vodDeclaredSeconds == nil ? srcMBps : readMBps
        printFmt("VERDICT: physFP %d -> %d MB over %.0fs = %.2f MB/s (source mux rate %.2f MB/s, read %.2f MB/s, retention ratio %.2f)",
                 f.footprint, l.footprint, l.t - f.t, growth, srcMBps, readMBps, base > 0 ? growth / base : 0)
    } else { print("VERDICT: run too short to state a slope (need > 90s)") }
    engine.stop(); try? await Task.sleep(nanoseconds: 2_000_000_000)
    return 0
}
