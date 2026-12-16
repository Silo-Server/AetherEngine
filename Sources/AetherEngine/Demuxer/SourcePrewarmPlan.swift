import Foundation

/// Decides what trailing bytes a source prewarm must fetch once its head is in hand (#281, #551).
enum SourcePrewarmPlan {
    static let maxTrailingSpanBytes: Int64 = 1024 * 1024
    enum Trailing: Equatable { case none, suffix, range(start: Int64) }

    static func trailing(head: Data, total: Int64) -> Trailing {
        if isMP4Family(head) { return needsTrailingObject(head: head) ? .suffix : .none }
        if isMatroska(head), let start = firstTrailingObject(head: head, headEnd: Int64(head.count)),
           start < total, total - start <= maxTrailingSpanBytes { return .range(start: start) }
        return .none
    }

    static func needsTrailingObject(head: Data) -> Bool {
        guard isMP4Family(head) else { return false }
        var offset = 0
        while offset + 8 <= head.count {
            if MP4BoxReader.fourCC(head, at: offset + 4, printableOnly: true) == "moov" { return false }
            guard let hdr = MP4BoxReader.header(in: head, at: offset),
                  hdr.size > 0, offset < Int.max - Int(clamping: hdr.size) else { return true }
            offset += Int(clamping: hdr.size)
        }
        return true
    }

    private static let idEBMLHeader: UInt64 = 0x1A45_DFA3, idSegment: UInt64 = 0x1853_8067
    private static let idSeekHead: UInt64 = 0x114D_9B74, idSeek: UInt64 = 0x4DBB
    private static let idSeekID: UInt64 = 0x53AB, idSeekPosition: UInt64 = 0x53AC, idCluster: UInt64 = 0x1F43_B675

    static func isMatroska(_ head: Data) -> Bool { head.count >= 4 && readID(head, at: 0)?.value == idEBMLHeader }

    static func firstTrailingObject(head: Data, headEnd: Int64) -> Int64? {
        guard let ebml = readElement(head, at: 0), ebml.id == idEBMLHeader, let ebmlSize = ebml.size else { return nil }
        var offset = ebml.headerLength + Int(clamping: ebmlSize)
        while offset < head.count, let el = readElement(head, at: offset) {
            if el.id == idSegment { return firstTrailingObject(inSegment: head, dataStart: offset + el.headerLength, headEnd: headEnd) }
            guard let size = el.size else { return nil }
            offset += el.headerLength + Int(clamping: size)
        }
        return nil
    }

    private static func firstTrailingObject(inSegment head: Data, dataStart: Int, headEnd: Int64) -> Int64? {
        var offset = dataStart, earliest: Int64?
        while offset < head.count, let el = readElement(head, at: offset) {
            if el.id == idSeekHead {
                guard let size = el.size else { return earliest }
                let start = offset + el.headerLength, end = min(head.count, start + Int(clamping: size))
                for pos in seekPositions(head, from: start, to: end) {
                    let (abs, ov) = Int64(dataStart).addingReportingOverflow(pos)
                    if !ov, abs >= headEnd { earliest = min(earliest ?? abs, abs) }
                }
            }
            guard let size = el.size else { return earliest }
            let next = offset + el.headerLength + Int(clamping: size)
            guard next > offset else { return earliest }
            offset = next
        }
        return earliest
    }

    private static func seekPositions(_ head: Data, from: Int, to end: Int) -> [Int64] {
        var positions: [Int64] = [], offset = from
        while offset < end, let entry = readElement(head, at: offset) {
            guard let entrySize = entry.size else { return positions }
            let entryEnd = min(end, offset + entry.headerLength + Int(clamping: entrySize))
            if entry.id == idSeek {
                var seekID: UInt64?, position: Int64?, inner = offset + entry.headerLength
                while inner < entryEnd, let field = readElement(head, at: inner) {
                    guard let size = field.size else { break }
                    let vs = inner + field.headerLength, len = min(entryEnd, vs + Int(clamping: size)) - vs
                    if len > 0, len <= 8 {
                        let v = MP4BoxReader.uInt(head, at: vs, count: len)
                        if field.id == idSeekID { seekID = v } else if field.id == idSeekPosition { position = Int64(clamping: v) }
                    }
                    inner = vs + Int(clamping: size)
                }
                if let position, position >= 0, seekID != idCluster { positions.append(position) }
            }
            offset = entryEnd > offset ? entryEnd : end
        }
        return positions
    }

    private struct Element { let id: UInt64, size: UInt64?, headerLength: Int }

    private static func readElement(_ data: Data, at offset: Int) -> Element? {
        guard let id = readID(data, at: offset), let size = readSize(data, at: offset + id.length) else { return nil }
        return Element(id: id.value, size: size.value, headerLength: id.length + size.length)
    }

    private static func readID(_ data: Data, at offset: Int) -> (value: UInt64, length: Int)? {
        guard offset >= 0, offset < data.count else { return nil }
        let first = data[data.startIndex + offset]
        guard first != 0, let idx = (0..<4).first(where: { first & (0x80 >> UInt8($0)) != 0 }) else { return nil }
        let len = idx + 1; guard offset + len <= data.count else { return nil }
        return (MP4BoxReader.uInt(data, at: offset, count: len), len)
    }

    private static func readSize(_ data: Data, at offset: Int) -> (value: UInt64?, length: Int)? {
        guard offset >= 0, offset < data.count else { return nil }
        let base = data.startIndex + offset, first = data[base]
        guard first != 0, let idx = (0..<8).first(where: { first & (0x80 >> UInt8($0)) != 0 }) else { return nil }
        let len = idx + 1; guard offset + len <= data.count else { return nil }
        var v = UInt64(first & (0xFF >> UInt8(len)))
        for i in 1..<len { v = (v << 8) | UInt64(data[base + i]) }
        return (v == (UInt64(1) << (7 * UInt64(len))) - 1 ? nil : v, len)
    }

    private static func isMP4Family(_ head: Data) -> Bool {
        guard head.count >= 8, let t = MP4BoxReader.fourCC(head, at: 4, printableOnly: true) else { return false }
        return ["ftyp", "moov", "mdat", "free", "skip", "wide", "pnot"].contains(t)
    }
}
