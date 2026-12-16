import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// Segment provider contract for an I-frame rendition (AE#682).
protocol IFrameSegmentSource: AnyObject, Sendable {
    var format: IFrameRenditionFormat { get }
    func initSegment() -> Data?
    func fragment(at index: Int, isAbandoned: @escaping () -> Bool) -> Data?
}

extension IFrameSegmentSource {
    func fragment(at index: Int) -> Data? { fragment(at: index, isAbandoned: { false }) }
}

/// Format carried by the I-frame rendition and declared in the master playlist.
enum IFrameRenditionFormat: Equatable, Sendable {
    case keyframes, jpeg(width: Int, height: Int, bandwidth: Int)
    var logName: String { switch self { case .keyframes: return "keyframes"; case .jpeg: return "jpeg" } }
}

/// Pure eligibility rule for serving the I-frame rendition (AE#682).
enum IFrameRenditionEligibility {
    enum AbsentReason: String, Equatable {
        case notRequested, live, planNotKeyframeAligned, sequentialOrigin, heldSourceConnection
        case serialOrigin, discSource, noSecondReader, mediaPlaylistRouting, dolbyVisionStillsNotBuiltIn
    }
    enum Verdict: Equatable { case served, absent(AbsentReason) }
    struct Inputs {
        var requested: Bool, isLive: Bool, planBoundariesClaimRandomAccess: Bool, sequentialOrigin: Bool
        var heldSourceConnection: Bool, originIsSerial: Bool, isDiscSource: Bool, secondReaderAvailable: Bool
        var stillsUnavailable = false
    }

    static func candidate(_ i: Inputs) -> Verdict {
        guard i.requested else { return .absent(.notRequested) }
        if i.isLive { return .absent(.live) }
        guard i.planBoundariesClaimRandomAccess else { return .absent(.planNotKeyframeAligned) }
        if i.sequentialOrigin { return .absent(.sequentialOrigin) }
        if i.heldSourceConnection { return .absent(.heldSourceConnection) }
        if i.originIsSerial { return .absent(.serialOrigin) }
        if i.isDiscSource { return .absent(.discSource) }
        guard i.secondReaderAvailable else { return .absent(.noSecondReader) }
        if i.stillsUnavailable { return .absent(.dolbyVisionStillsNotBuiltIn) }
        return .served
    }

    static func resolve(candidate: Verdict, servingMaster: Bool) -> Verdict {
        guard candidate == .served else { return candidate }
        return servingMaster ? .served : .absent(.mediaPlaylistRouting)
    }
}

/// Answers `iframe_init.mp4` and `iframe{N}.mp4`, serializing the side demuxer through `IFrameRequestGate` (AE#682).
final class IFrameRendition: IFrameSegmentSource, @unchecked Sendable {
    struct Entry { let startPts: Int64; let startSeconds: Double, durationSeconds: Double }

    let format: IFrameRenditionFormat
    private let entries: [Entry], cache: IFramePayloadCache
    private let readPayload: (Entry) -> Data?, buildFragment: (Data, Int, Entry) -> IFrameFragmentBuilder.Output?
    private let waitForLink: (_ shouldStop: () -> Bool) -> Void, sourceReadsAllowed: () -> Bool
    private let interruptReads: () -> Void, closeReader: () -> Void
    private let gate = IFrameRequestGate(), shutDownFlag = OSAllocatedUnfairLock(initialState: false)
    private var capturedInit: Data? = nil, failureLog = IFrameLogThrottle(), abandonedLog = IFrameLogThrottle(), abandonedSkips = 0

    init(entries: [Entry], cache: IFramePayloadCache, format: IFrameRenditionFormat = .keyframes,
         readPayload: @escaping (Entry) -> Data?, buildFragment: @escaping (Data, Int, Entry) -> IFrameFragmentBuilder.Output?,
         waitForLink: @escaping (_ shouldStop: () -> Bool) -> Void = { _ in }, sourceReadsAllowed: @escaping () -> Bool = { true },
         interruptReads: @escaping () -> Void = {}, closeReader: @escaping () -> Void = {}) {
        self.format = format; self.entries = entries; self.cache = cache
        self.readPayload = readPayload; self.buildFragment = buildFragment
        self.waitForLink = waitForLink; self.sourceReadsAllowed = sourceReadsAllowed
        self.interruptReads = interruptReads; self.closeReader = closeReader
    }

    var waitingTurns: Int { gate.waitingCount }
    private var shutDown: Bool { shutDownFlag.withLock { $0 } }

