import Foundation
import AetherLibavcodec

/// AE#460: session-preserving reload that corrects `LoadOptions` in place.
extension AetherEngine {

    /// Rebuild the session at the current playhead with one or more `LoadOptions` changed (#460).
    @discardableResult
    public func reloadAtCurrentPosition(
        applying change: (inout LoadOptions) -> Void
    ) async throws -> SessionOptionCorrectionOutcome {
        var proposed = loadedOptions; change(&proposed)
        let refused = SessionOptionCorrection.refusedFields(from: loadedOptions, to: proposed)
        guard refused.isEmpty else {
            EngineLog.emitLazy("[AetherEngine] #460: correction refused, load identity is not correctable: \(refused.joined(separator: ", "))", category: .engine)
            throw AetherEngineError.loadIdentityNotCorrectable(fields: refused)
        }
        if let (refusal, logLine) = SessionOptionCorrection.sessionRefusal(
            baseRefusal: sessionReloadRefusal, isCustomSource: isCustomSource, routedSoftware: playbackBackend == .software,
            codecID: lastDetectedVideoCodec, dvProfile: routedDVProfile, dvBLCompatID: sourceDVBLCompatID,
            baseLayerPresentable: sourceDolbyVisionBaseLayerPresentable,
            hasCompanionAudioReader: (customReader as? LiveIngestSourceInfo)?.companionAudioReader != nil,
            current: loadedOptions, proposed: proposed) {
            EngineLog.emitLazy(logLine, category: .engine)
            throw AetherEngineError.sessionNotReloadable(refusal)
        }
        if SessionOptionCorrection.turnsUpscaleOn(current: loadedOptions, proposed: proposed) {
            UpscaleCostMemories.forget()
            EngineLog.emitLazy("[Upscale] turned on again: remembered overruns forgotten, the stage is tried as asked", category: .engine)
        }
        let changed = SessionOptionCorrection.changedFields(from: loadedOptions, to: proposed)
        let resumesTornDownSession = backgroundTeardownSelection != nil
        let (applied, sessionOwned, loadDecided) = SessionOptionCorrection.partitionChanges(changed, sessionOwnsTransport: !resumesTornDownSession)
        if !applied.isEmpty || (sessionOwned.isEmpty && (loadDecided.isEmpty || resumesTornDownSession)) {
            EngineLog.emitLazy(applied.isEmpty
                ? "[AetherEngine] #460: reload applying no option change (session already on these options)"
                : "[AetherEngine] #460: reload applying \(applied.joined(separator: ", "))", category: .engine)
        }
        if !sessionOwned.isEmpty {
            EngineLog.emitLazy("[AetherEngine] #460: \(sessionOwned.joined(separator: ", ")) not applied, the session owns it: the rebuild comes back in the transport state the session is in, not the one a mount was given (AE#464 round 2). Call play() / pause() to change it", category: .engine)
        }
        if !loadDecided.isEmpty {
            EngineLog.emitLazy("[AetherEngine] #460: \(loadDecided.joined(separator: ", ")) not applied to this session: the load decided it together with the display rate it asked for, and a rebuild keeps that decision (#853). It takes effect at the next load", category: .engine)
        }
        if applied.isEmpty, !sessionOwned.isEmpty || (!loadDecided.isEmpty && !resumesTornDownSession) {
            EngineLog.emitLazy("[AetherEngine] #460: correction complete without a rebuild, every field it changed is the session's own (AE#464 round 4)", category: .engine)
            if loadDecided.contains("inverseTelecine") { setLoadedInverseTelecine(proposed.inverseTelecine) }
            return SessionOptionCorrectionOutcome(applied: applied, sessionOwned: sessionOwned + loadDecided, rebuilt: false)
        }
        if !resumesTornDownSession, sessionOwned.isEmpty, loadDecided.isEmpty,
           SessionOptionCorrection.handlingChangeKeepsRoute(applied: applied, current: loadedOptions, proposed: proposed, routedProfile: routedDVProfile) {
            setLoadedDolbyVisionHandling(proposed.dolbyVisionHandling)
            EngineLog.emitLazy("[AetherEngine] #460: correction complete without a rebuild, dolbyVisionHandling=\(proposed.dolbyVisionHandling.rawValue) resolves to the handling this DV Profile \(routedDVProfile ?? 0) source already plays under (AE#1157)", category: .engine)
            return SessionOptionCorrectionOutcome(applied: applied, sessionOwned: [], rebuilt: false)
        }
        let hdr10PlusHandlingChanged = proposed.hdr10PlusHandling != loadedOptions.hdr10PlusHandling
        applySessionOptionCorrection(proposed)
        if hdr10PlusHandlingChanged { forgetHDR10PlusEvidence() }
        endRecordingIfRunning(reason: .sourceReset)
        try await reloadAtCurrentPosition()
        return SessionOptionCorrectionOutcome(applied: applied, sessionOwned: sessionOwned + loadDecided, rebuilt: true)
    }

