import Foundation

/// Joins separate-layer Dolby Vision Profile 7 base & enhancement access units in decode order,
/// anchored at a common IRAP with PTS-verified repair and IRAP resynchronisation. Times are in
/// microseconds (`Int64.min` when unknown).
struct DolbyVisionLayerJoin<Unit> {
    struct Entry { var unit: Unit; var pts: Int64; var isIRAP: Bool }

    enum Step {
        case pair(base: Unit, enhancement: Unit?)
        case discard(Unit)
    }

    static var queueTimeLimitMicros: Int64 { 2_000_000 }
    static var searchTimeLimitMicros: Int64 { 4_000_000 }
    static var queueLimit: Int { 240 }
    static var searchLimit: Int { 480 }
    static var timeToleranceMicros: Int64 { 2_000 }
    static var agreeingRunForRepair: Int { 16 }
    static var repairLookahead: Int { 6 }

    private var base: [Entry] = []
    private var enhancement: [Entry] = []
    private(set) var isLocked = false
    private var agreeingRun = 0, ordinalSkewed = false, irapShared = false
    private var lastEnhancementIRAP = Int64.min
    private(set) var unpairedBase = 0, droppedEnhancement = 0, resyncs = 0, locks = 0
    private var dropQueue: [Unit] = []

    var heldBase: Int { base.count }
    var heldEnhancement: Int { enhancement.count }

    mutating func addBase(_ entry: Entry) { base.append(entry) }

    mutating func addEnhancement(_ entry: Entry) {
        enhancement.append(entry)
        if enhancement.count > Self.searchLimit + Self.queueLimit
            || Self.span(of: enhancement) > Self.searchTimeLimitMicros + Self.queueTimeLimitMicros {
            droppedEnhancement += 1
            dropQueue.append(takeEnhancement())
        }
    }

    private mutating func takeEnhancement() -> Unit {
        let entry = enhancement.removeFirst()
        if entry.isIRAP { lastEnhancementIRAP = entry.pts }
        return entry.unit
    }

    mutating func takeRetired() -> [Unit] { defer { dropQueue = [] }; return dropQueue }

    mutating func next(atEnd: Bool = false) -> Step? {
        if !isLocked, let step = searching(atEnd: atEnd) { return step }
        return isLocked ? locked(atEnd: atEnd) : nil
    }

    mutating func reset() -> [Unit] {
        defer {
            base = []; enhancement = []; dropQueue = []
            isLocked = false; agreeingRun = 0; ordinalSkewed = false; irapShared = false
            lastEnhancementIRAP = Int64.min
        }
        return base.map(\.unit) + enhancement.map(\.unit) + dropQueue
    }

    private static func span(of queue: [Entry]) -> Int64 {
        guard let first = queue.first?.pts, let last = queue.last?.pts,
              first != Int64.min, last != Int64.min else { return 0 }
        let (d, overflow) = last.subtractingReportingOverflow(first)
        return overflow ? 0 : max(0, d)
    }

    private func baseWaitedTooLong(limitMicros: Int64, limitCount: Int) -> Bool {
        base.count > limitCount || Self.span(of: base) > limitMicros
    }

    private static func sameTime(_ a: Int64, _ b: Int64) -> Bool {
        difference(a, b).map { $0.magnitude <= UInt64(timeToleranceMicros) } ?? false
    }

    private static func difference(_ a: Int64, _ b: Int64) -> Int64? {
        guard a != Int64.min, b != Int64.min else { return nil }
        let (d, overflow) = a.subtractingReportingOverflow(b)
        return overflow ? nil : d
    }

    private func firstCommonIRAP() -> (base: Int, enhancement: Int)? {
        for (bi, b) in base.enumerated() where b.isIRAP {
            if let ei = enhancement.firstIndex(where: { $0.isIRAP && Self.sameTime($0.pts, b.pts) }) { return (bi, ei) }
        }
        return nil
    }

