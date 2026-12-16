import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Resolves container language tags (ISO 639-1, 639-2/B, 639-2/T, 639-3, BCP-47) to ISO 639-2/T for
/// fMP4 `mdhd` and HLS `EXT-X-MEDIA:TYPE=AUDIO` (AE#458). Fails closed on prose/non-tag labels.
enum AudioLanguageMap {
    private static let terminologicalByBibliographic: [String: String] = [
        "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya", "chi": "zho",
        "cze": "ces", "dut": "nld", "fre": "fra", "geo": "kat", "ger": "deu",
        "gre": "ell", "ice": "isl", "mac": "mkd", "mao": "mri", "may": "msa",
        "per": "fas", "rum": "ron", "slo": "slk", "tib": "bod", "wel": "cym",
    ]
    private static let languageNameReferenceLocale = Locale(identifier: "en_US")

    static func iso639_2T(forSourceLanguage language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        if let t = terminologicalByBibliographic[raw] { return t }
        if let a3 = alpha3(of: raw) { return a3 }
        guard hasLanguageSubtagShape(raw) else { return nil }
        let canonical = Locale.canonicalLanguageIdentifier(from: raw)
        if canonical != raw, let aliased = alpha3(of: canonical) { return aliased }
        return namedThreeLetterTag(raw)
    }

    private static func namedThreeLetterTag(_ raw: String) -> String? {
        let primary = String(raw.prefix { $0 != "-" && $0 != "_" })
        guard primary.count == 3, primary != "und",
              let name = languageNameReferenceLocale.localizedString(forLanguageCode: primary),
              name != primary else { return nil }
        return primary
    }

    private static func alpha3(of identifier: String) -> String? {
        guard let code = Locale.Language(identifier: identifier).languageCode?.identifier(.alpha3),
              code.count == 3, code != "und" else { return nil }
        return code
    }

    private static func hasLanguageSubtagShape(_ raw: String) -> Bool {
        let primary = raw.prefix { $0 != "-" && $0 != "_" }
        return (2...3).contains(primary.count) && primary.allSatisfy { $0.isASCII && $0.isLetter }
    }
}

extension HLSVideoEngine {

    enum AudioCodecCompat {
        case aac, ac3, eac3, flac, alac, mp3, opus, truehd, dts, vorbis, pcm, mp2, aacLatm
        case wma, nellymoser, adpcmSwf, speex, realAudio, amr, unsupported

        static func from(_ codecID: AVCodecID) -> AudioCodecCompat {
            switch codecID {
            case AV_CODEC_ID_AAC: return .aac
            case AV_CODEC_ID_AAC_LATM: return .aacLatm
            case AV_CODEC_ID_AC3: return .ac3
            case AV_CODEC_ID_EAC3: return .eac3
            case AV_CODEC_ID_FLAC: return .flac
            case AV_CODEC_ID_ALAC: return .alac
            case AV_CODEC_ID_MP3: return .mp3
            case AV_CODEC_ID_OPUS: return .opus
            case AV_CODEC_ID_TRUEHD: return .truehd
            case AV_CODEC_ID_DTS: return .dts
            case AV_CODEC_ID_VORBIS: return .vorbis
            case AV_CODEC_ID_MP2, AV_CODEC_ID_MP1: return .mp2
            case AV_CODEC_ID_WMAV1, AV_CODEC_ID_WMAV2, AV_CODEC_ID_WMAPRO, AV_CODEC_ID_WMALOSSLESS, AV_CODEC_ID_WMAVOICE: return .wma
            case AV_CODEC_ID_NELLYMOSER: return .nellymoser
            case AV_CODEC_ID_ADPCM_SWF: return .adpcmSwf
            case AV_CODEC_ID_SPEEX: return .speex
            case AV_CODEC_ID_COOK, AV_CODEC_ID_ATRAC3, AV_CODEC_ID_SIPR, AV_CODEC_ID_RALF, AV_CODEC_ID_RA_144, AV_CODEC_ID_RA_288: return .realAudio
            case AV_CODEC_ID_AMR_NB, AV_CODEC_ID_AMR_WB: return .amr
            case AV_CODEC_ID_PCM_S16LE, AV_CODEC_ID_PCM_S24LE, AV_CODEC_ID_PCM_F32LE, AV_CODEC_ID_PCM_S16BE,
                 AV_CODEC_ID_PCM_S24BE, AV_CODEC_ID_PCM_S32LE, AV_CODEC_ID_PCM_S32BE, AV_CODEC_ID_PCM_F32BE,
                 AV_CODEC_ID_PCM_F64LE, AV_CODEC_ID_PCM_F64BE, AV_CODEC_ID_PCM_U8, AV_CODEC_ID_PCM_S8,
                 AV_CODEC_ID_PCM_ALAW, AV_CODEC_ID_PCM_MULAW, AV_CODEC_ID_PCM_DVD: return .pcm
            default: return .unsupported
            }
        }

