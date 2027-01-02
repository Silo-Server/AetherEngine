import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import CryptoKit
import Foundation

/// Conservatively removes duplicate packets resent by a live origin after reconnect by matching both
/// source timestamps and SHA-256 payload digests, quarantining short damaged seam runs until proven.
struct LivePacketReplayGuard {
    static let maximumPendingBytes = 96 * 1_024 * 1_024, maximumPendingPackets = 10_000
    enum Stream: Hashable { case video, audio }
    struct Signature: Hashable {
        let stream: Stream, dts: Int64, pts: Int64, digest: SHA256.Digest
        init(stream: Stream, dts: Int64, pts: Int64, payload: Data) { self.init(stream: stream, dts: dts, pts: pts, digest: SHA256.hash(data: payload)) }
        init(stream: Stream, dts: Int64, pts: Int64, payload: UnsafeRawBufferPointer) { self.init(stream: stream, dts: dts, pts: pts, digest: SHA256.hash(data: payload)) }
        private init(stream: Stream, dts: Int64, pts: Int64, digest: SHA256.Digest) { self.stream = stream; self.dts = dts; self.pts = pts; self.digest = digest }
    }
    enum Event: Equatable {
        case began, quarantined, damagedBoundaryHeld, damagedBoundaryForwarded
        case finished(videoPackets: Int, audioPackets: Int, videoSeconds: Double)
        case mismatch(videoPackets: Int, audioPackets: Int)
        case interrupted(videoPackets: Int, audioPackets: Int)
    }
    struct Decision { let drop: Bool; let event: Event?; var holdDamagedBoundary = false }
    private struct Entry { let signature: Signature; let sourceSeconds: Double }
    private struct Track {
        var finished = false, packets = 0, firstSeconds: Double? = nil, lastSeconds: Double? = nil
        var unmatched = 0, firstUnmatchedSeconds: Double? = nil
        var spanSeconds: Double { (lastSeconds ?? 0) - (firstSeconds ?? 0) }
        mutating func recordMatch(_ s: Double) {
            finished = false; unmatched = 0; firstUnmatchedSeconds = nil; packets += 1
            if firstSeconds == nil { firstSeconds = s }; lastSeconds = max(lastSeconds ?? s, s)
        }
    }
    private struct Overlap {
        var videoFrontier: Int64
        let admittedVideoFrontier: Int64, audioFrontier: Int64, requiresAudioMatch: Bool
        var video = Track(), audio = Track(), containsUnmatchedPackets = false
        var pendingVideoSignatures: Set<Signature> = []
        var outgoingVideoTailSeconds: Double? = nil, outgoingVideoTailPackets = 0
        subscript(_ stream: Stream) -> Track {
            get { stream == .video ? video : audio }
            set { if stream == .video { video = newValue } else { audio = newValue } }
        }
    }
    private struct DamagedBoundary {
        let sourceSeconds: Double, dts: Int64, maximumSeconds: Double
        var packets = 1, intactVideo: [Signature] = []
    }

    private static let historySeconds = 45.0, maximumEntries = 10_000
    private static let backwardTriggerSeconds = HLSSegmentProducer.discontinuityBackwardThresholdSeconds
    private static let maximumUnmatchedSeconds = 0.5, maximumUnmatchedPackets = 64

    private var entries: [Entry] = [], firstEntry = 0, signatureCounts: [Signature: Int] = [:]
    private var overlap: Overlap? = nil, damagedBoundary: DamagedBoundary? = nil
    private var videoCadence = VideoPacketProgress(), isSourceContinuation = false
    private var replayTailVideoFrontier: Int64? = nil, replayTailAudioFrontier: Int64? = nil

    var isDroppingReplay: Bool { overlap != nil }
    var isHoldingDamagedBoundary: Bool { damagedBoundary != nil }
    var historyEntryCount: Int { entries.count - firstEntry }
    mutating func noteDamagedPacket() { overlap?.containsUnmatchedPackets = true }
    mutating func releaseDamagedBoundary() { damagedBoundary = nil }

