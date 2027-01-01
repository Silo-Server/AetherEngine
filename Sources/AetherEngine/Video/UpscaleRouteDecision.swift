import CoreGraphics
import Foundation
import AetherLibavutil

struct SourceGeometry: Equatable {
    var width: Int, height: Int, sarNum: Int, sarDen: Int
    var effectiveSAR: (num: Int, den: Int) { sarNum > 0 && sarDen > 0 ? (sarNum, sarDen) : (1, 1) }
}

struct UpscalePlan: Hashable, Sendable {
    var sourceWidth: Int, sourceHeight: Int, mlScale: Float?, mlOutputWidth: Int, mlOutputHeight: Int
    var targetWidth: Int, targetHeight: Int, displayWidth: Int, displayHeight: Int
    var scaler: UpscaleScaler = .automatic, ewa: EWALanczosSettings?
    // The startup route is also the fallback. Only a delivered prediction reports the new scaler.
    enum Balanced: Hashable, Sendable { case off, prepare, retired }
    var balanced: Balanced = .off
    var gen45BalancedPlan: UpscalePlan? {
        guard balanced == .prepare, scaler == .automatic else { return nil }
        var p = self
        p.balanced = .off; p.scaler = .gen45Balanced; p.mlScale = nil
        p.mlOutputWidth = sourceWidth * 2; p.mlOutputHeight = sourceHeight * 2
        return p
    }
    func ewaIfRepeating(_ settings: EWALanczosSettings?) -> EWALanczosSettings? {
        settings.flatMap { EWATaps.repeats(sourceWidth: sourceWidth, sourceHeight: sourceHeight, targetWidth: targetWidth, targetHeight: targetHeight) ? $0 : nil }
    }
    var needsMetalFX: Bool { (scaler == .automatic || scaler == .gen45Balanced) && (mlOutputWidth != targetWidth || mlOutputHeight != targetHeight) }
    var scalesUpOnly: Bool { targetWidth >= sourceWidth && targetHeight >= sourceHeight }
}

struct UpscaleSizePolicy: Equatable, Sendable {
    var lowResolution: Bool, requested: UpscaleScaler, fullHD: Bool, ewa: EWALanczosSettings?
    init(lowResolution: Bool, requested: UpscaleScaler, fullHD: Bool, ewa: EWALanczosSettings? = nil) {
        self.lowResolution = lowResolution; self.requested = requested == .gen45Balanced ? .automatic : requested
        self.fullHD = fullHD; self.ewa = ewa
    }
    init(_ o: LoadOptions) { self.init(lowResolution: o.upscalesLowResolutionVideo, requested: o.upscaleScaler, fullHD: o.upscalesFullHDVideo, ewa: o.ewaLanczos) }
    func scaler(width: Int, height: Int) -> UpscaleScaler? {
        let low = lowResolution && UpscaleRouteDecision.sizeAllowed(width: width, height: height, scaler: requested)
        if low, requested == .lineArt { return .lineArt }
        if fullHD, UpscaleRouteDecision.isFullHDClass(width: width, height: height) { return .lanczos }
        if low, requested == .automatic, UpscaleRouteDecision.isAboveSD(width: width, height: height) { return .lanczos }
        return low ? requested : nil
    }
    func covers(_ plan: UpscalePlan) -> Bool { let w = scaler(width: plan.sourceWidth, height: plan.sourceHeight); return w == plan.scaler || (plan.scaler == .lanczos && w == .lineArt) }
}

enum UpscaleRouteDecision: Equatable {
    case taken(UpscalePlan), notTaken(Reason)
    enum Reason: Equatable {
        case preferenceOff, unsupportedOS, metalFXUnsupported, hdrOrDolbyVision, notEightBit420, notFourTwoZero
        case geometryUnknown, notBelow1080p, largerThan1080p, belowFullHD, displayNotLarger, wirelessAirPlayRoute, demuxedAudioLive, stageFailedEarlier
        var text: String {
            switch self {
            case .preferenceOff: "upscalesLowResolutionVideo and upscalesFullHDVideo are off"
            case .unsupportedOS: "needs OS 26"
            case .metalFXUnsupported: "MetalFX spatial scaling unsupported on this device"
            case .hdrOrDolbyVision: "HDR or Dolby Vision source"
            case .notEightBit420: "source is not 8-bit 4:2:0"
            case .notFourTwoZero: "source is not 8 or 10-bit 4:2:0"
            case .geometryUnknown: "source size unknown"
            case .notBelow1080p: "source is not below 1080p"
            case .largerThan1080p: "source is larger than 1920x1080"
            case .belowFullHD: "source is 720p or smaller and upscalesLowResolutionVideo is off"
            case .displayNotLarger: "display is not larger than the source"
            case .wirelessAirPlayRoute: "a wireless AirPlay receiver holds the audio route"
            case .demuxedAudioLive: "live stream with demuxed audio"
            case .stageFailedEarlier: "the stage disabled itself for this plan earlier in this process"
            }
        }
    }

