import Foundation

/// Lifecycle event for one seek, carrying its target and outcome on the main actor (#38).
public struct SeekEvent: Sendable, Equatable {

    public enum Origin: String, Sendable, Equatable {
        case programmatic
        case nativeScrub
        case deferred
        case remoteCommand
        case pictureInPicture
    }

    public enum Rejection: String, Sendable, Equatable {
        case noActiveSession
        case liveWithoutDVR
        case sourceNotSeekable
        case beforeTimelineOrigin
    }

    public enum Outcome: Sendable, Equatable {
        case began
        case landed(renderedTime: Double)
        case stalled
        case superseded
        case rejected(Rejection)
    }

    public let id: UInt64
    public let origin: Origin
    public let outcome: Outcome
    public let target: Double
    /// Playhead when the seek was requested (`currentTime` axis), or nil for native scrubs / live rejoins (AE#1088).
    public let departure: Double?

    public init(id: UInt64, origin: Origin, outcome: Outcome, target: Double, departure: Double? = nil) {
        self.id = id
        self.origin = origin
        self.outcome = outcome
        self.target = target
        self.departure = departure
    }

    public var isTerminal: Bool {
        if case .began = outcome { return false }
        return true
    }
}

extension SeekEvent: CustomStringConvertible {
    public var description: String {
        let outcomeText: String
        switch outcome {
        case .began: outcomeText = "began"
        case .landed(let rendered): outcomeText = "landed rendered=\(String(format: "%.2f", rendered))"
        case .stalled: outcomeText = "stalled"
        case .superseded: outcomeText = "superseded"
        case .rejected(let reason): outcomeText = "rejected(\(reason.rawValue))"
        }
        let from = departure.map { " from=\(String(format: "%.2f", $0))" } ?? ""
        return "seek#\(id) \(origin.rawValue) \(outcomeText) target=\(String(format: "%.2f", target))\(from)"
    }
}

extension AetherEngine {

    /// Pure decision: whether a native AVKit scrub physically reached its restarted segment region.
    nonisolated static func nativeScrubLanded(
        rendered: Double, target: Double, frozen: Double, tolerance: Double = 0.75
    ) -> Bool {
        guard rendered.isFinite, target.isFinite, frozen.isFinite else { return false }
        guard rendered >= target - tolerance else { return false }
        return target >= frozen ? true : rendered < frozen - tolerance
    }
}
