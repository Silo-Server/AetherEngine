import Foundation

/// Text cues from one drain batch, inserted into a retained cue array in one merge rather than one
/// `Array.insert` each.
///
/// A catch-up batch can carry thousands of cues (`AetherEngine.subtitleDrainMaxCatchUpPacketsPerTick`).
/// After a seek back, every one of them lands in front of the cues retained from later in the film,
/// so inserting them one at a time moves that whole tail once per cue. The merge moves it once.
///
/// The result is identical to calling `AetherEngine.insertCueSorted` for each cue in decode order:
/// the same dedupe (a cue whose start, placement and text match a retained cue, or one this batch
/// already took, is a re-decode), the same ids stamped in the same order, and the same placement,
/// each cue after those already sharing its start, in source order. Bitmap cues and events that trim keep
/// the per-cue path.
struct SubtitleCueInsertBatch {
    private var accepted: [SubtitleCue] = []
    private struct Key: Hashable {
        let start: Double
        let text: String
        let alignment: Int?
        let x: CGFloat?
        let y: CGFloat?
        let hasPlacement: Bool
    }

    private var acceptedTexts: Set<Key> = []

    var isEmpty: Bool { accepted.isEmpty }

    /// Whether every cue of `event` can go through the batch: text only, and nothing that closes
    /// cues already in the array, whose order relative to the inserts would then matter.
    static func accepts(_ event: EmbeddedSubtitleDecoder.SubtitleEvent) -> Bool {
        !event.isPGS && event.pgsTrimAt == nil && event.textTrimAt == nil
            && event.cues.allSatisfy { $0.text != nil }
    }

    /// Takes `cue` unless it re-decodes a cue in `cues` or one this batch already took. Returns
    /// whether it was taken; a taken cue consumes the next id, as `insertCueSorted` would.
    mutating func add(_ cue: SubtitleCue, existing cues: [SubtitleCue], nextID: inout Int) -> Bool {
        guard let text = cue.text else {
            preconditionFailure("SubtitleCueInsertBatch takes text cues only; see accepts(_:)")
        }
        let key = Key(start: cue.startTime, text: text, alignment: cue.placement?.alignment,
                      x: cue.placement?.position?.x, y: cue.placement?.position?.y,
                      hasPlacement: cue.placement != nil)
        guard !acceptedTexts.contains(key) else { return false }
        var index = AetherEngine.lowerBoundByStartTime(cue.startTime, in: cues)
        while index < cues.count, cues[index].startTime == cue.startTime {
            if cues[index].text == text, cues[index].placement == cue.placement { return false }
            index += 1
        }
        acceptedTexts.insert(key)
        accepted.append(cue.with(id: nextID))
        nextID += 1
        return true
    }

    /// Merges the taken cues into `cues` and empties the batch. Returns whether `cues` changed.
    @discardableResult
    mutating func merge(into cues: inout [SubtitleCue]) -> Bool {
        guard !accepted.isEmpty else { return false }
        let incoming = accepted.sortedByStart(\.startTime)
        var merged: [SubtitleCue] = []
        merged.reserveCapacity(cues.count + incoming.count)
        var existing = 0, next = 0
        while existing < cues.count || next < incoming.count {
            if next < incoming.count,
               existing == cues.count || incoming[next].startTime < cues[existing].startTime {
                merged.append(incoming[next])
                next += 1
            } else {
                merged.append(cues[existing])
                existing += 1
            }
        }
        cues = merged
        accepted = []
        acceptedTexts = []
        return true
    }
}
