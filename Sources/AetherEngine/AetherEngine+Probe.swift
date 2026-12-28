import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import AVFoundation
import CoreVideo
import Foundation

/// Enhancement layer carried by a Dolby Vision Profile 7 source, read from its first RPU's `el_type`.
public enum DolbyVisionEnhancementLayer: String, Sendable, Codable {
    /// Full Enhancement Layer: residual modifies the picture (requires dual-layer composition to render).
    case fel = "FEL"
    /// Minimal Enhancement Layer: empty residual (base layer plus RPU is the picture).
    case mel = "MEL"
}

extension AetherEngine {

    // MARK: - Probe

    /// One-shot container and stream metadata read (no HLS server or detail-pass decoders).
    public nonisolated static func probe(
        url: URL, options: LoadOptions = .init(), limits: ProbeLimits? = nil,
        cancellation: ProbeCancellation? = nil, discTitleID: Int? = nil, discPlaylist: String? = nil
    ) throws -> SourceProbe {
        try probe(source: .url(url), options: options, detecting: [], limits: limits,
                  cancellation: cancellation, discTitleID: discTitleID, discPlaylist: discPlaylist)
    }

    /// `probe(url:)` for a custom byte source (#27). Caller retains reader ownership; `close()` is not called.
    public nonisolated static func probe(
        source: MediaSource, options: LoadOptions = .init(), limits: ProbeLimits? = nil,
        cancellation: ProbeCancellation? = nil, discTitleID: Int? = nil, discPlaylist: String? = nil
    ) throws -> SourceProbe {
        try probe(source: source, options: options, detecting: [], limits: limits,
                  cancellation: cancellation, discTitleID: discTitleID, discPlaylist: discPlaylist)
    }

    /// `probe(url:)` plus an opt-in bounded decode pass resolving E-AC-3 JOC / TrueHD Atmos on one audio track.
    public nonisolated static func probeDetectingAtmos(
        url: URL, options: LoadOptions = .init(), atmosDetection: AtmosDetectionOptions = .init(),
        limits: ProbeLimits? = nil, cancellation: ProbeCancellation? = nil,
        discTitleID: Int? = nil, discPlaylist: String? = nil
    ) throws -> SourceProbe {
        try probe(source: .url(url), options: options, detecting: .atmos, atmosDetection: atmosDetection,
                  limits: limits, cancellation: cancellation, discTitleID: discTitleID, discPlaylist: discPlaylist)
    }

    /// `probeDetectingAtmos(url:)` for a custom byte source. Caller retains reader ownership.
    public nonisolated static func probeDetectingAtmos(
        source: MediaSource, options: LoadOptions = .init(), atmosDetection: AtmosDetectionOptions = .init(),
        limits: ProbeLimits? = nil, cancellation: ProbeCancellation? = nil,
        discTitleID: Int? = nil, discPlaylist: String? = nil
    ) throws -> SourceProbe {
        try probe(source: source, options: options, detecting: .atmos, atmosDetection: atmosDetection,
                  limits: limits, cancellation: cancellation, discTitleID: discTitleID, discPlaylist: discPlaylist)
    }

    /// `probe(url:)` plus opt-in bounded detail passes (`.atmos`, `.hdr10Plus`, `.hdrVivid`, `.dolbyVisionEnhancementLayer`).
    public nonisolated static func probe(
        url: URL, options: LoadOptions = .init(), detecting: ProbeDetail,
        atmosDetection: AtmosDetectionOptions = .init(), hdr10PlusDetection: HDR10PlusDetectionOptions = .init(),
        limits: ProbeLimits? = nil, cancellation: ProbeCancellation? = nil,
        discTitleID: Int? = nil, discPlaylist: String? = nil
    ) throws -> SourceProbe {
        try probe(source: .url(url), options: options, detecting: detecting,
                  atmosDetection: atmosDetection, hdr10PlusDetection: hdr10PlusDetection,
                  limits: limits, cancellation: cancellation, discTitleID: discTitleID, discPlaylist: discPlaylist)
    }