    var confirmedPrefix: (videoPackets: Int, audioPackets: Int, videoSeconds: Double, audioSeconds: Double)? {
        guard let c = overlap else { return nil }
        let vSec = c.video.spanSeconds, aSec = c.audio.spanSeconds
        if isSourceContinuation {
            guard c.video.packets >= 2, !c.requiresAudioMatch || c.audio.packets >= 2 else { return nil }
        } else {
            guard vSec >= Self.backwardTriggerSeconds, !c.requiresAudioMatch || aSec >= Self.backwardTriggerSeconds else { return nil }
        }
        return (c.video.packets, c.audio.packets, vSec, aSec)
    }

    func sourceContinuation() -> Self {
        var r = self
        r.overlap = nil; r.damagedBoundary = nil; r.isSourceContinuation = true
        r.replayTailVideoFrontier = nil; r.replayTailAudioFrontier = nil; return r
    }
    mutating func reset() {
        entries.removeAll(keepingCapacity: true); firstEntry = 0; signatureCounts.removeAll(keepingCapacity: true)
        overlap = nil; damagedBoundary = nil; videoCadence = VideoPacketProgress()
        isSourceContinuation = false; replayTailVideoFrontier = nil; replayTailAudioFrontier = nil
    }
    mutating func record(_ signature: Signature, sourceSeconds: Double) {
        guard sourceSeconds.isFinite else { return }
        if signature.stream == .video { _ = videoCadence.observe(sourceSeconds) }
        entries.append(Entry(signature: signature, sourceSeconds: sourceSeconds))
        signatureCounts[signature, default: 0] += 1
        let cutoff = overlap == nil ? sourceSeconds - Self.historySeconds : -.infinity
        while firstEntry < entries.count,
              (entries[firstEntry].sourceSeconds < cutoff || entries.count - firstEntry > Self.maximumEntries) {
            let exp = entries[firstEntry].signature
            if signatureCounts[exp] == 1 { signatureCounts.removeValue(forKey: exp) } else { signatureCounts[exp, default: 0] -= 1 }
            firstEntry += 1
        }
        if firstEntry > 1_024 { entries.removeFirst(firstEntry); firstEntry = 0 }
    }

