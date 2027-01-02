import Darwin
import Foundation
import os
#if os(iOS)
import UIKit
#endif

enum NativeSubtitleVTTResponse { case ready(String), pending, missing }

/// Single-lock snapshot for media/subtitle playlist builds (Wave 3a `WP-V6b` overrides
/// `HLSSegmentProvider.mediaPlaylistSnapshot(generation:)` to eliminate 5N per-segment locks).
struct HLSMediaPlaylistSnapshot: Sendable {
    struct SegmentEntry: Sendable { let duration: Double; let discontinuous: Bool; let initVersionID: Int }
    let visibleCount: Int, firstVisible: Int, refreshCounter: Int, endlistAdded: Bool, discontinuitySequence: Int
    let requestedGeneration: Int, retiredEnd: Int?, playlistType: HLSPlaylistType, segmentsStartOnRandomAccess: Bool
    let liveOutageEndlist: Bool, liveBlockingReloadEnabled: Bool, liveEdgeCushionSeconds: Double?
    let liveRejoinStart: (segmentIndex: Int, secondsIntoSegment: Double)?
    let initialInitVersionID: Int, entries: [SegmentEntry]
}

protocol HLSSegmentProvider: AnyObject {
    typealias MediaPlaylistSnapshot = HLSMediaPlaylistSnapshot
    func initSegment() -> Data?
    func mediaSegment(at index: Int) -> Data?
    func mediaSegment(at index: Int, onSlow: (@Sendable () -> Void)?) -> Data?
    func mediaSegmentSource(at index: Int, onSlow: (@Sendable () -> Void)?) -> SegmentSource?
    func mediaSegmentURL(at index: Int) -> URL?
    func liveSegmentIsGone(_ index: Int) -> Bool
    /// Once per request, before it is served. `didServeMediaSegment` takes the run it returns.
    func noteSegmentRequest(_ index: Int) -> UInt64
    func didServeMediaSegment(index: Int, delivered: Bool, run: UInt64)
    func didDeliverProgressiveChunk(index: Int)
    var segmentCount: Int { get }
    func segmentDuration(at index: Int) -> Double
    func segmentIsDiscontinuous(at index: Int) -> Bool
    func initVersionID(forSegment index: Int) -> Int
    func initSegment(versionID: Int) -> Data?
    var playlistType: HLSPlaylistType { get }
    var segmentsStartOnRandomAccess: Bool { get }
    var liveTargetSegmentDuration: Double? { get }
    var liveBlockingReloadEnabled: Bool { get }
    var liveTargetDurationFloorSeconds: Double? { get }
    func liveTargetDurationSeconds(maxSegmentDuration: Double) -> Int
    var livePlaylistGeneration: Int { get }
    func livePlaylistEndIndex(generation: Int) -> Int?
    func liveTargetDurationSeconds(maxSegmentDuration: Double, generation: Int) -> Int
    var staticMasterPlaylistBody: String? { get }
    func servedVariantPlaylist(userAgent: String?) -> String?
    var masterCodecs: String? { get }
    var masterResolution: (width: Int, height: Int)? { get }
    var masterVideoRange: HLSVideoRange? { get }
    var masterVideoLayout: String? { get }
    var masterBandwidth: Int? { get }
    var masterSupplementalCodecs: String? { get }
    var masterFrameRate: Double? { get }
    var masterAverageBandwidth: Int? { get }
    var masterHDCPLevel: String? { get }
    var masterClosedCaptions: String? { get }
    var masterAudioRendition: (language: String?, name: String)? { get }
    var masterAudioChannels: String? { get }
    var masterAudioAlternates: [AudioRenditionChoice] { get }
    var nativeSubtitleRenditions: [(ordinal: Int, language: String?, name: String, isForced: Bool)] { get }
    var nativeSubtitleHearingImpairedOrdinals: Set<Int> { get }
    var nativeSubtitleDefaultOrdinal: Int { get }
    var nativeSubtitleWholeProgram: Bool { get }
    func nativeSubtitleVTT(ordinal: Int, segmentIndex: Int) -> NativeSubtitleVTTResponse
    func nativeSubtitleServesEmptyByDesign(ordinal: Int) -> Bool
    var iFrameRenditionServed: Bool { get }
    var iFrameRenditionFormat: IFrameRenditionFormat? { get }
    func iFrameInitSegment() -> Data?
    func iFrameSegment(at index: Int, isAbandoned: @escaping () -> Bool) -> Data?
    func notePlaylistBuild() -> (visibleCount: Int, firstVisible: Int, refreshCounter: Int, endlistAdded: Bool, discontinuitySequence: Int)
    func mediaPlaylistSnapshot(generation: Int?) -> MediaPlaylistSnapshot
    var firstVisibleSegmentIndex: Int { get }
    func waitForFirstLiveSegment(timeout: TimeInterval) -> Bool
    var liveEdgeCushionSeconds: Double? { get }
    func waitForLiveSegment(index: Int, timeout: TimeInterval) -> Bool
    func waitForSequentialStartupSegments(timeout: TimeInterval) -> Bool
    var liveOutageEndlist: Bool { get }
    var liveRejoinStart: (segmentIndex: Int, secondsIntoSegment: Double)? { get }
    func noteServedLiveRejoinPlacement(timeOffset: Double, firstVisible: Int)
    func noteServedLiveItemAxis(firstVisible: Int)
    var liveBlockingReloadHoldSeconds: TimeInterval { get }
}

extension HLSSegmentProvider {
    var segmentsStartOnRandomAccess: Bool { false }; var livePlaylistGeneration: Int { 0 }
    func livePlaylistEndIndex(generation: Int) -> Int? { nil }
    func liveTargetDurationSeconds(maxSegmentDuration: Double, generation: Int) -> Int { liveTargetDurationSeconds(maxSegmentDuration: maxSegmentDuration) }
    func mediaSegment(at index: Int, onSlow: (@Sendable () -> Void)?) -> Data? { mediaSegment(at: index) }
    func mediaSegmentSource(at index: Int, onSlow: (@Sendable () -> Void)?) -> SegmentSource? { mediaSegment(at: index, onSlow: onSlow).map { .data($0) } }
    func mediaSegmentURL(at index: Int) -> URL? { nil }; func liveSegmentIsGone(_ index: Int) -> Bool { false }
    func noteSegmentRequest(_ index: Int) -> UInt64 { 0 }
    func didServeMediaSegment(index: Int, delivered: Bool, run: UInt64) {}; func didDeliverProgressiveChunk(index: Int) {}
    var staticMasterPlaylistBody: String? { nil }; func servedVariantPlaylist(userAgent: String?) -> String? { nil }
    var firstVisibleSegmentIndex: Int { 0 }; func segmentIsDiscontinuous(at index: Int) -> Bool { false }
    func initVersionID(forSegment index: Int) -> Int { 0 }; func initSegment(versionID: Int) -> Data? { versionID == 0 ? initSegment() : nil }
    var masterCodecs: String? { nil }; var masterResolution: (width: Int, height: Int)? { nil }
    var masterVideoRange: HLSVideoRange? { nil }; var masterVideoLayout: String? { nil }; var masterBandwidth: Int? { nil }
    var masterSupplementalCodecs: String? { nil }; var masterFrameRate: Double? { nil }; var masterAverageBandwidth: Int? { nil }
    var masterHDCPLevel: String? { nil }; var masterClosedCaptions: String? { nil }
    var masterAudioRendition: (language: String?, name: String)? { nil }; var masterAudioChannels: String? { nil }
    var masterAudioAlternates: [AudioRenditionChoice] { [] }
    var nativeSubtitleRenditions: [(ordinal: Int, language: String?, name: String, isForced: Bool)] { [] }
    var nativeSubtitleHearingImpairedOrdinals: Set<Int> { [] }; var nativeSubtitleDefaultOrdinal: Int { 0 }
    var nativeSubtitleWholeProgram: Bool { false }
    func nativeSubtitleVTT(ordinal: Int, segmentIndex: Int) -> NativeSubtitleVTTResponse { .missing }
    func nativeSubtitleServesEmptyByDesign(ordinal: Int) -> Bool { false }
    var iFrameRenditionServed: Bool { false }; var iFrameRenditionFormat: IFrameRenditionFormat? { nil }
    func iFrameInitSegment() -> Data? { nil }
    func iFrameSegment(at index: Int, isAbandoned: @escaping () -> Bool) -> Data? { nil }
    func iFrameSegment(at index: Int) -> Data? { iFrameSegment(at: index, isAbandoned: { false }) }
    var liveTargetSegmentDuration: Double? { nil }; var liveRejoinStart: (segmentIndex: Int, secondsIntoSegment: Double)? { nil }
    func noteServedLiveRejoinPlacement(timeOffset: Double, firstVisible: Int) {}; func noteServedLiveItemAxis(firstVisible: Int) {}
    var liveBlockingReloadEnabled: Bool { true }; var liveTargetDurationFloorSeconds: Double? { nil }
    func liveTargetDurationSeconds(maxSegmentDuration: Double) -> Int {
        LiveEdgePolicy.targetDurationSeconds(maxSegmentDuration: maxSegmentDuration, cutTargetSeconds: liveTargetSegmentDuration, cadenceFloorSeconds: liveTargetDurationFloorSeconds)
    }
    func waitForFirstLiveSegment(timeout: TimeInterval) -> Bool { true }; var liveEdgeCushionSeconds: Double? { nil }
    func waitForLiveSegment(index: Int, timeout: TimeInterval) -> Bool { true }
    func waitForSequentialStartupSegments(timeout: TimeInterval) -> Bool { true }
    var liveBlockingReloadHoldSeconds: TimeInterval { 18.0 }; var liveOutageEndlist: Bool { false }
    func notePlaylistBuild() -> (visibleCount: Int, firstVisible: Int, refreshCounter: Int, endlistAdded: Bool, discontinuitySequence: Int) { (segmentCount, 0, 0, false, 0) }
    func mediaPlaylistSnapshot(generation: Int?) -> MediaPlaylistSnapshot {
        let base = notePlaylistBuild(), reqGen = generation ?? livePlaylistGeneration, retiredEnd = livePlaylistEndIndex(generation: reqGen)
        let count = min(base.visibleCount, retiredEnd ?? base.visibleCount), firstVis = min(base.firstVisible, count)
        var entries: [MediaPlaylistSnapshot.SegmentEntry] = []; entries.reserveCapacity(max(0, count - firstVis))
        for i in firstVis..<count { entries.append(.init(duration: segmentDuration(at: i), discontinuous: segmentIsDiscontinuous(at: i), initVersionID: initVersionID(forSegment: i))) }
        return MediaPlaylistSnapshot(
            visibleCount: count, firstVisible: firstVis, refreshCounter: base.refreshCounter, endlistAdded: base.endlistAdded,
            discontinuitySequence: base.discontinuitySequence, requestedGeneration: reqGen, retiredEnd: retiredEnd,
            playlistType: playlistType, segmentsStartOnRandomAccess: segmentsStartOnRandomAccess, liveOutageEndlist: liveOutageEndlist,
            liveBlockingReloadEnabled: liveBlockingReloadEnabled, liveEdgeCushionSeconds: liveEdgeCushionSeconds,
            liveRejoinStart: liveRejoinStart, initialInitVersionID: entries.first?.initVersionID ?? initVersionID(forSegment: firstVis), entries: entries)
    }
}

