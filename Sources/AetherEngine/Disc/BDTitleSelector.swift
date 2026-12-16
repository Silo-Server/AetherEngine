import Foundation

enum BDTitleSelector {
    static let minTitleSeconds: Double = 10
    static let decoyMinRepeats = 3

    static func isRepeatedClipDecoy(_ playlist: MPLSPlaylist) -> Bool {
        let clips = playlist.clipIDs
        guard clips.count > 1 else { return false }
        var counts: [String: Int] = [:]
        for c in clips { counts[c, default: 0] += 1 }
        guard let maxRepeat = counts.values.max() else { return false }
        return maxRepeat >= decoyMinRepeats && maxRepeat * 2 > clips.count
    }

    static func selectMainTitle(_ playlists: [MPLSPlaylist]) -> MPLSPlaylist? {
        let real = playlists.filter { !isRepeatedClipDecoy($0) }
        return (real.isEmpty ? playlists : real).max { $0.durationTicks < $1.durationTicks }
    }

    static func enumerateTitles(_ playlists: [MPLSPlaylist]) -> [DiscTitle] {
        let minTicks = UInt64(minTitleSeconds * discTickRate)
        let real = playlists.filter { $0.durationTicks >= minTicks && !isRepeatedClipDecoy($0) }
        return (real.isEmpty ? playlists : real).sorted { $0.durationTicks > $1.durationTicks }.enumerated().map { index, pl in
            let n = pl.clipIDs.count
            return DiscTitle(
                id: index, durationTicks: pl.durationTicks,
                chapters: pl.chapterStartTicks.enumerated().map { DiscChapter(id: $0, startTicks: $1) },
                bdClipIDs: pl.clipIDs, bdClipSubtractTicks: clipSubtractTicks(pl),
                bdClipCumulativeBeforeTicks: pl.cumulativeBefore.count == n ? pl.cumulativeBefore : nil,
                streamLanguages: pl.streamLanguages,
                bdClipInTimes: pl.inTimes.count == n ? pl.inTimes : nil,
                bdClipOutTimes: pl.outTimes.count == n ? pl.outTimes : nil,
                bdClipSTCIDs: pl.stcIDs.count == n ? pl.stcIDs : nil,
                bdPlaylist: pl.fileName,
                bdConnectionConditions: pl.connectionConditions.count == n ? pl.connectionConditions : nil,
                bdStreams: pl.streams)
        }
    }

    static func clipSubtractTicks(_ playlist: MPLSPlaylist) -> [Int64]? {
        guard playlist.inTimes.count == playlist.clipIDs.count,
              playlist.cumulativeBefore.count == playlist.clipIDs.count, !playlist.inTimes.isEmpty else { return nil }
        return foldSubtractTicks(starts: playlist.inTimes, cumulativeBefore: playlist.cumulativeBefore)
    }

    static func foldSubtractTicks(starts: [UInt64], cumulativeBefore: [UInt64]) -> [Int64] {
        guard let first = starts.first else { return [] }
        return starts.indices.map { k in
            Int64(bitPattern: starts[k]) - Int64(bitPattern: first)
                - Int64(bitPattern: k < cumulativeBefore.count ? cumulativeBefore[k] : 0)
        }
    }
}