    mutating func inspect(_ signature: Signature, sourceSeconds: Double, timeBaseSeconds: Double,
                          videoFrontier: Int64, audioFrontier: Int64,
                          hasAudio: Bool = false, isCorrupt: Bool = false) -> Decision {
        guard sourceSeconds.isFinite, timeBaseSeconds > 0, signature.dts != Int64.min else { return Decision(drop: false, event: nil) }
        let isVideo = signature.stream == .video
        if overlap == nil {
            let frontier = isVideo ? videoFrontier : audioFrontier
            if let tail = isVideo ? replayTailVideoFrontier : replayTailAudioFrontier {
                if (Double(signature.dts) - Double(tail)) * timeBaseSeconds > Self.backwardTriggerSeconds {
                    if isVideo { replayTailVideoFrontier = nil } else { replayTailAudioFrontier = nil }
                } else if signature.dts <= frontier, signatureCounts[signature] != nil { return Decision(drop: true, event: nil) }
            }
            let hasMatch = frontier != Int64.min
                && (Double(frontier) - Double(signature.dts)) * timeBaseSeconds >= (isSourceContinuation ? 0 : Self.backwardTriggerSeconds)
                && (signatureCounts[signature] != nil || entries[firstEntry...].contains(where: {
                    $0.signature.stream == signature.stream && $0.signature.dts == signature.dts && $0.signature.pts == signature.pts
                }))
            guard hasMatch else {
                if var boundary = damagedBoundary {
                    let holdVideo = isVideo && (isCorrupt || signature.dts >= boundary.dts)
                    if holdVideo { boundary.packets += 1; if !isCorrupt { boundary.intactVideo.append(signature) } }
                    // A new picture far behind the damaged one is the next programme on a lower clock. Held across that, the
                    // next overlap would end in the old programme's time.
                    if (isVideo && (sourceSeconds - boundary.sourceSeconds > boundary.maximumSeconds + timeBaseSeconds
                            || boundary.sourceSeconds - sourceSeconds >= Self.backwardTriggerSeconds))
                        || boundary.packets >= Self.maximumUnmatchedPackets {
                        damagedBoundary = nil; return Decision(drop: false, event: .damagedBoundaryForwarded)
                    }
                    damagedBoundary = boundary; return Decision(drop: false, event: nil, holdDamagedBoundary: holdVideo)
                } else if isCorrupt, isVideo, videoFrontier != Int64.min, historyEntryCount > 0 {
                    damagedBoundary = DamagedBoundary(
                        sourceSeconds: sourceSeconds, dts: signature.dts,
                        maximumSeconds: Swift.max(Self.maximumUnmatchedSeconds, 2 * (videoCadence.cadence ?? 0)))
                    return Decision(drop: false, event: .damagedBoundaryHeld, holdDamagedBoundary: true)
                }
                return Decision(drop: false, event: nil)
            }
            let pendingVideo = damagedBoundary?.intactVideo ?? [], hadDamaged = damagedBoundary != nil
            damagedBoundary = nil
            let requiresAudio = hasAudio || audioFrontier != Int64.min
            overlap = Overlap(
                videoFrontier: Swift.max(videoFrontier, pendingVideo.map(\.dts).max() ?? videoFrontier),
                admittedVideoFrontier: videoFrontier, audioFrontier: audioFrontier, requiresAudioMatch: requiresAudio,
                video: Track(finished: false), audio: Track(finished: !requiresAudio),
                containsUnmatchedPackets: hadDamaged, pendingVideoSignatures: Set(pendingVideo))
            if signatureCounts[signature] != nil { return dropMatched(signature, sourceSeconds: sourceSeconds, event: .began) }
        }

        var c = overlap!
        let frontier = isVideo ? c.videoFrontier : c.audioFrontier
        if !isVideo, c.requiresAudioMatch, frontier == Int64.min {
            overlap = nil; return Decision(drop: false, event: .mismatch(videoPackets: c.video.packets, audioPackets: c.audio.packets))
        }
        if isVideo, c.video.packets == 0, signature.dts > c.videoFrontier {
            let start = c.outgoingVideoTailSeconds ?? sourceSeconds
            let limit = Swift.max(Self.maximumUnmatchedSeconds, 2 * (videoCadence.cadence ?? 0)) + timeBaseSeconds
            if sourceSeconds >= start, sourceSeconds - start <= limit, c.outgoingVideoTailPackets < Self.maximumUnmatchedPackets {
                c.outgoingVideoTailSeconds = start; c.outgoingVideoTailPackets += 1; c.videoFrontier = signature.dts
                if isCorrupt { c.containsUnmatchedPackets = true } else { c.pendingVideoSignatures.insert(signature) }
                overlap = c; return Decision(drop: false, event: nil)
            }
            // The picture ran on past the old end and none of it repeats, so sound alone opened this scan. Silence and a
            // steady tone repeat bit for bit.
            if sourceSeconds >= start {
                overlap = nil; return Decision(drop: false, event: .mismatch(videoPackets: 0, audioPackets: c.audio.packets))
            }
        }
        if isVideo, signature.dts > c.admittedVideoFrontier, signature.dts <= c.videoFrontier, !c.pendingVideoSignatures.contains(signature) {
            c.video.finished = false; overlap = c; return Decision(drop: false, event: nil)
        }
        if frontier != Int64.min, signature.dts <= frontier {
            guard signatureCounts[signature] != nil || c.pendingVideoSignatures.contains(signature) else {
                let track = c[signature.stream]
                let anchor = track.lastSeconds ?? track.firstUnmatchedSeconds ?? sourceSeconds
                if sourceSeconds >= anchor, sourceSeconds - anchor <= Self.maximumUnmatchedSeconds, track.unmatched < Self.maximumUnmatchedPackets {
                    c[signature.stream].unmatched += 1
                    if c[signature.stream].firstUnmatchedSeconds == nil { c[signature.stream].firstUnmatchedSeconds = sourceSeconds }
                    let firstGap = !c.containsUnmatchedPackets
                    c.containsUnmatchedPackets = true; overlap = c
                    return Decision(drop: true, event: firstGap ? .quarantined : nil)
                }
                if confirmedPrefix != nil { return Decision(drop: false, event: .interrupted(videoPackets: c.video.packets, audioPackets: c.audio.packets)) }
                overlap = nil; return Decision(drop: false, event: .mismatch(videoPackets: c.video.packets, audioPackets: c.audio.packets))
            }
            return dropMatched(signature, sourceSeconds: sourceSeconds, event: nil)
        }

        if isVideo { c.video.finished = c.video.packets > 0 } else { c.audio.finished = true }
        if c.video.finished && c.audio.finished {
            if c.containsUnmatchedPackets, (c.video.spanSeconds <= 0 || (c.requiresAudioMatch && c.audio.spanSeconds <= 0)) {
                overlap = nil; return Decision(drop: false, event: .mismatch(videoPackets: c.video.packets, audioPackets: c.audio.packets))
            }
            replayTailVideoFrontier = c.videoFrontier; replayTailAudioFrontier = c.requiresAudioMatch ? c.audioFrontier : nil
            overlap = nil; isSourceContinuation = false
            return Decision(drop: false, event: .finished(
                videoPackets: c.video.packets, audioPackets: c.audio.packets, videoSeconds: max(0, c.video.spanSeconds)))
        }
        overlap = c; return Decision(drop: false, event: nil)
    }

