import Foundation
import AetherLibavcodec
import AetherLibavutil

/// Pure decision matrix and receiver watchdog for the AirPlay hardware video transcode route.
enum AirPlayTranscodeDecision: Equatable {
    case taken(VideoTranscodeCodec), notTaken(Reason)

    enum Reason: String, Equatable {
        case preferenceOff, receiverPlaysSource, live, forwardOnlySource, hostAskedForSoftware
        case softwareOnlyStage, noDecodablePicture, noHardwareEncoder, receiverRefusedEveryCodec
    }

    var codec: VideoTranscodeCodec? { if case .taken(let c) = self { return c }; return nil }

    struct ReceiverRefusals: Equatable, Sendable { var hevc = false, h264 = false }

    struct RefusalBook: Equatable, Sendable {
        struct Entry: Equatable, Sendable { var count: Int, lastRefusedAt: Double }
        static let firstRefusalLifetime: Double = 600
        private(set) var entries: [VideoTranscodeCodec: Entry] = [:]

        mutating func refuse(_ codec: VideoTranscodeCodec, at now: Double) {
            entries[codec] = Entry(count: (entries[codec]?.count ?? 0) + 1, lastRefusedAt: now)
        }
        mutating func started(_ codec: VideoTranscodeCodec) { entries[codec] = nil }
        func refuses(_ codec: VideoTranscodeCodec, at now: Double) -> Bool {
            guard let e = entries[codec] else { return false }
            return e.count >= 2 || now - e.lastRefusedAt < Self.firstRefusalLifetime
        }
        func refusals(at now: Double) -> ReceiverRefusals { .init(hevc: refuses(.hevc, at: now), h264: refuses(.h264, at: now)) }
    }

    struct Source: Equatable {
        var codecID: AVCodecID, width: Int32, height: Int32, isTenBit: Bool, isHDR: Bool, routedSoftware: Bool
        var isLive: Bool, isSeekable: Bool, hostAskedForSoftware: Bool, softwareOnlyStage: Bool, softwareCannotRepresent: Bool

        init(codecID: AVCodecID, width: Int32, height: Int32, isTenBit: Bool, isHDR: Bool, routedSoftware: Bool,
             isLive: Bool = false, isSeekable: Bool = true, hostAskedForSoftware: Bool = false,
             softwareOnlyStage: Bool = false, softwareCannotRepresent: Bool = false) {
            self.codecID = codecID; self.width = width; self.height = height
            self.isTenBit = isTenBit; self.isHDR = isHDR; self.routedSoftware = routedSoftware
            self.isLive = isLive; self.isSeekable = isSeekable
            self.hostAskedForSoftware = hostAskedForSoftware; self.softwareOnlyStage = softwareOnlyStage
            self.softwareCannotRepresent = softwareCannotRepresent
        }

        init(codecpar: UnsafePointer<AVCodecParameters>, routedSoftware: Bool, isLive: Bool, isSeekable: Bool,
             hostAskedForSoftware: Bool, softwareOnlyStage: Bool, softwareCannotRepresent: Bool) {
            let par = codecpar.pointee
            let depth = av_pix_fmt_desc_get(AVPixelFormat(rawValue: par.format)).map { Int($0.pointee.comp.0.depth) } ?? 8
            self.init(codecID: par.codec_id, width: par.width, height: par.height, isTenBit: depth > 8,
                      isHDR: par.color_trc == AVCOL_TRC_SMPTE2084 || par.color_trc == AVCOL_TRC_ARIB_STD_B67,
                      routedSoftware: routedSoftware, isLive: isLive, isSeekable: isSeekable,
                      hostAskedForSoftware: hostAskedForSoftware, softwareOnlyStage: softwareOnlyStage,
                      softwareCannotRepresent: softwareCannotRepresent)
        }
    }

    enum ReceiverStart: Equatable { case started, refused, keepWatching }

    struct StartWatch: Equatable {
        static let largestPlaybackStep: Double = 1.5
        private var lastPosition: Double, windowStartedAt: Double
        private(set) var progressed: Double = 0

        init(position: Double, at now: Double) { lastPosition = position; windowStartedAt = now }

        mutating func observe(position: Double, at now: Double, deadline: Double) -> ReceiverStart {
            let step = position - lastPosition; lastPosition = position
            if step < 0 || step > Self.largestPlaybackStep { progressed = 0; windowStartedAt = now; return .keepWatching }
            progressed += step
            if progressed >= AirPlayPlaylistDecision.startedClockAdvance { return .started }
            return now - windowStartedAt >= deadline ? .refused : .keepWatching
        }
    }

    static func receiverNeedsTranscode(codecID: AVCodecID, routedSoftware: Bool) -> Bool {
        routedSoftware || codecID == AV_CODEC_ID_AV1
    }

