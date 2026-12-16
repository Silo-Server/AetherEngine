import Foundation

/// Per-track loudness normalization for audio-only sessions with a -1 dBFS lookahead limiter (Sodalite#242).
extension AetherEngine {

    /// Active loudness correction in dB (clamped to `NormalizationGainReport.gainRange`), or nil when off.
    public var normalizationGainDB: Double? { loadedOptions.normalizationGainDB }

    /// Update loudness normalization live on the active audio-only session without reloading.
    public func setNormalizationGain(_ gainDB: Double?) {
        let next = gainDB.flatMap { $0.isFinite ? NormalizationGainProcessor.clampedGainDB($0) : nil }
        guard next != loadedOptions.normalizationGainDB else { return }
        setLoadedNormalizationGain(next)
        if audioAVPlayerActive, let host = audioAVPlayerHost { host.setNormalizationGain(next) }
        else if let host = audioHost { host.normalizationGainDB = next }
        EngineLog.emitLazy("[AetherEngine] Sodalite#242: normalization gain = "
                       + (next.map { String(format: "%+.1f dB", $0) } ?? "off"), category: .engine)
    }

    /// Loudness normalization report for the current or most recently stopped audio-only session.
    public var normalizationGainReport: NormalizationGainReport? {
        liveNormalizationGainReport ?? lastNormalizationGainReport
    }

    var liveNormalizationGainReport: NormalizationGainReport? {
        if audioAVPlayerActive, let host = audioAVPlayerHost { return host.normalizationReport }
        return audioHost?.normalizationReport
    }

    func captureNormalizationGainReport() {
        guard let report = liveNormalizationGainReport else { return }
        lastNormalizationGainReport = report
        EngineLog.emitLazy("[AetherEngine] Sodalite#242: normalization " + report.summary, category: .engine)
    }
}

/// Summary of what loudness normalization applied on an audio-only session.
public struct NormalizationGainReport: Sendable, Equatable {
    public static let gainRange: ClosedRange<Double> = NormalizationGainProcessor.gainRange
    public static let ceilingDBFS: Double = NormalizationGainProcessor.ceilingDBFS

    public enum Host: String, Sendable, Equatable {
        case avPlayer = "AVPlayer"
        case ffmpeg = "FFmpeg"
    }

    public enum Stage: String, Sendable, Equatable {
        case tap, decoder, volume, none
    }

    public var requestedDB: Double
    public var appliedDB: Double
    public var host: Host
    public var stage: Stage
    public var limiterMaxReductionDB: Double
    public var limitingShare: Double
    public var note: String?

    public init(requestedDB: Double, appliedDB: Double, host: Host, stage: Stage,
                limiterMaxReductionDB: Double = 0, limitingShare: Double = 0, note: String? = nil) {
        self.requestedDB = requestedDB; self.appliedDB = appliedDB
        self.host = host; self.stage = stage
        self.limiterMaxReductionDB = limiterMaxReductionDB
        self.limitingShare = limitingShare; self.note = note
    }

    init(requestedDB: Double, appliedDB: Double, host: Host, stage: Stage,
         statistics: NormalizationGainProcessor.Statistics?, note: String?) {
        self.init(requestedDB: requestedDB, appliedDB: appliedDB, host: host, stage: stage,
                  limiterMaxReductionDB: statistics?.maxReductionDB ?? 0,
                  limitingShare: statistics?.limitingShare ?? 0, note: note)
    }

    public var summary: String {
        let limiter = limiterMaxReductionDB > 0
            ? String(format: "%.1f dB %.1f%%", limiterMaxReductionDB, limitingShare * 100) : "none"
        var line = String(format: "requested=%+.1f applied=%+.1f", requestedDB, appliedDB)
            + " host=\(host.rawValue) stage=\(stage.rawValue) limiter=\(limiter)"
        if let note { line += " (\(note))" }
        return line
    }
}
