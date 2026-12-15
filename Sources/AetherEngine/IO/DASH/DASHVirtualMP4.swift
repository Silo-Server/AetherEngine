import Foundation

/// Lays selected on-demand DASH representations out as one fragmented MP4 (`ftyp | moov | sidx... | interleaved subsegments`, #859).
struct DASHVirtualLayout: Sendable {
    struct Piece: Equatable, Sendable { var virtualOffset: Int64, source: Int, sourceOffset: Int64, size: Int64, startSeconds: Double }
    struct Source: Sendable { var initialization: [UInt8], index: [UInt8], indexOffset: Int64, language: String?; var isVideo = false }

    let header: [UInt8], pieces: [Piece], totalSize: Int64, trackIDMaps: [[UInt32: UInt32]]
    var randomAccessStartsSeconds: [Double] = [], interleaveLeadSeconds: Double = 0, videoSubsegmentSeconds: Double = 0

    static func build(sources: [Source], durationSeconds: Double?) throws -> DASHVirtualLayout {
        guard !sources.isEmpty else { throw DASHSourceError.noPlayableRepresentation("nothing selected") }
        let inits = try sources.map { try MP4Init(bytes: $0.initialization) }
        let indexes = try sources.map { try SegmentIndex(bytes: $0.index, fileOffset: $0.indexOffset) }

        var maps: [[UInt32: UInt32]] = [], nextID: UInt32 = 1
        for initSeg in inits {
            var map: [UInt32: UInt32] = [:]
            for trak in initSeg.traks { map[trak.trackID] = nextID; nextID += 1 }
            maps.append(map)
        }
        let movieTimescale = inits[0].movieTimescale
        var traks: [UInt8] = [], trexes: [UInt8] = []
        for (s, initSeg) in inits.enumerated() {
            for trak in initSeg.traks {
                let newID = maps[s][trak.trackID]!
                traks += trak.rewritten(trackID: newID, fromMovieTimescale: initSeg.movieTimescale,
                                        toMovieTimescale: movieTimescale, language: sources[s].language)
                trexes += initSeg.trex[trak.trackID].map { MP4BoxReader.rewritingUInt32($0, at: 12, to: newID) }
                    ?? MP4BoxReader.fullBox("trex", version: 0, flags: 0,
                                            payload: MP4BoxReader.be32(newID) + MP4BoxReader.be32(1) + [UInt8](repeating: 0, count: 12))
            }
        }
        let fragDur = UInt64(exactly: max(0, (durationSeconds ?? indexes.map(\.endSeconds).max() ?? 0) * Double(movieTimescale)).rounded()) ?? 0
        let mehd = MP4BoxReader.fullBox("mehd", version: 1, flags: 0, payload: MP4BoxReader.be64(fragDur))
        let mvhd = MP4BoxReader.rewritingUInt32(inits[0].mvhd, at: inits[0].mvhd.count - 4, to: nextID)
        let moov = MP4BoxReader.box("moov", mvhd + MP4BoxReader.box("mvex", mehd + trexes) + traks)
        let ftyp = inits.lazy.compactMap(\.ftyp).first
            ?? MP4BoxReader.box("ftyp", Array("iso6".utf8) + MP4BoxReader.be32(0) + Array("iso6dashisom".utf8))

        var order: [(seconds: Double, source: Int, ref: Int)] = []
        for (s, idx) in indexes.enumerated() {
            if idx.references.count > Int(UInt16.max) { throw DASHSourceError.tooManySubsegments(idx.references.count) }
            for (r, ref) in idx.references.enumerated() { order.append((ref.startSeconds, s, r)) }
        }
        order.sort { ($0.seconds, $0.source, $0.ref) < ($1.seconds, $1.source, $1.ref) }
        let firstSource = order[0].source
        let sidxSizes = indexes.map { Int64(40 + 12 * $0.references.count) }
        let sidxOrder = indexes.indices.filter { $0 != firstSource } + [firstSource]
        var cursor = Int64(ftyp.count + moov.count) + sidxSizes.reduce(0, +)

        var pieces: [Piece] = []; pieces.reserveCapacity(order.count)
        var pieceOf = [[Int]](repeating: [], count: indexes.count)
        for e in order {
            let ref = indexes[e.source].references[e.ref]
            pieceOf[e.source].append(pieces.count)
            pieces.append(.init(virtualOffset: cursor, source: e.source, sourceOffset: ref.offset, size: ref.size, startSeconds: ref.startSeconds))
            cursor += ref.size
        }
        let total = cursor

        var sidxBytes: [UInt8] = [], sidxEnd = Int64(ftyp.count + moov.count)
        for s in sidxOrder {
            sidxEnd += sidxSizes[s]
            let idx = indexes[s], own = pieceOf[s]
            let refID = maps[s][idx.referenceID] ?? maps[s].values.min() ?? 1
            var payload = MP4BoxReader.be32(refID)
            payload += MP4BoxReader.be32(idx.timescale)
            payload += MP4BoxReader.be64(idx.earliestPresentationTime)
            payload += MP4BoxReader.be64(UInt64(pieces[own[0]].virtualOffset - sidxEnd))
            payload += [0, 0]
            payload += MP4BoxReader.be16(UInt16(own.count))
            for (k, p) in own.enumerated() {
                let span = (k + 1 < own.count ? pieces[own[k + 1]].virtualOffset : total) - pieces[p].virtualOffset
                guard span < 0x8000_0000 else { throw DASHSourceError.malformedIndex("a subsegment span exceeds 2 GiB") }
                payload += MP4BoxReader.be32(UInt32(span))
                payload += MP4BoxReader.be32(idx.references[k].duration)
                payload += MP4BoxReader.be32(0x9000_0000)
            }
            let box = MP4BoxReader.fullBox("sidx", version: 1, flags: 0, payload: payload)
            assert(Int64(box.count) == sidxSizes[s])
            sidxBytes += box
        }

        let video = sources.firstIndex(where: \.isVideo)
        return DASHVirtualLayout(
            header: ftyp + moov + sidxBytes, pieces: pieces, totalSize: total, trackIDMaps: maps,
            randomAccessStartsSeconds: video.map { randomAccessStarts(indexes[$0]) } ?? [],
            interleaveLeadSeconds: indexes.indices.filter { $0 != video }
                .flatMap { s in indexes[s].references.map { Double($0.duration) / Double(indexes[s].timescale) } }.max() ?? 0,
            videoSubsegmentSeconds: video.map { v in indexes[v].references.map { Double($0.duration) / Double(indexes[v].timescale) }.max() ?? 0 } ?? 0)
    }

