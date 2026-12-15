import CoreMedia
import Foundation

/// Presentation time of one software-decoded video frame enqueued to the compositor, in presentation order (#311).
public struct SoftwareVideoFrameTime: Sendable, Equatable {
    /// Presentation timestamp on the source axis (`AetherEngine.softwarePresentationTimebase`).
    public let presentation: CMTime
    /// Process-wide strictly increasing renderer flush generation; higher values retire older entries (#314).
    public let generation: UInt64

    public init(presentation: CMTime, generation: UInt64) {
        self.presentation = presentation
        self.generation = generation
    }
}

/// Non-blocking callback invoked on the decode thread once per enqueued software video frame.
public typealias SoftwareVideoFrameTimeObserver = @Sendable (SoftwareVideoFrameTime) -> Void
