import Foundation

struct HLSVariant: Equatable, Sendable { let bandwidth: Int, uri: String, audioGroupID: String?, subtitleGroupID: String? }
struct HLSAudioRendition: Equatable, Sendable { let groupID: String, uri: String, isDefault: Bool }
struct HLSSubtitleRendition: Equatable, Sendable { let groupID: String, uri: String, name: String, language: String?, isDefault: Bool, isForced: Bool }
struct HLSMasterPlaylist: Equatable, Sendable {
    let variants: [HLSVariant], demuxedAudioGroupIDs: Set<String>
    let audioRenditions: [HLSAudioRendition], subtitleRenditions: [HLSSubtitleRendition]
}
struct HLSSegmentCrypt: Hashable, Sendable { let keyURI: String, iv: Data }

/// EXT-X-BYTERANGE (RFC 8216 4.3.2.2): `length` bytes starting at `offset` within the resource.
struct HLSByteRange: Hashable, Sendable {
    let offset: Int, length: Int
    var requestHeaderValue: String { "bytes=\(offset)-\(offset + length - 1)" }
    func segmentBytes(from body: Data, status: Int, contentRange: String?) throws -> Data {
        if status == 206 {
            if let contentRange, Self.contentRangeStart(contentRange) != offset {
                throw HLSIngestError.playlistInvalid(reason: "byte range answered elsewhere")
            }
            guard body.count >= length else { throw HLSIngestError.playlistInvalid(reason: "byte range answered short") }
            return body.prefix(length)
        }
        guard body.count >= offset + length else { throw HLSIngestError.playlistInvalid(reason: "byte range beyond the resource") }
        let start = body.startIndex + offset; return body.subdata(in: start..<(start + length))
    }
    static func contentRangeStart(_ value: String) -> Int? { ContentRange(value).flatMap { Int(exactly: $0.start) } }
}

/// EXT-X-MAP (RFC 8216 4.3.2.5): fMP4 init section governing following segments until the next map tag.
struct HLSInitSection: Hashable, Sendable { let uri: String, byteRange: HLSByteRange?, crypt: HLSSegmentCrypt? }

struct HLSMediaSegment: Equatable, Sendable {
    let uri: String, duration: Double, discontinuityBefore: Bool, crypt: HLSSegmentCrypt?
    let programDateTime: Date?, byteRange: HLSByteRange?, initSection: HLSInitSection?
    init(uri: String, duration: Double, discontinuityBefore: Bool, crypt: HLSSegmentCrypt? = nil,
         programDateTime: Date? = nil, byteRange: HLSByteRange? = nil, initSection: HLSInitSection? = nil) {
        self.uri = uri; self.duration = duration; self.discontinuityBefore = discontinuityBefore
        self.crypt = crypt; self.initSection = initSection; self.programDateTime = programDateTime; self.byteRange = byteRange
    }
}

struct HLSMediaPlaylist: Equatable, Sendable {
    let targetDuration: Double, mediaSequence: Int, segments: [HLSMediaSegment]
    let hasEndList: Bool, isEncrypted: Bool, hasUnsupportedEncryption: Bool, hasMap: Bool
    var invalidMap: HLSIngestError? = nil, playlistType: HLSPlaylistType? = nil
}

enum HLSPlaylist: Equatable, Sendable { case master(HLSMasterPlaylist), media(HLSMediaPlaylist) }

/// Line-oriented RFC 8216 playlist parser (pure, no I/O; shared across HLS ingest and RemoteHLS).
enum HLSPlaylistParser {
    static let maximumLineBytes = 64 * 1024
    private static let fractionalDateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plainDateStyle = Date.ISO8601FormatStyle()

    static func parse(_ text: String) throws -> HLSPlaylist {
        let lines = try text.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
            guard raw.utf8.count <= maximumLineBytes else {
                throw HLSIngestError.playlistInvalid(reason: "playlist line exceeds \(maximumLineBytes) bytes")
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard lines.first?.hasPrefix("#EXTM3U") == true else { throw HLSIngestError.playlistInvalid(reason: "missing #EXTM3U") }
        return lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) ? .master(try parseMaster(lines)) : .media(try parseMedia(lines))
    }

    static func resolve(uri: String, against base: URL) -> URL? { URL(string: uri, relativeTo: base)?.absoluteURL }

