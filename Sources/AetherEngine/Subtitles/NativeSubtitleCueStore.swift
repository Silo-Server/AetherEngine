import CoreGraphics
import Foundation
import os

extension Array {
    func sortedByStart(_ start: (Element) -> Double) -> [Element] {
        enumerated().sorted { (start($0.element), $0.offset) < (start($1.element), $1.offset) }.map(\.element)
    }
}

/// Native mov_text/WebVTT subtitle track exposed to hosts after load (#55).
public struct NativeSubtitleTrack: Sendable, Equatable {
    public let ordinal: Int
    public let language: String?
    public let displayName: String

    public static func sameLanguageRank(of ordinal: Int, in tracks: [NativeSubtitleTrack]) -> Int {
        guard ordinal < tracks.count, let lang = tracks[ordinal].language else { return 0 }
        return tracks[0..<ordinal].filter { $0.language == lang }.count
    }
}

/// Owns text `SubtitleCue`s backing one native WebVTT rendition (#55), sorted by start with prefix-max
/// ends and value-type dedupe keys so `.vtt` window queries run in O(log N + K).
final class NativeSubtitleCueStore: @unchecked Sendable {
    enum ExternalFill: Equatable, Sendable { case none, pending, failed }
    enum WholeProgramServe: Equatable, Sendable { case complete, retryLater, failedFill, waitForReader }

    private struct TextKey: Hashable, Sendable {
        let startMs: Int, endMs: Int, text: String
        init(start: Double, end: Double, text: String) {
            startMs = Int((SourceTimestampBounds.clampedSeconds(start) * 1000).rounded())
            endMs = Int((SourceTimestampBounds.clampedSeconds(end) * 1000).rounded())
            self.text = text
        }
    }

    private struct CueKey: Hashable, Sendable {
        let text: TextKey, hasPlacement: Bool, alignment: Int?, hasPosition: Bool, xBits: UInt64, yBits: UInt64
        init(textKey: TextKey, placement: SubtitleTextPlacement?) {
            text = textKey; hasPlacement = placement != nil; alignment = placement?.alignment
            if let p = placement?.position {
                hasPosition = true; xBits = (Double(p.x) + 0.0).bitPattern; yBits = (Double(p.y) + 0.0).bitPattern
            } else { hasPosition = false; xBits = 0; yBits = 0 }
        }
    }

    private struct Entry: Sendable { let cue: SubtitleCue, text: String, textKey: TextKey }

