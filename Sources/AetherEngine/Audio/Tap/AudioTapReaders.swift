import Foundation
import AVFAudio
import os

// MARK: - AudioTapReaderSelection & AudioTapHLSVariantResolver

enum AudioTapReaderKind: Equatable { case loopback, software, remoteHLS, none }

enum AudioTapReaderSelection {
    static func kind(backend: PlaybackBackend, hasLoopbackSession: Bool, nativeRemoteHLS: Bool, hasLoadedURL: Bool) -> AudioTapReaderKind {
        switch backend {
        case .software: .software
        case .native: hasLoopbackSession ? .loopback : (nativeRemoteHLS && hasLoadedURL ? .remoteHLS : .none)
        default: .none
        }
    }
}

enum AudioTapHLSVariantResolver {
    static func pickAudioURI(from playlist: HLSPlaylist) -> String? {
        guard case .master(let master) = playlist, let best = master.variants.min(by: { $0.bandwidth < $1.bandwidth }) else { return nil }
        if let group = best.audioGroupID, master.demuxedAudioGroupIDs.contains(group) {
            let renditions = master.audioRenditions.filter { $0.groupID == group }
            if let r = renditions.first(where: \.isDefault) ?? renditions.first { return r.uri }
        }
        return best.uri
    }
}

// MARK: - AudioTapHLSFetcher

final class AudioTapHLSFetcher: @unchecked Sendable {
    enum FetchError: Error, CustomStringConvertible, LocalizedError {
        case http(Int), invalidPlaylist(String), unresolvable
        var description: String {
            switch self {
            case .http(let s): "AudioTapHLSFetcher: HTTP \(s)"
            case .invalidPlaylist(let r): "AudioTapHLSFetcher: invalid playlist (\(r))"
            case .unresolvable: "AudioTapHLSFetcher: unresolvable URI"
            }
        }
        var errorDescription: String? { description }
    }

    private static let maximumPlaylistBytes = 8 * 1024 * 1024, maximumSegmentBytes = BoundedFetch.segmentLimit(forDuration: 0)
    private let session: URLSession, credentials: CredentialScope
    private let keyCache = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])

    init(session: URLSession? = nil, httpHeaders: [String: String] = [:], credentialOrigin: URL? = nil) {
        if let session { self.session = session } else {
            let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 10; cfg.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: EngineNetwork.configure(cfg), delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
        }
        credentials = CredentialScope(headers: httpHeaders, anchor: credentialOrigin)
    }

    private func get(_ url: URL, limit: Int) async throws -> (Data, URLResponse) {
        var req = URLRequest(engineURL: url)
        for (k, v) in credentials.headers(for: url) { req.setValue(v, forHTTPHeaderField: k) }
        do { return try await BoundedFetch.data(for: req, session: session, limit: limit) }
        catch let e as BoundedFetch.Exceeded { throw FetchError.invalidPlaylist("body exceeds \(e.limit) bytes") }
    }

    func fetchPlaylist(_ url: URL) async throws -> (HLSPlaylist, URL) {
        let (data, resp) = try await get(url, limit: Self.maximumPlaylistBytes)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else { throw FetchError.http(status) }
        guard let text = String(data: data, encoding: .utf8) else { throw FetchError.invalidPlaylist("non-UTF8") }
        return (try HLSPlaylistParser.parse(text), resp.url ?? url)
    }

    func fetchSegment(_ url: URL, crypt: HLSSegmentCrypt?, base: URL) async throws -> Data {
        let (data, resp) = try await get(url, limit: Self.maximumSegmentBytes)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        if status == 404 { return Data() }
        guard (200..<300).contains(status) else { throw FetchError.http(status) }
        guard let crypt else { return data }
        guard let keyURL = HLSPlaylistParser.resolve(uri: crypt.keyURI, against: base) else { throw FetchError.unresolvable }
        let key = try await fetchKey(keyURL)
        guard let plain = HLSSegmentDecryptor.decryptAES128CBC(data, key: key, iv: crypt.iv) else { throw FetchError.invalidPlaylist("aes-128 decrypt failed") }
        return plain
    }

    private func fetchKey(_ url: URL) async throws -> Data {
        let k = url.absoluteString
        if let cached = keyCache.withLock({ $0[k] }) { return cached }
        let (data, resp) = try await get(url, limit: BoundedFetch.keyLimit)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status), data.count == 16 else { throw FetchError.http(status) }
        keyCache.withLock { $0[k] = data }; return data
    }
}

// MARK: - LoopbackAudioReader & AudioTapHLSReader

