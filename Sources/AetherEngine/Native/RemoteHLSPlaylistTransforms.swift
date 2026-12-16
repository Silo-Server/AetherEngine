import Foundation

// MARK: - Shared HTTP Helpers

enum RemoteHLSHTTP {
    static func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: EngineNetwork.configure(config), delegate: EngineTLS.sessionDelegate, delegateQueue: nil)
    }

    static func splitLF(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    }
}

// MARK: - Master Rewrite (#316, AE#1122)

/// Rewrites an origin master (or wraps a media playlist) to declare host-supplied sidecar subtitles
/// while keeping every media/audio/key URI pointed at the origin (uses shared `HLSPlaylistParser`).
enum RemoteHLSMasterRewrite {
    static let injectedGroupID = "subs"
    static let servedVariantURI = "origin_variant.m3u8"

    struct Rendition: Equatable, Sendable {
        var ordinal: Int, name: String, language: String?, isForced: Bool, isSDH: Bool
        init(ordinal: Int, name: String, language: String? = nil, isForced: Bool = false, isSDH: Bool = false) {
            self.ordinal = ordinal; self.name = name; self.language = language; self.isForced = isForced; self.isSDH = isSDH
        }
    }

    enum Refusal: Error, Equatable, Sendable { case notAPlaylist, masterWithoutVariants, noRenditions }
    struct ServedVariant: Equatable, Sendable { var originURL: URL; var localURI: String }
    struct Rewritten: Equatable, Sendable { var master: String; var renditionNames: [String]; var servesVariant = false }

    static func rewrite(originPlaylist: String, originURL: URL, renditions: [Rendition],
                        mediaPlaylistBandwidth: Int = 5_000_000, servedVariant: ServedVariant? = nil) throws -> String {
        try rewriteDeclaringNames(originPlaylist: originPlaylist, originURL: originURL, renditions: renditions,
                                  mediaPlaylistBandwidth: mediaPlaylistBandwidth, servedVariant: servedVariant).master
    }

