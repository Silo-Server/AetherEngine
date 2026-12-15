import Foundation

// MARK: - Public disc title / chapter model (#67)

/// A selectable title on a disc image (a Blu-ray playlist or a DVD-Video title).
public struct TitleInfo: Identifiable, Sendable, Equatable {
    /// 0-based ordinal across the disc's titles, sorted longest first (`id == 0` is the main feature).
    public let id: Int
    /// A display label the host may re-label, e.g. "Title 1".
    public let name: String
    public let durationSeconds: Double
    public let chapterCount: Int
    /// Blu-ray playlist file name ("00800.mpls"), or nil for a DVD title.
    public let playlist: String?
    /// DVD title set (`NN` of `VTS_NN_*`), or nil for a Blu-ray title.
    public let titleSet: Int?
    /// Blu-ray PlayItems in play order (AE#1172); empty for DVD titles.
    public let clips: [DiscClipInfo]
    /// Blu-ray streams declared in the PlayItems' STN tables, merged by PID (AE#1172); empty for DVD titles.
    public let streams: [DiscStreamInfo]

    public init(id: Int, name: String, durationSeconds: Double, chapterCount: Int,
                playlist: String? = nil, titleSet: Int? = nil,
                clips: [DiscClipInfo] = [], streams: [DiscStreamInfo] = []) {
        self.id = id; self.name = name; self.durationSeconds = durationSeconds; self.chapterCount = chapterCount
        self.playlist = playlist; self.titleSet = titleSet; self.clips = clips; self.streams = streams
    }
}

/// One PlayItem of a Blu-ray playlist: which clip it plays and which part of it (45 kHz ticks, AE#1172).
public struct DiscClipInfo: Sendable, Equatable {
    /// Five-digit clip name, "00001" for `BDMV/STREAM/00001.m2ts`.
    public let clipID: String
    /// `IN_time` on the clip's clock, 45 kHz ticks.
    public let inTicks: UInt64
    /// `OUT_time` on the clip's clock, 45 kHz ticks.
    public let outTicks: UInt64
    /// `ref_to_STC_id` STC sequence index on the clip.
    public let stcID: Int
    /// `connection_condition` joining this PlayItem to the previous one (1 cut, 5/6 seamless).
    public let connectionCondition: Int

    public init(clipID: String, inTicks: UInt64, outTicks: UInt64, stcID: Int, connectionCondition: Int) {
        self.clipID = clipID; self.inTicks = inTicks; self.outTicks = outTicks
        self.stcID = stcID; self.connectionCondition = connectionCondition
    }

    /// Length in seconds (`OUT_time` minus `IN_time`).
    public var durationSeconds: Double { outTicks >= inTicks ? Double(outTicks - inTicks) / discTickRate : 0 }
}

/// One stream a Blu-ray playlist declares in its STN table (AE#1172).
public struct DiscStreamInfo: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case video
        case audio
        /// PG bitmap or text subtitle (coding types 0x90 / 0x92).
        case subtitle
        /// Interactive Graphics menu stream.
        case interactiveGraphics
    }

    public let kind: Kind
    /// Elementary stream PID in the transport stream (0x1011 for primary video).
    public let pid: Int
    /// STN `stream_coding_type` (e.g. 0x1B H.264, 0x86 DTS-HD MA).
    public let codingType: Int
    /// Matching `TrackInfo.codec` name ("hevc", "truehd", "hdmv_pgs_subtitle"), or nil if unmapped.
    public let codec: String?
    /// ISO 639-2 language code, or nil for video / undetermined.
    public let language: String?

    public init(kind: Kind, pid: Int, codingType: Int, codec: String?, language: String?) {
        self.kind = kind; self.pid = pid; self.codingType = codingType; self.codec = codec; self.language = language
    }
}

/// A chapter of the loaded source (`discChapters` are title-relative for `selectChapter(id:)`;
/// `mediaChapters` are content timestamps for `seek(to:)`).
public struct ChapterInfo: Identifiable, Sendable, Equatable {
    public let id: Int
    public let name: String
    public let startSeconds: Double
    public let durationSeconds: Double

    public init(id: Int, name: String, startSeconds: Double, durationSeconds: Double) {
        self.id = id; self.name = name; self.startSeconds = startSeconds; self.durationSeconds = durationSeconds
    }
}

// MARK: - Internal disc-layer model