    private mutating func dropMatched(_ signature: Signature, sourceSeconds: Double, event: Event?) -> Decision {
        var c = overlap!; c[signature.stream].recordMatch(sourceSeconds); overlap = c; return Decision(drop: true, event: event)
    }
    mutating func retainForwardedReplayPacket(_ signature: Signature) {
        if signature.stream == .video, let tail = replayTailVideoFrontier { replayTailVideoFrontier = Swift.max(tail, signature.dts) }
        else if signature.stream == .audio, let tail = replayTailAudioFrontier { replayTailAudioFrontier = Swift.max(tail, signature.dts) }
    }
    private struct PictureTime: Hashable { let dts: Int64, pts: Int64 }
    struct VideoBoundarySummary { let damaged, replaced, unreplaced, retained, keyframes, superseded: Int }

    static func videoBoundarySummary(_ packets: [(signature: Signature?, corrupt: Bool, duplicate: Bool, keyframe: Bool)]) -> VideoBoundarySummary {
        var damaged: Set<PictureTime> = [], intact: Set<PictureTime> = []
        var copies: [PictureTime: Signature] = [:], keyframes: [PictureTime: Bool] = [:], superseded = 0
        for p in packets {
            guard !p.duplicate, let sig = p.signature, sig.stream == .video else { continue }
            let pic = PictureTime(dts: sig.dts, pts: sig.pts)
            if p.corrupt { damaged.insert(pic) }
            else {
                if let prev = copies[pic], prev != sig { superseded += 1 }
                copies[pic] = sig; intact.insert(pic); keyframes[pic] = p.keyframe
            }
        }
        let replaced = damaged.intersection(intact).count
        return VideoBoundarySummary(damaged: damaged.count, replaced: replaced, unreplaced: damaged.count - replaced,
                                    retained: intact.count, keyframes: keyframes.values.filter { $0 }.count, superseded: superseded)
    }

    static func verifiedPacketOrder(_ signatures: [Signature?]) -> [Int] {
        var video: [PictureTime: Int] = [:]
        for i in signatures.indices {
            guard let sig = signatures[i], sig.stream == .video else { continue }
            let t = PictureTime(dts: sig.dts, pts: sig.pts)
            if let prev = video[t], signatures[prev] == sig { continue }
            video[t] = i
        }
        var seen: Set<Signature> = []
        var indices = signatures.indices.filter { i -> Bool in
            guard let sig = signatures[i] else { return true }
            return sig.stream == .video ? video[PictureTime(dts: sig.dts, pts: sig.pts)] == i : seen.insert(sig).inserted
        }
        let locs = indices.indices.filter { signatures[indices[$0]]?.stream == .video }
        let sorted = locs.map { indices[$0] }.sorted { a, b -> Bool in
            let l = signatures[a]!.dts, r = signatures[b]!.dts
            return l == r ? a < b : l < r
        }
        for (loc, idx) in zip(locs, sorted) { indices[loc] = idx }
        return indices
    }
}