        var hlsCodecsString: String {
            switch self {
            case .aac: return "mp4a.40.2"
            case .ac3: return "ac-3"
            case .eac3: return "ec-3"
            case .flac: return "fLaC"
            case .alac: return "alac"
            case .mp3, .opus, .truehd, .dts, .vorbis, .pcm, .mp2, .aacLatm, .wma,
                 .nellymoser, .adpcmSwf, .speex, .realAudio, .amr, .unsupported: return ""
            }
        }

        var requiresBridge: Bool {
            switch self {
            case .opus, .mp3, .truehd, .dts, .vorbis, .pcm, .mp2, .aacLatm, .wma,
                 .nellymoser, .adpcmSwf, .speex, .realAudio, .amr: return true
            default: return false
            }
        }
    }

    static func flacNeedsRelabel(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        codecpar.pointee.codec_id == AV_CODEC_ID_FLAC && !FLACChannelLabels.carries(&codecpar.pointee.ch_layout)
    }
    static func bridgeEncoderCascade(firstAttempt: AVCodecID) -> [AVCodecID] { [firstAttempt, AudioBridge.alternateEncoder(to: firstAttempt)] }
    static func encoderLabel(_ id: AVCodecID) -> String { avcodec_get_name(id).map { String(cString: $0) } ?? "id \(id.rawValue)" }
    static func encoderAbsentMessage(missing: AVCodecID, cascadingTo: AVCodecID) -> String {
        "[HLSVideoEngine] \(encoderLabel(missing)) bridge encoder absent from \(FFmpegRuntimeCheck.avcodecIdentity), cascading to \(encoderLabel(cascadingTo))"
    }
    static func videoOnlyAudioDelivery(hadSourceAudioStream: Bool) -> AudioDelivery {
        hadSourceAudioStream ? .droppedNoPipeline : .noAudioInSource
    }
    func handleBridgeDecodedNothing(streamIndex: Int32, summary: String) {
        if isLiveSession { onLiveAudioDecodesNothing?(streamIndex, summary); return }
        EngineLog.emitLazy("[HLSVideoEngine] AE#641 the VOD audio bridge decoded nothing from stream \(streamIndex) (\(summary)); surfacing it instead of playing silently", category: .session)
        surfaceVODSourceFailure(FFmpegErr.einval, "Audio track could not be decoded", kind: .audioBridgeProducedNoOutput)
    }
    static func isAudioStream(demuxer: Demuxer, index: Int32) -> Bool {
        guard index >= 0, let stream = demuxer.stream(at: index) else { return false }
        return stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
    }

    /// True when the video + audio pair is a canonical H.264/HEVC + AAC-with-ASC / AC-3 / E-AC-3-with-`dec3`
    /// stream-copy that movenc always writes cleanly under `delay_moov`, skipping throwaway `probeWriteHeader`.
    static func canSkipStreamCopyHeaderProbe(video: HLSSegmentProducer.StreamConfig, audio: HLSSegmentProducer.AudioConfig) -> Bool {
        let vp = video.codecpar.pointee
        let videoTagSafe = video.codecTagOverride != nil || vp.codec_tag == 0
            || (vp.codec_id == AV_CODEC_ID_H264 && (vp.codec_tag == 0x31637661 || vp.codec_tag == 0x33637661))
            || (vp.codec_id == AV_CODEC_ID_HEVC && (vp.codec_tag == 0x31637668 || vp.codec_tag == 0x31766568))
        guard vp.codec_id == AV_CODEC_ID_H264 || vp.codec_id == AV_CODEC_ID_HEVC, videoTagSafe,
              vp.width > 0, vp.height > 0, video.timeBase.num > 0, video.timeBase.den > 0,
              (video.extradataOverride.map { !$0.isEmpty } ?? false) || (vp.extradata != nil && vp.extradata_size > 0),
              audio.timeBase.num > 0, audio.timeBase.den > 0 else { return false }
        let ap = audio.codecpar.pointee, sr = ap.sample_rate, ch = ap.ch_layout.nb_channels
        let hasExtra = ap.extradata != nil && ap.extradata_size >= 2
        switch ap.codec_id {
        case AV_CODEC_ID_AAC:
            return hasExtra && (1...8).contains(ch)
                && [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000, 64000, 88200, 96000].contains(sr)
        case AV_CODEC_ID_AC3: return (1...6).contains(ch) && (sr == 32000 || sr == 44100 || sr == 48000)
        case AV_CODEC_ID_EAC3: return hasExtra && (1...8).contains(ch) && (sr == 32000 || sr == 44100 || sr == 48000)
        default: return false
        }
    }

    private func bridgeNoOutputHandler(streamIndex: Int32) -> (@Sendable (AudioBridge.FeedStats) -> Void)? {
        guard sideAudioDemuxer == nil else { return nil }
        return { [weak self] stats in self?.handleBridgeDecodedNothing(streamIndex: streamIndex, summary: stats.summary) }
    }

