import Foundation

/// Accumulates per-branch timing for slow `AVIOReader.read()` diagnostics (#93, #96, #281, #377).
struct SlowReadDiagnostics {
    let thresholdMs: Double
    private(set) var detourServes = 0, detourFetches = 0, stallWaits = 0, stallWaitsSignaled = 0, tailWaits = 0, reconnects = 0, iterations = 0
    private(set) var detourMs: Double = 0, stallWaitMs: Double = 0, tailWaitMs: Double = 0, backoffMs: Double = 0, lockWaitMs: Double = 0, connectMs: Double = 0
    private(set) var staleGenDroppedBytes: Int64 = 0

    init(thresholdMs: Double = 2000) { self.thresholdMs = thresholdMs }
    mutating func recordIteration() { iterations += 1 }
    mutating func recordDetourServe(ms: Double, fetched: Bool) { detourServes += 1; if fetched { detourFetches += 1 }; detourMs += ms }
    mutating func recordDetourFetchAttempt(ms: Double) { detourFetches += 1; detourMs += ms }
    mutating func recordTailWait(ms: Double) { tailWaits += 1; tailWaitMs += ms }
    mutating func recordStallWait(ms: Double, signaled: Bool) { stallWaits += 1; stallWaitMs += ms; if signaled { stallWaitsSignaled += 1 } }
    mutating func recordReconnect() { reconnects += 1 }
    mutating func recordBackoff(ms: Double) { backoffMs += ms }
    mutating func recordStaleGenerationDrop(bytes: Int64) { staleGenDroppedBytes += bytes }
    mutating func recordLockWait(ms: Double) { lockWaitMs += ms }
    mutating func recordConnect(ms: Double) { connectMs += ms }

    struct OriginBudgetLine {
        let inflight: Int, peak: Int, limit: Int?, refusals: Int
        var text: String { "origin=\(inflight)inflight/\(peak)peak limit=\(limit.map(String.init) ?? "none")\(refusals > 0 ? " refusals=\(refusals)total" : "")" }
    }

    func line(elapsedMs: Double, offset: Int64, generationSpan: (Int, Int), origin: OriginBudgetLine? = nil) -> String? {
        guard elapsedMs >= thresholdMs else { return nil }
        let unaccounted = max(0, elapsedMs - stallWaitMs - detourMs - backoffMs - lockWaitMs - connectMs - tailWaitMs)
        return "[AVIOReader] slow read: \(Int(elapsedMs))ms at offset=\(offset) "
            + "detour=\(detourServes)(\(Int(detourMs))ms,\(detourFetches)fetch) "
            + "stallWaits=\(stallWaits)(\(Int(stallWaitMs))ms,\(stallWaitsSignaled)signaled) "
            + "tailWaits=\(tailWaits)(\(Int(tailWaitMs))ms) reconnects=\(reconnects) backoff=\(Int(backoffMs))ms "
            + "lockWait=\(Int(lockWaitMs))ms connect=\(Int(connectMs))ms staleGenDropped=\(staleGenDroppedBytes)b "
            + "iters=\(iterations) unaccounted=\(Int(unaccounted))ms gen=\(generationSpan.0)->\(generationSpan.1)"
            + (origin.map { " \($0.text)" } ?? "")
    }
}
