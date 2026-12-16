import CoreMedia
import CoreVideo
import Foundation
#if !targetEnvironment(simulator)
import Metal
#endif

/// Environment-gated HDR10 metadata & chain pass-through probe (AE#957): `AETHER_HDR10_PROBE` selects
/// `log`, `meta`, `chain`, `chain+meta`, `pulse`, `chain+pulse`, or `chain+tonemap`.
struct HDR10ProbeSettings: Equatable, Sendable {
    enum Mode: String, CaseIterable, Sendable {
        case log, meta, chain, chainMeta = "chain+meta", pulse, chainPulse = "chain+pulse", chainToneMap = "chain+tonemap"
        var runsChain: Bool { self == .chain || self == .chainMeta || self == .chainPulse || self == .chainToneMap }
        var setsMetadata: Bool { self != .log && self != .chain && self != .chainToneMap }
        var pulses: Bool { self == .pulse || self == .chainPulse }
    }

    var mode: Mode, metadata: HDR10StaticMetadata, targetPeakNits: Double = Self.defaultTargetPeakNits, metadataGiven = false
    static let modeVariable = "AETHER_HDR10_PROBE", metadataVariable = "AETHER_HDR10_PROBE_META"
    static let targetVariable = "AETHER_HDR10_PROBE_TARGET", defaultTargetPeakNits = 600.0
    struct ParseError: Error, Equatable { let message: String }

    static func fromEnvironment(_ read: (String) -> String? = { getenv($0).map { String(cString: $0) } }) -> HDR10ProbeSettings? {
        guard let raw = read(modeVariable), !raw.isEmpty else { return nil }
        switch parse(mode: raw, metadata: read(metadataVariable), target: read(targetVariable)) {
        case let .success(s): return s
        case let .failure(e): EngineLog.emitLazy("[HDR10Probe] ignored: \(e.message)", category: .swPlayback); return nil
        }
    }

    static func parse(mode raw: String, metadata: String?, target: String? = nil) -> Result<HDR10ProbeSettings, ParseError> {
        guard let mode = Mode(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
            return .failure(.init(message: "\(modeVariable)=\(raw) is not one of \(Mode.allCases.map(\.rawValue).joined(separator: ", "))"))
        }
        var targetPeakNits = defaultTargetPeakNits
        if let target, !target.isEmpty {
            guard let nits = Double(target.trimmingCharacters(in: .whitespaces)), nits >= 1, nits <= 10_000 else {
                return .failure(.init(message: "\(targetVariable)=\(target) is not 1...10000 nit"))
            }
            targetPeakNits = nits
        }
        guard let metadata, !metadata.isEmpty else { return .success(.init(mode: mode, metadata: .probeDefault, targetPeakNits: targetPeakNits)) }
        return HDR10StaticMetadata.parse(metadata).map { .init(mode: mode, metadata: $0, targetPeakNits: targetPeakNits, metadataGiven: true) }
    }
}

extension HDR10StaticMetadata {
    static let probeDefault = HDR10StaticMetadata(maxCLL: 345, maxFALL: 123, masteringPeakNits: 777, masteringMinNits: 0.005)
    static let pulseAlternate = HDR10StaticMetadata(maxCLL: 4000, maxFALL: 1000, masteringPeakNits: 4000, masteringMinNits: 0.005)

    static func isPQ(_ buffer: CVPixelBuffer) -> Bool {
        (CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String) == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
    }
    static func from(_ buffer: CVPixelBuffer) -> HDR10StaticMetadata? {
        HDR10StaticMetadata(masteringDisplayColorVolume: CVBufferCopyAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data,
                            contentLightLevel: CVBufferCopyAttachment(buffer, kCVImageBufferContentLightLevelInfoKey, nil) as? Data)
    }
    static func parse(_ text: String) -> Result<HDR10StaticMetadata, HDR10ProbeSettings.ParseError> {
        var r = probeDefault
        for item in text.split(separator: ",") {
            let pair = item.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, let value = Double(pair[1]), value.isFinite else { return .failure(.init(message: "\(HDR10ProbeSettings.metadataVariable): cannot read '\(item)'")) }
            switch pair[0].lowercased() {
            case "maxcll", "maxfall":
                guard let whole = Int(exactly: value.rounded(.towardZero)) else { return .failure(.init(message: "maxcll and maxfall must be 1...65535 with maxfall <= maxcll")) }
                if pair[0].lowercased() == "maxcll" { r.maxCLL = whole } else { r.maxFALL = whole }
            case "peak": r.masteringPeakNits = value
            case "min": r.masteringMinNits = value
            default: return .failure(.init(message: "\(HDR10ProbeSettings.metadataVariable): unknown key '\(pair[0])'"))
            }
        }
        guard (1...65535).contains(r.maxCLL), (1...65535).contains(r.maxFALL), r.maxFALL <= r.maxCLL else { return .failure(.init(message: "maxcll and maxfall must be 1...65535 with maxfall <= maxcll")) }
        guard r.masteringPeakNits >= 1, r.masteringPeakNits <= 10_000, r.masteringMinNits >= 0, r.masteringMinNits < r.masteringPeakNits else { return .failure(.init(message: "peak must be 1...10000 nit and min 0 up to below peak")) }
        return .success(r)
    }
}