    static func decide(enabled: Bool, source: Source, refusals: ReceiverRefusals,
                       hardwareEncoder: (VideoTranscodeCodec) -> Bool) -> AirPlayTranscodeDecision {
        guard enabled else { return .notTaken(.preferenceOff) }
        guard receiverNeedsTranscode(codecID: source.codecID, routedSoftware: source.routedSoftware) else { return .notTaken(.receiverPlaysSource) }
        guard !source.isLive else { return .notTaken(.live) }
        guard source.isSeekable else { return .notTaken(.forwardOnlySource) }
        guard !source.hostAskedForSoftware else { return .notTaken(.hostAskedForSoftware) }
        guard !source.softwareOnlyStage else { return .notTaken(.softwareOnlyStage) }
        guard !source.softwareCannotRepresent else { return .notTaken(.noDecodablePicture) }
        if !refusals.hevc, hardwareEncoder(.hevc) { return .taken(.hevc) }
        if source.isHDR { return .notTaken(refusals.hevc ? .receiverRefusedEveryCodec : .noHardwareEncoder) }
        if !refusals.h264, hardwareEncoder(.h264) { return .taken(.h264) }
        return .notTaken(refusals.hevc || refusals.h264 ? .receiverRefusedEveryCodec : .noHardwareEncoder)
    }

    var logLine: String? {
        switch self {
        case .taken(let codec):
            "[AirPlay] transcode route taken: the receiver cannot be handed this source, encoding it to \(codec.rawValue) on the hardware encoder so it gets the picture"
        case .notTaken(.preferenceOff), .notTaken(.receiverPlaysSource): nil
        case .notTaken(let reason):
            "[AirPlay] transcode route not taken (\(reason.rawValue)); the source stays on the route the routing chose, and a receiver gets no picture of what that route cannot hand it"
        }
    }
}

extension AetherEngine {
    static let airPlayTranscodeStartSeconds: Double = 20
    nonisolated static func monotonicSeconds() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    nonisolated static func transcodeCarriedByRebuild(
        sessionCodec: VideoTranscodeCodec?, optionOn: Bool, preferenceRoutesSoftware: Bool, receiverRefusesCodec: Bool
    ) -> VideoTranscodeCodec? {
        guard let sessionCodec, optionOn, !preferenceRoutesSoftware, !receiverRefusesCodec else { return nil }
        return sessionCodec
    }

    @MainActor
    func armAirPlayTranscodeWatchdog(gen: UInt64) {
        airPlayTranscodeWatchdog?.cancel(); airPlayTranscodeWatchdog = nil
        guard airPlayActive, let codec = sessionVideoTranscodeCodec, !loadedOptions.isLive else { return }
        var watch = AirPlayTranscodeDecision.StartWatch(position: nativeClockSeconds, at: Self.monotonicSeconds())
        airPlayTranscodeWatchdog = Task { @MainActor [weak self] in
            let armedAt = Self.monotonicSeconds()
            while true {
                try? await Task.sleep(nanoseconds: UInt64(AetherEngine.airPlayProgressPollSeconds * 1_000_000_000))
                guard let self, !Task.isCancelled, self.loadGeneration == gen, self.airPlayActive,
                      self.sessionVideoTranscodeCodec == codec, let host = self.nativeHost else { return }
                guard host.transportIntentIsPlaying else {
                    watch = AirPlayTranscodeDecision.StartWatch(position: self.nativeClockSeconds, at: Self.monotonicSeconds()); continue
                }
                guard self.airPlayReceiverStartIsJudgeable(host: host) else {
                    EngineLog.emitLazy("[AirPlay] the item failed on this side; no verdict on the \(codec.rawValue) transcode", category: .engine)
                    return
                }
                let now = Self.monotonicSeconds()
                switch watch.observe(position: self.nativeClockSeconds, at: now, deadline: AetherEngine.airPlayTranscodeStartSeconds) {
                case .keepWatching: continue
                case .started:
                    if let uid = Self.currentAirPlayReceiverUID() { self.airPlayReceiversRefusingTranscode[uid]?.started(codec) }
                    return
                case .refused: self.handleRefusedAirPlayTranscode(codec: codec, elapsed: now - armedAt); return
                }
            }
        }
    }

    @MainActor
    private func handleRefusedAirPlayTranscode(codec: VideoTranscodeCodec, elapsed: Double) {
        guard let uid = Self.currentAirPlayReceiverUID() else { return }
        airPlayReceiversRefusingTranscode[uid, default: .init()].refuse(codec, at: Self.monotonicSeconds())
        EngineLog.emitLazy("[AirPlay] receiver did not start the \(codec.rawValue) transcode in \(String(format: "%.1f", elapsed))s; remembered for this receiver, deciding the route again", category: .session)
        guard interlaceRouteReopensAtPosition else {
            airPlayTranscodeRefusalAwaitsLoad = true; recomputeAirPlayRouteAwaitsLoad(); return
        }
        Task {
            do { try await reloadAtCurrentPosition() }
            catch { EngineLog.emitLazy("[AirPlay] transcode route reload failed: \(error)", category: .engine) }
        }
    }
}