    static func rewriteDeclaringNames(originPlaylist: String, originURL: URL, renditions: [Rendition],
                                      mediaPlaylistBandwidth: Int = 5_000_000, servedVariant: ServedVariant? = nil) throws -> Rewritten {
        guard !renditions.isEmpty else { throw Refusal.noRenditions }
        let lines = originPlaylist.components(separatedBy: .newlines)
        guard lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#EXTM3U") }) else { throw Refusal.notAPlaylist }
        guard lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) else {
            let names = declaredNames(for: renditions, taken: [])
            let variantLine = variantURI(originURL.absoluteString, servedVariant: servedVariant)
            let master = (["#EXTM3U", "#EXT-X-INDEPENDENT-SEGMENTS"]
                + mediaTags(renditions: renditions, names: names, groups: [injectedGroupID])
                + ["#EXT-X-STREAM-INF:BANDWIDTH=\(mediaPlaylistBandwidth),SUBTITLES=\"\(injectedGroupID)\"", variantLine])
                .joined(separator: "\n") + "\n"
            return Rewritten(master: master, renditionNames: names, servesVariant: variantLine != originURL.absoluteString)
        }
        return try rewriteMaster(lines: lines, originURL: originURL, renditions: renditions, servedVariant: servedVariant)
    }

    static func absolutizedMediaPlaylist(_ body: String, against base: URL) -> String {
        RemoteHLSHTTP.splitLF(body).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return line }
            return trimmed.hasPrefix("#") ? rewriteURIAttribute(in: line, against: base, tags: nil) : absolute(trimmed, against: base)
        }.joined(separator: "\n")
    }

    private static let uriBearingTags = ["#EXT-X-MEDIA:", "#EXT-X-I-FRAME-STREAM-INF:", "#EXT-X-SESSION-KEY:", "#EXT-X-SESSION-DATA:"]

    private static func rewriteMaster(lines: [String], originURL: URL, renditions: [Rendition],
                                      servedVariant: ServedVariant?) throws -> Rewritten {
        var originGroups: [String] = [], originNames: Set<String> = []
        for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
            guard HLSPlaylistParser.attribute("TYPE", in: line) == "SUBTITLES",
                  let group = HLSPlaylistParser.attribute("GROUP-ID", in: line) else { continue }
            if !originGroups.contains(group) { originGroups.append(group) }
            if let name = HLSPlaylistParser.attribute("NAME", in: line) { originNames.insert(name) }
        }
        let names = declaredNames(for: renditions, taken: originNames)
        var targetGroups = originGroups
        if targetGroups.isEmpty || lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") && HLSPlaylistParser.attribute("SUBTITLES", in: $0) == nil }) {
            if !targetGroups.contains(injectedGroupID) { targetGroups.append(injectedGroupID) }
        }
        var out: [String] = [], injected = false, expectURI = false, sawURI = false, servesVariant = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if expectURI, !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                let resolved = absolute(trimmed, against: originURL), written = variantURI(resolved, servedVariant: servedVariant)
                if written != resolved { servesVariant = true }
                out.append(written); expectURI = false; sawURI = true; continue
            }
            if trimmed.hasPrefix("#EXT-X-STREAM-INF:") {
                if !injected { out.append(contentsOf: mediaTags(renditions: renditions, names: names, groups: targetGroups)); injected = true }
                out.append(HLSPlaylistParser.attribute("SUBTITLES", in: trimmed) == nil ? trimmed + ",SUBTITLES=\"\(injectedGroupID)\"" : trimmed)
                expectURI = true; continue
            }
            out.append(rewriteURIAttribute(in: line, against: originURL, tags: uriBearingTags))
        }
        guard sawURI else { throw Refusal.masterWithoutVariants }
        return Rewritten(master: out.joined(separator: "\n") + "\n", renditionNames: names, servesVariant: servesVariant)
    }

    private static func variantURI(_ resolved: String, servedVariant: ServedVariant?) -> String {
        guard let servedVariant, resolved == servedVariant.originURL.absoluteString else { return resolved }
        return servedVariant.localURI
    }

    private static func mediaTags(renditions: [Rendition], names: [String], groups: [String]) -> [String] {
        groups.flatMap { group in
            zip(renditions, names).map { rendition, name -> String in
                var attrs = ["TYPE=SUBTITLES", "GROUP-ID=\"\(group)\"", "NAME=\"\(name)\""]
                if let lang = rendition.language, !lang.isEmpty { attrs.append("LANGUAGE=\"\(escaped(lang))\"") }
                if rendition.isSDH { attrs.append("CHARACTERISTICS=\"\(HLSLocalServer.sdhCharacteristics)\"") }
                attrs.append(contentsOf: ["DEFAULT=NO", "AUTOSELECT=NO", "URI=\"subs_\(rendition.ordinal).m3u8\""])
                return "#EXT-X-MEDIA:\(attrs.joined(separator: ","))"
            }
        }
    }

    private static func declaredNames(for renditions: [Rendition], taken: Set<String>) -> [String] {
        var used = taken
        return renditions.map { rendition -> String in
            let base = escaped(rendition.name).isEmpty ? "Subtitle" : escaped(rendition.name)
            if used.insert(base).inserted { return base }
            var suffix = 2
            while used.contains("\(base) \(suffix)") { suffix += 1 }
            let name = "\(base) \(suffix)"; used.insert(name); return name
        }
    }

    private static func escaped(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: out.append(" ")
            default: out.append(scalar == "\"" ? "'" : scalar)
            }
        }
        return String(out)
    }

    private static func rewriteURIAttribute(in line: String, against base: URL, tags: [String]?) -> String {
        guard tags?.contains(where: { line.hasPrefix($0) }) ?? true,
              let uri = HLSPlaylistParser.attribute("URI", in: line), !uri.isEmpty else { return line }
        let resolved = absolute(uri, against: base)
        return resolved == uri ? line : line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(resolved)\"")
    }

    private static func absolute(_ uri: String, against base: URL) -> String {
        URL(string: uri)?.scheme == nil ? (HLSPlaylistParser.resolve(uri: uri, against: base)?.absoluteString ?? uri) : uri
    }
}

// MARK: - Timeline Gap Prefix (`LoadOptions.timelineOrigin`)