    static let sdMaxWidth = 1024, sdMaxHeight = 576
    static let balancedWidth = 640, balancedHeight = 480, balancedMaxFPS = 30.0

    static func decide(
        preference: Bool, osSupportsStage: Bool, metalFXSupported: Bool, source: SourceGeometry, isSDR: Bool,
        isDolbyVision: Bool, isEightBit420: Bool, display: CGSize, wirelessAirPlayRoute: Bool, demuxedAudioLive: Bool,
        mlScaleFactors: (Int, Int) -> [Float], scaler requested: UpscaleScaler = .automatic, isTenBit420: Bool = false,
        fullHD: Bool = false, ewa: EWALanczosSettings? = nil, frameRate: Double? = nil, isInterlaced: Bool = false,
        stageFailedEarlier: (UpscalePlan) -> Bool = { _ in false }
    ) -> UpscaleRouteDecision {
        guard preference || fullHD else { return .notTaken(.preferenceOff) }
        guard osSupportsStage else { return .notTaken(.unsupportedOS) }
        guard isSDR, !isDolbyVision else { return .notTaken(.hdrOrDolbyVision) }
        let policy = UpscaleSizePolicy(lowResolution: preference, requested: requested, fullHD: fullHD)
        let sized = policy.scaler(width: source.width, height: source.height)
        switch sized ?? (preference ? policy.requested : .lanczos) {
        case .automatic, .gen45Balanced: guard isEightBit420 else { return .notTaken(.notEightBit420) }
        case .lineArt, .lanczos: guard isEightBit420 || isTenBit420 else { return .notTaken(.notFourTwoZero) }
        }
        guard source.width > 0, source.height > 0 else { return .notTaken(.geometryUnknown) }
        guard let scaler = sized else {
            return .notTaken(sizeAllowed(width: source.width, height: source.height, scaler: .lanczos)
                ? (preference ? .notBelow1080p : .belowFullHD) : (preference && policy.requested == .automatic && !fullHD ? .notBelow1080p : .largerThan1080p))
        }
        guard var plan = makePlan(source: source, display: display, mlScaleFactors: mlScaleFactors, scaler: scaler),
              plan.targetWidth > source.width || plan.targetHeight > source.height, scaler != .lanczos || plan.scalesUpOnly else { return .notTaken(.displayNotLarger) }
        if scaler == .lanczos { plan.ewa = plan.ewaIfRepeating(ewa) }
        if scaler == .automatic, !metalFXSupported, plan.needsMetalFX, plan.mlScale == nil { return .notTaken(.metalFXUnsupported) }
        guard !wirelessAirPlayRoute else { return .notTaken(.wirelessAirPlayRoute) }
        guard !demuxedAudioLive else { return .notTaken(.demuxedAudioLive) }
        if requested == .gen45Balanced, scaler == .automatic, !isInterlaced, let frameRate, frameRate > 0, frameRate <= balancedMaxFPS,
           source.width == balancedWidth, source.height == balancedHeight, source.effectiveSAR.num == source.effectiveSAR.den,
           plan.targetWidth >= 2 * balancedWidth, plan.targetHeight >= 2 * balancedHeight,
           metalFXSupported || (plan.targetWidth == 2 * balancedWidth && plan.targetHeight == 2 * balancedHeight) {
            plan.balanced = .prepare
        }
        return stageFailedEarlier(plan) ? .notTaken(.stageFailedEarlier) : .taken(plan)
    }