final class LoopbackAudioReader: @unchecked Sendable {
    struct Dependencies: @unchecked Sendable {
        let playhead: @Sendable () -> Double?, shiftSeconds: @Sendable () -> Double
        let anchorIndex: @Sendable (Double) -> Int, initData: @Sendable (Int) -> Data?
        let segmentData: @Sendable (Int) -> Data?, highestStoredIndex: @Sendable () -> Int
        let decodeSegment: @Sendable (Data, Data) -> [AudioTapChunk], emit: @Sendable (AudioTapBuffer) -> Void
    }

    enum StepResult: Equatable { case decoded, slept, reanchored }
    static let maxMissStreak = 3

    private let deps: Dependencies, condition = NSCondition()
    private var stopped = false, nextIndex: Int?, lastDecodedEndPTS: Double?, previousPlayhead: Double?
    private var held = AudioTapHeldBuffers(), pendingDiscontinuity = true, missStreak = 0

    init(deps: Dependencies) { self.deps = deps }

    func start() {
        let thread = Thread { [weak self] in
            while let self, !self.condition.withLock({ self.stopped }) {
                if self.runOnce() != .decoded {
                    self.condition.lock(); if !self.stopped { self.condition.wait(until: Date().addingTimeInterval(0.25)) }; self.condition.unlock()
                }
            }
        }
        thread.name = "com.aetherengine.audiotap"; thread.qualityOfService = .utility; thread.start()
    }

    func stop() { condition.lock(); stopped = true; condition.broadcast(); condition.unlock() }

    func runOnce() -> StepResult {
        let playhead = deps.playhead() ?? 0
        let decision = AudioTapPacing.decide(lastDecodedEndPTS: lastDecodedEndPTS, playhead: playhead, previousPlayhead: previousPlayhead,
                                             leadSeconds: AudioTapDefaults.leadSeconds, toleranceSeconds: AudioTapDefaults.toleranceSeconds)
        previousPlayhead = playhead
        switch decision {
        case .reanchor:
            nextIndex = deps.anchorIndex(playhead); lastDecodedEndPTS = nil; held.clear(); pendingDiscontinuity = true; missStreak = 0; return .reanchored
        case _ where !held.isEmpty: return releaseHeld(playhead: playhead) ? .decoded : .slept
        case .sleep: return .slept
        case .decodeNext: break
        }
        let idx = nextIndex ?? deps.anchorIndex(playhead); nextIndex = idx
        guard let segment = deps.segmentData(idx) else {
            if idx > deps.highestStoredIndex() { missStreak = 0; return .slept }
            missStreak += 1; if missStreak >= Self.maxMissStreak { nextIndex = idx + 1; pendingDiscontinuity = true; missStreak = 0 }
            return .slept
        }
        missStreak = 0
        guard let initBlob = deps.initData(idx) else { return .slept }
        let chunks = deps.decodeSegment(initBlob, segment)
        guard !chunks.isEmpty else { nextIndex = idx + 1; pendingDiscontinuity = true; return .slept }
        let shift = deps.shiftSeconds()
        for c in chunks {
            held.append(start: c.ptsSeconds, buffer: AudioTapBuffer(buffer: c.buffer, sourceTime: c.ptsSeconds + shift, discontinuity: pendingDiscontinuity, channels: c.channels))
            pendingDiscontinuity = false
        }
        nextIndex = idx + 1; _ = releaseHeld(playhead: playhead); return .decoded
    }

    private func releaseHeld(playhead: Double) -> Bool {
        guard let end = held.release(before: playhead + AudioTapDefaults.leadSeconds,
                                     droppingEndsBefore: playhead - AudioTapDefaults.toleranceSeconds, emit: deps.emit) else { return false }
        lastDecodedEndPTS = end; return true
    }
}

final class AudioTapHLSReader: @unchecked Sendable {
    struct Dependencies: @unchecked Sendable {
        let playhead: @Sendable () -> Double?, mediaURL: URL
        let fetchPlaylist: @Sendable (URL) async throws -> HLSMediaPlaylist
        let fetchSegment: @Sendable (_ uri: String, _ crypt: HLSSegmentCrypt?) async throws -> Data
        let decodeSegment: @Sendable (Data) -> [AudioTapChunk], emit: @Sendable (AudioTapBuffer) -> Void
    }

    enum StepResult: Equatable { case decoded, slept, reanchored, finished }

    private let deps: Dependencies, lock = NSLock()
    private var task: Task<Void, Never>?, stopped = false, isVOD = false
    private var durations: [Double] = [], cumulativeStart: [Double] = [], playlist: HLSMediaPlaylist?
    private var tracker = HLSPlaylistTracker(), nextIndex: Int?, lastDecodedEndPTS: Double?, lastEmittedEndPTS: Double?
    private var previousPlayhead: Double?, held = AudioTapHeldBuffers(), pendingDiscontinuity = true

