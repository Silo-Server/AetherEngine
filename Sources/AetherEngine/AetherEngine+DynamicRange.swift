import AetherLibavformat
import AetherLibavutil
import Foundation

/// Derives `dynamicRangeState` from the mounted video route and panel confirmation.
extension AetherEngine {

    nonisolated static var dynamicRangeNeedsPanelConfirmation: Bool {
        #if os(iOS) || os(macOS)
        return false
        #else
        return true
        #endif
    }

    nonisolated static func loopbackRouteVideoFormat(
        clampedFormat: VideoFormat, servedRange: HLSVideoRange,
        dolbyVisionNeedsMasterBrand: Bool = false, masterBrandServed: Bool = true,
        sourceCarriesHDR10Plus: Bool
    ) -> VideoFormat {
        var format: VideoFormat = servedRange == .sdr ? .sdr : clampedFormat
        if dolbyVisionNeedsMasterBrand, !masterBrandServed {
            format = baseLayerRouteVideoFormat(format, servedRange: servedRange)
        }
        return sourceCarriesHDR10Plus ? hdr10PlusUpgradedFormat(format) : format
    }

    func mountedLoopbackRouteVideoFormat(session: HLSVideoEngine, primaryMasterMounted: Bool) -> VideoFormat {
        routeLeftPrimaryMaster = session.servedDolbyVisionNeedsMasterBrand && !primaryMasterMounted
        return Self.loopbackRouteVideoFormat(
            clampedFormat: sessionClampedVideoFormat, servedRange: session.servedVideoRange,
            dolbyVisionNeedsMasterBrand: session.servedDolbyVisionNeedsMasterBrand,
            masterBrandServed: primaryMasterMounted, sourceCarriesHDR10Plus: sourceCarriesHDR10PlusMetadata)
    }

    nonisolated static func baseLayerRouteVideoFormat(_ format: VideoFormat, servedRange: HLSVideoRange) -> VideoFormat {
        guard format == .dolbyVision else { return format }
        switch servedRange {
        case .sdr: return .sdr
        case .pq: return .hdr10
        case .hlg: return .hlg
        }
    }

    nonisolated static func rebuildClampedVideoFormat(
        sourceFormat: VideoFormat, baseTransfer: AVColorTransferCharacteristic,
        dolbyVisionHandling: DolbyVisionHandling, baseLayerPresentable: Bool, capabilities: DisplayCapabilities
    ) -> VideoFormat {
        let presentsBaseLayer = dolbyVisionHandling == .baseLayerOnly && baseLayerPresentable
        return effectiveVideoFormat(
            detected: sourceFormat, baseTransfer: baseTransfer,
            capabilities: presentsBaseLayer ? capabilities.withoutDolbyVision() : capabilities)
    }

    struct DynamicRangeSourceInputs: Equatable {
        var format: VideoFormat = .sdr
        var baseTransfer: AVColorTransferCharacteristic = AVCOL_TRC_UNSPECIFIED
        var dvProfile: Int?
        var dvBLCompatID: Int?
        var baseLayerPresentable = false

        nonisolated init(stream: UnsafeMutablePointer<AVStream>?) {
            guard let stream, let codecpar = stream.pointee.codecpar else { return }
            let dv = AetherEngine.dvConfig(stream: stream)
            format = AetherEngine.detectVideoFormat(stream: stream)
            baseTransfer = codecpar.pointee.color_trc
            dvProfile = dv?.profile
            dvBLCompatID = dv?.blCompatID
            baseLayerPresentable = VideoRoutingPolicy.dolbyVisionBaseLayerIsPresentable(
                codecID: codecpar.pointee.codec_id, dvProfile: dv?.profile, dvBlCompatID: dv?.blCompatID,
                colorTransfer: codecpar.pointee.color_trc, colorMatrix: codecpar.pointee.color_space)
        }
    }

    nonisolated static func rebuildSourceInputs(
        titleChanged: Bool, reopenedVideoStream: UnsafeMutablePointer<AVStream>?
    ) -> DynamicRangeSourceInputs? {
        titleChanged ? DynamicRangeSourceInputs(stream: reopenedVideoStream) : nil
    }

    func forgetHDR10PlusEvidence() {
        sourceCarriesHDR10PlusMetadata = false
        if sourceVideoFormat == .hdr10Plus { sourceVideoFormat = .hdr10 }
        if routeVideoFormat == .hdr10Plus { routeVideoFormat = .hdr10 }
        if videoFormat == .hdr10Plus { videoFormat = .hdr10 }
    }

    func adoptRebuildSourceInputs(_ inputs: DynamicRangeSourceInputs) {
        sourceDolbyVisionRPUProfile = nil
        sourceDVBLCompatID = inputs.dvBLCompatID
        sourceDolbyVisionBaseLayerPresentable = inputs.baseLayerPresentable
        sourceVideoFormat = inputs.format
        sessionVideoBaseTransfer = inputs.baseTransfer
        sourceDVProfile = inputs.dvProfile
        sourceCarriesHDR10PlusMetadata = false
    }

