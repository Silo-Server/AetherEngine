import Foundation

struct MPLSPlaylist: Equatable {
    let clipIDs: [String], durationTicks: UInt64
    var inTimes: [UInt64] = [], outTimes: [UInt64] = [], stcIDs: [Int] = [], cumulativeBefore: [UInt64] = []
    var chapterStartTicks: [UInt64] = [], streamLanguages: [Int: String] = [:], fileName: String? = nil
    var connectionConditions: [Int] = [], streams: [MPLSStream] = []
}

struct MPLSStream: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case video, audio, presentationGraphics, interactiveGraphics }
    let kind: Kind, pid: Int, codingType: Int, language: String?
}

enum MPLSParser {
    static let maxPlayItems = 999

    static func parse(_ data: [UInt8]) -> MPLSPlaylist? {
        guard data.count >= 16, Array(data[0..<4]) == Array("MPLS".utf8) else { return nil }
        let plStart = Int(MP4BoxReader.u32(data, at: 8))
        guard plStart + 10 <= data.count else { return nil }
        let count = Int(MP4BoxReader.u16(data, at: plStart + 6))
        guard count <= maxPlayItems else { return nil }
        var pos = plStart + 10, clips: [String] = [], ticks: UInt64 = 0
        var inTimes: [UInt64] = [], outTimes: [UInt64] = [], stcIDs: [Int] = [], cumBefore: [UInt64] = []
        var langs: [Int: String] = [:], conns: [Int] = [], streams: [MPLSStream] = [], pids = Set<Int>()
        for _ in 0..<count {
            guard pos + 2 <= data.count else { return nil }
            let itemLen = Int(MP4BoxReader.u16(data, at: pos)), body = pos + 2
            guard body + 22 <= data.count, body + itemLen <= data.count else { return nil }
            let inT = UInt64(MP4BoxReader.u32(data, at: body + 12)), outT = UInt64(MP4BoxReader.u32(data, at: body + 16))
            clips.append(String(decoding: data[body..<(body + 5)], as: UTF8.self))
            inTimes.append(inT); outTimes.append(outT); stcIDs.append(Int(data[body + 11]))
            conns.append(Int(data[body + 10] & 0x0F)); cumBefore.append(ticks)
            if outT >= inT { ticks += (outT - inT) }
            for e in parseSTN(data, body: body, itemLen: itemLen) {
                if langs[e.pid] == nil, let l = e.language { langs[e.pid] = l }
                if pids.insert(e.pid).inserted { streams.append(e) }
            }
            pos = body + itemLen
        }
        guard !clips.isEmpty else { return nil }
        return MPLSPlaylist(clipIDs: clips, durationTicks: ticks, inTimes: inTimes, outTimes: outTimes, stcIDs: stcIDs,
                            cumulativeBefore: cumBefore,
                            chapterStartTicks: parseChapterStarts(data, inTimes: inTimes, cumulativeBefore: cumBefore),
                            streamLanguages: langs, connectionConditions: conns, streams: streams)
    }

    private static func parseChapterStarts(_ data: [UInt8], inTimes: [UInt64], cumulativeBefore: [UInt64]) -> [UInt64] {
        guard data.count >= 16 else { return [] }
        let plmStart = Int(MP4BoxReader.u32(data, at: 12))
        guard plmStart > 0, plmStart + 6 <= data.count else { return [] }
        let markCount = Int(MP4BoxReader.u16(data, at: plmStart + 4))
        var entry = plmStart + 6, starts: [UInt64] = [], seen = Set<UInt64>()
        for _ in 0..<markCount {
            guard entry + 14 <= data.count else { break }
            let type = data[entry + 1], ref = Int(MP4BoxReader.u16(data, at: entry + 2)), ts = UInt64(MP4BoxReader.u32(data, at: entry + 4))
            entry += 14
            if type == 1, ref < inTimes.count { starts.append(cumulativeBefore[ref] + (ts >= inTimes[ref] ? ts - inTimes[ref] : 0)) }
        }
        return starts.sorted().filter { seen.insert($0).inserted }
    }

    private static func parseSTN(_ data: [UInt8], body: Int, itemLen: Int) -> [MPLSStream] {
        let itemEnd = body + itemLen
        guard itemEnd <= data.count, body + 11 <= data.count else { return [] }
        var pos = body + 32
        if (data[body + 10] >> 4) & 1 == 1 { guard pos < itemEnd else { return [] }; pos += 2 + (max(1, Int(data[pos])) - 1) * 10 }
        guard pos >= 0, pos + 16 <= itemEnd else { return [] }
        let kinds = Array(repeating: MPLSStream.Kind.video, count: Int(data[pos + 4]))
            + Array(repeating: .audio, count: Int(data[pos + 5]))
            + Array(repeating: .presentationGraphics, count: Int(data[pos + 6]) + Int(data[pos + 10]))
            + Array(repeating: .interactiveGraphics, count: Int(data[pos + 7]))
        pos += 16
        var streams: [MPLSStream] = []
        for kind in kinds {
            guard pos >= 0, pos < itemEnd else { break }
            let entryLen = Int(data[pos]), entry = pos + 1, attrPos = entry + entryLen
            guard attrPos < itemEnd else { break }
            let attrLen = Int(data[attrPos]), attr = attrPos + 1, next = attr + attrLen
            guard next <= itemEnd else { break }
            pos = next
            var pid: Int?
            if entryLen >= 1 {
                switch data[entry] {
                case 1 where entryLen >= 3: pid = Int(MP4BoxReader.u16(data, at: entry + 1))
                case 2 where entryLen >= 5, 4 where entryLen >= 5: pid = Int(MP4BoxReader.u16(data, at: entry + 3))
                case 3 where entryLen >= 4: pid = Int(MP4BoxReader.u16(data, at: entry + 2))
                default: break
                }
            }
            guard let pid else { continue }
            let coding = attrLen >= 1 ? Int(data[attr]) : 0
            var langOff: Int?
            if attrLen >= 1 {
                switch data[attr] {
                case 0x03, 0x04, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0xA1, 0xA2, 0x92: langOff = 2
                case 0x90, 0x91: langOff = 1
                default: break
                }
            }
            let lang = langOff.flatMap { attr + $0 + 3 <= next ? DiscLanguageCode.parse(data, at: attr + $0, length: 3) : nil }
            streams.append(MPLSStream(kind: kind, pid: pid, codingType: coding, language: lang))
        }
        return streams
    }
}
