import Foundation
import os

/// AE#406: off-read-thread live no-cut stall watchdog.
final class NoCutStallWatchdog: @unchecked Sendable {

    struct Window: Equatable {
        var stalledFor: TimeInterval
        var packetsRead: Int
        var progress: Int
        var readRate: Double
        var videoPtsAdvanceSeconds: Double
        var videoPackets: Int
        var videoKeyframes: Int
        var synthesizedVideoPackets: Int
        var audioPackets: Int
        var foreignPackets: Int
        var lastForeignStreamIndex: Int32
        var consecutiveHolds: Int
        var everProduced: Bool = true

        var isWedge: Bool { everProduced && readRate >= HLSSegmentProducer.liveWedgeProgressRateThreshold }
    }

    enum Decision: Equatable {
        case holdForSlowDelivery(Window)
        case holdForOutageRunway(Window)
        case exitForRetune(Window)
    }

    private struct State {
        var lastFinalizeAt: Date?
        var everFinalized = false
        var holdRearmedAt: Date?
        var consecutiveHolds = 0
        var reading = true
        var replayChecking = false
        var replayLastPacketAt: Date?
        var exitLatched = false
        var packetsRead = 0
        var packetsReadAtWindowStart = 0
        var videoPackets = 0
        var videoKeyframes = 0
        var synthesizedVideoPackets = 0
        var audioPackets = 0
        var foreignPackets = 0
        var lastForeignStreamIndex: Int32 = -1
        var firstVideoPts: Int64 = Int64.min
        var lastVideoPts: Int64 = Int64.min

        mutating func resetWindowCounters() {
            packetsReadAtWindowStart = packetsRead
            videoPackets = 0; videoKeyframes = 0; synthesizedVideoPackets = 0
            audioPackets = 0; foreignPackets = 0; lastForeignStreamIndex = -1
            firstVideoPts = Int64.min; lastVideoPts = Int64.min
        }

        func makeWindow(stalledFor: TimeInterval, progress: Int, readRate: Double, ptsAdvance: Double) -> Window {
            Window(stalledFor: stalledFor, packetsRead: packetsRead, progress: progress, readRate: readRate,
                   videoPtsAdvanceSeconds: ptsAdvance, videoPackets: videoPackets, videoKeyframes: videoKeyframes,
                   synthesizedVideoPackets: synthesizedVideoPackets, audioPackets: audioPackets,
                   foreignPackets: foreignPackets, lastForeignStreamIndex: lastForeignStreamIndex,
                   consecutiveHolds: consecutiveHolds, everProduced: everFinalized)
        }
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let videoTimeBaseSeconds: Double
    private let exitGate = NSLock()
    private var retired = false

    init(videoTimeBaseSeconds: Double) { self.videoTimeBaseSeconds = videoTimeBaseSeconds }

    func retire() {
        exitGate.lock(); retired = true; exitGate.unlock()
    }

    @discardableResult
    func performExit(_ abort: () -> Void) -> Bool {
        exitGate.lock(); defer { exitGate.unlock() }
        guard !retired else { return false }
        abort()
        return true
    }

    func noteFinalize(at now: Date) {
        state.withLockUnchecked { s in
            s.lastFinalizeAt = now; s.everFinalized = true; s.holdRearmedAt = nil; s.consecutiveHolds = 0
            s.resetWindowCounters()
        }
    }

    func armForJoin(at now: Date) {
        state.withLockUnchecked { s -> Void in
            guard s.lastFinalizeAt == nil else { return }
            s.lastFinalizeAt = now; s.holdRearmedAt = nil; s.consecutiveHolds = 0
            s.resetWindowCounters()
        }
    }

    func notePacketRead() { state.withLockUnchecked { $0.packetsRead += 1 } }

    func setReplayChecking(_ checking: Bool, at now: Date) {
        state.withLockUnchecked { s -> Void in
            guard s.replayChecking != checking else { return }
            s.replayChecking = checking
            s.replayLastPacketAt = checking ? now : nil
            s.holdRearmedAt = now; s.consecutiveHolds = 0
            s.resetWindowCounters()
        }
    }

    func noteReplayPacketRead(at now: Date) {
        state.withLockUnchecked { s in s.packetsRead += 1; s.replayLastPacketAt = now }
    }