    /// Why `reloadAtCurrentPosition` would rebuild nothing for this session, or nil when it can rebuild it (#460).
    public var sessionReloadRefusal: SessionReloadRefusal? {
        guard loadedURL != nil else { return .noActiveSession }
        return (isCustomSource && !customSourceIsSeekable) ? .customSourceNotSeekable : nil
    }
}

/// What a session-preserving correction did (#460, AE#464 round 4).
public struct SessionOptionCorrectionOutcome: Sendable, Equatable {
    public let applied: [String]
    public let sessionOwned: [String]
    public let rebuilt: Bool
    public init(applied: [String], sessionOwned: [String], rebuilt: Bool) {
        self.applied = applied; self.sessionOwned = sessionOwned; self.rebuilt = rebuilt
    }
}

/// Why a session cannot be rebuilt in place (#460).
public enum SessionReloadRefusal: String, Sendable, Equatable, CustomStringConvertible {
    case noActiveSession, customSourceNotSeekable, softwarePathCannotRepresentSource, demuxedAudioLiveIsNativeOnly
    case dualLayerRouteNeedsFreshLoad, upscaleRouteNeedsFreshLoad, videoProcessingRouteNeedsFreshLoad, untaggedVideoColorNeedsFreshLoad

    public var description: String {
        switch self {
        case .noActiveSession: return "no active session"
        case .customSourceNotSeekable: return "the custom source is not seekable"
        case .softwarePathCannotRepresentSource: return "the software path cannot represent this source's Dolby Vision signal"
        case .demuxedAudioLiveIsNativeOnly: return "this live source's audio is delivered separately and merged on the native path only"
        case .dualLayerRouteNeedsFreshLoad: return "the dual-layer Dolby Vision route of a custom source is decided by load(), not by a rebuild"
        case .upscaleRouteNeedsFreshLoad: return "the low-resolution upscale route of a custom source is decided by load(), not by a rebuild"
        case .videoProcessingRouteNeedsFreshLoad: return "the picture processing route of a custom source is decided by load(), not by a rebuild"
        case .untaggedVideoColorNeedsFreshLoad: return "the colour route of a custom source's untagged stream is decided by load(), not by a rebuild"
        }
    }
}

/// Policy rules governing which `LoadOptions` changes a running session can apply in place (#460).
enum SessionOptionCorrection {
    private struct IdentityDescriptor: Sendable {
        let name: String
        let differs: @Sendable (LoadOptions, LoadOptions) -> Bool
        init<T: Equatable & Sendable>(_ name: String, _ read: @escaping @Sendable (LoadOptions) -> T) {
            self.name = name; self.differs = { read($0) != read($1) }
        }
    }

    private static let identityDescriptors: [IdentityDescriptor] = [
        .init("sourceDiagnosticsContext") { $0.sourceDiagnosticsContext }, .init("isLive") { $0.isLive },
        .init("audioOnly") { $0.audioOnly }, .init("nativeRemoteHLS") { $0.nativeRemoteHLS },
        .init("sequentialOrigin") { $0.sequentialOrigin }, .init("heldSourceConnection") { $0.heldSourceConnection },
        .init("sharedOutputRole") { $0.sharedOutputRole }, .init("timelineOrigin") { $0.effectiveTimelineOrigin },
        .init("decryption") { $0.decryption },
    ]

