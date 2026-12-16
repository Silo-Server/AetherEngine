import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import os
import AetherLibavcodec
import AetherLibavutil

private func fourCCMacOSRoman(_ code: FourCharCode) -> String? {
    String(bytes: [UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF), UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)],
           encoding: .macOSRoman)
}

// MARK: - Format Detection (AE#168)

enum RemoteHLSFormatDetection {
    static let dvh1: FourCharCode = 0x64766831 // 'dvh1'
    static let dvhe: FourCharCode = 0x64766865 // 'dvhe'

    static func videoFormat(transferFunction: String?, videoSubType: FourCharCode?) -> VideoFormat {
        if let videoSubType, videoSubType == dvh1 || videoSubType == dvhe { return .dolbyVision }
        guard let transferFunction else { return .sdr }
        if transferFunction == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String { return .hdr10 }
        if transferFunction == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String { return .hlg }
        return .sdr
    }

    static func shouldApplyDisplayCriteria(format: VideoFormat, engineWritesCriteria: Bool) -> Bool {
        format != .sdr && engineWritesCriteria
    }

    private static let codecNamesBySubType: [FourCharCode: String] = [
        0x68766331: "hevc", 0x68657631: "hevc", 0x64766831: "hevc", 0x64766865: "hevc",
        0x61766331: "h264", 0x61766333: "h264", 0x64766176: "h264",
        0x61763031: "av1", 0x76703039: "vp9", 0x6D703476: "mpeg4",
    ]

    static func codecName(videoSubType: FourCharCode?) -> String? {
        guard let videoSubType else { return nil }
        return codecNamesBySubType[videoSubType] ?? fourCCMacOSRoman(videoSubType)
    }
}

// MARK: - Ingest Fallback & Readiness Deadline (AE#168, #293, #296, #334, #363, #1123, #1221)

enum RemoteHLSIngestFallback {
    enum Verdict: Equatable { case keepWaiting, disarm, fire }
    enum CarriageEvidence: Equatable { case pending, transportStreamHEVC, nativeCapable }

    struct Watchdog {
        let graceTicks: Int
        private(set) var ticksObserved = 0
        init(graceTicks: Int = 8) { self.graceTicks = graceTicks }

        func remainingGraceSeconds(tickInterval: Double) -> Double { Double(max(0, graceTicks - ticksObserved)) * tickInterval }

        mutating func tick(videoTrackCount: Int, presentsVideo: Bool = false, variantsAdvertiseVideo: Bool?,
                           carriageEvidence: CarriageEvidence = .pending) -> Verdict {
            if videoTrackCount > 0 || variantsAdvertiseVideo == false { return .disarm }
            if carriageEvidence == .transportStreamHEVC { return .fire }
            if presentsVideo { return .disarm }
            ticksObserved += 1
            guard ticksObserved >= graceTicks else { return .keepWaiting }
            return variantsAdvertiseVideo == true ? .fire : .disarm
        }
    }

    static func shouldRerouteOnSettledEvidence(carriageEvidence: CarriageEvidence, videoTrackCount: Int,
                                               armed: Bool, alreadyRejected: Bool) -> Bool {
        armed && !alreadyRejected && carriageEvidence == .transportStreamHEVC && videoTrackCount == 0
    }

    static func advertisesVideo(variantHasVideoAttributes: [Bool]) -> Bool? {
        variantHasVideoAttributes.isEmpty ? nil : variantHasVideoAttributes.contains(true)
    }

    static func isOriginRefusal(domain: String, code: Int) -> Bool {
        domain == NSURLErrorDomain && (code == NSURLErrorUserAuthenticationRequired || code == NSURLErrorNoPermissionsToReadFile)
    }

    static func shouldRerouteOnOriginRefusal(domain: String, code: Int, armed: Bool, alreadyRerouted: Bool) -> Bool {
        armed && !alreadyRerouted && isOriginRefusal(domain: domain, code: code)
    }

    static func shouldArm(isLive: Bool, fallbackEnabled: Bool) -> Bool { isLive && fallbackEnabled }

    static let fragmentedMP4OnlyVideoCodecs: Set<FourCharCode> = [0x68766331, 0x68657631, 0x64766831, 0x64766865, 0x61763031]

