import AetherLibavcodec

/// Decides whether a DV Profile 7 load takes the dual-layer FEL route or keeps the native route.
enum DualLayerRouteDecision: Equatable {
    case taken(elType: String, geometry: Geometry, budgetFraction: Double)
    case notTaken(Reason)

    enum Reason: Equatable {
        case notProfile7, preferenceOff, notBuiltIn, enhancementLayerNotInPackets, baseLayerOnlyHandling
        case liveOrNotSeekable, noHardwareHEVC, airPlayVideoReceiver, melEnhancementLayer
        case enhancementLayerTypeUnknown, geometryUnknown
        case overBudget(requiredPixelsPerSecond: Double, geometry: Geometry)
    }

    struct Geometry: Equatable {
        var width: Int, height: Int, frameRate: Double? = nil
        var effectiveFrameRate: Double {
            guard let frameRate, frameRate.isFinite, frameRate > 0 else { return DualLayerRouteDecision.assumedFrameRate }
            return frameRate
        }
        var text: String {
            let fmt = { (v: Double) in v.rounded() == v ? String(Int(v)) : String(format: "%.3f", v) }
            return "\(width)x\(height)@\(frameRate.map(fmt) ?? "\(fmt(DualLayerRouteDecision.assumedFrameRate)) (assumed)")"
        }
    }

    static let isBuiltIn = AetherEngine.OptionalComponent.dualLayerDolbyVision.isBuiltIn
    static let maximumPixelsPerSecond: Double = (3840.0 * 2160.0 + 1920.0 * 1080.0) * 30.0
    static let assumedFrameRate: Double = 24
    static let assumedEnhancementLayerAreaFraction: Double = 0.25
    static let maxForwardBufferSegments = 10

    static var outputRouteIsBuiltIn: Bool {
        #if DualLayerDolbyVision
        true
        #else
        false
        #endif
    }

    static func requiredPixelsPerSecond(geometry: Geometry, enhancementLayerSize: (width: Int, height: Int)? = nil) -> Double {
        let base = Double(geometry.width) * Double(geometry.height)
        let el = enhancementLayerSize.map { Double($0.width) * Double($0.height) } ?? base * assumedEnhancementLayerAreaFraction
        return (base + el) * geometry.effectiveFrameRate
    }

    static func blockingReasonBeforeProbe(
        codecID: AVCodecID, dvProfile: Int?, dolbyVisionHandling: DolbyVisionHandling,
        preferDualLayerDolbyVision: Bool, isLive: Bool, isSourceSeekable: Bool,
        canHardwareDecode: (() -> Bool)?, enhancementLayerInPackets: Bool = true, airPlayVideoReceiver: Bool = false
    ) -> Reason? {
        guard codecID == AV_CODEC_ID_HEVC, dvProfile == 7 else { return .notProfile7 }
        guard preferDualLayerDolbyVision else { return .preferenceOff }
        guard isBuiltIn else { return .notBuiltIn }
        guard enhancementLayerInPackets else { return .enhancementLayerNotInPackets }
        guard dolbyVisionHandling == .automatic else { return .baseLayerOnlyHandling }
        guard !isLive, isSourceSeekable else { return .liveOrNotSeekable }
        guard canHardwareDecode?() ?? true else { return .noHardwareHEVC }
        guard !airPlayVideoReceiver else { return .airPlayVideoReceiver }
        return nil
    }

    static func runsOnAVPlayerOutput(_ decision: DualLayerRouteDecision, route: DualLayerRoute,
                                     packetsAreHVCCFramed: Bool, frameRate: Double?) -> Bool {
        route == .avPlayerOutput && decision.isTaken && outputRouteIsBuiltIn && packetsAreHVCCFramed && isUsableFrameRate(frameRate)
    }

    static func isUsableFrameRate(_ frameRate: Double?) -> Bool { frameRate.map { $0.isFinite && $0 > 0 } ?? false }

    static func outputRouteMayStart(frameRate: Double?, externalPlaybackHoldsThePicture: Bool) -> Bool {
        isUsableFrameRate(frameRate) && !externalPlaybackHoldsThePicture
    }