    static func isFullHDClass(width: Int, height: Int) -> Bool { sizeAllowed(width: width, height: height, scaler: .lanczos) && (width > 1280 || height > 720) }
    /// Above SD (1024x576): automatic route uses Lanczos (AE#1229, +20 VMAF NEG clean / +9 CRF 20 vs ML).
    static func isAboveSD(width: Int, height: Int) -> Bool { width > sdMaxWidth || height > sdMaxHeight }

    static func lineArtFallback(for plan: UpscalePlan, eightBit: Bool = true, mlScaleFactors: (Int, Int) -> [Float]) -> UpscalePlan? {
        guard plan.scaler == .lineArt else { return nil }
        let num = plan.targetWidth * plan.sourceHeight, den = plan.targetHeight * plan.sourceWidth
        guard num > 0, den > 0 else { return nil }
        let g = MetalFrameIO.gcd(num, den)
        let source = SourceGeometry(width: plan.sourceWidth, height: plan.sourceHeight, sarNum: num / g, sarDen: den / g)
        let display = CGSize(width: plan.displayWidth, height: plan.displayHeight)
        if eightBit, sizeAllowed(width: plan.sourceWidth, height: plan.sourceHeight, scaler: .automatic), !isAboveSD(width: plan.sourceWidth, height: plan.sourceHeight),
           let auto = makePlan(source: source, display: display, mlScaleFactors: mlScaleFactors, scaler: .automatic), auto.mlScale != nil { return auto }
        return makePlan(source: source, display: display, mlScaleFactors: mlScaleFactors, scaler: .lanczos).flatMap { $0.scalesUpOnly ? $0 : nil }
    }

    static func sizeAllowed(width: Int, height: Int, scaler: UpscaleScaler) -> Bool { scaler == .automatic ? (width < 1920 && height < 1080) : (width <= 1920 && height <= 1080) }

    static func makePlan(source: SourceGeometry, display: CGSize, mlScaleFactors: (Int, Int) -> [Float], scaler: UpscaleScaler = .automatic) -> UpscalePlan? {
        let dw = Int(display.width.rounded(.down)), dh = Int(display.height.rounded(.down))
        guard source.width > 0, source.height > 0, dw > 0, dh > 0 else { return nil }
        let sar = source.effectiveSAR, aspect = Double(source.width * sar.num) / Double(source.height * sar.den)
        var tw = dw, th = Int((Double(dw) / aspect).rounded(.down))
        if th > dh { th = dh; tw = Int((Double(dh) * aspect).rounded(.down)) }
        tw = min(tw, dw) & ~1; th = min(th, dh) & ~1
        guard tw > 0, th > 0 else { return nil }
        if scaler != .automatic {
            let (mw, mh) = scaler == .lanczos ? (tw, th) : (source.width * 2, source.height * 2)
            return UpscalePlan(sourceWidth: source.width, sourceHeight: source.height, mlScale: nil, mlOutputWidth: mw, mlOutputHeight: mh,
                               targetWidth: tw, targetHeight: th, displayWidth: dw, displayHeight: dh, scaler: scaler)
        }
        var mlScale: Float?, mlW = source.width, mlH = source.height
        for factor in mlScaleFactors(source.width, source.height).sorted(by: >) where factor > 1 {
            let w = Int((Float(source.width) * factor).rounded(.down)) & ~1, h = Int((Float(source.height) * factor).rounded(.down)) & ~1
            if w <= tw, h <= th { mlScale = factor; mlW = w; mlH = h; break }
        }
        return UpscalePlan(sourceWidth: source.width, sourceHeight: source.height, mlScale: mlScale, mlOutputWidth: mlW, mlOutputHeight: mlH,
                           targetWidth: tw, targetHeight: th, displayWidth: dw, displayHeight: dh)
    }

    static func isSDR(colorTransfer: AVColorTransferCharacteristic) -> Bool { colorTransfer != AVCOL_TRC_SMPTE2084 && colorTransfer != AVCOL_TRC_ARIB_STD_B67 }

