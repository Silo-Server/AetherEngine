import Foundation

/// Host-registered external subtitle file (AetherEngine#88).
public struct ExternalSubtitleTrack: Sendable, Equatable {
    var preparationPolicy: ExternalSubtitlePreparationPolicy? = nil

    public var url: URL
    public var name: String?
    public var language: String?
    public var isForced: Bool
    public var isHearingImpaired: Bool
    public var isDefault: Bool
    public var httpHeaders: [String: String]?
    public var httpRequestAuthorization: HTTPRequestAuthorization?
    public var formatHint: String?
    public var sourceStreamIndex: Int32?
    public var nativeTimelineOffsetSeconds: Double

    public init(url: URL, name: String? = nil, language: String? = nil,
                isForced: Bool = false, isHearingImpaired: Bool = false, isDefault: Bool = false,
                httpHeaders: [String: String]? = nil,
                httpRequestAuthorization: HTTPRequestAuthorization? = nil, formatHint: String? = nil,
                sourceStreamIndex: Int32? = nil, nativeTimelineOffsetSeconds: Double = 0) {
        self.nativeTimelineOffsetSeconds = nativeTimelineOffsetSeconds.isFinite ? nativeTimelineOffsetSeconds : 0
        self.sourceStreamIndex = sourceStreamIndex
        self.url = url
        self.name = name
        self.language = language
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isDefault = isDefault
        self.httpHeaders = httpHeaders
        self.httpRequestAuthorization = httpRequestAuthorization
        self.formatHint = formatHint
    }

    public static func codecName(url: URL, formatHint: String?) -> String {
        switch (formatHint ?? url.pathExtension).lowercased() {
        case "srt", "subrip": return "subrip"
        case "ass", "ssa": return "ass"
        case "vtt", "webvtt": return "webvtt"
        case "sup": return "pgssub"
        default: return "subrip"
        }
    }

    var isTextFormat: Bool {
        ["srt", "subrip", "ass", "ssa", "vtt", "webvtt"]
            .contains((formatHint ?? url.pathExtension).lowercased())
    }

    var readsSequentially: Bool { isTextFormat && sourceStreamIndex == nil }

    var isKnownBitmapFormat: Bool {
        ["sup", "pgs", "pgssub", "hdmv_pgs_subtitle", "sub", "idx", "vobsub", "dvdsub",
         "dvd_subtitle", "dvbsub", "dvb_subtitle"]
            .contains((formatHint ?? url.pathExtension).lowercased())
    }

    func makeTrackInfo(id: Int, fallbackNumber: Int) -> TrackInfo {
        let resolvedName: String
        if let name, !name.isEmpty { resolvedName = name }
        else if let language, let localized = Locale.current.localizedString(forIdentifier: language) { resolvedName = localized }
        else { resolvedName = "External \(fallbackNumber)" }
        var info = TrackInfo(id: id, name: resolvedName,
                             codec: Self.codecName(url: url, formatHint: formatHint),
                             language: language, channels: 0, isDefault: isDefault,
                             isForced: isForced, isHearingImpaired: isHearingImpaired,
                             isExternal: true)
        if let name, !name.isEmpty { info.sourceTitle = name }
        return info
    }
}
