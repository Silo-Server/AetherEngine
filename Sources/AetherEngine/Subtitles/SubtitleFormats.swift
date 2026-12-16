import CoreGraphics
import Foundation
import AetherLibavcodec
import AetherLibavformat

// MARK: - ASS Header Events & Script Builder

struct ASSHeaderEvent: Sendable, Equatable { let startSeconds: Double, durationSeconds: Double, payload: Data }

/// AE#1127: extracts `Dialogue:` lines embedded inside CodecPrivate into Matroska ASS block payloads.
enum ASSHeaderEvents {
    static let maxPayloadBytesPerTrack = 4 * 1024 * 1024
    private static let defaultFormat = ["Layer", "Start", "End", "Style", "Name", "MarginL", "MarginR", "MarginV", "Effect", "Text"]

    static func split(_ header: String) -> (header: String, events: [ASSHeaderEvent]) {
        guard header.contains("Dialogue:") else { return (header, []) }
        var kept: [Substring] = [], events: [ASSHeaderEvent] = [], inEvents = false, format = defaultFormat
        var payloadBytes = 0, dialogueLines = 0, strippedAny = false
        for line in header.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if trimmed.hasPrefix("[") { inEvents = trimmed.lowercased().hasPrefix("[events]") }
            else if inEvents, trimmed.hasPrefix("Format:") { format = trimmed.dropFirst(7).split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) } }
            else if inEvents, trimmed.hasPrefix("Dialogue:") {
                let readOrder = dialogueLines; dialogueLines += 1
                guard let ev = event(trimmed.dropFirst(9), format: format, readOrder: readOrder) else { strippedAny = true; continue }
                guard payloadBytes + ev.payload.count <= maxPayloadBytesPerTrack else { kept.append(line); continue }
                payloadBytes += ev.payload.count; events.append(ev); strippedAny = true; continue
            }
            kept.append(line)
        }
        guard strippedAny else { return (header, []) }
        let ordered = events.enumerated().sorted { ($0.element.startSeconds, $0.offset) < ($1.element.startSeconds, $1.offset) }.map(\.element)
        return (kept.joined(separator: "\n"), ordered)
    }

    private static func event(_ body: Substring, format: [String], readOrder: Int) -> ASSHeaderEvent? {
        func index(_ names: String...) -> Int? { format.firstIndex { f in names.contains { f.caseInsensitiveCompare($0) == .orderedSame } } }
        guard let startIndex = index("Start"), let endIndex = index("End"),
              let textIndex = index("Text"), textIndex == format.count - 1 else { return nil }
        let fields = body.drop { $0 == " " }.split(separator: ",", maxSplits: format.count - 1, omittingEmptySubsequences: false)
        guard fields.count == format.count, let start = timestamp(fields[startIndex]), let end = timestamp(fields[endIndex]), end > start else { return nil }
        func field(_ i: Int?, default value: String) -> String { i.map { String(fields[$0]) } ?? value }
        var layer = field(index("Layer", "Marked"), default: "0")
        if layer.hasPrefix("Marked=") { layer.removeFirst(7) }
        let block = [String(readOrder), layer, field(index("Style"), default: ""), field(index("Name", "Actor"), default: ""),
                     field(index("MarginL"), default: "0"), field(index("MarginR"), default: "0"),
                     field(index("MarginV"), default: "0"), field(index("Effect"), default: ""), String(fields[textIndex])]
        return ASSHeaderEvent(startSeconds: start, durationSeconds: end - start, payload: Data(block.joined(separator: ",").utf8))
    }

    static func timestamp(_ field: Substring) -> Double? {
        let parts = field.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let h = Int(parts[0]), let m = Int(parts[1]) else { return nil }
        let sec = parts[2].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let s = Int(sec[0]) else { return nil }
        var cs = 0
        if sec.count == 2 { guard let v = Int(sec[1]) else { return nil }; cs = v }
        guard h >= 0, m >= 0, s >= 0, cs >= 0 else { return nil }
        let seconds = Double(h) * 3600 + Double(m) * 60 + Double(s) + Double(cs) / 100
        return seconds < SourceTimestampBounds.maxPlausibleSeconds ? seconds : nil
    }
}

/// Reassembles a full ASS script from streamed raw event lines emitted under `LoadOptions.preserveASSMarkup` (#30).
public final class ASSScriptBuilder {
    private let header: String
    private var events: [(start: Double, seq: Int, line: String)] = [], seen: Set<String> = []
    public var eventCount: Int { events.count }