struct DiscTitle: Sendable, Equatable {
    let id: Int
    let durationTicks: UInt64
    let chapters: [DiscChapter]
    let bdClipIDs: [String]?
    let bdClipSubtractTicks: [Int64]?
    let bdClipCumulativeBeforeTicks: [UInt64]?
    let dvdVTSN: Int?
    let dvdTitleNumber: Int?
    let streamLanguages: [Int: String]
    let dvdSubpictureStreamIDs: [Int]?
    let bdClipInTimes: [UInt64]?
    let bdClipOutTimes: [UInt64]?
    let bdClipSTCIDs: [Int]?
    let bdPlaylist: String?
    let bdConnectionConditions: [Int]?
    let bdStreams: [MPLSStream]

    init(id: Int, durationTicks: UInt64, chapters: [DiscChapter] = [],
         bdClipIDs: [String]? = nil, bdClipSubtractTicks: [Int64]? = nil,
         bdClipCumulativeBeforeTicks: [UInt64]? = nil,
         dvdVTSN: Int? = nil, dvdTitleNumber: Int? = nil,
         streamLanguages: [Int: String] = [:], dvdSubpictureStreamIDs: [Int]? = nil,
         bdClipInTimes: [UInt64]? = nil, bdClipOutTimes: [UInt64]? = nil,
         bdClipSTCIDs: [Int]? = nil, bdPlaylist: String? = nil,
         bdConnectionConditions: [Int]? = nil, bdStreams: [MPLSStream] = []) {
        self.id = id; self.durationTicks = durationTicks; self.chapters = chapters
        self.bdClipIDs = bdClipIDs; self.bdClipSubtractTicks = bdClipSubtractTicks
        self.bdClipCumulativeBeforeTicks = bdClipCumulativeBeforeTicks
        self.dvdVTSN = dvdVTSN; self.dvdTitleNumber = dvdTitleNumber
        self.streamLanguages = streamLanguages; self.dvdSubpictureStreamIDs = dvdSubpictureStreamIDs
        self.bdClipInTimes = bdClipInTimes; self.bdClipOutTimes = bdClipOutTimes
        self.bdClipSTCIDs = bdClipSTCIDs; self.bdPlaylist = bdPlaylist
        self.bdConnectionConditions = bdConnectionConditions; self.bdStreams = bdStreams
    }

    func retimed(durationTicks: UInt64, chapters: [DiscChapter]) -> DiscTitle {
        DiscTitle(id: id, durationTicks: durationTicks, chapters: chapters, bdClipIDs: bdClipIDs,
                  bdClipSubtractTicks: bdClipSubtractTicks, bdClipCumulativeBeforeTicks: bdClipCumulativeBeforeTicks,
                  dvdVTSN: dvdVTSN, dvdTitleNumber: dvdTitleNumber, streamLanguages: streamLanguages,
                  dvdSubpictureStreamIDs: dvdSubpictureStreamIDs, bdClipInTimes: bdClipInTimes,
                  bdClipOutTimes: bdClipOutTimes, bdClipSTCIDs: bdClipSTCIDs, bdPlaylist: bdPlaylist,
                  bdConnectionConditions: bdConnectionConditions, bdStreams: bdStreams)
    }
}

struct ClipSpan: Sendable, Equatable {
    let concatByteStart: Int64
    let cumulativeBeforeSec: Double
    let predictedShiftSec: Double

    static func index(forPos pos: Int64, in spans: [ClipSpan], fallback: Int) -> Int {
        guard !spans.isEmpty else { return fallback }
        if pos < 0 { return min(max(fallback, 0), spans.count - 1) }
        var lo = 0, hi = spans.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if spans[mid].concatByteStart <= pos { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }
}

struct DVDTimeMap: Sendable, Equatable {
    let unitSec: Double
    let titleStartByte: Int64
    let byteOffsets: [Int64]

