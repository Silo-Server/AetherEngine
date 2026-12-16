import Foundation

/// One Blu-ray clip EP-map entry: keyframe PTS (45 kHz) and 192-byte source packet number.
struct CLPIEntryPoint: Sendable, Equatable { let pts45k: UInt64; let spn: UInt32 }

/// Reads EP map and STC sequence starts from `BDMV/CLIPINF/NNNNN.clpi` per libbluray layouts.
enum CLPIParser {
    static let primaryVideoPID = 0x1011
    private static let hdmvMagic = Array("HDMV".utf8)

    static func entryPoints(_ data: [UInt8]) -> [CLPIEntryPoint] {
        guard data.count >= 20, Array(data[0..<4]) == hdmvMagic else { return [] }
        let cpiOffset = Int(MP4BoxReader.u32(data, at: 16))
        guard cpiOffset > 0, cpiOffset + 4 <= data.count else { return [] }
        let cpiLength = Int(MP4BoxReader.u32(data, at: cpiOffset)), cpiEnd = cpiOffset + 4 + cpiLength
        guard cpiLength > 0, cpiEnd <= data.count else { return [] }
        let epMapPos = cpiOffset + 6
        guard epMapPos + 2 <= cpiEnd else { return [] }
        let streamCount = Int(data[epMapPos + 1])
        var pos = epMapPos + 2, chosen: (pid: Int, coarse: Int, fine: Int, start: Int)?
        for _ in 0..<streamCount {
            guard pos + 12 <= cpiEnd else { return [] }
            let pid = Int(MP4BoxReader.u16(data, at: pos))
            let packed = (UInt64(MP4BoxReader.u32(data, at: pos + 2)) << 32) | UInt64(MP4BoxReader.u32(data, at: pos + 6))
            let coarseCount = Int((packed >> 34) & 0xFFFF), fineCount = Int((packed >> 16) & 0x3FFFF)
            let start = Int((UInt32(truncatingIfNeeded: packed & 0xFFFF) << 16) | UInt32(MP4BoxReader.u16(data, at: pos + 10)))
            if chosen == nil || pid == primaryVideoPID || (chosen!.pid != primaryVideoPID && pid < chosen!.pid) {
                chosen = (pid, coarseCount, fineCount, start)
            }
            pos += 12
        }
        guard let table = chosen, table.coarse > 0, table.fine > 0 else { return [] }
        let streamPos = epMapPos + table.start
        guard streamPos + 4 <= cpiEnd else { return [] }
        let coarsePos = streamPos + 4, finePos = streamPos + Int(MP4BoxReader.u32(data, at: streamPos))
        guard coarsePos + table.coarse * 8 <= cpiEnd, finePos + table.fine * 4 <= cpiEnd else { return [] }
        let fineEntries: [(pts: UInt64, spn: UInt32)] = (0..<table.fine).map { i in
            let raw = MP4BoxReader.u32(data, at: finePos + i * 4)
            return (UInt64((raw >> 17) & 0x7FF), raw & 0x1FFFF)
        }
        var out: [CLPIEntryPoint] = []
        out.reserveCapacity(table.fine)
        for i in 0..<table.coarse {
            let hi = MP4BoxReader.u32(data, at: coarsePos + i * 8)
            let spnCoarse = MP4BoxReader.u32(data, at: coarsePos + i * 8 + 4)
            let fineFrom = Int(hi >> 14), ptsCoarse = UInt64(hi & 0x3FFF)
            let fineTo = i + 1 < table.coarse ? Int(MP4BoxReader.u32(data, at: coarsePos + (i + 1) * 8) >> 14) : table.fine
            let fineUpper = min(fineTo, table.fine) // audit NET-205
            guard fineFrom < fineUpper else { continue }
            for j in fineFrom..<fineUpper {
                out.append(CLPIEntryPoint(pts45k: ((ptsCoarse & ~1) << 18) + (fineEntries[j].pts << 8),
                                          spn: (spnCoarse & ~0x1FFFF) + fineEntries[j].spn))
            }
        }
        return out.sorted { $0.pts45k < $1.pts45k }
    }

    static func stcSequenceStarts(_ data: [UInt8]) -> [UInt32] {
        guard data.count >= 20, Array(data[0..<4]) == hdmvMagic else { return [] }
        let start = Int(MP4BoxReader.u32(data, at: 8))
        guard start > 0, start + 6 <= data.count else { return [] }
        let end = min(data.count, start + 4 + Int(MP4BoxReader.u32(data, at: start)))
        let atcCount = Int(data[start + 5])
        var pos = start + 6, starts: [UInt32] = []
        for _ in 0..<atcCount {
            guard pos + 6 <= end else { return [] }
            let stcCount = Int(data[pos + 4]), firstID = Int(data[pos + 5])
            pos += 6
            guard starts.count == firstID else { return [] }
            for _ in 0..<stcCount {
                guard pos + 14 <= end else { return [] }
                starts.append(MP4BoxReader.u32(data, at: pos + 2))
                pos += 14
            }
        }
        return zip(starts, starts.dropFirst()).allSatisfy({ $0 < $1 }) ? starts : []
    }
}