/// Demux-thread-only live replay admission wrapper for software live playback and direct audio read-ahead.
final class LiveReplayPacketReader: @unchecked Sendable {
    enum Failure: LocalizedError {
        case interruptedReplay
        var errorDescription: String? { "Live source ended or diverged during verified replay." }
    }
    private struct Pending {
        let packet: UnsafeMutablePointer<AVPacket>, signature: LivePacketReplayGuard.Signature?
        let seconds: Double, duplicate: Bool
        var untimedBoundaryVideo = false
    }

    private var guardState = LivePacketReplayGuard(), pending: [Pending] = [], ready: [Pending] = [], readyIndex = 0, pendingBytes = 0
    private var deferredError: Error? = nil, videoFrontier = Int64.min, audioFrontier = Int64.min
    private let videoIndex: Int32, audioIndex: Int32, videoTimeBase: Double, audioTimeBase: Double
    private var videoProgress = VideoPacketProgress()

    init(videoIndex: Int32, audioIndex: Int32, videoTimeBase: Double, audioTimeBase: Double) {
        self.videoIndex = videoIndex; self.audioIndex = audioIndex; self.videoTimeBase = videoTimeBase; self.audioTimeBase = audioTimeBase
    }
    deinit { freeSlice(pending[...]); freeSlice(ready[readyIndex...]) }

    private func freePacket(_ packet: UnsafeMutablePointer<AVPacket>) { var p: UnsafeMutablePointer<AVPacket>? = packet; trackedPacketFree(&p) }
    private func freeSlice(_ slice: ArraySlice<Pending>) { for e in slice { freePacket(e.packet) } }

    func reset() {
        freeSlice(pending[...]); freeSlice(ready[readyIndex...])
        pending.removeAll(); ready.removeAll(); readyIndex = 0; pendingBytes = 0
        deferredError = nil; videoFrontier = Int64.min; audioFrontier = Int64.min
        guardState.reset(); videoProgress = VideoPacketProgress()
    }

