import Foundation

/// Recognizes DVD-Video and Blu-ray images/folders and adapts the selected title to a seekable `IOReader`.
enum DiscReader {
    static func clearCache() { DiscRecognitionCache.clear() }

    static func looksLikeISO9660(_ reader: IOReader) -> Bool {
        guard reader.seek(offset: 0x8001, whence: SEEK_SET) >= 0 else { return false }
        var buf = [UInt8](repeating: 0, count: 5)
        return buf.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: 5) } == 5 && buf == Array("CD001".utf8)
    }

    static func looksLikeUDF(_ reader: IOReader) -> Bool {
        guard reader.seek(offset: 256 * 2048, whence: SEEK_SET) >= 0 else { return false }
        var buf = [UInt8](repeating: 0, count: 2)
        return buf.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: 2) } == 2 && (Int(buf[0]) | (Int(buf[1]) << 8)) == 2
    }

    static func wrapBluRay(_ reader: IOReader, selectTitleID: Int? = nil, selectPlaylist: String? = nil,
                           cacheKey: String? = nil, udfAnchorChecked: Bool = false) throws -> DiscInfo? {
        guard udfAnchorChecked || looksLikeUDF(reader) else { return nil }
        EngineLog.emitLazy("[disc] UDF anchor present; attempting Blu-ray BDMV", category: .demux)
        let udf: UDFReader
        do { udf = try UDFReader(reader: reader) }
        catch DiscError.notUDF { EngineLog.emitLazy("[disc] UDF anchor present but volume structure not UDF", category: .demux); return nil }
        let root = (try? udf.list(path: [])) ?? []
        guard root.contains(where: { $0.isDir && $0.name == "BDMV" }) else {
            EngineLog.emitLazy("[disc] no BDMV directory in UDF root (entries: \(root.isEmpty ? "<none>" : root.map(\.name).joined(separator: ", "))); not a Blu-ray", category: .demux)
            return nil
        }
        let playlistDir = (try? udf.list(path: ["BDMV", "PLAYLIST"])) ?? []
        let parsed = scanPlaylists(playlistDir, extents: { (try? udf.extents(of: $0)) ?? [] }, read: { readAll(reader, $0) })
        let streamIndex = Dictionary(((try? udf.list(path: ["BDMV", "STREAM"])) ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let clipInfoDir = (try? udf.list(path: ["BDMV", "CLIPINF"])) ?? []
        var extentsByClip: [String: [(offset: Int64, length: Int64)]?] = [:]
        func extentsOfClip(_ clip: String) -> [(offset: Int64, length: Int64)]? {
            if let known = extentsByClip[clip] { return known }
            let found = streamIndex["\(clip).m2ts"].flatMap { try? udf.extents(of: $0) }
            extentsByClip[clip] = .some(found); return found
        }
        return buildBluRayDiscInfo(
            parsed: parsed, playlistCount: playlistDir.count, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist, logTag: "Blu-ray", extraLog: "",
            readCLPI: { clip in
                guard let e = clipInfoDir.first(where: { $0.name.caseInsensitiveCompare("\(clip).clpi") == .orderedSame }),
                      let exts = try? udf.extents(of: e), !exts.isEmpty else { return nil }
                return readAll(reader, exts)
            },
            piecesOfClip: extentsOfClip, length: \.length, trim: { ($0.offset + $1, $2) },
            makeReader: { ConcatIOReader(base: reader, extents: $0) },
            onBuilt: { published, selectedIndex, pieces, timeline, seekTable in
                storeRecognition(cacheKey: cacheKey, selectTitleID: selectPlaylist == nil ? selectTitleID : selectedIndex,
                                 formatHint: "mpegts", titles: published, selectedIndex: selectedIndex,
                                 extents: pieces, clipTimeline: timeline, seekTable: seekTable)
            })
    }

    static func buildBluRayDiscInfo<Piece>(
        parsed: [MPLSPlaylist], playlistCount: Int, selectTitleID: Int?, selectPlaylist: String?, logTag: String, extraLog: String,
        readCLPI: @escaping (String) -> [UInt8]?, piecesOfClip: (String) -> [Piece]?, length: (Piece) -> Int64,
        trim: (Piece, Int64, Int64) -> Piece, makeReader: ([Piece]) -> IOReader,
        onBuilt: (([DiscTitle], Int, [Piece], [ClipSpan], DiscSeekTable?) -> Void)? = nil
    ) -> DiscInfo? {
        let titles = BDTitleSelector.enumerateTitles(parsed)
        guard !titles.isEmpty else {
            EngineLog.emitLazy("[disc] \(logTag): no parseable .mpls (\(playlistCount) PLAYLIST entries, \(parsed.count) parsed)", category: .demux); return nil
        }
        let selectedIndex = selectedTitleIndex(titles, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist), selected = titles[selectedIndex]
        let entriesOf = clipEntryPoints(readCLPI: readCLPI)
        let plan = PlayItemRanges.plan(selected, entriesOf: entriesOf, clipLength: { clip in
            piecesOfClip(clip).map { $0.reduce(Int64(0)) { $0 + max(0, length($1)) } }.flatMap { $0 > 0 ? $0 : nil }
        })
        let assembled = assembleBluRayTitle(clipIDs: selected.bdClipIDs ?? [], subtractTicks: plan.subtractTicks,
                                            cumulativeBeforeTicks: plan.cumulativeBeforeTicks, cuts: plan.cuts,
                                            piecesOfClip: piecesOfClip, length: length, trim: trim)
        guard !assembled.pieces.isEmpty else {
            EngineLog.emitLazy("[disc] \(logTag): title \(selectedIndex) clips=\(selected.bdClipIDs ?? []) resolved no m2ts stream", category: .demux); return nil
        }
        var clipTimeline = assembled.clipTimeline
        if clipTimeline.count < 2 || !clipTimeline.contains(where: { $0.predictedShiftSec != 0 }) { clipTimeline = [] }
        let totalBytes = assembled.pieces.reduce(Int64(0)) { $0 + max(0, length($1)) }
        EngineLog.emitLazy("[disc] \(logTag) recognized: \(titles.count) title(s), selected \(selectedIndex) playlist=\(selected.bdPlaylist ?? "-") clips=\(selected.bdClipIDs ?? []) pieces=\(assembled.pieces.count) bytes=\(totalBytes) clipSpans=\(clipTimeline.count) cutItems=\(plan.cutCount) stnLanguages=\(selected.streamLanguages.count)\(extraLog)", category: .demux)
        let seekTable = buildSeekTable(title: selected, plan: plan, resolved: assembled.resolved, entriesOf: entriesOf)
        var published = titles; published[selectedIndex] = plan.retimed(selected)
        onBuilt?(published, selectedIndex, assembled.pieces, clipTimeline, seekTable)
        return DiscInfo(reader: makeReader(assembled.pieces), formatHint: "mpegts", titles: published,
                        selectedTitleIndex: selectedIndex, clipTimeline: clipTimeline, seekTable: seekTable)
    }

    static func selectedTitleIndex(_ titles: [DiscTitle], selectTitleID: Int?, selectPlaylist: String?) -> Int {
        if let selectPlaylist {
            if let hit = DiscPlaylistName.index(of: selectPlaylist, in: titles) { return hit }
            EngineLog.emitLazy("[disc] playlist \(selectPlaylist) is not a title of this disc (\(titles.compactMap(\.bdPlaylist))); opening main title", category: .demux)
            return 0
        }
        return selectTitleID.flatMap { titles.indices.contains($0) ? $0 : nil } ?? 0
    }

    // MARK: - Recognition Bounds (audit NET-103)

    static let maxPlaylistFiles = 4_000, maxPlaylistItems = 500_000, maxTitleExtents = 65_536, parallelPlaylistBatchSize = 8
    static let maxPlaylistBytes: Int64 = 32 * 1024 * 1024, maxSmallFileBytes: Int64 = 8 * 1024 * 1024
    private static let maxConsecutiveShortReads = 16

    static func scanPlaylists(_ entries: [UDFEntry], extents: (UDFEntry) -> [(offset: Int64, length: Int64)],
                              read: ([(offset: Int64, length: Int64)]) -> [UInt8]) -> [MPLSPlaylist] {
        scanPlaylists(entries, name: \.name, extents: extents, batchSize: 1) { $0.map { read($0.exts) } }
    }

    static func scanPlaylists<Entry>(
        _ entries: [Entry], name: (Entry) -> String, extents: (Entry) -> [(offset: Int64, length: Int64)],
        batchSize: Int = 1, readBatch: ([(entry: Entry, exts: [(offset: Int64, length: Int64)])]) -> [[UInt8]]
    ) -> [MPLSPlaylist] {
        typealias Item = (entry: Entry, name: String, exts: [(offset: Int64, length: Int64)], declared: Int64)
        var parsed: [MPLSPlaylist] = [], examined = 0, bytesBudget: Int64 = 0, items = 0, shortReads = 0
        let limit = max(1, batchSize)
        var iter = entries.makeIterator(), exhausted = false
        outer: while !exhausted {
            var batch: [Item] = []; batch.reserveCapacity(limit)
            while batch.count < limit {
                guard let e = iter.next() else { exhausted = true; break }
                let n = name(e); guard n.lowercased().hasSuffix(".mpls") else { continue }
                examined += 1
                guard examined <= maxPlaylistFiles else {
                    EngineLog.emitLazy("[disc] PLAYLIST scan stopped at \(maxPlaylistFiles) .mpls entries", category: .demux); exhausted = true; break
                }
                let exts = extents(e); guard !exts.isEmpty else { continue }
                let declared = exts.reduce(Int64(0)) { $0 + max(0, $1.length) }
                guard declared > 0, declared <= maxSmallFileBytes else { continue }
                bytesBudget += declared
                guard bytesBudget <= maxPlaylistBytes else {
                    EngineLog.emitLazy("[disc] PLAYLIST scan stopped after \(maxPlaylistBytes) bytes of playlists", category: .demux); exhausted = true; break
                }
                batch.append((e, n, exts, declared))
            }
            guard !batch.isEmpty else { break }
            for (c, bytes) in zip(batch, readBatch(batch.map { ($0.entry, $0.exts) })) {
                if Int64(bytes.count) < c.declared {
                    shortReads += 1
                    if shortReads >= maxConsecutiveShortReads {
                        EngineLog.emitLazy("[disc] PLAYLIST scan stopped, \(shortReads) unreadable playlists in a row", category: .demux); break outer
                    }
                } else { shortReads = 0 }
                guard var pl = MPLSParser.parse(bytes) else { continue }
                pl.fileName = c.name.split(separator: "/").last.map(String.init)
                items += pl.clipIDs.count
                guard items <= maxPlaylistItems else {
                    EngineLog.emitLazy("[disc] PLAYLIST scan stopped after \(maxPlaylistItems) PlayItems", category: .demux); break outer
                }
                parsed.append(pl)
            }
        }
        return parsed
    }

    static func assembleBluRayTitle(
        clipIDs: [String], subtractTicks: [Int64], cumulativeBeforeTicks: [UInt64], cuts: [PlayItemCut?] = [],
        extentsOfClip: (String) -> [(offset: Int64, length: Int64)]?
    ) -> (extents: [(offset: Int64, length: Int64)], clipTimeline: [ClipSpan], resolved: [(item: Int, clip: String, byteStart: Int64)]) {
        let a = assembleBluRayTitle(clipIDs: clipIDs, subtractTicks: subtractTicks, cumulativeBeforeTicks: cumulativeBeforeTicks,
                                    cuts: cuts, piecesOfClip: extentsOfClip, length: \.length, trim: { ($0.offset + $1, $2) })
        return (a.pieces, a.clipTimeline, a.resolved)
    }

    static func assembleBluRayTitle<Piece>(
        clipIDs: [String], subtractTicks: [Int64], cumulativeBeforeTicks: [UInt64], cuts: [PlayItemCut?] = [],
        piecesOfClip: (String) -> [Piece]?, length: (Piece) -> Int64, trim: (Piece, Int64, Int64) -> Piece
    ) -> (pieces: [Piece], clipTimeline: [ClipSpan], resolved: [(item: Int, clip: String, byteStart: Int64)]) {
        var allExtents: [Piece] = [], clipTimeline: [ClipSpan] = [], resolvedClips: [(item: Int, clip: String, byteStart: Int64)] = []
        var resolved: [String: [Piece]?] = [:], byteStart: Int64 = 0, loggedCuts = 0
        for (k, clip) in clipIDs.enumerated() {
            let lookup: [Piece]? = resolved[clip] ?? { let v = piecesOfClip(clip); resolved[clip] = .some(v); return v }()
            guard var exts = lookup else { continue }
            if k < cuts.count, let cut = cuts[k] {
                exts = PlayItemRanges.slice(exts, to: cut, length: length, trim: trim)
                loggedCuts += 1
                if loggedCuts <= 8 { EngineLog.emitLazy("[disc] AE#1169 play item \(k) id=\(clip) bytes \(cut.byteStart)..<\(cut.byteEnd.map(String.init) ?? "end") ticks \(cut.startTicks)..<\(cut.endTicks)", category: .demux) }
                guard !exts.isEmpty else { continue }
            }
            guard allExtents.count + exts.count <= maxTitleExtents else {
                EngineLog.emitLazy("[disc] title truncated at clip[\(k)]: more than \(maxTitleExtents) extents", category: .demux); break
            }
            resolvedClips.append((k, clip, byteStart))
            clipTimeline.append(ClipSpan(concatByteStart: byteStart,
                                         cumulativeBeforeSec: k < cumulativeBeforeTicks.count ? Double(cumulativeBeforeTicks[k]) / discTickRate : 0,
                                         predictedShiftSec: k < subtractTicks.count ? Double(subtractTicks[k]) / discTickRate : 0))
            allExtents += exts; byteStart += exts.reduce(Int64(0)) { $0 + max(0, length($1)) }
        }
        return (allExtents, clipTimeline, resolvedClips)
    }

    static func clipEntryPoints(readCLPI: @escaping (String) -> [UInt8]?) -> (String, Int?) -> STCKeyframes {
        var maps: [String: CLPIMap] = [:], sequences: [String: STCKeyframes] = [:]
        return { clip, stcID in
            let key = "\(clip)#\(stcID.map(String.init) ?? "-")"
            if let known = sequences[key] { return known }
            let map = maps[clip] ?? (readCLPI(clip).map(CLPIMap.init) ?? .empty); maps[clip] = map
            let seq = map.sequence(stcID: stcID); sequences[key] = seq; return seq
        }
    }

    private static func storeRecognition(cacheKey: String?, selectTitleID: Int?, formatHint: String, titles: [DiscTitle], selectedIndex: Int,
                                         extents: [(offset: Int64, length: Int64)], clipTimeline: [ClipSpan] = [],
                                         seekTable: DiscSeekTable? = nil, dvdTimeMap: DVDTimeMap? = nil) {
        guard let cacheKey else { return }
        let rec = DiscRecognition(formatHint: formatHint, titles: titles, selectedTitleIndex: selectedIndex,
                                  extents: extents, clipTimeline: clipTimeline, seekTable: seekTable, dvdTimeMap: dvdTimeMap)
        DiscRecognitionCache.store(key: cacheKey, selectTitleID: selectTitleID, rec)
        if selectTitleID != selectedIndex { DiscRecognitionCache.store(key: cacheKey, selectTitleID: selectedIndex, rec) }
    }

    static func readAll(_ base: IOReader, _ exts: [(offset: Int64, length: Int64)]) -> [UInt8] {
        let declared = exts.reduce(Int64(0)) { $0 + max(0, $1.length) }
        guard declared > 0, declared <= maxSmallFileBytes else { return [] }
        let total = Int(declared), r = ConcatIOReader(base: base, extents: exts)
        var out = [UInt8](repeating: 0, count: total), got = 0
        out.withUnsafeMutableBufferPointer { p in
            while got < total {
                let n = r.read(p.baseAddress!.advanced(by: got), size: Int32(min(Int64(total - got), Int64(Int32.max))))
                if n <= 0 { break }; got += Int(n)
            }
        }
        if got < total { out.removeLast(total - got) }
        return out
    }

    // MARK: - Top-Level Entry & DVD

    static func wrap(_ reader: IOReader, selectTitleID: Int? = nil, selectPlaylist: String? = nil, cacheKey: String? = nil) throws -> DiscInfo? {
        if let folder = reader as? DiscDirectoryReader {
            func has(_ root: String) -> Bool { folder.discFiles.contains { $0.path.uppercased().hasPrefix(root) } }
            guard has("VIDEO_TS/") else { return wrapBluRayFolder(folder, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist) }
            if has("BDMV/"), let bd = wrapBluRayFolder(folder, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist) { return bd }
            return wrapDVDFolder(folder, selectTitleID: dvdTitleID(selectTitleID, selectPlaylist))
        }
        var cachedTitleID = selectTitleID, cacheUsable = selectPlaylist == nil
        if let selectPlaylist, let cacheKey, let titles = DiscRecognitionCache.titles(key: cacheKey),
           let index = DiscPlaylistName.index(of: selectPlaylist, in: titles) { cachedTitleID = index; cacheUsable = true }
        if cacheUsable, let cacheKey, let c = DiscRecognitionCache.lookup(key: cacheKey, selectTitleID: cachedTitleID) {
            return DiscInfo(reader: ConcatIOReader(base: reader, extents: c.extents), formatHint: c.formatHint, titles: c.titles,
                            selectedTitleIndex: c.selectedTitleIndex, clipTimeline: c.clipTimeline, seekTable: c.seekTable, dvdTimeMap: c.dvdTimeMap)
        }
        guard looksLikeISO9660(reader) else {
            guard looksLikeUDF(reader) else { return nil }
            if let bd = try wrapBluRay(reader, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist, cacheKey: cacheKey, udfAnchorChecked: true) { return bd }
            return wrapUDFDVD(reader, selectTitleID: dvdTitleID(selectTitleID, selectPlaylist), cacheKey: cacheKey)
        }
        let iso: ISO9660Reader
        do { iso = try ISO9660Reader(reader: reader) } catch DiscError.notISO9660 { return try wrapBluRay(reader, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist, cacheKey: cacheKey) }
        let files: [DiscFile]
        do { files = try iso.list(directory: "VIDEO_TS") } catch DiscError.directoryNotFound { return try wrapBluRay(reader, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist, cacheKey: cacheKey) }
        if let dvd = wrapDVD(reader, files: files, sectorSize: iso.sectorSize, selectTitleID: dvdTitleID(selectTitleID, selectPlaylist), cacheKey: cacheKey) { return dvd }
        return try wrapBluRay(reader, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist, cacheKey: cacheKey)
    }

    private static func dvdTitleID(_ selectTitleID: Int?, _ selectPlaylist: String?) -> Int? {
        guard let selectPlaylist else { return selectTitleID }
        EngineLog.emitLazy("[disc] playlist \(selectPlaylist) asked of a DVD-Video disc; opening main title", category: .demux); return nil
    }

    static func wrapUDFDVD(_ reader: IOReader, selectTitleID: Int?, cacheKey: String?) -> DiscInfo? {
        guard let udf = try? UDFReader(reader: reader), let root = try? udf.list(path: []),
              let dir = root.first(where: { $0.isDir && $0.name.uppercased() == "VIDEO_TS" }),
              let entries = try? udf.list(path: [dir.name]) else { return nil }
        let ss = 2048
        let files: [DiscFile] = entries.compactMap { entry in
            guard !entry.isDir, let extents = try? udf.extents(of: entry), let first = extents.first, first.offset % Int64(ss) == 0 else { return nil }
            var end = first.offset
            for ext in extents { guard ext.offset == end else { return nil }; end += ext.length }
            return DiscFile(name: entry.name, startSector: Int(first.offset / Int64(ss)), length: Int(end - first.offset))
        }
        EngineLog.emitLazy("[disc] UDF-only image with VIDEO_TS (\(files.count) files); attempting DVD-Video", category: .demux)
        return wrapDVD(reader, files: files, sectorSize: ss, selectTitleID: selectTitleID, cacheKey: cacheKey)
    }

    private static func wrapDVD(_ reader: IOReader, files: [DiscFile], sectorSize: Int, selectTitleID: Int?, cacheKey: String?) -> DiscInfo? {
        func exts(_ vobs: [DiscFile]) -> [(offset: Int64, length: Int64)] { vobs.map { (Int64($0.startSector * sectorSize), Int64($0.length)) } }
        return buildDVDDiscInfo(
            files: files, selectTitleID: selectTitleID,
            readFile: { readAll(reader, [(offset: Int64($0.startSector * sectorSize), length: Int64($0.length))]) },
            makeReader: { ConcatIOReader(base: reader, extents: exts($0)) },
            onBuilt: { titles, idx, vobs, timeline, timeMap in
                storeRecognition(cacheKey: cacheKey, selectTitleID: selectTitleID, formatHint: "mpeg", titles: titles,
                                 selectedIndex: idx, extents: exts(vobs), clipTimeline: timeline, dvdTimeMap: timeMap)
            })
    }

    static func buildDVDDiscInfo(
        files: [DiscFile], selectTitleID: Int?, readFile: (DiscFile) -> [UInt8], makeReader: ([DiscFile]) -> IOReader?,
        onBuilt: (([DiscTitle], Int, [DiscFile], [ClipSpan], DVDTimeMap?) -> Void)? = nil
    ) -> DiscInfo? {
        guard let set = dvdTitleSet(files: files, selectTitleID: selectTitleID, readFile: readFile),
              let streamReader = makeReader(set.vobs) else { return nil }
        let (cellTimeline, timeMap) = set.selectedIFO.map(dvdCellTimeline) ?? ([], nil)
        onBuilt?(set.titles, set.selectedIndex, set.vobs, cellTimeline, timeMap)
        return DiscInfo(reader: streamReader, formatHint: "mpeg", titles: set.titles,
                        selectedTitleIndex: set.selectedIndex, clipTimeline: cellTimeline, dvdTimeMap: timeMap)
    }

    static func dvdTitleSet(files: [DiscFile], selectTitleID: Int?, readFile: (DiscFile) -> [UInt8])
        -> (titles: [DiscTitle], selectedIndex: Int, vobs: [DiscFile], selectedIFO: [UInt8]?)? {
        let groups = DVDTitleSelector.enumerateTitleVOBGroups(files)
        guard !groups.isEmpty else { return nil }
        var ordered = groups
        let byName = Dictionary(files.map { ($0.name.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        if let ifo = byName["VIDEO_TS.IFO"], let ifoTitles = DVDIFOParser.parseTitles(readFile(ifo)) {
            let filtered = groups.filter { Set(ifoTitles.map(\.vtsn)).contains($0.vtsn) }
            if !filtered.isEmpty { ordered = filtered }
        }
        let selectedIndex = selectTitleID.flatMap { ordered.indices.contains($0) ? $0 : nil } ?? 0
        var selectedIFO: [UInt8]?
        let titles = ordered.enumerated().map { idx, g -> DiscTitle in
            var durationTicks: UInt64 = 0, chapters: [DiscChapter] = [], languages: [Int: String] = [:], subIDs: [Int]?
            if let vtsIFO = byName[String(format: "VTS_%02d_0.IFO", g.vtsn)] {
                let bytes = readFile(vtsIFO)
                if idx == selectedIndex { selectedIFO = bytes }
                if let d = DVDIFOParser.parseTitleDetail(bytes) {
                    durationTicks = d.durationTicks; chapters = d.chapterStartTicks.enumerated().map { DiscChapter(id: $0, startTicks: $1) }
                }
                languages = DVDIFOParser.parseStreamLanguages(bytes); subIDs = DVDIFOParser.parseSubpictureStreamIDs(bytes)
            }
            return DiscTitle(id: idx, durationTicks: durationTicks, chapters: chapters, dvdVTSN: g.vtsn,
                             streamLanguages: languages, dvdSubpictureStreamIDs: subIDs)
        }
        return (titles, selectedIndex, ordered[selectedIndex].vobs, selectedIFO)
    }

    static func dvdCellTimeline(_ ifo: [UInt8]) -> ([ClipSpan], DVDTimeMap?) {
        guard let cells = DVDIFOParser.parseMainPGCCells(ifo), cells.count >= 2, cells[0].firstSector == 0,
              !cells.contains(where: \.inAngleBlock),
              zip(cells, cells.dropFirst()).allSatisfy({ $1.firstSector == $0.lastSector + 1 }) else { return ([], nil) }
        let sector: Int64 = 2048
        var spans: [ClipSpan] = [], cumulative = 0.0
        for cell in cells {
            spans.append(ClipSpan(concatByteStart: Int64(cell.firstSector) * sector, cumulativeBeforeSec: cumulative, predictedShiftSec: -cumulative))
            cumulative += cell.durationSec
        }
        let timeMap = DVDIFOParser.parseMainTimeMap(ifo).map { DVDTimeMap(unitSec: $0.unitSec, titleStartByte: 0, byteOffsets: $0.sectors.map { Int64($0) * sector }) }
        EngineLog.emitLazy("[disc] DVD title: \(cells.count) cells, time map \(timeMap.map { "\($0.byteOffsets.count) x \(Int($0.unitSec))s" } ?? "none")", category: .demux)
        return (spans, timeMap)
    }
}
