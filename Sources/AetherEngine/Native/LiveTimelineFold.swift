import Foundation

/// Software-path PTS discontinuity fold per stream (AE#1053). Jumps >= `thresholdSeconds` adjust that
/// stream's offset; a seam the other stream already crossed adopts its exact offset to preserve A/V sync.
struct LiveTimelineFold: Sendable {
    enum Stream: Sendable { case video, audio }

    struct Seam: Equatable, Sendable {
        let stream: Stream
        let previousSeconds: Double
        let rawSeconds: Double
        let offsetSeconds: Double
        let adopted: Bool
        var deltaSeconds: Double { rawSeconds - previousSeconds }
    }

    static let thresholdSeconds = 10.0
    static let adoptToleranceSeconds = 1.0
    /// A stream that comes back this close to the other one, which went on, had a hole. A clock that jumped is
    /// `thresholdSeconds` or more away.
    static let holeToleranceSeconds = 5.0
    static let loggedSeamCap = 40

    private struct Track {
        var previousRaw = Double.nan
        var interval = 0.0
        var offset = 0.0
    }

    private var video = Track()
    private var audio = Track()

    static func logLine(_ seam: Seam, number: Int, route: String) -> String {
        "[SWHost] PTS discontinuity #\(number) (\(route), \(seam.stream == .video ? "video" : "audio")): "
            + "prevPts=\(String(format: "%.2f", seam.previousSeconds))s "
            + "rawPts=\(String(format: "%.2f", seam.rawSeconds))s "
            + "delta=\(String(format: "%.2f", seam.deltaSeconds))s -> "
            + "offset=\(String(format: "%.2f", seam.offsetSeconds))s"
            + (seam.adopted ? " (adopted from the other stream)" : "")
            + " (timeline held continuous)"
            + (number == loggedSeamCap ? " [further seams unlogged]" : "")
    }

    func offsetSeconds(for stream: Stream) -> Double {
        stream == .video ? video.offset : audio.offset
    }

    @discardableResult
    mutating func observe(_ stream: Stream, rawSeconds: Double) -> Seam? {
        guard rawSeconds.isFinite else { return nil }
        var track = stream == .video ? video : audio
        let other = stream == .video ? audio : video
        defer {
            track.previousRaw = rawSeconds
            if stream == .video { video = track } else { audio = track }
        }
        guard !track.previousRaw.isNaN else {
            track.offset = other.offset
            return nil
        }
        let delta = rawSeconds - track.previousRaw
        guard abs(delta) >= Self.thresholdSeconds else {
            if delta > 0 { track.interval = delta }
            return nil
        }
        if delta > 0, track.offset == other.offset, abs(rawSeconds - other.previousRaw) < Self.holeToleranceSeconds { return nil }
        let estimate = track.offset + (rawSeconds - (track.previousRaw + track.interval))
        let adopted = !other.previousRaw.isNaN && abs(estimate - other.offset) < Self.adoptToleranceSeconds
        track.offset = adopted ? other.offset : estimate
        return Seam(stream: stream, previousSeconds: track.previousRaw, rawSeconds: rawSeconds,
                    offsetSeconds: track.offset, adopted: adopted)
    }
}
