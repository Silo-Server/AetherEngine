import Foundation

/// A DVD-Video title from the VMGI Title Search Pointer Table (TT_SRPT, #67).
struct DVDIFOTitle: Equatable {
    let vtsn: Int
    let vtsTitleNumber: Int
    let chapterCount: Int
    let angleCount: Int
}

/// Parses DVD-Video VMGI (`VIDEO_TS.IFO`) and VTSI (`VTS_NN_0.IFO`) tables per libdvdread layouts.
enum DVDIFOParser {
    private static let vmgMagic = Array("DVDVIDEO-VMG".utf8)
    private static let vtsMagic = Array("DVDVIDEO-VTS".utf8)
    private static let sectorSize = 2048
    private static let ttSrptPointerOffset = 0xC4, vtsPgcitPointerOffset = 0xCC, vtsTmaptiPointerOffset = 0xD4
    private static let pgcNrProgramsOffset = 0x02, pgcNrCellsOffset = 0x03, pgcPlaybackTimeOffset = 0x04
    private static let pgcProgramMapOffsetField = 0xE6, pgcCellPlaybackOffsetField = 0xE8, pgcHeaderLength = 0xEC
    private static let cellPlaybackEntrySize = 24
    private static let vtsAudioCountOffset = 0x203, vtsAudioAttrOffset = 0x204, vtsAudioAttrSize = 8, vtsMaxAudioStreams = 8
    private static let vtsSubpictureCountOffset = 0x255, vtsSubpictureAttrOffset = 0x256, vtsSubpictureAttrSize = 6, vtsMaxSubpictureStreams = 32
    private static let pgcAudioControlOffset = 0x0C, pgcSubpictureControlOffset = 0x1C, subpictureSubstreamBase = 0x20

    static func parseTitles(_ data: [UInt8]) -> [DVDIFOTitle]? {
        guard data.count >= ttSrptPointerOffset + 4, Array(data[0..<12]) == vmgMagic else { return nil }
        let sector = be32(data, ttSrptPointerOffset)
        guard sector > 0 else { return nil }
        let base = sector * sectorSize
        guard base + 8 <= data.count else { return nil }
        let nrTitles = be16(data, base)
        guard nrTitles > 0 else { return nil }
        var titles: [DVDIFOTitle] = []
        titles.reserveCapacity(nrTitles)
        for i in 0..<nrTitles {
            let entry = base + 8 + i * 12
            guard entry + 12 <= data.count else { break }
            let vtsn = Int(data[entry + 6])
            guard vtsn > 0 else { continue }
            titles.append(DVDIFOTitle(vtsn: vtsn, vtsTitleNumber: Int(data[entry + 7]),
                                      chapterCount: be16(data, entry + 2), angleCount: Int(data[entry + 1])))
        }
        return titles.isEmpty ? nil : titles
    }

    static func parseTitleDetail(_ data: [UInt8]) -> (durationTicks: UInt64, chapterStartTicks: [UInt64])? {
        guard let pgcOffset = mainPGC(data)?.offset else { return nil }
        return (dvdTimeTicks(data, pgcOffset + pgcPlaybackTimeOffset), parsePGCChapters(data, pgcOffset: pgcOffset))
    }

    private static func mainPGC(_ data: [UInt8]) -> (offset: Int, index: Int)? {
        guard data.count >= vtsPgcitPointerOffset + 4, Array(data[0..<12]) == vtsMagic else { return nil }
        let sector = be32(data, vtsPgcitPointerOffset)
        guard sector > 0 else { return nil }
        let base = sector * sectorSize
        guard base + 8 <= data.count else { return nil }
        let nrSrp = be16(data, base)
        guard nrSrp > 0 else { return nil }
        var bestOffset = -1, bestIndex = -1, bestTicks: UInt64 = 0
        for i in 0..<nrSrp {
            let srp = base + 8 + i * 8
            guard srp + 8 <= data.count else { break }
            let off = base + be32(data, srp + 4)
            guard off >= 0, off + pgcHeaderLength <= data.count else { continue }
            let ticks = dvdTimeTicks(data, off + pgcPlaybackTimeOffset)
            if bestOffset < 0 || ticks > bestTicks { bestOffset = off; bestIndex = i; bestTicks = ticks }
        }
        return bestOffset >= 0 ? (bestOffset, bestIndex) : nil
    }