final class HDR10ProbeStage: @unchecked Sendable {
    let settings: HDR10ProbeSettings
    static let timingWindow = 48, timingLines = 10, maxConsecutiveFailures = 3, pulseFrames = 72, pulseSwitchLines = 4
    private let lock = NSLock()
    private var frames = 0, timingLinesLogged = 0, consecutiveFailures = 0, pulseSwitchesLogged = 0, firstFrameLogged = false, disabled = false
    private var windowGPUms: [Double] = [], lastNote: String?
    #if !targetEnvironment(simulator)
    private var chain: AnyObject?, chainSize: (Int, Int)?, chainSource: HDR10StaticMetadata?, device: MTLDevice?, queue: MTLCommandQueue?
    #endif

    init(settings: HDR10ProbeSettings) {
        self.settings = settings
        EngineLog.emitLazy("[HDR10Probe] on: mode=\(settings.mode.rawValue)" + (settings.mode.setsMetadata ? " " + Self.describe(settings.metadata) : "")
                       + (settings.mode.pulses ? " alternating every \(Self.pulseFrames) frames with " + Self.describe(.pulseAlternate) : "")
                       + (settings.mode == .chainToneMap ? String(format: " target %g nit", settings.targetPeakNits) : ""), category: .swPlayback)
    }
    static func describe(_ m: HDR10StaticMetadata) -> String { String(format: "maxCLL=%d maxFALL=%d mastering=%g/%.4f nit", m.maxCLL, m.maxFALL, m.masteringPeakNits, m.masteringMinNits) }
    func process(_ input: CVPixelBuffer, pts: CMTime) -> CVPixelBuffer? {
        lock.withLock {
            guard !disabled else { return nil }
            var output = input, gpuMs: Double?
            if settings.mode.runsChain {
                switch runChain(input) {
                case let .success((buffer, ms)): output = buffer; gpuMs = ms; consecutiveFailures = 0
                case let .failure(skip):
                    if skip.message != lastNote { lastNote = skip.message; EngineLog.emitLazy("[HDR10Probe] passing frames through: \(skip.message)", category: .swPlayback) }
                    if skip.counts {
                        consecutiveFailures += 1
                        if consecutiveFailures >= Self.maxConsecutiveFailures {
                            disabled = true; EngineLog.emitLazy("[HDR10Probe] off: \(consecutiveFailures) chain failures in a row, last: " + skip.message, category: .swPlayback)
                        }
                    }
                    return nil
                }
            }
            if settings.mode.setsMetadata {
                let m = metadata(forFrame: frames, pts: pts)
                CVBufferSetAttachment(output, kCVImageBufferMasteringDisplayColorVolumeKey, m.masteringDisplayColorVolume as CFData, .shouldPropagate)
                CVBufferSetAttachment(output, kCVImageBufferContentLightLevelInfoKey, m.contentLightLevel as CFData, .shouldPropagate)
            }
            frames += 1
            if !firstFrameLogged {
                firstFrameLogged = true
                EngineLog.emitLazy("[HDR10Probe] first frame: in " + Self.describe(input) + (output === input ? "" : "; out " + Self.describe(output))
                               + "; format description " + Self.describeFormatDescription(of: output), category: .swPlayback)
            }
            if let gpuMs {
                windowGPUms.append(gpuMs)
                if windowGPUms.count == Self.timingWindow {
                    defer { windowGPUms.removeAll() }
                    if timingLinesLogged < Self.timingLines {
                        timingLinesLogged += 1
                        EngineLog.emitLazy(String(format: "[HDR10Probe] chain gpu %.2f ms mean, %.2f ms max over %d frames (frame %d, pts %.2f s)",
                                              windowGPUms.reduce(0, +) / Double(windowGPUms.count), windowGPUms.max() ?? 0, windowGPUms.count, frames, pts.seconds), category: .swPlayback)
                    }
                }
            }
            return output === input ? nil : output
        }
    }

    func metadata(forFrame index: Int, pts: CMTime) -> HDR10StaticMetadata {
        guard settings.mode.pulses else { return settings.metadata }
        let phase = index / Self.pulseFrames
        if index > 0, index % Self.pulseFrames == 0, pulseSwitchesLogged < Self.pulseSwitchLines {
            pulseSwitchesLogged += 1
            EngineLog.emitLazy(String(format: "[HDR10Probe] pulse: frame %d, pts %.2f s, now %@", index, CMTimeGetSeconds(pts), phase % 2 == 1 ? "the 4000 nit set" : "the probe's set"), category: .swPlayback)
        }
        return phase % 2 == 1 ? .pulseAlternate : settings.metadata
    }

    private struct Note: Error { let message: String; let counts: Bool }

