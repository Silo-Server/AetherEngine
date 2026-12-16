import Foundation
import os

/// A disc served as a folder (`BDMV` or `VIDEO_TS` tree, one address per file) rather than a single image.
/// Pass to `load(source: .custom(reader))`: the engine selects the title and concatenates clips/VOBs like an ISO.
public protocol DiscDirectoryReader: IOReader {
    /// Every readable file: path relative to the disc root with `/` separator, and size in bytes.
    var discFiles: [(path: String, size: Int64)] { get }
    /// A new, independent reader over one file of `discFiles` (case-insensitive), or nil if unavailable. Caller closes it.
    func openDiscFile(_ path: String) -> IOReader?
    /// Optional `.mpls` file name (`00800.mpls`) to open directly without scanning all playlists (Blu-ray only).
    var preferredPlaylist: String? { get }
}

extension DiscDirectoryReader {
    var supportsParallelPlaylistScan: Bool {
        if self is HTTPDiscDirectoryReader { return true }
        return (self as? DiscFolderPlaylistOverride)?.base.supportsParallelPlaylistScan ?? false
    }

    func readSmallFile(path: String, size: Int64) -> [UInt8] {
        guard let r = openDiscFile(path) else { return [] }
        defer { r.close() }
        return DiscReader.readAll(r, [(offset: 0, length: size)])
    }

    func readSmallFiles(_ entries: [(path: String, size: Int64)]) -> [[UInt8]] {
        if let http = self as? HTTPDiscDirectoryReader { return http.readSmallFilesConcurrently(entries) }
        if let override = self as? DiscFolderPlaylistOverride { return override.base.readSmallFiles(entries) }
        return entries.map { readSmallFile(path: $0.path, size: $0.size) }
    }
}

enum DiscPlaylistName {
    static func matches(_ a: String, _ b: String) -> Bool { key(a) == key(b) }
    static func key(_ name: String) -> String { let u = name.uppercased(); return u.hasSuffix(".MPLS") ? String(u.dropLast(5)) : u }
    static func index(of playlist: String, in titles: [DiscTitle]) -> Int? { titles.firstIndex { $0.bdPlaylist.map { matches($0, playlist) } ?? false } }
    static func listed(_ playlist: String, in folder: DiscDirectoryReader) -> String? {
        folder.discFiles.lazy.compactMap { f -> String? in
            guard f.path.uppercased().hasPrefix("BDMV/PLAYLIST/") else { return nil }
            let n = String(f.path.dropFirst("BDMV/PLAYLIST/".count))
            return matches(n, playlist) ? n : nil
        }.first
    }
}

final class DiscFolderPlaylistOverride: DiscDirectoryReader, @unchecked Sendable {
    let base: DiscDirectoryReader, preferredPlaylist: String?
    init(base: DiscDirectoryReader, preferredPlaylist: String?) {
        self.base = (base as? DiscFolderPlaylistOverride)?.base ?? base; self.preferredPlaylist = preferredPlaylist
    }
    var discFiles: [(path: String, size: Int64)] { base.discFiles }
    func openDiscFile(_ path: String) -> IOReader? { base.openDiscFile(path) }
    var discImageProbeEnabled: Bool { base.discImageProbeEnabled }
    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 { base.read(buffer, size: size) }
    func seek(offset: Int64, whence: Int32) -> Int64 { base.seek(offset: offset, whence: whence) }
    func close() { base.close() }
    func cancel() { base.cancel() }
    func makeIndependentReader() -> IOReader? {
        (base.makeIndependentReader() as? DiscDirectoryReader).map { DiscFolderPlaylistOverride(base: $0, preferredPlaylist: preferredPlaylist) }
    }
}

/// A disc folder over HTTP sharing one keep-alive `SharedURLSession` across small control files (`.mpls`/`.clpi`/`.ifo`)
/// and opening full `HTTPDiscIOReader` streams for large clip files (`.m2ts`/`.vob`).
public final class HTTPDiscDirectoryReader: DiscDirectoryReader, @unchecked Sendable {
    public struct File: Sendable {
        /// Path relative to the disc root, `/`-separated (`BDMV/PLAYLIST/00800.mpls`).
        public let path: String
        /// The file's exact size in bytes.
        public let size: Int64
        /// Where the file's bytes are served. The origin must honour HTTP `Range`.
        public let url: URL
        public init(path: String, size: Int64, url: URL) { self.path = path; self.size = size; self.url = url }
    }

    private let files: [File], httpHeaders: [String: String], sessionLock = NSLock()
    public let preferredPlaylist: String?
    private var sharedSession: SharedURLSession?

    /// `httpHeaders` ride on every range request to every file.
    public init(files: [File], preferredPlaylist: String? = nil, httpHeaders: [String: String] = [:]) {
        self.files = files; self.preferredPlaylist = preferredPlaylist; self.httpHeaders = httpHeaders
    }

    public var discFiles: [(path: String, size: Int64)] { files.map { ($0.path, $0.size) } }

    private func obtainSharedSession() -> SharedURLSession {
        sessionLock.withLock {
            if let existing = sharedSession { return existing }
            let created = SharedURLSession(maxConnectionsPerHost: 16); sharedSession = created; return created
        }
    }