    public init(header: String) { self.header = header.replacingOccurrences(of: "\0", with: "") }

    @discardableResult
    public func add(rawEventText: String, start: Double, end: Double) -> Bool {
        var addedAny = false
        for line in rawEventText.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            guard fields.count == 9, Int(fields[0]) != nil, seen.insert("\(start)|\(end)|\(line)").inserted else { continue }
            events.append((start, events.count, "Dialogue: \(fields[1]),\(Self.timestamp(start)),\(Self.timestamp(end)),\(fields[2...].joined(separator: ","))"))
            addedAny = true
        }
        return addedAny
    }

    public func script() -> String {
        var lines = [header]; lines.reserveCapacity(events.count + 2)
        if !header.contains("[Events]") { lines.append("\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text") }
        for event in events.sorted(by: { ($0.start, $0.seq) < ($1.start, $1.seq) }) { lines.append(event.line) }
        return lines.joined(separator: "\n")
    }

    public func reset() { events.removeAll(keepingCapacity: true); seen.removeAll(keepingCapacity: true) }

    public static func timestamp(_ seconds: Double) -> String {
        var c = Int((max(0, SourceTimestampBounds.clampedSeconds(seconds)) * 100).rounded())
        let h = c / 360_000; c %= 360_000; let m = c / 6_000; c %= 6_000; let s = c / 100; c %= 100
        return String(format: "%d:%02d:%02d.%02d", h, m, s, c)
    }
}

// MARK: - Subtitle Text Charset

enum SubtitleTextCharset {
    enum Page: Equatable {
        case western1252, turkish1254, centralEuropean1250, cyrillic1251, greek1253
        case hebrew1255, arabic1256, baltic1257, vietnamese1258, thai874
        var isLatin: Bool { [.western1252, .turkish1254, .centralEuropean1250, .baltic1257].contains(self) }
    }

    struct Reader {
        let language: String?
        private(set) var nonLatin = false
        init(language: String?) { self.language = language }

        mutating func utf8Payload<Bytes: Collection>(_ bytes: Bytes) -> [UInt8]? where Bytes.Element == UInt8 {
            guard !isUTF8(bytes) else { return nil }
            if !nonLatin, SubtitleTextCharset.looksNonLatin(bytes) == true { nonLatin = true }
            guard let page = SubtitleTextCharset.page(for: bytes, language: language, nonLatin: nonLatin) else { return nil }
            return SubtitleTextCharset.decode(bytes, page: page).map { Array($0.utf8) }
        }

        mutating func reencodedPayload(of pkt: UnsafePointer<AVPacket>, codecID: AVCodecID) -> [UInt8]? {
            guard isPlainText(codecID), let data = pkt.pointee.data, pkt.pointee.size > 0 else { return nil }
            return utf8Payload(UnsafeBufferPointer(start: data, count: Int(pkt.pointee.size)))
        }
    }

