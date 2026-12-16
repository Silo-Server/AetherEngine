import Foundation

/// #377 / #388: process-wide per-origin concurrency and request-rate budget shared by every reader
/// path. Counting is unconditional; capping activates on host limits or origin refusals (429/503/509),
/// halving concurrency from peak and arming a token-bucket pacer. Redirect chains fold via `noteRedirect`.
final class OriginRequestBudget: @unchecked Sendable {
    static let shared = OriginRequestBudget()
    /// Warm link pacer: 2-request bucket refilling 1 every 2s (atlas.2 refused 3rd pump request in
    /// 2.1s after a prior refusal). Disarms after 60s without a refusal.
    static let pacerCapacity = 2.0, pacerRefillPerSecond = 0.5
    private static let firstQuietPeriod: TimeInterval = 2, maximumQuietPeriod: TimeInterval = 15
    private static let quietSecondsToDisarm: TimeInterval = 60, pacerWaitSliceSeconds: TimeInterval = 0.25
    var quietPeriodCapForTesting: TimeInterval?
    private var quietPeriodCapPins = 0, quietPeriodCapBeforePins: TimeInterval?
    func pinQuietPeriodCapForTesting(_ cap: TimeInterval?) -> QuietPeriodCapPin {
        lock.withLock {
            if quietPeriodCapPins == 0 { quietPeriodCapBeforePins = quietPeriodCapForTesting }
            quietPeriodCapPins += 1; quietPeriodCapForTesting = cap
            return QuietPeriodCapPin(budget: self)
        }
    }
    final class QuietPeriodCapPin: @unchecked Sendable {
        private let tokenLock = NSLock()
        private var budget: OriginRequestBudget?
        fileprivate init(budget: OriginRequestBudget) { self.budget = budget }
        deinit { release() }
        func release() {
            let held: OriginRequestBudget? = tokenLock.withLock { defer { budget = nil }; return budget }
            held?.releaseQuietPeriodCapPin()
        }
    }
    fileprivate func releaseQuietPeriodCapPin() {
        lock.withLock {
            quietPeriodCapPins -= 1
            if quietPeriodCapPins == 0 { quietPeriodCapForTesting = quietPeriodCapBeforePins; quietPeriodCapBeforePins = nil }
        }
    }
    static func originKey(for url: URL) -> String? { SuffixRangeSupport.originKey(for: url) }
    struct Ticket {
        /// Original request origin key; resolved through `chainHead` on release (#388).
        let key: String, label: String, waitedMs: Double, granted: Bool
    }
    final class Lease: @unchecked Sendable {
        private let lock = NSLock(), budget: OriginRequestBudget
        private var ticket: Ticket?
        init(_ ticket: Ticket?, budget: OriginRequestBudget = .shared) { self.ticket = ticket; self.budget = budget }
        deinit { release() }
        func release() { budget.release(take()) }
        func take() -> Ticket? { lock.withLock { defer { ticket = nil }; return ticket } }
    }
    struct Snapshot {
        var inflight: Int, peakInflight: Int, limit: Int?, paced: Bool
        var refusals: Int, secondsSinceLastRefusal: Double?, waiting: Int
    }
    enum OvercommitPolicy: Sendable { case allow, never, pacerOnly, learnedOnly }
    final class AbortSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var aborted = false, waiters: [DispatchSemaphore] = []
        init() {}
        var isAborted: Bool { lock.withLock { aborted } }
        func abort() {
            let sems: [DispatchSemaphore] = lock.withLock {
                if aborted { return [] }
                aborted = true; defer { waiters.removeAll() }; return waiters
            }
            for s in sems { s.signal() }
        }
        fileprivate func register(_ sem: DispatchSemaphore) -> Bool {
            lock.withLock { if aborted { return false }; waiters.append(sem); return true }
        }
        fileprivate func unregister(_ sem: DispatchSemaphore) {
            lock.withLock { if let i = waiters.firstIndex(where: { $0 === sem }) { waiters.remove(at: i) } }
        }
    }
    final class QueuePosition: @unchecked Sendable { fileprivate var seq: UInt64?; init() {} }
    /// Unified single- and multi-origin concurrency waiter in one `seq`-sorted queue (O(1) uncontended fast path).
    private final class Waiter {
        let seq: UInt64, rawKeys: [String], label: String, semaphore = DispatchSemaphore(value: 0)
        var grantedTickets: [Ticket]?, seenFree: Set<String> = [], active = true
        var isSingle: Bool { rawKeys.count == 1 }
        var destinationKey: String { rawKeys[0] }
        init(seq: UInt64, rawKeys: [String], label: String) { self.seq = seq; self.rawKeys = rawKeys; self.label = label }
    }
    private struct OriginState {
        var inflight = 0, peakInflight = 0, refusals = 0, refusalStreak = 0
        var limit: Int?, hostLimit: Int?, learnedLimit: Int?
        var lastRefusalAt: DispatchTime?, lastRefillAt: DispatchTime?, quietUntil: DispatchTime?, tokens = 0.0
        var droppedTargets: Set<String> = []
    }
    private let lock = NSLock(), now: () -> DispatchTime
    private var origins: [String: OriginState] = [:], waiters: [Waiter] = [], chainHead: [String: String] = [:]
    private var nextWaiterSeq: UInt64 = 0
    init(now: @escaping () -> DispatchTime = { .now() }) { self.now = now }
    private func enqueueSeqLocked(_ position: QueuePosition?) -> UInt64 {
        if let seq = position?.seq { return seq }
        nextWaiterSeq += 1; position?.seq = nextWaiterSeq; return nextWaiterSeq
    }
    private func insertWaiterLocked(_ waiter: Waiter) {
        if let last = waiters.last, last.seq > waiter.seq {
            waiters.insert(waiter, at: waiters.firstIndex { $0.seq > waiter.seq } ?? waiters.endIndex)
        } else { waiters.append(waiter) }
    }
    private func headLocked(_ key: String) -> String {
        var current = key
        for _ in 0..<8 { guard let next = chainHead[current], next != current else { return current }; current = next }
        return current
    }
    /// Folds `target` into `source`'s budget chain on its first redirect hop (#388).
    func noteRedirect(from source: URL, to target: URL) {
        guard let sourceKey = Self.originKey(for: source), let targetKey = Self.originKey(for: target) else { return }
        let outcome: (head: String, limit: Int?, woken: [DispatchSemaphore])? = lock.withLock {
            let head = headLocked(sourceKey), targetHead = headLocked(targetKey)
            guard head != targetHead, targetHead == targetKey else { return nil }
            var m = origins[head] ?? OriginState()
            if let j = origins[targetHead] {
                m.inflight += j.inflight; m.peakInflight = max(max(m.peakInflight, j.peakInflight), m.inflight)
                m.refusals += j.refusals
                m.learnedLimit = Self.tighter(m.learnedLimit, j.learnedLimit)
                m.hostLimit = Self.tighter(m.hostLimit, j.hostLimit)
                m.limit = m.hostLimit ?? Self.tighter(m.learnedLimit, Self.tighter(m.limit, j.limit))
                if let t = j.lastRefusalAt { m.lastRefusalAt = m.lastRefusalAt.map { max($0, t) } ?? t }
                if let jq = j.quietUntil {
                    let had = m.quietUntil != nil
                    m.tokens = had ? min(m.tokens, j.tokens) : j.tokens
                    m.lastRefillAt = had ? (j.lastRefillAt.map { tr in m.lastRefillAt.map { max($0, tr) } ?? tr } ?? m.lastRefillAt) : j.lastRefillAt
                    m.quietUntil = m.quietUntil.map { max($0, jq) } ?? jq
                    m.refusalStreak = had ? max(m.refusalStreak, j.refusalStreak) : j.refusalStreak
                }
                m.droppedTargets.formUnion(j.droppedTargets)
            }
            origins[targetHead] = nil; chainHead[targetHead] = head; origins[head] = m
            return (head, m.limit, tryGrantWaitersLocked())
        }
        guard let outcome else { return }
        for sem in outcome.woken { sem.signal() }
        EngineLog.emitLazy("[OriginBudget] \(targetKey) is served through \(outcome.head); one request budget for both\(outcome.limit.map { " (limit \($0))" } ?? ""). First fold of this target this process, later hops through it are silent, so an absent line is not an absent hop.", category: .demux)
    }
    private static func tighter(_ a: Int?, _ b: Int?) -> Int? { a.flatMap { av in b.map { min(av, $0) } ?? av } ?? b }
    private static func elapsedSeconds(from earlier: DispatchTime, to later: DispatchTime) -> Double {
        later.uptimeNanoseconds >= earlier.uptimeNanoseconds ? Double(later.uptimeNanoseconds - earlier.uptimeNanoseconds) / 1_000_000_000 : 0
    }
    private func disarmPacerIfQuietLocked(_ state: inout OriginState, at instant: DispatchTime) {
        guard state.quietUntil != nil, let refusedAt = state.lastRefusalAt,
              Self.elapsedSeconds(from: refusedAt, to: instant) >= Self.quietSecondsToDisarm else { return }
        state.tokens = 0; state.lastRefillAt = nil; state.quietUntil = nil; state.refusalStreak = 0
    }
    private func refillPacerLocked(_ state: inout OriginState, at instant: DispatchTime) {
        guard let last = state.lastRefillAt else { state.lastRefillAt = instant; return }
        state.tokens = min(Self.pacerCapacity, state.tokens + Self.elapsedSeconds(from: last, to: instant) * Self.pacerRefillPerSecond)
        state.lastRefillAt = instant
    }
    private enum PacerWait { case passed(milliseconds: Double, consumedRefusalEpoch: Int?), spent, aborted }
    private func refundPacerTokensLocked(_ consumed: [(raw: String, refusalsAtConsume: Int)]) {
        for entry in consumed {
            let key = headLocked(entry.raw)
            guard var s = origins[key], s.quietUntil != nil, s.refusals == entry.refusalsAtConsume else { continue }
            s.tokens = min(Self.pacerCapacity, s.tokens + 1); origins[key] = s
        }
    }
    private func resolveUniqueHeadsLocked(_ rawKeys: [String]) -> [(head: String, raw: String)] {
        if rawKeys.count == 1 { return [(headLocked(rawKeys[0]), rawKeys[0])] }
        var repByHead: [String: String] = [:]
        for raw in rawKeys { let h = headLocked(raw); if repByHead[h] == nil { repByHead[h] = raw } }
        return repByHead.keys.sorted().compactMap { h in repByHead[h].map { (h, $0) } }
    }
    private func canOvercommitLearnedLocked(_ pairs: [(head: String, raw: String)]) -> Bool {
        pairs.allSatisfy { h, _ in guard let s = origins[h], let hl = s.hostLimit else { return true }; return s.inflight < hl }
    }
    private func grantAllLocked(_ pairs: [(head: String, raw: String)], label: String, waitedMs: Double, granted: Bool) -> [Ticket] {
        pairs.map { h, raw in
            var s = origins[h] ?? OriginState()
            s.inflight += 1; s.peakInflight = max(s.peakInflight, s.inflight); origins[h] = s
            return Ticket(key: raw, label: label, waitedMs: waitedMs, granted: granted)
        }
    }
    private func availableCapacityLocked(for head: String, in cache: inout [String: Int]) -> Int {
        if let cached = cache[head] { return cached }
        let s = origins[head] ?? OriginState(), avail = max(0, (s.limit ?? Int.max) - s.inflight)
        cache[head] = avail; return avail
    }
    private func reserveDestinationLocked(of waiter: Waiter, in cache: inout [String: Int]) {
        let h = headLocked(waiter.destinationKey), cur = availableCapacityLocked(for: h, in: &cache)
        if cur > 0 { cache[h] = cur - 1 }
    }
    private func recordSeenFreeLocked(_ waiter: Waiter, in cache: inout [String: Int]) -> (pairs: [(head: String, raw: String)], allSeen: Bool) {
        let pairs = resolveUniqueHeadsLocked(waiter.rawKeys)
        var seenHeads = Set(waiter.seenFree.map { headLocked($0) })
        for (h, _) in pairs where availableCapacityLocked(for: h, in: &cache) >= 1 { seenHeads.insert(h); waiter.seenFree.insert(h) }
        return (pairs, pairs.allSatisfy { seenHeads.contains($0.head) })
    }
    private func simulateWaiterReservationsLocked(before bound: UInt64? = nil) -> [String: Int] {
        guard !waiters.isEmpty else { return [:] }
        var cache: [String: Int] = [:]
        for waiter in waiters {
            if let bound, waiter.seq >= bound { break }
            guard waiter.active else { continue }
            if recordSeenFreeLocked(waiter, in: &cache).allSeen { reserveDestinationLocked(of: waiter, in: &cache) }
        }
        return cache
    }
    private func canFastPathGrantLocked(_ pairs: [(head: String, raw: String)], remainingOut: inout [String: Int], before bound: UInt64? = nil) -> Bool {
        for (h, _) in pairs where (origins[h]?.inflight ?? 0) >= (origins[h]?.limit ?? Int.max) {
            remainingOut = simulateWaiterReservationsLocked(before: bound); return false
        }
        if waiters.isEmpty { remainingOut = [:]; return true }
        var cache = simulateWaiterReservationsLocked(before: bound)
        let ok = pairs.allSatisfy { availableCapacityLocked(for: $0.head, in: &cache) >= 1 }
        remainingOut = cache; return ok
    }
    private func tryGrantWaitersLocked() -> [DispatchSemaphore] {
        guard !waiters.isEmpty else { return [] }
        var cache: [String: Int] = [:], woken: [DispatchSemaphore] = [], needsPrune = false
        for waiter in waiters {
            guard waiter.active else { needsPrune = true; continue }
            let (pairs, allSeen) = recordSeenFreeLocked(waiter, in: &cache)
            if pairs.allSatisfy({ availableCapacityLocked(for: $0.head, in: &cache) >= 1 }) {
                waiter.active = false; needsPrune = true
                waiter.grantedTickets = grantAllLocked(pairs, label: waiter.label, waitedMs: 0, granted: true)
                for (h, _) in pairs { cache[h] = max(0, (cache[h] ?? 1) - 1) }
                woken.append(waiter.semaphore)
            } else if allSeen {
                reserveDestinationLocked(of: waiter, in: &cache)
            }
        }
        if needsPrune { waiters.removeAll { !$0.active } }
        return woken
    }
    private func waitForPacerToken(
        raw: String, label: String, started: DispatchTime, timeout: TimeInterval,
        abortSignal: AbortSignal?, shouldAbort: (() -> Bool)?
    ) -> PacerWait {
        var pacingStarted: DispatchTime?, sleeper: DispatchSemaphore?
        defer { if let sleeper { abortSignal?.unregister(sleeper) } }
        while true {
            if abortSignal?.isAborted == true || shouldAbort?() == true { return .aborted }
            let instant = now()
            enum Probe { case pass(Int?), wait(TimeInterval) }
            let probe: Probe = lock.withLock {
                let key = headLocked(raw)
                guard var s = origins[key], s.quietUntil != nil else { return .pass(nil) }
                disarmPacerIfQuietLocked(&s, at: instant)
                guard let quietUntil = s.quietUntil else { origins[key] = s; return .pass(nil) }
                let waitNeeded: TimeInterval
                if instant < quietUntil {
                    waitNeeded = Self.elapsedSeconds(from: instant, to: quietUntil)
                } else {
                    refillPacerLocked(&s, at: instant)
                    if s.tokens >= 1 { s.tokens -= 1; let epoch = s.refusals; origins[key] = s; return .pass(epoch) }
                    waitNeeded = (1 - s.tokens) / Self.pacerRefillPerSecond
                }
                origins[key] = s; return .wait(waitNeeded)
            }
            switch probe {
            case .pass(let epoch):
                return .passed(milliseconds: pacedMilliseconds(since: pacingStarted, label: label, spent: false), consumedRefusalEpoch: epoch)
            case .wait(let waitNeeded):
                let remaining = timeout - Self.elapsedSeconds(from: started, to: DispatchTime.now())
                guard remaining > 0 else { _ = pacedMilliseconds(since: pacingStarted, label: label, spent: true); return .spent }
                if sleeper == nil {
                    let s = DispatchSemaphore(value: 0)
                    if let abortSignal, !abortSignal.register(s) { return .aborted }
                    sleeper = s
                }
                if pacingStarted == nil { pacingStarted = DispatchTime.now() }
                _ = sleeper!.wait(timeout: .now() + min(remaining, max(0.001, min(waitNeeded, Self.pacerWaitSliceSeconds))))
                if abortSignal?.isAborted == true || shouldAbort?() == true { return .aborted }
            }
        }
    }
    private func pacedMilliseconds(since pacingStarted: DispatchTime?, label: String, spent: Bool) -> Double {
        guard let pacingStarted else { return 0 }
        let ms = Self.elapsedSeconds(from: pacingStarted, to: DispatchTime.now()) * 1_000
        EngineLog.emitLazy("[OriginBudget] \(label) paced \(Int(ms))ms\(spent ? ", budget spent" : "")", category: .demux, level: .verbose)
        return ms
    }
    private func awaitSemaphore(
        _ sem: DispatchSemaphore, budget: TimeInterval,
        abortSignal: AbortSignal?, shouldAbort: (() -> Bool)?, checkAbort: (() -> Bool)?
    ) -> (signalled: Bool, aborted: Bool) {
        guard let checkAbort else { return (sem.wait(timeout: .now() + budget) == .success, false) }
        if let abortSignal, !abortSignal.register(sem) { return (false, true) }
        defer { abortSignal?.unregister(sem) }
        let deadline = DispatchTime.now() + budget
        while true {
            if checkAbort() { return (false, true) }
            let rem = Self.elapsedSeconds(from: DispatchTime.now(), to: deadline)
            if sem.wait(timeout: .now() + (shouldAbort != nil ? min(rem, Self.pacerWaitSliceSeconds) : rem)) == .success {
                return checkAbort() ? (false, true) : (true, false)
            }
            if checkAbort() { return (false, true) }
            if DispatchTime.now() >= deadline { return (false, false) }
        }
    }
    private func acquireKeys(
        _ rawKeys: [String], label: String, timeout: TimeInterval, policy: OvercommitPolicy,
        abortSignal: AbortSignal?, shouldAbort: (() -> Bool)?, position: QueuePosition?
    ) -> [Ticket]? {
        let checkAbort: (() -> Bool)? = (abortSignal != nil || shouldAbort != nil)
            ? { (abortSignal?.isAborted == true) || (shouldAbort?() == true) } : nil
        let started = DispatchTime.now()
        var totalPacedMs = 0.0, consumedPacerKeys: [(raw: String, refusalsAtConsume: Int)] = [], pacerSpent = false
        func failRefundingPacer() -> [Ticket]? {
            if !consumedPacerKeys.isEmpty { lock.withLock { refundPacerTokensLocked(consumedPacerKeys) } }
            return nil
        }
        for raw in rawKeys {
            switch waitForPacerToken(raw: raw, label: label, started: started, timeout: timeout, abortSignal: abortSignal, shouldAbort: shouldAbort) {
            case .aborted: return failRefundingPacer()
            case .passed(let ms, let epoch):
                if let epoch { consumedPacerKeys.append((raw, epoch)) }
                totalPacedMs += ms
                if checkAbort?() == true { return failRefundingPacer() }
            case .spent:
                if checkAbort?() == true || policy == .never { return failRefundingPacer() }
                if policy == .pacerOnly { totalPacedMs = Self.elapsedSeconds(from: started, to: DispatchTime.now()) * 1_000 }
                else { pacerSpent = true }
            }
            if pacerSpent { break }
        }
        if pacerSpent {
            let overcommit: (tickets: [Ticket], waitedMs: Double)? = lock.withLock {
                let pairs = resolveUniqueHeadsLocked(rawKeys)
                if policy == .learnedOnly && !canOvercommitLearnedLocked(pairs) { refundPacerTokensLocked(consumedPacerKeys); return nil }
                let ms = Self.elapsedSeconds(from: started, to: DispatchTime.now()) * 1_000
                return (grantAllLocked(pairs, label: label, waitedMs: ms, granted: false), ms)
            }
            guard let overcommit else { return nil }
            EngineLog.emitLazy("[OriginBudget] \(label) proceeded without waiting the pacer out after \(Int(overcommit.waitedMs))ms", category: .demux)
            return overcommit.tickets
        }
        enum EnqueueResult { case fast([Ticket]), queued(Waiter) }
        let step: EnqueueResult = lock.withLock {
            let pairs = resolveUniqueHeadsLocked(rawKeys)
            var rem: [String: Int] = [:]
            if canFastPathGrantLocked(pairs, remainingOut: &rem, before: position?.seq) {
                return .fast(grantAllLocked(pairs, label: label, waitedMs: totalPacedMs, granted: true))
            }
            let waiter = Waiter(seq: enqueueSeqLocked(position), rawKeys: rawKeys, label: label)
            if !waiter.isSingle {
                for (h, _) in pairs where availableCapacityLocked(for: h, in: &rem) >= 1 { waiter.seenFree.insert(h) }
            }
            insertWaiterLocked(waiter); return .queued(waiter)
        }
        let waiter: Waiter
        switch step { case .fast(let tickets): return tickets; case .queued(let w): waiter = w }
        let slotBudget = max(0, timeout - Self.elapsedSeconds(from: started, to: DispatchTime.now()))
        let (_, aborted) = awaitSemaphore(waiter.semaphore, budget: slotBudget, abortSignal: abortSignal, shouldAbort: shouldAbort, checkAbort: checkAbort)
        let waitedMs = Self.elapsedSeconds(from: started, to: DispatchTime.now()) * 1_000
        enum WakeOutcome { case ok([Ticket]), overcommitted([Ticket], String), cancelled([DispatchSemaphore], [Ticket]) }
        let outcome: WakeOutcome = lock.withLock {
            if waiter.active {
                waiter.active = false; waiters.removeAll { $0 === waiter }
                let pairs = resolveUniqueHeadsLocked(rawKeys)
                let canProceed = policy == .allow || (policy == .learnedOnly && canOvercommitLearnedLocked(pairs))
                if aborted || checkAbort?() == true || !canProceed {
                    refundPacerTokensLocked(consumedPacerKeys); return .cancelled(tryGrantWaitersLocked(), [])
                }
                let tickets = grantAllLocked(pairs, label: label, waitedMs: waitedMs, granted: false)
                return .overcommitted(tickets, pairs.first.flatMap { origins[$0.head]?.limit }.map(String.init) ?? "none")
            }
            let granted = waiter.grantedTickets ?? []
            if aborted || checkAbort?() == true || granted.isEmpty { refundPacerTokensLocked(consumedPacerKeys); return .cancelled([], granted) }
            return .ok(granted.map { Ticket(key: $0.key, label: $0.label, waitedMs: waitedMs, granted: true) })
        }
        switch outcome {
        case .ok(let tickets): return tickets
        case .overcommitted(let tickets, let limitDesc):
            EngineLog.emitLazy("[OriginBudget] \(label) proceeded without a slot after \(Int(waitedMs))ms (limit \(limitDesc))", category: .demux, level: .verbose)
            return tickets
        case .cancelled(let woken, let toRelease):
            for sem in woken { sem.signal() }; for t in toRelease { release(t) }; return nil
        }
    }
    func acquire(
        for url: URL, label: String, timeout: TimeInterval, allowOvercommit: Bool = true,
        overcommit: OvercommitPolicy? = nil, abortSignal: AbortSignal? = nil,
        shouldAbort: (() -> Bool)? = nil, position: QueuePosition? = nil
    ) -> Ticket? {
        if abortSignal?.isAborted == true || shouldAbort?() == true { return nil }
        guard let raw = Self.originKey(for: url) else { return nil }
        return acquireKeys([raw], label: label, timeout: timeout, policy: overcommit ?? (allowOvercommit ? .allow : .never),
                           abortSignal: abortSignal, shouldAbort: shouldAbort, position: position)?.first
    }
    func acquireAll(
        for destination: URL, parents: [URL], label: String, timeout: TimeInterval,
        overcommit: OvercommitPolicy = .pacerOnly, abortSignal: AbortSignal? = nil,
        shouldAbort: (() -> Bool)? = nil, position: QueuePosition? = nil
    ) -> [Ticket]? {
        if abortSignal?.isAborted == true || shouldAbort?() == true { return nil }
        guard let destRaw = Self.originKey(for: destination) else { return nil }
        let rawKeys = lock.withLock { admissionKeysLocked(destination: destRaw, parents: parents) }
        return acquireKeys(rawKeys, label: label, timeout: timeout, policy: overcommit,
                           abortSignal: abortSignal, shouldAbort: shouldAbort, position: position)
    }
    /// Synchronous O(1) fast path for async callers (`HLSLiveIngestReader`) so uncontended,
    /// unpaced origins grant slots without spawning a blocking thread.
    func tryAcquireAllUncontended(for destination: URL, parents: [URL], label: String) -> [Ticket]? {
        guard let destRaw = Self.originKey(for: destination) else { return nil }
        let instant = now()
        return lock.withLock {
            guard waiters.isEmpty else { return nil }
            let pairs = resolveUniqueHeadsLocked(admissionKeysLocked(destination: destRaw, parents: parents))
            for (h, _) in pairs {
                if var s = origins[h] {
                    if s.quietUntil != nil { disarmPacerIfQuietLocked(&s, at: instant); origins[h] = s; if s.quietUntil != nil { return nil } }
                    if s.inflight >= (s.limit ?? Int.max) { return nil }
                }
            }
            return grantAllLocked(pairs, label: label, waitedMs: 0, granted: true)
        }
    }
    func tryAcquire(for url: URL, label: String) -> Ticket? {
        guard let raw = Self.originKey(for: url) else { return nil }
        return lock.withLock {
            let instant = now()
            let key = headLocked(raw)
            var s = origins[key] ?? OriginState()
            disarmPacerIfQuietLocked(&s, at: instant); origins[key] = s
            var unused: [String: Int] = [:]
            guard canFastPathGrantLocked([(key, raw)], remainingOut: &unused) else { return nil }
            s = origins[key] ?? s
            if let q = s.quietUntil {
                guard instant >= q else { origins[key] = s; return nil }
                refillPacerLocked(&s, at: instant)
                guard s.tokens >= 1 else { origins[key] = s; return nil }
                s.tokens -= 1
            }
            s.inflight += 1; s.peakInflight = max(s.peakInflight, s.inflight); origins[key] = s
            return Ticket(key: raw, label: label, waitedMs: 0, granted: true)
        }
    }
    func release(_ ticket: Ticket?) {
        guard let ticket else { return }
        let woken: [DispatchSemaphore] = lock.withLock {
            let key = headLocked(ticket.key)
            guard var s = origins[key] else { return [] }
            s.inflight = max(0, s.inflight - 1); origins[key] = s
            return tryGrantWaitersLocked()
        }
        for sem in woken { sem.signal() }
    }
    @discardableResult
    func noteRefusal(for url: URL, status: Int, retryAfter: TimeInterval? = nil) -> Int? {
        guard let raw = Self.originKey(for: url) else { return nil }
        let instant = now()
        let r: (key: String, prev: Int?, now: Int?, peak: Int) = lock.withLock {
            let key = headLocked(raw)
            var s = origins[key] ?? OriginState()
            disarmPacerIfQuietLocked(&s, at: instant)
            s.refusals += 1; s.lastRefusalAt = instant; s.refusalStreak += 1
            if quietPeriodCapForTesting != 0 {
                s.tokens = 0; s.lastRefillAt = instant
                let exp = min(Self.maximumQuietPeriod, Self.firstQuietPeriod * pow(2, Double(min(s.refusalStreak - 1, 3))))
                let asked = retryAfter.map { max(0, $0) } ?? exp
                s.quietUntil = instant + (quietPeriodCapForTesting.map { min(asked, $0) } ?? asked)
            }
            let prev = s.limit
            s.learnedLimit = max(1, (s.learnedLimit ?? s.limit ?? max(1, s.peakInflight)) / 2)
            s.limit = s.hostLimit ?? s.learnedLimit; origins[key] = s
            return (key, prev, s.limit, s.peakInflight)
        }
        if r.prev != r.now, let limitNow = r.now {
            EngineLog.emitLazy("[OriginBudget] \(r.key) answered \(status); concurrency budget \(r.prev.map(String.init) ?? "uncapped") -> \(limitNow) (peak was \(r.peak))", category: .demux)
        }
        return r.now
    }
    func noteRefusalWitnessed(for url: URL) {
        guard let raw = Self.originKey(for: url) else { return }
        let instant = now()
        lock.withLock { let k = headLocked(raw); var s = origins[k] ?? OriginState(); s.lastRefusalAt = instant; origins[k] = s }
    }
    func refusedRecently(_ url: URL, within window: TimeInterval) -> Bool {
        guard let raw = Self.originKey(for: url) else { return false }
        return lock.withLock { origins[headLocked(raw)]?.lastRefusalAt.map { Self.elapsedSeconds(from: $0, to: now()) <= window } ?? false }
    }
    func noteTargetDropped(_ target: URL, from source: URL) {
        guard let tk = Self.originKey(for: target), let sk = Self.originKey(for: source) else { return }
        lock.withLock { let h = headLocked(sk); var s = origins[h] ?? OriginState(); s.droppedTargets.insert(tk); origins[h] = s }
    }
    func noteTargetHealthy(_ target: URL) {
        guard let tk = Self.originKey(for: target) else { return }
        lock.withLock { let h = headLocked(tk); if var s = origins[h], s.droppedTargets.remove(tk) != nil { origins[h] = s } }
    }
    func droppedTargets(for url: URL) -> Set<String> {
        Self.originKey(for: url).map { raw in lock.withLock { origins[headLocked(raw)]?.droppedTargets ?? [] } } ?? []
    }
    func refusalShapeNote(for url: URL) -> String {
        guard let snap = snapshot(for: url), snap.refusals > 0 else { return "" }
        let dropped = droppedTargets(for: url).sorted()
        var parts = ["peak \(snap.peakInflight) in flight", "\(snap.refusals) refusals"]
        if !dropped.isEmpty {
            parts.append("\(dropped.count) target\(dropped.count == 1 ? "" : "s") dropped for refusals and not seen answering since (\(dropped.joined(separator: ", ")))")
        }
        var note = " Books for this origin: " + parts.joined(separator: ", ") + "."
        if snap.peakInflight <= 1 && !dropped.isEmpty {
            note += " One request at a time cannot exceed a concurrency ceiling, so what refused is that target, not our concurrency."
        }
        return note
    }
    func setHostLimit(_ limit: Int?, for url: URL) {
        guard let raw = Self.originKey(for: url) else { return }
        let woken: [DispatchSemaphore] = lock.withLock {
            let k = headLocked(raw); var s = origins[k] ?? OriginState()
            s.hostLimit = limit.map { max(1, $0) }; s.limit = s.hostLimit ?? s.learnedLimit; origins[k] = s
            return tryGrantWaitersLocked()
        }
        for sem in woken { sem.signal() }
    }
    func isBlockedByExplicitHostLimit(for destination: URL, parents: [URL]) -> Bool {
        lock.withLock {
            ([destination] + parents).contains { url in
                guard let raw = Self.originKey(for: url), let s = origins[headLocked(raw)], let hl = s.hostLimit else { return false }
                return s.inflight >= hl
            }
        }
    }
    func limit(for url: URL) -> Int? { Self.originKey(for: url).flatMap { raw in lock.withLock { origins[headLocked(raw)]?.limit } } }
    func requiresSerialRequests(_ url: URL) -> Bool { limit(for: url) == 1 }
    func sharesBudget(between lhs: URL, and rhs: URL) -> Bool {
        guard let l = Self.originKey(for: lhs), let r = Self.originKey(for: rhs) else { return false }
        return lock.withLock { headLocked(l) == headLocked(r) }
    }
    private func admissionKeysLocked(destination destRaw: String, parents: [URL]) -> [String] {
        var seen: Set<String> = [headLocked(destRaw)], selected = [destRaw]
        for parent in parents {
            guard let pRaw = Self.originKey(for: parent) else { continue }
            let pHead = headLocked(pRaw)
            if (origins[pHead]?.limit != nil || origins[pHead]?.quietUntil != nil), seen.insert(pHead).inserted { selected.append(pRaw) }
        }
        return selected
    }
    func admissionKeys(for destination: URL, parents: [URL]) -> [String] {
        Self.originKey(for: destination).map { d in lock.withLock { admissionKeysLocked(destination: d, parents: parents) } } ?? []
    }
    func isPaced(_ url: URL) -> Bool {
        guard let raw = Self.originKey(for: url) else { return false }
        return lock.withLock {
            let k = headLocked(raw); guard var s = origins[k] else { return false }
            disarmPacerIfQuietLocked(&s, at: now()); origins[k] = s; return s.quietUntil != nil
        }
    }
    func snapshot(for url: URL) -> Snapshot? {
        guard let raw = Self.originKey(for: url) else { return nil }
        return lock.withLock {
            let k = headLocked(raw); guard var s = origins[k] else { return nil }
            let instant = now(); disarmPacerIfQuietLocked(&s, at: instant); origins[k] = s
            let blockedHere = s.inflight >= (s.limit ?? Int.max)
            let waiting = waiters.filter { w in
                w.active && (w.isSingle ? headLocked(w.rawKeys[0]) == k : blockedHere && w.rawKeys.contains { headLocked($0) == k })
            }.count
            return Snapshot(inflight: s.inflight, peakInflight: s.peakInflight, limit: s.limit, paced: s.quietUntil != nil,
                            refusals: s.refusals, secondsSinceLastRefusal: s.lastRefusalAt.map { Self.elapsedSeconds(from: $0, to: instant) },
                            waiting: waiting)
        }
    }
    func resetForTesting() {
        let toWake: [DispatchSemaphore] = lock.withLock {
            let sems = waiters.filter(\.active).map { w -> DispatchSemaphore in w.active = false; return w.semaphore }
            waiters.removeAll(); origins.removeAll(); chainHead.removeAll(); return sems
        }
        for sem in toWake { sem.signal() }
    }
}