    func noteVideoPacket(pts: Int64, isKeyframe: Bool, synthesizedTimestamp: Bool = false) {
        state.withLockUnchecked { s -> Void in
            s.videoPackets += 1
            if isKeyframe { s.videoKeyframes += 1 }
            if synthesizedTimestamp { s.synthesizedVideoPackets += 1 }
            guard pts != Int64.min else { return }
            if s.firstVideoPts == Int64.min { s.firstVideoPts = pts }
            s.lastVideoPts = pts
        }
    }

    func noteAudioPacket() { state.withLockUnchecked { $0.audioPackets += 1 } }

    func noteForeignPacket(streamIndex: Int32) {
        state.withLockUnchecked { s in s.foreignPackets += 1; s.lastForeignStreamIndex = streamIndex }
    }

    func setReading(_ isReading: Bool, at now: Date) {
        state.withLockUnchecked { s -> Void in
            guard isReading != s.reading else { return }
            s.reading = isReading
            if isReading { s.holdRearmedAt = now; s.resetWindowCounters() }
        }
    }

    var hasLatchedExit: Bool { state.withLockUnchecked { $0.exitLatched } }

    func evaluate(now: Date, servingOutageRunway: Bool = false) -> Decision? {
        let tb = videoTimeBaseSeconds
        return state.withLockUnchecked { s -> Decision? in
            guard !s.exitLatched, s.reading, let finalizeAt = s.lastFinalizeAt else { return nil }
            if s.replayChecking {
                let quietFor = now.timeIntervalSince(s.replayLastPacketAt ?? finalizeAt)
                guard quietFor > HLSSegmentProducer.liveSourceStarvationTimeoutSeconds else { return nil }
                s.exitLatched = true
                return .exitForRetune(s.makeWindow(stalledFor: quietFor,
                                                   progress: s.packetsRead - s.packetsReadAtWindowStart,
                                                   readRate: 0, ptsAdvance: -1))
            }
            let stalledFor = now.timeIntervalSince(s.holdRearmedAt ?? finalizeAt)
            let progress = s.packetsRead - s.packetsReadAtWindowStart
            let readRate = stalledFor > 0 ? Double(progress) / stalledFor : 0
            let ptsAdvance = (s.firstVideoPts != Int64.min && s.lastVideoPts != Int64.min && tb > 0)
                ? Double(SourceTimestampBounds.difference(s.lastVideoPts, s.firstVideoPts)) * tb : -1
            switch HLSSegmentProducer.noCutStallAction(
                stalledFor: stalledFor, readRate: readRate, videoPtsAdvanceSeconds: ptsAdvance,
                consecutiveHolds: s.consecutiveHolds, servingOutageRunway: servingOutageRunway,
                hasEverProduced: s.everFinalized) {
            case .keepReading:
                return nil
            case .holdForSlowDelivery:
                s.consecutiveHolds += 1
                let window = s.makeWindow(stalledFor: stalledFor, progress: progress,
                                          readRate: readRate, ptsAdvance: ptsAdvance)
                s.holdRearmedAt = now
                s.resetWindowCounters()
                return window.isWedge ? .holdForSlowDelivery(window) : .holdForOutageRunway(window)
            case .exitForRetune:
                s.exitLatched = true
                return .exitForRetune(s.makeWindow(stalledFor: stalledFor, progress: progress,
                                                   readRate: readRate, ptsAdvance: ptsAdvance))
            }
        }
    }
}

// MARK: - Pump QoS Relaxation Rate Probe (AE#850)

struct PumpRelaxationRateProbe {
    static let minimumWallSeconds = 8.0
    static let requiredRate = 1.0

    private var stretchStart: (wall: Double, content: Double)?
    private var stretchLast: (wall: Double, content: Double) = (0, 0)
    private var closedWall = 0.0
    private var closedContent = 0.0

    mutating func observe(wallSeconds: Double, contentSeconds: Double) -> Double? {
        guard let start = stretchStart else {
            stretchStart = (wallSeconds, contentSeconds)
            stretchLast = (wallSeconds, contentSeconds)
            return nil
        }
        stretchLast = (wallSeconds, contentSeconds)
        let wall = closedWall + (wallSeconds - start.wall)
        guard wall >= Self.minimumWallSeconds else { return nil }
        let rate = (closedContent + max(0, contentSeconds - start.content)) / wall
        if rate < Self.requiredRate { return rate }
        reset()
        stretchStart = (wallSeconds, contentSeconds)
        stretchLast = (wallSeconds, contentSeconds)
        return nil
    }

