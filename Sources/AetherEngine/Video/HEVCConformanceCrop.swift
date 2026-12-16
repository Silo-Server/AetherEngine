import Foundation

extension BitReader {
    /// Skips HEVC SPS header through `profile_tier_level` (`vps_id`, `max_sub_layers`, `temporal_id_nesting`,
    /// 96-bit general PTL, and sub-layer PTL entries) with zero allocations.
    mutating func skipHEVCProfileTierLevel() -> Bool {
        guard skip(4), let maxSubLayers = u(3), skip(1), skip(96) else { return false }
        guard maxSubLayers > 0 else { return true }
        var profileMask: UInt8 = 0, levelMask: UInt8 = 0
        for i in 0..<maxSubLayers {
            guard let p = flag(), let l = flag() else { return false }
            if p { profileMask |= 1 << i }; if l { levelMask |= 1 << i }
        }
        guard skip(2 * (8 - maxSubLayers)) else { return false }
        for i in 0..<maxSubLayers {
            if (profileMask & (1 << i)) != 0, !skip(88) { return false }
            if (levelMask & (1 << i)) != 0, !skip(8) { return false }
        }
        return true
    }
}

/// Clears the 2176->2160 SPS conformance window on AppleTV18+ (restarts on-device after 60-160 ms;
/// older Apple TVs keep the window because `clap` does not crop PQ HDR, AE#1094).
enum HEVCConformanceCrop {
    static let firstRestartingAppleTVGeneration = 18
    static let paddingLines = 16

    static func modelNeedsCropFreeSPS(_ machine: String) -> Bool {
        guard machine.hasPrefix("AppleTV"),
              let gen = Int(machine.dropFirst("AppleTV".count).prefix(while: \.isNumber)) else { return false }
        return gen >= firstRestartingAppleTVGeneration
    }

    static func hardwareModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func removingUHDPaddingCrop(fromSPS nal: [UInt8]) -> [UInt8]? {
        guard nal.count > 16, nal[0] == 0x42, nal[1] & 0xF8 == 0, nal[1] & 7 != 0 else { return nil }
        return nal.withUnsafeBufferPointer { buf -> [UInt8]? in
            RBSP.withUnescaped(buf.baseAddress! + 2, count: buf.count - 2) { rbsp -> [UInt8]? in
                var r = BitReader(rbsp)
                guard r.skipHEVCProfileTierLevel(), r.ue() != nil, r.ue() == 1,
                      r.ue() == 3840, r.ue() == 2176, r.u(1) == 1 else { return nil }
                let offsetsStart = r.bitPosition
                guard r.ue() == 0, r.ue() == 0, r.ue() == 0, r.ue() == 8 else { return nil }
                let offsetsEnd = r.bitPosition
                guard let stopBit = r.lastSetBit, stopBit >= offsetsEnd else { return nil }

                var out: [UInt8] = [], bitCount = 0
                out.reserveCapacity(rbsp.count + 1)
                func appendBit(_ bit: UInt8) {
                    if bitCount & 7 == 0 { out.append(0) }
                    if bit != 0 { out[bitCount >> 3] |= 0x80 >> UInt8(bitCount & 7) }
                    bitCount += 1
                }
                func copyBits(_ s: Int, _ e: Int) { for p in s..<e { appendBit((rbsp[p >> 3] >> (7 - UInt8(p & 7))) & 1) } }
                copyBits(0, offsetsStart)
                for _ in 0..<4 { appendBit(1) }
                copyBits(offsetsEnd, stopBit)
                appendBit(1)
                return [nal[0], nal[1]] + RBSP.escape(out)
            } ?? nil
        }
    }

    static func removingUHDPaddingCrop(fromConfiguration bytes: [UInt8]) -> [UInt8]? {
        bytes.first == 1 ? rewritingRecord(bytes) : bytes.withUnsafeBytes { removingUHDPaddingCrop(fromAnnexB: $0) }
    }

    static func removingUHDPaddingCrop(fromAnnexB bytes: UnsafeRawBufferPointer) -> [UInt8]? {
        removingUHDPaddingCrop(fromAnnexB: bytes, ranges: AnnexB.nalRanges(bytes))
    }

    static func removingUHDPaddingCrop(fromAnnexB bytes: UnsafeRawBufferPointer, ranges: [Range<Int>]) -> [UInt8]? {
        var replacements: [Int: [UInt8]] = [:]
        for (i, range) in ranges.enumerated() where bytes[range.lowerBound] == 0x42 {
            if let sps = removingUHDPaddingCrop(fromSPS: [UInt8](bytes[range])) { replacements[i] = sps }
        }
        guard !replacements.isEmpty else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + ranges.count)
        for (i, range) in ranges.enumerated() {
            out.append(contentsOf: [0, 0, 0, 1])
            if let sps = replacements[i] { out.append(contentsOf: sps) } else { out.append(contentsOf: bytes[range]) }
        }
        return out
    }

    static func removingUHDPaddingCrop(fromLengthPrefixed bytes: UnsafeRawBufferPointer, prefixSize: Int) -> [UInt8]? {
        guard (1...4).contains(prefixSize),
              let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let buf = UnsafeBufferPointer(start: base, count: bytes.count)
        var replacements: [Int: [UInt8]] = [:]
        guard PacketNALPass.forEach(buf, framing: .lengthPrefixed(size: prefixSize), { unit in
            let r = unit.payloadRange
            if buf[r.lowerBound] == 0x42, let sps = removingUHDPaddingCrop(fromSPS: [UInt8](buf[r])) {
                replacements[r.lowerBound] = sps
            }
            return true
        }), !replacements.isEmpty else { return nil }

        let limit = 1 << (8 * prefixSize)
        var out: [UInt8] = [], fits = true
        out.reserveCapacity(bytes.count + replacements.count * 4)
        PacketNALPass.forEach(buf, framing: .lengthPrefixed(size: prefixSize)) { unit in
            let r = unit.payloadRange, sps = replacements[r.lowerBound], n = sps?.count ?? r.count
            guard n < limit else { fits = false; return false }
            for shift in stride(from: (prefixSize - 1) * 8, through: 0, by: -8) { out.append(UInt8(truncatingIfNeeded: n >> shift)) }
            if let sps { out.append(contentsOf: sps) } else { out.append(contentsOf: buf[r]) }
            return true
        }
        return fits ? out : nil
    }

    private static func rewritingRecord(_ record: [UInt8]) -> [UInt8]? {
        let walk = record.withUnsafeBufferPointer { VideoConfigRecord.hvccArrays($0) }
        guard walk.isComplete, walk.end == record.count else { return nil }
        var out = [UInt8](record[0..<23]), changed = false
        for array in walk.arrays {
            out.append(contentsOf: record[array.header])
            for range in array.nals {
                var nal = [UInt8](record[range])
                if array.type == 33, let sps = removingUHDPaddingCrop(fromSPS: nal) { nal = sps; changed = true }
                guard nal.count <= 0xFFFF else { return nil } // BIT-202
                out.append(UInt8(nal.count >> 8)); out.append(UInt8(nal.count & 0xFF))
                out.append(contentsOf: nal)
            }
        }
        return changed ? out : nil
    }
}
