import CoreMedia

/// Presentation time of one muxed video frame on the native path on both source and item axes, in decode order (#260).
public struct NativeVideoFrameTime: Sendable, Equatable {
    public let source: CMTime
    public let item: CMTime
    public let segmentIndex: Int
    public let isKeyframe: Bool
    /// Process-wide strictly increasing producer epoch; higher values retire older entries (#314).
    public let epoch: UInt64

    public init(source: CMTime, item: CMTime, segmentIndex: Int, isKeyframe: Bool, epoch: UInt64) {
        self.source = source
        self.item = item
        self.segmentIndex = segmentIndex
        self.isKeyframe = isKeyframe
        self.epoch = epoch
    }
}

/// Non-blocking callback invoked on the producer's pump thread once per muxed video frame.
public typealias NativeVideoFrameTimeObserver = @Sendable (NativeVideoFrameTime) -> Void
