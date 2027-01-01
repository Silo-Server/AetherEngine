import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Foundation
#if !targetEnvironment(simulator)
import Metal
// Weak-linked so SDKs without a tvOS mark on MetalFX (27.0) do not require it below #available(tvOS 27.2) (AE#1253).
@_weakLinked import MetalFX
#endif

/// Consolidated video processing, upscaling (#846), HDR10 tone-mapping (#957), and inverse telecine (#853) routing.
extension AetherEngine {

    // MARK: - Upscale (#846)

    func upscaleRouteDecision(
        options: LoadOptions, videoStream: UnsafeMutablePointer<AVStream>?, dvProfile: Int?,
        wirelessAirPlayRoute: Bool, demuxedAudioLive: Bool, outputFrameRate: Double? = nil
    ) -> UpscaleRouteDecision {
        guard options.upscalesLowResolutionVideo || options.upscalesFullHDVideo else { return .notTaken(.preferenceOff) }

        var source = SourceGeometry(width: 0, height: 0, sarNum: 0, sarDen: 0)
        var frameRate: Double?
        var isSDR = true, isEightBit420 = true, isTenBit420 = false
        if let stream = videoStream, let cp = stream.pointee.codecpar {
            let sar = PixelAspectPolicy.declaredPixelAspect(
                bitstream: cp.pointee.sample_aspect_ratio, container: stream.pointee.sample_aspect_ratio,
                width: cp.pointee.width, height: cp.pointee.height)
            source = SourceGeometry(width: Int(cp.pointee.width), height: Int(cp.pointee.height),
                                    sarNum: Int(sar?.num ?? 0), sarDen: Int(sar?.den ?? 0))
            frameRate = outputFrameRate ?? Self.detectFrameRate(stream: stream)
            isSDR = UpscaleRouteDecision.isSDR(colorTransfer: cp.pointee.color_trc)
            isEightBit420 = UpscaleRouteDecision.isEightBit420(pixelFormat: cp.pointee.format, bitsPerRawSample: cp.pointee.bits_per_raw_sample)
            isTenBit420 = UpscaleRouteDecision.isTenBit420(pixelFormat: cp.pointee.format, bitsPerRawSample: cp.pointee.bits_per_raw_sample)
        }

        var osSupportsStage = false, metalFXSupported = false
        var mlScaleFactors: (Int, Int) -> [Float] = { _, _ in [] }
        if #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) {
            osSupportsStage = true
            #if !targetEnvironment(simulator)
            if #available(tvOS 27.2, *) {
                metalFXSupported = MTLCreateSystemDefaultDevice().map { MTLFXSpatialScalerDescriptor.supportsDevice($0) } ?? false
            }
            mlScaleFactors = FrameUpscaler.mlScaleFactors
            #endif
        }

        sourceUpscaleFrameRate = frameRate
        let display = DisplayPixelSize.current() ?? .zero
        func decide(_ scaler: UpscaleScaler, preference: Bool = options.upscalesLowResolutionVideo,
                    fullHD: Bool = options.upscalesFullHDVideo,
                    ewa: EWALanczosSettings? = options.ewaLanczos) -> UpscaleRouteDecision {
            UpscaleRouteDecision.decide(
                preference: preference, osSupportsStage: osSupportsStage, metalFXSupported: metalFXSupported,
                source: source, isSDR: isSDR, isDolbyVision: dvProfile != nil, isEightBit420: isEightBit420,
                display: display, wirelessAirPlayRoute: wirelessAirPlayRoute, demuxedAudioLive: demuxedAudioLive,
                mlScaleFactors: mlScaleFactors, scaler: scaler, isTenBit420: isTenBit420, fullHD: fullHD,
                ewa: ewa, frameRate: frameRate, isInterlaced: sourceVideoScan.isInterlaced,
                stageFailedEarlier: { UpscaleFailureMemory.contains($0, frameRate: frameRate) })
        }
        var decision = decide(options.upscaleScaler)
        if let plan = decision.plan, let settings = plan.ewa,
           let overrun = EWACostMemory.overrun(covering: plan, settings: settings, frameInterval: frameRate.map { 1 / $0 }) {
            EngineLog.emitLazy(String(format: "[Upscale] EWA Lanczos overran on this device earlier (%.1f ms at %.1f ms), using Lanczos",
                                  overrun.meanMs, overrun.frameInterval * 1000), category: .engine)
            decision = decide(options.upscaleScaler, ewa: nil)
        }
        if let plan = decision.plan, plan.scaler == .lineArt,
           let overrun = LineArtCostMemory.overrun(covering: plan, frameInterval: frameRate.map { 1 / $0 }, rung: .upscale) {
            let next = UpscaleRouteDecision.lineArtFallback(for: plan, eightBit: isEightBit420, mlScaleFactors: mlScaleFactors)?.scaler
            let fallback = next.map { decide($0, preference: true, fullHD: false, ewa: nil) } ?? .notTaken(.stageFailedEarlier)
            EngineLog.emitLazy(String(format: "[Upscale] line art overran on this device earlier (%.1f ms at %.1f ms), %@",
                                  overrun.meanMs, overrun.frameInterval * 1000,
                                  fallback.plan.map { $0.scaler == .lanczos ? "using Lanczos" : "using the automatic scaler" } ?? "not upscaling"),
                           category: .engine)
            return fallback
        }
        return decision
    }

    func wireUpscaleStatus(from host: SoftwarePlaybackHost) {
        #if !targetEnvironment(simulator)
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *),
              let upscaler = host.frameUpscaler as? FrameUpscaler, let plan = host.upscalePlan else { return }
        upscaler.onEvent = { [weak self, weak host] event in
            Task { @MainActor in
                guard let self, let host, self.softwareHost === host else { return }
                switch event {
                case .balancedRetired:
                    self.sourceUpscalePlan?.balanced = .retired
                    if self.activeUpscale?.disabledReason == nil { self.activeUpscale = nil }
                case let .firstFrame(framePlan, degraded):
                    self.activeUpscale = UpscaleStatus.afterFirstFrame(framePlan, degraded: degraded, current: self.activeUpscale)
                case let .degraded(framePlan, reason: _, stats: _):
                    if framePlan.scaler == .lanczos, framePlan.ewa == nil, self.sourceUpscalePlan?.ewa != nil {
                        self.sourceUpscalePlan?.ewa = nil
                    }
                    self.activeUpscale = UpscaleStatus.afterFirstFrame(framePlan, degraded: true, current: self.activeUpscale)
                case let .disabled(reason: reason, stats: _):
                    self.latchUpscaleDisabled(reason: reason, plan: plan)
                }
            }
        }
        if plan.balanced == .prepare, upscaler.didRetireBalanced { sourceUpscalePlan?.balanced = .retired }
        if let delivered = upscaler.delivered {
            activeUpscale = UpscaleStatus.afterFirstFrame(delivered.plan, degraded: delivered.degraded, current: activeUpscale)
        }
        if let reason = upscaler.disabledReason { latchUpscaleDisabled(reason: reason, plan: plan) }
        #endif
    }

    private func latchUpscaleDisabled(reason: String, plan: UpscalePlan) {
        let status = UpscaleStatus.afterDisable(reason: reason, current: activeUpscale, plan: plan)
        activeUpscale = status
        sourceUpscaleDisabled = status
        UpscaleFailureMemory.record(plan, frameRate: sourceUpscaleFrameRate)
        scheduleNativeReturnIfOwed(softwareOnly: sourceSoftwareOnlyForUpscale, by: "[Upscale] stage")
    }

    nonisolated static func upscaleDisableReturnsToNative(
        softwareOnlyForUpscale: Bool, isCustomSource: Bool, isLive: Bool
    ) -> Bool {
        softwareOnlyForUpscale && !isCustomSource && !isLive
    }

    private func scheduleNativeReturnIfOwed(softwareOnly: Bool, by label: String) {
        guard Self.upscaleDisableReturnsToNative(
            softwareOnlyForUpscale: softwareOnly, isCustomSource: isCustomSource, isLive: loadedOptions.isLive
        ), upscaleNativeReturnOwed != loadGeneration else { return }
        upscaleNativeReturnOwed = loadGeneration
        nativeReturnOwedBy = label
        settleOwedUpscaleNativeReturn()
    }

    func settleOwedUpscaleNativeReturn() {
        guard let owed = upscaleNativeReturnOwed else { return }
        // Reopening a forward-only source would restart it at the stream origin.
        guard owed == loadGeneration, !sourceIsForwardOnly else { upscaleNativeReturnOwed = nil; return }
        guard !loadInFlight, state == .playing || state == .paused else { return }
        upscaleNativeReturnOwed = nil
        let by = nativeReturnOwedBy
        EngineLog.emitLazy("\(by) disabled on a session it alone put on the software path: reloading at the current position on the native path", category: .engine)
        Task { @MainActor [weak self] in
            guard let self, self.loadGeneration == owed else { return }
            do { try await self.reloadAtCurrentPosition() }
            catch { EngineLog.emitLazy("\(by) native return failed: \(error)", category: .engine) }
        }
    }

    // MARK: - HDR10 video processing (#957)

    nonisolated static func videoProcessingSettlesPanelFirst(processingOn: Bool, effectiveFormat: VideoFormat) -> Bool {
        processingOn && (effectiveFormat == .hdr10 || effectiveFormat == .hdr10Plus)
    }

    nonisolated static func videoProcessingDisplayTakesHDR10(
        effectiveFormat: VideoFormat, panelRoutingSettled: Bool, routingPanelHDR: Bool
    ) -> Bool {
        (effectiveFormat == .hdr10 || effectiveFormat == .hdr10Plus) && panelRoutingSettled && routingPanelHDR
    }

    func videoProcessingRouteDecision(
        options: LoadOptions, videoStream: UnsafeMutablePointer<AVStream>?, dvProfile: Int?,
        displayTakesHDR10: Bool, wirelessAirPlayRoute: Bool, demuxedAudioLive: Bool
    ) -> VideoProcessingRouteDecision {
        guard options.videoProcessing != nil else { return .notTaken(.preferenceOff) }

        var width = 0, height = 0, isPQ = false, isFourTwoZero = false
        var declared: HDR10StaticMetadata?, frameRate: Double?
        if let stream = videoStream, let cp = stream.pointee.codecpar {
            width = Int(cp.pointee.width); height = Int(cp.pointee.height)
            isPQ = cp.pointee.color_trc == AVCOL_TRC_SMPTE2084
            isFourTwoZero = UpscaleRouteDecision.isEightBit420(pixelFormat: cp.pointee.format, bitsPerRawSample: cp.pointee.bits_per_raw_sample)
                || UpscaleRouteDecision.isTenBit420(pixelFormat: cp.pointee.format, bitsPerRawSample: cp.pointee.bits_per_raw_sample)
            let values = HDR10StaticMetadataSEI.declared(by: cp).values
            declared = HDR10StaticMetadata(masteringDisplayColorVolume: values.masteringDisplay, contentLightLevel: values.contentLightLevel)
            frameRate = Self.detectFrameRate(stream: stream)
        }

        var osSupportsStage = false
        #if !targetEnvironment(simulator)
        if #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) { osSupportsStage = true }
        #endif

        sourceVideoProcessingFrameRate = frameRate
        return VideoProcessingRouteDecision.decide(
            options: options.videoProcessing, osSupportsStage: osSupportsStage, isPQ: isPQ,
            isDolbyVision: dvProfile != nil, carriesHDR10Plus: sourceCarriesHDR10PlusMetadata,
            displayTakesHDR10: displayTakesHDR10, declared: declared, width: width, height: height,
            isFourTwoZero: isFourTwoZero, wirelessAirPlayRoute: wirelessAirPlayRoute, demuxedAudioLive: demuxedAudioLive,
            stageFailedEarlier: { VideoProcessingFailureMemory.contains($0, frameRate: frameRate) })
    }

    func wireVideoProcessingStatus(from host: SoftwarePlaybackHost) {
        #if !targetEnvironment(simulator)
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *),
              let stage = host.frameToneMapper as? FrameToneMapper, let plan = host.videoProcessingPlan else { return }
        stage.onEvent = { [weak self, weak host] event in
            Task { @MainActor in
                guard let self, let host, self.softwareHost === host else { return }
                switch event {
                case let .processed(status):
                    self.activeVideoProcessing = VideoProcessingStatus.afterProcessedFrame(status, current: self.activeVideoProcessing)
                case let .disabled(reason: reason, cause: cause, stats: _):
                    self.latchVideoProcessingDisabled(reason: reason, anyFrameRate: cause == .hdr10Plus, plan: plan)
                }
            }
        }
        if let delivered = stage.delivered {
            activeVideoProcessing = VideoProcessingStatus.afterProcessedFrame(delivered, current: activeVideoProcessing)
        }
        if let disabled = stage.disabled {
            latchVideoProcessingDisabled(reason: disabled.reason, anyFrameRate: disabled.cause == .hdr10Plus, plan: plan)
        }
        #endif
    }

    private func latchVideoProcessingDisabled(reason: String, anyFrameRate: Bool, plan: VideoProcessingPlan) {
        guard sourceVideoProcessingDisabled == nil else { return }
        let status = VideoProcessingStatus.afterDisable(reason: reason, current: activeVideoProcessing, plan: plan)
        activeVideoProcessing = status
        sourceVideoProcessingDisabled = status
        VideoProcessingFailureMemory.record(plan, frameRate: anyFrameRate ? nil : sourceVideoProcessingFrameRate)
        scheduleNativeReturnIfOwed(softwareOnly: sourceSoftwareOnlyForVideoProcessing, by: "[VideoProcessing] processing")
    }

    // MARK: - Inverse telecine (#853)

    nonisolated static func presentationFrameRate(source: Double?, inverseTelecine: Bool) -> Double? {
        inverseTelecine ? source.map { $0 * 0.8 } : source
    }

    nonisolated static func inverseTelecineUnbuildable(rate: DeinterlaceConfig.SourceFrameRate) -> String? {
        if !DeinterlaceFilter.inverseTelecineFiltersLinked { return "no fieldmatch / decimate in the linked FFmpeg build" }
        if !rate.isKnown { return "the stream states no frame rate" }
        return nil
    }

    func decideInverseTelecine(
        options: LoadOptions, probe: Demuxer, probeOpened: Bool, codecID: AVCodecID,
        fieldOrder: AVFieldOrder, frameRate: Double?, codedHeight: Int32,
        startPosition: Double?, generation gen: UInt64
    ) async throws -> Bool {
        lastInverseTelecineVerdict = nil
        if let carried = options.inverseTelecineCarryover {
            if carried {
                EngineLog.emitLazy("[Deinterlace] inverse telecine on: the decision of the session this reload rebuilds (#853)", category: .swPlayback)
            }
            return carried
        }
        guard probeOpened, probe.videoStreamIndex >= 0, !options.audioOnly else { return false }
        let gate = TelecineCadenceProbe.gate(
            mode: options.inverseTelecine, isLive: options.isLive, isSeekable: probe.isSourceSeekable,
            codecID: codecID, fieldOrder: fieldOrder, frameRate: frameRate, codedHeight: codedHeight)
        let videoIndex = probe.videoStreamIndex
        let rate = probe.stream(at: videoIndex).map { DeinterlaceConfig.SourceFrameRate(stream: $0) } ?? DeinterlaceConfig.SourceFrameRate()
        switch gate {
        case .skip(let reason):
            if fieldOrder != AV_FIELD_PROGRESSIVE, fieldOrder != AV_FIELD_UNKNOWN {
                EngineLog.emitLazy("[Deinterlace] inverse telecine off: \(reason) (#853)", category: .swPlayback)
            }
            return false
        case .force:
            if let missing = Self.inverseTelecineUnbuildable(rate: rate) {
                EngineLog.emitLazy("[Deinterlace] inverse telecine off: \(missing) (#853)", category: .swPlayback); return false
            }
            EngineLog.emitLazy("[Deinterlace] inverse telecine on: LoadOptions.inverseTelecine is .force (#853)", category: .swPlayback)
            return true
        case .sample:
            if let missing = Self.inverseTelecineUnbuildable(rate: rate) {
                EngineLog.emitLazy("[Deinterlace] inverse telecine off: \(missing) (#853)", category: .swPlayback); return false
            }
        }
        let started = DispatchTime.now()
        let verdict = await BlockingWork.detached(priority: .userInitiated) { [probe] in
            let verdict = TelecineCadenceProbe.run(demuxer: probe, streamIndex: videoIndex, startSeconds: startPosition, frameRate: rate)
            guard probe.seekBounded(to: 0, timeout: Self.probeRewindSeekTimeout) else {
                return TelecineCadenceProbe.Verdict.inconclusive(reason: "source did not rewind", verdict.report)
            }
            return verdict
        }.value
        let totalMs = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
        if loadGeneration != gen {
            probe.markClosed()
            BlockingWork.detached { [probe] in probe.close() }
            try checkLoadCurrent(gen)
        }
        lastInverseTelecineVerdict = verdict
        EngineLog.emitLazy("[Deinterlace] inverse telecine \(verdict.isFilm ? "on" : "off"): \(verdict.label), \(verdict.report.summary), \(totalMs) ms with the rewind (#853)", category: .swPlayback)
        return verdict.isFilm
    }
}