    static let loadIdentityFields: [String] = identityDescriptors.map(\.name)
    static let sessionOwnedFields: [String] = ["autoplay"]
    static let loadDecidedFields: [String] = ["inverseTelecine"]

    static func partitionChanges(_ changed: [String], sessionOwnsTransport: Bool) -> (applied: [String], sessionOwned: [String], loadDecided: [String]) {
        let loadDecided = changed.filter { loadDecidedFields.contains($0) }, rest = changed.filter { !loadDecidedFields.contains($0) }
        guard sessionOwnsTransport else { return (rest, [], loadDecided) }
        return (rest.filter { !sessionOwnedFields.contains($0) }, rest.filter { sessionOwnedFields.contains($0) }, loadDecided)
    }

    static func refusedFields(from current: LoadOptions, to proposed: LoadOptions) -> [String] {
        identityDescriptors.compactMap { $0.differs(current, proposed) ? $0.name : nil }
    }

    static func sessionRefusal(
        baseRefusal: SessionReloadRefusal?, isCustomSource: Bool, routedSoftware: Bool, codecID: AVCodecID,
        dvProfile: Int?, dvBLCompatID: Int?, baseLayerPresentable: Bool, hasCompanionAudioReader: Bool,
        current: LoadOptions, proposed: LoadOptions
    ) -> (refusal: SessionReloadRefusal, logLine: String)? {
        if let baseRefusal { return (baseRefusal, "[AetherEngine] #460: correction refused, session cannot be rebuilt in place: \(baseRefusal.rawValue)") }
        if let r = decodePathRefusal(
            routedSoftware: routedSoftware, preferred: proposed.preferredDecodePath, codecID: codecID, dvProfile: dvProfile, dvBLCompatID: dvBLCompatID,
            presentsDolbyVisionBaseLayer: proposed.dolbyVisionHandling.resolved(forDolbyVisionProfile: dvProfile) == .baseLayerOnly && baseLayerPresentable,
            isLive: current.isLive, hasCompanionAudioReader: hasCompanionAudioReader) {
            return (r, "[AetherEngine] #461: decode-path correction refused, the software path cannot serve this session: \(r.rawValue)")
        }
        let customChecks: [(SessionReloadRefusal?, String)] = [
            (dualLayerRouteRefusal(isCustomSource: isCustomSource, current: current, proposed: proposed, dvProfile: dvProfile), "[AetherEngine] DV P7 dual-layer: preferDualLayerDolbyVision / dualLayerRoute / dolbyVisionHandling correction refused"),
            (upscaleRouteRefusal(isCustomSource: isCustomSource, current: current, proposed: proposed), "[AetherEngine] upscalesLowResolutionVideo / upscaleScaler / upscalesFullHDVideo / ewaLanczos correction refused"),
            (videoProcessingRouteRefusal(isCustomSource: isCustomSource, current: current, proposed: proposed), "[AetherEngine] videoProcessing correction refused"),
            (untaggedVideoColorRefusal(isCustomSource: isCustomSource, current: current, proposed: proposed), "[AetherEngine] untaggedVideoColor correction refused"),
        ]
        for (refusal, prefix) in customChecks {
            if let refusal { return (refusal, "\(prefix), \(refusal.rawValue): a custom source keeps the route it was loaded with; load() it again with the new option") }
        }
        return nil
    }

    static func decodePathRefusal(
        routedSoftware: Bool, preferred: DecodePath, codecID: AVCodecID, dvProfile: Int?, dvBLCompatID: Int?,
        presentsDolbyVisionBaseLayer: Bool = false, isLive: Bool, hasCompanionAudioReader: Bool
    ) -> SessionReloadRefusal? {
        guard !routedSoftware && VideoRoutingPolicy.usesSoftwarePath(routedSoftware: routedSoftware, preferred: preferred) else { return nil }
        if VideoRoutingPolicy.softwarePathCannotRepresent(codecID: codecID, dvProfile: dvProfile, dvBlCompatID: dvBLCompatID,
                                                          presentsDolbyVisionBaseLayer: presentsDolbyVisionBaseLayer) { return .softwarePathCannotRepresentSource }
        return isDemuxedAudioLive(isLive: isLive, hasCompanionAudioReader: hasCompanionAudioReader) ? .demuxedAudioLiveIsNativeOnly : nil
    }

