import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

// Live replay buffer packet lifetimes across commit, rollback, forward, and free paths.
extension HLSSegmentProducer {
    func commitReplayCandidate() {
        let boundary = LivePacketReplayGuard.videoBoundarySummary(replayPending.map {
            (signature: $0.sample?.signature, corrupt: damagedLivePacketStream($0.packet, origin: $0.origin) != nil,
             duplicate: $0.isDuplicate, keyframe: ($0.packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)
        })
        EngineLog.emitLazy("[ReplayVideoBoundary] route=native damaged=\(boundary.damaged) replaced=\(boundary.replaced) unreplaced=\(boundary.unreplaced) retained=\(boundary.retained) keyframes=\(boundary.keyframes) superseded=\(boundary.superseded) untimed=\(replayPending.filter { $0.untimedBoundaryVideo }.count)", category: .session)
        for entry in replayPending {
            let damaged = damagedLivePacketStream(entry.packet, origin: entry.origin) != nil
            if entry.isDuplicate || damaged || entry.untimedBoundaryVideo {
                if damaged { logDamagedLivePacket(entry.packet, origin: entry.origin, action: .discarded) }
                var packet: UnsafeMutablePointer<AVPacket>? = entry.packet
                trackedPacketFree(&packet)
            } else {
                replayReady.append(entry)
            }
        }
        let order = LivePacketReplayGuard.verifiedPacketOrder(replayReady.map { $0.sample?.signature })
        let kept = Set(order)
        for index in replayReady.indices where !kept.contains(index) {
            var duplicate: UnsafeMutablePointer<AVPacket>? = replayReady[index].packet
            trackedPacketFree(&duplicate)
        }
        replayReady = order.map { replayReady[$0] }
        for entry in replayReady {
            if let signature = entry.sample?.signature { liveReplayGuard.retainForwardedReplayPacket(signature) }
        }
        replayPending.removeAll(keepingCapacity: true)
        replayPendingBytes = 0
        noCutWatchdog?.setReplayChecking(false, at: Date())
    }

    func rollbackReplayCandidate(reason: String,
                                 divergentStream: LivePacketReplayGuard.Stream? = nil) throws {
        if liveReplayGuard.isHoldingDamagedBoundary {
            forwardUnverifiedDamagedBoundary()
            return
        }
        if let evidence = liveReplayGuard.confirmedPrefix {
            let code: String = {
                switch reason {
                case let value where value.hasPrefix("track diverged"): return "track_diverged"
                case "source read failed before overlap was confirmed": return "read_failed"
                case "source ended before overlap was confirmed": return "source_ended"
                case "bounded overlap check reached its limit": return "bounded_limit"
                default: return "unknown"
                }
            }()
            let stream = divergentStream.map { $0 == .video ? "video" : "audio" } ?? "none"
            EngineLog.emitLazy(
                "[HLSSegmentProducer] verified live replay interrupted: reason=\(code) stream=\(stream) "
                + "videoMatches=\(evidence.videoPackets) audioMatches=\(evidence.audioPackets) "
                + "videoSeconds=\(String(format: "%.2f", evidence.videoSeconds)) "
                + "audioSeconds=\(String(format: "%.2f", evidence.audioSeconds)); "
                + "requesting fresh source without forwarding overlap",
                category: .session)
            freeReplayPackets()
            interruptedReplayHistory = liveReplayGuard.sourceContinuation()
            liveReplayGuard.reset()
            throw InterruptedSourceReplay()
        }
        replayReady.append(contentsOf: replayPending)
        replayPending.removeAll(keepingCapacity: true)
        replayPendingBytes = 0
        liveReplayGuard.reset()
        noCutWatchdog?.setReplayChecking(false, at: Date())
        EngineLog.emitLazy(
            "[HLSSegmentProducer] live source overlap unconfirmed: \(reason); "
            + "forwarding all packets to normal discontinuity handling",
            category: .session)
    }

    func forwardUnverifiedDamagedBoundary() {
        replayReady.append(contentsOf: replayPending)
        replayPending.removeAll(keepingCapacity: true)
        replayPendingBytes = 0
        liveReplayGuard.releaseDamagedBoundary()
        noCutWatchdog?.setReplayChecking(false, at: Date())
        EngineLog.emitLazy("[HLSSegmentProducer] live damaged boundary unconfirmed: forwarding retained packets without resetting source history", category: .session)
    }

    func resetLiveReplayGuardAtSeam(isVideoSeam: Bool) {
        if liveReplayGuard.isHoldingDamagedBoundary, !replayPending.isEmpty {
            if isVideoSeam {
                EngineLog.emitLazy("[HLSSegmentProducer] live damaged boundary superseded by a video seam: dropping \(replayPending.count) retained outgoing packet(s)", category: .session)
                for entry in replayPending {
                    var packet: UnsafeMutablePointer<AVPacket>? = entry.packet
                    trackedPacketFree(&packet)
                }
                replayPending.removeAll(keepingCapacity: true)
                replayPendingBytes = 0
                noCutWatchdog?.setReplayChecking(false, at: Date())
            } else {
                forwardUnverifiedDamagedBoundary()
            }
        }
        liveReplayGuard.reset()
    }

    func freeReplayPackets() {
        for entry in replayPending + replayReady.dropFirst(replayReadyIndex) {
            var packet: UnsafeMutablePointer<AVPacket>? = entry.packet
            trackedPacketFree(&packet)
        }
        replayPending.removeAll()
        replayReady.removeAll()
        replayReadyIndex = 0
        replayPendingBytes = 0
        replayDeferredError = nil
        noCutWatchdog?.setReplayChecking(false, at: Date())
    }

    func liveReplaySample(packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin) -> LiveReplaySample? {
        guard isLive, sideAudioDemuxer == nil, audioConfig?.bridge == nil,
              packet.pointee.dts != Int64.min, packet.pointee.pts != Int64.min,
              packet.pointee.size > 0, let bytes = packet.pointee.data else { return nil }
        let stream: LivePacketReplayGuard.Stream
        let timeBaseSeconds: Double
        if origin == .main, packet.pointee.stream_index == videoStreamIndex {
            stream = .video
            timeBaseSeconds = sourceVideoTbSeconds
        } else if let audio = audioConfig, packet.pointee.stream_index == audio.sourceStreamIndex, origin == .main {
            stream = .audio
            timeBaseSeconds = audioSourceTbSeconds
        } else {
            return nil
        }
        guard timeBaseSeconds > 0 else { return nil }
        let signature = LivePacketReplayGuard.Signature(
            stream: stream, dts: packet.pointee.dts, pts: packet.pointee.pts,
            payload: UnsafeRawBufferPointer(start: bytes, count: Int(packet.pointee.size)))
        return LiveReplaySample(signature: signature, seconds: Double(packet.pointee.dts) * timeBaseSeconds,
                                timeBaseSeconds: timeBaseSeconds)
    }
}
