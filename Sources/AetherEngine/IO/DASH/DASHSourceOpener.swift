import Foundation

/// Turns an MPD URL (remote or local file, #859/#1181) into a `DASHVirtualMP4Reader`, reusing one warm
/// `SharedURLSession` across manifest fetch, representation head reads, and playback track readers.
final class DASHSourceOpener: @unchecked Sendable {
    static let manifestByteLimit = 8 * 1024 * 1024
    static let contiguousHeadSlack: Int64 = 256 * 1024
    static let maxHeadBytes: Int64 = 64 * 1024 * 1024

    private let manifestURL: URL, headers: [String: String], requestTimeout: TimeInterval, fetchesAhead: Bool
    private let sharedSession: SharedURLSession, lock = NSLock()
    private var scope: CredentialScope, cancelled = false, openedReaders: [IOReader] = []

    private static let knownManifestsLock = NSLock()
    nonisolated(unsafe) private static var knownManifests: [URL] = []

    static func isKnownManifest(_ url: URL) -> Bool { knownManifestsLock.withLock { knownManifests.contains(url) } }
    private static func noteManifest(_ url: URL) {
        knownManifestsLock.withLock { knownManifests.removeAll { $0 == url }; knownManifests.append(url); if knownManifests.count > 32 { knownManifests.removeFirst() } }
    }

    init(manifestURL: URL, headers: [String: String], requestTimeout: TimeInterval = 30, fetchesAhead: Bool = true) {
        self.fetchesAhead = fetchesAhead; self.manifestURL = manifestURL; self.headers = headers
        self.requestTimeout = requestTimeout; self.scope = CredentialScope(headers: headers, anchor: manifestURL.isFileURL ? nil : manifestURL)
        self.sharedSession = SharedURLSession(timeoutIntervalForResource: 120, maxConnectionsPerHost: 16)
    }

    func cancel() {
        let readers: [IOReader] = lock.withLock { cancelled = true; return openedReaders }
        sharedSession.cancelAllTasks(); readers.forEach { $0.cancel() }
    }
    private var isCancelled: Bool { lock.withLock { cancelled } }

    func open() throws -> DASHVirtualMP4Reader {
        let (data, baseURL) = try manifestURL.isFileURL ? readManifestFile() : fetchManifest()
        let manifest = try DASHManifest.parse(data, manifestURL: baseURL)
        let selected = try manifest.selectRepresentations()
        let anchor = Self.credentialAnchor(manifestURL: manifestURL, manifest: manifest)
        scope = CredentialScope(headers: headers, anchor: anchor)
        if anchor == nil, headers.keys.contains(where: RedirectHeaderPolicy.isCredentialHeader) {
            EngineLog.emitLazy("[DASH] MPD file has no absolute http(s) BaseURL; omitting credential headers", category: .demux)
        }
        let audioSets = manifest.adaptationSets.filter { $0.kind == .audio }.count
        if audioSets > DASHManifest.maxAudioRepresentations {
            EngineLog.emitLazy("[DASH] MPD declares \(audioSets) audio sets; carrying first \(DASHManifest.maxAudioRepresentations) (audit NET-204)", category: .demux)
        }
        if isCancelled { throw DASHSourceError.cancelled }

        let slots = Slots(count: selected.count)
        DispatchQueue.concurrentPerform(iterations: selected.count) { i in slots.set(i, Result { try openRepresentation(selected[i]) }) }
        var readers: [IOReader] = [], sources: [DASHVirtualLayout.Source] = [], failure: Error?
        for res in slots.values {
            switch res {
            case .success(let p)?: readers.append(p.0); sources.append(p.1)
            case .failure(let e)?: failure = failure ?? e
            case nil: failure = failure ?? DASHSourceError.cancelled
            }
        }
        if let failure { readers.forEach { $0.close() }; throw failure }

        let layout: DASHVirtualLayout
        do { layout = try DASHVirtualLayout.build(sources: sources, durationSeconds: manifest.durationSeconds) }
        catch { readers.forEach { $0.close() }; throw error }
        lock.withLock { openedReaders = [] }

        let tracks = selected.map { "\($0.kind == .video ? "video" : "audio") id=\($0.id) codecs=\($0.codecs ?? "?") bw=\($0.bandwidth)\($0.language.map { " lang=\($0)" } ?? "")" }
        EngineLog.emitLazy("[DASH] AE#859: \(selected.count)/\(manifest.adaptationSets.reduce(0) { $0 + $1.representations.count }) reps -> \(layout.pieces.count) subsegments, \(layout.totalSize) B, hdr \(layout.header.count) B, \(layout.randomAccessStartsSeconds.count) SAPs; \(tracks.joined(separator: "; "))", category: .demux)
        Self.noteManifest(manifestURL)
        let reader = DASHVirtualMP4Reader(layout: layout, sources: readers, fetchesAhead: fetchesAhead, budgetParents: manifestURL.isFileURL ? [] : [manifestURL])
        if fetchesAhead { reader.prefetchOpeningSubsegments() }
        return reader
    }

    static func credentialAnchor(manifestURL: URL, manifest: DASHManifest) -> URL? {
        guard manifestURL.isFileURL else { return manifestURL }
        guard let base = manifest.baseURL, ["http", "https"].contains(base.scheme?.lowercased() ?? "") else { return nil }
        return base
    }

    private final class Slots: @unchecked Sendable {
        private let lock = NSLock(); private var storage: [Result<(IOReader, DASHVirtualLayout.Source), Error>?]
        init(count: Int) { storage = Array(repeating: nil, count: count) }
        func set(_ i: Int, _ v: Result<(IOReader, DASHVirtualLayout.Source), Error>) { lock.withLock { storage[i] = v } }
        var values: [Result<(IOReader, DASHVirtualLayout.Source), Error>?] { lock.withLock { storage } }
    }

