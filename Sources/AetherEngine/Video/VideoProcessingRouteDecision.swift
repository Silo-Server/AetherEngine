import Foundation

struct VideoProcessingPlan: Equatable, Sendable {
    var width: Int, height: Int, source: HDR10StaticMetadata, sourcePeak: ToneMapSourcePeak, curve: BT2390ToneCurve
}

enum VideoProcessingRouteDecision: Equatable {
    case taken(VideoProcessingPlan)
    case notTaken(Reason)

    enum Reason: Equatable {
        case preferenceOff, unsupportedOS, dolbyVision, notHDR10, hdr10Plus, displayNotHDR10, noStaticMetadata
        case peakAtOrBelowTarget(sourcePeakNits: Double, targetPeakNits: Double)
        case targetTooLow(sourcePeakNits: Double, targetPeakNits: Double)
        case notFourTwoZero, geometryUnknown, wirelessAirPlayRoute, demuxedAudioLive, stageFailedEarlier

        var text: String {
            switch self {
            case .preferenceOff: return "videoProcessing is off"
            case .unsupportedOS: return "needs OS 26"
            case .dolbyVision: return "Dolby Vision source"
            case .notHDR10: return "source is not HDR10 (PQ)"
            case .hdr10Plus: return "HDR10+ source"
            case .displayNotHDR10: return "the display does not take HDR10"
            case .noStaticMetadata: return "the source declares no mastering display and no MaxCLL"
            case let .peakAtOrBelowTarget(s, t): return String(format: "source peak %g nit is at or below the %g nit target", s, t)
            case let .targetTooLow(s, t): return String(format: "the %g nit target is below a third of the %g nit source peak in PQ", t, s)
            case .notFourTwoZero: return "source is not 8 or 10-bit 4:2:0"
            case .geometryUnknown: return "source size unknown"
            case .wirelessAirPlayRoute: return "a wireless AirPlay receiver holds the audio route"
            case .demuxedAudioLive: return "live stream with demuxed audio"
            case .stageFailedEarlier: return "the processing disabled itself for this title earlier in this process"
            }
        }
    }

    static func decide(
        options: VideoProcessingOptions?, osSupportsStage: Bool, isPQ: Bool, isDolbyVision: Bool,
        carriesHDR10Plus: Bool, displayTakesHDR10: Bool, declared: HDR10StaticMetadata?,
        width: Int, height: Int, isFourTwoZero: Bool, wirelessAirPlayRoute: Bool, demuxedAudioLive: Bool,
        stageFailedEarlier: (VideoProcessingPlan) -> Bool = { _ in false }
    ) -> VideoProcessingRouteDecision {
        guard let options else { return .notTaken(.preferenceOff) }
        guard osSupportsStage else { return .notTaken(.unsupportedOS) }
        guard !isDolbyVision else { return .notTaken(.dolbyVision) }
        guard isPQ else { return .notTaken(.notHDR10) }
        guard !carriesHDR10Plus else { return .notTaken(.hdr10Plus) }
        guard displayTakesHDR10 else { return .notTaken(.displayNotHDR10) }
        guard let declared, let peak = ToneMapSourcePeak.choose(masteringPeakNits: declared.masteringPeakNits, maxCLL: declared.maxCLL)
        else { return .notTaken(.noStaticMetadata) }
        let target = options.targetPeakNits
        guard peak.nits > target else { return .notTaken(.peakAtOrBelowTarget(sourcePeakNits: peak.nits, targetPeakNits: target)) }
        guard let curve = BT2390ToneCurve(sourcePeakNits: peak.nits, targetPeakNits: target) else {
            return .notTaken(.targetTooLow(sourcePeakNits: peak.nits, targetPeakNits: target))
        }
        guard isFourTwoZero else { return .notTaken(.notFourTwoZero) }
        guard width > 0, height > 0 else { return .notTaken(.geometryUnknown) }
        guard !wirelessAirPlayRoute else { return .notTaken(.wirelessAirPlayRoute) }
        guard !demuxedAudioLive else { return .notTaken(.demuxedAudioLive) }
        let plan = VideoProcessingPlan(width: width, height: height, source: declared, sourcePeak: peak.from, curve: curve)
        return stageFailedEarlier(plan) ? .notTaken(.stageFailedEarlier) : .taken(plan)
    }

    static func forRebuild(sessionPlan: VideoProcessingPlan?, optionOn: Bool, disabled: VideoProcessingStatus?)
        -> (plan: VideoProcessingPlan?, status: VideoProcessingStatus?) {
        guard optionOn, let sessionPlan else { return (nil, nil) }
        return disabled.map { (nil, $0) } ?? (sessionPlan, nil)
    }

    var plan: VideoProcessingPlan? { if case let .taken(p) = self { return p }; return nil }

    var logLine: String? {
        switch self {
        case .notTaken(.preferenceOff): return nil
        case let .taken(p):
            return String(format: "[VideoProcessing] taken: %dx%d, tone map %g nit (%@) to %g nit, knee at %.0f nit",
                          p.width, p.height, p.curve.sourcePeakNits, p.sourcePeak.rawValue, p.curve.targetPeakNits, p.curve.kneeNits)
        case let .notTaken(reason): return "[VideoProcessing] not taken (\(reason.text))"
        }
    }
}

enum VideoProcessingFailureMemory {
    private static let store = RateFailureMemory<VideoProcessingPlan>()
    static func record(_ plan: VideoProcessingPlan, frameRate: Double?) { store.record(plan, frameRate: frameRate) }
    static func contains(_ plan: VideoProcessingPlan, frameRate: Double?) -> Bool { store.contains(plan, frameRate: frameRate) }
    static func reset() { store.reset() }
}