    struct Cell: Sendable, Equatable {
        let firstSector: Int, lastSector: Int, durationSec: Double, inAngleBlock: Bool
    }

    static func parseMainPGCCells(_ data: [UInt8]) -> [Cell]? {
        guard let pgc = mainPGC(data) else { return nil }
        let nrCells = Int(data[pgc.offset + pgcNrCellsOffset])
        guard nrCells > 0 else { return nil }
        let table = pgc.offset + be16(data, pgc.offset + pgcCellPlaybackOffsetField)
        guard table + nrCells * cellPlaybackEntrySize <= data.count else { return nil }
        return (0..<nrCells).map { c in
            let e = table + c * cellPlaybackEntrySize
            return Cell(firstSector: be32(data, e + 8), lastSector: be32(data, e + 20),
                        durationSec: dvdTimeSeconds(data, e + pgcPlaybackTimeOffset),
                        inAngleBlock: ((Int(data[e]) >> 4) & 0x3) == 1)
        }
    }

    static func parseMainTimeMap(_ data: [UInt8]) -> (unitSec: Double, sectors: [Int])? {
        guard let pgc = mainPGC(data), data.count >= vtsTmaptiPointerOffset + 4 else { return nil }
        let sector = be32(data, vtsTmaptiPointerOffset)
        guard sector > 0 else { return nil }
        let base = sector * sectorSize
        guard base + 8 <= data.count else { return nil }
        let count = be16(data, base)
        guard pgc.index < count, base + 8 + (pgc.index + 1) * 4 <= data.count else { return nil }
        let tmap = base + be32(data, base + 8 + pgc.index * 4)
        guard tmap + 4 <= data.count else { return nil }
        let unit = Int(data[tmap]), entries = be16(data, tmap + 2)
        guard unit > 0, entries > 0, tmap + 4 + entries * 4 <= data.count else { return nil }
        return (Double(unit), (0..<entries).map { be32(data, tmap + 4 + $0 * 4) & 0x7FFF_FFFF })
    }

    private static func parsePGCChapters(_ data: [UInt8], pgcOffset: Int) -> [UInt64] {
        let nrPrograms = Int(data[pgcOffset + pgcNrProgramsOffset]), nrCells = Int(data[pgcOffset + pgcNrCellsOffset])
        guard nrPrograms > 0, nrCells > 0 else { return [] }
        let programMap = pgcOffset + be16(data, pgcOffset + pgcProgramMapOffsetField)
        let cellTable = pgcOffset + be16(data, pgcOffset + pgcCellPlaybackOffsetField)
        guard programMap + nrPrograms <= data.count, cellTable + nrCells * cellPlaybackEntrySize <= data.count else { return [] }
        var cellStarts = [Double](repeating: 0, count: nrCells + 1)
        for c in 0..<nrCells {
            cellStarts[c + 1] = cellStarts[c] + dvdTimeSeconds(data, cellTable + c * cellPlaybackEntrySize + pgcPlaybackTimeOffset)
        }
        var seen = Set<UInt64>()
        return (0..<nrPrograms).compactMap { p -> UInt64? in
            let cell = Int(data[programMap + p])
            guard cell >= 1, cell <= nrCells else { return nil }
            return UInt64((cellStarts[cell - 1] * discTickRate).rounded())
        }.sorted().filter { seen.insert($0).inserted }
    }

    /// Substream ids declared for subpicture index `n` under `pgc` (shared by language and id parsers).
    private static func subpictureIDs(_ data: [UInt8], pgc: Int?, index n: Int) -> [Int] {
        guard let pgc, pgc + pgcSubpictureControlOffset + n * 4 + 4 <= data.count else { return [subpictureSubstreamBase + n] }
        let control = be32(data, pgc + pgcSubpictureControlOffset + n * 4)
        guard control & 0x8000_0000 != 0 else { return [] }
        var out = [subpictureSubstreamBase + ((control >> 24) & 0x1F)]
        for shift in [16, 8, 0] {
            let number = (control >> shift) & 0x1F
            if number != 0 { out.append(subpictureSubstreamBase + number) }
        }
        return out
    }