    static func randomAccessStarts(_ index: SegmentIndex) -> [Double] {
        var times: [Double] = []; times.reserveCapacity(index.references.count)
        for ref in index.references {
            guard let sap = ref.sapSeconds, times.last.map({ sap > $0 }) ?? true else { return [] }
            times.append(sap)
        }
        return times.first.map { first in times.map { $0 - first } } ?? []
    }

    func pieceIndex(containing offset: Int64) -> Int? {
        guard offset >= Int64(header.count), offset < totalSize else { return nil }
        var lo = 0, hi = pieces.count - 1
        while lo < hi { let mid = (lo + hi + 1) / 2; if pieces[mid].virtualOffset <= offset { lo = mid } else { hi = mid - 1 } }
        return lo
    }
}

// MARK: - MP4Box Facade (delegated to shared MP4BoxReader)

enum MP4Box {
    typealias Header = MP4BoxReader.Box
    static func children(_ bytes: [UInt8], in range: Range<Int>) throws -> [Header] {
        do { return try MP4BoxReader.strictChildren(in: bytes, range: range) }
        catch let err as MP4BoxReader.ParseError { throw DASHSourceError.malformedInitialization(err.summary) }
    }
    static func first(_ type: String, in bytes: [UInt8], range: Range<Int>) throws -> Header? { try children(bytes, in: range).first { $0.type == type } }
    static func fourCC(_ b: [UInt8], _ p: Int) -> String { MP4BoxReader.fourCC(b, at: p) ?? "" }
    static func u16(_ b: [UInt8], _ p: Int) -> UInt16 { MP4BoxReader.u16(b, at: p) }
    static func u32(_ b: [UInt8], _ p: Int) -> UInt32 { MP4BoxReader.u32(b, at: p) }
    static func u64(_ b: [UInt8], _ p: Int) -> UInt64 { MP4BoxReader.u64(b, at: p) }
    static func be16(_ v: UInt16) -> [UInt8] { MP4BoxReader.be16(v) }
    static func be32(_ v: UInt32) -> [UInt8] { MP4BoxReader.be32(v) }
    static func be64(_ v: UInt64) -> [UInt8] { MP4BoxReader.be64(v) }
    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { MP4BoxReader.box(type, payload) }
    static func fullBox(_ type: String, version: UInt8, flags: UInt32, payload: [UInt8]) -> [UInt8] { MP4BoxReader.fullBox(type, version: version, flags: flags, payload: payload) }
    static func rewritingUInt32(_ bytes: [UInt8], at p: Int, to value: UInt32) -> [UInt8] { MP4BoxReader.rewritingUInt32(bytes, at: p, to: value) }
}

