import AVFoundation
import Foundation
import os
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// In-band CEA-608 / A53 SEI closed-caption tap (#77, #131).
final class ClosedCaptionTap: @unchecked Sendable {
    private static let retentionSeconds: Double = 180, provisionalDwell: Double = 12

    private struct State {
        let decoder = CEA608Decoder()
        var lastPTS: Double = -1, cues: [SubtitleCue] = [], openCueID: Int?, nextID = 0, publishSeq = 0
        var resetRequested = false, reorder = A53ReorderBuffer(), reorderOverflowLogged = false, a53Detected = false
    }

    private weak var engine: AetherEngine?
    let ccStreamIndex: Int32
    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    init(engine: AetherEngine, ccStreamIndex: Int32) { self.engine = engine; self.ccStreamIndex = ccStreamIndex }
    func requestReset() { lock.withLockUnchecked { $0.resetRequested = true } }
    static func containsRealCaptionData(_ pairs: [A53ReorderBuffer.Pair]) -> Bool { pairs.contains { ($0.d0 & 0x7F) != 0 || ($0.d1 & 0x7F) != 0 } }

    func ingestA53(_ triplets: [CCDataParser.CCTriplet], ptsSeconds: Double, dtsSeconds: Double?) {
        let pairs = triplets.filter { $0.type == 0 }.map { A53ReorderBuffer.Pair(d0: $0.data0, d1: $0.data1) }
        guard !pairs.isEmpty else { return }
        let (detected, pub) = lock.withLockUnchecked { s -> (Bool, ([SubtitleCue], Int)?) in
            Self.consumeReset(&s); let det = Self.detect(&s, pairs)
            let ready = s.reorder.insert(pts: ptsSeconds, pairs: pairs, dts: dtsSeconds)
            if s.reorder.overflowed, !s.reorderOverflowLogged {
                s.reorderOverflowLogged = true
                EngineLog.emitLazy("[AetherEngine] A53 reorder buffer overflow (non-monotonic video DTS?)", category: .engine)
            }
            var changed = false
            for g in ready { changed = Self.feed(&s, pairs: g.pairs, pts: g.pts) || changed }
            guard changed else { return (det, nil) }
            Self.prune(&s, referencePTS: s.lastPTS); s.publishSeq += 1; return (det, (s.cues, s.publishSeq))
        }
        emitSideEffects(detected: detected, publication: pub)
    }

    func ingestA53Ordered(_ triplets: [CCDataParser.CCTriplet], ptsSeconds: Double) {
        let pairs = triplets.filter { $0.type == 0 }.map { A53ReorderBuffer.Pair(d0: $0.data0, d1: $0.data1) }
        guard !pairs.isEmpty else { return }
        let (detected, pub) = lock.withLockUnchecked { s -> (Bool, ([SubtitleCue], Int)?) in
            Self.consumeReset(&s); let det = Self.detect(&s, pairs)
            guard Self.feed(&s, pairs: pairs, pts: ptsSeconds) else { return (det, nil) }
            Self.prune(&s, referencePTS: ptsSeconds); s.publishSeq += 1; return (det, (s.cues, s.publishSeq))
        }
        emitSideEffects(detected: detected, publication: pub)
    }

    func ingest(_ packet: UnsafePointer<AVPacket>, timeBase tb: AVRational) {
        let triplets = CCDataParser.parseCCDataTriplets(packet: packet).filter { $0.type == 0 }
        guard !triplets.isEmpty else { return }
        let raw = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        let parsedPTS: Double? = (raw != Int64.min && tb.num > 0 && tb.den > 0) ? Double(raw) * Double(tb.num) / Double(tb.den) : nil
        let pairs = triplets.map { A53ReorderBuffer.Pair(d0: $0.data0, d1: $0.data1) }
        let pub = lock.withLockUnchecked { s -> ([SubtitleCue], Int)? in
            let pts = parsedPTS ?? (s.lastPTS >= 0 ? s.lastPTS : 0)
            Self.consumeReset(&s)
            guard Self.feed(&s, pairs: pairs, pts: pts) else { return nil }
            Self.prune(&s, referencePTS: pts); s.publishSeq += 1; return (s.cues, s.publishSeq)
        }
        emitSideEffects(detected: false, publication: pub)
    }

    private func emitSideEffects(detected: Bool, publication: ([SubtitleCue], Int)?) {
        if detected { Task { @MainActor [weak engine, weak self] in if let self { engine?.notifyA53CaptionsDetected(from: self) } } }
        if let (snap, seq) = publication {
            let idx = ccStreamIndex
            Task { @MainActor [weak engine, weak self] in if let self { engine?.updateClosedCaptionCues(snap, seq: seq, ccStreamIndex: idx, from: self) } }
        }
    }