    func byteOffset(forTitleSeconds t: Double) -> Int64 {
        guard !t.isNaN, unitSec > 0, !byteOffsets.isEmpty else { return titleStartByte }
        let i = Int(min(max(0, t) / unitSec, 1e15).rounded(.down)) - 1
        return i >= 0 ? byteOffsets[min(i, byteOffsets.count - 1)] : titleStartByte
    }
}

enum ClipFold {
    static func offsetSeconds(observedBaseSec: Double, base0Sec: Double, cumulativeBeforeSec: Double) -> Double {
        observedBaseSec - base0Sec - cumulativeBeforeSec
    }
}

enum DiscLanguageCode {
    static func parse(_ data: [UInt8], at index: Int, length: Int) -> String? {
        guard index >= 0, length > 0, index + length <= data.count else { return nil }
        var code = ""
        for byte in data[index..<(index + length)] {
            let lower = byte | 0x20
            guard lower >= UInt8(ascii: "a"), lower <= UInt8(ascii: "z") else { return nil }
            code.append(Character(UnicodeScalar(lower)))
        }
        return code == "und" ? nil : code
    }
}

struct DiscChapter: Sendable, Equatable { let id: Int; let startTicks: UInt64 }

struct DiscInfo: Sendable {
    let reader: IOReader
    let formatHint: String
    let titles: [DiscTitle]
    let selectedTitleIndex: Int
    let clipTimeline: [ClipSpan]
    let seekTable: DiscSeekTable?
    let dvdTimeMap: DVDTimeMap?

    init(reader: IOReader, formatHint: String, titles: [DiscTitle], selectedTitleIndex: Int,
         clipTimeline: [ClipSpan] = [], seekTable: DiscSeekTable? = nil, dvdTimeMap: DVDTimeMap? = nil) {
        self.reader = reader; self.formatHint = formatHint; self.titles = titles
        self.selectedTitleIndex = selectedTitleIndex; self.clipTimeline = clipTimeline
        self.seekTable = seekTable; self.dvdTimeMap = dvdTimeMap
    }

    var selectedTitle: DiscTitle? { titles.indices.contains(selectedTitleIndex) ? titles[selectedTitleIndex] : nil }
}

let discTickRate: Double = 45000.0

extension DiscTitle {
    func titleInfo() -> TitleInfo {
        TitleInfo(id: id, name: "Title \(id + 1)", durationSeconds: Double(durationTicks) / discTickRate,
                  chapterCount: chapters.count, playlist: bdPlaylist, titleSet: dvdVTSN,
                  clips: clipInfos(), streams: bdStreams.map(\.streamInfo))
    }

    private func clipInfos() -> [DiscClipInfo] {
        guard let ids = bdClipIDs, let ins = bdClipInTimes, let outs = bdClipOutTimes,
              let stcs = bdClipSTCIDs, let conditions = bdConnectionConditions,
              [ins.count, outs.count, stcs.count, conditions.count].allSatisfy({ $0 == ids.count }) else { return [] }
        return ids.indices.map {
            DiscClipInfo(clipID: ids[$0], inTicks: ins[$0], outTicks: outs[$0], stcID: stcs[$0], connectionCondition: conditions[$0])
        }
    }
}

extension MPLSStream {
    var streamInfo: DiscStreamInfo {
        let publicKind: DiscStreamInfo.Kind = switch kind {
        case .video: .video; case .audio: .audio
        case .presentationGraphics: .subtitle; case .interactiveGraphics: .interactiveGraphics
        }
        return DiscStreamInfo(kind: publicKind, pid: pid, codingType: codingType,
                              codec: Self.codecName(codingType: codingType), language: language)
    }

    static func codecName(codingType: Int) -> String? {
        switch codingType {
        case 0x01, 0x02: "mpeg2video"; case 0x1B: "h264"; case 0x24: "hevc"; case 0xEA: "vc1"
        case 0x03, 0x04: "mp3"; case 0x80: "pcm_bluray"; case 0x81: "ac3"
        case 0x82, 0x85, 0x86, 0xA2: "dts"; case 0x83: "truehd"; case 0x84, 0xA1: "eac3"
        case 0x90: "hdmv_pgs_subtitle"; case 0x92: "hdmv_text_subtitle"
        default: nil
        }
    }
}

extension Array where Element == DiscTitle {
    func chapterInfos(selectedIndex: Int) -> [ChapterInfo] {
        guard indices.contains(selectedIndex) else { return [] }
        let title = self[selectedIndex], titleEnd = Double(title.durationTicks) / discTickRate
        return title.chapters.enumerated().map { i, ch in
            let start = Double(ch.startTicks) / discTickRate
            let end = i + 1 < title.chapters.count ? Double(title.chapters[i + 1].startTicks) / discTickRate : titleEnd
            return ChapterInfo(id: ch.id, name: "Chapter \(ch.id + 1)", startSeconds: start, durationSeconds: Swift.max(0, end - start))
        }
    }
}
