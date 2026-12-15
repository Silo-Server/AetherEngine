import Foundation

/// On-demand MPEG-DASH MPD parser (single static Period, `SegmentBase` addressing, #859).
struct DASHManifest: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case video, audio, text, other }
    struct SegmentBase: Equatable, Sendable { var initialization: ClosedRange<Int64>, index: ClosedRange<Int64> }

    enum Unplayable: Equatable, Sendable, CustomStringConvertible {
        case encrypted, segmentTemplate, segmentList, noSegmentIndex, separateInitializationFile
        var description: String {
            switch self {
            case .encrypted: "it is encrypted (ContentProtection)"
            case .segmentTemplate: "it is addressed by SegmentTemplate"
            case .segmentList: "it is addressed by SegmentList"
            case .noSegmentIndex: "its SegmentBase names no indexRange"
            case .separateInitializationFile: "its initialization segment is a separate file"
            }
        }
    }

    struct Representation: Equatable, Sendable {
        var id: String, kind: Kind, mimeType: String?, codecs: String?, bandwidth: Int
        var width: Int?, height: Int?, language: String?, label: String?, url: URL
        var segmentBase: SegmentBase?, unplayable: Unplayable?
    }
    struct AdaptationSet: Equatable, Sendable { var kind: Kind, representations: [Representation] }

    var isDynamic: Bool, periodCount: Int, durationSeconds: Double?, adaptationSets: [AdaptationSet], baseURL: URL? = nil
    static let maxAudioRepresentations = 16 // audit NET-204

    func selectRepresentations() throws -> [Representation] {
        if isDynamic { throw DASHSourceError.liveManifest }
        if periodCount != 1 { throw DASHSourceError.periodCount(periodCount) }
        func best(_ set: AdaptationSet) -> Representation? { set.representations.filter { $0.unplayable == nil }.max { $0.bandwidth < $1.bandwidth } }
        let videoSets = adaptationSets.filter { $0.kind == .video }, audioSets = adaptationSets.filter { $0.kind == .audio }
        let video = videoSets.compactMap(best).max { $0.bandwidth < $1.bandwidth }
        let audio = Array(audioSets.compactMap(best).prefix(Self.maxAudioRepresentations))
        if !videoSets.isEmpty, video == nil { throw DASHSourceError.noPlayableRepresentation(Self.refusal(videoSets, kind: "video")) }
        if video == nil, audio.isEmpty {
            throw DASHSourceError.noPlayableRepresentation(audioSets.isEmpty ? "the manifest has no video or audio adaptation set" : Self.refusal(audioSets, kind: "audio"))
        }
        return (video.map { [$0] } ?? []) + audio
    }

    private static func refusal(_ sets: [AdaptationSet], kind: String) -> String {
        "no \(kind) representation is playable: " + Set(sets.flatMap(\.representations).compactMap { $0.unplayable?.description }).sorted().joined(separator: ", ")
    }
}

enum DASHSourceError: Error, Equatable, CustomStringConvertible {
    case notAManifest, malformedManifest(String), manifestTooLarge(Int), liveManifest, periodCount(Int)
    case noPlayableRepresentation(String), malformedIndex(String), malformedInitialization(String)
    case tooManySubsegments(Int), representationUnreachable(String), manifestUnreadable(String), cancelled

    var description: String {
        switch self {
        case .notAManifest: "DASH: the body is not an MPD"
        case .malformedManifest(let why): "DASH: the MPD does not parse (\(why))"
        case .manifestTooLarge(let bytes): "DASH: the MPD is larger than the \(bytes) byte bound"
        case .liveManifest: "DASH: live (type=\"dynamic\") manifests are not supported"
        case .periodCount(let n): "DASH: only single-Period manifests are supported (this one has \(n))"
        case .noPlayableRepresentation(let why): "DASH: \(why)"
        case .malformedIndex(let why): "DASH: the segment index does not parse (\(why))"
        case .malformedInitialization(let why): "DASH: the initialization segment does not parse (\(why))"
        case .tooManySubsegments(let n): "DASH: a representation has \(n) subsegments, more than one sidx can index"
        case .representationUnreachable(let why): "DASH: a representation could not be read (\(why))"
        case .manifestUnreadable(let why): "DASH: the MPD file could not be read (\(why))"
        case .cancelled: "DASH: the open was cancelled"
        }
    }
}

