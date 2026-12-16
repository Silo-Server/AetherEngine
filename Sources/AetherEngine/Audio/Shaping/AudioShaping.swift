import Foundation

/// Host-requested audio shaping: channel cap, dialogue lift, compression, loudness target (AE#1036), LFE fold (AE#1044), binaural.
public struct AudioShaping: Sendable, Equatable, Hashable {
    public var maxChannels: Int?
    public var dialogueGainDB: Double
    public var compressor: Compressor?
    public var loudnessTargetLUFS: Double?
    public var lfeMixDB: Double?
    public var binaural: Bool

    public init(maxChannels: Int? = nil, dialogueGainDB: Double = 0, compressor: Compressor? = nil,
                loudnessTargetLUFS: Double? = nil, lfeMixDB: Double? = nil, binaural: Bool = false) {
        self.maxChannels = maxChannels; self.dialogueGainDB = dialogueGainDB; self.compressor = compressor
        self.loudnessTargetLUFS = loudnessTargetLUFS; self.lfeMixDB = lfeMixDB; self.binaural = binaural
    }

    public static let lfeMixRange: ClosedRange<Double> = -20 ... 10
    public static let loudnessTargetRange: ClosedRange<Double> = -36 ... -12
    public static let maxLoudnessGainDB: Double = 18
    public static let maxDialogueGainDB: Double = 12

    public struct Compressor: Sendable, Equatable, Hashable {
        public var thresholdDB: Double
        public var ratio: Double
        public var makeupGainDB: Double
        public var attackMilliseconds: Double
        public var releaseMilliseconds: Double
        public var kneeDB: Double

        public init(thresholdDB: Double, ratio: Double, makeupGainDB: Double = 0,
                    attackMilliseconds: Double = 10, releaseMilliseconds: Double = 250, kneeDB: Double = 6) {
            self.thresholdDB = thresholdDB; self.ratio = ratio; self.makeupGainDB = makeupGainDB
            self.attackMilliseconds = attackMilliseconds; self.releaseMilliseconds = releaseMilliseconds; self.kneeDB = kneeDB
        }

        public static let night = Compressor(thresholdDB: -30, ratio: 4, makeupGainDB: 10,
                                             attackMilliseconds: 5, releaseMilliseconds: 250, kneeDB: 6)

        public var clamped: Compressor {
            Compressor(thresholdDB: Self.clamp(thresholdDB, -60, 0, fallback: 0),
                       ratio: Self.clamp(ratio, 1, 20, fallback: 1),
                       makeupGainDB: Self.clamp(makeupGainDB, 0, 24, fallback: 0),
                       attackMilliseconds: Self.clamp(attackMilliseconds, 0.1, 200, fallback: 10),
                       releaseMilliseconds: Self.clamp(releaseMilliseconds, 10, 2000, fallback: 250),
                       kneeDB: Self.clamp(kneeDB, 0, 18, fallback: 0))
        }
        static func clamp(_ v: Double, _ lo: Double, _ hi: Double, fallback: Double) -> Double { v.isFinite ? min(max(v, lo), hi) : fallback }
    }

    public var clamped: AudioShaping {
        AudioShaping(
            maxChannels: maxChannels.map { min(max($0, 1), 8) },
            dialogueGainDB: Compressor.clamp(dialogueGainDB, 0, Self.maxDialogueGainDB, fallback: 0),
            compressor: compressor?.clamped,
            loudnessTargetLUFS: loudnessTargetLUFS.flatMap { $0.isFinite ? min(max($0, Self.loudnessTargetRange.lowerBound), Self.loudnessTargetRange.upperBound) : nil },
            lfeMixDB: lfeMixDB.flatMap { $0.isFinite ? min(max($0, Self.lfeMixRange.lowerBound), Self.lfeMixRange.upperBound) : nil },
            binaural: binaural)
    }

    public var isActive: Bool {
        let c = clamped
        return (c.maxChannels ?? 8) < 8 || c.dialogueGainDB > 0 || c.compressor != nil || c.loudnessTargetLUFS != nil || c.binaural
    }
    func isActive(forSourceChannels sourceChannels: Int32) -> Bool { isActive && !(isBinauralOnly && sourceChannels > 0 && sourceChannels <= 2) }
    var isBinauralOnly: Bool { var r = clamped; guard r.binaural else { return false }; r.binaural = false; return !r.isActive }
    var shapesBedInPlace: Bool { let c = clamped; return isActive && !c.binaural && (c.maxChannels ?? 8) >= 8 }
    func outputChannels(forSource sourceChannels: Int32) -> Int32 {
        let c = clamped, capped = c.maxChannels.flatMap { $0 < 8 ? min(sourceChannels, Int32($0)) : nil } ?? sourceChannels
        return c.binaural && capped > 2 ? 2 : capped
    }
    func rendersBinaural(sourceChannels: Int32) -> Bool { clamped.binaural && sourceChannels > 2 && outputChannels(forSource: sourceChannels) == 2 }
    var dialogueGain: Double { pow(10, clamped.dialogueGainDB / 20) }
    var lfeMixLevel: Double { clamped.lfeMixDB.map { pow(10, $0 / 20) } ?? 0 }

    public var summary: String {
        let c = clamped; var parts: [String] = []
        if let cap = c.maxChannels { parts.append("max \(cap) ch") }
        if c.dialogueGainDB > 0 { parts.append(String(format: "dialogue %+.1f dB", c.dialogueGainDB)) }
        if let k = c.compressor { parts.append(String(format: "compressor %.0f dB %.1f:1 makeup %+.1f dB", k.thresholdDB, k.ratio, k.makeupGainDB)) }
        if let t = c.loudnessTargetLUFS { parts.append(String(format: "loudness %.0f LUFS", t)) }
        if let l = c.lfeMixDB { parts.append(String(format: "LFE %+.1f dB", l)) }
        if c.binaural { parts.append("binaural") }
        return parts.isEmpty ? "off" : parts.joined(separator: ", ")
    }
}

public enum AudioShapingState: String, Sendable, Equatable, CaseIterable {
    case off
    case applied
    case unavailable

    static func derive(shaping: AudioShaping, pipelineApplies: Bool?) -> AudioShapingState {
        guard shaping.isActive, let pipelineApplies else { return .off }
        return pipelineApplies ? .applied : .unavailable
    }
}