    static func isDemuxedAudioLive(isLive: Bool, hasCompanionAudioReader: Bool) -> Bool { isLive && hasCompanionAudioReader }

    static func handlingChangeKeepsRoute(applied: [String], current: LoadOptions, proposed: LoadOptions, routedProfile: Int?) -> Bool {
        applied == ["dolbyVisionHandling"]
            && current.dolbyVisionHandling.resolved(forDolbyVisionProfile: routedProfile) == proposed.dolbyVisionHandling.resolved(forDolbyVisionProfile: routedProfile)
    }

    static func dualLayerRouteRefusal(isCustomSource: Bool, current: LoadOptions, proposed: LoadOptions, dvProfile: Int?) -> SessionReloadRefusal? {
        guard DualLayerRouteDecision.isBuiltIn, isCustomSource, dvProfile == 7 else { return nil }
        let moved = proposed.preferDualLayerDolbyVision != current.preferDualLayerDolbyVision
            || (proposed.preferDualLayerDolbyVision && (
                proposed.dolbyVisionHandling.resolved(forDolbyVisionProfile: 7) != current.dolbyVisionHandling.resolved(forDolbyVisionProfile: 7)
                || proposed.dualLayerRoute != current.dualLayerRoute))
        return moved ? .dualLayerRouteNeedsFreshLoad : nil
    }

    static func upscaleRouteRefusal(isCustomSource: Bool, current: LoadOptions, proposed: LoadOptions) -> SessionReloadRefusal? {
        guard isCustomSource else { return nil }
        let turnsOn = (proposed.upscalesLowResolutionVideo && !current.upscalesLowResolutionVideo) || (proposed.upscalesFullHDVideo && !current.upscalesFullHDVideo)
        let switchesScaler = current.upscalesLowResolutionVideo && proposed.upscalesLowResolutionVideo && current.upscaleScaler != proposed.upscaleScaler
        let runsLanczos = proposed.upscalesFullHDVideo || (proposed.upscalesLowResolutionVideo && proposed.upscaleScaler != .lineArt)
        return (turnsOn || switchesScaler || (runsLanczos && current.ewaLanczos != proposed.ewaLanczos)) ? .upscaleRouteNeedsFreshLoad : nil
    }

    static func turnsUpscaleOn(current: LoadOptions, proposed: LoadOptions) -> Bool {
        (proposed.upscalesLowResolutionVideo || proposed.upscalesFullHDVideo) && !(current.upscalesLowResolutionVideo || current.upscalesFullHDVideo)
    }

    static func videoProcessingRouteRefusal(isCustomSource: Bool, current: LoadOptions, proposed: LoadOptions) -> SessionReloadRefusal? {
        guard isCustomSource, let next = proposed.videoProcessing, next != current.videoProcessing else { return nil }
        return .videoProcessingRouteNeedsFreshLoad
    }

    static func untaggedVideoColorRefusal(isCustomSource: Bool, current: LoadOptions, proposed: LoadOptions) -> SessionReloadRefusal? {
        guard isCustomSource, proposed.untaggedVideoColor != current.untaggedVideoColor else { return nil }
        return .untaggedVideoColorNeedsFreshLoad
    }

    static func changedFields(from current: LoadOptions, to proposed: LoadOptions) -> [String] {
        guard current != proposed else { return [] }
        return zip(Mirror(reflecting: current).children, Mirror(reflecting: proposed).children).compactMap { lhs, rhs -> String? in
            guard let label = lhs.label else { return nil }
            let differs: Bool
            switch label {
            case "httpRequestAuthorization": differs = current.httpRequestAuthorization != proposed.httpRequestAuthorization
            case "externalSubtitles": differs = current.externalSubtitles != proposed.externalSubtitles
            default: differs = describe(lhs.value) != describe(rhs.value)
            }
            return differs ? label : nil
        }
    }