    public func openDiscFile(_ path: String) -> IOReader? {
        guard let file = files.first(where: { $0.path.caseInsensitiveCompare(path) == .orderedSame }) else { return nil }
        if file.size > 0 && file.size <= DiscReader.maxSmallFileBytes {
            return SharedSessionRangeReader(url: file.url, extraHeaders: httpHeaders, session: obtainSharedSession(), totalSize: file.size)
        }
        return HTTPDiscIOReader(url: file.url, extraHeaders: httpHeaders, knownSize: nil)
    }

    public func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 { -1 }
    public func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
    public func cancel() { sessionLock.withLock { sharedSession }?.cancelAllTasks() }
    public func close() { sessionLock.withLock { sharedSession = nil } }

    func readSmallFilesConcurrently(_ entries: [(path: String, size: Int64)]) -> [[UInt8]] {
        guard entries.count > 1 else { return entries.map { readSmallFile(path: $0.path, size: $0.size) } }
        let session = obtainSharedSession(), startGen = session.cancelGeneration, dir = self
        let slots = OSAllocatedUnfairLock<[[UInt8]]>(initialState: Array(repeating: [], count: entries.count))
        DispatchQueue.concurrentPerform(iterations: entries.count) { i in
            guard session.cancelGeneration == startGen else { return }
            let data = dir.readSmallFile(path: entries[i].path, size: entries[i].size)
            slots.withLock { $0[i] = data }
        }
        return slots.withLock { $0 }
    }

    /// Independent folder listing for side readers (subtitles, scrub previews).
    public func makeIndependentReader() -> IOReader? {
        HTTPDiscDirectoryReader(files: files, preferredPlaylist: preferredPlaylist, httpHeaders: httpHeaders)
    }
}

extension DiscReader {
    static func wrapDVDFolder(_ folder: DiscDirectoryReader, selectTitleID: Int?) -> DiscInfo? {
        var byName: [String: (path: String, size: Int64)] = [:]
        let files = folder.discFiles.filter { $0.path.uppercased().hasPrefix("VIDEO_TS/") }.compactMap { entry -> DiscFile? in
            let name = String(entry.path.split(separator: "/").last ?? "")
            guard !name.isEmpty, entry.size > 0, entry.size <= Int64(Int.max) else { return nil }
            byName[name.uppercased()] = entry
            return DiscFile(name: name, startSector: 0, length: Int(entry.size))
        }
        return buildDVDDiscInfo(
            files: files, selectTitleID: selectTitleID,
            readFile: { byName[$0.name.uppercased()].map { folder.readSmallFile(path: $0.path, size: $0.size) } ?? [] },
            makeReader: { vobs in
                let segments = vobs.compactMap { byName[$0.name.uppercased()].map { MultiFileConcatIOReader.Segment(path: $0.path, size: $0.size) } }
                guard !segments.isEmpty else { return nil }
                EngineLog.emitLazy("[disc] DVD-Video folder recognized: VOBs=\(segments.map(\.path)) bytes=\(segments.reduce(0) { $0 + $1.size })", category: .demux)
                return MultiFileConcatIOReader(segments: segments, opener: { folder.openDiscFile($0) })
            })
    }

    static func wrapBluRayFolder(_ folder: DiscDirectoryReader, selectTitleID: Int?, selectPlaylist: String? = nil) -> DiscInfo? {
        let files = folder.discFiles
        let byPath = Dictionary(files.map { ($0.path.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        func file(_ path: String) -> (path: String, size: Int64)? { byPath[path.uppercased()] }
        var playlists = files.filter { $0.path.uppercased().hasPrefix("BDMV/PLAYLIST/") }
        if let preferred = folder.preferredPlaylist, selectPlaylist.map({ DiscPlaylistName.matches($0, preferred) }) ?? true {
            if let hit = file("BDMV/PLAYLIST/\(preferred)") { playlists = [hit] }
            else { EngineLog.emitLazy("[disc] BDMV folder: preferred playlist \(preferred) not listed; scanning all", category: .demux) }
        }
        let parsed = scanPlaylists(playlists, name: { $0.path }, extents: { [(offset: 0, length: $0.size)] },
                                   batchSize: folder.supportsParallelPlaylistScan ? parallelPlaylistBatchSize : 1,
                                   readBatch: { folder.readSmallFiles($0.map(\.entry)) })
        return buildBluRayDiscInfo(
            parsed: parsed, playlistCount: playlists.count, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist,
            logTag: "Blu-ray folder", extraLog: " preferred=\(folder.preferredPlaylist ?? "-")",
            readCLPI: { clip in file("BDMV/CLIPINF/\(clip).clpi").flatMap { $0.size > 0 ? folder.readSmallFile(path: $0.path, size: $0.size) : nil } },
            piecesOfClip: { clip in file("BDMV/STREAM/\(clip).m2ts").flatMap { $0.size > 0 ? [MultiFileConcatIOReader.Segment(path: $0.path, size: $0.size)] : nil } },
            length: \.size, trim: { MultiFileConcatIOReader.Segment(path: $0.path, size: $2, offset: $0.offset + $1) },
            makeReader: { MultiFileConcatIOReader(segments: $0, opener: { folder.openDiscFile($0) }) })
    }
}