    private func installBridgedProducer(
        bridge: any AudioTranscodingBridge, audioStream: UnsafeMutablePointer<AVStream>,
        sourceAudioStreamIndex: Int32, audioLanguage: String?
    ) throws -> (producer: HLSSegmentProducer, codecpar: UnsafeMutablePointer<AVCodecParameters>)? {
        guard let cp = bridge.encoderCodecpar else { bridge.close(); return nil }
        savedAudioConfig = HLSSegmentProducer.AudioConfig(
            codecpar: cp, timeBase: bridge.encoderTimeBase, sourceStreamIndex: sourceAudioStreamIndex,
            inputTimeBase: bridge.encoderTimeBase, sourceTimeBase: audioStream.pointee.time_base,
            bridge: bridge, language: audioLanguage)
        audioBridge = bridge
        do { return (try makeProducer(baseIndex: initialProducerBaseIndex), cp) }
        catch { savedAudioConfig = nil; audioBridge = nil; bridge.close(); throw error }
    }

    func buildProducerWithAudioCascade(
        preferBridge: Bool, streamCopyAudio: HLSSegmentProducer.AudioConfig?, sourceAudioStreamIndex: Int32,
        sourceAudioStream: UnsafeMutablePointer<AVStream>?, audioDemuxer: Demuxer, sourceCarriesAudio: Bool,
        audioHLSCodecs: inout String?, audioLanguage: String? = nil
    ) throws -> HLSSegmentProducer {
        let sourceIsAtmos = sourceAudioStream.map { $0.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_EAC3 && $0.pointee.codecpar.pointee.profile == 30 } ?? false
        let forcedForTesting = AetherEngine.forceAudioPipelineFailureForTesting
        if forcedForTesting { EngineLog.emitLazy("[HLSVideoEngine] TEST-ONLY: audio pipeline forced to fail, skipping stream-copy and bridge", category: .session) }
        let knownUndecodable = Self.isKnownUndecodable(undecodableAudioStreamIndices, sourceAudioStreamIndex: sourceAudioStreamIndex)
        if knownUndecodable { EngineLog.emitLazy("[HLSVideoEngine] AE#641 audio stream \(sourceAudioStreamIndex) decoded nothing earlier in this session; skipping stream-copy and bridge", category: .session) }
        let forcedDrop = forcedForTesting || knownUndecodable
        jocObjectsProbe = nil
        let shapes = audioShaping.isActive(forSourceChannels: sourceAudioStream?.pointee.codecpar.pointee.ch_layout.nb_channels ?? 0)
        audioShapingApplied = false; audioIsWidePCM = false
        if shapes, sourceAudioStream != nil {
            let msg = audioShaping.isBinauralOnly
                ? "[HLSVideoEngine] AE#923 audio shaping (binaural): TrueHD Atmos and DTS:X try the object render first, everything else, and a failed object render, decodes through the PCM bridge"
                : audioShaping.shapesBedInPlace
                ? "[HLSVideoEngine] AE#923 audio shaping (\(audioShaping.summary)): TrueHD Atmos and DTS:X are shaped on their rendered bed, \(sourceIsAtmos ? "E-AC-3 JOC on the system-decoded bed, " : "")everything else decodes through the PCM bridge instead of stream copy"
                : "[HLSVideoEngine] AE#923 audio shaping (\(audioShaping.summary)): decoding \(sourceIsAtmos ? "the EAC3+JOC Atmos track (objects not carried) " : "")through the PCM bridge instead of stream copy"
            EngineLog.emitLazy(msg, category: .session)
        }
        let sourceCodecLabel = sourceAudioStream.flatMap { avcodec_get_name($0.pointee.codecpar.pointee.codec_id) }.map { String(cString: $0).uppercased() } ?? "audio"

        if !forcedDrop, !preferBridge, !shapes, let cfg = streamCopyAudio, let vcfg = savedVideoConfig {
            let probeRet: Int32 = Self.canSkipStreamCopyHeaderProbe(video: vcfg, audio: cfg) ? 0 : MP4SegmentMuxer.probeWriteHeader(
                video: MP4SegmentMuxer.VideoConfig(codecpar: vcfg.codecpar, timeBase: vcfg.timeBase, codecTagOverride: vcfg.codecTagOverride,
                                                   doviConfig: vcfg.doviConfig, colorOverride: vcfg.colorOverride, extradataOverride: vcfg.extradataOverride,
                                                   convertsAnnexBSamples: vcfg.convertsAnnexBSamples, stereo: vcfg.stereo),
                audio: MP4SegmentMuxer.AudioConfig(codecpar: cfg.codecpar, timeBase: cfg.timeBase))
            if probeRet < 0 {
                if sourceIsAtmos {
                    EngineLog.emitLazy("[HLSVideoEngine] WARNING: Atmos downgrade, EAC3+JOC stream-copy probe rejected by mp4 muxer (ret=\(probeRet)). Falling back to FLAC bridge: bed channels stay lossless, but object metadata is lost. Source: \(sourceAudioStream?.pointee.codecpar.pointee.profile.description ?? "?") profile, channels=\(sourceAudioStream?.pointee.codecpar.pointee.ch_layout.nb_channels ?? -1), codec_tag=\(MP4SegmentMuxer.fourCCDescription(sourceAudioStream?.pointee.codecpar.pointee.codec_tag ?? 0)). The source container's codec_tag is already sanitised for the mp4 muxer (AE#382), so the cause is elsewhere; the muxer's own error line above this one names it.", category: .session)
                } else {
                    EngineLog.emitLazy("[HLSVideoEngine] audio stream-copy probe failed (ret=\(probeRet)), retrying with FLAC bridge", category: .session)
                }
            } else {
                savedAudioConfig = cfg
                jocObjectsProbe = sourceIsAtmos ? EAC3JOCObjectsProbe() : nil
                jocObjectsProbe?.onServesCoreOnly = { [weak self] in self?.onAudioPipelineDescriptionChanged?(Self.jocCoreOnlyPipelineDescription) }
                do {
                    let prod = try makeProducer(baseIndex: initialProducerBaseIndex)
                    if sourceIsAtmos {
                        EngineLog.emitLazy("[HLSVideoEngine] EAC3+JOC Atmos: stream-copy engaged; DD+/JOC bitstream preserved for the downstream renderer (HDMI passthrough / AirPods spatial; plain Bluetooth A2DP / LE downmixes natively)", category: .session)
                    }
                    audioPipelineDescription = sourceIsAtmos ? "Stream-copy (EAC3+JOC Atmos)" : "Stream-copy (\(sourceCodecLabel))"
                    audioDelivery = .streamCopy; return prod
                } catch {
                    jocObjectsProbe = nil
                    EngineLog.emitLazy("[HLSVideoEngine] makeProducer failed after stream-copy probe succeeded (\(error)), retrying with FLAC bridge", category: .session)
                    savedAudioConfig = nil
                }
            }
        } else if preferBridge && sourceIsAtmos && !shapes {
            EngineLog.emitLazy("[HLSVideoEngine] WARNING: Atmos source pre-routed to FLAC bridge without stream-copy attempt, Atmos lost. Investigate the codec compatibility table.", category: .session)
        }

        if !forcedDrop, !shapes || audioShaping.isBinauralOnly || audioShaping.shapesBedInPlace,
           let audioStream = sourceAudioStream, sourceAudioStreamIndex >= 0,
           let prod = buildSpatialAudioProducerIfEligible(audioStream: audioStream, audioDemuxer: audioDemuxer, sourceAudioStreamIndex: sourceAudioStreamIndex,
                                                          sourceCodecLabel: sourceCodecLabel, audioHLSCodecs: &audioHLSCodecs, audioLanguage: audioLanguage) {
            return prod
        }
        if !forcedDrop, shapes, sourceIsAtmos, let audioStream = sourceAudioStream, sourceAudioStreamIndex >= 0,
           let prod = buildJOCBedProducerIfEligible(audioStream: audioStream, audioDemuxer: audioDemuxer, sourceAudioStreamIndex: sourceAudioStreamIndex,
                                                    audioHLSCodecs: &audioHLSCodecs, audioLanguage: audioLanguage) {
            return prod
        }
        if !forcedDrop, let audioStream = sourceAudioStream, sourceAudioStreamIndex >= 0 {
            let sourceChannels = audioStream.pointee.codecpar.pointee.ch_layout.nb_channels
            let firstAttempt = AudioBridge.bridgeEncoder(
                for: audioBridgeMode, sourceChannels: shapes ? audioShaping.outputChannels(forSource: sourceChannels) : sourceChannels,
                flacCarriesLayout: shapes || FLACChannelLabels.carries(&audioStream.pointee.codecpar.pointee.ch_layout),
                sourceIsFLAC: audioStream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_FLAC,
                widePCM: (!shapes || WidePCMLayout.keepsWidth(under: audioShaping, sourceChannels: sourceChannels))
                    && WidePCMLayout.carries(codecID: audioStream.pointee.codecpar.pointee.codec_id,
                                             layout: &audioStream.pointee.codecpar.pointee.ch_layout, mode: audioBridgeMode))
            let cascade = Self.bridgeEncoderCascade(firstAttempt: firstAttempt)
            attempts: for (attemptIndex, encoderAttempt) in cascade.enumerated() {
                let isLast = attemptIndex == cascade.count - 1
                let bridge: AudioBridge
                do {
                    bridge = try AudioBridge(srcCodecpar: audioStream.pointee.codecpar, srcTimeBase: audioStream.pointee.time_base,
                                             mode: audioBridgeMode, forcedEncoder: attemptIndex == 0 ? nil : encoderAttempt, shaping: audioShaping)
                } catch AudioBridge.AudioBridgeError.encoderNotFound(let missing) where !isLast {
                    EngineLog.emitLazy(Self.encoderAbsentMessage(missing: missing, cascadingTo: AudioBridge.alternateEncoder(to: missing)), category: .session); continue attempts
                } catch where encoderAttempt == AudioBridge.pcmOutputCodecID && !isLast {
                    EngineLog.emitLazy("[HLSVideoEngine] PCM bridge init failed (\(error)), falling back to FLAC in the default layout", category: .session); continue attempts
                } catch {
                    EngineLog.emitLazy("[HLSVideoEngine] ERROR: AudioBridge init failed (\(error)), no working bridge encoder, falling back to SILENT video-only", category: .session); break attempts
                }
                bridge.onDecoderProducedNothing = bridgeNoOutputHandler(streamIndex: sourceAudioStreamIndex)
                do {
                    guard let (prod, cp) = try installBridgedProducer(bridge: bridge, audioStream: audioStream, sourceAudioStreamIndex: sourceAudioStreamIndex, audioLanguage: audioLanguage)
                    else { break attempts }
                    let isEAC3Out = bridge.outputCodecID == AV_CODEC_ID_EAC3, isPCMOut = bridge.outputCodecID == AudioBridge.pcmOutputCodecID
                    audioHLSCodecs = isEAC3Out ? "ec-3" : isPCMOut ? AudioBridge.pcmHLSCodecs : "fLaC"
                    let label = "\(sourceCodecLabel) → \(isEAC3Out ? "EAC3" : isPCMOut ? "PCM" : "FLAC") bridge"
                    audioPipelineDescription = shapes ? label + " (shaped)" : label
                    audioDelivery = .bridged; audioShapingApplied = shapes; audioIsWidePCM = isPCMOut && cp.pointee.ch_layout.nb_channels > 8
                    if attemptIndex > 0 {
                        EngineLog.emitLazy("[HLSVideoEngine] audio bridge cascaded \(Self.encoderLabel(firstAttempt)) → \(Self.encoderLabel(bridge.outputCodecID)) (configured encoder absent); \(label)", category: .session)
                    }
                    return prod
                } catch {
                    let isPCMOut = bridge.outputCodecID == AudioBridge.pcmOutputCodecID
                    EngineLog.emitLazy("[HLSVideoEngine] \(Self.encoderLabel(bridge.outputCodecID)) bridge header write failed (\(error)), falling back to \(isPCMOut && !isLast ? "FLAC in the default layout" : "video-only")", category: .session)
                    if isPCMOut && !isLast { continue attempts }
                    break attempts
                }
            }
        }
        if sideAudioDemuxer != nil { throw HLSVideoEngineError.openFailed(reason: "demuxed-audio companion present but no audio pipeline could be built") }
        savedAudioConfig = nil; audioBridge = nil; audioHLSCodecs = nil; audioPipelineDescription = nil
        audioDelivery = Self.videoOnlyAudioDelivery(hadSourceAudioStream: sourceCarriesAudio || (sourceAudioStream != nil && sourceAudioStreamIndex >= 0))
        EngineLog.emitLazy("[HLSVideoEngine] audio delivery = \(audioDelivery.rawValue)" + (audioDelivery == .droppedNoPipeline
            ? ": the source has audio and none of it could be delivered, the session plays video-only (a host with a fallback ladder demotes here)"
            : ": the source carries no audio to deliver"), category: .session)
        return try makeProducer(baseIndex: initialProducerBaseIndex)
    }