/// #377: logs each origin's negotiated HTTP transport protocol once and connection reuse once
/// `reuseSampleSize` persistent reader connections have completed.
enum ReaderTransportLog {
    static let reuseSampleSize = 4
    private struct Tally { let proto: String; var connections: Int, reused: Int, reportedReuse: Bool }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var tallies: [String: Tally] = [:]
    static func note(_ metrics: URLSessionTaskMetrics, for url: URL) {
        guard let key = OriginRequestBudget.originKey(for: url),
              let tx = metrics.transactionMetrics.last, let proto = tx.networkProtocolName else { return }
        note(protocolName: proto, reusedConnection: tx.isReusedConnection, originKey: key)
    }
    static func note(protocolName proto: String, reusedConnection reused: Bool, originKey key: String) {
        let (showT, showR, count, reusedCount): (Bool, Bool, Int, Int) = lock.withLock {
            let existing = tallies[key]
            var t = existing ?? Tally(proto: proto, connections: 0, reused: 0, reportedReuse: false)
            t.connections += 1; if reused { t.reused += 1 }
            let sr = !t.reportedReuse && t.connections >= reuseSampleSize
            if sr { t.reportedReuse = true }
            tallies[key] = t
            return (existing == nil, sr, t.connections, t.reused)
        }
        if showT {
            let mux = proto.hasPrefix("h2") || proto.hasPrefix("h3")
            EngineLog.emitLazy("[AVIOReader] origin transport: \(proto) at \(key) \(mux ? "(multiplexed, so a per-session connection cap bounds nothing)" : "(one request per connection, so a per-session connection cap bounds requests)")", category: .demux)
        }
        if showR {
            EngineLog.emitLazy("[AVIOReader] origin connections: \(reusedCount) of \(count) reader connections reused at \(key)\(reusedCount == 0 ? ", every one paid a fresh handshake" : "")", category: .demux)
        }
    }
    static func resetForTesting() { lock.withLock { tallies.removeAll() } }
}