    private static func isFourTwoZero(pixelFormat: Int32, depth: Int32) -> Bool? {
        let f = AVPixelFormat(rawValue: pixelFormat)
        guard f != AV_PIX_FMT_NONE, let d = av_pix_fmt_desc_get(f)?.pointee else { return nil }
        let excluded = UInt64(AV_PIX_FMT_FLAG_RGB) | UInt64(AV_PIX_FMT_FLAG_HWACCEL) | UInt64(AV_PIX_FMT_FLAG_PAL)
        return d.nb_components >= 3 && d.comp.0.depth == depth && d.log2_chroma_w == 1 && d.log2_chroma_h == 1 && d.flags & excluded == 0
    }
    static func isTenBit420(pixelFormat: Int32, bitsPerRawSample: Int32) -> Bool { isFourTwoZero(pixelFormat: pixelFormat, depth: 10) ?? (bitsPerRawSample == 10) }
    static func isEightBit420(pixelFormat: Int32, bitsPerRawSample: Int32) -> Bool { isFourTwoZero(pixelFormat: pixelFormat, depth: 8) ?? (1...8).contains(bitsPerRawSample) }
    static func forRebuild(sessionPlan: UpscalePlan?, optionOn: Bool, disabled: UpscaleStatus?) -> (plan: UpscalePlan?, status: UpscaleStatus?) {
        guard optionOn, let sessionPlan else { return (nil, nil) }; return disabled.map { (nil, $0) } ?? (sessionPlan, nil)
    }
    var plan: UpscalePlan? { if case let .taken(p) = self { return p }; return nil }

    var logLine: String? {
        switch self {
        case .notTaken(.preferenceOff): return nil
        case let .taken(p) where p.scaler == .lanczos:
            return "[Upscale] taken: \(p.sourceWidth)x\(p.sourceHeight) -> \(p.targetWidth)x\(p.targetHeight) " + (p.ewa.map { "(EWA Lanczos: \($0.logDescription))" } ?? "(Lanczos)")
        case let .taken(p) where p.scaler == .lineArt:
            let rest = p.mlOutputWidth == p.targetWidth && p.mlOutputHeight == p.targetHeight ? "" : ", then bilinear"
            return "[Upscale] taken: \(p.sourceWidth)x\(p.sourceHeight) -> \(p.targetWidth)x\(p.targetHeight) (line art 2x to \(p.mlOutputWidth)x\(p.mlOutputHeight)\(rest))"
        case let .taken(p):
            let stages = [p.mlScale.map { "ML \(String(format: "%g", $0))x to \(p.mlOutputWidth)x\(p.mlOutputHeight)" }, p.needsMetalFX ? "MetalFX" : nil].compactMap { $0 }.joined(separator: ", then ")
                + (p.balanced == .prepare ? ", preparing Gen 4.5 Balanced" : "")
            return "[Upscale] taken: \(p.sourceWidth)x\(p.sourceHeight) -> \(p.targetWidth)x\(p.targetHeight) (\(stages))"
        case let .notTaken(reason): return "[Upscale] not taken (\(reason.text))"
        }
    }
}

