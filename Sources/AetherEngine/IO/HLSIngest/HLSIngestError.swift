import Foundation

/// Finite diagnostics only; payload strings and playlist contents never become telemetry.
public enum HLSIngestDiagnosticReason: String, Sendable, CaseIterable {
    case missingEXTM3U = "missing_extm3u", missingTargetDuration = "missing_target_duration"
    case noSegments = "no_segments", noVariants = "no_variants", noUsableVariant = "no_usable_variant"
    case expectedMediaPlaylist = "expected_media_playlist", missingEndList = "missing_endlist"
    case invalidSegmentURI = "invalid_segment_uri", invalidMediaSequence = "invalid_media_sequence"
    case invalidTargetDuration = "invalid_target_duration", invalidSegmentDuration = "invalid_segment_duration"
    case invalidByteRange = "invalid_byte_range", durationLimitExceeded = "duration_limit_exceeded"
    case playlistSizeLimitExceeded = "playlist_size_limit_exceeded", playlistLineLimitExceeded = "playlist_line_limit_exceeded"
    case bodySizeLimitExceeded = "body_size_limit_exceeded", invalidPlaylistEncoding = "invalid_playlist_encoding"
    case invalidResponse = "invalid_response", httpResponseRefused = "http_response_refused"
    case playlistInvalid = "playlist_invalid_other", encryptionUnsupported = "encryption_unsupported"
    case invalidKeyURI = "invalid_key_uri", invalidKeyLength = "invalid_key_length"
    case keySizeLimitExceeded = "key_size_limit_exceeded", decryptionFailed = "decryption_failed"
    case segmentFormatUnsupported = "segment_format_unsupported", ingestStalled = "ingest_stalled"
    case demuxedAudioUnsupported = "demuxed_audio_unsupported"

    static let userInfoKey = "AetherHLSDiagnosticReason"

    static func preserved(in error: Error?) -> Self? {
        var next = error as NSError?
        for _ in 0..<6 {
            guard let cur = next else { break }
            if cur.domain == HLSIngestError.errorDomain, let code = cur.userInfo[userInfoKey] as? String,
               let reason = Self(rawValue: code) { return reason }
            next = cur.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }
}

/// Terminal errors from the HLS ingest. Hosts choose recovery or fallback from the failure kind.
public enum HLSIngestError: Error, Equatable, CustomStringConvertible, LocalizedError, CustomNSError {
    /// An HLS request was refused (playlist, segment, or AES key). Name and NSError code preserved.
    case playlistUnreachable(status: Int)
    case playlistInvalid(reason: String)
    /// SAMPLE-AES / SAMPLE-AES-CTR, keyless AES-128, or encrypted EXT-X-MAP without IV.
    case encryptedNotSupported
    /// AES-128 key fetch failed or CommonCrypto rejected key/IV/ciphertext.
    case segmentDecryptFailed(reason: String)
    /// Segment or EXT-X-MAP init section carriage is unsupported for this reader role.
    case unsupportedSegmentFormat
    case ingestStalled
    /// Demuxed audio rendition cannot be aligned or resolved without risking silent A/V desync.
    case demuxedAudioNotSupported

    public var description: String {
        switch self {
        case .playlistUnreachable(let s): "playlistUnreachable(\(s))"
        case .playlistInvalid(let r): "playlistInvalid(\(r))"
        case .encryptedNotSupported: "encryptedNotSupported"
        case .segmentDecryptFailed(let r): "segmentDecryptFailed(\(r))"
        case .unsupportedSegmentFormat: "unsupportedSegmentFormat"
        case .ingestStalled: "ingestStalled"
        case .demuxedAudioNotSupported: "demuxedAudioNotSupported"
        }
    }
    public var errorDescription: String? { description }
    public static var errorDomain: String { "AetherEngine.HLSIngestError" }
    public var errorCode: Int {
        switch self {
        case .playlistUnreachable: return 0; case .playlistInvalid: return 1; case .segmentDecryptFailed: return 2
        case .encryptedNotSupported: return 3; case .unsupportedSegmentFormat: return 4
        case .ingestStalled: return 5; case .demuxedAudioNotSupported: return 6
        }
    }
    public var errorUserInfo: [String: Any] {
        [NSLocalizedDescriptionKey: description, HLSIngestDiagnosticReason.userInfoKey: diagnosticReason.rawValue]
    }
    public var diagnosticReason: HLSIngestDiagnosticReason {
        switch self {
        case .playlistUnreachable(let s): return (100...599).contains(s) ? .httpResponseRefused : .invalidResponse
        case .playlistInvalid(let reason):
            switch reason {
            case "missing #EXTM3U": return .missingEXTM3U
            case "missing TARGETDURATION": return .missingTargetDuration
            case "no segments": return .noSegments
            case "master playlist without variants": return .noVariants
            case "no usable variant": return .noUsableVariant
            case "selected variant is not a media playlist", "expected media playlist on refresh": return .expectedMediaPlaylist
            case "finite VOD requires EXT-X-ENDLIST": return .missingEndList
            case "unresolvable segment URI", "EXT-X-MAP without URI": return .invalidSegmentURI
            case "media sequence out of range": return .invalidMediaSequence
            case "TARGETDURATION out of range": return .invalidTargetDuration
            case "timeline origin out of range": return .durationLimitExceeded
            case "timeline key tags exceed playlist budget": return .playlistSizeLimitExceeded
            case "EXTINF out of range", "segment duration must be positive": return .invalidSegmentDuration
            case "malformed BYTERANGE", "BYTERANGE out of range", "BYTERANGE offset undefined",
                 "byte range answered elsewhere", "byte range answered short", "byte range beyond the resource":
                return .invalidByteRange
            case "non-UTF8 playlist", "playlist is not bounded UTF-8", "rendition payload is not UTF-8":
                return .invalidPlaylistEncoding
            default:
                if reason.hasPrefix("playlist line exceeds ") { return .playlistLineLimitExceeded }
                if reason.hasPrefix("playlist exceeds ") { return .playlistSizeLimitExceeded }
                if reason == "segment body over its limit" || reason.hasPrefix("segment exceeds ") || reason.hasPrefix("body exceeds ") { return .bodySizeLimitExceeded }
                if reason.hasPrefix("program duration exceeds ") { return .durationLimitExceeded }
                return .playlistInvalid
            }
        case .encryptedNotSupported: return .encryptionUnsupported
        case .segmentDecryptFailed(let r):
            if r == "unresolvable key URI" { return .invalidKeyURI }
            if r.hasPrefix("key length ") { return .invalidKeyLength }
            if r.hasPrefix("key exceeds ") { return .keySizeLimitExceeded }
            return .decryptionFailed
        case .unsupportedSegmentFormat: return .segmentFormatUnsupported
        case .ingestStalled: return .ingestStalled
        case .demuxedAudioNotSupported: return .demuxedAudioUnsupported
        }
    }
}
