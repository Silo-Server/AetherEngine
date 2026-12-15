import Foundation

/// H.265 picture order count (ITU-T H.265 8.3.1) for one layer; zero heap allocation per slice.
struct HEVCPictureOrderCount {
    struct Picture: Equatable { let poc: Int; let startsSequence: Bool }
    private struct SPS { let pocLsbBits: Int; let separateColourPlane: Bool }
    private struct PPS { let sps: Int; let outputFlagPresent: Bool; let extraSliceHeaderBits: Int }

    private var sps: [Int: SPS] = [:]
    private var pps: [Int: PPS] = [:]
    private var prevTid0POC = 0, awaitingIRAP = true, skippingRASL = false

    mutating func reset() { awaitingIRAP = true }

    mutating func feed(_ nal: UnsafePointer<UInt8>, _ len: Int) -> Picture? {
        guard len > 2 else { return nil }
        let type = Int((nal[0] >> 1) & 0x3F)
        switch type {
        case 33: parseSPS(nal, len); return nil
        case 34: parsePPS(nal, len); return nil
        case 36, 37: awaitingIRAP = true; return nil
        case 0...9, 16...21: return parseSlice(type: type, temporalId: Int(nal[1] & 7) - 1, nal, len)
        default: return nil
        }
    }

    mutating func feedParameterSets(_ nals: [[UInt8]]) {
        for nal in nals { nal.withUnsafeBufferPointer { if let base = $0.baseAddress { _ = feed(base, $0.count) } } }
    }

    private mutating func parseSPS(_ nal: UnsafePointer<UInt8>, _ len: Int) {
        let parsed: (Int, SPS)? = RBSP.withUnescaped(nal + 2, count: min(len, 256) - 2) { rbsp -> (Int, SPS)? in
            var r = BitReader(rbsp)
            guard r.skipHEVCProfileTierLevel(), let id = r.ue(), id <= 15, let chroma = r.ue() else { return nil }
            var separate = false
            if chroma == 3 { guard let f = r.flag() else { return nil }; separate = f }
            guard r.ue() != nil, r.ue() != nil, let window = r.flag() else { return nil }
            if window { for _ in 0..<4 { guard r.ue() != nil else { return nil } } }
            guard r.ue() != nil, r.ue() != nil, let lsb = r.ue(), lsb <= 12 else { return nil }
            return (id, SPS(pocLsbBits: lsb + 4, separateColourPlane: separate))
        } ?? nil
        if let (id, entry) = parsed { sps[id] = entry }
    }

    private mutating func parsePPS(_ nal: UnsafePointer<UInt8>, _ len: Int) {
        let parsed: (Int, PPS)? = RBSP.withUnescaped(nal + 2, count: min(len, 32) - 2) { rbsp -> (Int, PPS)? in
            var r = BitReader(rbsp)
            guard let id = r.ue(), id <= 63, let spsID = r.ue(), spsID <= 15, r.flag() != nil,
                  let outputFlag = r.flag(), let extra = r.u(3) else { return nil }
            return (id, PPS(sps: spsID, outputFlagPresent: outputFlag, extraSliceHeaderBits: extra))
        } ?? nil
        if let (id, entry) = parsed { pps[id] = entry }
    }

    private mutating func parseSlice(type: Int, temporalId: Int, _ nal: UnsafePointer<UInt8>, _ len: Int) -> Picture? {
        let irap = (16...23).contains(type), idr = type == 19 || type == 20
        let parsed: (lsb: Int, pocLsbBits: Int)? = RBSP.withUnescaped(nal + 2, count: min(len, 64) - 2) { rbsp -> (lsb: Int, pocLsbBits: Int)? in
            var r = BitReader(rbsp)
            guard r.flag() == true, !irap || r.flag() != nil,
                  let ppsID = r.ue(), let p = pps[ppsID], let s = sps[p.sps],
                  r.skip(p.extraSliceHeaderBits), r.ue() != nil,
                  !p.outputFlagPresent || r.flag() != nil,
                  !s.separateColourPlane || r.skip(2) else { return nil }
            var lsb = 0
            if !idr { guard let v = r.u(s.pocLsbBits) else { return nil }; lsb = v }
            return (lsb, s.pocLsbBits)
        } ?? nil
        guard let (lsb, pocLsbBits) = parsed else { return nil }

        if awaitingIRAP && !irap { return nil }
        let startsSequence = idr || (16...18).contains(type) || (irap && awaitingIRAP)
        if irap { skippingRASL = startsSequence && !idr }
        if skippingRASL && (type == 8 || type == 9) { return nil }
        let msb: Int
        if startsSequence {
            msb = 0; awaitingIRAP = false
        } else {
            let maxLsb = 1 << pocLsbBits, prevLsb = prevTid0POC & (maxLsb - 1), prevMsb = prevTid0POC - prevLsb
            if lsb < prevLsb && prevLsb - lsb >= maxLsb / 2 { msb = prevMsb + maxLsb }
            else if lsb > prevLsb && lsb - prevLsb > maxLsb / 2 { msb = prevMsb - maxLsb }
            else { msb = prevMsb }
        }
        let poc = msb + lsb
        if temporalId == 0 && !(6...9).contains(type) && !(type <= 14 && type % 2 == 0) { prevTid0POC = poc }
        return Picture(poc: poc, startsSequence: startsSequence)
    }
}