    private func finish(verified: Bool, preserveHistory: Bool = false) throws {
        let keepHistory = preserveHistory || guardState.isHoldingDamagedBoundary
        if !verified, guardState.confirmedPrefix != nil {
            freeSlice(pending[...]); pending.removeAll(); pendingBytes = 0; throw Failure.interruptedReplay
        }
        if verified {
            let b = LivePacketReplayGuard.videoBoundarySummary(pending.map {
                (signature: $0.signature, corrupt: ($0.packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0,
                 duplicate: $0.duplicate, keyframe: ($0.packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)
            })
            EngineLog.emitLazy("[ReplayVideoBoundary] route=software damaged=\(b.damaged) replaced=\(b.replaced) unreplaced=\(b.unreplaced) retained=\(b.retained) keyframes=\(b.keyframes) superseded=\(b.superseded) untimed=\(pending.filter(\.untimedBoundaryVideo).count)", category: .swPlayback)
        }
        for e in pending {
            if verified && (e.duplicate || (e.packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0 || e.untimedBoundaryVideo) { freePacket(e.packet) }
            else { ready.append(e) }
        }
        if verified {
            let order = LivePacketReplayGuard.verifiedPacketOrder(ready.map(\.signature)), kept = Set(order)
            for i in ready.indices where !kept.contains(i) { freePacket(ready[i].packet) }
            ready = order.map { ready[$0] }
            for e in ready { if let sig = e.signature { guardState.retainForwardedReplayPacket(sig) } }
        }
        pending.removeAll(keepingCapacity: true); pendingBytes = 0
        if !verified {
            if keepHistory {
                guardState.releaseDamagedBoundary()
                EngineLog.emitLazy("[SWHost] live damaged boundary unconfirmed: forwarding retained packets without resetting source history", category: .swPlayback)
            } else { guardState.reset() }
        }
    }

    func read(isCurrent: () -> Bool = { true }, from source: () throws -> UnsafeMutablePointer<AVPacket>?) throws -> UnsafeMutablePointer<AVPacket>? {
        while isCurrent() {
            if readyIndex < ready.count {
                let entry = ready[readyIndex]; readyIndex += 1
                if readyIndex == ready.count { ready.removeAll(keepingCapacity: true); readyIndex = 0 }
                admit(entry); return entry.packet
            }
            if let error = deferredError { deferredError = nil; throw error }
            let packet: UnsafeMutablePointer<AVPacket>?
            do { packet = try source() }
            catch { guard !pending.isEmpty else { throw error }; deferredError = error; try finish(verified: false); continue }
            guard let packet else { if pending.isEmpty { return nil }; try finish(verified: false); continue }
            guard isCurrent() else { freePacket(packet); reset(); return nil }
            let index = packet.pointee.stream_index
            let stream: LivePacketReplayGuard.Stream? = index == videoIndex ? .video : (index == audioIndex ? .audio : nil)
            let tb = stream == .video ? videoTimeBase : audioTimeBase, seconds = Double(packet.pointee.dts) * tb
            var signature: LivePacketReplayGuard.Signature? = nil
            if let stream, tb > 0, packet.pointee.dts != Int64.min, packet.pointee.pts != Int64.min,
               let data = packet.pointee.data, packet.pointee.size > 0 {
                signature = .init(stream: stream, dts: packet.pointee.dts, pts: packet.pointee.pts,
                                  payload: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
            }
            let decision = signature.map {
                guardState.inspect($0, sourceSeconds: seconds, timeBaseSeconds: tb,
                                   videoFrontier: videoFrontier, audioFrontier: audioFrontier,
                                   hasAudio: audioIndex >= 0, isCorrupt: (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0)
            }
            if decision?.drop == true, !guardState.isDroppingReplay, decision?.event == nil { freePacket(packet); continue }
            let untimed = guardState.isHoldingDamagedBoundary && signature == nil && index == videoIndex
            let entry = Pending(packet: packet, signature: signature, seconds: seconds, duplicate: decision?.drop ?? false, untimedBoundaryVideo: untimed)
            if guardState.isDroppingReplay || decision?.holdDamagedBoundary == true || decision?.event != nil
                || (!pending.isEmpty && (!guardState.isHoldingDamagedBoundary || untimed)) {
                if signature == nil, (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0 { guardState.noteDamagedPacket() }
                pending.append(entry); pendingBytes += max(0, Int(packet.pointee.size))
                switch decision?.event {
                case .damagedBoundaryHeld:
                    EngineLog.emitLazy("[SWHost] live damaged boundary held: sourceSeconds=\(String(format: "%.3f", seconds)); waiting for replay evidence before publishing video", category: .swPlayback)
                case .damagedBoundaryForwarded: try finish(verified: false, preserveHistory: true)
                case .finished(let video, let audio, let duration):
                    try finish(verified: true)
                    EngineLog.emitLazy("[SWHost] live source overlap resolved: removed \(video) video + \(audio) audio packets across \(String(format: "%.2f", duration))s; preserving DVR timeline", category: .swPlayback)
                case .mismatch, .interrupted: try finish(verified: false)
                default:
                    if pending.count > LivePacketReplayGuard.maximumPendingPackets
                        || pendingBytes > LivePacketReplayGuard.maximumPendingBytes { try finish(verified: false) }
                }
                continue
            }
            admit(entry); return packet
        }
        reset(); return nil
    }

    private func admit(_ entry: Pending) {
        guard let sig = entry.signature else { return }
        if sig.stream == .video, let gap = videoProgress.observe(entry.seconds) {
            EngineLog.emitLazy("[VideoPacketProgress] event=gap route=software previous=\(String(format: "%.3f", gap.previous)) dts=\(String(format: "%.3f", entry.seconds)) gap=\(String(format: "%.3f", gap.seconds)) cadence=\(String(format: "%.3f", gap.cadence))", category: .swPlayback)
        }
        guardState.record(sig, sourceSeconds: entry.seconds)
        if sig.stream == .video { videoFrontier = sig.dts } else { audioFrontier = sig.dts }
    }
}
