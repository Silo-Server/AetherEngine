import AetherEngine
import Darwin
import Foundation
import os

private let hlsTSPacketSize = 188
private let hlsSlowRefreshDelay: Double = 8.0

// MARK: - hlsfixture

func runHLSFixture(args: [String]) -> Int32 {
    var cli = CLIArgs(args)
    let segmentsDir = cli.string("--segments-dir")
    guard segmentsDir != nil || (!cli.rest.isEmpty && !cli.rest[0].hasPrefix("-")) else {
        print("ERROR: hlsfixture requires <input.ts> as first argument (or --segments-dir <dir>)")
        print("Usage: aetherctl hlsfixture (<input.ts> | --segments-dir <dir>) [--port N] [--segment-seconds N] [--target-duration N] [--window N] [--master] [--codecs STR] [--resolution WxH] [--discontinuity-at N] [--slow-refresh] [--drop-segment N] [--encrypted] [--fmp4] [--self-test]")
        return 64
    }
    let inputPath = segmentsDir == nil ? cli.rest.removeFirst() : ""
    let port = cli.int("--port") ?? 8090
    let segSeconds = cli.int("--segment-seconds") ?? 4
    guard segSeconds >= 1 else { print("ERROR: --segment-seconds must be >= 1 (got \(segSeconds))"); return 64 }
    let advertisedTD = cli.int("--target-duration")
    let windowSegs = cli.int("--window") ?? 6
    let discAt = cli.int("--discontinuity-at"), dropSeg = cli.int("--drop-segment"), recordingBacklog = cli.int("--recording-backlog")
    if let td = advertisedTD, td < segSeconds {
        print("ERROR: --target-duration must be >= --segment-seconds (HLS requires TD >= ceil(max EXTINF)); got \(td) < \(segSeconds)")
        return 64
    }
    guard windowSegs >= 3 else { print("ERROR: --window must be >= 3 (got \(windowSegs))"); return 64 }

    let withMaster = cli.flag("--master"), codecs = cli.string("--codecs"), resolution = cli.string("--resolution")
    let slowRefresh = cli.flag("--slow-refresh"), encrypted = cli.flag("--encrypted"), fmp4 = cli.flag("--fmp4")
    let selfTest = cli.flag("--self-test")
    let requiredHeader = cli.string("--require-header").map { parseHeaderSpec($0, flagName: "--require-header") }
    let redirectEntry = cli.flag("--redirect-entry"), redirectHost = cli.string("--redirect-host") ?? "localhost"
    let redirectPort = cli.int("--redirect-port").flatMap { UInt16(exactly: $0) }
    let mediaOrigin = cli.string("--media-origin"), denyStatus = cli.int("--deny-status") ?? 403
    let denySegments = cli.flag("--deny-segments-only"), denyUserAgent = cli.string("--deny-user-agent")
    if !cli.rest.isEmpty { print("WARNING: unknown arguments: \(cli.rest.joined(separator: " "))") }

    let slices: [[UInt8]]
    do { slices = try segmentsDir.map { try loadSegments(directory: $0) } ?? loadAndSlice(path: inputPath) } catch {
        print("ERROR: \(error.localizedDescription)"); return 1
    }
    print("[HLSFixture] slices=\(slices.count) segmentSeconds=\(segSeconds) advertisedTD=\(advertisedTD ?? segSeconds) window=\(windowSegs)\(segmentsDir == nil ? "" : " (pre-cut segments)")")
    guard let preferredPort = UInt16(exactly: port) else { print("ERROR: --port must be 0-65535 (got \(port))"); return 64 }

    let server = HLSFixtureServer(config: HLSFixtureConfig(
        slices: slices, segmentSeconds: segSeconds, targetDurationSeconds: advertisedTD, windowSegments: windowSegs,
        withMaster: withMaster, codecs: codecs, resolution: resolution, discontinuityAt: discAt, slowRefresh: slowRefresh,
        dropSegment: dropSeg, encrypted: encrypted, fmp4: fmp4, requiredHeader: requiredHeader, denyStatus: denyStatus,
        denyUserAgentSubstring: denyUserAgent, enforceOnSegmentsOnly: denySegments,
        redirectEntryToHost: redirectEntry ? redirectHost : nil, redirectEntryToPort: redirectPort,
        absoluteMediaOrigin: mediaOrigin, recordingBacklogSegments: recordingBacklog.map { max(0, $0) }
    ))
    let listenPort: UInt16
    do { listenPort = try server.start(preferredPort: preferredPort) } catch {
        print("ERROR: server start failed: \(error.localizedDescription)"); return 1
    }
    let entryURL = "http://127.0.0.1:\(listenPort)/\(redirectEntry ? "entry.m3u8" : (withMaster ? "master.m3u8" : "media.m3u8"))"
    if let h = requiredHeader { print("[HLSFixture] requiring header \(h.name): \(h.value) (403 otherwise)") }
    if redirectEntry { print("[HLSFixture] /entry.m3u8 302s to host \(redirectHost) (cross-origin hop)") }
    print(entryURL)

    if selfTest {
        return runHLSFixtureSelfTest(entryURL: entryURL, server: server, headers: requiredHeader.map { [$0.name: $0.value] } ?? [:])
    }
    parkUntilSIGINT { server.stop() }
}