    private static let windowsC1: [Unicode.Scalar] = [
        "\u{20AC}", "\u{0081}", "\u{201A}", "\u{0192}", "\u{201E}", "\u{2026}", "\u{2020}", "\u{2021}",
        "\u{02C6}", "\u{2030}", "\u{0160}", "\u{2039}", "\u{0152}", "\u{008D}", "\u{017D}", "\u{008F}",
        "\u{0090}", "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}", "\u{2022}", "\u{2013}", "\u{2014}",
        "\u{02DC}", "\u{2122}", "\u{0161}", "\u{203A}", "\u{0153}", "\u{009D}", "\u{017E}", "\u{0178}",
    ]
    private static let turkishLetters: [UInt8: Unicode.Scalar] = [
        0x8E: "\u{008E}", 0x9E: "\u{009E}", 0xD0: "\u{011E}", 0xDD: "\u{0130}", 0xDE: "\u{015E}",
        0xF0: "\u{011F}", 0xFD: "\u{0131}", 0xFE: "\u{015F}",
    ]
    private static let turkishOnlyBytes: Set<UInt8> = [0xD0, 0xDD, 0xDE, 0xF0, 0xFD, 0xFE]
    private static let icelandicLanguages: Set<String> = ["isl", "ice", "is", "fao", "fo"]
    private static let multiByteLanguages: Set<String> = ["jpn", "ja", "chi", "zho", "zh", "kor", "ko"]
    private static let languagePages: [String: Page] = {
        var pages: [String: Page] = [:]
        func add(_ page: Page, _ tags: [String]) { tags.forEach { pages[$0] = page } }
        add(.turkish1254, ["tur", "tr", "aze", "az"])
        add(.centralEuropean1250, ["cze", "ces", "cs", "slo", "slk", "sk", "pol", "pl", "hun", "hu", "hrv", "hr",
                                   "slv", "sl", "rum", "ron", "ro", "bos", "bs", "srp", "sr", "alb", "sqi", "sq"])
        add(.cyrillic1251, ["rus", "ru", "ukr", "uk", "bel", "be", "bul", "bg", "mac", "mkd", "mk"])
        add(.greek1253, ["gre", "ell", "el"]); add(.hebrew1255, ["heb", "he", "iw"])
        add(.arabic1256, ["ara", "ar", "per", "fas", "fa", "urd", "ur"]); add(.baltic1257, ["est", "et", "lav", "lv", "lit", "lt"])
        add(.vietnamese1258, ["vie", "vi"]); add(.thai874, ["tha", "th"])
        return pages
    }()
    private static let plainTextCodecs: Set<AVCodecID> = [
        AV_CODEC_ID_SUBRIP, AV_CODEC_ID_SRT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA, AV_CODEC_ID_MICRODVD,
        AV_CODEC_ID_SUBVIEWER, AV_CODEC_ID_SUBVIEWER1, AV_CODEC_ID_MPL2, AV_CODEC_ID_VPLAYER, AV_CODEC_ID_PJS,
        AV_CODEC_ID_TEXT, AV_CODEC_ID_REALTEXT, AV_CODEC_ID_SAMI, AV_CODEC_ID_JACOSUB, AV_CODEC_ID_STL,
    ]

    static func isUTF8<Bytes: Collection>(_ bytes: Bytes) -> Bool where Bytes.Element == UInt8 {
        var it = bytes.makeIterator(), dec = UTF8()
        while true { switch dec.decode(&it) { case .scalarValue: continue; case .emptyInput: return true; case .error: return false } }
    }

    static func looksNonLatin<Bytes: Collection>(_ bytes: Bytes) -> Bool? where Bytes.Element == UInt8 {
        var high = 0, ascii = 0
        for b in bytes { if b >= 0x80 { high += 1 } else if (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) { ascii += 1 } }
        return high + ascii >= 8 ? (high * 3 > (high + ascii) * 2) : nil
    }

    static func page<Bytes: Collection>(for bytes: Bytes, language: String?, nonLatin: Bool = false) -> Page? where Bytes.Element == UInt8 {
        let tag = (language ?? "").split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if multiByteLanguages.contains(tag) { return nil }
        let isNonLatin = nonLatin || looksNonLatin(bytes) == true
        if let page = languagePages[tag] { return page.isLatin && isNonLatin ? nil : page }
        if isNonLatin { return nil }
        if icelandicLanguages.contains(tag) { return .western1252 }
        return bytes.contains(where: turkishOnlyBytes.contains) ? .turkish1254 : .western1252
    }

    static func decode<Bytes: Collection>(_ bytes: Bytes, page: Page) -> String? where Bytes.Element == UInt8 {
        switch page {
        case .western1252, .turkish1254:
            var scalars = String.UnicodeScalarView()
            for byte in bytes {
                if page == .turkish1254, let letter = turkishLetters[byte] { scalars.append(letter) }
                else if (0x80...0x9F).contains(byte) { scalars.append(windowsC1[Int(byte) - 0x80]) }
                else { scalars.append(Unicode.Scalar(byte)) }
            }
            return String(scalars)
        default: return String(bytes: Array(bytes), encoding: foundationEncoding(page))
        }
    }