// MARK: - Init Segment, Segment Index & Fragment Patcher

struct MP4Init {
    struct Trak {
        var bytes: [UInt8], trackID: UInt32

        func rewritten(trackID newID: UInt32, fromMovieTimescale from: UInt32, toMovieTimescale to: UInt32, language: String?) -> [UInt8] {
            var b = bytes
            guard let children = try? MP4Box.children(b, in: 8..<b.count) else { return b }
            if let tkhd = children.first(where: { $0.type == "tkhd" }), tkhd.bodyStart < tkhd.end {
                let idAt = tkhd.bodyStart + 4 + (b[tkhd.bodyStart] == 1 ? 16 : 8)
                if idAt + 4 <= tkhd.end { b.replaceSubrange(idAt..<(idAt + 4), with: MP4BoxReader.be32(newID)) }
            }
            if from != to, from > 0, let edts = children.first(where: { $0.type == "edts" }),
               let elst = try? MP4Box.first("elst", in: b, range: edts.bodyStart..<edts.end), elst.bodyStart + 8 <= elst.end {
                let v = b[elst.bodyStart], count = Int(MP4BoxReader.u32(b, at: elst.bodyStart + 4)), stride = v == 1 ? 20 : 12
                var p = elst.bodyStart + 8
                for _ in 0..<count where p + stride <= elst.end {
                    if v == 1 {
                        let d = MP4BoxReader.u64(b, at: p).multipliedReportingOverflow(by: UInt64(to)).partialValue / UInt64(from)
                        b.replaceSubrange(p..<(p + 8), with: MP4BoxReader.be64(d))
                    } else {
                        let d = UInt64(MP4BoxReader.u32(b, at: p)) * UInt64(to) / UInt64(from)
                        b.replaceSubrange(p..<(p + 4), with: MP4BoxReader.be32(UInt32(min(d, UInt64(UInt32.max)))))
                    }
                    p += stride
                }
            }
            if let packed = language.flatMap(MP4Init.packedLanguage), let mdia = children.first(where: { $0.type == "mdia" }),
               let mdhd = try? MP4Box.first("mdhd", in: b, range: mdia.bodyStart..<mdia.end), mdhd.bodyStart < mdhd.end {
                let at = mdhd.bodyStart + 4 + (b[mdhd.bodyStart] == 1 ? 28 : 16)
                if at + 2 <= mdhd.end, MP4BoxReader.u16(b, at: at) & 0x7FFF == MP4Init.undetermined {
                    b.replaceSubrange(at..<(at + 2), with: MP4BoxReader.be16(packed))
                }
            }
            return b
        }
    }

    var ftyp: [UInt8]?, mvhd: [UInt8], movieTimescale: UInt32, traks: [Trak], trex: [UInt32: [UInt8]]
    static let encryptedSampleEntries: Set<String> = ["encv", "enca", "enct", "encs"]
    static let undetermined: UInt16 = 0x55C4

