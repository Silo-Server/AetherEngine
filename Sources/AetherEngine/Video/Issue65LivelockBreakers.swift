import Foundation
import os

/// Issue #65 / #528 / AE#649: backpressure wedge detector for VOD producer park loops.
struct BackpressureWedgeDetector {
    let breakThresholdSeconds: Int
    let fastBreakThresholdSeconds: Int?
    private var maxTargetSeen: Int
    private var lastTarget: Int
    private var stuckSeconds: Int = 0
    private var idleSeconds: Int = 0
    private var lastRenderedPosition: Double?
    private var flatSeconds: Int = 0
    private(set) var lastTripFast = false
    private(set) var lastPollRendered = false

    var secondsSinceTargetMoved: Int { stuckSeconds }
    var secondsWithoutProgress: Int { idleSeconds }
    static let renderedClockFlatEpsilon: Double = 0.1

    init(breakThresholdSeconds: Int, fastBreakThresholdSeconds: Int? = nil,
         initialTarget: Int, initialRenderedPosition: Double? = nil) {
        self.breakThresholdSeconds = breakThresholdSeconds
        self.fastBreakThresholdSeconds = fastBreakThresholdSeconds
        self.maxTargetSeen = initialTarget
        self.lastTarget = initialTarget
        self.lastRenderedPosition = initialRenderedPosition
    }

    mutating func observe(currentTarget: Int, wantsToPlay: Bool = true,
                          renderedPosition: Double? = nil, hasStartedRendering: Bool = true) -> Bool {
        guard wantsToPlay, hasStartedRendering else {
            if currentTarget > maxTargetSeen { maxTargetSeen = currentTarget }
            lastTarget = currentTarget
            stuckSeconds = 0; idleSeconds = 0; flatSeconds = 0; lastPollRendered = false
            if let rendered = renderedPosition { lastRenderedPosition = rendered }
            return false
        }
        let targetAdvanced = currentTarget > maxTargetSeen
        let targetMoved = currentTarget != lastTarget
        lastTarget = currentTarget
        if targetAdvanced { maxTargetSeen = currentTarget }
        stuckSeconds = targetMoved ? 0 : stuckSeconds + 1
        var clockFlat = false
        var clockMoved = false
        if let rendered = renderedPosition {
            if let last = lastRenderedPosition {
                clockFlat = abs(rendered - last) < Self.renderedClockFlatEpsilon
                clockMoved = !clockFlat
            }
            lastRenderedPosition = rendered
        }
        lastPollRendered = clockMoved
        if targetMoved { idleSeconds = 0 } else if !clockMoved { idleSeconds += 1 }
        flatSeconds = (targetAdvanced || !clockFlat) ? 0 : flatSeconds + 1
        if let fast = fastBreakThresholdSeconds, flatSeconds >= fast {
            lastTripFast = true; return true
        }
        if idleSeconds >= breakThresholdSeconds {
            lastTripFast = false; return true
        }
        return false
    }
}

/// Issue #528: maps arbitrary condition wakeups onto whole elapsed park seconds.
struct ParkClock {
    private let startNanos: UInt64
    private var countedSeconds = 0

    init(nowNanos: UInt64) { self.startNanos = nowNanos }

    mutating func advance(nowNanos: UInt64) -> Int? {
        let elapsedNanos = nowNanos > startNanos ? nowNanos - startNanos : 0
        let seconds = Int(elapsedNanos / 1_000_000_000)
        guard seconds > countedSeconds else { return nil }
        countedSeconds = seconds
        return seconds
    }
}

func seekIsWedged(renderedTime: Double, bufferedEnd: Double, forwardBufferFloor: Double = 1.0) -> Bool {
    (bufferedEnd - renderedTime) < forwardBufferFloor
}

@MainActor
final class SeekResumeGuard {
    private var claimed = false
    func claim() -> Bool {
        if claimed { return false }
        claimed = true
        return true
    }
}

final class AtomicDouble: @unchecked Sendable {
    private let storage: OSAllocatedUnfairLock<Double>
    init(_ initial: Double) { storage = OSAllocatedUnfairLock(initialState: initial) }
    func get() -> Double { storage.withLock { $0 } }
    func set(_ newValue: Double) { storage.withLock { $0 = newValue } }
}

final class AtomicOptionalDouble: @unchecked Sendable {
    private let storage: OSAllocatedUnfairLock<Double?>
    init(_ initial: Double? = nil) { storage = OSAllocatedUnfairLock(initialState: initial) }
    func get() -> Double? { storage.withLock { $0 } }
    func set(_ newValue: Double?) { storage.withLock { $0 = newValue } }
}

final class AtomicBool: @unchecked Sendable {
    private let storage: OSAllocatedUnfairLock<Bool>
    init(_ initial: Bool) { storage = OSAllocatedUnfairLock(initialState: initial) }
    func get() -> Bool { storage.withLock { $0 } }
    func set(_ newValue: Bool) { storage.withLock { $0 = newValue } }
}

/// What a native seek does each time its deadline passes: at most four more windows while the target fills, one seek
/// again, one producer restart, and four windows after that. Nothing here starts a count over, so the wait stays bounded.
struct SeekDeadlineRecovery {
    enum Step: Equatable { case extend, seekAgain(restarts: Bool), wait(restarts: Bool), giveUp }

    private(set) var extensions = 0, waits = 0
    private var lastIsland: Double?, hasSeekedAgain = false, hasRestarted = false

    /// - Parameter isArriving: The producer is still writing the target's segment. AVPlayer has nothing there before its
    ///   first fragment is complete, and a restart would start the segment over (AE#1457).
    mutating func next(targetIsland: Double, isStarved: Bool, isBeyondCoverage: Bool, isArriving: Bool) -> Step {
        let limit = AetherEngine.nativeSeekMaxDeadlineExtensions
        // Coverage is read a moment earlier. A producer that came in since then is at the target.
        let isBeyondCoverage = isBeyondCoverage && !isArriving
        defer { lastIsland = targetIsland }
        if AetherEngine.shouldExtendSeekDeadlineForProgress(
            targetIslandSeconds: targetIsland, previousIslandSeconds: lastIsland, extensionsUsed: extensions, maxExtensions: limit,
            islandFloor: AetherEngine.nativeSeekProgressIslandFloorSeconds, targetBeyondProducerCoverage: isBeyondCoverage,
            targetSegmentArriving: isArriving) {
            extensions += 1
            return .extend
        }
        guard !hasSeekedAgain || waits < limit else { return .giveUp }
        // The restart can come later than the second seek: a source that was still sending may stop.
        let restarts = !hasRestarted && AetherEngine.shouldReanchorProducerAfterSeekDeadline(
            isStarved: isStarved, targetBeyondProducerCoverage: isBeyondCoverage, targetSegmentArriving: isArriving)
        if restarts { hasRestarted = true }
        guard hasSeekedAgain else { hasSeekedAgain = true; return .seekAgain(restarts: restarts) }
        waits += 1
        return .wait(restarts: restarts)
    }
}