    private struct State: Sendable {
        var entries: [Entry] = [], prefixMaxEnd: [Double] = [], seenKeys: Set<CueKey> = []
        var shiftSeconds: Double = 0, externalTimelineOffsetSeconds: Double = 0, maxCueEndSeconds: Double = 0
        var finished = false, endedEarly = false, notedWithoutFill = false, silent = false
        var refusedWhilePending = false, headerEventsClaimed = false, runningFills = 0
        var externalFill: ExternalFill = .none, requestWhilePendingHandler: (@Sendable () -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    let fillsOnDemand: Bool
    init(fillsOnDemand: Bool = false) { self.fillsOnDemand = fillsOnDemand }

    func fillStarted() { lock.withLock { $0.runningFills += 1 } }
    func fillEnded() { lock.withLock { $0.runningFills = max(0, $0.runningFills - 1) } }
    var waitsForFill: Bool { lock.withLock { !fillsOnDemand || $0.runningFills > 0 } }
    var servesEmptyByDesign: Bool { lock.withLock { $0.silent || (fillsOnDemand && $0.runningFills == 0) } }
    func noteServedWithoutFill() -> Bool { lock.withLock { if $0.notedWithoutFill { return false }; $0.notedWithoutFill = true; return true } }
    func setShiftSeconds(_ s: Double) { lock.withLock { $0.shiftSeconds = s } }
    func setExternalTimelineOffsetSeconds(_ seconds: Double) { lock.withLock { $0.externalTimelineOffsetSeconds = seconds } }
    func markFinished(endedEarly: Bool = false) { lock.withLock { $0.finished = true; $0.externalFill = .none; $0.endedEarly = endedEarly } }
    var isFinished: Bool { lock.withLock { $0.finished } }
    var didEndEarly: Bool { lock.withLock { $0.endedEarly } }
    var servesSilently: Bool { get { lock.withLock { $0.silent } } set { lock.withLock { $0.silent = newValue } } }
    func markExternalFillPending() { lock.withLock { if !$0.finished { $0.externalFill = .pending } } }
    func markExternalFillFailed() { lock.withLock { if !$0.finished { $0.externalFill = .failed } } }
    var externalFillState: ExternalFill { lock.withLock { $0.externalFill } }
    var onRequestWhilePending: (@Sendable () -> Void)? {
        get { lock.withLock { $0.requestWhilePendingHandler } }
        set { lock.withLock { $0.requestWhilePendingHandler = newValue } }
    }
    func noteRefusedWhilePending() {
        lock.withLock { s -> (@Sendable () -> Void)? in s.refusedWhilePending = true; return s.requestWhilePendingHandler }?()
    }
    func noteServed() { lock.withLock { $0.refusedWhilePending = false } }
    var wasRefusedWhilePending: Bool { lock.withLock { $0.refusedWhilePending } }

    var wholeProgramServe: WholeProgramServe {
        lock.withLock { s in
            if s.finished { return .complete }
            switch s.externalFill { case .pending: return .retryLater; case .failed: return .failedFill; case .none: return .waitForReader }
        }
    }

    func replaceCues(_ newCues: [SubtitleCue]) {
        lock.withLock { s in
            s.entries.removeAll(keepingCapacity: true); s.prefixMaxEnd.removeAll(keepingCapacity: true)
            s.seenKeys.removeAll(keepingCapacity: true); s.maxCueEndSeconds = 0
            Self.appendLocked(newCues, into: &s)
        }
    }

    func appendCues(_ extra: [SubtitleCue]) { lock.withLock { Self.appendLocked(extra, into: &$0) } }

    private static func appendLocked(_ extra: [SubtitleCue], into s: inout State) {
        for c in extra {
            guard let t = c.text else { continue }
            let textKey = TextKey(start: c.startTime, end: c.endTime, text: t)
            guard s.seenKeys.insert(CueKey(textKey: textKey, placement: c.placement)).inserted else { continue }
            let entry = Entry(cue: c, text: t, textKey: textKey)
            if s.entries.isEmpty || c.startTime >= s.entries[s.entries.count - 1].cue.startTime {
                s.entries.append(entry)
                s.prefixMaxEnd.append(max(s.prefixMaxEnd.last ?? -.infinity, c.endTime))
            } else {
                let idx = upperBoundStart(s.entries, c.startTime)
                s.entries.insert(entry, at: idx)
                let runningMax = max(idx > 0 ? s.prefixMaxEnd[idx - 1] : -.infinity, c.endTime)
                s.prefixMaxEnd.insert(runningMax, at: idx)
                var k = idx + 1
                while k < s.prefixMaxEnd.count, runningMax > s.prefixMaxEnd[k] { s.prefixMaxEnd[k] = runningMax; k += 1 }
            }
            if c.endTime > s.maxCueEndSeconds { s.maxCueEndSeconds = c.endTime }
        }
    }

    private static func lowerBoundStart(_ entries: [Entry], _ target: Double) -> Int {
        var lo = 0, hi = entries.count
        while lo < hi { let m = lo + (hi - lo) / 2; if entries[m].cue.startTime < target { lo = m + 1 } else { hi = m } }
        return lo
    }

    private static func upperBoundStart(_ entries: [Entry], _ target: Double) -> Int {
        var lo = 0, hi = entries.count
        while lo < hi { let m = lo + (hi - lo) / 2; if entries[m].cue.startTime <= target { lo = m + 1 } else { hi = m } }
        return lo
    }

    private static func lowerBoundPrefixMax(_ prefixMax: [Double], upTo hi: Int, _ threshold: Double) -> Int {
        var lo = 0, high = hi
        while lo < high { let m = lo + (high - lo) / 2; if prefixMax[m] <= threshold { lo = m + 1 } else { high = m } }
        return lo
    }

    func claimHeaderEventFill() -> Bool { lock.withLock { if $0.headerEventsClaimed { return false }; $0.headerEventsClaimed = true; return true } }

    func clear() {
        lock.withLock { s in
            s.entries.removeAll(keepingCapacity: false); s.prefixMaxEnd.removeAll(keepingCapacity: false)
            s.seenKeys.removeAll(keepingCapacity: false)
            s.headerEventsClaimed = false; s.maxCueEndSeconds = 0; s.finished = false; s.endedEarly = false
        }
    }

    var cueCount: Int { lock.withLock { $0.entries.count } }
    func snapshotCues() -> [SubtitleCue] { lock.withLock { $0.entries.map(\.cue) } }

    func cuesInWindow(start: Double, end: Double) -> [(start: Double, end: Double, text: String)] {
        lock.withLock { s in
            guard !s.entries.isEmpty else { return [] }
            let shift = s.shiftSeconds + s.externalTimelineOffsetSeconds, srcEnd = end + shift, srcStart = start + shift
            let hi = (end.isFinite && srcEnd.isFinite) ? Self.lowerBoundStart(s.entries, srcEnd + max(1e-6, abs(srcEnd) * 1e-12)) : s.entries.count
            guard hi > 0 else { return [] }
            let lo = srcStart.isFinite ? Self.lowerBoundPrefixMax(s.prefixMaxEnd, upTo: hi, srcStart - max(1e-6, abs(srcStart) * 1e-12)) : 0
            guard lo < hi else { return [] }
            var out: [(start: Double, end: Double, text: String)] = [], served = Set<TextKey>()
            for i in lo..<hi {
                let entry = s.entries[i], sTime = entry.cue.startTime - shift, eTime = entry.cue.endTime - shift
                if eTime > start && sTime < end, served.insert(entry.textKey).inserted {
                    out.append((max(0, sTime), max(0, eTime), entry.text))
                }
            }
            return out
        }
    }

    func allCues() -> [(start: Double, end: Double, text: String)] { cuesInWindow(start: 0, end: .greatestFiniteMagnitude) }
    func readMaxCueEnd() -> Double { lock.withLock { $0.entries.isEmpty ? 0 : $0.maxCueEndSeconds - $0.shiftSeconds - $0.externalTimelineOffsetSeconds } }
}