    private static func foundationEncoding(_ page: Page) -> String.Encoding {
        func cf(_ e: CFStringEncodings) -> String.Encoding { String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(e.rawValue))) }
        switch page {
        case .centralEuropean1250: return .windowsCP1250; case .cyrillic1251: return .windowsCP1251
        case .greek1253: return .windowsCP1253; case .hebrew1255: return cf(.windowsHebrew)
        case .arabic1256: return cf(.windowsArabic); case .baltic1257: return cf(.windowsBalticRim)
        case .vietnamese1258: return cf(.windowsVietnamese); case .thai874: return cf(.dosThai)
        case .western1252: return .windowsCP1252; case .turkish1254: return .windowsCP1254
        }
    }

    static func utf8Payload<Bytes: Collection>(_ bytes: Bytes, language: String?) -> [UInt8]? where Bytes.Element == UInt8 {
        var r = Reader(language: language); return r.utf8Payload(bytes)
    }
    static func isPlainText(_ codecID: AVCodecID) -> Bool { plainTextCodecs.contains(codecID) }

    static func decode(_ payload: [UInt8], as pkt: UnsafePointer<AVPacket>, ctx: UnsafeMutablePointer<AVCodecContext>,
                       sub: UnsafeMutablePointer<AVSubtitle>, gotSub: UnsafeMutablePointer<Int32>) -> Int32 {
        var buffer = payload
        buffer.append(contentsOf: repeatElement(0, count: Int(AV_INPUT_BUFFER_PADDING_SIZE)))
        return buffer.withUnsafeMutableBufferPointer { bytes -> Int32 in
            var temp = AVPacket()
            temp.data = bytes.baseAddress; temp.size = Int32(payload.count)
            temp.pts = pkt.pointee.pts; temp.dts = pkt.pointee.dts; temp.duration = pkt.pointee.duration
            temp.stream_index = pkt.pointee.stream_index; temp.flags = pkt.pointee.flags
            return avcodec_decode_subtitle2(ctx, sub, gotSub, &temp)
        }
    }

    static func declaredLanguage(of stream: UnsafePointer<AVStream>) -> String? {
        av_dict_get(stream.pointee.metadata, "language", nil, 0).map { String(cString: $0.pointee.value) }
    }
}

// MARK: - WebVTT Builder & Cue Settings

enum WebVTTBuilder {
    static func body(cues: [(start: Double, end: Double, text: String)], timestampAnchorSeconds: Double? = nil) -> String {
        var out = "WEBVTT\n" + (timestampAnchorSeconds.map { timestampMap(anchorSeconds: $0) + "\n" } ?? "") + "\n"
        appendCues(cues, offset: 0, to: &out); return out
    }

    static func segment(cues: [(start: Double, end: Double, text: String)], segmentStart: Double = 0, relativeToStart: Bool = false) -> String {
        var out = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n\n"
        appendCues(cues, offset: relativeToStart ? segmentStart : 0, to: &out); return out
    }

    static func timestampMap(anchorSeconds: Double) -> String {
        guard anchorSeconds.isFinite else { return "X-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000" }
        guard anchorSeconds >= 0 else { return "X-TIMESTAMP-MAP=MPEGTS:0,LOCAL:\(timestamp(-anchorSeconds))" }
        let ticks = Int64((anchorSeconds * 90_000).rounded().truncatingRemainder(dividingBy: 8_589_934_592))
        return "X-TIMESTAMP-MAP=MPEGTS:\(ticks),LOCAL:00:00:00.000"
    }

    private static func appendCues(_ cues: [(start: Double, end: Double, text: String)], offset: Double, to out: inout String) {
        for cue in cues {
            let text = MovTextSampleBuilder.sanitize(cue.text)
            if text.isEmpty { continue }
            let s = max(0, cue.start - offset), e = max(s, cue.end - offset)
            out += "\(timestamp(s)) --> \(timestamp(e))\n\(text)\n\n"
        }
    }

    private static func timestamp(_ seconds: Double) -> String {
        let total = max(0, SourceTimestampBounds.clampedSeconds(seconds)), whole = Int(total)
        return String(format: "%02d:%02d:%02d.%03d", whole / 3600, (whole % 3600) / 60, whole % 60, min(999, Int((total - Double(whole)) * 1000.0 + 0.5)))
    }
}