/// A clip's EP map paired with its STC sequence start packets (AE#1169).
struct CLPIMap: Sendable, Equatable {
    let entries: [CLPIEntryPoint], stcStarts: [UInt32]
    static let empty = CLPIMap(entries: [], stcStarts: [])

    init(entries: [CLPIEntryPoint], stcStarts: [UInt32]) { self.entries = entries; self.stcStarts = stcStarts }
    init(_ data: [UInt8]) { self.init(entries: CLPIParser.entryPoints(data), stcStarts: CLPIParser.stcSequenceStarts(data)) }

    func sequence(stcID: Int?) -> STCKeyframes {
        guard stcStarts.count > 1 else { return STCKeyframes(entries: entries, firstPacket: 0, endPacket: nil) }
        guard let stcID, stcID >= 0, stcID < stcStarts.count else { return .none }
        let lower = stcStarts[stcID], upper = stcID + 1 < stcStarts.count ? stcStarts[stcID + 1] : nil
        return STCKeyframes(entries: entries.filter { e in e.spn >= lower && (upper.map { e.spn < $0 } ?? true) },
                            firstPacket: lower, endPacket: upper)
    }

    func entries(stcID: Int?) -> [CLPIEntryPoint] { sequence(stcID: stcID).entries }
}

struct STCKeyframes: Sendable, Equatable {
    let entries: [CLPIEntryPoint], firstPacket: UInt32, endPacket: UInt32?
    static let none = STCKeyframes(entries: [], firstPacket: 0, endPacket: nil)
}

/// Keyframe seek table across a Blu-ray title's clips via their CLPI EP maps.
struct DiscSeekTable: Sendable {
    struct Clip: Sendable {
        let concatByteStart: Int64, cumulativeBeforeSec: Double, inTimeSec: Double
        let entries: [CLPIEntryPoint]
        var clipByteSkip: Int64 = 0, clipByteEnd: Int64? = nil
    }

    let clips: [Clip]

    func keyframe(forSourceSeconds seconds: Double, base0Sec: Double) -> (offset: Int64, clip: Int, keyframeSec: Double)? {
        guard let first = clips.first, seconds.isFinite else { return nil }
        let titleTime = max(0, seconds - (base0Sec.isFinite ? base0Sec : first.inTimeSec))
        guard let k = clips.lastIndex(where: { $0.cumulativeBeforeSec <= titleTime + 0.001 }) else { return nil }
        let clip = clips[k]
        guard !clip.entries.isEmpty else { return nil }
        let ticks = (clip.inTimeSec + (titleTime - clip.cumulativeBeforeSec)) * discTickRate
        let raw45k = ticks.isFinite ? UInt64(min(max(0, ticks), 1e18)) : UInt64(1e18)
        let firstInPart = clip.clipByteSkip > 0
            ? (clip.entries.firstIndex { Int64($0.spn) * 192 >= clip.clipByteSkip } ?? clip.entries.count) : 0
        let last = clip.clipByteEnd.map { end in clip.entries.lastIndex { Int64($0.spn) * 192 < end } ?? -1 }
            ?? clip.entries.count - 1
        guard firstInPart <= last else { return nil }
        var lo = firstInPart, hi = last, best = firstInPart
        while lo <= hi {
            let mid = (lo + hi) / 2
            if clip.entries[mid].pts45k <= raw45k { best = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        let entry = clip.entries[best]
        let (offset, overflow) = clip.concatByteStart.addingReportingOverflow(Int64(entry.spn) * 192 - clip.clipByteSkip)
        return overflow ? nil : (offset, k, Double(entry.pts45k) / discTickRate)
    }
}

extension DiscReader {
    static let maxSeekTableClips = 256

    static func buildSeekTable(title: DiscTitle, plan: PlayItemPlan,
                               resolved: [(item: Int, clip: String, byteStart: Int64)],
                               entriesOf: (String, Int?) -> STCKeyframes) -> DiscSeekTable? {
        guard let inTimes = plan.startTicks, !resolved.isEmpty,
              Set(resolved.map(\.clip)).count <= maxSeekTableClips else { return nil }
        let cumBefore = plan.cumulativeBeforeTicks, stcIDs = title.bdClipSTCIDs ?? []
        var clips: [DiscSeekTable.Clip] = []
        for item in resolved {
            guard item.item < inTimes.count else { return nil }
            let entries = entriesOf(item.clip, item.item < stcIDs.count ? stcIDs[item.item] : nil).entries
            guard !entries.isEmpty else {
                EngineLog.emitLazy("[disc] seek table: clip \(item.clip) has no readable EP map; seeking by timestamp", category: .demux)
                return nil
            }
            let cut = item.item < plan.cuts.count ? plan.cuts[item.item] : nil
            clips.append(.init(concatByteStart: item.byteStart,
                               cumulativeBeforeSec: item.item < cumBefore.count ? Double(cumBefore[item.item]) / discTickRate : 0,
                               inTimeSec: Double(inTimes[item.item]) / discTickRate,
                               entries: entries, clipByteSkip: cut?.byteStart ?? 0, clipByteEnd: cut?.byteEnd))
        }
        EngineLog.emitLazy("[disc] seek table: \(clips.count) clip(s), entries=\(clips.map(\.entries.count))", category: .demux)
        return DiscSeekTable(clips: clips)
    }
}