    static func shouldProbeCarriage(advertisesVideo: Bool?, advertisedVideoCodecs: [FourCharCode]) -> Bool {
        if advertisesVideo == false { return false }
        guard advertisesVideo == true, !advertisedVideoCodecs.isEmpty else { return true }
        return advertisesFragmentedMP4OnlyVideo(advertisedVideoCodecs)
    }

    static func advertisesFragmentedMP4OnlyVideo(_ advertisedVideoCodecs: [FourCharCode]) -> Bool {
        advertisedVideoCodecs.contains { fragmentedMP4OnlyVideoCodecs.contains($0) }
    }

    static func ingestFailureIsStreamShaped(_ error: Error) -> Bool {
        guard let engineError = error as? HLSVideoEngine.HLSVideoEngineError else { return false }
        switch engineError {
        case .openFailed(let reason): return reason == HLSVideoEngine.companionWithoutAudioReason
        case .noVideoStream, .unsupportedCodec, .unsupportedDVProfile: return true
        default: return false
        }
    }

    static func shouldRouteDirectlyToIngest(isLive: Bool, fallbackEnabled: Bool, verdictRemembered: Bool) -> Bool {
        shouldArm(isLive: isLive, fallbackEnabled: fallbackEnabled) && verdictRemembered
    }
}

struct RemoteHLSReadinessDeadline {
    enum Verdict: Equatable { case keepWaiting, disarm, fail }

    static let defaultBudgetSeconds: Double = 45
    static let maximumBudgetSeconds: Double = 3600

    static func resolvedBudgetSeconds(requested: Double?) -> Double {
        guard let requested, requested.isFinite else { return defaultBudgetSeconds }
        return min(max(requested, defaultBudgetSeconds), maximumBudgetSeconds)
    }

    let budgetTicks: Int
    private(set) var ticksObserved = 0

    init(budgetSeconds: Double = RemoteHLSReadinessDeadline.defaultBudgetSeconds, tickSeconds: Double) {
        self.budgetTicks = max(1, Int((budgetSeconds / tickSeconds).rounded()))
    }

    mutating func tick(isReady: Bool, carriageRerouted: Bool, hasFailed: Bool) -> Verdict {
        if isReady || carriageRerouted || hasFailed { return .disarm }
        ticksObserved += 1
        return ticksObserved >= budgetTicks ? .fail : .keepWaiting
    }

    static func failureMessage(budgetSeconds: Double) -> String {
        "The stream never became playable: AVFoundation built no track for it within "
            + "\(Int(budgetSeconds.rounded()))s and the source's carriage could not be identified."
    }
}

// MARK: - Media Selection & Live Playlist Cache (AE#154, #246, #316, #363, #678)

enum RemoteHLSMediaSelection {
    static let subtitleTrackIDBase = 200_000
    static let subtitleTrackIDRangeCount = 100_000
    static let playlistNameIdentifier = AVMetadataIdentifier(rawValue: "m3u8/NAME")

    struct LegibleOption: Sendable, Equatable {
        let displayName: String, extendedLanguageTag: String?
        let isDefault: Bool, isForced: Bool, isSDH: Bool
        var playlistName: String?

        init(displayName: String, extendedLanguageTag: String?, isDefault: Bool, isForced: Bool,
             isSDH: Bool, playlistName: String? = nil) {
            self.displayName = displayName; self.extendedLanguageTag = extendedLanguageTag
            self.isDefault = isDefault; self.isForced = isForced; self.isSDH = isSDH; self.playlistName = playlistName
        }
    }

    static func playlistName(of option: AVMediaSelectionOption) async -> String? {
        for item in option.commonMetadata where item.identifier == playlistNameIdentifier {
            if let value = try? await item.load(.stringValue) { return value }
        }
        return nil
    }

    static func injectionKey(_ option: LegibleOption) -> String { option.playlistName ?? option.displayName }

    static func injectedRenditionIndex(named name: String, in options: [LegibleOption]) -> Int? {
        options.firstIndex { injectionKey($0) == name }
    }