    /// `probe(url:detecting:)` for a custom byte source. Caller retains reader ownership.
    public nonisolated static func probe(
        source: MediaSource, options: LoadOptions = .init(), detecting: ProbeDetail,
        atmosDetection: AtmosDetectionOptions = .init(), hdr10PlusDetection: HDR10PlusDetectionOptions = .init(),
        limits: ProbeLimits? = nil, cancellation: ProbeCancellation? = nil,
        discTitleID: Int? = nil, discPlaylist: String? = nil
    ) throws -> SourceProbe {
        let control = try limits != nil || cancellation != nil
            ? ProbeControl(limits: limits, cancellation: cancellation) : nil
        let demuxer = Demuxer()
        demuxer.probeControl = control
        var ownedReader: IOReader?
        func closeInput() { demuxer.close(); ownedReader?.close(); ownedReader = nil }
        defer { closeInput(); control?.finish() }

        let displayURL: URL
        do {
            try control?.check()
            switch source {
            case .url(let u):
                displayURL = u
                if let control, !Demuxer.isLocalDASHManifest(u) {
                    let reader: IOReader
                    if u.isFileURL {
                        guard let file = FileIOReader(url: u) else { throw DemuxerError.openFailed(code: -1) }
                        reader = file
                    } else if ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
                        reader = ProbeHTTPReader(url: u, headers: options.httpHeaders, control: control)
                    } else {
                        throw ProbeError.unsupportedURL
                    }
                    ownedReader = reader
                    let counted = ProbeIOReader(reader: reader, control: control)
                    try control.check()
                    var isDASHManifest = false
                    if let http = reader as? ProbeHTTPReader {
                        do { try http.open() } catch AVIOReaderError.dashManifest { isDASHManifest = true }
                    }
                    try control.check()
                    if isDASHManifest {
                        reader.close(); ownedReader = nil
                        try demuxer.open(url: u, extraHeaders: options.httpHeaders,
                                         profile: SourceProbeBuilder.probeOpenProfile(limits: nil, options: options))
                    } else {
                        try demuxer.open(reader: counted, profile: SourceProbeBuilder.probeOpenProfile(limits: limits, options: options),
                                         selectTitleID: discTitleID, selectPlaylist: discPlaylist)
                    }
                } else {
                    try demuxer.open(url: u, extraHeaders: options.httpHeaders,
                                     profile: SourceProbeBuilder.probeOpenProfile(limits: nil, options: options),
                                     selectTitleID: discTitleID, selectPlaylist: discPlaylist)
                }
            case .custom(let reader, let formatHint):
                displayURL = URL(string: "aether-custom://source")!
                let activeReader: any IOReader
                if let control {
                    activeReader = ProbeIOReader(reader: reader, control: control)
                } else {
                    activeReader = reader
                }
                try demuxer.open(reader: activeReader, formatHint: formatHint,
                                 profile: SourceProbeBuilder.probeOpenProfile(limits: control != nil ? limits : nil, options: options),
                                 selectTitleID: discTitleID, selectPlaylist: discPlaylist)
            }
            try control?.check()
        } catch {
            try control?.check()
            if case .encryptedWithoutKey? = error as? DemuxerError { throw AetherEngineError.encryptedWithoutKey }
            if case .decryptionFailed? = error as? DemuxerError { throw AetherEngineError.decryptionFailed }
            throw error
        }

        var probe = makeSourceProbe(demuxer: demuxer, displayURL: displayURL)
        var dynamicTargets = detecting.intersection([.hdr10Plus, .hdrVivid])
        if detecting.contains(.dolbyVisionEnhancementLayer), probe.dvProfile == 7 {
            dynamicTargets.insert(.dolbyVisionEnhancementLayer)
        }
        if !dynamicTargets.isEmpty {
            let outcome = Self.detectHDR10Plus(demuxer: demuxer, videoIndex: demuxer.videoStreamIndex,
                                               options: hdr10PlusDetection, targets: dynamicTargets)
            try control?.check()
            if outcome.carriesHDR10Plus { probe = Self.enrichHDR10Plus(base: probe) }
            if outcome.carriesHDRVivid { probe.carriesHDRVividMetadata = true }
            probe.dolbyVisionEnhancementLayer = outcome.enhancementLayer
        }