    init(bytes b: [UInt8]) throws {
        let top = try MP4Box.children(b, in: 0..<b.count)
        ftyp = top.first { $0.type == "ftyp" }.map { Array(b[$0.start..<$0.end]) }
        guard let moov = top.first(where: { $0.type == "moov" }) else { throw DASHSourceError.malformedInitialization("no moov") }
        let inMoov = try MP4Box.children(b, in: moov.bodyStart..<moov.end)
        if inMoov.contains(where: { $0.type == "pssh" }) { throw DASHSourceError.noPlayableRepresentation("a representation is encrypted (pssh)") }
        guard let mvhdBox = inMoov.first(where: { $0.type == "mvhd" }) else { throw DASHSourceError.malformedInitialization("no mvhd") }
        mvhd = Array(b[mvhdBox.start..<mvhdBox.end])
        guard mvhdBox.bodyStart < mvhdBox.end else { throw DASHSourceError.malformedInitialization("short mvhd") }
        let tsAt = mvhdBox.bodyStart + 4 + (b[mvhdBox.bodyStart] == 1 ? 16 : 8)
        guard tsAt + 4 <= mvhdBox.end, mvhd.count >= 32 else { throw DASHSourceError.malformedInitialization("short mvhd") }
        movieTimescale = MP4BoxReader.u32(b, at: tsAt)

        traks = []
        for trakBox in inMoov where trakBox.type == "trak" {
            let inTrak = try MP4Box.children(b, in: trakBox.bodyStart..<trakBox.end)
            guard let tkhd = inTrak.first(where: { $0.type == "tkhd" }) else { throw DASHSourceError.malformedInitialization("trak without tkhd") }
            guard tkhd.bodyStart < tkhd.end else { throw DASHSourceError.malformedInitialization("short tkhd") }
            let idAt = tkhd.bodyStart + 4 + (b[tkhd.bodyStart] == 1 ? 16 : 8)
            guard idAt + 4 <= tkhd.end else { throw DASHSourceError.malformedInitialization("short tkhd") }
            if let entry = try Self.firstSampleEntry(b, trak: inTrak), Self.encryptedSampleEntries.contains(entry) {
                throw DASHSourceError.noPlayableRepresentation("a representation is encrypted (\(entry))")
            }
            traks.append(Trak(bytes: Array(b[trakBox.start..<trakBox.end]), trackID: MP4BoxReader.u32(b, at: idAt)))
        }
        guard !traks.isEmpty else { throw DASHSourceError.malformedInitialization("no trak") }
        trex = [:]
        if let mvex = inMoov.first(where: { $0.type == "mvex" }) {
            for box in try MP4Box.children(b, in: mvex.bodyStart..<mvex.end) where box.type == "trex" && box.end - box.start >= 32 {
                trex[MP4BoxReader.u32(b, at: box.bodyStart + 4)] = Array(b[box.start..<box.end])
            }
        }
    }

    private static func firstSampleEntry(_ b: [UInt8], trak: [MP4Box.Header]) throws -> String? {
        guard let mdia = trak.first(where: { $0.type == "mdia" }),
              let minf = try MP4Box.first("minf", in: b, range: mdia.bodyStart..<mdia.end),
              let stbl = try MP4Box.first("stbl", in: b, range: minf.bodyStart..<minf.end),
              let stsd = try MP4Box.first("stsd", in: b, range: stbl.bodyStart..<stbl.end),
              stsd.bodyStart + 16 <= stsd.end else { return nil }
        return MP4BoxReader.fourCC(b, at: stsd.bodyStart + 12)
    }

    static func packedLanguage(_ tag: String) -> UInt16? {
        let primary = tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { $0.lowercased() } ?? ""
        let code = primary.count == 3 ? primary : Locale.Language(identifier: primary).languageCode?.identifier(.alpha3)
        guard let code, code.count == 3, code != "und" else { return nil }
        var packed: UInt16 = 0
        for s in code.unicodeScalars { guard s.value >= 0x61, s.value <= 0x7A else { return nil }; packed = (packed << 5) | UInt16(s.value - 0x60) }
        return packed
    }
}

struct SegmentIndex {
    struct Reference { var offset: Int64, size: Int64, duration: UInt32, startSeconds: Double, sapSeconds: Double? = nil }
    var referenceID: UInt32, timescale: UInt32, earliestPresentationTime: UInt64, references: [Reference], endSeconds: Double

