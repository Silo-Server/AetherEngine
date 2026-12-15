import CoreGraphics
import Foundation
import os

/// One-shot Sendable gate resuming a `CheckedContinuation<Void, Never>` at most once.
final class SubtitleWakeupGate: @unchecked Sendable {
    private struct State: Sendable { var continuation: CheckedContinuation<Void, Never>?; var fired = false }
    private static let parkedGates = OSAllocatedUnfairLock<[ObjectIdentifier: SubtitleWakeupGate]>(initialState: [:])
    private let state = OSAllocatedUnfairLock(initialState: State())

    func wait() async { await withCheckedContinuation { arm($0) } }
    func arm(_ continuation: CheckedContinuation<Void, Never>) {
        if state.withLock({ s -> Bool in if s.fired { return true }; s.continuation = continuation; return false }) { continuation.resume() }
    }
    func fire() {
        state.withLock { s -> CheckedContinuation<Void, Never>? in
            guard !s.fired else { return nil }
            s.fired = true; let c = s.continuation; s.continuation = nil; return c
        }?.resume()
    }

    static func registerParked(_ gate: SubtitleWakeupGate, for id: ObjectIdentifier) { parkedGates.withLock { $0[id] = gate } }
    static func clearParked(_ gate: SubtitleWakeupGate, for id: ObjectIdentifier) {
        parkedGates.withLock { if $0[id] === gate { $0.removeValue(forKey: id) } }
    }
    static func fireParked(for id: ObjectIdentifier) { parkedGates.withLock { $0.removeValue(forKey: id) }?.fire() }
}

/// Playhead-paced decode cursor for one overlay channel (#112 rework).
struct SubtitleDrainCursor: Sendable {
    var lastDecodedPts: Double, lastDecodedSequence: UInt64 = 0, lastPlayhead: Double
    var coverageStart: Double? = nil, retained: SubtitleResolutionStatement.Retention? = nil
    var harvestGap: SubtitleOverlayDrainer.HarvestGapHold? = nil
    var lastAlignedAppendCounter: UInt64 = 0, lastAlignedHorizon: Double = -.infinity
    var lastPrunedPlayhead: Double = -.infinity, lastPrunedFloor: Double = -.infinity, lastPrunedAhead: Double = -.infinity
}

enum SubtitleDrainPlan: Equatable, Sendable {
    case decode(from: Double, through: Double), resetAndDecode(from: Double, through: Double), idle
}

enum SubtitleDrainStopReason: String, Sendable {
    case sidecarSelected, secondarySidecarSelected, externalStoreBackfill, closedCaptionsSelected
    case injectedRenditionSelected, liveRenditionSelected, sidecarReleased, subtitlesCleared
    case sessionStopped, prefetchRebuild, noAdvanceReach
}

enum SubtitleOverlayDrainer {
    static let minimumScanWindowSeconds: Double = 1.0
    struct HarvestGapHold: Equatable, Sendable { var at: Double; var sequence: UInt64 }

    static func drainPlan(cursor: SubtitleDrainCursor?, playhead: Double, lead: Double, backscan: Double,
                          jumpThreshold: Double, elapsedSinceLastPlan: Double = 0) -> SubtitleDrainPlan {
        let through = playhead + lead
        guard let cursor else { return .resetAndDecode(from: playhead - backscan, through: through) }
        let delta = playhead - cursor.lastPlayhead
        let allowance = delta > 0 ? jumpThreshold + max(0, elapsedSinceLastPlan) : jumpThreshold
        if abs(delta) > allowance { return .resetAndDecode(from: playhead - backscan, through: through) }
        return through - cursor.lastDecodedPts >= minimumScanWindowSeconds ? .decode(from: cursor.lastDecodedPts.nextUp, through: through) : .idle
    }

    static func batchEnd(count: Int, cap: Int, ptsAt: (Int) -> Double) -> Int {
        guard cap > 0, count > cap else { return count }
        let boundary = ptsAt(cap - 1); var end = cap
        while end < count, ptsAt(end) == boundary { end += 1 }
        return end
    }

    static func tickCap(count: Int, cap: Int, urgentThrough: Double, catchUpCap: Int,
                        catchesUp: Bool = true, ptsAt: (Int) -> Double) -> Int {
        guard cap > 0, catchesUp else { return cap }
        var lo = 0, hi = count
        while lo < hi { let m = (lo + hi) / 2; if ptsAt(m) <= urgentThrough { lo = m + 1 } else { hi = m } }
        return max(cap, min(catchUpCap, lo))
    }

