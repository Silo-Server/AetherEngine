import Foundation

/// Host-registered external subtitle file (AetherEngine#88). Registered via
/// `LoadOptions.externalSubtitles` (load time, eligible for the native WebVTT rendition / PiP) or
/// `AetherEngine.addExternalSubtitleTrack` (any time, host overlay only). Appears in
/// `engine.$subtitleTracks` as a `TrackInfo` with a synthetic id
/// (`AetherEngine.externalSubtitleTrackIDBase` + registration ordinal) and `isExternal == true`,
/// selectable through the same `selectSubtitleTrack(index:)` as embedded streams.
public struct ExternalSubtitleTrack: Sendable, Equatable {
    var preparationPolicy: ExternalSubtitlePreparationPolicy? = nil

    public var url: URL
    public var name: String?
    /// BCP-47 / ISO 639 code, same convention as `TrackInfo.language`.
    public var language: String?
    public var isForced: Bool
    public var isHearingImpaired: Bool
    public var isDefault: Bool
    /// nil inherits `LoadOptions.httpHeaders` only for a same-origin URL, so a third-party host never sees the media's auth.
    public var httpHeaders: [String: String]?
    /// Complete headers resolved before every HTTP request and redirect, including reselection,
    /// secondary decoding and native store fill. Overrides track/load static headers when present.
    /// Nil keeps static behavior; it does not inherit `LoadOptions.httpRequestAuthorization`.
    /// Provider equality is identity; rotating its credentials leaves this track registered.
    public var httpRequestAuthorization: HTTPRequestAuthorization?
    /// File-extension override ("srt", "ass", "vtt", "ssa") for URLs whose path hides the format.
    public var formatHint: String?
    /// Absolute `AVStream` index of the subtitle stream to decode inside the container at `url`
    /// (#266), for URLs that are containers holding several subtitle streams: register one track
    /// per stream, each with its own index. nil decodes the container's first subtitle stream.
    /// An index that is out of range or names a non-subtitle stream fails the decode instead of
    /// falling back, which would be indistinguishable from leaving it nil.
    ///
    /// This indexes the container at `url`, NOT the played media: it is unrelated to the embedded
    /// stream indices that `TrackInfo.id` carries for the main demuxer.
    public var sourceStreamIndex: Int32?
    /// Original-movie seconds removed from the played media by an upstream
    /// remux. Native PiP/AirPlay renditions subtract this from external cues;
    /// host overlay cues keep their original timestamps. Defaults to zero.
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

    /// libavcodec decoder name for `TrackInfo.codec`, so host codec checks (ASS styling, text/bitmap
    /// classification) treat external tracks like embedded ones. A `.sup` is a PGS bitmap sidecar
    /// (#921): labelled "subrip" it joined the text renditions and missed the bitmap OCR path.
    /// Unknown formats fall back to "subrip"; `SubtitleDecoder.decodeFile` sniffs the real format
    /// at decode time anyway.
    public static func codecName(url: URL, formatHint: String?) -> String {
        let ext = (formatHint ?? url.pathExtension).lowercased()
        switch ext {
        case "srt", "subrip": return "subrip"
        case "ass", "ssa": return "ass"
        case "vtt", "webvtt": return "webvtt"
        case "sup": return "pgssub"
        default: return "subrip"
        }
    }

    /// Text formats the engine can turn into a WebVTT rendition (#316). `codecName` falls back to
    /// subrip for anything it does not recognise, which is a fine host label but would promise a
    /// rendition for a bitmap sidecar it cannot name; those stay on the overlay (and Phase D's OCR).
    var isTextFormat: Bool {
        ["srt", "subrip", "ass", "ssa", "vtt", "webvtt"]
            .contains((formatHint ?? url.pathExtension).lowercased())
    }

    /// Whether a decode reads this track with one unranged GET (`SubtitleDecoder.decodeFile`'s
    /// `sequentialSource`): a text file is read front to back, while anything else, a container
    /// or an unknown format, may need to seek. A track that names a `sourceStreamIndex` addresses a
    /// container, whatever its hint says.
    var readsSequentially: Bool { isTextFormat && sourceStreamIndex == nil }

    /// Bitmap subtitle formats a sidecar is known to carry by its hint or extension (#600). The text
    /// store fill keeps no image cues, so such a track never shares it. An unrecognised format, such
    /// as a container or an extensionless URL, may still hold text and is judged by what the fill
    /// decodes instead.
    var isKnownBitmapFormat: Bool {
        ["sup", "pgs", "pgssub", "hdmv_pgs_subtitle", "sub", "idx", "vobsub", "dvdsub", "dvd_subtitle",
         "dvbsub", "dvb_subtitle"]
            .contains((formatHint ?? url.pathExtension).lowercased())
    }

    func makeTrackInfo(id: Int, fallbackNumber: Int) -> TrackInfo {
        let resolvedName: String
        if let name, !name.isEmpty {
            resolvedName = name
        } else if let language, let localized = Locale.current.localizedString(forIdentifier: language) {
            resolvedName = localized
        } else {
            resolvedName = "External \(fallbackNumber)"
        }
        var info = TrackInfo(id: id, name: resolvedName,
                             codec: Self.codecName(url: url, formatHint: formatHint),
                             language: language, channels: 0, isDefault: isDefault,
                             isForced: isForced, isHearingImpaired: isHearingImpaired,
                             isExternal: true)
        if let name, !name.isEmpty { info.sourceTitle = name }
        return info
    }
}