        let targetIndex = Self.atmosDecodeTargetIndex(options: atmosDetection, defaultAudioStreamIndex: demuxer.audioStreamIndex)
        let targetCodec = demuxer.stream(at: targetIndex)?.pointee.codecpar.pointee.codec_id
        if detecting.contains(.atmos), targetCodec == AV_CODEC_ID_EAC3,
           !probe.audioTracks.contains(where: { $0.id == Int(targetIndex) && $0.isAtmos }) {
            try control?.check()
            demuxer.seekBounded(to: 0, timeout: Self.atmosProbeFlushSeekTimeout)
            try control?.check()
            let outcome = Self.detectAtmos(demuxer: demuxer, targetIndex: targetIndex, options: atmosDetection)
            try control?.check()
            if outcome.confirmedAtmos { probe = Self.enrichAtmos(base: probe, confirmedTrackID: Int(targetIndex)) }
        } else if detecting.contains(.atmos), targetCodec == AV_CODEC_ID_TRUEHD {
            let named = probe.audioTracks.first(where: { $0.id == Int(targetIndex) })?.profile == Self.trueHDAtmosProfileName
            var verdict = TrueHDAtmosVerdict.atmos
            if !named {
                try control?.check()
                demuxer.seekBounded(to: 0, timeout: Self.atmosProbeFlushSeekTimeout)
                try control?.check()
                verdict = Self.detectTrueHDAtmos(demuxer: demuxer, targetIndex: targetIndex, options: atmosDetection).verdict
                try control?.check()
            }
            probe = Self.enrichTrueHDAtmos(base: probe, trackID: Int(targetIndex), verdict: verdict)
        }