enum RemoteHLSTimelineGap {
    static let uriPrefix = "aether-timeline-gap/"
    private static let gapVersion = 8
    private static let headerTags = [
        "#EXTM3U", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE", "#EXT-X-DISCONTINUITY-SEQUENCE",
        "#EXT-X-PLAYLIST-TYPE", "#EXT-X-START", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-SERVER-CONTROL", "#EXT-X-PART-INF",
        "#EXT-X-DEFINE", "#EXT-X-ALLOW-CACHE", "#EXT-X-MAP",
    ]

    static func prefixed(_ playlist: String, origin: Double) throws -> String {
        guard origin.isFinite, origin > 0 else { return playlist }
        let lines = RemoteHLSHTTP.splitLF(playlist)
        guard !lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }),
              let targetLine = lines.first(where: { $0.hasPrefix("#EXT-X-TARGETDURATION:") }) else { return playlist }
        guard origin <= MediaDurationCeiling.seconds else { throw HLSIngestError.playlistInvalid(reason: "timeline origin out of range") }
        guard let rawTarget = Double(targetLine.dropFirst(22).trimmingCharacters(in: .whitespaces)),
              rawTarget >= 1, rawTarget <= MediaDurationCeiling.seconds else {
            throw HLSIngestError.playlistInvalid(reason: "TARGETDURATION out of range")
        }
        var output = lines.map { shiftStart($0, origin: origin) }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-KEY:") }) { output = try preservingSequenceIVs(output) }
        let firstSeg = output.firstIndex(where: { $0.hasPrefix("#EXTINF") }) ?? output.count
        var insertAt = 0
        for i in 0..<firstSeg where headerTags.contains(where: { output[i] == $0 || output[i].hasPrefix($0 + ":") }) { insertAt = i + 1 }
        output.insert(contentsOf: gapEntries(origin: origin, targetSeconds: Int(rawTarget)), at: insertAt)
        let versionTag = "#EXT-X-VERSION:"
        if let idx = output.firstIndex(where: { $0.hasPrefix(versionTag) }) {
            if (Int(output[idx].dropFirst(versionTag.count).trimmingCharacters(in: .whitespaces)) ?? 0) < gapVersion {
                output[idx] = versionTag + "\(gapVersion)"
            }
        } else {
            output.insert(versionTag + "\(gapVersion)", at: output.first == "#EXTM3U" ? 1 : 0)
        }
        return output.joined(separator: "\n")
    }

    private static func preservingSequenceIVs(_ lines: [String]) throws -> [String] {
        var sequence = 0
        if let line = lines.first(where: { $0.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") }) {
            guard let start = Int(line.dropFirst(22).trimmingCharacters(in: .whitespaces)),
                  start >= 0, start <= Int.max - lines.count else { throw HLSIngestError.playlistInvalid(reason: "media sequence out of range") }
            sequence = start
        }
        var output: [String] = [], implicitKey: String? = nil, segmentStart = 0, remaining = HLSOriginRelay.maximumHeldBodyBytes
        for line in lines {
            if line.hasPrefix("#EXT-X-KEY:"), (HLSPlaylistParser.attribute("KEYFORMAT", in: line) ?? "identity") == "identity" {
                implicitKey = nil
                if HLSPlaylistParser.attribute("METHOD", in: line) == "AES-128", HLSPlaylistParser.attribute("IV", in: line) == nil {
                    implicitKey = line; continue
                }
            }
            if line.hasPrefix("#EXTINF:") { segmentStart = output.count }
            if !line.isEmpty, !line.hasPrefix("#") {
                if let implicitKey {
                    let iv = String(format: ",IV=0x%032llx", UInt64(sequence))
                    remaining -= implicitKey.utf8.count + iv.utf8.count + 1
                    guard remaining >= 0 else { throw HLSIngestError.playlistInvalid(reason: "timeline key tags exceed playlist budget") }
                    output.insert(implicitKey + iv, at: segmentStart)
                }
                sequence += 1; segmentStart = output.count + 1
            }
            output.append(line)
        }
        return output
    }

    private static func gapEntries(origin: Double, targetSeconds: Int) -> [String] {
        let total = Int((origin * 1000).rounded()), target = targetSeconds * 1000
        var durations = Array(repeating: target, count: total / target)
        if total % target > 0 { durations.append(total % target) }
        return durations.enumerated().flatMap { i, ms in ["#EXT-X-GAP", "#EXTINF:\(seconds(ms)),", "\(uriPrefix)\(i)"] }
    }

    private static func shiftStart(_ line: String, origin: Double) -> String {
        guard line.hasPrefix("#EXT-X-START:"), let range = line.range(of: "TIME-OFFSET=") else { return line }
        let end = line[range.upperBound...].firstIndex(of: ",") ?? line.endIndex
        guard let offset = Double(line[range.upperBound..<end]), offset >= 0, offset <= MediaDurationCeiling.seconds else { return line }
        return line.replacingCharacters(in: range.upperBound..<end, with: seconds(Int(((offset + origin) * 1000).rounded())))
    }

    private static func seconds(_ ms: Int) -> String { String(format: "%d.%03d", ms / 1000, ms % 1000) }
}