    static func parseStreamLanguages(_ data: [UInt8]) -> [Int: String] {
        guard data.count >= 12, Array(data[0..<12]) == vtsMagic else { return [:] }
        let pgc = mainPGC(data)?.offset
        var languages: [Int: String] = [:]
        func claim(_ id: Int, _ lang: String) { if languages[id] == nil { languages[id] = lang } }

        if data.count > vtsAudioCountOffset {
            for n in 0..<min(Int(data[vtsAudioCountOffset]), vtsMaxAudioStreams) {
                let attr = vtsAudioAttrOffset + n * vtsAudioAttrSize
                guard attr + vtsAudioAttrSize <= data.count else { break }
                guard (Int(data[attr]) >> 2) & 0x3 == 1,
                      let lang = DiscLanguageCode.parse(data, at: attr + 2, length: 2),
                      let base = audioSubstreamBase(format: Int(data[attr]) >> 5) else { continue }
                var number = n
                if let pgc, pgc + pgcAudioControlOffset + n * 2 + 2 <= data.count {
                    let control = be16(data, pgc + pgcAudioControlOffset + n * 2)
                    guard control & 0x8000 != 0 else { continue }
                    number = (control >> 8) & 0x7F
                }
                claim(base + number, lang)
            }
        }
        if data.count > vtsSubpictureCountOffset {
            for n in 0..<min(Int(data[vtsSubpictureCountOffset]), vtsMaxSubpictureStreams) {
                let attr = vtsSubpictureAttrOffset + n * vtsSubpictureAttrSize
                guard attr + vtsSubpictureAttrSize <= data.count else { break }
                guard Int(data[attr]) & 0x3 == 1,
                      let lang = DiscLanguageCode.parse(data, at: attr + 2, length: 2) else { continue }
                for id in subpictureIDs(data, pgc: pgc, index: n) { claim(id, lang) }
            }
        }
        return languages
    }

    static func parseSubpictureStreamIDs(_ data: [UInt8]) -> [Int]? {
        guard data.count >= 12, Array(data[0..<12]) == vtsMagic, data.count > vtsSubpictureCountOffset else { return nil }
        let pgc = mainPGC(data)?.offset
        var ids = Set<Int>()
        for n in 0..<min(Int(data[vtsSubpictureCountOffset]), vtsMaxSubpictureStreams) {
            for id in subpictureIDs(data, pgc: pgc, index: n) { ids.insert(id) }
        }
        return ids.sorted()
    }

    private static func audioSubstreamBase(format: Int) -> Int? {
        switch format & 0x7 {
        case 0: return 0x80; case 2, 3: return 0x1C0; case 4: return 0xA0; case 6: return 0x88
        default: return nil
        }
    }

    private static func dvdTimeSeconds(_ b: [UInt8], _ i: Int) -> Double {
        func bcd(_ x: UInt8) -> Int { Int(x >> 4) * 10 + Int(x & 0x0F) }
        let h = bcd(b[i]), m = bcd(b[i + 1]), s = bcd(b[i + 2]), f = b[i + 3]
        let fpsCode = (Int(f) & 0xC0) >> 6
        let fps: Double = fpsCode == 1 ? 25.0 : (fpsCode == 3 ? 30000.0 / 1001.0 : 0)
        return Double(h * 3600 + m * 60 + s) + (fps > 0 ? Double(bcd(f & 0x3F)) / fps : 0)
    }
    private static func dvdTimeTicks(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64((dvdTimeSeconds(b, i) * discTickRate).rounded()) }
    private static func be16(_ b: [UInt8], _ i: Int) -> Int { Int(MP4BoxReader.u16(b, at: i)) }
    private static func be32(_ b: [UInt8], _ i: Int) -> Int { Int(MP4BoxReader.u32(b, at: i)) }
}