    static func forwardBufferSegments(requested: Int?, usesOutputRoute: Bool) -> Int? {
        guard usesOutputRoute, let requested else { return requested }
        return min(requested, maxForwardBufferSegments)
    }

    static func decide(
        codecID: AVCodecID, dvProfile: Int?, dolbyVisionHandling: DolbyVisionHandling,
        preferDualLayerDolbyVision: Bool, isLive: Bool, isSourceSeekable: Bool,
        canHardwareDecode: (() -> Bool)?, elType: String?, geometry: Geometry,
        enhancementLayerSize: (width: Int, height: Int)? = nil,
        enhancementLayerInPackets: Bool = true, airPlayVideoReceiver: Bool = false
    ) -> DualLayerRouteDecision {
        if let reason = blockingReasonBeforeProbe(
            codecID: codecID, dvProfile: dvProfile, dolbyVisionHandling: dolbyVisionHandling,
            preferDualLayerDolbyVision: preferDualLayerDolbyVision, isLive: isLive, isSourceSeekable: isSourceSeekable,
            canHardwareDecode: canHardwareDecode, enhancementLayerInPackets: enhancementLayerInPackets,
            airPlayVideoReceiver: airPlayVideoReceiver) { return .notTaken(reason) }
        switch elType {
        case "FEL":
            guard geometry.width > 0, geometry.height > 0 else { return .notTaken(.geometryUnknown) }
            let required = requiredPixelsPerSecond(geometry: geometry, enhancementLayerSize: enhancementLayerSize)
            guard required <= maximumPixelsPerSecond else { return .notTaken(.overBudget(requiredPixelsPerSecond: required, geometry: geometry)) }
            return .taken(elType: "FEL", geometry: geometry, budgetFraction: required / maximumPixelsPerSecond)
        case "MEL": return .notTaken(.melEnhancementLayer)
        default: return .notTaken(.enhancementLayerTypeUnknown)
        }
    }

    var isTaken: Bool { if case .taken = self { return true }; return false }

    var logLine: String? {
        switch self {
        case .notTaken(.notProfile7): nil
        case let .taken(elType, geometry, fraction):
            "[AetherEngine] DV P7 dual-layer route: taken (el_type=\(elType), \(geometry.text), budget \(Int((fraction * 100).rounded()))%)"
        case let .notTaken(reason):
            "[AetherEngine] DV P7 dual-layer route: not taken (\(reason.text)), \(reason.fallbackText)"
        }
    }
}

extension DualLayerRouteDecision.Reason {
    static let nativeRouteFallback = "keeps the native route (8.1 where the display takes Dolby Vision)"

    var text: String {
        switch self {
        case .notProfile7: "not Dolby Vision Profile 7"
        case .preferenceOff: "preferDualLayerDolbyVision is off"
        case .notBuiltIn: "built without the DualLayerDolbyVision trait"
        case .enhancementLayerNotInPackets: "enhancement layer on its own PID or track, only its RPUs are folded in"
        case .baseLayerOnlyHandling: "dolbyVisionHandling is baseLayerOnly"
        case .liveOrNotSeekable: "live or non-seekable source"
        case .noHardwareHEVC: "no hardware HEVC decoder for this stream"
        case .airPlayVideoReceiver: "an AirPlay video receiver holds the audio route and takes a stream, not a composed picture"
        case .melEnhancementLayer: "el_type=MEL, nothing to compose"
        case .enhancementLayerTypeUnknown: "el_type unknown, no enhancement layer classified in the first RPU"
        case .geometryUnknown: "base-layer size unknown"
        case let .overBudget(required, geometry):
            "over the real-time budget, \(geometry.text) needs \(Self.budgetPercent(required))% of it"
        }
    }

    private static func budgetPercent(_ required: Double) -> Int {
        let ratio = required / DualLayerRouteDecision.maximumPixelsPerSecond * 100
        return ratio.isFinite ? Int(min(ratio, 1e9).rounded()) : 1_000_000_000
    }

    var fallbackText: String {
        switch self {
        case .baseLayerOnlyHandling: "playing the HDR10 base layer"
        default: Self.nativeRouteFallback
        }
    }
}