    // MARK: - Shaped E-AC-3 JOC bed (AE#923)

    nonisolated static func jocBedLayout(shaping: AudioShaping, rendering: ObjectAudioRendering, isLive: Bool,
                                         routeFormat: @autoclosure () -> SpatialBedFormat) -> SpatialSpeakerLayout? {
        guard shaping.shapesBedInPlace, !isLive, let layout = rendering.layout,
              rendering.bedFormat(routeFormat: routeFormat()) == .lpcm else { return nil }
        return layout
    }

    func buildJOCBedProducerIfEligible(
        audioStream: UnsafeMutablePointer<AVStream>, audioDemuxer: Demuxer,
        sourceAudioStreamIndex: Int32, audioHLSCodecs: inout String?, audioLanguage: String?
    ) -> HLSSegmentProducer? {
        let par = audioStream.pointee.codecpar.pointee
        guard par.codec_id == AV_CODEC_ID_EAC3 else { return nil }
        guard let layout = Self.jocBedLayout(shaping: audioShaping, rendering: objectAudioRendering(for: par.codec_id),
                                             isLive: isLiveSession, routeFormat: SpatialBedFormat.forCurrentRoute()) else {
            EngineLog.emitLazy("[HLSVideoEngine] AE#923 E-AC-3 under shaping stays on the channel bridge (5.1 core): object rendering off, a live session, or an APAC route", category: .session); return nil
        }
        if !SoftwareAtmosRoute.decodesJOCOnThisPlatform, !AtmosDecoderPrimer.isRegistered {
            EngineLog.emitLazy("[HLSVideoEngine] AE#923 E-AC-3 JOC under shaping: the Atmos decoder is not registered in this process yet, so the channel bridge plays the 5.1 core", category: .session); return nil
        }
        let probe = SoftwarePlaybackHost.firstEAC3Entry(demuxer: audioDemuxer, streamIndex: sourceAudioStreamIndex)
        guard let entry = probe.entry, entry.carriesJOC else {
            EngineLog.emitLazy("[HLSVideoEngine] AE#923 E-AC-3 under shaping stays on the channel bridge (\(probe.pcmReason(channels: par.ch_layout.nb_channels)))", category: .session); return nil
        }
        let bridge: EAC3JOCBedBridge
        do { bridge = try EAC3JOCBedBridge(stream: audioStream, entry: entry, layout: layout, shaping: audioShaping) }
        catch { EngineLog.emitLazy("[HLSVideoEngine] AE#923 E-AC-3 JOC system decode unavailable (\(error)); the channel bridge plays the 5.1 core", category: .session); return nil }
        bridge.onDecoderProducedNothing = bridgeNoOutputHandler(streamIndex: sourceAudioStreamIndex)
        do {
            guard let (producer, _) = try installBridgedProducer(bridge: bridge, audioStream: audioStream, sourceAudioStreamIndex: sourceAudioStreamIndex, audioLanguage: audioLanguage) else { return nil }
            audioHLSCodecs = bridge.hlsCodecs
            audioPipelineDescription = "EAC3 Atmos → PCM \(layout.rawValue)" + (bridge.shapesBed ? " (shaped)" : "")
            audioDelivery = .bridged; audioIsRenderedBed = true; audioShapingApplied = bridge.shapesBed
            EngineLog.emitLazy("[HLSVideoEngine] AE#923 E-AC-3 JOC decoded by the system into \(layout.rawValue), delivered as \(bridge.hlsCodecs) (lossless 24-bit PCM), shaped on the bed (\(audioShaping.summary))", category: .session)
            return producer
        } catch {
            EngineLog.emitLazy("[HLSVideoEngine] AE#923 E-AC-3 JOC PCM producer header write failed (\(error)); keeping the channel bridge", category: .session); return nil
        }
    }

