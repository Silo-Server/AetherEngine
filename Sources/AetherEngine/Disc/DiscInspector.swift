import Foundation

/// Structured result of walking a local disc image at the filesystem layer without FFmpeg.
public struct DiscInspection: Sendable {
    public enum Kind: String, Sendable { case notADisc, dvdVideo, bluRay, iso9660NoTitle, udfNoBDMV, udfNoTitle, udfParseFailed }

    public struct PlaylistSummary: Sendable {
        public let name: String; public let clipCount: Int; public let durationSeconds: Double
    }

    /// A selectable title as `DiscReader.wrap` enumerates it, with chapter start offsets (#67).
    public struct TitleSummary: Sendable {
        public let id: Int; public let durationSeconds: Double; public let chapterStartsSeconds: [Double]
        /// Declared track languages keyed by stream id (MPEG-TS PID on Blu-ray, MPEG-PS stream/substream id on DVD).
        public let streamLanguages: [Int: String]
    }

    public var kind: Kind = .notADisc
    public var iso9660Signature = false, udfAnchor = false, bdmvPresent = false, wrapRecognized = false
    public var udfParseError: String? = nil, wrapFormatHint: String? = nil
    public var rootEntries: [String] = [], playlistFiles: [String] = [], selectedTitleClipIDs: [String] = []
    public var streamFiles: [String] = [], dvdVOBFiles: [String] = [], parsedPlaylists: [PlaylistSummary] = []
    public var resolvedM2TSExtentCount = 0, cutPlayItems = 0, selectedTitleIndex = 0
    public var resolvedM2TSBytes: Int64 = 0, playedM2TSBytes: Int64 = 0
    /// Full selectable-title list (with chapters) longest first (#67).
    public var titles: [TitleSummary] = []
}

enum DiscInspector {
    static func inspect(_ reader: IOReader) -> DiscInspection {
        var d = DiscInspection(), kind: DiscInspection.Kind?
        d.iso9660Signature = DiscReader.looksLikeISO9660(reader); d.udfAnchor = DiscReader.looksLikeUDF(reader)
        if d.iso9660Signature, let iso = try? ISO9660Reader(reader: reader), let vts = try? iso.list(directory: "VIDEO_TS") {
            d.dvdVOBFiles = vts.map(\.name)
            if !DVDTitleSelector.selectMainTitleVOBs(vts).isEmpty { kind = .dvdVideo }
        }
        if kind == nil, d.udfAnchor {
            do {
                let udf = try UDFReader(reader: reader), root = (try? udf.list(path: [])) ?? []
                d.rootEntries = root.map { ($0.isDir ? "[D] " : "[F] ") + $0.name }
                d.bdmvPresent = root.contains { $0.isDir && $0.name == "BDMV" }
                if d.bdmvPresent {
                    let plDir = (try? udf.list(path: ["BDMV", "PLAYLIST"])) ?? []
                    d.playlistFiles = plDir.map(\.name)
                    var parsed: [MPLSPlaylist] = []
                    for e in plDir where e.name.hasSuffix(".mpls") {
                        guard let exts = try? udf.extents(of: e), !exts.isEmpty, let pl = MPLSParser.parse(DiscReader.readAll(reader, exts)) else { continue }
                        parsed.append(pl)
                        d.parsedPlaylists.append(.init(name: e.name, clipCount: pl.clipIDs.count, durationSeconds: Double(pl.durationTicks) / discTickRate))
                    }
                    if let main = BDTitleSelector.enumerateTitles(parsed).first, let mainClips = main.bdClipIDs {
                        d.selectedTitleClipIDs = mainClips
                        let streamDir = (try? udf.list(path: ["BDMV", "STREAM"])) ?? []; d.streamFiles = streamDir.map(\.name)
                        func extents(_ clip: String) -> [(offset: Int64, length: Int64)]? {
                            streamDir.first(where: { $0.name == "\(clip).m2ts" }).flatMap { try? udf.extents(of: $0) }
                        }
                        var count = 0, bytes: Int64 = 0
                        for clip in mainClips { if let exts = extents(clip) { count += exts.count; bytes += exts.reduce(0) { $0 + max(0, $1.length) } } }
                        d.resolvedM2TSExtentCount = count; d.resolvedM2TSBytes = bytes
                        let infoDir = (try? udf.list(path: ["BDMV", "CLIPINF"])) ?? []
                        let entriesOf = DiscReader.clipEntryPoints { clip in
                            guard let e = infoDir.first(where: { $0.name.caseInsensitiveCompare("\(clip).clpi") == .orderedSame }),
                                  let exts = try? udf.extents(of: e), !exts.isEmpty else { return nil }
                            return DiscReader.readAll(reader, exts)
                        }
                        let plan = PlayItemRanges.plan(main, entriesOf: entriesOf, clipLength: { c in extents(c).map { $0.reduce(0) { $0 + max(0, $1.length) } } })
                        let assembled = DiscReader.assembleBluRayTitle(clipIDs: mainClips, subtractTicks: plan.subtractTicks,
                                                                       cumulativeBeforeTicks: plan.cumulativeBeforeTicks, cuts: plan.cuts, extentsOfClip: extents)
                        d.cutPlayItems = plan.cutCount; d.playedM2TSBytes = assembled.extents.reduce(0) { $0 + max(0, $1.length) }
                        kind = count > 0 ? .bluRay : .udfNoTitle
                    } else { kind = .udfNoTitle }
                } else if let videoTS = root.first(where: { $0.isDir && $0.name.uppercased() == "VIDEO_TS" }) {
                    let names = ((try? udf.list(path: [videoTS.name])) ?? []).filter { !$0.isDir }.map(\.name)
                    d.dvdVOBFiles = names
                    kind = DVDTitleSelector.enumerateTitleVOBGroups(names.map { DiscFile(name: $0, startSector: 0, length: 1) }).isEmpty ? .udfNoBDMV : .dvdVideo
                } else { kind = .udfNoBDMV }
            } catch { d.udfParseError = "\(error)"; kind = .udfParseFailed }
        }
        d.kind = kind ?? (d.iso9660Signature ? .iso9660NoTitle : (d.udfAnchor ? .udfNoBDMV : .notADisc))
        if let info = (try? DiscReader.wrap(reader)) ?? nil {
            d.wrapRecognized = true; d.wrapFormatHint = info.formatHint; d.selectedTitleIndex = info.selectedTitleIndex
            d.titles = info.titles.map {
                .init(id: $0.id, durationSeconds: Double($0.durationTicks) / discTickRate,
                      chapterStartsSeconds: $0.chapters.map { Double($0.startTicks) / discTickRate }, streamLanguages: $0.streamLanguages)
            }
        }
        return d
    }
}

public extension AetherEngine {
    /// Inspect a local disc image (`.iso` / disc folder mount) at the filesystem layer without FFmpeg.
    nonisolated static func inspectDisc(url: URL, verbose: Bool = false) -> DiscInspection {
        guard let reader = FileIOReader(url: url) else { return DiscInspection() }
        defer { reader.close() }
        UDFReader.diagnostics = verbose; defer { UDFReader.diagnostics = false }
        return DiscInspector.inspect(reader)
    }
}