    private func runChain(_ input: CVPixelBuffer) -> Result<(CVPixelBuffer, Double), Note> {
        #if targetEnvironment(simulator)
        return .failure(Note(message: "the frame chain is not built for the simulator", counts: false))
        #else
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) else { return .failure(.init(message: "the frame chain needs OS 26", counts: false)) }
        let format = CVPixelBufferGetPixelFormatType(input)
        guard FrameChain.supportedFormats.contains(format) else { return .failure(.init(message: "pixel format \(format) is not 8 or 10-bit 4:2:0", counts: false)) }
        let picture = FrameUpscaler.pictureRegion(of: input)
        guard picture.width % 2 == 0, picture.height % 2 == 0 else { return .failure(.init(message: "picture \(picture.width)x\(picture.height) is odd", counts: false)) }
        var toneMap: (curve: BT2390ToneCurve, source: HDR10StaticMetadata, from: String)?
        if settings.mode == .chainToneMap {
            guard HDR10StaticMetadata.isPQ(input) else { return .failure(.init(message: "tone map: the frame is not PQ", counts: false)) }
            let own = HDR10StaticMetadata.from(input)
            guard let source = own ?? (settings.metadataGiven ? settings.metadata : nil),
                  let peak = ToneMapSourcePeak.choose(masteringPeakNits: source.masteringPeakNits, maxCLL: source.maxCLL) else {
                return .failure(.init(message: "tone map: the frame carries no HDR10 metadata", counts: false))
            }
            guard let curve = BT2390ToneCurve(sourcePeakNits: peak.nits, targetPeakNits: settings.targetPeakNits) else {
                return .failure(.init(message: String(format: "tone map: no curve from a %g nit source peak to %g nit (the target must be lower, and not below a third of it in PQ)", peak.nits, settings.targetPeakNits), counts: false))
            }
            toneMap = (curve, source, own == nil ? "probe stand-in, " + peak.from.rawValue : peak.from.rawValue)
        }
        do {
            let built: FrameChain
            if let existing = chain as? FrameChain, chainSize.map({ $0 == (picture.width, picture.height) }) == true {
                if let toneMap, chainSource != toneMap.source { existing.updateToneMap(curve: toneMap.curve, source: toneMap.source); chainSource = toneMap.source }
                built = existing
            } else {
                if device == nil { device = MTLCreateSystemDefaultDevice(); queue = device?.makeCommandQueue() }
                guard let device, let queue else { return .failure(.init(message: "no Metal device", counts: true)) }
                let stage: any FrameChainStage = toneMap.map { ToneMapStage(curve: $0.curve, source: $0.source) } ?? PassThroughStage()
                built = try FrameChain(device: device, queue: queue, sourceWidth: picture.width, sourceHeight: picture.height, targetWidth: picture.width, targetHeight: picture.height, stages: [stage])
                chain = built; chainSize = (picture.width, picture.height); chainSource = toneMap?.source
                var line = "[HDR10Probe] chain built for \(picture.width)x\(picture.height)"
                if let toneMap, case .hdr10(let out) = built.outputColorVolume {
                    line += String(format: ", tone map %g nit (%@) to %g nit, knee at %.0f nit, out ", toneMap.curve.sourcePeakNits, toneMap.from, toneMap.curve.targetPeakNits, toneMap.curve.kneeNits)
                        + Self.describe(out) + (built.isRoundTripOnly ? ", one kernel" : ", two passes")
                }
                EngineLog.emitLazy(line, category: .swPlayback)
            }
            let (output, ms) = try built.process(input, picture: picture); built.attach(from: input, to: output)
            return .success((output, ms))
        } catch { return .failure(.init(message: "chain: \(error)", counts: true)) }
        #endif
    }

    static func describe(_ buffer: CVPixelBuffer) -> String {
        func tag(_ k: CFString) -> String { (CVBufferCopyAttachment(buffer, k, nil) as? String) ?? "-" }
        func bytes(_ k: CFString) -> Data? { CVBufferCopyAttachment(buffer, k, nil) as? Data }
        return "\(MetalFrameIO.fourCC(CVPixelBufferGetPixelFormatType(buffer))) \(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)) "
            + "tf=\(tag(kCVImageBufferTransferFunctionKey)) prim=\(tag(kCVImageBufferColorPrimariesKey)) mtx=\(tag(kCVImageBufferYCbCrMatrixKey)) "
            + "mdcv=\(HDR10StaticMetadata.describe(masteringDisplayColorVolume: bytes(kCVImageBufferMasteringDisplayColorVolumeKey)) ?? "-") "
            + "cll=\(HDR10StaticMetadata.describe(contentLightLevel: bytes(kCVImageBufferContentLightLevelInfoKey)) ?? "-")"
    }

    static func describeFormatDescription(of buffer: CVPixelBuffer) -> String {
        var desc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &desc) == noErr, let desc else { return "not created" }
        func ext(_ k: CFString) -> Data? { CMFormatDescriptionGetExtension(desc, extensionKey: k) as? Data }
        let mdcv = HDR10StaticMetadata.describe(masteringDisplayColorVolume: ext(kCMFormatDescriptionExtension_MasteringDisplayColorVolume)) ?? "-"
        let cll = HDR10StaticMetadata.describe(contentLightLevel: ext(kCMFormatDescriptionExtension_ContentLightLevelInfo)) ?? "-"
        return "mdcv=\(mdcv) cll=\(cll)"
    }
}