        closeInput()
        try control?.complete()
        return probe
    }

    /// Reads the enhancement layer (`FEL` or `MEL`) of a Dolby Vision Profile 7 source from its first RPU.
    public nonisolated static func probeDolbyVisionEnhancementLayer(
        url: URL, options: LoadOptions = .init()
    ) throws -> DolbyVisionEnhancementLayer? {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(
            url: url, extraHeaders: options.httpHeaders,
            profile: .dolbyVisionRecordAuditDemuxer(callerProbesize: nil, callerMaxAnalyzeDuration: nil)
                .withDecryption(options.decryption))
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0 else { return nil }
        return DolbyVisionRecordAudit.probeEnhancementLayerType(demuxer: demuxer, streamIndex: videoIdx)
            .flatMap(DolbyVisionEnhancementLayer.init(rawValue:))
    }

    nonisolated static func enrichAtmos(base: SourceProbe, confirmedTrackID: Int) -> SourceProbe {
        var probe = base
        probe.audioTracks = base.audioTracks.map { track in
            guard track.id == confirmedTrackID else { return track }
            var confirmed = track; confirmed.isAtmos = true; return confirmed
        }
        return probe
    }

    nonisolated static func enrichHDR10Plus(base: SourceProbe) -> SourceProbe {
        var probe = base
        probe.carriesHDR10PlusMetadata = true
        probe.videoFormat = Self.hdr10PlusUpgradedFormat(base.videoFormat)
        return probe
    }

    nonisolated static func makeSourceProbe(demuxer: Demuxer, displayURL: URL) -> SourceProbe {
        SourceProbeBuilder.build(demuxer: demuxer, displayURL: displayURL)
    }

    // MARK: - SW-decoder repro probe

    /// Software decode repro for `aetherctl swdecode` without a render target.
    public nonisolated static func swDecodeProbe(
        url: URL, maxPackets: Int = 100, options: LoadOptions = .init()
    ) throws -> SoftwareDecodeProbeResult {
        let demuxer = Demuxer()
        try demuxer.open(url: url, extraHeaders: options.httpHeaders, profile: .playback.withDecryption(options.decryption))
        defer { demuxer.close() }
        return try swDecodeProbeRun(demuxer: demuxer, maxPackets: maxPackets)
    }

    /// Software decode repro for an in-memory blob (e.g. `init.mp4` + fMP4 segment) used by `aetherctl segverify`.
    public nonisolated static func swDecodeProbe(
        data: Data, formatHint: String? = "mp4", maxPackets: Int = 200, options: LoadOptions = .init()
    ) throws -> SoftwareDecodeProbeResult {
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: formatHint, profile: .playback.withDecryption(options.decryption))
        defer { demuxer.close() }
        return try swDecodeProbeRun(demuxer: demuxer, maxPackets: maxPackets)
    }

    private nonisolated static let probeFrameTimeCap = 240

    private nonisolated static func swDecodeProbeRun(demuxer: Demuxer, maxPackets: Int) throws -> SoftwareDecodeProbeResult {
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx) else { throw AetherEngineError.noVideoStream }
        let cp = stream.pointee.codecpar.pointee
        let codecID = cp.codec_id
        let codecName = SourceProbeBuilder.codecName(for: codecID) ?? "unknown"
        let decoder = SoftwareVideoDecoder()
        decoder.deinterlaceConfig = DeinterlaceConfig(mode: .software)

        final class Accum: @unchecked Sendable {
            var framesDecoded = 0, firstFrameWidth = 0, firstFrameHeight = 0
            var firstFramePixelFormat: String?, firstFrameColor: String?
            var frameTimesSeconds: [Double] = []
        }
        let accum = Accum()
        do {
            try decoder.open(stream: stream) { pixelBuffer, pts, _ in
                accum.framesDecoded += 1
                if accum.frameTimesSeconds.count < Self.probeFrameTimeCap { accum.frameTimesSeconds.append(pts.seconds) }
                guard accum.firstFramePixelFormat == nil else { return }
                let pfType = CVPixelBufferGetPixelFormatType(pixelBuffer)
                let bytes = [UInt8((pfType >> 24) & 0xff), UInt8((pfType >> 16) & 0xff),
                             UInt8((pfType >> 8) & 0xff), UInt8(pfType & 0xff)]
                let fourCC = String(bytes: bytes.map { ($0 >= 0x20 && $0 < 0x7f) ? $0 : 0x2e }, encoding: .ascii) ?? "????"
                accum.firstFramePixelFormat = "\(fourCC) (0x\(String(pfType, radix: 16)))"
                accum.firstFrameWidth = CVPixelBufferGetWidth(pixelBuffer)
                accum.firstFrameHeight = CVPixelBufferGetHeight(pixelBuffer)
                accum.firstFrameColor = [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey]
                    .map { (CVBufferCopyAttachment(pixelBuffer, $0, nil) as? String) ?? "-" }.joined(separator: " / ")
            }
        } catch {
            return SoftwareDecodeProbeResult(
                codecName: codecName, codecID: Int32(bitPattern: codecID.rawValue), width: cp.width, height: cp.height,
                openSucceeded: false, openError: "\(error)", packetsRead: 0, packetsFedToDecoder: 0, framesDecoded: 0,
                firstFramePixelFormat: nil, firstFrameWidth: 0, firstFrameHeight: 0, firstError: "decoder open failed: \(error)")
        }
        defer { decoder.close() }

        var packetsRead = 0, packetsFedToDecoder = 0
        var firstError: String?
        while packetsRead < maxPackets, accum.framesDecoded < maxPackets {
            do {
                guard let packet = try demuxer.readPacket() else { break }
                packetsRead += 1
                if packet.pointee.stream_index == videoIdx { packetsFedToDecoder += 1; decoder.decode(packet: packet) }
                av_packet_unref(packet); av_packet_free_safe(packet)
            } catch {
                if firstError == nil { firstError = "\(error)" }
                break
            }
        }
        decoder.flush()
        return SoftwareDecodeProbeResult(
            codecName: codecName, codecID: Int32(bitPattern: codecID.rawValue), width: cp.width, height: cp.height,
            openSucceeded: true, openError: nil, packetsRead: packetsRead, packetsFedToDecoder: packetsFedToDecoder,
            framesDecoded: accum.framesDecoded, firstFramePixelFormat: accum.firstFramePixelFormat,
            firstFrameWidth: accum.firstFrameWidth, firstFrameHeight: accum.firstFrameHeight,
            firstError: firstError, frameTimesSeconds: accum.frameTimesSeconds, firstFrameColor: accum.firstFrameColor)
    }

    // MARK: - Routing, display criteria, and audio-only policies

    nonisolated static func shouldUseAudioOnlyPath(audioOnlyRequested: Bool, probeOpened: Bool, hasVideoStream: Bool) -> Bool {
        audioOnlyRequested || (probeOpened && !hasVideoStream)
    }

    enum LoadDisplayCriteriaAction { case applyFresh, clearStale }

    nonisolated static func loadDisplayCriteriaAction(engineWritesCriteria: Bool, audioOnlyPath: Bool) -> LoadDisplayCriteriaAction {
        (!engineWritesCriteria || audioOnlyPath) ? .clearStale : .applyFresh
    }

    nonisolated static func preflightGateRunsBesideLoad(isLive: Bool) -> Bool { !isLive }

    nonisolated static func playGateGrace(
        criteriaUnchanged: Bool, criteriaWrittenBeforeLoad: Bool, formatKnown: Bool,
        effectiveFormat: VideoFormat, noWriterExpected: Bool = false
    ) -> DisplayCriteriaController.StartGrace {
        if criteriaUnchanged || noWriterExpected { return .skip }
        if criteriaWrittenBeforeLoad { return .brief }
        guard formatKnown else { return .full }
        return effectiveFormat == .sdr ? .brief : .full
    }

    nonisolated static func applyingSharedOutputRole(_ options: LoadOptions) -> LoadOptions {
        guard options.sharedOutputRole == .secondary else { return options }
        var adjusted = options
        adjusted.suppressDisplayCriteria = true
        adjusted.displayCriteriaOwner = .engine
        return adjusted
    }

    nonisolated static func ownsNowPlaying(hostOptIn: Bool, role: SharedOutputRole) -> Bool {
        hostOptIn && role == .primary
    }

    nonisolated static func avPlayerCanDecodeAudio(_ codecID: AVCodecID) -> Bool {
        switch codecID {
        case AV_CODEC_ID_AAC, AV_CODEC_ID_MP3, AV_CODEC_ID_MP2, AV_CODEC_ID_MP1,
             AV_CODEC_ID_ALAC, AV_CODEC_ID_FLAC, AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3,
             AV_CODEC_ID_PCM_S16LE, AV_CODEC_ID_PCM_S16BE, AV_CODEC_ID_PCM_S24LE,
             AV_CODEC_ID_PCM_S24BE, AV_CODEC_ID_PCM_F32LE: return true
        default: return false
        }
    }

    nonisolated static func audioOnlyUsesAVPlayer(
        codecID: AVCodecID, isCustomSource: Bool, flacBlocksTooSmall: Bool, flacFramesMistimed: Bool,
        flacSeeksMisplaced: Bool, aacLayoutInPCE: Bool = false, containerUnreadable: Bool = false,
        proxied: Bool = false, preferred: DecodePath
    ) -> Bool {
        !isCustomSource && avPlayerCanDecodeAudio(codecID) && !flacBlocksTooSmall && !flacFramesMistimed
            && !flacSeeksMisplaced && !aacLayoutInPCE && !containerUnreadable && !proxied && preferred != .software
    }

    nonisolated static let avPlayerAudioContainers: Set<String> = [
        "mov", "mp4", "m4a", "mp3", "aac", "ac3", "eac3", "flac", "wav", "aiff", "caf",
    ]

    nonisolated static func avPlayerReadsAudioContainer(_ formatName: String?) -> Bool {
        guard let formatName else { return true }
        return formatName.split(separator: ",").contains { avPlayerAudioContainers.contains(String($0)) }
    }

    nonisolated static func coreMediaMisplacesSeeks(codecID: AVCodecID, containerFormatName: String?) -> Bool {
        codecID == AV_CODEC_ID_FLAC && containerFormatName == "flac"
    }

    static let flacFramePeekPacketBudget = 8

    static func firstFLACFrameBlockSize(demuxer: Demuxer, streamIndex: Int32) -> UInt16? {
        var blockSize: UInt16?
        try? demuxer.peekPackets(maxPackets: flacFramePeekPacketBudget) { packet in
            guard packet.pointee.stream_index == streamIndex else { return false }
            if let data = packet.pointee.data, packet.pointee.size > 0 {
                blockSize = FLACStreamInfo.fixedStrategyFrameBlockSize(
                    UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
            }
            return true
        }
        return blockSize
    }

    // MARK: - Audio & subtitle track selection (#72, #73)

    /// The track a load starts with before any preference is asked: the one named, or the first when the host wants that.
    nonisolated static func startingAudioOverride(named: Int32?, startsWithFirst: Bool, tracks: [TrackInfo]) -> Int32? {
        named ?? (startsWithFirst ? tracks.first.map { Int32($0.id) } : nil)
    }

    nonisolated static func selectAudioIndex(
        tracks: [TrackInfo], override: Int32?, preferredLanguages: [String],
        prefersObjectAudio: Bool = false, rendersDTSX: Bool = true, defaultIndex: Int32 = -1
    ) -> Int32? {
        if let override, tracks.contains(where: { $0.id == Int(override) }) { return override }
        let isRenderable = { (track: TrackInfo) in Self.isRenderableObjectAudio(track, includesDTSX: rendersDTSX) }
        let secondaryRank: (Int) -> Int = { index in
            let t = tracks[index]
            return ((t.isVisualImpaired || t.isCommentary) ? 2 : 0) + (prefersObjectAudio && !isRenderable(t) ? 1 : 0)
        }
        if let index = bestLanguageMatchIndex(
            languages: tracks.map(\.language), preferredLanguages: preferredLanguages,
            kind: .audio, secondaryRank: secondaryRank
        ) { return Int32(tracks[index].id) }
        guard prefersObjectAudio, let fallback = tracks.first(where: { $0.id == Int(defaultIndex) }),
              !isRenderable(fallback) else { return nil }
        guard let language = fallback.language, LanguageTag(language) != nil else {
            guard tracks.allSatisfy({ LanguageTag($0.language) == nil }) else { return nil }
            return tracks.first(where: isRenderable).map { Int32($0.id) }
        }
        let best = tracks.compactMap { track -> (TrackInfo, Int)? in
            guard isRenderable(track), let rank = languageMatchRank(track.language, language, kind: .audio),
                  rank / 3 < 2, rank % 3 < 2 else { return nil }
            return (track, rank)
        }.min(by: { $0.1 < $1.1 })?.0
        return best.map { Int32($0.id) }
    }

    nonisolated static func isRenderableTrueHDAtmos(_ track: TrackInfo) -> Bool {
        linksTrueHDObjectDecoder && track.codec.lowercased() == "truehd"
            && !track.isCommentary && !track.isVisualImpaired && !track.isExternal
            && track.profile == trueHDAtmosProfileName
    }

    nonisolated static let trueHDAtmosProfileName =
        VideoStreamFormat.profileName(codecID: AV_CODEC_ID_TRUEHD, profile: AV_PROFILE_TRUEHD_ATMOS)

    nonisolated static func isRenderableDTSX(_ track: TrackInfo) -> Bool {
        linksDTSXObjectDecoder && ["dca", "dts"].contains(track.codec.lowercased())
            && !track.isCommentary && !track.isVisualImpaired && !track.isExternal
            && dtsxProfileNames.contains(track.profile ?? "")
    }

    nonisolated private static let dtsxProfileNames = Set([AV_PROFILE_DTS_HD_MA_X, AV_PROFILE_DTS_HD_MA_X_IMAX]
        .compactMap { VideoStreamFormat.profileName(codecID: AV_CODEC_ID_DTS, profile: $0) })

    nonisolated static let linksTrueHDObjectDecoder = OptionalComponent.trueHDObjectAudio.isBuiltIn
    nonisolated static let linksDTSXObjectDecoder = OptionalComponent.dtsxObjectAudio.isBuiltIn

    nonisolated static func isRenderableObjectAudio(_ track: TrackInfo, includesDTSX: Bool = true) -> Bool {
        isRenderableTrueHDAtmos(track) || (includesDTSX && isRenderableDTSX(track))
    }

    nonisolated static func selectSubtitleIndex(tracks: [TrackInfo], preferredLanguages: [String]) -> Int32? {
        bestLanguageMatchIndex(
            languages: tracks.map(\.language), preferredLanguages: preferredLanguages,
            kind: .subtitle, secondaryRank: { subtitlePickRank(tracks[$0]) }
        ).map { Int32(tracks[$0].id) }
    }

    nonisolated static func resolveInitialSubtitleIndex(
        tracks: [TrackInfo], initialTrackID: Int?, preferredLanguages: [String]
    ) -> Int32? {
        if let initialTrackID, tracks.contains(where: { $0.id == initialTrackID }) { return Int32(initialTrackID) }
        return selectSubtitleIndex(tracks: tracks, preferredLanguages: preferredLanguages)
    }

    nonisolated static func subtitlePickRank(_ track: TrackInfo) -> Int {
        let descriptorRank = track.isCommentary ? 3 : track.isForced ? 2 : track.isHearingImpaired ? 1 : 0
        return descriptorRank * 2 + (isBitmapSubtitleCodec(track.codec) ? 1 : 0)
    }

    nonisolated static func isBitmapSubtitleCodec(_ codec: String) -> Bool {
        let c = codec.lowercased()
        return ["pgs", "hdmv", "dvb_sub", "dvbsub", "dvd_sub", "dvdsub", "vobsub", "xsub"].contains(where: c.contains)
    }

    nonisolated static func isTeletextSubtitleCodec(_ codec: String) -> Bool { codec.lowercased().contains("teletext") }

    nonisolated static func isEmbeddedClosedCaptionCodec(_ codec: String) -> Bool {
        let c = codec.lowercased()
        return c == "eia_608" || c == "eia_708" || c == "cea708" || c == "cea_708"
    }

    nonisolated static func languageMatches(_ trackLanguage: String?, _ preferred: String) -> Bool {
        languageMatchRank(trackLanguage, preferred, kind: .audio) != nil
    }

    nonisolated static let languageSynonyms: [Set<String>] = [
        ["de", "deu", "ger", "german"], ["en", "eng", "english"], ["fr", "fra", "fre", "french"],
        ["es", "spa", "spanish"], ["it", "ita", "italian"], ["ja", "jpn", "japanese"],
        ["ko", "kor", "korean"], ["zh", "zho", "chi", "chinese"], ["pt", "por", "portuguese"],
        ["ru", "rus", "russian"], ["nl", "nld", "dut", "dutch"], ["sv", "swe", "swedish"],
        ["da", "dan", "danish"], ["no", "nor", "norwegian"], ["nb", "nob"], ["nn", "nno"],
        ["fi", "fin", "finnish"], ["pl", "pol", "polish"], ["cs", "ces", "cze", "czech"],
        ["hu", "hun", "hungarian"], ["tr", "tur", "turkish"], ["el", "ell", "gre", "greek"],
        ["ar", "ara", "arabic"], ["he", "heb", "hebrew"], ["hi", "hin", "hindi"],
        ["id", "ind", "indonesian"], ["th", "tha", "thai"], ["vi", "vie", "vietnamese"],
        ["uk", "ukr", "ukrainian"], ["ro", "ron", "rum", "romanian"], ["sk", "slk", "slo", "slovak"],
        ["hr", "hrv", "croatian"], ["bg", "bul", "bulgarian"], ["sr", "srp", "serbian"],
        ["pt-br", "por"], ["pt-pt", "por"],
    ]

    // MARK: - Decoder labels & format probing

    static func videoDecoderLabel(codecID: AVCodecID, isSoftware: Bool) -> String? {
        guard codecID != AV_CODEC_ID_NONE else { return nil }
        let name = (SourceProbeBuilder.codecName(for: codecID) ?? "video").uppercased()
        if isSoftware { return codecID == AV_CODEC_ID_AV1 ? "dav1d \(name) (SW)" : "libavcodec \(name) (SW)" }
        return "VideoToolbox \(name) (HW)"
    }

    nonisolated static func softwareAudioDecoderLabel(
        audioTracks: [TrackInfo], activeIndex: Int32, route: SoftwareAtmosRoute = .pcm
    ) -> String? {
        guard activeIndex >= 0, let track = audioTracks.first(where: { $0.id == Int(activeIndex) }) else { return nil }
        let codec = track.codec.uppercased()
        let obj = ["dca", "dts"].contains(track.codec.lowercased()) ? "DTS:X" : "\(codec) Atmos"
        switch route {
        case .pcm: return "libavcodec \(codec) → CoreAudio"
        case .compressedEAC3JOC: return "\(codec) Atmos → renderer (compressed)"
        case .decodedEAC3JOC(let layout): return "\(codec) Atmos → PCM \(layout.rawValue) (system decoder)"
        case .apac(let layout): return "\(obj) → APAC \(layout.rawValue)"
        case .pcmBed(let layout): return "\(obj) → PCM \(layout.rawValue)"
        case .binauralBed(let layout): return "\(obj) → binaural (\(layout.rawValue))"
        }
    }

    nonisolated static func detectVideoFormat(stream: UnsafeMutablePointer<AVStream>) -> VideoFormat {
        SourceProbeBuilder.detectVideoFormat(stream: stream)
    }

    nonisolated static func effectiveVideoFormat(
        detected: VideoFormat, stream: UnsafeMutablePointer<AVStream>, capabilities: DisplayCapabilities
    ) -> VideoFormat {
        effectiveVideoFormat(detected: detected, baseTransfer: stream.pointee.codecpar.pointee.color_trc, capabilities: capabilities)
    }

    nonisolated static func effectiveVideoFormat(
        detected: VideoFormat, baseTransfer: AVColorTransferCharacteristic, capabilities: DisplayCapabilities
    ) -> VideoFormat {
        guard detected == .dolbyVision else { return detected }
        if capabilities.supportsDolbyVision { return .dolbyVision }
        if baseTransfer == AVCOL_TRC_ARIB_STD_B67 { return capabilities.supportsHLG ? .hlg : .sdr }
        return capabilities.supportsHDR10 ? .hdr10 : .sdr
    }

    nonisolated static func presentedVideoFormat(
        effectiveFormat: VideoFormat, panelPresentsHDR: Bool, sourceCarriesHDR10Plus: Bool
    ) -> VideoFormat {
        guard effectiveFormat != .sdr, panelPresentsHDR else { return .sdr }
        return (effectiveFormat == .hdr10 && sourceCarriesHDR10Plus) ? .hdr10Plus : effectiveFormat
    }

    nonisolated static func dolbyVisionLabelUpgrade(
        publishedFormat: VideoFormat, sourceFormat: VideoFormat, itemFormat: VideoFormat,
        servesComposableRecord: Bool, perModeCapabilitiesObservable: Bool
    ) -> VideoFormat? {
        guard !perModeCapabilitiesObservable, publishedFormat == .hdr10, sourceFormat == .dolbyVision,
              itemFormat == .dolbyVision || servesComposableRecord else { return nil }
        return .dolbyVision
    }

    nonisolated static func felGatePanelPresentsHDR(
        labelPresentsHDR: Bool, hdrWriteEngagesPanel: Bool, engineWritesHDRCriteria: Bool, panelRefusedHDRMaster: Bool
    ) -> Bool {
        labelPresentsHDR || (hdrWriteEngagesPanel && engineWritesHDRCriteria && !panelRefusedHDRMaster)
    }

    nonisolated static func sessionPanelPresentsHDR(hostAsserts: Bool, criteriaReadout: Bool?) -> Bool {
        hostAsserts || (criteriaReadout ?? false)
    }

    nonisolated static func sessionRoutesAsHDRPanel(
        panelPresentsHDR: Bool, attemptWhenUnproven: Bool, displayEligibleForHDR: Bool, panelRefusedHDRMaster: Bool
    ) -> Bool {
        panelPresentsHDR || (attemptWhenUnproven && displayEligibleForHDR && !panelRefusedHDRMaster)
    }

    nonisolated static func unprovenMasterAwaitsSwitchEnd(
        servesHDR: Bool, routesAsHDR: Bool, panelPresentsHDR: Bool, switchRunning: Bool, panelArrived: Bool = false
    ) -> Bool {
        servesHDR && routesAsHDR && !panelPresentsHDR && switchRunning && !panelArrived
    }

    nonisolated static func reloadRoutesAsHDRPanel(
        hostAsserts: Bool, criteriaReadoutAtLoad: Bool?, attemptWhenUnproven: Bool,
        displayEligibleForHDR: Bool, panelRefusedHDRMaster: Bool
    ) -> Bool {
        sessionRoutesAsHDRPanel(
            panelPresentsHDR: sessionPanelPresentsHDR(hostAsserts: hostAsserts, criteriaReadout: criteriaReadoutAtLoad),
            attemptWhenUnproven: attemptWhenUnproven, displayEligibleForHDR: displayEligibleForHDR,
            panelRefusedHDRMaster: panelRefusedHDRMaster)
    }

    nonisolated static func reloadDisplayCapabilities(
        observedAtLoad: DisplayCapabilities?, hostAssertsDolbyVision: Bool, readNow: () -> DisplayCapabilities
    ) -> DisplayCapabilities {
        (observedAtLoad ?? readNow()).assertingDolbyVision(hostAssertsDolbyVision)
    }

    nonisolated static func dvProfile(stream: UnsafeMutablePointer<AVStream>) -> Int? {
        SourceProbeBuilder.dvConfig(stream: stream)?.profile
    }

    nonisolated static func dvConfig(stream: UnsafeMutablePointer<AVStream>) -> (profile: Int, blCompatID: Int)? {
        SourceProbeBuilder.dvConfig(stream: stream)
    }

    nonisolated static func stereo3DType(stream: UnsafeMutablePointer<AVStream>) -> AVStereo3DType? {
        StereoVideoSignal.containerStereo(stream.pointee.codecpar)?.type
    }

    nonisolated static func detectFrameRate(stream: UnsafeMutablePointer<AVStream>) -> Double? {
        SourceProbeBuilder.detectFrameRate(stream: stream)
    }
}
