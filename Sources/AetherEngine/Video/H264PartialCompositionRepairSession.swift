import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// Streaming slot repair for MP4s with zeroed `ctts` across a head or later IDR sequence (#513, #700).
/// Compiled standalone by `Scripts/test-h264-partial-composition-runtime.sh`.
final class H264PartialCompositionRepairSession {
    private struct Meta { let rank: Int?; let decodeIndex: Int }

    private let streamIndex: Int32, timeBase: AVRational, lead: Int64, reorderDepth: Int
    private let framing: VideoNALFraming, reader: H264PictureOrderReader
    private var missingHead = false, forwardDepth: Int? = nil, proofDTS: [Int64] = [], proofRanks: [Int] = [], forwardProofs = 0
    private var pending = HeldPacketQueue<Meta>(), ready = HeldPacketQueue<Void>()
    private var ladder = H264PartialCompositionRepair.SlotLadder()
    private var decodeIndex = 0, inSequence = false, sequenceReordered = false, confirmed = false, abandoned = false
    private var repairedCount = 0, abandonedSequences = 0, deepestWait = 0
    private(set) var reason = "composition_offsets_present"

    init?(stream: UnsafeMutablePointer<AVStream>, streamIndex: Int32, presentationLead: Int64) {
        guard presentationLead > 0, let par = stream.pointee.codecpar,
              (1...Int32(H264PartialCompositionRepair.maximumReorderDepth)).contains(par.pointee.video_delay),
              let reader = H264PictureOrderReader(codecParameters: par, timeBase: stream.pointee.time_base) else { return nil }
        self.reader = reader; self.streamIndex = streamIndex; self.reorderDepth = Int(par.pointee.video_delay)
        self.lead = presentationLead; self.timeBase = stream.pointee.time_base
        self.framing = A53SEIParser.nalFraming(codec: .h264, extradata: par.pointee.extradata, size: Int(par.pointee.extradata_size))
    }
    deinit { releasePackets() }

    var hasDecision: Bool { missingHead || reason != "composition_offsets_present" }
    private var confirmedReason: String { missingHead ? "confirmed_missing_composition_offsets" : "confirmed_partial_composition_offsets" }

    func enableMissingHead(forwardDepth: Int, firstPacket: UnsafeMutablePointer<AVPacket>) -> Bool {
        precondition(!inSequence && pending.isEmpty && ready.isEmpty)
        guard isIDR(firstPacket) else { return false }
        missingHead = true; self.forwardDepth = forwardDepth; reason = "missing_composition_offsets_pending"; return true
    }

    private func isIDR(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        guard packet.pointee.flags & AV_PKT_FLAG_KEY != 0, let data = packet.pointee.data, packet.pointee.size > 0 else { return false }
        var found = false
        A53SEIParser.forEachNAL(data, Int(packet.pointee.size), framing) { nal, size in
            if size > 0, nal[0] & 0x80 == 0, nal[0] & 31 == 5 { found = true }
        }
        return found
    }

    func ingest(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        guard packet.pointee.stream_index == streamIndex else {
            guard !pending.isEmpty else { return handBack(packet) }
            pending.append(packet, meta: Meta(rank: nil, decodeIndex: decodeIndex)); drain(); enforceBounds(); return true
        }
        let idr = isIDR(packet)
        if idr, inSequence { closeSequence() }
        let missing = packet.pointee.pts == Int64.min || packet.pointee.dts == Int64.min
        if !missing, packet.pointee.pts != packet.pointee.dts {
            pending.drainPackets(into: &ready); resetSequence(); confirmed = false; reason = "composition_offsets_present"
            return handBack(packet)
        }
        if !inSequence { guard idr, !missing else { return handBack(packet) }; reader.reset(); inSequence = true }
        if abandoned { return handBack(packet) }
        guard !missing, ladder.append(dts: packet.pointee.dts) else { return failOpen(with: packet, cause: "missing_or_nonincreasing_dts") }
        let poc = reader.pictureOrderCount(for: packet)
        guard let poc, reader.isFramePicture, poc >= 0, poc % 2 == 0, decodeIndex > 0 || poc == 0,
              packet.pointee.flags & AV_PKT_FLAG_KEY == 0 || (idr && poc == 0) else {
            return failOpen(with: packet, cause: "unsupported_picture_order")
        }
        let rank = Int(poc / 2)
        if rank != decodeIndex { sequenceReordered = true }
        if !missingHead && proofRanks.count < H264PartialCompositionRepair.maximumProofPictures {
            proofDTS.append(packet.pointee.dts); proofRanks.append(rank)
        }
        pending.append(packet, meta: Meta(rank: rank, decodeIndex: decodeIndex)); decodeIndex += 1
        drain(); enforceBounds(); return true
    }

