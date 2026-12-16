import Foundation

/// Restores display ownership of original timestamp slots in an MP4 with zeroed `ctts` offsets (#513, #700).
/// Must remain Foundation-only for standalone `Scripts/test-h264-partial-composition.sh` compilation.
enum H264PartialCompositionRepair {
    static let maximumReorderDepth = 16, maximumPictures = 1 << 16
    static let maximumHeldPackets = 1024, maximumHeldBytes = 32 << 20, maximumProofPictures = 64

    static func missingHeadForwardDepth(
        dts: [Int64], pts: [Int64], pocs: [Int64], keys: [Bool],
        streamStart: Int64, ladderStart: Int64, reorderDepth: Int
    ) -> Int? {
        guard (12...maximumProofPictures).contains(dts.count),
              pts.count == dts.count, pocs.count == dts.count, keys.count == dts.count,
              (1...maximumReorderDepth).contains(reorderDepth), reorderDepth < dts.count,
              streamStart != Int64.min, ladderStart != Int64.min,
              dts.first == ladderStart, keys.first == true, pocs.first == 0,
              !keys.dropFirst().contains(true), pts == dts else { return nil }
        let (lead, o1) = streamStart.subtractingReportingOverflow(ladderStart)
        let (observed, o2) = dts[reorderDepth].subtractingReportingOverflow(ladderStart)
        guard !o1, !o2, lead > 0, lead == observed else { return nil }
        var ranks: [Int] = []; ranks.reserveCapacity(pocs.count)
        for poc in pocs {
            guard poc >= 0, poc % 2 == 0, poc / 2 < Int64(maximumPictures) else { return nil }
            ranks.append(Int(poc / 2))
        }
        return provenForwardDepth(dts: dts, ranks: ranks, lead: lead, reorderDepth: reorderDepth)
    }

    static func provenForwardDepth(dts: [Int64], ranks: [Int], lead: Int64, reorderDepth: Int) -> Int? {
        guard (12...maximumProofPictures).contains(dts.count), ranks.count == dts.count,
              ranks.first == 0, lead > 0, (1...maximumReorderDepth).contains(reorderDepth) else { return nil }
        var ladder = SlotLadder()
        for timestamp in dts { guard ladder.append(dts: timestamp) else { return nil } }
        var seen = Set<Int>(minimumCapacity: ranks.count)
        var high = 0, closedPrefix = false, regressed = false, forward = reorderDepth
        for (i, rank) in ranks.enumerated() {
            guard rank >= 0, rank < maximumPictures, seen.insert(rank).inserted,
                  i - rank <= reorderDepth, rank - i <= maximumReorderDepth else { return nil }
            if i > 0, rank < ranks[i - 1] { regressed = true }
            if rank > high { high = rank }
            if i >= 8, high == i { closedPrefix = true }
            if rank - i > forward { forward = rank - i }
        }
        guard regressed, closedPrefix else { return nil }
        for (i, rank) in ranks.enumerated() {
            if ladder.claim(rank: rank, decodeIndex: i, lead: lead, reorderDepth: reorderDepth, forwardDepth: forward) == .refuse { return nil }
        }
        return forward
    }

    enum Claim: Equatable { case wait, time(Int64), refuse }

    struct SlotLadder {
        private var slots: [Int64] = [], claimed: [Bool] = []
        private(set) var refusalReason = "none"
        var count: Int { slots.count }
        var isEmpty: Bool { slots.isEmpty }

        mutating func append(dts: Int64) -> Bool {
            guard dts != Int64.min, slots.count < H264PartialCompositionRepair.maximumPictures else { return false }
            if let last = slots.last, dts <= last { return false }
            slots.append(dts); claimed.append(false); return true
        }

        mutating func claim(rank: Int, decodeIndex: Int, lead: Int64, reorderDepth: Int, forwardDepth: Int? = nil) -> Claim {
            refusalReason = "none"
            let forward = forwardDepth ?? reorderDepth
            guard lead > 0, rank >= 0, decodeIndex >= 0, decodeIndex < slots.count,
                  (1...H264PartialCompositionRepair.maximumReorderDepth).contains(forward),
                  rank < H264PartialCompositionRepair.maximumPictures else { refusalReason = "invalid_slot_claim"; return .refuse }
            guard decodeIndex - rank <= reorderDepth else { refusalReason = "backward_reorder_depth_exceeded"; return .refuse }
            guard rank - decodeIndex <= forward else { refusalReason = "forward_wait_depth_exceeded"; return .refuse }
            guard rank < slots.count else { return .wait }
            guard !claimed[rank] else { refusalReason = "duplicate_display_rank"; return .refuse }
            let (pts, ovf) = slots[rank].addingReportingOverflow(lead)
            guard !ovf else { refusalReason = "presentation_time_overflow"; return .refuse }
            guard pts >= slots[decodeIndex] else { refusalReason = "presentation_before_decode"; return .refuse }
            claimed[rank] = true; return .time(pts)
        }
    }
}