    private static func describe(_ value: Any) -> String {
        if let headers = value as? [String: String] { return headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{1}") }
        return String(describing: value)
    }

    /// Every field `LoadOptions` carries, pinned in `Mirror` order by `Issue460SessionOptionCorrectionTests`.
    static let knownFields: [String] = [
        "sourceDiagnosticsContext", "omitCriteriaColorExtensions", "suppressDisplayCriteria", "displayCriteriaOwner", "httpHeaders", "httpRequestAuthorization", "decryption", "nativeVideoFrameDiagnostics", "nativeVideoFrameRecovery", "hostRetriesExhaustedLiveReplay",
        "keepDvh1TagWithoutDV", "forceDolbyVisionOnNonDVDisplay", "preferHDR10PlusOverForcedDolbyVision", "dolbyVisionHandling", "hdr10PlusHandling", "untaggedVideoColor", "preferDualLayerDolbyVision", "dualLayerRoute", "foldsDolbyVisionFEL", "upscalesLowResolutionVideo", "upscaleScaler", "upscalesFullHDVideo", "ewaLanczos", "videoProcessing", "matchContentEnabled",
        "panelIsInHDRMode", "attemptsHDRMasterOnUnprovenPanel", "panelPresentsDolbyVision", "audioBridgeMode", "objectAudioRendering", "rendersDTSXObjectAudio", "stereoPresentation", "isLive", "audioOnly", "dvrWindowSeconds", "softwareDVRRetention", "liveDVRByteBudget",
        "liveBlockingReload", "liveJoinProfile", "sourceOpenPolicy", "detourBlockBudgetSeconds", "trailingIndexPrefetchBytes", "sourceIdentity", "liveStartupGraceSeconds", "liveStartupSingleSegmentMinimumSeconds", "liveEdgeCushionSeconds", "liveJoinStartsImmediately", "liveRebufferResumeSeconds", "liveJoinsAtPlaylistStart", "liveSourcePlacesStart", "startsWithFirstAudioTrack", "clampsLiveResumeToWindow", "nativeRemoteHLS", "nativeRemoteHLSIngestFallback", "nativeRemoteHLSReadinessBudgetSeconds", "timelineOrigin",
        "preserveASSMarkup", "prepareNativeSubtitles", "recognizesBitmapSubtitleText", "eagerNativeSubtitleReaders", "nativeAudioTrackMenu", "serveIFramePlaylist", "generatesBackgroundScrubPreviews", "confirmAtmos", "nativeSubtitlePreferredLanguages", "sequentialOrigin", "maxConcurrentSourceRequests", "heldSourceConnection",
        "declaredDurationSeconds", "probesize", "maxAnalyzeDuration", "skipsContainerAttachments", "readsContainerAttachmentsAtOpen", "readsContainerAttachmentsAtFirstFrame", "preferredAudioLanguages", "preferredSubtitleLanguages", "externalSubtitles", "initialSubtitleTrackID", "forwardBufferSegments", "sessionCacheByteBudget", "sessionCacheHardLimitBytes", "sessionCacheFreeReserveBytes", "segmentMemoryLimits", "softwarePacketCacheStorage", "retainsSessionCacheAfterStop", "progressiveSegmentDelivery", "autoplay",
        "audioDelaySeconds", "audioShaping", "normalizationGainDB", "teletextPage", "deinterlaceMode", "deinterlaceFieldRate", "deinterlaceDecomb", "inverseTelecine", "softwarePathHardwareDecode", "preferredDecodePath", "transcodesVideoForAirPlayReceiver", "escalatesToSoftwarePath", "sharedOutputRole", "isLiveRejoin", "subtitleSessionCarryover", "hlsPlaylistProvenByBody", "inverseTelecineCarryover",
    ]
}