extension DASHManifest {
    static func bodyBeginsWithManifest(_ bytes: [UInt8]) -> Bool {
        var i = (bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) ? 3 : 0
        func skip(past term: [UInt8]) -> Bool {
            while i + term.count <= bytes.count { if Array(bytes[i..<(i + term.count)]) == term { i += term.count; return true }; i += 1 }
            return false
        }
        while true {
            while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
            guard i + 1 < bytes.count, bytes[i] == UInt8(ascii: "<") else { return false }
            if bytes[i + 1] == UInt8(ascii: "?") { guard skip(past: Array("?>".utf8)) else { return false } }
            else if bytes[i + 1] == UInt8(ascii: "!") { guard skip(past: Array("-->".utf8)) else { return false } }
            else { break }
        }
        i += 1; var name: [UInt8] = []
        while i < bytes.count, ![0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: ">"), UInt8(ascii: "/")].contains(bytes[i]) { name.append(bytes[i]); i += 1 }
        return (name.split(separator: UInt8(ascii: ":")).last.map(Array.init) ?? name) == Array("MPD".utf8)
    }

    static func parse(_ data: Data, manifestURL: URL) throws -> DASHManifest {
        let delegate = MPDParserDelegate(manifestURL: manifestURL), parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true; parser.shouldResolveExternalEntities = false; parser.delegate = delegate
        guard parser.parse() else {
            if let err = delegate.failure { throw err }
            throw DASHSourceError.malformedManifest(parser.parserError?.localizedDescription ?? "unknown XML error")
        }
        if let err = delegate.failure { throw err }
        guard delegate.sawRoot else { throw DASHSourceError.notAManifest }
        return delegate.manifest
    }

    static func parseDuration(_ text: String) -> Double? {
        var s = Substring(text.trimmingCharacters(in: .whitespaces))
        guard s.first == "P" else { return nil }
        s = s.dropFirst()
        var total = 0.0, inTime = false, number = "", saw = false
        for ch in s {
            switch ch {
            case "T": guard !inTime, number.isEmpty else { return nil }; inTime = true
            case "0"..."9", ".": number.append(ch)
            default:
                guard let v = Double(number), v.isFinite else { return nil }
                number = ""; saw = true
                switch (ch, inTime) {
                case ("D", false): total += v * 86_400; case ("H", true): total += v * 3_600
                case ("M", true): total += v * 60; case ("S", true): total += v
                default: return nil
                }
            }
        }
        return (number.isEmpty && saw && total.isFinite && total <= MediaDurationCeiling.seconds) ? total : nil
    }

    static func parseByteRange(_ text: String) -> ClosedRange<Int64>? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let first = Int64(parts[0]), let last = Int64(parts[1]),
              first >= 0, last >= first, last - first < DASHSourceOpener.maxHeadBytes else { return nil }
        return first...last
    }
}

private final class MPDParserDelegate: NSObject, XMLParserDelegate {
    private struct SegmentInfo { var indexRange: ClosedRange<Int64>?, initialization: ClosedRange<Int64>?; var initializationHasSourceURL = false }
    private struct Level {
        var baseURL: String?, mimeType: String?, codecs: String?, contentType: String?, language: String?, label: String?
        var segment: SegmentInfo?, hasTemplate = false, hasList = false, isProtected = false
    }
    let manifestURL: URL
    var manifest = DASHManifest(isDynamic: false, periodCount: 0, durationSeconds: nil, adaptationSets: []), failure: DASHSourceError?, sawRoot = false
    private var mpd = Level(), period = Level(), adaptation = Level(), representation = Level()
    private var adaptationAttributes: [String: String] = [:], representationAttributes: [String: String] = [:]
    private var adaptationComponents: [String] = [], representations: [DASHManifest.Representation] = []
    private var inRepresentation = false, inAdaptation = false, inPeriod = false, stack: [String] = [], text = ""

    init(manifestURL: URL) { self.manifestURL = manifestURL }