    static func shouldReroute(failure: Error?, isCustomSource: Bool) -> Bool {
        guard !isCustomSource, let err = failure as? AVIOReaderError, case .hlsPlaylistOnVODPath = err else { return false }
        return true
    }

    static func shouldRouteLiveOntoIngest(failure: Error?, isCustomSource: Bool) -> Bool {
        guard !isCustomSource, let err = failure as? AVIOReaderError, case .hlsPlaylistOnRawLivePath = err else { return false }
        return true
    }

    private static let knownPlaylists = OSAllocatedUnfairLock(initialState: [String]())
    private static let knownPlaylistCapacity = 512

    static func isKnownLivePlaylist(_ url: URL) -> Bool {
        ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) || knownPlaylists.withLock { $0.contains(url.absoluteString) }
    }

    static func noteLivePlaylist(_ url: URL) {
        let key = url.absoluteString
        knownPlaylists.withLock { urls in
            urls.removeAll { $0 == key }; urls.append(key)
            if urls.count > knownPlaylistCapacity { urls.removeFirst() }
        }
    }

    static func forgetKnownLivePlaylistsForTesting() { knownPlaylists.withLock { $0.removeAll() } }

    static func subtitleTrackInfos(from options: [LegibleOption], skippingNames: Set<String> = []) -> [TrackInfo] {
        options.enumerated().compactMap { i, option -> TrackInfo? in
            guard !skippingNames.contains(injectionKey(option)) else { return nil }
            return TrackInfo(
                id: subtitleTrackIDBase + i, name: option.displayName.isEmpty ? "Subtitle \(i + 1)" : option.displayName,
                codec: "webvtt", language: option.extendedLanguageTag,
                isDefault: option.isDefault, isForced: option.isForced,
                isHearingImpaired: option.isSDH, isNativelyRenderedSubtitle: true)
        }
    }

    static func mergedSubtitleTracks(existing: [TrackInfo], legible: [LegibleOption], injectedNames: Set<String> = []) -> [TrackInfo] {
        existing.filter(\.isExternal) + subtitleTrackInfos(from: legible, skippingNames: injectedNames)
    }

    static func ordinal(forTrackID id: Int) -> Int? {
        id >= subtitleTrackIDBase && id < subtitleTrackIDBase + subtitleTrackIDRangeCount ? id - subtitleTrackIDBase : nil
    }
}

// MARK: - Stream Description (delivered video/audio format back-mapping)

enum RemoteHLSStreamDescription {
    static let audioTrackIDBase = 400_000

    struct Video: Equatable, Sendable { let width: Int32, height: Int32, codecName: String?, format: VideoStreamFormat }
    struct CodecConfiguration: Equatable { let profileName: String?, pixelFormat: String?, bitDepth: Int? }
    struct AudioReading: Equatable, Sendable {
        let formatID: AudioFormatID, sampleRate: Double, channels: Int, bitsPerChannel: Int
        let carriesJOC: Bool, isEnabled: Bool, language: String?
    }

    static func video(from description: CMFormatDescription) -> Video? {
        guard CMFormatDescriptionGetMediaType(description) == kCMMediaType_Video else { return nil }
        let subType = CMFormatDescriptionGetMediaSubType(description)
        let dims = CMVideoFormatDescriptionGetDimensions(description)
        let ext = CMFormatDescriptionGetExtensions(description) as? [String: Any] ?? [:]
        return Video(width: dims.width, height: dims.height,
                     codecName: RemoteHLSFormatDetection.codecName(videoSubType: subType),
                     format: videoStreamFormat(extensions: ext))
    }

    static func videoStreamFormat(extensions ext: [String: Any]) -> VideoStreamFormat {
        let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
        let config = (atoms["avcC"] as? Data).flatMap(avcConfiguration) ?? (atoms["hvcC"] as? Data).flatMap(hevcConfiguration)
        let declaredDepth = (ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber)?.intValue
        let range = (ext[kCMFormatDescriptionExtension_FullRangeVideo as String] as? Bool).map { $0 ? "pc" : "tv" }
        return VideoStreamFormat(
            pixelFormat: config?.pixelFormat, bitDepth: config?.bitDepth ?? declaredDepth,
            colorPrimaries: (ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String).map(primariesName),
            transfer: (ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String).map(transferName),
            matrix: (ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String).map(matrixName),
            range: range, profile: config?.profileName)
    }