    private static func consumeReset(_ s: inout State) {
        guard s.resetRequested else { return }
        s.resetRequested = false; s.reorder.reset(); s.decoder.reset(); s.cues.removeAll(keepingCapacity: true); s.openCueID = nil
    }
    private static func detect(_ s: inout State, _ pairs: [A53ReorderBuffer.Pair]) -> Bool {
        guard !s.a53Detected, containsRealCaptionData(pairs) else { return false }; s.a53Detected = true; return true
    }
    private static func feed(_ s: inout State, pairs: [A53ReorderBuffer.Pair], pts: Double) -> Bool {
        if s.lastPTS >= 0, pts < s.lastPTS - 1.0 { s.decoder.reset(); s.cues.removeAll(keepingCapacity: true); s.openCueID = nil }
        s.lastPTS = pts; var changed = false
        for p in pairs { for action in s.decoder.feed(p.d0, p.d1) { applyAction(&s, action, pts: pts); changed = true } }
        return changed
    }
    private static func applyAction(_ s: inout State, _ action: CEA608Decoder.Action, pts: Double) {
        if let id = s.openCueID, let idx = s.cues.firstIndex(where: { $0.id == id }) {
            let c = s.cues[idx]; if c.endTime > pts, c.startTime <= pts { s.cues[idx] = c.with(endTime: pts) }; s.openCueID = nil
        }
        guard case .display(let text) = action, !text.isEmpty else { return }
        if let existing = s.cues.first(where: { abs($0.startTime - pts) < 0.10 && $0.text == text }) { s.openCueID = existing.id; return }
        let id = s.nextID; s.nextID += 1
        let cue = SubtitleCue(id: id, startTime: pts, endTime: pts + provisionalDwell, body: .text(text))
        s.cues.insert(cue, at: AetherEngine.upperBoundByStartTime(cue.startTime, in: s.cues)); s.openCueID = id
    }
    private static func prune(_ s: inout State, referencePTS: Double) {
        let cutoff = referencePTS - retentionSeconds
        if cutoff > 0 { s.cues.removeAll { $0.endTime < cutoff && $0.id != s.openCueID } }
    }
}

extension AetherEngine {
    // MARK: - Closed captions (#77, #131)

    public static let a53ClosedCaptionTrackID = 99_608

    func activeSubtitleStreamIsClosedCaption(_ streamIndex: Int32) -> Bool {
        subtitleTracks.first(where: { $0.id == Int(streamIndex) }).map { Self.isEmbeddedClosedCaptionCodec($0.codec) } ?? false
    }

    var demuxableClosedCaptionTrack: TrackInfo? {
        subtitleTracks.first { Self.isEmbeddedClosedCaptionCodec($0.codec) && $0.id != Self.a53ClosedCaptionTrackID }
    }

    @MainActor
    func notifyA53CaptionsDetected(from tap: ClosedCaptionTap) {
        guard closedCaptionTap === tap, !subtitleTracks.contains(where: { $0.id == Self.a53ClosedCaptionTrackID }) else { return }
        subtitleTracks.append(TrackInfo(id: Self.a53ClosedCaptionTrackID, name: "Closed Captions", codec: "eia_608", language: nil, isDefault: false))
        EngineLog.emitLazy("[AetherEngine] A53 captions detected, surfaced synthetic CC track id=\(Self.a53ClosedCaptionTrackID)", category: .engine)
    }

    func setupClosedCaptionTapIfNeeded(session: HLSVideoEngine) {
        closedCaptionTap = nil; ccCueSnapshot = []; ccLastSnapshotSeq = 0; ccNativeStore = nil
        if let ccTrack = demuxableClosedCaptionTrack {
            let idx = Int32(ccTrack.id), tap = ClosedCaptionTap(engine: self, ccStreamIndex: idx)
            closedCaptionTap = tap; session.closedCaptionStreamIndexForSession = idx
            session.closedCaptionObserverForSession = { [weak tap] packet, tb in tap?.ingest(packet, timeBase: tb) }
            EngineLog.emitLazy("[AetherEngine] CC tap armed on source stream=\(idx)", category: .engine)
            return
        }
        let tap = ClosedCaptionTap(engine: self, ccStreamIndex: Int32(Self.a53ClosedCaptionTrackID))
        closedCaptionTap = tap
        session.a53CaptionObserverForSession = { [weak tap] triplets, pts, dts, tb in
            guard pts != Int64.min, tb.num > 0, tb.den > 0 else { return }
            let scale = Double(tb.num) / Double(tb.den)
            tap?.ingestA53(triplets, ptsSeconds: Double(pts) * scale, dtsSeconds: dts != Int64.min ? Double(dts) * scale : nil)
        }
        EngineLog.emitLazy("[AetherEngine] A53 SEI caption tap armed (synthetic id \(Self.a53ClosedCaptionTrackID))", category: .engine)
    }