    private func readManifestFile() throws -> (Data, URL) {
        if isCancelled { throw DASHSourceError.cancelled }
        let data: Data
        do { let h = try FileHandle(forReadingFrom: manifestURL); defer { try? h.close() }; data = try h.read(upToCount: Self.manifestByteLimit + 1) ?? Data() }
        catch { let ns = error as NSError; throw DASHSourceError.manifestUnreadable("\(ns.domain) \(ns.code)") }
        guard data.count <= Self.manifestByteLimit else { throw DASHSourceError.manifestTooLarge(Self.manifestByteLimit) }
        guard DASHManifest.bodyBeginsWithManifest([UInt8](data.prefix(4096))) else { throw DASHSourceError.notAManifest }
        return (data, manifestURL)
    }

    private func fetchManifest() throws -> (Data, URL) {
        var req = URLRequest(engineURL: manifestURL, timeoutInterval: requestTimeout)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if isCancelled { throw DASHSourceError.cancelled }
        let res = Result { try BoundedFetch.blockingData(for: req, session: sharedSession.session, limit: Self.manifestByteLimit) }
        if isCancelled { throw DASHSourceError.cancelled }
        switch res {
        case .success(let (data, response)):
            guard let http = response as? HTTPURLResponse else { throw DASHSourceError.representationUnreachable("no HTTP response") }
            guard (200..<300).contains(http.statusCode) else { throw AVIOReaderError.httpStatus(http.statusCode) }
            guard DASHManifest.bodyBeginsWithManifest([UInt8](data.prefix(4096))) else { throw DASHSourceError.notAManifest }
            return (data, http.url ?? manifestURL)
        case .failure(let e as BoundedFetch.Exceeded): throw DASHSourceError.manifestTooLarge(e.limit)
        case .failure(let e): let ns = e as NSError; throw DASHSourceError.representationUnreachable("\(ns.domain) \(ns.code)")
        }
    }

    private func fetchRange(_ rep: DASHManifest.Representation, _ range: ClosedRange<Int64>) throws -> ([UInt8], Int64) {
        let (span, ov) = range.upperBound.subtractingReportingOverflow(range.lowerBound)
        guard !ov, span >= 0, span < Self.maxHeadBytes else {
            throw DASHSourceError.malformedIndex("representation \(rep.id) declares a head of more than \(Self.maxHeadBytes) bytes")
        }
        let count = span + 1, reqHeaders = scope.headers(for: rep.url)
        var attempt = 0
        while true {
            if isCancelled { throw DASHSourceError.cancelled }
            let resp = HTTPDiscIOReader.rangeGet(url: rep.url, extraHeaders: reqHeaders, session: sharedSession.session,
                                                 timeout: requestTimeout, offset: range.lowerBound, length: Int(count))
            if isCancelled { throw DASHSourceError.cancelled }
            do {
                guard let resp else { throw DASHSourceError.representationUnreachable("representation \(rep.id) did not answer") }
                guard resp.status == 206 || resp.status == 200 else { throw AVIOReaderError.httpStatus(resp.status) }
                guard resp.status == 206 else { throw DASHSourceError.representationUnreachable("representation \(rep.id): origin ignores Range requests") }
                let cr = resp.contentRange ?? ""
                guard HTTPDiscIOReader.parseContentRangeStart(cr) == range.lowerBound,
                      let total = HTTPDiscIOReader.parseContentRangeTotal(cr), total > range.upperBound,
                      Int64(resp.body.count) >= count else {
                    throw DASHSourceError.representationUnreachable("representation \(rep.id) answered \(resp.body.count) B (\(cr)) for \(range.lowerBound)-\(range.upperBound)")
                }
                return ([UInt8](resp.body.prefix(Int(count))), total)
            } catch let e as DASHSourceError where attempt == 0 && e != .cancelled && !e.description.contains("ignores Range") { attempt += 1 }
        }
    }

    private func openRepresentation(_ rep: DASHManifest.Representation) throws -> (IOReader, DASHVirtualLayout.Source) {
        guard let sb = rep.segmentBase else { throw DASHSourceError.noPlayableRepresentation("representation \(rep.id) has no SegmentBase") }
        guard ["http", "https"].contains(rep.url.scheme?.lowercased() ?? "") else {
            throw DASHSourceError.representationUnreachable(
                "representation \(rep.id) is a \(rep.url.scheme ?? "relative") URL, not http(s); "
                + "a manifest read from a file needs an absolute http(s) BaseURL")
        }
        let initR = sb.initialization, idxR = sb.index
        let initialization: [UInt8], index: [UInt8], total: Int64
        if idxR.lowerBound >= initR.lowerBound, idxR.lowerBound - initR.upperBound <= Self.contiguousHeadSlack {
            let (head, size) = try fetchRange(rep, initR.lowerBound...max(initR.upperBound, idxR.upperBound))
            initialization = Array(head[0..<Int(initR.count)])
            let start = Int(idxR.lowerBound - initR.lowerBound)
            index = Array(head[start..<(start + Int(idxR.count))]); total = size
        } else {
            (initialization, total) = try fetchRange(rep, initR); (index, _) = try fetchRange(rep, idxR)
        }
        let reader = SharedSessionRangeReader(url: rep.url, extraHeaders: scope.headers(for: rep.url),
                                              session: sharedSession, totalSize: total, requestTimeout: requestTimeout)
        if lock.withLock({ if !cancelled { openedReaders.append(reader) }; return cancelled }) { reader.close(); throw DASHSourceError.cancelled }
        return (reader, .init(initialization: initialization, index: index, indexOffset: idxR.lowerBound, language: rep.language, isVideo: rep.kind == .video))
    }
}