    // MARK: - Spatial object audio (TrueHD Atmos / DTS:X, #731)

    enum ObjectAudioSource: Equatable {
        case trueHDAtmos, dtsHDMasterAudio
        var name: String { switch self { case .trueHDAtmos: return "TrueHD Atmos"; case .dtsHDMasterAudio: return "DTS:X" } }
        var isBuiltIn: Bool { switch self { case .trueHDAtmos: return AetherEngine.linksTrueHDObjectDecoder; case .dtsHDMasterAudio: return AetherEngine.linksDTSXObjectDecoder } }
        var traitName: String { switch self { case .trueHDAtmos: return "TrueHDObjectAudio"; case .dtsHDMasterAudio: return "DTSXObjectAudio" } }
    }

    static func spatialRenderingLayout(rendering: ObjectAudioRendering, codecID: AVCodecID, profile: Int32, sampleRate: Int32) -> SpatialSpeakerLayout? {
        guard let layout = rendering.layout, let source = objectAudioSource(codecID: codecID, profile: profile), source.isBuiltIn,
              sampleRate == 0 || sampleRate == Int32(ObjectAudioRendering.sampleRate) else { return nil }
        return source == .dtsHDMasterAudio ? layout.dtsxBed : layout
    }
    static func objectAudioRendering(_ rendering: ObjectAudioRendering, codecID: AVCodecID, rendersDTSX: Bool) -> ObjectAudioRendering {
        codecID == AV_CODEC_ID_DTS && !rendersDTSX ? .off : rendering
    }
    func objectAudioRendering(for codecID: AVCodecID) -> ObjectAudioRendering {
        Self.objectAudioRendering(objectAudioRendering, codecID: codecID, rendersDTSX: rendersDTSXObjectAudio)
    }
    static func objectAudioSource(codecID: AVCodecID, profile: Int32) -> ObjectAudioSource? {
        switch (codecID, profile) {
        case (AV_CODEC_ID_TRUEHD, AV_PROFILE_TRUEHD_ATMOS): return .trueHDAtmos
        case (AV_CODEC_ID_DTS, AV_PROFILE_DTS_HD_MA), (AV_CODEC_ID_DTS, AV_PROFILE_DTS_HD_MA_X), (AV_CODEC_ID_DTS, AV_PROFILE_DTS_HD_MA_X_IMAX): return .dtsHDMasterAudio
        default: return nil
        }
    }