enum HLSPlaylistType: Equatable { case event, vod, live }
enum HLSVideoRange: String { case sdr = "SDR", pq = "PQ", hlg = "HLG" }
enum MasterPlaylistVariant: Equatable { case primary, reducedHDR }

/// BSD-socket HTTP server feeding fMP4 HLS and origin-relayed streams to AVPlayer (no NWConnection, no sendfile).
final class HLSLocalServer: @unchecked Sendable {
    static let loggedRequestHeaderValues: Set<String> = ["accept", "host", "range", "user-agent", "x-playback-session-id"]
    static let maximumStrangerText = 256, iFrameMainVariantWaitSeconds: TimeInterval = 3
    static let maxConcurrentConnections = 32, maxNonLoopbackConnections = 24
    static let unauthenticatedHeadSeconds: TimeInterval = 10, requestHeadSeconds: TimeInterval = 10, keepAliveIdleSeconds: TimeInterval = 60
    static let acceptPollMilliseconds: Int32 = 100
    static let sdhCharacteristics = "public.accessibility.transcribes-spoken-dialog,public.accessibility.describes-music-and-sound"
    static let chunkFrameTrailer = Data("\r\n".utf8), chunkedFinal = Data("0\r\n\r\n".utf8)
    private static let acceptFailureBackoffMicroseconds: useconds_t = 100_000
    private static let chunkFrameTrailerBytes: [UInt8] = [0x0D, 0x0A]
    private static let chunkedFinalTrailerBytes: [UInt8] = [0x0D, 0x0A, 0x30, 0x0D, 0x0A, 0x0D, 0x0A]
    enum FileServeBody { case segment, refusal, retry }
    enum SegmentResponseKind: Equatable { case serve, retryLater, notFound }
    private enum MediaPlaylistKind { case video(subResourceBaseURL: URL?), subtitle(ordinal: Int) }
    private final class WakePipe: @unchecked Sendable {
        private let state: OSAllocatedUnfairLock<(r: Int32, w: Int32)>
        init?() {
            var fds: [Int32] = [-1, -1]; guard Darwin.pipe(&fds) == 0 else { return nil }
            for fd in fds { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK); _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            state = OSAllocatedUnfairLock(uncheckedState: (r: fds[0], w: fds[1]))
        }
        var readFd: Int32 { state.withLockUnchecked { $0.r } }
        func wake() {
            state.withLockUnchecked { s in
                guard s.w >= 0 else { return }
                var b: UInt8 = 1; while Darwin.write(s.w, &b, 1) < 0 && errno == EINTR {}
            }
        }
        func closeAll() {
            let (r, w) = state.withLockUnchecked { s -> (Int32, Int32) in defer { s = (-1, -1) }; return s }
            if r >= 0 { close(r) }; if w >= 0 { close(w) }
        }
        deinit { closeAll() }
    }
    private final class EarlyHeaderState: @unchecked Sendable {
        private let sent = OSAllocatedUnfairLock(initialState: false)
        func markSentOnce() -> Bool { sent.withLock { if $0 { return false }; $0 = true; return true } }
        var wasSent: Bool { sent.withLock { $0 } }
    }
    private final class ConnectionScratch {
        static let recvChunkSize = 4096, fileChunkSize = 256 * 1024
        let recvChunk = UnsafeMutablePointer<UInt8>.allocate(capacity: recvChunkSize)
        var recvBuffer = Data(capacity: recvChunkSize), recvTimeoutIsKeepAlive = false
        private var _fileBuffer: UnsafeMutablePointer<UInt8>?
        var fileBuffer: UnsafeMutablePointer<UInt8> {
            if let b = _fileBuffer { return b }
            let b = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.fileChunkSize); _fileBuffer = b; return b
        }
        deinit { recvChunk.deallocate(); _fileBuffer?.deallocate() }
    }
    private struct Counters: Sendable { var bytesSent = 0, requestCount = 0, sendfileBytes = 0 }
    private struct OwnIPCache: Sendable { var addresses: Set<String> = []; var expiresAt: Double = 0 }
    private static let ownIPCache = OSAllocatedUnfairLock(initialState: OwnIPCache())
    private weak var provider: HLSSegmentProvider?
    private let subResourceBaseURL: URL?, unauthenticatedHeadDeadline: TimeInterval
    let relay: HLSOriginRelay?
    let pathToken: String = {
        var rng = SystemRandomNumberGenerator(), out = ""; out.reserveCapacity(32)
        let hex: [Character] = Array("0123456789abcdef")
        for _ in 0..<16 { let b = UInt8.random(in: 0...255, using: &rng); out.append(hex[Int(b >> 4)]); out.append(hex[Int(b & 0x0F)]) }
        return out
    }()
    private let counters = OSAllocatedUnfairLock(initialState: Counters()), stateLock = NSLock(), mainVariantCond = NSCondition()
    private(set) var port: UInt16 = 0
    private var listenFd: Int32 = -1, wakePipe: WakePipe?, shouldStop = false, listenGeneration: UInt64 = 0, listenerLost = false
    private var foregroundObserver: NSObjectProtocol?, clientFds = Set<Int32>(), tokenRegistered = false, addressRound = 0
    private var cachedVODPlaylist: (segmentCount: Int, independent: Bool, data: Data)?
    private var loggedMasterPlaylist = false, loggedReducedMasterPlaylist = false, loggedMediaPlaylist = false, loggedRequestHeaders = false
    private var servedMediaBytes = false, receiverMediaRequests = 0, waitingMediaServeFds = Set<Int32>(), _iFrameRenditionWithheld = false
    private var loggedPeers: Set<String> = [], mediaPlaylistBuildCount = 0, liveConnectionThreads = 0, liveNonLoopbackConnections = 0
    private var acceptFailureLog = LogThrottle(interval: 5), refusalLog = LogThrottle(interval: 5), strangerLog = LogThrottle(interval: 5)
    var lifetimeBytesSent: Int { counters.withLock { $0.bytesSent } }
    var requestCount: Int { counters.withLock { $0.requestCount } }
    var lifetimeSendfileBytes: Int { counters.withLock { $0.sendfileBytes } }
    var activeConnectionCount: Int { stateLock.withLock { clientFds.count } }
    var hasServedMediaSegment: Bool { stateLock.withLock { servedMediaBytes } }
    var receiverMediaRequestCount: Int { stateLock.withLock { receiverMediaRequests } }
    var hasWaitingMediaServe: Bool { stateLock.withLock { waitingMediaServeFds.contains { !Self.peerHasClosed($0) } } }
    var iFrameRenditionWithheld: Bool { stateLock.withLock { _iFrameRenditionWithheld } }
    var masterCarriesSupplementalCodecs: Bool { stateLock.withLock { provider?.masterSupplementalCodecs != nil } }
    var segmentCount: Int { provider?.segmentCount ?? 0 }
    private var livePlaylistPrefix: String { let g = provider?.livePlaylistGeneration ?? 0; return g == 0 ? "" : "live-\(g)/" }
    var playlistURL: URL? {
        stateLock.withLock {
            guard port > 0 else { return nil }
            let hasMaster = provider?.masterCodecs != nil || provider?.staticMasterPlaylistBody != nil
            return URL(string: "http://127.0.0.1:\(port)/\(pathToken)/\(livePlaylistPrefix)\(hasMaster ? "master.m3u8" : "media.m3u8")")
        }
    }
    var mediaPlaylistURL: URL? { stateLock.withLock { port > 0 ? URL(string: "http://127.0.0.1:\(port)/\(pathToken)/\(livePlaylistPrefix)media.m3u8") : nil } }
    var reducedHDRMasterPlaylistURL: URL? { stateLock.withLock { (port > 0 && provider?.masterCodecs != nil) ? URL(string: "http://127.0.0.1:\(port)/\(pathToken)/\(livePlaylistPrefix)master_hdr.m3u8") : nil } }
    init(provider: HLSSegmentProvider? = nil, subResourceBaseURL: URL? = nil, relay: HLSOriginRelay? = nil,
         unauthenticatedHeadSeconds: TimeInterval = HLSLocalServer.unauthenticatedHeadSeconds) {
        self.provider = provider; self.subResourceBaseURL = subResourceBaseURL
        self.relay = relay; self.unauthenticatedHeadDeadline = unauthenticatedHeadSeconds
    }
    func relayURL(for origin: URL) -> URL? {
        guard let relay, relay.allow(origin) != nil else { return nil }
        let p = stateLock.withLock { port }; return p > 0 ? relay.localURL(for: origin, port: p, token: pathToken) : nil
    }
    func renewedLivePlaylistURL(replacing url: URL) -> URL? {
        stateLock.withLock {
            guard port > 0, provider?.playlistType == .live, url.port == Int(port), Self.pathAfterToken(pathToken, in: url.path) != nil else { return nil }
            var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
            c?.path = "/\(pathToken)/\(livePlaylistPrefix)\(url.lastPathComponent)"; return c?.url
        }
    }

    /// The same playlist at an address nobody has asked for yet. A URL filter on the device can refuse one segment's
    /// address, and refuses it again on every retry. Segment addresses are relative to the playlist's, so all of
    /// them change with it. Live playlists have ``renewedLivePlaylistURL(replacing:)``.
    func freshAddress(for url: URL) -> URL? {
        stateLock.withLock {
            guard port > 0, let provider, provider.playlistType != .live, url.port == Int(port),
                  Self.pathAfterToken(pathToken, in: url.path) != nil else { return nil }
            addressRound += 1
            var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
            c?.path = "/\(pathToken)/r\(addressRound)/\(url.lastPathComponent)"; return c?.url
        }
    }

    // MARK: - Address, Token & Log Helpers
    /// `path` without the round that ``freshAddress(for:)`` put in front.
    static func pathWithoutAddressRound(_ path: String) -> String {
        let parts = path.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, parts[0].first == "r", Int(parts[0].dropFirst()) != nil else { return path }
        return "/" + parts[1]
    }
    static func pathAfterToken(_ token: String, in path: String) -> String? {
        let prefix = "/" + token; guard path.hasPrefix(prefix) else { return nil }
        let rest = path.dropFirst(prefix.count); return rest.first == "/" ? String(rest) : nil
    }
    static func livePlaylistRoute(_ path: String) -> (path: String, generation: Int) {
        let parts = path.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, parts[0].hasPrefix("live-"), let gen = Int(parts[0].dropFirst(5)), gen > 0 else { return (path, 0) }
        return ("/" + parts[1], gen)
    }
    static func requestLineForLog(method: Substring, routePath: String, query: String, version: Substring?) -> String {
        var line = "\(method) \(routePath)"
        if !query.isEmpty { line += "?\(query)" }; if let version { line += " \(version)" }
        return escapedForLog(line)
    }
    static func requestHeadersForLog(_ headerLines: [String]) -> String {
        headerLines.map { line in
            guard let colon = line.firstIndex(of: ":") else { return "?" }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            return escapedForLog(loggedRequestHeaderValues.contains(name.lowercased()) ? line : name, limit: maximumStrangerText)
        }.joined(separator: " | ")
    }
    static func escapedForLog(_ text: String, limit: Int = .max) -> String {
        let hex: [Character] = Array("0123456789ABCDEF"); var out = "", count = 0
        out.reserveCapacity(min(text.utf8.count, limit == .max ? text.utf8.count : limit + 3))
        for s in text.unicodeScalars {
            if count >= limit { out += "..."; break }
            if s.value < 0x20 || s.value == 0x7F {
                out.append("\\"); out.append("x"); out.append(hex[Int((s.value >> 4) & 0xF)]); out.append(hex[Int(s.value & 0xF)])
            } else { out.unicodeScalars.append(s) }
            count += 1
        }
        return out
    }
    static func bareAddress(_ address: String) -> String {
        var b = address.lowercased()
        if let z = b.firstIndex(of: "%") { b = String(b[..<z]) }
        if b.hasPrefix("::ffff:"), b.contains(".") { b = String(b.dropFirst(7)) }
        return b
    }
    static func isReceiverPeer(_ peer: String, ownAddresses: @autoclosure () -> Set<String>) -> Bool {
        let bare = bareAddress(peer); return !(bare.hasPrefix("127.") || bare == "::1") && !ownAddresses().contains(bare)
    }
    static func peerAddress(of fd: Int32) -> String? {
        var st = sockaddr_storage(), len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        guard withUnsafeMutablePointer(to: &st, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &len) == 0 } }) else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard withUnsafePointer(to: &st, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 } }) else { return nil }
        return host.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
    static func localActiveIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var byIface: [String: String] = [:]
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING | IFF_LOOPBACK)) == (IFF_UP | IFF_RUNNING),
                  let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name); guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                byIface[name] = host.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            }
        }
        return byIface["en0"] ?? byIface.keys.sorted().compactMap { byIface[$0] }.first
    }
    /// Device interface addresses, cached 1 s to avoid `getifaddrs` per AirPlay segment.
    static func ownIPAddresses() -> Set<String> {
        let now = uptimeSeconds()
        if let hit: Set<String> = ownIPCache.withLockUnchecked({ $0.expiresAt > now ? $0.addresses : nil }) { return hit }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var addresses: Set<String> = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) || sa.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                addresses.insert(bareAddress(host.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }))
            }
        }
        ownIPCache.withLockUnchecked { $0.addresses = addresses; $0.expiresAt = now + 1.0 }
        return addresses
    }
    private func noteMediaRequest(peer: String?) {
        if stateLock.withLock({ let first = !servedMediaBytes; servedMediaBytes = true; return first }) {
            mainVariantCond.lock(); mainVariantCond.broadcast(); mainVariantCond.unlock()
        }
        guard let peer, Self.isReceiverPeer(peer, ownAddresses: Self.ownIPAddresses()) else { return }
        stateLock.withLock { receiverMediaRequests += 1 }
    }
    private func waitForMainVariant() -> Bool {
        let deadline = Date().addingTimeInterval(Self.iFrameMainVariantWaitSeconds)
        mainVariantCond.lock(); defer { mainVariantCond.unlock() }
        while true {
            let (served, stopping): (Bool, Bool) = stateLock.withLock { (servedMediaBytes, shouldStop) }
            if served { return true }
            if stopping || Date() >= deadline { stateLock.withLock { _iFrameRenditionWithheld = !stopping }; return false }
            _ = mainVariantCond.wait(until: deadline)
        }
    }

    // MARK: - Lifecycle & 0 Hz Accept Loop
    func start() throws {
        try bindAndListen(port: 0, rebindGeneration: nil)
        #if os(iOS)
        let obs = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in self?.ensureListening() }
        if let prev: NSObjectProtocol = stateLock.withLock({ defer { foregroundObserver = obs }; return foregroundObserver }) { NotificationCenter.default.removeObserver(prev) }
        #endif
    }
    private func bindAndListen(port requestedPort: UInt16, rebindGeneration: UInt64?) throws {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP); guard fd >= 0 else { throw HLSLocalServerError.socketCreate(errno: errno) }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = requestedPort.bigEndian; addr.sin_addr.s_addr = inet_addr("0.0.0.0")
        guard withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }) else {
            let e = errno; close(fd); throw HLSLocalServerError.bind(errno: e)
        }
        guard listen(fd, 16) == 0 else { let e = errno; close(fd); throw HLSLocalServerError.listen(errno: e) }
        var actual = sockaddr_in(), actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &actual, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &actualLen) == 0 } }) else {
            let e = errno; close(fd); throw HLSLocalServerError.getsockname(errno: e)
        }
        let assignedPort = UInt16(bigEndian: actual.sin_port), newPipe = WakePipe()
        let (generation, prevPipe): (UInt64, WakePipe?) = try stateLock.withLock {
            if let rebindGeneration, shouldStop || listenGeneration != rebindGeneration { close(fd); throw HLSLocalServerError.stoppedDuringRebind }
            let old = wakePipe; listenFd = fd; wakePipe = newPipe; port = assignedPort
            shouldStop = false; listenerLost = false; listenGeneration &+= 1
            if !tokenRegistered { tokenRegistered = LogRedaction.register(pathToken) }
            return (listenGeneration, old)
        }
        prevPipe?.wake()
        EngineLog.emitLazy("[HLSLocalServer] Listening on port \(assignedPort)", category: .hlsServer)
        let accepter = Thread { [weak self] in
            guard let self else { close(fd); newPipe?.closeAll(); return }
            self.acceptLoop(listenFd: fd, wakePipe: newPipe, generation: generation)
        }
        accepter.name = "com.aetherengine.hls.accept"; accepter.qualityOfService = .userInitiated; accepter.start()
    }
    @discardableResult
    func ensureListening() -> Bool {
        let check: (lost: Bool, oldPort: UInt16, rebindGen: UInt64, oldPipe: WakePipe?) = stateLock.withLock {
            if shouldStop || port == 0 { return (false, 0, 0, nil) }
            let lost = listenerLost || !Self.stillBound(listenFd, port: port), oldPort = port; var oldPipe: WakePipe?
            if lost { listenerLost = true; listenGeneration &+= 1; listenFd = -1; oldPipe = wakePipe; wakePipe = nil }
            return (lost, oldPort, listenGeneration, oldPipe)
        }
        check.oldPipe?.wake()
        guard check.oldPort != 0 else { return false }; guard check.lost else { return true }
        do {
            try bindAndListen(port: check.oldPort, rebindGeneration: check.rebindGen)
            EngineLog.emitLazy("[HLSLocalServer] listener was reclaimed; listening on port \(check.oldPort) again", category: .hlsServer)
            return true
        } catch HLSLocalServerError.stoppedDuringRebind { return false } catch {
            stateLock.withLock { if listenGeneration == check.rebindGen { port = 0 } }
            EngineLog.emitLazy("[HLSLocalServer] listener was reclaimed and port \(check.oldPort) could not be bound again (\(error)); the session needs a new server", category: .hlsServer)
            return false
        }
    }
    static func stillBound(_ fd: Int32, port: UInt16) -> Bool {
        guard fd >= 0 else { return false }
        var addr = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let r = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return r == 0 && addr.sin_family == sa_family_t(AF_INET) && UInt16(bigEndian: addr.sin_port) == port
    }
    private func noteListenerLost(generation: UInt64, errno err: Int32) {
        let (cur, p): (Bool, UInt16) = stateLock.withLock { let c = !shouldStop && listenGeneration == generation; if c { listenerLost = true }; return (c, port) }
        if cur { EngineLog.emitLazy("[HLSLocalServer] listener on port \(p) lost (errno=\(err)); rebinding at the next request for the server", category: .hlsServer) }
    }
    #if DEBUG
    func reclaimListenerForTesting() {
        let fd = stateLock.withLock { listenFd }; guard fd >= 0 else { return }
        let null = open("/dev/null", O_RDONLY); if null >= 0 { _ = dup2(null, fd); close(null) }
    }
    #endif
    func stop() {
        let (obs, pipe, closingPort, clientCount, unreg): (NSObjectProtocol?, WakePipe?, UInt16, Int, Bool) = stateLock.withLock {
            let o = foregroundObserver; foregroundObserver = nil; let wp = wakePipe; wakePipe = nil
            shouldStop = true; listenFd = -1; listenGeneration &+= 1; let p = port; port = 0
            loggedMasterPlaylist = false; loggedReducedMasterPlaylist = false; loggedMediaPlaylist = false
            mediaPlaylistBuildCount = 0; cachedVODPlaylist = nil
            for fd in clientFds { shutdown(fd, SHUT_RDWR) }
            let n = clientFds.count; clientFds.removeAll(); let u = tokenRegistered; tokenRegistered = false
            return (o, wp, p, n, u)
        }
        pipe?.wake(); mainVariantCond.lock(); mainVariantCond.broadcast(); mainVariantCond.unlock()
        if let obs { NotificationCenter.default.removeObserver(obs) }
        defer { if unreg { LogRedaction.unregister(pathToken) } }
        EngineLog.emitLazy("[HLSLocalServer] stop: port \(closingPort) released, \(clientCount) connection(s) shut down", category: .hlsServer)
    }
    private func acceptLoop(listenFd fd: Int32, wakePipe: WakePipe?, generation: UInt64) {
        defer { close(fd); wakePipe?.closeAll() }
        let wakeReadFd = wakePipe?.readFd ?? -1
        while stateLock.withLock({ !shouldStop && listenGeneration == generation }) {
            let ready: Int32, listenRevents: Int16, wakeRevents: Int16
            if wakeReadFd >= 0 {
                var pfds = (pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeReadFd, events: Int16(POLLIN), revents: 0))
                ready = withUnsafeMutablePointer(to: &pfds) { $0.withMemoryRebound(to: pollfd.self, capacity: 2) { poll($0, 2, -1) } }
                listenRevents = pfds.0.revents; wakeRevents = pfds.1.revents
            } else {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                ready = poll(&pfd, 1, Self.acceptPollMilliseconds); listenRevents = pfd.revents; wakeRevents = 0
            }
            if ready == 0 || wakeRevents != 0 { continue }
            if ready < 0 { let err = errno; if err == EINTR { continue }; noteListenerLost(generation: generation, errno: err); return }
            if (listenRevents & Int16(POLLNVAL)) != 0 || ((listenRevents & Int16(POLLERR | POLLHUP)) != 0 && !Self.stillBound(fd, port: stateLock.withLock { port })) {
                noteListenerLost(generation: generation, errno: EBADF); return
            }
            var clientAddr = sockaddr_in(), clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &clientLen) } }
            if clientFd < 0 {
                let err = errno
                if err == EBADF || err == EINVAL || err == ENOTSOCK || (err == ECONNABORTED && !Self.stillBound(fd, port: stateLock.withLock { port })) {
                    noteListenerLost(generation: generation, errno: err); return
                }
                if err == EINTR || err == EAGAIN || err == ECONNABORTED { continue }
                if let sup = stateLock.withLock({ acceptFailureLog.admit(now: Self.uptimeSeconds()) }) {
                    EngineLog.emitLazy("[HLSLocalServer] accept failed errno=\(err)" + (sup > 0 ? " (\(sup) more since the last line)" : "") + ", backing off", category: .hlsServer)
                }
                usleep(Self.acceptFailureBackoffMicroseconds); continue
            }
            let isLoopback = clientAddr.sin_family == sa_family_t(AF_INET) && (UInt32(bigEndian: clientAddr.sin_addr.s_addr) >> 24) == 127
            var on: Int32 = 1
            _ = setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(clientFd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            let acceptedAt = Self.uptimeSeconds()
            let (full, refusalLine): (Bool, Int?) = stateLock.withLock {
                if liveConnectionThreads < Self.maxConcurrentConnections && (isLoopback || liveNonLoopbackConnections < Self.maxNonLoopbackConnections) {
                    liveConnectionThreads += 1; if !isLoopback { liveNonLoopbackConnections += 1 }; clientFds.insert(clientFd); return (false, nil)
                }
                return (true, refusalLog.admit(now: acceptedAt))
            }
            if full {
                if let sup = refusalLine {
                    EngineLog.emitLazy("[HLSLocalServer] refusing fd=\(clientFd) (\(isLoopback ? "loopback" : "LAN") peer): connection slots full" + (sup > 0 ? " (\(sup) more refused since the last line)" : ""), category: .hlsServer)
                }
                close(clientFd); continue
            }
            EngineLog.emitLazy("[HLSLocalServer] conn opened fd=\(clientFd)", category: .hlsServer, level: .verbose)
            let worker = Thread { [weak self] in
                defer { self?.stateLock.withLock { self?.liveConnectionThreads -= 1; if !isLoopback { self?.liveNonLoopbackConnections -= 1 } } }
                self?.handleConnection(clientFd, acceptedAt: acceptedAt)
            }
            worker.name = "com.aetherengine.hls.conn.\(clientFd)"; worker.qualityOfService = .userInitiated; worker.start()
        }
    }

    // MARK: - Per-Connection Handler & Request Router
    private func handleConnection(_ fd: Int32, acceptedAt: TimeInterval) {
        let scratch = ConnectionScratch(), peer = Self.peerAddress(of: fd)
        defer { stateLock.withLock { _ = clientFds.remove(fd) }; close(fd); EngineLog.emitLazy("[HLSLocalServer] conn closed fd=\(fd)", category: .hlsServer, level: .verbose) }
        var authenticated = false
        while !stateLock.withLock({ shouldStop }) {
            let firstDeadline = authenticated ? Self.uptimeSeconds() + Self.keepAliveIdleSeconds : acceptedAt + unauthenticatedHeadDeadline
            guard let req = readHTTPRequest(fd, firstByteDeadline: firstDeadline, authenticated: authenticated, scratch: scratch),
                  processRequest(req, on: fd, peer: peer, authenticated: authenticated, scratch: scratch) else { return }
            authenticated = true
        }
    }
    private func readHTTPRequest(_ fd: Int32, firstByteDeadline: TimeInterval, authenticated: Bool, scratch: ConnectionScratch) -> Data? {
        scratch.recvBuffer.removeAll(keepingCapacity: true); var deadline = firstByteDeadline
        while true {
            if authenticated && scratch.recvBuffer.isEmpty {
                if !scratch.recvTimeoutIsKeepAlive {
                    guard Self.setReceiveTimeout(fd, seconds: Self.keepAliveIdleSeconds) else { return nil }
                    scratch.recvTimeoutIsKeepAlive = true
                }
            } else {
                scratch.recvTimeoutIsKeepAlive = false
                let rem = deadline - Self.uptimeSeconds()
                guard rem > 0, Self.setReceiveTimeout(fd, seconds: rem) else {
                    EngineLog.emitLazy("[HLSLocalServer] request head deadline passed fd=\(fd) bytes=\(scratch.recvBuffer.count)" + (authenticated ? "" : " (connection never authenticated)"), category: .hlsServer, level: authenticated ? .info : .verbose)
                    return nil
                }
            }
            let n = recv(fd, scratch.recvChunk, ConnectionScratch.recvChunkSize, 0)
            if n == 0 { if !scratch.recvBuffer.isEmpty { emitRequestProblem("[HLSLocalServer] peer EOF mid-request fd=\(fd)", authenticated: authenticated) }; return nil }
            if n < 0 {
                let err = errno; if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { EngineLog.emitLazy("[HLSLocalServer] recv timeout fd=\(fd)", category: .hlsServer, level: authenticated ? .info : .verbose) }
                else { emitRequestProblem("[HLSLocalServer] recv error fd=\(fd) errno=\(err)", authenticated: authenticated) }
                return nil
            }
            if scratch.recvBuffer.isEmpty { deadline = min(deadline, Self.uptimeSeconds() + Self.requestHeadSeconds) }
            scratch.recvBuffer.append(scratch.recvChunk, count: n)
            if let end = Self.findHeadersTerminator(scratch.recvBuffer) { return scratch.recvBuffer.prefix(end + 4) }
            if scratch.recvBuffer.count > 8192 { emitRequestProblem("[HLSLocalServer] request too large fd=\(fd) bytes=\(scratch.recvBuffer.count)", authenticated: authenticated); return nil }
        }
    }
    private static func setReceiveTimeout(_ fd: Int32, seconds: TimeInterval) -> Bool {
        let whole = Int(seconds); var tv = timeval(tv_sec: whole, tv_usec: Int32(max(1, (seconds - Double(whole)) * 1_000_000)))
        return setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) == 0
    }
    private static func uptimeSeconds() -> TimeInterval { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000 }
    private static func findHeadersTerminator(_ buf: Data) -> Int? {
        guard buf.count >= 4 else { return nil }
        return buf.withUnsafeBytes { raw -> Int? in
            guard let b = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            for i in 0...(buf.count - 4) where b[i] == 0x0D && b[i + 1] == 0x0A && b[i + 2] == 0x0D && b[i + 3] == 0x0A { return i }
            return nil
        }
    }
    private func emitRequestProblem(_ line: String, authenticated: Bool) {
        guard !authenticated else { EngineLog.emitLazy(line, category: .hlsServer); return }
        guard let sup = stateLock.withLock({ strangerLog.admit(now: Self.uptimeSeconds()) }) else { return }
        EngineLog.emitLazy(line + (sup > 0 ? " (\(sup) more from unauthenticated connections since the last line)" : ""), category: .hlsServer)
    }
    private func processRequest(_ request: Data, on fd: Int32, peer: String?, authenticated: Bool, scratch: ConnectionScratch) -> Bool {
        counters.withLock { $0.requestCount &+= 1 }
        guard let text = String(data: request, encoding: .utf8) else {
            emitRequestProblem("[HLSLocalServer] non-UTF8 request bytes (\(request.count)B)", authenticated: authenticated); return false
        }
        let lineBreak = text.range(of: "\r\n"), firstLine = lineBreak.map { text[..<$0.lowerBound] } ?? text[...]
        let headerBlock = lineBreak.map { text[$0.upperBound...] } ?? text[text.endIndex...]
        let parts = firstLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            emitRequestProblem("[HLSLocalServer] malformed request line: '\(Self.escapedForLog(String(firstLine), limit: Self.maximumStrangerText))'", authenticated: authenticated); return false
        }
        let rawTarget = parts[1]
        let (path, query): (String, String) = rawTarget.firstIndex(of: "?").map { (String(rawTarget[..<$0]), String(rawTarget[rawTarget.index(after: $0)...])) } ?? (String(rawTarget), "")
        guard let routePath = Self.pathAfterToken(pathToken, in: path) else {
            emitRequestProblem("[HLSLocalServer] rejected request without a valid session token, -> 404: " + Self.escapedForLog(String(firstLine), limit: Self.maximumStrangerText), authenticated: authenticated)
            _ = send404(fd: fd, path: path, reason: "bad session token", logged: false); return false
        }
        let route = Self.livePlaylistRoute(Self.pathWithoutAddressRound(routePath))
        guard route.generation <= (provider?.livePlaylistGeneration ?? 0) else { return send404(fd: fd, path: routePath, reason: "unknown playlist generation") }
        let normalizedPath = (route.path == "/audio.m3u8") ? "/media.m3u8" : route.path
        let loggedRequest = Self.requestLineForLog(method: parts[0], routePath: routePath, query: query, version: parts.count > 2 ? parts[2] : nil)
        EngineLog.emitLazy("[HLSLocalServer] \(loggedRequest) fd=\(fd)", category: .hlsServer)
        let (isNewPeer, dumpHeaders): (Bool, Bool) = stateLock.withLock {
            let np = peer.map { loggedPeers.insert($0).inserted } ?? false, d = !loggedRequestHeaders; if d { loggedRequestHeaders = true }; return (np, d)
        }
        if isNewPeer, let peer { EngineLog.emitLazy("[HLSLocalServer] #227 client \(peer) first request: \(loggedRequest)", category: .hlsServer) }
        if dumpHeaders {
            let lines = headerBlock.split(whereSeparator: \.isNewline).map(String.init)
            EngineLog.emitLazy("[HLSLocalServer] first request headers fd=\(fd): \(Self.requestHeadersForLog(lines))", category: .hlsServer)
        }
        if normalizedPath == HLSOriginRelay.route { return handleRelayRequest(fd: fd, path: normalizedPath, query: query, headerBlock: headerBlock) }
        switch normalizedPath {
        case "/master.m3u8":
            guard let prov = provider, prov.masterCodecs != nil || prov.staticMasterPlaylistBody != nil else { return send404(fd: fd, path: normalizedPath, reason: "no masterCodecs") }
            let body = prov.staticMasterPlaylistBody ?? Self.buildMasterPlaylistText(provider: prov, subResourceBaseURL: subResourceBaseURL)
            if stateLock.withLock({ let f = !loggedMasterPlaylist; loggedMasterPlaylist = true; return f }) { EngineLog.emitLazy("[HLSLocalServer] master.m3u8 body:\n\(body)", category: .hlsServer) }
            return send200(fd: fd, path: normalizedPath, data: Data(body.utf8), contentType: "application/vnd.apple.mpegurl")
        case "/\(RemoteHLSMasterRewrite.servedVariantURI)":
            guard let body = provider?.servedVariantPlaylist(userAgent: Self.headerValue(named: "user-agent", in: headerBlock)) else { return send404(fd: fd, path: normalizedPath, reason: "no served origin variant") }
            return send200(fd: fd, path: normalizedPath, data: Data(body.utf8), contentType: "application/vnd.apple.mpegurl")
        case "/master_hdr.m3u8":
            guard let prov = provider, prov.masterCodecs != nil else { return send404(fd: fd, path: normalizedPath, reason: "no masterCodecs") }
            let body = Self.buildMasterPlaylistText(provider: prov, subResourceBaseURL: subResourceBaseURL, variant: .reducedHDR)
            if stateLock.withLock({ let f = !loggedReducedMasterPlaylist; loggedReducedMasterPlaylist = true; return f }) { EngineLog.emitLazy("[HLSLocalServer] \(normalizedPath) body:\n\(body)", category: .hlsServer) }
            return send200(fd: fd, path: normalizedPath, data: Data(body.utf8), contentType: "application/vnd.apple.mpegurl")
        case "/media.m3u8":
            if let p = provider, p.playlistType == .live {
                if let msn = Self.parseHLSMsn(query) {
                    if p.liveBlockingReloadEnabled, !p.waitForLiveSegment(index: msn, timeout: p.liveBlockingReloadHoldSeconds) {
                        return send503(fd: fd, path: normalizedPath, reason: "blocking reload msn=\(msn) unsatisfiable")
                    }
                } else { _ = p.waitForFirstLiveSegment(timeout: LiveEdgePolicy.firstServeTimeoutSeconds(edgeCushionSeconds: p.liveEdgeCushionSeconds)) }
            } else if let p = provider, p.playlistType == .event { _ = p.waitForSequentialStartupSegments(timeout: 30.0) }
            let payload = mediaPlaylistData(generation: route.generation)
            let (firstTime, periodic): (Bool, Bool) = stateLock.withLock {
                let f = !loggedMediaPlaylist; loggedMediaPlaylist = true; mediaPlaylistBuildCount += 1
                return (f, provider?.playlistType == .live && mediaPlaylistBuildCount % 10 == 0)
            }
            if firstTime || periodic {
                let lines = String(decoding: payload, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
                EngineLog.emitLazy("[HLSLocalServer] media.m3u8 head:\n\(lines.prefix(8).joined(separator: "\n"))", category: .hlsServer, level: .verbose)
                EngineLog.emitLazy("[HLSLocalServer] media.m3u8 tail:\n\(lines.suffix(6).joined(separator: "\n"))", category: .hlsServer, level: .verbose)
            }
            return send200(fd: fd, path: normalizedPath, data: payload, contentType: "application/vnd.apple.mpegurl")
        case let p where p.hasPrefix("/subs_") && p.hasSuffix(".m3u8"):
            guard let parsed = Self.parseSubsPath(p), let prov = provider else { return send404(fd: fd, path: normalizedPath, reason: "unparseable subtitle playlist path") }
            EngineLog.emitLazy("[HLSLocalServer] subtitle rendition selected: subs_\(parsed.ordinal).m3u8 fetched", category: .hlsServer)
            return send200(fd: fd, path: normalizedPath, data: Data(Self.buildSubtitleMediaPlaylistText(ordinal: parsed.ordinal, provider: prov, generation: route.generation).utf8), contentType: "application/vnd.apple.mpegurl")
        case let p where p.hasPrefix("/subs_") && p.hasSuffix(".vtt"):
            guard let parsed = Self.parseSubsPath(p), let seg = parsed.segment, let prov = provider else { return send404(fd: fd, path: normalizedPath, reason: "invalid subtitle segment") }
            let vtt: String
            switch prov.nativeSubtitleVTT(ordinal: parsed.ordinal, segmentIndex: seg) {
            case .ready(let body): vtt = body
            case .pending: return send503(fd: fd, path: normalizedPath, reason: "subtitle extraction is not complete")
            case .missing: return send404(fd: fd, path: normalizedPath, reason: "no subtitle segment for \(normalizedPath)")
            }
            let cues = vtt.components(separatedBy: "-->").count - 1
            if cues == 0, !prov.nativeSubtitleServesEmptyByDesign(ordinal: parsed.ordinal) {
                EngineLog.emitLazy("[HLSLocalServer] served an EMPTY subtitle .vtt ord=\(parsed.ordinal) seg=\(seg) bytes=\(vtt.utf8.count); the receiver caches this segment as it is and never asks again", category: .hlsServer)
            } else if cues > 0 {
                EngineLog.emitLazy("[HLSLocalServer] served subtitle .vtt ord=\(parsed.ordinal) seg=\(seg) bytes=\(vtt.utf8.count) cues=\(cues)", category: .hlsServer, level: .verbose)
            }
            return send200(fd: fd, path: normalizedPath, data: Data(vtt.utf8), contentType: "text/vtt")
        case "/iframe.m3u8":
            guard let prov = provider, prov.iFrameRenditionServed else { return send404(fd: fd, path: normalizedPath, reason: "no I-frame rendition") }
            if case .jpeg = prov.iFrameRenditionFormat, !waitForMainVariant() {
                EngineLog.emitLazy("[HLSLocalServer] i-frame rendition withheld: no media segment requested within \(Self.iFrameMainVariantWaitSeconds)s, so the HDR variant was refused", category: .hlsServer)
                return send404(fd: fd, path: normalizedPath, reason: "main variant not playing")
            }
            return send200(fd: fd, path: normalizedPath, data: Data(Self.buildIFramePlaylistText(provider: prov, subResourceBaseURL: subResourceBaseURL).utf8), contentType: "application/vnd.apple.mpegurl")
        case "/iframe_init.mp4":
            guard let data = provider?.iFrameInitSegment(), !data.isEmpty else { return send404(fd: fd, path: normalizedPath, reason: "I-frame init unavailable") }
            return send200(fd: fd, path: normalizedPath, data: data, contentType: "video/mp4")
        case let p where p.hasPrefix("/iframe") && p.hasSuffix(".mp4"):
            guard let idx = Self.parseIFramePath(p), let data = provider?.iFrameSegment(at: idx, isAbandoned: { Self.peerHasClosed(fd) }), !data.isEmpty else {
                return send404(fd: fd, path: normalizedPath, reason: "no I-frame for \(normalizedPath)")
            }
            return send200(fd: fd, path: normalizedPath, data: data, contentType: "video/mp4")
        case "/init.mp4":
            noteMediaRequest(peer: peer)
            guard let data = provider?.initSegment(), !data.isEmpty else { return send404(fd: fd, path: normalizedPath, reason: "init.mp4 empty (provider not ready?)") }
            return send200(fd: fd, path: normalizedPath, data: data, contentType: "video/mp4")
        default:
            if normalizedPath.hasPrefix("/init"), normalizedPath.hasSuffix(".mp4"), let v = Int(normalizedPath.dropFirst(5).dropLast(4)), v > 0 {
                guard let data = provider?.initSegment(versionID: v), !data.isEmpty else { return send404(fd: fd, path: normalizedPath, reason: "init\(v).mp4 not available") }
                return send200(fd: fd, path: normalizedPath, data: data, contentType: "video/mp4")
            }
            if normalizedPath.hasPrefix("/seg"), normalizedPath.hasSuffix(".mp4") { return handleSegmentRequest(fd: fd, path: normalizedPath, peer: peer, scratch: scratch) }
            return send404(fd: fd, path: normalizedPath, reason: "unknown path")
        }
    }
    private func handleRelayRequest(fd: Int32, path: String, query: String, headerBlock: Substring) -> Bool {
        guard let relay else { return send404(fd: fd, path: path, reason: "no relay mounted") }
        let listeningPort = stateLock.withLock { port }, chunked = EarlyHeaderState()
        let sink = HLSOriginRelay.Sink(
            head: { [weak self] status, cType, cRange, cLen in
                guard let self else { return false }
                if cLen < 0 { _ = chunked.markSentOnce() }
                let h = Self.relayResponseHeader(status: status, contentType: cType, contentRange: cRange, contentLength: cLen)
                EngineLog.emitLazy("[HLSLocalServer] -> \(status) relay stream bytes=\(cLen) type=\(cType)", category: .hlsServer, level: .verbose)
                return self.writeAll(fd: fd, data: Data(h.utf8), path: "\(path) [header]")
            },
            body: { [weak self] chunk in
                guard let self else { return false }
                return chunked.wasSent ? self.writeChunkedFrame(fd: fd, data: chunk, final: false, path: path) : self.writeAll(fd: fd, data: chunk, path: path)
            },
            connected: { !Self.peerHasClosed(fd) })
        switch relay.respond(query: query, host: Self.headerValue(named: "host", in: headerBlock),
                             range: Self.headerValue(named: "range", in: headerBlock), port: listeningPort, token: pathToken, sink: sink) {
        case nil: return send404(fd: fd, path: path, reason: "relay names no origin")
        case .answer(let ans):
            let h = Self.relayResponseHeader(status: ans.status, contentType: ans.contentType, contentRange: ans.contentRange, contentLength: ans.body.count)
            EngineLog.emitLazy("[HLSLocalServer] -> \(ans.status) relay bytes=\(ans.body.count) type=\(ans.contentType)", category: .hlsServer, level: .verbose)
            return writeHeaderAndBody(fd: fd, header: Data(h.utf8), body: ans.body, path: path)
        case .streamed(let ok): return (ok && chunked.wasSent) ? writeAll(fd: fd, data: Self.chunkedFinal, path: path) : ok
        }
    }
    private func handleSegmentRequest(fd: Int32, path: String, peer: String?, scratch: ConnectionScratch) -> Bool {
        noteMediaRequest(peer: peer)
        let indexStr = path.dropFirst(4).dropLast(4)
        guard let index = Int(indexStr), index >= 0 else { return send404(fd: fd, path: path, reason: "unparseable seg index '\(indexStr)'") }
        let run = provider?.noteSegmentRequest(index) ?? 0
        func delivered(_ ok: Bool) -> Bool { provider?.didServeMediaSegment(index: index, delivered: ok, run: run); return ok }
        func refused(_ ok: Bool) -> Bool { provider?.didServeMediaSegment(index: index, delivered: false, run: run); return ok }
        if let url = provider?.mediaSegmentURL(at: index) {
            let outcome = send200File(fd: fd, path: path, fileURL: url, contentType: "video/mp4", segmentIndex: index, scratch: scratch)
            switch outcome.body { case .segment: return delivered(outcome.writeSucceeded); case .refusal: return refused(outcome.writeSucceeded); case .retry: return outcome.writeSucceeded }
        }
        let early = EarlyHeaderState()
        stateLock.withLock { _ = waitingMediaServeFds.insert(fd) }
        let source = provider?.mediaSegmentSource(at: index, onSlow: { [weak self] in
            guard let self, early.markSentOnce() else { return }
            EngineLog.emitLazy("[HLSLocalServer] seg\(index): slow serve, sending early chunked header", category: .hlsServer)
            _ = self.writeAll(fd: fd, data: Self.chunkedResponseHeader(contentType: "video/mp4"), path: "\(path) [early header]")
        })
        stateLock.withLock { _ = waitingMediaServeFds.remove(fd) }
        if case .progressive(let reader) = source {
            if early.markSentOnce(), !writeAll(fd: fd, data: Self.chunkedResponseHeader(contentType: "video/mp4"), path: "\(path) [progressive header]") { return refused(false) }
            return delivered(sendProgressiveBody(fd: fd, path: path, reader: reader))
        }
        let data: Data? = { if case .data(let d) = source { return d }; return nil }()
        if early.wasSent {
            guard let data, !data.isEmpty else {
                EngineLog.emitLazy("[HLSLocalServer] seg\(index): early-header serve missed; closing connection for AVPlayer retry", category: .hlsServer); return refused(false)
            }
            EngineLog.emitLazy("[HLSLocalServer] -> 200 \(path) bytes=\(data.count) type=video/mp4 [chunked, early header]", category: .hlsServer, level: .verbose)
            return delivered(writeChunkedFrame(fd: fd, data: data, final: true, path: path))
        }
        if let data, !data.isEmpty { return delivered(send200(fd: fd, path: path, data: data, contentType: "video/mp4")) }
        let count = provider?.segmentCount ?? -1, reason = "segment[\(index)] empty (segmentCount=\(count))"
        switch Self.classifySegmentResponse(index: index, segmentCount: count, hasData: false, liveGone: provider?.liveSegmentIsGone(index) ?? false) {
        case .retryLater: return send503(fd: fd, path: path, reason: reason)
        case .serve, .notFound: return refused(send404(fd: fd, path: path, reason: reason))
        }
    }
    private func mediaPlaylistData(generation: Int) -> Data {
        guard let prov = provider else { return Data("#EXTM3U\n".utf8) }
        if prov.playlistType == .vod && generation == 0 && prov.livePlaylistGeneration == 0 {
            let count = prov.segmentCount, indep = prov.segmentsStartOnRandomAccess
            if count > 0, let hit: Data = stateLock.withLock({
                guard let c = cachedVODPlaylist, c.segmentCount == count, c.independent == indep else { return nil }; return c.data
            }) { return hit }
            let data = Data(Self.buildMediaPlaylistText(provider: prov, subResourceBaseURL: subResourceBaseURL, generation: 0).utf8)
            if count > 0 { stateLock.withLock { cachedVODPlaylist = (count, indep, data) } }
            return data
        }
        return Data(Self.buildMediaPlaylistText(provider: prov, subResourceBaseURL: subResourceBaseURL, generation: generation).utf8)
    }

    // MARK: - HTTP Framing & Zero-Copy Socket I/O
    static func chunkedResponseHeader(contentType: String) -> Data {
        Data("HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nTransfer-Encoding: chunked\r\nAccess-Control-Allow-Origin: *\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n".utf8)
    }
    static func chunkFrameHeader(size: Int) -> Data { Data("\(String(size, radix: 16))\r\n".utf8) }
    private func sendProgressiveBody(fd: Int32, path: String, reader: ProgressiveSegmentReader) -> Bool {
        let prov = self.provider; var sent = 0
        while true {
            stateLock.withLock { _ = waitingMediaServeFds.insert(fd) }
            let next = reader.next(isCancelled: { Self.peerHasClosed(fd) })
            stateLock.withLock { _ = waitingMediaServeFds.remove(fd) }
            switch next {
            case .bytes(let data):
                guard writeChunkedFrame(fd: fd, data: data, final: false, path: path) else { return false }
                sent += data.count; prov?.didDeliverProgressiveChunk(index: reader.index)
            case .finished:
                EngineLog.emitLazy("[HLSLocalServer] -> 200 \(path) bytes=\(sent) type=video/mp4 [progressive]", category: .hlsServer, level: .verbose)
                return writeAll(fd: fd, data: Self.chunkedFinal, path: "\(path) [chunk final]")
            case .abandoned:
                EngineLog.emitLazy("[HLSLocalServer] \(path): the producer abandoned this segment after \(sent) B sent; closing so AVPlayer asks for it again", category: .hlsServer); return false
            case .cancelled:
                EngineLog.emitLazy("[HLSLocalServer] \(path): the client closed the connection after \(sent) B sent", category: .hlsServer, level: .verbose); return false
            }
        }
    }
    /// Formats hex chunk header on the stack and writes `(hexHead, data, trailer)` in one `writev(2)`.
    private func writeChunkedFrame(fd: Int32, data: Data, final: Bool, path: String) -> Bool {
        guard !data.isEmpty else { return final ? writeAll(fd: fd, data: Self.chunkedFinal, path: path) : true }
        let trailer = final ? Self.chunkedFinalTrailerBytes : Self.chunkFrameTrailerBytes
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 20) { hexBuf in
            hexBuf[18] = 0x0D; hexBuf[19] = 0x0A; var pos = 18, v = UInt(data.count)
            repeat { pos -= 1; let d = UInt8(v & 0xF); hexBuf[pos] = d < 10 ? 0x30 &+ d : 0x57 &+ d; v >>= 4 } while v != 0
            return data.withUnsafeBytes { bRaw in
                trailer.withUnsafeBytes { tRaw in
                    var iovs = (iovec(iov_base: UnsafeMutableRawPointer(hexBuf.baseAddress!.advanced(by: pos)), iov_len: 20 - pos),
                                iovec(iov_base: bRaw.baseAddress.map { UnsafeMutableRawPointer(mutating: $0) }, iov_len: bRaw.count),
                                iovec(iov_base: UnsafeMutableRawPointer(mutating: tRaw.baseAddress!), iov_len: tRaw.count))
                    return withUnsafeMutablePointer(to: &iovs) { $0.withMemoryRebound(to: iovec.self, capacity: 3) { writevAll(fd: fd, iovecs: $0, count: 3, path: path) } }
                }
            }
        }
    }
    private static func responseHeader(status: String, contentLength: Int, contentType: String?) -> Data {
        var h = "HTTP/1.1 \(status)\r\n"
        if let contentType { h += "Content-Type: \(contentType)\r\n" }
        h += "Content-Length: \(contentLength)\r\n"
        if contentType != nil { h += "Access-Control-Allow-Origin: *\r\nCache-Control: no-cache\r\n" }
        return Data((h + "Connection: keep-alive\r\n\r\n").utf8)
    }
    private func send200(fd: Int32, path: String, data: Data, contentType: String) -> Bool {
        let h = Self.responseHeader(status: "200 OK", contentLength: data.count, contentType: contentType)
        EngineLog.emitLazy("[HLSLocalServer] -> 200 \(path) bytes=\(data.count) type=\(contentType)", category: .hlsServer, level: .verbose)
        return writeHeaderAndBody(fd: fd, header: h, body: data, path: path)
    }
    /// POSIX `open`/`fstat` + per-connection 256 KiB buffer + `writev(2)` (no `sendfile(2)` per tvOS SIGSYS).
    private func send200File(fd: Int32, path: String, fileURL: URL, contentType: String, segmentIndex: Int? = nil, scratch: ConnectionScratch) -> (body: FileServeBody, writeSucceeded: Bool) {
        let fileFd = fileURL.path.withCString { Darwin.open($0, O_RDONLY | O_CLOEXEC) }; var st = stat()
        SegmentFileCaching.bypass(fileFd)
        let fileSize = (fileFd >= 0 && fstat(fileFd, &st) == 0) ? Int(st.st_size) : 0
        if fileSize <= 0 {
            if fileFd >= 0 { close(fileFd) }
            let reason = "file \(fileURL.lastPathComponent) missing or empty"
            if let segmentIndex, Self.classifySegmentResponse(index: segmentIndex, segmentCount: provider?.segmentCount ?? -1, hasData: false) == .retryLater {
                return (.retry, send503(fd: fd, path: path, reason: reason))
            }
            return (.refusal, send404(fd: fd, path: path, reason: reason))
        }
        defer { close(fileFd) }
        let header = Self.responseHeader(status: "200 OK", contentLength: fileSize, contentType: contentType)
        EngineLog.emitLazy("[HLSLocalServer] -> 200 \(path) bytes=\(fileSize) type=\(contentType) [filestream]", category: .hlsServer, level: .verbose)
        let buffer = scratch.fileBuffer; var totalSent = 0, headerSent = false
        while totalSent < fileSize {
            let nRead = read(fileFd, buffer, min(ConnectionScratch.fileChunkSize, fileSize - totalSent))
            if nRead < 0 { if errno == EINTR { continue }; EngineLog.emitLazy("[HLSLocalServer] file read failed \(path): errno=\(errno) sent=\(totalSent)", category: .hlsServer); return (.segment, false) }
            if nRead == 0 { EngineLog.emitLazy("[HLSLocalServer] short file \(path): sent=\(totalSent) expected=\(fileSize)", category: .hlsServer); return (.segment, false) }
            if !headerSent {
                headerSent = true
                let ok = header.withUnsafeBytes { hRaw -> Bool in
                    var iovs = (iovec(iov_base: UnsafeMutableRawPointer(mutating: hRaw.baseAddress!), iov_len: hRaw.count),
                                iovec(iov_base: UnsafeMutableRawPointer(buffer), iov_len: nRead))
                    return withUnsafeMutablePointer(to: &iovs) { $0.withMemoryRebound(to: iovec.self, capacity: 2) { writevAll(fd: fd, iovecs: $0, count: 2, path: path) } }
                }
                guard ok else { return (.segment, false) }
            } else if !writePointer(fd: fd, base: UnsafeRawPointer(buffer), count: nRead, path: path) { return (.segment, false) }
            totalSent += nRead; counters.withLockUnchecked { $0.sendfileBytes &+= nRead }
        }
        return (.segment, true)
    }
    static func requestHeader(named name: String, in lines: [String]) -> String? {
        let wanted = name.lowercased() + ":"
        for line in lines where line.lowercased().hasPrefix(wanted) { return line.dropFirst(wanted.count).trimmingCharacters(in: .whitespaces) }
        return nil
    }
    private static func headerValue(named name: String, in headerBlock: Substring) -> String? {
        let wantedCount = name.utf8.count
        for line in headerBlock.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon]
            if key.utf8.count == wantedCount, key.caseInsensitiveCompare(name) == .orderedSame {
                return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
    static func relayResponseHeader(status: Int, contentType: String, contentRange: String?, contentLength: Int) -> String {
        var h = "HTTP/1.1 \(status) \(reasonPhrase(status))\r\n" + (contentLength < 0 ? "Transfer-Encoding: chunked\r\n" : "Content-Length: \(contentLength)\r\n") + "Content-Type: \(headerValue(contentType))\r\n"
        if let contentRange { h += "Content-Range: \(headerValue(contentRange))\r\n" }
        return h + "Accept-Ranges: bytes\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n"
    }
    static func headerValue(_ raw: String) -> String { String(String.UnicodeScalarView(raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }.prefix(512))) }
    static func reasonPhrase(_ status: Int) -> String {
        switch status { case 200: return "OK"; case 206: return "Partial Content"; case 400: return "Bad Request"; case 403: return "Forbidden"; case 404: return "Not Found"; case 416: return "Range Not Satisfiable"; case 502: return "Bad Gateway"; default: return "Status \(status)" }
    }
    private func send404(fd: Int32, path: String, reason: String, logged: Bool = true) -> Bool {
        if logged { EngineLog.emitLazy("[HLSLocalServer] -> 404 \(path) reason=\(reason)", category: .hlsServer) }
        return writeAll(fd: fd, data: Self.responseHeader(status: "404 Not Found", contentLength: 0, contentType: nil), path: path)
    }
    private func send503(fd: Int32, path: String, reason: String) -> Bool {
        EngineLog.emitLazy("[HLSLocalServer] -> 503 \(path) reason=\(reason)", category: .hlsServer)
        return writeAll(fd: fd, data: Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nRetry-After: 1\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n".utf8), path: path)
    }
    static func classifySegmentResponse(index: Int, segmentCount: Int, hasData: Bool, liveGone: Bool = false) -> SegmentResponseKind {
        if hasData { return .serve }; if liveGone { return .notFound }
        return (index >= 0 && segmentCount > 0 && index < segmentCount) ? .retryLater : .notFound
    }
    private func writeHeaderAndBody(fd: Int32, header: Data, body: Data, path: String) -> Bool {
        if body.isEmpty { return writeAll(fd: fd, data: header, path: path) }
        return header.withUnsafeBytes { hRaw in
            body.withUnsafeBytes { bRaw in
                var iovs = (iovec(iov_base: UnsafeMutableRawPointer(mutating: hRaw.baseAddress!), iov_len: hRaw.count),
                            iovec(iov_base: UnsafeMutableRawPointer(mutating: bRaw.baseAddress!), iov_len: bRaw.count))
                return withUnsafeMutablePointer(to: &iovs) { $0.withMemoryRebound(to: iovec.self, capacity: 2) { writevAll(fd: fd, iovecs: $0, count: 2, path: path) } }
            }
        }
    }
    private func writevAll(fd: Int32, iovecs: UnsafeMutablePointer<iovec>, count: Int, path: String) -> Bool {
        var idx = 0, total = 0; for i in 0..<count { total += iovecs[i].iov_len }
        while idx < count && iovecs[idx].iov_len == 0 { idx += 1 }
        while idx < count {
            let n = Darwin.writev(fd, iovecs.advanced(by: idx), Int32(count - idx))
            if n < 0 { if errno == EINTR { continue }; EngineLog.emitLazy("[HLSLocalServer] send failed for \(path): errno=\(errno)", category: .hlsServer); return false }
            if n == 0 { EngineLog.emitLazy("[HLSLocalServer] send returned 0 for \(path)", category: .hlsServer); return false }
            var rem = n; while idx < count && rem >= iovecs[idx].iov_len { rem -= iovecs[idx].iov_len; idx += 1 }
            if idx < count && rem > 0 { iovecs[idx].iov_base = iovecs[idx].iov_base?.advanced(by: rem); iovecs[idx].iov_len -= rem }
        }
        if total > 0 { counters.withLockUnchecked { $0.bytesSent &+= total } }; return true
    }
    private func writeAll(fd: Int32, data: Data, path: String) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { raw in raw.baseAddress.map { writePointer(fd: fd, base: $0, count: raw.count, path: path) } ?? false }
    }
    private func writePointer(fd: Int32, base: UnsafeRawPointer, count: Int, path: String) -> Bool {
        var written = 0
        while written < count {
            let n = send(fd, base.advanced(by: written), count - written, 0)
            if n < 0 { if errno == EINTR { continue }; EngineLog.emitLazy("[HLSLocalServer] send failed for \(path): errno=\(errno)", category: .hlsServer); return false }
            if n == 0 { EngineLog.emitLazy("[HLSLocalServer] send returned 0 for \(path)", category: .hlsServer); return false }
            written += n
        }
        if count > 0 { counters.withLockUnchecked { $0.bytesSent &+= count } }; return true
    }

    // MARK: - Playlist Construction
    static func parseHLSMsn(_ query: String) -> Int? {
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == "_HLS_msn", let n = Int(kv[1]), n >= 0 { return n }
        }
        return nil
    }
    static func masterAudioSummary(_ master: String) -> String {
        func q(_ v: String?) -> String { v.map { "\"\($0)\"" } ?? "none" }
        let lines = master.split(whereSeparator: \.isNewline).map(String.init)
        let codecs = lines.first { $0.hasPrefix("#EXT-X-STREAM-INF:") }.flatMap { HLSPlaylistParser.attribute("CODECS", in: $0) }
        let rendition = lines.first { $0.hasPrefix("#EXT-X-MEDIA:") && HLSPlaylistParser.attribute("TYPE", in: $0) == "AUDIO" }
        return "codecs=\(q(codecs)) audioRendition=\(rendition == nil ? "no" : "yes") channels=\(q(rendition.flatMap { HLSPlaylistParser.attribute("CHANNELS", in: $0) }))"
    }
    /// Fast fixed-point `%.3f` formatter (zero ObjC `String(format:)` / `NSString` bridging).
    static func appendFixed3(_ value: Double, to out: inout String) {
        guard value.isFinite, abs(value) < 1e12 else { out += String(format: "%.3f", value); return }
        let scaled = (value * 1000.0).rounded(.toNearestOrEven); if scaled < 0 { out.append("-") }
        let mag = Int64(abs(scaled)), frac = Int(mag % 1000); out += "\(mag / 1000)."
        var d = (UInt8(0x30 + frac / 100), UInt8(0x30 + (frac / 10) % 10), UInt8(0x30 + frac % 10))
        withUnsafeBytes(of: &d) { out += String(decoding: $0, as: UTF8.self) }
    }
    private static func fixed3(_ value: Double) -> String { var s = ""; appendFixed3(value, to: &s); return s }
    static func videoCodecs(of codecs: String) -> String {
        let prefixes = ["avc1", "avc3", "hvc1", "hev1", "dvh1", "dvhe", "av01", "vp09"]
        let video = codecs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { e in prefixes.contains { e.hasPrefix($0) } }
        return video.isEmpty ? codecs : video.joined(separator: ",")
    }
    static func peerHasClosed(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0; let n = recv(fd, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
        return n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
    }
    static func parseIFramePath(_ path: String) -> Int? {
        guard path.hasPrefix("/iframe"), path.hasSuffix(".mp4") else { return nil }
        let d = path.dropFirst(7).dropLast(4); return (!d.isEmpty && d.allSatisfy(\.isNumber)) ? Int(d) : nil
    }
    static func parseSubsPath(_ path: String) -> (ordinal: Int, segment: Int?)? {
        let name = path.hasPrefix("/") ? path.dropFirst() : path[...]; guard name.hasPrefix("subs_") else { return nil }
        var body = name.dropFirst(5); if let dot = body.lastIndex(of: ".") { body = body[..<dot] }
        let parts = body.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let ord = Int(first) else { return nil }
        if parts.count == 2 { guard let seg = Int(parts[1]) else { return nil }; return (ord, seg) }
        return (ord, nil)
    }
    private static func uriPrefix(for base: URL?) -> String { guard let s = base?.absoluteString else { return "" }; return s.hasSuffix("/") ? s : s + "/" }
    static func buildMasterPlaylistText(provider: HLSSegmentProvider, subResourceBaseURL: URL? = nil, variant: MasterPlaylistVariant = .primary) -> String {
        guard let codecs = provider.masterCodecs else { return "#EXTM3U\n" }
        var lines = ["#EXTM3U", provider.masterVideoLayout != nil ? "#EXT-X-VERSION:12" : "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"]
        let bandwidth = provider.masterBandwidth ?? 5_000_000
        var streamInf = ["BANDWIDTH=\(bandwidth)"]
        if let avg = provider.masterAverageBandwidth { streamInf.append("AVERAGE-BANDWIDTH=\(avg)") }
        streamInf.append("CODECS=\"\(codecs)\"")
        if variant == .primary, let sup = provider.masterSupplementalCodecs { streamInf.append("SUPPLEMENTAL-CODECS=\"\(sup)\"") }
        if let res = provider.masterResolution { streamInf.append("RESOLUTION=\(res.width)x\(res.height)") }
        if let fps = provider.masterFrameRate { streamInf.append("FRAME-RATE=\(fixed3(fps))") }
        if let range = provider.masterVideoRange { streamInf.append("VIDEO-RANGE=\(range.rawValue)") }
        if let hdcp = provider.masterHDCPLevel { streamInf.append("HDCP-LEVEL=\(hdcp)") }
        if let layout = provider.masterVideoLayout { streamInf.append("REQ-VIDEO-LAYOUT=\"\(layout)\"") }
        if provider.masterAudioRendition != nil { streamInf.append("AUDIO=\"aud\"") }
        if let cc = provider.masterClosedCaptions { streamInf.append("CLOSED-CAPTIONS=\(cc)") }
        if let audio = provider.masterAudioRendition {
            var attrs = ["TYPE=AUDIO", "GROUP-ID=\"aud\"", "NAME=\"\(audio.name)\""]
            if let lang = audio.language { attrs.append("LANGUAGE=\"\(lang)\"") }
            attrs.append(contentsOf: ["DEFAULT=YES", "AUTOSELECT=YES"])
            if let ch = provider.masterAudioChannels { attrs.append("CHANNELS=\"\(ch)\"") }
            lines.append("#EXT-X-MEDIA:\(attrs.joined(separator: ","))")
            for alt in provider.masterAudioAlternates {
                var a = ["TYPE=AUDIO", "GROUP-ID=\"aud\"", "NAME=\"\(alt.name)\""]
                if let lang = alt.language { a.append("LANGUAGE=\"\(lang)\"") }
                a.append(contentsOf: ["DEFAULT=NO", "AUTOSELECT=NO"])
                if alt.channels > 0 { a.append("CHANNELS=\"\(alt.channels)\"") }
                lines.append("#EXT-X-MEDIA:\(a.joined(separator: ","))")
            }
        }
        let subRenditions = provider.nativeSubtitleRenditions, hi = provider.nativeSubtitleHearingImpairedOrdinals
        for r in subRenditions {
            var a = ["TYPE=SUBTITLES", "GROUP-ID=\"subs\"", "NAME=\"\(r.name)\""]
            if let lang = r.language { a.append("LANGUAGE=\"\(lang)\"") }
            if hi.contains(r.ordinal) { a.append("CHARACTERISTICS=\"\(Self.sdhCharacteristics)\"") }
            a.append(contentsOf: ["DEFAULT=NO", "AUTOSELECT=NO", "URI=\"subs_\(r.ordinal).m3u8\""])
            lines.append("#EXT-X-MEDIA:\(a.joined(separator: ","))")
        }
        if !subRenditions.isEmpty { streamInf.append("SUBTITLES=\"subs\"") }
        lines.append("#EXT-X-STREAM-INF:\(streamInf.joined(separator: ","))"); lines.append("media.m3u8")
        if provider.iFrameRenditionServed, case .jpeg(let w, let h, let bw) = provider.iFrameRenditionFormat {
            lines.append("#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=\(bw),CODECS=\"mjpg\",RESOLUTION=\(w)x\(h),VIDEO-RANGE=SDR,URI=\"iframe.m3u8\"")
        } else if provider.iFrameRenditionServed {
            var a = ["BANDWIDTH=\(bandwidth)", "CODECS=\"\(videoCodecs(of: codecs))\""]
            if variant == .primary, let sup = provider.masterSupplementalCodecs { a.append("SUPPLEMENTAL-CODECS=\"\(sup)\"") }
            if let res = provider.masterResolution { a.append("RESOLUTION=\(res.width)x\(res.height)") }
            if let range = provider.masterVideoRange { a.append("VIDEO-RANGE=\(range.rawValue)") }
            a.append("URI=\"iframe.m3u8\""); lines.append("#EXT-X-I-FRAME-STREAM-INF:\(a.joined(separator: ","))")
        }
        return lines.joined(separator: "\n") + "\n"
    }
    static func buildIFramePlaylistText(provider: HLSSegmentProvider, subResourceBaseURL: URL? = nil) -> String {
        let count = provider.segmentCount; var durations = [Double](); durations.reserveCapacity(count); var maxDur = 0.0
        for i in 0..<count { let d = provider.segmentDuration(at: i); durations.append(d); maxDur = max(maxDur, d) }
        let td = LiveEdgePolicy.targetDurationSeconds(maxSegmentDuration: maxDur, cutTargetSeconds: nil, cadenceFloorSeconds: nil), prefix = uriPrefix(for: subResourceBaseURL)
        var out = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-I-FRAMES-ONLY\n#EXT-X-TARGETDURATION:\(td)\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MAP:URI=\"\(prefix)iframe_init.mp4\"\n"
        out.reserveCapacity(out.utf8.count + count * 36)
        for i in 0..<count { out += "#EXTINF:"; appendFixed3(durations[i], to: &out); out += ",\n\(prefix)iframe\(i).mp4\n" }
        return out + "#EXT-X-ENDLIST\n"
    }
    static func buildSubtitleMediaPlaylistText(ordinal: Int, provider: HLSSegmentProvider, generation: Int? = nil) -> String {
        renderMediaPlaylist(provider: provider, kind: .subtitle(ordinal: ordinal), generation: generation)
    }
    static func buildMediaPlaylistText(provider: HLSSegmentProvider, subResourceBaseURL: URL? = nil, generation: Int? = nil) -> String {
        renderMediaPlaylist(provider: provider, kind: .video(subResourceBaseURL: subResourceBaseURL), generation: generation)
    }
    private static func renderMediaPlaylist(provider: HLSSegmentProvider, kind: MediaPlaylistKind, generation: Int?) -> String {
        let snap = provider.mediaPlaylistSnapshot(generation: generation), firstVisible = snap.firstVisible; var count = snap.visibleCount
        if case .subtitle(let ordinal) = kind, provider.nativeSubtitleWholeProgram {
            var total = 0.0; for e in snap.entries { total += e.duration }
            let td = LiveEdgePolicy.targetDurationSeconds(maxSegmentDuration: total, cutTargetSeconds: nil, cadenceFloorSeconds: nil)
            return "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(td)\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:\(fixed3(total))\nsubs_\(ordinal)_0.vtt\n#EXT-X-ENDLIST\n"
        }
        let typeIsEvent = snap.playlistType == .event && !snap.endlistAdded
        let liveOutage = snap.playlistType == .live && !snap.endlistAdded && (snap.retiredEnd != nil || snap.liveOutageEndlist)
        let typeIsLive = snap.playlistType == .live && !snap.endlistAdded && !liveOutage
        var maxDur = 0.0; for e in snap.entries { maxDur = max(maxDur, e.duration) }
        let td = (typeIsLive || liveOutage)
            ? provider.liveTargetDurationSeconds(maxSegmentDuration: maxDur, generation: snap.requestedGeneration)
            : LiveEdgePolicy.targetDurationSeconds(maxSegmentDuration: maxDur, cutTargetSeconds: nil, cadenceFloorSeconds: nil)
        if typeIsLive || liveOutage {
            for rel in 0..<(count - firstVisible) where !LiveTargetDurationSeal.accepts(snap.entries[rel].duration, target: td) { count = firstVisible + rel; break }
        }
        let entryCount = max(0, count - firstVisible); var out = ""; out.reserveCapacity(256 + entryCount * 36); out += "#EXTM3U\n#EXT-X-VERSION:7\n"
        switch kind {
        case .video(let base):
            if typeIsLive {
                out += "#EXT-X-SERVER-CONTROL:" + (snap.liveBlockingReloadEnabled ? "CAN-BLOCK-RELOAD=YES," : "") + "HOLD-BACK="
                appendFixed3(LiveEdgePolicy.holdBackSeconds(targetDuration: td, edgeCushionSeconds: snap.liveEdgeCushionSeconds), to: &out); out += "\n"
            }
            out += "#EXT-X-TARGETDURATION:\(td)\n#EXT-X-MEDIA-SEQUENCE:\(firstVisible)\n"
            if (typeIsLive || liveOutage) && snap.retiredEnd == nil { provider.noteServedLiveItemAxis(firstVisible: firstVisible) }
            if typeIsLive || liveOutage { out += "#EXT-X-DISCONTINUITY-SEQUENCE:\(snap.discontinuitySequence)\n" }
            if typeIsLive, let rejoin = snap.liveRejoinStart,
               let offset = LiveEdgePolicy.rejoinStartTimeOffset(
                   segmentIndex: rejoin.segmentIndex, secondsIntoSegment: rejoin.secondsIntoSegment,
                   firstVisible: firstVisible, visibleCount: count, targetDuration: td,
                   segmentDuration: { idx in let r = idx - firstVisible; return (r >= 0 && r < snap.entries.count) ? snap.entries[r].duration : provider.segmentDuration(at: idx) }) {
                let tag = "#EXT-X-START:TIME-OFFSET=\(fixed3(offset)),PRECISE=YES"; out += "\(tag)\n"
                EngineLog.emitLazy("[HLSLocalServer] #454 serving \(tag) for segment \(rejoin.segmentIndex) + \(String(format: "%.2f", rejoin.secondsIntoSegment))s, \(entryCount) segment(s) listed from seg\(firstVisible)", category: .session)
                provider.noteServedLiveRejoinPlacement(timeOffset: offset, firstVisible: firstVisible)
            }
            if typeIsLive { out += "#EXT-X-SODALITE-REFRESH:\(snap.refreshCounter)\n" }
            else if typeIsEvent { out += "#EXT-X-PLAYLIST-TYPE:EVENT\n#EXT-X-SODALITE-REFRESH:\(snap.refreshCounter)\n" }
            else if !liveOutage {
                out += "#EXT-X-PLAYLIST-TYPE:VOD\n"
                if snap.segmentsStartOnRandomAccess { out += "#EXT-X-INDEPENDENT-SEGMENTS\n" }
            }
            let prefix = uriPrefix(for: base); var lastInit = snap.initialInitVersionID
            out += lastInit == 0 ? "#EXT-X-MAP:URI=\"\(prefix)init.mp4\"\n" : "#EXT-X-MAP:URI=\"\(prefix)init\(lastInit).mp4\"\n"
            for rel in 0..<entryCount {
                let e = snap.entries[rel]
                if e.discontinuous { out += "#EXT-X-DISCONTINUITY\n" }
                if e.initVersionID != lastInit { lastInit = e.initVersionID; out += lastInit == 0 ? "#EXT-X-MAP:URI=\"\(prefix)init.mp4\"\n" : "#EXT-X-MAP:URI=\"\(prefix)init\(lastInit).mp4\"\n" }
                if snap.playlistType == .event, e.duration <= 0 { continue }
                out += "#EXTINF:"; appendFixed3(e.duration, to: &out); out += ",\n\(prefix)seg\(firstVisible + rel).mp4\n"
            }
        case .subtitle(let ordinal):
            out += "#EXT-X-TARGETDURATION:\(td)\n#EXT-X-MEDIA-SEQUENCE:\(firstVisible)\n"
            if typeIsLive { out += "#EXT-X-DISCONTINUITY-SEQUENCE:\(snap.discontinuitySequence)\n" }
            else if typeIsEvent { out += "#EXT-X-PLAYLIST-TYPE:EVENT\n" }
            else { out += "#EXT-X-PLAYLIST-TYPE:VOD\n" }
            for rel in 0..<entryCount {
                let e = snap.entries[rel]
                if typeIsLive && e.discontinuous { out += "#EXT-X-DISCONTINUITY\n" }
                out += "#EXTINF:"; appendFixed3(e.duration, to: &out); out += ",\nsubs_\(ordinal)_\(firstVisible + rel).vtt\n"
            }
        }
        if !typeIsLive && (snap.endlistAdded || !typeIsEvent || liveOutage) { out += "#EXT-X-ENDLIST\n" }
        return out
    }
}

enum HLSLocalServerError: Error, CustomStringConvertible, LocalizedError {
    case socketCreate(errno: Int32), bind(errno: Int32), listen(errno: Int32), getsockname(errno: Int32), stoppedDuringRebind
    var description: String {
        switch self {
        case .socketCreate(let e): "HLSLocalServer: socket() failed (errno=\(e))"
        case .bind(let e): "HLSLocalServer: bind() failed (errno=\(e))"
        case .listen(let e): "HLSLocalServer: listen() failed (errno=\(e))"
        case .getsockname(let e): "HLSLocalServer: getsockname() failed (errno=\(e))"
        case .stoppedDuringRebind: "HLSLocalServer: stopped while its port was bound again"
        }
    }
    var errorDescription: String? { description }
}

struct LogThrottle {
    let interval: TimeInterval; private var lastEmitted: TimeInterval?, suppressed = 0
    init(interval: TimeInterval) { self.interval = interval }
    mutating func admit(now: TimeInterval) -> Int? {
        if let lastEmitted, now - lastEmitted < interval { suppressed += 1; return nil }
        lastEmitted = now; defer { suppressed = 0 }; return suppressed
    }
}