    static func needsCatchUp(capped: Bool, lastDecodedPts: Double, playhead: Double, horizon: Double) -> Bool {
        capped && lastDecodedPts < playhead + horizon
    }

    static func harvestGapCut(count: Int, ptsAt: (Int) -> Double, sequenceAt: (Int) -> UInt64,
                              resumeFrom: (pts: Double, sequence: UInt64)?, notBefore: Double,
                              isRead: ((Double, Double) -> Bool)? = nil,
                              provesRead: ((Double, Double) -> Bool)? = nil) -> (index: Int, at: Double, sequence: UInt64)? {
        guard count > 0 else { return nil }
        var previous = resumeFrom
        for index in 0..<count {
            if let previous, previous.sequence > 0, ptsAt(index) > notBefore {
                let read = isRead?(previous.pts, ptsAt(index)), descends = sequenceAt(index) < previous.sequence
                if read == false || (descends && !(provesRead?(previous.pts, ptsAt(index)) ?? read ?? false)) {
                    return (index, previous.pts, previous.sequence)
                }
            }
            previous = (ptsAt(index), sequenceAt(index))
        }
        return nil
    }

    static func harvestGapStep(count: Int, ptsAt: (Int) -> Double, sequenceAt: (Int) -> UInt64,
                               held: HarvestGapHold?, resumeFrom: (pts: Double, sequence: UInt64)?,
                               resetFrom: Double?, releaseAt: Double, isRead: ((Double, Double) -> Bool)?,
                               provesRead: ((Double, Double) -> Bool)? = nil) -> (decodeEnd: Int, hold: HarvestGapHold?) {
        let isReset = resetFrom != nil
        if let held, !isReset, count > 0, ptsAt(0) > releaseAt,
           !harvestGapHoldResumes(firstSequence: sequenceAt(0), heldSequence: held.sequence,
                                  firstPts: ptsAt(0), heldAt: held.at, isRead: isRead) { return (0, held) }
        if let resetFrom, let isRead, count > 0, ptsAt(0) > releaseAt {
            let from = max(0, resetFrom)
            if !isRead(from, ptsAt(0)) { return (0, HarvestGapHold(at: from, sequence: 0)) }
        }
        if let cut = harvestGapCut(count: count, ptsAt: ptsAt, sequenceAt: sequenceAt,
                                   resumeFrom: isReset ? nil : resumeFrom, notBefore: releaseAt,
                                   isRead: isRead, provesRead: provesRead) {
            return (cut.index, HarvestGapHold(at: cut.at, sequence: cut.sequence))
        }
        return (count, nil)
    }

    static func harvestGapHoldResumes(firstSequence: UInt64?, heldSequence: UInt64, firstPts: Double? = nil,
                                      heldAt: Double = 0, isRead: ((Double, Double) -> Bool)? = nil) -> Bool {
        if let isRead, let firstPts { return isRead(heldAt, firstPts) }
        return firstSequence.map { $0 > heldSequence } ?? false
    }

    static func shouldFinalizeReconstruction(reconstructing: Bool, hasCandidate: Bool) -> Bool { reconstructing && hasCandidate }
}

/// Holdback and seek-reconstruction gate for PGS cues arriving behind the playhead (#100, #112, #143, #146, #416).
struct PGSStaleArrivalGate {
    let staleEpsilonSeconds: Double
    private(set) var heldCues: [SubtitleCue] = []
    var reconstructing: Bool = false
    private(set) var reconstructionCandidates: [SubtitleCue] = []

    init(staleEpsilonSeconds: Double = 5.0) { self.staleEpsilonSeconds = staleEpsilonSeconds }
    var hasHeld: Bool { !heldCues.isEmpty || !reconstructionCandidates.isEmpty }
    var hasReconstructionCandidate: Bool { !reconstructionCandidates.isEmpty }

    mutating func resolveHeld(trimAt: Double, playhead: Double) -> [SubtitleCue] {
        reconstructionCandidates = reconstructionCandidates.map { c in (c.startTime < trimAt && c.endTime > trimAt) ? c.with(endTime: trimAt) : c }
        guard !heldCues.isEmpty else { return [] }
        let resolved = heldCues.map { $0.with(endTime: min($0.endTime, trimAt)) }
        heldCues = []
        return resolved.filter { $0.startTime <= playhead && playhead < $0.endTime }
    }