    mutating func suspend() {
        guard let start = stretchStart else { return }
        closedWall += stretchLast.wall - start.wall
        closedContent += max(0, stretchLast.content - start.content)
        stretchStart = nil
    }

    mutating func reset() {
        stretchStart = nil; closedWall = 0; closedContent = 0
    }
}

// MARK: - Producer March Rate Tracker

struct MarchRateTracker {
    struct Sample: Equatable {
        let index: Int
        let time: Double
        let bytes: Int
        let sourceBytes: Int64?
    }

    enum Source: String { case current, previous, throughput }

    static let minimumIntervals = 3
    static let rateWindow = 8
    static let throughputWindow = 8

    private(set) var run: [Sample] = []
    private(set) var previousRunRate: Double?
    private(set) var recent: [Sample] = []
    private(set) var previousThroughputRate: Double?

    var lastSample: Sample? { recent.last }

    mutating func record(index: Int, time: Double, bytes: Int, sourceBytes: Int64?, parkedBefore: Bool = false) {
        let sample = Sample(index: index, time: time, bytes: bytes, sourceBytes: sourceBytes)
        if let last = run.last, parkedBefore || index != last.index + 1 {
            if let rate = Self.rate(of: run) { previousRunRate = rate }
            run.removeAll(keepingCapacity: true)
        }
        if parkedBefore {
            if let rate = currentThroughputRate() { previousThroughputRate = rate }
            recent.removeAll(keepingCapacity: true)
        }
        run.append(sample)
        if run.count > Self.rateWindow + 1 { run.removeFirst(run.count - Self.rateWindow - 1) }
        recent.append(sample)
        if recent.count > Self.throughputWindow { recent.removeFirst(recent.count - Self.throughputWindow) }
    }

    func estimate(activeAnchor: Int) -> (rate: Double, source: Source)? {
        let runIsActive = (run.last?.index ?? Int.min) >= activeAnchor
        if let rate = Self.rate(of: run) { return (rate, runIsActive ? .current : .previous) }
        if let previousRunRate { return (previousRunRate, .previous) }
        if let rate = throughputRate() { return (rate, .throughput) }
        return nil
    }

    static func rate(of run: [Sample]) -> Double? {
        guard run.count >= minimumIntervals + 1 else { return nil }
        var intervals: [Double] = []
        intervals.reserveCapacity(run.count - 1)
        for i in 1..<run.count { intervals.append(run[i].time - run[i - 1].time) }
        intervals.sort()
        let median = intervals.count % 2 == 1
            ? intervals[intervals.count / 2]
            : (intervals[intervals.count / 2 - 1] + intervals[intervals.count / 2]) / 2
        return median > 0 ? 1 / median : nil
    }

    private func throughputRate() -> Double? { currentThroughputRate() ?? previousThroughputRate }

    private func currentThroughputRate() -> Double? {
        let measured = recent.filter { $0.sourceBytes != nil }
        guard let first = measured.first, let last = measured.last, last.time > first.time,
              let firstBytes = first.sourceBytes, let lastBytes = last.sourceBytes, lastBytes > firstBytes
        else { return nil }
        let bytesPerSecond = Double(lastBytes - firstBytes) / (last.time - first.time)
        let averageSegment = Double(measured.reduce(0) { $0 + $1.bytes }) / Double(measured.count)
        guard averageSegment > 0 else { return nil }
        return bytesPerSecond / averageSegment
    }
}

// MARK: - Slow Serve Signal (#93 round 3)

final class SlowServeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let queue = DispatchQueue(label: "aether.slowserve.timer", qos: .userInitiated)
    private var timer: DispatchSourceTimer?

    init(thresholdSeconds: TimeInterval, onSlow: @escaping @Sendable () -> Void) {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + thresholdSeconds, repeating: .never, leeway: .milliseconds(5))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.completed else { return }
            onSlow()
            self.timer?.cancel()
            self.timer = nil
        }
        timer = source
        source.resume()
    }

    func complete() {
        lock.lock()
        completed = true
        let source = timer
        timer = nil
        lock.unlock()
        source?.cancel()
    }

    deinit { timer?.cancel() }
}
