import Foundation
import os

/// Subtitle resolution, delivery, and forward-prefetch telemetry (#220, #250, #276, #318, #357).
enum SubtitleResolutionStatement {
    enum Frontier: String, Sendable { case prefetch, eof, pump }
    enum Reason: String, Sendable { case reconstruction, tick, eof, frontier, coverage }
    struct Fence: Equatable, Sendable {
        var loadGeneration: UInt64, seekGeneration: UInt64
        init(loadGeneration: UInt64 = 0, seekGeneration: UInt64 = 0) { self.loadGeneration = loadGeneration; self.seekGeneration = seekGeneration }
    }
    struct Retention: Equatable, Sendable { var from: Double; var through: Double? }
    struct Statement: Equatable, Sendable {
        var fence: Fence; var streamIndex: Int32; var coveredFrom: Double; var resolvedThrough: Double?
        var via: Frontier; var decodedThrough: Double; var retainedFrom: Double?; var reason: Reason
    }

    static func fold(_ retained: Retention?, windowFrom: Double) -> Retention {
        guard let retained, let through = retained.through, windowFrom >= retained.from, windowFrom <= through else {
            return Retention(from: windowFrom, through: nil)
        }
        return retained
    }
    static func extend(_ retained: Retention, with determinedThrough: Double?) -> Retention {
        guard let d = determinedThrough, d.isFinite else { return retained }
        return Retention(from: retained.from, through: max(retained.through ?? d, d))
    }
    static func via(prefetchFrontier: Double?, prefetchAtEndOfFile: Bool) -> Frontier {
        if prefetchAtEndOfFile { return .eof }
        return (prefetchFrontier?.isFinite == true) ? .prefetch : .pump
    }
    static func make(fence: Fence, streamIndex: Int32, coveredFrom: Double, windowThrough: Double,
                     decodedThrough: Double, prefetchFrontier: Double?, prefetchAtEndOfFile: Bool,
                     retainedFrom: Double?, reason: Reason) -> Statement {
        let via = self.via(prefetchFrontier: prefetchFrontier, prefetchAtEndOfFile: prefetchAtEndOfFile)
        let bound: Double? = via == .eof ? windowThrough : (via == .prefetch ? prefetchFrontier : decodedThrough)
        let resolved = bound.flatMap { $0.isFinite && $0 >= coveredFrom ? min($0, windowThrough) : nil }
        return Statement(fence: fence, streamIndex: streamIndex, coveredFrom: coveredFrom, resolvedThrough: resolved,
                         via: via, decodedThrough: decodedThrough, retainedFrom: retainedFrom, reason: reason)
    }
    static func statesCoverage(_ s: Statement, playhead: Double) -> Bool {
        guard playhead.isFinite, s.via != .pump, let r = s.resolvedThrough, r.isFinite else { return false }
        return r >= playhead && s.coveredFrom <= playhead
    }
    static func transitionReason(_ s: Statement, playhead: Double, isReset: Bool, coverageStated: Bool, lastFrontier: Frontier?) -> Reason? {
        if isReset { return .reconstruction }
        if !coverageStated, statesCoverage(s, playhead: playhead) { return .coverage }
        return lastFrontier != s.via ? .frontier : nil
    }
    static func format(_ s: Statement) -> String {
        let resolved = s.resolvedThrough.map { String(format: "%.2f", $0) } ?? "none"
        let decoded = s.decodedThrough.isFinite ? String(format: "%.2f", s.decodedThrough) : "none"
        let retained = s.retainedFrom.map { String(format: "%.2f", $0) } ?? "none"
        return "[AetherEngine] #250 subtitle-resolution loadGen=\(s.fence.loadGeneration) seekGen=\(s.fence.seekGeneration) "
            + "stream=\(s.streamIndex) coveredFrom=\(String(format: "%.2f", s.coveredFrom)) retainedFrom=\(retained) "
            + "resolvedThrough=\(resolved) via=\(s.via.rawValue) decodedThrough=\(decoded) reason=\(s.reason.rawValue)"
    }
}