    static func primariesName(_ name: String) -> String { primariesNames[name] ?? name }
    static func transferName(_ name: String) -> String { transferNames[name] ?? name }
    static func matrixName(_ name: String) -> String { matrixNames[name] ?? name }

    private static let primariesNames: [String: String] = [
        kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String: "bt709", kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String: "bt2020",
        kCMFormatDescriptionColorPrimaries_EBU_3213 as String: "bt470bg", kCMFormatDescriptionColorPrimaries_SMPTE_C as String: "smpte170m",
        kCMFormatDescriptionColorPrimaries_P3_D65 as String: "smpte432", kCMFormatDescriptionColorPrimaries_DCI_P3 as String: "smpte431",
    ]
    private static let transferNames: [String: String] = [
        kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String: "bt709", kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String: "smpte2084",
        kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String: "arib-std-b67", kCMFormatDescriptionTransferFunction_ITU_R_2020 as String: "bt2020-10",
        kCMFormatDescriptionTransferFunction_SMPTE_240M_1995 as String: "smpte240m", kCMFormatDescriptionTransferFunction_Linear as String: "linear",
        kCMFormatDescriptionTransferFunction_sRGB as String: "iec61966-2-1",
    ]
    private static let matrixNames: [String: String] = [
        kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String: "bt709", kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4 as String: "smpte170m",
        kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String: "bt2020nc", kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995 as String: "smpte240m",
    ]

    static func avcConfiguration(_ record: Data) -> CodecConfiguration? {
        let b = [UInt8](record)
        guard b.count >= 7, b[0] == 1 else { return nil }
        let idc = Int32(b[1]), compat = b[2]
        var profile = idc
        if idc == 66, compat & 0x40 != 0 { profile |= 1 << 9 }
        if [110, 122, 244].contains(idc), compat & 0x10 != 0 { profile |= 1 << 11 }
        let highFamily: Set<Int32> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
        var chroma: Int? = nil, depth: Int? = nil
        if highFamily.contains(idc) {
            var i = 5, ok = true
            for mask: UInt8 in [0x1F, 0xFF] where ok && i < b.count {
                let count = Int(b[i] & mask); i += 1
                for _ in 0..<count {
                    guard i + 2 <= b.count else { ok = false; break }
                    i += 2 + (Int(b[i]) << 8 | Int(b[i + 1]))
                }
            }
            if ok, i + 2 <= b.count { chroma = Int(b[i] & 0x03); depth = Int(b[i + 1] & 0x07) + 8 }
            else if idc == 100 { chroma = 1; depth = 8 }
        } else {
            chroma = 1; depth = 8
        }
        return CodecConfiguration(profileName: VideoStreamFormat.profileName(codecID: AV_CODEC_ID_H264, profile: profile),
                                  pixelFormat: pixelFormatName(chroma: chroma, depth: depth), bitDepth: depth)
    }

    static func hevcConfiguration(_ record: Data) -> CodecConfiguration? {
        let b = [UInt8](record)
        guard b.count >= 23, b[0] == 1 else { return nil }
        let depth = Int(b[17] & 0x07) + 8
        return CodecConfiguration(profileName: VideoStreamFormat.profileName(codecID: AV_CODEC_ID_HEVC, profile: Int32(b[1] & 0x1F)),
                                  pixelFormat: pixelFormatName(chroma: Int(b[16] & 0x03), depth: depth), bitDepth: depth)
    }

    static func pixelFormatName(chroma: Int?, depth: Int?) -> String? {
        guard let chroma, let depth else { return nil }
        let bases = ["gray", "yuv420p", "yuv422p", "yuv444p"]
        guard chroma >= 0, chroma < bases.count else { return nil }
        let name = depth == 8 ? bases[chroma] : "\(bases[chroma])\(depth)le"
        return av_get_pix_fmt(name) == AV_PIX_FMT_NONE ? nil : name
    }

