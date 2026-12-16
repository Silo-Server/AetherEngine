import Foundation
import CoreMedia
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

extension SoftwarePlaybackHost {

    func makeAudioProducer(
        demuxer dem: Demuxer, streamIndex: Int32, isLive: Bool
    ) async throws -> (producer: any SoftwareAudioProducing, route: SoftwareAtmosRoute) {
        guard let stream = dem.stream(at: streamIndex), let par = stream.pointee.codecpar else {
            throw AudioDecoderError.noCodecParameters
        }
        let rendering = HLSVideoEngine.objectAudioRendering(
            objectAudioRendering, codecID: par.pointee.codec_id, rendersDTSX: rendersDTSXObjectAudio)
        if rendering != objectAudioRendering, !isLive {
            EngineLog.emitLazy("[SWHost] audio: DTS:X rendering is off for this load (rendersDTSXObjectAudio false)", category: .swPlayback)
        }
        let shapes = audioShaping.isActive(forSourceChannels: par.pointee.ch_layout.nb_channels)
        func pcm() throws -> (producer: any SoftwareAudioProducing, route: SoftwareAtmosRoute) {
            let decoder = AudioDecoder()
            decoder.shaping = audioShaping
            decoder.bridgeMode = audioBridgeMode
            try decoder.open(stream: stream)
            return (decoder, .pcm)
        }
        let cid = par.pointee.codec_id
        let binauralObjects = audioShaping.isBinauralOnly && rendering != .off && !isLive && (cid == AV_CODEC_ID_TRUEHD || cid == AV_CODEC_ID_DTS)
        let shapedObjects = audioShaping.shapesBedInPlace && rendering != .off && !isLive && [AV_CODEC_ID_TRUEHD, AV_CODEC_ID_DTS, AV_CODEC_ID_EAC3].contains(cid)
        if shapes, !binauralObjects, !shapedObjects {
            EngineLog.emitLazy("[SWHost] audio: AE#923 shaping (\(audioShaping.summary)) keeps the track on the PCM decode", category: .swPlayback)
            return try pcm()
        }
        guard rendering != .off, !isLive else {
            if let note = Self.eac3PCMRouteNote(codecID: cid, rendering: rendering, isLive: isLive, dualLayerRoute: decodesDualLayer) {
                EngineLog.emitLazy(note, category: .swPlayback)
            }
            return try pcm()
        }
        func stillLive() throws { if stopRequested || Task.isCancelled { throw CancellationError() } }

        var probe: SoftwareEAC3Passthrough.Probe = .notEAC3
        if cid == AV_CODEC_ID_EAC3 {
            probe = await BlockingWork.detached(priority: .userInitiated) { Self.firstEAC3Entry(demuxer: dem, streamIndex: streamIndex) }.value
            try stillLive()
        }
        if HLSVideoEngine.needsTrueHDMajorSyncVerdict(codecID: cid, profile: par.pointee.profile, rendering: rendering) {
            let peek = await BlockingWork.detached(priority: .userInitiated) { HLSVideoEngine.trueHDMajorSyncVerdict(demuxer: dem, streamIndex: streamIndex) }.value
            try stillLive()
            if peek.isAtmos == true { par.pointee.profile = AV_PROFILE_TRUEHD_ATMOS }
            EngineLog.emitLazy("[SWHost] audio: \(peek.summary)", category: .swPlayback)
        }
        let joc = probe.entry
        let route = SoftwareAtmosRoute.route(
            codecID: cid, profile: par.pointee.profile, sampleRate: par.pointee.sample_rate,
            channels: par.pointee.ch_layout.nb_channels, framesPerPacket: par.pointee.frame_size,
            isLive: isLive, rendering: rendering, confirmedJOC: joc?.carriesJOC == true, shapesBed: audioShaping.shapesBedInPlace)
        switch route {
        case .pcm:
            if cid == AV_CODEC_ID_EAC3 {
                EngineLog.emitLazy("[SWHost] audio: E-AC-3 stays PCM (\(probe.pcmReason(channels: par.pointee.ch_layout.nb_channels)))", category: .swPlayback)
            } else if let reason = SoftwareAtmosRoute.apacRefusal(codecID: cid, profile: par.pointee.profile, sampleRate: par.pointee.sample_rate, rendering: rendering) {
                EngineLog.emitLazy("[SWHost] audio: stays PCM (\(reason))", category: .swPlayback)
            }
            return try pcm()
        case .compressedEAC3JOC:
            guard let joc else { return try pcm() }
            if shapes {
                EngineLog.emitLazy("[SWHost] audio: AE#923 shaping (\(audioShaping.summary)) keeps E-AC-3 JOC on the PCM decode: the compressed hand-off has no PCM to shape", category: .swPlayback)
                return try pcm()
            }
            do {
                let producer = try SoftwareEAC3Passthrough(stream: stream, formatDescription: joc.formatDescription)
                AtmosDecoderPrimer.shared.begin()
                EngineLog.emitLazy("[SWHost] audio: E-AC-3 JOC goes to the renderer compressed (Atmos decode)", category: .swPlayback)
                return (producer, route)
            } catch {
                EngineLog.emitLazy("[SWHost] audio: E-AC-3 JOC passthrough unavailable (\(error)); PCM decode", category: .swPlayback)
                return try pcm()
            }
        case .decodedEAC3JOC(let layout):
            guard let joc else { return try pcm() }
            #if !os(tvOS)
            await atmosPrimerWait()
            try stillLive()
            #endif
            do {
                AtmosDecoderPrimer.shared.begin()
                let producer = try SoftwareEAC3AtmosDecoder(
                    stream: stream, entry: joc, layout: layout, shaping: audioShaping.shapesBedInPlace ? audioShaping : nil)
                EngineLog.emitLazy("[SWHost] audio: E-AC-3 JOC decoded by the system into \(layout.rawValue) as PCM for the renderer", category: .swPlayback)
                return (producer, route)
            } catch {
                EngineLog.emitLazy("[SWHost] audio: E-AC-3 JOC system decode unavailable (\(error)); PCM decode", category: .swPlayback)
                return try pcm()
            }
        case .apac(let layout), .pcmBed(let layout):
            guard #available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *) else { return try pcm() }
            let format: SpatialBedFormat = route == .pcmBed(layout) ? .lpcm : .apac
            let producer = await makeAPACProducer(
                demuxer: dem, stream: stream, streamIndex: streamIndex, layout: layout, format: format,
                binaural: binauralObjects, shaping: shapedObjects ? audioShaping : nil)
            if let settled = try Self.settleAPACProducer(producer, stopped: stopRequested || Task.isCancelled) {
                return (settled, binauralObjects ? .binauralBed(layout) : route)
            }
            return try pcm()
        case .binauralBed:
            return try pcm()
        }
    }