enum SubtitleDeliveryStatement {
    enum Outcome: String, Sendable { case noDecoder, empty, undecodable, held, duplicate, trimOnly, published, harvestHole }
    struct Tally: Equatable, Sendable {
        var packets = 0, events = 0, cues = 0, admitted = 0, published = 0, reconstructing = false, decoderMissing = false
        var harvestGapAt: Double? = nil, endsWithheld = 0, landingWithheld = 0
        var held: Int { max(0, cues - admitted) }
        var outcome: Outcome {
            if decoderMissing { return .noDecoder }
            if packets == 0, harvestGapAt != nil { return .harvestHole }
            if packets == 0 { return .empty }
            if events == 0 { return .undecodable }
            if published > 0 { return .published }
            if cues == 0 { return .trimOnly }
            return admitted > 0 ? .duplicate : .held
        }
    }
    struct Application: Equatable, Sendable { var changed = false; var admitted = 0; var published = 0; var landingWithheld = 0 }
    struct Statement: Equatable, Sendable { var fence: SubtitleResolutionStatement.Fence; var streamIndex: Int32; var playhead: Double; var tally: Tally }
    static func shouldEmit(outcome: Outcome, last: Outcome?, isReset: Bool) -> Bool { isReset || last != outcome }
    static func format(_ s: Statement) -> String {
        let t = s.tally
        var line = "[AetherEngine] #357 subtitle-delivery loadGen=\(s.fence.loadGeneration) seekGen=\(s.fence.seekGeneration) "
            + "stream=\(s.streamIndex) playhead=\(String(format: "%.2f", s.playhead)) packets=\(t.packets) events=\(t.events) "
            + "cues=\(t.cues) admitted=\(t.admitted) published=\(t.published) held=\(t.held) recon=\(t.reconstructing ? 1 : 0) outcome=\(t.outcome.rawValue)"
        if let g = t.harvestGapAt { line += " gapAt=\(String(format: "%.2f", g))" }
        if t.endsWithheld > 0 { line += " endsWithheld=\(t.endsWithheld)" }
        if t.landingWithheld > 0 { line += " landingWithheld=\(t.landingWithheld)" }
        return line
    }
    struct EventBudget: Equatable, Sendable {
        let limit: Int; private var generation: UInt64?, spent = 0
        init(limit: Int = 20) { self.limit = limit }
        mutating func claim(generation: UInt64) -> Bool {
            if self.generation != generation { self.generation = generation; spent = 0 }
            guard spent < limit else { return false }; spent += 1; return true
        }
    }
}

enum SubtitlePrefetchTelemetry {
    struct Snapshot: Sendable {
        var generation = 0, fence = SubtitleResolutionStatement.Fence(), running = false, parked = false
        var lastPacketSeconds = Double.nan, harvested = 0, timeBaseFallbacks = 0
        var linkYield = false, linkYieldSeconds = 0.0, linkValveGrants = 0
        var exit: SubtitleForwardPrefetcher.Exit? = nil
    }
    private static let state = OSAllocatedUnfairLock(initialState: Snapshot())
    static func sessionStarted(fence: SubtitleResolutionStatement.Fence) -> Int {
        state.withLock { s in let next = s.generation &+ 1; s = Snapshot(generation: next, fence: fence, running: true); return next }
    }
    static func recordReanchor(seekGeneration: UInt64) { state.withLock { $0 = reanchored($0, seekGeneration: seekGeneration) } }
    static func reanchored(_ s: Snapshot, seekGeneration: UInt64) -> Snapshot { var n = s; n.fence.seekGeneration = seekGeneration; n.lastPacketSeconds = .nan; return n }
    static func resolutionFrontier(_ s: Snapshot, matching fence: SubtitleResolutionStatement.Fence) -> Double? { s.running && s.fence == fence && s.lastPacketSeconds.isFinite ? s.lastPacketSeconds : nil }
    static func reachedEndOfFile(_ s: Snapshot, matching fence: SubtitleResolutionStatement.Fence) -> Bool { s.fence == fence && s.exit == .endOfFile }
    static func resolutionFrontier(matching fence: SubtitleResolutionStatement.Fence) -> Double? { resolutionFrontier(snapshot, matching: fence) }
    static func reachedEndOfFile(matching fence: SubtitleResolutionStatement.Fence) -> Bool { reachedEndOfFile(snapshot, matching: fence) }
    static func sessionEnded(generation: Int, exit: SubtitleForwardPrefetcher.Exit) { state.withLock { if $0.generation == generation { $0.running = false; $0.parked = false; $0.exit = exit } } }
    static func recordPacket(seconds: Double, harvested: Int) { state.withLock { $0.lastPacketSeconds = seconds; $0.harvested = harvested } }
    static func recordPark(_ parked: Bool) { state.withLock { $0.parked = parked } }
    static func recordLinkValveGrant() { state.withLock { $0.linkValveGrants &+= 1 } }
    static func recordLinkYield(_ yielding: Bool, seconds: Double = 0) { state.withLock { $0.linkYield = yielding; $0.linkYieldSeconds += seconds } }
    static func recordTimeBaseFallback() { state.withLock { $0.timeBaseFallbacks &+= 1 } }
    static var snapshot: Snapshot { state.withLock { $0 } }
    static func probeFragment(playhead: Double) -> String { format(snapshot, playhead: playhead) }
    static func format(_ s: Snapshot, playhead: Double) -> String {
        guard s.running || s.harvested > 0 else { return "prefetch=off " }
        let lead = s.lastPacketSeconds.isFinite && playhead.isFinite ? String(format: "%.1f", s.lastPacketSeconds - playhead) : "n/a"
        let stopped = s.exit == .endOfFile ? "eof" : s.exit == .readFailed ? "failed" : s.exit == .openFailed ? "openfail" : "cancelled"
        let live = s.linkYield ? "yield" : (s.parked ? "park" : "read")
        return "prefetch=\(s.running ? live : stopped) prefetchLead=\(lead)s prefetchHarvested=\(s.harvested) "
            + "prefetchTbFallback=\(s.timeBaseFallbacks) prefetchYielded=\(String(format: "%.0f", s.linkYieldSeconds))s prefetchValve=\(s.linkValveGrants) "
    }
}