enum WebVTTCueSettings {
    static func placement(fromSettings settings: String) -> SubtitleTextPlacement? {
        var column: Int?, row: Int?, lineFraction: Double?, positionFraction: Double?, sawPlacement = false
        for field in settings.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            let parts = field.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let value = String(parts[1])
            switch parts[0].lowercased() {
            case "vertical": if value == "rl" || value == "lr" { return nil }
            case "align": guard let c = Self.column(forAlign: value) else { continue }; column = c; sawPlacement = true
            case "line":
                let fields = value.split(separator: ",", omittingEmptySubsequences: false)
                guard let first = fields.first else { continue }
                if first.hasSuffix("%") { guard let f = Self.fraction(String(first)) else { continue }; lineFraction = f; row = f >= 0.5 ? 0 : 2 }
                else if let n = Int(first) { row = n < 0 ? 0 : 2 } else { continue }
                if fields.count > 1, let explicit = Self.row(forLineAlign: String(fields[1])) { row = explicit }
                sawPlacement = true
            case "position": guard let f = Self.fraction(String(value.split(separator: ",", omittingEmptySubsequences: false).first ?? "")) else { continue }; positionFraction = f; sawPlacement = true
            default: continue
            }
        }
        guard sawPlacement else { return nil }
        let c = column ?? 1, r = row ?? 0
        return SubtitleTextPlacement(alignment: r * 3 + c + 1, position: lineFraction.map { CGPoint(x: positionFraction ?? [0.0, 0.5, 1.0][c], y: $0) })
    }

    static func settings(onPacket packet: UnsafePointer<AVPacket>) -> String? {
        var size = 0
        guard let raw = av_packet_get_side_data(packet, AV_PKT_DATA_WEBVTT_SETTINGS, &size), size > 0 else { return nil }
        return String(bytes: UnsafeRawBufferPointer(start: raw, count: size), encoding: .utf8)
    }
    static func placement(onPacket packet: UnsafePointer<AVPacket>) -> SubtitleTextPlacement? { settings(onPacket: packet).flatMap(placement(fromSettings:)) }

    @discardableResult
    static func attach(settings: String, to packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        var bytes = Array(settings.utf8)
        guard !bytes.isEmpty, let buf = av_packet_new_side_data(packet, AV_PKT_DATA_WEBVTT_SETTINGS, bytes.count) else { return false }
        _ = memcpy(buf, &bytes, bytes.count); return true
    }

    private static func column(forAlign value: String) -> Int? {
        switch value.lowercased() { case "start", "left": return 0; case "center", "centre", "middle": return 1; case "end", "right": return 2; default: return nil }
    }
    private static func row(forLineAlign value: String) -> Int? {
        switch value.lowercased() { case "start": return 2; case "center", "centre", "middle": return 1; case "end": return 0; default: return nil }
    }
    private static func fraction(_ value: String) -> Double? {
        guard value.hasSuffix("%"), let p = Double(value.dropLast()) else { return nil }
        return min(1.0, max(0.0, p / 100.0))
    }
}

// MARK: - Live WebVTT Segment Parser & Incremental Index

struct WebVTTSegment: Equatable {
    struct Cue: Equatable { let start: Double, end: Double, text: String }
    let anchorLocalSeconds: Double, anchorMPEGTS90k: Int64, cues: [Cue]
}

enum WebVTTSegmentParser {
    private static let joinTolerance = 0.25
    static let maxCuesPerSegment = 4096

    /// Incremental text-keyed index merging each segment in O(segment cues) and pruning leading cues without rebuilds.
    struct Index: Sendable {
        private(set) var cues: [SubtitleCue] = []
        private var indicesByText: [String: [Int]] = [:], baseOffset = 0

        init(_ initial: [SubtitleCue] = []) {
            cues = initial
            for (i, cue) in initial.enumerated() { if case .text(let t) = cue.body { indicesByText[t, default: []].append(i) } }
        }

        mutating func merge(_ adding: [SubtitleCue]) {
            for cue in adding {
                guard case .text(let text) = cue.body else { continue }
                var matched: Int?
                if let bucket = indicesByText[text] {
                    for absIdx in bucket {
                        let i = absIdx - baseOffset
                        guard i >= 0, i < cues.count else { continue }
                        let c = cues[i]
                        if cue.startTime <= c.endTime + joinTolerance, cue.endTime >= c.startTime - joinTolerance { matched = i; break }
                    }
                }
                if let i = matched {
                    let old = cues[i]
                    cues[i] = SubtitleCue(id: old.id, startTime: min(old.startTime, cue.startTime), endTime: max(old.endTime, cue.endTime), body: old.body, placement: old.placement)
                } else { indicesByText[text, default: []].append(baseOffset + cues.count); cues.append(cue) }
            }
        }