    nonisolated static func eac3PCMRouteNote(
        codecID: AVCodecID, rendering: ObjectAudioRendering, isLive: Bool, dualLayerRoute: Bool
    ) -> String? {
        guard dualLayerRoute, codecID == AV_CODEC_ID_EAC3, rendering == .off || isLive else { return nil }
        return "[SWHost] audio: E-AC-3 on the dual-layer route is decoded to PCM (\(isLive ? "live source" : "objectAudioRendering off")); "
            + "a JOC (Atmos) track plays as its channel bed, without the objects"
    }

    nonisolated static func settleAPACProducer(_ producer: (any SoftwareAudioProducing)?, stopped: Bool) throws -> (any SoftwareAudioProducing)? {
        if stopped { producer?.close(); throw CancellationError() }
        return producer
    }

    nonisolated static func firstEAC3Entry(demuxer: Demuxer, streamIndex: Int32) -> SoftwareEAC3Passthrough.Probe {
        var result: SoftwareEAC3Passthrough.Probe = .noAudioPacket
        var heldBytes = 0, attempts = 0, budgetHit = false
        try? demuxer.peekPackets(maxPackets: SoftwareAtmosRoute.jocPeekPacketBudget) { packet -> Bool in
            heldBytes += Int(max(packet.pointee.size, 0))
            if heldBytes > SoftwareAtmosRoute.jocPeekByteBudget { budgetHit = true; return true }
            guard packet.pointee.stream_index == streamIndex, packet.pointee.size > 0 else { return false }
            attempts += 1
            let entry = demuxer.withStream(at: streamIndex) { s -> SoftwareEAC3Passthrough.Entry? in
                s.pointee.codecpar.flatMap { SoftwareEAC3Passthrough.entry(codecpar: $0, packet: packet) }
            } ?? nil
            if let entry { result = .found(entry); return true }
            result = .dec3BuildFailed
            return attempts >= SoftwareAtmosRoute.jocBoxAttempts
        }
        if case .noAudioPacket = result, budgetHit { return .budgetExhausted }
        return result
    }

#if TrueHDObjectAudio || DTSXObjectAudio
    @available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
    private func makeAPACProducer(
        demuxer dem: Demuxer, stream: UnsafeMutablePointer<AVStream>, streamIndex: Int32,
        layout: SpatialSpeakerLayout, format: SpatialBedFormat, binaural: Bool, shaping: AudioShaping?
    ) async -> (any SoftwareAudioProducing)? {
        let par = stream.pointee.codecpar.pointee
        guard let source = HLSVideoEngine.objectAudioSource(codecID: par.codec_id, profile: par.profile) else { return nil }
        let decoder: ObjectAudioDecoding
        do {
            switch source {
            case .trueHDAtmos:
                #if TrueHDObjectAudio
                decoder = try TrueHDObjectAudioDecoder()
                #else
                EngineLog.emitLazy("[SWHost] audio: built without the TrueHDObjectAudio trait; PCM decode", category: .swPlayback)
                return nil
                #endif
            case .dtsHDMasterAudio:
                #if DTSXObjectAudio
                let dtsx = try DTSXObjectAudioDecoder()
                nonisolated(unsafe) let verdictDecoder = dtsx
                let verdict = await BlockingWork.detached(priority: .userInitiated) {
                    HLSVideoEngine.dtsxVerdict(decoder: verdictDecoder, demuxer: dem, streamIndex: streamIndex)
                }.value
                guard !stopRequested, !Task.isCancelled else { return nil }
                guard case .renders(let presentation) = verdict else {
                    EngineLog.emitLazy("[SWHost] audio: DTS-HD MA track is not DTS:X this build renders; PCM decode", category: .swPlayback)
                    return nil
                }
                EngineLog.emitLazy("[SWHost] audio: DTS-HD MA track is DTS:X \(presentation)", category: .swPlayback)
                dtsx.reset()
                decoder = dtsx
                #else
                EngineLog.emitLazy("[SWHost] audio: built without the DTSXObjectAudio trait; PCM decode", category: .swPlayback)
                return nil
                #endif
            }
            let bridge = try SpatialAudioBridge(
                srcTimeBase: stream.pointee.time_base, layout: layout, decoder: decoder,
                format: format, binaural: binaural, shaping: shaping)
            bridge.onDecoderProducedNothing = { stats in
                EngineLog.emitLazy("[SWHost] ERROR: \(source.name) object decoder produced nothing: \(stats.summary)", category: .swPlayback)
            }
            EngineLog.emitLazy("[SWHost] audio: \(source.name) rendered into \(layout.rawValue) as "
                           + (binaural ? "binaural stereo PCM" : format == .lpcm ? "PCM" : "APAC") + " for the renderer"
                           + (bridge.shapesBed ? ", AE#923 shaped on the bed (\(shaping?.summary ?? ""))" : ""), category: .swPlayback)
            return SoftwareAPACProducer(bridge: bridge, stream: stream)
        } catch {
            EngineLog.emitLazy("[SWHost] audio: \(source.name) APAC route unavailable (\(error)); PCM decode", category: .swPlayback)
            return nil
        }
    }
#else
    @available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *)
    private func makeAPACProducer(
        demuxer dem: Demuxer, stream: UnsafeMutablePointer<AVStream>, streamIndex: Int32,
        layout: SpatialSpeakerLayout, format: SpatialBedFormat, binaural: Bool, shaping: AudioShaping?
    ) async -> (any SoftwareAudioProducing)? {
        EngineLog.emitLazy("[SWHost] audio: built without an object-audio trait; PCM decode", category: .swPlayback)
        return nil
    }
#endif
}