    mutating func admit(cues: [SubtitleCue], isPGS: Bool, isSelfContained: Bool = false,
                        playhead: Double, groundIsRead: Bool = true) -> [SubtitleCue] {
        guard isPGS, !cues.isEmpty else { return cues }
        if reconstructing { return admitDuringReconstruction(cues: cues, playhead: playhead, groundIsRead: groundIsRead) }
        guard cues.allSatisfy({ $0.startTime < playhead - staleEpsilonSeconds }) else { return cues }
        guard groundIsRead else { return [] }
        heldCues = cues; return []
    }

    private mutating func admitDuringReconstruction(cues: [SubtitleCue], playhead: Double, groundIsRead: Bool) -> [SubtitleCue] {
        let behind = groundIsRead ? cues.filter { $0.startTime <= playhead } : []
        if let newestStart = behind.map(\.startTime).max(),
           reconstructionCandidates.first.map({ newestStart >= $0.startTime }) ?? true {
            reconstructionCandidates = behind.filter { $0.startTime == newestStart }
        }
        guard cues.contains(where: { $0.startTime >= playhead }) else { return [] }
        reconstructing = false
        var out = cues.filter { $0.startTime > playhead }
        let active = reconstructionCandidates; reconstructionCandidates = []
        let successorStart = out.map(\.startTime).min()
        for line in active where line.startTime <= playhead && playhead < line.endTime {
            out.append(line.with(endTime: min(line.endTime, successorStart ?? line.endTime)))
        }
        return out
    }

    mutating func finalizeReconstruction(playhead: Double) -> [SubtitleCue] {
        guard reconstructing else { return [] }
        reconstructing = false
        let active = reconstructionCandidates.filter { $0.startTime <= playhead && playhead < $0.endTime }
        reconstructionCandidates = []; return active
    }

    mutating func reset() { heldCues = []; reconstructionCandidates = []; reconstructing = false }
}

/// Merges a batch of text cues into a retained start-sorted cue array in one linear pass.
struct SubtitleCueInsertBatch {
    private struct Key: Hashable {
        let start: Double, text: String, alignment: Int?, x: CGFloat?, y: CGFloat?, hasPlacement: Bool
    }
    private var accepted: [SubtitleCue] = [], acceptedTexts: Set<Key> = []
    var isEmpty: Bool { accepted.isEmpty }

    static func accepts(_ event: EmbeddedSubtitleDecoder.SubtitleEvent) -> Bool {
        !event.isPGS && event.pgsTrimAt == nil && event.textTrimAt == nil && event.cues.allSatisfy { $0.text != nil }
    }

    mutating func add(_ cue: SubtitleCue, existing cues: [SubtitleCue], nextID: inout Int) -> Bool {
        guard let text = cue.text else { preconditionFailure("SubtitleCueInsertBatch takes text cues only") }
        let key = Key(start: cue.startTime, text: text, alignment: cue.placement?.alignment,
                      x: cue.placement?.position?.x, y: cue.placement?.position?.y, hasPlacement: cue.placement != nil)
        guard !acceptedTexts.contains(key) else { return false }
        var index = AetherEngine.lowerBoundByStartTime(cue.startTime, in: cues)
        while index < cues.count, cues[index].startTime == cue.startTime {
            if cues[index].text == text, cues[index].placement == cue.placement { return false }
            index += 1
        }
        acceptedTexts.insert(key); accepted.append(cue.with(id: nextID)); nextID += 1; return true
    }

    @discardableResult
    mutating func merge(into cues: inout [SubtitleCue]) -> Bool {
        guard !accepted.isEmpty else { return false }
        let incoming = accepted.sortedByStart(\.startTime)
        var merged: [SubtitleCue] = [], existing = 0, next = 0
        merged.reserveCapacity(cues.count + incoming.count)
        while existing < cues.count || next < incoming.count {
            if next < incoming.count, existing == cues.count || incoming[next].startTime < cues[existing].startTime {
                merged.append(incoming[next]); next += 1
            } else { merged.append(cues[existing]); existing += 1 }
        }
        cues = merged; accepted = []; acceptedTexts = []; return true
    }
}