    static func audioReading(from description: CMFormatDescription, isEnabled: Bool, language: String?) -> AudioReading? {
        guard CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return nil }
        var joc = false
        if asbd.mFormatID == kAudioFormatEnhancedAC3 {
            var size = 0
            if let cookie = CMAudioFormatDescriptionGetMagicCookie(description, sizeOut: &size), size > 0 {
                joc = eac3CarriesJOC(dec3: Data(bytes: cookie, count: size))
            }
        }
        return AudioReading(formatID: asbd.mFormatID, sampleRate: asbd.mSampleRate, channels: Int(asbd.mChannelsPerFrame),
                            bitsPerChannel: Int(asbd.mBitsPerChannel), carriesJOC: joc, isEnabled: isEnabled, language: language)
    }

    static func eac3CarriesJOC(dec3 record: Data) -> Bool {
        var b = [UInt8](record)
        if b.count >= 8, b[4] == 0x64, b[5] == 0x65, b[6] == 0x63, b[7] == 0x33 { b.removeFirst(8) }
        return BitReader.withBytes(b) { reader -> Bool in
            guard reader.skip(13), let indSubs = reader.u(3) else { return false }
            for _ in 0...indSubs {
                guard reader.skip(19), let depSubs = reader.u(4), reader.skip(depSubs > 0 ? 9 : 1) else { return false }
            }
            guard reader.skip(7), let flag = reader.u(1) else { return false }
            return flag == 1
        }
    }

    static func audioCodec(formatID: AudioFormatID) -> (name: String, profile: String?) {
        switch formatID {
        case kAudioFormatMPEG4AAC: return ("aac", VideoStreamFormat.profileName(codecID: AV_CODEC_ID_AAC, profile: 1))
        case kAudioFormatMPEG4AAC_HE: return ("aac", VideoStreamFormat.profileName(codecID: AV_CODEC_ID_AAC, profile: 4))
        case kAudioFormatMPEG4AAC_HE_V2: return ("aac", VideoStreamFormat.profileName(codecID: AV_CODEC_ID_AAC, profile: 28))
        case kAudioFormatMPEG4AAC_LD: return ("aac", "LD")
        case kAudioFormatMPEG4AAC_ELD: return ("aac", "ELD")
        case kAudioFormatAC3: return ("ac3", nil)
        case kAudioFormatEnhancedAC3: return ("eac3", nil)
        case kAudioFormatMPEGLayer1: return ("mp1", nil)
        case kAudioFormatMPEGLayer2: return ("mp2", nil)
        case kAudioFormatMPEGLayer3: return ("mp3", nil)
        case kAudioFormatFLAC: return ("flac", nil)
        case kAudioFormatOpus: return ("opus", nil)
        case kAudioFormatAppleLossless: return ("alac", nil)
        case kAudioFormatLinearPCM: return ("pcm", nil)
        case 0x61632D34: return ("ac4", nil)
        default: return (fourCCMacOSRoman(formatID) ?? "unknown", nil)
        }
    }

    static func wholeSampleRate(_ rate: Double) -> Int { rate.isFinite && rate >= 0 && rate < 1e9 ? Int(rate) : 0 }

    static func audioTracks(_ readings: [AudioReading]) -> (tracks: [TrackInfo], activeID: Int?) {
        var tracks: [TrackInfo] = [], activeID: Int? = nil
        for (i, reading) in readings.enumerated() {
            let id = audioTrackIDBase + i, codec = audioCodec(formatID: reading.formatID)
            let language = reading.language.flatMap { $0.isEmpty || $0 == "und" ? nil : $0 }
            let name = language.map { "\($0.uppercased()) (\(codec.name))" } ?? "Track \(i + 1) (\(codec.name))"
            let profile = reading.carriesJOC ? VideoStreamFormat.profileName(codecID: AV_CODEC_ID_EAC3, profile: 30) : codec.profile
            tracks.append(TrackInfo(
                id: id, name: name, codec: codec.name, language: language, channels: reading.channels,
                isDefault: reading.isEnabled, isAtmos: reading.carriesJOC,
                sampleRate: wholeSampleRate(reading.sampleRate), bitsPerSample: reading.bitsPerChannel, profile: profile))
            if reading.isEnabled, activeID == nil { activeID = id }
        }
        return (tracks, activeID)
    }
}