extension EWALanczosSettings {
    var logDescription: String {
        let t = EWATaps(self)
        return [filter.libplaceboName, t.antiringing > 0 ? String(format: "antiringing %g", t.antiringing) : nil, sigmoid ? "sigmoid" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

extension EWALanczosSettings.Filter {
    /// The filter's name in libplacebo (and mpv's `scale=`): `ewa_lanczos`, `ewa_lanczossharp`,
    /// `ewa_lanczos4sharpest`.
    public var libplaceboName: String { switch self { case .ewaLanczos: "ewa_lanczos"; case .ewaLanczosSharp: "ewa_lanczossharp"; case .ewaLanczos4Sharpest: "ewa_lanczos4sharpest" } }
}

/// Process-wide plan failure memory keyed by plan and frame rate (1% slack so 23.976 matches 24).
final class RateFailureMemory<Plan: Equatable & Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(plan: Plan, frameRate: Double?)] = []
    func record(_ plan: Plan, frameRate: Double?) { lock.withLock { if !entries.contains(where: { $0.plan == plan && $0.frameRate == frameRate }) { entries.append((plan, frameRate)) } } }
    func contains(_ plan: Plan, frameRate: Double?) -> Bool { lock.withLock { entries.contains { e in e.plan == plan && (e.frameRate == nil || frameRate == nil || frameRate! >= e.frameRate! * 0.99) } } }
    func reset() { lock.withLock { entries.removeAll() } }
}

/// Pareto-frontier overrun memory shared by LineArt, EWA, and MetalFX cost tracking.
final class ParetoCostMemory: @unchecked Sendable {
    private let lock = NSLock(), strikesRequired: Int
    private var overruns: [LineArtCostMemory.Overrun] = []
    init(strikesRequired: Int) { self.strikesRequired = strikesRequired }
    func record(_ overrun: LineArtCostMemory.Overrun) { lock.withLock { LineArtCostMemory.record(overrun, into: &overruns) } }
    func overrun(pixels: Int, frameInterval: Double?) -> LineArtCostMemory.Overrun? { lock.withLock { LineArtCostMemory.remembered(in: overruns, pixels: pixels, frameInterval: frameInterval, strikesRequired: strikesRequired) } }
    func reset() { lock.withLock { overruns.removeAll() } }
}

enum UpscaleFailureMemory {
    private static let store = RateFailureMemory<UpscalePlan>()
    static func record(_ plan: UpscalePlan, frameRate: Double?) { store.record(plan, frameRate: frameRate) }
    static func contains(_ plan: UpscalePlan, frameRate: Double?) -> Bool { store.contains(plan, frameRate: frameRate) }
    static func reset() { store.reset() }
}

enum LineArtCostMemory {
    enum Rung: Sendable { case restore, upscale }
    static let strikesToRemember = 2
    struct Overrun: Equatable, Sendable {
        var width: Int, height: Int, frameInterval: Double, meanMs: Double, strikes = 1
        var pixels: Int { width * height }
        func covers(pixels other: Int, frameInterval interval: Double) -> Bool { other >= pixels && interval <= frameInterval * 1.01 }
    }
    private static let restoreStore = ParetoCostMemory(strikesRequired: strikesToRemember), upscaleStore = ParetoCostMemory(strikesRequired: strikesToRemember)
    static func record(_ overrun: Overrun, rung: Rung) { (rung == .restore ? restoreStore : upscaleStore).record(overrun) }
    static func record(_ overrun: Overrun, into list: inout [Overrun]) {
        if let i = list.firstIndex(where: { $0.pixels <= overrun.pixels && $0.frameInterval >= overrun.frameInterval }) { list[i].strikes += 1; return }
        let carried = list.filter { $0.pixels >= overrun.pixels && $0.frameInterval <= overrun.frameInterval }.reduce(0) { $0 + $1.strikes }
        list.removeAll { $0.pixels >= overrun.pixels && $0.frameInterval <= overrun.frameInterval }
        var entry = overrun; entry.strikes = max(overrun.strikes, 1) + carried; list.append(entry)
    }
    static func remembered(in list: [Overrun], pixels: Int, frameInterval: Double?, strikesRequired: Int = strikesToRemember) -> Overrun? {
        list.first { o in o.strikes >= strikesRequired && (frameInterval.map { o.covers(pixels: pixels, frameInterval: $0) } ?? (pixels >= o.pixels)) }
    }
    static func overrun(covering plan: UpscalePlan, frameInterval: Double?, rung: Rung) -> Overrun? { (rung == .restore ? restoreStore : upscaleStore).overrun(pixels: plan.sourceWidth * plan.sourceHeight, frameInterval: frameInterval) }
    static func reset() { restoreStore.reset(); upscaleStore.reset() }
}

enum UpscaleCostMemories {
    static func forget() {
        UpscaleFailureMemory.reset(); LineArtCostMemory.reset(); EWACostMemory.reset()
        #if !targetEnvironment(simulator)
        MetalFXCostMemory.reset()
        #endif
    }
}

enum EWACostMemory {
    private static let store = ParetoCostMemory(strikesRequired: LineArtCostMemory.strikesToRemember)
    static func work(of plan: UpscalePlan, settings: EWALanczosSettings) -> Int { let r = EWATaps(settings).cutRadius; return plan.targetWidth * plan.targetHeight * Int((r * r * 100).rounded()) }
    static func record(plan: UpscalePlan, settings: EWALanczosSettings, frameInterval: Double, meanMs: Double) { store.record(.init(width: work(of: plan, settings: settings), height: 1, frameInterval: frameInterval, meanMs: meanMs)) }
    static func overrun(covering plan: UpscalePlan, settings: EWALanczosSettings, frameInterval: Double?) -> LineArtCostMemory.Overrun? { store.overrun(pixels: work(of: plan, settings: settings), frameInterval: frameInterval) }
    static func reset() { store.reset() }
}