    /// Single-pass O(n) UTF-8 `KEY=VALUE` extractor anchored on `:` or `,` (audit NET-105, NAT-102).
    static func attribute(_ key: String, in line: String) -> String? {
        let needle = Array("\(key)=".utf8); var line = line
        return line.withUTF8 { bytes -> String? in
            let count = bytes.count; var insideQuotes = false, index = 0
            while index < count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") { insideQuotes.toggle(); index += 1; continue }
                guard !insideQuotes, byte == needle[0], index + needle.count <= count,
                      index == 0 || bytes[index - 1] == UInt8(ascii: ":") || bytes[index - 1] == UInt8(ascii: ","),
                      needle.indices.allSatisfy({ bytes[index + $0] == needle[$0] }) else { index += 1; continue }
                let valueStart = index + needle.count
                if valueStart < count, bytes[valueStart] == UInt8(ascii: "\"") {
                    let quoted = UnsafeBufferPointer(rebasing: bytes[(valueStart + 1)...])
                    guard let end = quoted.firstIndex(of: UInt8(ascii: "\"")) else { return nil }
                    return String(decoding: UnsafeBufferPointer(rebasing: quoted[..<end]), as: UTF8.self)
                }
                let rest = UnsafeBufferPointer(rebasing: bytes[valueStart...])
                let end = rest.firstIndex(of: UInt8(ascii: ",")) ?? rest.endIndex
                return String(decoding: UnsafeBufferPointer(rebasing: rest[..<end]), as: UTF8.self)
            }
            return nil
        }
    }

    private static func parseMaster(_ lines: [String]) throws -> HLSMasterPlaylist {
        var variants: [HLSVariant] = [], demuxedAudioGroups: Set<String> = []
        var audioRenditions: [HLSAudioRendition] = [], subtitleRenditions: [HLSSubtitleRendition] = []
        var pending: (bw: Int, audio: String?, subs: String?)?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pending = (attribute("BANDWIDTH", in: line).flatMap(Int.init) ?? 0, attribute("AUDIO", in: line), attribute("SUBTITLES", in: line))
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                let type = attribute("TYPE", in: line)
                guard let uri = attribute("URI", in: line), let group = attribute("GROUP-ID", in: line) else { continue }
                if type == "AUDIO" {
                    demuxedAudioGroups.insert(group)
                    audioRenditions.append(HLSAudioRendition(groupID: group, uri: uri, isDefault: attribute("DEFAULT", in: line) == "YES"))
                } else if type == "SUBTITLES" {
                    subtitleRenditions.append(HLSSubtitleRendition(
                        groupID: group, uri: uri, name: attribute("NAME", in: line) ?? "", language: attribute("LANGUAGE", in: line),
                        isDefault: attribute("DEFAULT", in: line) == "YES", isForced: attribute("FORCED", in: line) == "YES"))
                }
            } else if !line.hasPrefix("#"), let info = pending {
                variants.append(HLSVariant(bandwidth: info.bw, uri: line, audioGroupID: info.audio, subtitleGroupID: info.subs)); pending = nil
            }
        }
        guard !variants.isEmpty else { throw HLSIngestError.playlistInvalid(reason: "master playlist without variants") }
        return HLSMasterPlaylist(variants: variants, demuxedAudioGroupIDs: demuxedAudioGroups, audioRenditions: audioRenditions, subtitleRenditions: subtitleRenditions)
    }

    private static func parseMedia(_ lines: [String]) throws -> HLSMediaPlaylist {
        var targetDuration: Double?, mediaSequence = 0, segments: [HLSMediaSegment] = []
        var hasEndList = false, isEncrypted = false, hasUnsupportedEncryption = false, hasMap = false, playlistType: HLSPlaylistType?
        var pendingDuration: Double?, pendingDiscontinuity = false, currentKeyURI: String?, currentExplicitIV: Data?
        var pendingDateTime: Date?, pendingByteRange: (length: Int, offset: Int?)?, previousRangeEnd: (uri: String, end: Int)?
        var currentInitSection: HLSInitSection?, invalidMap: HLSIngestError?

        for line in lines {
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                targetDuration = try boundedDuration(line.dropFirst(22), tag: "TARGETDURATION")
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                if let parsed = Int(line.dropFirst(22)) {
                    guard parsed >= 0, parsed <= Int.max / 2 else { throw HLSIngestError.playlistInvalid(reason: "media sequence out of range") }
                    mediaSequence = parsed
                }
            } else if line.hasPrefix("#EXTINF:") {
                let payload = line.dropFirst(8).drop(while: { $0 == "," })
                pendingDuration = try boundedDuration(payload[..<(payload.firstIndex(of: ",") ?? payload.endIndex)], tag: "EXTINF")
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") && !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                pendingDiscontinuity = true
            } else if line.hasPrefix("#EXT-X-KEY:") {
                switch attribute("METHOD", in: line) ?? "NONE" {
                case "NONE": currentKeyURI = nil; currentExplicitIV = nil
                case "AES-128":
                    isEncrypted = true; currentKeyURI = attribute("URI", in: line)
                    currentExplicitIV = attribute("IV", in: line).flatMap(parseHexIV)
                    if currentKeyURI == nil { hasUnsupportedEncryption = true }
                default: isEncrypted = true; hasUnsupportedEncryption = true; currentKeyURI = nil; currentExplicitIV = nil
                }
            } else if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
                let text = line.dropFirst(25).trimmingCharacters(in: .whitespaces)
                pendingDateTime = (try? fractionalDateStyle.parse(text)) ?? (try? plainDateStyle.parse(text))
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingByteRange = try parseByteRange(line.dropFirst(17))
            } else if line.hasPrefix("#EXT-X-MAP:") {
                hasMap = true
                do { currentInitSection = try parseInitSection(line, keyURI: currentKeyURI, explicitIV: currentExplicitIV) }
                catch let error as HLSIngestError { currentInitSection = nil; if invalidMap == nil { invalidMap = error } }
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                switch line.dropFirst(21).trimmingCharacters(in: .whitespaces) {
                case "EVENT": playlistType = .event; case "VOD": playlistType = .vod; default: playlistType = nil
                }
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                hasEndList = true
            } else if !line.hasPrefix("#") {
                let crypt = currentKeyURI.map { HLSSegmentCrypt(keyURI: $0, iv: currentExplicitIV ?? sequenceIV(mediaSequence + segments.count)) }
                let dur = pendingDuration ?? targetDuration ?? 0, date = pendingDateTime
                if let date { pendingDateTime = date.addingTimeInterval(dur) }
                var byteRange: HLSByteRange?
                if let pending = pendingByteRange {
                    let offset: Int
                    if let explicit = pending.offset { offset = explicit }
                    else if let prev = previousRangeEnd, prev.uri == line { offset = prev.end }
                    else { throw HLSIngestError.playlistInvalid(reason: "BYTERANGE offset undefined") }
                    guard offset <= Int.max - pending.length else { throw HLSIngestError.playlistInvalid(reason: "BYTERANGE out of range") }
                    byteRange = HLSByteRange(offset: offset, length: pending.length)
                }
                previousRangeEnd = byteRange.map { (line, $0.offset + $0.length) }
                segments.append(HLSMediaSegment(uri: line, duration: dur, discontinuityBefore: pendingDiscontinuity, crypt: crypt,
                                                programDateTime: date, byteRange: byteRange, initSection: currentInitSection))
                pendingDuration = nil; pendingDiscontinuity = false; pendingByteRange = nil
            }
        }
        guard let target = targetDuration else { throw HLSIngestError.playlistInvalid(reason: "missing TARGETDURATION") }
        guard !segments.isEmpty else { throw HLSIngestError.playlistInvalid(reason: "no segments") }
        return HLSMediaPlaylist(targetDuration: target, mediaSequence: mediaSequence, segments: segments, hasEndList: hasEndList,
                                isEncrypted: isEncrypted, hasUnsupportedEncryption: hasUnsupportedEncryption, hasMap: hasMap,
                                invalidMap: invalidMap, playlistType: playlistType)
    }

    private static func boundedDuration(_ text: Substring, tag: String) throws -> Double? {
        guard let v = Double(text) else { return nil }
        guard v.isFinite, v <= MediaDurationCeiling.seconds else { throw HLSIngestError.playlistInvalid(reason: "\(tag) out of range") }
        return v
    }

    private static func parseInitSection(_ line: String, keyURI: String?, explicitIV: Data?) throws -> HLSInitSection {
        guard let uri = attribute("URI", in: line), !uri.isEmpty else { throw HLSIngestError.playlistInvalid(reason: "EXT-X-MAP without URI") }
        var byteRange: HLSByteRange?
        if let raw = attribute("BYTERANGE", in: line) {
            let p = try parseByteRange(Substring(raw)), offset = p.offset ?? 0
            guard offset <= Int.max - p.length else { throw HLSIngestError.playlistInvalid(reason: "BYTERANGE out of range") }
            byteRange = HLSByteRange(offset: offset, length: p.length)
        }
        return HLSInitSection(uri: uri, byteRange: byteRange, crypt: keyURI.map { HLSSegmentCrypt(keyURI: $0, iv: explicitIV ?? Data()) })
    }

    private static func parseByteRange(_ text: Substring) throws -> (length: Int, offset: Int?) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2, let length = Int(parts[0]), length > 0 else { throw HLSIngestError.playlistInvalid(reason: "malformed BYTERANGE") }
        guard parts.count == 2 else { return (length, nil) }
        guard let offset = Int(parts[1]), offset >= 0 else { throw HLSIngestError.playlistInvalid(reason: "malformed BYTERANGE") }
        return (length, offset)
    }

    private static func parseHexIV(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") { hex = String(hex.dropFirst(2)) }
        guard hex.count == 32 else { return nil }
        var bytes = Data(capacity: 16), idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte); idx = next
        }
        return bytes
    }

    private static func sequenceIV(_ sequence: Int) -> Data {
        var iv = Data(repeating: 0, count: 16), value = UInt64(bitPattern: Int64(sequence))
        for offset in 0..<8 { iv[15 - offset] = UInt8(value & 0xFF); value >>= 8 }
        return iv
    }
}