private func runHLSFixtureSelfTest(entryURL: String, server: HLSFixtureServer, headers: [String: String] = [:]) -> Int32 {
    defer { server.stop() }
    guard let url = URL(string: entryURL) else { print("FAIL internal: could not build URL from \(entryURL)"); return 1 }
    let reader = HLSLiveIngestReader(playlistURL: url, httpHeaders: headers)
    defer { reader.close() }
    let target = 5 * 1024 * 1024, bufSize = 65536
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
    defer { buf.deallocate() }
    var total = 0, firstByte: UInt8? = nil
    while total < target {
        let n = reader.read(buf, size: Int32(bufSize))
        if n < 0 { print("FAIL \(reader.terminalError.map { "\($0)" } ?? "unknown")"); return 1 }
        if n == 0 { print("FAIL eof"); return 1 }
        if firstByte == nil { firstByte = buf[0] }
        total += Int(n)
    }
    if firstByte == 0x47 { print("OK \(total) bytes (TS sync ok)"); return 0 }
    print("FAIL first byte 0x\(String(firstByte ?? 0, radix: 16)) not 0x47 (TS sync failed)")
    return 1
}

// MARK: - hlslive (SSAI discontinuity repro)

func runHLSLiveRepro(args: [String]) -> Int32 {
    var cli = CLIArgs(args)
    guard let segList = cli.string("--segments") else { print("ERROR: hlslive requires --segments a.ts,b.ts,c.ts"); return 64 }
    let paths = segList.split(separator: ",").map(String.init)
    guard !paths.isEmpty else { print("ERROR: hlslive requires at least one segment in --segments"); return 64 }
    let seconds = cli.int("--seconds", in: 0...Int(maxRunSeconds)) ?? 40
    let segSeconds = cli.int("--segment-seconds", in: 1...3600) ?? 5
    let discFlag = cli.string("--disc")

    var slices: [[UInt8]] = []
    for p in paths {
        guard let raw = try? Data(contentsOf: URL(fileURLWithPath: p)) else { print("ERROR: cannot read \(p)"); return 1 }
        let aligned = (raw.count / hlsTSPacketSize) * hlsTSPacketSize
        guard aligned > 0 else { print("ERROR: \(p) too small / not TS"); return 1 }
        slices.append([UInt8](raw.prefix(aligned)))
    }
    var discSet: Set<Int> = []
    if let discFlag { for s in discFlag.split(separator: ",") { if let i = Int(s) { discSet.insert(i) } } }
    else { for i in 1..<paths.count where paths[i] != paths[i - 1] { discSet.insert(i) } }
    print("[hlslive] segments=\(paths.count) discontinuities=\(discSet.sorted()) segSeconds=\(segSeconds) seconds=\(seconds)")

    let server = HLSFixtureServer(config: HLSFixtureConfig(
        slices: slices, segmentSeconds: segSeconds, withMaster: false, discontinuityAt: nil,
        slowRefresh: false, dropSegment: nil, encrypted: false, fmp4: false, discontinuityIndices: discSet
    ))
    let listenPort: UInt16
    do { listenPort = try server.start(preferredPort: 8091) } catch { print("ERROR: server start: \(error)"); return 1 }
    let entryURL = "http://127.0.0.1:\(listenPort)/media.m3u8"
    print("[hlslive] serving \(entryURL)")
    installPrintLogHandler()
    return runMainActor {
        defer { server.stop() }
        guard let url = URL(string: entryURL),
              let engine = makeEngine(failurePrefix: "VERDICT: engine init failed") else { return 1 }
        var options = LoadOptions(isLive: true); options.suppressDisplayCriteria = true
        do { _ = try await engine.load(source: .custom(HLSLiveIngestReader(playlistURL: url), formatHint: "mpegts"), options: options) } catch {
            print("VERDICT: load failed: \(error)"); engine.stop(); return 1
        }
        print("  post-load state=\(engine.state) isLive=\(engine.isLive)")
        var failed = false
        for tick in 0..<seconds {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if case .error(let m) = engine.state { print("VERDICT: engine error at t=\(tick)s: \(m)"); failed = true; break }
        }
        if !failed { print("VERDICT: ran \(seconds)s, see seg-N finalize log above for cut continuity") }
        engine.stop()
        try? await Task.sleep(nanoseconds: 500_000_000)
        return failed ? 1 : 0
    }
}