    func initSegment() -> Data? {
        gate.withTurn(.request) { guard !shutDown else { return nil }; if capturedInit == nil { _ = buildLocked(at: 0) }; return capturedInit }
    }
    func fragment(at index: Int, isAbandoned: @escaping () -> Bool) -> Data? {
        gate.withTurn(.request) { guard !shutDown else { return nil }; return buildLocked(at: index, isAbandoned: isAbandoned) }
    }
    func keyframePayload(at index: Int, isStale: () -> Bool = { false }) -> Data? {
        gate.withTurn(.request) {
            guard !shutDown, entries.indices.contains(index) else { return nil }
            if let cached = cache.payload(for: index) { return cached }
            return isStale() ? nil : readLocked(at: index)
        }
    }
    func prefetch(at index: Int, buildsFragment: Bool) -> Data? {
        gate.withTurn(.prefetch) {
            guard !shutDown, entries.indices.contains(index),
                  let payload = cache.payload(for: index) ?? readLocked(at: index) else { return nil }
            if buildsFragment, !shutDown { _ = buildLocked(at: index) }
            return payload
        }
    }
    func cachedKeyframePayload(at index: Int) -> Data? {
        guard !shutDown, entries.indices.contains(index) else { return nil }
        return cache.payload(for: index)
    }

    private func readLocked(at index: Int) -> Data? {
        guard sourceReadsAllowed() else { return nil }
        waitForLink { self.shutDown }
        guard !shutDown else { return nil }
        let started = DispatchTime.now()
        guard let read = readPayload(entries[index]), !shutDown else { return nil }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        EngineLog.emitLazy("[IFrameRendition] read idx=\(index) bytes=\(read.count) ms=\(String(format: "%.0f", ms))", category: .session, level: .verbose)
        cache.store(read, for: index)
        return read
    }

    private func buildLocked(at index: Int, isAbandoned: () -> Bool = { false }) -> Data? {
        guard entries.indices.contains(index) else { return nil }
        let entry = entries[index]
        var payload = cache.payload(for: index)
        if payload == nil {
            if isAbandoned() {
                abandonedSkips += 1
                if let sup = abandonedLog.shouldEmit(now: Date()) {
                    EngineLog.emitLazy("[IFrameRendition] skipped idx=\(index), its request was abandoned (\(abandonedSkips) so far, \(sup) since the last line)", category: .session)
                }
                return nil
            }
            if let read = readLocked(at: index) { payload = read }
            else if shutDown { return nil }
            else if let neighbour = cache.nearestIndex(to: index), let sub = cache.payload(for: neighbour) {
                payload = sub
                if let sup = failureLog.shouldEmit(now: Date()) {
                    EngineLog.emitLazy("[IFrameRendition] no keyframe for idx=\(index), serving idx=\(neighbour) in its place (\(sup) more since the last line)", category: .session)
                }
            } else {
                if let sup = failureLog.shouldEmit(now: Date()) {
                    EngineLog.emitLazy("[IFrameRendition] no keyframe for idx=\(index) and nothing cached to stand in (\(sup) more since the last line)", category: .session)
                }
                return nil
            }
        }
        guard let payload, let output = buildFragment(payload, index, entry) else { return nil }
        if capturedInit == nil { capturedInit = output.initSegment }
        return output.fragment
    }

    func shutdown() {
        let first = shutDownFlag.withLock { flag -> Bool in let open = !flag; flag = true; return open }
        if first { interruptReads() }
        gate.withTurn(.request) { guard first else { return }; closeReader(); cache.removeAll() }
    }
}

/// LIFO request-priority gate over the side reader; prefetches run only when no request waits.
final class IFrameRequestGate: @unchecked Sendable {
    enum Priority { case prefetch, request }
    private let condition = NSCondition()
    private var busy = false, nextTicket: UInt64 = 0, waiting: [UInt64: Priority] = [:]

    var waitingCount: Int { condition.lock(); defer { condition.unlock() }; return waiting.count }

    func withTurn<T>(_ priority: Priority, _ body: () -> T) -> T {
        condition.lock()
        let ticket = nextTicket; nextTicket += 1; waiting[ticket] = priority
        while busy || chosenLocked() != ticket { condition.wait() }
        waiting[ticket] = nil; busy = true
        condition.unlock()
        defer { condition.lock(); busy = false; condition.broadcast(); condition.unlock() }
        return body()
    }

    private func chosenLocked() -> UInt64? { waiting.filter { $0.value == .request }.keys.max() ?? waiting.keys.max() }
}

/// Rate-limits repeated per-request failure logs to one line per window.
struct IFrameLogThrottle {
    var windowSeconds: TimeInterval = 5
    private var lastEmit = Date.distantPast, suppressed = 0
    mutating func shouldEmit(now: Date) -> Int? {
        guard now.timeIntervalSince(lastEmit) >= windowSeconds else { suppressed += 1; return nil }
        defer { suppressed = 0; lastEmit = now }
        return suppressed
    }
}