    @MainActor
    func updateClosedCaptionCues(_ snapshot: [SubtitleCue], seq: Int, ccStreamIndex: Int32, from tap: ClosedCaptionTap) {
        guard closedCaptionTap === tap, seq > ccLastSnapshotSeq else { return }
        ccLastSnapshotSeq = seq; ccCueSnapshot = snapshot
        if let ccNativeStore { ccNativeStore.replaceCues(snapshot); nativeVideoSession?.notifySubtitleUpdate() }
        if isSubtitleActive(for: .primary), activeEmbeddedSubtitleStreamIndex == ccStreamIndex { subtitleCues = snapshot }
    }

    // MARK: - Live HLS WebVTT subtitle renditions (AE#359)

    public static let liveSubtitleRenditionTrackIDBase = 300_000
    static let liveSubtitleBackfillSeconds: TimeInterval = 120
    nonisolated static let maxLiveSubtitleCues = 2000

    static func isLiveSubtitleRenditionTrackID(_ id: Int) -> Bool { id >= liveSubtitleRenditionTrackIDBase && id < liveSubtitleRenditionTrackIDBase + 1_000 }
    nonisolated static func liveSubtitleRenditionCredentials(headers: [String: String], source: IOReader?) -> CredentialScope {
        CredentialScope(headers: headers, anchor: (source as? LiveIngestSourceInfo)?.credentialOrigin)
    }

    func surfaceLiveSubtitleRenditions(_ renditions: [LiveSubtitleRenditionInfo]) {
        guard !renditions.isEmpty else { return }
        liveSubtitleRenditions = renditions
        for (ordinal, r) in renditions.enumerated() {
            subtitleTracks.append(TrackInfo(id: Self.liveSubtitleRenditionTrackIDBase + ordinal, name: r.name.isEmpty ? (r.language ?? "Subtitles") : r.name,
                                            codec: "webvtt", language: r.language, isDefault: r.isDefault, isForced: r.isForced))
        }
        EngineLog.emitLazy("[AetherEngine] surfaced \(renditions.count) live subtitle rendition(s) from id \(Self.liveSubtitleRenditionTrackIDBase)", category: .engine)
    }

    func selectLiveSubtitleRendition(id: Int) {
        let ordinal = id - Self.liveSubtitleRenditionTrackIDBase
        guard ordinal >= 0, ordinal < liveSubtitleRenditions.count else { return }
        let rendition = liveSubtitleRenditions[ordinal]
        cancelSidecarTask(); clearSubtitleDrainTarget(channel: .primary, reason: .liveRenditionSelected)
        liveSubtitleFetchTask?.cancel()
        isSubtitleActive = true; activeEmbeddedSubtitleStreamIndex = -1; activeSubtitleTrackIndex = id; isLoadingSubtitles = false; subtitleCues = []
        EngineLog.emitLazy("[LiveSubs] selected rendition \(rendition.language ?? "und") -> \(rendition.playlistURL.lastPathComponent)", category: .engine)
        liveSubtitleFetchTask = Task { [weak self] in await self?.runLiveSubtitleFetchLoop(rendition: rendition, trackID: id) }
    }