    init(bytes b: [UInt8], fileOffset: Int64) throws {
        guard let sidx = MP4BoxReader.firstChild("sidx", in: b, allowLargeSize: false) else {
            throw DASHSourceError.malformedIndex("indexRange holds no sidx")
        }
        var p = sidx.bodyStart
        func need(_ n: Int) throws { if p + n > sidx.end { throw DASHSourceError.malformedIndex("short sidx") } }
        try need(12)
        let version = b[p]; p += 4
        referenceID = MP4BoxReader.u32(b, at: p); timescale = MP4BoxReader.u32(b, at: p + 4); p += 8
        guard timescale > 0 else { throw DASHSourceError.malformedIndex("sidx timescale 0") }
        let firstOffset: UInt64
        if version == 0 {
            try need(8); earliestPresentationTime = UInt64(MP4BoxReader.u32(b, at: p)); firstOffset = UInt64(MP4BoxReader.u32(b, at: p + 4)); p += 8
        } else {
            try need(16); earliestPresentationTime = MP4BoxReader.u64(b, at: p); firstOffset = MP4BoxReader.u64(b, at: p + 8); p += 16
        }
        try need(4); let count = Int(MP4BoxReader.u16(b, at: p + 2)); p += 4
        guard count > 0 else { throw DASHSourceError.malformedIndex("sidx has no references") }
        try need(12 * count)
        guard firstOffset < UInt64(Int64.max / 2) else { throw DASHSourceError.malformedIndex("sidx first_offset out of range") }
        let (anchor, anchorOv) = fileOffset.addingReportingOverflow(Int64(sidx.end) + Int64(firstOffset))
        guard !anchorOv else { throw DASHSourceError.malformedIndex("sidx offsets out of range") }
        var offset = anchor, time = earliestPresentationTime, refs: [Reference] = []
        refs.reserveCapacity(count)
        for _ in 0..<count {
            let sizeWord = MP4BoxReader.u32(b, at: p)
            if sizeWord & 0x8000_0000 != 0 { throw DASHSourceError.malformedIndex("hierarchical sidx (reference_type 1) is not supported") }
            let duration = MP4BoxReader.u32(b, at: p + 4), sapWord = MP4BoxReader.u32(b, at: p + 8)
            let sapType = (sapWord >> 28) & 0x7
            let (sapTime, sapOv) = time.addingReportingOverflow(UInt64(sapWord & 0x0FFF_FFFF))
            let (nextTime, timeOv) = time.addingReportingOverflow(UInt64(duration))
            guard !sapOv, !timeOv else { throw DASHSourceError.malformedIndex("sidx times out of range") }
            refs.append(Reference(offset: offset, size: Int64(sizeWord), duration: duration, startSeconds: Double(time) / Double(timescale),
                                  sapSeconds: (sapWord & 0x8000_0000 != 0) && (sapType == 1 || sapType == 2) ? Double(sapTime) / Double(timescale) : nil))
            let (nextOffset, offOv) = offset.addingReportingOverflow(Int64(sizeWord))
            guard !offOv else { throw DASHSourceError.malformedIndex("sidx offsets out of range") }
            offset = nextOffset; time = nextTime; p += 12
        }
        references = refs; endSeconds = Double(time) / Double(timescale)
    }
}

enum DASHFragmentPatcher {
    struct Patch: Equatable { var offset: Int64, bytes: [UInt8] }
    static let retypedTopLevelBoxes: Set<String> = ["styp", "sidx", "ssix", "emsg", "prft"]

    static func moofPatches(_ moof: [UInt8], idMap: [UInt32: UInt32], sourceToVirtualDelta: Int64) -> [Patch] {
        var patches: [Patch] = []
        guard let boxes = try? MP4Box.children(moof, in: 8..<moof.count) else { return [] }
        for traf in boxes where traf.type == "traf" {
            guard let tfhd = try? MP4Box.first("tfhd", in: moof, range: traf.bodyStart..<traf.end), tfhd.bodyStart + 8 <= tfhd.end else { continue }
            let flags = MP4BoxReader.u32(moof, at: tfhd.bodyStart) & 0x00FF_FFFF, idAt = tfhd.bodyStart + 4
            if let newID = idMap[MP4BoxReader.u32(moof, at: idAt)] { patches.append(Patch(offset: Int64(idAt), bytes: MP4BoxReader.be32(newID))) }
            if flags & 0x01 != 0, idAt + 12 <= tfhd.end {
                let (moved, ov) = Int64(bitPattern: MP4BoxReader.u64(moof, at: idAt + 4)).addingReportingOverflow(sourceToVirtualDelta)
                if !ov { patches.append(Patch(offset: Int64(idAt + 4), bytes: MP4BoxReader.be64(UInt64(bitPattern: moved)))) }
            }
        }
        return patches
    }
}