        mutating func prune(olderThan horizon: Double, maxCount: Int) {
            var prefixDrop = 0, hasInterior = false
            if horizon > 0 {
                while prefixDrop < cues.count && cues[prefixDrop].endTime < horizon { prefixDrop += 1 }
                for i in prefixDrop..<cues.count where cues[i].endTime < horizon { hasInterior = true; break }
            }
            if hasInterior {
                var kept = cues.filter { $0.endTime >= horizon }
                if kept.count > maxCount { kept = Array(kept.suffix(maxCount)) }
                self = Index(kept); return
            }
            let totalDrop = prefixDrop + max(0, (cues.count - prefixDrop) - maxCount)
            guard totalDrop > 0 else { return }
            let n = min(totalDrop, cues.count), cutoff = baseOffset + n
            for i in 0..<n {
                if case .text(let text) = cues[i].body, var bucket = indicesByText[text] {
                    bucket.removeAll { $0 < cutoff }; indicesByText[text] = bucket.isEmpty ? nil : bucket
                }
            }
            cues.removeFirst(n); baseOffset = cutoff
        }

        mutating func reset() { cues.removeAll(keepingCapacity: true); indicesByText.removeAll(keepingCapacity: true); baseOffset = 0 }
    }

    static func parse(_ text: String) -> WebVTTSegment? {
        let lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
        guard lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.hasPrefix("WEBVTT") == true,
              let mapLine = lines.first(where: { $0.hasPrefix("X-TIMESTAMP-MAP") }),
              let anchor = parseTimestampMap(mapLine) else { return nil }
        var cues: [WebVTTSegment.Cue] = [], index = 0
        while index < lines.count {
            defer { index += 1 }
            let line = lines[index]
            guard let arrow = line.range(of: "-->") else { continue }
            let startText = String(line[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
            let endText = String(line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).first ?? "")
            guard let start = parseTimestamp(startText), let end = parseTimestamp(endText) else { continue }
            var body: [Substring] = [], cursor = index + 1
            while cursor < lines.count, !lines[cursor].trimmingCharacters(in: .whitespaces).isEmpty { body.append(lines[cursor]); cursor += 1 }
            index = cursor
            let joined = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { cues.append(.init(start: start, end: end, text: joined)); if cues.count >= maxCuesPerSegment { break } }
        }
        return WebVTTSegment(anchorLocalSeconds: anchor.local, anchorMPEGTS90k: anchor.mpegts, cues: cues)
    }

    static func cues(from segment: WebVTTSegment, segmentWallStart: Date, segmentDuration: Double,
                     anchorWall: Date, anchorEngineTime: Double, nextID: inout Int) -> [SubtitleCue] {
        let segStart = anchorEngineTime + segmentWallStart.timeIntervalSince(anchorWall), grid = segmentDuration > 0 ? segmentDuration : 1
        return segment.cues.map { cue in
            let start = segStart + min(max(cue.start - (cue.start / grid).rounded(.down) * grid, 0), grid)
            let id = nextID; nextID += 1
            return SubtitleCue(id: id, startTime: start, endTime: start + (cue.end - cue.start), body: .text(cue.text))
        }
    }

    static func merged(into existing: [SubtitleCue], adding: [SubtitleCue], nextID: inout Int) -> [SubtitleCue] {
        var idx = Index(existing); idx.merge(adding); return idx.cues
    }

    private static func parseTimestampMap(_ line: Substring) -> (local: Double, mpegts: Int64)? {
        var local: Double?, mpegts: Int64?
        for field in line.dropFirst(15).drop(while: { $0 == "=" }).split(separator: ",") {
            let t = field.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("LOCAL:") { local = parseTimestamp(String(t.dropFirst(6))) }
            else if t.hasPrefix("MPEGTS:") { mpegts = Int64(t.dropFirst(7).trimmingCharacters(in: .whitespaces)) }
        }
        guard let local, let mpegts else { return nil }
        return (local, mpegts)
    }

    private static func parseTimestamp(_ text: String) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let values = parts.compactMap { Double($0.replacingOccurrences(of: ",", with: ".")) }
        guard values.count == parts.count, values.allSatisfy({ $0.isFinite && $0.sign == .plus }) else { return nil }
        let seconds = parts.count == 3 ? values[0] * 3600 + values[1] * 60 + values[2] : values[0] * 60 + values[1]
        return seconds.isFinite ? seconds : nil
    }
}