// MARK: - Segment loading & HTTP server

private func loadSegments(directory: String) throws -> [[UInt8]] {
    let names = try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasSuffix(".ts") }.sorted { a, b -> Bool in
        let na = Int(a.filter(\.isNumber)) ?? 0, nb = Int(b.filter(\.isNumber)) ?? 0
        return na == nb ? a < b : na < nb
    }
    guard !names.isEmpty else {
        throw NSError(domain: "HLSFixture", code: 5, userInfo: [NSLocalizedDescriptionKey: "no .ts files in \(directory)"])
    }
    return try names.map { [UInt8](try Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent($0))) }
}

private func loadAndSlice(path: String) throws -> [[UInt8]] {
    guard FileManager.default.fileExists(atPath: path) else {
        throw NSError(domain: "HLSFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "file not found: \(path)"])
    }
    let raw = try Data(contentsOf: URL(fileURLWithPath: path))
    guard raw.count >= hlsTSPacketSize else {
        throw NSError(domain: "HLSFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "file too small (\(raw.count) bytes); need at least 188"])
    }
    guard raw.count % hlsTSPacketSize == 0 else {
        throw NSError(domain: "HLSFixture", code: 3, userInfo: [NSLocalizedDescriptionKey: "file size \(raw.count) is not a multiple of 188; not a raw MPEG-TS"])
    }
    let rawChunk = (1024 * 1024) - ((1024 * 1024) % hlsTSPacketSize)
    let chunkSize = max(hlsTSPacketSize, rawChunk <= raw.count ? rawChunk : raw.count)
    var slices: [[UInt8]] = [], offset = 0
    while offset < raw.count {
        let aligned = (min(offset + chunkSize, raw.count) - offset) / hlsTSPacketSize * hlsTSPacketSize
        if aligned <= 0 { break }
        slices.append([UInt8](raw[offset..<(offset + aligned)])); offset += aligned
    }
    guard !slices.isEmpty else {
        throw NSError(domain: "HLSFixture", code: 4, userInfo: [NSLocalizedDescriptionKey: "slicing produced zero chunks"])
    }
    return slices
}

struct HLSFixtureConfig: Sendable {
    let slices: [[UInt8]], segmentSeconds: Int
    var targetDurationSeconds: Int? = nil, windowSegments: Int = 6
    let withMaster: Bool
    var codecs: String? = nil, resolution: String? = nil
    let discontinuityAt: Int?, slowRefresh: Bool, dropSegment: Int?, encrypted: Bool, fmp4: Bool
    var discontinuityIndices: Set<Int> = []
    var requiredHeader: (name: String, value: String)? = nil
    var denyStatus: Int = 403, denyUserAgentSubstring: String? = nil, enforceOnSegmentsOnly: Bool = false
    var redirectEntryToHost: String? = nil, redirectEntryToPort: UInt16? = nil
    var absoluteMediaOrigin: String? = nil, recordingBacklogSegments: Int? = nil
}

final class HLSFixtureServer: @unchecked Sendable {
    private let config: HLSFixtureConfig
    private let server = FixtureHTTPServer(tag: "HLSFixture", queuePrefix: "com.aetherengine.hlsfixture")
    private let startTime = OSAllocatedUnfairLock(initialState: Date())

    init(config: HLSFixtureConfig) { self.config = config }

    func start(preferredPort: UInt16) throws -> UInt16 {
        startTime.withLock { s -> Void in s = Date() }
        return try server.start(preferredPort: preferredPort, fallbackToEphemeral: true) { [weak self] fd in self?.serve(fd) }
    }
    func stop() { server.stop() }

    private func serve(_ fd: Int32) {
        guard let req = FixtureHTTPServer.readRequest(fd) else { return }
        let path = req.path, headers = req.headers
        if let denied = config.denyUserAgentSubstring, let ua = headers["user-agent"], ua.contains(denied) {
            print("[HLSFixture] REQ \(path) host=\(headers["host"] ?? "?") ua=\(ua) -> \(config.denyStatus) (denied user agent)")
            FixtureHTTPServer.sendDenied(fd: fd, status: config.denyStatus); return
        }
        var authVerdict = ""
        if let required = config.requiredHeader, !config.enforceOnSegmentsOnly || path.hasSuffix(".ts") {
            let seen = headers[required.name.lowercased()]
            authVerdict = seen == required.value ? " auth=ok" : " auth=MISSING"
            if seen != required.value {
                print("[HLSFixture] REQ \(path) host=\(headers["host"] ?? "?")\(authVerdict) -> \(config.denyStatus)\(seen == nil ? "" : " (got '\(seen!)')")")
                FixtureHTTPServer.sendDenied(fd: fd, status: config.denyStatus); return
            }
        }
        print("[HLSFixture] REQ \(path) host=\(headers["host"] ?? "?")\(authVerdict)")

        if let redirectHost = config.redirectEntryToHost, path == "/entry.m3u8" {
            let target = "http://\(redirectHost):\(config.redirectEntryToPort ?? server.port)/\(config.withMaster ? "master.m3u8" : "media.m3u8")"
            print("[HLSFixture] 302 /entry.m3u8 -> \(target)")
            FixtureHTTPServer.send302(fd: fd, location: target); return
        }
        switch path {
        case "/master.m3u8" where config.withMaster:
            FixtureHTTPServer.send200(fd: fd, contentType: "application/vnd.apple.mpegurl", text: masterPlaylist())
        case "/low.m3u8":
            FixtureHTTPServer.send404(fd: fd)
        case "/media.m3u8":
            if config.slowRefresh { Thread.sleep(forTimeInterval: hlsSlowRefreshDelay); if server.isStopping { return } }
            FixtureHTTPServer.send200(fd: fd, contentType: "application/vnd.apple.mpegurl", text: mediaPlaylist())
        case _ where path.hasPrefix("/seg") && path.hasSuffix(".ts"):
            let idxStr = path.dropFirst("/seg".count).dropLast(".ts".count)
            guard let idx = Int(idxStr), idx >= 0, config.dropSegment != idx else { FixtureHTTPServer.send404(fd: fd); return }
            FixtureHTTPServer.send200(fd: fd, contentType: "video/mp2t", body: config.slices[idx % config.slices.count])
        default:
            FixtureHTTPServer.send404(fd: fd)
        }
    }

    private func mediaPlaylist() -> String {
        let elapsed = Date().timeIntervalSince(startTime.withLock { $0 })
        let seq = max(0, Int(elapsed / Double(config.segmentSeconds))) + (config.recordingBacklogSegments ?? 0)
        let start = config.recordingBacklogSegments == nil ? max(0, seq - config.windowSegments + 1) : 0
        var lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:\(config.targetDurationSeconds ?? config.segmentSeconds)", "#EXT-X-MEDIA-SEQUENCE:\(start)"]
        if config.encrypted { lines.append("#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"") }
        if config.fmp4 { lines.append("#EXT-X-MAP:URI=\"init.mp4\"") }
        let sliceCount = max(1, config.slices.count)
        for n in start...seq {
            if config.discontinuityAt == n || config.discontinuityIndices.contains(n % sliceCount) { lines.append("#EXT-X-DISCONTINUITY") }
            lines.append("#EXTINF:\(config.segmentSeconds).0,"); lines.append("seg\(n).ts")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func masterPlaylist() -> String {
        let attrs = (config.codecs.map { ",CODECS=\"\($0)\"" } ?? "") + (config.resolution.map { ",RESOLUTION=\($0)" } ?? "")
        let prefix = config.absoluteMediaOrigin.map { "http://\($0)/" } ?? ""
        return ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-STREAM-INF:BANDWIDTH=100000\(attrs)", "\(prefix)low.m3u8",
                "#EXT-X-STREAM-INF:BANDWIDTH=5000000\(attrs)", "\(prefix)media.m3u8"].joined(separator: "\n") + "\n"
    }
}