    private func withCurrentLevel(_ body: (inout Level) -> Void) {
        if inRepresentation { body(&representation) } else if inAdaptation { body(&adaptation) }
        else if inPeriod { body(&period) } else { body(&mpd) }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        defer { stack.append(name); text = "" }
        if stack.isEmpty {
            guard name == "MPD" else { failure = .notAManifest; parser.abortParsing(); return }
            sawRoot = true; manifest.isDynamic = attributes["type"] == "dynamic"
            manifest.durationSeconds = attributes["mediaPresentationDuration"].flatMap(DASHManifest.parseDuration); return
        }
        switch name {
        case "Period":
            inPeriod = true; period = Level(); manifest.periodCount += 1
            if manifest.durationSeconds == nil { manifest.durationSeconds = attributes["duration"].flatMap(DASHManifest.parseDuration) }
        case "AdaptationSet" where inPeriod:
            inAdaptation = true; adaptation = Level()
            adaptation.mimeType = attributes["mimeType"]; adaptation.codecs = attributes["codecs"]
            adaptation.contentType = attributes["contentType"]; adaptation.language = attributes["lang"]
            adaptationAttributes = attributes; adaptationComponents = []; representations = []
        case "ContentComponent" where inAdaptation && !inRepresentation:
            if let type = attributes["contentType"] { adaptationComponents.append(type) }
        case "Representation" where inAdaptation:
            inRepresentation = true; representation = Level()
            representation.mimeType = attributes["mimeType"]; representation.codecs = attributes["codecs"]
            representation.language = attributes["lang"]; representationAttributes = attributes
        case "SegmentBase":
            withCurrentLevel { $0.segment = SegmentInfo(indexRange: attributes["indexRange"].flatMap(DASHManifest.parseByteRange)) }
        case "Initialization" where stack.last == "SegmentBase":
            withCurrentLevel {
                $0.segment?.initialization = attributes["range"].flatMap(DASHManifest.parseByteRange)
                if attributes["sourceURL"] != nil { $0.segment?.initializationHasSourceURL = true }
            }
        case "SegmentTemplate": withCurrentLevel { $0.hasTemplate = true }
        case "SegmentList": withCurrentLevel { $0.hasList = true }
        case "ContentProtection": withCurrentLevel { $0.isProtected = true }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = stack.popLast() ?? elementName, value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        switch name {
        case "BaseURL":
            withCurrentLevel { if $0.baseURL == nil, !value.isEmpty { $0.baseURL = value } }
            if !inPeriod, manifest.baseURL == nil, !value.isEmpty { manifest.baseURL = URL(string: value, relativeTo: manifestURL)?.absoluteURL }
        case "Label" where inAdaptation && !inRepresentation:
            if adaptation.label == nil, !value.isEmpty { adaptation.label = value }
        case "Representation" where inRepresentation:
            inRepresentation = false; if let built = buildRepresentation() { representations.append(built) }
        case "AdaptationSet" where inAdaptation:
            inAdaptation = false
            let kinds = Set(representations.map(\.kind))
            let kind = kinds.count == 1 ? kinds.first! : Self.kind(
                contentType: adaptation.contentType ?? (adaptationComponents.count == 1 ? adaptationComponents[0] : nil),
                mimeType: adaptation.mimeType, codecs: adaptation.codecs)
            manifest.adaptationSets.append(.init(kind: kind, representations: representations))
        case "Period": inPeriod = false
        default: break
        }
    }

    static func kind(contentType: String?, mimeType: String?, codecs: String?) -> DASHManifest.Kind {
        switch contentType?.lowercased() {
        case "video": return .video; case "audio": return .audio; case "text": return .text
        case .some: return .other; case nil: break
        }
        if let mime = mimeType?.lowercased() {
            if mime.hasPrefix("video/") { return .video }; if mime.hasPrefix("audio/") { return .audio }
            if mime.hasPrefix("text/") || mime.hasPrefix("image/") { return mime.hasPrefix("text/") ? .text : .other }
        }
        let family = (codecs?.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "")
            .split(separator: ".").first.map(String.init) ?? ""
        if ["avc1", "avc3", "hvc1", "hev1", "dvh1", "dvhe", "av01", "vp09", "vp08"].contains(family) { return .video }
        if ["mp4a", "ac-3", "ec-3", "ac-4", "opus", "flac", "alac", "dtsc", "dtsh", "dtsl", "dtse", "mha1", "mhm1"].contains(family) { return .audio }
        return ["stpp", "wvtt", "tx3g"].contains(family) ? .text : .other
    }

    private func buildRepresentation() -> DASHManifest.Representation? {
        let attrs = representationAttributes, levels = [representation, adaptation, period, mpd]
        let mimeType = representation.mimeType ?? adaptation.mimeType, codecs = representation.codecs ?? adaptation.codecs
        let kind = Self.kind(contentType: adaptation.contentType ?? (adaptationComponents.count == 1 ? adaptationComponents[0] : nil),
                             mimeType: mimeType, codecs: codecs)
        var base: URL? = manifestURL
        for level in levels.reversed() where level.baseURL != nil { base = URL(string: level.baseURL!, relativeTo: base)?.absoluteURL }
        guard let url = base, url != manifestURL else { return nil }
        var unplayable: DASHManifest.Unplayable? = .noSegmentIndex, segmentBase: DASHManifest.SegmentBase?
        for level in levels {
            if let seg = level.segment {
                if seg.initializationHasSourceURL { unplayable = .separateInitializationFile }
                else if let index = seg.indexRange, let initRange = seg.initialization ?? (index.lowerBound > 0 ? 0...(index.lowerBound - 1) : nil) {
                    segmentBase = .init(initialization: initRange, index: index); unplayable = nil
                }
                break
            }
            if level.hasTemplate { unplayable = .segmentTemplate; break }
            if level.hasList { unplayable = .segmentList; break }
        }
        if levels.contains(where: \.isProtected) { unplayable = .encrypted; segmentBase = nil }
        func integer(_ k: String) -> Int? { (attrs[k] ?? adaptationAttributes[k]).flatMap(Int.init) }
        return DASHManifest.Representation(
            id: attrs["id"] ?? "", kind: kind, mimeType: mimeType, codecs: codecs,
            bandwidth: attrs["bandwidth"].flatMap(Int.init) ?? 0, width: integer("width"), height: integer("height"),
            language: representation.language ?? adaptation.language, label: adaptation.label,
            url: url, segmentBase: segmentBase, unplayable: unplayable)
    }
}