/// Byte-capped on-disk LRU cache of raw keyframe payloads (AE#682).
final class IFramePayloadCache: @unchecked Sendable {
    private let directory: URL
    private let byteLimit: Int
    // A cached scrub can bypass the source reader gate. Keep the file and
    // index under one lock so a stale miss cannot unlink a replacement.
    private let lock = NSLock()
    private var sizes: [Int: Int] = [:]
    private var recency: [Int] = []
    private var totalBytes = 0

    init(directory: URL, byteLimit: Int = 64 * 1024 * 1024) {
        self.directory = directory
        self.byteLimit = byteLimit
    }

    private func url(_ index: Int) -> URL {
        directory.appendingPathComponent("payload-\(index).bin")
    }

    private func forgetLocked(_ index: Int) {
        guard let size = sizes.removeValue(forKey: index) else { return }
        totalBytes -= size
        recency.removeAll { $0 == index }
        try? FileManager.default.removeItem(at: url(index))
    }

    func payload(for index: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard sizes[index] != nil else { return nil }
        guard let data = try? Data(contentsOf: url(index)), !data.isEmpty else {
            forgetLocked(index)
            return nil
        }
        recency.removeAll { $0 == index }
        recency.append(index)
        return data
    }

    func store(_ data: Data, for index: Int) {
        // Eviction never takes the entry it makes room for, so one larger than the cap would stay
        // over it. The caller serves such a payload uncached.
        guard !data.isEmpty, data.count <= byteLimit else { return }
        lock.lock(); defer { lock.unlock() }
        forgetLocked(index)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url(index), options: .atomic)
        } catch {
            return
        }
        sizes[index] = data.count
        totalBytes += data.count
        recency.append(index)
        while totalBytes > byteLimit, let oldest = recency.first, oldest != index {
            forgetLocked(oldest)
        }
    }

    func nearestIndex(to index: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return sizes.keys
            .filter { FileManager.default.fileExists(atPath: url($0).path) }
            .min { a, b in
                let da = abs(a - index), db = abs(b - index)
                return da != db ? da < db : a < b
            }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        sizes.removeAll()
        recency.removeAll()
        totalBytes = 0
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Wraps one keyframe into a standalone fMP4 fragment on the main rendition's timeline (AE#682).
final class IFrameFragmentBuilder {
    struct Output { let initSegment: Data; let fragment: Data }
    private let video: MP4SegmentMuxer.VideoConfig, stagingDir: URL
    init(video: MP4SegmentMuxer.VideoConfig, stagingDir: URL) { self.video = video; self.stagingDir = stagingDir }

    func build(payload: Data, index: Int, startSeconds: Double, durationSeconds: Double) -> Output? {
        guard !payload.isEmpty, payload.count <= Int(Int32.max), video.timeBase.num > 0, video.timeBase.den > 0 else { return nil }
        var initBytes = Data(), completed: URL? = nil
        guard let muxer = try? MP4SegmentMuxer(initialSegmentIndex: index, sessionDir: stagingDir, video: video, audio: nil,
                                               isOneShot: true, onInitCaptured: { initBytes = $0 }) else { return nil }
        defer { _ = muxer.finalize(); if let completed { try? FileManager.default.removeItem(at: completed) } }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        guard let packet, av_new_packet(packet, Int32(payload.count)) == 0, let dst = packet.pointee.data else { return nil }
        payload.copyBytes(to: dst, count: payload.count)
        let tps = Double(video.timeBase.den) / Double(video.timeBase.num), start = Int64((startSeconds * tps).rounded())
        packet.pointee.pts = start; packet.pointee.dts = start
        packet.pointee.duration = max(1, Int64((durationSeconds * tps).rounded()))
        packet.pointee.flags = AV_PKT_FLAG_KEY; packet.pointee.stream_index = muxer.videoOutputStreamIndex
        av_packet_rescale_ts(packet, video.timeBase, muxer.muxerVideoTimeBase)
        guard muxer.writePacket(packet).rc >= 0, case .completed(let path, _) = muxer.cutFragmentForNextSegment(index + 1) else { return nil }
        completed = path
        guard let fragment = try? Data(contentsOf: path), !fragment.isEmpty, !initBytes.isEmpty else { return nil }
        return Output(initSegment: initBytes, fragment: fragment)
    }
}

/// Tone-maps an HDR/DV keyframe to an SDR Motion JPEG fMP4 fragment for AVKit's scrubber (AE#682).
final class IFrameJPEGBuilder {
    static let defaultWidth = 640, maxFrameBytes = 192 * 1024, cachedFragments = 128
    private static let qualities: [CGFloat] = [0.8, 0.6, 0.4, 0.25], timescale: UInt32 = 90_000
    private static let unityMatrix: [UInt8] = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000].flatMap { MP4BoxReader.be32($0) }
    private struct CacheState: Sendable { var built: [Int: Data] = [:], builtOrder: [Int] = [] }

    let width: Int, height: Int, initSegment: Data
    private let keyframe: IFrameFragmentBuilder, cacheLock = OSAllocatedUnfairLock(initialState: CacheState()), toneMapper = HDRToneMapper()

    init(keyframe: IFrameFragmentBuilder, width: Int, height: Int) {
        self.keyframe = keyframe; self.width = width; self.height = height; self.initSegment = Self.makeInit(width: width, height: height)
    }

    static func size(codedWidth: Int, codedHeight: Int, sarNum: Int32, sarDen: Int32, maxWidth: Int = defaultWidth) -> (width: Int, height: Int)? {
        guard codedWidth > 0, codedHeight > 0 else { return nil }
        let displayWidth = Double(codedWidth) * (sarNum > 0 ? Double(sarNum) : 1) / (sarDen > 0 ? Double(sarDen) : 1)
        let w = min(maxWidth, Int(displayWidth.rounded())), h = Double(w) * Double(codedHeight) / displayWidth
        let even = { (v: Double) -> Int in max(2, Int((v / 2).rounded()) * 2) }
        return (even(Double(w)), even(h))
    }

    static func bandwidth(shortestSegmentSeconds: Double) -> Int {
        Int((Double(maxFrameBytes + 256) * 8 / max(shortestSegmentSeconds, 0.1)).rounded(.up))
    }

    func build(payload: Data, index: Int, startSeconds: Double, durationSeconds: Double) -> IFrameFragmentBuilder.Output? {
        if let hit = cacheLock.withLock({ $0.built[index] }) { return IFrameFragmentBuilder.Output(initSegment: initSegment, fragment: hit) }
        guard let source = keyframe.build(payload: payload, index: index, startSeconds: startSeconds, durationSeconds: durationSeconds),
              let picture = decode(source), let jpeg = Self.encode(picture, width: width, height: height) else { return nil }
        let fragment = Self.makeFragment(jpeg: jpeg, sequence: UInt32(truncatingIfNeeded: index + 1), startSeconds: startSeconds, durationSeconds: durationSeconds)
        cacheLock.withLock { s in
            if s.built.updateValue(fragment, forKey: index) == nil { s.builtOrder.append(index) }
            if s.builtOrder.count > Self.cachedFragments { s.built[s.builtOrder.removeFirst()] = nil }
        }
        return IFrameFragmentBuilder.Output(initSegment: initSegment, fragment: fragment)
    }

    private func decode(_ source: IFrameFragmentBuilder.Output) -> CGImage? {
        let context = FrameDecodeContext(reader: DataIOReader(parts: [source.initSegment, source.fragment]), formatHint: "mp4", toneMapper: toneMapper)
        defer { context.close() }
        do { try context.ensureOpen() } catch { return nil }
        return context.decodeFrame(at: 0, mode: .thumbnail, targetWidth: Self.defaultWidth, maxSize: nil, isCancelled: { false })
    }

    static func encode(_ image: CGImage, width: Int, height: Int) -> Data? {
        guard let scaled = isEncodable(image, width: width, height: height) ? image : redraw(image, width: width, height: height) else { return nil }
        var last: Data? = nil
        for quality in qualities {
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            last = out as Data
            if out.length <= maxFrameBytes { return last }
        }
        return last.flatMap { $0.count <= maxFrameBytes ? $0 : nil }
    }

    static func isEncodable(_ image: CGImage, width: Int, height: Int) -> Bool {
        image.width == width && image.height == height && image.bitsPerComponent == 8 && image.bitsPerPixel == 32
            && image.alphaInfo == .noneSkipLast && image.bitmapInfo.intersection(.byteOrderMask).rawValue == 0
            && image.colorSpace?.name == CGColorSpace.sRGB
    }

    private static func redraw(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high; ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    static func makeInit(width: Int, height: Int) -> Data {
        let z = { (n: Int) -> [UInt8] in [UInt8](repeating: 0, count: n) }
        let b16 = MP4BoxReader.be16, b32 = MP4BoxReader.be32, bx = MP4BoxReader.box
        func fbx(_ type: String, version: UInt8, flags: UInt32, payload: [UInt8]) -> [UInt8] {
            MP4BoxReader.fullBox(type, version: version, flags: flags, payload: payload)
        }
        let ftyp = bx("ftyp", Array("iso6".utf8) + b32(0) + Array("iso6mp41".utf8))
        let mvhd = fbx("mvhd", version: 0, flags: 0, payload: b32(0) + b32(0) + b32(timescale) + b32(0) + b32(0x0001_0000) + b16(0x0100) + z(10) + unityMatrix + z(24) + b32(2))
        let tkhd = fbx("tkhd", version: 0, flags: 3, payload: b32(0) + b32(0) + b32(1) + b32(0) + b32(0) + z(16) + unityMatrix + b32(UInt32(width) << 16) + b32(UInt32(height) << 16))
        let mdhd = fbx("mdhd", version: 0, flags: 0, payload: b32(0) + b32(0) + b32(timescale) + b32(0) + b16(0x55C4) + b16(0))
        let hdlr = fbx("hdlr", version: 0, flags: 0, payload: b32(0) + Array("vide".utf8) + z(12) + Array("VideoHandler\0".utf8))
        let vmhd = fbx("vmhd", version: 0, flags: 1, payload: z(8))
        let dinf = bx("dinf", fbx("dref", version: 0, flags: 0, payload: b32(1) + fbx("url ", version: 0, flags: 1, payload: [])))
        let colr = bx("colr", Array("nclx".utf8) + b16(1) + b16(1) + b16(1) + [0x00])
        let entry = bx("mjpg", z(6) + b16(1) + z(16) + b16(UInt16(width)) + b16(UInt16(height)) + b32(0x0048_0000) + b32(0x0048_0000) + b32(0) + b16(1) + z(32) + b16(0x0018) + b16(0xFFFF) + colr + bx("pasp", b32(1) + b32(1)))
        let stbl = bx("stbl", fbx("stsd", version: 0, flags: 0, payload: b32(1) + entry) + fbx("stts", version: 0, flags: 0, payload: b32(0)) + fbx("stsc", version: 0, flags: 0, payload: b32(0)) + fbx("stsz", version: 0, flags: 0, payload: b32(0) + b32(0)) + fbx("stco", version: 0, flags: 0, payload: b32(0)))
        let trak = bx("trak", tkhd + bx("mdia", mdhd + hdlr + bx("minf", vmhd + dinf + stbl)))
        let trex = fbx("trex", version: 0, flags: 0, payload: b32(1) + b32(1) + z(12))
        return Data(ftyp + bx("moov", mvhd + trak + bx("mvex", trex)))
    }

    static func makeFragment(jpeg: Data, sequence: UInt32, startSeconds: Double, durationSeconds: Double) -> Data {
        let start = UInt64(max(0, (startSeconds * Double(timescale)).rounded()))
        let duration = UInt32(max(1, (durationSeconds * Double(timescale)).rounded()))
        let b32 = MP4BoxReader.be32, bx = MP4BoxReader.box
        func fbx(_ type: String, version: UInt8, flags: UInt32, payload: [UInt8]) -> [UInt8] {
            MP4BoxReader.fullBox(type, version: version, flags: flags, payload: payload)
        }
        let tfhd = fbx("tfhd", version: 0, flags: 0x02_0018, payload: b32(1) + b32(duration) + b32(UInt32(jpeg.count)))
        let tfdt = fbx("tfdt", version: 1, flags: 0, payload: MP4BoxReader.be64(start))
        let mfhd = fbx("mfhd", version: 0, flags: 0, payload: b32(sequence))
        func moof(dataOffset: UInt32) -> [UInt8] {
            bx("moof", mfhd + bx("traf", tfhd + tfdt + fbx("trun", version: 0, flags: 0x00_0001, payload: b32(1) + b32(dataOffset))))
        }
        let sized = moof(dataOffset: 0)
        var out = Data(capacity: sized.count + 8 + jpeg.count)
        out.append(contentsOf: moof(dataOffset: UInt32(sized.count + 8)))
        out.append(contentsOf: b32(UInt32(8 + jpeg.count))); out.append(contentsOf: "mdat".utf8); out.append(jpeg)
        return out
    }
}

/// Reads keyframe payloads for plan segments on a dedicated side demuxer (AE#682).
final class IFrameSideReader: @unchecked Sendable {
    private struct State {
        var demuxer: Demuxer? = nil, isOpen = false, videoIndex: Int32 = -1
        var interrupted = false, cleanedUp = false, consecutiveFailures = 0, largestPayload = 0
        var blockedUntil = Date.distantPast
    }

    private let open: (Demuxer) throws -> Void, cleanup: () -> Void, convertP7ToProfile81: Bool
    private let nalFraming: VideoNALFraming, stripHDR10PlusCodec: AVCodecID?
    private let readDeadlineSeconds: TimeInterval, now: () -> Date
    private let stateLock = OSAllocatedUnfairLock(uncheckedState: State())
    private static let maxPacketsPerRead = 256

    static func rangeCap(largestKeyframe: Int) -> Int {
        let step = 64 * 1024; return ((largestKeyframe * 2 + step) + step - 1) / step * step
    }
    static func coolDownSeconds(afterConsecutiveFailures failures: Int) -> TimeInterval { failures <= 1 ? 5 : 30 }

    init(open: @escaping (Demuxer) throws -> Void, cleanup: @escaping () -> Void = {},
         convertP7ToProfile81: Bool = false, nalFraming: VideoNALFraming = .lengthPrefixed(size: 4),
         stripHDR10PlusCodec: AVCodecID? = nil, readDeadlineSeconds: TimeInterval = 8, now: @escaping () -> Date = Date.init) {
        self.open = open; self.cleanup = cleanup; self.convertP7ToProfile81 = convertP7ToProfile81
        self.nalFraming = nalFraming; self.stripHDR10PlusCodec = stripHDR10PlusCodec
        self.readDeadlineSeconds = readDeadlineSeconds; self.now = now
    }

    private var isInterrupted: Bool { stateLock.withLockUnchecked { $0.interrupted } }

    private func drop(_ dem: Demuxer) {
        stateLock.withLockUnchecked { s in if s.demuxer === dem { s.demuxer = nil; s.isOpen = false } }
        dem.markClosed(); dem.close()
    }

    private func noteFailure(_ what: String) {
        let info = stateLock.withLockUnchecked { s -> (TimeInterval, Int)? in
            guard !s.interrupted else { return nil }
            s.consecutiveFailures += 1
            let coolDown = Self.coolDownSeconds(afterConsecutiveFailures: s.consecutiveFailures)
            s.blockedUntil = now().addingTimeInterval(coolDown)
            return (coolDown, s.consecutiveFailures)
        }
        if let (coolDown, failures) = info {
            EngineLog.emitLazy("[IFrameSideReader] \(what); leaving the source alone for \(Int(coolDown))s (consecutive failures: \(failures))", category: .session)
        }
    }

    private func readyDemuxer() -> (Demuxer, Int32)? {
        enum Ready { case existing(Demuxer, Int32), create(Demuxer), aborted }
        let step = stateLock.withLockUnchecked { s -> Ready in
            if s.interrupted { return .aborted }
            if let dem = s.demuxer, s.isOpen { return .existing(dem, s.videoIndex) }
            let dem = Demuxer(); s.demuxer = dem; return .create(dem)
        }
        let dem: Demuxer
        switch step {
        case .aborted: return nil
        case .existing(let d, let idx): return (d, idx)
        case .create(let d): dem = d
        }
        let started = DispatchTime.now()
        do { try open(dem) } catch { drop(dem); noteFailure("open failed: \(error)"); return nil }
        let index = dem.videoStreamIndex
        guard index >= 0 else { drop(dem); noteFailure("open failed: no video stream"); return nil }
        dem.discardAllStreamsExcept([index])
        guard let largest = stateLock.withLockUnchecked({ s -> Int? in
            if s.interrupted { return nil }
            s.isOpen = true; s.videoIndex = index; return s.largestPayload
        }) else { drop(dem); return nil }
        if largest > 0 { dem.capSourceRangeSize(Self.rangeCap(largestKeyframe: largest)) }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        EngineLog.emitLazy("[IFrameSideReader] opened in \(String(format: "%.0f", ms))ms", category: .session)
        return (dem, index)
    }

    func payload(startPts: Int64) -> Data? {
        if stateLock.withLockUnchecked({ $0.interrupted || now() < $0.blockedUntil }) { return nil }
        guard let (dem, vIdx) = readyDemuxer() else { return nil }
        if let data = read(dem, videoIndex: vIdx, startPts: startPts) {
            stateLock.withLockUnchecked { $0.consecutiveFailures = 0 }; return data
        }
        guard !isInterrupted else { return nil }
        drop(dem); noteFailure("read failed at pts=\(startPts)"); return nil
    }

    private func read(_ dem: Demuxer, videoIndex: Int32, startPts: Int64) -> Data? {
        dem.beginReadDeadline(secondsFromNow: readDeadlineSeconds); defer { dem.endReadDeadline() }
        if dem.isDiscSource || !dem.seek(to: startPts, streamIndex: videoIndex) {
            guard let stream = dem.stream(at: videoIndex) else { return nil }
            let tb = stream.pointee.time_base
            guard tb.den > 0, dem.seek(to: Double(startPts) * Double(tb.num) / Double(tb.den)) else { return nil }
        }
        for _ in 0..<Self.maxPacketsPerRead {
            if isInterrupted { return nil }
            guard let packet = try? dem.readPacket() else { return nil }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            guard packet.pointee.stream_index == videoIndex, (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0 else { continue }
            if convertP7ToProfile81 { _ = DoviRpuConverter.convertPacketToProfile81(packet, framing: nalFraming) }
            if let codecID = stripHDR10PlusCodec { HDR10PlusMetadataScan.stripHDR10Plus(packet, codecID: codecID, framing: nalFraming) }
            guard let bytes = packet.pointee.data, packet.pointee.size > 0 else { return nil }
            let size = Int(packet.pointee.size)
            if stateLock.withLockUnchecked({ s -> Bool in if size > s.largestPayload { s.largestPayload = size; return true }; return false }) {
                dem.capSourceRangeSize(Self.rangeCap(largestKeyframe: size))
            }
            return Data(bytes: bytes, count: size)
        }
        return nil
    }

    func interrupt() { stateLock.withLockUnchecked { s -> Demuxer? in s.interrupted = true; return s.demuxer }?.markClosed() }

    func close() {
        let (dem, run) = stateLock.withLockUnchecked { s -> (Demuxer?, Bool) in
            let d = s.demuxer; s.demuxer = nil; s.isOpen = false
            let run = !s.cleanedUp; s.cleanedUp = true; return (d, run)
        }
        dem?.close(); if run { cleanup() }
    }
}

/// Pure scheduling policy for sparse background scrub-still prefetching (StreamX / AE#937).
enum KeyframeStillLadder {
    static let strideSeconds: [Double] = [60, 30]
    static let maximumAnswerDistanceSeconds: Double = 60, minimumForwardBufferSeconds: Double = 30
    static let startupGraceSeconds: Double = 15, refusalQuietSeconds: Double = 120
    static let rungSpacingSeconds: Double = 2, fineWindowSpacingSeconds: Double = 0
    static let payloadByteLimit = 160 * 1024 * 1024, iFrameWindowSegments = 30

    struct LinkState: Equatable {
        var restartInFlight: Bool, seeking: Bool, forwardBufferSeconds: Double
        var originInflight: Int, originWaiting: Int, originPaced: Bool, originSerial: Bool
        var secondsSinceOriginRefusal: Double? = nil, secondsSinceSessionStart: Double
        var secondsSinceLastRung: Double? = nil, minimumSpacingSeconds: Double = KeyframeStillLadder.rungSpacingSeconds
    }

    static func nextRung(segmentStarts: [Double], totalSeconds: Double, playheadSeconds: Double,
                         fineWindowSegments: Int = 0, isCached: (Int) -> Bool, isResident: (Int) -> Bool) -> Int? {
        guard !segmentStarts.isEmpty, totalSeconds.isFinite, totalSeconds > 0 else { return nil }
        if fineWindowSegments > 0, let center = planIndex(atOrBefore: playheadSeconds, in: segmentStarts) {
            for d in 0...fineWindowSegments {
                for idx in (d == 0 ? [center] : [center + d, center - d])
                where segmentStarts.indices.contains(idx) && !isCached(idx) && !isResident(idx) { return idx }
            }
        }
        for stride in strideSeconds {
            var seen = Set<Int>(), rungs: [(index: Int, distance: Double)] = [], t = 0.0
            while t < totalSeconds {
                if let idx = planIndex(atOrBefore: t, in: segmentStarts), seen.insert(idx).inserted, !isCached(idx), !isResident(idx) {
                    rungs.append((idx, abs(segmentStarts[idx] - playheadSeconds)))
                }
                t += stride
            }
            if let next = rungs.min(by: { $0.distance != $1.distance ? $0.distance < $1.distance : $0.index < $1.index }) { return next.index }
        }
        return nil
    }

    static func answeringRung(for seconds: Double, segmentStarts: [Double], cached: [Int]) -> Int? {
        guard seconds.isFinite else { return nil }
        let candidates = cached.filter { segmentStarts.indices.contains($0) }
        let before = candidates.filter { segmentStarts[$0] <= seconds }.max { segmentStarts[$0] < segmentStarts[$1] }
        let after = candidates.filter { segmentStarts[$0] > seconds }.min { segmentStarts[$0] < segmentStarts[$1] }
        return [before, after].compactMap { $0 }.first { abs(segmentStarts[$0] - seconds) <= maximumAnswerDistanceSeconds }
    }

    static func linkIsIdle(_ s: LinkState) -> Bool {
        guard !s.originSerial, !s.restartInFlight, !s.seeking, s.forwardBufferSeconds >= minimumForwardBufferSeconds,
              s.secondsSinceSessionStart >= startupGraceSeconds, s.originInflight == 0, s.originWaiting == 0, !s.originPaced else { return false }
        if let r = s.secondsSinceOriginRefusal, r < refusalQuietSeconds { return false }
        if let l = s.secondsSinceLastRung, l < s.minimumSpacingSeconds { return false }
        return true
    }

    static func planIndex(atOrBefore seconds: Double, in starts: [Double]) -> Int? {
        guard let first = starts.first else { return nil }
        if seconds < first { return 0 }
        var low = 0, high = starts.count - 1
        while low < high { let mid = (low + high + 1) / 2; if starts[mid] <= seconds { low = mid } else { high = mid - 1 } }
        return low
    }
}

/// Builds a standalone video-only fMP4 from a resident segment so the system compositor can colour DV P5/10.0 previews.
enum CompositorPreviewBuilder {
    enum Content { case firstKeyframe, wholeSegment }
    struct Output { let file: Data; let compositionDelaySeconds: Double }

    static func build(initData: Data, segmentURL: URL, durationSeconds: Double, codecTagOverride: String?,
                      colorOverride: MP4SegmentMuxer.ColorOverride?, stagingDir: URL, content: Content = .firstKeyframe) -> Output? {
        guard let segment = try? Data(contentsOf: segmentURL, options: .alwaysMapped) else { return nil }
        let demuxer = Demuxer(); defer { demuxer.close() }
        do { try demuxer.open(reader: DataIOReader(parts: [initData, segment]), formatHint: "mp4", profile: .stillExtraction) } catch { return nil }
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx), let codecpar = stream.pointee.codecpar else { return nil }
        demuxer.discardAllStreamsExcept([videoIdx])
        let timeBase = stream.pointee.time_base
        guard timeBase.num > 0, timeBase.den > 0 else { return nil }
        let video = MP4SegmentMuxer.VideoConfig(codecpar: UnsafePointer(codecpar), timeBase: timeBase,
                                                codecTagOverride: codecTagOverride, doviConfig: .keep, colorOverride: colorOverride)
        switch content {
        case .firstKeyframe:
            var payload: Data? = nil
            for _ in 0..<64 {
                guard let pkt = try? demuxer.readPacket() else { break }
                defer { av_packet_unref(pkt); av_packet_free_safe(pkt) }
                guard pkt.pointee.stream_index == videoIdx, pkt.pointee.flags & AV_PKT_FLAG_KEY != 0,
                      let data = pkt.pointee.data, pkt.pointee.size > 0 else { continue }
                payload = Data(bytes: data, count: Int(pkt.pointee.size)); break
            }
            guard let payload, let out = IFrameFragmentBuilder(video: video, stagingDir: stagingDir)
                .build(payload: payload, index: 0, startSeconds: 0, durationSeconds: max(durationSeconds, 0.04)) else { return nil }
            return Output(file: out.initSegment + out.fragment, compositionDelaySeconds: 0)
        case .wholeSegment:
            return remuxWholeSegment(demuxer: demuxer, videoIdx: videoIdx, video: video, stagingDir: stagingDir)
        }
    }

    private static func remuxWholeSegment(demuxer: Demuxer, videoIdx: Int32, video: MP4SegmentMuxer.VideoConfig, stagingDir: URL) -> Output? {
        var initBytes = Data(), completed: URL? = nil
        guard let muxer = try? MP4SegmentMuxer(initialSegmentIndex: 0, sessionDir: stagingDir, video: video, audio: nil,
                                               isOneShot: true, onInitCaptured: { initBytes = $0 }) else { return nil }
        defer { _ = muxer.finalize(); if let completed { try? FileManager.default.removeItem(at: completed) } }
        var firstDts: Int64? = nil, firstFramePts: Int64? = nil, written = 0
        for _ in 0..<20_000 {
            guard let pkt = try? demuxer.readPacket() else { break }
            defer { av_packet_unref(pkt); av_packet_free_safe(pkt) }
            guard pkt.pointee.stream_index == videoIdx, pkt.pointee.size > 0 else { continue }
            let dts = pkt.pointee.dts != Int64.min ? pkt.pointee.dts : pkt.pointee.pts
            let pts = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : dts
            guard dts != Int64.min else { continue }
            if firstDts == nil { guard pkt.pointee.flags & AV_PKT_FLAG_KEY != 0 else { return nil }; firstDts = dts }
            let base = firstDts ?? dts
            firstFramePts = min(firstFramePts ?? pts, pts)
            pkt.pointee.dts = dts - base; pkt.pointee.pts = pts - base; pkt.pointee.stream_index = muxer.videoOutputStreamIndex
            av_packet_rescale_ts(pkt, video.timeBase, muxer.muxerVideoTimeBase)
            guard muxer.writePacket(pkt).rc >= 0 else { return nil }
            written += 1
        }
        guard written > 0, let firstDts, let firstFramePts,
              case .completed(let path, _) = muxer.cutFragmentForNextSegment(1) else { return nil }
        completed = path
        guard let fragment = try? Data(contentsOf: path), !fragment.isEmpty, !initBytes.isEmpty else { return nil }
        return Output(file: initBytes + fragment, compositionDelaySeconds: max(0, Double(firstFramePts - firstDts) * Double(video.timeBase.num) / Double(video.timeBase.den)))
    }
}