    nonisolated static func softwareRouteVideoFormat(
        transfer: AVColorTransferCharacteristic, attachesDolbyVisionRPU: Bool
    ) -> VideoFormat {
        switch transfer {
        case AVCOL_TRC_SMPTE2084: return attachesDolbyVisionRPU ? .dolbyVision : .hdr10
        case AVCOL_TRC_ARIB_STD_B67: return .hlg
        default: return .sdr
        }
    }

    nonisolated static func softwareRouteDisplayFormat(
        _ hostFormat: VideoFormat, displayCapabilities: DisplayCapabilities?, perModeCapabilitiesObservable: Bool
    ) -> VideoFormat {
        guard hostFormat == .dolbyVision, perModeCapabilitiesObservable,
              let displayCapabilities, !displayCapabilities.supportsDolbyVision else { return hostFormat }
        return .hdr10
    }

    nonisolated static func dynamicRangeState(
        route: VideoRoute, routeFormat: VideoFormat, presentedFormat: VideoFormat,
        panelNeedsConfirmation: Bool, hdrSentToPanel: Bool,
        displayShowsHDR: Bool = true, panelAssertedHDR: Bool = false
    ) -> VideoDynamicRangeState? {
        switch route {
        case .none: return nil
        case .audio: return .confirmed(.sdr)
        case .remoteBypass:
            guard displayShowsHDR, presentedFormat != .sdr else { return .confirmed(.sdr) }
            guard panelNeedsConfirmation, !panelAssertedHDR else { return .confirmed(presentedFormat) }
            return .unconfirmedSent(presentedFormat)
        case .software:
            guard panelNeedsConfirmation else { return .confirmed(routeFormat) }
            return .confirmed(presentedFormat == .sdr ? .sdr : routeFormat)
        case .loopback:
            if routeFormat == .sdr { return .confirmed(.sdr) }
            guard panelNeedsConfirmation else { return .confirmed(routeFormat) }
            if presentedFormat != .sdr { return .confirmed(routeFormat) }
            return hdrSentToPanel ? .unconfirmedSent(routeFormat) : .confirmed(.sdr)
        }
    }

    func recomputeDynamicRangeState() {
        let displayShowsHDR = Self.dynamicRangeNeedsPanelConfirmation || loadedOptions.panelIsInHDRMode
            || sessionObservedDisplayCaps?.assertingDolbyVision(loadedOptions.panelPresentsDolbyVision).supportsHDR != false
        let failed: Bool = if case .error = state { true } else { false }
        guard let next = failed ? .confirmed(.sdr) : Self.dynamicRangeState(
            route: videoRoute, routeFormat: displayShowsHDR ? routeVideoFormat : .sdr,
            presentedFormat: videoFormat, panelNeedsConfirmation: Self.dynamicRangeNeedsPanelConfirmation,
            hdrSentToPanel: nativeVideoSession?.servingMasterPlaylist == true,
            displayShowsHDR: displayShowsHDR, panelAssertedHDR: loadedOptions.panelIsInHDRMode
        ), next != dynamicRangeState else { return }
        EngineLog.emitLazy(
            "[AetherEngine] dynamicRangeState \(dynamicRangeState) -> \(next) (route=\(videoRoute.rawValue) "
            + "routeFormat=\(routeVideoFormat) videoFormat=\(videoFormat) master=\(nativeVideoSession?.servingMasterPlaylist == true))",
            category: .engine)
        dynamicRangeState = next
    }

    func noteSessionLeftPrimaryMaster(_ session: HLSVideoEngine) {
        noteSessionLeftPrimaryMaster(servedRange: session.servedVideoRange,
                                     dolbyVisionNeedsMasterBrand: session.servedDolbyVisionNeedsMasterBrand)
    }

    func noteSessionLeftPrimaryMaster(servedRange: HLSVideoRange, dolbyVisionNeedsMasterBrand: Bool) {
        if dolbyVisionNeedsMasterBrand {
            routeLeftPrimaryMaster = true
            let base = Self.baseLayerRouteVideoFormat(routeVideoFormat, servedRange: servedRange)
            routeVideoFormat = sourceCarriesHDR10PlusMetadata ? Self.hdr10PlusUpgradedFormat(base) : base
        }
        recomputeDynamicRangeState()
    }

    func resetDynamicRangeState(publishing: Bool) {
        sessionClampedVideoFormat = .sdr
        sessionVideoBaseTransfer = AVCOL_TRC_UNSPECIFIED
        routeVideoFormat = .sdr
        routeLeftPrimaryMaster = false
        if publishing { dynamicRangeState = .confirmed(.sdr) }
    }

    func publishNoDynamicRange() {
        routeVideoFormat = .sdr
        dynamicRangeState = .confirmed(.sdr)
    }
}
