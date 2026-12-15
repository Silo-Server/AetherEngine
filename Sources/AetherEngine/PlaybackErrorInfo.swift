import Foundation

/// Stable classification token for a published `PlaybackState.error` (#376). Raw values are API.
public struct PlaybackErrorKind: RawRepresentable, Sendable, Equatable, Hashable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    // MARK: Load
    /// Source could not be opened, probed, or routed.
    public static let sourceOpenFailed = PlaybackErrorKind(rawValue: "sourceOpenFailed")
    /// Origin refused the request with an HTTP error status (401/403/404/5xx; `underlyingCode` is the status).
    public static let sourceRefused = PlaybackErrorKind(rawValue: "sourceRefused")
    /// TLS certificate trust failure before media arrived (`underlyingCode` is NSURLError -1200...-1206; AE#495).
    public static let sourceCertificateRejected = PlaybackErrorKind(rawValue: "sourceCertificateRejected")
    /// Origin returned fabricated byte ranges; reload with `LoadOptions.sequentialOrigin` (AE#958).
    public static let sourceFabricatesRanges = PlaybackErrorKind(rawValue: "sourceFabricatesRanges")
    /// Custom `IOReader` initial probe failed.
    public static let customSourceProbeFailed = PlaybackErrorKind(rawValue: "customSourceProbeFailed")
    /// HLS ingest cannot handle the source's segment or encryption layout.
    public static let hlsFormatUnsupported = PlaybackErrorKind(rawValue: "hlsFormatUnsupported")
    /// HLS ingest validation, decryption, or stall failure.
    public static let hlsIngestFailed = PlaybackErrorKind(rawValue: "hlsIngestFailed")
    /// Live probe exhausted its reconnect budget without opening.
    public static let liveSourceUnavailable = PlaybackErrorKind(rawValue: "liveSourceUnavailable")
    /// HLS playlist handed to the raw live path by a custom reader (AE#363).
    public static let hlsPlaylistOnRawLivePath = PlaybackErrorKind(rawValue: "hlsPlaylistOnRawLivePath")
    /// Dolby Vision with no compatible base layer on the software path.
    public static let dolbyVisionRequiresHardware = PlaybackErrorKind(rawValue: "dolbyVisionRequiresHardware")
    /// Demuxed-audio live source on a codec path that cannot carry one.
    public static let demuxedAudioLiveUnsupported = PlaybackErrorKind(rawValue: "demuxedAudioLiveUnsupported")
    /// CENC-encrypted MP4 loaded without `LoadOptions.decryption` keys (AE#1180).
    public static let encryptedWithoutKey = PlaybackErrorKind(rawValue: "encryptedWithoutKey")
    /// CENC samples failed to decode with the provided `LoadOptions.decryption` keys (AE#1180).
    public static let decryptionFailed = PlaybackErrorKind(rawValue: "decryptionFailed")

    static func decryptionKind(of error: any Error) -> PlaybackErrorKind? {
        switch error as? DemuxerError {
        case .encryptedWithoutKey?: return .encryptedWithoutKey
        case .decryptionFailed?: return .decryptionFailed
        default: return nil
        }
    }

    // MARK: Session
    /// `AVPlayerItem` reached `.failed`; `underlyingDomain`/`underlyingCode` classify it across locales.
    public static let nativeItemFailed = PlaybackErrorKind(rawValue: "nativeItemFailed")
    /// Remote-HLS bypass reached its readiness ceiling with no playable track (#334).
    public static let noPlayableTrackWithinBudget = PlaybackErrorKind(rawValue: "noPlayableTrackWithinBudget")
    /// AVPlayer rejected the served master playlist and media fallback was unavailable or spent (#98/#130).
    public static let masterPlaylistRejected = PlaybackErrorKind(rawValue: "masterPlaylistRejected")
    /// VOD source died without producing or exhausted its revive cap (#126/#169).
    public static let vodSourceFailed = PlaybackErrorKind(rawValue: "vodSourceFailed")
    /// Origin rate-limited requests (429/503/509; #377/#378).
    public static let sourceRateLimited = PlaybackErrorKind(rawValue: "sourceRateLimited")
    /// Software decode pipeline failed.
    public static let softwarePipelineFailed = PlaybackErrorKind(rawValue: "softwarePipelineFailed")
    /// Audio-only session failed.
    public static let audioSessionFailed = PlaybackErrorKind(rawValue: "audioSessionFailed")
    /// Background reload of the same source failed.
    public static let reloadFailed = PlaybackErrorKind(rawValue: "reloadFailed")
    /// Live reload never became ready.
    public static let liveReloadNeverReady = PlaybackErrorKind(rawValue: "liveReloadNeverReady")
    /// Audio-track switch failed.
    public static let audioTrackSwitchFailed = PlaybackErrorKind(rawValue: "audioTrackSwitchFailed")
    /// Audio bridge produced no encoded output so the first segment could not be cut (AE#396).
    public static let audioBridgeProducedNoOutput = PlaybackErrorKind(rawValue: "audioBridgeProducedNoOutput")
    /// Temporary volume holding the segment cache ran out of disk space.
    public static let storageExhausted = PlaybackErrorKind(rawValue: "storageExhausted")
}

/// Machine-readable companion to `PlaybackState.error` (#376). Assigned to `errorInfo` before `state` transitions to `.error`.
public struct PlaybackErrorInfo: Sendable, Equatable {
    public let kind: PlaybackErrorKind
    public let underlyingDomain: String?
    public let underlyingCode: Int?
    public let hlsDiagnosticReason: HLSIngestDiagnosticReason?
    public let ffmpegErrorCode: Int?
    public let message: String