    #if DTSXObjectAudio
    static let dtsxVerdictPacketBudget = 512, dtsxVerdictByteBudget = 24 << 20
    func dtsxVerdict(decoder: DTSXObjectAudioDecoder, demuxer: Demuxer, streamIndex: Int32) -> DTSXObjectAudioDecoder.Verdict? {
        Self.dtsxVerdict(decoder: decoder, demuxer: demuxer, streamIndex: streamIndex)
    }
    static func dtsxVerdict(decoder: DTSXObjectAudioDecoder, demuxer: Demuxer, streamIndex: Int32) -> DTSXObjectAudioDecoder.Verdict? {
        var verdict: DTSXObjectAudioDecoder.Verdict? = nil, heldBytes = 0
        try? demuxer.peekPackets(maxPackets: Self.dtsxVerdictPacketBudget) { packet in
            heldBytes += Int(max(packet.pointee.size, 0))
            if heldBytes > Self.dtsxVerdictByteBudget { return true }
            guard packet.pointee.stream_index == streamIndex, let data = packet.pointee.data, packet.pointee.size > 0 else { return false }
            verdict = decoder.verdict(feeding: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
            return verdict != nil
        }
        return verdict
    }
    #endif

    static let trueHDVerdictPacketBudget = 8192, trueHDVerdictByteBudget = 64 << 20

    func resolveUnlabelledTrueHDAtmos(audioStream: UnsafeMutablePointer<AVStream>, audioDemuxer: Demuxer, streamIndex: Int32) {
        let par = audioStream.pointee.codecpar.pointee
        guard Self.needsTrueHDMajorSyncVerdict(codecID: par.codec_id, profile: par.profile, rendering: objectAudioRendering), !isLiveSession else { return }
        if audioDemuxer === demuxer { seekToInitialProducerStart(audioDemuxer); demuxerAtInitialProducerStart = true }
        let peek = Self.trueHDMajorSyncVerdict(demuxer: audioDemuxer, streamIndex: streamIndex)
        if peek.isAtmos == true { audioStream.pointee.codecpar.pointee.profile = AV_PROFILE_TRUEHD_ATMOS }
        EngineLog.emitLazy("[HLSVideoEngine] \(peek.summary)", category: .session)
    }

    static func needsTrueHDMajorSyncVerdict(codecID: AVCodecID, profile: Int32, rendering: ObjectAudioRendering) -> Bool {
        codecID == AV_CODEC_ID_TRUEHD && profile == AV_PROFILE_UNKNOWN && rendering.layout != nil && ObjectAudioSource.trueHDAtmos.isBuiltIn
    }

    static func trueHDMajorSyncVerdict(demuxer: Demuxer, streamIndex: Int32) -> (isAtmos: Bool?, summary: String) {
        let started = DispatchTime.now()
        var verdict: Bool? = nil, heldBytes = 0, packets = 0
        try? demuxer.peekPackets(maxPackets: Self.trueHDVerdictPacketBudget) { packet in
            packets += 1; heldBytes += Int(max(packet.pointee.size, 0))
            if heldBytes > Self.trueHDVerdictByteBudget { return true }
            guard packet.pointee.stream_index == streamIndex, let data = packet.pointee.data, packet.pointee.size > 0 else { return false }
            verdict = TrueHDMajorSync.isAtmos(UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
            return verdict != nil
        }
        let span = "\(packets) packets, \(heldBytes >> 10) KiB, \(String(format: "%.0f", Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6)) ms"
        switch verdict {
        case true?: return (true, "TrueHD profile was not probed; major sync says Atmos (\(span))")
        case false?: return (false, "TrueHD profile was not probed; major sync says no Atmos (\(span))")
        case nil: return (nil, "TrueHD profile was not probed and no major sync within the budget (\(span)); treating it as without Atmos")
        }
    }

    func buildSpatialAudioProducerIfEligible(
        audioStream: UnsafeMutablePointer<AVStream>, audioDemuxer: Demuxer, sourceAudioStreamIndex: Int32,
        sourceCodecLabel: String, audioHLSCodecs: inout String?, audioLanguage: String?
    ) -> HLSSegmentProducer? {
        let par = audioStream.pointee.codecpar.pointee, rendering = objectAudioRendering(for: par.codec_id)
        guard let layout = Self.spatialRenderingLayout(rendering: rendering, codecID: par.codec_id, profile: par.profile, sampleRate: par.sample_rate),
              let source = Self.objectAudioSource(codecID: par.codec_id, profile: par.profile) else {
            if rendering != .off, let source = Self.objectAudioSource(codecID: par.codec_id, profile: par.profile), !source.isBuiltIn {
                EngineLog.emitLazy("[HLSVideoEngine] \(source.name) rendering requested but not built in (\(source.traitName) trait off); keeping the channel bridge", category: .session)
            } else if par.codec_id == AV_CODEC_ID_TRUEHD {
                if rendering != .off { EngineLog.emitLazy("[HLSVideoEngine] object rendering requested but TrueHD is not 48 kHz Atmos (profile=\(par.profile) rate=\(par.sample_rate)); keeping the channel bridge", category: .session) }
                else if par.profile == AV_PROFILE_TRUEHD_ATMOS { EngineLog.emitLazy("[HLSVideoEngine] TrueHD Atmos with objectAudioRendering off; the channel bridge carries the 7.1 presentation, with the objects mixed into the floor channels", category: .session) }
            } else if par.codec_id == AV_CODEC_ID_DTS, objectAudioRendering != .off, !rendersDTSXObjectAudio {
                EngineLog.emitLazy("[HLSVideoEngine] DTS:X rendering is off for this load (rendersDTSXObjectAudio false); keeping the channel bridge", category: .session)
            } else if par.codec_id == AV_CODEC_ID_DTS, rendering != .off {
                EngineLog.emitLazy("[HLSVideoEngine] object rendering requested but DTS is not 48 kHz DTS-HD Master Audio (profile=\(par.profile) rate=\(par.sample_rate)); keeping the channel bridge", category: .session)
            }
            return nil
        }
        if let asked = rendering.layout, asked != layout {
            EngineLog.emitLazy("[HLSVideoEngine] DTS:X is rendered into \(layout.rawValue) instead of \(asked.rawValue), the smallest bed that carries its channels one to one", category: .session)
        }
        guard !isLiveSession else { EngineLog.emitLazy("[HLSVideoEngine] \(source.name) rendering is VOD only; keeping the channel bridge on this live session", category: .session); return nil }
        guard #available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *) else {
            EngineLog.emitLazy("[HLSVideoEngine] \(source.name) rendering needs OS 26 (APAC encoder API); keeping the channel bridge", category: .session); return nil
        }
        #if TrueHDObjectAudio || DTSXObjectAudio
        return buildSpatialAudioProducer(audioStream: audioStream, audioDemuxer: audioDemuxer, sourceAudioStreamIndex: sourceAudioStreamIndex,
                                         sourceCodecLabel: sourceCodecLabel, audioHLSCodecs: &audioHLSCodecs, audioLanguage: audioLanguage,
                                         layout: layout, source: source)
        #else
        return nil
        #endif
    }

    #if TrueHDObjectAudio || DTSXObjectAudio
    @available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
    private func buildSpatialAudioProducer(
        audioStream: UnsafeMutablePointer<AVStream>, audioDemuxer: Demuxer, sourceAudioStreamIndex: Int32,
        sourceCodecLabel: String, audioHLSCodecs: inout String?, audioLanguage: String?,
        layout: SpatialSpeakerLayout, source: ObjectAudioSource
    ) -> HLSSegmentProducer? {
        let bridge: SpatialAudioBridge
        do {
            let decoder: ObjectAudioDecoding
            switch source {
            case .trueHDAtmos:
                #if TrueHDObjectAudio
                decoder = try TrueHDObjectAudioDecoder()
                #else
                return nil
                #endif
            case .dtsHDMasterAudio:
                #if DTSXObjectAudio
                let dtsx = try DTSXObjectAudioDecoder()
                if audioDemuxer === demuxer { seekToInitialProducerStart(audioDemuxer); demuxerAtInitialProducerStart = true }
                let started = DispatchTime.now()
                let verdict = dtsxVerdict(decoder: dtsx, demuxer: audioDemuxer, streamIndex: sourceAudioStreamIndex)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
                switch verdict {
                case .renders(let p):
                    EngineLog.emitLazy("[HLSVideoEngine] DTS-HD MA track is DTS:X \(p) (first frame, \(String(format: "%.0f", ms)) ms)", category: .session)
                    dtsx.reset(); decoder = dtsx; audioIsConfirmedDTSX = true
                case .refused(let r):
                    EngineLog.emitLazy("[HLSVideoEngine] DTS-HD MA track is not DTS:X this engine renders (\(r)); keeping the channel bridge", category: .session); return nil
                case nil:
                    EngineLog.emitLazy("[HLSVideoEngine] no DTS:X verdict within \(Self.dtsxVerdictPacketBudget) packets or \(Self.dtsxVerdictByteBudget >> 20) MiB; keeping the channel bridge", category: .session); return nil
                }
                #else
                return nil
                #endif
            }
            bridge = try SpatialAudioBridge(
                srcTimeBase: audioStream.pointee.time_base, layout: layout, decoder: decoder,
                format: objectAudioRendering.bedFormat(routeFormat: SpatialBedFormat.forCurrentRoute()) ?? .apac,
                binaural: audioShaping.isBinauralOnly, shaping: audioShaping.shapesBedInPlace ? audioShaping : nil)
        } catch {
            EngineLog.emitLazy("[HLSVideoEngine] ERROR: \(source.name) rendering unavailable (\(error)); keeping the channel bridge", category: .session); return nil
        }
        bridge.onDecoderProducedNothing = bridgeNoOutputHandler(streamIndex: sourceAudioStreamIndex)
        do {
            guard let (producer, _) = try installBridgedProducer(bridge: bridge, audioStream: audioStream, sourceAudioStreamIndex: sourceAudioStreamIndex, audioLanguage: audioLanguage) else { return nil }
            audioHLSCodecs = bridge.hlsCodecs
            let bed = bridge.binaural ? "binaural (\(layout.rawValue))" : "\(bridge.format == .lpcm ? "PCM" : "APAC") \(layout.rawValue)"
            audioPipelineDescription = source == .trueHDAtmos ? "\(sourceCodecLabel) Atmos → \(bed)" : "DTS:X → \(bed)"
            audioDelivery = .bridged; audioIsRenderedBed = !bridge.binaural; audioShapingApplied = bridge.binaural || bridge.shapesBed
            let rendering = source == .trueHDAtmos ? "the stream's channel presentation regressed onto \(layout.rawValue) by its objects" : "bed and heights routed one to one into \(layout.rawValue)"
            EngineLog.emitLazy("[HLSVideoEngine] \(source.name): \(rendering), delivered as \(bridge.hlsCodecs) "
                + (bridge.binaural ? "(binaural stereo for headphones, 24-bit PCM)" : "(\(bridge.format == .lpcm ? "lossless 24-bit PCM" : "lossy"))")
                + (bridge.shapesBed ? ", AE#923 shaped on the bed (\(audioShaping.summary))" : ""), category: .session)
            return producer
        } catch {
            EngineLog.emitLazy("[HLSVideoEngine] \(bridge.format == .lpcm ? "PCM" : "APAC") producer header write failed (\(error)); keeping the channel bridge", category: .session); return nil
        }
    }
    #endif
}