// MARK: - Timestamp Anchor Probe (uses shared `HLSPlaylistParser`, `BoundedHTTPFetch`, `MP4BoxReader`)

enum RemoteHLSTimestampAnchor {
    struct Target: Equatable, Sendable { let segmentURL: URL, initURL: URL?, segmentStart: Double; var timelineOrigin: Double = 0 }

    static let negligibleSeconds = 0.1
    static let probeBudgetSeconds: TimeInterval = 20
    static let segmentHeadBytes = 128 * 1024
    static let initSegmentBytes = 256 * 1024

    static func renditionAnchor(measured: Double, timelineOrigin: Double) -> Double? {
        if timelineOrigin > 0, measured <= -negligibleSeconds { return measured }
        return measured < negligibleSeconds ? nil : measured
    }

    static func target(mediaPlaylistBody: String, media: HLSMediaPlaylist, at url: URL,
                       startPosition: Double?, timelineOrigin: Double? = nil) -> Target? {
        guard !media.segments.isEmpty, !media.hasUnsupportedEncryption, !mediaPlaylistBody.contains("#EXT-X-BYTERANGE") else { return nil }
        let origin = timelineOrigin ?? 0, position = max(0, (startPosition ?? 0) - origin)
        var index = 0, start = 0.0, elapsed = 0.0
        for (offset, seg) in media.segments.enumerated() {
            if elapsed > position { break }
            index = offset; start = elapsed; elapsed += seg.duration
        }
        let segment = media.segments[index]
        guard segment.crypt == nil, segment.initSection?.crypt == nil, segment.initSection?.byteRange == nil else { return nil }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var vars: [String: String] = [:]
        for raw in RemoteHLSHTTP.splitLF(mediaPlaylistBody) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("#EXT-X-DEFINE:") else { continue }
            if let name = HLSPlaylistParser.attribute("NAME", in: line), let value = HLSPlaylistParser.attribute("VALUE", in: line) {
                vars[name] = value
            } else if let name = HLSPlaylistParser.attribute("QUERYPARAM", in: line),
                      let value = queryItems.first(where: { $0.name == name })?.value {
                vars[name] = value
            }
        }
        guard let segmentURL = resolve(segment.uri, variables: vars, against: url) else { return nil }
        var initURL: URL?
        if media.hasMap {
            guard let mapURI = segment.initSection?.uri, let resolved = resolve(mapURI, variables: vars, against: url) else { return nil }
            initURL = resolved
        }
        return Target(segmentURL: segmentURL, initURL: initURL, segmentStart: start + origin, timelineOrigin: origin)
    }

    private static func resolve(_ uri: String, variables: [String: String], against url: URL) -> URL? {
        var substituted = uri
        for (name, value) in variables { substituted = substituted.replacingOccurrences(of: "{$\(name)}", with: value) }
        return substituted.contains("{$") ? nil : HLSPlaylistParser.resolve(uri: substituted, against: url)
    }

    static func probe(_ target: Target, credentials: CredentialScope, authorization: HTTPRequestAuthorization?,
                      userAgent: String? = nil, budget: TimeInterval = probeBudgetSeconds) async -> Double? {
        let deadline = Date().addingTimeInterval(budget)
        let relay = authorization.map { HLSOriginRelay(authorization: $0, authorizationTimeout: budget, resourceTimeout: budget, deadline: deadline) }
        defer { relay?.stop() }
        let session = relay == nil ? RemoteHLSHTTP.makeSession(requestTimeout: budget, resourceTimeout: budget) : nil
        defer { session?.invalidateAndCancel() }

        @Sendable func head(_ url: URL, _ maximumBytes: Int) async throws -> Data {
            var headers = credentials.headers(for: url)
            if let relay { return try await relay.fetchHead(url, headers: headers, maximumBytes: maximumBytes) }
            guard let session else { throw URLError(.cancelled) }
            if let userAgent, !userAgent.isEmpty {
                headers = headers.filter { $0.key.caseInsensitiveCompare("User-Agent") != .orderedSame }
                headers["User-Agent"] = userAgent
            }
            return try await fetchHead(url, headers: headers, maximumBytes: maximumBytes, session: session)
        }

        do {
            let (segment, initSegment) = try await beforeDeadline(deadline) { () async throws -> (Data, Data?) in
                let segment = try await head(target.segmentURL, segmentHeadBytes)
                guard let initURL = target.initURL, LiveSegmentFormat.classify(segment) != .mpegts else { return (segment, nil) }
                return (segment, try await head(initURL, initSegmentBytes))
            }
            guard let anchor = anchorSeconds(segmentHead: segment, initSegment: initSegment, segmentStart: target.segmentStart) else {
                EngineLog.emitLazy("[AetherEngine] #316: no media timestamp in the head of \(target.segmentURL.lastPathComponent), subtitle renditions keep cue time 0 at timestamp 0", category: .engine)
                return nil
            }
            EngineLog.emitLazy("[AetherEngine] #316: origin media sits \(String(format: "%.3f", anchor)) s from its playlist timeline (\(target.segmentURL.lastPathComponent) at \(String(format: "%.3f", target.segmentStart)) s)", category: .engine)
            return renditionAnchor(measured: anchor, timelineOrigin: target.timelineOrigin)
        } catch {
            if !Task.isCancelled {
                EngineLog.emitLazy("[AetherEngine] #316: timestamp probe of \(target.segmentURL.lastPathComponent) failed (\(error)), subtitle renditions keep cue time 0 at timestamp 0", category: .engine)
            }
            return nil
        }
    }

    private static func beforeDeadline<T: Sendable>(_ deadline: Date, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group -> T in
            group.addTask { try await work() }
            group.addTask {
                let remaining = deadline.timeIntervalSinceNow
                if remaining > 0 { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else { throw URLError(.timedOut) }
            return value
        }
    }

    private static func fetchHead(_ url: URL, headers: [String: String], maximumBytes: Int, session: URLSession) async throws -> Data {
        var request = URLRequest(engineURL: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("bytes=0-\(maximumBytes - 1)", forHTTPHeaderField: "Range")
        let fetch = BoundedHTTPFetch(
            limitPolicy: .clamp(maximumBytes, cancelOnOvershoot: true), role: .hlsSegment,
            diagnosticContext: SourceNetworkDiagnostics.context(for: request),
            onResponse: { _, r in
                (200..<300).contains((r as? HTTPURLResponse)?.statusCode ?? -1)
                    ? .allow(reserve: min(maximumBytes, 64 * 1024), limit: maximumBytes, cancelAtLimit: true)
                    : .cancel(markRefused: true)
            })
        let result = await fetch.run(request: request, session: session)
        if result.refused { throw URLError(.badServerResponse) }
        if !result.truncated, let error = result.error { throw error }
        return result.data
    }

    static func anchorSeconds(segmentHead: Data, initSegment: Data?, segmentStart: Double) -> Double? {
        let timestamp: Double
        if let pts = firstPESTimestamp90k(in: segmentHead) { timestamp = Double(pts) / 90_000 }
        else if let initSegment, let decodeTime = fragmentDecodeTimeSeconds(initSegment: initSegment, fragment: segmentHead) { timestamp = decodeTime }
        else { return nil }
        let anchor = timestamp - segmentStart
        return anchor.isFinite ? anchor : nil
    }

    static func firstPESTimestamp90k(in data: Data) -> Int64? {
        data.withUnsafeBytes { raw -> Int64? in
            let bytes = raw.bindMemory(to: UInt8.self)
            var audio: Int64? = nil, packet = 0
            while packet + 188 <= bytes.count {
                guard bytes[packet] == 0x47 else { return audio }
                defer { packet += 188 }
                let end = packet + 188, adapt = (bytes[packet + 3] >> 4) & 0x03
                guard bytes[packet + 1] & 0x40 != 0, adapt == 1 || adapt == 3 else { continue }
                var pes = packet + 4
                if adapt == 3 { pes += 1 + Int(bytes[pes]) }
                guard pes + 14 <= end, bytes[pes] == 0, bytes[pes + 1] == 0, bytes[pes + 2] == 1,
                      bytes[pes + 6] & 0xC0 == 0x80, bytes[pes + 7] & 0x80 != 0 else { continue }
                let p = pes + 9
                let pts = (Int64(bytes[p] >> 1) & 0x07) << 30 | Int64(bytes[p + 1]) << 22
                    | Int64(bytes[p + 2] >> 1) << 15 | Int64(bytes[p + 3]) << 7 | Int64(bytes[p + 4] >> 1)
                switch bytes[pes + 3] {
                case 0xE0...0xEF: return pts
                case 0xC0...0xDF where audio == nil: audio = pts
                default: break
                }
            }
            return audio
        }
    }

    static func fragmentDecodeTimeSeconds(initSegment: Data, fragment: Data) -> Double? {
        let initBytes = [UInt8](initSegment)
        guard let moov = MP4BoxReader.firstChild("moov", in: initBytes) else { return nil }
        var tracks: [UInt32: (timescale: UInt32, isVideo: Bool)] = [:]
        for trak in MP4BoxReader.children(in: initBytes, range: moov.payload) where trak.type == "trak" {
            let trakBoxes = MP4BoxReader.children(in: initBytes, range: trak.payload)
            guard let tkhd = trakBoxes.first(where: { $0.type == "tkhd" }),
                  let trackID = fullBoxField32(initBytes, tkhd.payload, v0: 12, v1: 20),
                  let mdia = trakBoxes.first(where: { $0.type == "mdia" }) else { continue }
            let mdiaBoxes = MP4BoxReader.children(in: initBytes, range: mdia.payload)
            guard let mdhd = mdiaBoxes.first(where: { $0.type == "mdhd" }),
                  let timescale = fullBoxField32(initBytes, mdhd.payload, v0: 12, v1: 20), timescale > 0 else { continue }
            let hdlr = mdiaBoxes.first(where: { $0.type == "hdlr" })
            tracks[trackID] = (timescale, hdlr.map { $0.payload.count >= 12 && MP4BoxReader.fourCC(initBytes, at: $0.payload.lowerBound + 8) == "vide" } ?? false)
        }
        let bytes = [UInt8](fragment)
        guard let moof = MP4BoxReader.firstChild("moof", in: bytes) else { return nil }
        var first: Double?
        for traf in MP4BoxReader.children(in: bytes, range: moof.payload) where traf.type == "traf" {
            let trafBoxes = MP4BoxReader.children(in: bytes, range: traf.payload)
            guard let tfhd = trafBoxes.first(where: { $0.type == "tfhd" }), tfhd.payload.count >= 8,
                  let tfdt = trafBoxes.first(where: { $0.type == "tfdt" }), tfdt.payload.count >= 8,
                  let track = tracks[MP4BoxReader.u32(bytes, at: tfhd.payload.lowerBound + 4)] else { continue }
            let decodeTime = bytes[tfdt.payload.lowerBound] == 1 && tfdt.payload.count >= 12
                ? MP4BoxReader.u64(bytes, at: tfdt.payload.lowerBound + 4) : UInt64(MP4BoxReader.u32(bytes, at: tfdt.payload.lowerBound + 4))
            let seconds = Double(decodeTime) / Double(track.timescale)
            if track.isVideo { return seconds }
            if first == nil { first = seconds }
        }
        return first
    }

    private static func fullBoxField32(_ b: [UInt8], _ payload: Range<Int>, v0: Int, v1: Int) -> UInt32? {
        guard !payload.isEmpty else { return nil }
        let at = b[payload.lowerBound] == 1 ? v1 : v0
        return payload.count >= at + 4 ? MP4BoxReader.u32(b, at: payload.lowerBound + at) : nil
    }
}
