import Foundation

/// Byte and clock sub-range of a Blu-ray clip played by one PlayItem (AE#1169).
struct PlayItemCut: Sendable, Equatable {
    let byteStart: Int64, byteEnd: Int64?, startTicks: UInt64, endTicks: UInt64
}

/// Planned PlayItem cuts and folded timeline for a Blu-ray title.
struct PlayItemPlan: Sendable {
    let cuts: [PlayItemCut?], subtractTicks: [Int64], cumulativeBeforeTicks: [UInt64]
    let startTicks: [UInt64]?, playedTicks: UInt64?

    static func uncut(_ title: DiscTitle) -> PlayItemPlan {
        PlayItemPlan(cuts: Array(repeating: nil, count: title.bdClipIDs?.count ?? 0),
                     subtractTicks: title.bdClipSubtractTicks ?? [],
                     cumulativeBeforeTicks: title.bdClipCumulativeBeforeTicks ?? [],
                     startTicks: title.bdClipInTimes, playedTicks: nil)
    }

    var cutCount: Int { cuts.lazy.filter { $0 != nil }.count }

    func retimed(_ title: DiscTitle) -> DiscTitle {
        guard let playedTicks, let starts = startTicks, let ins = title.bdClipInTimes,
              let mplsBefore = title.bdClipCumulativeBeforeTicks,
              ins.count == starts.count, mplsBefore.count == starts.count,
              cumulativeBeforeTicks.count == starts.count else { return title }
        var seen = Set<UInt64>()
        let chapters = title.chapters.map { chapter -> UInt64 in
            let r = mplsBefore.lastIndex { $0 <= chapter.startTicks } ?? 0
            let onClip = ins[r] + (chapter.startTicks - min(chapter.startTicks, mplsBefore[r]))
            let partEnd = r + 1 < cumulativeBeforeTicks.count ? cumulativeBeforeTicks[r + 1] : playedTicks
            var intoPart = min(onClip > starts[r] ? onClip - starts[r] : 0, partEnd - cumulativeBeforeTicks[r])
            if intoPart < PlayItemRanges.entryPrecisionTicks { intoPart = 0 }
            return min(cumulativeBeforeTicks[r] + intoPart, playedTicks)
        }.sorted().filter { $0 < playedTicks && seen.insert($0).inserted }
            .enumerated().map { DiscChapter(id: $0.offset, startTicks: $0.element) }
        return title.retimed(durationTicks: playedTicks, chapters: chapters)
    }
}

enum PlayItemRanges {
    static let entryPrecisionTicks: UInt64 = 256

    static func cut(_ sequence: STCKeyframes, inTime: UInt64, outTime: UInt64, clipLength: Int64) -> PlayItemCut? {
        let entries = sequence.entries
        guard !entries.isEmpty, outTime > inTime, clipLength > 0 else { return nil }
        let p = entryPrecisionTicks
        let s = entries.firstIndex { $0.pts45k + p > inTime } ?? entries.count - 1
        let start: CLPIEntryPoint? = s > 0 ? entries[s] : nil
        var end: CLPIEntryPoint?
        if let e = entries.firstIndex(where: { $0.pts45k + p > outTime }) {
            let pick = entries[e].pts45k <= outTime ? e : e - 1
            if pick > s { end = entries[pick] } else if e > s { end = entries[e] }
        }
        let byteStart = start.map { Int64($0.spn) * 192 } ?? Int64(sequence.firstPacket) * 192
        var byteEnd = end.map { Int64($0.spn) * 192 } ?? sequence.endPacket.map { Int64($0) * 192 }
        if let e = byteEnd, e >= clipLength { byteEnd = nil }
        guard byteStart > 0 || byteEnd != nil, byteStart < (byteEnd ?? clipLength) else { return nil }
        return PlayItemCut(byteStart: byteStart, byteEnd: byteEnd,
                           startTicks: start?.pts45k ?? inTime, endTicks: end?.pts45k ?? outTime)
    }

    static func cut(entries: [CLPIEntryPoint], inTime: UInt64, outTime: UInt64, clipLength: Int64) -> PlayItemCut? {
        cut(STCKeyframes(entries: entries, firstPacket: 0, endPacket: nil),
            inTime: inTime, outTime: outTime, clipLength: clipLength)
    }

    static func plan(_ title: DiscTitle, entriesOf: (String, Int?) -> STCKeyframes,
                     clipLength: (String) -> Int64?) -> PlayItemPlan {
        guard let clips = title.bdClipIDs, let ins = title.bdClipInTimes, let outs = title.bdClipOutTimes,
              ins.count == clips.count, outs.count == clips.count, !clips.isEmpty,
              Set(clips).count <= DiscReader.maxSeekTableClips else { return .uncut(title) }
        let stcs = title.bdClipSTCIDs.flatMap { $0.count == clips.count ? $0 : nil }
        var cuts: [PlayItemCut?] = clips.indices.map { k in
            clipLength(clips[k]).flatMap { cut(entriesOf(clips[k], stcs?[k]), inTime: ins[k], outTime: outs[k], clipLength: $0) }
        }
        for k in clips.indices.dropLast()
        where clips[k] == clips[k + 1] && ins[k + 1] == outs[k] && stcs?[k] == stcs?[k + 1] {
            guard clipLength(clips[k]) != nil, !entriesOf(clips[k + 1], stcs?[k + 1]).entries.isEmpty else { continue }
            let nextByte = cuts[k + 1]?.byteStart ?? 0, nextTicks = cuts[k + 1]?.startTicks ?? ins[k + 1]
            let mine = cuts[k] ?? PlayItemCut(byteStart: 0, byteEnd: nil, startTicks: ins[k], endTicks: outs[k])
            cuts[k] = nextByte > mine.byteStart
                ? PlayItemCut(byteStart: mine.byteStart, byteEnd: nextByte, startTicks: mine.startTicks, endTicks: max(nextTicks, mine.startTicks))
                : PlayItemCut(byteStart: mine.byteStart, byteEnd: mine.byteStart, startTicks: mine.startTicks, endTicks: mine.startTicks)
        }
        guard cuts.contains(where: { $0 != nil }) else { return .uncut(title) }
        let starts = clips.indices.map { cuts[$0]?.startTicks ?? ins[$0] }
        let ends = clips.indices.map { cuts[$0]?.endTicks ?? outs[$0] }
        var cumulative: [UInt64] = [], running: UInt64 = 0
        for k in clips.indices {
            cumulative.append(running)
            if ends[k] > starts[k] { running += ends[k] - starts[k] }
        }
        return PlayItemPlan(cuts: cuts,
                            subtractTicks: BDTitleSelector.foldSubtractTicks(starts: starts, cumulativeBefore: cumulative),
                            cumulativeBeforeTicks: cumulative, startTicks: starts, playedTicks: running)
    }

    static func slice<Piece>(_ pieces: [Piece], to cut: PlayItemCut, length: (Piece) -> Int64,
                             trim: (Piece, Int64, Int64) -> Piece) -> [Piece] {
        let total = pieces.reduce(Int64(0)) { $0 + max(0, length($1)) }
        let lower = min(cut.byteStart, total), upper = min(cut.byteEnd ?? total, total)
        guard lower < upper else { return [] }
        var out: [Piece] = [], at: Int64 = 0
        for piece in pieces {
            let size = max(0, length(piece))
            defer { at += size }
            let from = max(lower, at), to = min(upper, at + size)
            guard from < to else { continue }
            out.append(from == at && to == at + size ? piece : trim(piece, from - at, to - from))
        }
        return out
    }
}