    private mutating func searching(atEnd: Bool) -> Step? {
        if let (bi, ei) = firstCommonIRAP() {
            if bi > 0 { return .discard(base.removeFirst().unit) }
            if ei > 0 { droppedEnhancement += 1; return .discard(takeEnhancement()) }
            isLocked = true; agreeingRun = 0; irapShared = true; locks += 1
            return nil
        }
        if baseWaitedTooLong(limitMicros: Self.searchTimeLimitMicros, limitCount: Self.searchLimit) || (atEnd && !base.isEmpty) {
            unpairedBase += 1; return .pair(base: base.removeFirst().unit, enhancement: nil)
        }
        if atEnd, !enhancement.isEmpty { droppedEnhancement += 1; return .discard(takeEnhancement()) }
        return nil
    }

    private mutating func locked(atEnd: Bool) -> Step? {
        guard let b = base.first else {
            if atEnd, !enhancement.isEmpty { droppedEnhancement += 1; return .discard(takeEnhancement()) }
            return nil
        }
        guard let e = enhancement.first else {
            if atEnd || baseWaitedTooLong(limitMicros: Self.queueTimeLimitMicros, limitCount: Self.queueLimit) {
                unpairedBase += 1; if !atEnd { ordinalSkewed = true }
                return .pair(base: base.removeFirst().unit, enhancement: nil)
            }
            return nil
        }
        if b.isIRAP, !(e.isIRAP && Self.sameTime(e.pts, b.pts)),
           let ei = enhancement.firstIndex(where: { $0.isIRAP && Self.sameTime($0.pts, b.pts) }), ei > 0 {
            resyncs += 1; droppedEnhancement += 1; return .discard(takeEnhancement())
        }
        if b.isIRAP, irapShared, !(e.isIRAP && Self.sameTime(e.pts, b.pts)), !ordinalSkewed {
            let paired = Self.sameTime(lastEnhancementIRAP, b.pts)
            let behind = !e.isIRAP || (Self.difference(e.pts, b.pts).map { $0 < -Self.timeToleranceMicros } ?? false)
            if paired {
                agreeingRun = max(agreeingRun, Self.agreeingRunForRepair)
            } else if behind {
                if !atEnd, enhancement.count <= Self.repairLookahead,
                   !baseWaitedTooLong(limitMicros: Self.queueTimeLimitMicros, limitCount: Self.queueLimit) { return nil }
                agreeingRun = max(agreeingRun, Self.agreeingRunForRepair)
            }
        }
        if let delta = Self.difference(e.pts, b.pts), agreeingRun >= Self.agreeingRunForRepair || ordinalSkewed,
           delta.magnitude > UInt64(Self.timeToleranceMicros) {
            if let k = enhancement.firstIndex(where: { Self.sameTime($0.pts, b.pts) }), k > 0 {
                droppedEnhancement += 1; return .discard(takeEnhancement())
            }
            if let k = base.firstIndex(where: { Self.sameTime($0.pts, e.pts) }), k > 0 {
                unpairedBase += 1; return .pair(base: base.removeFirst().unit, enhancement: nil)
            }
            if !atEnd, base.count <= Self.repairLookahead, enhancement.count <= Self.repairLookahead { return nil }
            if ordinalSkewed || base.map(\.pts).filter({ $0 != Int64.min }).min().map({ e.pts < $0 - Self.timeToleranceMicros }) == true {
                droppedEnhancement += 1; return .discard(takeEnhancement())
            }
            unpairedBase += 1; return .pair(base: base.removeFirst().unit, enhancement: nil)
        }
        if b.isIRAP { irapShared = e.isIRAP && Self.sameTime(e.pts, b.pts) }
        if Self.sameTime(e.pts, b.pts) {
            agreeingRun += 1; if ordinalSkewed, agreeingRun >= 4 { ordinalSkewed = false }
        } else {
            agreeingRun = 0
        }
        return .pair(base: base.removeFirst().unit, enhancement: takeEnhancement())
    }
}
