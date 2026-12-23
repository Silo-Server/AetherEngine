import AetherLibavformat
import Foundation

/// Abstraction over a custom-AVIO byte source attached to `AVFormatContext.pb` (`AVIOReader` and `CustomIOReaderBridge`).
protocol AVIOProvider: AnyObject {
    var context: UnsafeMutablePointer<AVIOContext>? { get }
    var cumulativeBytesFetched: Int64 { get }
    var isSeekable: Bool { get }
    var readDeadlineFired: Bool { get }
    var resolvedByteSize: Int64? { get }
    var readByteBudgetExhausted: Bool { get }
    var sourceSurvivesReopen: Bool { get }
    var currentSourceOffset: Int64? { get }
    /// How long the last connection took to deliver its first byte, nil before one did.
    var firstDataSeconds: Double? { get }
    func open() throws
    func markClosed()
    func beginReadDeadline(secondsFromNow seconds: TimeInterval)
    func endReadDeadline()
    func beginReadByteBudget(_ bytes: Int64)
    func endReadByteBudget()
    func close()
    func markOpenPhaseFinished()
    func beginIndexPass()
    func endIndexPass()
    func notePlaybackRepositioned()
}

extension AVIOProvider {
    var firstDataSeconds: Double? { nil }
    func markOpenPhaseFinished() {}; func beginIndexPass() {}; func endIndexPass() {}; func notePlaybackRepositioned() {}
    var currentSourceOffset: Int64? { nil }; var sourceSurvivesReopen: Bool { false }
}

/// Demux-thread byte cap backing `AVIOProvider.beginReadByteBudget`.
struct ReadByteBudget {
    private var remaining: Int64?
    private(set) var exhausted = false
    mutating func begin(_ bytes: Int64) { remaining = max(0, bytes); exhausted = false }
    mutating func end() { remaining = nil }
    mutating func allowance(_ size: Int32) -> Int32? {
        guard let remaining else { return size }
        guard remaining > 0 else { exhausted = true; return nil }
        return Int32(min(Int64(size), remaining))
    }
    mutating func consumed(_ count: Int32) { if count > 0, let r = remaining { remaining = r - Int64(count) } }
}