    private func drain() {
        guard confirmed || sequenceReordered else { return }
        while let first = pending.first {
            guard let rank = first.meta.rank else { promoteFirst(); continue }
            if !missingHead, forwardDepth == nil, rank - first.meta.decodeIndex > reorderDepth {
                if let depth = H264PartialCompositionRepair.provenForwardDepth(
                    dts: proofDTS, ranks: proofRanks, lead: lead, reorderDepth: reorderDepth),
                   rank - first.meta.decodeIndex <= depth {
                    forwardDepth = depth; forwardProofs += 1
                    if forwardProofs <= 8 {
                        EngineLog.emitLazy("[Demuxer] H264 slot forward wait proven: rank=\(rank) decode_index=\(first.meta.decodeIndex) samples=\(proofRanks.count) reorder_depth=\(reorderDepth) forward_depth=\(depth)", category: .demux)
                    }
                } else if proofRanks.count < H264PartialCompositionRepair.maximumProofPictures {
                    deepestWait = max(deepestWait, pending.count); return
                } else { failOpen(cause: "forward_prefix_unproven"); return }
            }
            switch ladder.claim(rank: rank, decodeIndex: first.meta.decodeIndex, lead: lead,
                                reorderDepth: reorderDepth, forwardDepth: forwardDepth) {
            case .wait: deepestWait = max(deepestWait, pending.count); return
            case .refuse: failOpen(cause: ladder.refusalReason); return
            case .time(let pts):
                first.packet.pointee.pts = pts; repairedCount += 1
                if !confirmed {
                    confirmed = true; reason = confirmedReason
                    EngineLog.emitLazy("[Demuxer] H264 slot composition offsets confirmed: kind=\(confirmedReason) reorder_depth=\(reorderDepth) presentation_lead=\(lead) decode_offset=0 time_base=\(timeBase.num)/\(timeBase.den)", category: .demux)
                }
                promoteFirst()
            }
        }
    }

    private func promoteFirst() { if let e = pending.popFirst() { ready.append(e.packet, meta: ()) } }
    private func enforceBounds() {
        if pending.count >= H264PartialCompositionRepair.maximumHeldPackets
            || pending.bytes >= H264PartialCompositionRepair.maximumHeldBytes
            || (!confirmed && !sequenceReordered && decodeIndex > H264PartialCompositionRepair.maximumProofPictures) {
            failOpen(cause: "packet_byte_or_proof_limit")
        }
    }
    @discardableResult
    private func failOpen(with packet: UnsafeMutablePointer<AVPacket>? = nil, cause: String) -> Bool {
        if !abandoned, inSequence {
            abandoned = true; abandonedSequences += 1
            if abandonedSequences <= 8 {
                EngineLog.emitLazy("[Demuxer] H264 slot repair refused: cause=\(cause) rank=\(pending.first?.meta.rank ?? -1) decode_index=\(pending.first?.meta.decodeIndex ?? decodeIndex) samples=\(decodeIndex) reorder_depth=\(reorderDepth) forward_depth=\(forwardDepth ?? reorderDepth) presentation_lead=\(lead) held_packets=\(pending.count) held_bytes=\(pending.bytes)", category: .demux)
            }
            reason = reason == confirmedReason ? "partial_composition_sequence_unproven_after_repair" : "partial_composition_sequence_unproven"
        }
        pending.drainPackets(into: &ready)
        return packet.map { handBack($0) } ?? true
    }
    private func handBack(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        guard !ready.isEmpty else { return false }
        ready.append(packet, meta: ()); return true
    }
    private func closeSequence() { drain(); if !pending.isEmpty { failOpen(cause: "incomplete_sequence") }; resetSequence() }
    private func resetSequence() {
        ladder = .init(); decodeIndex = 0; inSequence = false; sequenceReordered = false; abandoned = false
        proofDTS.removeAll(keepingCapacity: true); proofRanks.removeAll(keepingCapacity: true)
        if !missingHead { forwardDepth = nil }
    }
    func dequeue() -> UnsafeMutablePointer<AVPacket>? { ready.popFirst()?.packet }
    func endOfStream() { if inSequence { closeSequence() } else { pending.drainPackets(into: &ready) } }
    func noteSeek() {
        releasePackets(); reader.reset(); resetSequence(); confirmed = false
        reason = missingHead ? "missing_composition_offsets_pending" : "composition_offsets_present"
    }
    private func releasePackets() { pending.freeAll(); ready.freeAll() }
    var summary: String {
        "reason=\(reason) repaired=\(repairedCount) abandoned_sequences=\(abandonedSequences) deepest_wait=\(deepestWait) reorder_depth=\(reorderDepth) forward_proofs=\(forwardProofs) presentation_lead=\(lead) decode_offset=0"
    }
}