    private func runLiveSubtitleFetchLoop(rendition: LiveSubtitleRenditionInfo, trackID: Int) async {
        guard let anchorWall = (customReader as? LiveIngestSourceInfo)?.joinWallClock else {
            EngineLog.emitLazy("[LiveSubs] upstream carries no EXT-X-PROGRAM-DATE-TIME, cues cannot be placed", category: .engine); return
        }
        var anchorEngineTime = playlistShiftSeconds, seen: Set<String> = [], cueIndex = WebVTTSegmentParser.Index()
        var loggedFirstBatch = false, pollsSinceStateLine = 0
        let credentials = Self.liveSubtitleRenditionCredentials(headers: loadedOptions.httpHeaders, source: customReader)
        while !Task.isCancelled {
            guard activeSubtitleTrackIndex == trackID else { return }
            if abs(playlistShiftSeconds - anchorEngineTime) > 0.5 {
                EngineLog.emitLazy(String(format: "[LiveSubs] source axis moved %.3f -> %.3f, re-anchoring", anchorEngineTime, playlistShiftSeconds), category: .engine)
                anchorEngineTime = playlistShiftSeconds; cueIndex.reset(); subtitleCues = []; seen = []
            }
            var pollInterval = 2.0
            do {
                guard let media = try await Self.fetchLiveSubtitleRenditionPlaylist(rendition.playlistURL, headers: credentials.headers(for: rendition.playlistURL)) else { return }
                pollInterval = Self.liveSubtitlePollInterval(targetDuration: media.targetDuration)
                let backfillFrom = anchorWall.addingTimeInterval(clock.currentTime - liveSessionShiftSeconds - Self.liveSubtitleBackfillSeconds)
                for segment in media.segments {
                    if let end = segment.programDateTime?.addingTimeInterval(segment.duration), end < backfillFrom { seen.insert(segment.uri); continue }
                    if Task.isCancelled { return }
                    guard !seen.contains(segment.uri), let wallStart = segment.programDateTime,
                          let url = HLSPlaylistParser.resolve(uri: segment.uri, against: rendition.playlistURL) else { continue }
                    seen.insert(segment.uri)
                    guard let parsed = await Self.fetchLiveSubtitleRenditionSegment(url, headers: credentials.headers(for: url)) else { continue }
                    guard activeSubtitleTrackIndex == trackID else { return }
                    let fresh = WebVTTSegmentParser.cues(from: parsed, segmentWallStart: wallStart, segmentDuration: segment.duration,
                                                         anchorWall: anchorWall, anchorEngineTime: anchorEngineTime, nextID: &liveSubtitleCueID)
                    cueIndex.merge(fresh)
                    cueIndex.prune(olderThan: clock.sourceTime - (loadedOptions.dvrWindowSeconds ?? 600) - 60, maxCount: Self.maxLiveSubtitleCues)
                    subtitleCues = cueIndex.cues
                }
                if !loggedFirstBatch, let first = subtitleCues.last {
                    loggedFirstBatch = true
                    EngineLog.emitLazy(String(format: "[LiveSubs] anchored at wall %@ = source %.2f, first cue %.2f", "\(anchorWall)", anchorEngineTime, first.startTime), category: .engine)
                }
                pollsSinceStateLine += 1
                if let newest = subtitleCues.last, pollsSinceStateLine >= max(1, Int((30 / pollInterval).rounded())) {
                    pollsSinceStateLine = 0
                    EngineLog.emitLazy(String(format: "[LiveSubs] lead=%.1fs cues=%d newest=%.2f source=%.2f shift=%.2f", newest.startTime - sourceTime, subtitleCues.count, newest.startTime, sourceTime, playlistShiftSeconds), category: .engine)
                }
                if seen.count > 512 { seen = Set(media.segments.map(\.uri)) }
            } catch { EngineLog.emitLazy("[LiveSubs] rendition poll failed: \(error)", category: .engine) }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    nonisolated static func liveSubtitlePollInterval(targetDuration: Double) -> Double { targetDuration.isNaN ? 1 : min(max(1, targetDuration), 30) }
    nonisolated static func capLiveSubtitleCues(_ cues: [SubtitleCue]) -> [SubtitleCue] { cues.count > maxLiveSubtitleCues ? Array(cues.suffix(maxLiveSubtitleCues)) : cues }

    nonisolated static func liveSubtitleRenditionSessionConfiguration() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 10; cfg.timeoutIntervalForResource = 30
        return EngineNetwork.configure(cfg)
    }

    nonisolated static let renditionSession = EngineNetwork.SharedSession {
        URLSession(configuration: liveSubtitleRenditionSessionConfiguration(), delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
    }

    nonisolated static func fetchLiveSubtitleRenditionPlaylist(_ url: URL, headers: [String: String], session: URLSession? = nil) async throws -> HLSMediaPlaylist? {
        let (session, lease) = renditionSession.session(or: session); defer { withExtendedLifetime(lease) {} }
        var req = URLRequest(engineURL: url); for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await BoundedPlaylistFetch.data(for: req, session: session, limit: HLSLiveIngestReader.maximumPlaylistBytes)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else { throw HLSIngestError.playlistUnreachable(status: status) }
        guard let text = String(data: data, encoding: .utf8) else { throw HLSIngestError.playlistInvalid(reason: "rendition payload is not UTF-8") }
        guard case .media(let media) = try HLSPlaylistParser.parse(text) else { return nil }
        return media
    }

    nonisolated static func fetchLiveSubtitleRenditionSegment(_ url: URL, headers: [String: String], session: URLSession? = nil) async -> WebVTTSegment? {
        let (session, lease) = renditionSession.session(or: session); defer { withExtendedLifetime(lease) {} }
        var req = URLRequest(engineURL: url); for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, response) = try? await BoundedFetch.data(for: req, session: session, limit: BoundedFetch.webVTTSegmentLimit),
              let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return WebVTTSegmentParser.parse(text)
    }

    func teardownLiveSubtitleRenditions() { liveSubtitleFetchTask?.cancel(); liveSubtitleFetchTask = nil; liveSubtitleRenditions = []; liveSubtitleCueID = 0 }
}
