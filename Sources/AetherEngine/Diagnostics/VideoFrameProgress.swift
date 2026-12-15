import Foundation

/// Tracks audio/item-clock progress against missing video presentation and triggers bounded repairs.
struct VideoPresentationProgress {
    enum Action: String { case nudge, reload }
    private var suspectClock: Double?, suspectAt: Double?, healthyAt: Double?, lastClock: Double?, lastObservation: Double?
    private(set) var attempts = 0

    mutating func observe(clock: Double, now: Double, eligible: Bool, missingVideo: Bool,
                          frameDuration: Double?, hasHealthyVideo: Bool = true) -> Action? {
        defer { lastClock = clock; lastObservation = now }
        guard eligible, clock.isFinite, now.isFinite else { suspectClock = nil; suspectAt = nil; healthyAt = nil; return nil }
        if let lastClock, let lastObservation, clock < lastClock || clock - lastClock > 1 || now - lastObservation > 1 {
            suspectClock = nil; suspectAt = nil; healthyAt = nil
        }
        guard missingVideo else {
            suspectClock = nil; suspectAt = nil
            guard hasHealthyVideo else { healthyAt = nil; return nil }
            if healthyAt == nil { healthyAt = now }
            if now - (healthyAt ?? now) >= 5 { attempts = 0 }
            return nil
        }
        healthyAt = nil
        if suspectAt == nil { suspectAt = now; suspectClock = clock }
        let threshold = Swift.max(3, 6 * (frameDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0))
        guard attempts < 2, now - (suspectAt ?? now) >= threshold, clock - (suspectClock ?? clock) >= threshold * 0.8 else { return nil }
        attempts += 1; suspectAt = nil; suspectClock = nil
        return attempts == 1 ? .nudge : .reload
    }
}

/// Decoded-output progress tracker distinguishing real decoder stalls from short gaps or seeks.
struct VideoFrameProgress {
    enum Event: Equatable { case began(age: Double, clockAdvance: Double), ended(age: Double) }
    private(set) var samples = 0
    private(set) var frameTime: Double?
    private var changedAt: Double?, clockAtChange: Double?, lastClock: Double?, gapReported = false
    private(set) var recoveryPending = false

    mutating func beginRecovery() { recoveryPending = samples >= 3 || recoveryPending }
    mutating func reset(preservingRecovery: Bool = false) { let p = preservingRecovery && recoveryPending; self = Self(); recoveryPending = p }
    func age(at now: Double) -> Double? { changedAt.map { Swift.max(0, now - $0) } }
    private static func threshold(_ frameDuration: Double?) -> Double { Swift.max(0.35, 3 * (frameDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0)) }

    func isStalled(at now: Double, lastSampleAt: Double?, frameDuration: Double?) -> Bool {
        guard samples >= 3 || recoveryPending, let lastSampleAt, now >= lastSampleAt, now - lastSampleAt <= 0.25,
              let changedAt, let clockAtChange, let lastClock else { return false }
        let t = Self.threshold(frameDuration)
        return now - changedAt >= t && lastClock - clockAtChange >= t * 0.8
    }

    mutating func observe(frame: Double?, clock: Double, now: Double, eligible: Bool, frameDuration: Double?) -> Event? {
        guard eligible, clock.isFinite, now.isFinite else { reset(); return nil }
        if let lastClock, clock < lastClock || clock - lastClock > 1 { reset() }
        lastClock = clock
        if let frame, frame.isFinite, frame != frameTime {
            let age = changedAt.map { Swift.max(0, now - $0) }, recovered = gapReported
            recoveryPending = false; samples += 1; frameTime = frame; changedAt = now; clockAtChange = clock; gapReported = false
            return recovered ? .ended(age: age ?? 0) : nil
        }
        if recoveryPending, changedAt == nil { changedAt = now; clockAtChange = clock }
        guard samples >= 3 || recoveryPending, let changedAt, let clockAtChange else { return nil }
        let age = Swift.max(0, now - changedAt), advance = clock - clockAtChange, t = Self.threshold(frameDuration)
        guard !gapReported, age >= t, advance >= t * 0.8 else { return nil }
        gapReported = true
        return .began(age: age, clockAdvance: advance)
    }
}

/// Compressed packet cadence after replay admission.
struct VideoPacketProgress {
    struct Gap { let previous: Double; let seconds: Double; let cadence: Double }
    private var last: Double?, intervals: [Double] = []
    var cadence: Double? { let s = intervals.sorted(); return s.isEmpty ? nil : s[s.count / 2] }

    mutating func observe(_ seconds: Double) -> Gap? {
        guard seconds.isFinite else { return nil }
        defer { last = seconds }
        guard let previous = last else { return nil }
        let delta = seconds - previous
        guard delta > 0 else { if delta < 0 { intervals.removeAll(keepingCapacity: true) }; return nil }
        if intervals.count >= 4, let cadence, delta > Swift.max(0.25, 5 * cadence) {
            return Gap(previous: previous, seconds: delta, cadence: cadence)
        }
        intervals.append(delta)
        if intervals.count > 8 { intervals.removeFirst() }
        return nil
    }
}