    init(deps: Dependencies) { self.deps = deps }
    func start() { task = BlockingWork.detached(priority: .utility) { [self] in await run() } }
    func stop() { lock.withLock { () -> Task<Void, Never>? in stopped = true; defer { task = nil }; return task }?.cancel() }
    func primeForTest(playlist: HLSMediaPlaylist) { prime(playlist: playlist) }

    private func run() async {
        guard let media = try? await deps.fetchPlaylist(deps.mediaURL) else { return }
        prime(playlist: media)
        while !lock.withLock({ stopped }) {
            let step = isVOD ? await stepVOD() : await stepLive()
            if step == .finished { return }
            if step != .decoded { try? await Task.sleep(nanoseconds: 250_000_000) }
        }
    }

    private func prime(playlist media: HLSMediaPlaylist) {
        playlist = media; isVOD = media.hasEndList; durations = media.segments.map(\.duration); cumulativeStart = []
        var acc = 0.0; for d in durations { cumulativeStart.append(acc); acc += d }
    }

    func stepVOD() async -> StepResult {
        guard let media = playlist else { return .finished }
        let playhead = deps.playhead() ?? 0
        let decision = AudioTapPacing.decide(lastDecodedEndPTS: lastEmittedEndPTS, playhead: playhead, previousPlayhead: previousPlayhead,
                                             leadSeconds: AudioTapDefaults.leadSeconds, toleranceSeconds: AudioTapDefaults.toleranceSeconds)
        previousPlayhead = playhead
        switch decision {
        case .reanchor:
            nextIndex = VideoSegmentProvider.segmentIndex(forPlaylistTime: playhead, durations: durations)
            lastDecodedEndPTS = nil; lastEmittedEndPTS = nil; held.clear(); pendingDiscontinuity = true; return .reanchored
        case _ where !held.isEmpty: return releaseHeld(playhead: playhead) ? .decoded : .slept
        case .sleep: return .slept
        case .decodeNext: break
        }
        let idx = nextIndex ?? VideoSegmentProvider.segmentIndex(forPlaylistTime: playhead, durations: durations); nextIndex = idx
        guard idx < media.segments.count else { return .slept }
        let seg = media.segments[idx]
        guard let bytes = try? await deps.fetchSegment(seg.uri, seg.crypt), !bytes.isEmpty else { nextIndex = idx + 1; pendingDiscontinuity = true; return .slept }
        let chunks = deps.decodeSegment(bytes)
        guard !chunks.isEmpty else { nextIndex = idx + 1; pendingDiscontinuity = true; return .slept }
        stamp(chunks: chunks, segmentStart: cumulativeStart[idx]) { held.append(start: $0, buffer: $1) }
        nextIndex = idx + 1; _ = releaseHeld(playhead: playhead); return .decoded
    }

    private func releaseHeld(playhead: Double) -> Bool {
        guard let end = held.release(before: playhead + AudioTapDefaults.leadSeconds,
                                     droppingEndsBefore: playhead - AudioTapDefaults.toleranceSeconds, emit: deps.emit) else { return false }
        lastEmittedEndPTS = end; return true
    }

    func stepLive() async -> StepResult {
        guard let media = try? await deps.fetchPlaylist(deps.mediaURL) else { return .slept }
        prime(playlist: media)
        let fresh = tracker.newSegments(in: media); guard !fresh.isEmpty else { return .slept }
        for seg in fresh {
            if lock.withLock({ stopped }) { return .slept }
            if seg.discontinuityBefore { pendingDiscontinuity = true }
            guard let bytes = try? await deps.fetchSegment(seg.uri, seg.crypt), !bytes.isEmpty else { pendingDiscontinuity = true; continue }
            let chunks = deps.decodeSegment(bytes)
            if chunks.isEmpty { pendingDiscontinuity = true; continue }
            stamp(chunks: chunks, segmentStart: lastDecodedEndPTS ?? (deps.playhead() ?? 0)) { _, buf in deps.emit(buf) }
        }
        return .decoded
    }

    private func stamp(chunks: [AudioTapChunk], segmentStart: Double, deliver: (Double, AudioTapBuffer) -> Void) {
        var cursor = pendingDiscontinuity ? segmentStart : (lastDecodedEndPTS ?? segmentStart)
        for c in chunks {
            deliver(cursor, AudioTapBuffer(buffer: c.buffer, sourceTime: cursor, discontinuity: pendingDiscontinuity, channels: c.channels))
            pendingDiscontinuity = false; cursor += Double(c.buffer.frameLength) / AudioTapDefaults.sampleRate
        }
        lastDecodedEndPTS = cursor
    }
}
