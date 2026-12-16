import Foundation

/// A caption request the system made on its own, published by `AetherEngine.systemCaptionRequest`.
///
/// `trackID` is the engine's subtitle track behind the option the system picked (`TrackInfo.id` in
/// `subtitleTracks`), nil when the option maps to no track. Prefer it over `language` when two tracks
/// share a language (e.g. forced vs full English, AE#1141). `language` is the option's BCP 47 tag.
public struct SystemCaptionRequest: Equatable, Sendable {
    public let language: String?
    public let trackID: Int?

    public init(language: String?, trackID: Int? = nil) {
        self.language = language
        self.trackID = trackID
    }
}

/// Burst policy for the native legible deselect pin (Sodalite#38): re-asserts `select(nil)` when
/// automatic captions fire while the host owns subtitles, but stands down on a rapid fight burst.
struct NativeLegibleDeselectPin {
    let burstLimit: Int
    let burstWindow: Double
    private(set) var burst = 0
    private var lastReassert: Double?

    init(burstLimit: Int = 5, burstWindow: Double = 1.0) {
        self.burstLimit = burstLimit
        self.burstWindow = burstWindow
    }

    mutating func admit(now: Double) -> Bool {
        if let last = lastReassert, now - last > burstWindow { burst = 0 }
        lastReassert = now
        burst += 1
        return burst <= burstLimit
    }

    mutating func reset() {
        burst = 0
        lastReassert = nil
    }
}