    public init(
        kind: PlaybackErrorKind, message: String, underlyingDomain: String? = nil,
        underlyingCode: Int? = nil, hlsDiagnosticReason: HLSIngestDiagnosticReason? = nil,
        ffmpegErrorCode: Int? = nil
    ) {
        self.kind = kind
        self.message = message
        self.underlyingDomain = underlyingDomain
        self.underlyingCode = underlyingCode
        self.hlsDiagnosticReason = hlsDiagnosticReason
        self.ffmpegErrorCode = ffmpegErrorCode
    }

    init(kind: PlaybackErrorKind, message: String, underlying: Error?) {
        let nsError = underlying as NSError?
        self.init(
            kind: kind, message: message, underlyingDomain: nsError?.domain, underlyingCode: nsError?.code,
            hlsDiagnosticReason: .preserved(in: underlying),
            ffmpegErrorCode: DemuxerError.preservedFFmpegCode(in: underlying))
    }
}

extension AetherEngine {

    /// Single funnel publishing `.error` so `errorInfo` is always set before `state` (#376).
    @MainActor
    func publishError(_ info: PlaybackErrorInfo) {
        let caught = !isCustomSource && loadedURL.map {
            FabricatedRangeOrigins.caughtRecently($0, within: HLSVideoEngine.rateLimitVerdictWindowSeconds)
        } == true
        let info = Self.reclassifiedForFabricatedRanges(info, caught: caught)
        errorInfo = info
        publishNoDynamicRange()
        state = .error(info.message)
    }

    nonisolated static func reclassifiedForFabricatedRanges(_ info: PlaybackErrorInfo, caught: Bool) -> PlaybackErrorInfo {
        let generic: Set<PlaybackErrorKind> = [.sourceOpenFailed, .vodSourceFailed, .softwarePipelineFailed]
        guard caught, generic.contains(info.kind) else { return info }
        return PlaybackErrorInfo(kind: .sourceFabricatesRanges,
                                 message: "Source origin answers byte ranges with other bytes; load it with sequentialOrigin")
    }

    @MainActor
    func publishError(_ kind: PlaybackErrorKind, _ message: String) {
        publishError(PlaybackErrorInfo(kind: kind, message: message))
    }

    @MainActor
    func publishError(_ kind: PlaybackErrorKind, _ message: String, underlying: Error?) {
        publishError(PlaybackErrorInfo(kind: kind, message: message, underlying: underlying))
    }

    nonisolated static func hostFacingLoadError(_ error: Error) -> Error {
        guard let failure = error as? HLSVideoEngine.VODSourceFailure else { return error }
        switch failure.kind {
        case .encryptedWithoutKey: return AetherEngineError.encryptedWithoutKey
        case .decryptionFailed: return AetherEngineError.decryptionFailed
        default: return error
        }
    }

    @MainActor
    func publishLoadFailure(_ error: Error, isLiveStart: Bool = false, transportFailureCode: Int? = nil) {
        if let failure = error as? HLSVideoEngine.VODSourceFailure { publishError(failure.errorInfo); return }
        if let engineError = error as? AetherEngineError {
            switch engineError {
            case .encryptedWithoutKey: publishError(.encryptedWithoutKey, engineError.errorDescription ?? ""); return
            case .decryptionFailed: publishError(.decryptionFailed, engineError.errorDescription ?? ""); return
            default: break
            }
        }
        if let ingest = error as? HLSIngestError {
            switch ingest {
            case .playlistUnreachable(let status) where status > 0:
                publishLoadFailure(AVIOReaderError.httpStatus(status), isLiveStart: isLiveStart)
            case _ where isLiveStart:
                publishError(.liveSourceUnavailable, "Live source unavailable", underlying: ingest)
            case .encryptedNotSupported, .unsupportedSegmentFormat, .demuxedAudioNotSupported:
                publishError(.hlsFormatUnsupported, "HLS format unsupported", underlying: ingest)
            default:
                publishError(.hlsIngestFailed, "HLS ingest failed", underlying: ingest)
            }
            return
        }
        let tlsCode: Int?
        if let readerError = error as? AVIOReaderError, case .transportSecurityFailed(let code) = readerError {
            tlsCode = code
        } else {
            tlsCode = TransportSecurityFailure.code(in: error)
        }
        if let code = tlsCode {
            publishError(PlaybackErrorInfo(kind: .sourceCertificateRejected, message: TransportSecurityFailure.sentence(for: code),
                                           underlyingDomain: NSURLErrorDomain, underlyingCode: code))
            return
        }
        if let readerError = error as? AVIOReaderError, case .httpStatus(let status) = readerError {
            let kind: PlaybackErrorKind = AVIOReader.isRateLimitStatus(status) ? .sourceRateLimited : .sourceRefused
            publishError(PlaybackErrorInfo(kind: kind, message: "Failed to load: \(error.localizedDescription)", underlyingCode: status))
            return
        }
        if isLiveStart {
            if let code = SourceNetworkDiagnostics.urlErrorCode(error) ?? transportFailureCode {
                publishError(PlaybackErrorInfo(kind: .liveSourceUnavailable, message: "Live source unavailable",
                                               underlyingDomain: NSURLErrorDomain, underlyingCode: code))
            } else {
                publishError(.liveSourceUnavailable, "Live source unavailable", underlying: error)
            }
            return
        }
        publishError(.sourceOpenFailed, "Failed to load: \(error.localizedDescription)", underlying: error)
    }
}
